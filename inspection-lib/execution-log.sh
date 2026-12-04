# Keep redirected stdout available to callers and render terminal output as plain lines.
source "$(dirname -- "${BASH_SOURCE[0]}")/storage.sh"
source "$(dirname -- "${BASH_SOURCE[0]}")/text-log.sh"

log_redirected_stdout() {
    local log_file=$1 mirror_fd mirror_pid rc=0
    exec {mirror_fd}> >(cat)
    mirror_pid=$!
    tee --output-error=warn -- "/dev/fd/$mirror_fd" |
        format_report_log | as_manycore_operator tee -a -- "$log_file" >/dev/null || rc=$?
    exec {mirror_fd}>&-
    wait "$mirror_pid" || return
    return "$rc"
}

run_with_execution_log() {
    local script base log_dir log_file dir stamp
    local out_fd err_fd out_pid err_pid rc=0
    script=$(realpath -- "$1") || return
    shift
    manycore_storage_paths || return
    if [[ ${MANYCORE_LOGGED_SCRIPT:-} == "$script" ]]; then
        unset MANYCORE_LOGGED_SCRIPT
        return 0
    fi

    base=${script##*/}; base=${base%.sh}
    log_dir=${MANYCORE_LOG_DIR:-"$manycore_logs_dir"}
    for dir in "$log_dir" "$log_dir/$base"; do
        if ! ensure_manycore_output_dir "$dir"; then
            printf '실행 로그 폴더를 만들 수 없습니다. %s\n' "$dir" >&2
            return 0
        fi
    done
    stamp=$(date +%Y%m%d_%H%M%S)
    if ! log_file=$(as_manycore_operator mktemp -- "$log_dir/$base/${stamp}_XXXXXXXX.log"); then
        printf '실행 로그를 만들 수 없습니다. %s\n' "$log_dir/$base" >&2
        return 0
    fi
    printf '[%s] START %s\n' "$(date --iso-8601=seconds)" "$base" | as_manycore_operator tee -a -- "$log_file" >/dev/null
    printf '실행 로그 파일 %s\n' "$log_file" >&2
    if [[ -t 1 ]]; then
        exec {out_fd}> >(format_report_log | as_manycore_operator tee -a -- "$log_file")
    else
        exec {out_fd}> >(log_redirected_stdout "$log_file")
    fi
    out_pid=$!
    exec {err_fd}> >(format_report_log | as_manycore_operator tee -a -- "$log_file" >&2)
    err_pid=$!
    MANYCORE_LOGGED_SCRIPT="$script" bash "$script" "$@" >&"$out_fd" 2>&"$err_fd" || rc=$?
    exec {out_fd}>&- {err_fd}>&-
    wait "$err_pid" || :
    wait "$out_pid" || :
    printf '\n[%s] EXIT %s\n' "$(date --iso-8601=seconds)" "$rc" | as_manycore_operator tee -a -- "$log_file" >/dev/null
    exit "$rc"
}
