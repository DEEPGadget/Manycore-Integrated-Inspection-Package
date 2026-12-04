#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source "$script_dir/inspection-lib/execution-log.sh"
run_with_execution_log "${BASH_SOURCE[0]}" "$@"

args=("$@")
burn=0 seconds=300
while (( $# )); do
    case "$1" in
        --burn) burn=1 ;;
        --time)
            if [[ ! ${2:-} =~ ^[1-9][0-9]{0,7}$ ]]; then
                printf '--time에는 초 단위 양수를 지정하세요.\n' >&2
                exit 2
            fi
            seconds=$2
            shift ;;
        --help|-h) printf '사용법: bash functest.sh [--burn [--time 초]]\n'; exit 0 ;;
        *) printf '알 수 없는 옵션: %s\n' "$1" >&2; exit 2 ;;
    esac
    shift
done
if (( EUID != 0 )); then exec sudo -- bash "$script_dir/functest.sh" "${args[@]}"; fi

source "$script_dir/inspection-lib/inspection-data.sh"
stamp=$(date '+%Y%m%d_%H%M%S_%N')
sessions="$manycore_result_dir/functest"
ensure_manycore_output_dir "$manycore_result_dir"
ensure_manycore_output_dir "$sessions"
case_output="$sessions/$stamp"
as_manycore_operator mkdir -- "$case_output"

printf '[1/4] 하드웨어 원본 수집\n'
bash "$script_dir/run-inspection.sh" step baseline --output "$case_output"
mapfile -t manifests < <(find "$case_output" -mindepth 2 -maxdepth 3 -type f -name manifest.json)
if (( ${#manifests[@]} != 1 )); then
    printf '이번 검수의 manifest.json을 확인할 수 없습니다. %s\n' "$case_output" >&2
    exit 2
fi
manifest=${manifests[0]}
run_dir=${manifest%/*}
case_dir=${run_dir%/*}
serial=$(jq -er '.serial' "$manifest")

printf '[2/4] GPU·CPU·RAM 버닝\n'
rc=0
if (( burn )); then
    MANYCORE_INITIAL_BURN=1 bash "$script_dir/run-inspection.sh" step tests \
        --output "$case_output" --sn "$serial" --burning no-disk --burn-seconds "$seconds" || rc=$?
else
    printf '버닝 생략\n'
fi

printf '[3/4] 하드웨어 검수 앱용 파일 정리\n'
hardware_dir="$case_dir/hardware"
write_functest_files "$run_dir/inspection-data.json" "$hardware_dir"
as_manycore_operator ln -sT -- "$(realpath --relative-to="$script_dir" "$hardware_dir")" "$script_dir/functest_$stamp"
printf '[4/4] 결과 저장 완료\nHW %s\nSW %s\n' "$hardware_dir" "$run_dir"
exit "$rc"
