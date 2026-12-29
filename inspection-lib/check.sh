#!/usr/bin/env bash

inspection_check() {
    local scope=${1-all} vendor failed=0 count sensors
    local -a packages=()
    case "$scope" in
        -h|--help) printf '%s\n' '사용 형식: check [all|burn|gpu|cpu|nvme] · 설치/빌드 없이 확인' \
            'all 및 gpu는 NVIDIA가 2장 이상일 때 NCCL 실행기까지 확인합니다. burn은 NCCL을 제외합니다.'; return 0 ;;
        all|burn|gpu|cpu|nvme) (( $# <= 1 )) || return 2 ;;
        *) printf '지원하지 않는 확인 대상: %s\n' "$scope" >&2; return 2 ;;
    esac
    if ! isolated_open existing || ! isolated_cache_available; then
        printf '[미준비] 격리 환경 또는 jq · install common 필요\n' >&2
        return 2
    fi
    sensors=$(platform_sensors_package "$isolated_family") || return 2
    case $scope in
        all) isolated_profile_packages full || return 2 ;;
        burn) packages=(stress-ng "$sensors" nvme-cli fio pciutils) ;;
        cpu) packages=(stress-ng "$sensors") ;;
        nvme) packages=(nvme-cli fio) ;;
        gpu) packages=(pciutils "$sensors") ;;
    esac
    if [[ $scope != all ]]; then packages+=(jq); fi
    isolated_ready "${packages[@]}" && isolated_activate || return 2
    if [[ $scope == all || $scope == burn || $scope == gpu ]]; then
        accelerators=$(detect_accelerators) || { printf '가속기 감지 실패\n' >&2; return 2; }
        if [[ $scope == gpu ]] && ! accel_any_present; then printf '대상 가속기가 없습니다.\n' >&2; failed=1; fi
        if grep -q '^unsupported:' <<< "$accelerators"; then printf '미지원 장치: %s\n' "$accelerators" >&2; failed=1; fi
        while IFS= read -r vendor; do
            [[ -n $vendor ]] || continue
            if _host_driver_ready "$vendor"; then printf '[확인] %s 드라이버\n' "$vendor"
            else printf '[미준비] %s 드라이버\n' "$vendor" >&2; failed=1; fi
            if [[ $vendor == nvidia ]]; then
                if [[ $scope != burn ]]; then
                    count=$(nvidia_pci_count) || return 2
                    if (( count >= 2 )) && ! existing_nccl_executable >/dev/null; then
                        printf '[미준비] NCCL · install nccl-tests 필요\n' >&2; failed=1
                    fi
                fi
                if ! existing_gadget_dir >/dev/null; then
                    printf '[미준비] gadget-burn · install gadget-burn 필요\n' >&2; failed=1
                fi
            elif [[ $vendor == furiosa-rngd ]]; then
                if ! existing_rngd_tool_dir >/dev/null; then
                    printf '[미준비] %s · install burnin 필요\n' "$vendor" >&2; failed=1
                fi
            elif [[ $vendor != tenstorrent ]] || ! existing_tt_executable >/dev/null; then
                printf '[미준비] %s · install burnin 필요\n' "$vendor" >&2; failed=1
            fi
        done < <(accel_present)
    fi
    (( failed == 0 )) || return 2
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    exec bash "$(dirname -- "${BASH_SOURCE[0]}")/../run-inspection.sh" check "$@"
fi
