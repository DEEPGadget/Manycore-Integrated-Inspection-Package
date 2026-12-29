#!/usr/bin/env bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/../inspection-lib/execution-log.sh"
run_with_execution_log "${BASH_SOURCE[0]}" "$@"

usage() {
    printf 'Usage: sudo bash install-furiosa.sh [--non-interactive] [--driver-only] [rngd|warboy [DRIVER_VERSION] [TOOL_VERSION]]\n'
    printf 'With no model argument, detect Furiosa PCI devices and install their drivers.\n'
    printf 'RNGD: Ubuntu 22.04/24.04 amd64, Linux 6.3 or later. Warboy: Ubuntu 22.04 amd64.\n'
    printf 'Omit versions or use latest to install the APT candidate.\n'
    printf 'RNGD also prepares the Rust toolchain and builds rngd-burn unless --driver-only is set.\n'
}
driver_only=0
while (( $# )); do
    case "$1" in
        --non-interactive) shift ;;
        --driver-only) driver_only=1; shift ;;
        --help|-h) usage; exit 0 ;;
        *) break ;;
    esac
done
(( $# <= 3 )) || { usage >&2; exit 2; }

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source "$script_dir/npu-driver-apt.sh"
source "$script_dir/../inspection-lib/accelerators.sh"

install_furiosa_model() {
    local model=$1 suite=$codename driver tool
    local -a extra
    case "$model" in
        rngd)
            if ! dpkg --compare-versions "${kernel%%-*}" ge 6.3; then
                printf 'Error: Furiosa RNGD requires Linux 6.3 or later. Running kernel: %s\n' "$kernel" >&2
                return 2
            fi
            driver=$(package_spec furiosa-driver-rngd "${2:-}") || return
            tool=$(package_spec furiosa-smi "${3:-}") || return
            extra=()
            # 최근 Ubuntu 커널(예 7.0 HWE)은 linux-modules-extra를 따로 두지 않는다. 저장소에 있을 때만 설치한다.
            if apt-cache show "linux-modules-extra-$kernel" 2>/dev/null | grep -q '^Package:'; then
                extra+=("linux-modules-extra-$kernel")
            else
                printf 'linux-modules-extra-%s 패키지가 저장소에 없어 건너뜁니다.\n' "$kernel"
            fi
            if (( ! driver_only )); then extra+=(pciutils libclang-dev gcc-aarch64-linux-gnu git); fi
            log_secure_boot
            ;;
        warboy)
            if [[ $codename != jammy ]]; then
                printf 'Error: Furiosa Warboy requires Ubuntu 22.04.\n' >&2
                return 2
            fi
            suite=warboy-jammy
            driver=$(package_spec furiosa-driver-warboy "${2:-}") || return
            tool=$(package_spec furiosa-toolkit "${3:-}") || return
            extra=()
            if (( ! driver_only )); then extra+=(furiosa-libnux); fi
            ;;
        *) usage >&2; return 2 ;;
    esac
    install_npu_packages "furiosa-$model" https://asia-northeast3-apt.pkg.dev/projects/furiosa-ai \
        "$suite" https://packages.cloud.google.com/apt/doc/apt-key.gpg manycore-furiosa \
        "$driver" "$tool" "${extra[@]}" || return
    if [[ $model == rngd ]] && (( ! driver_only )); then
        if [[ -n ${SUDO_USER:-} && $SUDO_USER != root ]]; then
            sudo -H -u "$SUDO_USER" -- env "MANYCORE_STORAGE_ROOT=$manycore_storage_root" \
                bash "$script_dir/build-rngd-burn.sh"
        else
            bash "$script_dir/build-rngd-burn.sh"
        fi
    fi
}

log_secure_boot() {
    local path value state
    if [[ ! -d /sys/firmware/efi ]]; then
        printf 'Secure Boot: UEFI interface unavailable\n'
        return
    fi
    for path in /sys/firmware/efi/efivars/SecureBoot-*; do
        [[ -r $path ]] || continue
        value=$(od -An -j4 -N1 -tu1 "$path" 2>/dev/null) || continue
        case "${value//[[:space:]]/}" in
            1) printf 'Secure Boot: enabled. Check the BIOS policy if the RNGD kernel module fails to load.\n'; return ;;
            0) printf 'Secure Boot: disabled\n'; return ;;
        esac
    done
    if command -v mokutil >/dev/null && state=$(mokutil --sb-state 2>/dev/null) && [[ -n $state ]]; then
        printf 'Secure Boot: %s\n' "$state"
    else
        printf 'Secure Boot: could not read state\n'
    fi
}

read_npu_host
if (( $# )); then
    install_furiosa_model "$@"
else
    if ! command -v lspci >/dev/null; then
        printf 'Error: Install pciutils or specify rngd/warboy explicitly.\n' >&2
        exit 2
    fi
    accelerators=$(detect_accelerators)
    if grep -q '^unsupported:1ed2:' <<< "$accelerators"; then
        printf 'Error: An unsupported Furiosa PCI ID was found.\n' >&2
        exit 2
    fi
    if ! has_accelerator furiosa-rngd && ! has_accelerator furiosa-warboy; then
        printf 'Error: No supported Furiosa device was detected.\n' >&2
        exit 2
    fi
    for model in rngd warboy; do
        if has_accelerator "furiosa-$model"; then install_furiosa_model "$model"; fi
    done
fi
