# Official Tenstorrent workload and its shared installation.
unset isolated_tt_burnin
tt_burnin_revision=8ec2837abb5ee40f8c823171d318f81f377865e1

tt_burnin_cache() {
    printf '%s/tt-burnin/%s\n' "$manycore_build_dir" "$tt_burnin_revision"
}

tt_burnin_executable() {
    local cache
    if [[ -n ${isolated_tt_burnin:-} ]]; then
        [[ -x $isolated_tt_burnin ]] || return 1
        printf '%s\n' "$isolated_tt_burnin"
        return
    fi
    cache=$(tt_burnin_cache)
    if [[ -f $cache/.ready && -x $cache/venv/bin/tt-burnin ]]; then
        printf '%s\n' "$cache/venv/bin/tt-burnin"
    else
        command -v tt-burnin
    fi
}

tt_burnin_samples() {
    format_report_log | awk -F '│' '
        NF==8 {
            id=$2; gsub(/[[:space:]]/,"",id)
            split($7,temperature,"/"); gsub(/[[:space:]]/,"",temperature[1]); gsub(/[[:space:]]/,"",temperature[2])
            if (id~/^[0-9]+$/ && temperature[1]~/^[0-9]+(\.[0-9]+)?$/ &&
                temperature[2]~/^[0-9]+(\.[0-9]+)?$/) {
                if (!(id in peak) || temperature[1]+0>peak[id]+0) {
                    peak[id]=temperature[1]; limit[id]=temperature[2]
                }
            }
        }
        END {for (id in peak) print id "\t" peak[id] "\t" limit[id]}'
}

# 항상 백그라운드에서 호출한다. 별도 ( ... )를 중첩하면 $!가 TERM 트랩이 없는
# 바깥 셸을 가리켜 보드 복구가 끝나기 전에 wait가 반환한다.
tt_burnin_supervise() {
    local executable=$1 work=$2 log=$3 seconds=$4 limit=$5
    local input pid viewer rc=0 status=0 startup=$SECONDS start=-1 stop=-1
    local samples trigger size previous_size=0 last_sample=$SECONDS inspected_size=0
    local measurements="$work/temperatures.tsv"
    trap 'if (( status == 0 )); then status=130; fi' INT TERM
    : > "$log"
    printf 'timestamp\tchip_id\tcelsius\tdevice_limit_c\n' > "$measurements"
    mkfifo -- "$work/input" || exit 2
    exec {input}<> "$work/input" || exit 2
    rm -f -- "$work/input"
    (
        cd -- "$work" || exit 2
        exec <&"$input" {input}>&-
        export TT_INSPECTION_BURNIN="$executable" SHELL=/bin/bash TERM=xterm COLUMNS=160 PYTHONUNBUFFERED=1
        exec timeout -k 15 "$((seconds+330))" script -qefc 'exec "$TT_INSPECTION_BURNIN"' /dev/null
    ) > "$log" 2>&1 &
    pid=$!
    viewer=
    if [[ ${burn_quiet:-0} != 1 ]]; then
        tail --pid="$pid" -n +1 -f -- "$log" >&2 &
        viewer=$!
    fi

    while kill -0 "$pid" 2>/dev/null; do
        if (( stop >= 0 )); then
            if (( SECONDS-stop >= 120 )); then
                printf '%s\n' 'Tenstorrent 종료 응답 시간이 초과됐습니다.' >> "$work/supervise.log"
                kill -TERM "$pid" 2>/dev/null || :
                if (( status == 0 )); then status=2; fi
                break
            fi
            sleep 1
            continue
        fi
        if (( status == 0 )); then
            size=$(stat -c %s -- "$log")
            if (( size > previous_size )); then
                previous_size=$size
                # Read new frames only so stale telemetry cannot satisfy the watchdog.
                samples=$(tail -c "+$((inspected_size+1))" -- "$log" | tt_burnin_samples)
                if [[ -n $samples ]]; then
                    inspected_size=$size
                    if (( start < 0 )); then start=$SECONDS; fi
                    last_sample=$SECONDS
                    awk -v at="$(timestamp)" '{print at "\t" $0}' <<< "$samples" >> "$measurements"
                    trigger=$(awk -F '\t' -v limit="$limit" '$2+0>=limit || ($3+0>0 && $2+0>=$3+0) {print; exit}' <<< "$samples")
                    if [[ -n $trigger ]]; then
                        printf '[%s] Tenstorrent 온도 한계 도달 · 공통 한계 %s °C · 칩/온도/장치 한계 %s\n' \
                            "$(timestamp)" "$limit" "$trigger" > "$work/thermal-stop.log"
                        if [[ ${burn_quiet:-0} != 1 ]]; then cat "$work/thermal-stop.log" >&2; fi
                        status=2
                    fi
                fi
            fi
            if (( status == 0 )); then
                if (( start < 0 && SECONDS-startup >= 180 || start >= 0 && SECONDS-last_sample >= 15 )); then
                    printf '%s\n' 'Tenstorrent 온도 데이터를 읽을 수 없어 종료합니다.' >> "$work/supervise.log"
                    status=2
                elif (( start < 0 || SECONDS-start < seconds )); then
                    sleep 1
                    continue
                fi
            fi
        fi
        # Answer the upstream stop prompt so the vendor code can reset the boards.
        printf '\n' >&"$input"
        stop=$SECONDS
    done
    wait "$pid" || rc=$?
    exec {input}>&-
    if [[ -n $viewer ]]; then wait "$viewer" || :; fi
    if (( status )); then exit "$status"; fi
    if (( rc || start < 0 || stop < 0 )) ||
        ! grep -Fq 'Stopping TT-Burnin workload' "$log" ||
        grep -Eq 'Traceback|Exception in thread' "$log"; then
        exit 2
    fi
}

# 버닝 시작: 성공하면 accel_burn_pid에 부하 PID를 둔다. 실패 사유는 burnin-tt/start-error.txt.
tt_burn_start() {
    local run_dir=$1 work="$1/burnin-tt" raw=raw/25_tt_burnin.log executable previous
    accel_burn_pid=
    if [[ -d $work ]]; then
        previous=$(mktemp -d -- "$run_dir/burnin-tt-previous.XXXXXXXX") || return
        mv -T -- "$work" "$previous/work" || return
        if [[ -f $run_dir/$raw ]]; then mv -- "$run_dir/$raw" "$previous/burn.terminal.log" || return; fi
    fi
    mkdir -- "$work" || return
    exec {tt_device_lock}> /run/lock/manycore-tenstorrent.lock
    if ! flock -xn "$tt_device_lock"; then
        printf '%s\n' '다른 Tenstorrent 버닝 또는 펌웨어 업데이트가 실행 중입니다.' > "$work/start-error.txt"
    elif ! executable=$(tt_burnin_executable); then
        printf '%s\n' 'TT-Burnin이 준비되지 않았습니다. setup/install-tt-burnin.sh를 실행하세요.' > "$work/start-error.txt"
    elif ! timeout -k 5 30 bash "$script_dir/inspection-lib/accelerators.sh" tenstorrent \
        > "$work/device-info.log" 2>&1; then
        printf '%s\n' 'TT-SMI가 Tenstorrent 보드를 인식하지 못해 버닝을 시작하지 않았습니다.' > "$work/start-error.txt"
        cp -- "$work/device-info.log" "$run_dir/$raw"
    fi
    if [[ -s $work/start-error.txt ]]; then
        [[ -s $run_dir/$raw ]] || cp -- "$work/start-error.txt" "$run_dir/$raw"
        return 2
    fi
    timestamp > "$work/idle-measured-at.txt"
    idle_platform_temperatures | awk -F '\t' '$1=="NPU" && $2~/^tenstorrent\// {print}' > "$work/idle.tsv" || :
    tt_burnin_supervise "$executable" "$work" "$run_dir/$raw" "$burn_seconds" "$(accel_temp_limit)" &
    accel_burn_pid=$!
}

tt_load_recorded() {
    local samples="$1/burnin-tt/temperatures.tsv" log="$1/raw/25_tt_burnin.log"
    [[ -s $samples && -s $log ]] || return 1
    awk -F '\t' 'NR>1 && NF==4 && $1!="" && $2~/^[0-9]+$/ &&
        $3~/^[0-9]+(\.[0-9]+)?$/ && $4~/^[0-9]+(\.[0-9]+)?$/ {found=1; exit}
        END {exit !found}' "$samples" && [[ -n $(tt_burnin_samples < "$log") ]]
}

# 버닝 결과를 25_burnin에 붙인다. <run_dir> <부하 종료 코드> <25_burnin을 새로 쓸지 0/1>
tt_burn_finish() {
    local run_dir=$1 rc=$2 append_result=$3 work="$1/burnin-tt" raw=raw/25_tt_burnin.log status=collected report
    if [[ -s $work/start-error.txt ]]; then
        status=error
        report=$(cat "$work/start-error.txt")
    else
        if [[ -s $work/thermal-stop.log ]]; then
            thermal_abort=1
            status=error
            cat "$work/thermal-stop.log" >> "$run_dir/$raw"
        fi
        if (( rc )); then status=error; fi
        report=$(printf 'Tenstorrent TT-Burnin · 전체 칩 · 요청 %s초 · 종료 코드 %s\n\n' "$burn_seconds" "$rc"
            awk -F '\t' 'BEGIN {print "부하 전 장치 | 센서 | 온도 (°C)"}
                {print $2 " | " $3 " | " $4}
                END {if (!NR) print "부하 전 온도 미수집"}' "$work/idle.tsv"
            printf '\n'
            awk -F '\t' 'BEGIN {print "부하 중 칩 ID | 최대 온도 (°C)"}
                NR>1 {if(!($2 in peak) || $3+0>peak[$2]+0) peak[$2]=$3}
                END {for (id in peak) print id " | " peak[id]; if(NR<=1) print "부하 중 온도 미수집"}' \
                "$work/temperatures.tsv" 2>/dev/null)
        if tt_load_recorded "$run_dir"; then
            burn_ran=1
        else
            status=error
            report+=$'\nTenstorrent 부하 진행·온도 기록 미확인'
        fi
        if grep -Fq 'Failed to set power state' "$run_dir/$raw"; then
            report+=$'\n\n''전력 상태 설정 실패 · TT-Burnin이 펌웨어 18.12.0 이상 또는 전원 사이클 확인을 요구했습니다.'
        fi
        if [[ -s $work/thermal-stop.log ]]; then report+=$'\n\n'"$(cat "$work/thermal-stop.log")"; fi
        if [[ -s $work/supervise.log ]]; then report+=$'\n\n'"$(cat "$work/supervise.log")"; fi
    fi
    report+=$'\n\n'"원본: $raw"
    if [[ -n ${tt_device_lock:-} ]]; then exec {tt_device_lock}<&-; tt_device_lock=; fi
    accel_append_burn_result tenstorrent "$status" "$raw" "$report" "$append_result"
}
