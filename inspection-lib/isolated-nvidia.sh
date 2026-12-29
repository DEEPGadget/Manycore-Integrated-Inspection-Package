#!/usr/bin/env bash
# Sourced after platform.sh, isolated-tools.sh and nccl.sh. Never run a host installer.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    case ${1:-} in
        cuda|nccl|gadget-burn|nccl-tests|--help|-h) exec bash "$(dirname -- "$0")/../run-inspection.sh" install "$@" ;;
        *) printf '사용 형식: %s {cuda|nccl|gadget-burn|nccl-tests} [--version X.Y]\n' "$0" >&2; exit 2 ;;
    esac
fi

valid_cuda_version() { [[ $1 =~ ^[1-9][0-9][.](0|[1-9][0-9]?)$ ]]; }

_nv_error() { printf 'NVIDIA 격리 준비 실패: %s\n' "$*" >&2; return 1; }

_nv_chroot() {
    timeout -k 10 1800 chroot "$isolated_work/root" /usr/bin/env -i HOME=/root \
        PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C DEBIAN_FRONTEND=noninteractive "$@"
}

_nv_repository() {
    local os release arch family digest actual base keyring root="$isolated_work/root"
    read -r os release arch family < <(platform_detect isolated) || return 1
    case $os:$release:$arch:$family in
        ubuntu:22.04:x86_64:apt|ubuntu:24.04:x86_64:apt|ubuntu:26.04:x86_64:apt) ;;
        *) _nv_error "$os $release: 고정 해시로 검증할 NVIDIA 저장소 키가 없습니다."; return 1 ;;
    esac
    base=https://developer.download.nvidia.com/compute/cuda/repos
    digest=d2a6b11c096396d868758b86dab1823b25e14d70333f1dfa74da5ddaf6a06dba
    keyring=$root/opt/cuda-keyring.deb
    isolated_install_packages ca-certificates || return
    _nv_chroot mkdir -p /opt || return
    if command -v curl >/dev/null; then
        curl -fsSL --proto '=https' --max-time 180 -o "$keyring" "$base/ubuntu2404/x86_64/cuda-keyring_1.1-1_all.deb" || return
    else
        wget --https-only --timeout=30 --tries=2 -O "$keyring" "$base/ubuntu2404/x86_64/cuda-keyring_1.1-1_all.deb" || return
    fi
    actual=$(sha256sum < "$keyring") || return
    [[ ${actual%% *} == "$digest" ]] || { _nv_error 'cuda-keyring SHA256 불일치'; return 1; }
    # Use only the common NVIDIA signing key, not the package's 24.04-specific sources.
    _nv_chroot dpkg-deb -x /opt/cuda-keyring.deb /opt/cuda-keyring || return
    _nv_chroot install -m 644 /opt/cuda-keyring/usr/share/keyrings/cuda-archive-keyring.gpg \
        /usr/share/keyrings/cuda-archive-keyring.gpg || return
    printf 'deb [arch=amd64 signed-by=/usr/share/keyrings/cuda-archive-keyring.gpg] %s/ubuntu%s/x86_64/ /\n' \
        "$base" "${release/./}" > "$root/etc/apt/sources.list.d/inspection-cuda.list" || return
    _nv_chroot chmod 644 /etc/apt/sources.list.d/inspection-cuda.list || return
    _nv_chroot apt-get -o APT::Update::Error-Mode=any -qq update
}

_nv_prepare_cuda() {
    local version=${1:-${cuda:-12.9}} root="${isolated_work:-}/root" toolkit tag identity
    valid_cuda_version "$version" || { _nv_error "CUDA 버전은 X.Y 형식이어야 합니다: $version"; return 2; }
    [[ -n ${script_dir:-} && $root == "$script_dir/.tmp/isolated-root/"*/root && -d $root &&
        $(realpath -e -- "$root") == "$root" ]] || { _nv_error '격리 루트를 확인하세요.'; return 1; }
    isolated_recover_pending || return
    toolkit=/usr/local/cuda-$version
    tag=${version/./-}
    local target=$root$toolkit/targets/x86_64-linux attempt
    local -a repair
    if [[ ! -x $root$toolkit/bin/nvcc || ! -s $target/include/cuda_runtime.h ||
        ! -s $target/lib/libcudart.so || ! -x $root/usr/bin/g++ ||
        ! -x $root/usr/bin/make || ! -s $root/etc/apt/sources.list.d/inspection-cuda.list ]]; then
        _nv_repository || { _nv_error '저장소 준비 실패'; return 1; }
        isolated_install_packages "cuda-nvcc-$tag" "cuda-cudart-dev-$tag" "cuda-cudart-$tag" g++ make || return
    fi
    # dpkg status alone cannot detect deleted payloads. Repair once under the writer lease.
    for attempt in 1 2; do
        repair=()
        identity=
        if [[ -x $root$toolkit/bin/nvcc ]]; then
            identity=$(_nv_chroot "$toolkit/bin/nvcc" --version | nccl_toolkit_identity) || identity=
        fi
        [[ $identity == "$version "* ]] || repair+=("cuda-nvcc-$tag")
        [[ -s $target/include/cuda_runtime.h && ( -s $target/lib/libcudart.so || -L $target/lib/libcudart.so ) ]] ||
            repair+=("cuda-cudart-dev-$tag")
        [[ -s $target/lib/libcudart.so ]] || repair+=("cuda-cudart-$tag")
        [[ -x $root/usr/bin/g++ ]] || repair+=(g++)
        [[ -x $root/usr/bin/make ]] || repair+=(make)
        (( ${#repair[@]} )) || break
        if (( attempt == 2 )); then _nv_error "CUDA $version 설치 확인 실패: ${repair[*]}"; return 1; fi
        isolated_packages_write reinstall "${repair[@]}" || return
    done
    cuda=$version
}

valid_nccl_pair() { [[ $1 =~ ^[0-9][0-9.+:~-]*\+cuda[0-9]+\.[0-9]+$ ]]; }

_nv_installed_nccl() {
    _nv_chroot dpkg-query -W -f='${db:Status-Status} ${Package} ${Version}\n' libnccl2 libnccl-dev |
        awk '$1=="installed" {print $2,$3}' | nccl_package_match "$cuda" libnccl2 libnccl-dev
}

_nv_install_nccl_pair() {
    local pair=$1 pending=$isolated_work/pending
    shift
    isolated_recover_pending || return
    isolated_dir "$pending" install || return
    _nv_chroot apt-get install -y --no-install-recommends --no-remove "$@" || return
    [[ $(_nv_installed_nccl) == "$pair" ]] || return 1
    rmdir -- "$pending"
}

_nv_prepare_nccl() {
    local listing pair
    _nv_prepare_cuda "$@" || return
    pair=$(_nv_installed_nccl 2>/dev/null) || pair=
    if [[ -z $pair ]]; then
        listing=$(_nv_chroot apt-cache madison libnccl2 libnccl-dev) || return
        pair=$(awk '{print $1,$3}' <<< "$listing" | nccl_package_match "$cuda" libnccl2 libnccl-dev) || return
        [[ -n $pair ]] || { _nv_error "CUDA $cuda 용 NCCL 런타임·개발 패키지 쌍 없음"; return 1; }
        # The common package helper takes bare names only. Pin both packages in
        # one chroot transaction; an existing pair may target another toolkit.
        valid_nccl_pair "$pair" || { _nv_error "NCCL 버전 확인 실패: $pair"; return 1; }
        _nv_install_nccl_pair "$pair" --allow-downgrades \
            "libnccl2=$pair" "libnccl-dev=$pair" || return
    fi
    local usr=$isolated_work/root/usr attempt
    local libs=$usr/lib/x86_64-linux-gnu
    local -a repair
    for attempt in 1 2; do
        [[ $(_nv_installed_nccl) == "$pair" ]] || { _nv_error "NCCL $pair 버전 확인 실패"; return 1; }
        repair=()
        [[ -s $libs/libnccl.so.2 ]] || repair+=("libnccl2=$pair")
        # The development symlink is also dangling when only the runtime is missing.
        [[ ( -s $usr/include/nccl.h || -s $usr/include/x86_64-linux-gnu/nccl.h ) &&
            ( -s $libs/libnccl.so || ( -L $libs/libnccl.so && ! -s $libs/libnccl.so.2 ) ) ]] ||
            repair+=("libnccl-dev=$pair")
        (( ${#repair[@]} )) || break
        if (( attempt == 2 )); then _nv_error "NCCL $pair 설치 확인 실패"; return 1; fi
        _nv_install_nccl_pair "$pair" --reinstall "${repair[@]}" || return
    done
    _nv_nccl_version=$pair
}

# The host driver is never installed in the build root. Require full toolkit support
# (minor-version compatibility alone does not guarantee support for generated PTX).
_nv_host_driver() {
    local report driver
    report=$(LC_ALL=C timeout 30 nvidia-smi) || { _nv_error '호스트 NVIDIA 드라이버 조회 실패'; return 1; }
    if [[ ! $report =~ CUDA[[:space:]]+Version:[[:space:]]+([0-9]+)\.([0-9]+) ]] ||
        (( BASH_REMATCH[1] < ${cuda%.*} || (BASH_REMATCH[1] == ${cuda%.*} && BASH_REMATCH[2] < 10#${cuda#*.}) )); then
        _nv_error "호스트 드라이버의 CUDA $cuda 지원을 확인할 수 없습니다."; return 1
    fi
    driver=$(ldconfig -p | awk '$1=="libcuda.so.1" && /x86-64/ && !found++ {print $NF}') || return
    driver=$(realpath -e -- "$driver" 2>/dev/null) || { _nv_error '호스트 libcuda.so.1 없음'; return 1; }
    [[ -s $driver && $driver != "$isolated_work/"* && $driver != */stubs/* && $driver != */compat/* ]] || {
        _nv_error '호스트 libcuda.so.1 확인 실패'; return 1;
    }
    printf '%s\n' "$driver"
}

_nv_wrapper_text() {
    local binary=$1 output=$2 driver=$3 root="$isolated_work/root" libs loader deps
    libs=$root/usr/lib/x86_64-linux-gnu
    loader=$libs/ld-linux-x86-64.so.2
    [[ -x $binary && $(realpath -e -- "$binary") == "$root/"* &&
       -x $loader && $(realpath -e -- "$loader") == "$root/"* ]] || return 1
    local -a command=(/usr/bin/env -u LD_LIBRARY_PATH -u LD_PRELOAD -u LD_AUDIT "$loader"
        --library-path "$root/usr/local/cuda-$cuda/targets/x86_64-linux/lib:$libs" --preload "$driver")
    deps=$("${command[@]}" --list "$binary" 2>&1) || { _nv_error "$deps"; return 1; }
    [[ $deps == *"$driver"* && $deps != *'not found'* && $deps != *'cannot be preloaded'* ]] || {
        _nv_error "호스트 드라이버 로드 실패: $deps"; return 1;
    }
    if ! awk -v root="$root/" '
        $1 ~ /^lib(cudart|cublas(Lt)?|curand|nccl|nvrtc)\.so/ && index($3, root) != 1 {exit 1}
    ' <<< "$deps"; then
        _nv_error '격리 루트 외부의 CUDA 또는 NCCL 라이브러리 감지'; return 1
    fi
    if [[ $output == */all_reduce_perf && $deps != *"libnccl.so.2 => $libs/"* ]]; then
        _nv_error '격리 NCCL 동적 연결 확인 실패'; return 1
    fi
    # Keep the source tree alongside gadget_burn (it may load relative kernel files).
    {
        printf '#!/bin/bash\n'
        if [[ $output == */gadget_burn ]]; then printf 'cd -- %q || exit 1\n' "${binary%/*}"; fi
        printf 'exec %q ' "${command[0]}"
        printf '%q ' "${command[@]:1}" "$binary"
        printf '"$@"\n'
    }
}

_nv_wrapper() {
    local text
    text=$(_nv_wrapper_text "$@") || return
    printf '%s\n' "$text" > "$2" || return
    chmod 755 -- "$2"
}

_nv_gadget_revision=261e4c973179bf510c0c205647a0d77b0c630935

_nv_wrapper_ready() {
    local binary=$1 wrapper=$2 driver expected
    [[ -f $binary && -x $binary && -f $wrapper && -x $wrapper ]] && isolated_safe "$wrapper" || return 1
    driver=$(_nv_host_driver) && expected=$(_nv_wrapper_text "$binary" "$wrapper" "$driver") &&
        [[ $(<"$wrapper") == "$expected" ]]
}

_nv_existing_nccl() {
    local pair cuda=${cuda:-} binary
    isolated_cache_available || return 1
    pair=$(isolated_package_version libnccl2) || return 1
    valid_nccl_pair "$pair" || return 1
    cuda=${cuda:-${pair##*+cuda}}
    [[ $pair == *"+cuda$cuda" ]] || return 1
    valid_cuda_version "$cuda" && [[ $(_nv_installed_nccl) == "$pair" ]] || return 1
    binary=$isolated_work/root/opt/nccl-tests-$pair-$nccl_tests_revision/build/all_reduce_perf
    _nv_wrapper_ready "$binary" "$isolated_work/bin/all_reduce_perf"
}

existing_nccl_executable() {
    local executable
    if _nv_existing_nccl; then
        executable=$isolated_work/bin/all_reduce_perf
    else
        executable=$(find_cached_nccl) || return 1
    fi
    [[ -f $executable && -x $executable ]] || return 1
    printf '%s\n' "$executable"
}

# Revalidate the published wrapper without rebuilding or executing the workload.
_nv_existing_gadget() {
    local requested=${cuda:-} cuda binary wrapper=$isolated_work/bin/gadget_burn
    isolated_cache_available || return 1
    for binary in "$isolated_work/root/opt/gadget-burn-"*"-$_nv_gadget_revision/gadget_burn"; do
        [[ -f $binary && -x $binary ]] || continue
        cuda=${binary#"$isolated_work/root/opt/gadget-burn-"}
        cuda=${cuda%"-$_nv_gadget_revision/gadget_burn"}
        [[ $cuda =~ ^[1-9][0-9]\.[0-9]+$ && ${requested:-$cuda} == "$cuda" ]] || continue
        _nv_wrapper_ready "$binary" "$wrapper" && return 0
    done
    return 1
}

existing_gadget_dir() {
    local directory=${BURN_DIR:-$setup_workdir/projects/gadget-burn}
    if [[ -z ${BURN_DIR:-} && -n ${isolated_work:-} ]] && _nv_existing_gadget; then
        directory=$isolated_work/bin
    fi
    [[ -f $directory/gadget_burn && -x $directory/gadget_burn ]] || return 1
    printf '%s\n' "$directory"
}

_nv_build() {
    local project=$1 driver=$2 root="$isolated_work/root" toolkit=/usr/local/cuda-$cuda tag=${cuda/./-}
    local source work output artifact key url revision
    local -a packages=(git) build_flags=()
    case $project in
        gadget-burn)
            revision=$_nv_gadget_revision
            url=https://github.com/DEEPGadget/gadget-burn.git
            key=gadget-burn-$cuda-$revision
            artifact=gadget_burn
            packages+=("libcublas-dev-$tag" "cuda-nvml-dev-$tag")
            # The build root deliberately has no GPU for -arch=native detection.
            build_flags=(mode=ptx)
            if (( ${cuda%.*} >= 13 )); then build_flags+=(PTX_FLAGS=-arch=compute_75); fi ;;
        nccl-tests)
            revision=$nccl_tests_revision
            url=https://github.com/NVIDIA/nccl-tests.git
            key=nccl-tests-$_nv_nccl_version-$nccl_tests_revision
            artifact=build/all_reduce_perf
            packages+=("cuda-nvtx-$tag") ;;
        *) return 2 ;;
    esac
    output=$isolated_work/bin/${artifact##*/}
    source=/opt/$key
    if [[ -x $root$source/$artifact ]] && _nv_wrapper "$root$source/$artifact" "$output" "$driver"; then
        printf 'NVIDIA 격리 빌드 재사용 · %s\n' "$key" >&2
        return 0
    fi
    isolated_install_packages "${packages[@]}" || return
    work=$(_nv_chroot mktemp -d /opt/inspection-build.XXXXXXXX) || return
    _nv_chroot git init "$work" || return
    _nv_chroot env GIT_TERMINAL_PROMPT=0 git -C "$work" fetch --depth=1 "$url" "$revision" || return
    _nv_chroot git -C "$work" checkout --detach "$revision" || return
    # Driver stubs are link-time inputs only; never add them to the runtime search path.
    _nv_chroot env "PATH=$toolkit/bin:/usr/bin:/bin" "LIBRARY_PATH=$toolkit/targets/x86_64-linux/lib/stubs" \
        make -C "$work" -j4 "CUDA_HOME=$toolkit" "${build_flags[@]}" || return
    [[ -x $root$work/$artifact ]] || { _nv_error "$artifact 생성 실패"; return 1; }
    if [[ -e $root$source ]]; then _nv_chroot mv -T "$source" "$work.previous" || return; fi
    _nv_chroot mv -T "$work" "$source" || return
    _nv_wrapper "$root$source/$artifact" "$output" "$driver"
}

_nv_prepare_gadget_burn() {
    local driver
    _nv_prepare_cuda || return
    driver=$(_nv_host_driver) || return
    _nv_build gadget-burn "$driver" || { _nv_error 'gadget-burn 빌드 또는 실행 환경 확인 실패'; return 1; }
    gadget_dir=$isolated_work/bin
}

_nv_prepare_nccl_tests() {
    local driver
    _nv_prepare_nccl || return
    driver=$(_nv_host_driver) || return
    _nv_build nccl-tests "$driver" || { _nv_error 'nccl-tests 빌드 또는 실행 환경 확인 실패'; return 1; }
    nccl=$isolated_work/bin/all_reduce_perf
}

# Hold the same writer lease across repo changes, package selection and publication.
ensure_isolated_cuda() { isolated_with_exclusive _nv_prepare_cuda "$@"; }
ensure_isolated_nccl() { isolated_with_exclusive _nv_prepare_nccl "$@"; }
ensure_isolated_gadget_burn() { isolated_with_exclusive _nv_prepare_gadget_burn; }
ensure_isolated_nccl_tests() { isolated_with_exclusive _nv_prepare_nccl_tests; }
