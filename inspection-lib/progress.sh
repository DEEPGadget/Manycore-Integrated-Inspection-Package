# Read progress from the known run directory without starting a new inspection.
inspection_status() {
    local follow=0 sn= status_output="$manycore_result_dir" file path stage_name label detail snapshot previous= directory type= selected candidate
    while (( $# )); do
        case "$1" in
            --follow) follow=1; shift ;;
            --sn|--output|--inspection-type)
                (( $# >= 2 )) || die "$1 값이 필요합니다."
                case "$1" in
                    --sn) sn=$2 ;;
                    --output) status_output=$2 ;;
                    --inspection-type)
                        type=${2,,}
                        [[ $type == hardware || $type == software ]] || die '--inspection-type은 hardware 또는 software입니다.' ;;
                esac
                shift 2 ;;
            *) die "알 수 없는 상태 조회 옵션: $1" ;;
        esac
    done
    local -a directories types=(hardware software)
    if [[ -n $type ]]; then types=("$type"); fi
    if [[ -n $sn ]]; then
        sn=${sn//[^a-zA-Z0-9._-]/_}
        directories=("$status_output/inspection_${sn:0:80}")
    else
        shopt -s nullglob
        directories=("$status_output"/inspection_*)
        shopt -u nullglob
    fi
    file=
    for directory in "${directories[@]}"; do
        for selected in "${types[@]}"; do
            candidate=$(latest_inspection_manifest "$directory" "$selected") || continue
            if [[ -z $file || $candidate -nt $file ]]; then file=$candidate; fi
        done
    done
    [[ -n $file && -r $file ]] || die "조회할 수 있는 검수 결과가 없습니다. $status_output"
    path=${file%/*}
    while :; do
        stage_name=$(jq -er '.stage' "$file") || die "검수 상태를 읽을 수 없습니다. $file"
        detail=
        case "$stage_name" in
            prepare) label='검수 준비' ;;
            factory_prepare) label='신규 장비 드라이버 및 OS 설정 확인' ;;
            test_prepare) label='시험 도구 및 부하 대상 확인' ;;
            installing)
                label='드라이버 및 검수 도구 설치'
                if [[ -r $path/raw/setup.log ]]; then detail=$(tail -n 1 "$path/raw/setup.log"); fi ;;
            awaiting_reboot)
                local saved_boot current_boot reason
                reason=$(jq -r '.reboot_reasons // ""' "$file")
                if ! saved_boot=$(jq -er '.setup_boot_id | strings | select(length>0)' "$file") ||
                    ! current_boot=$(boot_id) || [[ -z $current_boot ]]; then
                    label='재부팅 여부 확인 불가'
                elif [[ $saved_boot == "$current_boot" ]]; then
                    label='설치 완료 · 재부팅 필요'
                    detail='재부팅한 뒤 같은 검수 명령을 다시 실행하세요.'
                else
                    label='재부팅 완료 · 수동 재개 대기'
                    detail='서버에서 같은 검수 명령을 다시 실행하세요.'
                fi
                if [[ -n $reason ]]; then detail="사유: $reason${detail:+$'\n'}$detail"; fi ;;
            baseline) label='하드웨어·시스템 설정 수집' ;;
            tests)
                label='부하 및 개별 시험 진행'
                if [[ -r $path/burnin-rngd/burn.log ]]; then
                    detail=$(awk '/^[[:space:]]*[0-9]+s left/{line=$0} END{if(line!="") print line}' "$path/burnin-rngd/burn.log")
                fi ;;
            final_logs) label='검수 로그 및 첨부 파일 수집' ;;
            exporting) label='검수 자료 생성' ;;
            export_failed) label='HW·SW 검수 자료 생성 실패' ;;
            tests_failed)
                label='시험 오류 또는 중단 · 결과 확인 필요'
                detail=$(jq -r '.failed_tests // ""' "$file") ;;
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
            "장비 S/N \(.serial) | \(if .inspection_type=="hardware" then "HW" else "SW" end) | \($phase) | 처리 \([$states[] | select(.!="pending" and .!="reboot_required")] | length)/\($states | length) | 오류 \([$states[] | select(.=="error")] | length)"
        ' "$file")
        if [[ -n $detail ]]; then snapshot+=$'\n'"$detail"; fi
        if [[ $snapshot != "$previous" ]]; then
            printf '[%s] %s\n' "$(date +%H:%M:%S)" "$snapshot"
            previous=$snapshot
        fi
        if (( ! follow )); then return 0; fi
        case "$stage_name" in awaiting_reboot|tests_failed|ready_for_review|export_failed|step_complete|step_failed|blocked|interrupted) return 0 ;; esac
        sleep 2
    done
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    exec bash "$(dirname -- "${BASH_SOURCE[0]}")/../run-inspection.sh" status "$@"
fi