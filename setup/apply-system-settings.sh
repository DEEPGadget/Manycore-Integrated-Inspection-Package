#!/usr/bin/env bash
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then set -euo pipefail; fi

_config_updates_template() {
    cat <<'APT'
APT::Periodic::Enable "0";
APT::Periodic::Update-Package-Lists "0";
APT::Periodic::Download-Upgradeable-Packages "0";
APT::Periodic::Unattended-Upgrade "0";
APT::Periodic::AutocleanInterval "0";
APT
}

_config_grub_template() {
    cat <<'GRUB'
# Replace only the two settings owned by MANYCORE inspection.
GRUB_CMDLINE_LINUX="$(printf '%s\n' "${GRUB_CMDLINE_LINUX:-}" | sed -E 's/(^|[[:space:]])(iommu|pcie_aspm)=[^[:space:]]*/\1/g') iommu=pt pcie_aspm=off"
GRUB_CMDLINE_LINUX_DEFAULT="$(printf '%s\n' "${GRUB_CMDLINE_LINUX_DEFAULT:-}" | sed -E 's/(^|[[:space:]])(iommu|pcie_aspm)=[^[:space:]]*/\1/g')"
GRUB
}

configure_updates() {
    local unit attempt periodic
    if command -v apt-config >/dev/null; then
        for unit in apt-daily.timer apt-daily-upgrade.timer unattended-upgrades.service; do
            if [[ $(systemctl show -p LoadState --value "$unit") == not-found ]]; then continue; fi
            if [[ $unit == *.timer ]]; then systemctl stop "$unit"; fi
            systemctl mask "$unit"
        done
        (
            pending=$(mktemp -- /etc/apt/apt.conf.d/.manycore-periodic.XXXXXXXX)
            trap 'rm -f -- "$pending"' EXIT
            _config_updates_template > "$pending"
            chmod 0644 -- "$pending"
            mv -fT -- "$pending" /etc/apt/apt.conf.d/99-disable-auto-upgrades
        )
        if ! periodic=$(apt-config shell PERIODIC APT::Periodic::Enable) ||
            [[ ${periodic%;} != "PERIODIC='0'" ]]; then
            printf 'APT 정기 작업 비활성화를 확인할 수 없습니다.\n' >&2
            return 1
        fi
        for ((attempt=0; attempt<60; attempt++)); do
            if ! systemctl is-active --quiet apt-daily.service apt-daily-upgrade.service; then break; fi
            sleep 3
        done
        if (( attempt == 60 )); then
            printf '기존 APT 자동 업데이트가 아직 진행 중입니다.\n' >&2
            return 1
        fi
        if [[ $(systemctl show -p LoadState --value unattended-upgrades.service) != not-found ]]; then
            systemctl stop unattended-upgrades.service
        fi
        printf 'APT 자동 업데이트 비활성화 완료\n'
    fi
    if command -v snap >/dev/null; then timeout -k 5 30 snap refresh --hold; fi
}

configure_grub() {
    if command -v update-grub >/dev/null; then
        install -d -m 0755 /etc/default/grub.d
        _config_grub_template > /etc/default/grub.d/99-manycore-inspection.cfg
        sh -n /etc/default/grub.d/99-manycore-inspection.cfg
        update-grub
    elif command -v grubby >/dev/null; then
        grubby --update-kernel=ALL --args='iommu=pt pcie_aspm=off'
    else
        printf '지원되는 GRUB 설정 도구를 찾을 수 없습니다.\n' >&2
        return 1
    fi
    printf 'GRUB 설정 완료 · 재부팅 후 iommu=pt, pcie_aspm=off 확인\n'
}

configure_nvidia_boot() {
    local smi
    smi=$(command -v nvidia-smi)
    install -d -m 0755 /usr/local/sbin /etc/systemd/system
    cat > /usr/local/sbin/manycore-disable-gpu-acs <<'ACS'
#!/usr/bin/env bash
set -euo pipefail
declare -A handled=()
for gpu in /sys/bus/pci/devices/*; do
    [[ -r $gpu/vendor && -r $gpu/class ]] || continue
    read -r vendor < "$gpu/vendor"
    read -r class < "$gpu/class"
    [[ $vendor == 0x10de && $class == 0x03* ]] || continue
    node=$(readlink -e -- "$gpu") || continue
    node=${node%/*}
    while [[ $node == /sys/devices/* ]]; do
        address=${node##*/}
        if [[ $address =~ ^[0-9a-fA-F]{4}:[0-9a-fA-F]{2}:[0-9a-fA-F]{2}\.[0-7]$ && ! ${handled[$address]:-} ]]; then
            handled[$address]=1
            if control=$(setpci -s "$address" ECAP_ACS+0x6.w 2>/dev/null) && [[ $control =~ ^[0-9a-fA-F]{4}$ && $control != 0000 ]]; then
                setpci -s "$address" ECAP_ACS+0x6.w=0000
                [[ $(setpci -s "$address" ECAP_ACS+0x6.w) == 0000 ]]
                printf 'GPU 상위 PCIe 브리지 ACS 비활성화 · %s\n' "$address"
            fi
        fi
        node=${node%/*}
    done
done
ACS
    chmod 0755 /usr/local/sbin/manycore-disable-gpu-acs
    cat > /etc/systemd/system/manycore-disable-gpu-acs.service <<'UNIT'
[Unit]
Description=Configure ACS on upstream NVIDIA GPU bridges for MANYCORE inspection

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/manycore-disable-gpu-acs
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
UNIT
    cat > /etc/systemd/system/nvidia-pm.service <<UNIT
[Unit]
Description=Enable NVIDIA Persistence Mode
After=systemd-modules-load.service manycore-disable-gpu-acs.service

[Service]
Type=oneshot
ExecStart=$smi -pm 1
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
UNIT
    systemctl daemon-reload
    systemctl enable manycore-disable-gpu-acs.service nvidia-pm.service
    printf 'NVIDIA Persistence 및 GPU 경로 ACS 설정은 다음 부팅 때 적용됩니다.\n'
}

configure_boot_settings() {
    local accelerators=$1 profiles
    systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target
    timedatectl set-timezone "${TZ_WANT:-Asia/Seoul}"
    if command -v powerprofilesctl >/dev/null &&
        profiles=$(powerprofilesctl list) && grep -Eq '^[*[:space:]]*performance:' <<< "$profiles"; then
        powerprofilesctl set performance
    else
        printf '이 장비에서 performance 전원 프로필을 제공하지 않습니다.\n'
    fi
    configure_grub
    if grep -Fxq nvidia <<< "$accelerators"; then configure_nvidia_boot; fi
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    if (( EUID != 0 )); then printf '관리자 권한이 필요합니다.\n' >&2; exit 2; fi
    case "${1:-}" in
        updates) configure_updates ;;
        boot) configure_boot_settings "${2:-}" ;;
        *) printf '사용법: bash apply-system-settings.sh updates|boot\n' >&2; exit 2 ;;
    esac
fi
