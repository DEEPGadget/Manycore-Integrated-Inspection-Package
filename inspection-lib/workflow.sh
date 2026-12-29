#!/usr/bin/env bash

publish_for_review() {
    stage exporting
    if ! publish_inspection_outputs; then
        printf '검수 자료 생성 실패 · 원본 결과 %s\n' "$run_dir" >&2
        stage export_failed
        return 2
    fi
    stage ready_for_review
}

run_workflow() {
    local ready=1 item
    update_manifest --arg burning "$burning" --arg gpus "$burn_gpus" --arg release "$release_type" \
        '.burning = $burning | .burn_gpus = $gpus | .release_type = $release'
    if record_accelerators; then
        prepare_tests || ready=0
    else
        write_result 00_prepare error 'lspci로 가속기를 식별할 수 없습니다.'
        ready=0
    fi
    collect_hardware_step
    stage tests
    if (( ready && run_tests )); then
        run_stress_tests
    else
        local reason='기본 수집 모드'
        (( ! run_tests )) || reason='시험 준비 오류'
        if [[ $inspection_type == hardware ]]; then reason='하드웨어 검수에서 부하 시험 생략'; fi
        for item in 25_burnin 26_memory_test 27_disk_test; do
            write_result "$item" not_collected "$reason"
        done
        if [[ $inspection_type == hardware ]]; then reason='NCCL은 소프트웨어 검수에서 실행합니다.'; fi
        write_result 28_nccl not_collected "$reason"
    fi
    if [[ $inspection_type == software ]]; then
        collect_final_logs_step
    else
        for item in 29_raid_events 30_dmesg 31_sel 32_log_bundle; do
            write_result "$item" not_collected "소프트웨어 검수에서 수집"
        done
    fi
    update_manifest --arg at "$(timestamp)" '.finished_at = $at'
    if (( ready )); then
        publish_for_review || return
    else
        stage blocked
        exit 2
    fi
}

resume() {
    local mode=resume
    (( EUID == 0 )) || die '검수 재개에는 관리자 권한이 필요합니다.'
    if grep -Eq '/manycore-inspection_[^/[:space:]]+\.service(/|$)' /proc/self/cgroup; then
        die '서버에 접속해 같은 검수 명령을 직접 다시 실행하세요.'
    fi
    [[ $# -ge 1 && ${1##*/} == manifest.json && ! -L $1 ]] || die 'manifest.json 경로를 지정하세요.'
    local requested=$1 checkpoint
    shift
    manifest=$(realpath -e -- "$requested") || die '검수 결과 목록을 찾을 수 없습니다.'
    run_dir=${manifest%/*}
    case_dir=$run_dir
    if [[ ${run_dir%/*} == */raw ]]; then
        check_root_path "${run_dir%/*}" || die "관리자 소유의 검수 이력 경로를 지정하세요."
        case_dir=${run_dir%/raw/*}
    elif [[ ${run_dir##*/} == software ]]; then
        case_dir=${run_dir%/*}
    fi
    lock_results "${case_dir%/*}" || exit 2
    checkpoint="$run_dir/.resume.json"
    check_root_path "$case_dir" && check_root_path "$run_dir" &&
        check_root_path "$manifest" && check_root_path "$checkpoint" ||
        die '관리자 소유의 검수 실행 파일을 지정하세요.'
    exec {run_lock}< "$run_dir"
    flock -xn "$run_lock" || die '이 검수 실행은 이미 진행 중입니다.'
    trap 'finish_package_tracking || :; publish_manycore_result || :' EXIT
    [[ $(jq -r '.stage' "$manifest") == awaiting_reboot ]] || die '재부팅 대기 상태에서만 재개할 수 있습니다.'
    announce
    if [[ $(jq -r '.setup_boot_id' "$manifest") == "$(boot_id)" ]]; then
        printf '아직 재부팅하지 않았습니다. 재부팅 후 같은 검수 명령을 다시 실행하세요.\n' >&2
        exit 3
    fi
    load_saved_options "$checkpoint"
    apply_resume_test_options "$@"
    validate_inspection_options
    normalize_inspection_paths
    host=$(jq -r '.hostname' "$manifest")
    run_started_at=$(jq -er '.started_at' "$manifest")
    trap stop_run INT TERM
    disarm_resume
    finish_tt_firmware_prepare || { stage awaiting_reboot; return 2; }
    run_workflow
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    entry=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/../run-inspection.sh
    if [[ ${1:-} == resume ]]; then exec bash "$entry" "$@"; fi
    exec bash "$entry" start "$@"
fi
