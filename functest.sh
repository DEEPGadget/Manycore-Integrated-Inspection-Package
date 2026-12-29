#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source "$script_dir/inspection-lib/execution-log.sh"
run_with_execution_log "${BASH_SOURCE[0]}" "$@"

args=("$@")
burn=0
while (( $# )); do
    case "$1" in
        --burn) burn=1 ;;
        --time)
            if [[ ! ${2:-} =~ ^[1-9][0-9]{0,7}$ ]]; then
                printf '%s\n' '--time에는 초 단위 양수를 지정하세요.' >&2
                exit 2
            fi
            shift ;;
        --help|-h) printf '사용법: bash functest.sh [--burn [--time 초]]\n하드웨어 검수는 장비 수집만 실행합니다. 버닝 옵션은 기존 호출 호환용입니다.\n'; exit 0 ;;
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

if (( burn )); then printf '하드웨어 검수 정책에 따라 버닝을 생략합니다.\n'; fi
bash "$script_dir/run-inspection.sh" --inspection-type hardware --output "$case_output"
shopt -s nullglob
hardware_dirs=("$case_output"/inspection_*/hardware)
if (( ${#hardware_dirs[@]} != 1 )); then
    printf '이번 검수의 하드웨어 자료를 확인할 수 없습니다. %s\n' "$case_output" >&2
    exit 2
fi
hardware_dir=${hardware_dirs[0]}
as_manycore_operator ln -sT -- "$(realpath --relative-to="$script_dir" "$hardware_dir")" "$script_dir/functest_$stamp"
printf 'HW %s\n' "$hardware_dir"
