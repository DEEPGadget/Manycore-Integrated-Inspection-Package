#!/usr/bin/env bash
# 모든 어댑터가 필수 함수를 구현했는지 확인한다.
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/../accelerators.sh"
if accel_validate; then
    printf '가속기 어댑터 %s개 확인 · %s\n' "${#accel_registered[@]}" "${accel_registered[*]}"
else
    exit 1
fi
