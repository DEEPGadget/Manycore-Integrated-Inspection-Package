#!/usr/bin/env bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/inspection-lib/execution-log.sh"
# monitor는 화면 전용이라 실행 로그를 남기지 않는다
if [[ ${1:-} != monitor ]]; then run_with_execution_log "${BASH_SOURCE[0]}" "$@"; else manycore_storage_paths; fi
umask 027
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
for lib in results accelerators nccl platform isolated-tools isolated-nvidia isolated-npu drivers config install check rngd-burn tt-burnin setup raid collect initial-inspection package-origins log-bundle dimm-temperatures thermal-guard idle-temperatures nvme-burn hw-panel burn-dashboard stress-tests inspection-data progress steps workflow; do
    source "$script_dir/inspection-lib/$lib.sh"
done
source "$script_dir/setup/build-rngd-burn.sh"

usage() {
    cat <<'EOF'
사용 형식
  sudo bash run-inspection.sh run --release new|add|rma|other [옵션]
  sudo bash run-inspection.sh install [all|common|driver [벤더]|cuda|nccl|gadget-burn|nccl-tests|burnin]
  sudo bash run-inspection.sh config [show|diff|apply|restore] [대상]
  sudo bash run-inspection.sh check [all|burn|gpu|cpu|nvme]
  sudo bash run-inspection.sh burn [gpu|cpu|full|no-disk] [옵션]
  sudo bash run-inspection.sh inspect|logs|report [옵션]
  bash run-inspection.sh [start] [옵션]
  bash run-inspection.sh initial [옵션]
  bash run-inspection.sh platform {info|status|init|install|clean|reset}
  bash run-inspection.sh prepare-tools [--burning PROFILE]
  bash run-inspection.sh collect --case-id ID --sn SN --os-context MODE [옵션]
  bash run-inspection.sh step {prepare|baseline|tests|logs} [옵션]
  bash run-inspection.sh status [--sn SN] [--inspection-type TYPE] [--output DIR] [--follow]
  sudo bash run-inspection.sh monitor [-n 초] [--once]
  sudo bash run-inspection.sh raid [status|controllers|disks|events]
  sudo bash run-inspection.sh resume [/경로/manifest.json]

모드
  run          전경 자동 검수. 명시한 NEW 소프트웨어만 누락 드라이버 및 시스템 설정 적용
  start        호환 진입점. 호스트 변경 없이 검수 도구 격리 준비
  install      기본 all: 모든 감지 벤더의 누락 드라이버와 검수 도구 준비. 시스템 설정과 분리
  config       시스템 설정 조회/적용/복원. 패키지 설치 없음
  burn         사전 prepare 없이 격리 환경 준비 후 번인. 호스트 드라이버는 변경하지 않음
  inspect / logs / report    장비 수집 / 진단 로그 / 기존 검수 결과 JSON 재생성
  initial      NVIDIA, Furiosa RNGD, Tenstorrent 초기검수. 옵션은 initial --help 참조
  prepare-tools  실제 부하 없이 격리 검수 도구만 설치. 독립 실행: bash inspection-lib/isolated-tools.sh
  collect      설치 없이 수집. --run-tests를 지정하면 부하 시험도 실행
  step         지정 단계만 실행 (설치 / 장비 수집 / 부하 시험 / 최종 로그)
  status       결과 상태 조회. --follow로 상태 변경을 계속 표시
  monitor      실시간 HW 화면 (가속기·PCIe·CPU·RAM·DIMM·디스크·BMC). CPU 클럭·쓰로틀링 표시, -n 갱신 간격
  raid         MegaRAID 컨트롤러·논리 드라이브·물리 디스크·이벤트 조회 (설정 변경 없음)
  resume       재부팅 대기 중인 검수를 manifest.json으로 재개

장비·경로 [start / collect / step]
  --sn SN, --serial SN   장비 시리얼 (start / step 기본값은 SMBIOS 값)
  --case-id ID           검수 ID (start / step 기본값은 호스트명과 실행 시각)
  --os-context MODE      shipping | test-ssd | test | unknown
  --output DIR           결과 폴더 (기본 체크아웃의 result/)
  --result-group GROUP   결과에 접근할 그룹 (sudo 실행 계정의 기본 그룹)
  --inspection-type TYPE  hardware | software (기본 software, test-ssd 자동 hardware)
  --release-type TYPE     new | add | rma | other (기본 new)
  --scratch DIR          NVMe 시험 대상으로 검색할 마운트 경로 범위 (선택)

환경 [run / start / burn / step]
  --isolate-packages     사용자 공간 도구는 기본 격리. 호스트 설치로 대체하지 않음
  --skip-install         start 전용: 기존 도구만 사용
  --no-cuda              CUDA·NCCL 자동 준비 생략. 기존 번인 실행기가 필요함
  --no-nccl              NCCL 자동 준비 및 시험 생략 (--nccl FILE 지정 시 예외)
  --setup-workdir DIR    빌드·도구 경로 (기본 체크아웃의 build/)

시험 [start / collect --run-tests / step tests]
  하드웨어 검수는 장비 수집만 실행. 버닝과 NCCL은 항상 꺼짐.
  --burning PROFILE       full | no-disk | gpu-only | cpu-only | off
                          full: CPU·GPU·RAM·NVMe (new 기본)
                          no-disk: CPU·GPU·RAM (add/rma/other 기본)
                          gpu-only: 감지된 가속기(NVIDIA·RNGD·Tenstorrent)만 부하
                          cpu-only: CPU·RAM 부하, NCCL 생략
                          off: 버닝만 생략 (조건을 충족하면 NCCL은 별도로 실행)
  --gpus all|0,2          NVIDIA 버닝·NCCL 대상 GPU 번호 (기본 all)
  --gpu-temp-limit N      가속기(NVIDIA·RNGD·TT) 버닝 중단 온도 1~95°C (기본 85°C)
  --cpu-temp-limit N      CPU 버닝 중단 온도 1~105°C (기본 105°C)
  --dimm-temp-limit N     DIMM(RAM) 버닝 중단 온도 1~95°C (기본 85°C)
  --burn-seconds N        GPU·CPU·RAM·NVMe 공통 버닝 시간 (기본 3600초)
  --idle-seconds N        버닝 후 유휴 온도 수집 60~600초 (기본 60초, 0은 생략)
  --memory-mib N          RAM 시험 할당량 MiB (기본 auto, 전체 RAM의 80% 목표)
  --burnin FILE           NVIDIA 버닝 실행 파일 지정
  --nccl FILE             NCCL all_reduce_perf 실행 파일 지정
  --fio FILE              NVMe 부하에 쓸 fio 실행 파일 지정 (기본 PATH의 fio)
  --fio-profile NAME|FILE NVMe 부하 프로필 (full에서 사용): heat(기본) | mixed | light | readonly
                          readonly: 루트 디스크 포함 NVMe 원시 장치를 fio --readonly로 읽기만 함
                          또는 사용자 프로필 파일 경로 (fio-profiles/ 참고)

  가속기·CPU·DIMM 온도 한계는 각각 적용. 초기검수는 별도 기본값 사용 (initial --help).
  --gpus는 NVIDIA에만 적용. RNGD·Tenstorrent는 감지된 장치 전체를 시험.
  NCCL은 소프트웨어 검수에서 선택된 NVIDIA GPU가 2개 이상일 때 실행 가능.
  소프트웨어 검수의 NCCL은 현재 CUDA용 공용 빌드 또는 --nccl FILE 사용.
  같은 S/N으로 다시 실행해도 raw/에 실행별 결과를 보존합니다.
  종료 코드 3은 재부팅 대기, 2는 준비 실패 또는 잘못된 인수입니다.
EOF
}
die() { printf '%s\n' "$*" >&2; exit 2; }

case_id= serial= os_context= output="$manycore_result_dir" scratch= result_group=
driver= cuda= burnin= nccl= fio_bin= fio_profile= gadget_dir=
rngd_tool_dir=
setup_script="$script_dir/setup/setup-inspection.sh"
setup_workdir="$manycore_build_dir"
burn_seconds=3600 memory_mib=auto
burn_gpus=all burn_gpu_uuids= available_gpu_count=0 selected_gpu_count=0
gpu_temp_limit=85 cpu_temp_limit=105 dimm_temp_limit=85
idle_seconds=60
burn_gpu=0 burn_cpu=0 nvme_burn=0 burn_phase_only=0
if [[ ${MANYCORE_INITIAL_BURN:-0} == 1 ]]; then burn_phase_only=1; fi
nvme_mounts=()
accelerators=
run_tests=0 installed=0 skip_install=0 install_docker=0 setup_needs_reboot=1
isolate_packages=0 isolate_requested=0 host_setup=0 custom_setup=0 isolated_work=
install_cuda=1 install_nccl=1 gpu_burn_skip_reason=
burning= inspection_type=software inspection_type_explicit=0 release_type=new
step_name= factory_run=0 release_provided=0 dependency_failed=0 reboot_reasons=
declare -A unavailable_vendors=()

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
    os_context=${os_context:-unknown}
    if [[ $mode == start ]] && (( ! inspection_type_explicit )) && is_test_ssd_host "$(hostname)"; then
        inspection_type=hardware
        printf '테스트 SSD 호스트 감지 · 하드웨어 검수 시작\n' >&2
    fi
    if [[ -n $account && $account != root ]]; then
        result_group=${result_group:-"$(id -gn -- "$account")"}
    fi
}

parse_options() {
    local legacy_nvme= release_explicit=0 burning_explicit=0
    while (( $# )); do
        local key=$1 field
        case "$key" in
            -h|--help) usage; exit 0 ;;
            --no-reboot) shift; continue ;;
            --run-tests) run_tests=1; shift; continue ;;
            --isolate-packages) isolate_requested=1; shift; continue ;;
            --host-setup) host_setup=1; shift; continue ;;
            --install-docker)
                [[ $mode == start || $mode == resume || ( $mode == step && $step_name == prepare ) ]] ||
                    die '--install-docker는 start 또는 step prepare에서 사용할 수 있습니다.'
                install_docker=1; shift; continue ;;
            --no-cuda) install_cuda=0; install_nccl=0; shift; continue ;;
            --no-nccl) install_nccl=0; shift; continue ;;
            --skip-install)
                [[ $mode == start ]] || die '--skip-install은 본 검수(start)에서 사용할 수 있습니다.'
                skip_install=1; shift; continue ;;
            --nvme-burn|--no-nvme-burn)
                [[ $mode == resume ]] || die "제거된 옵션입니다. --burning으로 부하를 지정하세요. $key"
                legacy_nvme=$key; shift; continue ;;
            --nccl-gpus|--test-seconds)
                [[ $mode == resume ]] || die "제거된 옵션입니다. GPU는 --gpus, 시간은 --burn-seconds로 지정하세요. $key"
                (( $# >= 2 )) || die "$key 값이 필요합니다."
                shift 2; continue ;;
            --installed)
                [[ $mode == resume ]] || die "알 수 없는 옵션: $key"
                installed=1; shift; continue ;;
            --setup) if [[ $mode != resume ]]; then custom_setup=1; fi; field=setup_script ;;
            --rngd-tool-dir)
                [[ $mode == resume ]] || die "알 수 없는 옵션: $key"
                field=rngd_tool_dir ;;
            --release) key=--release-type; field=release_type ;;
            --type) field=inspection_type ;;
            --sn) field=serial ;;
            --fio) field=fio_bin ;;
            --fio-profile) field=fio_profile ;;
            --gpus) field=burn_gpus ;;
            --case-id|--serial|--os-context|--output|--scratch|--result-group|--driver|--cuda|\
            --burnin|--nccl|--setup-workdir|--burn-seconds|--memory-mib|--burning|--inspection-type|--release-type|--gpu-temp-limit|--cpu-temp-limit|--dimm-temp-limit|--idle-seconds)
                field=${key#--}; field=${field//-/_} ;;
            *) die "알 수 없는 옵션: $key" ;;
        esac
        (( $# >= 2 )) || die "$key 값이 필요합니다."
        if [[ $mode == resume && $field == inspection_type ]]; then
            case "$2" in new|add|rma|other) field=release_type ;; esac
        fi
        if [[ $field == inspection_type ]]; then inspection_type_explicit=1; fi
        if [[ $key == --release-type ]]; then release_explicit=1; release_provided=1; fi
        if [[ $key == --burning && -z $2 ]]; then die '빈 번인 프로필은 사용할 수 없습니다.'; fi
        if [[ $key == --burning ]]; then burning_explicit=1; fi
        printf -v "$field" '%s' "$2"
        shift 2
    done
    if (( release_explicit && ! burning_explicit )) && [[ ${release_type,,} == add || ${release_type,,} == rma ]]; then
        burning=
    fi
    if [[ $mode == resume && $burning == on ]]; then
        case "$legacy_nvme" in --no-nvme-burn) burning=no-disk ;; *) burning= ;; esac
    fi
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
    local mode=resume checkpoint=$1
    local -a options
    check_root_path "$checkpoint" || die '관리자가 저장한 검수 설정을 확인하세요.'
    mapfile -d '' -t options < <(jq -j '.[] | ., "\u0000"' "$checkpoint")
    (( "${#options[@]}" )) || die '검수 재개 옵션을 읽을 수 없습니다.'
    parse_options "${options[@]}"
    # Old checkpoints stored a generated default as though it were an override.
    if [[ $burnin == "$setup_workdir/projects/prodtech_inspection/run-burnin.sh" ]]; then burnin=; fi
}

pending_setup_matches_request() {
    local checkpoint="${1%/*}/.resume.json" option requested saved
    shift
    check_root_path "$checkpoint" || return 1
    while (( $# )); do
        option=$1
        case "$option" in
            --driver|--cuda|--setup|--setup-workdir)
                requested=$2
                if [[ $option == --setup || $option == --setup-workdir ]]; then
                    requested=$(realpath -m -- "$requested") || return
                fi
                saved=$(jq -er --arg option "$option" '
                    index($option) as $i | if $i==null then "" else .[$i+1] end
                ' "$checkpoint") || return
                if [[ $option == --driver && $requested == latest && -z $saved ]]; then saved=latest; fi
                [[ $requested == "$saved" ]] || return 1
                ;;
            --install-docker|--no-cuda|--no-nccl)
                jq -e --arg option "$option" 'index($option) != null' "$checkpoint" >/dev/null || return 1
                shift; continue ;;
            --skip-install|--run-tests|--no-reboot|--host-setup|--isolate-packages) shift; continue ;;
        esac
        shift 2
    done
}

apply_resume_test_options() {
    local requested_release= explicit_burning=0
    local -a overrides=()
    while (( $# )); do
        case "$1" in
            --burning) explicit_burning=1; overrides+=("$1" "$2") ;;
            --release-type) requested_release=${2,,}; overrides+=("$1" "$2") ;;
            --gpus|--burn-seconds|--idle-seconds|--memory-mib|--gpu-temp-limit|--cpu-temp-limit|--dimm-temp-limit|--nccl|--burnin|--scratch|--fio|--fio-profile)
                overrides+=("$1" "$2") ;;
            --no-cuda|--no-nccl) overrides+=("$1"); shift; continue ;;
            --install-docker|--skip-install|--run-tests|--no-reboot|--host-setup|--isolate-packages) shift; continue ;;
        esac
        shift 2
    done
    if (( ! explicit_burning )) && [[ -n $requested_release && $requested_release != "$release_type" ]]; then burning=; fi
    if (( ${#overrides[@]} )); then parse_options "${overrides[@]}"; fi
}

resolve_burn_profile() {
    if [[ -z $burning ]]; then
        case "$inspection_type:$release_type" in
            hardware:*) burning=off ;;
            software:new) burning=full ;;
            *) burning=no-disk ;;
        esac
    fi
    burn_gpu=0 burn_cpu=0
    case "$burning" in
        full|no-disk) burn_gpu=1; burn_cpu=1 ;;
        gpu-only) burn_gpu=1 ;;
        cpu-only) burn_cpu=1 ;;
        off) ;;
        *) die '--burning은 full, no-disk, gpu-only, cpu-only, off 중 하나로 지정하세요.' ;;
    esac
}

validate_inspection_options() {
    local number
    burning=${burning,,}
    inspection_type=${inspection_type,,}
    release_type=${release_type,,}
    case "$inspection_type" in hardware|software) ;; *) die '--inspection-type은 hardware 또는 software입니다. 출고 구분은 --release-type을 사용하세요.' ;; esac
    case "$release_type" in new|add|rma|other) ;; *) die '--release-type에 new, add, rma, other 중 하나를 지정하세요.' ;; esac
    case $burning in ''|full|no-disk|cpu-only|gpu-only|off) ;; *) die '지원하지 않는 번인 프로필입니다.' ;; esac
    if [[ $mode != resume ]] && (( host_setup || custom_setup || install_docker )) ; then
        die '호스트 일괄 설치는 사용할 수 없습니다. install 또는 config 명령을 사용하세요.'
    fi
    if [[ $mode != resume && ( -n $driver || -n $cuda ) ]]; then die '버전은 install TARGET --version 으로 지정하세요.'; fi
    if (( isolate_requested && ! isolate_packages )) && { (( skip_install )) || [[ $mode == collect ]]; }; then
        die '설치 생략과 격리 설치를 동시에 요청할 수 없습니다.'
    fi
    if (( factory_run && ! release_provided )); then die 'run은 --release new|add|rma|other를 명시하세요.'; fi
    if (( factory_run && skip_install )); then die 'run은 --skip-install을 지원하지 않습니다. start를 사용하세요.'; fi
    if [[ $mode == prepare-tools && $inspection_type != software ]]; then die 'prepare-tools는 소프트웨어 도구 전용입니다.'; fi
    if [[ $inspection_type == hardware ]]; then
        if [[ $mode == burn || ( -n $burning && $burning != off ) ]]; then die '하드웨어 검수에서는 부하를 실행하지 않습니다.'; fi
        burning=off; run_tests=0
    fi
    if [[ $mode == burn && $burning == off ]]; then die 'burn에서는 off를 지정할 수 없습니다.'; fi
    if [[ $mode == start || $mode == step || $mode == prepare-tools || $mode == burn ]]; then
        if (( ! skip_install )); then isolate_packages=1; fi
        skip_install=1
    fi
    resolve_burn_profile
    [[ -n $case_id && -n $serial && -n $output ]] || die '--case-id, --sn, --output이 필요합니다.'
    [[ $serial != *$'\n'* && $serial != *$'\r'* ]] || die '--sn은 한 줄로 지정하세요.'
    case "$os_context" in
        shipping|test-ssd|test|unknown) ;;
        *) die '--os-context에 shipping, test-ssd, test 중 하나를 지정하세요.' ;;
    esac
    for number in "$burn_seconds"; do
        [[ $number =~ ^[1-9][0-9]{0,7}$ ]] || die '시간과 GPU 수는 양수로 지정하세요.'
    done
    [[ $memory_mib == auto || $memory_mib =~ ^[1-9][0-9]{0,7}$ ]] ||
        die '--memory-mib에는 양수를 지정하세요.'
    [[ $burn_gpus == all || $burn_gpus =~ ^(0|[1-9][0-9]*)(,(0|[1-9][0-9]*))*$ ]] ||
        die '--gpus에는 all 또는 쉼표로 구분한 GPU 번호를 지정하세요. 예: --gpus 0,2'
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
    [[ -z $cuda || $cuda =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] ||
        die '--cuda는 MAJOR.MINOR[.PATCH] 형식으로 지정하세요.'
}

normalize_inspection_paths() {
    output=$(realpath -m -- "$output")
    setup_workdir=$(realpath -m -- "$setup_workdir")
    setup_script=$(realpath -m -- "$setup_script")
    [[ -z $scratch ]] || scratch=$(realpath -m -- "$scratch")
    [[ -z $burnin ]] || burnin=$(realpath -m -- "$burnin")
    [[ -z $nccl ]] || nccl=$(realpath -m -- "$nccl")
    [[ -z $fio_bin ]] || fio_bin=$(realpath -m -- "$fio_bin")
    if [[ $fio_profile == */* || $fio_profile == *.fio ]]; then
        fio_profile=$(realpath -m -- "$fio_profile")
    elif [[ -n $fio_profile && ! $fio_profile =~ ^[A-Za-z0-9_-]+$ ]]; then
        die '--fio-profile에는 heat, mixed, light 같은 이름이나 .fio 파일 경로를 지정하세요.'
    fi
}

original_argv=("$@")
mode=${1:-start}
case "$mode" in
    run) factory_run=1; mode=start; shift ;;
    burn)
        shift
        burn_phase_only=1
        case ${1:-} in
            cpu|gpu) burning="$1-only"; shift ;;
            full|no-disk|gpu-only|cpu-only) burning=$1; shift ;;
        esac ;;
    inspect|logs|report)
        step_name=$mode; [[ $step_name != inspect ]] || step_name=baseline
        mode=step; shift ;;
    install) shift; install_cli "$@"; exit ;;
    config) shift; config_cli "$@"; exit ;;
    check) shift; inspection_check "$@"; exit ;;
    clean) shift; platform_cli clean "$@"; exit ;;
    --help|-h) usage; exit 0 ;;
    initial)
        shift
        run_initial_inspection "$@"
        exit ;;
    resume)
        shift
        if [[ ${1:-} == --help || ${1:-} == -h ]]; then
            printf '%s\n' '사용 형식: sudo bash run-inspection.sh resume /경로/manifest.json'
            exit 0
        fi
        (( $# <= 1 && EUID == 0 )) || die 'sudo bash run-inspection.sh resume [manifest.json]'
        platform_use_existing || have jq || die '기존 검수 환경의 jq를 확인하세요.'
        saved_manifest=$(resolve_resume_manifest "$@") || exit 2
        resume "$saved_manifest"; exit ;;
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
    step)
        step_name=${2:-}
        case "$step_name" in prepare|baseline|tests|logs) ;; *) die '단계를 지정하세요. prepare, baseline, tests, logs';; esac
        shift 2 ;;
    start|collect|prepare-tools) if (( $# )); then shift; fi ;;
    --*) mode=start ;;
    *) usage >&2; exit 2 ;;
esac
parse_options "$@"
if [[ $mode == start || $mode == step || $mode == prepare-tools || $mode == burn ]]; then
    if (( EUID != 0 )); then
        have sudo || die '검수에는 sudo 또는 관리자 계정이 필요합니다.'
        exec sudo -- bash "$script_dir/run-inspection.sh" "${original_argv[@]}"
    fi
    apply_start_defaults
fi
validate_inspection_options
if [[ $mode == start ]]; then
    if [[ $inspection_type == software || $burning != off ]]; then run_tests=1; fi
fi
normalize_inspection_paths
if [[ $mode == start && $release_type == new && $inspection_type == software && -d $(result_directory)/raw ]]; then
    if ! have jq; then platform_use_existing || die '이전 실행 조회에 필요한 격리 환경이나 jq를 확인하세요.'; fi
    if saved_manifest=$(resolve_resume_manifest); then
        platform_use_existing || die '기존 격리 환경이 없어 자동 재개할 수 없습니다.'
        pending_setup_matches_request "$saved_manifest" "$@" || die '저장된 설정과 다릅니다. resume으로 재개하세요.'
        resume "$saved_manifest" "$@"
        exit
    else
        rc=$?
        (( rc == 1 )) || exit 2
    fi
fi
if (( isolate_packages )); then
    tool_profile=$burning
    if [[ $mode == step && $step_name != tests && $step_name != prepare ]]; then tool_profile=off; fi
    platform_install_tools "$tool_profile" || die '격리 검수 도구 준비 실패 · 호스트 설치로 전환하지 않습니다.'
    if [[ $mode == prepare-tools ]]; then
        printf '격리 검수 도구 준비 완료 · %s\n' "$isolated_work/bin"
        exit 0
    fi
fi
require_jq
if [[ $mode == burn ]]; then
    run_independent_step tests "$@"
    exit
fi
if [[ $mode == step ]]; then
    run_independent_step "$step_name" "$@"
    exit
fi
init_results
trap 'finish_package_tracking || :; publish_manycore_result || :' EXIT
trap stop_run INT TERM
announce
if (( factory_run )) && [[ $release_type == new && $inspection_type == software ]]; then
    printf 'NEW · 누락 드라이버 확인 및 승인된 설정 적용 · 자동 재부팅 없음\n' >&2
elif (( isolate_packages )); then
    printf '호스트 설치 생략 · 격리 검수 도구 사용\n' >&2
fi
run_workflow
