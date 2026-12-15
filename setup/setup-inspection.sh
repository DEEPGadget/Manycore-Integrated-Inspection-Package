#!/usr/bin/env bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/../inspection-lib/execution-log.sh"
run_with_execution_log "${BASH_SOURCE[0]}" "$@"

usage() {
    printf 'Usage: sudo bash setup-inspection.sh [--no-reboot] [--install-docker] [--no-cuda|--no-nccl] [DRIVER_VERSION[-VARIANT]] [CUDA_MAJOR.MINOR[.PATCH]]\n'
    printf 'Targets: Ubuntu 22.04/24.04/26.04, Linux Mint 21.x, Rocky Linux 9.8 and RHEL 9.8 (x86_64).\n'
    printf 'Defaults: newest NVIDIA Open driver and CUDA Toolkit in the configured repositories.\n'
    printf 'Use latest in either position to select that version automatically.\n'
    printf 'Requires configured OS and NVIDIA repositories. On unsubscribed RHEL use local OS repositories.\n'
    printf 'Detects PCI accelerators and installs matching drivers and storage tools, then clones inspection projects.\n'
    printf 'Use --install-docker to install Docker and, on NVIDIA systems, the NVIDIA Container Toolkit.\n'
    printf 'Use --no-cuda to install only the NVIDIA driver (no CUDA Toolkit, no NCCL), or --no-nccl to skip NCCL.\n'
    printf 'Logs are saved under the checkout’s logs/ directory by default.\n'
}

reboot_after_setup=1 install_docker=0
nvidia_flags=()
while (( $# )); do
    case "$1" in
        --no-reboot) reboot_after_setup=0 ;;
        --install-docker) install_docker=1 ;;
        --no-cuda|--no-nccl) nvidia_flags+=("$1") ;;
        --help|-h) usage; exit 0 ;;
        *) break ;;
    esac
    shift
done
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
source "$script_dir/../inspection-lib/package-origins.sh"
if [[ ${MANYCORE_PACKAGE_TRACKING:-} != 1 ]]; then
    begin_package_tracking || printf '검수 설치 전 패키지 목록을 기록할 수 없습니다.\n' >&2
    trap 'finish_package_tracking || :' EXIT
fi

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

kernel_modules_snapshot() {
    local kernel module path
    kernel=$(uname -r)
    if [[ -d /lib/modules/$kernel/updates ]]; then
        find "/lib/modules/$kernel/updates" -type f -name '*.ko*' -print0 |
            LC_ALL=C sort -z | xargs -0r sha256sum
    fi
    for module in nvidia nvidia_uvm nvidia_modeset nvidia_drm tenstorrent furiosa_rngd furiosa_warboy furiosa; do
        if path=$(modinfo -k "$kernel" -n "$module" 2>/dev/null) && [[ -f $path ]]; then
            sha256sum -- "$path"
        fi
    done
}

modules_before=$(kernel_modules_snapshot)
run_stage '[1/9] Applying automatic update settings' \
    bash "$script_dir/apply-system-settings.sh" updates </dev/null
run_stage '[2/9] Installing common inspection packages' \
    bash "$script_dir/install-projects.sh" --packages-only </dev/null

accelerators=$(detect_accelerators) || { printf 'PCI accelerator detection failed (lspci).\n' >&2; exit 2; }
printf '\n[3/9] Detected accelerator types:\n%s\n' "${accelerators:-none}" | as_manycore_operator tee -a -- "$log_file"
if grep -q '^unsupported:' <<< "$accelerators"; then
    printf 'An accelerator PCI ID has no supported driver mapping.\n' | as_manycore_operator tee -a -- "$log_file" >&2
    exit 2
fi
if has_accelerator nvidia; then
    nvidia_stage='Installing the NVIDIA driver, CUDA Toolkit and NCCL'
    case " ${nvidia_flags[*]} " in
        *' --no-cuda '*) nvidia_stage='Installing the NVIDIA driver only (--no-cuda)' ;;
        *' --no-nccl '*) nvidia_stage='Installing the NVIDIA driver and CUDA Toolkit (--no-nccl)' ;;
    esac
    run_stage "$nvidia_stage" bash "$script_dir/install-nvidia.sh" --non-interactive "${nvidia_flags[@]}" "$@"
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

if (( install_docker )); then
    docker_args=()
    if has_accelerator nvidia; then docker_args+=(--nvidia); fi
    run_stage '[4/9] Installing Docker and the applicable GPU runtime' \
        bash "$script_dir/install-docker.sh" "${docker_args[@]}" </dev/null
else
    printf '\n[4/9] Skipping Docker and NVIDIA Container Toolkit.\n' | as_manycore_operator tee -a -- "$log_file"
fi
run_stage '[5/9] Installing StorCLI on Broadcom RAID systems' \
    bash "$script_dir/install-storcli.sh" --if-detected </dev/null

clone_args=(--clone-only deepgadget-log-grabber)
if has_accelerator nvidia; then
    clone_args+=(gadget-burn)
fi
run_stage '[6/9] Cloning inspection tools into the managed projects directory' \
    bash "$script_dir/install-projects.sh" "${clone_args[@]}" </dev/null
if [[ ${MANYCORE_INSTALL_GADGETINI:-1} == 1 ]]; then
    run_stage '[7/9] Installing the Gadgetini host collector' \
        bash "$script_dir/install-gadgetini.sh" </dev/null
else
    printf '\n[7/9] Skipping Gadgetini for this serial number.\n' | as_manycore_operator tee -a -- "$log_file"
fi

run_stage '[8/9] Applying power and boot settings' \
    bash "$script_dir/apply-system-settings.sh" boot "$accelerators" </dev/null

finish_package_tracking || :
modules_after=$(kernel_modules_snapshot)
reboot_reasons=()
if [[ $modules_before != "$modules_after" ]]; then reboot_reasons+=('설치된 커널 모듈 변경'); fi
read -r cmdline < /proc/cmdline
if [[ " $cmdline " != *' iommu=pt '* || " $cmdline " != *' pcie_aspm=off '* ]]; then
    reboot_reasons+=('실행 중인 커널에 GRUB 설정 미반영')
fi
if has_accelerator nvidia; then
    installed_nvidia_version=$(modinfo -F version nvidia 2>/dev/null) || installed_nvidia_version=
    loaded_nvidia_version=
    if [[ -r /sys/module/nvidia/version ]]; then read -r loaded_nvidia_version < /sys/module/nvidia/version || :; fi
    if [[ -z $loaded_nvidia_version || $loaded_nvidia_version != "$installed_nvidia_version" ]]; then
        reboot_reasons+=('설치된 NVIDIA 모듈이 아직 실행 중이 아님')
    fi
fi

if (( ! ${#reboot_reasons[@]} )); then
    if has_accelerator nvidia; then
        run_stage '[9/9] Applying NVIDIA runtime settings' systemctl start manycore-disable-gpu-acs.service nvidia-pm.service
    fi
    printf '[9/9] Setup complete. Reboot is not required.\nINSPECTION_REBOOT_REQUIRED=0\n' |
        as_manycore_operator tee -a -- "$log_file"
    exit 0
fi
printf '재부팅 필요 · %s\n' "${reboot_reasons[*]}" | as_manycore_operator tee -a -- "$log_file"
printf 'INSPECTION_REBOOT_REQUIRED=1\n' | as_manycore_operator tee -a -- "$log_file"
if (( reboot_after_setup )); then
    run_stage '[9/9] Rebooting after successful installation.' systemctl reboot
else
    printf '\n[9/9] Setup complete. Reboot skipped (--no-reboot).\n' | as_manycore_operator tee -a -- "$log_file"
fi
