#!/usr/bin/env bash
# Checks that start and step prepare make the same install decisions.
# docker run --rm --mount "type=bind,source=$PWD,target=/work,readonly" manycore-inspection-test bash /work/test_setup_paths.sh
set -eu
repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
base=$(mktemp -d)
trap 'rm -rf "$base"' EXIT
script_dir=$repo
for lib in results accelerators setup; do source "$repo/inspection-lib/$lib.sh"; done

# Stub everything around the install decision.
run_started_at=now os_context=test host=mock inspection_type=software burning=off burn_gpus=all
burn_gpu=0 burn_phase_only=0 install_docker=0 driver= cuda=12.8 nccl=
setup_script=$repo/setup/setup-inspection.sh
update_manifest() { printf '%s\n' "$*" >> "$run_dir/manifest-calls"; }
stage() { :; }
begin_package_tracking() { :; }
finish_package_tracking() { :; }
save_options() { :; }
provision_nccl() { :; }
package_origin_dir() { return 1; }
record_accelerators() { accelerators=$mock_accelerators; }
run_host_setup() {
    printf 'gadgetini=%s\n' "$install_gadgetini" >> "$run_dir/setup-calls"
    printf 'INSPECTION_REBOOT_REQUIRED=%s\n' "$mock_reboot" > "$run_dir/raw/setup.log"
}
finish_tt_firmware_prepare() { printf 'firmware\n' >> "$run_dir/firmware-calls"; }

run_case() {
    mode=$1 serial=$2 mock_accelerators=$3 mock_reboot=$4
    run_dir="$base/$mode-$serial-$mock_accelerators-$mock_reboot"
    mkdir -p "$run_dir/raw"
    install_workflow >/dev/null 2>&1
}
fail() { printf 'FAIL %s\n' "$*"; exit 1; }

for mode in start step; do
    run_case "$mode" DG5102100001 nvidia 0
    grep -Fxq 'gadgetini=1' "$run_dir/setup-calls" || fail "$mode DG5 should install Gadgetini"
    run_case "$mode" DG3102100001 nvidia 0
    grep -Fxq 'gadgetini=0' "$run_dir/setup-calls" || fail "$mode DG3 should skip Gadgetini"
    run_case "$mode" unknown nvidia 0
    grep -Fxq 'gadgetini=0' "$run_dir/setup-calls" || fail "$mode unknown serial should skip Gadgetini"

    run_case "$mode" DG5102100001 tenstorrent 0
    grep -q 'tt_firmware_prepare' "$run_dir/manifest-calls" || fail "$mode should queue TT firmware"
    grep -Fxq firmware "$run_dir/firmware-calls" || fail "$mode should prepare TT firmware without a reboot"
    run_case "$mode" DG5102100001 tenstorrent 1
    grep -q 'tt_firmware_prepare' "$run_dir/manifest-calls" || fail "$mode should queue TT firmware before reboot"
    [[ ! -e $run_dir/firmware-calls ]] || fail "$mode should wait for the reboot before TT firmware"
done
printf 'setup path tests passed\n'
