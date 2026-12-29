# Independent polling keeps a slow BMC from delaying CPU or accelerator checks.
thermal_sample() {
    local sensor=$1 work=$2 previous
    case "$sensor" in
        CPU) cpu_sensor_temps ;;
        ACCEL:*)
            # 가속기 온도는 벤더 어댑터(inspection-lib/accel/)에서 읽는다. NVIDIA는 --gpus 대상만.
            accel_temps_pairs "${sensor#ACCEL:}" ;;
        DIMM)
            previous=$(wc -l < "$work/dimm-temperatures.tsv")
            dimm_snapshot "$work" load || return
            awk -F '\t' -v previous="$previous" 'NR>previous && NF==4 {print $3 "\t" $4}' "$work/dimm-temperatures.tsv" ;;
    esac
}

thermal_load_running() {
    local pid
    for pid in "$@"; do
        if kill -0 "$pid" 2>/dev/null; then return 0; fi
    done
    return 1
}

thermal_request_stop() {
    local work=$1 message=$2
    shift 2
    if ! mkdir -- "$work/.thermal-stop-lock" 2>/dev/null && [[ -d $work/.thermal-stop-lock ]]; then return 0; fi
    printf '%s\n' "$message" > "$work/thermal-stop.log" || :
    if (( $# )); then kill -TERM "$@" 2>/dev/null || :; fi
    if [[ ${burn_quiet:-0} != 1 ]]; then printf '%s\n' "$message" >&2 || :; fi
}

# TT-Burnin은 hwmon과 별도로 칩 자체 한계를 검사한다. 보드 복구(최대 120초)를
# 기다리지 않고 다른 부하도 중단한다. 시작에 성공한 이번 실행의 TT만 감시한다.
thermal_watch_tt_stop() {
    local work=$1 marker=${1%/*}/burnin-tt/thermal-stop.log
    shift
    while [[ ! -e $work/thermal-stop.log ]]; do
        if [[ -s $marker ]]; then
            thermal_request_stop "$work" "$(<"$marker")" "$@"
            return
        fi
        thermal_load_running "$@" || break
        sleep 1
    done
    # 마지막 PID가 종료되기 직전에 쓴 기록도 공통 판정에 반영한다.
    if [[ -s $marker && ! -e $work/thermal-stop.log ]]; then thermal_request_stop "$work" "$(<"$marker")"; fi
}

thermal_watch() {
    local work=$1 sensor=$2 limit=$3 sample trigger name value message hottest previous= next=$SECONDS interval=5 source=$2
    shift 3
    if [[ $sensor == ACCEL:* ]]; then
        source=$(accel_call "${sensor#ACCEL:}" thermal_source)
        if [[ -n $limit ]] && (( limit < 75 )); then interval=1; fi
    fi
    while [[ ! -e $work/thermal-stop.log ]] && thermal_load_running "$@"; do
        if (( SECONDS < next )); then sleep 1; continue; fi
        next=$((SECONDS+interval))
        sample=$(thermal_sample "$sensor" "$work") || sample=
        if [[ -z $sample ]]; then
            if [[ $previous != missing ]]; then
                printf '[%s] %s 온도 미수집\n' "$(timestamp)" "$source" >> "$work/thermal-monitor.log" || :
                if [[ $sensor == CPU && ${burn_quiet:-0} != 1 ]]; then printf '[버닝] CPU 온도 미수집\n' >&2 || :; fi
            fi
            previous=missing
            continue
        fi
        previous=valid
        if [[ $sensor == CPU ]]; then
            hottest=$(awk -F '\t' '
                NF==2 && (!found || $2+0>peak+0) {found=1; name=$1; peak=$2}
                END {if (found) print name " " peak " °C"}
            ' <<< "$sample")
            if [[ -n $hottest && ${burn_quiet:-0} != 1 ]]; then printf '[버닝] CPU 온도 · %s\n' "$hottest" >&2 || :; fi
        fi
        if [[ -f $work/temperatures.csv && ( $sensor == CPU || $sensor == ACCEL:* ) ]]; then
            # Serialize sensor batches while keeping complete samples readable during a burn.
            if ! (
                flock -x -w 2 9 &&
                    awk -F '\t' -v time="$(timestamp)" -v source="$source" '
                        NF==2 {print time "," source "," $1 "," $2}
                    ' <<< "$sample" >&9
            ) 9>> "$work/temperatures.csv"; then
                printf '[%s] %s 온도 CSV 기록 실패\n' "$(timestamp)" "$source" >> "$work/thermal-monitor.log" || :
            fi
        fi
        [[ -n $limit ]] || continue
        trigger=$(LC_ALL=C awk -F '\t' -v limit="$limit" '
            NF==2 && $2 ~ /^[0-9]+(\.[0-9]+)?$/ && $2+0>=limit {print; exit}
        ' <<< "$sample")
        [[ -n $trigger ]] || continue
        thermal_load_running "$@" || return 0
        IFS=$'\t' read -r name value <<< "$trigger"
        printf -v message '과열 종료 요청: %s | %s | 센서 %s | 측정 %s °C | 한계 %s °C' \
            "$(timestamp)" "$source" "$name" "$value" "$limit"
        thermal_request_stop "$work" "$message" "$@"
        return
    done
}

# start_thermal_guard <work> "<가속기 벤더 id 목록>" <감시할 부하 PID...>
start_thermal_guard() {
    local work=$1 vendors=$2 entry vendor limit
    local -a entries=("CPU:${cpu_temp_limit:-105}" "DIMM:${dimm_temp_limit:-85}")
    shift 2
    limit=$(accel_temp_limit)
    if [[ ! -f $work/dimm-temperatures.tsv ]]; then
        printf 'measured_at\tphase\tsensor\ttemperature_c\n' > "$work/dimm-temperatures.tsv"
    fi
    for vendor in $vendors; do
        entries+=("ACCEL:$vendor:$limit")
        if [[ $vendor == tenstorrent ]]; then
            thermal_watch_tt_stop "$work" "$@" &
            thermal_watchers+=("$!")
            active+=("$!")
        fi
    done
    for entry in "${entries[@]}"; do
        thermal_watch "$work" "${entry%:*}" "${entry##*:}" "$@" &
        thermal_watchers+=("$!")
        active+=("$!")
    done
}

finish_thermal_guard() {
    local work=$1 finished=$2 pid
    for pid in "${thermal_watchers[@]}"; do wait "$pid" || :; done
    [[ -d $work/.thermal-stop-lock || -s $work/thermal-stop.log ]] || return 1
    printf '부하 실행 종료 확인: %s\n' "$finished" >> "$work/thermal-stop.log" || :
}
