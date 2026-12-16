# Independent polling keeps a slow BMC from delaying CPU or accelerator checks.
thermal_sample() {
    local sensor=$1 work=$2 previous
    case "$sensor" in
        CPU)
            LC_ALL=C timeout -k 1 4 sensors 2>/dev/null | awk -F: '
                /^(Tctl|Tdie|Package id [0-9]+|Core [0-9]+):/ {
                    value=$2
                    sub(/^[[:space:]]*\+?/, "", value)
                    if (match(value, /^[0-9]+(\.[0-9]+)?/)) print $1 "\t" substr(value,RSTART,RLENGTH)
                }' ;;
        GPU)
            LC_ALL=C timeout -k 1 4 nvidia-smi --query-gpu=index,temperature.gpu --format=csv,noheader,nounits 2>/dev/null |
                awk -F, -v selection="${burn_gpus:-all}" '
                    BEGIN {n=split(selection,ids,","); for(i=1;i<=n;i++) selected[ids[i]]=1}
                    {gsub(/[[:space:]]/,"",$1); gsub(/[[:space:]]/,"",$2)}
                    (selection=="all" || ($1 in selected)) && $2 ~ /^[0-9]+(\.[0-9]+)?$/ {print "GPU " $1 "\t" $2}' ;;
        RNGD)
            LC_ALL=C timeout -k 1 4 furiosa-smi info 2>/dev/null | awk -F'|' '
                tolower($2) ~ /^[[:space:]]*rngd[[:space:]]*$/ {
                    gsub(/[[:space:]]/,"",$3); sub(/^[[:space:]]*/,"",$5)
                    if (match($5, /^[0-9]+(\.[0-9]+)?/)) print $3 "\t" substr($5,RSTART,RLENGTH)
                }' ;;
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

thermal_watch() {
    local work=$1 sensor=$2 limit=$3 sample trigger name value message hottest previous= next=$SECONDS interval=5
    shift 3
    if [[ $sensor == GPU || $sensor == RNGD ]] && (( limit < 75 )); then interval=1; fi
    while [[ ! -e $work/thermal-stop.log ]] && thermal_load_running "$@"; do
        if (( SECONDS < next )); then sleep 1; continue; fi
        next=$((SECONDS+interval))
        sample=$(thermal_sample "$sensor" "$work") || sample=
        if [[ -z $sample ]]; then
            if [[ $previous != missing ]]; then
                printf '[%s] %s 온도 미수집\n' "$(timestamp)" "$sensor" >> "$work/thermal-monitor.log" || :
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
        if [[ -f $work/temperatures.csv && ( $sensor == CPU || $sensor == GPU || $sensor == RNGD ) ]]; then
            # Serialize sensor batches while keeping complete samples readable during a burn.
            if ! (
                flock -x -w 2 9 &&
                    awk -F '\t' -v time="$(timestamp)" -v source="$sensor" '
                        NF==2 {print time "," source "," $1 "," $2}
                    ' <<< "$sample" >&9
            ) 9>> "$work/temperatures.csv"; then
                printf '[%s] %s 온도 CSV 기록 실패\n' "$(timestamp)" "$sensor" >> "$work/thermal-monitor.log" || :
            fi
        fi
        [[ -n $limit ]] || continue
        trigger=$(LC_ALL=C awk -F '\t' -v limit="$limit" '
            NF==2 && $2 ~ /^[0-9]+(\.[0-9]+)?$/ && $2+0>=limit {print; exit}
        ' <<< "$sample")
        [[ -n $trigger ]] || continue
        thermal_load_running "$@" || return 0
        if ! mkdir -- "$work/.thermal-stop-lock" 2>/dev/null && [[ -d $work/.thermal-stop-lock ]]; then return 0; fi
        IFS=$'\t' read -r name value <<< "$trigger"
        printf -v message '과열 종료 요청: %s | %s | 센서 %s | 측정 %s °C | 한계 %s °C' \
            "$(timestamp)" "$sensor" "$name" "$value" "$limit"
        printf '%s\n' "$message" > "$work/thermal-stop.log" || :
        kill -TERM "$@" 2>/dev/null || :
        if [[ ${burn_quiet:-0} != 1 ]]; then printf '%s\n' "$message" >&2 || :; fi
        return
    done
}

start_thermal_guard() {
    local work=$1 accelerator=$2 entry accelerator_limit=75
    local -a entries=(CPU:105 DIMM:70)
    shift 2
    if [[ $accelerator == GPU ]]; then accelerator_limit=${gpu_temp_limit:-75}; fi
    if [[ $accelerator == RNGD && ${burn_phase_only:-0} == 1 ]]; then accelerator_limit=70; fi
    if [[ ! -f $work/dimm-temperatures.tsv ]]; then
        printf 'measured_at\tphase\tsensor\ttemperature_c\n' > "$work/dimm-temperatures.tsv"
    fi
    if [[ -n $accelerator ]]; then entries+=("$accelerator:$accelerator_limit"); fi
    for entry in "${entries[@]}"; do
        thermal_watch "$work" "${entry%:*}" "${entry#*:}" "$@" &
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
