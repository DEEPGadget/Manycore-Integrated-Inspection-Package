#!/usr/bin/env bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/inspection-lib/execution-log.sh"
run_with_execution_log "${BASH_SOURCE[0]}" "$@"
export LC_ALL=C

usage() {
    cat <<'EOF'
Usage:
  bash migrate-packages.sh export [--root /mnt/old-os] > packages.tsv
  bash migrate-packages.sh plan packages.tsv [--map mapping.tsv] [--include-all]
  sudo bash migrate-packages.sh apply packages.tsv [--map mapping.tsv] [--include-all]

export reads the operating system's package database, including versions.
plan lists the action for each package using the target's configured repositories.
apply installs the planned packages using the target's package manager.
By default, plan selects manually installed packages. --include-all includes
dependencies and packages whose installation reason is unavailable.
mapping.tsv has two tab-separated columns: SOURCE_PACKAGE and TARGET_PACKAGE.
APT-to-RPM or RPM-to-APT migration requires an explicit mapping for each package.
An explicit mapping can also select a hardware- or OS-specific package.
EOF
}

die() { printf 'Error: %s\n' "$*" >&2; exit 2; }
valid_name() { [[ $1 =~ ^[a-zA-Z0-9][a-zA-Z0-9.+_-]*$ ]]; }

os_field() {
    local root=$1 key=$2 base=${1%/} file resolved
    for file in "$base/etc/os-release" "$base/usr/lib/os-release"; do
        [[ -r $file ]] || continue
        resolved=$(realpath -e -- "$file") || continue
        [[ $resolved == "$base/"* ]] || continue
        awk -v key="$key" 'index($0,key "=")==1 {
             value=substr($0,length(key)+2); gsub(/^"|"$/, "", value); print value; exit
        }' "$resolved"
        return
    done
}

rpm_database() {
    local base=${1%/} path resolved
    for path in "$base/usr/lib/sysimage/rpm" "$base/var/lib/rpm"; do
        [[ -d $path ]] || continue
        resolved=$(realpath -e -- "$path") || continue
        [[ $resolved == "$base/"* ]] || continue
        if [[ -f $resolved/rpmdb.sqlite || -f $resolved/Packages || -f $resolved/Packages.db ]]; then
            printf '%s\n' "$resolved"
            return
        fi
    done
    return 1
}

package_family() {
    local base=${1%/}
    if [[ -r $base/var/lib/dpkg/status ]]; then
        printf 'apt\n'
    elif rpm_database "$1" >/dev/null; then
        printf 'rpm\n'
    else
        return 1
    fi
}

export_inventory() {
    local root=$1 base=${1%/} family os release database pending reason_default
    family=$(package_family "$root") || die "APT or RPM package database not found under $root"
    os=$(os_field "$root" ID)
    release=$(os_field "$root" VERSION_ID)
    : > "$temp/reasons"
    if [[ $family == apt ]]; then
        database=$(realpath -e -- "$base/var/lib/dpkg") || die 'Cannot resolve dpkg database.'
        [[ $database == "$base/"* && $(realpath -e -- "$database/status") == "$base/"* ]] ||
            die 'The dpkg database resolves outside the source root.'
        dpkg-query --admindir="$database" -W -f='${db:Status-Status}\t${Package}\t${Version}\t${Architecture}\n' |
            awk -F '\t' '$1=="installed" {printf "%s\t%s\t%s\n",$2,$3,$4}' > "$temp/packages"
        pending="$base/var/lib/apt/extended_states"
        if [[ -r $pending && $(realpath -e -- "$pending") == "$base/"* ]]; then
            awk 'BEGIN {RS=""; FS="\n"} {
                pkg=arch=""; auto=0
                for (i=1;i<=NF;i++) {
                    if ($i ~ /^Package: /) pkg=substr($i,10)
                    if ($i ~ /^Architecture: /) arch=substr($i,15)
                    if ($i == "Auto-Installed: 1") auto=1
                }
                if (pkg!="" && auto) printf "%s\t%s\t%s\n",pkg,arch,"automatic"
            }' "$pending" > "$temp/reasons"
            reason_default=manual
        else
            reason_default=unknown
        fi
    else
        command -v rpm >/dev/null || die 'Install the rpm query tool on the system performing the export.'
        reason_default=unknown
        if [[ $root == / ]]; then
            rpm -qa --qf '%{NAME}\t%{VERSION}-%{RELEASE}\t%{ARCH}\n' > "$temp/packages"
            if command -v dnf >/dev/null &&
                dnf -q --cacheonly repoquery --userinstalled --qf '%{name} %{arch}' > "$temp/user-installed"; then
                awk 'NF==2 {printf "%s\t%s\tmanual\n",$1,$2}' "$temp/user-installed" > "$temp/reasons"
                reason_default=automatic
            fi
        else
            database=$(rpm_database "$root")
            mkdir "$temp/rpmdb"
            # Query a private database copy, including any SQLite journal files.
            find "$database" -maxdepth 1 -type f -exec cp -- '{}' "$temp/rpmdb/" ';'
            rpm --dbpath "$temp/rpmdb" -qa --qf '%{NAME}\t%{VERSION}-%{RELEASE}\t%{ARCH}\n' > "$temp/packages"
        fi
    fi
    printf '# package-inventory-v1\t%s\t%s\t%s\n' "$family" "${os:-unknown}" "${release:-unknown}"
    printf 'package\tversion\tarchitecture\treason\n'
    awk -F '\t' -v fallback="$reason_default" '
        FILENAME==ARGV[1] {reason[$1 SUBSEP $2]=$3; any[$1]=$3; next}
        NF==3 {
            k=$1 SUBSEP $3; generic=$1 SUBSEP ""; kind=fallback
            if (k in reason) kind=reason[k]
            else if (generic in reason) kind=reason[generic]
            else if ($3=="all" && ($1 in any)) kind=any[$1]
            printf "%s\t%s\n",$0,kind
        }
    ' "$temp/reasons" "$temp/packages" | sort -u
}

os_specific() {
    case "$1" in
        linux-image-*|linux-headers-*|linux-modules-*|linux-generic*|linux-virtual*|linux-firmware*) return 0 ;;
        kernel|kernel-*|grub*|shim*|dracut*|dkms|ubuntu-minimal|ubuntu-standard) return 0 ;;
        nvidia-*|libnvidia-*|cuda*|libnccl*|tenstorrent-*|tt-smi|tt-flash|furiosa-*) return 0 ;;
        *) return 1 ;;
    esac
}

read_mapping() {
    local source target tail
    [[ -z $mapping ]] && return 0
    while IFS=$'\t' read -r source target tail || [[ -n $source ]]; do
        [[ -z $source || $source == \#* ]] && continue
        target=${target%$'\r'}
        valid_name "$source" && valid_name "$target" && [[ -z $tail ]] ||
            die "Invalid mapping (expected two package names): $source"
        name_map[$source]=$target
    done < "$mapping"
}

build_plan() {
    local source_family label src release name version arch reason extra target status
    local native_arch foreign_arches= package query
    declare -A name_map=() available=() installed=()
    local -a candidates=()
    read_mapping
    IFS=$'\t' read -r label source_family src release < "$inventory" || die 'Cannot read inventory.'
    [[ $label == '# package-inventory-v1' && ( $source_family == apt || $source_family == rpm ) ]] ||
        die 'Expected a package inventory generated by export.'
    target_family=$(package_family /) || die 'Target APT or RPM package database not found.'
    if [[ $target_family == apt ]]; then
        native_arch=$(dpkg --print-architecture)
        foreign_arches=$(dpkg --print-foreign-architectures)
    elif ! command -v dnf >/dev/null; then
        die 'This RPM target needs dnf.'
    fi
    source "$(dirname -- "${BASH_SOURCE[0]}")/inspection-lib/package-origins.sh"
    installed_package_rows "$target_family" > "$temp/installed" && [[ -s $temp/installed ]] ||
        die 'Unable to read the target package database.'
    while IFS=$'\t' read -r package arch version; do
        [[ -n $package && -n $arch && -n $version ]] || die 'Malformed target package record.'
        if [[ $target_family == apt && $arch != all && $arch != "$native_arch" ]]; then
            package+=":$arch"
        fi
        installed[$package]=1
    done < "$temp/installed"
    : > "$temp/plan"
    while IFS=$'\t' read -r name version arch reason extra || [[ -n $name ]]; do
        version=${version%$'\r'}; reason=${reason%$'\r'}
        valid_name "$name" && [[ -n $version && $arch =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]*$ &&
            $reason =~ ^(manual|automatic|unknown)$ && -z $extra ]] || die "Invalid inventory row: $name"
        target=${name_map[$name]:-}
        status=
        if [[ -z $target ]]; then
            if [[ $source_family != "$target_family" ]]; then
                status=needs-mapping
            elif (( ! include_all )) && [[ $reason != manual ]]; then
                status=$reason
            elif os_specific "$name"; then
                status=os-or-hardware-package
            else
                target=$name
            fi
        fi
        if [[ -z $status && $source_family == apt && $target_family == apt && $arch != all && $arch != "$native_arch" ]]; then
            if grep -Fxq -- "$arch" <<< "$foreign_arches"; then
                target="$target:$arch"
            else
                status=architecture-unavailable
            fi
        fi
        if [[ -z $status ]]; then
            if [[ ${installed[$target]:-} ]]; then status=installed; else candidates+=("$target"); status=candidate; fi
        fi
        printf '%s\t%s\t%s\t%s\t%s\n' "$name" "$version" "$arch" "${target:--}" "$status" >> "$temp/plan"
    done < <(tail -n +3 "$inventory")
    if (( ${#candidates[@]} )); then
        mapfile -t candidates < <(printf '%s\n' "${candidates[@]}" | sort -u)
        if [[ $target_family == apt ]]; then
            for package in "${candidates[@]}"; do
                query=$(apt-cache policy "$package") || die "Unable to query APT package: $package"
                if awk '$1=="Candidate:" && $2!="(none)" {found=1} END {exit !found}' <<< "$query"; then
                    available[$package]=1
                fi
            done
        else
            dnf -q repoquery --available --qf '%{name}' "${candidates[@]}" > "$temp/available" ||
                die 'Could not query the enabled target RPM repositories.'
            while IFS= read -r package; do
                if valid_name "$package"; then available[$package]=1; fi
            done < "$temp/available"
        fi
    fi
    install_list=()
    printf 'source_package\tsource_version\tarchitecture\ttarget_package\taction\n'
    while IFS=$'\t' read -r name version arch target status; do
        if [[ $status == candidate ]]; then
            if [[ -v available[$target] ]]; then status=install; install_list+=("$target"); else status=unavailable; fi
        fi
        printf '%s\t%s\t%s\t%s\t%s\n' "$name" "$version" "$arch" "$target" "$status"
    done < "$temp/plan"
}

case "${1:-}" in
    export|plan|apply) action=$1; shift ;;
    -h|--help|'') usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
esac
source_root=/ mapping= inventory= include_all=0
if [[ $action != export ]]; then
    (( $# )) || die 'An inventory file is required.'
    inventory=$1; shift
    [[ -r $inventory ]] || die "Cannot read inventory: $inventory"
fi
while (( $# )); do
    case "$action:$1" in
        export:--root) (( $# >= 2 )) || die '--root needs a path.'; source_root=$2; shift ;;
        plan:--map|apply:--map) (( $# >= 2 )) || die '--map needs a path.'; mapping=$2; shift
            [[ -r $mapping ]] || die "Cannot read mapping: $mapping" ;;
        plan:--include-all|apply:--include-all) include_all=1 ;;
        *) die "Unknown option: $1" ;;
    esac
    shift
done

temp=$(mktemp -d)
trap 'rm -rf -- "$temp"' EXIT
if [[ $action == export ]]; then
    source_root=$(realpath -e -- "$source_root") || die 'Source root does not exist.'
    export_inventory "$source_root"
else
    if [[ $action == apply ]] && (( EUID != 0 )); then die 'Run apply with sudo.'; fi
    build_plan
    if [[ $action == apply && ${#install_list[@]} -gt 0 ]]; then
        mapfile -t install_list < <(printf '%s\n' "${install_list[@]}" | sort -u)
        if [[ $target_family == apt ]]; then
            apt-get --no-remove install "${install_list[@]}"
        else
            dnf --setopt=obsoletes=0 install "${install_list[@]}"
        fi
    fi
fi
