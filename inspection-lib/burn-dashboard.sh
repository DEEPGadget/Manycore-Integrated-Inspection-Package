#!/usr/bin/env bash
# 번인 중 화면: 터미널에 표 하나만 제자리에서 다시 그린다(prodtech run-burnin.sh 방식).
# - 터미널(/dev/tty)이 있으면 대시보드를 그리고, 부하 도구 출력과 감시 메시지는 로그 파일로만 보낸다.
# - 터미널이 없으면(재부팅 후 서비스 실행 등) 30초마다 한 줄 요약을 stderr로 남긴다.
# - MANYCORE_PLAIN_BURN=1 이면 예전처럼 원본 출력을 그대로 흘린다.

burn_dashboard_wanted() {
    [[ ${MANYCORE_PLAIN_BURN:-0} != 1 ]] || return 1
    { : > /dev/tty; } 2>/dev/null
}

dash_hms() {
    local s=${1:-0}
    (( s < 0 )) && s=0
    printf '%02d:%02d:%02d' $(( s / 3600 )) $(( s % 3600 / 60 )) $(( s % 60 ))
}

dash_bar() {
    local pct=$1 width=$2 filled i out=
    filled=$(( pct * width / 100 ))
    (( filled > width )) && filled=$width
    for (( i = 0; i < filled; i++ )); do out+='█'; done
    for (( i = filled; i < width; i++ )); do out+='░'; done
    printf '%s' "$out"
}

# gadget-burn.csv 에서 GPU별 마지막 행의 TFLOPS·Peak% (열 이름으로 찾는다)
dash_gadget_latest() {
    local csv=$1
    [[ -s $csv ]] || return 0
    tail -n 400 -- "$csv" | awk -F, -v header="$(grep -m1 '^timestamp,' "$csv")" '
        BEGIN {n=split(header, h, ","); for (i=1; i<=n; i++) col[h[i]]=i}
        /^#/ || /^timestamp,/ || !("gpu_id" in col) || !("tflops" in col) {next}
        {id=$(col["gpu_id"]); tf[id]=$(col["tflops"]); pk[id]=("peak_pct" in col ? $(col["peak_pct"]) : "-")}
        END {for (id in tf) print id, tf[id], (pk[id]=="" ? "-" : pk[id])}'
}

# NVMe 온도: sensors 의 nvme-pci-* 블록 Composite 값
dash_nvme_temps() {
    LC_ALL=C timeout -k 1 3 sensors 2>/dev/null | awk '
        /^nvme-pci-/ {chip=$1; sub(/^nvme-pci-/, "", chip); next}
        /^$/ {chip=""}
        chip != "" && /^Composite:/ {
            v=$2; sub(/^\+/, "", v); sub(/°C.*/, "", v); sub(/\..*/, "", v)
            printf "%s%s", (n++ ? "/" : ""), v
        }'
}

dash_cpu_temp() {
    LC_ALL=C timeout -k 1 3 sensors 2>/dev/null | awk -F: '
        /^(Tctl|Package id [0-9]+):/ {v=$2; sub(/^[[:space:]]*\+?/, "", v); sub(/[^0-9.].*/, "", v); if (v+0 > m) m=v+0; f=1}
        END {if (f) printf "%d", m}'
}

# BMC 전압: 번인 중 DIMM 온도 감시가 5초마다 받아 두는 ipmitool sensor 출력을 다시 쓴다(BMC 추가 조회 없음).
# 출력: "이름<TAB>값<TAB>상태" (상태 ok / nc / cr / nr …) — 임계값을 벗어난 것부터
dash_bmc_voltages() {
    local source=$1
    [[ -s $source ]] || return 0
    awk -F'|' '
        {for (i=1; i<=4; i++) gsub(/^[[:space:]]+|[[:space:]]+$/, "", $i)}
        tolower($3) ~ /^volts?$/ && $2 ~ /^-?[0-9]+(\.[0-9]+)?$/ {
            row=sprintf("%s\t%.2f\t%s", $1, $2+0, tolower($4))
            if (tolower($4) == "ok") ok[++n]=row; else print row
        }
        END {for (i=1; i<=n; i++) print ok[i]}' "$source"
}

dash_alive() {
    local pid
    for pid in "$@"; do
        [[ -n $pid ]] && kill -0 "$pid" 2>/dev/null && return 0
    done
    return 1
}

# burn_dashboard_loop <work> <nvidia> <gpu_pid> <cpu_pid> <mem_pid> <disk_pid>
burn_dashboard_loop() {
    local work=$1 nvidia=$2 gpu_pid=$3 cpu_pid=$4 mem_pid=$5 disk_pid=$6
    local last_volts= tty=0 start=$SECONDS el rem pct rows prev=0 line hdr cpu nvme nvme_max=-1 cpu_max=-1 last_note=-30
    local -a frame=()
    local -A gmax=() tflops=() peak=()
    local c_r=$'\e[31m' c_g=$'\e[32m' c_y=$'\e[33m' c_c=$'\e[36m' c_d=$'\e[2m' c_b=$'\e[1m' c0=$'\e[0m'
    local rule='────────────────────────────────────────────────────────────────────────────────'
    local reasons=clocks_event_reasons
    if burn_dashboard_wanted; then tty=1; fi
    if (( nvidia )) && ! nvidia-smi --help-query-gpu 2>/dev/null | grep -q 'clocks_event_reasons'; then
        reasons=clocks_throttle_reasons
    fi
    exec 3>/dev/null
    if (( tty )); then exec 3>/dev/tty; printf '\e[?25l\e[?7l' >&3; fi
    trap 'if (( tty )); then printf "\e[?25h\e[?7h" >&3; fi; exit 0' TERM INT
    while :; do
        el=$(( SECONDS - start ))
        rem=$(( burn_seconds - el ))
        pct=$(( el * 100 / (burn_seconds > 0 ? burn_seconds : 1) ))
        (( pct > 100 )) && pct=100
        cpu=$(dash_cpu_temp)
        [[ -n $cpu ]] && (( cpu > cpu_max )) && cpu_max=$cpu
        nvme=$(dash_nvme_temps)
        for line in ${nvme//\// }; do (( line > nvme_max )) && nvme_max=$line; done
        frame=()
        frame+=("$rule")
        frame+=(" ${c_c}DEEPGadget SW 검수 번인${c0} · ${c_b}$( [[ -n ${serial:-} && $serial != unknown ]] && printf '%s' "$serial" || hostname)${c0}   경과 $(dash_hms "$el") / $(dash_hms "$burn_seconds")   남은 $(dash_hms "$rem")")
        frame+=(" $(dash_bar "$pct" 46) ${pct}%")
        frame+=("$rule")
        if (( nvidia )); then
            tflops=(); peak=()
            while read -r line hdr rows; do
                [[ -n $line ]] || continue
                tflops[$line]=$hdr; peak[$line]=$rows
            done < <(dash_gadget_latest "$work/gadget-burn.csv")
            printf -v hdr ' %3s  %-13s %5s %5s  %13s  %5s  %8s  %6s  %s' GPU 'PCI' TEMP MAX 'POWER W' UTIL TFLOPS PEAK THROTTLE
            frame+=("${c_d}${hdr}${c0}")
            local idx temp pw pl util bus sw hw brake mark col row
            while IFS=, read -r idx temp pw pl util bus sw hw brake; do
                idx=${idx// /}; temp=${temp// /}; pw=${pw// /}; pl=${pl// /}; util=${util// /}
                bus=${bus// /}; bus=${bus,,}; bus=${bus: -12}
                [[ $idx =~ ^[0-9]+$ ]] || continue
                if [[ ${burn_gpus:-all} != all && ,$burn_gpus, != *,$idx,* ]]; then continue; fi
                [[ $temp =~ ^[0-9]+$ ]] && (( temp > ${gmax[$idx]:--1} )) && gmax[$idx]=$temp
                mark=-
                [[ ${brake// /} == Active ]] && mark=PWR
                [[ ${sw// /} == Active || ${hw// /} == Active ]] && mark=THERM
                col=$c_g
                [[ $temp =~ ^[0-9]+$ ]] && (( temp >= 80 )) && col=$c_y
                [[ $temp =~ ^[0-9]+$ ]] && (( temp >= ${gpu_temp_limit:-75} - 2 )) && col=$c_r
                printf -v row ' %3s  %-13s %s%5s%s %5s  %13s  %4s%%  %8s  %6s  %s' "$idx" "$bus" "$col" "$temp" "$c0" \
                    "${gmax[$idx]:--}" "${pw%.*}/${pl%.*}" "$util" "${tflops[$idx]:--}" "${peak[$idx]:--}" "$mark"
                frame+=("$row")
            done < <(LC_ALL=C timeout -k 1 4 nvidia-smi \
                --query-gpu=index,temperature.gpu,power.draw,enforced.power.limit,utilization.gpu,pci.bus_id,$reasons.sw_thermal_slowdown,$reasons.hw_thermal_slowdown,$reasons.hw_power_brake_slowdown \
                --format=csv,noheader,nounits 2>/dev/null)
            if ! dash_alive "$gpu_pid"; then frame+=(" ${c_y}GPU 부하 종료${c0}"); fi
        fi
        line=" ${c_b}CPU${c0}   ${cpu:--}°C (max ${cpu_max/#-1/-}°C)   "
        if [[ -n $cpu_pid ]]; then
            if dash_alive "$cpu_pid"; then line+="${cpu_tool:-stress} ${cpu_workers:-$(nproc)} threads"; [[ ${cpu_tool:-} == stress-ng ]] && line+=" · matrixprod"; else line+="${c_d}부하 끝${c0}"; fi
        else
            line+="${c_d}부하 없음${c0}"
        fi
        frame+=("$line")
        line=" ${c_b}RAM${c0}   "
        if [[ -n $mem_pid ]]; then
            if dash_alive "$mem_pid"; then
                line+="${memory_allocation_mib:-?} MiB · ${memory_tool:-stress} 워커 ${memory_workers:-1}개"
                [[ ${memory_tool:-} == stress-ng ]] && line+=" · 쓰기 후 검증"
                if [[ -r $work/memory.log ]] && grep -Eq '^stress-ng: fail:' "$work/memory.log"; then line+="  ${c_r}검증 오류 발생${c0}"; fi
            else
                line+="${c_d}시험 끝${c0}"
            fi
        else
            line+="${c_d}생략${c0}"
        fi
        frame+=("$line")
        line=" ${c_b}NVMe${c0}  ${nvme:--}°C (max ${nvme_max/#-1/-}°C)   "
        if [[ -n $disk_pid ]]; then
            if dash_alive "$disk_pid"; then line+="fio ${fio_profile:-heat} · ${#nvme_mounts[@]}개"; else line+="${c_d}fio 끝${c0}"; fi
        else
            line+="${c_d}부하 없음${c0}"
        fi
        frame+=("$line")
        local vname vval vstat vcol vitem vline= vcount=0 vbad=0 volts
        # BMC 조회가 파일을 다시 쓰는 동안엔 비어 보일 수 있어 마지막으로 읽은 값을 유지한다
        volts=$(dash_bmc_voltages "$work/dimm-ipmi-load.txt")
        if [[ -n $volts ]]; then last_volts=$volts; fi
        while IFS=$'\t' read -r vname vval vstat; do
            [[ -n $vname ]] || continue
            vcol=$c_g
            case "$vstat" in
                ok) ;;
                nc) vcol=$c_y; vbad=1 ;;
                cr|nr|lcr|ucr|lnr|unr) vcol=$c_r; vbad=1 ;;
                *) vcol=$c_d ;;
            esac
            printf -v vitem '%s %s%s%s' "$vname" "$vcol" "$vval" "$c0"
            if (( vcount >= 15 )); then vcount=$((vcount+1)); continue; fi
            if (( vcount && vcount % 5 == 0 )); then frame+=("$vline"); vline=; fi
            if [[ -z $vline ]]; then
                if (( vcount )); then vline='       '; else vline=" ${c_b}BMC V${c0} "; fi
            else
                vline+='  ·  '
            fi
            vline+=$vitem
            vcount=$((vcount+1))
        done <<< "$last_volts"
        if (( vcount )); then
            (( vcount > 15 )) && vline+="  ${c_d}외 $((vcount-15))개${c0}"
            frame+=("$vline")
            if (( vbad )); then frame+=("       ${c_y}임계값 벗어난 전압 있음 · burnin/dimm-ipmi-load.txt 확인${c0}"); fi
        else
            frame+=(" ${c_b}BMC V${c0} ${c_d}전압 센서 읽는 중 또는 없음${c0}")
        fi
        if [[ -s $work/thermal-stop.log ]]; then
            frame+=(" ${c_r}$(head -n 1 -- "$work/thermal-stop.log")${c0}")
        fi
        frame+=("$rule")
        frame+=(" ${c_d}원본 출력: ${work}/  ·  Ctrl-C 버닝 취소${c0}")
        if (( tty )); then
            (( prev > 0 )) && printf '\e[%dA' "$prev" >&3
            for line in "${frame[@]}"; do printf '%s\e[K\n' "$line" >&3; done
            # 줄 수가 줄면 앞 프레임의 남은 줄을 지운다(아래로 밀린 줄이 겹쳐 보이지 않게)
            printf '\e[J' >&3
            prev=${#frame[@]}
        fi
        if (( el - last_note >= 30 )); then
            last_note=$el
            printf -v line '[%s] 경과 %s · CPU %s°C · NVMe %s°C · GPU 최고 %s°C' "$(date +%H:%M:%S)" "$(dash_hms "$el")" \
                "${cpu:--}" "${nvme:--}" "$(printf '%s\n' "${gmax[@]}" | sort -n | tail -n 1)"
            if (( tty )); then printf '%s\n' "$line" >> "$work/dashboard.log"; else printf '%s\n' "$line" >&2; fi
        fi
        dash_alive "$gpu_pid" "$cpu_pid" "$mem_pid" "$disk_pid" || break
        sleep 2
    done
    if (( tty )); then printf '\e[?25h\e[?7h' >&3; fi
}
