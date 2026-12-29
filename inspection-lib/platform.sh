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

# Shared user-space tools only; never add drivers, servers or OS setup here.
platform_inspection_packages() {
    local family=$1 profile=$2 custom_fio=${3:-}
    local -a tools=(nvme-cli smartmontools pciutils usbutils dmidecode ipmitool ethtool lshw sysstat)
    case "$family" in
        apt) tools+=(lm-sensors) ;;
        dnf) tools+=(lm_sensors) ;;
        *) return 2 ;;
    esac
    case "$profile" in
        full|no-disk|cpu-only) tools+=(stress-ng) ;;
        off|gpu-only) ;;
        *) return 2 ;;
    esac
    if [[ $profile == full && -z $custom_fio ]]; then tools+=(fio); fi
    printf '%s\n' "${tools[@]}"
}

platform_install_tools() {
    local platform version arch family
    read -r platform version arch family < <(platform_detect isolated) || return 2
    printf '검수 도구 설치 · %s %s %s · %s · 격리 전용\n' "$platform" "$version" "$arch" "$family" >&2
    prepare_isolated_tools "$1" "$family" "$version" || return
    export MANYCORE_ISOLATED_PACKAGES=1
}

platform_cli() {
    local usage='사용 형식: bash run-inspection.sh platform {info|install [--burning PROFILE]}'
    case ${1:-info} in
        -h|--help) printf '%s\n' "$usage" 'info: 격리 설치 지원 여부 확인. install: 검수 도구만 격리 설치 (호스트 설치·드라이버 변경 없음).' ;;
        info) (( $# <= 1 )) || { printf '%s\n' "$usage" >&2; return 2; }; platform_detect isolated ;;
        install)
            shift
            if (( $# != 0 )) && [[ $# != 2 || $1 != --burning ]]; then
                printf '%s\n' "$usage" >&2; return 2
            fi
            exec bash "$script_dir/run-inspection.sh" prepare-tools "$@" ;;
        *) printf '%s\n' "$usage" >&2; return 2 ;;
    esac
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    set -euo pipefail
    script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
    platform_cli "$@"
fi
