#!/usr/bin/env bash
# Installs tools into a disposable filesystem, never the host package database.
isolated_ubuntu_root() {
    local root=$1 version=$2 image digest url archive="$isolated_work/ubuntu-base.tar.gz"
    shift 2
    case "$version" in
        22.04) image=22.04.5; digest=242cd8898b33ea806ef5f13b1076ed7c76f9f989d18384452f7166692438ff1a ;;
        24.04) image=24.04.5; digest=e77b6f10c2590cef872b33ee9f635a0e3fd1f57fb074c0e52b5c7f56147a0c86 ;;
        26.04) image=26.04.1; digest=a496a960472ce474a59590b8987d3a1135d3cbef1991f3b1abe8cacfea8bf85a ;;
        *) return 2 ;;
    esac
    url="https://cdimage.ubuntu.com/ubuntu-base/releases/$version/release/ubuntu-base-$image-base-amd64.tar.gz"
    if command -v curl >/dev/null; then
        curl --fail --silent --show-error --location --proto '=https' --max-time 180 --output "$archive" "$url" || return
    elif command -v wget >/dev/null; then
        wget -q --https-only --timeout=30 --tries=2 -O "$archive" "$url" || return
    else
        printf '격리 루트 다운로드에 curl 또는 wget이 필요합니다.\n' >&2
        return 2
    fi
    printf '%s  %s\n' "$digest" "$archive" | sha256sum -c - || return
    tar -xzf "$archive" -C "$root" || return
    rm -f -- "$archive" "$root/etc/resolv.conf" || return
    # apt downloads as _apt inside the chroot; do not inherit the inspection umask.
    install -m 644 -- /etc/resolv.conf "$root/etc/resolv.conf" || return
    mkdir -p -- "$root/dev" || return
    local name minor
    for name in null zero random urandom; do
        case "$name" in null) minor=3 ;; zero) minor=5 ;; random) minor=8 ;; urandom) minor=9 ;; esac
        [[ -c $root/dev/$name ]] || mknod -m 666 "$root/dev/$name" c 1 "$minor" || return
    done
    printf '#!/bin/sh\nexit 101\n' > "$root/usr/sbin/policy-rc.d" || return
    chmod 755 -- "$root/usr/sbin/policy-rc.d" || return
    chroot "$root" apt-get -o APT::Update::Error-Mode=any -qq update || return
    DEBIAN_FRONTEND=noninteractive chroot "$root" apt-get install -y -qq --no-install-recommends "$@"
}

prepare_isolated_tools() {
    local profile=$1 parent="$script_dir/.tmp" base root loader libpaths name dir tool found platform version
    local -a packages=(jq nvme-cli smartmontools pciutils usbutils dmidecode ipmitool ethtool lshw sysstat)
    read -r platform version < <(
        . /etc/os-release
        printf '%s %s\n' "$ID" "$VERSION_ID"
    ) || return
    [[ $(uname -m) == x86_64 ]] || { printf '격리 설치는 현재 x86_64만 지원합니다.\n' >&2; return 2; }
    [[ ! -L $parent ]] && mkdir -p -- "$parent" || return
    base="$parent/isolated-root"
    [[ ! -L $base ]] && mkdir -m 755 -p -- "$base" && check_root_path "$base" || {
        printf '관리자 소유 격리 경로를 확인하세요: %s\n' "$base" >&2
        return 2
    }
    isolated_work=$(mktemp -d -- "$base/run.XXXXXXXX") || return
    chmod 755 -- "$isolated_work" || return
    root="$isolated_work/root"
    mkdir -m 755 -- "$root" "$isolated_work/bin" || return
    printf '검수 패키지 격리 설치 · %s\n' "$root" >&2
    case "$profile" in full|no-disk|cpu-only) packages+=(stress-ng) ;; esac
    if [[ $profile == full && -z $fio_bin ]]; then packages+=(fio); fi
    case "$platform:$version" in
        ubuntu:22.04|ubuntu:24.04|ubuntu:26.04)
            isolated_ubuntu_root "$root" "$version" "${packages[@]}" lm-sensors || return
            loader="$root/usr/lib/x86_64-linux-gnu/ld-linux-x86-64.so.2"
            libpaths="$root/usr/lib/x86_64-linux-gnu:$root/lib/x86_64-linux-gnu:$root/usr/lib/x86_64-linux-gnu/ceph"
            ;;
        rocky:9|rocky:9.*)
            dnf -y -q --noplugins --installroot="$root" --releasever=9 \
                --disablerepo='*' --enablerepo=baseos --enablerepo=appstream \
                --setopt=gpgcheck=1 --setopt=install_weak_deps=False install \
                bash coreutils "${packages[@]}" lm_sensors || return
            loader="$root/usr/lib64/ld-linux-x86-64.so.2"
            libpaths="$root/usr/lib64:$root/lib64"
            ;;
        *) printf '격리 설치를 지원하지 않는 OS: %s %s\n' "$platform" "$version" >&2; return 2 ;;
    esac
    [[ -x $loader && $(realpath -e -- "$loader") == "$root/"* ]] || return 2
    # Run distro tools with their own libraries without replacing host paths or device nodes.
    # They still see host files and devices; this is package isolation, not a sandbox.
    for name in jq fio nvme stress-ng smartctl lspci lsusb dmidecode ipmitool ethtool lshw sar iostat sensors; do
        found=
        for dir in usr/bin usr/sbin; do
            tool="$root/$dir/$name"
            if [[ -x $tool && $(realpath -e -- "$tool") == "$root/"* ]]; then found=1; break; fi
        done
        [[ $found ]] || continue
        printf '#!/bin/bash\nexec /usr/bin/env -u LD_PRELOAD -u LD_AUDIT -u LD_LIBRARY_PATH %q --library-path %q %q "$@"\n' \
            "$loader" "$libpaths" "$tool" > "$isolated_work/bin/$name" || return
        chmod 755 -- "$isolated_work/bin/$name" || return
    done
    local -a required=(jq nvme sensors)
    case "$profile" in full|no-disk|cpu-only) required+=(stress-ng) ;; esac
    if [[ $profile == full && -z $fio_bin ]]; then required+=(fio); fi
    for name in "${required[@]}"; do
        [[ -x $isolated_work/bin/$name ]] || { printf '격리 실행 파일 누락: %s\n' "$name" >&2; return 2; }
    done
    "$isolated_work/bin/jq" -en '1 == 1' >/dev/null || return
    "$isolated_work/bin/nvme" version >/dev/null || return
    "$isolated_work/bin/sensors" -v >/dev/null || return
    if [[ -x $isolated_work/bin/fio ]]; then "$isolated_work/bin/fio" --version >/dev/null || return; fi
    if [[ -x $isolated_work/bin/stress-ng ]]; then "$isolated_work/bin/stress-ng" --version >/dev/null || return; fi
    export PATH="$isolated_work/bin:$PATH"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    exec bash "$(dirname -- "${BASH_SOURCE[0]}")/../run-inspection.sh" prepare-tools "$@"
fi
