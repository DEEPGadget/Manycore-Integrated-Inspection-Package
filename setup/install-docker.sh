#!/usr/bin/env bash
set -euo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source "$script_dir/../inspection-lib/execution-log.sh"
run_with_execution_log "${BASH_SOURCE[0]}" "$@"

usage() {
    printf 'Usage: sudo bash setup/install-docker.sh [--nvidia]\n'
    printf 'Installs Docker Engine. NVIDIA GPUs also get the NVIDIA Container Toolkit and Docker runtime.\n'
}
die() { printf 'Error: %s\n' "$*" >&2; exit 2; }

nvidia=0
case "${1:-}" in
    -h|--help) usage; exit 0 ;;
    --nvidia) nvidia=1; shift ;;
esac
(( $# == 0 )) || { usage >&2; exit 2; }
(( EUID == 0 )) || die 'Run with sudo.'
source /etc/os-release

case "${ID:-}" in
    ubuntu|linuxmint)
        package_manager=apt
        ubuntu_suite=${UBUNTU_CODENAME:-${VERSION_CODENAME:-}}
        [[ -n $ubuntu_suite ]] || die 'Ubuntu repository codename is unavailable.'
        ;;
    rocky|rhel)
        package_manager=rpm
        ;;
    *) die "Unsupported operating system: ${ID:-unknown}" ;;
esac

if (( ! nvidia )); then
    source "$script_dir/../inspection-lib/accelerators.sh"
    accelerators=$(detect_accelerators) || die 'Could not detect accelerator hardware. Check pciutils/lspci.'
    if has_accelerator nvidia; then nvidia=1; fi
fi

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
download() {
    curl --fail --silent --show-error --location --proto '=https' --retry 3 --connect-timeout 15 --max-time 180 \
        --output "$2" "$1"
}

docker_packages=(docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin)
if ! command -v docker >/dev/null || ! command -v dockerd >/dev/null; then
    printf 'Installing Docker Engine and Compose/Buildx plugins\n'
    if [[ $package_manager == apt ]]; then
        apt-get update
        apt-get install -y --no-remove ca-certificates curl
        install -d -m 0755 /etc/apt/keyrings
        download https://download.docker.com/linux/ubuntu/gpg "$work/docker.asc"
        install -m 0644 -- "$work/docker.asc" /etc/apt/keyrings/docker.asc
        # Reuse a configured Docker repository to avoid duplicate Signed-By entries.
        if ! grep -qs 'https://download.docker.com/linux/ubuntu' \
            /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; then
            cat > /etc/apt/sources.list.d/docker.sources <<EOF
Types: deb
URIs: https://download.docker.com/linux/ubuntu
Suites: $ubuntu_suite
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/docker.asc
EOF
        fi
        apt-get update
        DEBIAN_FRONTEND=noninteractive apt-get install -y --no-remove "${docker_packages[@]}"
    else
        if ! command -v curl >/dev/null; then dnf -y install curl; fi
        download "https://download.docker.com/linux/$ID/docker-ce.repo" "$work/docker-ce.repo"
        install -m 0644 -- "$work/docker-ce.repo" /etc/yum.repos.d/docker-ce.repo
        dnf -y install "${docker_packages[@]}"
    fi
else
    printf 'Using installed Docker Engine\n'
fi

docker_daemon() {
    env -u DOCKER_CONTEXT -u DOCKER_HOST docker --host unix:///var/run/docker.sock "$@"
}

if (( nvidia )); then
    # CUDA lives in the image; its minimum driver is independent of the toolkit version.
    nvcc=$(command -v nvcc || :)
    if [[ -x /usr/local/cuda/bin/nvcc ]]; then nvcc=/usr/local/cuda/bin/nvcc; fi
    if [[ -n $nvcc ]]; then "$nvcc" --version; fi
    if ! command -v nvidia-ctk >/dev/null || ! command -v nvidia-container-runtime >/dev/null; then
        printf 'Installing NVIDIA Container Toolkit\n'
        repo=https://nvidia.github.io/libnvidia-container
        if [[ $package_manager == apt ]]; then
            apt-get update
            apt-get install -y --no-remove ca-certificates curl gnupg
            if ! grep -qs 'https://nvidia.github.io/libnvidia-container/stable/deb' \
                /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; then
                keyring=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg
                download "$repo/gpgkey" "$work/nvidia.asc"
                gpg --batch --dearmor --output "$work/nvidia.gpg" "$work/nvidia.asc"
                install -m 0644 -- "$work/nvidia.gpg" "$keyring"
                printf 'deb [signed-by=%s] %s/stable/deb/%s /\n' \
                    "$keyring" "$repo" "$(dpkg --print-architecture)" > /etc/apt/sources.list.d/nvidia-container-toolkit.list
            fi
            apt-get update
            DEBIAN_FRONTEND=noninteractive apt-get install -y --no-remove nvidia-container-toolkit
        else
            if ! command -v curl >/dev/null; then dnf -y install curl; fi
            download "$repo/stable/rpm/nvidia-container-toolkit.repo" "$work/nvidia-container-toolkit.repo"
            install -m 0644 -- "$work/nvidia-container-toolkit.repo" /etc/yum.repos.d/nvidia-container-toolkit.repo
            dnf -y install nvidia-container-toolkit
        fi
    fi
    nvidia-ctk --version

    install -d -m 0755 /etc/docker
    config=/etc/docker/daemon.json
    pending=$(mktemp /etc/docker/.manycore-daemon.XXXXXXXX)
    trap 'rm -f -- "$pending"; rm -rf -- "$work"' EXIT
    if [[ -f $config ]]; then
        cp -p -- "$config" "$work/daemon.previous"
        cp -p -- "$config" "$pending"
    else
        printf '{}\n' > "$pending"
        chmod 0644 -- "$pending"
    fi
    nvidia-ctk runtime configure --runtime=docker --config="$pending"
    dockerd --validate --config-file "$pending"
    if ! cmp -s -- "$pending" "$config"; then
        mv -fT -- "$pending" "$config"
        if systemctl is-active --quiet docker && ! systemctl restart docker; then
            if [[ -f $work/daemon.previous ]]; then cp -p -- "$work/daemon.previous" "$config"; else rm -f -- "$config"; fi
            systemctl restart docker || :
            die 'Docker failed to start with the NVIDIA runtime configuration.'
        fi
    fi
fi

systemctl enable --now docker
docker_daemon version --format '{{.Server.Version}}'
if (( nvidia )); then
    [[ $(docker_daemon info --format '{{if index .Runtimes "nvidia"}}nvidia{{end}}') == nvidia ]] ||
        die 'Docker did not register the NVIDIA runtime.'
    printf 'Docker NVIDIA runtime registered\n'
fi
