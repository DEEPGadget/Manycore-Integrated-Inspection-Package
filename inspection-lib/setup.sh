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
host_setup_fingerprint() {
    local detected
    detected=$(detect_accelerators) || return
    printf '%s\n' "$setup_workdir" "$(uname -r)" "$detected" "gadgetini=$install_gadgetini" "docker=$install_docker" \
        "cuda=$install_cuda" "nccl=$install_nccl"
    sha256sum -- "$setup_script" /etc/os-release
}

reuse_host_setup() {
    local state=$1 fingerprint=$2 recorded_cuda needs_reboot
    check_root_path "$state" || return 1
    jq -e --arg fingerprint "$fingerprint" --arg driver "$driver" --arg cuda "$cuda" '
        .fingerprint==$fingerprint and
        ($driver=="" or .driver==$driver or ($driver=="latest" and .driver=="")) and
        ($cuda=="" or .requested_cuda==$cuda or .cuda==$cuda) and
        (.reboot_required==0 or .reboot_required==1)
    ' "$state" >/dev/null || return 1
    recorded_cuda=$(jq -r '.cuda' "$state") || return
    if [[ -n $recorded_cuda && ! -x /usr/local/cuda-$recorded_cuda/bin/nvcc ]]; then return 1; fi
    needs_reboot=$(jq -r --arg boot "$(boot_id)" '
        if .boot_id==$boot then .reboot_required else 0 end
    ' "$state") || return
    printf '기존 서버 설치 및 설정 재사용\n' | tee "$run_dir/raw/setup.log" >&2
    if [[ -n $recorded_cuda ]]; then
        printf 'INSPECTION_CUDA_VERSION=%s\n' "$recorded_cuda" >> "$run_dir/raw/setup.log"
    fi
    printf 'INSPECTION_REBOOT_REQUIRED=%s\n' "$needs_reboot" >> "$run_dir/raw/setup.log"
}

save_host_setup() (
    local state=$1 fingerprint recorded_cuda needed pending
    fingerprint=$(host_setup_fingerprint) || return
    recorded_cuda=$(sed -nE 's/^INSPECTION_CUDA_VERSION=([0-9]+\.[0-9]+)$/\1/p' "$run_dir/raw/setup.log" | tail -n 1)
    needed=$(sed -nE 's/^INSPECTION_REBOOT_REQUIRED=([01])$/\1/p' "$run_dir/raw/setup.log" | tail -n 1)
    [[ $needed =~ ^[01]$ ]] || return 1
    pending=$(mktemp -- "${state%/*}/.setup.XXXXXXXX") || return
    trap 'rm -f -- "$pending"' EXIT
    jq -n --arg fingerprint "$fingerprint" --arg driver "$driver" --arg requested_cuda "$cuda" \
        --arg cuda "$recorded_cuda" --arg boot "$(boot_id)" --argjson reboot "$needed" '
        {fingerprint:$fingerprint,driver:$driver,requested_cuda:$requested_cuda,cuda:$cuda,
         boot_id:$boot,reboot_required:$reboot}
    ' > "$pending" && mv -fT -- "$pending" "$state"
)

run_host_setup() {
    local rc=0
    run_command_live 7200 "$run_dir/raw/setup.log" "$run_dir/raw/setup.stderr.log" \
        env "MANYCORE_INSTALL_GADGETINI=$install_gadgetini" GIT_TERMINAL_PROMPT=0 MANYCORE_DEFER_RNGD_BUILD=1 MANYCORE_PACKAGE_TRACKING=1 "MANYCORE_SETUP_WORKDIR=$setup_workdir" \
        bash -c 'cd -- "$1" || exit; shift; exec "$@"' bash "$setup_workdir" "$@" || rc=$?
    cat "$run_dir/raw/setup.stderr.log" >> "$run_dir/raw/setup.log" || return
    return "$rc"
}

prepare_host_setup() {
    local origin state_dir state setup_lock fingerprint rc=0 install_gadgetini=1
    if [[ $mode == step ]]; then
        install_gadgetini=0
        if [[ ${serial^^} == DG[5-9]* ]]; then install_gadgetini=1; fi
    fi
    if [[ $setup_script != "$script_dir/setup/setup-inspection.sh" ]] || ! origin=$(package_origin_dir); then
        run_host_setup "$@"
        return
    fi
    state_dir="$manycore_build_dir/setup-state"
    ensure_manycore_dir "$state_dir" || return
    state="$state_dir/${origin##*/}.json"
    exec {setup_lock}< "$state_dir" || return
    if ! flock -x "$setup_lock"; then
        exec {setup_lock}<&-
        return 1
    fi
    if [[ $mode == start ]] && fingerprint=$(host_setup_fingerprint) && reuse_host_setup "$state" "$fingerprint"; then
        exec {setup_lock}<&-
        return 0
    fi
    if rm -f -- "$state" && run_host_setup "$@"; then
        save_host_setup "$state" || printf '서버 설치 상태를 저장할 수 없습니다.\n' >&2
    else
        rc=$?
    fi
    exec {setup_lock}<&-
    return "$rc"
}

# 감지된 가속기마다 어댑터의 버닝 도구(RNGD rngd-burn, TT-Burnin 등)를 준비한다.
# NVIDIA는 CUDA가 버닝 도구이며 --no-cuda면 건너뛴다 (GPU 버닝도 생략됨).
prepare_accelerator_burn_tools() {
    local item=$1 vendor label log
    while IFS= read -r vendor; do
        [[ -n $vendor ]] || continue
        if [[ $vendor == nvidia ]] && (( ! install_cuda )); then continue; fi
        if accel_call "$vendor" burn_tool_ready; then continue; fi
        label=$(accel_call "$vendor" label)
        log=raw/setup-$vendor-burn-tool.log
        if ! run_command_live 7200 "$run_dir/$log" "$run_dir/$log.stderr" \
            bash "$script_dir/inspection-lib/accel/call.sh" "$vendor" prepare_burn_tool; then
            cat "$run_dir/$log.stderr" >> "$run_dir/$log"
            write_result "$item" error "$label 버닝 도구 준비 실패 · 원본: $log" "$log"
            return 2
        fi
        cat "$run_dir/$log.stderr" >> "$run_dir/$log"
        rm -f -- "$run_dir/$log.stderr"
    done < <(accel_present)
    if has_accelerator furiosa-rngd && rngd_cached_build >/dev/null; then rngd_tool_dir=$(rngd_cached_build)/rngd-tools; fi
}

install_workflow() {
    local rc=0 installed_cuda
    local -a argv=(bash "$setup_script" --no-reboot)
    if (( install_docker )); then argv+=(--install-docker); fi
    if (( ! install_cuda )); then argv+=(--no-cuda); elif (( ! install_nccl )); then argv+=(--no-nccl); fi
    if [[ -n $driver || -n $cuda ]]; then argv+=("${driver:-latest}"); fi
    [[ -z $cuda ]] || argv+=("$cuda")
    begin_package_tracking || printf '검수 설치 전 패키지 목록을 기록할 수 없습니다.\n' >&2
    stage installing
    prepare_host_setup "${argv[@]}" || rc=$?
    if (( rc )); then
        write_result 00_prepare error "설치 종료 코드 $rc · 원본: raw/setup.log" raw/setup.log
        stage blocked
        return 2
    fi
    setup_needs_reboot=1
    if grep -Fxq 'INSPECTION_REBOOT_REQUIRED=0' "$run_dir/raw/setup.log"; then setup_needs_reboot=0; fi
    if [[ -z $cuda ]]; then
        installed_cuda=$(sed -nE 's/^INSPECTION_CUDA_VERSION=([0-9]+\.[0-9]+)$/\1/p' "$run_dir/raw/setup.log" | tail -n 1)
        cuda=$installed_cuda
    fi
    if ! record_accelerators; then
        write_result 00_prepare error 'lspci로 가속기를 식별할 수 없습니다.'
        stage blocked
        return 2
    fi
    if [[ $burning != cpu-only ]] && { [[ -z $accelerators ]] || grep -q '^unsupported:' <<< "$accelerators"; }; then
        write_result 00_prepare error '지원되는 PCI 가속기를 확인할 수 없어 재부팅 전 검수를 중단했습니다.' raw/setup.log
        stage blocked
        return 2
    fi
    if [[ $inspection_type == software && $burning != cpu-only && ( $burn_gpus == all || $burn_gpus == *,* ) ]] &&
        (( install_nccl && ! burn_phase_only )) && has_accelerator nvidia && { [[ -z $nccl ]] || is_managed_nccl "$nccl"; }; then
        if ! provision_nccl; then
            write_result 00_prepare error 'NCCL 준비 실패 · 원본: raw/setup-nccl.log' raw/setup-nccl.log
            stage blocked
            return 2
        fi
    fi
    if (( burn_gpu )) && ! prepare_accelerator_burn_tools "${prepare_item:-00_prepare}"; then
        stage blocked
        return 2
    fi
    finish_package_tracking || :
    installed=1
    save_options
    if [[ $mode == step ]] && has_accelerator tenstorrent; then
        update_manifest '.tt_firmware_prepare = {status:"pending",target:"19.6.0",log:"raw/setup-tt-firmware.log"}'
    fi
    if (( ! setup_needs_reboot )); then
        update_manifest '.setup_boot_id = null'
        write_result 00_prepare collected '설치 완료 · 재부팅 필요 없음' raw/setup.log
        printf '설치 완료 · 재부팅 필요 없음\n' >&2
        return 0
    fi
    update_manifest --arg boot "$(boot_id)" '.setup_boot_id = $boot'
    write_result 00_prepare reboot_required '설치 완료 · 서버를 재부팅한 뒤 같은 검수 명령을 다시 실행하세요.' raw/setup.log
    stage awaiting_reboot
    printf '설치 완료. 서버를 재부팅한 뒤 같은 검수 명령을 다시 실행하면 이어서 진행합니다.\n' >&2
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
        required+=(nvidia-smi)
        if (( burn_gpu && ! burn_cpu )); then required+=(sensors); fi
    fi
    for tool in "${required[@]}"; do have "$tool" || missing+=("$tool"); done
    if (( ${#missing[@]} )); then
        write_result "${prepare_item:-00_prepare}" error "시험 도구 미설치: ${missing[*]}"
        return 1
    fi
    # 버닝 도구가 없으면 어댑터로 준비한다 (설치를 건너뛴 검수·초기검수 포함). collect는 설치하지 않는다.
    if (( burn_gpu && ${isolate_packages:-0} )); then
        local vendor
        while IFS= read -r vendor; do
            [[ -n $vendor && $vendor != nvidia ]] || continue
            if ! accel_call "$vendor" driver_ready || ! accel_call "$vendor" burn_tool_ready; then
                write_result "${prepare_item:-00_prepare}" error "격리 모드: $vendor 호스트 드라이버 또는 준비된 버닝 도구가 없습니다."
                return 1
            fi
        done < <(accel_present)
    elif (( burn_gpu )) && [[ $mode != collect ]] && ! prepare_accelerator_burn_tools "${prepare_item:-00_prepare}"; then
        return 1
    fi
    if (( burn_gpu )) && has_accelerator furiosa-rngd; then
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
    if [[ $burning != cpu-only ]] && has_accelerator nvidia && ! prepare_nvidia_tests; then return 1; fi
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
            if [[ -z $nccl && $mode != collect ]] && (( ! ${isolate_packages:-0} )); then
                provision_nccl 0 || nccl=
            fi
        fi
        if [[ ! -x $nccl && $release_type != add && $release_type != rma ]] && (( ! ${isolate_packages:-0} )); then
            write_result "${prepare_item:-00_prepare}" error "NCCL 실행 파일 확인 필요 · ${nccl:-CUDA와 NCCL 패키지·빌드 로그를 확인하거나 --nccl FILE을 지정하세요.}"
            return 1
        fi
    fi
    (( burn_gpu )) || return 0
    if (( ${isolate_packages:-0} )) && [[ -z $burnin ]]; then
        local toolkit
        gadget_dir="${BURN_DIR:-$setup_workdir/projects/gadget-burn}"
        if [[ -x $gadget_dir/gadget_burn ]]; then
            if ! exec {gadget_build_lock}< "$gadget_dir" || ! flock -xn "$gadget_build_lock"; then
                gpu_burn_skip_reason='격리 모드: 다른 검수가 gadget-burn을 사용 중이어서 NVIDIA 버닝을 생략했습니다.'
            fi
        else
            toolkit=$(cuda_path)
            if [[ ! -x $toolkit/bin/nvcc ]] || ! command -v make >/dev/null; then
                gpu_burn_skip_reason='격리 모드: 기존 CUDA nvcc 또는 make가 없어 NVIDIA 버닝을 생략했습니다. 준비된 실행 파일을 --burnin으로 지정하세요.'
            elif ! rebuild_gadget_burn; then
                gpu_burn_skip_reason='격리 모드: gadget-burn 빌드 실패로 NVIDIA 버닝을 생략했습니다. raw/build-gadget-burn.log와 raw/setup-gadget-burn.log를 확인하세요.'
            fi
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
    if (( ! ${isolate_packages:-0} )) && { [[ -z $burnin || ${burnin##*/} == run-burnin.sh || -n ${BURN_DIR:-} ]] || grep -Eq 'gadget[_-]burn' "$burnin"; }; then
        rebuild_gadget_burn || return
    fi
    printf 'NVIDIA 버닝 실행기: %s\n' "${burnin:-"$gadget_dir/gadget_burn"}" >&2
}

rebuild_gadget_burn() {
    local source_dir="${BURN_DIR:-"$setup_workdir/projects/gadget-burn"}" toolkit phase rc build_command out err
    local raw=raw/build-gadget-burn.log
    local checkout_log=raw/setup-gadget-burn.log
    local -a make_args
    if [[ -z ${BURN_DIR:-} && ! -f $source_dir/Makefile ]]; then
        if (( ${skip_install:-0} && ! ${isolate_packages:-0} )) && [[ $release_type != add && $release_type != rma ]]; then
            write_result "${prepare_item:-00_prepare}" error "설치 생략 모드에서 사용할 gadget-burn 소스를 찾을 수 없습니다. $source_dir"
            return 1
        fi
        printf 'gadget-burn 소스를 준비합니다. %s\n' "$source_dir" >&2
        if ! run_command_live 600 "$run_dir/$checkout_log" "$run_dir/raw/setup-gadget-burn.stderr" \
            env "MANYCORE_SETUP_WORKDIR=$setup_workdir" bash "$script_dir/setup/install-projects.sh" --clone-only gadget-burn; then
            cat "$run_dir/raw/setup-gadget-burn.stderr" >> "$run_dir/$checkout_log"
            write_result "${prepare_item:-00_prepare}" error 'gadget-burn 소스 준비 실패 · 원본 로그 확인' "$checkout_log"
            return 1
        fi
    fi
    if [[ ! -f $source_dir/Makefile ]]; then
        write_result "${prepare_item:-00_prepare}" error "gadget-burn 소스의 Makefile이 없습니다. $source_dir"
        return 1
    fi
    gadget_dir=$(realpath -e -- "$source_dir") || return
    printf '공용 빌드 디렉터리: %s\n' "$gadget_dir" > "$run_dir/$raw"
    # Hold the lock through execution so another inspection cannot clean this binary while in use.
    if ! exec {gadget_build_lock}< "$gadget_dir" || ! flock -xn "$gadget_build_lock"; then
        write_result "${prepare_item:-00_prepare}" error "다른 검수에서 gadget-burn 빌드 또는 버닝을 진행 중입니다. $gadget_dir" "$raw"
        return 1
    fi
    toolkit=$(cuda_path)
    for phase in clean build; do
        make_args=(-C "$gadget_dir" "CUDA_HOME=$toolkit")
        build_command=make
        if [[ $phase == clean ]]; then make_args+=(clean); build_command='make clean'; fi
        printf '\n[gadget-burn] %s\n' "$build_command" | tee -a "$run_dir/$raw" >&2
        rc=0
        out="$run_dir/raw/.gadget-$phase.stdout"
        err="$run_dir/raw/.gadget-$phase.stderr"
        run_command_live 1800 "$out" "$err" \
            env "PATH=$toolkit/bin:$PATH" make "${make_args[@]}" || rc=$?
        cat "$out" "$err" >> "$run_dir/$raw"
        rm -f -- "$out" "$err"
        if (( rc )); then
            write_result "${prepare_item:-00_prepare}" error "gadget-burn $build_command 실패 · 원본 로그 확인" "$raw"
            return 1
        fi
        if [[ $phase == clean && ( -e $gadget_dir/gadget_burn || -L $gadget_dir/gadget_burn ) ]]; then
            write_result "${prepare_item:-00_prepare}" error 'make clean 후 기존 gadget_burn 실행 파일이 남아 있습니다.' "$raw"
            return 1
        fi
    done
    if [[ ! -x $gadget_dir/gadget_burn ]]; then
        write_result "${prepare_item:-00_prepare}" error 'make가 실행 가능한 gadget_burn을 생성하지 않았습니다.' "$raw"
        return 1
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
    source "$(dirname -- "${BASH_SOURCE[0]}")/steps.sh"
    run_step_entry "${BASH_SOURCE[0]}" prepare "$@"
fi
