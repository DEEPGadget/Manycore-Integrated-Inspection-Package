#!/usr/bin/env bash
set -euo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source "$script_dir/../inspection-lib/execution-log.sh"
run_with_execution_log "${BASH_SOURCE[0]}" "$@"
source "$script_dir/../inspection-lib/tt-burnin.sh"
source "$script_dir/tt-python.sh"

if [[ ${1:-} == --help || ${1:-} == -h ]]; then
    printf 'Usage: sudo bash setup/install-tt-burnin.sh\nInstall the pinned Tenstorrent TT-Burnin tool without starting a workload.\n'
    exit 0
fi
(( EUID == 0 && $# == 0 )) || { printf 'Run with sudo, without arguments.\n' >&2; exit 2; }

cache=$(tt_burnin_cache)
ensure_manycore_dir "$manycore_storage_root"
ensure_manycore_dir "$manycore_build_dir"
ensure_manycore_dir "$cache"
exec {build_lock}< "$cache"
flock -x "$build_lock"
if [[ -f $cache/.ready && -x $cache/venv/bin/tt-burnin ]]; then
    printf 'TT-Burnin 공용 환경 재사용 · %s\n' "$cache"
    exit 0
fi

ensure_tt_python 1
work=$(mktemp -d -- "$cache/.checkout.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
git init "$work"
GIT_TERMINAL_PROMPT=0 git -C "$work" fetch --depth=1 https://github.com/tenstorrent/tt-burnin.git "$tt_burnin_revision"
git -C "$work" checkout --detach FETCH_HEAD
[[ $(git -C "$work" rev-parse HEAD) == "$tt_burnin_revision" ]]
python3 -m venv "$cache/venv"
"$cache/venv/bin/python" -m pip --disable-pip-version-check install "$work"
"$cache/venv/bin/tt-burnin" --version
: > "$cache/.ready"
printf 'TT-Burnin 준비 완료 · %s\n' "$cache"
