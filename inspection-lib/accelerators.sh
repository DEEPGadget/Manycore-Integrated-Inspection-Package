# Match numeric PCI IDs, independently of the local pci.ids version.
detect_accelerators() {
    local pci
    pci=$(LC_ALL=C lspci -Dn) || return
    awk '
        $3 ~ /^10de:/ && $2 ~ /^(0300|0302|0380|1200):$/ {print "nvidia"; next}
        $3 ~ /^1e52:(401e|b140)$/ {print "tenstorrent"; next}
        $3 == "1ed2:0000" {print "furiosa-warboy"; next}
        $3 == "1ed2:0001" {print "furiosa-rngd"; next}
        $3 ~ /^(1e52|1ed2):/ {print "unsupported:" $3}
    ' <<< "$pci" | sort -u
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

show_accelerators() {
    local vendor rc=0
    for vendor in "$@"; do
        if (( $# > 1 )) || [[ $vendor != nvidia ]]; then printf '\n[%s]\n' "$vendor"; fi
        case "$vendor" in
            nvidia) show_nvidia_with_serials || rc=1 ;;
            tenstorrent) tt-smi -ls || rc=1 ;;
            furiosa-rngd) furiosa-smi info --format full || rc=1 ;;
            furiosa-warboy) furiosactl info || rc=1 ;;
            unsupported:*) printf 'Unsupported PCI ID: %s\n' "${vendor#*:}"; rc=1 ;;
        esac
    done
    return "$rc"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    source "$(dirname -- "${BASH_SOURCE[0]}")/execution-log.sh"
    run_with_execution_log "${BASH_SOURCE[0]}" "$@"
    show_accelerators "$@"
fi
