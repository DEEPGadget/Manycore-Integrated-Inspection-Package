#!/usr/bin/env bash
# The vendor archive and the two complete OS exports are independent.
collect_grabber_archive() {
    local work=$1 raw=$2 rc=0 name=log-grabber revision
    local script="$setup_workdir/projects/deepgadget-log-grabber/deepgadget-log-grabber.sh"
    if [[ ! -r $script && $setup_workdir == "$manycore_build_dir" ]]; then
        script="$script_dir/projects/deepgadget-log-grabber/deepgadget-log-grabber.sh"
    fi
    if [[ ! -r $script && $mode != collect ]]; then
        script="$setup_workdir/projects/deepgadget-log-grabber/deepgadget-log-grabber.sh"
        printf '[진단] Log-Grabber 소스 준비\n' >&2
        run_command_live 300 "$work/grabber-setup.stdout" "$work/grabber-setup.stderr" \
            env GIT_TERMINAL_PROMPT=0 "MANYCORE_SETUP_WORKDIR=$setup_workdir" \
            bash "$script_dir/setup/install-projects.sh" --clone-only deepgadget-log-grabber || rc=$?
        cat "$work/grabber-setup.stdout" "$work/grabber-setup.stderr" >> "$raw"
        if (( rc )); then
            grabber_failure="Log-Grabber 소스 준비 실패 · 종료 코드 $rc"
            return 1
        fi
    fi
    if [[ ! -r $script ]]; then
        grabber_failure='실행 파일을 찾을 수 없습니다.'
        printf 'Log-Grabber script missing: %s\n' "$script" >> "$raw"
        return 1
    fi
    revision=unknown
    if [[ -e ${script%/*}/.git ]]; then
        revision=$(as_manycore_operator git -C "${script%/*}" rev-parse --short HEAD 2>/dev/null) || revision=unknown
    fi
    printf '[Log-Grabber] SKIP_TOOLS=1 bash %q %q · revision %s\n' "$script" "$name" "$revision" >> "$raw"
    printf '[진단] Log-Grabber 실행 · 출력 이름 %s\n' "$name" >&2
    run_command_live 900 "$work/grabber.stdout" "$work/grabber.stderr" env SKIP_TOOLS=1 \
        bash -c 'cd -- "$1" || exit; exec bash "$2" "$3"' bash "$work" "$script" "$name" || rc=$?
    cat "$work/grabber.stdout" "$work/grabber.stderr" >> "$raw"
    if (( rc )); then
        grabber_failure="종료 코드 $rc"
        printf 'Log-Grabber exited with code %s.\n' "$rc" >> "$raw"
        return 1
    fi
    if [[ ! -s $work/$name.tar.gz || -L $work/$name.tar.gz ]]; then
        grabber_failure='아카이브 파일이 생성되지 않았습니다.'
        printf 'Log-Grabber did not create %s.tar.gz.\n' "$name" >> "$raw"
        return 1
    fi
    if ! tar -tzf "$work/$name.tar.gz" > "$work/grabber.contents" 2>> "$raw" ||
        [[ ! -s $work/grabber.contents ]]; then
        grabber_failure='아카이브가 비어 있거나 손상됐습니다.'
        printf 'Log-Grabber did not produce a valid archive.\n' >> "$raw"
        return 1
    fi
    if ! mv -- "$work/$name.tar.gz" "$run_dir/attachments/" 2>> "$raw"; then
        grabber_failure='아카이브를 첨부 폴더에 저장할 수 없습니다.'
        return 1
    fi
}

collect_package_inventory() {
    local work=$1 raw=$2
    printf '[진단] 설치 패키지 목록 수집\n' >&2
    if ! run_command 120 "$work/installed-packages.tsv" "$work/packages.stderr" \
        bash "$script_dir/migrate-packages.sh" export; then
        cat "$work/packages.stderr" >> "$raw"
        return 1
    fi
    if [[ $(wc -l < "$work/installed-packages.tsv") -le 2 ]]; then
        printf 'The OS package inventory has no package rows.\n' >> "$raw"
        return 1
    fi
    mv -- "$work/installed-packages.tsv" "$run_dir/attachments/"
}

collect_var_log_archive() {
    local work=$1 raw=$2 log_root rc=0
    log_root=$(realpath -e -- /var/log) || { printf 'Cannot resolve /var/log.\n' >> "$raw"; return 1; }
    if [[ ! -d $log_root || $work == "$log_root" || $work == "$log_root/"* ]]; then
        printf 'The log archive output must be outside /var/log.\n' >> "$raw"
        return 1
    fi
    # GNU tar records symlinks as links and retains rotated logs and the journal files.
    printf '[진단] /var/log 아카이브 생성\n' >&2
    run_command_live 0 "$work/var-log.stdout" "$work/var-log.stderr" \
        tar -C "$log_root" -czf "$work/var-log.tar.gz" . || rc=$?
    cat "$work/var-log.stderr" >> "$raw"
    if (( rc > 1 )) || [[ ! -s $work/var-log.tar.gz ]] ||
        ! tar -tzf "$work/var-log.tar.gz" >/dev/null 2>> "$raw"; then
        printf 'Could not create a valid /var/log archive (tar exit %s).\n' "$rc" >> "$raw"
        return 1
    fi
    mv -- "$work/var-log.tar.gz" "$run_dir/attachments/" || return 1
    if (( rc )); then
        printf 'The /var/log archive was generated with a tar warning (exit %s).\n' "$rc" >> "$raw"
        return 1
    fi
}

collect_event_attachment() {
    local work=$1 bundle_raw=$2 id=$3 name=$4 empty_message=$5
    local path="attachments/$4" errors="$work/$4.stderr"
    shift 5
    if run_command 30 "$work/$name" "$errors" "$@" &&
        mv -fT -- "$work/$name" "$run_dir/$path" 2>> "$errors"; then
        if [[ -s $run_dir/$path ]]; then
            write_result "$id" collected '' "$path" "$run_dir/$path"
        else
            write_result "$id" collected "$empty_message" "$path"
        fi
    else
        printf '[%s] %s\n' "$id" "$*" >> "$bundle_raw"
        cat "$errors" >> "$bundle_raw"
        write_result "$id" error '전체 로그를 수집하지 못했습니다. 진단 원본을 확인하세요.' raw/32_log_bundle.log
        return 1
    fi
}

write_burnin_temperature_csv() {
    local file before=
    local -a inputs=()
    for file in "$run_dir"/burnin/{cpu-idle.log,gpu-idle.csv,temperatures.csv,dimm-temperatures.tsv} \
        "$run_dir"/burnin-rngd/{idle.log,temperatures.csv} "$run_dir"/burnin-tt/{idle.tsv,temperatures.tsv,temperatures.csv} \
        "$run_dir"/idle-temperatures/*.csv; do
        if [[ -f $file && ! -L $file ]]; then inputs+=("$file"); fi
    done
    (( ${#inputs[@]} )) || return 0
    if [[ -r $run_dir/burnin/idle-measured-at.txt ]]; then before=$(<"$run_dir/burnin/idle-measured-at.txt"); fi
    LC_ALL=C awk -v before="$before" '
        BEGIN {print "phase,measured_at,elapsed_seconds,category,device,sensor,temperature_c,source"}
        function trim(s) {gsub(/^[[:space:]]+|[[:space:]]+$/, "", s); return s}
        function csv(s, quote) {
            quote=sprintf("%c",34)
            if (s ~ /[",]/) {gsub(/"/, quote quote, s); return quote s quote}
            return s
        }
        function emit(phase,time,elapsed,category,device,sensor,temp,source) {
            temp=trim(temp)
            if (temp ~ /^[+-]?[0-9]+(\.[0-9]+)?$/)
                print csv(phase) "," csv(time) "," csv(elapsed) "," csv(category) "," csv(device) "," csv(sensor) "," temp "," csv(source)
        }
        FNR==1 {
            FS=(FILENAME ~ /\.tsv$/ ? "\t" : ",")
            wide=0
            if (FILENAME ~ /\/temperatures\.csv$/ && $0 ~ /^timestamp,/) {
                wide=1
                cols=split($0,headers,",")
            }
        }
        FILENAME ~ /\/cpu-idle\.log$/ {
            if ($0 ~ /^(Tctl|Tdie|Package id [0-9]+|Core [0-9]+):/) {
                split($0, reading, ":")
                if (match(trim(reading[2]), /^[+-]?[0-9]+(\.[0-9]+)?/))
                    emit("before",before,"","CPU","",reading[1],substr(trim(reading[2]),RSTART,RLENGTH),"sensors")
            }
            next
        }
        FILENAME ~ /\/gpu-idle\.csv$/ {
            if (NF==2) emit("before",before,"","GPU","GPU " trim($1),"Core",$2,"nvidia-smi")
            next
        }
        FILENAME ~ /burnin-rngd\/idle\.log$/ {
            split($0, reading, "|")
            if (tolower(trim(reading[2]))=="rngd" && match(trim(reading[5]), /^[+-]?[0-9]+(\.[0-9]+)?/))
                emit("before","","","NPU",trim(reading[3]),"Core",substr(trim(reading[5]),RSTART,RLENGTH),"furiosa-smi")
            next
        }
        FILENAME ~ /burnin-tt\/idle\.tsv$/ {
            split($0, reading, "\t")
            if (reading[1]=="NPU") emit("before","","","NPU",reading[2],reading[3],reading[4],reading[6])
            next
        }
        FNR==1 {next}
        FILENAME ~ /\/idle-temperatures\// {
            if (NF==8) emit("after",$1,$2,$3,$4,$5,$6,$8)
            next
        }
        FILENAME ~ /\/dimm-temperatures\.tsv$/ {
            if (NF==4) emit(($2=="idle" ? "before" : $2),$1,"","DIMM","BMC",$3,$4,"IPMI")
            next
        }
        FILENAME ~ /burnin-tt\/temperatures\.tsv$/ {
            if (NF==4) emit("load",$1,"","NPU","Tenstorrent chip " $2,"Core",$3,"TT-Burnin")
            next
        }
        wide && NF==cols {
            elapsed=($1 ~ /^[0-9]+(\.[0-9]+)?$/ ? $1 : "")
            for (i=2; i<=cols; i++) {
                if (headers[i] !~ /^(CPU|GPU|[Nn][Vv][Mm][Ee]).*\(C\)$/) continue
                category=(headers[i] ~ /^CPU/ ? "CPU" : (headers[i] ~ /^GPU/ ? "GPU" : "NVMe"))
                sensor=headers[i]; sub(/\(C\)$/, "", sensor)
                emit("load",(elapsed=="" ? $1 : ""),elapsed,category,"",sensor,$i,"gadget-burn")
            }
            next
        }
        !wide && NF==4 {
            if ($2=="RNGD") emit("load",$1,"","NPU",$3,"Core",$4,"furiosa-smi")
            else emit("load",$1,"",$2,"",$3,$4,($2=="CPU" ? "sensors" : "nvidia-smi"))
        }
    ' "${inputs[@]}"
}

collect_log_bundle() {
    local id=32_log_bundle raw=raw/32_log_bundle.log work path name mime size
    local status=collected summary= attachments='[]' grabber_failure= inventory_ready=0
    local -a files=(attachments/log-grabber.tar.gz attachments/installed-packages.tsv attachments/var-log.tar.gz)
    mkdir -p -- "$run_dir/attachments"
    work=$(mktemp -d -- "$run_dir/.log-collection.XXXXXXXX")
    : > "$run_dir/$raw"

    if collect_grabber_archive "$work" "$run_dir/$raw"; then
        summary='Log-Grabber 진단 아카이브 수집 완료'
    else
        status=error
        summary="Log-Grabber 진단 아카이브 미수집 · $grabber_failure"
    fi
    if collect_package_inventory "$work" "$run_dir/$raw"; then
        inventory_ready=1
        summary+=$'\n'"설치 패키지 수집 완료 · $(( $(wc -l < "$run_dir/attachments/installed-packages.tsv") - 2 ))개"
    else
        status=error
        summary+=$'\n설치 패키지 미수집 · 원본 확인'
    fi
    if [[ $inspection_type == software ]]; then
        if (( inventory_ready )); then
            collect_additional_packages "$run_dir/attachments/installed-packages.tsv" "$work"
        else
            write_result 34_additional_packages not_collected '설치 패키지 전체 목록을 먼저 수집해야 합니다.'
        fi
    fi
    if collect_var_log_archive "$work" "$run_dir/$raw"; then
        summary+=$'\n/var/log 수집 완료'
    else
        status=error
        summary+=$'\n/var/log 수집 오류 또는 경고 · 원본 확인'
    fi
    if collect_event_attachment "$work" "$run_dir/$raw" 30_dmesg dmesg.log '커널 로그 없음' dmesg --color=never -T; then
        files+=(attachments/dmesg.log)
    else
        status=error
        summary+=$'\n커널 로그 수집 오류 · 원본 확인'
    fi
    if collect_event_attachment "$work" "$run_dir/$raw" 31_sel ipmi-sel.log 'IPMI SEL 이벤트 없음' ipmitool sel elist; then
        files+=(attachments/ipmi-sel.log)
    else
        status=error
        summary+=$'\nIPMI SEL 원본 수집 오류 · 원본 확인'
    fi
    if has_accelerator nvidia; then
        if ! collect_inspection_diagnostics "$work" 1 0 2>&1 | tee -a -- "$run_dir/$raw" >&2; then
            status=error
            summary+=$'\nNVIDIA 진단 수집 오류 · 원본 확인'
        fi
    fi
    if [[ -f $work/nvidia-bug-report.log ]] &&
        ! gzip -f -- "$work/nvidia-bug-report.log" 2>> "$run_dir/$raw"; then
        status=error
        summary+=$'\nNVIDIA 버그 리포트 압축 오류 · 원본 확인'
    fi
    for name in nvidia-bug-report.log.gz nvidia-bug-report.log; do
        [[ -f $work/$name ]] || continue
        if mv -fT -- "$work/$name" "$run_dir/attachments/$name" 2>> "$run_dir/$raw"; then
            files+=("attachments/$name")
        else
            status=error
            summary+=$'\n'"첨부 저장 실패: $name"
        fi
    done

    name=burnin-temperatures.csv
    if write_burnin_temperature_csv > "$work/$name" 2>> "$run_dir/$raw" &&
        { [[ $(wc -l < "$work/$name") -le 1 ]] ||
          mv -fT -- "$work/$name" "$run_dir/attachments/$name" 2>> "$run_dir/$raw"; }; then
        if [[ ! -e $work/$name ]]; then
            files+=("attachments/$name")
            rm -f -- "$run_dir/attachments/"{burnin-dimm-temperatures.tsv,burnin-rngd-temperatures.csv,burnin-tt-temperatures.tsv}
        fi
    else
        status=error
        summary+=$'\n온도표 첨부 저장 실패 · 원본 확인'
    fi
    rm -f -- "$work/$name"

    for path in "${files[@]}"; do
        [[ -f $run_dir/$path ]] || continue
        name=${path##*/}
        chmod 640 -- "$run_dir/$path"
        size=$(stat -c %s -- "$run_dir/$path")
        mime=application/gzip
        if [[ $name == *.tsv ]]; then mime=text/tab-separated-values; fi
        if [[ $name == *.csv ]]; then mime=text/csv; fi
        if [[ $name == *.log ]]; then mime=text/plain; fi
        summary+=$'\n'"첨부: $path ($size bytes)"
        attachments=$(jq -c --arg path "$path" --arg name "$name" --arg type "$mime" --argjson size "$size" \
            '. + [{path:$path, filename:$name, media_type:$type, size_bytes:$size}]' <<< "$attachments")
    done
    # Delete only this run's temporary collection files, including invalid archives.
    rm -f -- "$work"/{grabber.stdout,grabber.stderr,grabber.contents,log-grabber.tar.gz,installed-packages.tsv,packages.stderr,os-package-keys,var-log.stdout,var-log.stderr,var-log.tar.gz,grabber-setup.stdout,grabber-setup.stderr,dmesg.log,dmesg.log.stderr,nvidia-bug-report.log.gz,nvidia-bug-report.log,ipmi-sel.log,ipmi-sel.log.stderr}
    rmdir -- "$work" 2>/dev/null || :
    printf '\n%s\n' "$summary" >&2
    write_result "$id" "$status" "$summary" "$raw" '' "$attachments"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    source "$(dirname -- "${BASH_SOURCE[0]}")/steps.sh"
    run_step_entry "${BASH_SOURCE[0]}" logs "$@"
fi
