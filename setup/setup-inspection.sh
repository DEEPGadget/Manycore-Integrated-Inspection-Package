#!/usr/bin/env bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/../inspection-lib/execution-log.sh"
run_with_execution_log "${BASH_SOURCE[0]}" "$@"

usage() {
    printf 'Usage: sudo bash setup-inspection.sh [--no-reboot] [DRIVER_VERSION[-VARIANT]] [CUDA_MAJOR.MINOR[.PATCH]]\n'
    printf 'Targets: Ubuntu 22.04/24.04/26.04, Linux Mint 21.x, Rocky Linux 9.8 and RHEL 9.8 (x86_64).\n'
    printf 'Defaults: newest NVIDIA Open driver and CUDA Toolkit in the configured repositories.\n'
    printf 'Use latest in either position to select that version automatically.\n'
    printf 'Requires configured OS and NVIDIA repositories. On unsubscribed RHEL use local OS repositories.\n'
    printf 'Detects PCI accelerators and installs matching drivers, then clones inspection projects.\n'
    printf 'Logs are saved under ~/manycore-sw-inspection/logs.\n'
}

reboot_after_setup=1
if [[ ${1:-} == --no-reboot ]]; then
    reboot_after_setup=0
    shift
fi
if [[ ${1:-} == --help || ${1:-} == -h ]]; then usage; exit 0; fi
if (( $# > 2 )) || [[ ${1:-} == -* || ${2:-} == -* ]]; then usage >&2; exit 2; fi
if (( EUID != 0 )); then printf 'Error: Run with sudo.\n' >&2; exit 1; fi
source /etc/os-release
case "${ID:-}:${VERSION_ID:-}" in
    ubuntu:22.04|ubuntu:24.04|ubuntu:26.04|linuxmint:21|linuxmint:21.*|rocky:9|rocky:9.*|rhel:9|rhel:9.*) ;;
    *) printf 'Error: Unsupported operating system.\n' >&2; exit 1 ;;
esac
[[ $(uname -m) == x86_64 ]] || { printf 'Error: Requires x86_64.\n' >&2; exit 1; }

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
if [[ ! -r $script_dir/install-projects.sh ]]; then
    printf 'Error: Missing %s\n' "$script_dir/install-projects.sh" >&2
    exit 1
fi
source "$script_dir/../inspection-lib/accelerators.sh"

log_dir="$manycore_logs_dir/setup-inspection"
ensure_manycore_output_dir "$log_dir"
log_file=$(as_manycore_operator mktemp -- "$log_dir/setup-inspection-$(date +%Y%m%d-%H%M%S)-XXXXXX.log")
printf 'Setup log: %s\n' "$log_file"

run_stage() {
    local title=$1 result
    local -a statuses
    shift
    printf '\n%s\n' "$title" | as_manycore_operator tee -a -- "$log_file"
    if "$@" 2>&1 | as_manycore_operator tee -a -- "$log_file"; then
        return 0
    else
        statuses=("${PIPESTATUS[@]}")
    fi
    result=${statuses[0]}
    if (( result == 0 )); then result=${statuses[1]}; fi
    printf '\n%s failed (exit %d). Log: %s\n' "$title" "$result" "$log_file" | as_manycore_operator tee -a -- "$log_file" >&2
    exit "$result"
}

run_stage '[1/7] Applying automatic update settings' \
    bash "$script_dir/apply-system-settings.sh" updates </dev/null
run_stage '[2/7] Installing common inspection packages' \
    bash "$script_dir/install-projects.sh" --packages-only </dev/null

accelerators=$(detect_accelerators) || { printf 'PCI accelerator detection failed (lspci).\n' >&2; exit 2; }
printf '\n[3/7] Detected accelerator types:\n%s\n' "${accelerators:-none}" | as_manycore_operator tee -a -- "$log_file"
if grep -q '^unsupported:' <<< "$accelerators"; then
    printf 'An accelerator PCI ID has no supported driver mapping.\n' | as_manycore_operator tee -a -- "$log_file" >&2
    exit 2
fi
if has_accelerator nvidia; then
    run_stage 'Installing the NVIDIA driver, CUDA Toolkit and NCCL' bash "$script_dir/install-nvidia.sh" --non-interactive "$@"
elif (( $# )); then
    printf 'NVIDIA/CUDA versions were specified, but no NVIDIA GPU was detected.\n' >&2
    exit 2
fi
while IFS= read -r vendor; do
    case "$vendor" in
        tenstorrent)
            run_stage 'Installing the Tenstorrent driver' bash "$script_dir/install-tenstorrent.sh"
            ;;
        furiosa-rngd|furiosa-warboy)
            furiosa_args=()
            if [[ ${MANYCORE_DEFER_RNGD_BUILD:-0} == 1 ]]; then furiosa_args+=(--driver-only); fi
            run_stage "Installing $vendor driver" bash "$script_dir/install-furiosa.sh" "${furiosa_args[@]}" "${vendor#furiosa-}"
            ;;
    esac
done <<< "$accelerators"

clone_args=(--clone-only deepgadget-log-grabber gadgetini)
if has_accelerator nvidia; then
    clone_args+=(gadget-burn)
fi
run_stage '[4/7] Cloning inspection tools into the managed projects directory' \
    bash "$script_dir/install-projects.sh" "${clone_args[@]}" </dev/null
run_stage '[5/7] Installing the Gadgetini host collector' \
    bash "$script_dir/install-gadgetini.sh" </dev/null

run_stage '[6/7] Applying power and boot settings' \
    bash "$script_dir/apply-system-settings.sh" boot "$accelerators" </dev/null

if (( reboot_after_setup )); then
    run_stage '[7/7] Rebooting after successful installation.' systemctl reboot
else
    printf '\n[7/7] Setup complete. Reboot skipped (--no-reboot).\n' | as_manycore_operator tee -a -- "$log_file"
fi
