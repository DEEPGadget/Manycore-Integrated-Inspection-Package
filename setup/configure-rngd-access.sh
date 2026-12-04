#!/usr/bin/env bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/../inspection-lib/execution-log.sh"
run_with_execution_log "${BASH_SOURCE[0]}" "$@"

if [[ ${1:-} == --help || ${1:-} == -h ]]; then
    printf 'Usage: sudo bash setup/configure-rngd-access.sh\nConfigure RNGD read/write access for the existing furiosa group.\n'
    exit 0
fi
if (( EUID != 0 || $# != 0 )); then
    printf 'Run setup/configure-rngd-access.sh as root without arguments.\n' >&2
    exit 2
fi
if ! getent group furiosa >/dev/null; then
    printf 'RNGD 접근 규칙에는 기존 furiosa 그룹이 필요합니다.\n' >&2
    exit 2
fi

rule=/etc/udev/rules.d/99-manycore-rngd-access.rules
temp=$(mktemp /etc/udev/rules.d/.manycore-rngd-access.XXXXXXXX)
trap 'rm -f -- "$temp"' EXIT
cat > "$temp" <<'EOF'
# Only existing Furiosa operators may read or write RNGD device nodes.
SUBSYSTEM=="rngd_pdma", ENV{DEVNAME}=="/dev/rngd/npu*", GROUP:="furiosa", MODE:="0660"
SUBSYSTEM=="rngd_mgmt", ENV{DEVNAME}=="/dev/rngd/npu*", GROUP:="furiosa", MODE:="0660"
EOF
if [[ -e $rule || -L $rule ]]; then
    if [[ -L $rule ]] || ! cmp -s -- "$temp" "$rule"; then
        printf '기존 사용자 정의 규칙을 보존했습니다. %s\n' "$rule" >&2
        exit 2
    fi
else
    chmod 644 -- "$temp"
    mv -nT -- "$temp" "$rule"
    [[ ! -e $temp ]] || exit 2
fi
udevadm control --reload-rules
for subsystem in rngd_mgmt rngd_pdma; do
    udevadm trigger --action=change --subsystem-match="$subsystem"
done
udevadm settle --timeout=10
printf 'RNGD 접근 규칙 적용 완료 · furiosa 그룹 0660\n'
