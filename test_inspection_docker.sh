#!/usr/bin/env bash
set -eu
if [[ ! -w $(dirname -- "${BASH_SOURCE[0]}") ]]; then
    export MANYCORE_LOG_DIR="${MANYCORE_LOG_DIR:-/tmp/manycore-inspection-logs}"
fi
source "$(dirname -- "${BASH_SOURCE[0]}")/inspection-lib/execution-log.sh"
run_with_execution_log "${BASH_SOURCE[0]}" "$@"
base=$(mktemp -d)
trap 'rm -rf "$base"' EXIT
mkdir "$base/bin" "$base/scratch"
export PATH="$base/bin:$PATH" MANYCORE_STORAGE_ROOT="$base/storage"
bash "$(dirname -- "${BASH_SOURCE[0]}")/test_inspection_help.sh"
bash "$(dirname -- "${BASH_SOURCE[0]}")/test_isolated_start.sh"

saved_option() {
    jq -er --arg option "$2" '. as $args | index($option) as $i | $args[$i+1]' "$1"
}

# CPU 클럭·쓰로틀링: Intel(열 카운터 있음)과 AMD(카운터 없음)를 가짜 sysfs로 확인한다
(
    fake="$base/cpu-fixture" work="$base/cpu-fixture/work"
    cpus="$fake/sys/devices/system/cpu"
    mkdir -p "$fake/proc" "$work"
    export MANYCORE_HWP_SYS="$fake/sys" MANYCORE_HWP_PROC="$fake/proc"
    source "$(dirname -- "${BASH_SOURCE[0]}")/inspection-lib/hw-panel.sh"
    # 소켓 2개, 소켓마다 코어 1개·스레드 2개. 같은 소켓의 스레드는 같은 횟수를 보고한다.
    throttle() { # <소켓0 횟수> <소켓1 횟수> <누적 ms>
        local n pkg count
        for n in 0 1 2 3; do
            pkg=$((n/2)); count=$1; (( pkg == 0 )) || count=$2
            mkdir -p "$cpus/cpu$n/thermal_throttle" "$cpus/cpu$n/topology"
            echo "$pkg" > "$cpus/cpu$n/topology/physical_package_id"
            echo 0 > "$cpus/cpu$n/topology/core_id"
            echo "$count" > "$cpus/cpu$n/thermal_throttle/package_throttle_count"
            echo "$count" > "$cpus/cpu$n/thermal_throttle/core_throttle_count"
            echo "$3" > "$cpus/cpu$n/thermal_throttle/package_throttle_total_time_ms"
        done
    }
    samples() { # <평균 MHz...>
        local mhz
        echo 'measured_at,util_pct,avg_mhz,min_mhz,max_mhz,base_mhz,temperature_c,package_w' > "$work/cpu-clock.csv"
        echo 't,-,900,800,1000,2800,40,-' >> "$work/cpu-clock.csv"
        echo 't,10,900,800,1000,2800,40,100' >> "$work/cpu-clock.csv"
        for mhz in "$@"; do echo "t,99,$mhz,800,4000,2800,80,300" >> "$work/cpu-clock.csv"; done
    }
    printf 'model name\t: Mock CPU @ 2.80GHz\ncpu MHz\t\t: 3000.000\ncpu MHz\t\t: 3200.400\n' > "$fake/proc/cpuinfo"
    test "$(cpu_clock_mhz)" = '3100 3000 3200'
    test "$(cpu_base_mhz)" = 2800
    mkdir -p "$cpus/cpu0/acpi_cppc" "$cpus/cpu0/cpufreq"
    echo '3600000 3000000 1500000' > "$cpus/cpu0/cpufreq/scaling_available_frequencies"
    test "$(cpu_base_mhz)" = 3600
    echo 2400 > "$cpus/cpu0/acpi_cppc/nominal_freq"
    test "$(cpu_base_mhz)" = 2400
    echo 2100000 > "$cpus/cpu0/cpufreq/base_frequency"
    test "$(cpu_base_mhz)" = 2100

    cpu_clock_below_base 99 2700 2800
    for args in '99 2750 2800' '50 1000 2800' '- 1000 2800' '99 1000 -'; do
        # shellcheck disable=SC2086
        if cpu_clock_below_base $args; then exit 1; fi
    done

    # AMD: 카운터 없음 → 클럭 저하로만 판단
    if cpu_throttle_counts; then exit 1; fi
    samples 3000 3200
    cpu_clock_summary "$work" > "$work/out"
    grep -Fxq '평균 3100 MHz · 최저 3000 MHz · 기준 2800 MHz' "$work/out"
    grep -Fxq 'CPU 쓰로틀링: 클럭 저하 없음 (열 카운터 없는 CPU)' "$work/out"
    samples 3000 2000
    cpu_clock_summary "$work" > "$work/out"
    grep -Fxq '기준 클럭 미만 구간: 50.0%' "$work/out"
    grep -Fq 'CPU 쓰로틀링: 의심' "$work/out"
    samples
    cpu_clock_summary "$work" | grep -Fq 'CPU 쓰로틀링: 확인 불가'

    # Intel: 부팅 후 누적값이 아니라 부하 전후 차이로 판단
    throttle 5 7 1000
    test "$(cpu_throttle_counts)" = '12 12 2000'
    cpu_throttle_counts > "$work/cpu-throttle-idle.txt"
    cp "$work/cpu-throttle-idle.txt" "$work/cpu-throttle-load.txt"
    samples 3000
    cpu_clock_summary "$work" | grep -Fxq 'CPU 열 쓰로틀링: 없음'
    throttle 5 9 1750
    cpu_throttle_counts > "$work/cpu-throttle-load.txt"
    cpu_clock_summary "$work" | grep -Fxq 'CPU 열 쓰로틀링: 발생 · 패키지 +2회 · 코어 +2회 · 누적 1.5초'

    # 화면 줄과 CSV 기록
    printf 'cpu 0 0 0 1000 0 0 0 0\n' > "$fake/proc/stat"
    printf 'MemTotal: 1024 kB\nMemAvailable: 512 kB\n' > "$fake/proc/meminfo"
    : > "$fake/proc/diskstats"
    rm "$work/cpu-clock.csv"
    frame=() hwp_clock_csv="$work/cpu-clock.csv" hwp_throttle_base=$(<"$work/cpu-throttle-idle.txt")
    echo 4000000 > "$cpus/cpu0/cpufreq/base_frequency"
    hw_panel_start "$work/hwmon" "$work/none"
    hw_panel_lines
    printf 'cpu 1000 0 0 1000 0 0 0 0\n' > "$fake/proc/stat"
    frame=()
    hw_panel_lines
    hw_panel_stop
    printf '%s\n' "${frame[@]}" > "$work/out"
    grep -Fq 'clock 3100 MHz (스레드 3000~3200 · 기준 4000)' "$work/out"
    grep -Fq '열 쓰로틀링 발생 · 패키지 +2회' "$work/out"
    grep -Fq '기준 클럭 미만' "$work/out"
    test "$(wc -l < "$work/cpu-clock.csv")" -eq 3
    tail -n 1 "$work/cpu-clock.csv" | grep -Eq ',100,3100,3000,3200,4000,'
)

cat > "$base/bin/lspci" <<'EOF'
#!/bin/sh
case "$1" in
    -Dn) printf '%s\n' "${MOCK_PCI-0000:01:00.0 0302: 10de:2684 (rev a1)}" ;;
    -Dnnvv) cat <<'PCI'
0000:00:00.0 3D controller [0302]: Mock NVIDIA GPU [10de:2684]
	Capabilities: [60] Express (v2) Endpoint, MSI 00
		LnkCap: Port #0, Speed 32GT/s, Width x16
		LnkSta: Speed 32GT/s, Width x16

0000:00:01.0 PCI bridge [0604]: Mock Root Port [8086:0002]
	Capabilities: [60] Express (v2) Root Port, MSI 00
		LnkCap: Port #0, Speed 32GT/s, Width x16
		LnkSta: Speed 32GT/s, Width x16

0000:02:00.0 PCI bridge [0604]: Broadcom / LSI PEX 88096 [10b5:8800]
	Capabilities: [60] Express (v2) Upstream Port, MSI 00
		LnkCap: Port #0, Speed 32GT/s, Width x16
		LnkSta: Speed 16GT/s, Width x16

0000:03:00.0 RAID bus controller [0104]: Mock MegaRAID [1000:0010]
	Capabilities: [60] Express (v2) Endpoint, MSI 00
		LnkCap: Port #0, Speed 16GT/s, Width x8
		LnkSta: Speed 16GT/s, Width x8

0000:04:00.0 InfiniBand [0207]: Mock InfiniBand Adapter [15b3:1021]
	Capabilities: [60] Express (v2) Endpoint, MSI 00

0000:05:00.0 Unassigned class [ff00]: Mock Custom PCIe Endpoint [abcd:0001]
	Physical Slot: 5
	Capabilities: [60] Express (v2) Endpoint, MSI 00

0000:06:00.0 Non-Volatile memory controller [0108]: Mock NVMe SSD [abcd:0002]
	Capabilities: [60] Express (v2) Endpoint, MSI 00
		LnkCap: Port #0, Speed 16GT/s, Width x4
		LnkSta: Speed 16GT/s, Width x4

0000:07:00.0 Processing accelerators [1200]: Mock Furiosa NPU [1ed2:0001]
	Capabilities: [60] Express (v2) Endpoint, MSI 00

0000:08:00.0 VGA compatible controller [0300]: ASPEED Graphics Family [1a03:2000]
	Capabilities: [60] Express (v2) Endpoint, MSI 00

0000:09:00.0 Ethernet controller [0200]: Mock Onboard Ethernet [8086:0009]
	Capabilities: [60] Express (v2) Endpoint, MSI 00


0000:0a:00.0 Non-Essential Instrumentation [1300]: Mock Board Instrumentation [1022:0001]
	Capabilities: [60] Express (v2) Endpoint, MSI 00

0000:0b:00.1 Audio device [0403]: Mock NVIDIA GPU Audio [10de:0002]
	Physical Slot: 11
	Capabilities: [60] Express (v2) Endpoint, MSI 00

PCI
        ;;
    -Dnn) printf '%s\n' \
        '0000:01:00.0 3D controller [0302]: NVIDIA [10de:2684]' \
        '0000:02:00.0 PCI bridge [0604]: Broadcom / LSI PEX 88096 [10b5:8800] (rev b0)' ;;
    *) printf '%s\n' '0000:01:00.0 3D controller [0302]: NVIDIA [10de:2684]' ;;
esac
EOF
cat > "$base/bin/nvidia-smi" <<'EOF'
#!/bin/sh
if [ "$#" -eq 0 ]; then
    cat <<'SMI'
Tue Nov 24 10:00:00 2026
+-----------------------------------------------------------------------------------------+
| NVIDIA-SMI 580.196.07             Driver Version: 580.196.07      CUDA Version: 13.0      |
|-----------------------------------------+------------------------+----------------------+
| GPU  Name                 Persistence-M | Bus-Id          Disp.A | Volatile Uncorr. ECC |
| Fan  Temp   Perf          Pwr:Usage/Cap |           Memory-Usage | GPU-Util  Compute M. |
|                                         |                        |               MIG M. |
|=========================================+========================+======================|
SMI
    i=0
    while [ "$i" -lt 8 ]; do
        printf '| %3d  Mock NVIDIA GPU              On  | 00000000:0%d:00.0  Off |                    0 |\n' "$i" "$i"
        printf '%s\n' \
            '| 30%   34C    P8              30W / 300W |       0MiB / 98304MiB |      0%      Default |' \
            '|                                         |                        |                  N/A |' \
            '+-----------------------------------------+------------------------+----------------------+'
        i=$((i + 1))
    done
    printf '\n%s\n' '+-----------------------------------------------------------------------------------------+' \
        '| Processes:                                                        GPU Memory Usage     |' \
        '|  No running processes found                                                           |' \
        '+-----------------------------------------------------------------------------------------+'
    exit 0
fi
i=0
while [ "$i" -lt "${MOCK_GPU_COUNT:-8}" ]; do
    case "$1" in
        -L) printf 'GPU %s: Mock NVIDIA GPU (UUID: GPU-00000000-0000-0000-0000-%012d)\n' "$i" "$i";;
        --query-gpu=index,pci.bus_id,serial) printf '%d, 00000000:0%d:00.0, MOCK-SN-%d\n' "$i" "$i" "$i";;
        --query-gpu=index,pci.bus_id,utilization.gpu,*,name) echo "$i, 0000:0$i:00.0, 95, 5, 5, 16, 16, Mock NVIDIA GPU";;
        --query-gpu=index,pci.bus_id,*) echo "$i, 0000:0$i:00.0, 95, 5, 5, 16, 16";;
        --query-gpu=index,persistence_mode) echo "$i, Enabled";;
        --query-gpu=index,temperature.gpu) echo "$i, 34";;
        --query-gpu=index,temperature.gpu,utilization.gpu) echo "$i, 34, 0";;
        *) exit 2;;
    esac
    i=$((i + 1))
done
EOF
cat > "$base/bin/burnin" <<'EOF'
#!/bin/sh
if [ -n "${MOCK_LOAD_TRACE:-}" ]; then printf 'burn %s\n' "$*" >> "$MOCK_LOAD_TRACE"; fi
if [ -n "${MOCK_BURN_MASK_TRACE:-}" ]; then printf '%s\n' "${CUDA_VISIBLE_DEVICES-unset}" >> "$MOCK_BURN_MASK_TRACE"; fi
mkdir burnin_mock
printf 'timestamp,CPU0_Tctl(C),GPU0(C),GPU1(C)\n0,48,38,39\n1,76,70,71\n' > burnin_mock/GPU_CPU_mock.csv
sleep 2
EOF
cat > "$base/bin/nccl" <<'EOF'
#!/bin/sh
case "${NCCL_P2P_DISABLE-unset}:${NCCL_P2P_LEVEL-unset}" in
    unset:unset) echo 'NCCL INFO Channel 00 : 0[0] -> 1[1] via SHM' >&2 ;;
    0:SYS) echo 'NCCL INFO Channel 00 : 0[0] -> 1[1] via P2P/CUMEM' >&2 ;;
    *) exit 2 ;;
esac
printf '134217728 33554432 float sum -1 125 50 90 0\n# Avg bus bandwidth : 41\n'
EOF
cat > "$base/bin/gadget-burn" <<'EOF'
#!/bin/bash
set -eu
[[ $1 == -t && $3 == -o/* && ! -v CUDA_VISIBLE_DEVICES ]]
out=${3#-o}
shift 3
if (( $# )); then
    [[ $1 == -g && $# == 2 ]]
    IFS=, read -ra ids <<< "$2"
else
    mapfile -t ids < <(seq 0 "$((${MOCK_GPU_COUNT:-8}-1))")
fi
printf 'timestamp,gpu_id,tflops,util_pct,temp_edge_c\n' > "$out"
for id in "${ids[@]}"; do printf 'mock,%s,56.5,99.9,73\n' "$id"; done >> "$out"
sleep 2
EOF
cat > "$base/bin/sensors" <<'EOF'
#!/bin/sh
echo 'Tctl: +47.0'
EOF
cat > "$base/bin/ipmitool" <<'EOF'
#!/bin/sh
if [ "$1" = sel ]; then exit 0; fi
test "$1" = sensor || exit 2
printf '%s\n' 'System Temp | 64.000 | degrees C | ok' 'PSU Fan | 5000 | RPM | ok'
if [ "${MOCK_DIMM_ABSENT:-0}" = 1 ]; then exit 0; fi
count=0
if [ -f "$MOCK_BIN/ipmi-count" ]; then count=$(cat "$MOCK_BIN/ipmi-count"); fi
count=$((count+1))
printf '%s\n' "$count" > "$MOCK_BIN/ipmi-count"
temp=34
if [ "$count" -ge 3 ]; then temp=49; fi
printf 'DIMM A1 Temp | %s.000 | degrees C | ok\n' "$temp"
printf 'DIMM B1 Temp | %s.250 | degrees C | ok\n' "$((temp+2))"
printf '%s\n' 'DIMM C1 Temp | na | degrees C | na' 'DIMM Voltage | 1.100 | Volts | ok'
EOF
cat > "$base/bin/fio" <<'EOF'
#!/bin/sh
if [ -n "${MOCK_LOAD_TRACE:-}" ]; then printf 'fio %s\n' "$*" >> "$MOCK_LOAD_TRACE"; fi
echo '{"jobs":[{"error":0,"read":{"bw_bytes":10485760},"write":{"bw_bytes":20971520}}]}'
EOF
cat > "$base/bin/fake-ok" <<'EOF'
#!/bin/sh
exit 0
EOF
cp "$base/bin/fake-ok" "$base/bin/nvme"
cat > "$base/bin/stress" <<'EOF'
#!/bin/sh
if [ -n "${MOCK_RAM_TRACE:-}" ]; then printf '%s\n' "$*" >> "$MOCK_RAM_TRACE"; fi
EOF
cat > "$base/bin/dmesg" <<'EOF'
#!/bin/sh
printf 'kernel event %02d\n' $(seq 1 20)
EOF
cat > "$base/bin/nvidia-bug-report.sh" <<'EOF'
#!/bin/sh
printf 'fixture NVIDIA report\n' | gzip > nvidia-bug-report.log.gz
EOF
chmod +x "$base/bin/"*


cat > "$base/bin/setup-inspection.sh" <<'EOF'
#!/bin/sh
set -eu
test "$1" = --no-reboot
if [ "$#" -ne 1 ]; then
    test "$#" -eq 3
    test "$2" = 580-open || test "$2" = latest
    test "$3" = 13.0
fi
if test -e setup-fail; then exit 19; fi
printf 'installed\n' >> setup-calls
mkdir -p projects/deepgadget-log-grabber projects/gadget-burn
touch projects/gadget-burn/Makefile
cp "$MOCK_BIN/deepgadget-log-grabber.sh" projects/deepgadget-log-grabber/
printf 'INSPECTION_CUDA_VERSION=13.0\n'
EOF
cat > "$base/bin/deepgadget-log-grabber.sh" <<'EOF'
#!/bin/sh
set -eu
test "$SKIP_TOOLS" = 1
test "$#" -eq 1
test "$1" = log-grabber
mkdir payload
printf 'fixture diagnostics\n' > payload/system.log
tar -czf "$1.tar.gz" -C payload system.log
rm payload/system.log
rmdir payload
printf 'archive ready\n'
EOF
mkdir -p /usr/local/cuda-13.0/bin
cat > /usr/local/cuda-13.0/bin/nvcc <<'EOF'
#!/bin/sh
echo 'Cuda compilation tools, release 13.0, V13.0.88'
EOF
chmod +x /usr/local/cuda-13.0/bin/nvcc
cat > "$base/bin/apt-cache" <<'EOF'
#!/bin/sh
for pkg in libnccl2 libnccl-dev; do
    printf '%s | 2.32.6-1+cuda13.5 | repo\n' "$pkg"
    if [ "${MOCK_NO_NCCL:-0}" -eq 0 ]; then
        printf '%s | 2.29.7-1+cuda13.0 | repo\n' "$pkg"
    fi
done
EOF
cat > "$base/bin/apt-get" <<'EOF'
#!/bin/sh
test "$*" = 'install -y libnccl2=2.29.7-1+cuda13.0 libnccl-dev=2.29.7-1+cuda13.0' || exit 1
printf '%s\n' "$3" "$4" > "$MOCK_BIN/installed-nccl"
EOF
cat > "$base/bin/dpkg-query" <<'EOF'
#!/bin/sh
case "$*" in
    *' libnccl2 libnccl-dev'|*' libnccl2')
        test -f "$MOCK_BIN/installed-nccl" || exit 1
        awk -F= '{print "installed", $1, $2}' "$MOCK_BIN/installed-nccl" ;;
    *) exec /usr/bin/dpkg-query "$@" ;;
esac
EOF
cat > "$base/bin/git" <<'EOF'
#!/bin/sh
case "$1" in
    init) mkdir -p "$2" ;;
    clone)
      test "$2 $3 $4 $5" = '--depth=1 --branch v0.7.0 https://github.com/furiosa-ai/furiosa-opt.git' || exit 1
      mkdir -p "$6"
      ;;
    -C) shift; cd "$1"; shift; case "$*" in
      "fetch --depth=1 https://github.com/furiosa-ai/furiosa-opt.git refs/tags/v0.7.0:refs/tags/v0.7.0") : ;;
      "fetch --depth=1 https://github.com/NVIDIA/nccl-tests.git afd59abab774a6a4b492eb344bd0c845a0b7bb4d"|"checkout --detach FETCH_HEAD") : ;;
      "fetch --depth=1 https://github.com/DEEPGadget/rngd-burn.git d37643e7812edcc34724bd68bb4e586ae845d06f")
        cp "$MOCK_BIN/setup-furiosa-opt.sh" "$MOCK_BIN/burn.sh" .
        mkdir -p "$CARGO_HOME/bin"
        printf '#!/bin/sh\necho 1.27.0\n' > "$CARGO_HOME/bin/cargo-binstall"
        chmod +x "$CARGO_HOME/bin/cargo-binstall"
        ;;
      'rev-parse HEAD')
        case "$PWD" in
            */furiosa-opt) echo 96cfc0681d1f88758e2cdac05267943eddb4e01c ;;
            */rngd-burn) echo d37643e7812edcc34724bd68bb4e586ae845d06f ;;
            *) exit 1 ;;
        esac ;;
      *) exit 1 ;;
    esac ;;
    *) exit 1 ;;
esac
EOF
cat > "$base/bin/make" <<'EOF'
#!/bin/sh
case "$2" in
    */gadget-burn)
        cd "$2" || exit
        test -f Makefile || exit 1
        if [ "${4:-}" = clean ]; then
            rm -f gadget_burn
        else
            cp "$MOCK_BIN/gadget-burn" gadget_burn
        fi
        exit ;;
esac
test "$1" = -C && test "$5" = CUDA_HOME=/usr/local/cuda-13.0 || exit 1
cd "$2"
mkdir -p build
cp "$MOCK_BIN/nccl" build/all_reduce_perf
EOF
chmod +x "$base/bin/apt-cache" "$base/bin/apt-get" "$base/bin/dpkg-query" "$base/bin/git" "$base/bin/make"
cat > "$base/bin/systemctl" <<'EOF'
#!/bin/sh
case "$1" in
    enable|disable)
        test -f "/etc/systemd/system/$2"
        printf '%s\n' "$1" >> "$MOCK_BIN/service-calls"
        exit 0;;
esac
if test "$*" = '--no-block reboot'; then
    printf 'reboot requested\n' >> "$MOCK_BIN/reboot-calls"
    exit 0
fi
exit 1
EOF
mkdir -p /etc/systemd/system
chmod +x "$base/bin/systemctl"
export MOCK_BIN="$base/bin"
mkdir "$base/setup-ok" "$base/setup-failed" "$base/setup-no-nccl"
touch "$base/setup-failed/setup-fail"
setup() {
    bash /work/run-inspection.sh start --case-id install --sn MOCK8 --os-context test \
        --output "$1" --setup "$base/bin/setup-inspection.sh" --setup-workdir "$2" \
        --driver 580-open --cuda 13.0 --scratch "$base/scratch" \
        --burn-seconds 3 --idle-seconds 0
}

verify_files() {
    started_at=$(jq -er '.started_at' "$1")
    context=$(jq -er '.os_context' "$1")
    folder=$(dirname "$1")
    jq -e '(.items|length)==35 and .items["33_system_versions"].status=="collected" and (has("decision")|not)' "$1" >/dev/null
    jq -r '.items[].log' "$1" | while IFS= read -r file; do
        test -f "$folder/$file" || exit 1
        test "$(sed -n '1p' "$folder/$file")" = "검수 시작 시각: $started_at" || exit 1
        if [ "$context" = test-ssd ]; then
            test "$(sed -n '2p' "$folder/$file")" = '환경: 테스트 SSD (test-ssd)' || exit 1
        else
            test -z "$(sed -n '2p' "$folder/$file")" || exit 1
        fi
    done
}
if command -v python3 || command -v python; then
    printf '테스트는 Python이 없는 컨테이너에서 실행해야 합니다.\n' >&2
    exit 1
fi
if [ "${1:-}" = --demo ]; then
    test -f /.dockerenv
    mkdir -p /demo/home /demo/bundle/setup
    cp -R /work/run-inspection.sh /work/migrate-packages.sh /work/inspection-lib /demo/bundle/
    cp "$base/bin/setup-inspection.sh" /work/setup/build-rngd-burn.sh /demo/bundle/setup/
    sed -i 's/^sleep 2$/sleep 24/' "$base/bin/burnin"
    cd /demo
    export HOME=/demo/home
    export MANYCORE_STORAGE_ROOT=/demo
    printf '\n[데모] GPU 8대, 설치 도구, 재부팅, 부하 시험은 모의 실행입니다.\n'
    printf '[데모] 시작 명령은 bash /demo/bundle/run-inspection.sh 입니다.\n\n'
    status=0
    bash /demo/bundle/run-inspection.sh || status=$?
    test "$status" -eq 3
    manifest=$(find /demo/result -name manifest.json)
    run_dir=$(dirname "$manifest")
    printf '\n[데모] 모의 설치 및 NCCL 빌드 기록\n'
    cat "$run_dir/raw/setup.log"
    tail -n 7 "$run_dir/raw/setup-nccl.log"
    printf '\n[데모] 8초 뒤 모의 재부팅에서 복귀합니다.\n'
    sleep 8
    jq '.setup_boot_id="demo-previous-boot"' "$manifest" > "$base/demo-reboot.json"
    cat "$base/demo-reboot.json" > "$manifest"
    printf '\n[데모] 부하 시험은 약 24초로 시연합니다.\n'
    bash /demo/bundle/run-inspection.sh
    verify_files "$manifest"
    printf '\n[데모] GPU 정보\n'
    cat "$run_dir/08_gpu.log"
    printf '\n[데모] NCCL 결과\n'
    cat "$run_dir/28_nccl.log"
    printf '\n[데모] 검수 결과 위치 %s\n' "$run_dir"
    printf '[데모] 결과 상태 및 항목 수\n'
    jq '{stage, item_count:(.items | length)}' "$manifest"
    printf '[데모] 완료. Docker Desktop에서 Logs와 Files를 열어 결과를 확인할 수 있습니다.\n'
    exec sleep infinity
fi
mkdir -p /var/log/sw-inspection-fixture/nested
printf 'current log\n' > /var/log/sw-inspection-fixture/current.log
printf 'rotated log\n' | gzip > /var/log/sw-inspection-fixture/nested/service.log.1.gz
ln -s /etc/os-release /var/log/sw-inspection-fixture/external-link
failure=0
setup "$base/install-failed" "$base/setup-failed" || failure=$?
test "$failure" -eq 2
test ! -e "$base/bin/reboot-calls"
jq -e '.stage=="blocked" and .items["05_cpu"].status=="pending"' "$base/install-failed"/inspection_*/raw/*/manifest.json
grep -q '19' "$base/install-failed"/inspection_*/raw/*/00_prepare.log

failure=0
MOCK_NO_NCCL=1 setup "$base/install-no-nccl" "$base/setup-no-nccl" || failure=$?
test "$failure" -eq 2
test ! -e "$base/bin/reboot-calls"
grep -q 'CUDA 13.0' "$base/install-no-nccl"/inspection_*/raw/*/raw/setup-nccl.log

wait_status=0
setup "$base/install ok" "$base/setup-ok" || wait_status=$?
test "$wait_status" -eq 3
test ! -e "$base/bin/reboot-calls"
manifest=$(find "$base/install ok" -name manifest.json)
run_dir=$(dirname "$manifest")
test "$(basename "$(dirname "$run_dir")")" = raw
test "$(basename "${run_dir%/raw/*}")" = inspection_MOCK8
unit="/etc/systemd/system/manycore-$(basename "${run_dir%/raw/*}").service"
test ! -e "$unit"
test ! -e "$base/bin/service-calls"
wait_status=0
setup "$base/install ok" "$base/setup-ok" || wait_status=$?
test "$wait_status" -eq 3
jq -e '.stage=="awaiting_reboot" and .items["00_prepare"].status=="reboot_required"
    and .items["05_cpu"].status=="pending"' "$manifest"
jq '.setup_boot_id="mock-previous-boot"' "$manifest" > "$run_dir/temp.json"
mv "$run_dir/temp.json" "$manifest"
setup "$base/install ok" "$base/setup-ok"
test ! -e "$unit"
test ! -e "$base/bin/service-calls"
test "$(wc -l < "$base/setup-ok/setup-calls")" -eq 1
jq -e '.stage=="ready_for_review" and .items["25_burnin"].status=="collected"
    and .items["28_nccl"].status=="collected" and .items["19_bios"].status=="manual"' "$manifest"
verify_files "$manifest"
attachment=$(jq -er '.items["32_log_bundle"] | select(.status=="collected") | .attachments[0].path' "$manifest")
test "$attachment" = attachments/log-grabber.tar.gz
test "$(tar -tzf "$run_dir/$attachment")" = system.log
grep -q 'archive ready' "$run_dir/raw/32_log_bundle.log"
jq -e '.items["32_log_bundle"].attachments | map(.filename) ==
    ["log-grabber.tar.gz","installed-packages.tsv","var-log.tar.gz","dmesg.log","ipmi-sel.log","nvidia-bug-report.log.gz",
     "burnin-temperatures.csv"]' "$manifest"
awk -F, '
    NR==1 {
        if ($1!="Timestamp") exit 1
        for (i=2; i<=NF; i++) {
            if ($i=="CPU Package1 Temp(C)") cpu=i
            if ($i=="BMC DIMM A1 Temp (C)") dimm=i
        }
        width=NF
        next
    }
    NF!=width {exit 1}
    {if (cpu && $cpu==47) cpu_seen=1; if (dimm && $dimm==49) dimm_seen=1}
    END {if (!cpu_seen || !dimm_seen) exit 1}
' "$run_dir/attachments/burnin-temperatures.csv"
gzip -t "$run_dir/attachments/nvidia-bug-report.log.gz"
test -f "$run_dir/attachments/dmesg.log"
test -f "$run_dir/attachments/ipmi-sel.log"
grep -Eq '^jq[[:space:]]+[^[:space:]]+' "$run_dir/attachments/installed-packages.tsv"
packages=$(dpkg-query -W -f='${db:Status-Status}\n' | grep -cx installed)
test "$(wc -l < "$run_dir/attachments/installed-packages.tsv")" -eq "$((packages+2))"
tar -tzf "$run_dir/attachments/var-log.tar.gz" > "$base/var-log.members"
grep -Fxq './sw-inspection-fixture/current.log' "$base/var-log.members"
grep -Fxq './sw-inspection-fixture/nested/service.log.1.gz' "$base/var-log.members"
tar -tvzf "$run_dir/attachments/var-log.tar.gz" './sw-inspection-fixture/external-link' |
    grep -Fq './sw-inspection-fixture/external-link -> /etc/os-release'
nvidia-smi > "$base/nvidia-smi.expected"
nvidia_lines=$(wc -l < "$base/nvidia-smi.expected")
cmp "$base/nvidia-smi.expected" <(sed -n "3,$((nvidia_lines+2))p" "$run_dir/08_gpu.log")
cmp "$base/nvidia-smi.expected" <(sed -n "1,${nvidia_lines}p" "$run_dir/raw/08_gpu.log")
grep -Eq '^0 +\| 0000:00:00.0 +\| MOCK-SN-0$' "$run_dir/08_gpu.log"
test "$(grep -c 'Mock NVIDIA GPU' "$run_dir/08_gpu.log")" -eq 8
grep -q 'Driver Version: 580.196.07' "$run_dir/08_gpu.log"
grep -q 'Burn-In 실행 중' "$run_dir/12_pcie.log"
grep -Eq '^0 +\| 0000:00:00.0 .*\| Mock NVIDIA GPU$' "$run_dir/12_pcie.log"
grep -Eq '^PCIe 스위치 +\| 0000:02:00.0 .*\| Broadcom / LSI PEX 88096' "$run_dir/12_pcie.log"
grep -Eq '^RAID +\| 0000:03:00.0 .*\| Mock MegaRAID' "$run_dir/12_pcie.log"
grep -Eq '^InfiniBand +\| 0000:04:00.0 .*\| Mock InfiniBand Adapter' "$run_dir/12_pcie.log"
grep -q 'Mock Custom PCIe Endpoint' "$run_dir/12_pcie.log"
grep -Eq '^NVMe +\| 0000:06:00.0 .*[|] Mock NVMe SSD' "$run_dir/12_pcie.log"
if grep -Eq 'Mock Root Port|Mock Onboard Ethernet|ASPEED Graphics Family|Mock Board Instrumentation|Mock NVIDIA GPU Audio' \
    "$run_dir/10_other_pci.log" "$run_dir/12_pcie.log"; then exit 1; fi
grep -Fxq 'CPU / Tctl 최대: 47 °C' "$run_dir/25_burnin.log"
grep -Fxq 'GPU / GPU 1 최대: 73 °C' "$run_dir/25_burnin.log"
grep -Eq '^1 +\| +56\.50 +\| +99\.9$' "$run_dir/25_burnin.log"
test -f "$run_dir/burnin/cpu.log"
grep -Fq 'CPU + RAM + GPU' "$run_dir/25_burnin.log"
test -s "$run_dir/burnin/temperatures.csv"
grep -Fxq 'CPU 클럭 (부하 중)' "$run_dir/25_burnin.log"
grep -Eq '^CPU (열 )?쓰로틀링: ' "$run_dir/25_burnin.log"
test -s "$run_dir/burnin/cpu-clock.csv"
test -s "$run_dir/burnin/dimm-temperatures.tsv"
grep -Eq '^DIMM A1 Temp +\| +34 +\| +49$' "$run_dir/25_burnin.log"
grep -Eq '^DIMM B1 Temp +\| +36\.25 +\| +51\.25$' "$run_dir/25_burnin.log"
if grep -Eq 'System Temp|DIMM C1 Temp|DIMM Voltage' "$run_dir/burnin/dimm-temperatures.tsv"; then exit 1; fi
grep -q '종료 코드: 0' "$run_dir/26_memory_test.log"
grep -Fq '시험 가능한 NVMe 동시 부하 대상 없음' "$run_dir/27_disk_test.log"
test ! -e "$run_dir/burnin/disk.json"
test "$(grep -cF 'Avg bus bandwidth : 41' "$run_dir/28_nccl.log")" -eq 2
grep -Fq '실제 통신 경로: SHM (1)' "$run_dir/28_nccl.log"
grep -Fq '실제 통신 경로: P2P/CUMEM (1)' "$run_dir/28_nccl.log"
for event in 'kernel event 01' 'kernel event 20'; do
    grep -Fxq "$event" "$run_dir/30_dmesg.log"
    grep -Fxq "$event" "$run_dir/attachments/dmesg.log"
done
grep -Fxq 'IPMI SEL 이벤트 없음' "$run_dir/31_sel.log"
test ! -e "$run_dir/raw/dmesg-before.log"
test ! -e "$run_dir/raw/sel-before.log"
grep -Fq '2.29.7-1+cuda13.0' "$run_dir/raw/setup-nccl.log"
nccl_path=$(saved_option "$run_dir/.resume.json" --nccl)
[[ $nccl_path == "$MANYCORE_STORAGE_ROOT/build/nccl-tests/cuda-13.0/"* && -x $nccl_path ]]
test -z "$(ls -A "$base/scratch")"

CUDA_VISIBLE_DEVICES=0 bash /work/inspection-lib/stress-tests.sh --burning gpu-only --gpus 1 \
    --burn-seconds 3 --idle-seconds 0 --serial NATIVE-GPU --output "$base/native-tests" --setup-workdir "$base/setup-ok"
native=$(dirname "$base/native-tests"/inspection_NATIVE-GPU/raw/*/manifest.json)
jq -e '.steps.tests.status=="completed" and .items["25_burnin"].status=="collected"' "$native/manifest.json"
for file in log-grabber.tar.gz dmesg.log ipmi-sel.log nvidia-bug-report.log.gz; do
    test -f "$native/attachments/$file"
done
grep -Eq '^1 +\| +56\.50 +\| +99\.9$' "$native/25_burnin.log"
test "$(wc -l < "$native/burnin/gadget-burn.csv")" -eq 2
test ! -e "$native/burnin/cpu.log"
test ! -e "$native/burnin/memory.log"
test ! -e "$native/burnin/disk.json"

bash /work/inspection-lib/stress-tests.sh --inspection-type hardware --burning gpu-only --gpus 0,1 \
    --burn-seconds 3 --idle-seconds 0 --serial NATIVE-HW --output "$base/native-tests" --setup-workdir "$base/setup-ok"
native_hw=$(dirname "$base/native-tests"/inspection_NATIVE-HW/raw/*/manifest.json)
jq -e '.items["25_burnin"].status=="not_collected" and .items["28_nccl"].status=="not_collected"' "$native_hw/manifest.json"
grep -Fq 'NCCL은 소프트웨어 검수에서 실행합니다.' "$native_hw/28_nccl.log"
test ! -e "$native_hw/raw/setup-nccl.log"
test ! -e "$native_hw/raw/build-gadget-burn.log"

test -x "$base/setup-ok/projects/gadget-burn/gadget_burn"
grep -Fxq "공용 빌드 디렉터리: $base/setup-ok/projects/gadget-burn" "$native/raw/build-gadget-burn.log"
test -z "$(find "$MANYCORE_STORAGE_ROOT/build" -type d -name 'gadget-burn.*' -print -quit)"

for attempt in 1 2; do
    bash /work/run-inspection.sh step logs --sn LOGS-ONLY --inspection-type software \
        --output "$base/logs-only" --setup-workdir "$base/setup-ok"
    logs_case="$base/logs-only/inspection_LOGS-ONLY"
    test -L "$logs_case/software"
    test -f "$logs_case/software/attachments/log-grabber.tar.gz"
    jq -e '.stage=="step_complete" and .steps.logs.status=="completed" and (.steps.tests==null)' \
        "$logs_case/software/manifest.json"
    test ! -e "$logs_case/software/attachments/burnin-temperatures.csv"
    if [ "$attempt" = 1 ]; then
        mkdir "$logs_case/software/burnin"
        printf 'measured_at,source,sensor,temperature_c\nfixture,CPU,Tctl,48\n' \
            > "$logs_case/software/burnin/temperatures.csv"
        printf 'existing temperature attachment\n' > "$logs_case/software/attachments/burnin-dimm-temperatures.tsv"
    fi
done
grep -Fxq 'existing temperature attachment' "$logs_case/software/attachments/burnin-dimm-temperatures.tsv"

mv "$base/bin/nvidia-smi" "$base/nvidia-smi.saved"
bash /work/run-inspection.sh collect --case-id docker-basic --serial NO-GPU --os-context test --output "$base/basic"
failure=0
bash /work/run-inspection.sh collect --case-id docker-blocked --serial NO-GPU --os-context test \
    --output "$base/blocked" --run-tests --burnin "$base/bin/burnin" \
    --nccl "$base/bin/nccl" --scratch "$base/scratch" || failure=$?
test "$failure" -eq 2
for dir in basic blocked; do
    manifest=$(find "$base/$dir" -name manifest.json)
    verify_files "$manifest"
    jq -e '.items["08_gpu"].status=="error" and .items["25_burnin"].status=="not_collected"' "$manifest"
done
jq -e '.stage=="ready_for_review"' "$base/basic"/inspection_*/raw/*/manifest.json
jq -e '.stage=="blocked"' "$base/blocked"/inspection_*/raw/*/manifest.json
jq -e '.items["32_log_bundle"] | .status=="error" and (.attachments | map(.filename) | contains(["installed-packages.tsv","var-log.tar.gz"]) and (index("log-grabber.tar.gz") | not))' \
    "$base/basic"/inspection_*/raw/*/manifest.json

mkdir -p "$base/invalid-bundle/projects/deepgadget-log-grabber"
cat > "$base/invalid-bundle/projects/deepgadget-log-grabber/deepgadget-log-grabber.sh" <<'EOF'
#!/bin/sh
printf 'invalid gzip contents\n' > "$1.tar.gz"
EOF
bash /work/run-inspection.sh collect --case-id invalid-bundle --serial SIM --os-context test \
    --output "$base/invalid-result" --setup-workdir "$base/invalid-bundle"
jq -e '.items["32_log_bundle"] | .status=="error" and (.attachments | map(.filename) | contains(["installed-packages.tsv","var-log.tar.gz"]) and (index("log-grabber.tar.gz") | not))' \
    "$base/invalid-result"/inspection_*/raw/*/manifest.json
grep -Fq '아카이브가 비어 있거나 손상됐습니다.' "$base/invalid-result"/inspection_*/software/32_log_bundle.log

mv "$base/nvidia-smi.saved" "$base/bin/nvidia-smi"
mkdir "$base/no-args"
mkdir -p "$base/default-bundle/setup"
cp -R /work/run-inspection.sh /work/migrate-packages.sh /work/inspection-lib "$base/default-bundle/"
cp "$base/bin/setup-inspection.sh" /work/setup/build-rngd-burn.sh "$base/default-bundle/setup/"
ln -s /usr/local/cuda-13.0 /usr/local/cuda
chmod 755 "$base"
useradd --create-home --home-dir "$base/operator home" inspection-operator
chown inspection-operator "$base/default-bundle"
wait_status=0
(
    cd "$base/no-args"
    MANYCORE_STORAGE_ROOT= SUDO_USER=inspection-operator HOME=/root bash "$base/default-bundle/run-inspection.sh"
) || wait_status=$?
test "$wait_status" -eq 3
default_root="$base/default-bundle"
default_manifest=$(find "$default_root/result" -name manifest.json)
test -f "$default_manifest"
test ! -d "$base/operator home/fio-test"
test "$(stat -c %G "$default_root/result")" = "$(id -gn inspection-operator)"
test ! -d "$base/no-args/result"
jq -e '.stage=="awaiting_reboot" and .os_context=="unknown"
    and (.case_id|length)>0 and (.serial|length)>0' "$default_manifest"
jq -e '
    . as $args | index("--scratch") as $i | index("--burn-seconds") as $j |
    $args[$i+1]=="" and $args[$j+1]=="3600"' "$(dirname "$default_manifest")/.resume.json"
default_resume="$(dirname "$default_manifest")/.resume.json"
test "$(saved_option "$default_resume" --idle-seconds)" = 60
cat > "$base/bin/sleep" <<'EOF'
#!/bin/sh
exec /bin/sleep 0.1
EOF
chmod +x "$base/bin/sleep"
jq '.setup_boot_id="mock-previous-boot"' "$default_manifest" > "$base/default-reboot.json"
cat "$base/default-reboot.json" > "$default_manifest"
(
    cd "$base/no-args"
    MANYCORE_STORAGE_ROOT= SUDO_USER=inspection-operator HOME=/root bash "$base/default-bundle/run-inspection.sh"
)
jq -e '.stage=="ready_for_review" and .items["28_nccl"].status=="collected"' "$default_manifest"
grep -Eq '^GPU +\| +GPU 0 +\| +Core \[nvidia-smi\] +\| +34 +\| +34 +\| +34' "$(dirname "$default_manifest")/idle-temperatures.log"
grep -Eq ',60,GPU,GPU 0,Core,34,0,nvidia-smi$' "$(dirname "$default_manifest")/idle-temperatures/gpu.csv"
verify_files "$default_manifest"

cat > "$base/bin/dnf" <<'EOF'
#!/bin/sh
if [ "$1" = -q ] && [ "$2" = repoquery ]; then
    printf '%s\n' 'libnccl 2.28.9-1+cuda13.0' 'libnccl-devel 2.28.9-1+cuda13.0' \
        'libnccl 2.32.6-1+cuda13.5' 'libnccl-devel 2.32.6-1+cuda13.5'
else
    test "$*" = 'install -y libnccl-2.28.9-1+cuda13.0.x86_64 libnccl-devel-2.28.9-1+cuda13.0.x86_64'
fi
EOF
chmod +x "$base/bin/dnf"
bash -euo pipefail -c '
    source /work/inspection-lib/results.sh
    source /work/inspection-lib/nccl.sh
    command() { if [[ $1 == -v && $2 == apt-get ]]; then return 1; fi; builtin command "$@"; }
    run_dir=$1
    mkdir -p "$run_dir/raw"
    install_nccl_packages 13.0 > "$run_dir/raw/setup-nccl.log"
    grep -Fq "libnccl-devel-2.28.9-1+cuda13.0.x86_64" "$run_dir/raw/setup-nccl.log"
' bash "$base/dnf-test"

wait_status=0
bash /work/run-inspection.sh --sn DEMO-SN-001 --output "$base/cuda-only" --scratch "$base/scratch" \
    --setup "$base/bin/setup-inspection.sh" --setup-workdir "$base/setup-ok" \
    --cuda 13.0 --gpus 1,3 --no-reboot || wait_status=$?
test "$wait_status" -eq 3
jq -e '.serial=="DEMO-SN-001"' "$base/cuda-only/inspection_DEMO-SN-001/raw"/*/manifest.json
jq -e '. as $args | index("--gpus") as $i | $args[$i+1]=="1,3"' \
    "$base/cuda-only/inspection_DEMO-SN-001/raw"/*/.resume.json

bash /work/run-inspection.sh collect --case-id first --sn DG-01 --os-context test --output "$base/repeat"
touch "$base/repeat/inspection_DG-01/old-result"
mkdir "$base/repeat/inspection_other"
bash /work/run-inspection.sh collect --case-id second --sn DG-01 --os-context test --output "$base/repeat"
case_dir="$base/repeat/inspection_DG-01"
test -e "$case_dir/old-result"
jq -e '.case_id=="second" and .serial=="DG-01"' "$case_dir/software/manifest.json"
test "$(find "$case_dir/raw" -name manifest.json | wc -l)" -eq 2
bash /work/run-inspection.sh --inspection-type hardware --release-type rma --case-id hw \
    --sn DG-01 --os-context test --output "$base/repeat"
jq -e '.case_id=="hw" and .inspection_type=="hardware" and .release_type=="rma" and .burning=="off"' \
    "$case_dir/hardware/manifest.json"
test -r "$case_dir/hardware/hw/serials.csv"
jq -e '.items | (has("33_system_versions") or has("34_additional_packages")) | not' "$case_dir/hardware/manifest.json"
grep -Eq '^OS 배포판[[:blank:]]+\|[[:blank:]]+Ubuntu' "$case_dir/software/33_system_versions.log"
grep -Eq '^Python 3[[:blank:]]+\|[[:blank:]]+미설치$' "$case_dir/software/33_system_versions.log"
test -L "$case_dir/software"
test "$(find -P "$case_dir/raw" -type f -name manifest.json | wc -l)" -eq 3
jq -e '.hardware.case_id=="hw" and .software.case_id=="second"
    and .hardware_only_or_count_changed==[] and .software_only_or_count_changed==[]' "$case_dir/cross-check.json"
test -d "$base/repeat/inspection_other"
test -z "$(find "$base/repeat" -maxdepth 1 -name 'inspection_DG-01_*' -print)"
mkdir "$base/repeat/inspection_unsafe"
code=0
bash /work/run-inspection.sh collect --case-id unsafe --sn unsafe --os-context test --output "$base/repeat" ||
    code=$?
test "$code" -ne 0
test -d "$base/repeat/inspection_unsafe"

export MOCK_LOAD_TRACE="$base/workloads"
for type in ADD RMA; do
    : > "$MOCK_LOAD_TRACE"
    dimm_absent=0
    nccl_path="$base/bin/nccl"
    expected_nccl=collected
    if [ "$type" = RMA ]; then
        dimm_absent=1
        nccl_path="$base/missing-nccl"
        expected_nccl=error
    fi
    MOCK_DIMM_ABSENT=$dimm_absent bash /work/run-inspection.sh start --case-id "$type" --sn "$type" --os-context test \
        --output "$base/profiles" --inspection-type software --release-type "$type" \
        --burnin "$base/bin/burnin" --nccl "$nccl_path" --burn-seconds 3 --idle-seconds 0
    profile="$base/profiles/inspection_$type/software"
    grep -q '^burn 3 5' "$MOCK_LOAD_TRACE"
    test "$(wc -l < "$MOCK_LOAD_TRACE")" -eq 1
    grep -Fq '동시 부하: CPU + RAM + GPU' "$profile/25_burnin.log"
    grep -Fq '유휴 온도 측정' "$profile/25_burnin.log"
    grep -Fq 'GPU1(C) 최대: 71 °C' "$profile/25_burnin.log"
    test -s "$profile/burnin/temperatures.csv"
    jq -e --arg nccl "$expected_nccl" '.burning=="no-disk"
        and .items["25_burnin"].status=="collected" and .items["27_disk_test"].status=="not_collected"
        and .items["28_nccl"].status==$nccl' "$profile/manifest.json"
done
grep -Fq '미수집 · 읽을 수 있는 DIMM 온도 센서 없음' "$base/profiles/inspection_RMA/software/25_burnin.log"
: > "$MOCK_LOAD_TRACE"
bash /work/run-inspection.sh collect --case-id off --sn off --os-context test \
    --output "$base/profiles" --release-type RMA --burning off --run-tests \
    --nccl "$base/bin/nccl"
test ! -s "$MOCK_LOAD_TRACE"
test ! -d "$base/profiles/inspection_off/software/burnin"
jq -e '.burning=="off" and .items["25_burnin"].status=="not_collected"
    and .items["27_disk_test"].status=="not_collected" and .items["28_nccl"].status=="collected"' \
    "$base/profiles/inspection_off/raw"/*/manifest.json
unset MOCK_LOAD_TRACE

export MOCK_BURN_MASK_TRACE="$base/gpu-mask" MOCK_RAM_TRACE="$base/ram-args"
ram_workers=$(( $(nproc) / 4 ))
if [ "$ram_workers" -lt 2 ]; then ram_workers=2; fi
if [ "$ram_workers" -gt 16 ]; then ram_workers=16; fi
for target in all 1,3; do
    : > "$MOCK_BURN_MASK_TRACE"
    : > "$MOCK_RAM_TRACE"
    CUDA_VISIBLE_DEVICES=7 bash /work/run-inspection.sh collect --case-id "$target" --sn "$target" \
        --os-context test --output "$base/gpu-targets" --release-type ADD --run-tests \
        --gpus "$target" --burnin "$base/bin/burnin" --nccl "$base/bin/nccl" --burn-seconds 3 --idle-seconds 0
    if [ "$target" = all ]; then
        profile="$base/gpu-targets/inspection_all/software"
        test "$(cat "$MOCK_BURN_MASK_TRACE")" = unset
    else
        profile="$base/gpu-targets/inspection_1_3/software"
        test "$(cat "$MOCK_BURN_MASK_TRACE")" = GPU-00000000-0000-0000-0000-000000000001,GPU-00000000-0000-0000-0000-000000000003
    fi
    grep -Fxq "GPU 버닝 대상: $target" "$profile/25_burnin.log"
    awk '/RAM 용량 기준:/ {if ($4*80/100 < $8 || int($4*80/100) != $8 || $13 > $8 || $13 <= 0) exit 1; found=1}
         END {if (!found) exit 1}' "$profile/25_burnin.log"
    allocated=$(sed -nE 's/.*부하 할당: ([0-9]+) MiB/\1/p' "$profile/25_burnin.log")
    test "$(grep -c -- "--vm $ram_workers --vm-bytes $((allocated / ram_workers))M --vm-keep --timeout 3s" "$MOCK_RAM_TRACE")" -eq 1
done
: > "$MOCK_BURN_MASK_TRACE"
code=0
bash /work/run-inspection.sh collect --case-id missing-gpu --sn missing-gpu --os-context test \
    --output "$base/gpu-targets" --release-type ADD --run-tests --gpus 99 \
    --burnin "$base/bin/burnin" --nccl "$base/bin/nccl" --burn-seconds 3 --idle-seconds 0 || code=$?
test "$code" -eq 2
test ! -s "$MOCK_BURN_MASK_TRACE"
: > "$MOCK_RAM_TRACE"
MOCK_GPU_COUNT=1 bash /work/run-inspection.sh collect --case-id single --sn single --os-context test \
    --output "$base/gpu-targets" --release-type ADD --run-tests --gpus 0 --memory-mib 64 \
    --burnin "$base/bin/burnin" --nccl "$base/bin/nccl" --burn-seconds 3 --idle-seconds 0
test "$(grep -c -- "--vm $ram_workers --vm-bytes $((64 / ram_workers))M --vm-keep --timeout 3s" "$MOCK_RAM_TRACE")" -eq 1
jq -e '.items["25_burnin"].status=="collected" and .items["28_nccl"].status=="not_collected"' \
    "$base/gpu-targets/inspection_single/raw"/*/manifest.json
unset MOCK_BURN_MASK_TRACE MOCK_RAM_TRACE

mkdir "$base/version-bin"
cat > "$base/version-bin/apt-cache" <<'EOF'
#!/bin/bash
if [[ $1 == pkgnames ]]; then
    case "$2" in
        nvidia-driver-) printf '%s\n' nvidia-driver-580-open nvidia-driver-620-open ;;
        cuda-toolkit-) printf '%s\n' cuda-toolkit-13-0 cuda-toolkit-13-5 ;;
    esac
    exit
fi
shift
for package; do
    case "$package" in
        nvidia-open|nvidia-driver-open) versions=(580.196.07-1 620.12.01-1 580.200.01-1) ;;
        cuda-toolkit-13-0) versions=(13.0.1-1 13.0.3-1) ;;
        cuda-toolkit-13-5) versions=(13.5.0-1 13.5.2-1) ;;
        libnccl2|libnccl-dev) versions=(2.29.7-1+cuda13.0 2.32.6-1+cuda13.5) ;;
        gcc-*) versions=(1.0.0-1) ;;
        *) continue ;;
    esac
    for version in "${versions[@]}"; do printf '%s | %s | mock repo\n' "$package" "$version"; done
done
EOF
cat > "$base/version-bin/apt-get" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$VERSION_LOG"
for arg; do
    if [[ $arg == gcc-* ]]; then
        printf '#!/bin/sh\nexit 0\n' > "${VERSION_LOG%/*}/version-bin/$arg"
        chmod +x "${VERSION_LOG%/*}/version-bin/$arg"
    fi
done
EOF
cat > "$base/version-bin/dpkg-query" <<'EOF'
#!/bin/sh
printf 'install ok installed'
EOF
chmod +x "$base/version-bin/"*
export VERSION_LOG="$base/versions.log"
PATH="$base/version-bin:$PATH" bash /work/setup/install-nvidia.sh --non-interactive
grep -q 'nvidia-open=620.12.01-1 .*cuda-toolkit-13-5=13.5.2-1' "$VERSION_LOG"
grep -Fxq 'install -y libnccl2=2.32.6-1+cuda13.5 libnccl-dev=2.32.6-1+cuda13.5' "$VERSION_LOG"
: > "$VERSION_LOG"
PATH="$base/version-bin:$PATH" bash /work/setup/install-nvidia.sh --non-interactive 580.196.07-open 13.0.3
grep -q 'nvidia-open=580.196.07-1 .*cuda-toolkit-13-0=13.0.3-1' "$VERSION_LOG"
: > "$VERSION_LOG"
PATH="$base/version-bin:$PATH" bash /work/setup/install-nvidia.sh --non-interactive latest 13.0.3
grep -q 'nvidia-open=620.12.01-1 .*cuda-toolkit-13-0=13.0.3-1' "$VERSION_LOG"
: > "$VERSION_LOG"
PATH="$base/version-bin:$PATH" bash /work/setup/install-nvidia.sh --driver-version 580 --cuda-version 13.0 --non-interactive
grep -q 'nvidia-open=580.200.01-1 .*cuda-toolkit-13-0=13.0.3-1' "$VERSION_LOG"
printf 'Bash workflow passed without Python\n'

mkdir -p "$base/driver-setup" "$base/inspection-lib" "$base/driver-bin"
cat > "$base/bin/tt-smi" <<'EOF'
#!/bin/sh
case "$1" in
    --version) echo 5.0.1 ;;
    -ls) echo 'Tenstorrent board 0000:20:00.0' ;;
    *) exit 2 ;;
esac
EOF
chmod +x "$base/bin/tt-smi"
cp /work/setup/{setup-inspection,install-tenstorrent,install-furiosa,npu-driver-apt,tt-python,build-rngd-burn}.sh "$base/driver-setup/"
cp /work/inspection-lib/{accelerators,execution-log,package-origins,results,rngd-burn,tt-burnin,storage,text-log}.sh "$base/inspection-lib/"
cp -r /work/inspection-lib/accel "$base/inspection-lib/"
cat > "$base/driver-setup/install-projects.sh" <<'EOF'
#!/bin/sh
set -eu
printf '%s %s\n' "${0##*/}" "$*" >> "$DRIVER_TRACE"
if [ "$1" = --clone-only ]; then
    mkdir -p projects/deepgadget-log-grabber
    cp "$MOCK_BIN/deepgadget-log-grabber.sh" projects/deepgadget-log-grabber/
    if [ "${3:-}" = gadget-burn ]; then
        mkdir -p projects/gadget-burn
        touch projects/gadget-burn/Makefile
    fi
fi
EOF
cat > "$base/driver-setup/install-nvidia.sh" <<'EOF'
#!/bin/sh
printf '%s %s\n' "${0##*/}" "$*" >> "$DRIVER_TRACE"
printf 'INSPECTION_CUDA_VERSION=13.0\n'
EOF
cat > "$base/driver-setup/install-gadgetini.sh" <<'EOF'
#!/bin/sh
printf '%s\n' "${0##*/}" >> "$DRIVER_TRACE"
EOF
for tool in docker storcli; do
    cat > "$base/driver-setup/install-$tool.sh" <<'EOF'
#!/bin/sh
printf '%s %s\n' "${0##*/}" "$*" >> "$DRIVER_TRACE"
EOF
done
cat > "$base/driver-setup/apply-system-settings.sh" <<'EOF'
#!/bin/sh
printf '%s %s\n' "${0##*/}" "$1" >> "$DRIVER_TRACE"
EOF
cat > "$base/driver-bin/apt-get" <<'EOF'
#!/bin/sh
printf 'apt-get %s\n' "$*" >> "$DRIVER_TRACE"
case "$*" in
    *furiosa-driver-rngd*)
        bash -c 'source /etc/dkms/furiosa-driver-rngd.conf
            [[ $(uname -r) =~ $BUILD_EXCLUSIVE_KERNEL && ! 5.15.0-113-generic =~ $BUILD_EXCLUSIVE_KERNEL ]]' ;;
esac
EOF
cat > "$base/driver-bin/dkms" <<'EOF'
#!/bin/sh
test "$1" = status || exit 1
printf 'furiosa-driver-rngd/2026.4.1, %s, x86_64: installed\n' "$5"
EOF
cat > "$base/driver-bin/modinfo" <<'EOF'
#!/bin/sh
printf '%s SMP\n' "$2"
EOF
cat > "$base/driver-bin/apt-cache" <<'EOF'
#!/bin/sh
if [ "$1" = madison ]; then exec "$MOCK_BIN/apt-cache" "$@"; fi
test "$1" = show || exit 2
printf 'Package: %s\n' "$2"
EOF
chmod +x "$base/driver-bin/"*
mkdir -p /etc/dkms
export DRIVER_TRACE="$base/driver-trace"
export MANYCORE_DEFER_RNGD_BUILD=1
export MOCK_PCI='0000:20:00.0 1200: 1e52:401e
0000:21:00.0 1200: 1e52:b140
0000:30:00.0 1200: 1ed2:0001
0000:40:00.1 0403: 10de:22bb'
PATH="$base/driver-bin:$PATH" bash "$base/driver-setup/setup-inspection.sh" --no-reboot
grep -Fxq 'apt-get install -y tenstorrent-dkms tt-smi psmisc' "$DRIVER_TRACE"
grep -q '^apt-get install -y furiosa-driver-rngd furiosa-smi ' "$DRIVER_TRACE"
test ! -e /etc/dkms/furiosa-driver-rngd.conf
if grep -q install-nvidia.sh "$DRIVER_TRACE"; then exit 1; fi
if grep -Fq install-docker.sh "$DRIVER_TRACE"; then exit 1; fi
grep -Fxq "install-storcli.sh --if-detected" "$DRIVER_TRACE"
: > "$DRIVER_TRACE"
PATH="$base/driver-bin:$PATH" bash "$base/driver-setup/install-tenstorrent.sh" 2.12.0 5.0.1
grep -Fxq 'apt-get install -y --allow-downgrades tenstorrent-dkms=2.12.0 tt-smi=5.0.1 psmisc' "$DRIVER_TRACE"
PATH="$base/driver-bin:$PATH" bash "$base/driver-setup/install-furiosa.sh" --driver-only rngd 2026.4.0
grep -q '^apt-get install -y --allow-downgrades furiosa-driver-rngd=2026.4.0 furiosa-smi ' "$DRIVER_TRACE"
: > "$DRIVER_TRACE"
PATH="$base/driver-bin:$PATH" bash "$base/driver-setup/install-furiosa.sh" --driver-only
grep -q '^apt-get install -y furiosa-driver-rngd furiosa-smi ' "$DRIVER_TRACE"
export MOCK_PCI="$MOCK_PCI
0000:40:00.0 0302: 10de:2684"
PATH="$base/driver-bin:$PATH" bash "$base/driver-setup/setup-inspection.sh" --no-reboot 580-open 13.0
grep -Fxq 'install-nvidia.sh --non-interactive 580-open 13.0' "$DRIVER_TRACE"
if grep -Fq install-docker.sh "$DRIVER_TRACE"; then exit 1; fi
PATH="$base/driver-bin:$PATH" bash "$base/driver-setup/setup-inspection.sh" --no-reboot --install-docker 580-open 13.0
grep -Fxq 'install-docker.sh --nvidia' "$DRIVER_TRACE"
grep -Fxq 'install-storcli.sh --if-detected' "$DRIVER_TRACE"
grep -Fxq 'install-gadgetini.sh' "$DRIVER_TRACE"
grep -Fxq 'apply-system-settings.sh updates' "$DRIVER_TRACE"
grep -Fxq 'apply-system-settings.sh boot' "$DRIVER_TRACE"
export MOCK_PCI='0000:20:00.0 1200: 1e52:ffff'
code=0
PATH="$base/driver-bin:$PATH" bash "$base/driver-setup/setup-inspection.sh" --no-reboot || code=$?
test "$code" -eq 2

printf '#!/bin/sh\necho "Tenstorrent board 0000:20:00.0"\n' > "$base/bin/tt-smi"
cat > "$base/bin/tt-burnin" <<'EOF'
#!/bin/bash
printf 'Starting TT-Burnin workload on all boards\n'
while ! read -r -t 0.2; do
    printf '│ 0 │ 0.74 / 0.84 │ 73.0 / 170.0 │ 653 / 1000 │ 54.0 / 56.0 │ 41.3 / 75.0 │\n'
done
printf 'Stopping TT-Burnin workload on all boards.\n'
EOF
chmod +x "$base/bin/tt-burnin"
cat > "$base/bin/furiosa-smi" <<'EOF'
#!/bin/sh
if [ "$*" = 'info --format full' ]; then
    printf 'Furiosa board\n| Arch | Device | S/N | PCI-BDF |\n| %s | npu0 | MOCK-RNGD-SN | 0000:30:00.0 |\n' "${MOCK_RNGD_ARCH:-rngd}"
    exit
fi
printf 'Furiosa board\n| %s | npu0 | mock | 30.25°C | 34.00 W | 0000:30:00.0 |\n' "${MOCK_RNGD_ARCH:-rngd}"
EOF
chmod +x "$base/bin/tt-smi" "$base/bin/furiosa-smi"
export MOCK_PCI='0000:20:00.0 1200: 1e52:401e
0000:30:00.0 1200: 1ed2:0001'
bash /work/run-inspection.sh collect --case-id npu --sn npu --os-context test --output "$base/npu" \
    --release-type ADD --run-tests --memory-mib 64 --burn-seconds 1
jq -e '.accelerators==["furiosa-rngd","tenstorrent"] and .items["25_burnin"].status=="collected"
    and .items["26_memory_test"].status=="collected" and .items["28_nccl"].status=="not_collected"' \
    "$base/npu/inspection_npu/raw"/*/manifest.json
grep -q 'Tenstorrent board' "$base/npu/inspection_npu/software/08_gpu.log"
grep -q 'Furiosa board' "$base/npu/inspection_npu/software/08_gpu.log"
grep -q 'MOCK-RNGD-SN' "$base/npu/inspection_npu/software/08_gpu.log"
grep -Fq 'Tenstorrent TT-Burnin' "$base/npu/inspection_npu/software/25_burnin.log"

# Exercise the whole entry point against the real setup orchestrator and NPU installers.
export PATH="$base/driver-bin:$PATH"
cat > "$base/bin/setup-furiosa-opt.sh" <<'EOF'
#!/bin/bash
set -e
[[ $1 == --no-verify && $2 == --repo-dir && -d $3 && $CARGO_HOME == "$HOME/.cargo" ]]
printf 'Toolchain 0.7.0 prepared\n'
EOF
cat > "$base/bin/cargo" <<'EOF'
#!/bin/sh
test "$*" = 'furiosa-opt build --bin npu_burn --release' || exit 1
test "$CARGO_TARGET_DIR" = target/npu || exit 1
mkdir -p target/npu/release
touch target/npu/release/npu_burn
chmod +x target/npu/release/npu_burn
EOF
cat > "$base/bin/burn.sh" <<'EOF'
#!/bin/sh
case "$*" in 'all 3'|'1 3') ;; *) exit 1;; esac
if [ -n "${MOCK_RNGD_ARCH:-}" ]; then
    furiosa-smi info | grep -q '| rngd ' || exit 1
fi
printf '%s\n' '3s left   npu0 34.00W 41.00°C' '1s left   npu0 97.00W 61.50°C' 'npu0  GMAC/s  50.00°C'
EOF
chmod +x "$base/bin/cargo"
cat > "$base/bin/hostname" <<'EOF'
#!/bin/sh
if [ -n "${MOCK_INSPECTION_HOST:-}" ]; then
    printf '%s\n' "$MOCK_INSPECTION_HOST"
else
    exec /bin/hostname "$@"
fi
EOF
chmod +x "$base/bin/hostname"
MOCK_INSPECTION_HOST=lab-test-ssd-01 bash /work/run-inspection.sh --sn AUTO-SSD --output "$base/auto-ssd"
auto="$base/auto-ssd/inspection_AUTO-SSD/hardware"
jq -e '.inspection_type=="hardware" and .os_context=="test-ssd" and .burning=="off"
    and .items["25_burnin"].status=="not_collected" and .items["28_nccl"].status=="not_collected"' "$auto/manifest.json"
test ! -e "$auto/../raw/setup.log"
auto_archive=$(dirname "$(realpath "$auto")")
for label in 'Mock NVIDIA GPU' 'Mock NVMe SSD' 'Mock Furiosa NPU' 'Mock MegaRAID' 'Mock InfiniBand Adapter' 'Broadcom / LSI PEX 88096'; do
    grep -Fq "$label" "$auto_archive/10_other_pci.log"
done
if grep -Eq 'Mock Root Port|Mock Onboard Ethernet|ASPEED Graphics Family|Mock Custom PCIe Endpoint' "$auto_archive/10_other_pci.log"; then exit 1; fi

for profile in npu-only mixed; do
    : > "$DRIVER_TRACE"
    if [ "$profile" = mixed ]; then
        export MOCK_PCI="$MOCK_PCI
0000:40:00.0 0302: 10de:2684"
    else
        export MOCK_INSPECTION_HOST=test-ssd
    fi
    code=0
    invocation=(--sn "$profile" --inspection-type software --release-type new --burning no-disk \
        --output "$base/end-to-end" --setup "$base/driver-setup/setup-inspection.sh" \
        --setup-workdir "$base/driver-setup" --burn-seconds 3 --idle-seconds 0 --memory-mib 64)
    bash /work/run-inspection.sh "${invocation[@]}" || code=$?
    test "$code" -eq 3
    unset MOCK_INSPECTION_HOST
    manifest=$(find "$base/end-to-end/inspection_$profile/raw" -name manifest.json)
    dir=$(dirname "$manifest")
    test ! -e "/etc/systemd/system/manycore-inspection_$profile.service"
    grep -Fxq 'apt-get install -y tenstorrent-dkms tt-smi psmisc' "$DRIVER_TRACE"
    grep -q '^apt-get install -y furiosa-driver-rngd furiosa-smi ' "$DRIVER_TRACE"
    rngd_path=$(saved_option "$dir/.resume.json" --rngd-tool-dir)
    [[ $rngd_path == "$MANYCORE_STORAGE_ROOT/build/rngd-burn/"*/rngd-tools && -x $rngd_path/rngd-burn/target/npu/release/npu_burn ]]
    grep -q 'Toolchain 0.7.0 prepared' "$dir/raw/setup-rngd-burn.log"
    if [ "$profile" = npu-only ]; then
        jq -e '.hostname=="test-ssd" and .os_context=="test-ssd"' "$manifest"
        grep -Fxq 'install-projects.sh --clone-only deepgadget-log-grabber' "$DRIVER_TRACE"
        test -z "$(jq -r '. as $args | index("--nccl") as $i | $args[$i+1]' "$dir/.resume.json")"
        if grep -q install-nvidia.sh "$DRIVER_TRACE"; then exit 1; fi
        expected=not_collected
    else
        grep -Fxq 'install-nvidia.sh --non-interactive' "$DRIVER_TRACE"
        nccl_path=$(saved_option "$dir/.resume.json" --nccl)
        [[ $nccl_path == "$MANYCORE_STORAGE_ROOT/build/"* && -x $nccl_path ]]
        expected=collected
    fi
    jq '.setup_boot_id = "mock-previous-boot"' "$manifest" > "$base/end-to-end-resume.json"
    cat "$base/end-to-end-resume.json" > "$manifest"
    bash /work/run-inspection.sh "${invocation[@]}"
    verify_files "$manifest"
    jq -e --arg expected "$expected" '.stage=="ready_for_review"
        and .items["25_burnin"].status=="collected" and .items["28_nccl"].status==$expected
        and .items["26_memory_test"].status=="collected"
        and .items["32_log_bundle"].status=="collected"' "$manifest"
    grep -q 'Tenstorrent board' "$dir/08_gpu.log"
    grep -q 'Furiosa board' "$dir/08_gpu.log"
    grep -Eq '^npu0 +\| +30\.25 +\| +61\.5$' "$dir/25_burnin.log"
    test ! -e "/etc/systemd/system/manycore-inspection_$profile.service"
done

mkdir "$base/standalone-rngd"
standalone_root="$base/standalone-rngd/manycore-sw-inspection"
HOME="$base/standalone-rngd" MANYCORE_STORAGE_ROOT="$standalone_root" bash /work/setup/build-rngd-burn.sh
for chips in 1 all; do
    HOME="$base/standalone-rngd" MANYCORE_STORAGE_ROOT="$standalone_root" MOCK_RNGD_ARCH=RNGD bash /work/inspection-lib/rngd-burn.sh \
        --chips "$chips" --seconds 3 --output "$base/standalone-result"
done
test -z "$(find "$base/standalone-rngd" -type d -name 'build.*' -print -quit)"
grep -Fxq shared "$standalone_root"/build/rngd-burn/*/prepared-build
for summary in "$base/standalone-result"/rngd-burn_*/summary.log; do
    grep -Eq '^npu0 +\| +30\.25 +\| +61\.5$' "$summary"
    grep -q '종료 코드 0' "$summary"
done
code=0
HOME="$base/standalone-rngd" MANYCORE_STORAGE_ROOT="$standalone_root" bash /work/inspection-lib/rngd-burn.sh --chips 2 --seconds 3 \
    --output "$base/standalone-invalid" || code=$?
test "$code" -eq 2
test -z "$(find "$base/standalone-invalid" -name burn.log -print)"
printf 'Standalone RNGD workflow and build cache passed\n'

mkdir "$base/installer-rust"
HOME="$base/installer-rust" MANYCORE_STORAGE_ROOT="$base/installer-rust/manycore-sw-inspection" bash "$base/driver-setup/install-furiosa.sh" rngd
grep -q '^apt-get install -y furiosa-driver-rngd furiosa-smi .*libclang-dev gcc-aarch64-linux-gnu git' "$DRIVER_TRACE"
test "$(find "$base/installer-rust" -name npu_burn -type f | wc -l)" -eq 1
