#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

kernel_pattern='^([0-9]+\.[0-9]+\.[0-9]+-[0-9]+)-([a-zA-Z][a-zA-Z0-9.+-]*)$'
grub_cfg=/boot/grub/grub.cfg

die() { printf '%s\n' "$*" >&2; exit 2; }

usage() {
    cat <<'EOF'
Ubuntu 커널 관리
  bash setup/manage-kernels.sh                      대화형 메뉴
  bash setup/manage-kernels.sh list                 설치된 커널 표시
  sudo bash setup/manage-kernels.sh install VERSION    저장소에서 지정 버전 설치
  sudo bash setup/manage-kernels.sh boot VERSION       다음 부팅에만 사용할 커널 선택
  sudo bash setup/manage-kernels.sh remove VERSION [--dry-run|--yes]
  sudo bash setup/manage-kernels.sh cleanup [--dry-run|--yes]

VERSION은 6.8.0-100-generic처럼 uname -r 형식으로 지정합니다.
일괄 정리는 실행 중인 커널만 보관합니다.
삭제 전 실제 APT 삭제 계획을 확인할 수 있습니다.
EOF
}

installed_kernel_packages() {
    dpkg-query -W -f='${db:Status-Status}\t${Package}\n' 'linux-*' 2>/dev/null |
        awk '$1=="installed" {print $2}'
}

installed_kernels() {
    local package release
    while IFS= read -r package; do
        case "$package" in
            linux-image-unsigned-*) release=${package#linux-image-unsigned-} ;;
            linux-image-*) release=${package#linux-image-} ;;
            *) continue ;;
        esac
        if [[ $release =~ $kernel_pattern ]]; then printf '%s\n' "$release"; fi
    done | sort -Vu
}

list_kernels() {
    local current=$1 release
    printf '실행 중인 커널 %s\n' "$current"
    for release in "${@:2}"; do
        if [[ $release == "$current" ]]; then
            printf '%s  [실행 중]\n' "$release"
        else
            printf '%s\n' "$release"
        fi
    done
}

apt_candidate() {
    apt-cache policy "$1" | awk '/^[[:space:]]*Candidate:/ && $2!="(none)" {found=1} END{exit !found}'
}

install_kernel() {
    local release=$1 extra="linux-modules-extra-$1"
    local -a packages=("linux-image-$release" "linux-modules-$release" "linux-headers-$release")
    apt-get -o APT::Update::Error-Mode=any update
    local package
    for package in "${packages[@]}"; do
        apt_candidate "$package" || die "설정된 Ubuntu 저장소에서 패키지를 찾을 수 없습니다. $package"
    done
    if apt_candidate "$extra"; then packages+=("$extra"); fi
    apt-get install -y -- "${packages[@]}"
    printf '설치 완료 · 다음 부팅 커널을 지정하려면 boot %s 실행\n' "$release"
}

grub_entry_for_kernel() {
    local release=$1
    awk -F"'" -v release="$release" '
        /^[[:space:]]*submenu[[:space:]]/ && index($4,"gnulinux-advanced-")==1 {submenu=$4; next}
        /^[[:space:]]*menuentry[[:space:]]/ && index($4,"gnulinux-" release "-advanced-")==1 {
            print (submenu=="" ? "" : submenu ">") $4
            exit
        }' "$grub_cfg"
}

boot_kernel() {
    local release=$1 entry
    [[ -r $grub_cfg ]] || die "GRUB 메뉴를 읽을 수 없습니다. $grub_cfg"
    entry=$(grub_entry_for_kernel "$release")
    [[ -n $entry ]] || die "GRUB에서 해당 커널의 일반 부팅 항목을 찾을 수 없습니다. $release"
    grub-reboot "$entry"
    printf '다음 부팅에 사용할 커널을 지정했습니다. %s\n' "$release"
}

kernel_removal_packages() {
    local package release abi other shared
    while IFS= read -r package; do
        for release in "${targets[@]}"; do
            case "$package" in
                linux-image-"$release"|linux-image-unsigned-"$release"|linux-headers-"$release"|\
                linux-modules-*-"$release"|linux-modules-"$release"|linux-objects-*-"$release"|\
                linux-signatures-*-"$release"|linux-tools-"$release"|linux-cloud-tools-"$release"|\
                linux-image-"$release"-dbgsym)
                    printf '%s\n' "$package"
                    break ;;
            esac
            [[ $release =~ $kernel_pattern ]]
            abi=${BASH_REMATCH[1]}
            case "$package" in
                linux-headers-"$abi"|linux-tools-"$abi"|linux-cloud-tools-"$abi")
                    shared=0
                    for other in "${retained[@]}"; do
                        if [[ $other == "$abi"-* ]]; then shared=1; break; fi
                    done
                    if (( ! shared )); then printf '%s\n' "$package"; break; fi ;;
            esac
        done
    done
}

clear_removed_grub_entries() {
    local entries key value release
    local -a keys=()
    entries=$(grub-editenv - list 2>/dev/null) || return 0
    while IFS== read -r key value; do
        case "$key" in next_entry|saved_entry|prev_saved_entry) ;; *) continue ;; esac
        for release in "$@"; do
            if [[ $value == *"gnulinux-$release-"* || $value == *"Linux $release" ||
                  $value == *"Linux $release ("* ]]; then
                keys+=("$key")
                break
            fi
        done
    done <<< "$entries"
    if (( ${#keys[@]} )); then grub-editenv - unset "${keys[@]}"; fi
}

purge_kernels() {
    local mode=$1 requested=$2 confirmation=$3 release plan action package answer
    local -a targets=() retained=() packages=()
    local -A allowed=()
    local -a apt_options=(-o APT::Get::AutomaticRemove=false)
    if [[ $mode == remove && $requested == "$running" ]]; then
        die "실행 중인 커널은 삭제할 수 없습니다. $requested"
    fi
    for release in "${kernels[@]}"; do
        if [[ ( $mode == cleanup && $release != "$running" ) || ( $mode == remove && $release == "$requested" ) ]]; then
            targets+=("$release")
        else
            retained+=("$release")
        fi
    done
    if (( ! ${#targets[@]} )); then printf '삭제할 미사용 커널이 없습니다.\n'; return; fi
    mapfile -t packages < <(installed_kernel_packages | kernel_removal_packages | sort -u)
    (( ${#packages[@]} )) || die '삭제할 커널 패키지를 찾을 수 없습니다.'
    for package in "${packages[@]}"; do allowed[$package]=1; done

    printf '삭제 대상 커널\n'
    printf '  %s\n' "${targets[@]}"
    printf '보관할 커널\n'
    printf '  %s\n' "${retained[@]}"
    plan=$(apt-get -s "${apt_options[@]}" purge -- "${packages[@]}") || die 'APT 삭제 계획을 계산할 수 없습니다.'
    while read -r action package; do
        if [[ $action == Inst || -z ${allowed[${package%%:*}]:-} ]]; then
            die "APT가 삭제 대상 외의 패키지를 변경하려고 합니다. $package"
        fi
    done < <(awk '$1=="Remv" || $1=="Purg" || $1=="Inst" {print $1,$2}' <<< "$plan")
    printf '%s\n' "$plan"
    if [[ $confirmation == --dry-run ]]; then return; fi
    if [[ $confirmation != --yes ]]; then
        if [[ ! -t 0 ]]; then die '대화형 실행 또는 --yes를 지정하세요.'; fi
        read -r -p '위 커널을 삭제하려면 y를 입력하세요. ' answer || return 0
        if [[ $answer != y && $answer != Y ]]; then printf '삭제를 취소했습니다.\n'; return; fi
    fi
    apt-get -y "${apt_options[@]}" purge -- "${packages[@]}" || return
    clear_removed_grub_entries "${targets[@]}"
}

kernel_menu() {
    [[ -t 0 ]] || { usage; return 2; }
    local choice release
    list_kernels "$running" "${kernels[@]}"
    printf '\n1) 설치\n2) 버전 지정 삭제\n3) 미사용 버전 일괄 삭제\n4) 다음 부팅 커널 선택\n0) 종료\n'
    read -r -p '선택 ' choice || return 0
    case "$choice" in
        1|2|4)
            read -r -p '커널 버전 ' release || return 0
            case "$choice" in
                1) main install "$release" ;;
                2) main remove "$release" ;;
                4) main boot "$release" ;;
            esac ;;
        3) main cleanup ;;
        0) return 0 ;;
        *) die '메뉴 번호를 확인하세요.' ;;
    esac
}

main() {
    local command=${1:-menu} release= confirmation= running candidate
    local -a kernels=()
    case "$command" in
        --help|-h) usage; return 0 ;;
        menu) (( $# <= 1 )) || die '인자를 확인하세요.' ;;
        list) (( $# == 1 )) || die 'list에는 별도 인자가 없습니다.' ;;
        install|boot|remove)
            release=${2:-}
            [[ $release =~ $kernel_pattern ]] || die 'uname -r 형식의 전체 커널 버전을 지정하세요.'
            if [[ $command == remove ]]; then
                (( $# <= 3 )) || die '인자를 확인하세요.'
                confirmation=${3:-}
            else
                (( $# == 2 )) || die '인자를 확인하세요.'
            fi ;;
        cleanup) (( $# <= 2 )) || die '인자를 확인하세요.'; confirmation=${2:-} ;;
        *) usage >&2; return 2 ;;
    esac
    case "$confirmation" in ''|--dry-run|--yes) ;; *) die '삭제 옵션을 확인하세요.' ;; esac

    local ID=
    source /etc/os-release
    [[ $ID == ubuntu ]] || die '이 스크립트는 Ubuntu APT·GRUB 환경용입니다.'
    running=$(uname -r)
    if [[ $command == menu || $command == list ]]; then
        mapfile -t kernels < <(installed_kernel_packages | installed_kernels)
        if [[ $command == menu ]]; then kernel_menu; else list_kernels "$running" "${kernels[@]}"; fi
        return
    fi
    if (( EUID != 0 )); then exec sudo -- bash "${BASH_SOURCE[0]}" "$@"; fi

    local lock
    exec {lock}> /run/lock/manycore-kernel-manager.lock
    flock -n "$lock" || die '다른 커널 관리 작업이 진행 중입니다.'
    if [[ $command == install ]]; then install_kernel "$release"; return; fi
    mapfile -t kernels < <(installed_kernel_packages | installed_kernels)
    if [[ $command != cleanup ]]; then
        for candidate in "${kernels[@]}"; do
            if [[ $candidate == "$release" ]]; then break; fi
        done
        [[ ${candidate:-} == "$release" ]] || die "설치된 커널을 찾을 수 없습니다. $release"
    fi
    if [[ $command == boot ]]; then boot_kernel "$release"; return; fi
    for candidate in "${kernels[@]}"; do
        if [[ $candidate == "$running" ]]; then break; fi
    done
    [[ ${candidate:-} == "$running" ]] || die '실행 중인 커널을 APT 목록에서 확인할 수 없습니다.'
    purge_kernels "$command" "$release" "$confirmation"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
