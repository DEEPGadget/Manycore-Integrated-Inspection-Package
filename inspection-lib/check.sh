#!/usr/bin/env bash

inspection_check() {
    local scope=${1:-all} tool vendor failed=0
    local -a tools=(jq)
    case "$scope" in
        -h|--help) printf '사용 형식: check [all|burn|gpu|cpu|nvme] · 설치/빌드 없이 확인\n'; return 0 ;;
        all|burn|gpu|cpu|nvme) (( $# <= 1 )) || return 2 ;;
        *) printf '지원하지 않는 확인 대상: %s\n' "$scope" >&2; return 2 ;;
    esac
    if ! platform_use_existing; then printf '[미준비] 격리 환경 · install common 필요\n' >&2; failed=1; fi
    case $scope in all|burn|cpu) tools+=(stress-ng sensors) ;; esac
    case $scope in all|burn|nvme) tools+=(nvme fio) ;; esac
    case $scope in all|burn|gpu) tools+=(lspci) ;; esac
    for tool in "${tools[@]}"; do
        if have "$tool"; then printf '[확인] %s: %s\n' "$tool" "$(command -v "$tool")"
        else printf '[미준비] %s\n' "$tool" >&2; failed=1; fi
    done
    if [[ $scope == all || $scope == burn || $scope == gpu ]]; then
        accelerators=$(detect_accelerators) || { printf '가속기 감지 실패\n' >&2; return 2; }
        if [[ $scope == gpu ]] && ! accel_any_present; then printf '대상 가속기가 없습니다.\n' >&2; failed=1; fi
        if grep -q '^unsupported:' <<< "$accelerators"; then printf '미지원 장치: %s\n' "$accelerators" >&2; failed=1; fi
        while IFS= read -r vendor; do
            [[ -n $vendor ]] || continue
            if accel_call "$vendor" driver_ready; then printf '[확인] %s 드라이버\n' "$vendor"
            else printf '[미준비] %s 드라이버\n' "$vendor" >&2; failed=1; fi
            if [[ $vendor == nvidia ]]; then
                if ! existing_gadget_dir >/dev/null; then
                    printf '[미준비] gadget-burn · install gadget-burn 필요\n' >&2; failed=1
                fi
            elif [[ $vendor == furiosa-rngd ]]; then
                if ! existing_rngd_tool_dir >/dev/null; then
                    printf '[미준비] %s · install burnin 필요\n' "$vendor" >&2; failed=1
                fi
            elif ! accel_call "$vendor" burn_tool_ready; then
                printf '[미준비] %s · install burnin 필요\n' "$vendor" >&2; failed=1
            fi
        done < <(accel_present)
    fi
    (( failed == 0 )) || return 2
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    exec bash "$(dirname -- "${BASH_SOURCE[0]}")/../run-inspection.sh" check "$@"
fi
