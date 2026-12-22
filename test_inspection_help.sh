#!/usr/bin/env bash
set -euo pipefail

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
export MANYCORE_STORAGE_ROOT="$work"

help=$(bash "$repo/run-inspection.sh" --help)
for expected in \
    'gpu-only: 감지된 가속기(NVIDIA·RNGD·Tenstorrent)' \
    'off: 버닝만 생략' \
    'fio --readonly' \
    'CPU 클럭·쓰로틀링'; do
    if ! grep -Fq -- "$expected" <<< "$help"; then
        printf '통합 도움말 누락: %s\n' "$expected" >&2
        exit 1
    fi
done
for limit in 'gpu 1~75 75' 'cpu 1~105 105' 'dimm 1~95 85'; do
    read -r target range default <<< "$limit"
    grep -Eq -- "--$target-temp-limit .*${range}°C.*기본 ${default}°C" <<< "$help"
done
initial=$(bash "$repo/run-inspection.sh" initial --help)
grep -Fq -- '가속기 70°C · CPU 105°C · DIMM 85°C' <<< "$initial"
printf 'PASS: inspection burn-in help\n'
