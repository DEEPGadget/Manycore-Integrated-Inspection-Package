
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
find_cached_nccl() {
    if [[ -x $setup_workdir/projects/nccl-tests/build/all_reduce_perf ]]; then
        printf '%s\n' "$setup_workdir/projects/nccl-tests/build/all_reduce_perf"
    elif [[ -d $manycore_build_dir/inspections ]]; then
        find "$manycore_build_dir/inspections" -type f -executable -path '*/nccl-tests/build/all_reduce_perf' \
            -printf '%T@\t%p\n' | sort -nr | cut -f2- | sed -n '1p'
    fi
}
nccl_command() {
    local rc=0 seconds=$1
    shift
    printf '$ %s\n' "$*" >> "$nccl_log"
    printf '[NCCL 준비] %s\n' "$*" >&2
    run_command_live "$seconds" "$run_dir/.nccl.out" "$run_dir/.nccl.err" "$@" || rc=$?
    cat "$run_dir/.nccl.out" "$run_dir/.nccl.err" >> "$nccl_log"
    return "$rc"
}
nccl_package_match() {
    local version=$1 runtime=$2 development=$3
    awk -v a="$runtime" -v b="$development" -v toolkit="+cuda$version" '
      index($2,"+cuda") && substr($2,index($2,"+cuda"))==toolkit {
        if($1==a) one[$2]=1; if($1==b) two[$2]=1
      } END { for (v in one) if(v in two) print v }
    ' | sort -V | tail -n 1
}

install_nccl_packages() {
    local version=$1 listing installed match architecture family installed_version
    local -a packages apt_options=() dnf_options=()
    if command -v apt-get >/dev/null; then
        packages=(libnccl2 libnccl-dev)
        family=apt
        installed=$(dpkg-query -W -f='${db:Status-Status} ${Package} ${Version}\n' "${packages[@]}" 2>/dev/null |
            awk '$1=="installed" {print $2,$3}') || :
    elif command -v dnf >/dev/null; then
        packages=(libnccl libnccl-devel)
        architecture=$(uname -m)
        family=dnf
        if grep -Eq '^ID="?rhel"?$' /etc/os-release; then dnf_options=(--disableplugin=subscription-manager); fi
        installed=$(rpm -q --qf '%{NAME} %{VERSION}-%{RELEASE}\n' "${packages[@]}" 2>/dev/null) || :
    else
        printf 'APT 또는 DNF를 찾을 수 없습니다.\n' >&2
        return 1
    fi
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

provision_nccl() {
    local toolkit version source
    toolkit=$(cuda_path)
    source="${nccl%/build/all_reduce_perf}"
    nccl_log="$run_dir/raw/setup-nccl.log"
    : > "$nccl_log"
    nccl_command 30 "$toolkit/bin/nvcc" --version || return
    version=$(sed -nE 's/.*release ([0-9]+\.[0-9]+).*/\1/p' "$run_dir/.nccl.out" | head -n 1)
    [[ -n $version ]] || { printf 'nvcc CUDA 버전 확인 실패\n' >> "$nccl_log"; return 1; }
    install_nccl_packages "$version" 2>&1 | tee -a -- "$nccl_log" >&2 || return
    nccl_command 30 git init "$source" || return
    nccl_command 900 env GIT_TERMINAL_PROMPT=0 git -C "$source" fetch --depth=1 \
        https://github.com/NVIDIA/nccl-tests.git afd59abab774a6a4b492eb344bd0c845a0b7bb4d || return
    nccl_command 30 git -C "$source" checkout --detach FETCH_HEAD || return
    nccl_command 1800 env "PATH=$toolkit/bin:$PATH" make -C "$source" -j 4 \
        "CUDA_HOME=$toolkit" || return
    rm -f -- "$run_dir/.nccl.out" "$run_dir/.nccl.err"
    if [[ ! -x $nccl ]]; then
        printf 'all_reduce_perf 실행 파일이 생성되지 않았습니다.\n' >> "$nccl_log"
        return 1
    fi
}
