# Samples are category, device, sensor, degrees Celsius, utilization (when available), source.
idle_linux_temperatures() {
    local sys=${1:-/sys} hw input raw chip device sensor category adapter pci zone
    local -A rdma_devices=()
    for adapter in "$sys"/class/infiniband/*; do
        [[ -d $adapter ]] || continue
        pci=$(readlink -e -- "$adapter/device") || continue
        rdma_devices[$pci]=${adapter##*/}
    done
    for hw in "$sys"/class/hwmon/*; do
        [[ -r $hw/name ]] || continue
        IFS= read -r chip < "$hw/name" || continue
        device=$(readlink -e -- "$hw/device") || device=$hw
        category=System
        case "$chip" in
            k10temp|zenpower|coretemp|cpu_thermal|peci*) category=CPU ;;
            nvme) category=NVMe ;;
            jc42|spd5118|ee1004) category=DIMM ;;
            mlx5*|mlx4*|mlxsw*|hfi1*) category=InfiniBand ;;
            amdgpu|nouveau|nvidia*)
                # hwmon 번호는 nvidia-smi 인덱스와 대응하지 않는다.
                [[ ${burn_gpus:-all} == all ]] || continue
                category=GPU ;;
            tenstorrent*) category=NPU; chip=tenstorrent ;;
            drivetemp) category=Storage ;;
            *) if declare -F accel_hwmon_vendor >/dev/null && accel_hwmon_vendor "$chip" >/dev/null; then category=NPU; fi ;;
        esac
        for pci in "${!rdma_devices[@]}"; do
            if [[ $device == "$pci" || $device == "$pci/"* ]]; then
                chip=${rdma_devices[$pci]}
                category=InfiniBand
                break
            fi
        done
        for input in "$hw"/temp[0-9]*_input; do
            [[ -r $input ]] || continue
            IFS= read -r raw < "$input" || continue
            [[ $raw =~ ^-?[0-9]+$ ]] || continue
            # -40°C 이하는 연결되지 않은 센서가 내는 값이다 (예: 보드의 빈 T_Sensor 단자)
            (( raw > -40000 )) || continue
            sensor=${input##*/}; sensor=${sensor%_input}
            if [[ -r ${input%_input}_label ]]; then
                IFS= read -r sensor < "${input%_input}_label" || :
            fi
            printf '%s\t%s/%s\t%s\t%s\t\thwmon\n' "$category" "$chip" "${device##*/}" "$sensor" "$raw"
        done
    done
    for zone in "$sys"/class/thermal/thermal_zone*; do
        [[ -r $zone/temp && -r $zone/type ]] || continue
        IFS= read -r raw < "$zone/temp" && IFS= read -r sensor < "$zone/type" || continue
        [[ $raw =~ ^-?[0-9]+$ ]] || continue
        category=System
        case "$sensor" in x86_pkg_temp|cpu*) category=CPU ;; esac
        printf '%s\t%s\t%s\t%s\t\tthermal-zone\n' "$category" "${zone##*/}" "$sensor" "$raw"
    done
}

idle_platform_temperatures() {
    local sys=${1:-/sys}
    idle_linux_temperatures "$sys" | awk -F '\t' 'BEGIN{OFS="\t"} {$4=sprintf("%.3f",$4/1000); print}'
    idle_accelerator_temperatures
}

# 가속기 온도는 어댑터에서 읽는다. hwmon으로 이미 잡히는 장치(hwmon_name 선택 함수)는 건너뛴다.
idle_accelerator_temperatures() {
    local id category tool fn
    for id in "${accel_registered[@]}"; do
        # 커널 hwmon에 이 장치 온도가 실제로 있을 때만 건너뛴다 (없으면 벤더 도구로 읽는다)
        fn=$(accel_fn "$id" hwmon_name)
        if declare -F "$fn" >/dev/null && grep -qs "^$("$fn")" /sys/class/hwmon/*/name; then continue; fi
        category=NPU
        if [[ $(accel_call "$id" thermal_source) == GPU ]]; then category=GPU; fi
        tool=$id
        fn=$(accel_fn "$id" temp_tool)
        if declare -F "$fn" >/dev/null; then tool=$("$fn"); fi
        fn=$(accel_fn "$id" idle_fields)
        if declare -F "$fn" >/dev/null; then "$fn"; else accel_call "$id" temps | cut -f1,2; fi 2>/dev/null |
            awk -F '\t' -v OFS='\t' -v category="$category" -v source="$tool" '
                $2 ~ /^-?[0-9]+(\.[0-9]+)?$/ {print category, $1, "Core", $2, $3, source}' || :
    done
}

idle_link_temperatures() {
    local sys=${1:-/sys} iface adapter
    for adapter in "$sys"/class/infiniband/*; do
        for iface in "$adapter"/device/net/*; do
            [[ -d $iface ]] || continue
            LC_ALL=C timeout -k 1 2 ethtool -m "${iface##*/}" 2>/dev/null |
                awk -F: -v OFS='\t' -v device="${adapter##*/}/${iface##*/}" '
                    tolower($1) ~ /^[[:space:]]*(module temperature|temperature)[[:space:]]*$/ {
                        if (match($2, /-?[0-9]+(\.[0-9]+)?/)) print "InfiniBand",device,"Module",substr($2,RSTART,RLENGTH),"","ethtool"
                    }' || :
        done
    done
}

idle_nvme_smart_temperatures() {
    local sys=${1:-/sys} dev=${2:-/dev} controller name temp has_hwmon
    for controller in "$sys"/class/nvme/nvme[0-9]*; do
        [[ -d $controller ]] || continue
        name=${controller##*/}
        [[ -c $dev/$name ]] || continue
        has_hwmon=0
        for temp in "$controller"/{hwmon,device/hwmon}/hwmon*/temp[0-9]*_input; do
            if [[ -r $temp ]]; then has_hwmon=1; break; fi
        done
        if (( has_hwmon )); then continue; fi
        LC_ALL=C timeout -k 1 4 nvme smart-log "$dev/$name" 2>/dev/null |
            awk -F: -v OFS='\t' -v device="$name" '
                {
                    gsub(/^[[:space:]]+|[[:space:]]+$/, "", $1)
                    if (tolower($1) !~ /^temperature( sensor [0-9]+)?$/) next
                    sub(/^[[:space:]]+/, "", $2)
                    if (match($2,/^-?[0-9]+(\.[0-9]+)?/)) {
                        value=substr($2,RSTART,RLENGTH)
                        unit=substr($2,RLENGTH+1)
                        if (unit ~ /^[[:space:]]*K([[:space:]]|$)/) value=sprintf("%.2f", value-273.15)
                        else if (unit !~ /^[[:space:]]*(°C|Celsius|C)([[:space:]]|$)/) next
                        print "NVMe",device,$1,value,"","nvme-smart"
                    }
                }' || :
    done
}

idle_bmc_temperatures() {
    ipmi_sensor_read 30 2>/dev/null | ipmi_sensor_rows |
        awk -F '\t' -v OFS='\t' -v unit="$ipmi_celsius" -v selection="${burn_gpus:-all}" '
            {
                if ($3 !~ unit) next
                sensor=tolower($1)
                category="System"
                if (sensor ~ /dimm|memory|ddr/) category="DIMM"
                else if (sensor ~ /cpu|processor/) category="CPU"
                else if (sensor ~ /gpu/) {
                    if (selection!="all") next
                    category="GPU"
                }
                else if (sensor ~ /nvme/) category="NVMe"
                else if (sensor ~ /infiniband|connectx|mlx|hca|qsfp|osfp/) category="InfiniBand"
                else if (sensor ~ /psu/) category="PSU"
                print category,"BMC",$1,$2,"","IPMI"
            }'
}

idle_temperature_loop() {
    local directory=$1 started=$2 duration=$3 interval=$4 sampler=$5 elapsed next sample_at readings
    while :; do
        elapsed=$((SECONDS-started))
        sample_at=$(timestamp)
        readings=$("$sampler") || :
        if [[ -n $readings ]]; then
            (
                flock -x 9 &&
                    LC_ALL=C awk -F '\t' -v time="$sample_at" -v elapsed="$elapsed" -v directory="$directory" '
                        NF==6 && $4 ~ /^-?[0-9]+(\.[0-9]+)?$/ &&
                            $1 ~ /^(CPU|GPU|DIMM|NVMe|InfiniBand|NPU|Storage|PSU|System)$/ {
                            path=directory "/" tolower($1) ".csv"
                            if (!(path in opened)) {
                                existing=(getline line < path)
                                close(path)
                                if (existing<=0)
                                    print "measured_at,elapsed_seconds,category,device,sensor,temperature_c,utilization_pct,source" >> path
                                opened[path]=1
                            }
                            for (i=1;i<=6;i++) gsub(/[,\r\n]/," ",$i)
                            print time "," elapsed "," $1 "," $2 "," $3 "," $4 "," $5 "," $6 >> path
                        }' <<< "$readings"
            ) 9< "$directory" || return 1
        fi
        if (( elapsed >= duration )); then break; fi
        next=$((elapsed+interval))
        if (( next > duration )); then next=$duration; fi
        next=$((started+next-SECONDS))
        if (( next > 0 )); then sleep "$next"; fi
    done
}

collect_idle_temperatures() {
    local duration=$2 directory="$1/idle-temperatures" started pid file status=0
    local -a idle_readers=() files=()
    [[ ! -L $directory ]] && mkdir -p -- "$directory" || return 1
    rm -f -- "$directory"/{cpu,gpu,dimm,nvme,infiniband,npu,storage,psu,system}.csv || return 1
    started=$SECONDS
    printf '버닝 후 장비 유휴 온도 수집 · %s초 · %s\n' "$duration" "$directory" >&2
    if [[ ${burn_gpus:-all} != all ]]; then
        printf 'GPU 유휴 온도 · 선택한 NVIDIA %s번만 측정 (인덱스 미확인 BMC·hwmon 제외)\n' "$burn_gpus" >&2
    fi
    if have ipmitool; then
        idle_temperature_loop "$directory" "$started" "$duration" 15 idle_bmc_temperatures &
        idle_readers+=("$!")
    fi
    if have ethtool && compgen -G '/sys/class/infiniband/*' >/dev/null; then
        idle_temperature_loop "$directory" "$started" "$duration" 15 idle_link_temperatures &
        idle_readers+=("$!")
    fi
    if have nvme && compgen -G '/sys/class/nvme/nvme[0-9]*' >/dev/null; then
        idle_temperature_loop "$directory" "$started" "$duration" 15 idle_nvme_smart_temperatures &
        idle_readers+=("$!")
    fi
    idle_temperature_loop "$directory" "$started" "$duration" 5 idle_platform_temperatures || status=1
    for pid in "${idle_readers[@]}"; do wait "$pid" || status=1; done
    for file in "$directory"/{cpu,gpu,dimm,nvme,infiniband,npu,storage,psu,system}.csv; do
        if [[ -f $file ]]; then files+=("$file"); fi
    done
    if (( ! ${#files[@]} )); then
        printf '버닝 후 유휴 온도 · 읽을 수 있는 센서 없음\n'
        return 1
    fi
    awk -F, '
        FNR>1 && NF==8 {
            key=$3 " | " $4 " | " $5 " [" $8 "]"
            if (!(key in first)) {order[++n]=key; first[key]=$6; min[key]=$6; max[key]=$6}
            if ($6+0<min[key]+0) min[key]=$6
            if ($6+0>max[key]+0) max[key]=$6
            last[key]=$6; present[$3]=1
        }
        END {
            print "버닝 후 유휴 온도 | 모듈별 원본 idle-temperatures/"
            # 수집은 버닝 직후부터 시작하므로 처음 값이 가장 뜨겁다. 냉각 = 처음 - 마지막 (양수면 식은 만큼)
            print "분류 | 장치 | 센서 | 처음 °C | 마지막 °C | 냉각 °C | 최저 °C | 최고 °C"
            for(i=1;i<=n;i++) {
                key=order[i]
                printf "%s | %.1f | %.1f | %.1f | %.1f | %.1f\n",key,first[key],last[key],first[key]-last[key],min[key],max[key]
            }
            split("CPU GPU DIMM NVMe InfiniBand", expected, " ")
            for(i=1;i<=5;i++) if (!(expected[i] in present)) print expected[i] " | 읽을 수 있는 온도 센서 없음"
            if (!n) exit 1
        }' "${files[@]}" || return 1
    return "$status"
}
