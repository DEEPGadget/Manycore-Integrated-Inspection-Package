#!/usr/bin/env bash
# Standalone or sourced by run-inspection.sh.
_config_usage() {
    printf '%s\n' 'Usage: config.sh show|diff|apply|restore [updates|grub|persistence|all]' \
        'updates: APT Periodic; grub: update-grub drop-in; persistence: NVIDIA runtime only' \
        'apply/restore: root required; exit 3 means manual reboot, 2 means error.'
}

# Never replace an unfamiliar file. For managed drop-ins the only writable
# baseline is absence. Existing identical files remain administrator-owned.
_config_publish() (
    local tmp
    tmp=$(mktemp -- "$1.tmp.XXXXXXXX") || return 1
    trap 'rm -f -- "$tmp"' EXIT
    printf '%s\n' "$2" > "$tmp" && chmod "$3" "$tmp" && ln -T -- "$tmp" "$1"
)

_config_file_state() {
    [[ ! -L $1 && ! -L ${1%/*} ]] || return 1
    if [[ ! -e $1 ]]; then printf 'absent'; return; fi
    [[ -f $1 ]] && cmp -s -- "$1" <(printf '%s\n' "$2") || return 1
    printf 'matched'
}

_config_dropin() {
    local path template current periodic cmdline pending=0 token iommu=0 aspm=0
    if [[ $key == updates ]]; then
        path=/etc/apt/apt.conf.d/99-disable-auto-upgrades
        if ! command -v apt-config >/dev/null; then
            [[ ! -e $snapshot && ! -d /etc/apt/apt.conf.d ]] || return 1
            printf 'updates: APT 미사용\n'; return
        fi
        [[ -d ${path%/*} ]] || return 1
        template=$(_config_updates_template) || return 1
    else
        path=/etc/default/grub.d/99-manycore-inspection.cfg
        command -v update-grub >/dev/null || { printf 'update-grub 필요 (grubby 전체 변경 미지원)\n' >&2; return 1; }
        template=$(_config_grub_template) || return 1
        read -r cmdline < /proc/cmdline || return 1
        local -a args
        read -ra args <<< "$cmdline"
        for token in "${args[@]}"; do
            case $token in
                iommu=pt) iommu=$((iommu+1)) ;;
                pcie_aspm=off) aspm=$((aspm+1)) ;;
                iommu=*|pcie_aspm=*) pending=1 ;;
            esac
        done
        (( iommu == 1 && aspm == 1 )) || pending=1
    fi
    current=$(_config_file_state "$path" "$template") || { printf '관리 대상과 다른 파일: %s\n' "$path" >&2; return 1; }
    if [[ -e $snapshot ]]; then
        [[ $(_config_file_state "$snapshot" absent) == matched ]] || return 1
    fi
    if [[ $phase == check ]]; then
        printf '%s: %s=%s\n' "$key" "$path" "$current"
        if [[ $key == updates ]]; then
            periodic=$(apt-config shell PERIODIC APT::Periodic::Enable) || return 1
            printf 'APT::Periodic::Enable: %s\n' "${periodic:-unset}"
        else
            printf 'iommu=pt pcie_aspm=off: runtime_mismatch=%s\n' "$pending"
        fi
        if [[ $action == diff && $current == absent ]]; then printf '+ %s\n' "$template"; fi
        return 0
    fi
    if [[ $action == restore ]]; then
        [[ -e $snapshot ]] || { printf '%s: 복원할 변경 없음\n' "$key"; return; }
        if [[ $current == matched ]]; then unlink "$path" || return 1; fi
        if [[ $key == grub ]]; then
            update-grub || return 1
            if [[ -e $state/grub.pending ]]; then unlink "$state/grub.pending" || return 1; fi
            reboot_needed=1
        fi
        unlink "$snapshot" || return 1
        return 0
    fi
    if [[ $current == absent ]]; then
        [[ -e $snapshot ]] || _config_publish "$snapshot" absent 0600 || return 1
        [[ -d ${path%/*} ]] || mkdir -m 0755 -- "${path%/*}" || return 1
        if [[ $key == grub && ! -e $state/grub.pending ]]; then
            _config_publish "$state/grub.pending" pending 0600 || return 1
        fi
        _config_publish "$path" "$template" 0644 || return 1
    fi
    if [[ $key == grub ]]; then
        if [[ -e $state/grub.pending ]]; then
            update-grub && unlink "$state/grub.pending" || return 1
        fi
        reboot_needed=$pending
    else
        periodic=$(apt-config shell PERIODIC APT::Periodic::Enable) || return 1
        [[ ${periodic%;} == "PERIODIC='0'" ]] || return 1
    fi
}

_config_gpu_modes() {
    timeout -k 5 30 nvidia-smi --query-gpu=uuid,persistence_mode --format=csv,noheader,nounits |
        awk -F ',[[:space:]]*' '
            NF != 2 || $1 !~ /^GPU-[[:xdigit:]-]+$/ || seen[$1]++ || $2 !~ /^(Enabled|Disabled)$/ {exit 1}
            {print $1, $2}
            END {if (!NR) exit 1}' | sort
}

_config_persistence() {
    local modes original uuid mode after
    if ! grep -Fxq nvidia <<< "$devices"; then
        [[ ! -e $snapshot ]] || return 1
        printf 'persistence: NVIDIA 없음\n'; return
    fi
    modes=$(_config_gpu_modes) || return 1
    original=$modes
    if [[ -e $snapshot ]]; then
        original=$(cat -- "$snapshot") || return 1
        # Same UUID set and valid states only; never restore by a mutable index.
        [[ -n $original && ${original//Disabled/Enabled} == "${modes//Disabled/Enabled}" ]] || return 1
        if [[ $action == restore ]]; then
            while read -r uuid mode; do
                [[ $mode == Disabled ]] || grep -Fxq "$uuid Enabled" <<< "$modes" || return 1
            done <<< "$original"
        fi
    fi
    if [[ $phase == check ]]; then
        printf 'persistence (runtime):\n%s\n' "$modes"
        if [[ $action == diff && $modes == *Disabled* ]]; then printf '+ Disabled → Enabled\n'; fi
        return 0
    fi
    if [[ $action == apply ]]; then
        [[ $modes == *Disabled* ]] || return 0
        [[ -e $snapshot ]] || _config_publish "$snapshot" "$original" 0600 || return 1
        while read -r uuid mode; do
            if [[ $mode == Disabled ]]; then
                timeout -k 5 30 nvidia-smi -i "$uuid" -pm 1 || return 1
            fi
        done <<< "$modes"
        after=$(_config_gpu_modes) && [[ $after == "${modes//Disabled/Enabled}" ]] || return 1
    elif [[ -e $snapshot ]]; then
        while read -r uuid mode; do
            if [[ $mode == Disabled ]] && grep -Fxq "$uuid Enabled" <<< "$modes"; then
                timeout -k 5 30 nvidia-smi -i "$uuid" -pm 0 || return 1
            fi
        done <<< "$original"
        after=$(_config_gpu_modes) && [[ $after == "$original" ]] && unlink "$snapshot" || return 1
    fi
}

_config_transaction() (
    set -o pipefail
    local action=$1 target=$2 state=/var/lib/manycore-inspection-config
    local lib devices key snapshot phase lock reboot_needed=0
    local -a keys=(updates grub persistence) phases=(check)
    if [[ $action == apply && $target == all && ${defer_persistence:-0} == 1 ]]; then keys=(updates grub); fi
    [[ $target == all ]] || keys=("$target")
    lib=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P) || return 2
    source "$lib/../setup/apply-system-settings.sh" || return 2
    if [[ $target == all || $target == persistence ]]; then
        if (( $# == 3 )); then devices=$3
        else
            if ! declare -F detect_accelerators >/dev/null; then source "$lib/accelerators.sh" || return 2; fi
            devices=$(detect_accelerators) || return 2
        fi
    fi
    if [[ $action == apply || $action == restore ]]; then
        (( EUID == 0 )) || { printf '관리자 권한이 필요합니다.\n' >&2; return 2; }
        [[ -d $state ]] || mkdir -m 0700 -- "$state" || return 2
        [[ ! -L $state && $(stat -c '%u:%a' "$state") == 0:700 ]] || return 2
        exec {lock}<"$state" && flock -n "$lock" || return 2
        [[ ! -L $state/grub.pending ]] || return 2
        phases+=(write)
    fi
    for phase in "${phases[@]}"; do
        for key in "${keys[@]}"; do
            snapshot=$state/$key
            [[ ! -L $snapshot && ( ! -e $snapshot || -f $snapshot ) ]] || return 2
            if [[ $key == persistence ]]; then _config_persistence
            else _config_dropin
            fi || { printf 'config %s %s: %s 실패 (상태 및 스냅샷 확인)\n' "$action" "$key" "$phase" >&2; return 2; }
        done
    done
    if (( reboot_needed )); then return 3; fi
    return 0
)

_config_run() {
    local rc=0
    config_reboot_reasons=()
    _config_transaction "$@" || rc=$?
    if (( rc == 3 )); then
        config_reboot_reasons+=('GRUB 설정 반영을 위한 수동 재부팅 필요')
        printf '%s\n' "${config_reboot_reasons[*]}" >&2
    fi
    return "$rc"
}

apply_inspection_config() {
    config_reboot_reasons=()
    [[ ${inspection_type:-} == software && ${release_type:-} == new ]] || return 0
    [[ ${accelerators+x} ]] || return 2
    _config_run apply all "$accelerators"
}

config_cli() {
    if (( $# == 0 )); then set -- show; fi
    case ${1-} in
        -h|--help) (( $# == 1 )) || return 2; _config_usage; return ;;
        show|diff|apply|restore) (( $# <= 2 )) || return 2 ;;
        *) _config_usage >&2; return 2 ;;
    esac
    case ${2-all} in updates|grub|persistence|all) ;; *) _config_usage >&2; return 2 ;; esac
    _config_run "$1" "${2-all}"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    config_cli "$@"
fi