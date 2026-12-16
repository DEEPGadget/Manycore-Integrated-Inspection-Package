# Capture DIMM readings published by the BMC over IPMI.
dimm_snapshot() {
    local work=$1 phase=$2 stamp source
    stamp=$(timestamp)
    source="$work/dimm-ipmi-$phase.txt"
    # 다른 곳(번인 화면)이 같은 파일을 읽으므로 다 받은 뒤 한 번에 바꾼다
    if ! LC_ALL=C timeout -k 2 10 ipmitool sensor </dev/null > "$source.tmp" 2>> "$work/dimm-ipmi.stderr"; then
        rm -f -- "$source.tmp"
        printf '%s: ipmitool sensor 조회 실패\n' "$stamp" >> "$work/dimm-ipmi.stderr"
        return 1
    fi
    mv -f -- "$source.tmp" "$source" || return 1
    awk -F'|' -v stamp="$stamp" -v phase="$phase" '
      {
        for (i=1; i<=3; i++) gsub(/^[[:space:]]+|[[:space:]]+$/, "", $i)
        if (tolower($1) ~ /dimm/ && tolower($3) ~ /^(degrees? +c|celsius)$/ &&
            $2 ~ /^-?[0-9]+(\.[0-9]+)?$/) {
          gsub(/\t/, " ", $1)
          printf "%s\t%s\t%s\t%s\n", stamp, phase, $1, $2
        }
      }' "$source" >> "$work/dimm-temperatures.tsv"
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
