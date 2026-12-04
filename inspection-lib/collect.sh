#!/usr/bin/env bash
# The standalone command lets timeout manage each nvidia-smi process.
gpu_capture() {
    capture "$1" "$2" 30 nvidia-smi "--query-gpu=$3" --format=csv,noheader,nounits
}
cpu_view() { awk -F: '$1 ~ /^(Model name|Socket\(s\)|Core\(s\) per socket|Thread\(s\) per core|CPU\(s\))$/'; }
csv_view() { awk -F', *' 'NF>1 {gsub(/, */, " | "); print; n++} END {if (!n) exit 1}'; }
pcie_view() {
    printf '측정 구간: %s\nGPU | PCI 주소 | 사용률 %% | 현재 Gen | 최대 Gen | 현재 폭 | 최대 폭\n' "$pcie_phase"
    csv_view
}
persistence_view() { printf 'GPU | Persistence Mode\n'; csv_view; }
memory_view() {
    awk -F': ' '
      function row() { if (size!="" && size!="No Module Installed" && size!="0 MB") {
        if(!n++) print "슬롯 | Bank Locator | 용량 | 속도 | 제조사 | S/N"
        print slot " | " (bank=="" ? "-" : bank) " | " size " | " speed " | " vendor " | " serial
      } }
      /^Memory Device$/ {row(); slot=bank=size=speed=vendor=serial=""}
      /^[[:space:]]+Locator: / {slot=$2}
      /^[[:space:]]+Bank Locator: / {bank=$2}
      /^[[:space:]]+Size: / {size=$2}
      /^[[:space:]]+Configured Memory Speed: / {speed=$2}
      /^[[:space:]]+Manufacturer: / {vendor=$2}
      /^[[:space:]]+Serial Number: / {serial=$2}
      END {row()}'
}
storage_view() {
    jq -er '.blockdevices | map(select(.type == "disk"))
        | if length==0 then "검수 대상 저장장치 없음" else
          "장치 | 모델 | 용량 (bytes) | S/N | 연결", (.[] |
           [.name,.model,.size,.serial,.tran] | map(. // "-" | tostring) | join(" | ")) end'
}

inspection_media_disks() {
    local boot host
    host=$(hostname) || host=
    if [[ ${host,,} == test-ssd || ${os_context:-} == test-ssd ]]; then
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
        | .blockdevices |= map(select(.name as $name | ($excluded | index($name)) == null))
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
pci_other_view() {
    awk '
        match($0,/\[[[:xdigit:]][[:xdigit:]][[:xdigit:]][[:xdigit:]]\]:[[:space:]]*/) {
            code=tolower(substr($0,RSTART+1,4))
            device=substr($0,RSTART+RLENGTH)
            label=tolower(device)
            type=""
            if (code=="0604" && label ~ /\[10b5:[[:xdigit:]]+\]|switchtec|pcie switch|pci express switch|(^|[[:space:]])pex[0-9]+/)
                type="PCIe 스위치"
            else if (code=="0207" || (code ~ /^02/ && label ~ /infiniband/))
                type="InfiniBand"
            else if (code=="0200" && label ~ /connectx|\[15b3:[[:xdigit:]]+\]/)
                type="RDMA NIC"
            else if (code=="0104") type="RAID"
            else if (code=="0107") type="SAS HBA"
            if (type!="") {
                if (!found++) print "분류 | PCI 주소 | 장치"
                print type " | " $1 " | " device
            }
        }
        END {if (!found) print "검수 대상 PCIe 스위치·InfiniBand/RDMA NIC·RAID/SAS HBA 없음"}'
}
psu_view() { awk -F'|' 'tolower($1) ~ /psu|power supply|fan/'; }
grub_view() { awk '/^(GRUB_CMDLINE|BOOT_IMAGE=|root=|args=)|(^|[[:space:]])iommu=pt([[:space:]]|$)/'; }
acs_view() {
    awk '/^[^[:space:]]/ {addr=$1} /ACSCtl:/ {sub(/.*ACSCtl:[[:space:]]*/, ""); print addr " | " $0; n++}
         END {if(!n) print "ACSCtl 필드 없음 · 권한 및 장치 지원 여부 확인"}'
}
units_view() {
    awk 'BEGIN {RS=""; FS="\n"} { for(i=1;i<=NF;i++) printf "%s%s", $i,(i<NF ? " | " : "\n") }'
}
raid_view() {
    awk 'tolower($0) ~ /^[[:space:]]*status[[:space:]]*=[[:space:]]*failure/ {failed=1}
         NF {print} END {if (failed) exit 1}'
}
raid() {
    local id=$1 tool
    shift
    if tool=$(command -v storcli64 || command -v storcli); then
        capture "$id" raid_view 45 "$tool" "$@"
    else
        write_result "$id" not_collected 'StorCLI를 찾을 수 없습니다. RAID 장착 여부를 확인하세요.'
    fi
}
pcie() {
    local pcie_phase=$1
    gpu_capture 12_pcie pcie_view index,pci.bus_id,utilization.gpu,pcie.link.gen.current,pcie.link.gen.max,pcie.link.width.current,pcie.link.width.max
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
    write_result 19_bios manual 'BIOS 화면에서 ACS 및 Resizable BAR 설정을 확인하세요.'
    capture 05_cpu cpu_view 30 lscpu
    capture 06_memory memory_view 30 dmidecode -t 17
    collect_inspection_storage "${excluded_disks[@]}"
    if [[ $accelerators == nvidia ]]; then
        capture 08_gpu verbatim 30 nvidia-smi
    elif [[ -n $accelerators ]]; then
        local -a kinds
        mapfile -t kinds <<< "$accelerators"
        capture 08_gpu verbatim 120 bash "$script_dir/inspection-lib/accelerators.sh" "${kinds[@]}"
    else
        write_result 08_gpu not_collected '지원되는 PCI 가속기가 감지되지 않았습니다.'
    fi
    capture 09_infiniband rdma_view 30 rdma link show
    capture 10_other_pci pci_other_view 30 lspci -Dnn
    raid 11_raid_status /call/vall show
    if has_accelerator nvidia; then
        pcie '부하 시험 전'
    else
        capture 12_pcie cat 30 lspci -Dnn
    fi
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
    else
        write_result 24_persistence not_collected 'NVIDIA GPU 미장착'
    fi
}
event_view() {
    local baseline_lines current_lines
    if [[ $baseline_ok == 1 ]]; then
        baseline_lines=$(wc -l < "$baseline_path")
        if head -n "$baseline_lines" "$run_dir/.stdout" | cmp -s "$baseline_path" -; then
            current_lines=$(wc -l < "$run_dir/.stdout")
            if (( current_lines == baseline_lines )); then
                printf '시험 전 기준점 이후 신규 이벤트 없음\n'
            else
                printf '신규 이벤트 %s줄 · 최근 최대 12줄\n' "$((current_lines-baseline_lines))"
                tail -n "+$((baseline_lines+1))" | tail -n 12
            fi
            return
        fi
    fi
    printf '기준점 비교 불가 · 전체 원본 확인\n'
    tail -n 12
}
capture_events() {
    local id=$1 baseline_path=$2 baseline_ok=$3
    shift 3
    capture "$id" event_view 30 "$@"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    source "$(dirname -- "${BASH_SOURCE[0]}")/steps.sh"
    run_step_entry "${BASH_SOURCE[0]}" baseline "$@"
fi
