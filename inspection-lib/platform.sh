#!/usr/bin/env bash
# Installers share the OS matrix, not the host package database.
platform_family() {
    local scope=$1 id=$2 version=$3 arch=$4
    [[ $scope == host || $scope == isolated ]] || return 2
    [[ $arch == x86_64 ]] || { printf 'Unsupported architecture: %s\n' "$arch" >&2; return 2; }
    case "$scope:$id:$version" in
        host:linuxmint:21|host:linuxmint:21.*) printf 'apt\n' ;;
        host:rhel:9|host:rhel:9.*) printf 'dnf\n' ;;
        *:ubuntu:22.04|*:ubuntu:24.04|*:ubuntu:26.04) printf 'apt\n' ;;
        *:rocky:9|*:rocky:9.*) printf 'dnf\n' ;;
        *) printf 'Unsupported platform (%s): %s %s\n' "$scope" "$id" "$version" >&2; return 2 ;;
    esac
}

platform_detect() (
    local scope=$1 family arch
    source /etc/os-release || return
    arch=$(uname -m) || return
    family=$(platform_family "$scope" "${ID:-}" "${VERSION_ID:-}" "$arch") || return
    printf '%s %s %s %s\n' "$ID" "$VERSION_ID" "$arch" "$family"
)

platform_sensors_package() {
    case $1 in
        apt) printf 'lm-sensors\n' ;;
        dnf) printf 'lm_sensors\n' ;;
        *) return 2 ;;
    esac
}

# Shared user-space tools only; never add drivers, servers or OS setup here.
platform_inspection_packages() {
    local family=$1 profile=$2 custom_fio=${3:-}
    local -a tools=(nvme-cli smartmontools pciutils usbutils dmidecode ipmitool ethtool lshw sysstat)
    local sensors
    sensors=$(platform_sensors_package "$family") || return
    tools+=("$sensors")
    case "$profile" in
        full|no-disk|cpu-only) tools+=(stress-ng) ;;
        off|gpu-only) ;;
        *) return 2 ;;
    esac
    if [[ $profile == full && -z $custom_fio ]]; then tools+=(fio); fi
    printf '%s\n' "${tools[@]}"
}

platform_install_tools() {
    isolated_open install || return
    prepare_isolated_tools "$1" || return
    isolated_activate
}

# Only full inspections need disk and CPU load tools. Driver discovery alone
# may use host lspci; vendor builds need a root, not the collection suite.
platform_prepare_install() {
    case $1 in
        common|all) platform_install_tools full; return ;;
        driver) if have lspci; then return 0; fi ;;
        cuda|nccl|gadget-burn|nccl-tests|burnin) ;;
        *) return 2 ;;
    esac
    isolated_open install || return
    case $1 in
        driver|burnin)
            isolated_ready pciutils >/dev/null || isolated_with_exclusive isolated_refresh pciutils || return
            isolated_activate ;;
        *) isolated_with_exclusive isolated_bootstrap ;;
    esac
}

# Read-only lookup for status/resume, including machines without host jq.
platform_use_existing() {
    local held=${isolated_work_fd:-}
    local -a packages=(jq)
    isolated_open existing || return
    if [[ ${mode:-} == status ]] && (( EUID != 0 && $# == 0 )); then
        isolated_query_tool jq && return 0
    elif { (( $# == 0 )) || isolated_profile_packages "$1"; } && isolated_ready "${packages[@]}" >/dev/null; then
        isolated_activate
        return
    fi
    if [[ -z $held ]]; then
        exec {isolated_work_fd}<&- {isolated_base_fd}<&-
        unset isolated_work_fd isolated_base_fd isolated_family isolated_version
        isolated_work=
    fi
    return 1
}

platform_cli() {
    local usage='사용 형식: bash run-inspection.sh platform {info|status|init|install|clean|reset} [--burning PROFILE]'
    local action=${1-info}
    if (( $# )); then shift; fi
    if (( $# == 1 )) && [[ $1 == --help || $1 == -h ]]; then action=--help; fi
    case $action in
        -h|--help) printf '%s\n' "$usage" \
            'info: 지원 환경 확인. status: 설치 없이 패키지·도구 버전 확인 (기본 off).' \
            'init/install: 격리 도구 준비·재사용. status/init/install만 --burning 지원.' \
            'clean/reset: 현재 환경 삭제 (사용 중 거부, Ubuntu Base 캐시 유지).' ;;
        info|clean|reset)
            (( $# == 0 )) || { printf '%s\n' "$usage" >&2; return 2; }
            if [[ $action == info ]]; then platform_detect isolated; else isolated_clean; fi ;;
        status|init|install)
            if (( $# != 0 )) && [[ $# != 2 || $1 != --burning || -z $2 ]]; then
                printf '%s\n' "$usage" >&2; return 2
            fi
            if [[ $action == status ]]; then isolated_status "${2-off}"; return; fi
            platform_inspection_packages apt "${2-full}" >/dev/null || { printf '%s\n' "$usage" >&2; return 2; }
            if (( EUID != 0 )); then exec sudo -- bash "$script_dir/run-inspection.sh" platform "$action" "$@"; fi
            platform_install_tools "${2-full}" || return 2
            printf '격리 검수 도구 준비 완료 · %s\n' "$isolated_work/bin" ;;
        *) printf '%s\n' "$usage" >&2; return 2 ;;
    esac
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    set -euo pipefail
    script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
    exec bash "$script_dir/run-inspection.sh" platform "$@"
fi
