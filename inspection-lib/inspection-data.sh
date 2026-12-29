write_bios_settings() {
    local raw=$1 details
    details=$(awk -F ': ' '
        /^[^[:space:]]/ {section=$0}
        section=="BIOS Information" {
            if ($1 ~ /^[[:space:]]+Version$/ && !version) version=$2
            if ($1 ~ /^[[:space:]]+Release Date$/ && !released) released=$2
        }
        section=="Base Board Information" {
            if ($1 ~ /^[[:space:]]+Manufacturer$/ && !manufacturer) manufacturer=$2
            if ($1 ~ /^[[:space:]]+Product Name$/ && !model) model=$2
        }
        END {
            if (model) printf "메인보드 | %s%s%s\n",manufacturer,(manufacturer ? " " : ""),model
            printf "BIOS 버전 | %s\n",(version ? version : "미수집")
            if (released) printf "BIOS 날짜 | %s\n",released
        }' "$run_dir/$raw")
    write_result 19_bios manual "$details"$'\n\n''BIOS 화면에서 ACS 및 Resizable BAR 설정을 확인하세요.' "$raw"
}

# Optional hardware evidence for the inspection data export.
capture_inspection_data_hardware() {
    local gen fields board_data=raw/data-board-cpu.log
    run_command 30 "$run_dir/$board_data" "$run_dir/raw/data-board-cpu.stderr" dmidecode -t 0,2,4 || :
    write_bios_settings "$board_data"
    if ! has_accelerator nvidia; then return 0; fi
    for gen in pcie.link.gen.gpucurrent pcie.link.gen.current; do
        fields="index,name,serial,uuid,pci.bus_id,vbios_version,temperature.gpu,$gen,pcie.link.gen.max,pcie.link.width.current,pcie.link.width.max,ecc.errors.uncorrected.aggregate.total"
        if run_command 30 "$run_dir/raw/data-gpus.csv" "$run_dir/raw/data-gpus.stderr" \
            nvidia-smi "--query-gpu=$fields" --format=csv,noheader && [[ -s $run_dir/raw/data-gpus.csv ]]; then break; fi
    done
    run_command 30 "$run_dir/raw/data-gpu-topo.txt" "$run_dir/raw/data-gpu-topo.stderr" nvidia-smi topo -m || :
    run_command 30 "$run_dir/raw/data-nvlink.txt" "$run_dir/raw/data-nvlink.stderr" nvidia-smi nvlink -s || :
}

inspection_component_rows() {
    local path="$run_dir/raw/data-board-cpu.log"
    if [[ -s $path ]]; then
        awk -F ': ' -v OFS='\t' '
            function emit() {
                if (kind=="CPU" && model!="" && status ~ /^Populated/) print kind,location,model,serial,""
                if (kind=="Mainboard" && model!="") print kind,"Base Board",model,serial,""
                model=location=status=serial=""
            }
            /^Processor Information$/ {emit();kind="CPU";next}
            /^Base Board Information$/ {emit();kind="Mainboard";next}
            /^Handle / {emit();kind="";next}
            /^[[:space:]]+Socket Designation:/ {location=$2}
            /^[[:space:]]+Version:/ && kind=="CPU" {model=$2}
            /^[[:space:]]+Product Name:/ && kind=="Mainboard" {model=$2}
            /^[[:space:]]+Status:/ {status=$2}
            /^[[:space:]]+Serial Number:/ {serial=$2}
            END{emit()}' "$path"
    fi
    if [[ -s $run_dir/raw/06_memory.log ]]; then
        awk -F ': ' -v OFS='\t' '
            function emit() {
                if (size ~ /^[0-9]+ [MG]B$/) print "DIMM", (bank=="" ? slot : bank " / " slot), size " " vendor " " part, sn, speed
                slot=bank=size=vendor=part=sn=speed=""
            }
            /^Memory Device$/ {emit()}
            /^[[:space:]]+Locator:/ {slot=$2}
            /^[[:space:]]+Bank Locator:/ {bank=$2}
            /^[[:space:]]+Size:/ {size=$2}
            /^[[:space:]]+Manufacturer:/ {vendor=$2}
            /^[[:space:]]+Part Number:/ {part=$2}
            /^[[:space:]]+Serial Number:/ {sn=$2}
            /^[[:space:]]+Configured Memory Speed:/ {speed=$2}
            END{emit()}' "$run_dir/raw/06_memory.log"
    fi
    if [[ -s $run_dir/raw/07_storage.log ]]; then
        jq -r '.blockdevices[] | select(.type=="disk") |
            ["Storage",.name,(.model // "-"),(.serial // ""),(.size|tostring)] | join("\t")' "$run_dir/raw/07_storage.log" 2>/dev/null || :
    fi
    if [[ -s $run_dir/raw/data-gpus.csv ]]; then
        awk -F ',[[:space:]]*' -v OFS='\t' '$1 ~ /^[0-9]+$/ && NF==12 {print "GPU",$5,$2,$3,""}' "$run_dir/raw/data-gpus.csv"
    fi
    # raw/10_other_pci.log는 lspci 원문이다. 표는 기존 제외 규칙을 적용한 보고서에서 읽는다.
    path="$run_dir/10_other_pci.log"
    if [[ -s $path ]]; then
        awk -F '[[:blank:]]+[|][[:blank:]]+' -v OFS='\t' '
            {sub(/[[:blank:]]+$/,"",$1); sub(/^[[:blank:]]+/,"",$3)}
            $1=="PCIe 스위치" {print "PCIe",$2,$3,"",""}
            $1=="InfiniBand" {print "InfiniBand",$2,$3,"",""}
            $1=="RDMA NIC" {print "NIC",$2,$3,"",""}
            $1=="RAID" {print "RAID",$2,$3,"",""}
            $1=="SAS HBA" {print "HBA",$2,$3,"",""}' "$path"
    fi
}

# 장착 부품 시리얼을 한 항목(35_component_serials)으로 모은다. 확장카드는 기존 PCIe
# 보고서에서 모델과 주소를 읽는다. 앱 export(hw/serials.csv)와 같은 행 소스를 쓰고,
# CPU 시리얼은 펌웨어가 SMBIOS에 제공할 때만 채운다. 원본 결측은 결과 상태에 남긴다.
collect_component_serials() {
    local raw=raw/35_component_serials.log rows missing= status=collected table
    rows=$(inspection_component_rows) || rows=
    [[ -s $run_dir/raw/data-board-cpu.log ]] || missing+='CPU·메인보드(data-board-cpu.log 없음) '
    [[ -s $run_dir/raw/06_memory.log ]] || missing+='DIMM(06_memory.log 없음) '
    [[ -s $run_dir/raw/07_storage.log ]] || missing+='Storage(07_storage.log 없음) '
    if has_accelerator nvidia && [[ ! -s $run_dir/raw/data-gpus.csv ]]; then
        missing+='GPU(data-gpus.csv 없음) '
    fi
    if [[ -z $rows ]]; then
        write_result 35_component_serials error "부품 시리얼을 읽을 원본 로그가 없습니다.${missing:+ · 결측: ${missing% }}"
        return 0
    fi
    table=$(
        printf '카테고리 | 위치 | 부품 | 시리얼 | 비고\n'
        if [[ -n $serial && $serial != unknown ]]; then
            printf 'System | - | 검수 S/N | %s | 실행 매니페스트\n' "$serial"
        else
            printf 'System | - | 검수 S/N | - | 매니페스트 S/N 확인 필요\n'
        fi
        # 행의 빈 시리얼 필드는 탭 압축이 없는 awk로 렌더링한다 (bash read면 다음 열이 밀린다)
        printf '%s\n' "$rows" | awk -F '\t' 'NF {printf "%s | %s | %s | %s | %s\n", $1, ($2==""?"-":$2), $3, ($4==""?"-":$4), $5}'
        printf '\n비고: CPU 시리얼은 펌웨어가 SMBIOS를 통해 제공하는 경우에만 표시됩니다.\n'
        if [[ -n $missing ]]; then
            printf '결측 원본: %s\n' "${missing% }"
        fi
    )
    printf '%s\n' "$table" > "$run_dir/$raw"
    if [[ -n $missing ]]; then
        status=error
    fi
    write_result 35_component_serials "$status" "$table" "$raw"
    return 0
}

inspection_sections() {
    local measured=$1 title item path
    if (( ! measured )); then printf '측정 조건 · --no-load (유휴)\n'; fi
    if [[ -s $run_dir/raw/data-board-cpu.log ]]; then
        printf '\n▌시스템 / 메인보드\n'
        awk -F ': ' '
            /^Handle / {section=""}
            /^BIOS Information$/ {section="BIOS"}
            /^Base Board Information$/ {section="board"}
            /^[[:space:]]+Version:/ && section=="BIOS" {print "   BIOS  " $2}
            /^[[:space:]]+Product Name:/ && section=="board" {print "   메인보드  " $2}
            /^[[:space:]]+Serial Number:/ && section=="board" {print "   보드 S/N  " $2}
        ' "$run_dir/raw/data-board-cpu.log"
    fi
    while IFS=$'\t' read -r title item; do
        path="$run_dir/$item.log"
        [[ -r $path ]] || continue
        printf '\n▌%s\n' "$title"
        if [[ $item == 05_cpu && -s $run_dir/raw/05_cpu.log ]]; then
            awk -F: '{sub(/^[[:space:]]+/,"",$2)}
                $1=="Socket(s)" {print "   Socket  " $2}
                $1=="Core(s) per socket" {print "   Core/Socket  " $2}
                $1=="CPU(s)" {print "   Total Thread  " $2}
                $1=="CPU max MHz" {print "   Max MHz  " $2}' "$run_dir/raw/05_cpu.log"
        fi
        if [[ $item == 08_gpu ]]; then
            sed -nE 's/.*(KMD|Driver) Version:[[:space:]]*([0-9.]+).*/   Driver  \2/p' "$path"
        fi
        if [[ $item == 06_memory && -s $run_dir/raw/06_memory.log ]]; then
            awk '/^[[:space:]]+Size: [0-9]+ [MG]B$/ {
                total+=$2*($3=="GB" ? 1024 : 1)
            } END {if(total) printf "   Total  %g GB\n",total/1024}' "$run_dir/raw/06_memory.log"
        fi
        if [[ $item == 12_pcie ]]; then
            awk -F '[[:blank:]]+[|][[:blank:]]+' '
                BEGIN {n=split("2.5 5 8 16 32 64 128",speed," ")}
                (NF==7 || NF==8) && $1 ~ /^[0-9]+$/ && $2 ~ /^[[:xdigit:]:]+\.[0-7]$/ &&
                    ($4 in speed) && ($5 in speed) && $6 ~ /^[0-9]+$/ && $7 ~ /^[0-9]+$/ {
                    sub(/^00000000:/,"0000:",$2)
                    printf "%s  3D controller  Speed %sGT/s, Width x%s  Speed %sGT/s, Width x%s\n",$2,speed[$4],$6,speed[$5],$7
                }' "$path"
        fi
        if [[ $item == 13_network ]]; then
            awk -F '[[:blank:]]+[|][[:blank:]]+' 'tolower($2)=="up" {print "   " $1 " up " $3}' "$path"
        fi
        cat -- "$path"
    done <<'SECTIONS'
CPU 정보	05_cpu
Memory 정보	06_memory
Storage 정보	07_storage
GPU 정보	08_gpu
InfiniBand	09_infiniband
기타 추가 부품 (GPU·NIC·RAID·IB 제외 PCIe 장치)	10_other_pci
RAID 볼륨 상태	11_raid_status
PCIe 연결 상태	12_pcie
Network 상태	13_network
USB 포트 상태	14_usb
PSU 상태	15_psu
SECTIONS
}

inspection_sensor_csv() {
    [[ -s $run_dir/burnin/gadget-burn.csv ]] || return 0
    LC_ALL=C awk -F, '
        /^#/ {next}
        /^timestamp,/ {
            for(i=1;i<=NF;i++) col[$i]=i
            if(!("gpu_id" in col && "elapsed_sec" in col && "util_pct" in col && "temp_edge_c" in col)) exit
            next
        }
        ("gpu_id" in col) && $(col["gpu_id"]) ~ /^[0-9]+$/ && $(col["elapsed_sec"]) ~ /^[0-9]+$/ {
            gpu=$(col["gpu_id"]); t=$(col["elapsed_sec"])
            if(!(gpu in seen)) {seen[gpu]=1; devices[++n]=gpu}
            if(!(t in samples)) {samples[t]=1; times[++len]=t}
            util[t,gpu]=$(col["util_pct"])
            temp[t,gpu]=$(col["temp_edge_c"])
            if ("throttle" in col) {
                value=$(col["throttle"])
                if (value=="none") throttle[t,gpu]=0
                else if (value=="thermal" || value=="power") throttle[t,gpu]=1
            }
        }
        END {
            if(!n) exit
            printf "Elapsed(s)"
            for(i=1;i<=n;i++) {
                printf ",GPU%s_Util(%%),GPU%s_Temp(C)", devices[i], devices[i]
                if ("throttle" in col) printf ",GPU%s_Throttle",devices[i]
            }
            printf "\n"
            for(j=1;j<=len;j++) {
                t=times[j]; printf "%s",t
                for(i=1;i<=n;i++) {
                    printf ",%s,%s", util[t,devices[i]],temp[t,devices[i]]
                    if ("throttle" in col) printf ",%s",throttle[t,devices[i]]
                }
                printf "\n"
            }
        }' "$run_dir/burnin/gadget-burn.csv"
}

export_inspection_data() (
    local file result_stage=${1:-}
    work=$(mktemp -d -- "$run_dir/.inspection-data.XXXXXXXX") || return
    trap 'rm -rf -- "$work"' EXIT
    inspection_component_rows | jq -Rn '
        [inputs | split("\t") | select(length==5)
         | if (.[3] | test("^(unknown|not specified|not available|none|n/a|\\[n/a\\]|0+)$"; "i"))
           then .[3]="" else . end
         | {category:.[0],location:.[1],item:.[2],serial:.[3],note:.[4]}]
    ' > "$work/components" || return
    {
        printf 'category,location,item,serial,note\n'
        jq -r '.[] | [.category,.location,.item,.serial,.note] | @csv' "$work/components"
    } > "$work/serials" || return
    inspection_sensor_csv > "$work/sensors" || return
    if [[ -s $work/sensors ]]; then
        inspection_sections 1 > "$work/report" || return
    else
        inspection_sections 0 > "$work/report" || return
    fi
    : > "$work/burn"
    if [[ -r $run_dir/burnin/burn.log ]]; then cat -- "$run_dir/burnin/burn.log" > "$work/burn"; fi
    for file in gpus.csv gpu-topo.txt nvlink.txt; do
        if [[ -r $run_dir/raw/data-$file ]]; then
            cat -- "$run_dir/raw/data-$file" > "$work/$file"
        else
            : > "$work/$file"
        fi
    done
    jq --slurpfile components "$work/components" --rawfile serials_csv "$work/serials" --rawfile inspect_log "$work/report" \
        --rawfile sensor_csv "$work/sensors" --rawfile burn_log "$work/burn" \
        --rawfile gpu_detail_csv "$work/gpus.csv" --rawfile nvlink_topo "$work/gpu-topo.txt" \
        --rawfile nvlink_status "$work/nvlink.txt" --arg result_stage "$result_stage" '
        (if $result_stage!="" then .stage=$result_stage else . end) |
        {components:$components[0], serials_csv:$serials_csv, inspect_log:$inspect_log, sensor_csv:$sensor_csv, burn_log:$burn_log,
         gpu_detail_csv:$gpu_detail_csv, nvlink_topo:$nvlink_topo, nvlink_status:$nvlink_status,
         burned:($sensor_csv!=""), rc:(if .stage=="ready_for_review" then 0 elif .stage=="tests_failed" then 2 else null end),
         inspection:{serial,case_id,hostname,inspection_type,release_type,started_at,finished_at,stage,items}}
        ' "$manifest" > "$work/inspection-data.json" || return
    mv -fT -- "$work/inspection-data.json" "$run_dir/inspection-data.json"
)

# File layout read by the existing hardware inspection client.
write_functest_files() (
    local data=$1 destination=$2 spec key file
    stage=$(mktemp -d -- "${destination%/*}/.hardware.XXXXXXXX") || return
    trap 'rm -rf -- "$stage"' EXIT
    jq -e '(.serials_csv | type=="string" and length>0) and (.inspect_log | type=="string" and length>0)' \
        "$data" >/dev/null || return
    mkdir -m 750 -- "$stage/hw" "$stage/gpu" || return
    for spec in serials_csv:hw/serials.csv inspect_log:hw/inspect.log gpu_detail_csv:gpu/gpu_list.csv \
        nvlink_topo:gpu/topo.txt nvlink_status:gpu/nvlink_status.txt; do
        key=${spec%%:*}; file=${spec#*:}
        jq -j --arg key "$key" '.[$key] // ""' "$data" > "$stage/$file" || return
    done
    if jq -e '.sensor_csv!="" or .burn_log!=""' "$data" >/dev/null; then
        mkdir -m 750 -- "$stage/burnin_result" || return
        jq -j '.sensor_csv' "$data" > "$stage/burnin_result/GPU_CPU_samples.csv" || return
        jq -j '.burn_log' "$data" > "$stage/burnin_result/gadget_burn.log" || return
    fi
    chmod 2750 -- "$stage" || return
    mv -nT -- "$stage" "$destination" || return
    [[ ! -e $stage ]] || return 1
    if [[ -n ${manycore_operator:-} ]]; then
        find -P "$destination" -type f -exec chown --no-dereference -- "$manycore_operator_uid:$manycore_operator_gid" '{}' +
    fi
)

# Update the review path only after an archive has been exported successfully.
publish_inspection_view() (
    local target=$1 destination="$case_dir/$inspection_type" work legacy=
    work=$(mktemp -d -- "$case_dir/.view.XXXXXXXX") || return
    trap 'rm -f -- "$work/view"; rmdir -- "$work"' EXIT
    ln -s -- "$target" "$work/view" || return
    if [[ -d $destination && ! -L $destination ]]; then
        check_result_path "$destination" && ! mountpoint -q -- "$destination" || return 1
        legacy=$(mktemp -d -- "$case_dir/raw/legacy-$inspection_type.XXXXXXXX") || return
        if ! chmod --reference="$case_dir/raw" -- "$legacy" ||
            ! mv -T -- "$destination" "$legacy/$inspection_type"; then
            rmdir -- "$legacy"
            return 1
        fi
    elif [[ -e $destination && ! -L $destination ]]; then
        return 1
    fi
    if ! mv -fT -- "$work/view" "$destination"; then
        if [[ -n $legacy ]]; then mv -T -- "$legacy/$inspection_type" "$destination"; fi
        return 1
    fi
)

write_cross_check() (
    local type hardware software data stamp
    [[ $serial != unknown ]] || return 0
    for type in hardware software; do
        data=
        if [[ $type == "$inspection_type" ]]; then
            data="$run_dir/inspection-data.json"
        elif [[ -L $case_dir/$type ]]; then
            stamp=$(readlink -- "$case_dir/$type") || return
            stamp=${stamp#raw/}
            stamp=${stamp%%/*}
            if [[ $stamp =~ ^[0-9]{8}T[0-9]{15}Z$ ]]; then
                data="$case_dir/raw/$stamp/inspection-data.json"
            fi
        fi
        if [[ ! -r $data ]]; then return 0; fi
        printf -v "$type" '%s' "$data"
    done
    jq -n --slurpfile hw "$hardware" --slurpfile sw "$software" '
        def inventory:
          .components | map(select(.serial!="") | {category, serial:(.serial | ascii_upcase)})
          | group_by([.category,.serial]) | map(.[0]+{count:length});
        $hw[0] as $h | $sw[0] as $s
        | ($h | inventory) as $a | ($s | inventory) as $b
        | {serial:$h.inspection.serial,
           hardware:{started_at:$h.inspection.started_at,case_id:$h.inspection.case_id},
           software:{started_at:$s.inspection.started_at,case_id:$s.inspection.case_id},
           hardware_only_or_count_changed:($a-$b),
           software_only_or_count_changed:($b-$a),
           without_serial:{hardware:[$h.components[] | select(.serial=="")],
                           software:[$s.components[] | select(.serial=="")]} }
    ' > "$run_dir/.cross-check.tmp" || return
    mv -fT -- "$run_dir/.cross-check.tmp" "$run_dir/cross-check.json"
)

publish_inspection_outputs() {
    local target="raw/${run_dir##*/}"
    if [[ ${run_dir%/*} != "$case_dir/raw" ]]; then
        # A saved run from before timestamped archives stays in its original location.
        update_manifest --arg release "$release_type" '.inspection_type="software" | .release_type=$release' || return
        export_inspection_data "${1:-ready_for_review}" || return
        printf 'SW 검수 자료 %s\n' "$run_dir" >&2
        return 0
    fi
    export_inspection_data "${1:-ready_for_review}" || return
    if [[ $inspection_type == hardware ]]; then
        write_functest_files "$run_dir/inspection-data.json" "$run_dir/hardware" || return
        ln -s -- ../manifest.json "$run_dir/hardware/manifest.json" || return
        target+=/hardware
    fi
    update_manifest --arg type "$inspection_type" --arg archive "raw/${run_dir##*/}" '
        .outputs = {type:$type, directory:$type, archive:$archive, data:"inspection-data.json"}' || return
    write_cross_check || return
    publish_inspection_view "$target" || return
    if [[ -f $run_dir/cross-check.json ]]; then
        ln -s -- "raw/${run_dir##*/}/cross-check.json" "$run_dir/.cross-check.link" || return
        mv -fT -- "$run_dir/.cross-check.link" "$case_dir/cross-check.json" || return
    fi
    printf '검수 자료 %s\n실행 이력 %s\n' "$case_dir/$inspection_type" "$run_dir" >&2
}

regenerate_report() {
    local candidate
    case_dir=$(result_directory)
    [[ -d $case_dir ]] && check_root_path "$case_dir" && check_root_path "$case_dir/raw" || die '검수 이력 경로를 확인하세요.'
    lock_results "$output" || return 2
    manifest=
    for candidate in "$case_dir"/raw/[0-9]*T*/manifest.json; do
        [[ -f $candidate && -r ${candidate%/*}/06_memory.log ]] || continue
        check_root_path "${candidate%/*}" && check_root_path "$candidate" || die '검수 이력 소유권을 확인하세요.'
        if jq -e --arg sn "$serial" --arg type "$inspection_type" '.serial==$sn and .inspection_type==$type and (.stage=="ready_for_review" or .stage=="tests_failed")' "$candidate" >/dev/null; then
            manifest=$candidate
        fi
    done
    [[ -n $manifest ]] || die '보고서를 만들 기존 장비 수집 결과가 없습니다.'
    run_dir=${manifest%/*}
    host=$(jq -er '.hostname' "$manifest") || return 2
    run_started_at=$(jq -er '.started_at' "$manifest") || return 2
    release_type=$(jq -er '.release_type' "$manifest") || return 2
    export_inspection_data || return 2
    publish_manycore_result || return 2
    printf '보고서: %s/inspection-data.json\n' "$run_dir"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    exec bash "$(dirname -- "${BASH_SOURCE[0]}")/../run-inspection.sh" report "$@"
fi
