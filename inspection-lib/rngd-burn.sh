#!/usr/bin/env bash
# Runtime helpers for the pinned RNGD workload.
rngd_build_revision=d37643e7812edcc34724bd68bb4e586ae845d06f

rngd_cache_path() {
    printf '%s/rngd-burn/%s\n' "$manycore_build_dir" "$rngd_build_revision"
}

# Use the same lock for both entry points and for pending runs with old build paths.
lock_rngd_build() {
    exec {rngd_build_lock}< "$manycore_build_dir" && flock -xn "$rngd_build_lock"
}

rngd_cached_build() {
    local cache build_name run_dir rngd_tool_dir=
    cache=$(rngd_cache_path)
    [[ -r $cache/prepared-build ]] || return 1
    IFS= read -r build_name < "$cache/prepared-build" || return 1
    if [[ $build_name == shared ]]; then
        run_dir="$cache"
    elif [[ $build_name =~ ^build\.[a-zA-Z0-9]+$ ]]; then
        run_dir="$cache/$build_name"
    else
        return 1
    fi
    rngd_burn_ready || return 1
    printf '%s\n' "$run_dir"
}

rngd_burn_ready() {
    local tools=${rngd_tool_dir:-"$run_dir/rngd-tools"}
    [[ -x $tools/rngd-burn/target/npu/release/npu_burn && -r $tools/rngd-burn/burn.sh ]]
}

normalize_rngd_info() {
    sed -E 's/(\|[[:space:]]*)rngd([[:space:]]*\|)/\1rngd\2/I'
}

start_rngd_load() {
    local seconds=$1 script=$2 chips=$3
    (
        # The pinned upstream script expects lowercase rngd in furiosa-smi info.
        furiosa-smi() {
            if [[ ${1:-} == info ]]; then
                command furiosa-smi "$@" | normalize_rngd_info
            else
                command furiosa-smi "$@"
            fi
        }
        export -f furiosa-smi normalize_rngd_info
        # Exec it in this child so the PID tracked by the guard is the timeout process.
        LC_ALL=C exec timeout -k 5 --signal=TERM "$((seconds+120))" bash "$script" "$chips" "$seconds"
    ) &
    rngd_load_pid=$!
}

rngd_load_recorded() {
    [[ -s $1 ]] || return 1
    LC_ALL=C awk '
        $1~/^[0-9]+s$/ && $2=="left" {
            for (i=3; i+2<=NF; i+=3)
                if ($i~/^npu[0-9]+$/ && $(i+2)~/^[0-9]+(\.[0-9]+)?(°C|C)?[[:cntrl:]]?$/) {found=1; exit}
        }
        END {exit !found}' "$1"
}

rngd_temperatures() {
    local idle=$1 load=$2
    printf 'RNGD | 유휴 (°C) | 부하 중 최대 (°C)\n'
    awk '
        function keep(name) { if (!(name in seen)) { seen[name]=1; ids[++count]=name } }
        FILENAME==ARGV[1] && tolower($0) ~ /\| rngd / {
            split($0, row, "|")
            gsub(/[[:space:]]/, "", row[3])
            if (match(row[5], /[0-9]+(\.[0-9]+)?/)) {
                keep(row[3]); idle[row[3]]=substr(row[5],RSTART,RLENGTH)+0
            }
            next
        }
        $2 == "left" {
            for (i=3; i+2<=NF; i+=3) {
                id=$i; temp=$(i+2)
                if (id ~ /^npu[0-9]+$/ && match(temp, /^[0-9]+(\.[0-9]+)?/)) {
                    keep(id); value=substr(temp,RSTART,RLENGTH)+0
                    if (!(id in peak) || value>peak[id]) peak[id]=value
                }
            }
        }
        END {
            if (!count) print "온도 센서 미수집"
            for (i=1; i<=count; i++) {
                id=ids[i]; print id " | " (id in idle ? idle[id] : "-") " | " (id in peak ? peak[id] : "-")
            }
        }' "$idle" "$load"
}

# 버닝 시작: 성공하면 accel_burn_pid에 부하 PID를 둔다. 온도 감시·대시보드는 run_burnin이 모든 장치에 공통으로 붙인다.
rngd_burn_start() {
    local run_dir=$1 work="$1/burnin-rngd"
    local tools rngd_load_pid cached
    accel_burn_pid=
    if [[ -z ${rngd_tool_dir:-} ]] && cached=$(rngd_cached_build 2>/dev/null); then rngd_tool_dir=$cached/rngd-tools; fi
    tools=${rngd_tool_dir:-"$run_dir/rngd-tools"}
    rm -rf -- "$work"
    mkdir -- "$work" || return
    timestamp > "$work/idle-measured-at.txt"
    if ! rngd_burn_ready; then
        : > "$work/burn.log"
        printf 'RNGD 버닝 빌드(rngd-burn)가 없어 버닝을 시작하지 않았습니다.\n' > "$work/burn.stderr"
        return 2
    fi
    if ! run_command 30 "$work/idle.log" "$work/idle.stderr" furiosa-smi info ||
        ! grep -iq '| rngd ' "$work/idle.log"; then
        : > "$work/burn.log"
        printf 'furiosa-smi에서 RNGD를 확인할 수 없어 버닝을 시작하지 않았습니다.\n' > "$work/burn.stderr"
        return 2
    fi
    start_rngd_load "$burn_seconds" "$tools/rngd-burn/burn.sh" all </dev/null > "$work/burn.log" 2> "$work/burn.stderr"
    accel_burn_pid=$rngd_load_pid
}

# 버닝 결과를 25_burnin에 붙인다. <run_dir> <부하 종료 코드> <25_burnin을 새로 쓸지 0/1>
rngd_burn_finish() {
    local run_dir=$1 rc=$2 append_result=$3 work="$1/burnin-rngd" raw=raw/25_rngd_burn.log report status=collected
    local missing=
    if rngd_load_recorded "$work/burn.log"; then
        burn_ran=1
    else
        status=error
        missing='RNGD 부하 진행·온도 기록 미확인'
    fi
    if (( rc )); then status=error; fi
    cat "$work/idle.log" "$work/idle.stderr" "$work/burn.log" "$work/burn.stderr" > "$run_dir/$raw" 2>/dev/null || :
    report=$(printf 'Furiosa RNGD 버닝 · 전체 칩 · %s초 · 종료 코드 %s · 수집 상태 %s\n\n%s\n\n%s' \
        "$burn_seconds" "$rc" "$status" "$(rngd_temperatures "$work/idle.log" "$work/burn.log" 2>/dev/null)" \
        "$(cat "$work/burn.stderr" 2>/dev/null | tail -n 5; awk '!/^[[:space:]]*[0-9]+s left/' "$work/burn.log" 2>/dev/null | tail -n 15)")
    if [[ -n $missing ]]; then report+=$'\n'"$missing"; fi
    if [[ $status == error ]]; then report+=$'\n원본: '"$raw"; fi
    accel_append_burn_result rngd "$status" "$raw" "$report" "$append_result"
}

[[ ${BASH_SOURCE[0]} == "$0" ]] || return 0

set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/execution-log.sh"
run_with_execution_log "${BASH_SOURCE[0]}" "$@"
umask 027

usage() {
    cat <<'EOF'
Usage: bash inspection-lib/rngd-burn.sh [--chips all|N] [--seconds N] [--output DIR]

Runs only the Furiosa RNGD workload. Defaults to all detected chips for 3600 seconds.
Requires an active Furiosa driver, furiosa-smi, and a build prepared by setup/build-rngd-burn.sh.
Results are saved under the checkout's result/ directory by default.
EOF
}

die() { printf '%s\n' "$*" >&2; exit 2; }

chips=all
seconds=3600
output="$manycore_result_dir"
result=
while (( $# )); do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --chips|--seconds|--output)
            (( $# >= 2 )) || die "$1 값이 필요합니다."
            case "$1" in
                --chips) chips=$2 ;;
                --seconds) seconds=$2 ;;
                --output) output=$2 ;;
            esac
            shift 2
            ;;
        *) die "알 수 없는 옵션: $1" ;;
    esac
done
[[ $chips == all || $chips =~ ^[1-9][0-9]{0,4}$ ]] || die '--chips는 all 또는 양수입니다.'
[[ $seconds =~ ^[1-9][0-9]{0,7}$ ]] || die '--seconds는 양수여야 합니다.'
[[ -n $output ]] || die '--output에 결과 경로를 지정하세요.'

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source "$script_dir/results.sh"
source "$script_dir/dimm-temperatures.sh"
source "$script_dir/hw-panel.sh"
source "$script_dir/thermal-guard.sh"
source "$script_dir/accelerators.sh"

command -v furiosa-smi >/dev/null ||
    die 'furiosa-smi가 없습니다. setup/install-furiosa.sh rngd로 드라이버를 준비한 후 다시 실행하세요.'

mkdir -p -- "$output"
output=$(realpath -e -- "$output")
result=$(mktemp -d -- "$output/rngd-burn_$(date +%Y%m%d_%H%M%S)_XXXXXXXX")
started_at=$(timestamp)
if ! run_command 30 "$result/device-info.txt" "$result/device-info.stderr" furiosa-smi info; then
    die "furiosa-smi 조회 실패 · $result/device-info.stderr"
fi
normalize_rngd_info < "$result/device-info.txt" > "$result/idle.log"
available=$(awk -F '|' '
    $2 ~ /^[[:space:]]*rngd[[:space:]]*$/ && $3 ~ /^[[:space:]]*npu[0-9]+[[:space:]]*$/ {count++}
    END {print count+0}' "$result/idle.log")
(( available > 0 )) || die "사용 가능한 RNGD가 없습니다. $result/device-info.txt"
if [[ $chips == all ]]; then
    chip_count=$available
else
    chip_count=$chips
fi
(( chip_count <= available )) || die "요청한 RNGD $chip_count개 중 현재 $available개를 확인했습니다."
for ((chip=0; chip<chip_count; chip++)); do
    for device in /dev/rngd/npu"${chip}"{pe0-3,pe4-7,ch0}; do
        [[ -c $device ]] || continue
        [[ -r $device && -w $device ]] ||
            die "RNGD 장치 권한 부족: $device · 현재 계정의 읽기·쓰기 권한을 확인하세요."
    done
done

[[ -d $manycore_build_dir ]] || die "RNGD 버닝 도구가 준비되지 않았습니다. 먼저 bash setup/build-rngd-burn.sh를 실행하세요."
lock_rngd_build || die "다른 프로세스가 RNGD 빌드 또는 버닝을 진행 중입니다."
run_dir=$(rngd_cached_build) || die "RNGD 버닝 도구가 준비되지 않았습니다. 먼저 bash setup/build-rngd-burn.sh를 실행하세요."
cp -- "$run_dir/raw/setup-rngd-burn.log" "$result/"

printf 'RNGD %s개 · %s초 · 결과 %s\n' "$chip_count" "$seconds" "$result"
status=0
thermal_watchers=()
trap 'trap "" INT TERM; kill -TERM "${active[@]}" 2>/dev/null || :; wait || :; exit 130' INT TERM
start_rngd_load "$seconds" "$run_dir/rngd-tools/rngd-burn/burn.sh" "$chips" \
    </dev/null > "$result/burn.log" 2>&1
active+=("$rngd_load_pid")
start_thermal_guard "$result" furiosa-rngd "$rngd_load_pid"
tail --pid="$rngd_load_pid" -n +1 -f -- "$result/burn.log" &
tail_pid=$!
active+=("$tail_pid")
wait "$rngd_load_pid" || status=$?
if finish_thermal_guard "$result" "$(timestamp)"; then status=2; fi
wait "$tail_pid" || :
active=()
trap - INT TERM
missing=
if ! rngd_load_recorded "$result/burn.log"; then
    missing='RNGD 부하 진행·온도 기록 미확인'
    if (( status == 0 )); then status=2; fi
fi
{
    printf '버닝 시작 시각: %s\n' "$started_at"
    if is_test_ssd_host "$(hostname)"; then printf '환경: 테스트 SSD (test-ssd)\n'; fi
    printf '\nRNGD %s개 · 요청 시간 %s초 · 종료 코드 %s\n\n' "$chip_count" "$seconds" "$status"
    rngd_temperatures "$result/idle.log" "$result/burn.log"
    if [[ -n $missing ]]; then printf '%s\n' "$missing"; fi
    if [[ -s $result/thermal-stop.log ]]; then printf '\n'; cat "$result/thermal-stop.log"; fi
} | format_report_log | align_report_tables | tee -- "$result/summary.log"
exit "$status"
