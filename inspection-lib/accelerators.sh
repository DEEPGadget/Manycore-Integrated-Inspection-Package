source "$(dirname -- "${BASH_SOURCE[0]}")/accel/common.sh"

# Match numeric PCI IDs, independently of the local pci.ids version.
# 어댑터가 있는 벤더는 각 어댑터의 pci_match로, 설치만 지원하는 Warboy와 미지원 장치는 여기서 감지한다.
detect_accelerators() {
    local pci id program=
    pci=$(LC_ALL=C lspci -Dn) || return
    for id in "${accel_registered[@]}"; do
        program+="$(accel_call "$id" pci_match) {print \"$id\"; next}"$'\n'
    done
    program+='$3 == "1ed2:0000" {print "furiosa-warboy"; next}'$'\n'
    program+='$3 ~ /^(1e52|1ed2):/ {print "unsupported:" $3}'
    awk "$program" <<< "$pci" | sort -u
}

has_accelerator() {
    grep -Fxq -- "$1" <<< "$accelerators"
}

show_nvidia_with_serials() {
    local serials
    nvidia-smi || return
    printf '\nNVIDIA GPU 시리얼 번호\n'
    if serials=$(nvidia-smi --query-gpu=index,pci.bus_id,serial --format=csv,noheader,nounits) &&
        awk -F ',[[:space:]]*' '
            $1 ~ /^[0-9]+$/ && NF>=2 {
                if (!rows++) print "GPU | PCI 주소     | S/N"
                address=$2
                if (length(address)==16) sub(/^0000/,"",address)
                serial=$3
                if (tolower(serial) ~ /^(\[?(n\/a|not supported)\]?|)$/) serial="미수집"
                printf "%-3s | %-12s | %s\n",$1,address,serial
            }
            END {if (!rows) exit 1}' <<< "$serials"; then
        return 0
    fi
    printf 'NVIDIA GPU 시리얼 번호를 읽을 수 없습니다.\n'
}

tt_smi_cache() {
    printf '%s/tt-smi\n' "$manycore_build_dir"
}

tt_smi_managed_launcher() {
    local launcher=/usr/local/bin/tt-smi target
    target=$(readlink -- "$launcher") || return 1
    [[ $target == /opt/manycore/tt-smi/*/bin/tt-smi ]] || return 1
    printf '%s\n' "$launcher"
}

tt_smi_executable() {
    local cache
    if [[ -x /usr/local/bin/tt-smi ]] && tt_smi_managed_launcher; then
        return
    fi
    if [[ -n ${manycore_build_dir:-} ]]; then
        cache=$(tt_smi_cache)
        if [[ -f $cache/.ready && -x $cache/venv/bin/tt-smi ]]; then
            printf '%s\n' "$cache/venv/bin/tt-smi"
            return
        fi
    fi
    command -v tt-smi
}

tenstorrent_inventory() {
    local boards executable
    executable=$(tt_smi_executable) || return
    boards=$(COLUMNS=160 "$executable" -ls) || return
    printf '%s\n' "$boards"
    if ! grep -Eqi '([[:xdigit:]]{4,8}:)?[[:xdigit:]]{2}:[[:xdigit:]]{2}\.[0-7]|Detected (Chips|Boards):[[:space:]]*[1-9]|│[[:space:]]*[0-9]+[[:space:]]*│.*(Wormhole|Blackhole)' <<< "$boards"; then
        printf 'TT-SMI에서 Tenstorrent 보드를 확인할 수 없습니다.\n' >&2
        return 1
    fi
}

show_accelerators() {
    local vendor rc=0
    for vendor in "$@"; do
        if (( $# > 1 )) || [[ $vendor != nvidia ]]; then printf '\n[%s]\n' "$vendor"; fi
        case "$vendor" in
            furiosa-warboy) furiosactl info || rc=1 ;;
            unsupported:*) printf 'Unsupported PCI ID: %s\n' "${vendor#*:}"; rc=1 ;;
            *) accel_call "$vendor" info || rc=1 ;;
        esac
    done
    return "$rc"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    source "$(dirname -- "${BASH_SOURCE[0]}")/execution-log.sh"
    run_with_execution_log "${BASH_SOURCE[0]}" "$@"
    show_accelerators "$@"
fi
