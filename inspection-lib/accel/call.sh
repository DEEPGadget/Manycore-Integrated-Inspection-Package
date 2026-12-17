#!/usr/bin/env bash
# 어댑터 함수를 새 프로세스로 실행한다 (timeout·로그 수집용). 예: bash inspection-lib/accel/call.sh tenstorrent prepare_burn_tool
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/../storage.sh"
manycore_storage_paths
source "$(dirname -- "${BASH_SOURCE[0]}")/../accelerators.sh"
accel_call "$@"
