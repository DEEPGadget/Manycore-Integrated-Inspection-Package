# NVIDIA GPU 어댑터
accel_register nvidia

accel_nvidia_label() { printf 'NVIDIA\n'; }
accel_nvidia_thermal_source() { printf 'GPU\n'; }
accel_nvidia_pci_match() { printf '%s\n' '$3 ~ /^10de:/ && $2 ~ /^(0300|0302|0380|1200):$/'; }

accel_nvidia_driver_ready() {
    local devices
    devices=$(LC_ALL=C timeout -k 2 15 nvidia-smi -L 2>/dev/null) || return 1
    grep -Eq '^GPU [0-9]+:' <<< "$devices"
}

# <mode>: full = 드라이버·CUDA·NCCL(검수 설치 기본), burn = 드라이버·CUDA(버닝용, NCCL 제외), driver = 드라이버만
# 뒤 인자가 있으면(setup-inspection의 --no-cuda, 버전 등) 그대로 넘긴다.
accel_nvidia_install_driver() {
    local mode=$1
    shift
    local -a flags=(--non-interactive)
    if [[ $mode == driver ]]; then
        flags+=(--no-cuda)
    elif [[ $mode == burn && $# == 0 ]]; then
        flags+=(--no-nccl)
    fi
    flags+=("$@")
    accel_run_setup install-nvidia.sh "${flags[@]}" || return
    if ! accel_nvidia_driver_ready; then modprobe nvidia >/dev/null 2>&1 || :; fi
}

accel_nvidia_nvcc() {
    local candidate
    for candidate in /usr/local/cuda/bin/nvcc /usr/local/cuda-*/bin/nvcc; do
        [[ -x $candidate ]] && { printf '%s\n' "$candidate"; return 0; }
    done
    command -v nvcc
}

accel_nvidia_burn_tool_ready() { accel_nvidia_nvcc >/dev/null; }

# 드라이버는 있는데 CUDA가 없을 때: 설치된 Open 드라이버 버전을 그대로 지정해 CUDA만 추가한다.
accel_nvidia_prepare_burn_tool() {
    local version license
    accel_nvidia_burn_tool_ready && return 0
    version=$(modinfo -F version nvidia 2>/dev/null) || version=
    license=$(modinfo -F license nvidia 2>/dev/null) || license=
    if [[ ! $version =~ ^[0-9]{3}\.[0-9]+\.[0-9]+$ || $license != *MIT* ]]; then
        printf 'CUDA(nvcc)가 없습니다. 설치된 드라이버(%s)가 Open 드라이버가 아니어서 자동 설치하지 않습니다.\n' "${version:-확인 불가}" >&2
        printf 'sudo bash setup/install-nvidia.sh로 드라이버와 CUDA를 맞춰 설치하세요.\n' >&2
        return 2
    fi
    printf 'CUDA(nvcc)가 없어 설치된 드라이버 %s-open에 맞춰 CUDA를 설치합니다.\n' "$version" >&2
    accel_run_setup install-nvidia.sh --non-interactive --no-nccl "$version-open" || return
    accel_nvidia_burn_tool_ready
}

accel_nvidia_temps() {
    LC_ALL=C timeout -k 1 4 nvidia-smi --query-gpu=index,temperature.gpu --format=csv,noheader,nounits 2>/dev/null |
        awk -F, -v selection="${burn_gpus:-all}" '
            BEGIN {n=split(selection,ids,","); for(i=1;i<=n;i++) selected[ids[i]]=1}
            {for(i=1;i<=NF;i++) gsub(/[[:space:]]/,"",$i)}
            (selection=="all" || ($1 in selected)) && $2 ~ /^[0-9]+(\.[0-9]+)?$/ {print "GPU " $1 "\t" $2 "\t"}'
}

# 유휴 온도용: 칩<TAB>°C<TAB>사용률
accel_nvidia_idle_fields() {
    LC_ALL=C timeout -k 1 4 nvidia-smi --query-gpu=index,temperature.gpu,utilization.gpu --format=csv,noheader,nounits 2>/dev/null |
        awk -F, '{for(i=1;i<=NF;i++) gsub(/[[:space:]]/,"",$i)}
            $1 ~ /^[0-9]+$/ && $2 ~ /^-?[0-9]+(\.[0-9]+)?$/ {print "GPU " $1 "\t" $2 "\t" ($3 ~ /^[0-9]+(\.[0-9]+)?$/ ? $3 : "")}'
}

accel_nvidia_inventory() {
    LC_ALL=C timeout -k 2 15 nvidia-smi --query-gpu=index,serial --format=csv,noheader,nounits 2>/dev/null |
        awk -F, '{gsub(/[[:space:]]/,"",$1); gsub(/[[:space:]]/,"",$2)} $1 ~ /^[0-9]+$/ {
            if ($2 !~ /^[A-Za-z0-9_-]+$/) $2="미수집"; print "nvidia\t" $1 "\t" $2}'
}

accel_nvidia_info() { show_nvidia_with_serials; }

# 대시보드 행: 칩<TAB>PCI<TAB>°C<TAB>한계<TAB>전력<TAB>사용률<TAB>성능<TAB>상태
# gadget-burn.csv 에서 GPU별 마지막 행의 TFLOPS·Peak% (열 이름으로 찾는다)
nvidia_gadget_latest() {
    local csv=$1
    [[ -s $csv ]] || return 0
    tail -n 400 -- "$csv" | awk -F, -v header="$(grep -m1 '^timestamp,' "$csv")" '
        BEGIN {n=split(header, h, ","); for (i=1; i<=n; i++) col[h[i]]=i}
        /^#/ || /^timestamp,/ || !("gpu_id" in col) || !("tflops" in col) {next}
        {id=$(col["gpu_id"]); tf[id]=$(col["tflops"]); pk[id]=("peak_pct" in col ? $(col["peak_pct"]) : "-")}
        END {for (id in tf) print id, tf[id], (pk[id]=="" ? "-" : pk[id])}'
}

accel_nvidia_dash_fields() {
    local work=$1 reasons=clocks_event_reasons
    local -A tflops=() peak=()
    local id tf pk idx temp pw pl util bus sw hw brake mark perf
    if ! nvidia-smi --help-query-gpu 2>/dev/null | grep -q 'clocks_event_reasons'; then reasons=clocks_throttle_reasons; fi
    while read -r id tf pk; do
        [[ -n $id ]] || continue
        tflops[$id]=$tf; peak[$id]=$pk
    done < <(nvidia_gadget_latest "$work/gadget-burn.csv")
    while IFS=, read -r idx temp pw pl util bus sw hw brake; do
        idx=${idx// /}; temp=${temp// /}; pw=${pw// /}; pl=${pl// /}; util=${util// /}
        bus=${bus// /}; bus=${bus,,}; bus=${bus: -12}
        [[ $idx =~ ^[0-9]+$ ]] || continue
        if [[ ${burn_gpus:-all} != all && ,$burn_gpus, != *,$idx,* ]]; then continue; fi
        mark=
        [[ ${brake// /} == Active ]] && mark=PWR
        [[ ${sw// /} == Active || ${hw// /} == Active ]] && mark=THERM
        perf=
        [[ -n ${tflops[$idx]:-} ]] && perf="${tflops[$idx]} TF ${peak[$idx]:--}%"
        printf 'GPU %s\t%s\t%s\t\t%s\t%s\t%s\t%s\n' "$idx" "$bus" "$temp" "${pw%.*}/${pl%.*}" "$util%" "$perf" "$mark"
    done < <(LC_ALL=C timeout -k 1 4 nvidia-smi \
        --query-gpu=index,temperature.gpu,power.draw,enforced.power.limit,utilization.gpu,pci.bus_id,$reasons.sw_thermal_slowdown,$reasons.hw_thermal_slowdown,$reasons.hw_power_brake_slowdown \
        --format=csv,noheader,nounits 2>/dev/null)
}

# NVIDIA 부하(gadget-burn)는 CPU·RAM 부하와 한 프로세스 묶음으로 run_burnin이 직접 실행·기록한다.
accel_nvidia_burn_start() { accel_burn_pid=; return 0; }
accel_nvidia_burn_finish() { return 0; }

# 진단 파일을 현재 폴더에 만든다 (collect_inspection_diagnostics가 결과 폴더로 옮김).
accel_nvidia_diagnostics() {
    local rc=0
    timeout -k 10 300 nvidia-bug-report.sh || rc=$?
    if [[ -s nvidia-bug-report.log.gz ]] && gzip -t -- nvidia-bug-report.log.gz; then
        rm -f -- nvidia-bug-report.log
    elif [[ -s nvidia-bug-report.log ]]; then
        gzip -f -- nvidia-bug-report.log || return
    else
        printf 'NVIDIA 버그 리포트 수집 실패 · 종료 코드 %s\n' "$rc" >&2
        return 2
    fi
    if (( rc )); then printf 'NVIDIA 버그 리포트 종료 코드 %s\n' "$rc" >&2; return "$rc"; fi
}

# 온도를 읽는 도구 이름 (유휴 온도 CSV의 source 칸)
accel_nvidia_temp_tool() { printf 'nvidia-smi\n'; }
