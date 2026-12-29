#!/usr/bin/env bash
# Installs tools into a persistent platform-specific filesystem, never the host package database.
isolated_ubuntu_archive() (
    local cache=$1 name=$2 digest=$3 url=$4 archive actual temporary= lock
    [[ ! -L $cache ]] && mkdir -m 700 -p -- "$cache" && isolated_safe "$cache" || {
        printf '관리자 소유의 격리 설치 캐시를 확인하세요: %s\n' "$cache" >&2
        return 2
    }
    # Lock the directory itself; a partial download never becomes a cache entry.
    exec {lock}< "$cache" && flock -x "$lock" || return
    archive="$cache/$name"
    if [[ -e $archive || -L $archive ]]; then
        [[ -f $archive ]] && isolated_safe "$archive" || {
            printf '격리 설치 캐시 파일이 안전하지 않습니다: %s\n' "$archive" >&2
            return 2
        }
        actual=$(sha256sum < "$archive") || return
        if [[ ${actual%% *} == "$digest" ]]; then
            printf 'Ubuntu Base 캐시 재사용 · %s\n' "$name" >&2
            printf '%s\n' "$archive"
            return 0
        fi
        printf 'Ubuntu Base 캐시 체크섬 불일치 · 다시 다운로드: %s\n' "$name" >&2
    fi
    temporary=$(mktemp -- "$cache/.ubuntu-base.XXXXXXXX") || return
    trap 'rm -f -- "$temporary"' EXIT
    if command -v curl >/dev/null; then
        curl --fail --silent --show-error --location --proto '=https' --max-time 180 --output "$temporary" "$url" || return
    elif command -v wget >/dev/null; then
        wget -q --https-only --timeout=30 --tries=2 -O "$temporary" "$url" || return
    else
        printf '격리 루트 다운로드에 curl 또는 wget이 필요합니다.\n' >&2
        return 2
    fi
    actual=$(sha256sum < "$temporary") || return
    if [[ ${actual%% *} != "$digest" ]]; then
        printf '다운로드한 Ubuntu Base의 체크섬이 일치하지 않습니다: %s\n' "$name" >&2
        return 2
    fi
    mv -fT -- "$temporary" "$archive" || return
    printf 'Ubuntu Base 캐시 저장 · %s\n' "$name" >&2
    printf '%s\n' "$archive"
)

isolated_ubuntu_root() {
    local root=$1 version=$2 image digest name url archive
    case "$version" in
        22.04) image=22.04.5; digest=242cd8898b33ea806ef5f13b1076ed7c76f9f989d18384452f7166692438ff1a ;;
        24.04) image=24.04.5; digest=e77b6f10c2590cef872b33ee9f635a0e3fd1f57fb074c0e52b5c7f56147a0c86 ;;
        26.04) image=26.04.1; digest=a496a960472ce474a59590b8987d3a1135d3cbef1991f3b1abe8cacfea8bf85a ;;
        *) return 2 ;;
    esac
    name="ubuntu-base-$image-base-amd64.tar.gz"
    url="https://cdimage.ubuntu.com/ubuntu-base/releases/$version/release/$name"
    archive=$(isolated_ubuntu_archive "${isolated_work%/*}/cache" "$name" "$digest" "$url") || return
    tar -xzf "$archive" -C "$root" || return
    rm -f -- "$root/etc/resolv.conf" || return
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
}

# Never accept lock descriptors or a root location from the environment.
unset isolated_base_fd isolated_work_fd isolated_exclusive isolated_family isolated_version

isolated_safe() {
    local path=$1 mode
    [[ ! -L $path && -e $path && $(stat -c %u -- "$path") == 0 ]] || return 1
    mode=$(stat -c %a -- "$path") || return
    (( (8#$mode & 8#22) == 0 )) || return 1
    [[ -d $path || ( -f $path && $(stat -c %h -- "$path") == 1 ) ]]
}

isolated_unmounted() {
    local point rest seen=
    local IFS=' '
    while read -r _ _ _ _ point rest; do
        seen=1
        printf -v point '%b' "$point"
        if [[ $point == "$1" || $point == "$1/"* ]]; then
            printf '격리 경로에 마운트가 있습니다: %s\n' "$point" >&2
            return 2
        fi
    done < /proc/self/mountinfo || return 2
    [[ $seen ]]
}

isolated_dir() {
    local path=$1 action=$2
    if [[ ! -e $path && ! -L $path ]]; then
        [[ $action == install ]] || return 1
        mkdir -p -m 755 -- "$path" || return 2
    fi
    [[ -d $path ]] && isolated_safe "$path" || {
        printf '관리자 소유 격리 경로를 확인하세요: %s\n' "$path" >&2; return 2
    }
}

# The parent directory is never removed. Its shared lease protects even the
# non-atomic flock conversion on the environment directory from concurrent clean.
isolated_open() {
    local action=$1 id version arch family base="$script_dir/.tmp/isolated-root" work path rc
    local parent_fd work_fd mode=-s
    read -r id version arch family < <(platform_detect isolated) || return 2
    [[ $version =~ ^[0-9]+(\.[0-9]+)*$ && $id =~ ^[a-z]+$ && $arch == x86_64 ]] || return 2
    work="$base/$id-$version-$arch"
    if [[ -n ${isolated_work_fd:-} ]]; then
        [[ $action != clean && ${isolated_work:-} == "$work" ]] || return 2
        return 0
    fi
    # The checkout may belong to the operator invoking sudo. Only the managed
    # environment below it may supply executable wrappers and must be root-owned.
    [[ $script_dir == /* && $(realpath -e -- "$script_dir") == "$script_dir" && $script_dir != *:* ]] || return 2
    local owner=${SUDO_UID:-$EUID}
    [[ $owner =~ ^[0-9]+$ ]] || return 2
    for path in "$script_dir" "$script_dir/.tmp"; do
        if [[ ! -e $path && ! -L $path && $path != "$script_dir" ]]; then
            [[ $action == install ]] || return 1
            mkdir -m 755 -- "$path" || return 2
        fi
        [[ -d $path && ! -L $path ]] && { isolated_safe "$path" || check_result_path "$path" "$owner"; } || {
            printf '격리 환경 상위 디렉터리 소유권·권한 확인 필요: %s\n' "$path" >&2; return 2;
        }
    done
    if [[ $action == install || $action == clean ]]; then (( EUID == 0 )) || return 2; fi
    isolated_dir "$base" "$action" || return
    [[ $action != clean ]] || mode=-xn
    exec {parent_fd}< "$base" || return 2
    if ! flock "$mode" "$parent_fd"; then
        exec {parent_fd}<&-
        printf '격리 환경 사용 중: %s\n' "$work" >&2; return 2
    fi
    rc=0
    isolated_unmounted "$base" && isolated_dir "$work" "$action" || rc=$?
    if (( !rc )); then
        exec {work_fd}< "$work" && flock "$mode" "$work_fd" || rc=2
    fi
    if (( !rc )); then
        for path in "$work/root" "$work/bin"; do
            if [[ -e $path || -L $path ]]; then isolated_dir "$path" existing || rc=2; fi
        done
    fi
    if (( rc )); then
        if [[ -n ${work_fd:-} ]]; then exec {work_fd}<&-; fi
        exec {parent_fd}<&-
        return "$rc"
    fi
    isolated_work=$work isolated_family=$family isolated_version=$version
    isolated_base_fd=$parent_fd isolated_work_fd=$work_fd
}

isolated_clean() (
    local rc
    isolated_open clean || { rc=$?; if (( rc == 1 )); then printf '격리 환경 없음\n'; return 0; fi; return "$rc"; }
    rm -rf --one-file-system -- "$isolated_work" || return
    printf '격리 환경 삭제 · %s\n' "$isolated_work"
)

# Use in the foreground owning shell only, before starting any load children.
# Nested dependency installs inherit the writer lock. Never mutate under readers.
isolated_with_exclusive() {
    local rc=0
    [[ -n ${isolated_work_fd:-} && $EUID == 0 ]] || return 2
    if [[ ${isolated_exclusive:-} == 1 ]]; then "$@"; return; fi
    local isolated_exclusive=1
    if flock -xn "$isolated_work_fd"; then
        isolated_unmounted "$isolated_work" && "$@" || rc=$?
    else
        printf '격리 환경 사용 중 · 변경 불가: %s\n' "$isolated_work" >&2
        rc=2
    fi
    flock -s "$isolated_work_fd" || return 2
    return "$rc"
}

isolated_base_marker() {
    local marker=$isolated_work/root/.base-ready
    [[ -d $marker ]] && isolated_safe "$marker"
}

isolated_base_ready() {
    local root=$isolated_work/root
    case $isolated_family in
        apt) isolated_base_marker &&
            chroot "$root" dpkg-query --version >/dev/null && chroot "$root" apt-get --version >/dev/null ;;
        dnf) isolated_package_version bash >/dev/null && isolated_package_version coreutils >/dev/null ;;
        *) return 1 ;;
    esac
}

# Readers must keep the shared lease and never use a half-installed root.
isolated_cache_idle() {
    [[ -n ${isolated_work_fd:-} && -n ${isolated_work:-} && -d $isolated_work/root &&
        ! -e $isolated_work/pending && ! -L $isolated_work/pending ]]
}

isolated_cache_available() {
    isolated_cache_idle && isolated_base_ready
}

# Resolve one query tool without adding the rest of the environment to PATH.
isolated_query_tool() {
    local pkg
    case $1 in jq) pkg=jq ;; lspci) pkg=pciutils ;; *) return 2 ;; esac
    if (( EUID == 0 )); then
        isolated_ready "$pkg" >/dev/null || return 1
    else
        # Unprivileged readers cannot chroot to query APT. DNF has no base marker.
        isolated_cache_idle || return 1
        case $isolated_family in
            apt) isolated_base_marker || return 1 ;;
            dnf) isolated_base_ready || return 1 ;;
            *) return 1 ;;
        esac
        isolated_probe_tool "$1" >/dev/null || return 1
    fi
    hash -p "$isolated_work/bin/$1" "$1"
}

isolated_activate() {
    isolated_cache_available && [[ -d $isolated_work/bin ]] || return 2
    if [[ ${PATH%%:*} != "$isolated_work/bin" ]]; then export PATH="$isolated_work/bin:$PATH"; fi
    export MANYCORE_ISOLATED_PACKAGES=1
}

isolated_package_version() {
    local pkg=$1 value root="$isolated_work/root"
    case $isolated_family in
        apt)
            value=$(chroot "$root" dpkg-query -W -f='${db:Status-Status} ${Version}' "$pkg" 2>/dev/null) || return 1
            [[ $value == 'installed '* ]] || return 1
            value=${value#installed } ;;
        dnf) value=$(rpm --root "$root" -q --qf '%{VERSION}-%{RELEASE}' "$pkg" 2>/dev/null) || return 1 ;;
        *) return 2 ;;
    esac
    [[ -n $value ]] || return 1
    printf '%s\n' "$value"
}

isolated_dnf() {
    dnf -y -q --noplugins --installroot="$isolated_work/root" --releasever=9 \
        --disablerepo='*' --enablerepo=baseos --enablerepo=appstream \
        --setopt=gpgcheck=1 --setopt=install_weak_deps=False "$@"
}

# Only a writer may recover an interrupted package transaction.
isolated_recover_pending() {
    local root=$isolated_work/root pending=$isolated_work/pending
    local -x DEBIAN_FRONTEND=noninteractive
    if [[ -e $pending || -L $pending ]]; then
        isolated_dir "$pending" existing || return 2
        if [[ $isolated_family == apt ]]; then
            chroot "$root" dpkg --configure -a ||
                chroot "$root" apt-get -f install --no-remove -y -qq --no-install-recommends || return
        fi
        rmdir -- "$pending" || return
    fi
}

isolated_packages_write() (
    local root="$isolated_work/root" pending="$isolated_work/pending" pkg operation=$1
    local -a missing=() flags=()
    shift
    umask 022
    export DEBIAN_FRONTEND=noninteractive
    isolated_recover_pending || return
    for pkg in "$@"; do
        if [[ $operation == reinstall ]] || ! isolated_package_version "$pkg" >/dev/null; then
            # Ubuntu 26.04: uuid-runtime accepts standalone sysusers. The full
            # systemd postinst needs /proc, which we do not expose in this root.
            if [[ $isolated_family == apt && $isolated_version == 26.04 && $pkg == nvme-cli && $operation == install ]] &&
                ! isolated_package_version systemd >/dev/null; then
                missing+=(systemd-standalone-sysusers)
                flags+=(--no-remove)
            fi
            missing+=("$pkg")
        fi
    done
    if (( ${#missing[@]} )); then
        isolated_dir "$pending" install || return
        printf '격리 패키지 %s · %s\n' "$operation" "${missing[*]}" >&2
        case $isolated_family in
            apt)
                isolated_dir "$root/etc" existing || return 2
                rm -f -- "$root/etc/resolv.conf" && install -m 644 -- /etc/resolv.conf "$root/etc/resolv.conf" || return
                chroot "$root" apt-get -o APT::Update::Error-Mode=any -qq update || return
                if [[ $operation == reinstall ]]; then flags+=(--reinstall); fi
                chroot "$root" apt-get install -y -qq --no-install-recommends "${flags[@]}" "${missing[@]}" || return ;;
            dnf) isolated_dnf "$operation" "${missing[@]}" || return ;;
            *) return 2 ;;
        esac
        for pkg in "${missing[@]}"; do isolated_package_version "$pkg" >/dev/null || return 2; done
    fi
    if [[ -d $pending ]]; then rmdir -- "$pending" || return; fi
)

isolated_install_packages() {
    local pkg
    [[ -n ${isolated_work_fd:-} && $# -gt 0 ]] || return 2
    for pkg in "$@"; do [[ $pkg =~ ^[a-zA-Z0-9][a-zA-Z0-9.+_-]*$ ]] || return 2; done
    if [[ ! -e $isolated_work/pending && ! -L $isolated_work/pending ]]; then
        for pkg in "$@"; do
            isolated_package_version "$pkg" >/dev/null || { isolated_with_exclusive isolated_packages_write install "$@"; return; }
        done
        return 0
    fi
    isolated_with_exclusive isolated_packages_write install "$@"
}

# Earlier 26.04 installs pulled in a full systemd for nvme-cli. Repeating
# dpkg --configure cannot finish that postinst in a mount-free root.
isolated_stalled_nvme_install() {
    local root=$isolated_work/root
    [[ $isolated_version == 26.04 && -d $isolated_work/pending ]] || return 1
    isolated_dir "$isolated_work/pending" existing || return 1
    [[ $(chroot "$root" dpkg-query -W -f='${db:Status-Status}' systemd 2>/dev/null) == half-configured &&
       $(chroot "$root" dpkg-query -W -f='${db:Status-Status}' nvme-cli 2>/dev/null) == unpacked ]]
}

isolated_bootstrap() (
    local root="$isolated_work/root" previous
    umask 022
    isolated_dir "$isolated_work/bin" install || return
    if [[ $isolated_family == dnf ]]; then
        isolated_dir "$root" install || return
        isolated_install_packages bash coreutils
        return
    fi
    if [[ -d $root ]]; then
        if isolated_base_ready && ! isolated_stalled_nvme_install; then
            isolated_recover_pending
            return
        fi
        # Preserve the incomplete tree with its wrappers; never reuse stale tools.
        previous=$(mktemp -d -- "$isolated_work/incomplete.XXXXXXXX") || return
        mv -T -- "$isolated_work/bin" "$previous/bin" || return
        mv -T -- "$root" "$previous/root" || return
        isolated_dir "$isolated_work/bin" install || return
        printf '미완성 격리 루트 보존 · %s\n' "$previous" >&2
    fi
    mkdir -m 755 -- "$root" || return
    isolated_ubuntu_root "$root" "$isolated_version" || return
    mkdir -- "$root/.base-ready" || return
    isolated_recover_pending
)

isolated_package_tools() {
    case $1 in
        nvme-cli) printf 'nvme' ;; smartmontools) printf 'smartctl' ;;
        pciutils) printf 'lspci' ;; usbutils) printf 'lsusb' ;;
        sysstat) printf 'sar iostat' ;; lm-sensors|lm_sensors) printf 'sensors' ;;
        *) printf '%s' "$1" ;;
    esac
}

isolated_wrapper() {
    local name=$1 root="$isolated_work/root" loader libpaths dir tool
    case $isolated_family in
        apt)
            loader="$root/usr/lib/x86_64-linux-gnu/ld-linux-x86-64.so.2"
            libpaths="$root/usr/lib/x86_64-linux-gnu:$root/lib/x86_64-linux-gnu:$root/usr/lib/x86_64-linux-gnu/ceph" ;;
        dnf)
            loader="$root/usr/lib64/ld-linux-x86-64.so.2"
            libpaths="$root/usr/lib64:$root/lib64" ;;
        *) return 2 ;;
    esac
    [[ -x $loader && $(realpath -e -- "$loader") == "$root/"* ]] || return 2
    for dir in usr/bin usr/sbin; do
        tool="$root/$dir/$name"
        # Debian's absolute /etc/alternatives/sar points outside when resolved on the host.
        if [[ $name == sar && $isolated_family == apt && -x $tool.sysstat ]]; then tool+=.sysstat; fi
        if [[ -x $tool && $(realpath -e -- "$tool") == "$root/"* ]]; then
            printf '#!/bin/bash\nexec /usr/bin/env -u LD_PRELOAD -u LD_AUDIT -u LD_LIBRARY_PATH %q --library-path %q %q "$@"\n' \
                "$loader" "$libpaths" "$tool"
            return
        fi
    done
    return 2
}

isolated_probe_tool() {
    local name=$1 tool="$isolated_work/bin/$1" flag=--version value expected
    [[ -f $tool && -x $tool ]] && isolated_safe "$tool" || return 1
    expected=$(isolated_wrapper "$name") || return 1
    [[ $(<"$tool") == "$expected" ]] || return 1
    case $name in
        nvme) flag=version ;; sensors) flag=-v ;; lshw) flag=-version ;;
        ipmitool|sar|iostat|lsusb) flag=-V ;;
        jq) "$tool" -en '1 == 1' >/dev/null || return 1 ;;
    esac
    value=$("$tool" "$flag" 2>&1) || return 1
    # Ubuntu's lshw can exit 0 with a blank version; package metadata is authoritative.
    if [[ $name == lshw && -z $value ]]; then value=$(isolated_package_version lshw) || return 1; fi
    [[ -n $value ]] || return 1
    printf 'tool %s %s\n' "$name" "${value%%$'\n'*}"
}

isolated_ready() {
    local pkg version name rc=0
    isolated_cache_available && [[ -d $isolated_work/bin ]] || return 1
    for pkg in "$@"; do
        if version=$(isolated_package_version "$pkg"); then
            printf 'package %s %s\n' "$pkg" "$version"
        else
            printf 'package %s missing\n' "$pkg"; rc=1
        fi
        for name in $(isolated_package_tools "$pkg"); do
            isolated_probe_tool "$name" || { printf 'tool %s unavailable\n' "$name"; rc=1; }
        done
    done
    return "$rc"
}

isolated_refresh() {
    local pkg name tmp bin="$isolated_work/bin" attempt
    isolated_bootstrap || return
    isolated_install_packages "$@" || return
    for pkg in "$@"; do
        for name in $(isolated_package_tools "$pkg"); do
            if [[ -e $bin/$name || -L $bin/$name ]]; then
                [[ -f $bin/$name ]] && isolated_safe "$bin/$name" || return 2
            fi
            for attempt in 1 2; do
                tmp=$(mktemp -- "$bin/.$name.XXXXXXXX") || return
                if isolated_wrapper "$name" > "$tmp" && chmod 755 -- "$tmp" && mv -fT -- "$tmp" "$bin/$name" &&
                    isolated_probe_tool "$name" >/dev/null; then break; fi
                rm -f -- "$tmp" || return
                if (( attempt == 2 )); then printf '격리 도구 실행 실패: %s\n' "$name" >&2; return 2; fi
                isolated_packages_write reinstall "$pkg" || return
            done
        done
    done
}

# Populate the caller's local packages array for both lookup and repair.
isolated_profile_packages() {
    local tools
    tools=$(platform_inspection_packages "$isolated_family" "$1" "${fio_bin:-}") || return
    mapfile -t packages <<< "$tools"
    packages+=(jq)
}

prepare_isolated_tools() {
    local -a packages
    isolated_profile_packages "$1" || return
    if isolated_ready "${packages[@]}" >/dev/null; then
        printf '격리 도구 재사용 · %s\n' "$isolated_work/root" >&2
        return 0
    fi
    printf '격리 도구 준비 · %s\n' "$isolated_work/root" >&2
    isolated_with_exclusive isolated_refresh "${packages[@]}"
}

isolated_status() (
    local tools rc
    local -a packages
    platform_inspection_packages apt "$1" >/dev/null || return 2
    isolated_open status || { rc=$?; if (( rc == 1 )); then printf '격리 환경 없음\n'; fi; return "$rc"; }
    printf 'root %s\n' "$isolated_work/root"
    tools=$(platform_inspection_packages "$isolated_family" "$1") || return
    mapfile -t packages <<< "$tools"
    packages+=(jq)
    # Include tools added by earlier profiles without requiring a full install.
    if [[ $1 != full && -x $isolated_work/bin/fio ]]; then packages+=(fio); fi
    if [[ ( $1 == off || $1 == gpu-only ) && -x $isolated_work/bin/stress-ng ]]; then packages+=(stress-ng); fi
    if isolated_ready "${packages[@]}"; then printf 'ready (%s)\n' "$1"; else printf 'incomplete (%s)\n' "$1"; return 1; fi
)

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    exec bash "$(dirname -- "${BASH_SOURCE[0]}")/../run-inspection.sh" platform install "$@"
fi
