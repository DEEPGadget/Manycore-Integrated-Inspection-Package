run_step_entry() {
    set -euo pipefail
    local entry=$1 phase=$2 lib_dir
    shift 2
    lib_dir=$(cd -- "$(dirname -- "$entry")" && pwd -P)
    source "$lib_dir/execution-log.sh"
    run_with_execution_log "$entry" "$@"
    exec bash "$lib_dir/../run-inspection.sh" step "$phase" "$@"
}

collect_hardware_step() {
    local dmesg_ok=true sel_ok=true
    stage baseline
    collect_baseline
    capture_inspection_data_hardware
    run_command 30 "$run_dir/raw/dmesg-before.log" "$run_dir/raw/dmesg-before.stderr" \
        dmesg --color=never || dmesg_ok=false
    run_command 30 "$run_dir/raw/sel-before.log" "$run_dir/raw/sel-before.stderr" \
        ipmitool sel elist || sel_ok=false
    update_manifest --argjson dmesg "$dmesg_ok" --argjson sel "$sel_ok" \
        '.log_baseline = {dmesg:$dmesg, sel:$sel}'
}

collect_final_logs_step() {
    local dmesg_ok sel_ok
    local accelerators=${accelerators:-}
    if [[ -z $accelerators ]]; then accelerators=$(detect_accelerators) || accelerators=; fi
    dmesg_ok=$(jq -r 'if .log_baseline.dmesg then 1 else 0 end' "$manifest")
    sel_ok=$(jq -r 'if .log_baseline.sel then 1 else 0 end' "$manifest")
    stage final_logs
    raid 29_raid_events /call show events
    capture_events 30_dmesg "$run_dir/raw/dmesg-before.log" "$dmesg_ok" dmesg --color=never
    capture_events 31_sel "$run_dir/raw/sel-before.log" "$sel_ok" ipmitool sel elist
    collect_log_bundle
}

record_step_completion() {
    local name=$1 status=$2
    update_manifest --arg name "$name" --arg status "$status" --arg at "$(timestamp)" \
        '.last_step=$name | .steps[$name]={status:$status, finished_at:$at}'
}

run_independent_step() {
    local step=$1 previous_state=prepare installed_boot= rc=0 cached_rngd default_scratch=$scratch completed_step=$1
    local prepare_item=25_burnin
    shift
    if [[ $output == "$manycore_result_dir" ]]; then
        ensure_manycore_output_dir "$output" || return
    else
        ensure_manycore_dir "$output" || return
    fi
    lock_results "$output" || return
    case_dir=$(result_directory)
    manifest=$(latest_inspection_manifest "$case_dir" "$inspection_type") || manifest=
    if [[ -n $manifest && $step == prepare && $(jq -r '.stage' "$manifest") == ready_for_review ]]; then
        manifest=
    fi
    if [[ -n $manifest ]]; then
        run_dir=${manifest%/*}
        if [[ ${run_dir%/*} == "$case_dir/raw" ]]; then
            check_root_path "$case_dir/raw" || die '관리자 소유의 검수 이력 경로를 지정하세요.'
        fi
        check_root_path "$case_dir" && check_root_path "$run_dir" && check_root_path "$manifest" ||
            die '관리자가 생성한 기존 검수 결과 폴더만 이어서 작업할 수 있습니다.'
        jq -e --arg serial "$serial" '.schema_version==1 and .serial==$serial' "$manifest" >/dev/null ||
            die '지정한 S/N이 기존 검수와 일치하지 않습니다.'
        previous_state=$(jq -er '.stage' "$manifest")
        installed_boot=$(jq -r '.setup_boot_id // empty' "$manifest")
        if [[ -e $run_dir/.resume.json || -L $run_dir/.resume.json ]]; then
            load_saved_options "$run_dir/.resume.json"
            parse_options "$@"
            scratch=${scratch:-"$default_scratch"}
        fi
        case_id=$(jq -er '.case_id' "$manifest")
        serial=$(jq -er '.serial' "$manifest")
        os_context=$(jq -er '.os_context' "$manifest")
        host=$(jq -er '.hostname' "$manifest")
        run_started_at=$(jq -er '.started_at' "$manifest")
    else
        init_results
    fi
    trap 'publish_manycore_result || :' EXIT
    validate_inspection_options
    normalize_inspection_paths
    trap stop_run INT TERM
    announce

    case "$step" in
        prepare)
            run_tests=1
            require_setup_workdir
            # Build paths from a previous installation belong to that build.
            rngd_tool_dir=
            if [[ $nccl == "$manycore_build_dir/inspections/"* ]]; then nccl=; fi
            install_workflow
            if (( setup_needs_reboot )); then
                record_step_completion prepare completed
                return 3
            fi ;;
        baseline)
            save_options
            if ! record_accelerators; then
                printf 'lspci로 가속기를 식별하지 못했습니다. 일반 하드웨어 수집을 계속합니다.\n' >&2
            fi
            collect_hardware_step ;;
        tests)
            if [[ -n $installed_boot && $installed_boot == "$(boot_id)" ]]; then
                printf '설치 후 서버를 재부팅한 다음 tests를 실행하세요.\n' >&2
                return 3
            fi
            run_tests=1
            update_manifest --arg burning "$burning" --arg gpus "$burn_gpus" \
                '.burning = $burning | .burn_gpus = $gpus'
            if (( burn_phase_only )); then completed_step=burn; fi
            if ! record_accelerators; then
                write_result 25_burnin error 'lspci로 시험 대상 가속기를 식별할 수 없습니다.'
                rc=2
            else
                if (( burn_gpu && ! burn_phase_only )) && has_accelerator furiosa-rngd && ! rngd_burn_ready &&
                    cached_rngd=$(rngd_cached_build); then
                    rngd_tool_dir="$cached_rngd/rngd-tools"
                fi
                if (( burn_gpu && ! burn_phase_only )) && has_accelerator furiosa-rngd && ! rngd_burn_ready; then
                    write_result 25_burnin error 'RNGD 버닝 빌드가 없습니다. prepare 또는 setup/build-rngd-burn.sh를 먼저 실행하세요.'
                    rc=2
                elif prepare_tests; then
                    if (( ! burn_phase_only )); then save_options; fi
                    stage tests
                    run_stress_tests
                    if (( burn_phase_only )) && ! jq -e '.items["25_burnin"].status=="collected"' "$manifest" >/dev/null; then
                        rc=2
                    fi
                else
                    rc=2
                fi
            fi ;;
        logs)
            save_options
            collect_final_logs_step ;;
    esac

    if (( rc )); then
        record_step_completion "$completed_step" error
        stage step_failed
        if [[ $step == tests && -r $run_dir/06_memory.log ]]; then
            export_inspection_data || printf '앱용 inspection-data.json 생성 실패\n' >&2
        fi
        if [[ $step == tests && -r $run_dir/25_burnin.log ]]; then cat "$run_dir/25_burnin.log" >&2; fi
        return "$rc"
    fi
    record_step_completion "$completed_step" completed
    if jq -e '.steps | .baseline.status=="completed" and .tests.status=="completed" and .logs.status=="completed"' "$manifest" >/dev/null; then
        update_manifest --arg at "$(timestamp)" '.finished_at = $at'
        stage ready_for_review
    elif [[ $previous_state == ready_for_review ]]; then
        stage ready_for_review
    elif [[ $previous_state == awaiting_reboot && $step != tests ]]; then
        stage awaiting_reboot
    else
        stage step_complete
    fi
    if [[ $step != prepare && -r $run_dir/06_memory.log ]]; then
        if [[ $(jq -r '.stage' "$manifest") == ready_for_review && $previous_state != ready_for_review ]]; then
            publish_inspection_outputs || { stage export_failed; return 2; }
        else
            export_inspection_data || printf '앱용 inspection-data.json 생성 실패\n' >&2
        fi
    fi
    return "$rc"
}
