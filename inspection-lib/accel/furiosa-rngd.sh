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
