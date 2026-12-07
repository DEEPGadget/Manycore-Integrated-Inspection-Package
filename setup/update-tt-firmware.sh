#!/usr/bin/env bash
set -euo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
source "$script_dir/../inspection-lib/execution-log.sh"
run_with_execution_log "${BASH_SOURCE[0]}" "$@"
source "$script_dir/tt-python.sh"

die() { printf '%s\n' "$*" >&2; exit 2; }
apply=0 requested=latest upgrade_if_older=0
while (( $# )); do
    case "$1" in
        --check) apply=0 ;;
        --apply) apply=1 ;;
        --upgrade-if-older) apply=1; upgrade_if_older=1 ;;
        --version)
            [[ ${2:-} =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die '--version은 예를 들어 19.6.0으로 지정하세요.'
            requested=$2; shift ;;
        -h|--help)
            printf 'Usage: sudo bash setup/update-tt-firmware.sh [--check|--apply|--upgrade-if-older] [--version X.Y.Z]\n'
            printf 'Checks or updates one local Tenstorrent board with its official firmware bundle. The default is --check and the latest stable release.\n'
            exit 0 ;;
        *) die "알 수 없는 옵션: $1" ;;
    esac
    shift
done
if (( upgrade_if_older )); then
    [[ $requested != latest ]] || die '--upgrade-if-older에는 목표 --version이 필요합니다.'
fi
(( EUID == 0 )) || die '관리자 권한이 필요합니다.'
command -v fuser >/dev/null || die '장치 사용 여부를 확인할 fuser(psmisc)가 필요합니다.'
exec {device_lock}> /run/lock/manycore-tenstorrent.lock
flock -xn "$device_lock" || die '다른 Tenstorrent 검수 또는 업데이트가 실행 중입니다.'
[[ -d /dev/tenstorrent ]] || die 'Tenstorrent 드라이버를 먼저 준비하세요. sudo bash setup/install-tenstorrent.sh'

check_idle() {
    local node count=0
    for node in /dev/tenstorrent/[0-9]*; do
        [[ -c $node ]] || continue
        count=$((count+1))
        if fuser -- "$node" >/dev/null 2>&1; then die "사용 중인 Tenstorrent 장치가 있습니다. $node"; fi
    done
    (( count > 0 )) || die 'Tenstorrent 문자 장치를 찾을 수 없습니다.'
}

check_idle
tool_version=4.2.0
cache="$manycore_build_dir/tt-flash/$tool_version"
ensure_manycore_dir "$manycore_storage_root"
ensure_manycore_dir "$manycore_build_dir"
ensure_manycore_dir "$cache"
if [[ ! -f $cache/.ready || ! -x $cache/venv/bin/tt-flash ]]; then
    ensure_tt_python
    python3 -m venv "$cache/venv"
    "$cache/venv/bin/python" -m pip --disable-pip-version-check install "tt-flash==$tool_version"
    "$cache/venv/bin/tt-flash" --version
    : > "$cache/.ready"
fi
python="$cache/venv/bin/python"
flash="$cache/venv/bin/tt-flash"
work=$(mktemp -d -- "$cache/.update.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT

probe_board() {
    "$python" - <<'PY'
from tt_flash.chip import detect_local_chips, resolve_board_type

chips = detect_local_chips(ignore_ethernet=True)
if len(chips) != 1:
    raise SystemExit(f"tt-flash updates all local devices; expected one chip, found {len(chips)}.")
chip = chips[0]
model = resolve_board_type(chip)
board_id = chip.board_id()
version = chip.get_bundle_version()
if not model or not board_id or version.running is None or version.spi is None:
    raise SystemExit(f"Could not verify model, board ID and running/SPI versions: {version.exception}")
print("BOARD", model.lower(), f"{board_id:016x}", ".".join(map(str,version.running)),
      ".".join(map(str,version.spi)), sep="\t")
PY
}

bdfs=$(LC_ALL=C lspci -Dn -d 1e52: | awk '$3 ~ /^1e52:(401e|b140)$/ {print $1}')
[[ -n $bdfs && $bdfs != *$'\n'* ]] || die 'Tenstorrent PCIe 장치가 정확히 한 개일 때 펌웨어를 업데이트할 수 있습니다.'
probe_board > "$work/before" || die '업데이트 전 Tenstorrent 보드 확인 실패'
IFS=$'\t' read -r _ model board_id running spi < <(grep '^BOARD' "$work/before")
[[ $model =~ ^[a-z0-9][a-z0-9_-]*$ ]] || die '펌웨어 번들의 보드 모델명을 확인할 수 없습니다.'
printf 'PCIe %s · 모델 %s · 보드 ID %s · 실행 FW %s · SPI FW %s\n' "$bdfs" "$model" "$board_id" "$running" "$spi"

if (( upgrade_if_older )); then
    [[ $running =~ ^[0-9]+(\.[0-9]+){2,3}$ && $spi =~ ^[0-9]+(\.[0-9]+){2,3}$ ]] ||
        die '실행 중인 펌웨어와 SPI 펌웨어 버전을 비교할 수 없습니다.'
    if [[ $(printf '%s\n' "$requested" "$running" | sort -V | head -n 1) == "$requested" &&
          $(printf '%s\n' "$requested" "$spi" | sort -V | head -n 1) == "$requested" ]]; then
        printf '실행 FW와 SPI FW가 모두 %s 이상입니다. 업데이트 생략.\n' "$requested"
        exit 0
    fi
fi

release_url=https://api.github.com/repos/tenstorrent/tt-system-firmware/releases
if [[ $requested == latest ]]; then release_url+=/latest; else release_url+="/tags/v$requested"; fi
download=(curl --proto '=https' --proto-redir '=https' --fail --silent --show-error --location --retry 3 --connect-timeout 15 --max-time 180)
"${download[@]}" "$release_url" -o "$work/release.json"
"$python" - "$work/release.json" "$model" "$requested" > "$work/asset" <<'PY'
import json
import re
import sys

with open(sys.argv[1]) as file:
    release = json.load(file)
model, requested = sys.argv[2:]
tag = release["tag_name"]
if release["draft"] or release["prerelease"] or not re.fullmatch(r"v\d+\.\d+\.\d+", tag):
    raise SystemExit("Expected an official stable release")
if requested != "latest" and tag != f"v{requested}":
    raise SystemExit("Release tag does not match the requested version")
product = re.sub(r"-\d+$", "", model)
name = f"{product}.fwbundle"
matches = [asset for asset in release["assets"] if asset["name"] == name]
if len(matches) != 1:
    raise SystemExit(f"No unique firmware bundle for {model} in {tag}")
asset = matches[0]
url = f"https://github.com/tenstorrent/tt-system-firmware/releases/download/{tag}/{name}"
digest = asset.get("digest") or ""
if asset["browser_download_url"] != url or not re.fullmatch(r"sha256:[a-f0-9]{64}", digest):
    raise SystemExit("Release download URL or SHA-256 could not be verified")
print(tag, url, digest[7:], sep="\t")
PY
IFS=$'\t' read -r tag url digest < "$work/asset"
bundle="$work/$model.fwbundle"
"${download[@]}" "$url" -o "$bundle"
printf '%s  %s\n' "$digest" "$bundle" | sha256sum --check

expected=$("$python" - "$bundle" "$tag" "$model" <<'PY'
import sys
from tt_flash.main import load_manifest
from tt_flash.flash import verify_package

archive, version = load_manifest(sys.argv[1])
with archive:
    board = sys.argv[3].upper()
    for name in ("image.bin", "mask.json"):
        if not archive.getmember(f"./{board}/{name}").isfile():
            raise SystemExit(f"Firmware bundle lacks {name} for board revision {board}")
    firmware = verify_package(archive, version).bundle_version
if ".".join(map(str,firmware[:3])) != sys.argv[2][1:]:
    raise SystemExit("Firmware manifest version does not match the release tag")
print(".".join(map(str,firmware)))
PY
)
printf '공식 번들 %s · 대상 FW %s · SHA-256 %s\n' "$url" "$expected" "$digest"

if [[ $running == "$expected" && $spi == "$expected" ]]; then
    printf '%s\n' '지정한 펌웨어가 이미 실행 중입니다.'
    exit 0
fi
if [[ $(printf '%s\n' "$expected" "$running" "$spi" | sort -V | tail -n 1) != "$expected" ]]; then
    die '이미 더 높은 펌웨어가 기록돼 있습니다. 이 스크립트는 업그레이드용입니다.'
fi
if (( ! apply )); then printf '%s\n' '사전 확인 완료'; exit 0; fi

check_idle
"$flash" --no-color --no-tty flash "$bundle" 2>&1 | tee "$work/flash.log"
grep -Fq 'FLASH SUCCESS' "$work/flash.log" || die '공식 도구에서 쓰기 완료를 확인할 수 없습니다.'
probe_board > "$work/after" || die '플래시 후 보드가 다시 인식되지 않았습니다.'
IFS=$'\t' read -r _ after_model after_id after_running after_spi < <(grep '^BOARD' "$work/after")
printf '업데이트 후 모델 %s · 보드 ID %s · 실행 FW %s · SPI FW %s\n' "$after_model" "$after_id" "$after_running" "$after_spi"
[[ $model == "$after_model" && $board_id == "$after_id" && $expected == "$after_running" && $expected == "$after_spi" ]] ||
    die '동일 보드에서 목표 펌웨어가 실행 및 SPI에 모두 기록됐는지 확인할 수 없습니다.'
printf '%s\n' 'Tenstorrent 펌웨어 업데이트 및 검증 완료'
