#!/usr/bin/env bash
# Build the pinned RNGD workload during setup.
furiosa_opt_revision=96cfc0681d1f88758e2cdac05267943eddb4e01c

provision_rngd_burn() {
    local tools=$1 raw=$2 root=${3:-} rc=0 build_path=$PATH
    local -a prefix=()
    if [[ -n $root ]]; then
        # Rust needs /proc/self/exe. Only mount proc for the private PID/mount namespace.
        [[ $root == /* && $root != / && $tools == "/rngd-tools-$rngd_build_revision-$furiosa_opt_revision" ]] || return 2
        build_path=/usr/sbin:/usr/bin:/sbin:/bin
        prefix=(unshare --pid --fork --kill-child --mount-proc="$root/proc" chroot "$root" /usr/bin/env -i PATH="$build_path")
    fi
    mkdir -p -- "$root$tools/home" || return
    run_command_live 7200 "$raw" "$root$tools/setup.stderr" "${prefix[@]}" env GIT_TERMINAL_PROMPT=0 "HOME=$tools/home" \
        "CARGO_HOME=$tools/home/.cargo" "RUSTUP_HOME=$tools/home/.rustup" "PATH=$tools/home/.cargo/bin:$build_path" \
        bash -euo pipefail -c '
            tools=$1
            checkout() {
                local directory=$1 url=$2 revision=$3 ref=${4:-$3}
                if [[ $(git -C "$directory" rev-parse HEAD 2>/dev/null) != "$revision" ]]; then
                    git init "$directory"
                    git -C "$directory" fetch --depth=1 "$url" "$ref"
                    git -C "$directory" checkout --detach FETCH_HEAD
                fi
                [[ $(git -C "$directory" rev-parse HEAD) == "$revision" ]]
            }
            checkout "$tools/furiosa-opt" https://github.com/furiosa-ai/furiosa-opt.git "$2" \
                refs/tags/v0.7.0:refs/tags/v0.7.0
            checkout "$tools/rngd-burn" https://github.com/DEEPGadget/rngd-burn.git "$3"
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
    cat "$root$tools/setup.stderr" >> "$raw" || return
    return "$rc"
}

provision_shared_rngd_burn() (
    local report=${1:-} cache raw prepared= package
    ensure_manycore_dir "$manycore_storage_root" || return
    ensure_manycore_dir "$manycore_build_dir" || return
    lock_rngd_build || {
        printf '다른 프로세스가 RNGD 빌드 또는 버닝을 진행 중입니다.\n' >&2
        return 1
    }
    cache=$(rngd_cache_path)
    raw="$cache/raw/setup-rngd-burn.log"
    prepared=$(rngd_cached_build) || prepared=
    if [[ -z $prepared ]]; then
        printf '공용 RNGD 버닝 도구를 빌드합니다. %s\n' "$cache" >&2
        if (( EUID != 0 )); then
            for package in build-essential libclang-dev gcc-aarch64-linux-gnu git curl; do
                if [[ $(dpkg-query -W -f='${Status}' "$package" 2>/dev/null || :) != 'install ok installed' ]]; then
                    sudo -v || return
                    break
                fi
            done
        fi
        ensure_manycore_dir "$manycore_build_dir/rngd-burn" || return
        ensure_manycore_dir "$cache" || return
        mkdir -p -- "$cache/raw" || return
        if ! provision_rngd_burn "$cache/rngd-tools" "$raw"; then
            if [[ -n $report ]]; then cp -- "$raw" "$report"; fi
            printf 'RNGD 빌드 실패 · %s\n' "$raw" >&2
            return 1
        fi
        printf 'shared\n' > "$cache/prepared-build" || return
        prepared=$cache
    fi
    if [[ -n $report ]]; then cp -- "$prepared/raw/setup-rngd-burn.log" "$report" || return; fi
    printf '공용 RNGD 버닝 도구 준비 완료 · %s/rngd-tools/rngd-burn\n' "$prepared" >&2
)

[[ ${BASH_SOURCE[0]} == "$0" ]] || return 0

set -euo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source "$script_dir/../inspection-lib/execution-log.sh"
run_with_execution_log "${BASH_SOURCE[0]}" "$@"
source "$script_dir/../inspection-lib/results.sh"
source "$script_dir/../inspection-lib/rngd-burn.sh"
umask 027

if [[ ${1:-} == -h || ${1:-} == --help ]]; then
    printf 'Usage: bash setup/build-rngd-burn.sh\nBuilds and caches the shared rngd-burn tool without starting a workload.\n'
    exit 0
fi
if (( $# )); then
    printf '알 수 없는 옵션: %s\n' "$1" >&2
    exit 2
fi

if ! provision_shared_rngd_burn; then exit 2; fi
