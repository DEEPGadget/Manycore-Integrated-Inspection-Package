#!/usr/bin/env bash
set -euo pipefail
repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
export MANYCORE_STORAGE_ROOT="$work/storage"
mkdir "$work/bin"
# Explicit conflicts must stop before bootstrap, hardware access, or host installation.
for option in --driver --install-docker; do
    args=(--sn isolation-check --inspection-type software --release-type new --fio-profile readonly --burn-seconds 0 "$option")
    if [[ $option == --driver ]]; then args+=(latest); fi
    rc=0
    bash "$repo/run-inspection.sh" "${args[@]}" > "$work/out" 2>&1 || rc=$?
    [[ $rc == 2 ]]
    grep -Fq -- '격리 설치에서는 호스트 설치 옵션을 사용할 수 없습니다.' "$work/out"
done
help=$(bash "$repo/run-inspection.sh" --help)
grep -Fq -- '--isolate-packages' <<< "$help"
printf 'PASS: new software start rejects host installation options before setup\n'
