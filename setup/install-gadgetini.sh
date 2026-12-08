#!/usr/bin/env bash
set -euo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source "$script_dir/../inspection-lib/execution-log.sh"
run_with_execution_log "${BASH_SOURCE[0]}" "$@"

if [[ ${1:-} == --help || ${1:-} == -h ]]; then
    printf 'Usage: sudo bash setup/install-gadgetini.sh\n'
    printf 'Clones Gadgetini and installs the managed host collector.\n'
    exit 0
fi
if (( EUID != 0 || $# != 0 )); then
    printf 'Run sudo bash setup/install-gadgetini.sh without arguments.\n' >&2
    exit 2
fi

source /etc/os-release
python=python3
case "${ID:-}" in rocky|rhel) python=python3.11 ;; esac
work=$(as_manycore_operator mktemp -d) || exit 2
trap 'rm -rf -- "$work"' EXIT
checkout="$work/gadgetini"
printf 'Gadgetini 최신 소스를 클론합니다.\n'
as_manycore_operator env GIT_TERMINAL_PROMPT=0 git clone --depth 1 \
    https://github.com/DEEPGadget/gadgetini.git "$checkout"
source_dir="$checkout/src"
units="$source_dir/configure/daemons/host"
crawler="$source_dir/exporter/data_crawler_host.py"
if [[ ! -f $crawler || ! -f $units/data_crawler.service || ! -f $units/gadgetini_net_up.service ]]; then
    printf 'Gadgetini 호스트 설치 파일을 찾을 수 없습니다. %s\n' "$source_dir" >&2
    exit 2
fi

install -d -m 0755 /opt/gadgetini
"$python" -m venv /opt/gadgetini/venv
/opt/gadgetini/venv/bin/python -m pip --disable-pip-version-check install redis jsons rich
install -m 0644 -- "$crawler" /opt/gadgetini/data_crawler_host.py
/opt/gadgetini/venv/bin/python -m py_compile /opt/gadgetini/data_crawler_host.py
/opt/gadgetini/venv/bin/python -c 'import redis, jsons, rich'

iface=enxfef11ad36eb7
if [[ ! -d /sys/class/net/$iface && -d /sys/class/net/usb0 ]]; then iface=usb0; fi
unit_dir=/etc/systemd/system
install -m 0644 -- "$units/data_crawler.service" "$unit_dir/data_crawler.service"
sed "s/enxfef11ad36eb7/$iface/g" "$units/gadgetini_net_up.service" > "$unit_dir/gadgetini_net_up.service"
install -d -m 0755 "$unit_dir/data_crawler.service.d" "$unit_dir/gadgetini_net_up.service.d"
printf '[Unit]\nConditionPathExists=/sys/class/net/%s\nAfter=gadgetini_net_up.service\n' "$iface" \
    > "$unit_dir/data_crawler.service.d/50-manycore-gadgetini-link.conf"
printf '[Unit]\nWants=data_crawler.service\n' > "$unit_dir/gadgetini_net_up.service.d/50-manycore-gadgetini-crawler.conf"
systemctl daemon-reload
systemctl enable gadgetini_net_up.service data_crawler.service
if [[ -d /sys/class/net/$iface ]]; then
    journal_since=$(date '+%Y-%m-%d %H:%M:%S.%6N')
    start_rc=0
    systemctl start gadgetini_net_up.service && systemctl restart data_crawler.service || start_rc=$?

    if journal_errors=$(journalctl --no-pager --quiet --since "$journal_since" --priority=err \
        --unit=gadgetini_net_up.service --unit=data_crawler.service); then
        if [[ -n $journal_errors ]]; then
            printf 'Gadgetini 서비스 시작 중 저널 오류\n%s\n' "$journal_errors" >&2
        else
            printf 'Gadgetini 서비스 시작 구간의 저널 오류 없음\n'
        fi
    else
        printf 'Gadgetini 서비스 저널을 조회하지 못했습니다.\n' >&2
    fi
    if (( start_rc )); then exit "$start_rc"; fi
else
    printf 'Gadgetini USB 링크 대기 중 · %s\n' "$iface"
fi
printf 'Gadgetini 호스트 수집기 설치 완료 · /opt/gadgetini\n'
