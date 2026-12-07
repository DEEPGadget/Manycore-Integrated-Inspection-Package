initial_nvidia_serials() {
    local selection=$1 serial_output index gpu_serial
    local -a indices=() ordered=()
    local -A serial_by_index=() seen_index=() seen_serial=()
    if ! serial_output=$(timeout -k 2 15 nvidia-smi --query-gpu=index,serial --format=csv,noheader,nounits); then
        printf 'NVIDIA GPU 시리얼을 조회할 수 없습니다.\n' >&2
        return 2
    fi
    while IFS=, read -r index gpu_serial; do
        index=${index//[[:space:]]/}
        [[ $index =~ ^(0|[1-9][0-9]*)$ ]] || continue
        serial_by_index[$index]=${gpu_serial//[[:space:]]/}
    done <<< "$serial_output"
    if (( ! ${#serial_by_index[@]} )); then
        printf '검수할 NVIDIA GPU가 없습니다.\n' >&2
        return 2
    fi
    if [[ $selection == all ]]; then
        indices=("${!serial_by_index[@]}")
    else
        IFS=, read -ra indices <<< "$selection"
    fi
    mapfile -t ordered < <(printf '%s\n' "${indices[@]}" | LC_ALL=C sort -n)
    for index in "${ordered[@]}"; do
        gpu_serial=${serial_by_index[$index]:-}
        if [[ ${seen_index[$index]:-} ]]; then
            printf 'GPU %s번이 중복 지정되었습니다.\n' "$index" >&2
            return 2
        fi
        if [[ ! $gpu_serial =~ ^[A-Za-z0-9_-]+$ || ${seen_serial[$gpu_serial]:-} ]]; then
            printf 'GPU %s번의 고유 시리얼을 확인할 수 없습니다.\n' "$index" >&2
            return 2
        fi
        seen_index[$index]=1
        seen_serial[$gpu_serial]=1
    done
    for index in "${ordered[@]}"; do
        printf '%s\t%s\n' "$index" "${serial_by_index[$index]}"
    done
}

resolve_initial_result_dir() {
    local timestamp date_dir
    ensure_manycore_output_dir "$manycore_result_dir" || return
    ensure_manycore_output_dir "$manycore_result_dir/initial" || return
    timestamp=$(date '+%F %H%M%S_%N') || return
    date_dir="$manycore_result_dir/initial/${timestamp%% *}"
    ensure_manycore_output_dir "$date_dir" || return
    initial_result_key=${timestamp#* }
    initial_result_dir="$date_dir/$initial_result_key"
    as_manycore_operator mkdir -- "$initial_result_dir"
}

initial_npu_inventory() {
    local vendor=$1 destination=$2 inventory serials rc=0
    local -a command
    case "$vendor" in
        furiosa-rngd) command=(furiosa-smi info --format full) ;;
        tenstorrent) command=(bash "$script_dir/inspection-lib/accelerators.sh" tenstorrent) ;;
    esac
    inventory=$(LC_ALL=C timeout -k 2 30 "${command[@]}" 2>&1) || rc=$?
    printf '%s\n' "$inventory" | as_manycore_operator tee -- "$destination/$vendor-info.log" >/dev/null || return
    if (( rc )); then
        printf '%s 장치 조회 실패 · %s/%s-info.log\n' "$vendor" "$destination" "$vendor" >&2
        return 2
    fi
    serials=$(awk -v vendor="$vendor" '
        function clean(value) { gsub(/^[[:space:]]+|[[:space:]]+$/, "", value); return value }
        {
            gsub(/│/, "|")
            gsub(/┃/, "|")
            n=split($0, cell, "|")
            for (i=2; i<n; i++) {
                value=clean(cell[i])
                if (value=="S/N" || value=="Board Number") serial_column=i
            }
            if (!serial_column) next
            for (i=2; i<n; i++) {
                device=clean(cell[i])
                if (device !~ /^([[:xdigit:]]+:)?[[:xdigit:]][[:xdigit:]]:[[:xdigit:]][[:xdigit:]]\.[0-7]$/ || seen[device]++) continue
                serial=clean(cell[serial_column])
                if (serial !~ /^[[:alnum:]_-]+$/ || serial=="-" || tolower(serial)=="n/a") serial="미수집"
                print vendor "\t" device "\t" serial
            }
        }' <<< "$inventory") || return
    if [[ -z $serials ]]; then
        printf '%s 장치 행을 확인할 수 없습니다. %s/%s-info.log\n' "$vendor" "$destination" "$vendor" >&2
        return 2
    fi
    printf '%s\n' "$serials"
}

record_initial_serials() {
    local nvidia_serials=$1 vendor serials rows=$1 rc=0
    local header=$'GPU_INDEX\tSERIAL'
    if has_accelerator furiosa-rngd || has_accelerator tenstorrent; then
        header=$'VENDOR\tDEVICE\tSERIAL'
        rows=
        if [[ -n $nvidia_serials ]]; then rows=$(sed 's/^/nvidia\t/' <<< "$nvidia_serials"); fi
        for vendor in furiosa-rngd tenstorrent; do
            if ! has_accelerator "$vendor"; then continue; fi
            if serials=$(initial_npu_inventory "$vendor" "$initial_result_dir"); then
                rows+="${rows:+$'\n'}$serials"
            else
                rc=2
            fi
        done
    fi
    {
        printf '%s\n' "$header"
        if [[ -n $rows ]]; then printf '%s\n' "$rows"; fi
    } | as_manycore_operator tee -- "$initial_result_dir/serial.txt" >/dev/null || return
    return "$rc"
}

collect_inspection_diagnostics() (
    local destination=$1 nvidia=$2 include_dmesg=${3:-1} report= report_rc=0 status=0
    stage=$(mktemp -d -- "$destination/.diagnostics.XXXXXXXX") || return 2
    trap 'rm -rf -- "$stage"' EXIT

    if (( include_dmesg )); then
        printf '커널 로그 수집 · dmesg -T\n' >&2
        if dmesg -T > "$stage/dmesg.log"; then
            if ! own_manycore_artifact "$stage/dmesg.log" ||
                ! mv -fT -- "$stage/dmesg.log" "$destination/dmesg.log"; then status=2; fi
        else
            status=2
        fi
    fi
    if (( ! nvidia )); then
        printf '진단 파일 경로 %s\n' "$destination" >&2
        return "$status"
    fi

    printf 'NVIDIA 버그 리포트 수집\n' >&2
    (cd -- "$stage" && timeout -k 10 300 nvidia-bug-report.sh) || report_rc=$?
    if [[ -s $stage/nvidia-bug-report.log.gz ]] && gzip -t -- "$stage/nvidia-bug-report.log.gz"; then
        report=nvidia-bug-report.log.gz
    elif [[ -s $stage/nvidia-bug-report.log ]]; then
        report=nvidia-bug-report.log
    fi
    if (( report_rc )) || [[ -z $report ]]; then
        printf 'NVIDIA 버그 리포트 수집 실패 · 종료 코드 %s\n' "$report_rc" >&2
        status=2
    else
        if ! own_manycore_artifact "$stage/$report" ||
            ! mv -fT -- "$stage/$report" "$destination/$report"; then status=2; fi
    fi
    printf '진단 파일 경로 %s\n' "$destination" >&2
    return "$status"
)

initial_inspection_usage() {
    cat <<'EOF'
사용 형식
  bash run-inspection.sh initial [옵션]

옵션
  --gpus all|0,2     NVIDIA 버닝 대상 GPU 번호 (기본 all)
  --burning PROFILE  gpu-only (기본, GPU·NPU 부하) | off (진단 로그만 수집)
  --burn-seconds N   버닝 시간 (기본 3600초)
  --idle-seconds N   버닝 후 유휴 온도 수집 60~600초 (기본 60초)
  --no-burn          버닝과 유휴 온도 수집을 생략하고 진단 로그만 수집

  NVIDIA GPU, Furiosa RNGD, Tenstorrent를 PCI에서 자동 감지합니다.
  RNGD와 Tenstorrent는 전체 칩을 시험합니다.
  가속기가 70°C에 도달하면 버닝을 중단합니다.
  결과   result/initial/YYYY-MM-DD/HHMMSS_나노초/
  진단   serial.txt, dmesg.log, 장치별 정보 로그, NVIDIA 장착 시 버그 리포트
EOF
}

run_initial_inspection() {
    local -a args=("$@")
    local seconds=3600 idle_seconds=60 profile=gpu-only burn_rc=0 diagnostics_rc=0 burn_status diagnostics_lock
    local selected_gpus=all initial_result_key initial_result_dir accelerators
    local nvidia=0 nvidia_serials= inventory_rc=0
    while (( $# )); do
        case "$1" in
            -h|--help) initial_inspection_usage; return 0 ;;
            --gpus)
                if [[ ${2:-} != all && ! ${2:-} =~ ^(0|[1-9][0-9]*)(,(0|[1-9][0-9]*))*$ ]]; then
                    initial_inspection_usage >&2
                    return 2
                fi
                selected_gpus=$2
                shift ;;
            --burn-seconds)
                if [[ ! ${2:-} =~ ^[1-9][0-9]{0,7}$ ]]; then initial_inspection_usage >&2; return 2; fi
                seconds=$2
                shift ;;
            --idle-seconds)
                if [[ ! ${2:-} =~ ^[1-9][0-9]{1,2}$ ]] || (( $2 < 60 || $2 > 600 )); then
                    initial_inspection_usage >&2
                    return 2
                fi
                idle_seconds=$2
                shift ;;
            --burning)
                case "${2:-}" in
                    gpu-only|off) profile=$2 ;;
                    *) printf '초기 검수의 --burning은 gpu-only 또는 off만 지원합니다.\n' >&2; return 2 ;;
                esac
                shift ;;
            --no-burn) profile=off ;;
            *) initial_inspection_usage >&2; return 2 ;;
        esac
        shift
    done
    if (( EUID != 0 )); then exec sudo -- bash "$script_dir/run-inspection.sh" initial "${args[@]}"; fi
    accelerators=$(detect_accelerators) || return
    if has_accelerator nvidia; then
        nvidia=1
        nvidia_serials=$(initial_nvidia_serials "$selected_gpus") || return
    elif [[ $selected_gpus != all ]]; then
        printf -- '--gpus 번호는 NVIDIA 장치에서만 사용할 수 있습니다.\n' >&2
        return 2
    fi
    if (( ! nvidia )) && ! has_accelerator furiosa-rngd && ! has_accelerator tenstorrent; then
        printf '초기 검수를 지원하는 장치가 없습니다. 감지 결과 · %s\n' "${accelerators:-없음}" >&2
        return 2
    fi
    resolve_initial_result_dir || return
    printf '초기 검수 결과 폴더 %s\n' "$initial_result_dir" >&2
    record_initial_serials "$nvidia_serials" || inventory_rc=$?
    if (( inventory_rc )); then
        burn_status='장치 조회 실패'
    elif [[ $profile == off ]]; then
        printf '버닝 생략 · 진단 로그만 수집\n' >&2
        burn_status=생략
    else
        trap ':' INT
        MANYCORE_INITIAL_BURN=1 bash "$script_dir/inspection-lib/stress-tests.sh" --burning "$profile" --gpu-temp-limit 70 \
            --gpus "$selected_gpus" --burn-seconds "$seconds" --idle-seconds "$idle_seconds" --sn "$initial_result_key" \
            --output "$initial_result_dir" || burn_rc=$?
        trap - INT
        burn_status=$burn_rc
    fi
    exec {diagnostics_lock}< "$initial_result_dir" || return 2
    if ! flock -n "$diagnostics_lock"; then
        printf '이 결과 폴더에서 검수가 이미 진행 중입니다.\n' >&2
        return 2
    fi
    collect_inspection_diagnostics "$initial_result_dir" "$nvidia" || diagnostics_rc=$?
    exec {diagnostics_lock}>&-
    printf '초기 검수 종료 · 버닝 %s · 진단 수집 %s\n' "$burn_status" "$diagnostics_rc" >&2
    if (( inventory_rc )); then return "$inventory_rc"; fi
    if (( burn_rc )); then return "$burn_rc"; fi
    return "$diagnostics_rc"
}
