#!/usr/bin/env bash
set -euo pipefail

version_row() {
    local label=$1 missing=$2 output first_line
    shift 2
    if ! command -v "$1" >/dev/null; then
        if [[ -n $missing ]]; then printf '%s | %s\n' "$label" "$missing"; fi
        return 0
    fi
    if output=$(timeout -k 2 5 "$@"); then
        first_line=$(awk 'NF && !seen++ {sub(/^[[:space:]]+/, ""); print}' <<< "$output")
        if [[ -n $first_line ]]; then
            printf '%s | %s\n' "$label" "$first_line"
            return 0
        fi
    fi
    printf '%s | 확인 실패\n' "$label"
}

package_row() {
    local label=$1 package version records
    shift
    for package in "$@"; do
        if command -v dpkg-query >/dev/null; then
            records=$(dpkg-query -W -f='${db:Status-Status}\t${Version}\n' "$package" 2>/dev/null) || continue
            version=$(awk -F '\t' '$1=="installed" && !found++ {print $2}' <<< "$records")
        elif command -v rpm >/dev/null; then
            version=$(rpm -q --qf '%{VERSION}-%{RELEASE}\n' "$package" 2>/dev/null) || continue
        else
            return 0
        fi
        if [[ -n $version ]]; then
            printf '%s | %s\n' "$label" "${version%%$'\n'*}"
            return 0
        fi
    done
}

os_release=/etc/os-release
if [[ ! -r $os_release ]]; then os_release=/usr/lib/os-release; fi
source "$os_release"
distribution=${PRETTY_NAME:-${NAME:-${ID:-unknown}}}
kernel=$(uname -r)
architecture=$(uname -m)
printf '수집 시각 %s\n\n' "$(date --iso-8601=seconds)"
printf '항목 | 버전\n'
printf 'OS 배포판 | %s\n커널 | %s (%s)\n' "$distribution" "$kernel" "$architecture"

version_row 'Python 3' 미설치 python3 --version
version_row 'Docker CLI' 미설치 docker --version
version_row 'Docker Engine' 미설치 dockerd --version
if command -v docker >/dev/null; then
    if compose=$(timeout -k 2 5 docker compose version --short 2>/dev/null) && [[ -n $compose ]]; then
        printf 'Docker Compose | %s\n' "$compose"
    fi
fi

version_row 'NVIDIA 드라이버' '' nvidia-smi --query-gpu=driver_version --format=csv,noheader
cuda=${1:-}
nvcc=nvcc
if [[ -n $cuda && -x /usr/local/cuda-$cuda/bin/nvcc ]]; then
    nvcc="/usr/local/cuda-$cuda/bin/nvcc"
elif [[ -x /usr/local/cuda/bin/nvcc ]]; then
    nvcc=/usr/local/cuda/bin/nvcc
fi
if command -v "$nvcc" >/dev/null; then
    if info=$(timeout -k 2 5 "$nvcc" --version); then
        cuda_release=$(sed -n 's/^Cuda compilation tools, release //p' <<< "$info")
        printf 'CUDA Toolkit | %s\n' "${cuda_release:-확인 실패}"
    else
        printf 'CUDA Toolkit | 확인 실패\n'
    fi
fi
version_row 'NVIDIA Container Toolkit' '' nvidia-ctk --version
package_row 'NCCL' libnccl2 libnccl
package_row 'Furiosa SMI' furiosa-smi
package_row 'Tenstorrent SMI' tt-smi

if command -v storcli64 >/dev/null; then
    version_row 'StorCLI' '' storcli64 -v
else
    version_row 'StorCLI' '' storcli -v
fi
