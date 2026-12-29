#!/usr/bin/env bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/../inspection-lib/execution-log.sh"
run_with_execution_log "${BASH_SOURCE[0]}" "$@"
export LC_ALL=C
source "$(dirname -- "${BASH_SOURCE[0]}")/../inspection-lib/version-menu.sh"

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
usage() {
    printf 'Usage: sudo bash install-nvidia.sh [--non-interactive] [DRIVER_VERSION[-VARIANT]] [CUDA_MAJOR.MINOR[.PATCH]]\n'
    printf '       sudo bash install-nvidia.sh [--non-interactive] [--driver-version VERSION] [--cuda-version VERSION]\n'
    printf '       sudo bash install-nvidia.sh --uninstall\n'
    printf 'Example: --driver-version 580 --cuda-version 13.0 selects the newest versions in those series.\n'
    printf 'Run without arguments in a terminal to install or remove the NVIDIA driver and CUDA Toolkit.\n'
    printf 'Use --non-interactive to install without menus or package configuration prompts.\n'
    printf 'Use --no-cuda to install only the driver (no CUDA Toolkit, no NCCL), or --no-nccl to skip NCCL.\n'
    printf 'Supported: Ubuntu 22.04/24.04/26.04, Linux Mint 21.x, Rocky Linux 9 and RHEL 9 (x86_64).\n'
    printf 'Non-interactive defaults: newest NVIDIA Open driver and CUDA Toolkit, plus CUDA-matched NCCL.\n'
    printf 'Use latest in either position to select that version automatically.\n'
    printf 'On Ubuntu and Linux Mint, enables the NVIDIA CUDA repository if CUDA packages are missing.\n'
    printf 'Examples: 595 13.2, 580-dkms 12.9 (Rocky/RHEL only).\n'
    printf 'Exact versions: 580.196.07-open 13.0.3. Use -dkms for the proprietary driver on Rocky/RHEL.\n'
    printf 'Ubuntu Canonical driver examples: 580-server-open 13.0, 535-server 12.8.\n'
}
parse_cli() {
    local option
    local -a positional=()
    non_interactive=0 uninstall=0 requested_driver= requested_cuda= show_install_menu=0
    install_cuda=1 install_nccl=1
    while (( $# )); do
        case "$1" in
            -h|--help) usage; exit 0 ;;
            --non-interactive) non_interactive=1 ;;
            --uninstall) uninstall=1 ;;
            --no-cuda) install_cuda=0; install_nccl=0 ;;
            --no-nccl) install_nccl=0 ;;
            --driver-version|--cuda-version)
                option=$1
                [[ -n ${2:-} && $2 != -* ]] || die "$option requires a version."
                if [[ $option == --driver-version ]]; then
                    [[ -z $requested_driver ]] || die "$option was supplied more than once."
                    requested_driver=$2
                else
                    [[ -z $requested_cuda ]] || die "$option was supplied more than once."
                    requested_cuda=$2
                fi
                shift
                ;;
            -*) die "Unknown option: $1" ;;
            *) positional+=("$1") ;;
        esac
        shift
    done
    (( ${#positional[@]}<=2 )) || die 'Expected at most a driver version and a CUDA version.'
    if (( ${#positional[@]} )); then
        [[ -z $requested_driver && -z $requested_cuda ]] ||
            die 'Use either positional versions or the version options.'
        requested_driver=${positional[0]}
        requested_cuda=${positional[1]:-}
    fi
    if (( uninstall )); then
        (( ! non_interactive )) || die '--non-interactive applies only to installation.'
        [[ -z $requested_driver && -z $requested_cuda ]] || die 'Use --uninstall without version arguments.'
    elif (( ! non_interactive )) && [[ -z $requested_driver && -z $requested_cuda ]]; then
        show_install_menu=1
    fi
    if (( ! install_cuda )); then
        (( ! uninstall )) || die '--no-cuda applies only to installation.'
        [[ -z $requested_cuda || $requested_cuda == latest ]] || die '--no-cuda cannot be combined with a CUDA version.'
        requested_cuda=
        show_install_menu=0
    fi
    requested_driver=${requested_driver:-latest}
    if (( install_cuda )); then requested_cuda=${requested_cuda:-latest}; fi
}

parse_cli "$@"
(( EUID == 0 )) || die 'Run with sudo.'
. /etc/os-release
[[ $(uname -m) == x86_64 ]] || die 'Requires x86_64.'

case "${ID:-}:${VERSION_ID:-}" in
    ubuntu:22.04|ubuntu:24.04|ubuntu:26.04|linuxmint:21|linuxmint:21.*)
        installer=install_ubuntu
        variants=(open server-open server)
        ;;
    rocky:9|rocky:9.*|rhel:9|rhel:9.*) installer=install_el9; variants=(open dkms) ;;
    *) die "Unsupported operating system: ${ID:-unknown} ${VERSION_ID:-unknown}." ;;
esac

if [[ $ID == rhel ]]; then
    dnf() { command dnf --disableplugin=subscription-manager "$@"; }
fi

driver_number_pattern='([0-9]{3})(\.[0-9]+\.[0-9]+)?'
cuda_pattern='^([0-9]+\.[0-9]+)(\.[0-9]+)?$'
apt_indexes_ready=0

available_driver_versions() {
    local variant=$1 include_inactive=${2:-0} names streams
    local -a packages=() branch_packages=()
    if [[ $installer == install_ubuntu ]]; then
        if [[ $variant == open ]]; then packages=(nvidia-open nvidia-driver-open); fi
        names=$(apt-cache pkgnames nvidia-driver- | awk -v variant="$variant" '
            $0 ~ ("^nvidia-driver-[0-9]+-" variant "$") ||
            (variant == "open" && $0 ~ /^nvidia-driver-[0-9]+-server-open$/)') || return
        if [[ -n $names ]]; then
            mapfile -t branch_packages <<< "$names"
            packages+=("${branch_packages[@]}")
        fi
        (( ${#packages[@]} )) || return 0
        apt_repo_versions "${packages[@]}" | awk -v variant="$variant" '
            $3 ~ /^[0-9][0-9][0-9]\.[0-9]+\.[0-9]+$/ {
                split($3, parts, ".")
                branch = parts[1]
                if ($1 == "nvidia-open") meta[$3] = 1
                if ($1 == "nvidia-driver-open" || $1 == "nvidia-driver-" branch "-" variant ||
                    (variant == "open" && $1 == "nvidia-driver-" branch "-server-open"))
                    driver[$3] = 1
            }
            END { for (version in driver) if (variant != "open" || version in meta) print version }'
    else
        streams=$(dnf -q module list nvidia-driver | awk '
            $1 == "nvidia-driver" && $2 ~ /^[0-9]+-(open|dkms)$/ {
                print $2
                if (/\[e\]/) active = $2
            }
            END { if (active) print "active", active }') || return
        packages=(nvidia-open)
        if [[ $variant == dkms ]]; then packages=(nvidia-driver-cuda kmod-nvidia-latest-dkms); fi
        dnf -q repoquery --disable-modular-filtering --available --qf '%{name} %{version}' "${packages[@]}" |
            awk -v streams="$streams" -v variant="$variant" -v include_inactive="$include_inactive" '
                BEGIN {
                    n = split(streams, lines, "\n")
                    for (i = 1; i <= n; i++) {
                        if (sub(/^active /, "", lines[i])) active = lines[i]
                        else available[lines[i]] = 1
                    }
                }
                $2 ~ /^[0-9][0-9][0-9]\.[0-9]+\.[0-9]+$/ {
                    split($2, parts, ".")
                    stream = parts[1] "-" variant
                    if (!(stream in available) || (!include_inactive && active && active != stream)) next
                    if ($1 == "nvidia-open" || $1 == "nvidia-driver-cuda") driver[$2] = 1
                    if ($1 == "kmod-nvidia-latest-dkms") kmod[$2] = 1
                }
                END { for (version in driver) if (variant == "open" || version in kmod) print version }'
    fi
}

available_cuda_versions() {
    local names
    local -a packages
    if [[ $installer == install_ubuntu ]]; then
        names=$(apt-cache pkgnames cuda-toolkit- | awk '/^cuda-toolkit-[0-9]+-[0-9]+$/') || return
        [[ -n $names ]] || return 0
        mapfile -t packages <<< "$names"
        apt_repo_versions "${packages[@]}" | awk '{print $1, $3}'
    else
        dnf -q repoquery --available --qf '%{name} %{version}' 'cuda-toolkit-*'
    fi
}

cuda_version_candidates() {
    available_cuda_versions | awk '
        $2 ~ /^[0-9]+\.[0-9]+\.[0-9]+$/ {
            split($2, parts, ".")
            if ($1 == "cuda-toolkit-" parts[1] "-" parts[2]) print $2
        }' | sort -Vru
}

refresh_ubuntu_repositories() {
    local distro keyring packages
    if (( apt_indexes_ready )); then return 0; fi
    apt-get -o APT::Update::Error-Mode=any update >&2 || die 'Could not refresh the APT package indexes.'
    if (( install_cuda )); then
        packages=$(cuda_version_candidates) || die 'Could not query CUDA Toolkit versions.'
    elif [[ $requested_driver == *-server* ]]; then
        # Canonical server drivers do not need the NVIDIA repository.
        apt_indexes_ready=1
        return 0
    else
        packages=$(available_driver_versions open 1) || die 'Could not query NVIDIA Open drivers.'
    fi
    if [[ -z $packages ]]; then
        if [[ $ID == linuxmint ]]; then distro=ubuntu2204; else distro=ubuntu${VERSION_ID/./}; fi
        keyring=$(mktemp --suffix=.deb) || die 'Could not allocate the CUDA keyring package.'
        printf 'Enabling the NVIDIA CUDA repository for %s.\n' "$distro" >&2
        if ! curl --fail --location --silent --show-error --retry 3 --max-time 120 \
            "https://developer.download.nvidia.com/compute/cuda/repos/$distro/x86_64/cuda-keyring_1.1-1_all.deb" \
            --output "$keyring" || ! dpkg -i "$keyring" >&2; then
            rm -f -- "$keyring"
            die 'Could not install the NVIDIA CUDA repository keyring.'
        fi
        rm -f -- "$keyring"
        apt-get -o APT::Update::Error-Mode=any update >&2 || die 'Could not refresh the NVIDIA CUDA index.'
    fi
    apt_indexes_ready=1
}

resolve_automatic_versions() {
    local available
    if [[ $requested_driver != latest && $requested_cuda != latest && ! $requested_cuda =~ ^[0-9]+\.[0-9]+$ ]]; then return 0; fi
    if [[ $installer == install_ubuntu ]]; then refresh_ubuntu_repositories; fi
    if [[ $requested_driver == latest ]]; then
        available=$(available_driver_versions open 1 | sort -Vru) ||
            die 'Could not query NVIDIA Open driver versions.'
        [[ -n $available ]] || die 'No NVIDIA Open driver versions are available in the configured repositories.'
        requested_driver=${available%%$'\n'*}
        # EL9 installs the newest package in the selected stream and can switch streams.
        if [[ $installer == install_el9 ]]; then requested_driver=${requested_driver%%.*}; fi
        requested_driver+=-open
    fi
    if [[ $requested_cuda == latest ]]; then
        available=$(cuda_version_candidates) || die 'Could not query CUDA Toolkit versions.'
        [[ -n $available ]] || die 'No CUDA Toolkit versions are available in the configured repositories.'
        requested_cuda=${available%%$'\n'*}
    elif [[ $requested_cuda =~ ^[0-9]+\.[0-9]+$ ]]; then
        available=$(cuda_version_candidates | awk -v series="$requested_cuda" 'index($0,series ".")==1 && !found++ {print}') ||
            die 'Could not query CUDA Toolkit versions.'
        [[ -n $available ]] || die "No CUDA Toolkit $requested_cuda patch is available in the configured repositories."
        requested_cuda=$available
    fi
}

cancel_installation() {
    printf 'Installation cancelled.\n' >&2
    exit 0
}

select_installation() {
    local choice index variant answer listing version
    local -a versions
    printf 'Select an NVIDIA driver variant:\n' >&2
    for index in "${!variants[@]}"; do
        printf '  %d) %s\n' "$((index + 1))" "${variants[index]}" >&2
    done
    while true; do
        read -r -p 'Driver variant [1]: ' choice || exit 0
        choice=${choice:-1}
        if [[ $choice =~ ^[1-9]$ ]] && (( choice <= ${#variants[@]} )); then
            variant=${variants[choice - 1]}
            break
        fi
        printf 'Choose a number from the list.\n' >&2
    done

    if [[ $installer == install_ubuntu ]]; then
        refresh_ubuntu_repositories
    fi
    listing=$(available_driver_versions "$variant" | awk -F. '$1 >= 575' | sort -Vru) ||
        die 'Could not query driver versions from the configured repositories.'
    [[ -n $listing ]] || die "No selectable $variant driver versions from branch 575 onward in the configured repositories. Check the repositories or the enabled DNF stream."
    mapfile -t versions <<< "$listing"
    version=$(choose_version "NVIDIA $variant versions (575 and newer)" "${versions[@]}") || cancel_installation
    requested_driver=$version-$variant

    listing=$(cuda_version_candidates) || die 'Could not query CUDA Toolkit versions from the configured repositories.'
    [[ -n $listing ]] || die 'No CUDA Toolkit versions are available in the configured repositories.'
    mapfile -t versions <<< "$listing"
    requested_cuda=$(choose_version 'CUDA Toolkit versions' "${versions[@]}") || cancel_installation

    printf 'Install NVIDIA %s and CUDA Toolkit %s? [y/N] ' "$requested_driver" "$requested_cuda" >&2
    if ! read -r answer || [[ ! $answer =~ ^([yY]|[yY][eE][sS])$ ]]; then
        cancel_installation
    fi
}

apt_repo_versions() {
    apt-cache madison "$@" |
        awk '
            $5 != "" {
                version = $3
                sub(/^[0-9]+:/, "", version)
                sub(/-[^-]+$/, "", version)
                print $1, $3, version
            }'
}

apt_repo_version() {
    local branch=${2:-} target=${3:-} listing name version upstream newest=
    listing=$(apt_repo_versions "$1") || return
    while read -r name version upstream; do
        [[ -n $version ]] || continue
        [[ -z $branch || $upstream == "$branch".* ]] || continue
        [[ -z $target || $upstream == "$target" ]] || continue
        if [[ -z $newest ]] || dpkg --compare-versions "$version" gt "$newest"; then newest=$version; fi
    done <<< "$listing"
    printf '%s\n' "$newest"
}

install_ubuntu() (
    [[ $stream != *-dkms ]] || die 'The -dkms stream applies to Rocky and RHEL.'
    local -a apt_options=() dpkg_options=()
    if (( non_interactive )); then
        export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l
        dpkg_options=(-o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)
    fi
    local driver_version driver driver_package component_version toolkit_version
    local toolkit_package=$toolkit
    local kernel headers config compiler compiler_package driver_pin
    kernel=$(uname -r)
    headers=linux-headers-$kernel
    local -a kernel_packages=() driver_packages=()
    refresh_ubuntu_repositories

    if [[ $stream == *-server* ]]; then
        driver_package=nvidia-driver-$stream
        driver_version=$(apt_repo_version "$driver_package" "$branch" "$driver_target")
        [[ -n $driver_version ]] || die "$driver_package for ${driver_target:-$branch} is unavailable in the configured APT repositories."
        driver_packages+=("$driver_package=$driver_version")
    else
        if [[ -z $driver_target ]]; then
            driver_target=$(available_driver_versions open 1 | awk -F. -v branch="$branch" '$1==branch' |
                sort -Vru | sed -n '1p') || die "Could not query NVIDIA Open branch $branch."
            [[ -n $driver_target ]] || die "No matching NVIDIA Open driver packages are available for branch $branch."
        fi
        driver_version=$(apt_repo_version nvidia-open "$branch" "$driver_target")
        [[ -n $driver_version ]] || die "NVIDIA Open version ${driver_target:-$branch} is unavailable in the configured APT repositories."
        # Newer branches share a package name. Select the real driver as well as the meta-package.
        for driver_package in nvidia-driver-open "nvidia-driver-$branch-open" "nvidia-driver-$branch-server-open"; do
            component_version=$(apt_repo_version "$driver_package" "$branch" "$driver_target")
            if [[ -n $component_version ]]; then
                driver=$driver_package=$component_version
                break
            fi
        done
        [[ -n ${driver:-} ]] || die "No Open driver package for ${driver_target:-$branch} in the configured APT repositories."
        driver_packages+=("nvidia-open=$driver_version" "$driver")
    fi
    if (( install_cuda )); then
        toolkit_version=$(apt_repo_version "$toolkit" '' "$toolkit_target")
        [[ -n $toolkit_version ]] || die "$toolkit version ${toolkit_target:-$cuda} is unavailable in the configured APT repositories."
        if [[ -n $toolkit_target ]]; then toolkit_package=$toolkit=$toolkit_version; fi
    fi
    if (( ! install_cuda )); then
        apt_options+=(--no-remove --no-install-recommends)
    elif [[ -n $driver_target || -n $toolkit_target ]]; then
        apt_options+=(--allow-downgrades)
    fi
    if [[ $(dpkg-query -W -f='${Status}' "$headers" 2>/dev/null || :) != 'install ok installed' ]]; then
        [[ -n $(apt_repo_version "$headers") ]] ||
            die "No $headers in the configured APT repositories for the running kernel."
        kernel_packages+=("$headers")
    fi

    config=/boot/config-$kernel
    if [[ ! -r $config ]]; then config=/lib/modules/$kernel/build/.config; fi
    compiler=
    if [[ -r $config ]]; then
        compiler=$(sed -nE 's/^CONFIG_CC_VERSION_TEXT="((x86_64-linux-gnu-)?gcc-[0-9]+) .*/\1/p' "$config")
    fi
    if [[ -z $compiler ]]; then
        compiler=$(sed -nE 's/^.*\(((x86_64-linux-gnu-)?gcc-[0-9]+) .*/\1/p' /proc/version)
    fi
    if [[ -n $compiler ]] && ! command -v "$compiler" >/dev/null; then
        compiler_package=gcc-${compiler##*-}
        [[ -n $(apt_repo_version "$compiler_package") ]] ||
            die "The running kernel requires $compiler, but $compiler_package is unavailable in the configured APT repositories."
        apt-get "${dpkg_options[@]}" install -y "$compiler_package"
        command -v "$compiler" >/dev/null || die "$compiler is still unavailable after installing $compiler_package."
    fi

    if [[ -n $driver_target ]] || { [[ $stream != *-server* ]] && (( 10#$branch >= 590 )); }; then
        driver_pin=$(mktemp)
        trap 'rm -f -- "$driver_pin"' EXIT
        if [[ -n $driver_target ]]; then
            printf 'Package: nvidia-* libnvidia-* xserver-xorg-video-nvidia*\nPin: version %s\nPin-Priority: 1001\n\n' \
                "${component_version:-$driver_version}" "$driver_version" > "$driver_pin"
        else
            printf 'Package: nvidia-* libnvidia-* xserver-xorg-video-nvidia*\nPin: version %s.*\nPin-Priority: 1001\n' "$branch" > "$driver_pin"
        fi
        apt_options+=(-o "Dir::Etc::preferences=$driver_pin")
    fi
    local -a toolkit_packages=()
    if (( install_cuda )); then toolkit_packages=("$toolkit_package"); fi
    printf 'Installing NVIDIA %s (%s) and %s.\n' "$stream" "$driver_version" "${toolkit_packages[*]:-no CUDA Toolkit}"
    apt-get "${dpkg_options[@]}" "${apt_options[@]}" install -y "${kernel_packages[@]}" \
        "${driver_packages[@]}" "${toolkit_packages[@]}"
)

install_el9() {
    [[ $stream != *-server* ]] || die 'The -server and -server-open variants apply to Ubuntu.'
    local toolkit_package=$toolkit query_format='%{name}'
    local index matches kernel_devel module enabled active
    local -a driver_packages kernel_packages
    driver_packages=(nvidia-open)
    case $stream in
        525-open) driver_packages=(nvidia-driver-cuda kmod-nvidia-open-dkms) ;;
        *-dkms) driver_packages=(nvidia-driver-cuda kmod-nvidia-latest-dkms) ;;
    esac

    if (( install_cuda )); then
        if [[ -n $toolkit_target ]]; then
            toolkit_package=$toolkit-$toolkit_target
            query_format='%{version}'
        fi
        matches=$(dnf -q repoquery --available --qf "$query_format" "$toolkit_package")
        grep -Fxq "${toolkit_target:-$toolkit}" <<< "$matches" ||
            die "$toolkit_package is unavailable in the enabled DNF repositories."
    fi
    kernel_devel="kernel-devel-uname-r = $(uname -r)"
    kernel_packages=()
    if ! rpm -q --whatprovides "$kernel_devel" >/dev/null 2>&1; then
        matches=$(dnf -q repoquery --available --whatprovides "$kernel_devel")
        [[ -n $matches ]] || die "No kernel-devel for the running kernel $(uname -r) in the enabled DNF repositories."
        kernel_packages+=("$kernel_devel")
    fi

    module=nvidia-driver:$stream
    enabled=$(dnf -q module list --enabled nvidia-driver 2>&1) || {
        # DNF exits with an error when no stream is enabled.
        [[ $enabled == *'No matching Modules to list'* ]] || die "$enabled"
    }
    active=$(awk '$1 == "nvidia-driver" && /\[e\]/ {print $2}' <<< "$enabled")
    if [[ -n $active && $active != "$stream" ]] && (( ! install_cuda )); then
        die "Stream $active is already enabled. Driver-only installation will not switch streams."
    fi
    if [[ -n $active && $active != "$stream" && -n $driver_target ]]; then
        die "Stream $active is enabled. Switch to $stream separately before requesting an exact driver version."
    fi
    if ! rpm -q xz dracut >/dev/null 2>&1; then dnf -y install xz dracut; fi
    if [[ -n $active && $active != "$stream" ]]; then
        dnf -y module switch-to "$module"
    elif [[ -z $active ]]; then
        dnf -y module enable "$module"
    fi
    if [[ -n $driver_target ]]; then
        for index in "${!driver_packages[@]}"; do
            driver_packages[index]+=-$driver_target
            matches=$(dnf -q repoquery --available --qf '%{version}' "${driver_packages[index]}")
            grep -Fxq "$driver_target" <<< "$matches" ||
                die "${driver_packages[index]} is unavailable in stream $stream."
        done
    fi
    local -a toolkit_packages=()
    if (( install_cuda )); then toolkit_packages=("$toolkit_package"); fi
    printf 'Installing NVIDIA %s (%s) and %s.\n' "$stream" "${driver_target:-stream default}" "${toolkit_packages[*]:-no CUDA Toolkit}"
    dnf -y install "${kernel_packages[@]}" "${driver_packages[@]}" "${toolkit_packages[@]}"
}

installed_nvidia_packages() {
    local installed package name
    if [[ $installer == install_ubuntu ]]; then
        installed=$(dpkg-query -W -f='${db:Status-Status}\t${binary:Package}\n' |
            awk 'NF == 2 && $1 != "not-installed" {print $2}') || return
    else
        installed=$(rpm -qa --qf '%{NAME}\n' | sort -u) || return
    fi
    while IFS= read -r package; do
        name=${package%%:*}
        case $name in
            libnvidia-container*|cuda-keyring|cuda-repo-*) continue ;;
            cuda-drivers|cuda-drivers-*|cuda-compat-*|cuda-mps|cuda-mps-*|\
            libnvidia-*|libnvsdm*|libnvoptix*|libnvcuvid*|libcuda1*|libxnvctrl*|libXNVCtrl*|\
            linux-modules-nvidia-*|linux-objects-nvidia-*|linux-signatures-nvidia-*|\
            xserver-xorg-video-nvidia*|xorg-x11-drv-nvidia*|kmod-nvidia*|akmod-nvidia*|firmware-nvidia-gsp*|\
            nvidia-driver|nvidia-driver-*|nvidia-open|nvidia-open-*|nvidia-dkms*|\
            nvidia-kernel-*|nvidia-kmod-*|nvidia-headless*|nvidia-firmware*|\
            nvidia-utils*|nvidia-compute-utils*|nvidia-smi*|nvidia-fabricmanager*|nvidia-imex*|\
            nvidia-modprobe|nvidia-persistenced|nvidia-powerd|nvidia-prime|\
            nvidia-settings*|nvidia-xconfig|nvidia-libXNVCtrl|nvidia-peermem*|\
            nvidia-suspend*|nvidia-hibernate*|nvidia-resume*)
                printf 'driver\t%s\n' "$package"
                ;;
            cuda|cuda-*|nvidia-cuda-toolkit|nvidia-cuda-toolkit-*|nvidia-cuda-dev|nvidia-cuda-doc|nvidia-cuda-gdb|\
            libcublas*|libcudart*|libcufft*|libcufile*|libcurand*|libcusolver*|libcusparse*|\
            libcupti*|libcudacxx*|libcu++*|libnpp*|libnvjpeg*|libnvrtc*|libnvjitlink*|libnvfatbin*|\
            libnvptxcompiler*|libnvvm*|libcudla*|libcuxxfilt*|libcuobjclient*|gds-tools*|nsight-compute*|nsight-systems*)
                printf 'cuda\t%s\n' "$package"
                ;;
        esac
    done <<< "$installed"
}

registered_driver_modules() {
    if command -v dkms >/dev/null; then
        dkms status | awk -F '[/,]' '
            $1 == "nvidia" || $1 == "nvidia-open" {
                gsub(/[[:space:]]/, "", $2)
                if ($2 ~ /^[0-9][[:alnum:].+_-]*$/) print $1, $2
            }' | sort -u
    fi
}

nvidia_module_file_pattern='nvidia([-_](drm|modeset|uvm|peermem))?\.ko(\.(gz|xz|zst))?'

driver_module_files() {
    if [[ -d /lib/modules ]]; then
        find -H /lib/modules -xdev -regextype posix-extended \( -type f -o -type l \) \
            -regex ".*/$nvidia_module_file_pattern" -print
    fi
}

loaded_driver_modules() {
    awk '$1 ~ /^nvidia(_(drm|modeset|uvm|peermem))?$/ {print $1}' /proc/modules
}

boot_image() {
    if [[ $installer == install_ubuntu ]]; then
        printf '/boot/initrd.img-%s\n' "$1"
    else
        printf '/boot/initramfs-%s.img\n' "$1"
    fi
}

driver_in_boot_images() {
    local directory kernel image inspector
    if [[ $installer == install_ubuntu ]]; then inspector=lsinitramfs; else inspector=lsinitrd; fi
    for directory in /lib/modules/*/; do
        [[ -d $directory ]] || continue
        kernel=${directory%/}
        image=$(boot_image "${kernel##*/}")
        [[ -f $image ]] || continue
        command -v "$inspector" >/dev/null || die "Cannot inspect $image without $inspector."
        if "$inspector" "$image" | grep -E "(^|/)$nvidia_module_file_pattern([[:space:]]|$)" >/dev/null; then
            return 0
        elif (( PIPESTATUS[0] != 0 )); then
            die "Could not inspect $image."
        fi
    done
    return 1
}

cleanup_driver_modules() {
    local module loaded paths path directory kernel image
    local ownership_failed=0
    loaded=$(loaded_driver_modules)
    for module in nvidia_drm nvidia_peermem nvidia_uvm nvidia_modeset nvidia; do
        if grep -Fxq "$module" <<< "$loaded"; then
            if ! rmmod "$module"; then
                printf 'Could not unload %s. Reboot after cleanup.\n' "$module" >&2
            fi
        fi
    done

    rm -rf -- /var/lib/dkms/nvidia /var/lib/dkms/nvidia-open
    paths=$(driver_module_files) || die 'Could not scan the kernel module directories.'
    while IFS= read -r path; do
        [[ -n $path ]] || continue
        if [[ $installer == install_ubuntu ]]; then
            if dpkg-query -S "$path" >/dev/null 2>&1 || dpkg-query -S "/usr$path" >/dev/null 2>&1; then
                printf 'Driver module still belongs to an installed package: %s\n' "$path" >&2
                ownership_failed=1
                continue
            fi
        elif rpm -qf "$path" >/dev/null 2>&1 || rpm -qf "/usr$path" >/dev/null 2>&1; then
            printf 'Driver module still belongs to an installed package: %s\n' "$path" >&2
            ownership_failed=1
            continue
        fi
        printf 'Removing residual driver module %s\n' "$path"
        rm -f -- "$path"
    done <<< "$paths"

    for directory in /lib/modules/*/; do
        [[ -d $directory ]] || continue
        kernel=${directory%/}
        kernel=${kernel##*/}
        image=$(boot_image "$kernel")
        if [[ -f $image || -f $directory/modules.dep || -f $directory/modules.dep.bin || -f $directory/modules.order ]]; then
            depmod -a "$kernel"
        fi
        [[ -f $image ]] || continue
        if [[ $installer == install_ubuntu ]]; then
            update-initramfs -u -k "$kernel"
        else
            dracut --force "$image" "$kernel"
        fi
    done
    (( ! ownership_failed )) || die 'Some package-owned NVIDIA kernel modules remain. Remove their owning packages and retry.'
}

remove_managed_cuda_path() {
    local user=${SUDO_USER:-root} home
    home=$(getent passwd "$user" | cut -d: -f6) || return
    [[ $home == /* && -f $home/.bashrc ]] || return 0
    runuser -u "$user" -- sed -i --follow-symlinks '/ # mcs-mirror-cuda-path$/d' "$home/.bashrc"
}

trusted_cuda_uninstaller() {
    local path=$1 owner permissions
    [[ $(realpath -e -- "$path") == "$path" ]] || return 1
    while [[ $path != / ]]; do
        read -r owner permissions < <(stat -c '%u %a' -- "$path") || return 1
        [[ $owner == 0 && $permissions =~ ^[0-7]+$ ]] || return 1
        (( (8#$permissions & 8#22) == 0 )) || return 1
        path=${path%/*}
        path=${path:-/}
    done
}

uninstall_nvidia() {
    local listing modules paths loaded name version answer kind package tool
    local runfile=0 reset_stream=0 driver_packages=0 driver_cleanup=0 cuda_cleanup=0
    local -a packages=() cuda_uninstallers=()
    listing=$(installed_nvidia_packages) || die 'Could not query installed packages.'
    while IFS=$'\t' read -r kind package; do
        [[ -n $package ]] || continue
        packages+=("$package")
        if [[ $kind == driver ]]; then driver_packages=1; else cuda_cleanup=1; fi
    done <<< "$listing"
    modules=$(registered_driver_modules) || die 'Could not query DKMS registrations.'
    if [[ -x /usr/bin/nvidia-uninstall ]]; then
        if [[ $installer == install_ubuntu ]]; then
            dpkg-query -S /usr/bin/nvidia-uninstall >/dev/null 2>&1 || runfile=1
        else
            rpm -qf /usr/bin/nvidia-uninstall >/dev/null 2>&1 || runfile=1
        fi
    fi
    for tool in /usr/local/cuda-[0-9]*/bin/cuda-uninstaller; do
        [[ $tool =~ ^/usr/local/cuda-[0-9]+\.[0-9]+(\.[0-9]+)?/bin/cuda-uninstaller$ && -f $tool && -x $tool ]] || continue
        trusted_cuda_uninstaller "$tool" ||
            die "Check the CUDA uninstaller path and ownership: $tool"
        cuda_uninstallers+=("$tool")
        cuda_cleanup=1
    done
    if [[ $installer == install_el9 && -f /etc/dnf/modules.d/nvidia-driver.module ]] &&
        grep -Eq '^state[[:space:]]*=[[:space:]]*enabled[[:space:]]*$' /etc/dnf/modules.d/nvidia-driver.module; then
        reset_stream=1
    fi

    if (( runfile && driver_packages )); then
        die 'Found both a runfile uninstaller and driver packages. Run sudo /usr/bin/nvidia-uninstall first, then retry --uninstall.'
    fi
    paths=$(driver_module_files) || die 'Could not scan the kernel module directories.'
    loaded=$(loaded_driver_modules)
    if (( driver_packages || runfile || reset_stream )) ||
        [[ -n $modules || -n $paths || -n $loaded ||
            -e /var/lib/dkms/nvidia || -L /var/lib/dkms/nvidia ||
            -e /var/lib/dkms/nvidia-open || -L /var/lib/dkms/nvidia-open ]] ||
        driver_in_boot_images; then
        driver_cleanup=1
    fi
    if (( ! driver_cleanup && ! cuda_cleanup )); then
        printf 'No NVIDIA driver or CUDA Toolkit installation found.\n'
        return
    fi

    printf 'Remove the NVIDIA driver and CUDA Toolkit. GPU workloads and graphical sessions may be affected.\n'
    if (( ${#packages[@]} )); then
        if [[ $installer == install_ubuntu ]]; then
            apt-get -o APT::Get::AutomaticRemove=false -o APT::Get::Assume-Yes=false purge "${packages[@]}"
        else
            dnf --disablerepo='*' --setopt=clean_requirements_on_remove=False --setopt=assumeyes=False remove "${packages[@]}"
        fi
    else
        printf 'Continue with cleanup? [y/N] ' >&2
        if ! read -r answer || [[ ! $answer =~ ^([yY]|[yY][eE][sS])$ ]]; then
            printf 'Removal cancelled.\n'
            return
        fi
    fi

    for tool in "${cuda_uninstallers[@]}"; do "$tool"; done
    if (( cuda_cleanup )); then
        remove_managed_cuda_path
        printf 'CUDA Toolkit cleanup completed.\n'
    fi
    if (( ! driver_cleanup )); then return 0; fi
    if (( runfile )); then /usr/bin/nvidia-uninstall; fi
    modules=$(registered_driver_modules) || die 'Could not check remaining DKMS registrations.'
    while read -r name version; do
        if [[ -n $name ]]; then dkms remove -m "$name" -v "$version" --all; fi
    done <<< "$modules"
    cleanup_driver_modules
    if (( reset_stream )); then dnf -y --disablerepo='*' module reset nvidia-driver; fi
    loaded=$(loaded_driver_modules)
    if [[ -n $loaded ]]; then
        printf 'Driver files removed. Reboot to unload the remaining NVIDIA modules:\n%s\n' "$loaded"
    else
        printf 'NVIDIA driver and kernel module cleanup completed.\n'
    fi
}

if (( uninstall )); then
    uninstall_nvidia
    exit 0
fi

if (( non_interactive )); then
    exec </dev/null
elif (( show_install_menu )) && [[ -t 0 ]]; then
    printf '  1) Install NVIDIA driver and CUDA Toolkit\n  2) Remove NVIDIA driver and CUDA Toolkit\n' >&2
    while true; do
        read -r -p 'Action [1]: ' action || exit 0
        case ${action:-1} in
            1) select_installation; break ;;
            2) uninstall_nvidia; exit 0 ;;
            *) printf 'Choose 1 or 2.\n' >&2 ;;
        esac
    done
fi
resolve_automatic_versions
[[ $requested_driver =~ ^$driver_number_pattern(-(open|dkms|server(-open)?))?$ ]] ||
    die 'Specify a driver such as 580, 580-server-open, or 580.196.07-dkms.'
branch=${BASH_REMATCH[1]}
driver_patch=${BASH_REMATCH[2]}
stream=$branch-${BASH_REMATCH[4]:-open}
driver_target=
if [[ -n $driver_patch ]]; then driver_target=$branch$driver_patch; fi

cuda= toolkit= toolkit_target=
if (( install_cuda )); then
    [[ $requested_cuda =~ $cuda_pattern ]] ||
        die 'Specify CUDA as major.minor or major.minor.patch, for example 13.0 or 13.0.3.'
    cuda=${BASH_REMATCH[1]}
    if [[ -n ${BASH_REMATCH[2]} ]]; then toolkit_target=$requested_cuda; fi
    toolkit=cuda-toolkit-${cuda/./-}
fi

"$installer"
if (( ! install_cuda )); then
    printf 'Skipped the CUDA Toolkit and NCCL (--no-cuda). Reboot, then check nvidia-smi.\n'
    printf 'INSPECTION_CUDA_SKIPPED=1\n'
    exit 0
fi
source "$(dirname -- "${BASH_SOURCE[0]}")/../inspection-lib/nccl.sh"
if (( install_nccl )); then
    install_nccl_packages "$cuda" || die "Could not install NCCL for CUDA $cuda."
else
    printf 'Skipped NCCL (--no-nccl).\n'
fi

user=${SUDO_USER:-root}
home=$(getent passwd "$user" | cut -d: -f6)
[[ $home == /* && -d $home ]] || die "Home directory for $user was not found."
runuser -u "$user" -- bash -s -- "$home/.bashrc" "$cuda" <<'BASHRC'
set -euo pipefail
bashrc=$1
cuda_bin=/usr/local/cuda-$2/bin
line='case ":$PATH:" in *":'"$cuda_bin"':"*) ;; *) export PATH="'"$cuda_bin"':$PATH" ;; esac # mcs-mirror-cuda-path'
if [[ -f $bashrc ]] && grep -q ' # mcs-mirror-cuda-path$' "$bashrc"; then
    sed -i --follow-symlinks "s|^.* # mcs-mirror-cuda-path$|$line|" "$bashrc"
else
    printf '\n%s\n' "$line" >> "$bashrc"
fi
BASHRC
printf 'Configured CUDA PATH in %s/.bashrc. Open a new Bash shell to use it.\n' "$home"
printf 'Reboot, then check nvidia-smi and /usr/local/cuda-%s/bin/nvcc --version.\n' "$cuda"
printf 'INSPECTION_CUDA_VERSION=%s\n' "$cuda"
