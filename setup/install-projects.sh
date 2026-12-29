#!/usr/bin/env bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/../inspection-lib/execution-log.sh"
run_with_execution_log "${BASH_SOURCE[0]}" "$@"

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
usage() {
    printf 'Usage: bash install-projects.sh [--packages-only | --clone-only] [PROJECT ...]\n'
    printf 'Projects: deepgadget-log-grabber, gadgetini, gadget-burn, Check_server_information, gpu-burn.\n'
    printf 'By default, installs system dependencies and checks out Git bundles from mirror/.\n'
    printf 'Use --packages-only for common inspection packages or --clone-only to clone directly from GitHub.\n'
    printf 'Installs projects under the checkout’s build/projects/ directory by default.\n'
}
if [[ ${1:-} == --help || ${1:-} == -h ]]; then usage; exit 0; fi

mode=bundle
case ${1:-} in
    --packages-only) mode=packages; shift ;;
    --clone-only) mode=clone; shift ;;
esac

as_user=()
as_root=(sudo --)
if (( EUID == 0 )); then
    as_root=()
    if [[ -n ${SUDO_USER:-} && $SUDO_USER != root ]]; then
        target_uid=$(id -u -- "$SUDO_USER") || die 'Run from the target user account.'
        (( target_uid != 0 )) || die 'Run from the target user account.'
        as_user=(runuser -u "$SUDO_USER" --)
    elif [[ $mode == bundle ]]; then
        die 'Run from the target user account.'
    fi
fi
project_root=${MANYCORE_SETUP_WORKDIR:-"$manycore_build_dir"}
if [[ $project_root == "$manycore_build_dir" ]]; then
    ensure_manycore_dir "$manycore_storage_root"
    ensure_manycore_dir "$manycore_build_dir"
fi
project_root="${project_root%/}/projects"
if [[ $mode == bundle ]]; then
    mirror=$(realpath -e -- "$(dirname -- "${BASH_SOURCE[0]}")/../mirror") ||
        die 'Run the script from the SSD root containing mirror/.'
    sources=$mirror/sources
    manifest=$sources/BUNDLE-MANIFEST.txt
    [[ -s $manifest ]] || die "Bundle manifest missing: $manifest"
fi

projects=(deepgadget-log-grabber gadgetini gadget-burn gpu-burn Check_server_information)
if (( $# == 0 )); then set -- "${projects[@]}"; fi
declare -A selected=()
for project in "$@"; do
    case $project in
        deepgadget-log-grabber|gadgetini|gadget-burn|gpu-burn|Check_server_information) selected[$project]=1 ;;
        *) die "Unknown project: $project" ;;
    esac
done
if [[ -v selected[Check_server_information] ]]; then selected[gpu-burn]=1; fi

source "$(dirname -- "${BASH_SOURCE[0]}")/../inspection-lib/platform.sh"
read -r ID VERSION_ID arch family < <(platform_detect host) || exit 2
package_manager_options=()
case "$family" in
    apt)
        package_manager=apt-get
        dns_package=bind9-dnsutils
        build_packages=(build-essential)
        inspection_packages=(lm-sensors ifupdown-extra iproute2)
        python_packages=(python3 python3-venv)
        common_packages=(lm-sensors vim)
        python=python3
        ;;
    dnf)
        package_manager=dnf
        if [[ $ID == rhel ]]; then package_manager_options=(--disableplugin=subscription-manager); fi
        dns_package=bind-utils
        build_packages=(gcc gcc-c++ make)
        inspection_packages=(lm_sensors iproute)
        python_packages=(python3.11 python3.11-pip)
        common_packages=(lm_sensors vim-enhanced)
        python=python3.11
        ;;
    *) die "Unsupported operating system: ${ID:-unknown} ${VERSION_ID:-unknown}" ;;
esac

packages=(git)
if [[ $mode == packages && -v selected[deepgadget-log-grabber] ]]; then
    tools=$(platform_inspection_packages "$family" full) || exit 2
    mapfile -t common_tools <<< "$tools"
    packages+=("${common_tools[@]}" sudo stress infiniband-diags util-linux "${inspection_packages[@]}")
elif [[ $mode == packages || -v selected[gadget-burn] ]]; then
    packages+=(sudo stress stress-ng nvme-cli ipmitool pciutils usbutils dmidecode infiniband-diags
        ethtool util-linux fio "${inspection_packages[@]}")
fi
if [[ $mode != packages && -v selected[deepgadget-log-grabber] ]]; then
    packages+=(smartmontools sysstat lshw pciutils usbutils dmidecode ethtool util-linux)
fi
if [[ -v selected[Check_server_information] ]]; then
    packages+=(sudo nvme-cli ipmitool pciutils usbutils util-linux)
    if [[ $package_manager == apt-get ]]; then
        packages+=(lm-sensors ifupdown-extra procps)
    else
        packages+=(lm_sensors procps-ng)
    fi
fi
if [[ -v selected[gadget-burn] || -v selected[gpu-burn] ]]; then packages+=("${build_packages[@]}"); fi
if [[ -v selected[gadgetini] ]]; then
    packages+=("${python_packages[@]}" sg3-utils)
fi

declare -A commits=()
if [[ $mode == bundle ]]; then
    if [[ -v selected[gadgetini] ]]; then
        wheels=$sources/python-wheels/gadgetini-host
        [[ -s $wheels/requirements.txt ]] || die "Gadgetini requirements missing: $wheels/requirements.txt"
    fi
    for project in "${!selected[@]}"; do
        bundle=$sources/$project.bundle
        read -r commit digest < <(awk -v project="$project" '$1 == project {sub(/\r$/, ""); print $2, $3}' "$manifest") ||
            die "Missing manifest entry: $project"
        [[ $commit =~ ^[0-9a-f]{40}$ && $digest =~ ^[0-9a-f]{64}$ ]] ||
            die "Invalid manifest entry: $project"
        printf '%s  %s\n' "$digest" "$bundle" | sha256sum --check --status ||
            die "Bundle verification failed: $bundle"
        commits[$project]=$commit
    done
fi

if [[ $mode == packages ]]; then
    packages+=(ca-certificates htop net-tools openssh-server tmux "${common_packages[@]}")
    if ! command -v curl >/dev/null; then packages+=(curl); fi
    mapfile -t packages < <(printf '%s\n' "${packages[@]}" | sort -u)
    if [[ $package_manager == apt-get ]]; then
        "${as_root[@]}" apt-get -o APT::Update::Error-Mode=any update
        "${as_root[@]}" env DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l apt-get \
            -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold install -y "${packages[@]}"
    else
        "${as_root[@]}" dnf "${package_manager_options[@]}" -y install "${packages[@]}"
    fi
    exit 0
fi

"${as_user[@]}" mkdir -p -- "$project_root" || die "Cannot create the project directory: $project_root"
"${as_user[@]}" test -w "$project_root" || die "The project directory is not writable: $project_root"

if [[ $mode == bundle && $package_manager == apt-get ]]; then
    "${as_root[@]}" "$package_manager" -o APT::Update::Error-Mode=any update
fi
if [[ $mode == bundle && -v selected[gadgetini] ]]; then
    if ! command -v nslookup >/dev/null; then
        "${as_root[@]}" "$package_manager" "${package_manager_options[@]}" install -y "$dns_package" ||
            printf 'Warning: Could not install nslookup.\n' >&2
    fi
    if command -v nslookup >/dev/null && nslookup -timeout=2 -retry=1 pypi.org. >/dev/null 2>&1; then
        python_source=pypi
    else
        python_source=wheels
        wheel_files=("$wheels"/*.whl)
        [[ -f ${wheel_files[0]} ]] || die "No prebuilt gadgetini wheels found in $wheels"
    fi
fi
if [[ $mode == bundle ]]; then
    mapfile -t packages < <(printf '%s\n' "${packages[@]}" | sort -u)
    "${as_root[@]}" "$package_manager" "${package_manager_options[@]}" install -y "${packages[@]}"
fi

for project in "${projects[@]}"; do
    [[ -v selected[$project] ]] || continue
    destination=$project_root/$project
    if [[ $mode == clone ]]; then
        owner=DEEPGadget
        if [[ $project == gpu-burn ]]; then owner=wilicc; fi
        repo=https://github.com/$owner/$project.git
    else
        repo=$sources/$project.bundle
    fi
    "${as_user[@]}" bash -s -- "$repo" "${commits[$project]:-}" "$destination" <<'CHECKOUT'
set -euo pipefail
repo=$1
commit=$2
destination=$3
if [[ -e $destination || -L $destination ]]; then
    if [[ ! -L $destination && -d $destination/.git ]]; then
        if head=$(git -C "$destination" rev-parse --verify HEAD 2>/dev/null) &&
            { [[ -n $commit && $head == "$commit" ]] ||
              [[ -z $commit && $(git -C "$destination" config --get remote.origin.url) == "$repo" ]]; }; then
            printf 'Already checked out at %s (%s)\n' "$destination" "$head"
            exit 0
        fi
    fi
    printf 'Error: Existing destination kept intact: %s\n' "$destination" >&2
    exit 1
fi
stage=$(mktemp -d "${destination}.clone.XXXXXX")
trap 'rm -rf -- "$stage"' EXIT
if [[ -n $commit ]]; then
    git clone --quiet --no-checkout -- "$repo" "$stage/repo"
    git -C "$stage/repo" checkout --quiet --detach "$commit"
else
    GIT_TERMINAL_PROMPT=0 git clone --quiet --depth 1 -- "$repo" "$stage/repo"
fi
head=$(git -C "$stage/repo" rev-parse --verify HEAD)
mv -nT -- "$stage/repo" "$destination"
[[ ! -e $stage/repo ]] || { printf 'Error: Destination already exists: %s\n' "$destination" >&2; exit 1; }
printf 'Checked out %s at %s\n' "$head" "$destination"
CHECKOUT
    if [[ $mode == bundle && $project == gadgetini ]]; then
        "${as_user[@]}" bash -s -- "$python" "$destination" "$python_source" "$wheels" <<'PYTHON_DEPS'
set -euo pipefail
python=$1
destination=$2
source=$3
wheels=$4
requirements=$wheels/requirements.txt
if [[ $source == pypi ]]; then
    printf 'Installing gadgetini Python dependencies from PyPI.\n'
    pip_options=(--index-url https://pypi.org/simple)
else
    printf 'Copying prebuilt gadgetini wheels for offline installation.\n'
    wheel_cache=$(mktemp -d)
    trap 'rm -rf -- "$wheel_cache"' EXIT
    cp -- "$requirements" "$wheels"/*.whl "$wheel_cache/"
    requirements=$wheel_cache/requirements.txt
    pip_options=(--no-index --find-links "$wheel_cache" --only-binary=:all:)
fi
"$python" -m venv "$destination/.venv"
PIP_CONFIG_FILE=/dev/null "$destination/.venv/bin/python" -m pip --isolated install \
    "${pip_options[@]}" --require-hashes -r "$requirements"
PYTHON_DEPS
    fi
done
