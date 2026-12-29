
# Result files and process management.
source "$(dirname -- "${BASH_SOURCE[0]}")/text-log.sh"

declare -A titles=(
    [00_prepare]="실행 준비" [01_location]="장소" [02_room_temp]="실내온도"
    [03_boot_logo]="BIOS Boot Logo" [04_display]="화면 출력"
    [05_cpu]="CPU 정보" [06_memory]="Memory 정보" [07_storage]="Storage 정보"
    [08_gpu]="GPU 정보" [09_infiniband]="InfiniBand" [10_other_pci]="기타 추가 부품"
    [11_raid_status]="RAID 볼륨 상태" [12_pcie]="PCIe 연결 상태"
    [13_network]="Network 상태" [14_usb]="USB 포트 상태" [15_psu]="PSU 상태"
    [16_gadgetini]="Gadgetini 그래프" [17_pwm]="PWM 범위" [18_timezone]="Time Zone"
    [19_bios]="BIOS 설정" [20_grub]="GRUB 설정" [21_acs]="OS ACS 상태"
    [22_power]="전원관리 서비스" [23_updates]="자동 업데이트"
    [24_persistence]="NVIDIA Persistence Mode"
    [25_burnin]="동시 부하 (Burn-In)" [26_memory_test]="Memory Stress Test"
    [27_disk_test]="Disk Stress Test" [28_nccl]="Multi-GPU NCCL Test"
    [29_raid_events]="RAID 이벤트" [30_dmesg]="OS Log" [31_sel]="IPMI SEL"
    [32_log_bundle]="전체 로그" [33_system_versions]="OS 및 주요 패키지 버전"
    [34_additional_packages]="서버 추가 설치 패키지"
    [35_component_serials]="장착 부품 시리얼"
)
active=()
scratch_runs=()
published_run_dir=

timestamp() { date --iso-8601=seconds; }
have() { command -v "$1" >/dev/null; }
is_test_ssd_host() { [[ ${1,,} =~ (^|[._-])test-ssd($|[._-]) ]]; }

lock_results() {
    exec {result_lock}< "$1" || return
    flock -xn "$result_lock" || {
        printf '같은 결과 경로에서 검수가 진행 중입니다. %s\n' "$1" >&2
        return 1
    }
}

# The caller owns the run directory and serializes its updates.
update_manifest() {
    local tmp
    tmp=$(mktemp -- "$run_dir/.manifest.XXXXXXXX") || return 1
    if ! jq -e "$@" "$manifest" > "$tmp" || [[ ! -s $tmp ]] ||
        ! chmod --reference="$manifest" -- "$tmp" || ! mv -fT -- "$tmp" "$manifest"; then
        rm -f -- "$tmp"
        printf '검수 상태 저장 실패: %s\n' "$manifest" >&2
        return 1
    fi
}

result_directory() {
    local folder_serial=${serial//[^a-zA-Z0-9._-]/_}
    printf '%s/inspection_%s\n' "$output" "${folder_serial:0:80}"
}

# Select the most recent archived run of this type, including unfinished runs.
latest_inspection_manifest() {
    local directory=$1 type=$2 file index
    local -a runs=()
    shopt -s nullglob
    runs=("$directory"/raw/[0-9]*T*/manifest.json)
    shopt -u nullglob
    for (( index=${#runs[@]}-1; index>=0; index-- )); do
        file=${runs[index]}
        if jq -e --arg type "$type" '.inspection_type==$type' "$file" >/dev/null 2>&1; then
            printf '%s\n' "$file"
            return 0
        fi
    done
    if [[ $type == software ]]; then
        for file in "$directory/software/manifest.json" "$directory/manifest.json"; do
            if [[ -f $file ]]; then printf '%s\n' "$file"; return 0; fi
        done
    fi
    return 1
}

init_results() {
    local stamp registered previous archive item
    if [[ ! -d $output ]]; then
        if [[ $output == "$manycore_result_dir" ]]; then
            ensure_manycore_output_dir "$output" || return
        else
            mkdir -p -- "$output" || return
            if [[ -n $result_group ]]; then chgrp -- "$result_group" "$output" || return; fi
        fi
    fi
    if [[ -z ${result_lock:-} ]]; then lock_results "$output" || return; fi
    case_dir=$(result_directory)
    if [[ -e $case_dir || -L $case_dir ]]; then
        check_result_path "$case_dir" || die "검수 폴더 소유권을 확인하세요. $case_dir"
        registered="$case_dir/.serial"
        if [[ -e $registered || -L $registered ]]; then
            check_result_path "$registered" && [[ $(<"$registered") == "$serial" ]] ||
                die "기존 검수 폴더의 S/N이 다릅니다. $case_dir"
        else
            previous=$(latest_inspection_manifest "$case_dir" software) ||
                die "기존 검수 폴더의 S/N을 확인할 수 없습니다. $case_dir"
            [[ ! -L $previous && ! -L ${previous%/*} ]] &&
                jq -e --arg sn "$serial" '.schema_version==1 and .serial==$sn' "$previous" >/dev/null ||
                die "기존 검수 폴더의 S/N을 확인할 수 없습니다. $case_dir"
        fi
    else
        mkdir -m 700 -- "$case_dir" || return
        if [[ -n $result_group ]]; then
            chgrp -- "$result_group" "$case_dir" && chmod 2750 -- "$case_dir" || return
        fi
    fi
    if [[ ! -e $case_dir/.serial ]]; then printf '%s\n' "$serial" > "$case_dir/.serial" || return; fi
    archive="$case_dir/raw"
    if [[ ! -e $archive && ! -L $archive ]]; then mkdir -- "$archive" || return; fi
    check_result_path "$archive" || die "검수 이력 경로를 확인하세요. $archive"
    stamp=$(date -u +%Y%m%dT%H%M%S%NZ)
    run_dir="$archive/$stamp"
    mkdir -- "$run_dir" "$run_dir/raw" || return
    manifest="$run_dir/manifest.json"
    host=$(hostname)
    run_started_at=$(timestamp)
    {
        for item in "${!titles[@]}"; do
            if [[ $inspection_type != software && ( $item == 33_system_versions || $item == 34_additional_packages ) ]]; then continue; fi
            printf '%s\t%s\n' "$item" "${titles[$item]}"
        done
    } | jq -Rn --arg case "$case_id" --arg serial "$serial" --arg host "$host" \
        --arg os "$os_context" --arg at "$run_started_at" \
        --arg type "$inspection_type" --arg release "$release_type" --arg burning "$burning" --arg gpus "$burn_gpus" '
        {schema_version:1, case_id:$case, serial:$serial, hostname:$host, os_context:$os,
         inspection_type:$type, release_type:$release, burning:$burning, burn_gpus:$gpus,
         started_at:$at, stage:"prepare", items:(
           [inputs | split("\t") | {key:.[0], value:{title:.[1],status:"pending",log:null}}]
           | from_entries)}' > "$manifest"
}

finish_independent_result() {
    update_manifest --arg command "$mode" --arg at "$(timestamp)" '
        .command=$command | .finished_at=$at |
        .items |= with_entries(if .value.status=="pending" then .value.status="not_collected" else . end)' || return 2
    # inspect publishes its generated files together with the review links.
    if [[ $mode != inspect ]] && ! publish_manycore_result; then
        stage export_failed
        return 2
    fi
}

publish_manycore_result() {
    local rc=0
    # The EXIT trap also covers interrupted runs. Do not hand off the same run twice.
    [[ $published_run_dir != "$run_dir" ]] || return 0
    check_result_path "$run_dir" || return 1
    if [[ -n ${manycore_operator:-} ]]; then
        # Only hand off artifacts. The privileged runner must keep its state and containing directories protected.
        find -P "$run_dir" -xdev \
            \( -type d -name '.*' -prune \) -o \
            \( -type f ! -name '.*' ! -name manifest.json -links 1 \
                -execdir chown --no-dereference -- "$manycore_operator_uid:$manycore_operator_gid" '{}' + \) || rc=1
    fi
    set_manycore_log_modes "$run_dir" "${result_group:-}" || rc=1
    if (( rc )); then
        printf '검수 결과 소유권 또는 로그 권한 적용 실패: %s\n' "$run_dir" >&2
        return "$rc"
    fi
    published_run_dir=$run_dir
}

announce() { jq -cn --arg manifest "$manifest" '{manifest:$manifest}'; }

stage() {
    update_manifest --arg stage "$1" '.stage = $stage' || return
    printf '[%s]\n' "$1" >&2
}

write_result() {
    local id=$1 status=$2 body=$3 raw=${4:-} original=${5:-} stamp
    local attachments=${6:-null}
    local serial_label=$serial
    [[ $serial_label != unknown ]] || serial_label='확인 필요'
    stamp=$(timestamp)
    {
        printf '검수 시작 시각: %s\n' "$run_started_at"
        printf '로그 수집 시각: %s\n' "$stamp"
        if [[ $os_context == test-ssd ]]; then
            printf '환경: 테스트 SSD (test-ssd)\n'
        fi
        printf '\n'
        if [[ -n $original ]]; then
            format_report_log < "$original"
        else
            printf '%s\n장비 S/N %s | %s\n\n' "${titles[$id]}" "$serial_label" "$host" | format_report_log
            printf '%s\n' "$body" | format_report_log | align_report_tables
        fi
    } > "$run_dir/.$id.tmp" || return
    mv -fT -- "$run_dir/.$id.tmp" "$run_dir/$id.log" || return
    update_manifest --arg id "$id" --arg status "$status" --arg stamp "$stamp" --arg raw "$raw" \
        --arg title "${titles[$id]}" --argjson attachments "$attachments" \
        '.items[$id].title //= $title
        | del(.items[$id].cancelled)
        | .items[$id] += {status:$status, log:($id+".log"),
          raw:(if $raw == "" then null else $raw end), collected_at:$stamp}
        | if $attachments == null then . else .items[$id].attachments = $attachments end'
}

run_command() {
    local seconds=$1 out=$2 err=$3 rc=0 pid
    local out_fd err_fd out_pid err_pid stream_rc=0
    shift 3
    if (( ${command_live_output:-0} )); then
        exec {out_fd}> >(tee --output-error=warn -- "$out" >&2)
        out_pid=$!
        exec {err_fd}> >(tee --output-error=warn -- "$err" >&2)
        err_pid=$!
        LC_ALL=C NO_COLOR=1 timeout -k 5 "$seconds" stdbuf -oL -eL "$@" </dev/null >&"$out_fd" 2>&"$err_fd" &
        pid=$!
        exec {out_fd}>&- {err_fd}>&-
    else
        LC_ALL=C NO_COLOR=1 timeout -k 5 "$seconds" "$@" </dev/null > "$out" 2> "$err" &
        pid=$!
    fi
    active+=("$pid")
    wait "$pid" || rc=$?
    unset "active[$((${#active[@]} - 1))]"
    if (( ${command_live_output:-0} )); then
        wait "$err_pid" || stream_rc=1
        wait "$out_pid" || stream_rc=1
        if (( rc == 0 && stream_rc )); then rc=$stream_rc; fi
    fi
    return "$rc"
}

run_command_live() {
    local command_live_output=1
    run_command "$@"
}

capture() {
    local id=$1 formatter=$2 seconds=$3 rc=0 body raw
    shift 3
    raw="raw/$id.log"
    printf '\n[%s] %s · %s\n' "$id" "${titles[$id]}" "${1##*/}" >&2
    run_command "$seconds" "$run_dir/.stdout" "$run_dir/.stderr" "$@" || rc=$?
    cat "$run_dir/.stdout" "$run_dir/.stderr" > "$run_dir/$raw"
    if (( rc )); then
        body=$(head -n 6 "$run_dir/.stderr")
        [[ -n $body ]] || body=$(head -n 6 "$run_dir/.stdout")
        printf '종료 코드 %s\n%s\n' "$rc" "$body" >&2
        write_result "$id" error "$(printf '수집 오류 (종료 코드 %s)\n%s' "$rc" "$body")" "$raw"
    elif [[ $formatter == verbatim ]]; then
        if [[ -s $run_dir/.stdout ]]; then
            cat -- "$run_dir/.stdout" >&2
            write_result "$id" collected '' "$raw" "$run_dir/.stdout"
        else
            write_result "$id" error "출력 확인 필요 · 원본: $raw" "$raw"
        fi
    elif body=$("$formatter" < "$run_dir/.stdout") && [[ -n $body ]]; then
        printf '%s\n' "$body" | format_report_log | align_report_tables >&2
        write_result "$id" collected "$body" "$raw"
    else
        printf '출력 확인 필요 · %s/%s\n' "$run_dir" "$raw" >&2
        write_result "$id" error "출력 확인 필요 · 원본: $raw" "$raw"
    fi || return
    rm -f -- "$run_dir/.stdout" "$run_dir/.stderr"
}

stop_run() {
    trap '' INT TERM
    if (( ${#active[@]} )); then
        kill -TERM "${active[@]}" 2>/dev/null || :
        wait "${active[@]}" 2>/dev/null || :
    fi
    clean_scratch
    stage interrupted
    exit 130
}

clean_scratch() {
    local work
    for work in "${scratch_runs[@]}"; do
        rm -f -- "$work/benchmark"
        rmdir -- "$work" 2>/dev/null || :
    done
    scratch_runs=()
}
