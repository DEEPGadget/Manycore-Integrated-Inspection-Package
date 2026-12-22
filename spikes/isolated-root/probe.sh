#!/usr/bin/env bash
set -euo pipefail

# Runs on LDAP, never mounts host paths or real device nodes.
check_root() {
    set -euo pipefail
    snapshot() {
        if command -v dpkg-query >/dev/null; then
            dpkg-query -W -f='${binary:Package}\t${Version}\n' | sort
        else
            rpm -qa --qf '%{NAME}\t%{VERSION}-%{RELEASE}.%{ARCH}\n' | sort
        fi
    }
    work=$(mktemp -d /tmp/inspection-root-probe.XXXXXXXX)
    trap 'rm -rf -- "$work"' EXIT
    root=$work/root
    mkdir "$root"
    snapshot > "$work/before"
    config_snapshot() {
        find /etc/apt /etc/dnf /etc/yum.repos.d -type f -exec sha256sum {} + 2>/dev/null | sort || :
    }
    config_snapshot > "$work/config-before"
    for tool in jq fio nvme stress-ng; do
        if command -v "$tool" >/dev/null; then printf 'Unexpected outer tool: %s\n' "$tool" >&2; exit 1; fi
    done
    if [[ $1 == ubuntu ]]; then
        # A minimal OCI root archive is a test fixture, not a production bootstrap.
        tar -xpf - -C "$root"
        mkdir -p "$root/dev"
        rm -f -- "$root/dev/null" "$root/dev/zero" "$root/dev/random" "$root/dev/urandom"
        mknod -m 666 "$root/dev/null" c 1 3
        mknod -m 666 "$root/dev/zero" c 1 5
        mknod -m 666 "$root/dev/random" c 1 8
        mknod -m 666 "$root/dev/urandom" c 1 9
        rm -f -- "$root/etc/resolv.conf"
        cp /etc/resolv.conf "$root/etc/resolv.conf"
        printf '#!/bin/sh\nexit 101\n' > "$root/usr/sbin/policy-rc.d"
        chmod +x "$root/usr/sbin/policy-rc.d"
        chroot "$root" apt-get -o APT::Update::Error-Mode=any -qq update
        DEBIAN_FRONTEND=noninteractive chroot "$root" apt-get -y -qq --no-install-recommends install jq fio nvme-cli stress-ng smartmontools pciutils ipmitool ethtool dmidecode lm-sensors > "$work/install.log" 2>&1 || { tail -70 "$work/install.log"; exit 1; }
    else
        # DNF downloads metadata and packages to test-container scratch, not to LDAP.
        dnf -y -q --installroot="$root" --releasever=9 --setopt=install_weak_deps=False install bash coreutils jq fio nvme-cli stress-ng smartmontools pciutils ipmitool ethtool dmidecode lm_sensors > "$work/install.log" 2>&1 || { tail -70 "$work/install.log"; exit 1; }
    fi
    printf '{"isolated":true}\n' | chroot "$root" /usr/bin/jq -e '.isolated'
    chroot "$root" /usr/bin/fio --version
    chroot "$root" /usr/sbin/nvme version
    chroot "$root" /usr/bin/fio --name=isolated-file --filename=/tmp/isolated-fio --rw=write --ioengine=psync --size=1m --bs=4k --output-format=json > "$work/fio.json"
    chroot "$root" /usr/bin/jq -e '.jobs[0].error == 0 and .jobs[0].write.io_bytes == 1048576' < "$work/fio.json"
    chroot "$root" /usr/sbin/smartctl --version | sed -n '1p'
    chroot "$root" /usr/bin/stress-ng --version
    snapshot > "$work/after"
    config_snapshot > "$work/config-after"
    [[ $(< "$work/before") == "$(< "$work/after")" ]]
    [[ $(< "$work/config-before") == "$(< "$work/config-after")" ]]
    for tool in jq fio nvme stress-ng; do ! command -v "$tool" >/dev/null || exit 1; done
    printf 'PASS: outer packages and repository config unchanged\n'
    target=$work
    cd /
    rm -rf -- "$work"
    trap - EXIT
    test ! -e "$target"
    printf 'PASS: run directory removed; results remained outside target root until verification\n'
}

image=$1
mode=$2
exported=$(declare -f check_root)
printf 'TEST_IMAGE=%s\n' "$image"
if [[ $mode == ubuntu ]]; then
    seed=$(docker create "$image")
    trap 'docker rm "$seed" >/dev/null' EXIT
    docker export "$seed" | docker run --rm -i "$image" bash -c "$exported; check_root ubuntu"
else
    docker run --rm "$image" bash -c "$exported; check_root rocky"
fi
