#!/usr/bin/env bash
nccl_view() {
    awk '/^[[:space:]]*[0-9]+[[:space:]]+[0-9]+/ {print; n++}
         /Avg bus bandwidth|Out of bounds|out-of-place|algbw/ {print}
         /Out of bounds values/ {split($0, fields, ":"); if (fields[2]+0>0) wrong=1}
         END {if (!n || wrong) exit 1}'
}

# NVIDIA GPU가 8장 초과면 단일 컴 municator로 실행할 수 없다 — CUDA 드라이버의 PCIe 피어
# 매핑 한계가 8개라 8장 초과 시 Cuda failure 711 'peer mapping resources exhausted'로 실패한다
# (NVIDIA/nccl#1874). 같은 토폴로지(SYS로 끊기지 않는) GPU끼리 8장 이하 그룹으로 나눈다.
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
            rows++
            for (c in col) {
                if (c == r || !(c in is_sel)) continue
                if ($(col[c] + 1) ~ /^(NV|PIX|PXB|PHB|NODE|AFF)/) {
                    # 열 값은 행 라벨 토큰 하나만큼 밀린다: 헤더 필드 번호 + 1이 데이터 열 번호
                    ra = find(r); rb = find(c)
                    if (ra != rb) parent[ra] = rb
                }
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
    local group devices group_size gi ng=1 note= block id i
    local -a settings run_settings gid=() ids=() uu=()
    local -A gpu_uuid_of=()
    : > "$run_dir/$raw"
    if (( selected_gpu_count > 8 )); then
        if ! nccl_plan_groups; then
            write_result 28_nccl error "$nccl_group_note"
            return 0
        fi
        ng=${#nccl_groups[@]}
        note=$nccl_group_note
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
        # 계획된 그룹이 하나라도 있으면 (고립 GPU가 제외됐어도) 그룹 기준으로 실행한다.
        if (( selected_gpu_count <= 8 )); then
            if [[ -n $burn_gpu_uuids ]]; then settings+=("CUDA_VISIBLE_DEVICES=$burn_gpu_uuids"); fi
            printf '%s · GPU %s장 · 대상 %s\n' "$label" "$selected_gpu_count" "$burn_gpus" >&2
            rc=0
            run_command_live 600 "$stdout" "$stderr" "${settings[@]}" "$nccl" \
                -b 128M -e 4G -f 2 -g "$selected_gpu_count" || rc=$?
            {
                printf '\n=== %s · 종료 코드 %s ===\n' "$label" "$rc"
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
            report+="${report:+$'\n\n'}$label · 대상 $burn_gpus · GPU $selected_gpu_count장 · 종료 코드 $rc"
            report+=$'\n'"실제 통신 경로: ${routes:-확인 가능한 경로 로그 없음}"
            report+=$'\n'"$summary"
            continue
        fi
        printf '%s · 선택 GPU %s장 (%s) · 토폴로지 그룹 %s개\n' "$label" "$selected_gpu_count" "$burn_gpus" "$ng" >&2
        if [[ -n $note ]]; then printf '%s\n' "$note" >&2; fi
        report+="${report:+$'\n\n'}$label · 선택 GPU $selected_gpu_count장 ($burn_gpus) · 토폴로지 그룹 $ng개${note:+ · $note}"
        for (( gi=0; gi<ng; gi++ )); do
            IFS=, read -ra gid <<< "${nccl_groups[$gi]}"
            devices=
            for id in "${gid[@]}"; do devices+="${devices:+,}${gpu_uuid_of[$id]:-$id}"; done
            group_size=${#gid[@]}
            run_settings=("${settings[@]}" "CUDA_VISIBLE_DEVICES=$devices")
            printf '[그룹 %s/%s] GPU %s · %s장\n' "$(( gi + 1 ))" "$ng" "$devices" "$group_size" >&2
            rc=0
            run_command_live 600 "$stdout" "$stderr" "${run_settings[@]}" "$nccl" \
                -b 128M -e 4G -f 2 -g "$group_size" || rc=$?
            {
                printf '\n=== %s · 그룹 %s/%s · GPU %s · 종료 코드 %s ===\n' \
                    "$label" "$(( gi + 1 ))" "$ng" "$devices" "$rc"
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
            printf -v block '\n\n[그룹 %s/%s] GPU %s · %s장 · 종료 코드 %s\n실제 통신 경로: %s\n%s' \
                "$(( gi + 1 ))" "$ng" "$devices" "$group_size" "$rc" \
                "${routes:-확인 가능한 경로 로그 없음}" "$summary"
            report+=$block
        done
    done
    rm -f -- "$stdout" "$stderr"
    write_result 28_nccl "$status" "$report" "$raw"
}
# CPU 부하: RAM 시험과 같은 도구(stress-ng)로, RAM 워커가 쓰는 코어를 뺀 나머지 코어에 행렬곱 부하.
# stress-ng가 없으면 예전처럼 stress -c 코어 수.
cpu_test_command() {
    local cores
    cores=$(nproc 2>/dev/null) || cores=1
    if have stress-ng; then
        cpu_workers=$(( cores - ${memory_workers:-0} ))
        (( cpu_workers >= 1 )) || cpu_workers=1
        cpu_tool=stress-ng
        cpu_load=(stress-ng --cpu "$cpu_workers" --cpu-method matrixprod --metrics-brief --timeout "${burn_seconds}s")
    else
        cpu_workers=$cores
        cpu_tool=stress
        cpu_load=(stress -c "$cpu_workers" -t "$burn_seconds")
    fi
}

# RAM 시험: 여러 워커로 나눠 대역폭을 쓰고, stress-ng가 있으면 쓴 값을 다시 읽어 검증한다.
# 워커 수 = 코어 수/4 (2~16), 워커마다 할당량을 나눠 갖는다. CPU 부하(stress -c)와 동시에 돈다.
memory_test_command() {
    local cores
    cores=$(nproc 2>/dev/null) || cores=2
    memory_workers=$(( cores / 4 ))
    (( memory_workers < 2 )) && memory_workers=2
    (( memory_workers > 16 )) && memory_workers=16
    memory_worker_mib=$(( memory_allocation_mib / memory_workers ))
    (( memory_worker_mib >= 1 )) || memory_worker_mib=1
    if have stress-ng; then
        memory_tool=stress-ng
        # stress-ng(0.11~0.17 확인)는 --vm-bytes를 전체 크기로 보고 --vm 워커 수로 나눈다. 그래서 총량을 넘긴다.
        mem=(stress-ng --vm "$memory_workers" --vm-bytes "$((memory_worker_mib * memory_workers))M" --vm-keep --vm-method all --verify --metrics-brief)
    else
        memory_tool=stress
        mem=(stress --vm "$memory_workers" --vm-bytes "${memory_worker_mib}M" --vm-keep)
    fi
}

memory_test_view() {
    local log="$run_dir/burnin/memory.log" errors=0 failed=-
    printf '요청 시간: %s초\n종료 코드: %s\n' "$burn_seconds" "${1:-0}"
    printf '시험 도구: %s · 워커 %s개 x %s MiB\n' "${memory_tool:-stress}" "${memory_workers:-1}" "${memory_worker_mib:-$memory_allocation_mib}"
    if [[ ${memory_tool:-stress} == stress-ng ]]; then
        if [[ -r $log ]]; then
            # stress-ng: 검증 오류는 'fail:' 등급 줄로, 끝에 'failed: N'(실패한 워커 수)으로 남는다
            errors=$(grep -Ec '^stress-ng: fail:' "$log") || errors=0
            # CPU와 한 프로세스로 돌면 cpu 줄도 'failed:'를 남기므로 모두 더한다
            failed=$(sed -nE 's/.*\] failed: ([0-9]+).*/\1/p' "$log" | awk '{n+=$1; c++} END {if (c) print n}')
        fi
        printf '검증: 쓰기 후 다시 읽어 비교 (--verify) · 오류 %s건 · 실패한 워커 %s개\n' "$errors" "${failed:--}"
    else
        printf '검증: 없음 (stress-ng 미설치 · 쓰기 부하만)\n'
    fi
    memory_plan_summary
}

prepare_memory_plan() {
    local total_kib available_kib available_mib limit current cgroup
    local -a values
    mapfile -t values < <(awk '
        $1=="MemTotal:" {total=$2}
        $1=="MemAvailable:" {available=$2}
        END {print total; print available}' /proc/meminfo)
    total_kib=${values[0]:-0}
    available_kib=${values[1]:-0}
    (( total_kib > 0 && available_kib > 0 )) || return 1
    memory_total_mib=$((total_kib / 1024))
    available_mib=$((available_kib / 1024))

    cgroup=$(awk -F: '$1=="0" && $2=="" {print $3; exit}' /proc/self/cgroup)
    cgroup="/sys/fs/cgroup${cgroup%/}"
    if [[ -r $cgroup/memory.max && -r $cgroup/memory.current ]]; then
        IFS= read -r limit < "$cgroup/memory.max" || limit=max
        IFS= read -r current < "$cgroup/memory.current" || current=0
        if [[ $limit =~ ^[0-9]+$ && $current =~ ^[0-9]+$ ]]; then
            if (( limit / 1048576 < memory_total_mib )); then memory_total_mib=$((limit / 1048576)); fi
            if (( (limit-current) / 1048576 < available_mib )); then available_mib=$(((limit-current) / 1048576)); fi
        fi
    fi

    memory_target_mib=$memory_mib
    if [[ $memory_mib == auto ]]; then memory_target_mib=$((memory_total_mib * 80 / 100)); fi
    memory_allocation_mib=$memory_target_mib
    # Keep room for GPU initialization and the system when other workloads already use memory.
    if (( available_mib * 90 / 100 < memory_allocation_mib )); then
        memory_allocation_mib=$((available_mib * 90 / 100))
    fi
    (( memory_allocation_mib > 0 ))
}

memory_plan_summary() {
    printf 'RAM 용량 기준: %s MiB | 목표: %s MiB | 부하 할당: %s MiB\n' \
        "$memory_total_mib" "$memory_target_mib" "$memory_allocation_mib"
    if (( memory_allocation_mib < memory_target_mib )); then
        printf '현재 가용 메모리에 맞춰 부하 할당량을 낮췄습니다.\n'
    fi
}
gadget_temperature_samples() {
    local file=$1
    printf 'measured_at,source,sensor,temperature_c\n'
    [[ -s $file ]] || return 0
    LC_ALL=C awk '
        /^#/ || !NF {next}
        {
            row=$0
            # An escaped, quoted GPU name can contain commas.
            sub(/"([^"]|"")*"/,"",row)
            split(row,reading,",")
            if (reading[1]=="timestamp") {
                for (i in reading) column[reading[i]]=i
            } else if ("gpu_id" in column && reading[column["gpu_id"]] ~ /^[0-9]+$/) {
                gpu="GPU " reading[column["gpu_id"]]
                edge=reading[column["temp_edge_c"]]
                junction=reading[column["temp_junction_c"]]
                if (edge ~ /^[0-9]+(\.[0-9]+)?$/) print reading[1] ",GPU," gpu "," edge
                if (junction ~ /^[0-9]+(\.[0-9]+)?$/) print reading[1] ",GPU," gpu " Junction," junction
            }
        }' "$file"
}

temperatures() {
    local work=$1 nvidia=$2
    printf '유휴 온도 측정 %s\n' "$(cat "$work/idle-measured-at.txt")"
    if (( nvidia )); then
        printf 'GPU 유휴 (번호, °C)\n'
        if [[ -s $work/gpu-idle.csv ]]; then cat "$work/gpu-idle.csv"; else printf '확인 불가\n'; fi
    fi
    printf 'CPU 유휴 (°C)\n'
    awk '/^(Tctl|Package id [0-9]+):/ {print; n++} END {if (!n) print "확인 불가"}' "$work/cpu-idle.log"
    if [[ ! -s $work/temperatures.csv && ! -s $work/gadget-burn.csv ]]; then
        printf '최대 온도: 확인 가능한 CSV 값 없음\n'
        return 1
    fi
    printf '\n부하 중 최대 온도\n시계열: burnin/temperatures.csv\n'
    if [[ -s $work/gadget-burn.csv ]]; then printf 'GPU 버너 시계열: burnin/gadget-burn.csv\n'; fi
    if [[ -z $burnin ]] || (( ! nvidia )); then
        awk -F, -v nvidia="$nvidia" '
            FNR>1 && NF==4 && $4 ~ /^[+-]?[0-9]+(\.[0-9]+)?$/ {
                key=$2 " / " $3
                if (!(key in peak)) order[++count]=key
                if (!(key in peak) || $4+0>peak[key]) peak[key]=$4+0
                seen[$2]=1
            }
            END {
                for (i=1; i<=count; i++) print order[i] " 최대: " peak[order[i]] " °C"
                if (!seen["CPU"]) print "CPU 최대 온도: 확인 불가"
                if (nvidia && !seen["GPU"]) print "GPU 최대 온도: 확인 불가"
                if (!seen["CPU"] || (nvidia && !seen["GPU"])) exit 1
            }' <(if [[ -r $work/temperatures.csv ]]; then cat -- "$work/temperatures.csv"; fi) \
                <(if (( nvidia )); then gadget_temperature_samples "$work/gadget-burn.csv"; fi)
        return
    fi
    awk -F, '
      NR==1 {
        columns=NF
        for(i=1;i<=NF;i++) if ($i ~ /^(CPU|GPU|nvme).*\(C\)$/) key[i]=$i
        next
      }
      NF==columns {
        for(i in key)
          if($i ~ /^[0-9]+(\.[0-9]+)?$/ && (!(i in max) || $i+0>max[i])) max[i]=$i+0
      }
      END {
        for(i=1;i<=columns;i++) if(i in max) {
          print key[i] " 최대: " max[i] " °C"
          if(key[i] ~ /^CPU/) cpu=1
          if(key[i] ~ /^GPU/) gpu=1
        }
        if(!cpu) print "CPU 최대 온도: 확인 불가"
        if(!gpu) print "GPU 최대 온도: 확인 불가"
        if(!cpu || !gpu) exit 1
      }' "$work/temperatures.csv"
}

gadget_performance() {
    local csv=$1
    [[ -s $csv ]] || return 1
    awk -F, -v targets="$burn_gpus" -v detected="$available_gpu_count" '
        /^timestamp,/ {for (i=1; i<=NF; i++) col[$i]=i; next}
        /^#/ || !("gpu_id" in col && "tflops" in col && "util_pct" in col) {next}
        {
            id=$(col["gpu_id"]); rate=$(col["tflops"]); util=$(col["util_pct"])
            if (id !~ /^[0-9]+$/ || rate !~ /^[0-9]+(\.[0-9]+)?$/ || rate+0<=0) next
            if (!(id in count)) order[++n]=id
            count[id]++
            sum[id]+=rate
            if (util ~ /^[0-9]+(\.[0-9]+)?$/ && (!(id in peak) || util+0>peak[id])) peak[id]=util+0
        }
        END {
            if (targets=="all") {
                if (n!=detected) exit 1
            } else {
                expected=split(targets, ids, ",")
                if (n!=expected) exit 1
                for (i=1; i<=expected; i++) if (!(ids[i] in count)) exit 1
            }
            print "GPU | 평균 TFLOPS | 최대 사용률 (%)"
            for (i=1; i<=n; i++) {
                id=order[i]
                printf "%s | %.2f | %s\n", id, sum[id]/count[id], (id in peak ? peak[id] : "미수집")
            }
        }' "$csv"
}

cancel_burn() {
    if (( burn_cancelled )); then return 0; fi
    burn_cancelled=1
    printf '\nCtrl-C · 버닝을 취소하고 남은 검수를 진행합니다.\n' >&2
    if (( ${#active[@]} )); then kill -TERM "${active[@]}" 2>/dev/null || :; fi
}

wait_for_burn_process() {
    local pid=$1 was_cancelled=$burn_cancelled rc=0
    # A signal can arrive between starting a worker and registering its PID.
    if (( was_cancelled )); then kill -TERM "$pid" 2>/dev/null || :; fi
    wait "$pid" || rc=$?
    if (( ! was_cancelled && burn_cancelled && rc > 128 )); then
        rc=0
        wait "$pid" || rc=$?
    fi
    return "$rc"
}

# run_burnin <nvidia 0/1> "<NVIDIA 외 가속기 벤더 id>"
# CPU·RAM·NVMe·NVIDIA 부하와 다른 가속기 부하(어댑터 burn_start)를 동시에 시작하고, 온도 감시·대시보드를 공통으로 붙인다.
run_burnin() {
    local nvidia=$1 npu_vendors=${2:-} work="$run_dir/burnin" burn_pid= cpu_pid= mem_pid= disk_pid= data sample thermal finished previous
    local vendor label accel_pids= dash_vendors= npu_rc
    local -A npu_pid=() npu_status=()
    local burn_output_fd burn_output_pid dash=0 dash_pid=
    local burn_rc=0 cpu_rc=0 mem_rc=0 disk_rc=0 status=collected delay extra=
    local profile='CPU + RAM' disk_result='생략' mem_result='생략' ram_plan memory_status gpu_target='생략'
    local -a burn_command=(env -u CUDA_VISIBLE_DEVICES) raw_files workloads=() thermal_watchers=() burn_args=(--skip-version-check)
    if [[ -e $work || -L $work ]]; then
        [[ -d $work && ! -L $work ]] || return 2
        previous=$(mktemp -d -- "$run_dir/burnin-previous.XXXXXXXX") || return
        chmod --reference="$work" "$previous" || return
        mv -T -- "$work" "$previous/burnin" || return
    fi
    mkdir -- "$work"
    if (( nvidia )); then
        profile+=' + GPU'
        gpu_target=$burn_gpus
    fi
    for vendor in $npu_vendors; do
        label=$(accel_call "$vendor" label)
        profile+=" + $label"
    done
    if (( ! burn_cpu )); then
        profile=${profile#'CPU + RAM + '}
        if [[ $profile == GPU ]]; then profile='NVIDIA GPU'; fi
        profile="$profile 단독"
        mem_result='가속기 단독 모드에서 생략'
        disk_result=$mem_result
        ram_plan='CPU·RAM·디스크 부하 생략'
        burn_args+=(--no-cpu)
    else
        ram_plan=$(memory_plan_summary)
    fi
    timestamp > "$work/idle-measured-at.txt"
    if (( nvidia )); then
        run_command 30 "$work/gpu-idle.csv" "$work/gpu-idle.stderr" \
            nvidia-smi --query-gpu=index,temperature.gpu --format=csv,noheader,nounits || :
    fi
    if (( nvidia && gpu_temp_limit < 75 )) && ! awk -F, -v limit="$gpu_temp_limit" \
        -v targets="$burn_gpus" -v detected="$available_gpu_count" '
        {
            gsub(/[[:space:]]/, "", $1); gsub(/[[:space:]]/, "", $2)
            if ($1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && $2+0<limit) safe[$1]=1
        }
        END {
            if (targets=="all") exit length(safe)!=detected
            n=split(targets, ids, ",")
            for (i=1; i<=n; i++) if (!(ids[i] in safe)) exit 1
        }' "$work/gpu-idle.csv"; then
        idle_check_failed=1
        write_result 25_burnin error "대상 GPU의 유휴 온도가 ${gpu_temp_limit}°C 미만인지 확인할 수 없어 버닝을 시작하지 않았습니다." burnin/gpu-idle.csv
        if (( burn_cpu )); then write_result 26_memory_test not_collected '동시 버닝 시작 전 중단'; fi
        write_result 27_disk_test not_collected 'GPU 유휴 온도 확인 실패 · NVMe 부하 시작 전 중단'
        return 0
    fi
    run_command 30 "$work/cpu-idle.log" "$work/cpu-idle.stderr" sensors || :
    printf 'measured_at\tphase\tsensor\ttemperature_c\n' > "$work/dimm-temperatures.tsv"
    dimm_snapshot "$work" idle || :
    if [[ -z $burnin ]] || (( ! nvidia )); then
        printf 'measured_at,source,sensor,temperature_c\n' > "$work/temperatures.csv"
    fi
    if (( nvidia )) && [[ -z $burnin ]]; then
        burn_command+=("$gadget_dir/gadget_burn" -t "$burn_seconds" "-o$work/gadget-burn.csv")
        if [[ $burn_gpus != all ]]; then burn_command+=(-g "$burn_gpus"); fi
    elif (( nvidia )); then
        burn_command+=("OUT_ROOT=$work")
        if [[ -n $burn_gpu_uuids ]]; then burn_command+=("CUDA_VISIBLE_DEVICES=$burn_gpu_uuids"); fi
        if [[ -n $gadget_dir ]]; then burn_command+=("BURN_DIR=$gadget_dir"); fi
        burn_command+=("$burnin" "$burn_seconds" 5 "${burn_args[@]}")
    fi
    if (( ${nvme_burn:-0} )) && ! write_nvme_burn_jobs "$work/nvme.fio"; then
        clean_scratch
        write_result 25_burnin error 'NVMe 시험 파일을 준비할 수 없어 버닝을 시작하지 않았습니다.'
        write_result 26_memory_test not_collected '동시 버닝 시작 전 중단'
        write_result 27_disk_test error 'NVMe 시험 파일 준비 실패'
        return 0
    fi

    cpu_throttle_counts > "$work/cpu-throttle-idle.txt" || :
    timestamp > "$work/load-started-at.txt"
    if burn_dashboard_wanted; then dash=1; fi
    printf '버닝 시작 · %s · GPU 대상 %s · %s초 · %s\n' "$profile" "$gpu_target" "$burn_seconds" "$work" >&2
    if (( nvidia )); then
        # Keep timeout as the tracked workload PID and drain the log before reading it.
        exec {burn_output_fd}> >(
            trap '' INT
            if (( dash )); then
                tee --output-error=warn -- "$work/burn.terminal.log"
            else
                tee --output-error=warn -- "$work/burn.terminal.log" >(cat >&2)
            fi | format_report_log > "$work/burn.log"
        )
        burn_output_pid=$!
        LC_ALL=C NO_COLOR=1 timeout -k 5 "$((burn_seconds+180))" \
            bash -c 'cd -- "$1" || exit; shift; exec "$@"' bash \
            "$work" "${burn_command[@]}" \
            </dev/null >&"$burn_output_fd" 2>&1 &
        burn_pid=$!
        exec {burn_output_fd}>&-
        active+=("$burn_pid")
        workloads+=("$burn_pid")
    fi
    if (( burn_cpu )) && { (( ! nvidia )) || [[ -z $burnin ]]; }; then
        cpu_test_command
        if [[ $cpu_tool == stress-ng && ${memory_tool:-} == stress-ng ]]; then
            # CPU 행렬곱 + RAM 검증을 stress-ng 프로세스 하나로 돌린다 (로그는 memory.log 하나)
            LC_ALL=C timeout -k 5 "$((burn_seconds+60))" \
                stress-ng --cpu "$cpu_workers" --cpu-method matrixprod "${mem[@]:1}" --timeout "${burn_seconds}s" \
                </dev/null > "$work/memory.log" 2>&1 &
            cpu_pid=$!
            mem_pid=$cpu_pid
        else
            LC_ALL=C timeout -k 5 "$((burn_seconds+60))" "${cpu_load[@]}" \
                </dev/null > "$work/cpu.log" 2>&1 &
            cpu_pid=$!
        fi
        active+=("$cpu_pid")
        workloads+=("$cpu_pid")
    fi
    if (( burn_cpu )) && [[ -z $mem_pid ]]; then
        LC_ALL=C timeout -k 5 "$((burn_seconds+60))" "${mem[@]}" --timeout "${burn_seconds}s" \
            </dev/null > "$work/memory.log" 2>&1 &
        mem_pid=$!
        active+=("$mem_pid")
        workloads+=("$mem_pid")
    fi
    if (( ${nvme_burn:-0} )); then
        # 읽기 전용 프로필이면 fio --readonly: 프로필에 쓰기·trim이 섞여 있어도 fio가 실행을 거부해 원시 장치를 보호한다
        local -a fio_safety=()
        profile+=" + NVMe ${#nvme_mounts[@]}개"; if fio_profile_read_only; then profile+=" (읽기 전용)"; fio_safety=(--readonly); fi
        LC_ALL=C timeout -k 5 "$((burn_seconds+300))" "${fio_bin:-fio}" "${fio_safety[@]}" --output-format=json "$work/nvme.fio" \
            </dev/null > "$work/disk.json" 2> "$work/disk.stderr" &
        disk_pid=$!
        active+=("$disk_pid")
        workloads+=("$disk_pid")
    fi
    burn_quiet=$dash
    if (( nvidia )); then dash_vendors=nvidia; accel_pids=$burn_pid; fi
    # NVIDIA 외 가속기: 어댑터가 부하를 시작하고 PID를 돌려준다. 시작하지 못하면 burn_finish가 사유를 기록한다.
    for vendor in $npu_vendors; do
        accel_burn_pid=
        if accel_call "$vendor" burn_start "$run_dir" && [[ -n $accel_burn_pid ]]; then
            npu_pid[$vendor]=$accel_burn_pid
            active+=("$accel_burn_pid")
            workloads+=("$accel_burn_pid")
            accel_pids+=" $accel_burn_pid"
            dash_vendors+=" $vendor"
            printf '%s 버닝 시작 · 전체 칩 · %s초\n' "$(accel_call "$vendor" label)" "$burn_seconds" >&2
        else
            npu_status[$vendor]=2
            printf '%s 버닝을 시작하지 못했습니다. 결과에 사유를 기록합니다.\n' "$(accel_call "$vendor" label)" >&2
        fi
    done
    start_thermal_guard "$work" "$dash_vendors" "${workloads[@]}"
    burn_dashboard_loop "$work" "$dash_vendors" "$accel_pids" "$cpu_pid" "$mem_pid" "$disk_pid" &
    dash_pid=$!
    delay=$((burn_seconds / 3))
    (( delay < 1 )) && delay=1
    (( delay > 20 )) && delay=20
    if (( ! burn_cancelled )); then sleep "$delay" || :; fi
    # 부하가 걸린 상태의 PCIe 링크 세대·폭을 기록한다 (12_pcie). 어떤 가속기든 부하 중이면 측정.
    if (( ! burn_cancelled )) && [[ -n $accel_pids ]] && dash_alive $accel_pids; then
        if (( dash )); then
            pcie 'Burn-In 실행 중' 2>> "$work/pcie-during-burn.log" || (( burn_cancelled ))
        else
            pcie 'Burn-In 실행 중' || (( burn_cancelled ))
        fi
    fi
    if [[ -n $burn_pid ]]; then
        wait_for_burn_process "$burn_pid" || burn_rc=$?
        if ! wait "$burn_output_pid"; then
            status=error
            extra+=$'\n버닝 화면 원본 로그 저장 오류'
        fi
    fi
    if [[ -n $cpu_pid ]]; then wait_for_burn_process "$cpu_pid" || cpu_rc=$?; fi
    if [[ -n $mem_pid && $mem_pid == "$cpu_pid" ]]; then
        mem_rc=$cpu_rc; mem_result=$mem_rc
    elif [[ -n $mem_pid ]]; then
        wait_for_burn_process "$mem_pid" || mem_rc=$?; mem_result=$mem_rc
    fi
    if [[ -n $disk_pid ]]; then wait_for_burn_process "$disk_pid" || disk_rc=$?; fi
    for vendor in "${!npu_pid[@]}"; do
        npu_rc=0
        wait_for_burn_process "${npu_pid[$vendor]}" || npu_rc=$?
        npu_status[$vendor]=$npu_rc
        burn_ran=1
    done
    finished=$(timestamp)
    cpu_throttle_counts > "$work/cpu-throttle-load.txt" || :
    wait "$dash_pid" 2>/dev/null || :
    burn_quiet=0
    if (( dash )) && [[ -s $work/thermal-stop.log ]]; then head -n 1 -- "$work/thermal-stop.log" >&2 || :; fi
    if finish_thermal_guard "$work" "$finished"; then
        thermal_abort=1
        status=error
    fi
    active=()

    if (( burn_rc || cpu_rc || mem_rc || disk_rc )); then status=error; fi
    if (( ${dependency_failed:-0} )); then status=error; fi
    if [[ -n ${accel_skip_notes:-} ]]; then
        extra+=$'\n'"$accel_skip_notes"
        printf '%s\n' "$accel_skip_notes" >&2
    fi
    if [[ -n $mem_pid ]]; then
        memory_status=collected
        if (( mem_rc || thermal_abort )); then memory_status=error; fi
        write_result 26_memory_test "$memory_status" "$(memory_test_view "$mem_rc")" burnin/memory.log
    fi
    if (( nvidia )) && [[ -z $burnin ]]; then
        if data=$(gadget_performance "$work/gadget-burn.csv"); then
            extra+=$'\n'"$data"
        else
            status=error
            extra+=$'\nGPU 성능값 미수집 · gadget-burn 원본 확인'
        fi
    elif (( nvidia )) && grep -q 'GPU 성능값 없음' "$work/burn.log"; then
        status=error
        extra=$'\nGPU 성능값 미수집 · 번인 원본 확인'
    fi
    raw_files=("$work/cpu-idle.stderr")
    if (( nvidia )); then raw_files+=("$work/burn.log" "$work/gpu-idle.stderr"); fi
    if [[ -n $cpu_pid ]]; then raw_files+=("$work/cpu.log"); fi
    if [[ -n $mem_pid ]]; then raw_files+=("$work/memory.log"); fi
    if (( thermal_abort )); then
        if [[ -s $work/thermal-stop.log ]]; then
            raw_files+=("$work/thermal-stop.log")
            extra+=$'\n'"$(cat "$work/thermal-stop.log")"
        else
            extra+=$'\n과열로 부하를 종료했습니다. 온도 기록 저장 실패.'
        fi
    fi
    if (( burn_rc == 0 || thermal_abort || burn_cancelled )) || [[ -s $work/gadget-burn.csv ]]; then burn_ran=1; fi
    if [[ -s $work/thermal-monitor.log ]]; then raw_files+=("$work/thermal-monitor.log"); fi
    if [[ -n $disk_pid ]]; then
        disk_result=$disk_rc
        raw_files+=("$work/disk.json" "$work/disk.stderr")
        if (( thermal_abort )); then
            extra+=$'\n디스크 동시 부하 종료 · 온도 한계 도달'
            write_result 27_disk_test error 'NVMe 동시 부하 종료 · 온도 한계 도달' burnin/disk.json
        elif (( disk_rc == 0 )) && data=$(nvme_burn_view < "$work/disk.json" 2>/dev/null); then
            printf '[동시 디스크 부하]\n%s\n' "$data" >&2
            extra+=$'\n'"$data"
            write_result 27_disk_test collected "$data" burnin/disk.json
        else
            status=error
            extra+=$'\n디스크 측정값 확인 필요 · fio 원본 확인'
            write_result 27_disk_test error "NVMe 측정값 확인 필요 · fio 종료 코드 $disk_rc" burnin/disk.json
        fi
    fi
    if (( nvidia )) && [[ -n $burnin ]]; then
        for sample in "$work"/burnin_*/GPU_CPU_*.csv; do
            [[ -s $sample ]] || continue
            cp -- "$sample" "$work/temperatures.csv"
            break
        done
    fi
    if ! thermal=$(temperatures "$work" "$nvidia"); then status=error; fi
    thermal+=$'\n\n'"$(cpu_clock_summary "$work")"$'\n'"$(dimm_summary "$work")"
    if { (( nvidia )) && [[ ! -s $work/gpu-idle.csv ]]; } ||
        ! grep -Eq '^(Tctl|Package id [0-9]+):' "$work/cpu-idle.log"; then
        status=error
    fi
    {
        for sample in "${raw_files[@]}"; do
            if [[ -s $sample ]]; then
                printf '\n=== %s ===\n' "${sample##*/}"
                format_report_log < "$sample"
            fi
        done
    } > "$run_dir/raw/25_burnin.log"
    for sample in "$work"/{cpu,memory}.log; do
        # 대시보드 사용 중에는 원본 로그를 화면에 쏟지 않는다 (결과 파일에 있음).
        if (( ! dash )) && [[ -s $sample ]]; then
            printf '[동시 부하 로그] %s\n' "${sample##*/}" >&2
            cat -- "$sample" >&2
        fi
    done
    local gpu_result='생략'
    if (( nvidia )); then gpu_result=$burn_rc; fi
    printf '[동시 부하 종료] GPU %s · RAM %s · 디스크 %s\n' "$gpu_result" "$mem_result" "$disk_result" >&2
    if [[ -n $cpu_pid ]]; then printf '[동시 부하 종료] CPU %s\n' "$cpu_rc" >&2; fi
    if [[ -n $cpu_pid ]]; then extra+=$'\n'"CPU 부하: ${cpu_tool:-stress} ${cpu_workers:-} threads · 종료 코드: $cpu_rc"; fi
    write_result 25_burnin "$status" "$(printf '검수 유형: %s | 동시 부하: %s\nGPU 버닝 대상: %s\n요청 시간: %s초\n버닝 종료 코드 %s | Memory %s | Disk %s\n%s\n\n%s%s' \
        "$release_type" "$profile" "$gpu_target" "$burn_seconds" "$gpu_result" "$mem_result" "$disk_result" \
        "$ram_plan" "$thermal" "$extra")" raw/25_burnin.log
    for vendor in $npu_vendors; do
        accel_call "$vendor" burn_finish "$run_dir" "${npu_status[$vendor]:-2}" 1 || :
    done
}

record_idle_cooldown() {
    local report status=collected file files_json
    local -a files=()
    if (( ! burn_ran || idle_seconds == 0 )); then return 0; fi
    if ! report=$(collect_idle_temperatures "$run_dir" "$idle_seconds"); then
        status=error
        report+=$'\n유휴 온도 수집 결과를 확인하세요.'
    fi
    printf '%s\n' "$report" | format_report_log | align_report_tables > "$run_dir/idle-temperatures.log"
    {
        printf '\n'
        cat -- "$run_dir/idle-temperatures.log"
    } >> "$run_dir/25_burnin.log"
    for file in "$run_dir"/idle-temperatures/*.csv; do
        if [[ -f $file ]]; then files+=("${file#"$run_dir/"}"); fi
    done
    files_json=$(jq -cn --args '$ARGS.positional' -- "${files[@]}")
    update_manifest --arg status "$status" --argjson files "$files_json" '
        .items["25_burnin"].idle_cooldown = {status:$status, log:"idle-temperatures.log", files:$files}
        | if $status == "error" and (.items["25_burnin"].cancelled != true) then .items["25_burnin"].status = "error" else . end'
}

write_burnin_temperature_csv() {
    local file before= load_start= rngd_before= tt_before=
    local -a inputs=()
    for file in "$run_dir"/burnin/{cpu-idle.log,gpu-idle.csv,temperatures.csv,dimm-temperatures.tsv,dimm-ipmi-idle.txt,dimm-ipmi-load.txt} \
        "$run_dir"/burnin-rngd/{idle.log,temperatures.csv} "$run_dir"/burnin-tt/{idle.tsv,temperatures.tsv,temperatures.csv} \
        "$run_dir"/idle-temperatures/*.csv; do
        if [[ -f $file && ! -L $file ]]; then inputs+=("$file"); fi
    done
    if (( ! ${#inputs[@]} )) && [[ ! -s $run_dir/burnin/gadget-burn.csv ]]; then return 0; fi
    if [[ -r $run_dir/burnin/idle-measured-at.txt ]]; then before=$(<"$run_dir/burnin/idle-measured-at.txt"); fi
    if [[ -r $run_dir/burnin/load-started-at.txt ]]; then load_start=$(<"$run_dir/burnin/load-started-at.txt"); fi
    if [[ -r $run_dir/burnin-rngd/idle-measured-at.txt ]]; then rngd_before=$(<"$run_dir/burnin-rngd/idle-measured-at.txt"); fi
    if [[ -r $run_dir/burnin-tt/idle-measured-at.txt ]]; then tt_before=$(<"$run_dir/burnin-tt/idle-measured-at.txt"); fi
    LC_ALL=C awk -v before="$before" -v load_start="$load_start" -v rngd_before="$rngd_before" -v tt_before="$tt_before" '
        function trim(s) {gsub(/^[[:space:]]+|[[:space:]]+$/, "", s); return s}
        function csv(s, quote) {
            quote=sprintf("%c",34)
            if (s ~ /[",]/) {gsub(/"/, quote quote, s); return quote s quote}
            return s
        }
        function epoch(time, parts) {
            split(substr(time,1,19),parts,/[-T: ]/)
            return mktime(parts[1] " " parts[2] " " parts[3] " " parts[4] " " parts[5] " " parts[6])
        }
        function emit(time,elapsed,category,device,sensor,temp, label,key,rank,parts) {
            temp=trim(temp)
            if (temp !~ /^[+-]?[0-9]+(\.[0-9]+)?$/) return
            if (time=="") {
                if (elapsed=="" || load_start=="") return
                time=strftime("%Y-%m-%d %H:%M:%S",epoch(load_start)+elapsed)
            }
            if (time !~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9][T ]/) return
            time=substr(time,1,19)
            sub(/T/," ",time)
            sub(/^\+/,"",temp)
            rank=5
            if (category=="NVMe") rank=1
            if (category=="GPU" && (device ~ /^GPU ?[0-9]+$/ || sensor ~ /^GPU ?[0-9]+( Junction)?$/)) {
                label=(device=="" ? sensor : device)
                sub(/^GPU /,"GPU",label)
                if (sensor=="Junction") label=label " Junction"
                rank=2
            } else if (category=="CPU" && (sensor=="Tctl" || sensor ~ /^(CPU[0-9]+_Tctl|Package id [0-9]+)$/)) {
                split(sensor,parts,/[^0-9]+/)
                label="CPU Package" (parts[2]+1)
                rank=3
            } else {
                label=(device=="" ? sensor : device " " sensor)
                if (category=="DIMM") rank=4
            }
            if (label !~ /[Tt]emp$/) label=label " Temp"
            label=label (label ~ /[Tt]emp$/ && rank<=3 ? "(C)" : " (C)")
            if (!(label in columns)) {
                columns[label]=1
                ordered[rank,++count[rank]]=label
            }
            times[time]=1
            key=time SUBSEP label
            if (!(key in values)) values[key]=temp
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
            if ($0 ~ /^[^[:space:]:]+$/) chip=$0
            else if ($0 ~ /^(Tctl|Tdie|Package id [0-9]+|Core [0-9]+):/ ||
                $0 ~ /^[^[:space:]:][^:]*:[[:space:]]+[+-]?[0-9]+(\.[0-9]+)?[[:space:]]*(°)?C([[:space:]]|$)/) {
                split($0, reading, ":")
                category=(chip ~ /^nvme-/ ? "NVMe" : (chip ~ /^(k10temp|coretemp|zenpower)-/ ||
                    reading[1] ~ /^(CPU |Tctl|Tdie|Package id |Core )/ ? "CPU" : "System"))
                if (match(trim(reading[2]), /^[+-]?[0-9]+(\.[0-9]+)?/))
                    emit(before,"",category,chip,reading[1],substr(trim(reading[2]),RSTART,RLENGTH))
            }
            next
        }
        FILENAME ~ /\/gpu-idle\.csv$/ {
            if (NF==2) emit(before,"","GPU","GPU " trim($1),"Core",$2)
            next
        }
        FILENAME ~ /burnin-rngd\/idle\.log$/ {
            split($0, reading, "|")
            if (tolower(trim(reading[2]))=="rngd" && match(trim(reading[5]), /^[+-]?[0-9]+(\.[0-9]+)?/))
                emit(rngd_before,"","NPU",trim(reading[3]),"Core",substr(trim(reading[5]),RSTART,RLENGTH))
            next
        }
        FILENAME ~ /burnin-tt\/idle\.tsv$/ {
            split($0, reading, "\t")
            if (reading[1]=="NPU") emit(tt_before,"","NPU",reading[2],reading[3],reading[4])
            next
        }
        FILENAME ~ /\/dimm-ipmi-(idle|load)\.txt$/ {
            split($0,reading,"|")
            sensor=trim(reading[1])
            if (tolower(sensor) ~ /dimm/ || trim(reading[3]) !~ /^(degrees? +C|Celsius)$/) next
            category=(sensor ~ /^CPU/ ? "CPU" : (sensor ~ /^PSU/ ? "PSU" : "System"))
            at=(FILENAME ~ /idle\.txt$/ ? before : dimm_at["load"])
            emit(at,"",category,"BMC",sensor,reading[2])
            next
        }
        FNR==1 {next}
        FILENAME ~ /\/idle-temperatures\// {
            if (NF==8) emit($1,"",$3,$4,$5,$6)
            next
        }
        FILENAME ~ /\/dimm-temperatures\.tsv$/ {
            if (NF==4) {
                dimm_at[$2]=$1
                emit($1,"","DIMM","BMC",$3,$4)
            }
            next
        }
        FILENAME ~ /burnin-tt\/temperatures\.tsv$/ {
            if (NF==4) emit($1,"","NPU","Tenstorrent chip " $2,"Core",$3)
            next
        }
        wide && NF==cols {
            elapsed=($1 ~ /^[0-9]+(\.[0-9]+)?$/ ? $1 : "")
            for (i=2; i<=cols; i++) {
                if (headers[i] !~ /^(CPU|GPU|[Nn][Vv][Mm][Ee]).*\(C\)$/) continue
                category=(headers[i] ~ /^CPU/ ? "CPU" : (headers[i] ~ /^GPU/ ? "GPU" : "NVMe"))
                sensor=headers[i]; sub(/\(C\)$/, "", sensor)
                emit((elapsed=="" ? $1 : ""),elapsed,category,"",sensor,$i)
            }
            next
        }
        !wide && NF==4 {
            # source: CPU·GPU 외에는 가속기 어댑터의 thermal_source (RNGD, TT …) → NPU
            if ($2=="CPU" || $2=="GPU") emit($1,"",$2,"",$3,$4)
            else emit($1,"","NPU",$3,"Core",$4)
        }
        END {
            header="Timestamp"
            for (rank=1; rank<=5; rank++) {
                for (i=1; i<=count[rank]; i++) {
                    label=ordered[rank,i]
                    header=header "," csv(label)
                    layout[++n]=label
                }
            }
            print header
            for (time in times) {
                row=time
                for (i=1; i<=n; i++) row=row "," values[time,layout[i]]
                print row
            }
        }
    ' - "${inputs[@]}" < <(gadget_temperature_samples "$run_dir/burnin/gadget-burn.csv") | {
        IFS= read -r header || return 0
        printf '%s\n' "$header"
        LC_ALL=C sort
    }
}

publish_burnin_temperatures() (
    local directory="$run_dir/attachments" temp
    mkdir -p -- "$directory" || return
    temp=$(mktemp -- "$directory/.burnin-temperatures.XXXXXXXX") || return
    trap 'rm -f -- "$temp"' EXIT
    write_burnin_temperature_csv > "$temp" || return
    [[ $(wc -l < "$temp") -gt 1 ]] || return 0
    chmod 640 -- "$temp" && mv -fT -- "$temp" "$directory/burnin-temperatures.csv" || return
    rm -f -- "$directory/"{burnin-dimm-temperatures.tsv,burnin-rngd-temperatures.csv,burnin-tt-temperatures.tsv}
)

run_stress_tests() {
    local thermal_abort=0 idle_check_failed=0 burn_ran=0 nvidia=0 primary_burn=0 burn_cancelled=0 npu_vendors= accel_skip_notes=
    local -a mem=()
    if (( ! nvme_burn )); then
        if [[ $burning == full ]]; then
            write_result 27_disk_test not_collected '시험 가능한 NVMe 동시 부하 대상 없음'
        else
            write_result 27_disk_test not_collected "NVMe 동시 부하 생략 · $burning"
        fi
    fi
    if (( burn_cpu )); then
        memory_test_command
    else
        write_result 26_memory_test not_collected "RAM 부하 생략 · $burning"
    fi
    # 감지된 가속기는 벤더와 관계없이 모두 같은 버닝에 넣는다 (예: NVIDIA + RNGD 혼합 장비).
    # 한 벤더를 돌릴 수 없으면 그 벤더만 빼고, 사유는 25_burnin에 남긴다.
    if (( burn_gpu )); then
        local vendor note
        for vendor in $(accel_present); do
            if [[ $vendor == nvidia ]]; then
                if [[ -n $gpu_burn_skip_reason ]]; then
                    accel_skip_notes+="${accel_skip_notes:+$'\n'}$gpu_burn_skip_reason"
                else
                    nvidia=1
                fi
                continue
            fi
            if [[ -n ${unavailable_vendors[$vendor]:-} ]]; then
                accel_skip_notes+="${accel_skip_notes:+$'\n'}${unavailable_vendors[$vendor]}"
                continue
            fi
            if ! accel_call "$vendor" burn_tool_ready; then
                note="$(accel_call "$vendor" label) 버닝 도구가 없어 이 장치의 버닝을 생략했습니다."
                printf '%s\n' "$note" >&2
                accel_skip_notes+="${accel_skip_notes:+$'\n'}$note"
                continue
            fi
            npu_vendors+="$vendor "
        done
        printf '버닝 대상 가속기 · %s\n' "$( { (( nvidia )) && printf 'NVIDIA '; for vendor in $npu_vendors; do printf '%s ' "$(accel_call "$vendor" label)"; done; } )" >&2
    fi
    trap cancel_burn INT
    if (( nvidia || burn_cpu || nvme_burn )) || [[ -n ${npu_vendors// /} ]]; then
        run_burnin "$nvidia" "$npu_vendors"
        primary_burn=1
        clean_scratch
    fi
    if (( ! primary_burn )); then
        write_result 25_burnin not_collected "${accel_skip_notes:-실행 가능한 부하 대상 없음} · $burning"
    fi
    trap stop_run INT
    if (( burn_cancelled )); then
        printf '\nCtrl-C로 버닝 취소 · 중단 시점까지의 원본 로그 보존\n' >> "$run_dir/25_burnin.log"
        update_manifest '.items["25_burnin"] += {status:"not_collected",cancelled:true}'
    fi
    record_idle_cooldown
    if [[ $inspection_type == software ]] && (( ! burn_phase_only && primary_burn )); then
        publish_burnin_temperatures || printf '버닝 온도 CSV를 첨부 폴더에 저장하지 못했습니다. %s\n' "$run_dir" >&2
    fi
    if [[ $inspection_type == hardware ]]; then
        write_result 28_nccl not_collected 'NCCL은 소프트웨어 검수에서 실행합니다.'
    elif (( burn_phase_only )); then
        write_result 28_nccl not_collected '단독 번인 및 초기검수에서는 NCCL 시험 생략'
    elif (( thermal_abort )); then
        write_result 28_nccl not_collected '버닝 온도 한계에 도달해 NCCL을 생략했습니다.'
    elif (( idle_check_failed )); then
        write_result 28_nccl not_collected '버닝 시작 전 유휴 온도 확인 실패로 NCCL을 생략했습니다.'
    elif [[ $burning == cpu-only ]]; then
        write_result 28_nccl not_collected 'cpu-only 프로필에서 NCCL 생략'
    elif ! has_accelerator nvidia; then
        write_result 28_nccl not_collected 'NVIDIA NCCL 시험 대상 없음'
    elif (( ! install_nccl )) && [[ ! -x $nccl ]]; then
        write_result 28_nccl not_collected 'NCCL 미설치 옵션(--no-cuda/--no-nccl)으로 NCCL 시험 생략'
    elif (( selected_gpu_count >= 2 )); then
        if [[ -x $nccl ]]; then
            collect_nccl_comparison
        else
            write_result 28_nccl error "NCCL 실행 파일 확인 필요 · ${nccl:-CUDA와 NCCL 패키지·빌드 로그를 확인하거나 --nccl FILE을 지정하세요.}"
        fi
    else
        write_result 28_nccl not_collected "NCCL 시험에는 GPU 2개 이상 필요 · 선택 ${selected_gpu_count}개"
    fi
}

workload_only() {
    local failed= id=25_burnin
    if [[ $mode == nccl ]]; then id=28_nccl; fi
    stage test_prepare
    if ! record_accelerators || ! prepare_tests; then
        write_result "$id" not_collected '대상 또는 준비 오류 · 00_prepare 확인'
        finish_independent_result
        stage blocked
        return 2
    fi
    stage tests
    if [[ $mode == nccl ]]; then
        if ! has_accelerator nvidia || (( selected_gpu_count < 2 )) || [[ ! -x $nccl ]]; then
            write_result 28_nccl error 'NCCL에는 사용 가능한 NVIDIA GPU 2개 이상과 all_reduce_perf가 필요합니다.'
        else
            collect_nccl_comparison
        fi
    else
        run_stress_tests
    fi
    failed=$(inspection_failed_tests) || return 2
    if ! jq -e --arg id "$id" '.items[$id].status=="collected"' "$manifest" >/dev/null; then
        failed=${failed:-$id}
    fi
    finish_independent_result
    if [[ -n $failed ]]; then
        update_manifest --arg failed "$failed" '.failed_tests=$failed'
        stage tests_failed
        return 2
    fi
    stage ready_for_review
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    exec bash "$(dirname -- "${BASH_SOURCE[0]}")/../run-inspection.sh" burn "$@"
fi
