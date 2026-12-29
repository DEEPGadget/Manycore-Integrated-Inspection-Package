# 가속기 어댑터 등록·호출. 사용법은 같은 폴더 README.md 참고.
accel_required_ops=(label thermal_source pci_match driver_ready install_driver burn_tool_ready prepare_burn_tool temps inventory info burn_start burn_finish)
accel_registered=()

accel_register() {
    local id
    for id in "${accel_registered[@]}"; do [[ $id == "$1" ]] && return 0; done
    accel_registered+=("$1")
}

accel_fn() { printf 'accel_%s_%s' "${1//-/_}" "$2"; }

accel_call() {
    local id=$1 op=$2 fn
    shift 2
    fn=$(accel_fn "$id" "$op")
    declare -F "$fn" >/dev/null || { printf '가속기 어댑터 %s에 %s 구현이 없습니다.\n' "$id" "$op" >&2; return 2; }
    "$fn" "$@"
}

# 빠진 함수가 있으면 목록을 출력하고 1
accel_validate() {
    local id op missing=0
    for id in "${accel_registered[@]}"; do
        for op in "${accel_required_ops[@]}"; do
            if ! declare -F "$(accel_fn "$id" "$op")" >/dev/null; then
                printf '%s: %s 없음\n' "$id" "$op" >&2
                missing=1
            fi
        done
    done
    return "$missing"
}

# 감지 결과($accelerators) 중 어댑터가 있는 벤더만 등록 순서대로
accel_present() {
    local id
    for id in "${accel_registered[@]}"; do
        if grep -Fxq -- "$id" <<< "${accelerators:-}"; then printf '%s\n' "$id"; fi
    done
}

# 하나라도 버닝 대상 가속기가 있으면 0
accel_any_present() { [[ -n $(accel_present) ]]; }

# 장치 온도를 "칩<TAB>온도" 두 칸으로 (온도 감시와 CSV용)
accel_temps_pairs() {
    accel_call "$1" temps 2>/dev/null | awk -F '\t' 'NF>=2 && $2 ~ /^[0-9]+(\.[0-9]+)?$/ {print $1 "\t" $2}'
}

# 표 형태 장치 목록(S/N 또는 Board Number 열)에서 "벤더<TAB>PCI 주소<TAB>시리얼"을 뽑는다.
# 원본 출력은 <결과 폴더>/<벤더>-info.log에 남긴다.
accel_table_inventory() {
    local vendor=$1 destination=$2 inventory serials rc=0
    shift 2
    inventory=$(LC_ALL=C timeout -k 2 30 "$@" 2>&1) || rc=$?
    if [[ -n $destination ]]; then
        printf '%s\n' "$inventory" | as_manycore_operator tee -- "$destination/$vendor-info.log" >/dev/null || return
    fi
    if (( rc )); then
        printf '%s 장치 조회 실패 · %s/%s-info.log\n' "$vendor" "$destination" "$vendor" >&2
        return 2
    fi
    serials=$(awk -v vendor="$vendor" '
        function clean(value) { gsub(/^[[:space:]]+|[[:space:]]+$/, "", value); return value }
        {
            gsub(/│/, "|")
            gsub(/┃/, "|")
            n=split($0, cell, "|")
            for (i=2; i<n; i++) {
                value=clean(cell[i])
                if (value=="S/N" || value=="Board Number") serial_column=i
            }
            if (!serial_column) next
            for (i=2; i<n; i++) {
                device=clean(cell[i])
                if (device !~ /^([[:xdigit:]]+:)?[[:xdigit:]][[:xdigit:]]:[[:xdigit:]][[:xdigit:]]\.[0-7]$/ || seen[device]++) continue
                serial=clean(cell[serial_column])
                if (serial !~ /^[[:alnum:]_-]+$/ || serial=="-" || tolower(serial)=="n/a") serial="미수집"
                print vendor "\t" device "\t" serial
            }
        }' <<< "$inventory") || return
    if [[ -z $serials ]]; then
        printf '%s 장치 행을 확인할 수 없습니다. %s/%s-info.log\n' "$vendor" "$destination" "$vendor" >&2
        return 2
    fi
    printf '%s\n' "$serials"
}

# 대시보드 행: 칩<TAB>PCI<TAB>°C<TAB>한계<TAB>전력<TAB>사용률<TAB>성능<TAB>상태
# 어댑터에 dash_fields(선택)가 있으면 그것을, 없으면 temps로 온도 칸만 채운다.
accel_dash_fields() {
    local id=$1 work=$2 fn
    fn=$(accel_fn "$id" dash_fields)
    if declare -F "$fn" >/dev/null; then
        "$fn" "$work"
    else
        accel_call "$id" temps 2>/dev/null | awk -F '\t' -v OFS='\t' 'NF>=2 {print $1, "", $2, $3, "", "", "", ""}'
    fi
}

# 가속기 버닝 결과를 25_burnin에 기록한다. 이미 결과가 있으면 뒤에 붙이고 manifest에 장치별 상태를 남긴다.
# accel_append_burn_result <manifest 키> <collected|error> <raw 경로> <보고 내용> <붙이기 0/1>
accel_append_burn_result() {
    local key=$1 status=$2 raw=$3 report=$4 append=$5
    if (( append )); then
        printf '\n%s\n' "$report" | format_report_log | align_report_tables >> "$run_dir/25_burnin.log" || return 2
    else
        write_result 25_burnin "$status" "$report" "$raw" || return 2
    fi
    update_manifest --arg key "$key" --arg status "$status" --arg raw "$raw" '
        .items["25_burnin"][$key] = {status:$status, raw:$raw}
        | if $status == "error" then .items["25_burnin"].status = "error" else . end'
}

# hwmon 칩 이름이 어떤 어댑터의 hwmon_name(선택 함수)과 맞으면 그 벤더 id
accel_hwmon_vendor() {
    local id fn name
    for id in "${accel_registered[@]}"; do
        fn=$(accel_fn "$id" hwmon_name)
        declare -F "$fn" >/dev/null || continue
        name=$("$fn")
        if [[ $1 == "$name"* ]]; then printf '%s\n' "$id"; return 0; fi
    done
    return 1
}

# Keep the shared lease through the query, without installing tools or changing
# the caller's PATH. A failed host query is not an invitation to try another tool.
accel_pci_ids() (
    if ! command -v lspci >/dev/null; then
        if ! declare -F isolated_open >/dev/null || ! isolated_open existing || ! isolated_query_tool lspci; then
            printf '호스트 또는 기존 격리 환경의 lspci를 확인하세요.\n' >&2
            return 2
        fi
    fi
    LC_ALL=C lspci -Dn
)

# 감지된 가속기 PCI 주소: "벤더<TAB>주소"
accel_pci_addresses() {
    local pci id program=
    pci=$(accel_pci_ids 2>/dev/null) || return
    for id in "${accel_registered[@]}"; do
        program+="$(accel_call "$id" pci_match) {print \"$id\" \"\\t\" \$1; next}"$'\n'
    done
    awk "$program" <<< "$pci"
}

# GT/s → PCIe 세대
accel_pcie_gen() {
    local speed=${1%%GT/s*}
    case "${speed%% *}" in
        2.5) printf 'Gen1' ;; 5|5.0) printf 'Gen2' ;; 8|8.0) printf 'Gen3' ;; 16|16.0) printf 'Gen4' ;;
        32|32.0) printf 'Gen5' ;; 64|64.0) printf 'Gen6' ;; *) printf '%s' "${1:--}" ;;
    esac
}

# 주소의 현재·최대 링크: "주소<TAB>현재 세대<TAB>현재 폭<TAB>최대 세대<TAB>최대 폭" (sysfs)
accel_pcie_link() {
    local address=$1 dev=/sys/bus/pci/devices/$1 cs= cw= ms= mw=
    [[ -r $dev/current_link_speed ]] && IFS= read -r cs < "$dev/current_link_speed"
    [[ -r $dev/current_link_width ]] && IFS= read -r cw < "$dev/current_link_width"
    [[ -r $dev/max_link_speed ]] && IFS= read -r ms < "$dev/max_link_speed"
    [[ -r $dev/max_link_width ]] && IFS= read -r mw < "$dev/max_link_width"
    printf '%s\t%s\t%s\t%s\t%s\n' "$address" "$(accel_pcie_gen "$cs")" "${cw:+x$cw}" "$(accel_pcie_gen "$ms")" "${mw:+x$mw}"
}

# 버닝 온도 한계: 장치 공통 상한(gpu_temp_limit, 초기검수 70)
accel_temp_limit() {
    printf '%s\n' "${gpu_temp_limit:-85}"
}

_accel_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
# 설치 스크립트 폴더. setup/ 스크립트가 다른 위치에서 이 라이브러리를 쓰면 그쪽에서 accel_setup_dir을 다시 지정한다.
accel_setup_dir=${accel_setup_dir:-$(cd -- "$_accel_dir/../../setup" 2>/dev/null && pwd -P || :)}

# setup/ 설치 스크립트를 stdin 없이 실행
accel_run_setup() { bash "$accel_setup_dir/$1" "${@:2}" </dev/null; }

# sudo로 실행한 계정 (빌드 캐시 소유자를 맞출 때)
accel_as_operator() {
    if [[ -n ${SUDO_USER:-} && $SUDO_USER != root && $EUID == 0 ]]; then
        sudo -H -u "$SUDO_USER" -- env "MANYCORE_STORAGE_ROOT=${manycore_storage_root:-}" "$@"
    else
        "$@"
    fi
}
# 화면·결과 표시 순서: 아래 목록 먼저, 나머지 어댑터는 파일 이름 순
for _accel_file in "$_accel_dir"/{nvidia,furiosa-rngd,tenstorrent}.sh "$_accel_dir"/*.sh; do
    case "${_accel_file##*/}" in common.sh|check.sh|call.sh) continue ;; esac
    [[ -r $_accel_file ]] || continue
    _accel_id=${_accel_file##*/}; _accel_id=${_accel_id%.sh}
    declare -F "$(accel_fn "$_accel_id" label)" >/dev/null && continue
    source "$_accel_file"
done
unset _accel_file _accel_id
