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

stamp=$(date '+%Y%m%d_%H%M%S_%N')
sessions="$manycore_result_dir/functest"
ensure_manycore_output_dir "$manycore_result_dir"
ensure_manycore_output_dir "$sessions"
case_output="$sessions/$stamp"
as_manycore_operator mkdir -- "$case_output"

options=(--inspection-type hardware --output "$case_output")
if (( burn )); then
    options+=(--burning no-disk --burn-seconds "$seconds")
fi
MANYCORE_INITIAL_BURN=1 bash "$script_dir/run-inspection.sh" "${options[@]}"
shopt -s nullglob
hardware_dirs=("$case_output"/inspection_*/hardware)
if (( ${#hardware_dirs[@]} != 1 )); then
    printf '이번 검수의 하드웨어 자료를 확인할 수 없습니다. %s\n' "$case_output" >&2
    exit 2
fi
hardware_dir=${hardware_dirs[0]}
as_manycore_operator ln -sT -- "$(realpath --relative-to="$script_dir" "$hardware_dir")" "$script_dir/functest_$stamp"
printf 'HW %s\n' "$hardware_dir"
if (( burn )) && ! jq -e '.items["25_burnin"].status=="collected"' "$hardware_dir/manifest.json" >/dev/null; then
    exit 2
fi
