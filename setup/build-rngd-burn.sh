#!/usr/bin/env bash
# Build the pinned RNGD workload during setup.
furiosa_opt_revision=96cfc0681d1f88758e2cdac05267943eddb4e01c

provision_rngd_burn() {
    local tools=${rngd_tool_dir:-"$run_dir/rngd-tools"} raw="$run_dir/raw/setup-rngd-burn.log" rc=0
    mkdir -p -- "$tools/home"
    run_command_live 7200 "$raw" "$tools/setup.stderr" env GIT_TERMINAL_PROMPT=0 "HOME=$tools/home" \
        "CARGO_HOME=$tools/home/.cargo" "RUSTUP_HOME=$tools/home/.rustup" "PATH=$tools/home/.cargo/bin:$PATH" \
        bash -euo pipefail -c '
            tools=$1
            git clone --depth=1 --branch v0.7.0 https://github.com/furiosa-ai/furiosa-opt.git "$tools/furiosa-opt"
            [[ $(git -C "$tools/furiosa-opt" rev-parse HEAD) == "$2" ]]
            git init "$tools/rngd-burn"
            git -C "$tools/rngd-burn" fetch --depth=1 https://github.com/DEEPGadget/rngd-burn.git "$3"
            git -C "$tools/rngd-burn" checkout --detach FETCH_HEAD
            [[ $(git -C "$tools/rngd-burn" rev-parse HEAD) == "$3" ]]
            cd -- "$tools/rngd-burn"
            # The latest cargo-binstall may require a newer rustc than the pinned nightly.
            if [[ ! -x $CARGO_HOME/bin/cargo-binstall ]]; then
                asset="$tools/cargo-binstall.tgz"
                curl --proto "=https" -fsSL --retry 3 \
                    https://github.com/cargo-bins/cargo-binstall/releases/download/v1.27.0/cargo-binstall-x86_64-unknown-linux-musl.tgz \
                    -o "$asset"
                printf "%s  %s\n" b2e4b70fcddc5bd6fd90c5cf8dc17b4cf0ea54a3db16c65ee0307f42c9bd3187 "$asset" | sha256sum -c -
                mkdir -p -- "$CARGO_HOME/bin"
                tar -xOzf "$asset" cargo-binstall > "$CARGO_HOME/bin/cargo-binstall"
                chmod 755 -- "$CARGO_HOME/bin/cargo-binstall"
                rm -f -- "$asset"
            fi
            "$CARGO_HOME/bin/cargo-binstall" -V
            bash ./setup-furiosa-opt.sh --no-verify --repo-dir "$tools/furiosa-opt"
            export PATH="$HOME/.local/furiosa-opt-0.7/bin:$HOME/.cargo/bin:$PATH"
            CARGO_TARGET_DIR=target/npu cargo furiosa-opt build --bin npu_burn --release
            test -x target/npu/release/npu_burn
        ' bash "$tools" "$furiosa_opt_revision" "$rngd_build_revision" || rc=$?
    cat "$tools/setup.stderr" >> "$raw"
    return "$rc"
}

[[ ${BASH_SOURCE[0]} == "$0" ]] || return 0

set -euo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source "$script_dir/../inspection-lib/execution-log.sh"
run_with_execution_log "${BASH_SOURCE[0]}" "$@"
source "$script_dir/../inspection-lib/results.sh"
source "$script_dir/../inspection-lib/rngd-burn.sh"
umask 027

if [[ ${1:-} == -h || ${1:-} == --help ]]; then
    printf 'Usage: bash setup/build-rngd-burn.sh\nBuilds and caches rngd-burn for the current user without starting a workload.\n'
    exit 0
fi
if (( $# )); then
    printf '알 수 없는 옵션: %s\n' "$1" >&2
    exit 2
fi

cache=$(rngd_cache_path)
ensure_manycore_dir "$manycore_storage_root"
ensure_manycore_dir "$manycore_build_dir"
mkdir -p -- "$cache"
exec {cache_lock}>> "$cache/build.lock"
flock -x "$cache_lock"

if ! run_dir=$(rngd_cached_build); then
    printf 'RNGD 버닝 도구를 빌드합니다.\n'
    if (( EUID != 0 )); then
        for package in build-essential libclang-dev gcc-aarch64-linux-gnu git curl; do
            if [[ $(dpkg-query -W -f='${Status}' "$package" 2>/dev/null || :) != 'install ok installed' ]]; then
                sudo -v
                break
            fi
        done
    fi
    run_dir=$(mktemp -d -- "$cache/build.XXXXXXXX")
    mkdir -- "$run_dir/raw"
    if ! provision_rngd_burn; then
        printf 'RNGD 빌드 실패 · %s/raw/setup-rngd-burn.log\n' "$run_dir" >&2
        exit 2
    fi
    printf '%s\n' "${run_dir##*/}" > "$cache/prepared-build"
fi
printf 'RNGD 버닝 도구 준비 완료 · %s\n' "$run_dir/rngd-tools/rngd-burn"
