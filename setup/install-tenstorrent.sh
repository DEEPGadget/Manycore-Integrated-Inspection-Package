#!/usr/bin/env bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/../inspection-lib/execution-log.sh"
run_with_execution_log "${BASH_SOURCE[0]}" "$@"

usage() {
    printf 'Usage: sudo bash install-tenstorrent.sh [--non-interactive] [DRIVER_VERSION] [TT_SMI_VERSION]\n'
    printf 'Installs the official TT-KMD (tenstorrent-dkms) and TT-SMI packages for Wormhole and Blackhole on Ubuntu 22.04/24.04 amd64.\n'
    printf 'Omit versions or use latest to install the APT candidate.\n'
}
if [[ ${1:-} == --non-interactive ]]; then shift; fi
if [[ ${1:-} == --help || ${1:-} == -h ]]; then usage; exit 0; fi
(( $# <= 2 )) || { usage >&2; exit 2; }

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source "$script_dir/npu-driver-apt.sh"
source "$script_dir/tt-python.sh"
source "$script_dir/../inspection-lib/accelerators.sh"
driver=$(package_spec tenstorrent-dkms "${1:-}")
tool=$(package_spec tt-smi "${2:-}")
read_npu_host
install_npu_packages tenstorrent https://ppa.tenstorrent.com/ubuntu/ "$codename" \
    https://ppa.tenstorrent.com/tt-pkg-key.asc manycore-tenstorrent "$driver" "$tool"

cache=$(tt_smi_cache)
if smi_display_version=$(tt-smi --version 2>&1); then
    printf 'TT-SMI %s\n' "$smi_display_version"
    if [[ -f $cache/.ready ]]; then rm -f -- "$cache/.ready"; fi
else
    # Some vendor DEBs omit tt-umd even though their Python distribution declares it.
    printf 'TT-SMI 시스템 패키지 실행 오류 · %s\n' "${smi_display_version##*$'\n'}" >&2
    smi_package=$(dpkg-query -W -f='${Version}' tt-smi)
    smi_version=${smi_package##*:}
    smi_version=${smi_version%%-*}
    [[ $smi_version =~ ^[0-9]+(\.[0-9]+)+$ ]] ||
        { printf 'TT-SMI Python 배포 버전을 확인할 수 없습니다. %s\n' "$smi_package" >&2; exit 2; }
    ensure_manycore_dir "$manycore_storage_root"
    ensure_manycore_dir "$manycore_build_dir"
    ensure_manycore_dir "$cache"
    exec {smi_lock}< "$cache"
    flock -x "$smi_lock"
    if [[ ! -f $cache/.ready || ! -x $cache/venv/bin/tt-smi || $(<"$cache/.ready") != "$smi_version" ]]; then
        printf 'TT-SMI APT 의존성 오류 · 공식 Python 배포본 %s 준비\n' "$smi_version"
        ensure_tt_python
        if [[ -f $cache/.ready ]]; then rm -f -- "$cache/.ready"; fi
        python3 -m venv "$cache/venv"
        "$cache/venv/bin/python" -m pip --disable-pip-version-check install "tt-smi==$smi_version"
        "$cache/venv/bin/tt-smi" --version
        printf '%s\n' "$smi_version" > "$cache/.ready"
    else
        "$cache/venv/bin/tt-smi" --version
    fi
    exec {smi_lock}<&-
fi

printf 'TT-SMI 실행 파일 · %s\n' "$(tt_smi_executable)"

if [[ ! -d /sys/module/tenstorrent ]] && ! modprobe tenstorrent; then
    printf '%s\n' '현재 부팅에서 Tenstorrent 모듈을 로드하지 못했습니다. 재부팅 후 장치 인식을 확인하세요.' >&2
fi
