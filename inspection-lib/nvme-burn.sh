root_nvme_scratch_ready() {
    local expected_device=$1 directory=$2 device options space
    [[ -d $directory && ! -L $directory && -w $directory ]] || return 1
    device=$(findmnt -n -o MAJ:MIN --target "$directory") || return 1
    [[ ${device//[[:space:]]/} == "$expected_device" ]] || return 1
    options=$(findmnt -n -o OPTIONS --target "$directory") || return 1
    [[ ,$options, == *,rw,* ]] || return 1
    space=$(df -PB1 -- "$directory" | awk 'NR==2 {print $4}') || return 1
    [[ $space =~ ^[0-9]+$ ]] && (( space >= 2147483648 ))
}

root_nvme_scratch_base() {
    local device=$1 directory
    for directory in /tmp /; do
        if root_nvme_scratch_ready "$device" "$directory"; then
            printf '%s\n' "$directory"
            return 0
        fi
    done
    return 1
}

# 원시(읽기 전용) 대상 추가: NVMe 네임스페이스를 컨트롤러·시리얼마다 하나씩 nvme_mounts에 "디스크<TAB>-<TAB>-"로 넣는다.
# select_nvme_burn_mounts 안에서 부른다 (inventory·controllers·serials를 함께 쓴다). 인자: 제외할 디스크 목록(줄바꿈)
add_raw_nvme_targets() {
    local skip=$1 list disk serial controller
    list=$(jq -r '
        .blockdevices[] | select(.type=="disk" and (.path|test("^/dev/nvme[0-9]+n[0-9]+$")))
        | [.path, (.serial | if .==null or .=="" then "-" else . end)] | @tsv' <<< "$inventory") || return 1
    while IFS=$'\t' read -r disk serial; do
        [[ -n $disk ]] || continue
        if [[ -n $skip ]] && grep -Fxq -- "$disk" <<< "$skip"; then continue; fi
        controller=${disk%n*}
        if [[ ${controllers[$controller]:-} || ( $serial != - && ${serials[$serial]:-} ) ]]; then continue; fi
        controllers[$controller]=1
        if [[ $serial != - ]]; then serials[$serial]=1; fi
        nvme_mounts+=("$disk"$'\t-\t-')
    done <<< "$list"
}

select_nvme_burn_mounts() {
    local inventory candidates disk serial partition mount controller root_device roots root_nvme= mounted options space
    local -A controllers=() serials=()
    root_device=$(findmnt -n -o MAJ:MIN --mountpoint /) || return 1
    root_device=${root_device//[[:space:]]/}
    [[ $root_device =~ ^[0-9]+:[0-9]+$ ]] || return 1
    roots=$(lsblk -srn -o PATH,TYPE -- "/dev/block/$root_device" | awk '$2=="disk" {print $1}') || return 1
    [[ -n $roots ]] || return 1
    inventory=$(lsblk -Jp -o PATH,TYPE,SERIAL,MOUNTPOINTS) || return 1
    candidates=$(jq -r '
        .blockdevices[] | select(.type=="disk" and (.path|test("^/dev/nvme[0-9]+n[0-9]+$"))) as $disk
        | $disk | recurse(.children[]?) | select(.type=="disk" or .type=="part") as $device
        | .mountpoints[]? | select(type=="string" and .!="/" and startswith("/"))
        | [$disk.path, ($disk.serial | if .==null or .=="" then "-" else . end), $device.path, .] | @tsv' <<< "$inventory") || return 1
    nvme_mounts=()
    if fio_profile_read_only; then
        # 읽기 전용 프로필: 마운트·루트 여부와 상관없이 NVMe 원시 장치를 컨트롤러마다 하나씩 읽기만 한다 (쓰기·임시 파일 없음)
        add_raw_nvme_targets "" || return 1
        (( ${#nvme_mounts[@]} > 0 ))
        return
    fi
    if [[ $release_type == new ]]; then
        while IFS= read -r disk; do
            [[ $disk =~ ^/dev/nvme[0-9]+n[0-9]+$ ]] || continue
            root_nvme=${root_nvme:-$disk}
            controllers[${disk%n*}]=1
        done <<< "$roots"
        if [[ -n $root_nvme ]]; then
            if ! mount=$(root_nvme_scratch_base "$root_device"); then
                nvme_selection_error='루트 NVMe 읽기·쓰기 시험에는 쓰기 가능한 루트 파일시스템과 여유 공간 2 GiB 이상이 필요합니다.'
                return 2
            fi
            nvme_mounts+=("$root_nvme"$'\t'"root:$root_device"$'\t'"$mount")
        fi
    fi
    while IFS=$'\t' read -r disk serial partition mount; do
        [[ -n $mount && $mount != *:* && $mount != *\\* && -d $mount && -w $mount ]] || continue
        [[ $mount != /boot && $mount != /boot/* && $mount != /home && $mount != /var && $mount != /usr ]] || continue
        if [[ -n $scratch && $mount != "$scratch" && $mount != "${scratch%/}/"* ]]; then continue; fi
        if grep -Fxq -- "$disk" <<< "$roots"; then continue; fi
        controller=${disk%n*}
        if [[ ${controllers[$controller]:-} || ( $serial != - && ${serials[$serial]:-} ) ]]; then continue; fi
        mounted=$(findmnt -n -o SOURCE --mountpoint "$mount") || continue
        [[ ${mounted%%\[*} == "$partition" ]] || continue
        options=$(findmnt -n -o OPTIONS --mountpoint "$mount") || continue
        [[ ,$options, == *,rw,* ]] || continue
        space=$(df -PB1 -- "$mount" | awk 'NR==2 {print $4}') || continue
        [[ $space =~ ^[0-9]+$ ]] && (( space >= 2147483648 )) || continue
        controllers[$controller]=1
        if [[ $serial != - ]]; then serials[$serial]=1; fi
        nvme_mounts+=("$disk"$'\t'"$partition"$'\t'"$mount")
    done <<< "$candidates"
    if [[ -z $scratch ]]; then
        add_raw_nvme_targets "$roots" || return 1
    fi
    (( ${#nvme_mounts[@]} > 0 ))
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

# 프로필에 쓰기 작업(rw=write·randwrite·rw·randrw·trim…)이 하나도 없으면 읽기 전용 프로필 (예: readonly)
fio_profile_read_only() {
    local profile
    profile=$(fio_profile_file) || return 1
    [[ -r $profile ]] || return 1
    grep -Eq '^(rw|readwrite)=' "$profile" || return 1
    ! grep -Eq '^(rw|readwrite)=(write|randwrite|rw|readwrite|randrw|trim|randtrim|trimwrite)[[:space:]]*$' "$profile"
}

# 이 fio가 지원하는 비동기 엔진 중 가장 빠른 것
fio_best_engine() {
    local engines engine
    engines=$("${fio_bin:-fio}" --enghelp 2>/dev/null) || engines=
    for engine in io_uring libaio; do
        if grep -Eq "^[[:space:]]*$engine[[:space:]]*$" <<< "$engines"; then
            printf '%s\n' "$engine"
            return 0
        fi
    done
    printf 'psync\n'
}

# 작업 파일 크기: 빈 공간의 20%, 최대 64GiB, 최소 1GiB (MiB 단위)
fio_target_size() {
    local directory=$1 free_mib size
    free_mib=$(df -PBM -- "$directory" | awk 'NR==2 {sub(/M$/, "", $4); print $4}') || free_mib=0
    [[ $free_mib =~ ^[0-9]+$ ]] || free_mib=0
    size=$(( free_mib / 5 ))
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
    local jobfile=$1 target disk partition mount work mounted profile engine line kind name
    local global= body= phase_count=0 runtime first index job_body target_size
    local -a target_names=() target_files=() target_modes=() sec_kinds=() sec_names=() sec_bodies=()
    profile=$(fio_profile_file) || return
    if [[ ! -r $profile ]]; then
        printf 'fio 프로필을 찾지 못했습니다. %s\n' "$profile" >&2
        return 1
    fi
    for target in "${nvme_mounts[@]}"; do
        IFS=$'\t' read -r disk partition mount <<< "$target"
        if [[ $mount == - ]]; then
            [[ -b $disk ]] || return 1
            target_names+=("${disk##*/}"); target_files+=("$disk"); target_modes+=(ro)
            printf 'NVMe 부하 대상 %s · 읽기 전용\n' "$disk" >&2
            continue
        fi
        if [[ $partition == root:* ]]; then
            mount=$(root_nvme_scratch_base "${partition#root:}") || return 1
            if ! work=$(mktemp -d -- "${mount%/}/.sw-inspect-fio.XXXXXXXX"); then
                [[ $mount == /tmp ]] && root_nvme_scratch_ready "${partition#root:}" / || return 1
                mount=/
                work=$(mktemp -d -- /.sw-inspect-fio.XXXXXXXX) || return 1
            fi
        else
            mounted=$(findmnt -n -o SOURCE --mountpoint "$mount") || return
            [[ ${mounted%%\[*} == "$partition" ]] || return 1
            work=$(mktemp -d -- "$mount/sw-inspect-fio.XXXXXXXX") || return
        fi
        scratch_runs+=("$work")
        target_names+=("${disk##*/}"); target_files+=("$work/benchmark"); target_modes+=(rw)
        printf 'NVMe 부하 대상 %s · %s\n' "$disk" "$mount" >&2
    done
    # 프로필 읽기: [@이름] 새 단계, [+이름] 앞 단계와 동시
    kind=
    while IFS= read -r line || [[ -n $line ]]; do
        line=${line%$'\r'}
        if [[ $line =~ ^\[([@+])([A-Za-z0-9_.-]+)\][[:space:]]*$ ]]; then
            if [[ -n $kind ]]; then sec_bodies+=("$body"); fi
            kind=${BASH_REMATCH[1]} name=${BASH_REMATCH[2]} body=
            if [[ $kind == @ ]]; then phase_count=$(( phase_count + 1 )); fi
            if [[ $kind == + && $phase_count == 0 ]]; then phase_count=1; fi
            sec_kinds+=("$kind"); sec_names+=("$name")
        elif [[ -n $kind ]]; then
            [[ $line =~ ^[[:space:]]*([;#].*)?$ ]] || body+=$line$'\n'
        elif [[ ! $line =~ ^[[:space:]]*[\;#] ]]; then
            global+=$line$'\n'
        fi
    done < "$profile"
    if [[ -n $kind ]]; then sec_bodies+=("$body"); fi
    if (( ! ${#sec_names[@]} )); then
        printf 'fio 프로필에 [@이름] 작업이 없습니다. %s\n' "$profile" >&2
        return 1
    fi
    runtime=$(( burn_seconds / phase_count ))
    (( runtime >= 1 )) || runtime=1
    engine=$(fio_best_engine)
    local wants_size=0
    if grep -q '^size={TARGET_SIZE}' <<< "$global"; then
        wants_size=1
        global=$(sed '/^size={TARGET_SIZE}/d' <<< "$global")$'\n'
    fi
    global=${global//\{IOENGINE\}/$engine}
    global=${global//\{RUNTIME\}/$runtime}
    if [[ $engine != io_uring ]]; then
        global=$(sed -E '/^(sqthread_poll|hipri)=/d' <<< "$global")$'\n'
    fi
    printf '; 프로필 %s · 엔진 %s · 단계 %s개 x %s초\n%s' "$profile" "$engine" "$phase_count" "$runtime" "$global" > "$jobfile" || return
    printf 'NVMe fio 프로필 %s · 엔진 %s · 단계 %s개 x %s초\n' "${profile##*/}" "$engine" "$phase_count" "$runtime" >&2
    for index in "${!sec_names[@]}"; do
        first=1
        for target in "${!target_names[@]}"; do
            job_body=${sec_bodies[index]}
            if [[ ${target_modes[target]} == ro ]]; then
                job_body=$(fio_read_only_body <<< "$job_body") || return 1
                job_body+=$'\nallow_file_create=0\n'
                target_size=100%
            else
                target_size=$(fio_target_size "${target_files[target]%/*}")
            fi
            job_body=${job_body//\{TARGET_SIZE\}/$target_size}
            job_body=${job_body//\{RUNTIME\}/$runtime}
            {
                printf '\n[%s:%s]\n' "${target_names[target]}" "${sec_names[index]}"
                if (( index > 0 && first )) && [[ ${sec_kinds[index]} == @ ]]; then printf 'stonewall\n'; fi
                if [[ ${target_modes[target]} == ro ]]; then
                    printf 'size=100%%\n'
                elif (( wants_size )); then
                    printf 'size=%s\n' "$target_size"
                fi
                printf '%s' "$job_body"
                printf 'filename=%s\n' "${target_files[target]}"
            } >> "$jobfile" || return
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
