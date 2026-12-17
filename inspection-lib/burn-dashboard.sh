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

dash_alive() {
    local pid
    for pid in "$@"; do
        [[ -n $pid ]] && kill -0 "$pid" 2>/dev/null && return 0
    done
    return 1
}

# 가속기 표 (벤더 어댑터의 dash_fields). 호출한 쪽의 frame·amax에 덧붙인다.
# dash_accel_lines <work> "<벤더 id들>" <온도 한계>
dash_accel_lines() {
    local work=$1 vendors=$2 accel_limit=$3 vendor label chip pci temp limit power util perf state col row hdr shown_limit rows vendor_count=0
    for vendor in $vendors; do vendor_count=$((vendor_count+1)); done
    printf -v hdr ' %-14s %-13s %5s %5s %5s  %11s  %5s  %-14s %s' CHIP PCI TEMP MAX LIMIT 'POWER W' UTIL PERF STATE
    frame+=("${c_d}${hdr}${c0}")
    for vendor in $vendors; do
        label=$(accel_call "$vendor" label)
        if (( vendor_count > 1 )); then frame+=(" ${c_b}${label}${c0}"); fi
        rows=0
        # 빈 칸이 있어도 열이 밀리지 않게 탭을 공백이 아닌 구분자로 바꿔 읽는다.
        while IFS=$'\037' read -r chip pci temp limit power util perf state; do
            [[ -n $chip ]] || continue
            temp=${temp%.*}
            [[ $temp =~ ^[0-9]+$ ]] || temp=-
            if [[ $temp != - ]] && (( temp > ${amax[$vendor/$chip]:--1} )); then amax[$vendor/$chip]=$temp; fi
            shown_limit=$accel_limit
            limit=${limit%.*}
            if [[ $limit =~ ^[0-9]+$ ]] && (( limit > 0 && limit < shown_limit )); then shown_limit=$limit; fi
            col=$c_g
            if [[ $temp != - ]]; then
                (( temp >= shown_limit - 10 )) && col=$c_y
                (( temp >= shown_limit - 2 )) && col=$c_r
            fi
            printf -v row ' %-14s %-13s %s%5s%s %5s %5s  %11s  %5s  %-14s %s' "${chip:0:14}" "${pci:--}" "$col" "$temp" "$c0" \
                "${amax[$vendor/$chip]:--}" "$shown_limit" "${power:--}" "${util:--}" "${perf:--}" "${state:--}"
            frame+=("$row")
            rows=$((rows+1))
        done < <(accel_dash_fields "$vendor" "$work" | tr '\t' '\037')
        if (( ! rows )); then frame+=(" ${c_d}${label} 온도 읽는 중 (도구 없음 또는 응답 없음)${c0}"); fi
    done
}

# PCIe 링크 세대·폭 (한 줄에 4개). 최대보다 낮으면 노랑. dash_pcie_lines <주소들…>
dash_pcie_lines() {
    local link_addr pa pg pw pmg pmw pitem pline= pcount=0 col below
    for link_addr in "$@"; do
        IFS=$'\037' read -r pa pg pw pmg pmw < <(accel_pcie_link "$link_addr" | tr '\t' '\037')
        col=$c_g
        below=0
        [[ $pmg != - && ( $pg != "$pmg" || $pw != "$pmw" ) ]] && below=1
        (( below )) && col=$c_y
        pitem="${pa#0000:} ${col}${pg} ${pw:--}${c0}"
        (( below )) && pitem+="${c_d}(최대 ${pmg} ${pmw})${c0}"
        if (( pcount && pcount % 4 == 0 )); then frame+=("$pline"); pline=; fi
        if [[ -z $pline ]]; then
            if (( pcount )); then pline='       '; else pline=" ${c_b}PCIe${c0}  "; fi
        else
            pline+='  ·  '
        fi
        pline+=$pitem
        pcount=$((pcount+1))
    done
    (( pcount )) && frame+=("$pline")
    return 0
}

# 화면 그리기: tty면 제자리 갱신, 아니면 아무것도 하지 않는다
dash_draw() {
    local line
    (( tty )) || return 0
    (( prev > 0 )) && printf '\e[%dA' "$prev" >&3
    for line in "${frame[@]}"; do printf '%s\e[K\n' "$line" >&3; done
    # 줄 수가 줄면 앞 프레임의 남은 줄을 지운다(아래로 밀린 줄이 겹쳐 보이지 않게)
    printf '\e[J' >&3
    prev=${#frame[@]}
}

dash_accel_max() { (( ${#amax[@]} )) && printf '%s\n' "${amax[@]}" | sort -n | tail -n 1 || printf '%s' -; }

# burn_dashboard_loop <work> "<부하 중인 가속기 벤더 id>" "<가속기 부하 PID>" <cpu_pid> <mem_pid> <disk_pid>
# 가속기 행은 벤더 어댑터(accel_dash_fields)에서, 시스템 행(CPU·RAM·DIMM·디스크·BMC)은 hw-panel.sh에서 받아 그린다.
burn_dashboard_loop() {
    local work=$1 vendors=$2 accel_pids=$3 cpu_pid=$4 mem_pid=$5 disk_pid=$6
    local tty=0 start=$SECONDS el rem pct prev=0 line last_note=-30 title host accel_limit
    local hwp_cpu_note hwp_mem_note hwp_disk_note
    local -a frame=() pcie_addrs=()
    local -A amax=()
    local c_r=$'\e[31m' c_g=$'\e[32m' c_y=$'\e[33m' c_c=$'\e[36m' c_d=$'\e[2m' c_b=$'\e[1m' c0=$'\e[0m'
    local rule='────────────────────────────────────────────────────────────────────────────────────────────'
    accel_limit=$(accel_temp_limit)
    # 부하 중인 가속기의 PCIe 주소 (링크 세대·폭을 부하 중에 다시 읽는다. 유휴 때는 절전으로 낮게 보일 수 있음)
    local link_addr link_vendor
    while IFS=$'\t' read -r link_vendor link_addr; do
        [[ " $vendors " == *" $link_vendor "* && -n $link_addr ]] && pcie_addrs+=("$link_addr")
    done < <(accel_pci_addresses)
    title='SW 검수 번인'; host=$(hostname)
    if (( ${burn_phase_only:-0} )); then
        title='초기검수 번인'
    elif [[ -n ${serial:-} && $serial != unknown ]]; then
        host=$serial
    fi
    if burn_dashboard_wanted; then tty=1; fi
    # BMC 센서는 온도 감시가 5초마다 받는 파일을 그대로 쓴다 (BMC 추가 조회 없음)
    hw_panel_start "$work/hwmon" "$work/dimm-ipmi-load.txt"
    exec 3>/dev/null
    if (( tty )); then exec 3>/dev/tty; printf '\e[?25l\e[?7l' >&3; fi
    trap 'hw_panel_stop; if (( tty )); then printf "\e[?25h\e[?7h" >&3; fi; exit 0' TERM INT
    while :; do
        el=$(( SECONDS - start ))
        rem=$(( burn_seconds - el ))
        (( rem < 0 )) && rem=0
        pct=$(( el * 100 / (burn_seconds > 0 ? burn_seconds : 1) ))
        (( pct > 100 )) && pct=100
        frame=()
        frame+=("$rule")
        frame+=(" ${c_c}DEEPGadget ${title}${c0} · ${c_b}${host}${c0}   경과 $(dash_hms "$el") / $(dash_hms "$burn_seconds")   남은 $(dash_hms "$rem")")
        frame+=(" $(dash_bar "$pct" 46) ${pct}%")
        frame+=("$rule")
        if [[ -n $vendors ]]; then
            dash_accel_lines "$work" "$vendors" "$accel_limit"
            dash_pcie_lines "${pcie_addrs[@]}"
            if ! dash_alive $accel_pids; then frame+=(" ${c_y}가속기 부하 종료${c0}"); fi
            frame+=("$rule")
        fi
        # 부하 상태 문구 (시스템 행 옆에 붙는다)
        hwp_cpu_note= hwp_mem_note= hwp_disk_note=
        if [[ -n $cpu_pid ]]; then
            if dash_alive "$cpu_pid"; then
                hwp_cpu_note="${cpu_tool:-stress} ${cpu_workers:-$(nproc)} threads"
                [[ ${cpu_tool:-} == stress-ng ]] && hwp_cpu_note+=" · matrixprod"
            else
                hwp_cpu_note="${c_d}부하 끝${c0}"
            fi
        elif (( ! ${burn_phase_only:-0} )); then
            hwp_cpu_note="${c_d}부하 없음${c0}"
        fi
        if [[ -n $mem_pid ]]; then
            if dash_alive "$mem_pid"; then
                hwp_mem_note="부하 ${memory_allocation_mib:-?} MiB · ${memory_tool:-stress} 워커 ${memory_workers:-1}개"
                [[ ${memory_tool:-} == stress-ng ]] && hwp_mem_note+=" · 쓰기 후 검증"
                if [[ -r $work/memory.log ]] && grep -Eq '^stress-ng: fail:' "$work/memory.log"; then hwp_mem_note+="  ${c_r}검증 오류 발생${c0}"; fi
            else
                hwp_mem_note="${c_d}시험 끝${c0}"
            fi
        elif (( ! ${burn_phase_only:-0} )); then
            hwp_mem_note="${c_d}부하 생략${c0}"
        fi
        if [[ -n $disk_pid ]]; then
            if dash_alive "$disk_pid"; then hwp_disk_note="NVMe 부하: fio ${fio_profile:-heat} · ${#nvme_mounts[@]}개"; if (( ${fio_readonly:-0} )); then hwp_disk_note+=" · 읽기 전용"; fi; else hwp_disk_note="${c_d}fio 끝${c0}"; fi
        elif (( ! ${burn_phase_only:-0} )); then
            hwp_disk_note="${c_d}NVMe 부하 없음${c0}"
        fi
        hw_panel_lines
        if [[ -s $work/thermal-stop.log ]]; then
            frame+=(" ${c_r}$(head -n 1 -- "$work/thermal-stop.log")${c0}")
        fi
        frame+=("$rule")
        frame+=(" ${c_d}원본 출력: ${work}/  ·  Ctrl-C 버닝 취소${c0}")
        dash_draw
        if (( el - last_note >= 30 )); then
            last_note=$el
            printf -v line '[%s] 경과 %s · CPU %s°C · NVMe %s°C · 가속기 최고 %s°C' "$(date +%H:%M:%S)" "$(dash_hms "$el")" \
                "${hwp_cpu_temp:--}" "${hwp_nvme_text:--}" "$(dash_accel_max)"
            if (( tty )); then printf '%s\n' "$line" >> "$work/dashboard.log"; else printf '%s\n' "$line" >&2; fi
        fi
        dash_alive $accel_pids "$cpu_pid" "$mem_pid" "$disk_pid" || break
        sleep 2
    done
    hw_panel_stop
    if (( tty )); then printf '\e[?25h\e[?7h' >&3; fi
}

# 단독 HW 모니터: run-inspection.sh monitor [-n 초] [--once]
# 부하 없이 번인 화면과 같은 표(가속기·PCIe·CPU·RAM·DIMM·디스크·BMC)를 n초마다 다시 그린다. Ctrl-C로 끝낸다.
hw_monitor() {
    local interval=2 once=0 tty=0 prev=0 line host vendors= accel_limit state_dir
    local -a frame=() pcie_addrs=()
    local -A amax=()
    local c_r=$'\e[31m' c_g=$'\e[32m' c_y=$'\e[33m' c_c=$'\e[36m' c_d=$'\e[2m' c_b=$'\e[1m' c0=$'\e[0m'
    local rule='────────────────────────────────────────────────────────────────────────────────────────────'
    local hwp_cpu_note= hwp_mem_note= hwp_disk_note=
    while (( $# )); do
        case "$1" in
            -n|--interval) [[ ${2:-} =~ ^[0-9]+$ ]] && (( $2 >= 1 )) || { printf '%s\n' '-n에는 1 이상의 초를 지정하세요.' >&2; return 2; }
                interval=$2; shift 2 ;;
            --once) once=1; shift ;;
            -h|--help)
                printf '%s\n' '사용 형식: [sudo] bash run-inspection.sh monitor [-n 초] [--once]' \
                    '  -n 초     갱신 간격 (기본 2초)' '  --once    한 번만 출력하고 종료 (색 없음, 파이프·로그용)' \
                    '  root로 실행하면 BMC 센서(ipmitool), CPU 전력(RAPL), NVMe 스로틀 카운터(nvme smart-log)까지 표시합니다.'
                return 0 ;;
            *) printf '알 수 없는 옵션: %s\n' "$1" >&2; return 2 ;;
        esac
    done
    accelerators=$(detect_accelerators 2>/dev/null) || accelerators=
    vendors=$(accel_present | tr '\n' ' ')
    vendors=${vendors% }
    burn_phase_only=0 gpu_temp_limit=${gpu_temp_limit:-75}
    accel_limit=$(accel_temp_limit)
    local link_vendor link_addr
    while IFS=$'\t' read -r link_vendor link_addr; do
        [[ -n $link_addr ]] && pcie_addrs+=("$link_addr")
    done < <(accel_pci_addresses)
    host=$(hostname)
    state_dir=$(mktemp -d "${TMPDIR:-/tmp}/dg-monitor.XXXXXX") || return
    if (( ! once )) && burn_dashboard_wanted; then tty=1; fi
    if (( ! tty )); then c_r= c_g= c_y= c_c= c_d= c_b= c0= hwp_c_r= hwp_c_g= hwp_c_y= hwp_c_d= hwp_c_b= hwp_c0=; fi
    hw_panel_start "$state_dir"
    exec 3>/dev/null
    if (( tty )); then exec 3>/dev/tty; printf '\e[?25l\e[?7l' >&3; fi
    trap 'hw_panel_stop; rm -rf -- "$state_dir"; if (( tty )); then printf "\e[?25h\e[?7h\n" >&3; fi; exit 0' TERM INT
    # 사용률·전력·IO는 두 번 읽은 차이로 계산하므로 첫 화면 전에 한 번 읽어 둔다
    frame=(); hw_panel_lines >/dev/null 2>&1; sleep 1
    while :; do
        frame=()
        frame+=("$rule")
        frame+=(" ${c_c}DEEPGadget HW 모니터${c0} · ${c_b}${host}${c0}   $(date '+%F %T')   ${interval}초 간격")
        frame+=("$rule")
        if [[ -n $vendors ]]; then
            dash_accel_lines "$state_dir" "$vendors" "$accel_limit"
            dash_pcie_lines "${pcie_addrs[@]}"
            frame+=("$rule")
        fi
        hw_panel_lines
        frame+=("$rule")
        if (( tty )); then
            frame+=(" ${c_d}Ctrl-C 종료${c0}")
            dash_draw
        else
            printf '%s\n' "${frame[@]}"
        fi
        (( once )) && break
        sleep "$interval"
    done
    hw_panel_stop
    rm -rf -- "$state_dir"
    if (( tty )); then printf '\e[?25h\e[?7h' >&3; fi
}
