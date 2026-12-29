#!/usr/bin/env bash

finish_inspection() {
    local rc=$?
    if ! publish_manycore_result; then
        printf '검수 결과 권한을 확인하세요: %s\n' "$run_dir" >&2
        if (( rc == 0 )); then exit 2; fi
    fi
}

publish_for_review() {
    stage exporting || return 2
    if ! publish_inspection_outputs "${1:-ready_for_review}"; then
        printf '검수 자료 생성 실패 · 원본 결과 %s\n' "$run_dir" >&2
        stage export_failed
        return 2
    fi
}

workflow_machine_id() { cat /etc/machine-id; }

# PCI identity works without a driver. Explicit GPU indices must also match by UUID.
workflow_identity() {
    local machine dmi platform pci signature root_id selected=
    if [[ $burn_gpus != all ]]; then selected=$(requested_gpu_uuids "$burn_gpus") || return 2; fi
    machine=$(workflow_machine_id) && [[ -n $machine ]] || return 2
    dmi=$(read_serial) && [[ -n $dmi ]] || return 2
    platform=$(platform_detect isolated) && [[ -n $platform ]] || return 2
    [[ -n ${isolated_work:-} && -d $isolated_work/root ]] &&
        check_root_path "$isolated_work" && check_root_path "$isolated_work/root" || return 2
    root_id=$(stat -c '%i:%W' -- "$isolated_work/root") || return 2
    pci=$(accel_pci_ids) || return 2
    signature=$(awk '$3 ~ /^(10de|1e52|1ed2):/ {print $1,$2,$3}' <<< "$pci" | LC_ALL=C sort) || return 2
    jq -cn --arg machine "$machine" --arg sn "$serial" --arg dmi "$dmi" --arg platform "$platform" \
        --arg pci "$signature" --arg work "$isolated_work" --arg root "$root_id" --arg selected "$selected" \
        '{machine_id:$machine,serial:$sn,system_serial:$dmi,platform:$platform,
          accelerator_signature:$pci,isolated_work:$work,root_id:$root}
          + (if $selected=="" then {} else {selected_gpu_uuids:$selected} end)'
}

# Compare normalized values, not CLI spelling/order. The generated case ID
# changes on every invocation; only an explicitly requested ID must match.
factory_options() {
    local -a io=()
    if (( plan_nvme )); then
        [[ -n $fio_profile_digest ]] || return 2
        io+=("$fio_profile_digest")
    fi
    jq -cn --args '$ARGS.positional' -- \
        "$serial" "$os_context" "$output" "$scratch" "$result_group" "$setup_workdir" \
        "$inspection_type" "$release_type" "$burning" "$burn_seconds" "$memory_mib" "$burn_gpus" \
        "$gpu_temp_limit" "$cpu_temp_limit" "$dimm_temp_limit" "$idle_seconds" \
        "$burnin" "$nccl" "$fio_bin" "${fio_profile:-heat}" "$install_cuda" "$install_nccl" "$run_tests" "${io[@]}"
}

factory_options_match() {
    local options
    options=$(factory_options) && jq -e --argjson options "$options" '.factory_options==$options' "$manifest" >/dev/null
}

prepare_new_workflow() {
    local rc=0 identity boot options
    stage factory_prepare || return 2
    if ! identity=$(workflow_identity) || ! boot=$(boot_id) || [[ -z $boot || $serial == unknown ]]; then
        write_result 00_prepare error '장비 S/N, 선택 GPU, 부팅 ID 또는 격리 환경 확인 실패 · 신규 준비 중단'
        stage blocked
        return 2
    fi
    options=$(factory_options) || return 2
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
        --argjson options "$options" '.factory_options=$options | .setup_boot_id=$boot | .reboot_reasons=$reason | .isolated_resume=$identity | .stage="awaiting_reboot"' || return 2
    jq -e '.stage=="awaiting_reboot" and .isolated_resume!=null' "$manifest" >/dev/null || return 2
    printf '[awaiting_reboot]\n' >&2
    printf '수동 재부팅 필요 · %s\n재부팅한 뒤 같은 검수 명령 또는 다음 명령을 실행하세요.\nsudo bash %q resume %q\n' \
        "$reboot_reasons" "$script_dir/run-inspection.sh" "$manifest" >&2
    return 3
}

# Record only applicable tests. An explicit request that cannot run must not
# be confused with an intentional omission or an absent optional target.
record_test_plan() {
    local -a required=()
    if (( burn_cpu || burn_gpu )); then required+=(25_burnin); fi
    if (( burn_cpu )); then required+=(26_memory_test); fi
    if (( nvme_burn )); then required+=(27_disk_test); fi
    if [[ -z $nccl_skip_reason ]]; then required+=(28_nccl); fi
    update_manifest --arg ids "${required[*]}" '.required_tests=($ids|split(" ")) | .items["25_burnin"].started=false'
}

inspection_failed_tests() {
    jq -er '.items as $items | ["00_prepare", .required_tests[]] |
        map(select($items[.].status != "collected" or $items[.].cancelled == true)) |
        join(", ")' "$manifest" || printf '시험 결과 확인 실패'
}

# Even a non-workload inspection may inventory the devices. Do not turn a
# missing PCI listing into permission for host changes or accelerator tests.
inspect_targets() {
    if [[ $mode == resume ]]; then return 0; fi
    if ! record_accelerators; then
        if allow_host_changes || (( burn_gpu )) || [[ -z $nccl_skip_reason ]]; then
            write_result 00_prepare error 'lspci로 가속기를 식별할 수 없습니다.'
            return 1
        fi
        printf '가속기 감지 실패 · 가속기 부하 없이 계속합니다.\n' >&2
    fi
    if [[ $burn_gpus != all || -n $burnin ]] && ! has_accelerator nvidia; then
        write_result 00_prepare error '--gpus 번호와 --burnin은 NVIDIA 장치에서만 사용할 수 있습니다.'
        return 1
    fi
}

run_workflow() {
    local ready=1 item isolated=${isolate_packages:-0} failed=
    if (( isolated )); then printf '장비 S/N %s · 가속기 확인 · 격리 환경 %s\n' "$serial" "$isolated_work" >&2; fi
    update_manifest --arg burning "$burning" --arg gpus "$burn_gpus" --arg release "$release_type" \
        '.burning = $burning | .burn_gpus = $gpus | .release_type = $release'
    if inspect_targets; then
        if allow_host_changes; then
            prepare_new_workflow || return
        fi
        if (( isolated )); then stage test_prepare; fi
        prepare_tests || ready=0
    else
        ready=0
    fi
    if (( isolated )); then
        if (( ! ready )); then printf '시험 준비 실패 · 00_prepare.log 확인 · 부하 생략\n' >&2
        elif [[ -n $accel_skip_notes || -n $nccl_error ]]; then printf '일부 시험 준비 실패 · 00_prepare.log 확인\n' >&2
        else printf '시험 준비 확인 완료\n' >&2; fi
        printf '하드웨어·시스템 설정 수집\n' >&2
    fi
    collect_inventory
    if (( ready )); then record_test_plan || return 2; fi
    stage tests
    if (( ready && run_tests )); then
        if (( isolated )); then printf '시험 실행 · 부하 %s · GPU %s\n' "$burning" "$burn_gpus" >&2; fi
        run_stress_tests
        failed=$(inspection_failed_tests)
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
        collect_diagnostics
    else
        for item in 29_raid_events 30_dmesg 31_sel 32_log_bundle; do
            write_result "$item" not_collected "소프트웨어 검수에서 수집"
        done
    fi
    update_manifest --arg at "$(timestamp)" '.finished_at = $at'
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
    if [[ $mode != resume ]]; then cases=("$(result_directory)"); else cases=("$base"/inspection_*); fi
    for directory in "${cases[@]}"; do
        for file in "$directory"/raw/[0-9]*T*/manifest.json; do
            [[ -e $file || -L $file ]] || continue
            [[ -e ${file%/*}/.resume.json || -L ${file%/*}/.resume.json ]] || continue
            protected_run "$file" || die "검수 재개 경로의 소유권과 권한을 확인하세요. $file"
            # Ordinary archives survive clean. Only a possible checkpoint needs
            # a reader before a fresh run may provision or repair its tools.
            have jq || platform_use_existing || die '이전 실행 조회에 필요한 격리 환경이나 jq를 확인하세요.'
            candidate=$(jq -r '.stage=="awaiting_reboot" and has("isolated_resume")' "$file") ||
                die "재개 상태를 읽을 수 없습니다. $file"
            [[ $candidate == true ]] || continue
            [[ -z $selected ]] || die '재부팅 대기 검수가 여러 건입니다. resume에 manifest.json 경로를 지정하세요.'
            selected=$file
        done
    done
    if [[ -z $selected ]]; then
        if [[ $mode != resume ]]; then return 1; fi
        die '재부팅 대기 중인 격리 검수가 없습니다. manifest.json 경로를 확인하세요.'
    fi
    printf '%s\n' "$selected"
}

verify_isolated_resume() {
    local identity
    [[ $release_type == new && $inspection_type == software && $case_dir == "$(result_directory)" &&
        -f $case_dir/.serial ]] && check_root_path "$case_dir/.serial" && [[ $(<"$case_dir/.serial") == "$serial" ]] ||
        die '저장한 검수 구분, 경로 또는 S/N이 다릅니다.'
    identity=$(workflow_identity) && accelerators=$(detect_accelerators) &&
        jq -e --argjson identity "$identity" --arg detected "$accelerators" --arg id "$case_id" '
            .inspection_type=="software" and .release_type=="new" and .case_id==$id and
            .serial==$identity.serial and .isolated_resume==$identity and
            .accelerators==($detected|split("\n")|map(select(length>0)))' "$manifest" >/dev/null ||
        die '장비 ID, S/N, 가속기 또는 격리 환경이 저장한 검수와 다릅니다.'
}

resume() {
    local saved_boot current_boot vendor unavailable=
    (( EUID == 0 )) || die '검수 재개에는 관리자 권한이 필요합니다.'
    if grep -Eq '/manycore-inspection_[^/[:space:]]+\.service(/|$)' /proc/self/cgroup; then
        die '서버에 접속해 같은 검수 명령을 직접 다시 실행하세요.'
    fi
    local checkpoint
    manifest=$(resolve_resume_manifest "$@") || return 2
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
    jq -e '.stage=="awaiting_reboot" and .inspection_type=="software" and .release_type=="new" and
        (.isolated_resume|type=="object") and (.factory_options|type=="array")' "$manifest" >/dev/null ||
        die '신규 소프트웨어 격리 검수의 재부팅 대기 기록이 필요합니다.'
    if [[ $mode != resume ]]; then
        allow_host_changes && [[ $(resolve_resume_manifest) == "$manifest" ]] ||
            die '신규 소프트웨어 run으로만 자동 재개할 수 있습니다.'
        if (( case_id_explicit )); then
            [[ $case_id == "$(jq -r '.case_id' "$manifest")" ]] || die '저장된 검수 ID가 다릅니다.'
        fi
        factory_options_match ||
            die '저장된 검수 옵션과 다릅니다. 기존 옵션으로 재개하려면 resume을 사용하세요.'
    fi
    local mode=resume
    announce
    saved_boot=$(jq -er '.setup_boot_id | strings | select(length>0)' "$manifest") &&
        current_boot=$(boot_id) && [[ -n $current_boot ]] || die '재부팅 여부를 확인할 수 없습니다.'
    if [[ $saved_boot == "$current_boot" ]]; then
        printf '아직 재부팅하지 않았습니다. 재부팅 후 같은 검수 명령을 다시 실행하세요. %s\n' "$(jq -r '.reboot_reasons // ""' "$manifest")" >&2
        exit 3
    fi
    install_cuda=1 install_nccl=1 run_tests=0
    load_saved_options "$checkpoint"
    validate_inspection_options
    normalize_inspection_paths
    factory_options_match ||
        die '저장된 검수 옵션이 재부팅 대기 기록과 다릅니다.'
    platform_use_existing "$burning" || die '저장된 부하에 필요한 격리 도구를 확인하세요.'
    verify_isolated_resume
    _config_grub_ready || die '재부팅 후 커널 설정(iommu=pt pcie_aspm=off)을 확인하세요.'
    while IFS= read -r vendor; do
        [[ -n $vendor ]] || continue
        _host_driver_ready "$vendor" || unavailable+="${unavailable:+, }$vendor"
    done <<< "$accelerators"
    [[ -z $unavailable ]] || die "재부팅 후 드라이버 미준비: $unavailable"
    if has_accelerator nvidia; then
        _config_run apply persistence "$accelerators" || die '재부팅 후 NVIDIA 설정 확인 실패'
    fi
    trap finish_inspection EXIT
    host=$(jq -r '.hostname' "$manifest")
    run_started_at=$(jq -er '.started_at' "$manifest")
    trap stop_run INT TERM
    printf '재부팅 및 장비 확인 완료 · 저장된 격리 검수 재개\n' >&2
    run_workflow
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    entry=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/../run-inspection.sh
    if [[ ${1:-} == resume || ${1:-} == run ]]; then exec bash "$entry" "$@"; fi
    exec bash "$entry" start "$@"
fi