nvme_free_space() {
    local output
    output=$(df -PB1 -- "$1") || return 2
    awk 'NR==2 && $4 ~ /^[0-9]+$/ {free=$4} END {if (NR!=2 || free=="") exit 2; print free}' <<< "$output"
}

# 정상적인 읽기 전용 마운트(1)와 조회 결과 이상(2)을 구분한다.
nvme_mount_writable() {
    local options
    options=$(findmnt -n -o OPTIONS "$@") || return 2
    [[ $options != *$'\n'* ]] || return 2
    if [[ ,$options, == *,rw,* && ,$options, != *,ro,* ]]; then return 0; fi
    if [[ ,$options, == *,ro,* && ,$options, != *,rw,* ]]; then return 1; fi
    return 2
}

root_nvme_scratch_ready() {
    local expected_device=$1 directory=$2 device space
    [[ -d $directory && ! -L $directory && -w $directory ]] || return 1
    device=$(findmnt -n -o MAJ:MIN --target "$directory") || return 2
    [[ $device =~ ^[0-9]+:[0-9]+$ ]] || return 2
    [[ $device == "$expected_device" ]] || return 1
    nvme_mount_writable --target "$directory" || return $?
    space=$(nvme_free_space "$directory") || return 2
    (( space >= 2147483648 ))
}

root_nvme_scratch_base() {
    local device=$1 directory
    for directory in /tmp /; do
        if root_nvme_scratch_ready "$device" "$directory"; then
            printf '%s\n' "$directory"
            return 0
        elif (( $? != 1 )); then
            return 2
        fi
    done
    return 1
}

# 0: 선택 완료, 1: 대상 없음, 2: 조회·검증 실패. 실패 시 부분 목록도 남기지 않는다.
select_nvme_burn_mounts() {
    local -a selected=()
    nvme_mounts=()
    nvme_selection_error='fio 프로필을 확인할 수 없습니다.'
    validate_fio_profile || return 2
    collect_nvme_burn_mounts || return 2
    nvme_selection_error=
    nvme_mounts=("${selected[@]}")
    (( ${#nvme_mounts[@]} > 0 ))
}

collect_nvme_burn_mounts() {
    local inventory candidates disk serial partition mount controller root_device roots kind extra root_nvme= mounted space
    local -A controllers=() serials=() root_disks=()
    nvme_selection_error='루트 파일시스템 장치 조회 실패 (findmnt)'
    root_device=$(findmnt -n -o MAJ:MIN --mountpoint /) || return 2
    [[ $root_device =~ ^[0-9]+:[0-9]+$ ]] || return 2
    nvme_selection_error='루트 물리 디스크 조회 또는 해석 실패 (lsblk)'
    roots=$(lsblk -srn -o PATH,TYPE -- "/dev/block/$root_device") || return 2
    while read -r disk kind extra; do
        [[ $disk == /dev/?* && -n $kind && -z $extra ]] || return 2
        [[ $kind == disk ]] || continue
        root_disks[$disk]=1
        if [[ $disk =~ ^/dev/nvme[0-9]+n[0-9]+$ ]]; then root_nvme=${root_nvme:-$disk}; fi
    done <<< "$roots"
    (( ${#root_disks[@]} )) || return 2
    nvme_selection_error='NVMe 장치 목록 조회 실패 (lsblk)'
    inventory=$(lsblk -Jp --tree -o PATH,TYPE,SERIAL,MOUNTPOINTS) || return 2
    nvme_selection_error='NVMe 장치 목록 해석 실패 (jq)'
    # 한 번에 검증하고 마운트 후보와 원시 후보를 순서대로 출력한다.
    candidates=$(jq -sr '
        if length != 1 or (.[0].blockdevices|type)!="array" then error("blockdevices") end |
        .[0].blockdevices | map(
            if (.type|type)!="string" or .type=="" or (.path|startswith("/dev/")|not) then error("device") end |
            if .type=="part" and (.path|startswith("/dev/nvme")) then error("NVMe partition without parent") end |
            select(.type=="disk" and (.path|test("^/dev/nvme[0-9]+n[0-9]+$"))) |
            .serial = (if .serial==null or .serial=="" then "-" elif (.serial|type)=="string" then .serial else error("serial") end)
        ) as $disks |
        ($disks[] as $disk | $disk | recurse(.children[]?) |
            if (.type|type)!="string" or (.path|startswith("/dev/")|not) or (.mountpoints|type)!="array"
               or (.children!=null and (.children|type)!="array") then error("mountpoints") end |
            select(.type=="disk" or .type=="part") as $device |
            .mountpoints[] | select(.!=null and .!="/" and startswith("/")) |
            [$disk.path, $disk.serial, $device.path, .]),
        ($disks[] | [.path, .serial, "-", "-"]) | @tsv' <<< "$inventory") || return 2
    if (( ! fio_readonly )) && [[ -n $root_nvme ]] && allow_root_nvme_write; then
        nvme_selection_error='루트 NVMe 조회 실패 또는 보호 조건 미충족: 쓰기 가능한 루트 파일시스템과 여유 공간 2 GiB 이상이 필요합니다.'
        mount=$(root_nvme_scratch_base "$root_device") || return 2
        selected+=("$root_nvme"$'\t'"root:$root_device"$'\t'"$mount")
        for disk in "${!root_disks[@]}"; do controllers[${disk%n*}]=1; done
    fi
    while IFS=$'\t' read -r disk serial partition mount; do
        [[ -n $disk ]] || continue
        controller=${disk%n*}
        if [[ ${controllers[$controller]:-} || ( $serial != - && ${serials[$serial]:-} ) ]]; then continue; fi
        if (( fio_readonly )); then
            [[ $mount == - ]] || continue
        elif [[ ${root_disks[$disk]:-} ]]; then
            continue
        elif [[ $mount == - ]]; then
            [[ -z $scratch ]] || continue
        else
            [[ $mount != /boot && $mount != /boot/* && $mount != /home && $mount != /var && $mount != /usr ]] || continue
            if [[ -n $scratch && $mount != "$scratch" && $mount != "${scratch%/}/"* ]]; then continue; fi
            nvme_selection_error="NVMe 마운트 경로 확인 실패: $mount"
            [[ $mount != *[:\\\$\;\#]* && -d $mount ]] || return 2
            [[ -w $mount ]] || continue
            nvme_selection_error="NVMe 마운트 장치 또는 옵션 확인 실패 (findmnt): $mount"
            mounted=$(findmnt -n -o SOURCE --mountpoint "$mount") || return 2
            [[ ${mounted%%\[*} == "$partition" ]] || return 2
            nvme_mount_writable --mountpoint "$mount" || {
                (( $? == 1 )) && continue
                return 2
            }
            nvme_selection_error="NVMe 여유 공간 조회 실패 (df): $mount"
            space=$(nvme_free_space "$mount") || return 2
            (( space >= 2147483648 )) || continue
        fi
        controllers[$controller]=1
        if [[ $serial != - ]]; then serials[$serial]=1; fi
        selected+=("$disk"$'\t'"$partition"$'\t'"$mount")
    done <<< "$candidates"
    return 0
}

# fio 프로필: 이름(fio-profiles/<이름>.fio) 또는 파일 경로. 기본 heat(발열 최대화).
fio_profile_file() {
    local profile=${fio_profile:-heat}
    if [[ $profile == */* || $profile == *.fio ]]; then
        printf '%s\n' "$profile"
    else
        printf '%s/fio-profiles/%s.fio\n' "$script_dir" "$profile"
    fi
}

# 사용자 파일을 fio에 그대로 넘기지 않는다. 작업별 유효 모드와 허용한 부하 옵션만 재구성한다.
validate_fio_profile() {
    local profile content digest line key value index=-1 default_mode=read seen_global=0
    local LC_ALL=C
    fio_global= fio_phases=0 fio_readonly=1
    fio_kinds=() fio_names=() fio_bodies=() fio_modes=()
    profile=$(fio_profile_file) || return 2
    if [[ $profile == *[[:cntrl:]]* || ! -f $profile || ! -r $profile ]] || ! content=$(cat -- "$profile"); then
        printf 'fio 프로필을 읽을 수 없습니다. %s\n' "$profile" >&2
        return 2
    fi
    # Hash the same content that is parsed, not a second read of a mutable path.
    digest=$(printf '%s' "$content" | sha256sum) || return 2
    digest=${digest%% *}
    if [[ -n ${fio_profile_digest:-} && $fio_profile_digest != "$digest" ]]; then
        printf '선택 후 fio 프로필 내용이 변경되었습니다: %s\n' "$profile" >&2
        return 2
    fi
    while IFS= read -r line; do
        line=${line%$'\r'}
        line=${line%%[[:space:]][\;#]*}
        [[ $line =~ ^[[:space:]]*([\;#].*)?$ ]] && continue
        if [[ $line =~ ^[[:space:]]*\[global\][[:space:]]*$ ]] && (( index < 0 && ! seen_global )); then
            seen_global=1
            continue
        fi
        if [[ $line =~ ^[[:space:]]*\[([@+])([A-Za-z0-9_.-]+)\][[:space:]]*$ ]]; then
            index=$(( index + 1 ))
            fio_kinds+=("${BASH_REMATCH[1]}"); fio_names+=("${BASH_REMATCH[2]}")
            fio_bodies+=(""); fio_modes+=("$default_mode")
            if [[ ${fio_kinds[index]} == @ || $index == 0 ]]; then fio_phases=$(( fio_phases + 1 )); fi
            continue
        fi
        if [[ ! $line =~ ^[[:space:]]*([a-z0-9_]+)[[:space:]]*=[[:space:]]*([^[:space:]]+)[[:space:]]*$ ]]; then
            printf 'fio 프로필 형식 오류: %s\n' "$profile" >&2
            return 2
        fi
        key=${BASH_REMATCH[1]} value=${BASH_REMATCH[2]}
        case $key in
            rw|readwrite)
                case $value in
                    read|randread|write|randwrite|rw|readwrite|randrw|trim|randtrim|trimwrite) ;;
                    *) printf '지원하지 않는 fio 작업 모드: %s\n' "$value" >&2; return 2 ;;
                esac
                if (( index < 0 )); then default_mode=$value; else fio_modes[index]=$value; fi
                continue ;;
            ioengine) [[ $value =~ ^(\{IOENGINE\}|io_uring|libaio|psync|sync|pvsync)$ ]] ;;
            runtime) [[ $value == '{RUNTIME}' || $value =~ ^[0-9]+[smhd]?$ ]] ;;
            size) [[ $value == '{TARGET_SIZE}' || $value =~ ^[0-9]+([kKmMgGtT][iI]?[bB]?|%)?$ ]] ;;
            direct|time_based|norandommap|randrepeat|refill_buffers|sqthread_poll|hipri|group_reporting|thread|invalidate|buffered|zero_buffers|end_fsync)
                [[ $value == 0 || $value == 1 ]] ;;
            iodepth|numjobs|loops) [[ $value =~ ^[1-9][0-9]*$ ]] ;;
            rwmixread|rwmixwrite) [[ $value =~ ^([0-9]{1,2}|100)$ ]] ;;
            fsync|fdatasync|randseed|iodepth_batch|iodepth_low) [[ $value =~ ^[0-9]+$ ]] ;;
            bs|blocksize|bsrange|bssplit|rate|rate_iops|ramp_time|offset|percentile_list)
                [[ $value =~ ^[0-9][a-zA-Z0-9.,:%_-]*$ ]] ;;
            random_generator|random_distribution) [[ $value =~ ^[a-zA-Z0-9.,:%_-]+$ ]] ;;
            *) false ;;
        esac || { printf '지원하지 않는 fio 설정: %s (%s)\n' "$key" "$profile" >&2; return 2; }
        if (( index < 0 )); then fio_global+="$key=$value"$'\n'; else fio_bodies[index]+="$key=$value"$'\n'; fi
    done <<< "$content"
    if (( ! fio_phases )); then
        printf 'fio 프로필에 [@이름] 작업이 없습니다. %s\n' "$profile" >&2
        return 2
    fi
    for value in "${fio_modes[@]}"; do
        [[ $value == read || $value == randread ]] || fio_readonly=0
    done
    fio_profile_digest=$digest
    return 0
}

# 이 fio가 지원하는 비동기 엔진 중 가장 빠른 것
fio_best_engine() {
    local engines engine
    engines=$("${fio_bin:-fio}" --enghelp 2>/dev/null) || return 1
    for engine in io_uring libaio psync; do
        if [[ $'\n'$engines$'\n' =~ [[:space:]]$engine[[:space:]] ]]; then
            printf '%s\n' "$engine"
            return 0
        fi
    done
    return 1
}

# 작업 파일 크기: 빈 공간의 20%, 최대 64GiB, 최소 1GiB (MiB 단위)
fio_target_size() {
    local directory=$1 free size
    free=$(nvme_free_space "$directory") || return 1
    (( free >= 2147483648 )) || return 1
    size=$(( free / 1048576 / 5 ))
    (( size <= 65536 )) || size=65536
    (( size >= 1024 )) || size=1024
    printf '%sM\n' "$size"
}

# 원시 디스크는 지우지 않게 읽기로 바꾼다
fio_read_only_body() {
    awk '
        /^[[:space:]]*(rw|readwrite)[[:space:]]*=/ {
            mode=$0; sub(/^[^=]*=[[:space:]]*/, "", mode); sub(/[[:space:]]+$/, "", mode)
            if (mode ~ /^(read|write|rw|readwrite|trim)$/) mode="read"
            else if (mode ~ /^(randread|randwrite|randrw|randtrim|trimwrite)$/) mode="randread"
            else { print "원시 NVMe 작업 모드 확인 필요: " mode > "/dev/stderr"; exit 1 }
            next
        }
        /^[[:space:]]*(rwmixread|rwmixwrite|size)[[:space:]]*=/ {next}
        {print}
        END {print "rw=" (mode ? mode : "read")}
    '
}

write_nvme_burn_jobs() {
    local jobfile=$1 target disk partition mount work mounted profile engine options
    local runtime first index job_body size
    local -a target_names=() target_files=() target_sizes=() target_modes=()
    validate_fio_profile || return 2
    profile=$(fio_profile_file) || return 1
    engine=$(fio_best_engine) || { printf 'fio 엔진 조회 실패\n' >&2; return 1; }
    (( ${#nvme_mounts[@]} )) || return 1
    for target in "${nvme_mounts[@]}"; do
        IFS=$'\t' read -r disk partition mount <<< "$target"
        [[ $disk =~ ^/dev/nvme[0-9]+n[0-9]+$ ]] || return 1
        if [[ $mount == - ]]; then
            [[ -b $disk ]] || return 1
            target_names+=("${disk##*/}"); target_files+=("$disk"); target_sizes+=(100%); target_modes+=(ro)
            printf 'NVMe 부하 대상 %s · 읽기 전용\n' "$disk" >&2
            continue
        fi
        (( ! fio_readonly )) || return 1
        if [[ $partition == root:* ]]; then
            allow_root_nvme_write || return 1
            mount=$(root_nvme_scratch_base "${partition#root:}") || return 1
            if ! work=$(mktemp -d -- "${mount%/}/.sw-inspect-fio.XXXXXXXX"); then
                [[ $mount == /tmp ]] && root_nvme_scratch_ready "${partition#root:}" / || return 1
                mount=/
                work=$(mktemp -d -- /.sw-inspect-fio.XXXXXXXX) || return 1
            fi
        else
            mounted=$(findmnt -n -o SOURCE --mountpoint "$mount") || return
            [[ ${mounted%%\[*} == "$partition" ]] || return 1
            nvme_mount_writable --mountpoint "$mount" || return 1
            work=$(mktemp -d -- "$mount/sw-inspect-fio.XXXXXXXX") || return
        fi
        scratch_runs+=("$work")
        size=$(fio_target_size "$work") || return 1
        target_names+=("${disk##*/}"); target_files+=("$work/benchmark"); target_sizes+=("$size"); target_modes+=(rw)
        printf 'NVMe 부하 대상 %s · %s\n' "$disk" "$mount" >&2
    done
    runtime=$(( burn_seconds / fio_phases ))
    (( runtime >= 1 )) || runtime=1
    printf '; 프로필 %s · 엔진 %s · 단계 %s개 x %s초\n' "$profile" "$engine" "$fio_phases" "$runtime" > "$jobfile" || return
    printf 'NVMe fio 프로필 %s · 엔진 %s · 단계 %s개 x %s초\n' "${profile##*/}" "$engine" "$fio_phases" "$runtime" >&2
    for index in "${!fio_names[@]}"; do
        first=1
        # 전역 옵션도 작업별로 펼쳐 원시 대상에는 쓰기·trim 기본값을 남기지 않는다.
        options=$fio_global${fio_bodies[index]}"rw=${fio_modes[index]}"$'\n'
        options=${options//\{IOENGINE\}/$engine}
        options=${options//\{RUNTIME\}/$runtime}
        if [[ $engine != io_uring ]]; then
            options=$(sed -E '/^(sqthread_poll|hipri)=/d' <<< "$options") || return 1
        fi
        for target in "${!target_names[@]}"; do
            job_body=${options//\{TARGET_SIZE\}/${target_sizes[target]}}
            if [[ ${target_modes[target]} == ro ]]; then
                job_body=$(fio_read_only_body <<< "$job_body") || return 1
                job_body+=$'\nallow_file_create=0\nsize=100%'
            fi
            printf '\n[%s:%s]\n' "${target_names[target]}" "${fio_names[index]}" >> "$jobfile" || return 1
            if (( index > 0 && first )) && [[ ${fio_kinds[index]} == @ ]]; then
                printf 'stonewall\n' >> "$jobfile" || return 1
            fi
            printf '%s\nfilename=%s\n' "$job_body" "${target_files[target]}" >> "$jobfile" || return 1
            first=0
        done
    done
}

nvme_burn_view() {
    # 작업 이름 = <디스크>:<단계>. 같은 디스크·단계의 동시 작업(numjobs)은 대역폭을 더한다.
    jq -er --argjson count "${#nvme_mounts[@]}" '
        .jobs | select(all(.error==0)) | to_entries | map(.value + {order: .key}) |
        map(. + {disk: ((.jobname // "-") | split(":")[0]), phase: ((.jobname // "-") | split(":")[1] // "-")}) |
        select(([.[].disk] | unique | length) == $count) |
        "NVMe | 단계 | 부하 유형 | 읽기 MiB/s | 쓰기 MiB/s",
        (group_by([.disk, .phase]) | sort_by(.[0].disk, .[0].order)[] |
            [.[0].disk, .[0].phase, (.[0]["job options"].rw // "-"),
             (((map(.read.bw_bytes) | add) / 1048576 * 10 | round) / 10),
             (((map(.write.bw_bytes) | add) / 1048576 * 10 | round) / 10)] | map(tostring) | join(" | "))'
}
