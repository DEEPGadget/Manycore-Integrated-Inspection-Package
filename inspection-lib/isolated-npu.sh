#!/usr/bin/env bash
# Source alongside isolated-tools, the runtime adapters and setup/build-rngd-burn.sh.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    exec bash "$(dirname -- "$0")/../run-inspection.sh" install burnin "$@"
fi

_npu_root_ready() {
    local os release arch family
    if [[ ${isolated_work:-} != /* || ! -d $isolated_work/root || -L $isolated_work/root ]] ||
        ! declare -F isolated_install_packages >/dev/null || ! declare -F isolated_with_exclusive >/dev/null; then
        printf 'NPU 버닝 도구 설치 전에 격리 루트를 준비하세요.\n' >&2
        return 2
    fi
    read -r os release arch family < <(platform_detect isolated) || return 2
    case $os:$arch:$family in
        ubuntu:x86_64:apt) return 0 ;;
        *) printf 'NPU 버닝 도구 격리 설치는 Ubuntu x86_64만 지원합니다: %s %s %s\n' "$os" "$release" "$arch" >&2; return 2 ;;
    esac
}

_isolated_tt_wrapper() {
    local root=$isolated_work/root runtime=/tt-runtime-$tt_burnin_revision loader libs
    [[ -f $root$runtime/bin/tt-burnin && $(realpath -e -- "$root$runtime/bin/tt-burnin") == "$root$runtime/"* ]] || return 1
    # Launch outside chroot for device access; do not use pip's chroot-only shebang.
    libs=$root/usr/lib/x86_64-linux-gnu
    loader=$libs/ld-linux-x86-64.so.2
    [[ -x $loader && $(realpath -e -- "$loader") == "$root/"* && $(realpath -e -- "$root/usr/bin/python3") == "$root/"* ]] || return 2
    printf '#!/bin/bash\nexec /usr/bin/env -u LD_PRELOAD -u LD_AUDIT -u LD_LIBRARY_PATH PYTHONHOME=%q PYTHONPATH=%q %q --library-path %q %q -s %q "$@"\n' \
        "$root/usr" "$root$runtime" "$loader" "$libs" "$root/usr/bin/python3" "$root$runtime/bin/tt-burnin"
}

_tt_version_ready() {
    local version
    version=$(timeout -k 5 30 "$1" --version 2>&1) && [[ -n $version ]]
}

_isolated_tt_install() (
    local root=$isolated_work/root wrapper=$isolated_work/bin/tt-burnin
    local runtime=/tt-runtime-$tt_burnin_revision
    isolated_install_packages ca-certificates git python3 python3-venv || return
    timeout -k 10 1800 chroot "$root" /usr/bin/env -i HOME=/root PATH=/usr/bin:/bin GIT_TERMINAL_PROMPT=0 \
        bash -euo pipefail -c '
            src=$(mktemp -d /tmp/tt-burnin.XXXXXXXX)
            trap "rm -rf -- $src" EXIT
            git init "$src/repo"
            git -C "$src/repo" fetch --depth=1 https://github.com/tenstorrent/tt-burnin.git "$1"
            git -C "$src/repo" checkout --detach FETCH_HEAD
            [[ $(git -C "$src/repo" rev-parse HEAD) == "$1" ]]
            python3 -m venv /tt-venv
            /tt-venv/bin/python -m pip --disable-pip-version-check install --target "$src/runtime" "$src/repo"
            test -f "$src/runtime/bin/tt-burnin"
            if [[ -d $2 ]]; then mv -T "$2" "$src/previous"; fi
            mv -T "$src/runtime" "$2"
        ' bash "$tt_burnin_revision" "$runtime" || return
    local tmp
    tmp=$(mktemp -- "$wrapper.XXXXXXXX") || return
    trap 'rm -f -- "$tmp"' EXIT
    _isolated_tt_wrapper > "$tmp" && chmod 755 -- "$tmp" && _tt_version_ready "$tmp" && mv -fT -- "$tmp" "$wrapper"
)

_isolated_rngd_ready() {
    local file
    for file in "$rngd_tool_dir/rngd-burn/"{burn.sh,target/npu/release/npu_burn}; do
        [[ -f $file && $(realpath -e -- "$file") == "$rngd_tool_dir/"* ]] || return 1
    done
    rngd_burn_ready
}

_isolated_rngd_install() {
    local root=$isolated_work/root
    isolated_dir "$rngd_tool_dir" install || return
    rm -f -- "$rngd_tool_dir/.ready" || return
    isolated_install_packages ca-certificates build-essential libclang-dev gcc-aarch64-linux-gnu \
        libc6-dev-arm64-cross git curl pkg-config libssl-dev xz-utils || return
    provision_rngd_burn "$1" "$root/setup-rngd-burn.log" "$root" || {
        printf 'RNGD 격리 빌드 실패 (PID·마운트 네임스페이스 필요) · %s/setup-rngd-burn.log\n' "$root" >&2
        return 2
    }
    _isolated_rngd_ready || { printf '격리 RNGD 빌드 결과가 누락됐습니다.\n' >&2; return 2; }
    : > "$rngd_tool_dir/.ready"
}

_isolated_rngd_path() {
    printf '/rngd-tools-%s-%s\n' "$rngd_build_revision" "$furiosa_opt_revision"
}

existing_rngd_tool_dir() {
    local cached rngd_tool_dir=${rngd_tool_dir:-}
    if [[ $rngd_tool_dir != "${isolated_work:-}/root/"* && ( -n $rngd_tool_dir || -n ${run_dir:-} ) ]] && rngd_burn_ready; then
        printf '%s\n' "${rngd_tool_dir:-$run_dir/rngd-tools}"
    elif cached=$(rngd_cached_build); then
        printf '%s/rngd-tools\n' "$cached"
    else
        isolated_cache_available || return 1
        rngd_tool_dir=$isolated_work/root$(_isolated_rngd_path)
        isolated_safe "$rngd_tool_dir" && [[ -f $rngd_tool_dir/.ready ]] &&
            isolated_safe "$rngd_tool_dir/.ready" && _isolated_rngd_ready || return 1
        printf '%s\n' "$rngd_tool_dir"
    fi
}

_isolated_rngd_prepare() {
    if rngd_tool_dir=$(existing_rngd_tool_dir); then return 0; fi
    _npu_root_ready || return
    local path
    path=$(_isolated_rngd_path)
    rngd_tool_dir=$isolated_work/root$path
    isolated_with_exclusive _isolated_rngd_install "$path" || { rngd_tool_dir=; return 2; }
}

existing_tt_executable() {
    local tool expected previous=
    for tool in "$(tt_burnin_executable)" "$(command -v tt-burnin)"; do
        [[ $tool != "$previous" && -f $tool && -x $tool ]] || continue
        previous=$tool
        if [[ -n ${isolated_work:-} && $tool == "$isolated_work/bin/tt-burnin" ]]; then
            isolated_cache_available && isolated_safe "$tool" || continue
            expected=$(_isolated_tt_wrapper) && [[ $(<"$tool") == "$expected" ]] || continue
        fi
        _tt_version_ready "$tool" || continue
        printf '%s\n' "$tool"
        return 0
    done
    return 1
}

ensure_isolated_npu() {
    case ${1:-} in
        tenstorrent)
            if isolated_tt_burnin=$(existing_tt_executable); then return 0; fi
            _npu_root_ready || return
            isolated_with_exclusive _isolated_tt_install || { printf 'TT-Burnin 격리 설치 또는 버전 확인 실패\n' >&2; return 2; }
            isolated_tt_burnin=$isolated_work/bin/tt-burnin ;;
        furiosa-rngd)
            if [[ ! -d $manycore_build_dir || -n ${rngd_build_lock:-} ]]; then
                _isolated_rngd_prepare
                return
            fi
            # Validation takes this lock again for the workload.
            local rngd_build_lock rc=0
            if lock_rngd_build; then
                _isolated_rngd_prepare || rc=$?
            else
                printf '다른 프로세스가 RNGD 빌드 또는 버닝을 진행 중입니다.\n' >&2
                rc=2
            fi
            if [[ -n ${rngd_build_lock:-} ]]; then exec {rngd_build_lock}<&-; fi
            return "$rc" ;;
        *) printf '지원하지 않는 NPU 버닝 대상: %s\n' "${1:-}" >&2; return 2 ;;
    esac
}
