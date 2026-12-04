manycore_storage_paths() {
    local account_home=${HOME:-} login
    manycore_operator= manycore_operator_uid= manycore_operator_gid=
    if (( EUID == 0 )) && [[ -n ${SUDO_USER:-} && $SUDO_USER != root ]]; then
        login=$(getent passwd "$SUDO_USER") || return
        IFS=: read -r manycore_operator _ manycore_operator_uid manycore_operator_gid _ account_home _ <<< "$login"
        [[ $manycore_operator_uid =~ ^[1-9][0-9]*$ && $manycore_operator_gid =~ ^[0-9]+$ ]] || return 1
    fi
    if [[ -z ${MANYCORE_STORAGE_ROOT:-} ]]; then
        if [[ -z $account_home ]]; then
            login=$(getent passwd "$EUID") || return
            IFS=: read -r _ _ _ _ _ account_home _ <<< "$login"
        fi
        [[ $account_home == /* ]] || return 1
    fi
    manycore_storage_root=$(realpath -m -- "${MANYCORE_STORAGE_ROOT:-"$account_home/manycore-sw-inspection"}") || return
    manycore_build_dir="$manycore_storage_root/build"
    manycore_result_dir="$manycore_storage_root/result"
    manycore_logs_dir="$manycore_storage_root/logs"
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
