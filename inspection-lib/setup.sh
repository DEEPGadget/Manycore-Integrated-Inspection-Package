#!/usr/bin/env bash
boot_id() { cat /proc/sys/kernel/random/boot_id; }

record_accelerators() {
    accelerators=$(detect_accelerators) || return
    update_manifest --arg found "$accelerators" '.accelerators = ($found | split("\n") | map(select(length>0)))'
}

save_options() {
    local -a flags=()
    if (( run_tests )); then flags+=(--run-tests); fi
    if (( installed )); then flags+=(--installed); fi
    if (( install_docker )); then flags+=(--install-docker); fi
    if (( ! install_cuda )); then flags+=(--no-cuda); elif (( ! install_nccl )); then flags+=(--no-nccl); fi
    jq -n --args '$ARGS.positional' -- \
        --case-id "$case_id" --serial "$serial" --os-context "$os_context" \
        --output "$output" --scratch "$scratch" --burnin "$burnin" --nccl "$nccl" --fio "$fio_bin" --fio-profile "$fio_profile" --rngd-tool-dir "$rngd_tool_dir" \
        --setup "$setup_script" --setup-workdir "$setup_workdir" --result-group "$result_group" --burn-seconds "$burn_seconds" \
        --memory-mib "$memory_mib" --gpus "$burn_gpus" \
        --gpu-temp-limit "$gpu_temp_limit" --cpu-temp-limit "$cpu_temp_limit" --dimm-temp-limit "$dimm_temp_limit" --idle-seconds "$idle_seconds" \
        --driver "$driver" --cuda "$cuda" --burning "$burning" --inspection-type "$inspection_type" --release-type "$release_type" \
        "${flags[@]}" > "$run_dir/.resume.json"
    chmod 600 -- "$run_dir/.resume.json"
}
service_name() {
    local directory=${case_dir:-$run_dir}
    printf 'manycore-%s.service\n' "${directory##*/}"
}
disarm_resume() {
    local name unit
    name=$(service_name)
    unit="/etc/systemd/system/$name"
    if [[ -f $unit ]]; then
        if systemctl disable "$name" >> "$run_dir/raw/reboot.log" 2>&1; then
            rm -f -- "$unit"
        fi
    fi
}
finish_tt_firmware_prepare() {
    if ! jq -e '.tt_firmware_prepare.status == "pending"' "$manifest" >/dev/null; then return 0; fi
    local log=raw/setup-tt-firmware.log
    if ! run_command_live 1800 "$run_dir/$log" "$run_dir/raw/setup-tt-firmware.stderr" \
        bash "$script_dir/setup/update-tt-firmware.sh" --upgrade-if-older --version 19.6.0; then
        cat "$run_dir/raw/setup-tt-firmware.stderr" >> "$run_dir/$log"
        write_result 00_prepare error "Tenstorrent 펌웨어 준비 실패 · 원본: $log" "$log"
        stage blocked
        return 2
    fi
    update_manifest '.tt_firmware_prepare.status = "completed"'
    write_result 00_prepare collected "설치 및 Tenstorrent 펌웨어 준비 완료 · 원본: $log" "$log"
}

prepare_tests() {
    local tool nvme_rc=0 nvme_selection_error=
    local -a missing=() required=()
    if (( ! run_tests )); then
        write_result "${prepare_item:-00_prepare}" collected '기본 수집 모드 · 부하 시험 생략'
        return 0
    fi
    if (( EUID != 0 )); then
        write_result "${prepare_item:-00_prepare}" error '부하 시험에는 관리자 권한이 필요합니다.'
        return 1
    fi
    if [[ $burning != cpu-only && ( $burning != off || ${isolate_packages:-0} != 1 ) ]] &&
        { [[ -z $accelerators ]] || grep -q '^unsupported:' <<< "$accelerators"; }; then
        write_result "${prepare_item:-00_prepare}" error '지원되는 가속기를 확인할 수 없습니다. PCI ID와 장착 상태를 확인하세요.'
        return 1
    fi
    if [[ $burning == gpu-only ]]; then
        if ! accel_any_present; then
            write_result "${prepare_item:-00_prepare}" error '해당 버닝 프로필에 필요한 가속기가 없습니다.'
            return 1
        fi
    fi
    if (( burn_cpu )); then
        required+=(sensors)
        # CPU·RAM 부하는 stress-ng를 쓰고, 없으면 stress로 돈다
        have stress-ng || required+=(stress)
    fi
    if [[ $burning != cpu-only ]] && has_accelerator nvidia; then
        if (( ! ${isolate_packages:-0} )); then required+=(nvidia-smi); fi
        if (( burn_gpu && ! burn_cpu )); then required+=(sensors); fi
    fi
    for tool in "${required[@]}"; do have "$tool" || missing+=("$tool"); done
    if (( ${#missing[@]} )); then
        write_result "${prepare_item:-00_prepare}" error "시험 도구 미설치: ${missing[*]}"
        return 1
    fi
    if (( burn_gpu && ${isolate_packages:-0} )); then
        local vendor
        while IFS= read -r vendor; do
            [[ -n $vendor && $vendor != nvidia ]] || continue
            if ! accel_call "$vendor" driver_ready; then
                unavailable_vendors[$vendor]="$vendor 드라이버 미준비"
            elif ! ensure_vendor_workload "$vendor"; then
                unavailable_vendors[$vendor]="$vendor 격리 번인 도구 준비 실패"
            fi
            if [[ -n ${unavailable_vendors[$vendor]:-} ]]; then
                dependency_failed=1
                printf '%s\n' "${unavailable_vendors[$vendor]}" >&2
            fi
        done < <(accel_present)
    fi
    if (( burn_gpu )) && has_accelerator furiosa-rngd && [[ -z ${unavailable_vendors[furiosa-rngd]:-} && -z $rngd_tool_dir ]]; then
        local cached_rngd
        if [[ -d $manycore_build_dir ]] && ! lock_rngd_build; then
            write_result "${prepare_item:-00_prepare}" error '다른 프로세스가 RNGD 빌드 또는 버닝을 진행 중입니다.'
            return 1
        fi
        if cached_rngd=$(rngd_cached_build); then rngd_tool_dir="$cached_rngd/rngd-tools"; fi
        if ! rngd_burn_ready && [[ $mode != collect ]]; then
            write_result "${prepare_item:-00_prepare}" error 'RNGD 버닝 빌드가 없습니다. 원본 raw/setup-furiosa-rngd-burn-tool.log를 확인하세요.'
            return 1
        fi
    fi
    if [[ $burning != cpu-only ]] && has_accelerator nvidia; then
        if (( isolate_packages )) && ! accel_call nvidia driver_ready; then
            gpu_burn_skip_reason='NVIDIA 드라이버 확인 실패 · 이 장치의 번인을 실행하지 않습니다.'
            dependency_failed=1
        elif ! prepare_nvidia_tests; then
            return 1
        fi
    fi
    if (( burn_cpu )) && ! prepare_memory_plan; then
        write_result "${prepare_item:-00_prepare}" error 'RAM 시험에 사용할 메모리 여유를 확인할 수 없습니다.'
        return 1
    fi
    nvme_burn=0
    if [[ $burning == full ]]; then
        select_nvme_burn_mounts || nvme_rc=$?
        if (( nvme_rc == 2 )); then
            write_result "${prepare_item:-00_prepare}" error "$nvme_selection_error"
            return 1
        fi
        if (( nvme_rc == 0 )); then
            if [[ -n $fio_bin ]]; then
                if [[ ! -f $fio_bin || ! -x $fio_bin ]]; then
                    write_result "${prepare_item:-00_prepare}" error "지정한 fio 실행 파일을 찾지 못했습니다. $fio_bin"
                    return 1
                fi
            elif ! have fio; then
                write_result "${prepare_item:-00_prepare}" error 'NVMe 버닝에 필요한 fio가 설치되어 있지 않습니다. 설치하거나 --fio FILE을 지정하세요.'
                return 1
            fi
            if [[ ! -r $(fio_profile_file) ]]; then
                write_result "${prepare_item:-00_prepare}" error "fio 프로필을 찾지 못했습니다. $(fio_profile_file)"
                return 1
            fi
            printf 'NVMe 부하 fio: %s · 프로필 %s\n' "${fio_bin:-$(command -v fio)}" "$(fio_profile_file)" >&2
            nvme_burn=1
        fi
    fi
    local ready_message="부하 시험 실행 도구 확인 완료 · ${accelerators//$'\n'/, }"
    if (( ${skip_install:-0} )); then ready_message="설치 생략 · $ready_message"; fi
    write_result "${prepare_item:-00_prepare}" collected "$ready_message"
}

prepare_nvidia_tests() {
    local detected
    local -a selected=()
    if ! detected=$(timeout -k 5 30 nvidia-smi -L 2>&1); then
        write_result "${prepare_item:-00_prepare}" error 'nvidia-smi에서 GPU를 조회할 수 없습니다.'
        return 1
    fi
    available_gpu_count=$(grep -c '^GPU [0-9]' <<< "$detected") || :
    if (( available_gpu_count == 0 )); then
        write_result "${prepare_item:-00_prepare}" error '검수에 사용할 NVIDIA GPU가 없습니다.'
        return 1
    fi
    selected_gpu_count=$available_gpu_count
    if [[ $burn_gpus != all ]]; then
        if ! burn_gpu_uuids=$(burn_gpu_mask "$detected"); then
            write_result "${prepare_item:-00_prepare}" error "GPU 버닝 대상이 없거나 중복됐습니다. --gpus $burn_gpus"
            return 1
        fi
        IFS=, read -ra selected <<< "$burn_gpus"
        selected_gpu_count=${#selected[@]}
    fi
    if [[ $inspection_type == software ]] && (( ! install_nccl )) && [[ -z $nccl ]]; then
        printf 'NCCL 미설치 옵션(--no-cuda/--no-nccl) · NCCL 시험을 생략합니다.\n' >&2
    elif [[ $inspection_type == software ]] && (( ! burn_phase_only && selected_gpu_count >= 2 )); then
        if [[ -z $nccl ]] || is_managed_nccl "$nccl"; then
            nccl=$(find_cached_nccl) || nccl=
            if [[ -z $nccl ]] && (( isolate_packages && install_nccl )); then
                if ! ensure_isolated_nccl_tests; then
                    dependency_failed=1; nccl=
                    printf '격리 NCCL 준비 실패 · 다른 부하는 계속합니다.\n' >&2
                fi
            fi
        fi
        if [[ ! -x $nccl && $release_type != add && $release_type != rma ]] && (( ! ${isolate_packages:-0} )); then
            write_result "${prepare_item:-00_prepare}" error "NCCL 실행 파일 확인 필요 · ${nccl:-CUDA와 NCCL 패키지·빌드 로그를 확인하거나 --nccl FILE을 지정하세요.}"
            return 1
        fi
    fi
    (( burn_gpu )) || return 0
    if (( ${isolate_packages:-0} )) && [[ -z $burnin ]]; then
        if ! ensure_vendor_workload nvidia; then
            gpu_burn_skip_reason='NVIDIA 번인 의존성 준비 실패 · 다른 부하는 계속합니다.'
            dependency_failed=1
        fi
        if [[ -n $gpu_burn_skip_reason ]]; then
            printf '%s\n' "$gpu_burn_skip_reason" >&2
        else
            printf 'NVIDIA 버닝 실행기: %s\n' "$gadget_dir/gadget_burn" >&2
        fi
        return 0
    fi
    if (( ! install_cuda )) && [[ -z $burnin ]] && [[ ! -x $(cuda_path)/bin/nvcc ]]; then
        # gadget-burn은 nvcc로 빌드한다. CUDA를 깔지 않았으면 NVIDIA 버닝만 건너뛰고 CPU·RAM·다른 가속기는 그대로 돈다.
        gpu_burn_skip_reason='CUDA 미설치 옵션(--no-cuda) · nvcc가 없어 NVIDIA GPU 버닝 생략'
        printf '%s\n' "$gpu_burn_skip_reason" >&2
        return 0
    fi
    if [[ -n $burnin ]]; then
        if [[ ! -f $burnin || ! -x $burnin ]]; then
            write_result "${prepare_item:-00_prepare}" error "GPU 버닝 실행 파일을 찾지 못했습니다. $burnin"
            return 1
        fi
        if (( ! burn_cpu )) && ! grep -Fq -- '--no-cpu' "$burnin"; then
            write_result "${prepare_item:-00_prepare}" error 'GPU 단독 실행에는 --no-cpu를 지원하는 버닝 스크립트가 필요합니다.'
            return 1
        fi
    fi
    if (( ! isolate_packages )) && [[ -z $burnin ]]; then
        gadget_dir=${BURN_DIR:-$setup_workdir/projects/gadget-burn}
        [[ -x $gadget_dir/gadget_burn ]] || { write_result "${prepare_item:-00_prepare}" error '기존 gadget_burn 실행 파일을 확인하세요.'; return 1; }
    fi
    printf 'NVIDIA 버닝 실행기: %s\n' "${burnin:-"$gadget_dir/gadget_burn"}" >&2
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
    source "$(dirname -- "${BASH_SOURCE[0]}")/steps.sh"
    run_step_entry "${BASH_SOURCE[0]}" prepare "$@"
fi
