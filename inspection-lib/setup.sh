#!/usr/bin/env bash
boot_id() { cat /proc/sys/kernel/random/boot_id; }

record_accelerators() {
    accelerators=$(detect_accelerators) || { accelerators=; return 1; }
    if ! update_manifest --arg found "$accelerators" '.accelerators = ($found | split("\n") | map(select(length>0)))'; then
        stage blocked || :
        die '가속기 감지 결과를 저장할 수 없습니다.'
    fi
}

save_options() {
    local -a flags=()
    if (( run_tests )); then flags+=(--run-tests); fi
    if (( ! install_cuda )); then flags+=(--no-cuda); elif (( ! install_nccl )); then flags+=(--no-nccl); fi
    jq -n --args '$ARGS.positional' -- \
        --case-id "$case_id" --serial "$serial" --os-context "$os_context" \
        --output "$output" --scratch "$scratch" --burnin "$burnin" --nccl "$nccl" --fio "$fio_bin" --fio-profile "$fio_profile" \
        --setup-workdir "$setup_workdir" --result-group "$result_group" --burn-seconds "$burn_seconds" \
        --memory-mib "$memory_mib" --gpus "$burn_gpus" \
        --gpu-temp-limit "$gpu_temp_limit" --cpu-temp-limit "$cpu_temp_limit" --dimm-temp-limit "$dimm_temp_limit" --idle-seconds "$idle_seconds" \
        --burning "$burning" --inspection-type "$inspection_type" --release-type "$release_type" \
        "${flags[@]}" > "$run_dir/.resume.json" || return 2
    chmod 600 -- "$run_dir/.resume.json"
}

# Only requested workloads can make an inspection fail its preflight.
# A failed accelerator or NCCL build must not suppress independent loads.
prepare_tests() {
    local vendor reason nvme_rc=0 nvme_selection_error= message= status=collected
    local -a missing=()
    if (( ! run_tests )) || [[ $burning == off && -n $nccl_skip_reason ]]; then
        write_result 00_prepare collected '수집 전용 · 부하 및 NCCL 시험 생략'
        return
    fi
    if (( EUID != 0 )); then
        write_result 00_prepare error '부하 시험에는 관리자 권한이 필요합니다.'
        return 1
    fi
    if (( burn_gpu )) && ! accel_any_present; then
        write_result 00_prepare error '해당 버닝 프로필을 지원하는 가속기가 없습니다.'
        return 1
    fi
    if (( burn_cpu || burn_gpu )); then have sensors || missing+=(sensors); fi
    if (( burn_cpu )); then have stress-ng || have stress || missing+=(stress-ng); fi
    if (( ${#missing[@]} )); then
        write_result 00_prepare error "시험 도구 미설치: ${missing[*]}"
        return 1
    fi
    if (( burn_cpu )) && ! prepare_memory_plan; then
        write_result 00_prepare error 'RAM 시험에 사용할 메모리 여유를 확인할 수 없습니다.'
        return 1
    fi
    if (( plan_nvme )); then
        select_nvme_burn_mounts || nvme_rc=$?
        case $nvme_rc in
            0)
                if [[ -z $fio_bin ]] && ! have fio; then
                    write_result 00_prepare error 'NVMe 시험에 필요한 fio가 없습니다.'
                    return 1
                fi
                printf 'NVMe 부하 fio: %s · 프로필 %s\n' "${fio_bin:-$(command -v fio)}" "$(fio_profile_file)" >&2
                nvme_burn=1 ;;
            1) printf '시험 가능한 NVMe 대상 없음 · 디스크 부하 생략\n' >&2 ;;
            *) write_result 00_prepare error "${nvme_selection_error:-NVMe 대상 조회 실패}"; return 1 ;;
        esac
    fi
    if (( burn_gpu )) || [[ -z $nccl_skip_reason ]]; then
        if has_accelerator nvidia; then
            prepare_nvidia_tests || return 1
        elif [[ -z $nccl_skip_reason ]]; then
            nccl_unavailable 'NVIDIA NCCL 시험 대상 없음'
        fi
    fi
    if (( burn_gpu )); then
        while IFS= read -r vendor; do
            [[ -n $vendor && $vendor != nvidia ]] || continue
            if ! _host_driver_ready "$vendor"; then
                reason="$vendor 드라이버 미준비"
            elif ! prepare_npu_test "$vendor"; then
                reason="$vendor 번인 도구 준비 실패"
            else
                burn_npus+=("$vendor")
                continue
            fi
            accel_skip_notes+="${accel_skip_notes:+$'\n'}$reason"
        done < <(accel_present)
        while IFS= read -r vendor; do
            [[ $vendor == unsupported:* ]] || continue
            accel_skip_notes+="${accel_skip_notes:+$'\n'}미지원 가속기: ${vendor#*:}"
        done <<< "$accelerators"
    fi
    if [[ -n $accel_skip_notes || -n $nccl_error ]]; then
        status=error
        message="일부 시험 준비 실패 · 가능한 시험만 진행${accel_skip_notes:+$'\n'$accel_skip_notes}${nccl_error:+$'\n'$nccl_error}"
        printf '%s\n' "$message" >&2
    else
        message="시험 도구 확인 완료 · ${accelerators//$'\n'/, }"
    fi
    write_result 00_prepare "$status" "$message"
}

prepare_npu_test() {
    local vendor=$1
    if [[ $vendor == furiosa-rngd && -d $manycore_build_dir ]] && ! lock_rngd_build; then
        printf '다른 프로세스가 RNGD 빌드 또는 버닝을 진행 중입니다.\n' >&2
        return 1
    fi
    if (( isolate_packages )); then
        ensure_vendor_workload "$vendor"
    elif [[ $vendor == furiosa-rngd ]]; then
        rngd_tool_dir=$(existing_rngd_tool_dir)
    else
        isolated_tt_burnin=$(existing_tt_executable)
    fi
}

# An automatic communication test is conditional on at least two GPUs. An
# explicit nccl request with no eligible target is an error, not a silent skip.
nccl_unavailable() {
    if [[ $mode == nccl || -n $nccl ]]; then nccl_error=$1; else nccl_skip_reason=$1; fi
}

prepare_nvidia_tests() {
    local detected
    local -a selected=()
    if ! detected=$(accel_nvidia_devices) ||
       ! available_gpu_count=$(grep -c '^GPU [0-9]' <<< "$detected"); then
        if (( burn_gpu )); then accel_skip_notes='NVIDIA 드라이버 또는 GPU 조회 실패'; fi
        if [[ -z $nccl_skip_reason ]]; then nccl_error='NCCL 대상 GPU 조회 실패'; fi
        return 0
    fi
    selected_gpu_count=$available_gpu_count
    if [[ $burn_gpus != all ]]; then
        if ! burn_gpu_uuids=$(burn_gpu_mask "$detected"); then
            write_result 00_prepare error "GPU 시험 대상을 확인하세요. --gpus $burn_gpus"
            return 1
        fi
        IFS=, read -ra selected <<< "$burn_gpus"
        selected_gpu_count=${#selected[@]}
    fi
    if [[ -z $nccl_skip_reason ]]; then
        if (( selected_gpu_count < 2 )); then
            nccl_unavailable "NCCL 시험에는 GPU 2개 이상 필요 · 선택 ${selected_gpu_count}개"
        elif [[ -z $nccl ]]; then
            if ! nccl=$(existing_nccl_executable); then
                nccl=
                if (( ! isolate_packages || ! install_nccl )) || ! ensure_isolated_nccl_tests; then
                    nccl_error='NCCL 실행 파일 미준비 · install nccl-tests 또는 --nccl FILE 확인'
                fi
            fi
        fi
    fi
    if (( burn_gpu )); then
        if [[ -n $burnin ]]; then
            burn_nvidia=1
        elif (( isolate_packages )) && ensure_vendor_workload nvidia; then
            burn_nvidia=1
        elif (( ! isolate_packages )) && gadget_dir=$(existing_gadget_dir); then
            burn_nvidia=1
        else
            accel_skip_notes='NVIDIA 번인 실행기 준비 실패'
        fi
        if (( burn_nvidia )); then printf 'NVIDIA 버닝 실행기: %s\n' "${burnin:-$gadget_dir/gadget_burn}" >&2; fi
    fi
}

# Numeric selectors require a live mapping before a host-changing operation.
# Never guess a GPU ordinal from PCI enumeration alone.
requested_gpu_uuids() {
    local burn_gpus=$1 devices
    if ! devices=$(accel_nvidia_devices) || ! burn_gpu_mask "$devices"; then
        printf 'NVIDIA GPU 번호를 검증할 수 없습니다: %s. 드라이버와 장치 목록을 확인하세요.\n' "$burn_gpus" >&2
        return 2
    fi
}

burn_gpu_mask() {
    awk -v requested="$burn_gpus" '
      /^GPU [0-9]+: / && match($0, /\(UUID: GPU-[0-9a-fA-F-]+\)/) {
        id=$2; sub(/:$/, "", id)
        gpu[id]=substr($0,RSTART+7,RLENGTH-8)
      }
      END {
        n=split(requested, ids, ",")
        for (i=1; i<=n; i++) {
          id=ids[i]
          if (!(id in gpu) || seen[id]++) exit 1
          mask=mask (i==1 ? "" : ",") gpu[id]
        }
        print mask
      }' <<< "$1"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    exec bash "$(dirname -- "${BASH_SOURCE[0]}")/../run-inspection.sh" install burnin "$@"
fi
