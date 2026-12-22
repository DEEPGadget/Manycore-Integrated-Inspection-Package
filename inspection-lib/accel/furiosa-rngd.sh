# Furiosa RNGD 어댑터
accel_register furiosa-rngd
declare -F rngd_cached_build >/dev/null || source "$_accel_dir/../rngd-burn.sh"

accel_furiosa_rngd_label() { printf 'RNGD\n'; }
accel_furiosa_rngd_thermal_source() { printf 'RNGD\n'; }
accel_furiosa_rngd_pci_match() { printf '%s\n' '$3 == "1ed2:0001"'; }

accel_furiosa_rngd_driver_ready() {
    command -v furiosa-smi >/dev/null && timeout -k 2 30 furiosa-smi info >/dev/null 2>&1
}

# 드라이버만 설치하고, rngd-burn 빌드는 prepare_burn_tool에서 한다(이미 있는 드라이버에서도 같은 경로).
accel_furiosa_rngd_install_driver() {
    accel_run_setup install-furiosa.sh --non-interactive --driver-only rngd "${@:2}"
}

accel_furiosa_rngd_burn_tool_ready() {
    { [[ -n ${rngd_tool_dir:-} || -n ${run_dir:-} ]] && rngd_burn_ready; } || rngd_cached_build >/dev/null 2>&1
}

accel_furiosa_rngd_prepare_burn_tool() {
    local package
    local -a missing=()
    accel_furiosa_rngd_burn_tool_ready && return 0
    printf 'rngd-burn이 없어 빌드합니다. 수십 분 걸릴 수 있습니다.\n' >&2
    for package in build-essential libclang-dev gcc-aarch64-linux-gnu git curl; do
        if [[ $(dpkg-query -W -f='${Status}' "$package" 2>/dev/null || :) != 'install ok installed' ]]; then missing+=("$package"); fi
    done
    if (( ${#missing[@]} )); then
        apt-get update </dev/null && DEBIAN_FRONTEND=noninteractive apt-get install -y "${missing[@]}" </dev/null || {
            printf 'RNGD 빌드 패키지 설치 실패 · %s\n' "${missing[*]}" >&2
            return 2
        }
    fi
    # install-furiosa.sh와 같이 sudo를 실행한 계정으로 빌드해 공용 캐시 소유자를 맞춘다.
    accel_as_operator bash "$accel_setup_dir/build-rngd-burn.sh" </dev/null || return
    accel_furiosa_rngd_burn_tool_ready
}

accel_furiosa_rngd_temps() {
    LC_ALL=C timeout -k 1 4 furiosa-smi info 2>/dev/null | awk -F'|' '
        tolower($2) ~ /^[[:space:]]*rngd[[:space:]]*$/ {
            gsub(/[[:space:]]/,"",$3); sub(/^[[:space:]]*/,"",$5)
            if (match($5, /^[0-9]+(\.[0-9]+)?/)) print $3 "\t" substr($5,RSTART,RLENGTH) "\t"
        }'
}

accel_furiosa_rngd_inventory() { accel_table_inventory furiosa-rngd "$1" furiosa-smi info --format full; }
accel_furiosa_rngd_info() { furiosa-smi info --format full; }

accel_furiosa_rngd_burn_start() { rngd_burn_start "$@"; }
accel_furiosa_rngd_burn_finish() { rngd_burn_finish "$@"; }

accel_furiosa_rngd_temp_tool() { printf 'furiosa-smi\n'; }

# 드라이버가 커널 hwmon(rngd0, rngd1 …)으로 칩별 온도(PE·메모리·PEAK)를 낸다. 유휴 온도는 hwmon 쪽을 쓴다.
accel_furiosa_rngd_hwmon_name() { printf 'rngd\n'; }

# 대시보드 행: 칩<TAB>PCI<TAB>°C<TAB>한계<TAB>전력<TAB>사용률<TAB>성능<TAB>상태
# 온도·전력(·전력 한계)은 furiosa-smi info --format full, 사용률은 furiosa-smi status에서 읽는다.
# 열 위치는 버전마다 다를 수 있어 헤더 이름(Device, Temp., Power, PCI-BDF, Utilization)으로 찾는다.
accel_furiosa_rngd_dash_fields() {
    local rows
    rows=$({
        printf '#INFO\n'; LC_ALL=C timeout -k 1 4 furiosa-smi info --format full 2>/dev/null
        printf '#STATUS\n'; LC_ALL=C timeout -k 1 4 furiosa-smi status 2>/dev/null
    } | awk -F'|' -v OFS='\t' '
        function clean(v) { gsub(/^[[:space:]]+|[[:space:]]+$/, "", v); return v }
        function num(v) { return match(v, /[0-9]+(\.[0-9]+)?/) ? substr(v, RSTART, RLENGTH) : "" }
        /^#INFO$/ {part="info"; delete col; next}
        /^#STATUS$/ {part="status"; delete col; next}
        NF < 3 {next}
        {
            for (i=2; i<NF; i++) {
                v=clean($i)
                if (v=="Device" || v=="Temp." || v=="Power" || v=="PCI-BDF" || v=="Utilization") { col[v]=i; header=1 }
            }
            if (header) { header=0; next }
            if (!("Device" in col)) next
            dev=clean($(col["Device"]))
            if (dev !~ /^npu[0-9]+$/) next
            if (!(dev in seen)) { seen[dev]=1; order[++n]=dev }
            if (part=="info") {
                if ("Temp." in col) temp[dev]=num($(col["Temp."]))
                if ("PCI-BDF" in col) pci[dev]=clean($(col["PCI-BDF"]))
                if ("Power" in col) {
                    p=clean($(col["Power"])); split(p, pp, "/")
                    draw=num(pp[1]); limit=num(pp[2])
                    if (draw != "") power[dev]=int(draw+0.5) (limit != "" ? "/" int(limit+0.5) : "")
                }
            } else if ("Utilization" in col) {
                u=num($(col["Utilization"]))
                if (u != "") util[dev]=u "%"
            }
        }
        END {
            for (i=1; i<=n; i++) {
                d=order[i]; bdf=pci[d]
                if (length(bdf) > 12) bdf=substr(bdf, length(bdf)-11)
                print d, bdf, temp[d], "", power[d], util[d], "", ""
            }
        }')
    # 헤더를 못 찾으면(표 형식이 바뀐 경우) 온도만이라도 보여 준다.
    if [[ -n $rows ]]; then
        printf '%s\n' "$rows"
    else
        accel_furiosa_rngd_temps | awk -F '\t' -v OFS='\t' 'NF>=2 {print $1, "", $2, $3, "", "", "", ""}'
    fi
}
