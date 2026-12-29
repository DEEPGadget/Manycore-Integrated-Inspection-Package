#!/usr/bin/env bash

storcli64_path=/opt/MegaRAID/storcli/storcli64

storcli_available() { [[ -f $storcli64_path && -x $storcli64_path ]]; }

raid_view() {
    awk 'tolower($0) ~ /^[[:space:]]*status[[:space:]]*=[[:space:]]*failure/ {failed=1}
         NF {seen=1; print} END {if (failed || !seen) exit 1}'
}

raid() {
    local id=$1
    shift
    if storcli_available; then
        capture "$id" raid_view 45 "$storcli64_path" "$@"
    else
        write_result "$id" not_collected "StorCLI 실행 파일 없음 또는 실행 불가: $storcli64_path"
    fi
}

raid_cli() {
    local usage='사용 형식: sudo bash run-inspection.sh raid [status|controllers|disks|events]' operation=${1:-status}
    local -a args
    if (( $# > 1 )); then printf '%s\n' "$usage" >&2; return 2; fi
    case "$operation" in
        -h|--help) printf '%s\n' "$usage" "StorCLI: $storcli64_path (읽기 전용 조회)"; return 0 ;;
        status) args=(/c0 show) ;;
        controllers) args=(show) ;;
        disks) args=(/call/eall/sall show) ;;
        events) args=(/call show events) ;;
        *) printf '%s\n' "$usage" >&2; return 2 ;;
    esac
    if ! storcli_available; then
        printf 'StorCLI 실행 파일 없음 또는 실행 불가: %s\n' "$storcli64_path" >&2
        return 2
    fi
    timeout -k 5 45 "$storcli64_path" "${args[@]}" | raid_view
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    set -euo pipefail
    raid_cli "$@"
fi
