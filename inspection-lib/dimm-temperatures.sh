# Capture DIMM readings published by the BMC over IPMI.
# BMC 센서 읽기 (ipmitool sensor). ipmi_sensor_read [timeout 초]
# - root(조회 전용 monitor 제외): /dev/ipmi* 장치가 없으면 커널 모듈(ipmi_devintf, ipmi_si)을 한 번 올려 본다.
# - root가 아니면 sudo -n(암호 묻지 않음)으로 먼저 시도하고, 안 되면 sudo 없이 실행한다.
ipmi_sensor_read() {
    local seconds=${1:-30}
    command -v ipmitool >/dev/null || return 127
    if (( EUID == 0 )); then
        if [[ ${ipmi_read_only:-0} != 1 && ${MANYCORE_ISOLATED_PACKAGES:-0} != 1 ]] && ! compgen -G '/dev/ipmi*' >/dev/null && [[ -z ${ipmi_modprobe_tried:-} ]]; then
            ipmi_modprobe_tried=1
            modprobe ipmi_devintf 2>/dev/null || :
            modprobe ipmi_si 2>/dev/null || :
        fi
        LC_ALL=C timeout -k 2 "$seconds" ipmitool sensor </dev/null
        return
    fi
    if command -v sudo >/dev/null && LC_ALL=C timeout -k 2 "$seconds" sudo -n ipmitool sensor </dev/null 2>/dev/null; then
        return 0
    fi
    LC_ALL=C timeout -k 2 "$seconds" ipmitool sensor </dev/null
}

dimm_snapshot() {
    local work=$1 phase=$2 stamp source
    stamp=$(timestamp)
    source="$work/dimm-ipmi-$phase.txt"
    # 다른 곳(번인 화면)이 같은 파일을 읽으므로 다 받은 뒤 한 번에 바꾼다
    if ! ipmi_sensor_read 30 > "$source.tmp" 2>> "$work/dimm-ipmi.stderr"; then
        rm -f -- "$source.tmp"
        printf '%s: ipmitool sensor 조회 실패\n' "$stamp" >> "$work/dimm-ipmi.stderr"
        return 1
    fi
    mv -f -- "$source.tmp" "$source" || return 1
    ipmi_sensor_rows "$source" | awk -F '\t' -v stamp="$stamp" -v phase="$phase" -v unit="$ipmi_celsius" '
        tolower($1) ~ /dimm/ && $3 ~ unit {printf "%s\t%s\t%s\t%s\n", stamp, phase, $1, $2}' >> "$work/dimm-temperatures.tsv"
}

dimm_summary() {
    local work=$1
    printf '\nRAM 온도 (IPMI DIMM)\n'
    if [[ $(wc -l < "$work/dimm-temperatures.tsv") -le 1 ]]; then
        if [[ -s $work/dimm-ipmi.stderr ]]; then
            printf '미수집 · IPMI 조회 오류: burnin/dimm-ipmi.stderr\n'
        else
            printf '미수집 · 읽을 수 있는 DIMM 온도 센서 없음\n'
        fi
        return 0
    fi
    printf '시계열: burnin/dimm-temperatures.tsv\nDIMM 센서 | 유휴 (°C) | 부하 중 최대 (°C)\n'
    awk -F '\t' '
      NR>1 {
        sensor=$3
        if (!(sensor in seen)) {seen[sensor]=1; order[++count]=sensor}
        if ($2=="idle") idle[sensor]=$4+0
        if ($2=="load" && (!(sensor in peak) || $4+0>peak[sensor])) peak[sensor]=$4+0
      }
      END {
        for (i=1; i<=count; i++) {
          sensor=order[i]
          printf "%s | %s | %s\n", sensor, (sensor in idle ? idle[sensor] : "-"),
                 (sensor in peak ? peak[sensor] : "-")
        }
      }' "$work/dimm-temperatures.tsv"
}
