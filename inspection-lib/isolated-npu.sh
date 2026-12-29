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

_isolated_tt_install() (
    local root=$isolated_work/root wrapper=$isolated_work/bin/tt-burnin loader libs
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
    # Launch outside chroot for device access; do not use pip's chroot-only shebang.
    libs=$root/usr/lib/x86_64-linux-gnu
    loader=$libs/ld-linux-x86-64.so.2
    [[ -x $loader && $(realpath -e -- "$loader") == "$root/"* && $(realpath -e -- "$root/usr/bin/python3") == "$root/"* ]] || return 2
    printf '#!/bin/bash\nexec /usr/bin/env -u LD_PRELOAD -u LD_AUDIT -u LD_LIBRARY_PATH PYTHONHOME=%q PYTHONPATH=%q %q --library-path %q %q -s %q "$@"\n' \
        "$root/usr" "$root$runtime" "$loader" "$libs" "$root/usr/bin/python3" "$root$runtime/bin/tt-burnin" > "$wrapper.new" || return
    chmod 755 -- "$wrapper.new" && timeout -k 5 30 "$wrapper.new" --version && mv -fT -- "$wrapper.new" "$wrapper"
)

_isolated_rngd_install() {
    local root=$isolated_work/root
    isolated_install_packages ca-certificates build-essential libclang-dev gcc-aarch64-linux-gnu \
        libc6-dev-arm64-cross git curl pkg-config libssl-dev xz-utils || return
    provision_rngd_burn "$1" "$root/setup-rngd-burn.log" "$root" || {
        printf 'RNGD 격리 빌드 실패 (PID·마운트 네임스페이스 필요) · %s/setup-rngd-burn.log\n' "$root" >&2
        return 2
    }
    rngd_burn_ready || { printf '격리 RNGD 빌드 결과가 누락됐습니다.\n' >&2; return 2; }
    : > "$rngd_tool_dir/.ready"
}

_isolated_rngd_prepare() {
    local cached path=/rngd-tools-$rngd_build_revision-$furiosa_opt_revision
    if [[ -n ${rngd_tool_dir:-} || -n ${run_dir:-} ]] && rngd_burn_ready; then
        rngd_tool_dir=${rngd_tool_dir:-$run_dir/rngd-tools}
        return 0
    fi
    if cached=$(rngd_cached_build); then
        rngd_tool_dir=$cached/rngd-tools
        return 0
    fi
    _npu_root_ready || return
    rngd_tool_dir=$isolated_work/root$path
    if [[ -f $rngd_tool_dir/.ready ]] && rngd_burn_ready; then return 0; fi
    isolated_with_exclusive _isolated_rngd_install "$path" || { rngd_tool_dir=; return 2; }
}

ensure_isolated_npu() {
    local tool
    case ${1:-} in
        tenstorrent)
            if tool=$(tt_burnin_executable) && timeout -k 5 30 "$tool" --version >/dev/null 2>&1; then return 0; fi
            if tool=$(command -v tt-burnin) && timeout -k 5 30 "$tool" --version >/dev/null 2>&1; then
                isolated_tt_burnin=$tool
                return 0
            fi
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