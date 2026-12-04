# Allocate a fresh dated result directory and record the selected GPU serials.
resolve_initial_result_dir() {
    local selection=$1 serial_output index gpu_serial timestamp date_dir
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
    ensure_manycore_output_dir "$manycore_result_dir" || return
    ensure_manycore_output_dir "$manycore_result_dir/initial" || return
    timestamp=$(date '+%F %H%M%S_%N') || return
    date_dir="$manycore_result_dir/initial/${timestamp%% *}"
    ensure_manycore_output_dir "$date_dir" || return
    initial_result_key=${timestamp#* }
    initial_result_dir="$date_dir/$initial_result_key"
    as_manycore_operator mkdir -- "$initial_result_dir" || return
    {
        printf 'GPU_INDEX\tSERIAL\n'
        for index in "${ordered[@]}"; do
            printf '%s\t%s\n' "$index" "${serial_by_index[$index]}"
        done
    } | as_manycore_operator tee -- "$initial_result_dir/serial.txt" >/dev/null
}

collect_inspection_diagnostics() (
    local destination=$1 nvidia=$2 report= report_rc=0 status=0
    stage=$(mktemp -d -- "$destination/.diagnostics.XXXXXXXX") || return 2
    trap 'rm -rf -- "$stage"' EXIT

    printf '커널 로그 수집 · dmesg -T\n' >&2
    if dmesg -T > "$stage/dmesg.log"; then
        if ! own_manycore_artifact "$stage/dmesg.log" ||
            ! mv -fT -- "$stage/dmesg.log" "$destination/dmesg.log"; then status=2; fi
    else
        status=2
    fi
    if (( ! nvidia )); then return "$status"; fi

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
  --gpus all|0,2     NVIDIA 버닝 대상 GPU 번호 (기본 all, CPU·RAM과 동시 부하)
  --burning PROFILE  full | no-disk | gpu-only | cpu-only | off (기본 no-disk)
  --burn-seconds N   버닝 시간 (기본 3600초)
  --idle-seconds N   버닝 후 유휴 온도 수집 60~600초 (기본 60초)
  --no-burn          버닝과 유휴 온도 수집을 생략하고 진단 로그만 수집

  GPU가 70°C에 도달하면 버닝을 중단합니다.
  결과   result/initial/YYYY-MM-DD/HHMMSS_나노초/
  진단   serial.txt, dmesg.log, NVIDIA 버그 리포트
EOF
}

run_initial_inspection() {
    local -a args=("$@")
    local seconds=3600 idle_seconds=60 profile=no-disk burn_rc=0 diagnostics_rc=0 burn_status diagnostics_lock
    local selected_gpus=all initial_result_key initial_result_dir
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
                case "${2:-}" in full|no-disk|gpu-only|cpu-only|off) profile=$2 ;; *) initial_inspection_usage >&2; return 2 ;; esac
                shift ;;
            --no-burn) profile=off ;;
            *) initial_inspection_usage >&2; return 2 ;;
        esac
        shift
    done
    if (( EUID != 0 )); then exec sudo -- bash "$script_dir/run-inspection.sh" initial "${args[@]}"; fi
    resolve_initial_result_dir "$selected_gpus" || return
    printf '초기 검수 결과 폴더 %s\n' "$initial_result_dir" >&2
    if [[ $profile == off ]]; then
        printf '버닝 생략 · 진단 로그만 수집\n' >&2
        burn_status=생략
    else
        MANYCORE_INITIAL_BURN=1 bash "$script_dir/inspection-lib/stress-tests.sh" --burning "$profile" --gpu-temp-limit 70 \
            --gpus "$selected_gpus" --burn-seconds "$seconds" --idle-seconds "$idle_seconds" --sn "$initial_result_key" \
            --output "$initial_result_dir" || burn_rc=$?
        burn_status=$burn_rc
    fi
    exec {diagnostics_lock}< "$initial_result_dir" || return 2
    if ! flock -n "$diagnostics_lock"; then
        printf '이 GPU 조합의 검수가 이미 진행 중입니다.\n' >&2
        return 2
    fi
    collect_inspection_diagnostics "$initial_result_dir" 1 || diagnostics_rc=$?
    exec {diagnostics_lock}>&-
    printf '초기 검수 종료 · 버닝 %s · 진단 수집 %s\n' "$burn_status" "$diagnostics_rc" >&2
    if (( burn_rc )); then return "$burn_rc"; fi
    return "$diagnostics_rc"
}
