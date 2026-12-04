#!/usr/bin/env bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/../inspection-lib/execution-log.sh"
run_with_execution_log "${BASH_SOURCE[0]}" "$@"

usage() {
    printf 'Usage: sudo bash setup/install-storcli.sh [--if-detected] [--package FILE]\n'
    printf 'Installs Broadcom StorCLI. FILE can be a local vendor .deb, .rpm, or ZIP archive.\n'
}
die() { printf 'Error: %s\n' "$*" >&2; exit 2; }

source_file=
if_detected=0
while (( $# )); do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --if-detected) if_detected=1; shift ;;
        --package)
            (( $# >= 2 )) || die '--package requires a file.'
            source_file=$(realpath -e -- "$2") || die 'Could not open the specified package file.'
            [[ -f $source_file && -r $source_file ]] || die 'Could not read the specified package file.'
            shift 2 ;;
        *) usage >&2; exit 2 ;;
    esac
done
(( EUID == 0 )) || die 'Run with sudo.'
[[ $(uname -m) == x86_64 ]] || die 'The supported StorCLI packages are for x86_64.'
source /etc/os-release
case "${ID:-}" in
    ubuntu|linuxmint) extension=deb ;;
    rocky|rhel) extension=rpm ;;
    *) die "Unsupported operating system: ${ID:-unknown}" ;;
esac

if (( if_detected )); then
    controllers=$(LC_ALL=C lspci -Dn) || die 'Could not detect Broadcom RAID controllers through lspci.'
    if ! awk '$2=="0104:" && $3 ~ /^1000:/ { found=1 } END { exit !found }' <<< "$controllers"; then
        printf 'No Broadcom/LSI MegaRAID controller detected. StorCLI installation skipped.\n'
        exit 0
    fi
fi

find_storcli() {
    local candidate
    command -v storcli64 || command -v storcli || {
        for candidate in /opt/MegaRAID/storcli/storcli64 /opt/MegaRAID/storcli/storcli; do
            if [[ -x $candidate ]]; then printf '%s\n' "$candidate"; return 0; fi
        done
        return 1
    }
}

if [[ -z $source_file ]] && tool=$(find_storcli); then
    printf 'Using installed StorCLI\n'
else
    work=$(mktemp -d)
    trap 'rm -rf -- "$work"' EXIT
    package="$work/storcli.$extension"
    if [[ -z $source_file || ${source_file,,} == *.zip ]]; then
        prerequisites=()
        if ! command -v unzip >/dev/null; then prerequisites+=(unzip); fi
        if [[ -z $source_file ]] && ! command -v curl >/dev/null; then prerequisites+=(curl ca-certificates); fi
        if (( ${#prerequisites[@]} )); then
            if [[ $extension == deb ]]; then
                apt-get update
                apt-get install -y --no-remove "${prerequisites[@]}"
            else
                dnf -y install "${prerequisites[@]}"
            fi
        fi
        if [[ -z $source_file ]]; then
            url=https://docs.broadcom.com/docs-and-downloads/007.2705.0000.0000_storcli_rel.zip
            sha256=3f13293b8adfec272f18d75acf147f79071b082b832748c78e4812ee3c1b7a6d
            source_file="$work/storcli.zip"
            printf 'Downloading Broadcom StorCLI 007.2705.0000.0000\n'
            curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
                --retry 3 --connect-timeout 15 --max-time 180 --output "$source_file" "$url"
            printf '%s  %s\n' "$sha256" "$source_file" | sha256sum --check
        fi
        archive=$source_file
        entries=$(unzip -Z1 "$archive") || die 'Could not read the StorCLI ZIP.'
        mapfile -t nested < <(awk 'tolower($0) ~ /(^|\/)unified_storcli_all_os\.zip$/ {print}' <<< "$entries")
        if (( ${#nested[@]} == 1 )); then
            unzip -p "$archive" "${nested[0]}" > "$work/unified.zip"
            archive="$work/unified.zip"
            entries=$(unzip -Z1 "$archive") || die 'Could not read the inner StorCLI ZIP.'
        fi
        if [[ $extension == deb ]]; then
            pattern='(^|/)storcli(64)?[_.-][^/]*_(amd64|all)[.]deb$'
        else
            pattern='(^|/)storcli(64)?[_.-][^/]*[.](x86_64|noarch)[.]rpm$'
        fi
        mapfile -t members < <(awk -v pattern="$pattern" 'tolower($0) ~ pattern {print}' <<< "$entries")
        (( ${#members[@]} == 1 )) || die "Could not select a single StorCLI .$extension package. Supply it with --package."
        unzip -p "$archive" "${members[0]}" > "$package"
    elif [[ ${source_file,,} == *."$extension" ]]; then
        cp -- "$source_file" "$package"
    else
        die "This operating system needs a .$extension or ZIP package."
    fi

    if [[ $extension == deb ]]; then
        name=$(dpkg-deb -f "$package" Package)
        arch=$(dpkg-deb -f "$package" Architecture)
        [[ $name == storcli || $name == storcli64 ]] && [[ $arch == all || $arch == amd64 ]] ||
            die 'Expected a StorCLI AMD64 Debian package.'
        # Older Broadcom .deb archives contain an empty Provides field that APT rejects.
        if dpkg-deb -f "$package" | grep -Eq '^Provides:[[:blank:]]*$'; then
            dpkg-deb --raw-extract "$package" "$work/deb"
            # The original Installed-Size is expressed in bytes instead of KiB.
            size=$(du -sk --exclude=DEBIAN "$work/deb" | cut -f1)
            sed -i -e '/^Provides:[[:blank:]]*$/d' -e "s/^Installed-Size:.*/Installed-Size: $size/" "$work/deb/DEBIAN/control"
            dpkg-deb --build --root-owner-group "$work/deb" "$work/storcli-fixed.deb"
            package="$work/storcli-fixed.deb"
        fi
        chmod 0755 -- "$work"
        chmod 0644 -- "$package"
        DEBIAN_FRONTEND=noninteractive apt-get install -y --no-remove "$package"
    else
        metadata=$(rpm -qp --queryformat '%{NAME} %{ARCH}' -- "$package")
        [[ $metadata =~ ^storcli(64)?[[:space:]](x86_64|noarch)$ ]] || die 'Expected a StorCLI x86_64 RPM package.'
        dnf -y install "$package"
    fi
    tool=$(find_storcli) || die 'Package installed but StorCLI executable was not found.'
fi

if ! command -v storcli64 >/dev/null && ! command -v storcli >/dev/null; then
    install -d -m 0755 /usr/local/sbin
    ln -sT -- "$tool" /usr/local/sbin/storcli64
fi
"$tool" -v
