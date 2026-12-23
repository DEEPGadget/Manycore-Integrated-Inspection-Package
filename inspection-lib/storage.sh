manycore_storage_paths() {
    local storage_root=${MANYCORE_STORAGE_ROOT:-} login
    manycore_operator= manycore_operator_uid= manycore_operator_gid=
    if (( EUID == 0 )) && [[ -n ${SUDO_USER:-} && $SUDO_USER != root ]]; then
        login=$(getent passwd "$SUDO_USER") || return
        IFS=: read -r manycore_operator _ manycore_operator_uid manycore_operator_gid _ _ _ <<< "$login"
        [[ $manycore_operator_uid =~ ^[1-9][0-9]*$ && $manycore_operator_gid =~ ^[0-9]+$ ]] || return 1
    fi
    if [[ -z $storage_root ]]; then
        storage_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P) || return
    fi
    manycore_storage_root=$(realpath -m -- "$storage_root") || return
    manycore_build_dir="$manycore_storage_root/build"
    manycore_result_dir="$manycore_storage_root/result"
    manycore_logs_dir="$manycore_storage_root/logs"
    # 실행 중 임시 파일을 한곳에 모으는 숨김 폴더 (repo 안). 실행이 끝나면 통째로 지운다.
    manycore_tmp_dir="$manycore_storage_root/.tmp"
}

as_manycore_operator() {
    if [[ -n ${manycore_operator:-} ]]; then
        runuser -u "$manycore_operator" -- "$@"
    else
        "$@"
    fi
}

ensure_manycore_output_dir() {
    local path=$1
    [[ ! -L $path ]] || return 1
    [[ -d $path ]] && return 0
    as_manycore_operator mkdir -p -- "$path"
}

# mktemp deliberately creates 0600; change only the newly created log, as its owner.
make_manycore_log_file() {
    local file
    file=$(as_manycore_operator mktemp -- "$1") || return
    if ! as_manycore_operator chmod 0664 -- "$file"; then
        as_manycore_operator rm -f -- "$file" || :
        return 1
    fi
    printf '%s\n' "$file"
}

# Do not change run state, archives, directories, symlinks or external hard links.
set_manycore_log_modes() {
    local directory=$1 group=${2:-}
    local -a set_group=()
    if [[ -n $group ]]; then set_group=(-execdir chgrp --no-dereference -- "$group" '{}' +); fi
    find -P "$directory" -xdev \
        \( -type d -name '.*' -prune \) -o \
        \( -type f ! -name '.*' -links 1 \
            \( -name '*.log' -o -name '*.log.gz' -o -name '*.stdout' -o -name '*.stderr' \) \
            "${set_group[@]}" -execdir chmod 0664 -- '{}' + \)
}

own_manycore_artifact() {
    if [[ -n ${manycore_operator:-} ]]; then
        chown --no-dereference -- "$manycore_operator_uid:$manycore_operator_gid" "$@"
    fi
}

ensure_manycore_dir() {
    local path=$1
    [[ -d $path ]] && return 0
    mkdir -p -- "$path" || return
    if (( EUID == 0 )) && [[ ${SUDO_GID:-} =~ ^[0-9]+$ ]]; then
        chgrp -- "$SUDO_GID" "$path" && chmod 2770 -- "$path"
    fi
}
