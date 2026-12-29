#!/usr/bin/env bash

publish_for_review() {
    stage exporting
    if ! publish_inspection_outputs "${1:-ready_for_review}"; then
        printf '검수 자료 생성 실패 · 원본 결과 %s\n' "$run_dir" >&2
        stage export_failed
        return 2
    fi
    stage "${1:-ready_for_review}"
}

workflow_machine_id() { cat /etc/machine-id; }

# Vendor names alone lose device counts and PCI locations. Do not depend on a loaded driver.
workflow_identity() {
    local machine dmi platform pci signature root_id
    machine=$(workflow_machine_id) && [[ -n $machine ]] || return 2
    dmi=$(read_serial) && [[ -n $dmi ]] || return 2
    platform=$(platform_detect isolated) && [[ -n $platform ]] || return 2
    [[ -n ${isolated_work:-} && -d $isolated_work/root ]] &&
        check_root_path "$isolated_work" && check_root_path "$isolated_work/root" || return 2
    root_id=$(stat -c '%i:%W' -- "$isolated_work/root") || return 2
    pci=$(LC_ALL=C lspci -Dn) || return 2
    signature=$(awk '$3 ~ /^(10de|1e52|1ed2):/ {print $1,$2,$3}' <<< "$pci" | LC_ALL=C sort) || return 2
    jq -cn --arg machine "$machine" --arg sn "$serial" --arg dmi "$dmi" --arg platform "$platform" \
        --arg pci "$signature" --arg work "$isolated_work" --arg root "$root_id" \
        '{machine_id:$machine,serial:$sn,system_serial:$dmi,platform:$platform,
          accelerator_signature:$pci,isolated_work:$work,root_id:$root}'
}

prepare_new_workflow() {
    local rc=0 identity boot
    stage factory_prepare || return 2
    if ! identity=$(workflow_identity) || ! boot=$(boot_id) || [[ -z $boot || $serial == unknown ]]; then
        write_result 00_prepare error '장비 S/N, 부팅 ID 또는 격리 환경 확인 실패 · 신규 준비 중단'
        stage blocked
        return 2
    fi
    factory_prepare_new || rc=$?
    case $rc in
        0) return 0 ;;
        3) ;;
        *) write_result 00_prepare error '신규 장비 준비 실패 · 드라이버 및 OS 설정 로그를 확인하세요.'
           stage blocked; return 2 ;;
    esac
    if ! save_options || ! jq -e 'type=="array" and length>0' "$run_dir/.resume.json" >/dev/null; then
        write_result 00_prepare error '재개 옵션 저장 실패'
        stage blocked
        return 2
    fi
    reboot_reasons=${reboot_reasons:-신규 장비 설정 적용}
    write_result 00_prepare reboot_required "수동 재부팅 필요 · $reboot_reasons"
    update_manifest --arg boot "$boot" --arg reason "$reboot_reasons" --argjson identity "$identity" \
        '.setup_boot_id=$boot | .reboot_reasons=$reason | .isolated_resume=$identity | .stage="awaiting_reboot"' || return 2
    jq -e '.stage=="awaiting_reboot" and .isolated_resume!=null' "$manifest" >/dev/null || return 2
    printf '[awaiting_reboot]\n' >&2
    printf '수동 재부팅 필요 · %s\n재부팅한 뒤 같은 검수 명령 또는 다음 명령을 실행하세요.\nsudo bash %q resume %q\n' \
        "$reboot_reasons" "$script_dir/run-inspection.sh" "$manifest" >&2
    return 3
}

run_workflow() {
    local ready=1 item isolated=${isolate_packages:-0} failed=
    if (( isolated )); then printf '장비 S/N %s · 가속기 확인 · 격리 환경 %s\n' "$serial" "$isolated_work" >&2; fi
    update_manifest --arg burning "$burning" --arg gpus "$burn_gpus" --arg release "$release_type" \
        '.burning = $burning | .burn_gpus = $gpus | .release_type = $release'
    if record_accelerators; then
        if (( isolated && ${factory_run:-0} )) && [[ $mode == start && $inspection_type == software && $release_type == new ]]; then
            prepare_new_workflow || return
        fi
        if (( isolated )); then stage test_prepare; fi
        prepare_tests || ready=0
    else
        write_result 00_prepare error 'lspci로 가속기를 식별할 수 없습니다.'
        ready=0
    fi
    if (( isolated )); then
        if (( ! ready )); then printf '시험 준비 실패 · 00_prepare.log 확인 · 부하 생략\n' >&2
        elif (( ${dependency_failed:-0} )); then printf '일부 의존성 준비 실패 · 가능한 시험만 진행\n' >&2
        else printf '시험 준비 확인 완료\n' >&2; fi
        printf '하드웨어·시스템 설정 수집\n' >&2
    fi
    collect_hardware_step
    stage tests
    if (( ready && run_tests )); then
        if (( isolated )); then printf '시험 실행 · 부하 %s · GPU %s\n' "$burning" "$burn_gpus" >&2; fi
        run_stress_tests
        if (( isolated )); then
            failed=$(jq -r '[.items | to_entries[] | select(.key | test("^(00|25|26|27|28)_"))
                | select(.value.status=="error" or .value.cancelled==true) | .key] | join(", ")' "$manifest")
        fi
    else
        local reason='기본 수집 모드'
        (( ! run_tests )) || reason='시험 준비 오류'
        if [[ $inspection_type == hardware ]]; then reason='하드웨어 검수에서 부하 시험 생략'; fi
        for item in 25_burnin 26_memory_test 27_disk_test; do
            write_result "$item" not_collected "$reason"
        done
        if [[ $inspection_type == hardware ]]; then reason='NCCL은 소프트웨어 검수에서 실행합니다.'; fi
        write_result 28_nccl not_collected "$reason"
    fi
    if [[ $inspection_type == software ]]; then
        if (( isolated )); then printf '최종 로그 수집\n' >&2; fi
        collect_final_logs_step
    else
        for item in 29_raid_events 30_dmesg 31_sel 32_log_bundle; do
            write_result "$item" not_collected "소프트웨어 검수에서 수집"
        done
    fi
    update_manifest --arg at "$(timestamp)" '.finished_at = $at'
    if (( isolated && ready && ${dependency_failed:-0} )); then failed+="${failed:+, }시험 의존성 준비 실패"; fi
    if [[ -n $failed ]]; then
        printf '시험 오류 또는 중단 · %s\n' "$failed" >&2
        update_manifest --arg failed "$failed" '.failed_tests=$failed'
        publish_for_review tests_failed || return 2
        return 2
    elif (( ready )); then
        publish_for_review || return
    else
        stage blocked
        exit 2
    fi
}

# Only a protected run may supply options to the privileged process.
protected_run() {
    local file=$1 dir=${1%/*} case_path
    [[ ${file##*/} == manifest.json && -f $file && -f $dir/.resume.json ]] || return 1
    check_root_path "$file" && check_root_path "$dir" && check_root_path "$dir/.resume.json" || return 1
    case_path=$dir
    if [[ ${dir%/*} == */raw ]]; then
        check_root_path "${dir%/*}" || return 1
        case_path=${dir%/raw/*}
    elif [[ ${dir##*/} == software ]]; then
        case_path=${dir%/*}
    fi
    check_root_path "$case_path"
}

# Print one path. A fresh start may proceed only on 1 (no checkpoint), never on 2.
resolve_resume_manifest() {
    local file selected= directory candidate base=${output:-$manycore_result_dir}
    local -a cases
    (( $# <= 1 )) || die 'manifest.json 경로를 하나만 지정하세요.'
    if (( $# )); then
        [[ ${1##*/} == manifest.json && ! -L $1 ]] && file=$(realpath -e -- "$1") &&
            [[ $(realpath -ms -- "$1") == "$file" ]] && protected_run "$file" ||
            die '관리자 소유의 검수 실행 파일을 지정하세요.'
        printf '%s\n' "$file"
        return 0
    fi
    if [[ $mode == start ]]; then cases=("$(result_directory)"); else cases=("$base"/inspection_*); fi
    for directory in "${cases[@]}"; do
        for file in "$directory"/raw/[0-9]*T*/manifest.json; do
            [[ -e $file || -L $file ]] || continue
            [[ -e ${file%/*}/.resume.json || -L ${file%/*}/.resume.json ]] || continue
            protected_run "$file" || die "검수 재개 경로의 소유권과 권한을 확인하세요. $file"
            candidate=$(jq -r '.stage=="awaiting_reboot" and has("isolated_resume")' "$file") ||
                die "재개 상태를 읽을 수 없습니다. $file"
            [[ $candidate == true ]] || continue
            [[ -z $selected ]] || die '재부팅 대기 검수가 여러 건입니다. resume에 manifest.json 경로를 지정하세요.'
            selected=$file
        done
    done
    if [[ -z $selected ]]; then
        if [[ $mode == start ]]; then return 1; fi
        die '재부팅 대기 중인 격리 검수가 없습니다. manifest.json 경로를 확인하세요.'
    fi
    printf '%s\n' "$selected"
}

verify_isolated_resume() {
    local identity detected
    [[ $release_type == new && $inspection_type == software && $case_dir == "$(result_directory)" &&
        -f $case_dir/.serial ]] && check_root_path "$case_dir/.serial" && [[ $(<"$case_dir/.serial") == "$serial" ]] ||
        die '저장한 검수 구분, 경로 또는 S/N이 다릅니다.'
    identity=$(workflow_identity) && detected=$(detect_accelerators) &&
        jq -e --argjson identity "$identity" --arg detected "$detected" --arg id "$case_id" '
            .inspection_type=="software" and .release_type=="new" and .case_id==$id and
            .serial==$identity.serial and .isolated_resume==$identity and
            .accelerators==($detected|split("\n")|map(select(length>0)))' "$manifest" >/dev/null ||
        die '장비 ID, S/N, 가속기 또는 격리 환경이 저장한 검수와 다릅니다.'
}

resume() {
    local invoking_mode=$mode mode=resume isolated=0 saved_boot current_boot requested_serial=${serial:-}
    (( EUID == 0 )) || die '검수 재개에는 관리자 권한이 필요합니다.'
    if grep -Eq '/manycore-inspection_[^/[:space:]]+\.service(/|$)' /proc/self/cgroup; then
        die '서버에 접속해 같은 검수 명령을 직접 다시 실행하세요.'
    fi
    (( $# )) || die 'manifest.json 경로를 지정하세요.'
    local checkpoint
    manifest=$(resolve_resume_manifest "$1") || return 2
    shift
    run_dir=${manifest%/*}
    case_dir=$run_dir
    if [[ ${run_dir%/*} == */raw ]]; then
        case_dir=${run_dir%/raw/*}
    elif [[ ${run_dir##*/} == software ]]; then
        case_dir=${run_dir%/*}
    fi
    lock_results "${case_dir%/*}" || exit 2
    checkpoint="$run_dir/.resume.json"
    check_root_path "$case_dir" && check_root_path "$run_dir" &&
        check_root_path "$manifest" && check_root_path "$checkpoint" ||
        die '관리자 소유의 검수 실행 파일을 지정하세요.'
    exec {run_lock}< "$run_dir"
    flock -xn "$run_lock" || die '이 검수 실행은 이미 진행 중입니다.'
    [[ $(jq -r '.stage' "$manifest") == awaiting_reboot ]] || die '재부팅 대기 상태에서만 재개할 수 있습니다.'
    if jq -e 'has("isolated_resume")' "$manifest" >/dev/null; then
        if [[ $invoking_mode == start ]]; then
            [[ $(mode=start resolve_resume_manifest) == "$manifest" ]] || die '재개할 검수 경로를 확인하세요.'
        fi
        isolated=1
        isolate_packages=1 skip_install=1 isolate_requested=0 factory_run=0
    elif (( ${isolate_packages:-0} )) || jq -e 'has("reboot_reasons")' "$manifest" >/dev/null; then
        die '격리 검수 재개 정보가 없습니다.'
    fi
    announce
    saved_boot=$(jq -er '.setup_boot_id | strings | select(length>0)' "$manifest") &&
        current_boot=$(boot_id) && [[ -n $current_boot ]] || die '재부팅 여부를 확인할 수 없습니다.'
    if [[ $saved_boot == "$current_boot" ]]; then
        printf '아직 재부팅하지 않았습니다. 재부팅 후 같은 검수 명령을 다시 실행하세요. %s\n' "$(jq -r '.reboot_reasons // ""' "$manifest")" >&2
        exit 3
    fi
    load_saved_options "$checkpoint"
    if (( isolated )); then
        [[ -z $requested_serial || $requested_serial == "$serial" ]] || die '요청한 S/N이 저장한 검수와 다릅니다.'
    else
        apply_resume_test_options "$@"
    fi
    validate_inspection_options
    normalize_inspection_paths
    if (( isolated )); then verify_isolated_resume; fi
    trap 'finish_package_tracking || :; publish_manycore_result || :' EXIT
    host=$(jq -r '.hostname' "$manifest")
    run_started_at=$(jq -er '.started_at' "$manifest")
    trap stop_run INT TERM
    if (( isolated )); then
        accelerators=$(detect_accelerators) || die '재부팅 후 가속기 감지 실패'
        if has_accelerator nvidia; then
            _host_driver_ready nvidia || die '재부팅 후 NVIDIA 드라이버가 준비되지 않았습니다.'
            _config_run apply persistence "$accelerators" || die '재부팅 후 NVIDIA 설정 확인 실패'
        fi
        printf '재부팅 및 장비 확인 완료 · 저장된 격리 검수 재개\n' >&2
    else
        disarm_resume
        finish_tt_firmware_prepare || { stage awaiting_reboot; return 2; }
    fi
    run_workflow
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    entry=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/../run-inspection.sh
    if [[ ${1:-} == resume || ${1:-} == run ]]; then exec bash "$entry" "$@"; fi
    exec bash "$entry" start "$@"
fi