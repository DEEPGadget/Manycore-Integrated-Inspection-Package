# Ubuntu driver dependencies and scoped APT signing keys shared by NPU installers.
read_npu_host() {
    (( EUID == 0 )) || { printf 'Error: Run with sudo.\n' >&2; return 2; }
    . /etc/os-release
    codename=${VERSION_CODENAME:-}
    kernel=$(uname -r)
    if [[ ${ID:-} != ubuntu || ! $codename =~ ^(jammy|noble)$ || $(dpkg --print-architecture) != amd64 ]]; then
        printf 'Error: NPU installation requires Ubuntu 22.04 or 24.04 (amd64).\n' >&2
        return 2
    fi
}

package_spec() {
    local name=$1 version=${2:-}
    if [[ -z $version || $version == latest ]]; then
        printf '%s\n' "$name"
    elif [[ $version =~ ^[0-9][a-zA-Z0-9.+:~-]*$ ]]; then
        printf '%s=%s\n' "$name" "$version"
    else
        printf 'Error: Invalid package version for %s: %s\n' "$name" "$version" >&2
        return 2
    fi
}

rngd_module_installed() {
    local kernel=$1 status vermagic
    status=$(dkms status -m furiosa-driver-rngd -k "$kernel") || return
    grep -Eq ': installed([[:space:]]|$)' <<< "$status" || return 1
    vermagic=$(modinfo -k "$kernel" -F vermagic furiosa_rngd) || return
    [[ ${vermagic%% *} == "$kernel" ]]
}

install_rngd_current_kernel() (
    local kernel=$1 dkms_dir=$2 module=furiosa-driver-rngd
    shift 2
    local override="$dkms_dir/$module.conf" temporary pattern config version
    if [[ ! $kernel =~ ^[a-zA-Z0-9._+-]+$ || ! -d $dkms_dir ]]; then
        printf '현재 커널 또는 DKMS 설정 경로를 확인하세요. %s · %s\n' "$kernel" "$dkms_dir" >&2
        exit 2
    fi
    for config in "$dkms_dir/$module"-*.conf; do
        if [[ -r $config ]] && grep -Eq '^[[:space:]]*BUILD_EXCLUSIVE_KERNEL(\[[^]]+\])?[[:space:]]*=' "$config"; then
            printf '기존 DKMS 커널 제한 설정을 확인하세요. %s\n' "$config" >&2
            exit 2
        fi
    done
    temporary=$(mktemp -- "$dkms_dir/.manycore-rngd-kernel.XXXXXXXX") || exit
    trap 'if [[ $override -ef $temporary ]]; then rm -f -- "$override"; fi; rm -f -- "$temporary"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    pattern=${kernel//./\\.}
    pattern=${pattern//+/\\+}
    printf 'BUILD_EXCLUSIVE_KERNEL=%q\n' "^${pattern}$" > "$temporary" || exit
    if ! ln -T -- "$temporary" "$override"; then
        printf '기존 DKMS 설정을 보존했습니다. %s\n' "$override" >&2
        exit 2
    fi

    printf 'RNGD DKMS 빌드 대상: 현재 커널 %s\n' "$kernel"
    apt-get install -y "$@" || exit
    if ! rngd_module_installed "$kernel"; then
        # An already configured package may not run its postinst on another kernel.
        version=$(dpkg-query -L "$module" | awk -v prefix="/usr/src/$module-" '
            index($0,prefix)==1 && /\/dkms\.conf$/ {
                version=substr($0,length(prefix)+1); sub(/\/dkms\.conf$/, "", version); print version
            }') || exit
        if [[ ! $version =~ ^[0-9][a-zA-Z0-9.+~-]*$ ]]; then
            printf '현재 설치된 패키지의 RNGD DKMS 소스 버전을 확인할 수 없습니다.\n' >&2
            exit 2
        fi
        dkms install -m "$module" -v "$version" -k "$kernel" || exit
    fi
    if ! rngd_module_installed "$kernel"; then
        printf '현재 커널 %s의 RNGD DKMS 설치를 확인하지 못했습니다.\n' "$kernel" >&2
        exit 2
    fi
    printf 'RNGD DKMS 설치 확인: %s\n' "$kernel"
)

install_npu_packages() (
    local source_name=$1 repo=$2 suite=$3 key_url=$4 key_name=$5 temp package
    shift 5
    local primary=${1%%=*}
    local -a options=()
    for package in "$@"; do
        if [[ $package == *=* ]]; then options=(--allow-downgrades); break; fi
    done

    export DEBIAN_FRONTEND=noninteractive
    apt-get -o APT::Update::Error-Mode=any update || exit
    apt-get install -y ca-certificates curl gnupg dkms build-essential "linux-headers-$kernel" || exit
    if ! apt-cache show "$primary" 2>/dev/null | grep '^Package:' >/dev/null; then
        temp=$(mktemp -d) || exit
        trap 'rm -f -- "$temp/key" "$temp/key.gpg" "$temp/sources.list"; rmdir -- "$temp"' EXIT
        curl -fsSL --retry 3 "$key_url" -o "$temp/key" || exit
        gpg --batch --dearmor --output "$temp/key.gpg" "$temp/key" || exit
        install -d -m 755 /etc/apt/keyrings || exit
        install -m 644 "$temp/key.gpg" "/etc/apt/keyrings/$key_name.gpg" || exit
        printf 'deb [arch=amd64 signed-by=/etc/apt/keyrings/%s.gpg] %s %s main\n' \
            "$key_name" "$repo" "$suite" > "$temp/sources.list" || exit
        install -m 644 "$temp/sources.list" "/etc/apt/sources.list.d/manycore-$source_name.list" || exit
        apt-get -o APT::Update::Error-Mode=any update || exit
    fi
    if [[ $primary == furiosa-driver-rngd ]]; then
        install_rngd_current_kernel "$kernel" /etc/dkms "${options[@]}" "$@"
    else
        apt-get install -y "${options[@]}" "$@"
    fi
)
