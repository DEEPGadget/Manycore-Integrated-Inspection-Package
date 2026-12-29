#!/usr/bin/env bash
# The standalone command lets timeout manage each nvidia-smi process.
gpu_capture() {
    capture "$1" "$2" 30 nvidia-smi "--query-gpu=$3" --format=csv,noheader,nounits
}
cpu_view() { awk -F: '$1 ~ /^(Model name|Socket\(s\)|Core\(s\) per socket|Thread\(s\) per core|CPU\(s\))$/'; }
csv_view() { awk -F', *' 'NF>1 {gsub(/, */, " | "); print; n++} END {if (!n) exit 1}'; }
pcie_gpu_view() {
    awk -F ',[[:space:]]*' '
        NF>=8 && $1 ~ /^[0-9]+$/ {
            if (!rows++) print "GPU | PCI 주소 | 사용률 % | 현재 Gen | 최대 Gen | 현재 폭 | 최대 폭 | 장치 이름"
            address=$2
            if (length(address)==16) sub(/^0000/,"",address)
            name=$8
            for (i=9;i<=NF;i++) name=name ", " $i
            sub(/^"/,"",name); sub(/"$/,"",name)
            printf "%s | %s | %s | %s | %s | %s | %s | %s\n",$1,address,$3,$4,$5,$6,$7,name
        }
        END {if (!rows) exit 1}'
}
persistence_view() { printf 'GPU | Persistence Mode\n'; csv_view; }
# software 검수에서 persistence mode가 비활성이면 부팅 시 nvidia-smi -pm 1을 자동 적용하는
# 유닛(setup/nvidia-persistence.service)을 설치·활성화한다. nvidia-persistenced가 간혹
# 동작하지 않는 장비 대비용. 명시적인 신규 SW run만 호스트 변경을 허용한다.
# 인자: $1 유닛 설치 디렉터리(기본 /etc/systemd/system — 검증용 재지정 가능).
remediate_nvidia_persistence() {
    allow_host_changes || return 0
    local unit_dir=${1:-/etc/systemd/system}
    local raw=$run_dir/raw/24_persistence.log
    local unit_src=$script_dir/setup/nvidia-persistence.service
    local unit_name=nvidia-persistence.service
    local idx pstate total=0 disabled=0 na=0
    local orig_body action fail= unit_output post_csv post_view post status=collected
    [[ -s $raw ]] || return 0
    while IFS=',' read -r idx pstate; do
        pstate=${pstate//[[:space:]]/}
        [[ -n $idx ]] || continue
        total=$(( total + 1 ))
        case $pstate in
            Enabled) ;;
            Disabled) disabled=$(( disabled + 1 )) ;;
            *) na=$(( na + 1 )) ;;
        esac
    done < "$raw"
    (( disabled > 0 )) || return 0
    orig_body=$(persistence_view < "$raw") || orig_body='원본 상태 확인 불가'
    if (( EUID != 0 )) || ! command -v systemctl >/dev/null 2>&1; then
        write_result 24_persistence collected \
            "$orig_body"$'\n\n자동 조치 생략: 관리자 권한 또는 systemctl 없음' "raw/24_persistence.log"
        return 0
    fi
    printf 'persistence mode 비활성 %s장 · 부팅 자동 적용 유닛 설치\n' "$disabled" >&2
    action=$'\n자동 조치 (software 검수):\n'
    action+="persistence mode 비활성 GPU ${disabled}장 감지 (전체 ${total}장)"$'\n'
    if (( na > 0 )); then action+="미지원(N/A) ${na}장은 조치 대상 제외"$'\n'; fi
    action+="$unit_src를 $unit_dir/$unit_name에 설치"$'\n'
    action+="systemctl daemon-reload · enable (부팅 자동 적용) · restart (즉시 재적용)"$'\n'
    # RemainAfterExit=yes 유닛은 이미 active (exited)면 start로 재실행되지 않는다.
    if [[ ! -r $unit_src ]]; then
        fail="설치 유닛을 읽을 수 없음: $unit_src"
    elif ! unit_output=$(install -m 0644 -- "$unit_src" "$unit_dir/$unit_name" 2>&1); then
        fail="유닛 설치 실패: $unit_output"
    elif ! unit_output=$(systemctl daemon-reload 2>&1); then
        fail="daemon-reload 실패: $unit_output"
    elif ! unit_output=$(systemctl enable "$unit_name" 2>&1); then
        fail="enable 실패: $unit_output"
    elif ! unit_output=$(systemctl restart "$unit_name" 2>&1); then
        fail="restart 실패: $unit_output"
    fi
    if [[ -n $fail ]]; then
        write_result 24_persistence error "$orig_body"$'\n\n'"$action$fail" "raw/24_persistence.log"
        printf 'persistence 자동 조치 실패: %s\n' "$fail" >&2
        return 0
    fi
    if post_csv=$(timeout -k 5 30 nvidia-smi --query-gpu=index,persistence_mode --format=csv,noheader,nounits 2>&1); then
        post_view=$(csv_view <<< "$post_csv")
        post=$'\n조치 후 상태:\nGPU | Persistence Mode\n'"$post_view"
        if grep -q 'Disabled' <<< "$post_view"; then
            status=error
            action+=$'조치 후에도 비활성 GPU 있음 · 드라이버·장비 상태 확인 필요\n'
        fi
    else
        status=error
        post=$'\n조치 후 상태 재조회 실패: '"$post_csv"
    fi
    write_result 24_persistence "$status" "$orig_body"$'\n'"$action$post" "raw/24_persistence.log"
    return 0
}
# Keep empty TSV fields in place. The fourth field is the component serial.
normalize_component_serials() {
    awk -F '\t' -v OFS='\t' '{
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", $4)
        if (tolower($4) ~ /^(unknown|not specified|not available|not applicable|none|n\/a|\[n\/a\]|0+|default string|to be filled by o\.e\.m\.)$/) $4=""
        print
    }'
}

dimm_rows() {
    awk -F ':[[:blank:]]*' -v OFS='\t' '
        function emit() {
            if (size ~ /^[0-9]+ [KMGT]B$/ && size+0>0) print slot,bank,size,sn,speed,vendor,part
            slot=bank=size=sn=speed=vendor=part=""
        }
        /^Memory Device$/ {emit(); active=1; next}
        /^Handle / {emit(); active=0; next}
        !active {next}
        {sub(/[[:space:]]+$/,"",$2)}
        /^[[:space:]]+Locator:/ {slot=$2}
        /^[[:space:]]+Bank Locator:/ {bank=$2}
        /^[[:space:]]+Size:/ {size=$2}
        /^[[:space:]]+Manufacturer:/ {vendor=$2}
        /^[[:space:]]+Part Number:/ {part=$2}
        /^[[:space:]]+Serial Number:/ {sn=$2}
        /^[[:space:]]+Configured (Memory |Clock )?Speed:/ {speed=$2}
        END {emit()}'
}

memory_view() {
    dimm_rows | normalize_component_serials | awk -F '\t' '
        NR==1 {print "슬롯 | Bank Locator | 용량 | 속도 | 제조사 | S/N"}
        {print $1 " | " ($2=="" ? "-" : $2) " | " $3 " | " $5 " | " $6 " | " ($4=="" ? "-" : $4)}'
}
storage_view() {
    jq -er '.blockdevices | map(select(.type == "disk"))
        | if length==0 then "검수 대상 저장장치 없음" else
          "장치 | 모델 | 용량 (bytes) | S/N | 연결", (.[] |
           [.name,.model,.size,.serial,.tran] | map(. // "-" | tostring) | join(" | ")) end'
}

inspection_media_disks() {
    local boot
    if [[ ${os_context:-} == test-ssd ]]; then
        boot=$(findmnt -n -o MAJ:MIN --mountpoint /) || boot=
        boot=${boot//[[:space:]]/}
        if [[ $boot =~ ^[0-9]+:[0-9]+$ ]]; then
            lsblk -srn -o NAME,TYPE -- "/dev/block/$boot" 2>/dev/null |
                awk '$2=="disk" {print $1}'
        fi
    fi
    lsblk -J -o NAME,TYPE,TRAN,LABEL | jq -r '
        .blockdevices[] | select(.type=="disk" and .tran=="usb")
        | select(any(.children[]?; ((.label // "") | ascii_downcase) | .=="ventoy" or .=="vtoyefi"))
        | .name'
}

inspection_media_pcie_addresses() {
    local disk node address
    while IFS= read -r disk; do
        # USB and SATA disks can share a controller with inspected devices.
        [[ $disk =~ ^nvme[0-9]+n[0-9]+$ ]] || continue
        node=$(readlink -e -- "/sys/class/block/$disk") || continue
        while [[ $node == /sys/* ]]; do
            address=${node##*/}
            if [[ $address =~ ^[[:xdigit:]]{4}:[[:xdigit:]]{2}:[[:xdigit:]]{2}\.[0-7]$ ]]; then
                printf '%s\n' "$address"
                break
            fi
            node=${node%/*}
        done
    done
}

inspection_media_usb_addresses() {
    local disk node bus device
    for disk in "$@"; do
        node=$(readlink -e -- "/sys/class/block/$disk") || continue
        while [[ $node == /sys/* ]]; do
            if [[ -r $node/busnum && -r $node/devnum ]]; then
                IFS= read -r bus < "$node/busnum" && IFS= read -r device < "$node/devnum" || break
                if [[ $bus =~ ^[0-9]+$ && $device =~ ^[0-9]+$ ]]; then
                    printf '%d:%d\n' "$((10#$bus))" "$((10#$device))"
                fi
                break
            fi
            node=${node%/*}
        done
    done
}

collect_inspection_storage() {
    capture 07_storage storage_view 30 bash -o pipefail -c '
        lsblk -Jbd -o NAME,TYPE,SIZE,MODEL,SERIAL,TRAN | jq --args "$@"
    ' bash '
        $ARGS.positional as $excluded
        | .blockdevices |= map(select(
            (.name as $name | ($excluded | index($name)) == null)
            and ((.model // "") | test("^[[:space:]]*virtual[[:space:]]+hdisk[0-9]+[[:space:]]*$"; "i") | not)
        ))
    ' "$@"
}

collect_inspection_usb() {
    local addresses
    addresses=$(inspection_media_usb_addresses "$@")
    capture 14_usb cat 30 bash -o pipefail -c 'lsusb -t | awk -v excluded="$1" "$2"' bash "$addresses" '
        BEGIN {
            n=split(excluded, addresses, "\n")
            for(i=1;i<=n;i++) omit[addresses[i]]=1
        }
        /^[[:space:]]*\/:/ {
            if (match($0,/Bus[[:space:]]+[0-9]+/)) bus=substr($0,RSTART+3,RLENGTH-3)+0
            print
            next
        }
        match($0,/[[:space:]]Dev[[:space:]]+[0-9]+/) {
            dev=substr($0,RSTART+4,RLENGTH-4)+0
            if ((bus ":" dev) in omit) next
        }
        {print}
    '
}
network_view() {
    jq -er 'map(select(.ifname != "lo")) | select(length>0) |
        "인터페이스 | 상태 | IP", (.[] |
         [.ifname,.operstate,([.addr_info[]? | select(.scope=="global") | .local] | join(", "))] |
          join(" | "))'
}
rdma_view() { awk '{print} END {if (!NR) print "RDMA 링크 없음"}'; }
psu_view() { awk -F'|' 'tolower($1) ~ /psu|power supply|fan/'; }
grub_view() { awk '/^(GRUB_CMDLINE|BOOT_IMAGE=|root=|args=)|(^|[[:space:]])iommu=pt([[:space:]]|$)/'; }
acs_view() {
    awk '/^[^[:space:]]/ {addr=$1} /ACSCtl:/ {sub(/.*ACSCtl:[[:space:]]*/, ""); print addr " | " $0; n++}
         END {if(!n) print "ACSCtl 필드 없음 · 권한 및 장치 지원 여부 확인"}'
}
units_view() {
    awk 'BEGIN {RS=""; FS="\n"} { for(i=1;i<=NF;i++) printf "%s%s", $i,(i<NF ? " | " : "\n") }'
}

pcie_device_view() {
    LC_ALL=C awk -v shown_addresses="$1" -v excluded_media="${2:-}" \
        -v scope="${3:-software}" -v onboard_addresses="${4:-}" -v view="${5:-links}" '
        function use_link(line, current,    speed,width) {
            if (match(line,/Speed [^,]+/)) speed=substr(line,RSTART+6,RLENGTH-6)
            if (match(line,/Width x[0-9]+/)) width=substr(line,RSTART+6,RLENGTH-6)
            if (current) {live_speed=speed; live_width=width}
            else {max_speed=speed; max_width=width}
        }
        function read_link(attribute,    path,value) {
            if (address !~ /^[[:xdigit:]]+:[[:xdigit:]]+:[[:xdigit:]]+[.][0-7]$/) return ""
            path="/sys/bus/pci/devices/" address "/" attribute
            if ((getline value < path)<1) value=""
            close(path)
            return value
        }
        function part_type(identity, port) {
            if (port) return "PCIe 스위치"
            if (identity ~ /\[(1e52|1ed2):/ || (class=="1200" && identity !~ /\[10de:/)) return "NPU"
            if (class=="0108") return "NVMe"
            if (class=="0104") return "RAID"
            if (class=="0107") return "SAS HBA"
            if (class=="0207" || (class ~ /^02/ && identity ~ /infiniband/)) return "InfiniBand"
            if (class=="0200" && identity ~ /connectx|\[15b3:/) return "RDMA NIC"
            if (class ~ /^(0300|0302|0380|1200)$/ && identity !~ /\[1a03:|g200e/) {
                if (identity ~ /\[10de:/) return "NVIDIA GPU"
                return "GPU"
            }
            return ""
        }
        function emit(    label,identity,port,part,slot) {
            if (!address || (address in omitted) || class=="0600" || kind=="root") return
            slot=address
            sub(/\.[0-7]$/,"",slot)
            if (slot in onboard) return
            identity=tolower(device)
            if (identity ~ /\[1a03:|g200e/ || (class=="0403" && identity ~ /\[(10de|1002):/)) return
            port=(kind=="switch" || (class=="0604" &&
                identity ~ /\[10b5:[[:xdigit:]]+\]|switchtec|pcie switch|pci express switch|(^|[[:space:]])pex[[:space:]]*[0-9]+/))
            part=part_type(identity,port)
            if (!part && (scope=="hardware" || !physical_slot)) return
            if (!kind && (port || class!="0604") && denied) {
                if (!live_speed) live_speed=read_link("current_link_speed")
                if (!max_speed) max_speed=read_link("max_link_speed")
                if (!live_width) live_width=read_link("current_link_width")
                if (!max_width) max_width=read_link("max_link_width")
                if (live_width ~ /^[0-9]+$/) live_width="x" live_width
                if (max_width ~ /^[0-9]+$/) max_width="x" max_width
            }
            if (!port && kind!="endpoint" && kind!="bridge" && !max_speed && !live_speed) return
            label=(part ? part : device_class)
            if (!part && class=="0200") label="NIC"
            if (!part && class=="0c03") label="USB 컨트롤러"
            if (port && identity ~ /\[10b5:/ && identity !~ /pex/) device="PLX/Broadcom PEX · " device
            if (view=="inventory") {
                if (!rows++) print "분류 | PCI 주소 | 장치"
                printf "%s | %s | %s\n",label,address,device
                return
            }
            if (!rows++) print "분류 | PCI 주소 | 현재 링크 속도 | 최대 링크 속도 | 현재 폭 | 최대 폭 | 장치 이름"
            printf "%s | %s | %s | %s | %s | %s | %s\n",label,address,
                (live_speed ? live_speed : "-"),(max_speed ? max_speed : "-"),
                (live_width ? live_width : "-"),(max_width ? max_width : "-"),device
        }
        BEGIN {
            n=split(shown_addresses "\n" excluded_media,ids,"\n")
            for (i=1;i<=n;i++) if (ids[i]!="") omitted[tolower(ids[i])]=1
            n=split(onboard_addresses,ids,"\n")
            for (i=1;i<=n;i++) {
                slot=tolower(ids[i])
                sub(/\.[0-7]$/,"",slot)
                if (slot!="") onboard[slot]=1
            }
        }
        /^[^[:space:]]/ {
            emit()
            address=class=device_class=device=kind=live_speed=max_speed=live_width=max_width=""
            denied=physical_slot=0
            if (match($0,/\[[[:xdigit:]][[:xdigit:]][[:xdigit:]][[:xdigit:]]\]:[[:space:]]*/)) {
                address=tolower($1)
                class=tolower(substr($0,RSTART+1,4))
                device_class=substr($0,length($1)+2,RSTART-length($1)-3)
                device=substr($0,RSTART+RLENGTH)
            }
        }
        /^[[:space:]]+Physical Slot:[[:space:]]+[^[:space:]]/ {physical_slot=1}
        /^[[:space:]]+Capabilities:.*access denied/ {denied=1}
        /^[[:space:]]+Capabilities:.*Express / {
            if ($0 ~ /Root Port|Root Complex/) kind="root"
            else if ($0 ~ /Upstream Port|Downstream Port/) kind="switch"
            else if ($0 ~ /Endpoint/) kind="endpoint"
            else if ($0 ~ /Bridge/) kind="bridge"
        }
        /^[[:space:]]+LnkCap:/ {use_link($0,0)}
        /^[[:space:]]+LnkSta:/ {use_link($0,1)}
        END {emit()}'
}

pcie() {
    local phase=$1 collect_inventory=${2:-0} raw=raw/12_pcie.log inventory="$run_dir/raw/12_pcie-inventory.log"
    local onboard_raw="$run_dir/raw/10_other_pci-onboard.log"
    local gpu_output="$run_dir/raw/.pcie-gpu.stdout" gpu_error="$run_dir/raw/.pcie-gpu.stderr"
    local body="측정 구간: $phase" gpu_table gpu_addresses= devices cards media onboard= status=collected rc=0
    printf '\n[12_pcie] PCIe 연결 상태 · %s\n' "$phase" >&2
    : > "$run_dir/$raw"
    if has_accelerator nvidia; then
        run_command 30 "$gpu_output" "$gpu_error" nvidia-smi \
            --query-gpu=index,pci.bus_id,utilization.gpu,pcie.link.gen.current,pcie.link.gen.max,pcie.link.width.current,pcie.link.width.max,name \
            --format=csv,noheader,nounits || rc=$?
        cat -- "$gpu_output" "$gpu_error" >> "$run_dir/$raw"
        if (( rc == 0 )) && gpu_table=$(pcie_gpu_view < "$gpu_output"); then
            body+=$'\n\nNVIDIA GPU\n'"$gpu_table"
            gpu_addresses=$(awk -F ' [|] ' '$1 ~ /^[0-9]+$/ {print $2}' <<< "$gpu_table")
        elif (( rc )); then
            status=error
            body+=$'\n\n'"NVIDIA GPU 링크 수집 실패 · 종료 코드 $rc"
        else
            status=error
            body+=$'\n\nNVIDIA GPU 링크 조회 결과가 비어 있습니다.'
        fi
        rm -f -- "$gpu_output" "$gpu_error"
    fi

    if run_command 30 "$inventory" "$run_dir/raw/12_pcie-inventory.stderr" lspci -Dnnvv &&
        [[ -s $inventory ]]; then
        if (( $# >= 3 )); then
            media=$3
        else
            media=$(inspection_media_disks | inspection_media_pcie_addresses)
        fi
        if (( collect_inventory )) || [[ ! -f $onboard_raw ]]; then
            if ! run_command 30 "$onboard_raw" "$run_dir/raw/10_other_pci-onboard.stderr" dmidecode -t 41; then
                : > "$onboard_raw"
            fi
        fi
        onboard=$(awk '/^[[:space:]]+Bus Address:/ && $NF!="0000:00:00.0" {print $NF}' "$onboard_raw")
        if (( collect_inventory )); then
            cards=$(pcie_device_view '' "$media" "$inspection_type" "$onboard" inventory < "$inventory")
            cp -- "$inventory" "$run_dir/raw/10_other_pci.log"
            write_result 10_other_pci collected "${cards:-검수 대상 추가 PCIe 장치 없음}" raw/10_other_pci.log
        fi
        devices=$(pcie_device_view "$gpu_addresses" "$media" "$inspection_type" "$onboard" < "$inventory")
        if [[ -n $devices ]]; then
            body+=$'\n\n기타 PCIe 장치\n'"$devices"
            printf '\n%s\n' "$devices" >> "$run_dir/$raw"
        else
            body+=$'\n\n확인된 기타 PCIe 장치 없음'
        fi
    else
        status=error
        body+=$'\n\nPCIe 장치 목록을 읽을 수 없습니다.'
        if (( collect_inventory )); then
            cat "$inventory" "$run_dir/raw/12_pcie-inventory.stderr" > "$run_dir/raw/10_other_pci.log"
            write_result 10_other_pci error 'PCIe 장치 목록을 읽을 수 없습니다.' raw/10_other_pci.log
        fi
        cat "$run_dir/raw/12_pcie-inventory.stderr" >> "$run_dir/$raw"
    fi
    printf '%s\n' "$body" | format_report_log | align_report_tables >&2
    write_result 12_pcie "$status" "$body" "$raw"
}
gadgetini_pwm_view() {
    jq -er '
        .sources | if type=="array" then . else empty end
        | map(select(.key=="chassis" or .key=="coolant"))
        | map(select([.min_temp,.max_temp,.min_duty,.max_duty] | all(type=="number")))
        | select(map(.key) | sort == ["chassis","coolant"])
        | "항목 | 최소 온도 (°C) | 최대 온도 (°C) | 최소 PWM (%) | 최대 PWM (%)",
          (.[] | [(if .key=="chassis" then "섀시" else "냉각수" end),.min_temp,.max_temp,
            (.min_duty/10),(.max_duty/10)] | map(tostring) | join(" | "))'
}

capture_gadgetini_pwm() {
    local endpoint="${GADGETINI_URL:-http://[fd12:3456:789a:1::2]:3001}" raw=raw/17_pwm.json body
    if have curl && run_command 10 "$run_dir/$raw" "$run_dir/raw/17_pwm.stderr" \
        curl --globoff --noproxy '*' --fail --silent --show-error --connect-timeout 3 --max-time 8 \
            "${endpoint%/}/api/control/fan-curve" &&
        body=$(gadgetini_pwm_view < "$run_dir/$raw" 2>> "$run_dir/raw/17_pwm.stderr"); then
        write_result 17_pwm collected "$body" "$raw"
    else
        write_result 17_pwm manual 'Gadgetini에서 설정을 읽을 수 없습니다. 화면에서 섀시·냉각수의 최소·최대 온도와 PWM을 확인하세요.'
    fi
}

collect_baseline() {
    local -a excluded_disks=()
    mapfile -t excluded_disks < <(inspection_media_disks | sort -u)
    write_result 01_location manual '검수 장소를 입력하세요.'
    write_result 02_room_temp manual '실내온도를 측정하세요.'
    write_result 03_boot_logo manual '부팅 화면의 로고를 확인하세요.'
    write_result 04_display manual '화면 출력을 확인하세요.'
    write_result 16_gadgetini manual 'Gadgetini 그래프를 열어 동작을 확인하세요.'
    capture_gadgetini_pwm
    capture 05_cpu cpu_view 30 lscpu
    capture 06_memory memory_view 30 dmidecode -t 17
    collect_inspection_storage "${excluded_disks[@]}"
    if [[ -n $accelerators ]]; then
        local -a kinds
        mapfile -t kinds <<< "$accelerators"
        capture 08_gpu verbatim 120 bash "$script_dir/inspection-lib/accelerators.sh" "${kinds[@]}"
    else
        write_result 08_gpu not_collected '지원되는 PCI 가속기가 감지되지 않았습니다.'
    fi
    capture 09_infiniband rdma_view 30 rdma link show
    raid 11_raid_status /c0 show
    pcie '부하 시험 전' 1 "$(printf '%s\n' "${excluded_disks[@]}" | inspection_media_pcie_addresses)"
    capture 13_network network_view 30 ip -j address show
    collect_inspection_usb "${excluded_disks[@]}"
    capture 15_psu psu_view 30 ipmitool sensor
    capture 18_timezone cat 30 timedatectl show -p Timezone -p NTPSynchronized
    capture 20_grub grub_view 30 bash -c '
        for file in /etc/default/grub /etc/default/grub.d/99-manycore-inspection.cfg /proc/cmdline; do
            if [[ -r $file ]]; then cat -- "$file"; fi
        done
        if command -v grubby >/dev/null; then grubby --info=DEFAULT; fi'
    capture 21_acs acs_view 30 lspci -Dvv
    local props=Id,LoadState,UnitFileState,ActiveState
    capture 22_power units_view 30 bash -c '
        systemctl show -p "$1" sleep.target suspend.target hibernate.target hybrid-sleep.target || exit
        if command -v powerprofilesctl >/dev/null && profile=$(powerprofilesctl get 2>/dev/null); then
            printf "\nPowerProfile=%s\n" "$profile"
        fi' bash "$props"
    capture 23_updates units_view 30 bash -c '
        if command -v apt-config >/dev/null; then
            systemctl show -p "$1" apt-daily.timer apt-daily-upgrade.timer unattended-upgrades.service || exit
            printf "\n"
            apt-config dump | awk "/^APT::Periodic::/"
        else
            printf "APT 자동 갱신 설정 해당 없음\n"
        fi
        if command -v snap >/dev/null; then
            printf "\n"
            timeout 8 snap refresh --time || :
        fi' bash "$props"
    if [[ $inspection_type == software ]]; then
        capture 33_system_versions cat 65 bash "$script_dir/inspection-lib/system-versions.sh" "$cuda"
    fi
    if has_accelerator nvidia; then
        gpu_capture 24_persistence persistence_view index,persistence_mode
        remediate_nvidia_persistence
    else
        write_result 24_persistence not_collected 'NVIDIA GPU 미장착'
    fi
}
collect_inventory() {
    stage baseline
    collect_baseline
    capture_inspection_data_hardware
    collect_component_serials
}

inspect_only() {
    record_accelerators || printf '가속기 감지 실패 · 일반 수집 계속\n' >&2
    collect_inventory
    finish_independent_result || return 2
    publish_for_review
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    exec bash "$(dirname -- "${BASH_SOURCE[0]}")/../run-inspection.sh" inspect "$@"
fi
