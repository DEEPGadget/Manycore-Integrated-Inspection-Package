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

build_nccl_once() (
    local directory=$1 toolkit=$2 source work build_lock
    exec {build_lock}< "$directory" || return
    flock -x "$build_lock" || return
    if nccl_build_ready "$directory"; then
        printf 'NCCL 공용 빌드 재사용 · %s\n' "$directory" | tee -a -- "$nccl_log" >&2
        return
    fi
    work=$(mktemp -d -- "$directory/.build.XXXXXXXX") || return
    trap 'rm -rf -- "$work"' EXIT
    source="$work/nccl-tests"
    nccl_command 30 git init "$source" || return
    nccl_command 900 env GIT_TERMINAL_PROMPT=0 git -C "$source" fetch --depth=1 \
        https://github.com/NVIDIA/nccl-tests.git "$nccl_tests_revision" || return
    nccl_command 30 git -C "$source" checkout --detach FETCH_HEAD || return
    nccl_command 1800 env "PATH=$toolkit/bin:$PATH" make -C "$source" -j 4 "CUDA_HOME=$toolkit" || return
    if [[ ! -x $source/build/all_reduce_perf ]]; then
        printf 'all_reduce_perf 실행 파일이 생성되지 않았습니다.\n' >> "$nccl_log"
        return 1
    fi
    mv -T -- "$source" "$directory/nccl-tests"
)

provision_nccl() {
    local install_packages=${1:-1} toolkit release compiler package directory
    local nccl_log="$run_dir/raw/setup-nccl.log"
    toolkit=$(cuda_path) || return
    : > "$nccl_log"
    nccl_command 30 "$toolkit/bin/nvcc" --version || return
    read -r release compiler < <(nccl_toolkit_identity < "$run_dir/.nccl.out") ||
        { printf 'nvcc CUDA 버전 확인 실패\n' >> "$nccl_log"; return 1; }
    if (( install_packages )); then
        install_nccl_packages "$release" 2>&1 | tee -a -- "$nccl_log" >&2 || return
    fi
    package=$(installed_nccl_version "$release") || {
        printf '설치된 CUDA %s용 NCCL 패키지 쌍을 확인할 수 없습니다.\n' "$release" >> "$nccl_log"
        return 1
    }
    directory=$(nccl_build_directory "$release" "$compiler" "$package") || return
    ensure_manycore_dir "$manycore_storage_root" || return
    ensure_manycore_dir "$manycore_build_dir" || return
    ensure_manycore_dir "$directory" || return
    build_nccl_once "$directory" "$toolkit" || return
    rm -f -- "$run_dir/.nccl.out" "$run_dir/.nccl.err"
    nccl="$directory/nccl-tests/build/all_reduce_perf"
}
