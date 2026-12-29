initial_nvidia_serials() {
    local selection=$1 serial_output index gpu_serial
    local -a indices=() ordered=()
    local -A serial_by_index=() seen_index=() seen_serial=()
    if ! serial_output=$(timeout -k 2 15 nvidia-smi --query-gpu=index,serial --format=csv,noheader,nounits); then
        printf 'NVIDIA GPU 시리얼을 조회할 수 없습니다.\n' >&2
        return 2
    fi
    while IFS=, read -r index gpu_serial; do
        index=${index//[[:space:]]/}
        [[ $index =~ ^(0|[1-9][0-9]*)$ ]] || continue
        serial_by_index[$index]=${gpu_serial//[[:space:]]/}
    done <<< "$serial_output"
    if (( ! ${#serial_by_index[@]} )); then
        printf '검수할 NVIDIA GPU가 없습니다.\n' >&2
        return 2
    fi
    if [[ $selection == all ]]; then
        indices=("${!serial_by_index[@]}")
    else
        IFS=, read -ra indices <<< "$selection"
    fi
    mapfile -t ordered < <(printf '%s\n' "${indices[@]}" | LC_ALL=C sort -n)
    for index in "${ordered[@]}"; do
        gpu_serial=${serial_by_index[$index]:-}
        if [[ ${seen_index[$index]:-} ]]; then
            printf 'GPU %s번이 중복 지정되었습니다.\n' "$index" >&2
            return 2
        fi
        if [[ ! $gpu_serial =~ ^[A-Za-z0-9_-]+$ || ${seen_serial[$gpu_serial]:-} ]]; then
            printf 'GPU %s번의 고유 시리얼을 확인할 수 없습니다.\n' "$index" >&2
            return 2
        fi
        seen_index[$index]=1
        seen_serial[$gpu_serial]=1
    done
    for index in "${ordered[@]}"; do
        printf '%s\t%s\n' "$index" "${serial_by_index[$index]}"
    done
}

resolve_initial_result_dir() {
    local timestamp date_dir
    ensure_manycore_output_dir "$manycore_result_dir" || return
    ensure_manycore_output_dir "$manycore_result_dir/initial" || return
    timestamp=$(date '+%F %H%M%S_%N') || return
    date_dir="$manycore_result_dir/initial/${timestamp%% *}"
    ensure_manycore_output_dir "$date_dir" || return
    initial_result_key=${timestamp#* }
    initial_result_dir="$date_dir/$initial_result_key"
    as_manycore_operator mkdir -- "$initial_result_dir"
}

record_initial_serials() {
    local nvidia_serials=$1 vendor serials rows=$1 rc=0
    local header=$'GPU_INDEX\tSERIAL'
    if accel_present | grep -qvx nvidia; then
        header=$'VENDOR\tDEVICE\tSERIAL'
        rows=
        if [[ -n $nvidia_serials ]]; then rows=$(sed 's/^/nvidia\t/' <<< "$nvidia_serials"); fi
        for vendor in $(accel_present); do
            if [[ $vendor == nvidia ]]; then continue; fi
            if serials=$(accel_call "$vendor" inventory "$initial_result_dir"); then
                rows+="${rows:+$'\n'}$serials"
            else
                rc=2
            fi
        done
    fi
    {
        printf '%s\n' "$header"
        if [[ -n $rows ]]; then printf '%s\n' "$rows"; fi
    } | as_manycore_operator tee -- "$initial_result_dir/serial.txt" >/dev/null || return
    return "$rc"
}

# collect_inspection_diagnostics <결과 폴더> "<가속기 벤더 id>" [dmesg 포함 0/1]
# 가속기별 진단(NVIDIA 버그 리포트 등)은 어댑터의 diagnostics(선택 함수)가 만든다.
# 만든 파일 이름은 <결과 폴더>/.diagnostic-files에 한 줄씩 남긴다.
collect_inspection_diagnostics() (
    local destination=$1 vendors=$2 include_dmesg=${3:-1} status=0 vendor fn file label
    stage=$(mktemp -d -- "$destination/.diagnostics.XXXXXXXX") || return 2
    trap 'rm -rf -- "$stage"' EXIT
    : > "$destination/.diagnostic-files" || return 2

    if (( include_dmesg )); then
        printf '커널 로그 수집 · dmesg -T\n' >&2
        if dmesg -T > "$stage/dmesg.log"; then
            if ! chmod 0664 -- "$stage/dmesg.log" || ! own_manycore_artifact "$stage/dmesg.log" ||
                ! mv -fT -- "$stage/dmesg.log" "$destination/dmesg.log"; then status=2; fi
        else
            status=2
        fi
    fi
    for vendor in $vendors; do
        fn=$(accel_fn "$vendor" diagnostics)
        declare -F "$fn" >/dev/null || continue
        label=$(accel_call "$vendor" label)
        mkdir -p -- "$stage/$vendor" || { status=2; continue; }
        printf '%s 진단 수집\n' "$label" >&2
        if ! (cd -- "$stage/$vendor" && "$fn"); then
            printf '%s 진단 수집 실패\n' "$label" >&2
            status=2
        fi
        set_manycore_log_modes "$stage/$vendor" || status=2
        for file in "$stage/$vendor"/*; do
            [[ -f $file && ! -L $file ]] || continue
            if own_manycore_artifact "$file" && mv -fT -- "$file" "$destination/${file##*/}"; then
                printf '%s\n' "${file##*/}" >> "$destination/.diagnostic-files"
            else
                status=2
            fi
        done
    done
    printf '진단 파일 경로 %s\n' "$destination" >&2
    return "$status"
)

# 버닝 중 측정한 12_pcie 결과에서 가속기 링크 세대·폭만 뽑아 요약한다. 최대보다 낮으면 "확인 필요".
initial_pcie_summary() {
    local log=$1 addresses
    [[ -r $log ]] || return 1
    addresses=$(accel_pci_addresses | awk -F '\t' '{a=$2; sub(/^0000:/,"",a); print a}' | sort -u)
    [[ -n $addresses ]] || return 1
    awk -F '|' -v wanted="$addresses" '
        function trim(v) {gsub(/^[[:space:]]+|[[:space:]]+$/, "", v); return v}
        function gen(v, is_gen) {
            v=trim(v)
            if (is_gen && v ~ /^[1-6]$/) return "Gen" v
            sub(/[[:space:]]*GT\/s.*/, "", v)
            if (v=="2.5") return "Gen1"; if (v=="5" || v=="5.0") return "Gen2"; if (v=="8" || v=="8.0") return "Gen3"
            if (v=="16" || v=="16.0") return "Gen4"; if (v=="32" || v=="32.0") return "Gen5"; if (v=="64" || v=="64.0") return "Gen6"
            return "-"
        }
        function link(speed,width,is_gen) {
            width=trim(width); sub(/^x/,"",width)
            return gen(speed,is_gen) " " (width ~ /^[1-9][0-9]*$/ ? "x" width : "-")
        }
        BEGIN {n=split(wanted, list, "\n"); for (i=1; i<=n; i++) want[tolower(list[i])]=1; print "PCI 주소 | 장치 | 현재 | 최대 | 판정"}
        NF>=7 && trim($2) ~ /^([[:xdigit:]]+:)?[[:xdigit:]]+:[[:xdigit:]]+\.[0-7]$/ {
            a=tolower(trim($2)); sub(/^0000:/,"",a); if (!(a in want) || seen[a]++) next
            gpu=(NF>=8 && trim($1) ~ /^[0-9]+$/)
            cur=link($(3+gpu),$(5+gpu),gpu); max=link($(4+gpu),$(6+gpu),gpu)
            print a " | " trim($(7+gpu)) " | " cur " | " max " | " (cur==max && cur !~ /-/ ? "정상" : "확인 필요")
        }' "$log"
}

initial_inspection_usage() {
    cat <<'EOF'
사용 형식
  bash run-inspection.sh initial [옵션]

옵션
  --gpus all|0,2     NVIDIA 버닝 대상 GPU 번호 (기본 all)
  --burning PROFILE  gpu-only (기본, GPU·NPU 부하) | off (진단 로그만 수집)
  --burn-seconds N   버닝 시간 (기본 3600초)
  --idle-seconds N   버닝 후 유휴 온도 수집 60~600초 (기본 60초)
  --no-burn          버닝과 유휴 온도 수집을 생략하고 진단 로그만 수집
  --no-driver-install  기존 드라이버만 사용 (기본)
  --install-drivers  누락 드라이버 설치 허용 (기본은 기존 드라이버만 사용)

  NVIDIA GPU, Furiosa RNGD, Tenstorrent (inspection-lib/accel/ 어댑터)를 PCI에서 자동 감지합니다.
  RNGD와 Tenstorrent는 전체 칩을 시험합니다.
  GPU 번호를 지정하면 드라이버 설치 전에도 해당 번호의 UUID를 확인할 수 있어야 합니다.
  옵션은 한 번씩만 지정하고, --no-burn과 부하·유휴 시간은 함께 지정하지 않습니다.
  --install-drivers 지정 시에만 누락된 드라이버를 설치합니다. 설치 후 장치가 잡히지 않으면
  재부팅을 안내하고 종료 코드 3으로 끝납니다. 재부팅 뒤 같은 명령을 다시 실행하세요.
  버닝 시 RNGD rngd-burn, Tenstorrent TT-Burnin이 없으면 자동으로 빌드·설치합니다.
  온도 한계: 가속기 70°C · CPU 105°C · DIMM 85°C. 초기검수에서는 온도 옵션을 따로 받지 않습니다.
  결과   result/initial/YYYY-MM-DD/HHMMSS_나노초/
  진단   serial.txt, pcie-link.txt (버닝 중 PCIe 세대·폭), dmesg.log, 장치별 정보 로그, 어댑터별 진단(NVIDIA 버그 리포트 등)
EOF
}

# 초기검수 임시 파일: 실행 동안 TMPDIR을 repo 안 .tmp/initial-<결과 키>/ 로 돌려 한곳에 모으고, 끝나면 통째로 지운다.
# 결과 폴더에 남는 숨김 파일(.serial, .manifest.tmp, .thermal-stop-lock 등)도 함께 지운다.
# 초기검수는 실행마다 새 결과 폴더를 쓰고 이어서 실행하지 않으므로 끝난 뒤에는 필요 없다.
initial_tmp_begin() {
    initial_tmp_dir="$manycore_tmp_dir/initial-$initial_result_key"
    mkdir -p -- "$initial_tmp_dir" || return
    own_manycore_artifact "$manycore_tmp_dir" "$initial_tmp_dir" || :
    export TMPDIR="$initial_tmp_dir"
}

cleanup_initial_temp_files() {
    local directory=$1 count=0
    if [[ -n ${initial_tmp_dir:-} && -d $initial_tmp_dir ]]; then
        count=$(find "$initial_tmp_dir" -mindepth 1 2>/dev/null | wc -l)
        rm -rf -- "$initial_tmp_dir"
        rmdir -- "$manycore_tmp_dir" 2>/dev/null || :
    fi
    if [[ -d $directory && ! -L $directory ]]; then
        count=$(( count + $(find "$directory" -mindepth 1 -name '.*' -prune -print 2>/dev/null | wc -l) ))
        find "$directory" -mindepth 1 -name '.*' -prune -exec rm -rf -- {} + 2>/dev/null || :
    fi
    if (( count )); then printf '임시 파일 %s개 정리 · %s\n' "$count" "$manycore_tmp_dir" >&2; fi
}

run_initial_inspection() {
    local -a args=("$@")
    local seconds=3600 idle_seconds=60 profile=gpu-only burn_rc=0 diagnostics_rc=0 burn_status diagnostics_lock
    local selected_gpus=all initial_result_key initial_result_dir accelerators initial_tmp_dir=
    local nvidia_serials= inventory_rc=0 install_drivers=0 option index
    local -A specified=() seen_gpu=()
    local -a indices=()
    while (( $# )); do
        case "$1" in
            --burning|--no-burn) option=burning ;;
            --install-drivers|--no-driver-install) option=drivers ;;
            --gpus|--burn-seconds|--idle-seconds) option=${1#--} ;;
            -h|--help) initial_inspection_usage; return 0 ;;
            *) initial_inspection_usage >&2; return 2 ;;
        esac
        if [[ ${specified[$option]:-} ]]; then
            printf '중복 또는 충돌하는 초기검수 옵션: %s\n' "$1" >&2
            return 2
        fi
        specified[$option]=1
        case "$1" in
            --gpus)
                selected_gpus=${2:-}
                selected_gpus=${selected_gpus,,}
                if [[ $selected_gpus != all ]]; then
                    if [[ ! $selected_gpus =~ ^(0|[1-9][0-9]*)(,(0|[1-9][0-9]*))*$ ]]; then
                        initial_inspection_usage >&2; return 2
                    fi
                    IFS=, read -ra indices <<< "$selected_gpus"
                    for index in "${indices[@]}"; do
                        if [[ ${seen_gpu[$index]:-} ]]; then printf 'GPU %s번이 중복 지정되었습니다.\n' "$index" >&2; return 2; fi
                        seen_gpu[$index]=1
                    done
                fi
                shift ;;
            --burn-seconds)
                if [[ ! ${2:-} =~ ^[1-9][0-9]{0,7}$ ]]; then initial_inspection_usage >&2; return 2; fi
                seconds=$2
                shift ;;
            --idle-seconds)
                if [[ ! ${2:-} =~ ^[1-9][0-9]{1,2}$ ]] || (( $2 < 60 || $2 > 600 )); then
                    initial_inspection_usage >&2
                    return 2
                fi
                idle_seconds=$2
                shift ;;
            --burning)
                profile=${2:-}
                profile=${profile,,}
                case "$profile" in
                    gpu-only|off) ;;
                    *) printf '초기 검수의 --burning은 gpu-only 또는 off만 지원합니다.\n' >&2; return 2 ;;
                esac
                shift ;;
            --no-burn) profile=off ;;
            --no-driver-install) install_drivers=0 ;;
            --install-drivers) install_drivers=1 ;;
            *) initial_inspection_usage >&2; return 2 ;;
        esac
        shift
    done
    if [[ $profile == off && ( ${specified[burn-seconds]:-} || ${specified[idle-seconds]:-} ) ]]; then
        printf '버닝을 생략할 때는 버닝·유휴 시간을 지정할 수 없습니다.\n' >&2
        return 2
    fi
    if (( EUID != 0 )); then exec sudo -- bash "$script_dir/run-inspection.sh" initial "${args[@]}"; fi
    accelerators=$(detect_accelerators) || return
    if (( install_drivers )); then
        if [[ $selected_gpus != all ]]; then
            has_accelerator nvidia && requested_gpu_uuids "$selected_gpus" >/dev/null || return 2
        fi
        ensure_host_drivers all || return
    fi
    if has_accelerator nvidia; then
        nvidia_serials=$(initial_nvidia_serials "$selected_gpus") || return
    elif [[ $selected_gpus != all ]]; then
        printf -- '--gpus 번호는 NVIDIA 장치에서만 사용할 수 있습니다.\n' >&2
        return 2
    fi
    if ! accel_any_present; then
        printf '초기 검수를 지원하는 장치가 없습니다. 감지 결과 · %s\n' "${accelerators:-없음}" >&2
        return 2
    fi
    resolve_initial_result_dir || return
    initial_tmp_begin || return
    printf '초기 검수 결과 폴더 %s\n' "$initial_result_dir" >&2
    record_initial_serials "$nvidia_serials" || inventory_rc=$?
    if (( inventory_rc )); then
        burn_status='장치 조회 실패'
    elif [[ $profile == off ]]; then
        printf '버닝 생략 · 진단 로그만 수집\n' >&2
        burn_status=생략
    else
        trap ':' INT
        MANYCORE_INITIAL_BURN=1 bash "$script_dir/inspection-lib/stress-tests.sh" --burning "$profile" \
            --gpus "$selected_gpus" --burn-seconds "$seconds" --idle-seconds "$idle_seconds" --sn "$initial_result_key" \
            --output "$initial_result_dir" || burn_rc=$?
        trap - INT
        burn_status=$burn_rc
    fi
    exec {diagnostics_lock}< "$initial_result_dir" || return 2
    if ! flock -n "$diagnostics_lock"; then
        printf '이 결과 폴더에서 검수가 이미 진행 중입니다.\n' >&2
        return 2
    fi
    collect_inspection_diagnostics "$initial_result_dir" "$(accel_present)" || diagnostics_rc=$?
    rm -f -- "$initial_result_dir/.diagnostic-files"
    exec {diagnostics_lock}>&-
    local pcie_log pcie_summary
    # A diagnostics-only run legitimately has no burn-in PCIe log.
    pcie_log=$(find "$initial_result_dir" -path '*/raw/*' -name 12_pcie.log -newer "$initial_result_dir/serial.txt" 2>/dev/null | grep -v '/raw/raw/' | head -n 1) || :
    if [[ -n $pcie_log ]] && pcie_summary=$(initial_pcie_summary "$pcie_log") && [[ $(wc -l <<< "$pcie_summary") -gt 1 ]]; then
        printf '%s\n' "$pcie_summary" | format_report_log | align_report_tables | as_manycore_operator tee -- "$initial_result_dir/pcie-link.txt" >/dev/null || :
        printf '\nPCIe 링크 (전체 가속기 · 버닝 중 측정)\n' >&2
        cat -- "$initial_result_dir/pcie-link.txt" >&2 || :
    elif [[ $profile != off ]]; then
        printf '\nPCIe 링크: 버닝 중 측정 결과 없음\n' >&2
    fi
    cleanup_initial_temp_files "$initial_result_dir"
    printf '초기 검수 종료 · 버닝 %s · 진단 수집 %s\n' "$burn_status" "$diagnostics_rc" >&2
    if (( inventory_rc )); then return "$inventory_rc"; fi
    if (( burn_rc )); then return "$burn_rc"; fi
    return "$diagnostics_rc"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    exec bash "$(dirname -- "${BASH_SOURCE[0]}")/../run-inspection.sh" initial "$@"
fi
