#!/usr/bin/env bash
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    exec bash "$(dirname -- "${BASH_SOURCE[0]}")/../run-inspection.sh" nccl "$@"
fi

cuda_path() {
    local major minor
    if [[ -n $cuda ]]; then
        IFS=. read -r major minor _ <<< "$cuda"
        printf '/usr/local/cuda-%s.%s\n' "$major" "$minor"
    elif [[ -x /usr/local/cuda/bin/nvcc ]]; then
        realpath -- /usr/local/cuda
    elif have nvcc; then
        dirname -- "$(dirname -- "$(realpath -- "$(command -v nvcc)")")"
    else
        printf '/usr/local/cuda\n'
    fi
}
nccl_tests_revision=afd59abab774a6a4b492eb344bd0c845a0b7bb4d

nccl_toolkit_identity() {
    sed -nE 's/.*release ([0-9]+\.[0-9]+),[[:space:]]*V([0-9]+\.[0-9]+\.[0-9]+).*/\1 \2/p' |
        awk 'NR==1 {print}'
}

nccl_build_directory() {
    local release=$1 compiler=$2 package=$3
    [[ $package =~ ^[a-zA-Z0-9.+:~_-]+$ ]] || return 1
    printf '%s/nccl-tests/cuda-%s/nvcc-%s/nccl-%s/%s\n' \
        "$manycore_build_dir" "$release" "$compiler" "$package" "$nccl_tests_revision"
}

nccl_build_ready() {
    [[ -x $1/nccl-tests/build/all_reduce_perf ]]
}

find_cached_nccl() {
    local toolkit identity release compiler package directory
    toolkit=$(cuda_path) || return
    identity=$(timeout 30 "$toolkit/bin/nvcc" --version | nccl_toolkit_identity) || return
    read -r release compiler <<< "$identity"
    [[ -n $compiler ]] || return 1
    package=$(installed_nccl_version "$release" runtime) || return
    directory=$(nccl_build_directory "$release" "$compiler" "$package") || return
    nccl_build_ready "$directory" || return 1
    printf '%s/nccl-tests/build/all_reduce_perf\n' "$directory"
}

nccl_package_match() {
    local version=$1 runtime=$2 development=$3
    awk -v a="$runtime" -v b="$development" -v toolkit="+cuda$version" '
      index($2,"+cuda") && substr($2,index($2,"+cuda"))==toolkit {
        if($1==a) one[$2]=1; if($1==b) two[$2]=1
      } END { for (v in one) if(v in two) print v }
    ' | sort -V | tail -n 1
}

read_installed_nccl_packages() {
    local family=$1
    shift
    if [[ $family == apt ]]; then
        dpkg-query -W -f='${db:Status-Status} ${Package} ${Version}\n' "$@" |
            awk '$1=="installed" {print $2,$3}'
    else
        rpm -q --qf '%{NAME} %{VERSION}-%{RELEASE}\n' "$@"
    fi
}

installed_nccl_version() {
    local release=$1 requirement=${2:-build} installed match family
    local -a packages
    if command -v apt-get >/dev/null; then
        family=apt
        packages=(libnccl2 libnccl-dev)
    else
        family=dnf
        packages=(libnccl libnccl-devel)
    fi
    if [[ $requirement == runtime ]]; then unset 'packages[1]'; fi
    installed=$(read_installed_nccl_packages "$family" "${packages[@]}" 2>/dev/null) || return
    match=$(nccl_package_match "$release" "${packages[0]}" "${packages[1]:-${packages[0]}}" <<< "$installed") || return
    [[ -n $match ]] || return 1
    printf '%s\n' "$match"
}

install_nccl_packages() {
    local version=$1 listing installed match architecture family installed_version
    local -a packages apt_options=() dnf_options=()
    if command -v apt-get >/dev/null; then
        packages=(libnccl2 libnccl-dev)
        family=apt
    elif command -v dnf >/dev/null; then
        packages=(libnccl libnccl-devel)
        architecture=$(uname -m)
        family=dnf
        if grep -Eq '^ID="?rhel"?$' /etc/os-release; then dnf_options=(--disableplugin=subscription-manager); fi
    else
        printf 'APT 또는 DNF를 찾을 수 없습니다.\n' >&2
        return 1
    fi
    installed=$(read_installed_nccl_packages "$family" "${packages[@]}" 2>/dev/null) || :
    match=$(nccl_package_match "$version" "${packages[@]}" <<< "$installed") || return
    if [[ -n $match ]]; then
        printf 'CUDA %s용 NCCL이 이미 설치되어 있습니다. %s\n' "$version" "$match"
        return 0
    fi
    if [[ $family == apt ]]; then
        listing=$(timeout 60 apt-cache madison "${packages[@]}" |
            awk -F'|' '{gsub(/^[ \t]+|[ \t]+$/, "", $1); gsub(/^[ \t]+|[ \t]+$/, "", $2); print $1, $2}') || return
    else
        listing=$(timeout 180 dnf "${dnf_options[@]}" -q repoquery --available "--arch=$architecture" \
            --qf '%{name} %{version}-%{release}' "${packages[@]}") || return
    fi
    match=$(nccl_package_match "$version" "${packages[@]}" <<< "$listing") || return
    if [[ -z $match ]]; then
        printf 'CUDA %s용 NCCL 런타임·개발 패키지 쌍이 없습니다.\n' "$version" >&2
        return 1
    fi
    if [[ $family == apt ]]; then
        while read -r _ installed_version; do
            if [[ -n $installed_version ]] && dpkg --compare-versions "$installed_version" gt "$match"; then
                apt_options+=(--allow-downgrades)
                break
            fi
        done <<< "$installed"
        packages=("${packages[0]}=$match" "${packages[1]}=$match")
        printf 'NCCL 설치 · %s\n' "${packages[*]}"
        timeout -k 10 900 env DEBIAN_FRONTEND=noninteractive apt-get install -y "${apt_options[@]}" "${packages[@]}"
    else
        packages=("${packages[0]}-$match.$architecture" "${packages[1]}-$match.$architecture")
        printf 'NCCL 설치 · %s\n' "${packages[*]}"
        timeout -k 10 900 dnf "${dnf_options[@]}" install -y "${packages[@]}"
    fi
}

# all_reduce_perf -b 128M -e 4G -f 2: float/sum, 양쪽 측정값과 #wrong을 모두 확인한다.
nccl_view() {
    LC_ALL=C awk '
        function positive(x) {
            return x ~ /^[0-9]+([.][0-9]+)?([eE][+-]?[0-9]+)?$/ && x+0 > 0 && x+0 < 1e308
        }
        BEGIN { expected = 128 * 1024 * 1024 }
        /out-of-place|algbw/ { print; next }
        /^[[:space:]]*[0-9]+[[:space:]]+[0-9]+/ {
            print
            if (errors || avg || NF != 13 || $1 != expected || $2 !~ /^[0-9]+$/ || $2 != expected/4 ||
                $3 != "float" || $4 != "sum" || $5 != -1 || $9 !~ /^0$/ || $13 !~ /^0$/) bad=1
            for (i=6; i<=8; i++) if (!positive($i) || !positive($(i+4))) bad=1
            expected *= 2
        }
        /Out of bounds values|Avg bus bandwidth/ {
            print
            sub(/^[[:space:]]*#?[[:space:]]*/, "")
            if (sub(/^Out of bounds values[[:space:]]*:[[:space:]]*/, "")) {
                if (++errors != 1 || $1 !~ /^0$/) bad=1
            } else if (sub(/^Avg bus bandwidth[[:space:]]*:[[:space:]]*/, "")) {
                if (++avg != 1 || !errors || !positive($1)) bad=1
            } else bad=1
            if (NF > 2 || (NF == 2 && $2 != "OK")) bad=1
        }
        END { if (bad || expected != 2 * 4 * 1024^3 || !errors || !avg) exit 1 }
    '
}

# 일부 구성의 피어 매핑 자원 부족(CUDA 711)을 피하기 위해 검수 시에는 같은
# 토폴로지(SYS로 끊기지 않는) GPU끼리 8장 이하 그룹으로 나눈다. 장수만으로 오류를 단정하지 않는다.
# 결과는 nccl_groups(그룹별 쉼표 구분 GPU 번호)와 nccl_group_note(분할 사유)에 남긴다.
# 조회·파싱 실패 시 선택 순서대로 균등 분할하고 사유를 note에 남긴다. 2장 이상 그룹을
# 만들 수 없으면 반환 1.
nccl_plan_groups() {
    local topo comps arc all_csv line isolated=
    local -a selected=() ids=()
    nccl_groups=()
    nccl_group_note=
    if [[ $burn_gpus == all ]]; then
        local i
        for (( i=0; i<selected_gpu_count; i++ )); do selected+=("$i"); done
    else
        IFS=, read -ra selected <<< "$burn_gpus"
    fi
    all_csv=$(IFS=,; echo "${selected[*]}")
    if ! topo=$(timeout -k 5 30 nvidia-smi topo -m 2>/dev/null); then
        topo=
    fi
    if [[ -z ${topo//[[:space:]]/} ]]; then
        nccl_group_note='GPU 토폴로지 조회 실패 · 선택 순서대로 8장 이하 균등 분할'
        _nccl_even_split "$all_csv"
        return 0
    fi
    comps=$(awk -v sel="$all_csv" '
        function find(a) { while (parent[a] != a) { parent[a] = parent[parent[a]]; a = parent[a] } return a }
        BEGIN {
            n = split(sel, selarr, /,/)
            for (i = 1; i <= n; i++) { is_sel[selarr[i]] = 1; parent[selarr[i]] = selarr[i] }
        }
        $1 ~ /^GPU[0-9]+$/ && /GPU[0-9]+[[:space:]]+GPU[0-9]+/ && !hdr {
            for (f = 1; f <= NF; f++) if ($f ~ /^GPU[0-9]+$/) col[substr($f, 4) + 0] = f
            hdr = 1
            next
        }
        hdr && $1 ~ /^GPU[0-9]+$/ {
            r = substr($1, 4) + 0
            if (!(r in is_sel)) next
            if (row_seen[r]++) exit 2
            rows++
            for (c in is_sel) {
                # 행 라벨 다음의 선택 GPU 열이 빠지면 고립으로 해석하지 않는다.
                if (!(c in col) || col[c] + 1 > NF) exit 2
                link = $(col[c] + 1)
                if (c == r) {
                    if (link != "X") exit 2
                    continue
                }
                if (link == "SYS") continue
                if (link !~ /^(NV[0-9]*|PIX|PXB|PHB|NODE|AFF)$/) exit 2
                ra = find(r); rb = find(c)
                if (ra != rb) parent[ra] = rb
            }
        }
        END {
            if (!hdr) exit 2
            if (rows != n) exit 1
            for (i = 1; i <= n; i++) {
                g = selarr[i]
                if (seen[g]) continue
                root = find(g)
                line = ""
                for (j = 1; j <= n; j++) {
                    if (find(selarr[j]) == root) { line = line (line == "" ? "" : ",") selarr[j]; seen[selarr[j]] = 1 }
                }
                print line
            }
        }
    ' <<< "$topo")
    arc=$?
    if (( arc )) || [[ -z ${comps//[[:space:]]/} ]]; then
        nccl_group_note='GPU 토폴로지 파싱 실패 · 선택 순서대로 8장 이하 균등 분할'
        _nccl_even_split "$all_csv"
        return 0
    fi
    while IFS= read -r line; do
        [[ -n $line ]] || continue
        IFS=, read -ra ids <<< "$line"
        if (( ${#ids[@]} == 1 )); then
            isolated+="${isolated:+,}${ids[0]}"
        elif (( ${#ids[@]} > 8 )); then
            _nccl_even_split "$line"
        else
            nccl_groups+=("$line")
        fi
    done <<< "$comps"
    if (( ${#nccl_groups[@]} == 0 )); then
        nccl_group_note="NCCL 그룹(2장 이상·동일 토폴로지)을 만들 수 없음 · 고립 GPU ${isolated:-없음}"
        return 1
    fi
    [[ -n $isolated ]] && nccl_group_note="고립 토폴로지 GPU ${isolated}는 그룹에서 제외"
    return 0
}

# 그룹당 GPU 수를 8장 이하로 유지한다: k=ceil(n/8)개로 균등 분할해 nccl_groups에 추가한다.
_nccl_even_split() {
    local -a ids=()
    IFS=, read -ra ids <<< "$1"
    local n k base extra i start size part
    # local 선언과 산술식 확정을 한 줄에 두면 확장 시점에 n이 아직 할당되지 않는다 — 분리한다
    n=${#ids[@]}
    k=$(( (n + 7) / 8 ))
    (( k < 1 )) && k=1
    base=$(( n / k )); extra=$(( n % k ))
    start=0
    for (( i=0; i<k; i++ )); do
        size=$base
        if (( i < extra )); then size=$(( base + 1 )); fi
        part=$(IFS=,; echo "${ids[*]:start:size}")
        nccl_groups+=("$part")
        start=$(( start + size ))
    done
}

collect_nccl_comparison() {
    local raw=raw/28_nccl.log stdout="$run_dir/.nccl.stdout" stderr="$run_dir/.nccl.stderr"
    local profile label rc summary routes report= status=collected
    local devices group_size gi ng=1 heading raw_label id i nccl_group_note=
    local -a nccl_groups=()
    local -a settings run_settings gid=() ids=() uu=()
    local -A gpu_uuid_of=()
    : > "$run_dir/$raw"
    if (( selected_gpu_count > 8 )); then
        if ! nccl_plan_groups; then
            write_result 28_nccl error "$nccl_group_note"
            return 0
        fi
        ng=${#nccl_groups[@]}
        if [[ $burn_gpus != all && -n $burn_gpu_uuids ]]; then
            IFS=, read -ra ids <<< "$burn_gpus"
            IFS=, read -ra uu <<< "$burn_gpu_uuids"
            for (( i=0; i<${#ids[@]} && i<${#uu[@]}; i++ )); do gpu_uuid_of[${ids[$i]}]=${uu[$i]}; done
        fi
    fi
    for profile in default p2p; do
        settings=(env -u CUDA_VISIBLE_DEVICES -u NCCL_P2P_DISABLE -u NCCL_P2P_LEVEL -u NCCL_DEBUG_FILE
            NCCL_DEBUG=INFO NCCL_DEBUG_SUBSYS=INIT,GRAPH,P2P,SHM,NET)
        label='NCCL 기본 설정'
        if [[ $profile == p2p ]]; then
            settings+=(NCCL_P2P_DISABLE=0 NCCL_P2P_LEVEL=SYS)
            label='NCCL P2P 활성 요청 (NCCL_P2P_DISABLE=0, NCCL_P2P_LEVEL=SYS)'
        fi
        if (( selected_gpu_count > 8 )); then
            heading="$label · 선택 GPU $selected_gpu_count장 ($burn_gpus) · 토폴로지 그룹 $ng개"
            printf '%s\n' "$heading" >&2
            if [[ -n $nccl_group_note ]]; then printf '%s\n' "$nccl_group_note" >&2; fi
            report+="${report:+$'\n\n'}$heading${nccl_group_note:+ · $nccl_group_note}"
        fi
        for (( gi=0; gi<ng; gi++ )); do
            # 고립 GPU 제외 후 한 그룹만 남더라도 계획된 마스크를 사용한다.
            if (( selected_gpu_count > 8 )); then
                IFS=, read -ra gid <<< "${nccl_groups[$gi]}"
                devices=
                for id in "${gid[@]}"; do devices+="${devices:+,}${gpu_uuid_of[$id]:-$id}"; done
                group_size=${#gid[@]}
                heading="[그룹 $((gi + 1))/$ng] GPU $devices · $group_size장"
                raw_label="$label · 그룹 $((gi + 1))/$ng · GPU $devices"
                printf '%s\n' "$heading" >&2
            else
                devices=$burn_gpu_uuids
                group_size=$selected_gpu_count
                heading="$label · 대상 $burn_gpus · GPU $group_size장"
                raw_label=$label
                printf '%s · GPU %s장 · 대상 %s\n' "$label" "$group_size" "$burn_gpus" >&2
            fi
            run_settings=("${settings[@]}")
            if [[ -n $devices ]]; then run_settings+=("CUDA_VISIBLE_DEVICES=$devices"); fi
            rc=0
            run_command_live 600 "$stdout" "$stderr" "${run_settings[@]}" "$nccl" \
                -b 128M -e 4G -f 2 -g "$group_size" || rc=$?
            {
                printf '\n=== %s · 종료 코드 %s ===\n' "$raw_label" "$rc"
                cat -- "$stdout" "$stderr"
            } >> "$run_dir/$raw"
            if ! summary=$(nccl_view < "$stdout") || (( rc )); then
                status=error
                summary+=$'\n실행 또는 결과 검증 오류 · 원본 로그 확인'
            fi
            routes=$(awk '
                match($0,/ via (P2P|SHM|NET)([\/][^[:space:]]*)?/) {
                    route=substr($0,RSTART+5,RLENGTH-5)
                    if (!(route in count)) order[++n]=route
                    count[route]++
                }
                END {for(i=1;i<=n;i++) {route=order[i]; printf "%s%s (%d)", (i>1?", ":""),route,count[route]}}
            ' "$stdout" "$stderr")
            report+="${report:+$'\n\n'}$heading · 종료 코드 $rc"
            report+=$'\n'"실제 통신 경로: ${routes:-확인 가능한 경로 로그 없음}"
            report+=$'\n'"$summary"
        done
    done
    rm -f -- "$stdout" "$stderr"
    write_result 28_nccl "$status" "$report" "$raw"
}
