select_nvme_burn_mounts() {
    local inventory candidates disk serial partition mount controller root_device roots mounted options space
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
        candidates=$(jq -r '
            .blockdevices[] | select(.type=="disk" and (.path|test("^/dev/nvme[0-9]+n[0-9]+$")))
            | [.path, (.serial | if .==null or .=="" then "-" else . end)] | @tsv' <<< "$inventory") || return 1
        while IFS=$'\t' read -r disk serial; do
            [[ -n $disk ]] || continue
            if grep -Fxq -- "$disk" <<< "$roots"; then continue; fi
            controller=${disk%n*}
            if [[ ${controllers[$controller]:-} || ( $serial != - && ${serials[$serial]:-} ) ]]; then continue; fi
            controllers[$controller]=1
            if [[ $serial != - ]]; then serials[$serial]=1; fi
            nvme_mounts+=("$disk"$'\t-\t-')
        done <<< "$candidates"
    fi
    (( ${#nvme_mounts[@]} > 0 ))
}

write_nvme_burn_jobs() {
    local jobfile=$1 target disk partition mount work mounted
    printf '[global]\nsize=1G\ndirect=1\nbs=128k\niodepth=1\ntime_based=1\nruntime=%s\n' "$burn_seconds" > "$jobfile" || return
    for target in "${nvme_mounts[@]}"; do
        IFS=$'\t' read -r disk partition mount <<< "$target"
        if [[ $mount == - ]]; then
            [[ -b $disk ]] || return 1
            printf '\n[%s]\nrw=randread\nallow_file_create=0\nfilename=%s\n' "${disk##*/}" "$disk" >> "$jobfile" || return
            printf 'NVMe 부하 대상 %s · 읽기 전용\n' "$disk" >&2
            continue
        fi
        mounted=$(findmnt -n -o SOURCE --mountpoint "$mount") || return
        [[ ${mounted%%\[*} == "$partition" ]] || return 1
        work=$(mktemp -d -- "$mount/sw-inspect-fio.XXXXXXXX") || return
        scratch_runs+=("$work")
        printf '\n[%s]\nrw=randrw\nfilename=%s/benchmark\n' "${disk##*/}" "$work" >> "$jobfile" || return
        printf 'NVMe 부하 대상 %s · %s\n' "$disk" "$mount" >&2
    done
}

nvme_burn_view() {
    jq -er --argjson count "${#nvme_mounts[@]}" '.jobs | select(length==$count and all(.error==0)) |
        "NVMe | 부하 유형 | 읽기 MiB/s | 쓰기 MiB/s",
        (.[] | [.jobname, (.["job options"].rw // "-"), (.read.bw_bytes / 1048576),
            (.write.bw_bytes / 1048576)] | map(tostring) | join(" | "))'
}
