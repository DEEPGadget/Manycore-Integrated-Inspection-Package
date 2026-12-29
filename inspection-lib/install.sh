#!/usr/bin/env bash
# Driver and configuration changes are separate capabilities. No reboot here.
factory_prepare_new() {
    local rc=0 reboot=0 defer_persistence=0
    reboot_reasons=
    [[ $mode == start && $inspection_type == software && $release_type == new && ${factory_run:-0} == 1 ]] || return 0
    printf '[NEW] 감지된 가속기의 드라이버 확인\n' >&2
    ensure_host_drivers all || rc=$?
    case $rc in
        0) ;;
        3) reboot=1; defer_persistence=1; reboot_reasons=${driver_reboot_reasons:-드라이버 설치} ;;
        *) return 2 ;;
    esac
    printf '[NEW] 승인된 시스템 설정 확인 및 적용\n' >&2
    rc=0
    apply_inspection_config || rc=$?
    case $rc in
        0) ;;
        3) reboot=1; reboot_reasons+="${reboot_reasons:+$'\n'}${config_reboot_reasons:-시스템 설정 변경}" ;;
        *) return 2 ;;
    esac
    if (( reboot )); then return 3; fi
}

ensure_vendor_workload() {
    local vendor=$1
    case $vendor in
        nvidia)
            if [[ -n ${burnin:-} ]]; then [[ -f $burnin && -x $burnin ]]; return; fi
            if (( ! install_cuda )); then
                gadget_dir=${BURN_DIR:-$setup_workdir/projects/gadget-burn}
                [[ -x $gadget_dir/gadget_burn ]] || { printf 'CUDA 준비 생략: 기존 gadget_burn 실행 파일이 없습니다.\n' >&2; return 2; }
            else
                ensure_isolated_gadget_burn || return
            fi ;;
        tenstorrent|furiosa-rngd) ensure_isolated_npu "$vendor" || return ;;
        *) return 2 ;;
    esac
}

install_detected_workloads() {
    local vendor failed=0 count
    while IFS= read -r vendor; do
        [[ -n $vendor ]] || continue
        printf '[설치] %s 번인 의존성\n' "$vendor" >&2
        ensure_vendor_workload "$vendor" || failed=1
        if [[ $vendor == nvidia && ${1:-} == all ]]; then
            count=$(LC_ALL=C lspci -Dn | awk '$3~/^10de:/ && $2~/^(0300|0302|0380|1200):$/ {n++} END {print n+0}') || return 2
            if (( count >= 2 )); then ensure_isolated_nccl_tests || failed=1; fi
        fi
    done < <(accel_present)
    (( failed == 0 )) || return 2
}

install_cli() {
    local usage='사용 형식: install [all|common|driver [nvidia|furiosa|tenstorrent]|cuda|nccl|gadget-burn|nccl-tests|burnin] [--version VERSION]'
    local target=${1:-all} vendor=all version= rc=0 pending=0
    case $target in
        --help|-h) printf '%s\n' "$usage" \
            '  all (기본): 감지한 모든 지원 벤더의 누락 드라이버와 검수 도구 준비. 설정·재부팅 없음.' \
            '  common: 격리 공통 도구만 설치. driver: 기존 정상 드라이버 유지, 누락된 벤더만 순차 설치.' \
            '  driver [all|nvidia|furiosa|furiosa-rngd|furiosa-warboy|tenstorrent]: 생략 시 all.' \
            '  driver nvidia --version 580-open: NVIDIA 드라이버 버전 선택 예시.' \
            '  cuda / nccl / gadget-burn / nccl-tests: --version X.Y는 CUDA 버전 (기본 12.9).' \
            '  burnin: 감지된 가속기 번인 도구 준비. 실제 부하는 실행하지 않습니다.' \
            '  호스트 드라이버 설치 후 종료 코드 3이면 수동 재부팅 뒤 같은 install 명령을 실행하세요.'; return ;;
        all|common|driver|cuda|nccl|gadget-burn|nccl-tests|burnin) ;;
        *) die "$usage" ;;
    esac
    if (( $# )); then shift; fi
    if [[ $target == driver && -n ${1:-} && $1 != --* ]]; then
        vendor=$1; shift
        case $vendor in nvidia|furiosa|furiosa-rngd|furiosa-warboy|tenstorrent|all) ;; *) die "$usage" ;; esac
    fi
    if (( $# )); then
        [[ $# == 2 && $1 == --version && -n $2 ]] || die "$usage"
        version=$2
        case "$target:$vendor" in
            driver:nvidia) [[ $version =~ ^[0-9]{3}([.][0-9]+)*(-[a-z-]+)?$ ]] || die "$usage" ;;
            cuda:*|nccl:*|gadget-burn:*|nccl-tests:*) [[ $version =~ ^[1-9][0-9][.][0-9]+$ ]] || die 'CUDA 호환 버전을 MAJOR.MINOR로 입력하세요.'; cuda=$version ;;
            *) die "$usage" ;;
        esac
    fi
    (( EUID == 0 )) || die 'sudo로 실행하세요.'
    isolate_packages=1
    if [[ $target == driver ]] && have lspci; then :; else
        platform_install_tools full || return 2
    fi
    case $target in
        common) return 0 ;;
        cuda) ensure_isolated_cuda "$version"; return ;;
        nccl) ensure_isolated_nccl "$version"; return ;;
        gadget-burn) ensure_vendor_workload nvidia; return ;;
        nccl-tests) ensure_isolated_nccl_tests; return ;;
    esac
    accelerators=$(detect_accelerators) || die 'PCI 장치 감지 실패'
    printf '감지: %s\n' "${accelerators:-가속기 없음}" >&2
    if [[ $target == driver || $target == all ]]; then
        ensure_host_drivers "$vendor" "$version" || rc=$?
        case $rc in
            0) ;;
            3) pending=1; printf '수동 재부팅 필요: %s\n' "${driver_reboot_reasons:-드라이버 설치}" >&2 ;;
            *) return 2 ;;
        esac
    fi
    if (( pending )); then printf '재부팅 후 같은 설치 명령을 다시 실행하세요.\n' >&2; return 3; fi
    if [[ $target != driver ]]; then
        install_detected_workloads "$target" || return 2
    fi
    printf '설치 완료 · 설정 변경 및 재부팅 없음\n'
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    exec bash "$(dirname -- "${BASH_SOURCE[0]}")/../run-inspection.sh" install "$@"
fi
