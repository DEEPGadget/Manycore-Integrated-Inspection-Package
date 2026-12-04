# Read progress from the known run directory without starting a new inspection.
inspection_status() {
    local follow=0 sn= status_output="$manycore_result_dir" file path stage_name label detail snapshot previous=
    while (( $# )); do
        case "$1" in
            --follow) follow=1; shift ;;
            --sn|--output)
                (( $# >= 2 )) || die "$1 값이 필요합니다."
                if [[ $1 == --sn ]]; then sn=$2; else status_output=$2; fi
                shift 2 ;;
            *) die "알 수 없는 상태 조회 옵션: $1" ;;
        esac
    done
    if [[ -n $sn ]]; then
        sn=${sn//[^a-zA-Z0-9._-]/_}
        file="$(software_result_directory "$status_output/inspection_${sn:0:80}")/manifest.json"
    else
        file=$(find "$status_output" -maxdepth 3 -type f -name manifest.json -printf '%T@ %p\n' 2>/dev/null |
            sort -n | tail -n 1 | cut -d' ' -f2-) || :
    fi
    [[ -n $file && -r $file ]] || die "조회할 수 있는 검수 결과가 없습니다. $status_output"
    path=${file%/*}
    while :; do
        stage_name=$(jq -er '.stage' "$file") || die "검수 상태를 읽을 수 없습니다. $file"
        detail=
        case "$stage_name" in
            prepare) label='검수 준비' ;;
            installing)
                label='드라이버 및 검수 도구 설치'
                if [[ -r $path/raw/setup.log ]]; then detail=$(tail -n 1 "$path/raw/setup.log"); fi ;;
            awaiting_reboot)
                if [[ $(jq -r '.setup_boot_id' "$file") == "$(boot_id)" ]]; then
                    label='설치 완료 · 재부팅 필요'
                    detail='재부팅한 뒤 같은 검수 명령을 다시 실행하세요.'
                else
                    label='재부팅 완료 · 수동 재개 대기'
                    detail='서버에서 같은 검수 명령을 다시 실행하세요.'
                fi ;;
            baseline) label='하드웨어·시스템 설정 수집' ;;
            tests)
                label='부하 및 개별 시험 진행'
                if [[ -r $path/burnin-rngd/burn.log ]]; then
                    detail=$(awk '/^[[:space:]]*[0-9]+s left/{line=$0} END{if(line!="") print line}' "$path/burnin-rngd/burn.log")
                fi ;;
            final_logs) label='검수 로그 및 첨부 파일 수집' ;;
            exporting) label='HW·SW 검수 자료 생성' ;;
            export_failed) label='HW·SW 검수 자료 생성 실패' ;;
            ready_for_review) label='결과 확인 가능' ;;
            step_complete)
                if jq -e '.steps[.last_step].status=="error"' "$file" >/dev/null; then
                    label='단계 실행 실패'
                else
                    label='단계 실행 완료'
                fi
                detail=$(jq -r '"최근 단계: \(.last_step) | \(.steps[.last_step].status)"' "$file") ;;
            step_failed)
                label='단계 실행 실패'
                detail=$(jq -r '"실패 단계: \(.last_step)"' "$file") ;;
            blocked) label='검수 중단 · 준비 오류' ;;
            interrupted) label='검수 중단 · 사용자 중지' ;;
            *) label=$stage_name ;;
        esac
        snapshot=$(jq -r --arg phase "$label" '
            [.items[].status] as $states |
            "장비 S/N \(.serial) | \($phase) | 처리 \([$states[] | select(.!="pending" and .!="reboot_required")] | length)/\($states | length) | 오류 \([$states[] | select(.=="error")] | length)"
        ' "$file")
        if [[ -n $detail ]]; then snapshot+=$'\n'"$detail"; fi
        if [[ $snapshot != "$previous" ]]; then
            printf '[%s] %s\n' "$(date +%H:%M:%S)" "$snapshot"
            previous=$snapshot
        fi
        if (( ! follow )); then return 0; fi
        case "$stage_name" in awaiting_reboot|ready_for_review|export_failed|step_complete|step_failed|blocked|interrupted) return 0 ;; esac
        sleep 2
    done
}
