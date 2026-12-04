#!/usr/bin/env bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/../inspection-lib/execution-log.sh"
run_with_execution_log "${BASH_SOURCE[0]}" "$@"

usage() {
    printf 'Usage: sudo bash install-tenstorrent.sh [--non-interactive] [DRIVER_VERSION] [TT_SMI_VERSION]\n'
    printf 'Installs tenstorrent-dkms and tt-smi for Wormhole or Blackhole on Ubuntu 22.04/24.04 amd64.\n'
    printf 'Omit versions or use latest to install the APT candidate.\n'
}
if [[ ${1:-} == --non-interactive ]]; then shift; fi
if [[ ${1:-} == --help || ${1:-} == -h ]]; then usage; exit 0; fi
(( $# <= 2 )) || { usage >&2; exit 2; }

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source "$script_dir/npu-driver-apt.sh"
driver=$(package_spec tenstorrent-dkms "${1:-}")
tool=$(package_spec tt-smi "${2:-}")
read_npu_host
install_npu_packages tenstorrent https://ppa.tenstorrent.com/ubuntu/ "$codename" \
    https://ppa.tenstorrent.com/tt-pkg-key.asc manycore-tenstorrent "$driver" "$tool"
