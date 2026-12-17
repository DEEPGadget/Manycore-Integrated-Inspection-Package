# Tenstorrent (Wormhole·Blackhole) 어댑터
accel_register tenstorrent
declare -F tt_burnin_executable >/dev/null || source "$_accel_dir/../tt-burnin.sh"

accel_tenstorrent_label() { printf 'Tenstorrent\n'; }
accel_tenstorrent_thermal_source() { printf 'TT\n'; }
accel_tenstorrent_pci_match() { printf '%s\n' '$3 ~ /^1e52:(401e|b140)$/'; }

accel_tenstorrent_driver_ready() { [[ -d /sys/module/tenstorrent ]] && tt_smi_executable >/dev/null; }

accel_tenstorrent_install_driver() { accel_run_setup install-tenstorrent.sh --non-interactive "${@:2}"; }

accel_tenstorrent_burn_tool_ready() { tt_burnin_executable >/dev/null 2>&1; }

accel_tenstorrent_prepare_burn_tool() {
    accel_tenstorrent_burn_tool_ready && return 0
    printf 'TT-Burnin이 없어 설치합니다.\n' >&2
    accel_run_setup install-tt-burnin.sh || return
    accel_tenstorrent_burn_tool_ready
}

# tenstorrent 커널 드라이버의 hwmon 온도 (부하 중에도 읽힌다)
accel_tenstorrent_temps() {
    local hw name device input raw raw_max label max limit
    for hw in /sys/class/hwmon/*; do
        [[ -r $hw/name ]] || continue
        IFS= read -r name < "$hw/name" || continue
        [[ $name == tenstorrent* ]] || continue
        device=$(readlink -e -- "$hw/device") || device=$hw
        for input in "$hw"/temp[0-9]*_input; do
            [[ -r $input ]] || continue
            IFS= read -r raw < "$input" || continue
            [[ $raw =~ ^[0-9]+$ ]] || continue
            label=${input##*/}; label=${label%_input}
            if [[ -r ${input%_input}_label ]]; then IFS= read -r label < "${input%_input}_label" || :; fi
            limit=
            for max in "${input%_input}_max" "${input%_input}_crit"; do
                if [[ -r $max ]] && IFS= read -r raw_max < "$max" && [[ $raw_max =~ ^[0-9]+$ ]] && (( raw_max > 0 )); then
                    limit=$(( raw_max / 1000 )); break
                fi
            done
            printf '%s %s\t%s\t%s\n' "${device##*/}" "$label" "$(awk -v v="$raw" 'BEGIN {printf "%.1f", v/1000}')" "$limit"
        done
    done
}

accel_tenstorrent_inventory() { accel_table_inventory tenstorrent "$1" tenstorrent_inventory; }
accel_tenstorrent_info() { tenstorrent_inventory; }

accel_tenstorrent_burn_start() { tt_burn_start "$@"; }
accel_tenstorrent_burn_finish() { tt_burn_finish "$@"; }

# 온도가 커널 hwmon(이름 tenstorrent*)으로도 잡힌다. 유휴 온도 수집은 hwmon 쪽을 쓴다.
accel_tenstorrent_hwmon_name() { printf 'tenstorrent\n'; }

# 대시보드: hwmon 온도가 있으면 그것을, 없으면(구버전 드라이버) TT-Burnin 화면에서 읽은 최근 칩 온도를 쓴다.
accel_tenstorrent_dash_fields() {
    local work=$1 samples
    samples=$(accel_tenstorrent_temps)
    if [[ -n $samples ]]; then
        awk -F '\t' -v OFS='\t' '{print $1, "", $2, $3, "", "", "", ""}' <<< "$samples"
        return
    fi
    [[ -r ${work%/*}/burnin-tt/temperatures.tsv ]] || return 0
    awk -F '\t' -v OFS='\t' 'NR>1 {temp[$2]=$3; limit[$2]=$4}
        END {for (id in temp) print "chip " id, "", temp[id], limit[id], "", "", "", ""}' "${work%/*}/burnin-tt/temperatures.tsv"
}
