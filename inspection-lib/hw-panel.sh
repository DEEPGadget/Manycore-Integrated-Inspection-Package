#!/usr/bin/env bash
# 공용 HW 패널: 번인 대시보드와 monitor 모드가 같은 시스템 상태 줄을 그린다 (dg-hwmon.py 항목 기준).
# - CPU 사용률·온도·패키지 전력(RAPL), 클럭·쓰로틀링, RAM·스왑, BMC DIMM 온도
# - 디스크별 온도·장치 임계값(WCTEMP/CCTEMP)·읽기/쓰기 MB/s·IOPS·busy%, NVMe 스로틀 카운터(smart-log)
# - BMC 전압·온도·팬 (ok/nc/cr 상태 색)
# hw_panel_lines는 호출한 쪽의 frame 배열에 줄을 덧붙인다. 상태는 hwp_* 전역 변수에 둔다.

# 테스트용으로 sysfs·procfs 위치를 바꿀 수 있다
hwp_sys=${MANYCORE_HWP_SYS:-/sys} hwp_proc=${MANYCORE_HWP_PROC:-/proc}
hwp_c_r=$'\e[31m' hwp_c_g=$'\e[32m' hwp_c_y=$'\e[33m' hwp_c_d=$'\e[2m' hwp_c_b=$'\e[1m' hwp_c0=$'\e[0m'

hwp_now_us() { local t=${EPOCHREALTIME//[!0-9]/}; printf '%s' "${t:-$(( SECONDS * 1000000 ))}"; }

# hw_panel_start <상태 폴더> [BMC 센서 파일]
# BMC 파일을 주면(번인 중에는 온도 감시가 5초마다 받는 파일) 그것을 읽고, 없으면 ipmitool sensor를 5초마다 따로 받는다.
# NVMe 스로틀 카운터(nvme smart-log)는 10초마다 받는다. 둘 다 root와 도구가 있을 때만 돈다.
hw_panel_start() {
    local parent=$BASHPID
    hwp_dir=$1 hwp_ipmi=${2:-} hwp_ipmi_hint=${2:-ipmitool sensor}
    hwp_bg=() hwp_cpu_prev= hwp_cpu_max=-1 hwp_t_prev= hwp_cpu_temp= hwp_nvme_text= hwp_cpu_clock=
    declare -gA hwp_rapl_prev=() hwp_disk_prev=() hwp_temp_max=() hwp_smart_base=()
    hwp_cpu_base=$(cpu_base_mhz) || hwp_cpu_base=
    # 번인 중에는 부하 시작 전에 받아 둔 카운터(hwp_throttle_base)와 비교하고, 없으면 지금 값이 기준이다
    hwp_throttle_ref=${hwp_throttle_base:-$(cpu_throttle_counts)} || hwp_throttle_ref=
    mkdir -p -- "$hwp_dir" 2>/dev/null || :
    if [[ -z $hwp_ipmi ]] && command -v ipmitool >/dev/null; then
        hwp_ipmi=$hwp_dir/ipmi-sensor.txt
        (
            while kill -0 "$parent" 2>/dev/null; do
                if ipmi_sensor_read 30 > "$hwp_ipmi.tmp" 2>/dev/null; then
                    mv -f -- "$hwp_ipmi.tmp" "$hwp_ipmi"
                fi
                sleep 5
            done
        ) &
        hwp_bg+=("$!")
    fi
    if command -v nvme >/dev/null && (( EUID == 0 )) && compgen -G "$hwp_sys/class/nvme/nvme*" >/dev/null; then
        (
            while kill -0 "$parent" 2>/dev/null; do
                hw_panel_smart_snapshot > "$hwp_dir/nvme-smart.tsv.tmp" 2>/dev/null &&
                    mv -f -- "$hwp_dir/nvme-smart.tsv.tmp" "$hwp_dir/nvme-smart.tsv"
                sleep 10
            done
        ) &
        hwp_bg+=("$!")
    fi
}

hw_panel_stop() {
    local pid
    for pid in "${hwp_bg[@]}"; do kill "$pid" 2>/dev/null || :; done
    hwp_bg=()
}

# 컨트롤러별 "nvme0<TAB>warn분<TAB>crit분<TAB>TMT1횟수<TAB>TMT1초<TAB>TMT2횟수<TAB>TMT2초"
hw_panel_smart_snapshot() {
    local ctrl name json
    for ctrl in ${hwp_sys}/class/nvme/nvme*; do
        name=${ctrl##*/}
        json=$(LC_ALL=C timeout -k 1 5 nvme smart-log "/dev/$name" -o json 2>/dev/null) || continue
        awk -v name="$name" '
            {
                while (match($0, /"[a-z0-9_]+"[[:space:]]*:[[:space:]]*[0-9]+/)) {
                    kv=substr($0, RSTART, RLENGTH); $0=substr($0, RSTART+RLENGTH)
                    key=kv; sub(/^"/, "", key); sub(/".*/, "", key)
                    val=kv; sub(/.*:[[:space:]]*/, "", val); v[key]=val
                }
            }
            END {
                printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\n", name,
                    ("warning_temp_time" in v ? v["warning_temp_time"] : "-"),
                    ("critical_comp_time" in v ? v["critical_comp_time"] : "-"),
                    ("thm_temp1_trans_count" in v ? v["thm_temp1_trans_count"] : "-"),
                    ("thm_temp1_total_time" in v ? v["thm_temp1_total_time"] : "-"),
                    ("thm_temp2_trans_count" in v ? v["thm_temp2_trans_count"] : "-"),
                    ("thm_temp2_total_time" in v ? v["thm_temp2_total_time"] : "-")
            }' <<< "$json"
    done
}

# 증가분 표시: 값이 기준보다 크면 "값(+차이)"를 색으로
hwp_delta() {
    local v=$1 bv=$2 c=$3
    if [[ $v =~ ^[0-9]+$ && $bv =~ ^[0-9]+$ ]] && (( v > bv )); then
        printf '%s%s(+%s)%s' "$c" "$v" $(( v - bv )) "$hwp_c0"
    else
        printf '%s' "$v"
    fi
}

# 밀리°C 파일 → 정수 °C
hwp_milli() {
    local v
    [[ -r $1 ]] && IFS= read -r v < "$1" 2>/dev/null && [[ $v =~ ^-?[0-9]+$ ]] && printf '%d' $(( v / 1000 ))
}

hwp_first() { local f; for f in "$@"; do [[ -e $f ]] && { printf '%s' "$f"; return 0; }; done; return 1; }

# ── 공용 센서 파서 (온도 감시·유휴 온도·DIMM 기록·HW 패널이 같이 쓴다) ──

# CPU 온도 센서: "센서<TAB>°C" (lm-sensors의 Tctl·Tdie·Package id N·Core N)
cpu_sensor_temps() {
    # 부하 전 저장한 sensors 로그와 실시간 측정에 같은 센서·숫자 판정을 쓴다.
    if (( $# )); then cat -- "$1"; else LC_ALL=C timeout -k 1 4 sensors 2>/dev/null; fi |
        awk -F: -v saved="$#" '
        /^(Tctl|Tdie|Package id [0-9]+|Core [0-9]+):/ {
            value=$2
            sub(/^[[:space:]]*\+?/, "", value)
            if (match(value, /^[0-9]+(\.[0-9]+)?/)) {
                print $1 "\t" substr(value,RSTART,RLENGTH)
                found=1
            }
        }
        END {if (saved && !found) exit 1}'
}

# CPU 클럭: "평균 최저 최고" MHz (스레드별). x86 커널은 /proc/cpuinfo에 실제 동작 클럭(APERF/MPERF)을 보여 준다.
cpu_clock_mhz() {
    {
        awk -F: '/^cpu MHz/ {print $2+0}' "$hwp_proc/cpuinfo" 2>/dev/null | grep . ||
            cat "$hwp_sys"/devices/system/cpu/cpu[0-9]*/cpufreq/scaling_cur_freq 2>/dev/null | awk '{print $1/1000}'
    } | awk '$1>0 {if (!n || $1<min) min=$1; if ($1>max) max=$1; sum+=$1; n++}
        END {if (!n) exit 1; printf "%d %d %d", sum/n+0.5, min+0.5, max+0.5}'
}

# CPU 기준(base) 클럭 MHz: intel_pstate → ACPI CPPC → acpi-cpufreq의 부스트 제외 최고 단계 → 모델명의 "@ 2.80GHz"
cpu_base_mhz() {
    local cpu=$hwp_sys/devices/system/cpu
    awk '$1>0 {sum+=$1/1000; n++} END {if (!n) exit 1; printf "%d", sum/n+0.5}' \
        <(cat "$cpu"/cpu[0-9]*/cpufreq/base_frequency 2>/dev/null) && return
    awk '$1>0 {sum+=$1; n++} END {if (!n) exit 1; printf "%d", sum/n+0.5}' \
        <(cat "$cpu"/cpu[0-9]*/acpi_cppc/nominal_freq 2>/dev/null) && return
    awk '{for (i=1; i<=NF; i++) if ($i>max) max=$i} END {if (!max) exit 1; printf "%d", max/1000}' \
        <(cat "$cpu"/cpu0/cpufreq/scaling_available_frequencies 2>/dev/null) && return
    awk '/^model name/ && match($0, /@ *[0-9.]+GHz/) {
            v=substr($0, RSTART+1, RLENGTH-4); printf "%d", v*1000+0.5; found=1; exit
        } END {exit !found}' "$hwp_proc/cpuinfo" 2>/dev/null
}

# CPU 열 쓰로틀링 누적 카운터(부팅 후): "패키지횟수 코어횟수 패키지누적ms".
# Intel만 있다(thermal_throttle). AMD처럼 카운터가 없으면 아무것도 출력하지 않고 1을 돌려준다.
# 같은 패키지·코어의 스레드는 같은 사건을 각자 세므로 가장 큰 값만 더한다.
cpu_throttle_counts() {
    local -a dirs=("$hwp_sys"/devices/system/cpu/cpu[0-9]*/thermal_throttle)
    [[ -d ${dirs[0]} ]] || return 1
    awk '
        function rd(file, value) {value=""; if ((getline value < file) < 0) value=""; close(file); return value+0}
        BEGIN {
            for (i=1; i<ARGC; i++) {
                dir=ARGV[i]; cpu=dir; sub(/\/thermal_throttle$/, "", cpu)
                pkg=rd(cpu "/topology/physical_package_id"); core=pkg ":" rd(cpu "/topology/core_id")
                v=rd(dir "/package_throttle_count"); if (v>p[pkg]) p[pkg]=v
                v=rd(dir "/package_throttle_total_time_ms"); if (v>t[pkg]) t[pkg]=v
                v=rd(dir "/core_throttle_count"); if (v>c[core]) c[core]=v
            }
            for (k in p) ps+=p[k]
            for (k in c) cs+=c[k]
            for (k in t) ts+=t[k]
            printf "%d %d %d", ps, cs, ts
        }' "${dirs[@]}"
}

# 열 카운터 증가분 문구. 늘지 않았으면 1, 비교할 값이 없으면 2. cpu_throttle_delta "<이전>" "<지금>"
cpu_throttle_delta() {
    local -a a b
    read -r -a a <<< "$1"; read -r -a b <<< "$2"
    (( ${#a[@]} == 3 && ${#b[@]} == 3 )) || return 2
    (( b[0] > a[0] || b[1] > a[1] )) || return 1
    printf '패키지 +%d회 · 코어 +%d회' $(( b[0] - a[0] )) $(( b[1] - a[1] ))
    (( b[2] <= a[2] )) || awk -v ms=$(( b[2] - a[2] )) 'BEGIN {printf " · 누적 %.1f초", ms/1000}'
}

# 부하 중(사용률 80% 이상) 평균 클럭이 기준 클럭보다 낮은지. 오차 2%는 봐준다. 판단할 수 없으면 2.
# cpu_clock_below_base <사용률> <평균 MHz> <기준 MHz>
cpu_clock_below_base() {
    [[ $1 =~ ^[0-9]+$ && $2 =~ ^[0-9]+$ && $3 =~ ^[0-9]+$ ]] && (( $1 >= 80 )) || return 2
    (( $2 * 100 < $3 * 98 ))
}

# 번인 결과(25_burnin)에 넣을 클럭·쓰로틀링 요약. 합격 여부는 정하지 않고 측정값만 적는다.
# <work>의 cpu-clock.csv(대시보드 기록)와 cpu-throttle-idle.txt(부하 전)·cpu-throttle-load.txt(부하 후)를 읽는다.
cpu_clock_summary() {
    local work=$1 base= avg= low= pct= before= after= detail rc=0
    printf 'CPU 클럭 (부하 중)\n'
    # 기준보다 낮은지는 cpu_clock_below_base와 같은 조건(사용률 80% 이상, 오차 2%)
    [[ ! -r $work/cpu-clock.csv ]] || read -r base avg low pct < <(awk -F, '
        FNR>1 && $2 ~ /^[0-9]+$/ && $2>=80 && $3 ~ /^[0-9]+$/ {
            n++; sum+=$3; if (n==1 || $3+0<low) low=$3+0
            if ($6 ~ /^[0-9]+$/) {base=$6; if ($3*100 < $6*98) below++}
        }
        END {if (n) printf "%s %d %d %.1f\n", (base=="" ? "-" : base), sum/n+0.5, low, 100*below/n}' "$work/cpu-clock.csv") || :
    if [[ -n $avg ]]; then
        printf '평균 %s MHz · 최저 %s MHz · 기준 %s\n' "$avg" "$low" "$([[ $base == - ]] && printf '확인 불가' || printf '%s MHz' "$base")"
        [[ $base == - ]] || printf '기준 클럭 미만 구간: %s%%\n' "$pct"
        printf '시계열: burnin/cpu-clock.csv\n'
    else
        printf '확인 불가 · 사용률 80%% 이상인 측정값 없음\n'
    fi
    [[ ! -r $work/cpu-throttle-idle.txt ]] || before=$(<"$work/cpu-throttle-idle.txt")
    [[ ! -r $work/cpu-throttle-load.txt ]] || after=$(<"$work/cpu-throttle-load.txt")
    detail=$(cpu_throttle_delta "$before" "$after") || rc=$?
    case "$rc" in
        0) printf 'CPU 열 쓰로틀링: 발생 · %s\n' "$detail" ;;
        1) printf 'CPU 열 쓰로틀링: 없음\n' ;;
        *)
            # 카운터가 없는 CPU(AMD)는 클럭 저하로만 짐작할 수 있다
            if [[ -z $avg || $base == - ]]; then printf 'CPU 쓰로틀링: 확인 불가 · 열 카운터 없음\n'
            elif [[ $pct != 0.0 ]]; then printf 'CPU 쓰로틀링: 의심 · 부하 중 기준 클럭 미만 (열 카운터 없는 CPU)\n'
            else printf 'CPU 쓰로틀링: 클럭 저하 없음 (열 카운터 없는 CPU)\n'; fi ;;
    esac
}

# ipmitool sensor 출력 → "이름<TAB>값<TAB>단위(소문자)<TAB>상태(소문자)", 숫자 값만. 인자 파일이 없으면 stdin.
# 온도 단위는 $ipmi_celsius 정규식으로 고른다.
ipmi_celsius='^(degrees? +c|celsius)$'
ipmi_sensor_rows() {
    awk -F'|' -v OFS='\t' '
        {for (i=1; i<=4; i++) gsub(/^[[:space:]]+|[[:space:]]+$/, "", $i)}
        $2 ~ /^-?[0-9]+(\.[0-9]+)?$/ {gsub(/\t/, " ", $1); print $1, $2, tolower($3), tolower($4)}' "$@"
}

hwp_cpu_temp_now() {
    cpu_sensor_temps | awk -F '\t' '{if ($2+0 > m) m=$2+0; f=1} END {if (f) printf "%d", m}'
}

# BMC 센서 파일 → "이름<TAB>값<TAB>상태" (단위 정규식에 맞는 것, 상태가 ok가 아닌 것부터)
# hwp_bmc_rows <파일> <단위 정규식> [포함 이름 정규식] [제외 이름 정규식]
hwp_bmc_rows() {
    local source=$1 unit=$2 include=${3:-} exclude=${4:-}
    [[ -s $source ]] || return 0
    ipmi_sensor_rows "$source" | awk -F '\t' -v unit="$unit" -v inc="$include" -v exc="$exclude" '
        $3 ~ unit {
            name=$1
            gsub(/^(VOLT|TEMP|FAN)_/, "", name); gsub(/_(TEMP|Temp)$/, "", name)
            if (inc != "" && tolower(name) !~ inc) next
            if (exc != "" && tolower(name) ~ exc) next
            val=($2 ~ /\./ ? sprintf("%.2f", $2+0) : $2)
            if (tolower(unit) ~ /degree|rpm/) val=sprintf("%d", $2+0)
            row=sprintf("%s\t%s\t%s", name, val, $4)
            if ($4 == "ok" || $4 == "") ok[++n]=row; else print row
        }
        END {for (i=1; i<=n; i++) print ok[i]}'
}

# 한 줄에 per개씩, 최대 max개 "이름 값" 격자. stdin: 이름<TAB>값<TAB>상태
hwp_grid() {
    local label=$1 per=$2 max=$3 unit=${4:-}
    local name val stat col item gline= count=0 bad=0 pad i nw=0 vw=0 lw
    local -a names=() vals=() cols=() stats=()
    # 칸 너비를 맞추려고 먼저 모두 읽는다 (이름 너비·값 너비는 이 묶음에서 가장 긴 것)
    while IFS=$'\t' read -r name val stat; do
        [[ -n $name ]] || continue
        case "$stat" in
            ok|'') col=$hwp_c_g ;;
            nc) col=$hwp_c_y; bad=1 ;;
            na|ns) col=$hwp_c_d ;;
            *) col=$hwp_c_r; bad=1 ;;
        esac
        count=$((count+1))
        (( count > max )) && continue
        name=${name:0:18}
        [[ $stat == ok || -z $stat || $stat == na || $stat == ns ]] || val+="[$stat]"
        val+=$unit
        names+=("$name"); vals+=("$val"); cols+=("$col")
        (( ${#name} > nw )) && nw=${#name}
        (( ${#val} > vw )) && vw=${#val}
    done
    (( count )) || return 1
    lw=6
    (( ${#label} > lw )) && lw=${#label}
    printf -v pad ' %*s' "$lw" ''
    for (( i=0; i<${#names[@]}; i++ )); do
        printf -v item '%-*s %s%*s%s' "$nw" "${names[i]}" "${cols[i]}" "$vw" "${vals[i]}" "$hwp_c0"
        if (( i && i % per == 0 )); then frame+=("$gline"); gline=; fi
        if [[ -z $gline ]]; then
            if (( i )); then gline="$pad  "; else printf -v gline ' %s%-*s%s  ' "$hwp_c_b" "$lw" "$label" "$hwp_c0"; fi
        else
            gline+='    '
        fi
        gline+=$item
    done
    (( count > max )) && gline+="    ${hwp_c_d}외 $((count-max))개${hwp_c0}"
    frame+=("$gline")
    if (( bad )); then frame+=("$pad  ${hwp_c_y}임계값 벗어난 센서 있음 · ${hwp_ipmi_hint:-ipmitool sensor} 확인${hwp_c0}"); fi
    return 0
}

hwp_temp_color() {
    local t=$1 warn=$2 crit=$3
    [[ $t =~ ^[0-9]+$ ]] || { printf '%s' "$hwp_c_d"; return; }
    if [[ $crit =~ ^[0-9]+$ ]] && (( crit > 0 && t >= crit )); then printf '%s' "$hwp_c_r"; return; fi
    if [[ $warn =~ ^[0-9]+$ ]] && (( warn > 0 )); then
        if (( t >= warn )); then printf '%s' "$hwp_c_r"; return; fi
        if (( t >= warn - 10 )); then printf '%s' "$hwp_c_y"; return; fi
    fi
    printf '%s' "$hwp_c_g"
}

# hw_panel_lines: frame에 시스템 줄을 덧붙인다. 부하 상태 문구는 hwp_cpu_note / hwp_mem_note / hwp_disk_note로 받는다.
hw_panel_lines() {
    local now dt line col
    now=$(hwp_now_us)
    dt=0
    [[ -n $hwp_t_prev ]] && dt=$(( now - hwp_t_prev ))
    hwp_t_prev=$now

    # CPU: /proc/stat 차이로 사용률, RAPL 에너지 차이로 패키지 전력
    local cpu_label u n s i io irq sirq st rest total idle util=- watts=- d e name key prev_e sum_w=0 have_w=0
    read -r cpu_label u n s i io irq sirq st rest < "$hwp_proc/stat"
    total=$(( u + n + s + i + io + irq + sirq + ${st:-0} ))
    idle=$(( i + io ))
    if [[ -n $hwp_cpu_prev ]]; then
        local pt=${hwp_cpu_prev% *} pi=${hwp_cpu_prev#* }
        (( total > pt )) && util=$(( 100 * ((total - pt) - (idle - pi)) / (total - pt) ))
    fi
    hwp_cpu_prev="$total $idle"
    for d in ${hwp_sys}/class/powercap/intel-rapl:*; do
        key=${d##*/}
        [[ $key == *:*:* ]] && continue
        [[ -r $d/energy_uj ]] || continue
        IFS= read -r e < "$d/energy_uj" || continue
        prev_e=${hwp_rapl_prev[$key]:-}
        hwp_rapl_prev[$key]=$e
        if [[ -n $prev_e ]] && (( dt > 0 && e >= prev_e )); then
            sum_w=$(( sum_w + (e - prev_e) * 1000 / dt )); have_w=1
        fi
    done
    (( have_w )) && watts=$(( sum_w / 1000 ))
    hwp_cpu_temp=$(hwp_cpu_temp_now) || hwp_cpu_temp=
    [[ -n $hwp_cpu_temp ]] && (( hwp_cpu_temp > hwp_cpu_max )) && hwp_cpu_max=$hwp_cpu_temp
    # 번인 중(hwp_show_limits=1)에는 설정한 종료 온도를 함께 보여 주고, 색도 그 한계 기준으로 바꾼다
    local cpu_limit=${cpu_temp_limit:-105} limit_text=
    col=$hwp_c_g
    [[ -n $hwp_cpu_temp ]] && (( hwp_cpu_temp >= cpu_limit - 20 )) && col=$hwp_c_y
    [[ -n $hwp_cpu_temp ]] && (( hwp_cpu_temp >= cpu_limit - 10 )) && col=$hwp_c_r
    (( ${hwp_show_limits:-0} )) && limit_text="  종료 ${cpu_limit}°C"
    printf -v line ' %sCPU%s   util %3s%%   temp %s%3s°C%s (max %s)%s   pkg %4s W' "$hwp_c_b" "$hwp_c0" "$util" \
        "$col" "${hwp_cpu_temp:--}" "$hwp_c0" "${hwp_cpu_max/#-1/-}" "$limit_text" "$watts"
    [[ -n ${hwp_cpu_note:-} ]] && line+="   · ${hwp_cpu_note}"
    frame+=("$line")

    # CPU 클럭·쓰로틀링: 열 카운터가 늘면 빨강, 부하 중 기준 클럭보다 느리면 노랑
    local clk_min=- clk_max=- thr detail rc=0 below=0
    hwp_cpu_clock=
    read -r hwp_cpu_clock clk_min clk_max < <(cpu_clock_mhz; echo) || :
    detail=$(cpu_throttle_delta "$hwp_throttle_ref" "$(cpu_throttle_counts)") || rc=$?
    cpu_clock_below_base "$util" "$hwp_cpu_clock" "$hwp_cpu_base" || below=$?
    case "$rc" in
        0) thr="${hwp_c_r}열 쓰로틀링 발생 · ${detail}${hwp_c0}" ;;
        1) thr="${hwp_c_g}열 쓰로틀링 없음${hwp_c0}" ;;
        *) thr="${hwp_c_d}열 카운터 없음${hwp_c0}" ;;
    esac
    (( below )) || thr+=" · ${hwp_c_y}기준 클럭 미만${hwp_c0}"
    printf -v line '       clock %4s MHz (스레드 %s~%s · 기준 %s)   %s' "${hwp_cpu_clock:--}" "${clk_min:--}" "${clk_max:--}" \
        "${hwp_cpu_base:--}" "$thr"
    frame+=("$line")
    if [[ -n ${hwp_clock_csv:-} ]]; then
        [[ -s $hwp_clock_csv ]] || printf 'measured_at,util_pct,avg_mhz,min_mhz,max_mhz,base_mhz,temperature_c,package_w\n' > "$hwp_clock_csv"
        printf '%s,%s,%s,%s,%s,%s,%s,%s\n' "$(date '+%F %T')" "$util" "${hwp_cpu_clock:--}" "${clk_min:--}" "${clk_max:--}" \
            "${hwp_cpu_base:--}" "${hwp_cpu_temp:--}" "$watts" >> "$hwp_clock_csv"
    fi 2>/dev/null

    # RAM·스왑
    local mt ma swt swf
    read -r mt ma swt swf < <(awk '/^MemTotal:/ {t=$2} /^MemAvailable:/ {a=$2} /^SwapTotal:/ {st=$2} /^SwapFree:/ {sf=$2}
        END {print t+0, a+0, st+0, sf+0}' "$hwp_proc/meminfo")
    if (( mt > 0 )); then
        printf -v line ' %sRAM%s   used %s / %s GiB (%d%%)   swap %s / %s GiB' "$hwp_c_b" "$hwp_c0" \
            "$(awk -v k=$(( mt - ma )) 'BEGIN {printf "%.1f", k/1048576}')" "$(awk -v k="$mt" 'BEGIN {printf "%.1f", k/1048576}')" \
            $(( (mt - ma) * 100 / mt )) "$(awk -v k=$(( swt - swf )) 'BEGIN {printf "%.1f", k/1048576}')" \
            "$(awk -v k="$swt" 'BEGIN {printf "%.1f", k/1048576}')"
    else
        line=" ${hwp_c_b}RAM${hwp_c0}   -"
    fi
    [[ -n ${hwp_mem_note:-} ]] && line+="   · ${hwp_mem_note}"
    frame+=("$line")
    if hwp_grid DIMM 6 18 '°C' < <(hwp_bmc_rows "$hwp_ipmi" "$ipmi_celsius" 'dimm|ddr' | sort -t $'\t' -k1,1V) &&
        (( ${hwp_show_limits:-0} )); then
        frame[-1]+="    종료 ${dimm_temp_limit:-85}°C"
    fi

    frame+=('')
    # 디스크: /proc/diskstats 차이로 MB/s·IOPS·busy, 온도·임계값은 sysfs hwmon(nvme, drivetemp)
    local hdr dev ctrl model temp warn crit maj min rd rs wr ws ticks rest2 drows=0 nv=
    local -a rec
    printf -v hdr ' %-9s %-22s %5s %4s %9s %9s %9s %7s %5s' DISK MODEL TEMP MAX WARN/CRIT 'READ MB/s' 'WRIT MB/s' IOPS BUSY
    while read -r maj min dev rd _ rs _ wr _ ws _ _ ticks rest2; do
        [[ $dev =~ ^(nvme[0-9]+n[0-9]+|sd[a-z]+|vd[a-z]+)$ ]] || continue
        [[ -e ${hwp_sys}/block/$dev ]] || continue
        if (( ! drows )); then frame+=("${hwp_c_d}${hdr}${hwp_c0}"); fi
        drows=$((drows+1))
        model= temp= warn= crit=
        if [[ $dev == nvme* ]]; then
            ctrl=$(readlink -f "${hwp_sys}/block/$dev/device" 2>/dev/null); ctrl=${ctrl##*/}
            [[ -r ${hwp_sys}/class/nvme/$ctrl/model ]] && IFS= read -r model < "${hwp_sys}/class/nvme/$ctrl/model"
            local hw
            hw=$(hwp_first ${hwp_sys}/class/nvme/"$ctrl"/hwmon*/temp1_input ${hwp_sys}/class/nvme/"$ctrl"/device/hwmon/hwmon*/temp1_input) || hw=
            if [[ -n $hw ]]; then
                temp=$(hwp_milli "$hw"); warn=$(hwp_milli "${hw%_input}_max"); crit=$(hwp_milli "${hw%_input}_crit")
            fi
            nv+=" $ctrl"
        else
            [[ -r ${hwp_sys}/block/$dev/device/model ]] && IFS= read -r model < "${hwp_sys}/block/$dev/device/model"
            local hw
            hw=$(hwp_first ${hwp_sys}/block/"$dev"/device/hwmon/hwmon*/temp1_input) || hw=
            [[ -n $hw ]] && temp=$(hwp_milli "$hw")
        fi
        model=${model%"${model##*[![:space:]]}"}
        [[ -n $temp ]] && (( temp > ${hwp_temp_max[$dev]:--1} )) && hwp_temp_max[$dev]=$temp
        local rmb=- wmb=- iops=- busy=- p=${hwp_disk_prev[$dev]:-}
        hwp_disk_prev[$dev]="$rd $rs $wr $ws $ticks"
        if [[ -n $p ]] && (( dt > 0 )); then
            read -r -a rec <<< "$p"
            rmb=$(awk -v s=$(( rs - rec[1] )) -v t="$dt" 'BEGIN {printf "%.1f", s*512/1048576/(t/1e6)}')
            wmb=$(awk -v s=$(( ws - rec[3] )) -v t="$dt" 'BEGIN {printf "%.1f", s*512/1048576/(t/1e6)}')
            iops=$(( ((rd - rec[0]) + (wr - rec[2])) * 1000000 / dt ))
            busy=$(( (ticks - rec[4]) * 1000 * 100 / dt ))
            (( busy > 100 )) && busy=100
            busy+=%
        fi
        col=$(hwp_temp_color "${temp:-}" "$warn" "$crit")
        printf -v line ' %-9s %-22s %s%5s%s %4s %9s %9s %9s %7s %5s' "$dev" "${model:0:22}" "$col" "${temp:--}" "$hwp_c0" \
            "${hwp_temp_max[$dev]:--}" "${warn:--}/${crit:--}" "$rmb" "$wmb" "$iops" "$busy"
        frame+=("$line")
    done < "$hwp_proc/diskstats"
    [[ -n ${hwp_disk_note:-} ]] && frame+=("           · ${hwp_disk_note}")
    hwp_nvme_text=
    for ctrl in $nv; do
        local h
        h=$(hwp_milli "$(hwp_first ${hwp_sys}/class/nvme/"$ctrl"/hwmon*/temp1_input ${hwp_sys}/class/nvme/"$ctrl"/device/hwmon/hwmon*/temp1_input)" 2>/dev/null) || h=
        [[ -n $h ]] && hwp_nvme_text+="${hwp_nvme_text:+/}$h"
    done

    # NVMe 스로틀 카운터: 모니터 시작 시점 대비 증가분 (crit·TMT2 증가 빨강, warn·TMT1 증가 노랑)
    if [[ -s ${hwp_dir:-/nonexistent}/nvme-smart.tsv ]]; then
        local wt ct t1c t1s t2c t2s base
        local -a b
        while IFS=$'\t' read -r ctrl wt ct t1c t1s t2c t2s; do
            [[ -n $ctrl ]] || continue
            [[ -n ${hwp_smart_base[$ctrl]:-} ]] || hwp_smart_base[$ctrl]="$wt $ct $t1c $t1s $t2c $t2s"
            read -r -a b <<< "${hwp_smart_base[$ctrl]}"
            printf -v line ' %-9s thermal  warn %s분 · crit %s분 · TMT1 %s회 %ss · TMT2 %s회 %ss' "$ctrl" \
                "$(hwp_delta "$wt" "${b[0]}" "$hwp_c_y")" "$(hwp_delta "$ct" "${b[1]}" "$hwp_c_r")" \
                "$(hwp_delta "$t1c" "${b[2]}" "$hwp_c_y")" "$(hwp_delta "$t1s" "${b[3]}" "$hwp_c_y")" \
                "$(hwp_delta "$t2c" "${b[4]}" "$hwp_c_r")" "$(hwp_delta "$t2s" "${b[5]}" "$hwp_c_r")"
            frame+=("${hwp_c_d}${line}${hwp_c0}")
        done < "$hwp_dir/nvme-smart.tsv"
    fi

    # BMC: 전압 전체, 온도(DIMM 제외), 팬. 묶음마다 빈 줄로 띄우고 칸을 맞춘다.
    frame+=('')
    if [[ -s ${hwp_ipmi:-} ]]; then
        hwp_grid 'BMC V' 4 20 < <(hwp_bmc_rows "$hwp_ipmi" '^volts?$') && frame+=('')
        hwp_grid 'BMC T' 4 16 '°C' < <(hwp_bmc_rows "$hwp_ipmi" "$ipmi_celsius" '' 'dimm|ddr') && frame+=('')
        hwp_grid 'FAN' 4 12 < <(hwp_bmc_rows "$hwp_ipmi" '^rpm$') || :
        [[ -n ${frame[-1]} ]] || unset 'frame[-1]'
    else
        frame+=(" ${hwp_c_b}BMC${hwp_c0}   ${hwp_c_d}센서 읽는 중 또는 없음 (ipmitool·BMC 장치 확인)${hwp_c0}")
    fi
}
