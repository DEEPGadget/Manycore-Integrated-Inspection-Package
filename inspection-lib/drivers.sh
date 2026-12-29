#!/usr/bin/env bash
# Source from the host, before entering the isolated inspection environment.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    set -euo pipefail
    exec bash "$(dirname -- "$0")/../run-inspection.sh" install driver "$@"
fi

declare -F detect_accelerators >/dev/null || source "$(dirname -- "${BASH_SOURCE[0]}")/accelerators.sh"
declare -F platform_detect >/dev/null || source "$(dirname -- "${BASH_SOURCE[0]}")/platform.sh"

valid_nvidia_driver_version() { [[ $1 =~ ^[0-9]{3}([.][0-9]+[.][0-9]+)?(-(open|dkms|server(-open)?))?$ ]]; }

_host_driver_ready() {
    local info
    case $1 in
        furiosa-warboy)
            info=$(timeout -k 2 30 furiosactl info 2>/dev/null) || return 1
            grep -Eiq '([[:xdigit:]]{2}:[[:xdigit:]]{2}\.[0-7]|npu[0-9]+)' <<< "$info" ;;
        furiosa-rngd)
            accel_call "$1" driver_ready && accel_call "$1" inventory '' >/dev/null 2>&1 ;;
        tenstorrent) accel_call "$1" driver_ready && accel_call "$1" info >/dev/null 2>&1 ;;
        *) accel_call "$1" driver_ready ;;
    esac
}

# A failed SMI query alone never means the driver is absent. Require a clean
# package inventory and an explicit module-not-found result, including for
# drivers installed outside the package manager.
_host_driver_absent() {
    local module tool pattern platform packages status modules
    case $1 in
        nvidia)
            module=nvidia tool=nvidia-smi
            [[ ! -e /usr/bin/nvidia-uninstall && ! -e /proc/driver/nvidia/version ]] || return 1
            pattern='^(nvidia-(driver|open|dkms|kernel|kmod|headless|utils|smi|compute-utils)|cuda-drivers|linux-(modules|objects)-nvidia|[ak]mod-nvidia|xorg-x11-drv-nvidia|libnvidia-(compute|gl)|libcuda1)' ;;
        furiosa-rngd) module=furiosa_rngd tool=furiosa-smi pattern='^furiosa-(driver-rngd|smi)' ;;
        furiosa-warboy) module=furiosa tool=furiosactl pattern='^furiosa-(driver-warboy|toolkit)' ;;
        tenstorrent) module=tenstorrent tool=tt-smi pattern='^(tenstorrent|tt-kmd|tt-smi)' ;;
        *) return 1 ;;
    esac
    [[ -d /sys/module && ! -d /sys/module/$module ]] || return 1
    command -v timeout >/dev/null || return 1
    command -v "$tool" >/dev/null && return 1
    if [[ $1 == tenstorrent ]] && tt_smi_executable >/dev/null; then return 1; fi
    if status=$(LC_ALL=C modinfo "$module" 2>&1); then return 1; else [[ $? == 1 ]] || return 1; fi
    [[ $status == "modinfo: ERROR: Module $module not found." ]] || return 1
    if command -v dkms >/dev/null; then
        modules=$(dkms status) || return 1
        [[ ! $modules =~ (^|[[:space:]])($module|${module//_/-}|furiosa-driver-${1#furiosa-})[/,-] ]] || return 1
    elif [[ -d /var/lib/dkms ]]; then
        return 1
    fi
    platform=$(platform_detect host) || return 1
    case ${platform##* } in
        apt) packages=$(dpkg-query -W -f='${Package}\n') || return 1 ;;
        dnf) packages=$(rpm -qa --qf '%{NAME}\n') || return 1 ;;
        *) return 1 ;;
    esac
    awk -v pattern="$pattern" '
        NF != 1 || $1 !~ /^[A-Za-z0-9_+.~-]+$/ || $1 ~ pattern {bad=1}
        END {exit (!NR || bad)}' <<< "$packages"
}

_host_driver_install() {
    local id=$1 version=${2:-latest}
    case $id in
        nvidia) accel_call "$id" install_driver driver --driver-version "$version" ;;
        furiosa-rngd) accel_call "$id" install_driver driver "$version" ;;
        furiosa-warboy) accel_run_setup install-furiosa.sh --non-interactive --driver-only warboy "$version" ;;
        tenstorrent) accel_call "$id" install_driver driver --driver-only "$version" ;;
        *) return 2 ;;
    esac
}

# 0 ready, 2 error (takes precedence), 3 manual reboot required. Keep all
# reboot reasons even if another vendor failed. Never reboot from this module.
ensure_host_drivers() {
    local vendor=${1-all} version=${2-} id failed=0
    local -a selected=()
    driver_reboot_reasons=
    (( $# <= 2 )) || return 2
    case $vendor in
        rngd|warboy) vendor=furiosa-$vendor ;;
        all|nvidia|furiosa|furiosa-rngd|furiosa-warboy|tenstorrent) ;;
        *) printf '지원하지 않는 드라이버 대상: %s\n' "$vendor" >&2; return 2 ;;
    esac
    if [[ ! -v accelerators ]]; then
        accelerators=$(detect_accelerators) || { unset accelerators; return 2; }
    fi
    while IFS= read -r id; do
        [[ -n $id ]] || continue
        case $vendor:$id in
            all:*|furiosa:furiosa-*|furiosa:unsupported:1ed2:*|tenstorrent:unsupported:1e52:*) ;;
            *) [[ $id == "$vendor" ]] || continue ;;
        esac
        case $id in
            nvidia|furiosa-rngd|furiosa-warboy|tenstorrent) selected+=("$id") ;;
            *) printf '지원하지 않는 가속기: %s\n' "$id" >&2; failed=1 ;;
        esac
    done <<< "$accelerators"
    if [[ $vendor != all && ${#selected[@]} == 0 ]]; then
        printf '%s 장치가 감지되지 않았습니다.\n' "$vendor" >&2
        return 2
    fi
    if [[ -n $version && $version != latest ]]; then
        if (( ${#selected[@]} != 1 )) || [[ ! $version =~ ^[0-9][a-zA-Z0-9.+:~-]*$ ]] ||
            { [[ ${selected[0]} == nvidia ]] && ! valid_nvidia_driver_version "$version"; }; then
            printf '단일 대상과 올바른 드라이버 버전을 지정하세요: %s\n' "$version" >&2
            return 2
        fi
    fi
    for id in "${selected[@]}"; do
        if _host_driver_ready "$id"; then
            printf '%s 드라이버 정상 · 기존 버전 유지\n' "$id"
        elif ! _host_driver_absent "$id"; then
            printf '%s 드라이버 오류 또는 설치 상태 확인 불가 · 변경하지 않습니다.\n' "$id" >&2
            failed=1
        elif ! _host_driver_install "$id" "$version"; then
            printf '%s 드라이버 설치 실패\n' "$id" >&2
            failed=1
        elif ! _host_driver_ready "$id"; then
            printf '%s 드라이버 설치 완료 · 수동 재부팅 후 장치를 다시 확인하세요.\n' "$id" >&2
            driver_reboot_reasons+="${driver_reboot_reasons:+$'\n'}$id 드라이버 설치 후 장치 재확인 필요"
        fi
    done
    (( ! failed )) || return 2
    [[ -z $driver_reboot_reasons ]] || return 3
    return 0
}
