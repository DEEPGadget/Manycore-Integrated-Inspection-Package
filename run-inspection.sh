#!/usr/bin/env bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/inspection-lib/execution-log.sh"
# monitor는 화면 전용이라 실행 로그를 남기지 않는다
if [[ ${1:-} != monitor ]]; then run_with_execution_log "${BASH_SOURCE[0]}" "$@"; else manycore_storage_paths; fi
umask 027
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
for lib in results accelerators nccl platform isolated-tools isolated-nvidia isolated-npu drivers config install check rngd-burn tt-burnin setup raid collect initial-inspection package-origins log-bundle dimm-temperatures thermal-guard idle-temperatures nvme-burn hw-panel burn-dashboard stress-tests inspection-data progress workflow; do
    source "$script_dir/inspection-lib/$lib.sh"
done
source "$script_dir/setup/build-rngd-burn.sh"

usage() {
    cat <<'EOF'
매니코어소프트 통합 검수 · run-inspection.sh
  run은 --release 필수. 신규 소프트웨어 run은 호스트 드라이버와 설정을 변경할 수 있습니다.
  --fio-profile readonly는 NVMe 부하에만 적용됩니다. 호스트 변경을 차단하지 않습니다.
  명시한 부하가 출고 기본값보다 우선합니다. 빈 값·상충하는 중복 옵션은 실행 전에 거부합니다.

검수 및 결과 (sudo ./run-inspection.sh 명령 [옵션])
  run --release new|add|rma|other   전경 자동 검수. NEW 소프트웨어만 누락 드라이버·설정 적용
  start [옵션]                    명령 생략 시 기본. 격리 도구 준비 후 검수, 신규 호스트 설정 없음
  burn [gpu|cpu|full|no-disk]      격리 도구 준비 후 번인만 실행. NCCL 및 최종 로그 수집 제외
  inspect / logs / report         장비 수집 / 진단 로그 / 기존 검수 JSON 재생성 (각각 별도 명령)
  initial [옵션]                  가속기 초기검수. 기본은 기존 드라이버 사용 (initial --help)
  nccl [옵션]                     선택한 NVIDIA GPU 2장 이상에서 NCCL만 실행
  collect --case-id ID --sn SN --os-context MODE  기존 도구로 수집. 부하는 --run-tests 지정 시만 실행
  status [--sn SN] [--output DIR] [--follow]     검수 진행 상황 확인
  monitor [-n 초] [--once]        가속기·PCIe·CPU 클럭·쓰로틀링·메모리·디스크·BMC 표시
  raid [status|controllers|disks|events]          MegaRAID 읽기 전용 조회
  resume [manifest.json]          수동 재부팅 후 전경 재개. 대기 건이 여러 개면 경로 필수

환경 준비 (각 명령 뒤에 --help로 상세 확인)
  platform info|status|init|install  OS 확인 / 환경 점검 / 격리 도구 준비 (init과 install 동일)
  clean                           platform clean/reset과 동일. 현재 격리 환경 삭제, 캐시·결과 유지
  install [all|common|driver [벤더]|cuda|nccl|gadget-burn|nccl-tests|burnin] [--version 버전]
                                  기본 all: 감지한 벤더의 누락 드라이버와 검수 도구 설치. 설정은 별도
  config [show|diff|apply|restore] [updates|grub|persistence|all]  기본 show. 패키지 설치 없음
  check [all|burn|gpu|cpu|nvme]    준비 상태만 확인. 설치·빌드·부하 없음

장비·경로 [run / start / burn / nccl / inspect / logs / report / collect]
  --sn SN, --serial SN   장비 시리얼 (collect 외 기본값은 SMBIOS 값)
  --case-id ID           검수 ID (collect 외 기본값은 호스트명과 실행 시각)
  --os-context MODE      shipping | test-ssd | test | unknown
  --output DIR           결과 폴더 (기본 체크아웃의 result/)
  --result-group GROUP   결과에 접근할 그룹 (sudo 실행 계정의 기본 그룹)
  --type, --inspection-type TYPE   hardware | software (run/start는 test-ssd 호스트에서 기본 hardware)
  --release, --release-type TYPE   new | add | rma | other (run 필수, 나머지 기본 new)
  --scratch DIR          NVMe 시험 대상으로 검색할 마운트 경로 범위 (선택)

환경 [run / start / burn / nccl]
  --isolate-packages     사용자 공간 도구는 기본 격리. 호스트 설치로 대체하지 않음
  --skip-install         start 전용: 기존 도구만 사용
  --no-cuda              CUDA·NCCL 자동 준비 생략. 기존 번인 실행기가 필요함
  --no-nccl              NCCL 자동 준비 및 시험 생략 (--nccl FILE 지정 시 예외)
  --setup-workdir DIR    빌드·도구 경로 (기본 체크아웃의 build/)

시험 [run / start / burn / nccl / collect --run-tests]
  하드웨어 검수는 장비 수집만 실행. --run-tests 또는 부하 프로필과 함께 지정할 수 없음.
  collect에서는 --run-tests를 지정해야 부하 프로필을 사용할 수 있습니다.
  --burning PROFILE       full | no-disk | gpu-only | cpu-only | off
                          full: CPU·GPU·RAM·NVMe (new 기본)
                          no-disk: CPU·GPU·RAM (add/rma/other 기본)
                          gpu-only: 감지된 가속기(NVIDIA·RNGD·Tenstorrent)만 부하
                          cpu-only: CPU·RAM 부하, NCCL 생략
                          off: 버닝만 생략 (조건을 충족하면 NCCL은 별도로 실행)
  --gpus all|0,2          NVIDIA 버닝·NCCL 대상 GPU 번호 (기본 all)
  --gpu-temp-limit N      가속기(NVIDIA·RNGD·TT) 버닝 중단 온도 1~95°C (기본 85°C)
                          NVIDIA 버닝과 NCCL은 각각 시작 직전 대상 GPU 모두 상한 미만일 때만 실행
  --cpu-temp-limit N      CPU 버닝 중단 온도 1~105°C (기본 105°C)
  --dimm-temp-limit N     DIMM(RAM) 버닝 중단 온도 1~95°C (기본 85°C)
  --burn-seconds N        GPU·CPU·RAM·NVMe 공통 버닝 시간 (기본 3600초)
  --idle-seconds N        버닝 후 유휴 온도 수집 60~600초 (기본 60초, 0은 생략)
  --memory-mib N          RAM 시험 할당량 MiB (기본 auto, 전체 RAM의 80% 목표)
  --burnin FILE           NVIDIA GPU만 맡길 실행 파일 (--no-cpu 지원 필수)
                          full·no-disk의 CPU·RAM 부하는 통합 실행기가 담당
  --nccl FILE             NCCL all_reduce_perf 실행 파일 지정
  --fio FILE              NVMe 부하에 쓸 fio 실행 파일 지정 (기본 PATH의 fio)
  --fio-profile NAME|FILE NVMe 부하 프로필 (full에서 사용): heat(기본) | mixed | light | readonly
                          readonly: 루트 디스크 포함 NVMe 원시 장치를 fio --readonly로 읽기만 함
                          또는 사용자 프로필 파일 경로 (fio-profiles/ 참고)

  단독 burn에도 지정 온도 한계 적용. 초기검수(initial)만 가속기 한계 70°C 고정.
  선택한 NVIDIA GPU 유휴 온도가 한계 미만인지 확인한 뒤 부하를 시작합니다.
  --gpus는 NVIDIA에만 적용. RNGD·Tenstorrent는 감지된 장치 전체를 시험.
  GPU 번호 지정 시 호스트 변경 전에 UUID 조회 필요. full 재개 시 fio 파일 내용도 일치해야 함.
  NCCL은 소프트웨어 검수에서 선택된 NVIDIA GPU가 2개 이상일 때 실행 가능.
  NCCL은 호환 빌드 재사용, 격리 빌드 또는 --nccl FILE 사용. burn 단독은 제외.
  같은 S/N으로 다시 실행해도 raw/에 실행별 결과를 보존합니다.
  종료 코드 3: 수동 재부팅 필요. 2: 인수·준비·시험·발행 오류. ready_for_review는 합격이 아닙니다.

예시 (SN001은 실제 장비 S/N으로 교체)
  sudo ./run-inspection.sh check gpu
  sudo ./run-inspection.sh install common
  sudo ./run-inspection.sh run --sn SN001 --type software --release rma --burning off --no-nccl
  sudo ./run-inspection.sh burn gpu --sn SN001 --burn-seconds 60
  sudo ./run-inspection.sh status --sn SN001 --follow
  sudo ./run-inspection.sh resume
EOF
}
die() { printf '%s\n' "$*" >&2; exit 2; }

case_id= serial= os_context= output="$manycore_result_dir" scratch= result_group=
cuda= burnin= nccl= fio_bin= fio_profile= fio_profile_digest= gadget_dir=
rngd_tool_dir=
setup_workdir="$manycore_build_dir"
burn_seconds=3600 memory_mib=auto
burn_gpus=all burn_gpu_uuids= available_gpu_count=0 selected_gpu_count=0
gpu_temp_limit=85 cpu_temp_limit=105 dimm_temp_limit=85
idle_seconds=60
burn_gpu=0 burn_cpu=0 plan_nvme=0 nvme_burn=0 initial_burn=0
nvme_mounts=()
accelerators=
run_tests=0 skip_install=0 isolate_packages=0 isolate_requested=0 isolated_work=
install_cuda=1 install_nccl=1 nccl_skip_reason= nccl_error=
burning= inspection_type= release_type= case_id_explicit=0 reboot_reasons=
burn_nvidia=0 burn_npus=() accel_skip_notes=

read_serial() {
    local value=
    if [[ -r /sys/class/dmi/id/product_serial ]]; then
        IFS= read -r value < /sys/class/dmi/id/product_serial || :
    elif have dmidecode; then
        value=$(timeout -k 2 10 dmidecode -s system-serial-number 2>/dev/null) || value=
    fi
    # SMBIOS defaults do not identify a physical system.
    value=$(sed -E '/^[[:space:]]*#/d; s/^[[:space:]]+|[[:space:]]+$//g; /^[[:space:]]*$/d' <<< "$value" | sed -n '1p')
    case "${value,,}" in
        ''|none|unknown|'default string'|'system serial number'|'to be filled by o.e.m.'|'not specified'|'not applicable'|0123456789)
            value=unknown ;;
    esac
    printf '%s\n' "$value"
}

apply_start_defaults() {
    local account=${SUDO_USER:-}
    case_id=${case_id:-"$(hostname)-$(date -u +%Y%m%dT%H%M%S%NZ)"}
    serial=${serial:-"$(read_serial)"}
    if is_test_ssd_host "$(hostname)"; then
        os_context=${os_context:-test-ssd}
        if [[ ( $mode == run || $mode == start ) && -z $inspection_type ]]; then
            inspection_type=hardware
            printf '테스트 SSD 호스트 감지 · 하드웨어 검수 시작\n' >&2
        fi
    fi
    os_context=${os_context:-unknown}
    if [[ -n $account && $account != root ]]; then
        result_group=${result_group:-"$(id -gn -- "$account")"}
    fi
}

parse_options() {
    local key field value
    local -A supplied=()
    while (( $# )); do
        key=$1
        case $key in
            -h|--help) usage; exit 0 ;;
            --run-tests) run_tests=1; shift; continue ;;
            --isolate-packages) isolate_requested=1; shift; continue ;;
            --no-cuda) install_cuda=0; install_nccl=0; shift; continue ;;
            --no-nccl) install_nccl=0; shift; continue ;;
            --skip-install)
                [[ $mode == start ]] || die '--skip-install은 start에서만 사용할 수 있습니다.'
                skip_install=1; shift; continue ;;
            --host-setup|--install-docker) die '검수 명령에서는 호스트 일괄 설치를 지원하지 않습니다.' ;;
            --setup|--driver|--cuda|--rngd-tool-dir)
                # Older isolated checkpoints serialized these unused defaults.
                [[ $mode == resume && $# -ge 2 ]] || die "지원하지 않는 검수 옵션: $key"
                [[ $key == --setup || -z $2 ]] || die '지원하지 않는 재개 설정입니다.'
                shift 2; continue ;;
            --release|--release-type) field=release_type ;;
            --type|--inspection-type) field=inspection_type ;;
            --sn|--serial) field=serial ;;
            --fio) field=fio_bin ;;
            --gpus) field=burn_gpus ;;
            --case-id|--os-context|--output|--scratch|--result-group|--fio-profile|--burnin|--nccl|\
            --setup-workdir|--burn-seconds|--memory-mib|--burning|--gpu-temp-limit|--cpu-temp-limit|--dimm-temp-limit|--idle-seconds)
                field=${key#--}; field=${field//-/_} ;;
            *) die "알 수 없는 옵션: $key" ;;
        esac
        [[ $# -ge 2 && $2 != --* && $2 != -h ]] || die "$key 값이 필요합니다."
        value=$2
        if [[ ! $value =~ [^[:space:]] ]]; then
            case "$mode:$field" in
                resume:scratch|resume:result_group|resume:burnin|resume:nccl|resume:fio_bin|resume:fio_profile) ;;
                *) die "$key 값이 필요합니다." ;;
            esac
        fi
        case $field in
            inspection_type|release_type|burning|os_context|burn_gpus) value=${value,,} ;;
        esac
        if [[ ${supplied[$field]+yes} && ${supplied[$field]} != "$value" ]]; then
            die "상충하는 옵션 값: $key"
        fi
        supplied[$field]=$value
        printf -v "$field" '%s' "$value"
        shift 2
    done
    if [[ ${supplied[case_id]+yes} ]]; then case_id_explicit=1; fi
}

require_jq() {
    have jq || die 'jq 실행 파일이 없습니다. install common으로 격리 환경을 준비하세요.'
}

check_root_path() {
    check_result_path "$1" 0
}

check_result_path() {
    local path=$1 owner=${2:-$EUID} permissions
    [[ -e $path && ! -L $path && $(stat -c %u -- "$path") == "$owner" ]] || return 1
    permissions=$(stat -c %a -- "$path")
    (( (8#$permissions & 8#22) == 0 ))
}

load_saved_options() {
    local mode=resume checkpoint=$1 expected
    local -a options
    check_root_path "$checkpoint" || die '관리자가 저장한 검수 설정을 확인하세요.'
    # jq 1.6 treats a NUL search string as empty. Check code points instead.
    expected=$(jq -ser 'select(length==1) | .[0] |
        select(type=="array" and length>0 and all(.[]; type=="string" and (explode | all(.!=0)))) |
        length' "$checkpoint") || die '검수 재개 옵션을 읽을 수 없습니다.'
    mapfile -d '' -t options < <(jq -j '.[] | ., "\u0000"' "$checkpoint")
    (( ${#options[@]} == expected )) || die '검수 재개 옵션을 읽을 수 없습니다.'
    parse_options "${options[@]}"
}

# Decide host authority independently of load defaults. A compatibility start
# may default to a full load, but can never opt into automatic host changes.
allow_host_changes() {
    [[ $mode == run && $inspection_type == software && $release_type == new && $isolate_packages == 1 ]]
}

allow_root_nvme_write() {
    [[ $release_type == new && $plan_nvme == 1 ]]
}

resolve_inspection_plan() {
    if [[ $mode == run && -z $release_type ]]; then die 'run은 --release new|add|rma|other를 명시하세요.'; fi
    release_type=${release_type:-new}
    inspection_type=${inspection_type:-software}
    case $inspection_type in hardware|software) ;; *) die '--inspection-type은 hardware 또는 software입니다.' ;; esac
    case $release_type in new|add|rma|other) ;; *) die '--release-type에 new, add, rma, other 중 하나를 지정하세요.' ;; esac
    if (( skip_install )) || [[ $mode == collect ]]; then
        (( ! isolate_requested )) || die '설치 생략과 격리 설치를 동시에 요청할 수 없습니다.'
        isolate_packages=0
    else
        isolate_packages=1
    fi
    case $mode in
        nccl)
            [[ $inspection_type == software && -z $burning ]] && (( install_nccl )) || die 'nccl은 소프트웨어 전용이며 번인 프로필·NCCL 제외 옵션을 받지 않습니다.'
            burning=off; run_tests=1 ;;
        burn)
            [[ $inspection_type == software && $burning != off ]] || die 'burn은 소프트웨어 부하 전용입니다.'
            run_tests=1
            if [[ ${MANYCORE_INITIAL_BURN:-0} == 1 ]]; then
                initial_burn=1
                if (( gpu_temp_limit > 70 )); then gpu_temp_limit=70; fi
            fi ;;
        run|start|resume)
            if [[ $inspection_type == software ]]; then run_tests=1; fi ;;
        inspect|logs|report) (( ! run_tests )) || die '부하가 필요하면 burn 또는 run 명령을 사용하세요.' ;;
    esac
    if [[ $inspection_type == hardware ]] && (( run_tests )); then die '하드웨어 검수에서는 부하를 실행하지 않습니다.'; fi
    if (( ! run_tests )); then
        [[ -z $burning || $burning == off ]] || die '이 명령에서는 부하를 실행하지 않습니다. collect에는 --run-tests가 필요합니다.'
        burning=off
    elif [[ -z $burning ]]; then
        if [[ $release_type == new ]]; then burning=full; else burning=no-disk; fi
    fi
    burn_cpu=0 burn_gpu=0 plan_nvme=0
    case $burning in
        full) burn_cpu=1; burn_gpu=1; plan_nvme=1 ;;
        no-disk) burn_cpu=1; burn_gpu=1 ;;
        gpu-only) burn_gpu=1 ;;
        cpu-only) burn_cpu=1 ;;
        off) ;;
        *) die '--burning은 full, no-disk, gpu-only, cpu-only, off 중 하나로 지정하세요.' ;;
    esac
    nccl_skip_reason=
    if (( ! run_tests )); then nccl_skip_reason='시험 미요청'
    elif [[ $mode == burn ]]; then nccl_skip_reason='단독 번인 및 초기검수에서는 NCCL 시험 생략'
    elif [[ $burning == cpu-only ]]; then nccl_skip_reason='CPU 단독 번인에서 NCCL 생략'
    elif (( ! install_nccl )) && [[ -z $nccl ]]; then nccl_skip_reason='--no-cuda/--no-nccl에 따라 NCCL 시험 생략'
    fi
    [[ -z $nccl || -z $nccl_skip_reason ]] || die '이 검사 범위에서는 --nccl 실행 파일을 사용할 수 없습니다.'
    [[ -z $burnin ]] || (( burn_gpu )) || die '가속기 번인이 없는 검사에서는 --burnin을 사용할 수 없습니다.'
    if [[ $burn_gpus != all && -n $nccl_skip_reason ]] && (( ! burn_gpu )); then
        die 'NVIDIA 부하가 없는 검수에서 GPU 번호를 지정할 수 없습니다.'
    fi
}

validate_inspection_options() {
    local gpu
    local -A seen=()
    [[ -n $case_id && -n $serial && -n $output ]] || die '--case-id, --sn, --output이 필요합니다.'
    [[ $serial != *$'\n'* && $serial != *$'\r'* ]] || die '--sn은 한 줄로 지정하세요.'
    case "$os_context" in
        shipping|test-ssd|test|unknown) ;;
        *) die '--os-context에 shipping, test-ssd, test 중 하나를 지정하세요.' ;;
    esac
    [[ $burn_seconds =~ ^[1-9][0-9]{0,7}$ ]] || die '--burn-seconds에는 양수를 지정하세요.'
    [[ $memory_mib == auto || $memory_mib =~ ^[1-9][0-9]{0,7}$ ]] ||
        die '--memory-mib에는 양수를 지정하세요.'
    [[ $burn_gpus == all || $burn_gpus =~ ^(0|[1-9][0-9]*)(,(0|[1-9][0-9]*))*$ ]] ||
        die '--gpus에는 all 또는 쉼표로 구분한 GPU 번호를 지정하세요. 예: --gpus 0,2'
    for gpu in ${burn_gpus//,/ }; do
        [[ ! ${seen[$gpu]+yes} ]] || die "중복된 GPU 번호: $gpu"
        seen[$gpu]=1
    done
    [[ $gpu_temp_limit =~ ^[1-9][0-9]?$ ]] && (( gpu_temp_limit <= 95 )) ||
        die '--gpu-temp-limit은 1~95 사이의 정수로 지정하세요.'
    [[ $cpu_temp_limit =~ ^[1-9][0-9]{0,2}$ ]] && (( cpu_temp_limit <= 105 )) ||
        die '--cpu-temp-limit은 1~105 사이의 정수로 지정하세요.'
    [[ $dimm_temp_limit =~ ^[1-9][0-9]?$ ]] && (( dimm_temp_limit <= 95 )) ||
        die '--dimm-temp-limit은 1~95 사이의 정수로 지정하세요.'
    if [[ $idle_seconds != 0 ]]; then
        [[ $idle_seconds =~ ^[1-9][0-9]{1,2}$ ]] && (( idle_seconds >= 60 && idle_seconds <= 600 )) ||
            die '--idle-seconds는 60~600 사이의 정수로 지정하세요.'
    fi
    resolve_inspection_plan
}

normalize_inspection_paths() {
    output=$(realpath -m -- "$output")
    setup_workdir=$(realpath -m -- "$setup_workdir")
    [[ -z $scratch ]] || scratch=$(realpath -m -- "$scratch")
    [[ -z $burnin ]] || burnin=$(realpath -m -- "$burnin")
    [[ -z $nccl ]] || nccl=$(realpath -m -- "$nccl")
    [[ -z $fio_bin ]] || fio_bin=$(realpath -m -- "$fio_bin")
    if [[ $fio_profile == */* || $fio_profile == *.fio ]]; then
        fio_profile=$(realpath -m -- "$fio_profile")
    elif [[ -n $fio_profile && ! $fio_profile =~ ^[A-Za-z0-9_-]+$ ]]; then
        die '--fio-profile에는 heat, mixed, light 같은 이름이나 .fio 파일 경로를 지정하세요.'
    fi
    local executable
    for executable in "$burnin" "$nccl" "$fio_bin"; do
        [[ -z $executable || ( -f $executable && -x $executable ) ]] || die "시험 실행 파일을 찾지 못했습니다: $executable"
    done
    if [[ -n $burnin ]] && ! grep -Fq -- '--no-cpu' "$burnin"; then
        die '--burnin에는 --no-cpu를 지원하는 버닝 스크립트가 필요합니다.'
    fi
    if (( plan_nvme )); then validate_fio_profile || die 'NVMe 부하 프로필을 확인하세요.'; fi
}

original_argv=("$@")
mode=${1-start}
case "$mode" in
    run) shift ;;
    burn)
        shift
        if (( $# )) && [[ $1 != -* ]]; then
            profile=${1,,}; shift
            case $profile in cpu|gpu) profile+=-only ;; esac
            set -- --burning "$profile" "$@"
        fi ;;
    inspect|logs|report|nccl) shift ;;
    install) shift; install_cli "$@"; exit ;;
    config) shift; config_cli "$@"; exit ;;
    check) shift; inspection_check "$@"; exit ;;
    clean)
        shift
        if [[ ${1:-} == --help || ${1:-} == -h ]]; then printf '%s\n' 'sudo ./run-inspection.sh clean: 현재 OS의 격리 환경 삭제. 사용 중에는 거부하며 캐시와 검수 결과는 유지합니다.'; exit 0; fi
        platform_cli clean "$@"; exit ;;
    --help|-h) usage; exit 0 ;;
    initial)
        shift
        run_initial_inspection "$@"
        exit ;;
    resume)
        shift
        if [[ ${1:-} == --help || ${1:-} == -h ]]; then
            printf '%s\n' '사용 형식: sudo bash run-inspection.sh resume [/경로/manifest.json]' '여러 건이면 경로를 지정하세요. 자동 재부팅은 하지 않습니다.'
            exit 0
        fi
        (( $# <= 1 && EUID == 0 )) || die 'sudo bash run-inspection.sh resume [manifest.json]'
        platform_use_existing || die '재개할 격리 환경을 확인하세요.'
        resume "$@"; exit ;;
    status)
        shift
        if [[ ${1:-} == --help || ${1:-} == -h ]]; then
            printf '%s\n' '사용 형식: bash run-inspection.sh status [--sn SN] [--inspection-type TYPE] [--output DIR] [--follow]'
            exit 0
        fi
        have jq || platform_use_existing || die '기존 검수 환경의 jq를 확인하세요.'
        inspection_status "$@"; exit ;;
    monitor) shift; hw_monitor "$@"; exit ;;
    raid) shift; raid_cli "$@"; exit ;;
    platform) shift; platform_cli "$@"; exit ;;
    start|collect) if (( $# )); then shift; fi ;;
    --*) mode=start ;;
    *) usage >&2; exit 2 ;;
esac
parse_options "$@"
if [[ $mode != collect ]]; then
    if (( EUID != 0 )); then
        have sudo || die '검수에는 sudo 또는 관리자 계정이 필요합니다.'
        exec sudo -- bash "$script_dir/run-inspection.sh" "${original_argv[@]}"
    fi
    apply_start_defaults
fi
validate_inspection_options
normalize_inspection_paths
if [[ $mode != collect && $mode != report && -d $(result_directory)/raw ]]; then
    if saved_manifest=$(resolve_resume_manifest); then
        if ! allow_host_changes; then
            die "이 장비에 재부팅 대기 검수가 있습니다. 명시적으로 resume을 사용하세요: $saved_manifest"
        fi
        platform_use_existing || die '기존 격리 환경이 없어 자동 재개할 수 없습니다.'
        resume "$saved_manifest"
        exit
    else
        rc=$?
        (( rc == 1 )) || exit 2
    fi
fi
if [[ $mode == report ]]; then
    have jq || platform_use_existing || die '보고서 생성에는 기존 jq가 필요합니다.'
    regenerate_report
    exit
fi
if (( isolate_packages )); then
    platform_install_tools "$burning" || die '격리 검수 도구 준비 실패 · 호스트 설치로 전환하지 않습니다.'
elif (( run_tests && EUID == 0 )); then
    platform_use_existing || :
fi
require_jq
init_results
trap finish_inspection EXIT
trap stop_run INT TERM
announce
case $mode in
    inspect) inspect_only; exit ;;
    logs) logs_only; exit ;;
    burn|nccl) workload_only; exit ;;
esac
if allow_host_changes; then
    printf 'NEW · 누락 드라이버 확인 및 승인된 설정 적용 · 자동 재부팅 없음\n' >&2
elif (( isolate_packages )); then
    printf '호스트 설치 생략 · 격리 검수 도구 사용\n' >&2
fi
run_workflow
