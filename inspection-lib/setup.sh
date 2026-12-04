#!/usr/bin/env bash
boot_id() { cat /proc/sys/kernel/random/boot_id; }

record_accelerators() {
    accelerators=$(detect_accelerators) || return
    update_manifest --arg found "$accelerators" '.accelerators = ($found | split("\n") | map(select(length>0)))'
}

save_options() {
    local -a flags=()
    if (( run_tests )); then flags+=(--run-tests); fi
    case "$nvme_mode" in
        on) flags+=(--nvme-burn) ;;
        off) flags+=(--no-nvme-burn) ;;
    esac
    if (( installed )); then flags+=(--installed); fi
    jq -n --args '$ARGS.positional' -- \
        --case-id "$case_id" --serial "$serial" --os-context "$os_context" \
        --output "$output" --scratch "$scratch" --burnin "$burnin" --nccl "$nccl" --rngd-tool-dir "$rngd_tool_dir" \
        --setup "$setup_script" --setup-workdir "$setup_workdir" --result-group "$result_group" --burn-seconds "$burn_seconds" \
        --test-seconds "$test_seconds" --nccl-gpus "$nccl_gpus" --memory-mib "$memory_mib" --gpus "$burn_gpus" \
        --gpu-temp-limit "$gpu_temp_limit" --idle-seconds "$idle_seconds" \
        --driver "$driver" --cuda "$cuda" --burning "$burning" --inspection-type "$inspection_type" \
        "${flags[@]}" > "$run_dir/.resume.json"
    chmod 600 -- "$run_dir/.resume.json"
}
service_name() { printf 'manycore-%s.service\n' "${run_dir##*/}"; }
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
allocate_inspection_build_dir() {
    [[ -n $inspection_build_dir ]] && return 0
    ensure_manycore_dir "$manycore_storage_root" || return
    ensure_manycore_dir "$manycore_build_dir" || return
    ensure_manycore_dir "$manycore_build_dir/inspections" || return
    inspection_build_dir=$(mktemp -d -- "$manycore_build_dir/inspections/${run_dir##*/}.XXXXXXXX") || return
    if [[ -n $result_group ]]; then
        chgrp -- "$result_group" "$inspection_build_dir" && chmod 2750 -- "$inspection_build_dir" || return
    fi
}

install_workflow() {
    local rc=0 installed_cuda
    local -a argv=(bash "$setup_script" --no-reboot)
    if [[ -n $driver || -n $cuda ]]; then argv+=("${driver:-latest}"); fi
    [[ -z $cuda ]] || argv+=("$cuda")
    stage installing
    run_command_live 7200 "$run_dir/raw/setup.log" "$run_dir/raw/setup.stderr.log" \
        env GIT_TERMINAL_PROMPT=0 MANYCORE_DEFER_RNGD_BUILD=1 "MANYCORE_SETUP_WORKDIR=$setup_workdir" \
        bash -c 'cd -- "$1" || exit; shift; exec "$@"' bash \
        "$setup_workdir" "${argv[@]}" || rc=$?
    cat "$run_dir/raw/setup.stderr.log" >> "$run_dir/raw/setup.log"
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
    if [[ -z $accelerators ]] || grep -q '^unsupported:' <<< "$accelerators"; then
        write_result 00_prepare error '지원되는 PCI 가속기를 확인할 수 없어 재부팅 전 검수를 중단했습니다.' raw/setup.log
        stage blocked
        return 2
    fi
    if has_accelerator nvidia && [[ -z $nccl ]]; then
        allocate_inspection_build_dir || return
        nccl="$inspection_build_dir/nccl-tests/build/all_reduce_perf"
        if ! provision_nccl; then
            write_result 00_prepare error 'NCCL 준비 실패 · 원본: raw/setup-nccl.log' raw/setup-nccl.log
            stage blocked
            return 2
        fi
    fi
    if has_accelerator furiosa-rngd && [[ $burning == on ]]; then
        local cached_rngd
        if cached_rngd=$(rngd_cached_build); then
            rngd_tool_dir="$cached_rngd/rngd-tools"
        else
            allocate_inspection_build_dir || return
            rngd_tool_dir="$inspection_build_dir/rngd-tools"
        fi
        if [[ -z $cached_rngd ]] && ! provision_rngd_burn; then
            write_result 00_prepare error 'RNGD 버닝 준비 실패 · 원본: raw/setup-rngd-burn.log' raw/setup-rngd-burn.log
            stage blocked
            return 2
        fi
    fi
    installed=1
    save_options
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
prepare_tests() {
    local tool
    local -a missing=() required=(stress)
    if (( ! run_tests )); then
        write_result "${prepare_item:-00_prepare}" collected '기본 수집 모드 · 부하 시험 생략'
        return 0
    fi
    if (( EUID != 0 )); then
        write_result "${prepare_item:-00_prepare}" error '부하 시험에는 관리자 권한이 필요합니다.'
        return 1
    fi
    if (( ! ${gpu_only:-0} )) && { [[ -z $accelerators ]] || grep -q '^unsupported:' <<< "$accelerators"; }; then
        write_result "${prepare_item:-00_prepare}" error '지원되는 가속기를 확인할 수 없습니다. PCI ID와 장착 상태를 확인하세요.'
        return 1
    fi
    if (( ${gpu_only:-0} || ${burn_only:-0} )); then
        if ! has_accelerator nvidia; then
            write_result "${prepare_item:-00_prepare}" error '버닝에 필요한 NVIDIA GPU가 없습니다.'
            return 1
        fi
        if (( gpu_only )); then required=(); fi
        required+=(nvidia-smi sensors)
    elif has_accelerator nvidia; then
        required+=(nvidia-smi)
        if [[ $burning == on ]]; then required+=(sensors); fi
    fi
    for tool in "${required[@]}"; do have "$tool" || missing+=("$tool"); done
    if (( ${#missing[@]} )); then
        write_result "${prepare_item:-00_prepare}" error "시험 도구 미설치: ${missing[*]}"
        return 1
    fi
    if (( ${skip_install:-0} )) && [[ $burning == on ]] && has_accelerator furiosa-rngd &&
        ! rngd_burn_ready; then
        local cached_rngd
        if cached_rngd=$(rngd_cached_build); then
            rngd_tool_dir="$cached_rngd/rngd-tools"
        else
            write_result "${prepare_item:-00_prepare}" error '설치 생략 모드에서 사용할 기존 RNGD 버닝 빌드를 찾을 수 없습니다.'
            return 1
        fi
    fi
    if has_accelerator nvidia && ! prepare_nvidia_tests; then return 1; fi
    if (( ${gpu_only:-0} )); then
        write_result "${prepare_item:-00_prepare}" collected 'NVIDIA GPU 단독 버닝 준비 완료'
        return 0
    fi
    if ! prepare_memory_plan; then
        write_result "${prepare_item:-00_prepare}" error 'RAM 시험에 사용할 메모리 여유를 확인할 수 없습니다.'
        return 1
    fi
    nvme_burn=0
    if [[ $inspection_type == new && $burning == on && $nvme_mode != off ]] &&
        { (( ! burn_only )) || [[ $nvme_mode == on ]]; }; then
        if has_accelerator nvidia && select_nvme_burn_mounts; then
            if ! have fio; then
                write_result "${prepare_item:-00_prepare}" error 'NVMe 버닝에 필요한 fio가 설치되어 있지 않습니다.'
                return 1
            fi
            nvme_burn=1
        elif [[ $nvme_mode == on ]]; then
            write_result "${prepare_item:-00_prepare}" error 'NVMe 버닝 대상 또는 NVIDIA 동시 부하 환경을 확인할 수 없습니다.'
            return 1
        fi
    fi
    local ready_message="부하 시험 실행 도구 확인 완료 · ${accelerators//$'\n'/, }"
    if (( ${skip_install:-0} )); then ready_message="설치 생략 · $ready_message"; fi
    write_result "${prepare_item:-00_prepare}" collected "$ready_message"
}

prepare_nvidia_tests() {
    local detected
    if ! detected=$(timeout -k 5 30 nvidia-smi -L 2>&1); then
        write_result "${prepare_item:-00_prepare}" error 'nvidia-smi에서 GPU를 조회할 수 없습니다.'
        return 1
    fi
    available_gpu_count=$(grep -c '^GPU [0-9]' <<< "$detected") || :
    if (( available_gpu_count == 0 )); then
        write_result "${prepare_item:-00_prepare}" error '검수에 사용할 NVIDIA GPU가 없습니다.'
        return 1
    fi
    if [[ $burning == on && $burn_gpus != all ]]; then
        if ! burn_gpu_uuids=$(burn_gpu_mask "$detected"); then
            write_result "${prepare_item:-00_prepare}" error "GPU 버닝 대상이 없거나 중복됐습니다. --gpus $burn_gpus"
            return 1
        fi
    fi
    if (( ! ${gpu_only:-0} && ! ${burn_only:-0} && available_gpu_count >= nccl_gpus )); then
        if (( ${skip_install:-0} )) && [[ -z $nccl ]]; then nccl=$(find_cached_nccl); fi
        if [[ ! -x $nccl ]]; then
            write_result "${prepare_item:-00_prepare}" error "NCCL 실행 파일 확인 필요 · ${nccl:-기존 빌드 또는 --nccl FILE을 지정하세요.}"
            return 1
        fi
    fi
    [[ $burning == on ]] || return 0
    if [[ -n $burnin ]]; then
        if [[ ! -f $burnin || ! -x $burnin ]]; then
            write_result "${prepare_item:-00_prepare}" error "GPU 버닝 실행 파일을 찾지 못했습니다. $burnin"
            return 1
        fi
        if (( ${gpu_only:-0} )) && ! grep -Fq -- '--no-cpu' "$burnin"; then
            write_result "${prepare_item:-00_prepare}" error 'GPU 단독 실행을 지원하는 --no-cpu 사용자 지정 스크립트가 필요합니다.'
            return 1
        fi
    fi
    if [[ -z $burnin || ${burnin##*/} == run-burnin.sh || -n ${BURN_DIR:-} ]] || grep -Eq 'gadget[_-]burn' "$burnin"; then
        rebuild_gadget_burn || return
    fi
    printf 'NVIDIA 버닝 실행기: %s\n' "${burnin:-"$gadget_dir/gadget_burn"}" >&2
}

rebuild_gadget_burn() {
    local source_dir="${BURN_DIR:-"$setup_workdir/projects/gadget-burn"}" toolkit phase rc build_command
    local raw=raw/build-gadget-burn.log
    local checkout_log=raw/setup-gadget-burn.log
    local -a make_args
    if [[ -z ${BURN_DIR:-} && ! -f $source_dir/Makefile ]]; then
        if (( ${skip_install:-0} )); then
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
    allocate_inspection_build_dir || return
    gadget_dir=$(mktemp -d -- "$inspection_build_dir/gadget-burn.XXXXXXXX") || return
    printf '소스: %s\n빌드 디렉터리: %s\n' "$source_dir" "$gadget_dir" > "$run_dir/$raw"
    if ! cp -a -- "$source_dir/." "$gadget_dir/" 2>> "$run_dir/$raw"; then
        write_result "${prepare_item:-00_prepare}" error 'gadget-burn 소스 복사 실패' "$raw"
        return 1
    fi
    toolkit=$(cuda_path)
    for phase in clean build; do
        make_args=(-C "$gadget_dir" "CUDA_HOME=$toolkit")
        build_command=make
        if [[ $phase == clean ]]; then make_args+=(clean); build_command='make clean'; fi
        printf '\n[gadget-burn] %s\n' "$build_command" | tee -a "$run_dir/$raw" >&2
        rc=0
        run_command_live 1800 "$gadget_dir/.make.stdout" "$gadget_dir/.make.stderr" \
            env "PATH=$toolkit/bin:$PATH" make "${make_args[@]}" || rc=$?
        cat "$gadget_dir/.make.stdout" "$gadget_dir/.make.stderr" >> "$run_dir/$raw"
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
