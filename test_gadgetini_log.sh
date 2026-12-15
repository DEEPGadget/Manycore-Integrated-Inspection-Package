#!/usr/bin/env bash
# Checks item 16 (16_gadgetini.log) against mocked systemctl/journalctl.
# docker run --rm --mount "type=bind,source=$PWD,target=/work,readonly" manycore-inspection-test bash /work/test_gadgetini_log.sh
set -eu
repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
base=$(mktemp -d)
trap 'rm -rf "$base"' EXIT
mkdir "$base/bin"
export PATH="$base/bin:$PATH"
cat > "$base/bin/systemctl" <<'MOCK'
#!/bin/sh
case "$1" in
    cat) test -n "${MOCK_GADGETINI_STATE:-}";;
    status) printf '* data_crawler.service - mock\n   Active: %s\n' "$MOCK_GADGETINI_STATE"; exit 3;;
    show) printf '%s\n' "$MOCK_GADGETINI_STATE";;
    *) exit 1;;
esac
MOCK
cat > "$base/bin/journalctl" <<'MOCK'
#!/bin/sh
printf '2026-12-14T10:00:00+0900 host data_crawler_host.py[1]: mock crawler sample\n'
MOCK
chmod +x "$base/bin/systemctl" "$base/bin/journalctl"

source "$repo/inspection-lib/results.sh"
source "$repo/inspection-lib/collect.sh"
run_started_at=now os_context=test host=mock
update_manifest() { printf '%s\n' "$6" > "$run_dir/status"; }

check() {
    local sn=$1 state=$2 expected=$3 text=$4
    serial=$sn run_dir="$base/$sn-${state:-none}"
    mkdir -p "$run_dir/raw"
    MOCK_GADGETINI_STATE=$state capture_gadgetini 2>/dev/null
    [[ $(<"$run_dir/status") == "$expected" ]] || { printf 'FAIL %s %s: status %s\n' "$sn" "$state" "$(<"$run_dir/status")"; exit 1; }
    grep -Fq -- "$text" "$run_dir/16_gadgetini.log" || { printf 'FAIL %s %s: missing %s\n' "$sn" "$state" "$text"; exit 1; }
}

check DG1102100001 '' not_collected 'Gadgetini 미설치 대상 (DG1'
check DG4102100001 active not_collected 'Gadgetini 미설치 대상 (DG4'
check DG5102100001 '' error 'DG5 이상은 설치 대상입니다'
check DG5102100002 active collected 'mock crawler sample'
check DG5102100003 inactive error 'data_crawler.service가 실행 중이 아닙니다'
check unknown '' manual 'Gadgetini 서비스를 찾을 수 없습니다'
check unknown active collected 'mock crawler sample'
grep -Fq 'Active: active' "$base/DG5102100002-active/raw/16_gadgetini.log"
for sn in DG5102100001 dg6x DG9; do gadgetini_install_target "$sn" || { printf 'FAIL install target %s\n' "$sn"; exit 1; }; done
for sn in DG1102100001 DG4102100001 unknown MOCK8 DG-01; do
    if gadgetini_install_target "$sn"; then printf 'FAIL not install target %s\n' "$sn"; exit 1; fi
done
printf 'gadgetini log tests passed\n'
