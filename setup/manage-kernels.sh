#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
source "$(dirname -- "${BASH_SOURCE[0]}")/../inspection-lib/version-menu.sh"

kernel_pattern='^([0-9]+\.[0-9]+\.[0-9]+-[0-9]+)-([a-zA-Z][a-zA-Z0-9.+-]*)$'
grub_cfg=/boot/grub/grub.cfg

die() { printf '%s\n' "$*" >&2; exit 2; }

usage() {
    cat <<'EOF'
Ubuntu 커널 관리
  bash setup/manage-kernels.sh                      대화형 메뉴
  bash setup/manage-kernels.sh list                 설치된 커널 표시
  sudo bash setup/manage-kernels.sh install [VERSION]  저장소에서 선택한 버전 설치
  sudo bash setup/manage-kernels.sh boot [VERSION]     다음 부팅에만 사용할 커널 선택
  sudo bash setup/manage-kernels.sh remove [VERSION] [--dry-run|--yes]
  sudo bash setup/manage-kernels.sh cleanup [--dry-run|--yes]

VERSION을 생략하면 대화형 터미널에서 -generic 커널을 ↑/↓와 Enter로 선택합니다. q는 취소입니다.
VERSION은 6.8.0-100-generic처럼 uname -r 형식으로 지정합니다.
일괄 정리는 실행 중인 커널만 보관합니다.
HWE 커널 정리 시 실행 중인 커널과 GA 업데이트 패키지가 일치하면 GA로 전환합니다.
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

available_kernels() {
    local names package release
    local -a candidates=()
    names=$(apt-cache pkgnames linux-image-) || return
    while IFS= read -r package; do
        [[ $package == linux-image-*-generic ]] || continue
        release=${package#linux-image-}
        if [[ $release =~ $kernel_pattern ]]; then
            candidates+=("$package" "linux-modules-$release" "linux-headers-$release")
        fi
    done <<< "$names"
    (( ${#candidates[@]} )) || return 0
    apt-cache policy "${candidates[@]}" | awk '
        /^[^[:space:]].*:$/ {name=$0; sub(/:$/, "", name); sub(/:[^:]+$/, "", name)}
        $1=="Candidate:" && $2!="(none)" {available[name]=1}
        END {
            for (name in available) if (name ~ /^linux-image-/) {
                release=substr(name,13)
                if (("linux-modules-" release) in available && ("linux-headers-" release) in available)
                    print release
            }
        }' | sort -Vru
}

install_kernel() {
    local release=$1 extra="linux-modules-extra-$1"
    local -a packages=("linux-image-$release" "linux-modules-$release" "linux-headers-$release")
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
                linux-modules-*-"$release"|linux-modules-"$release"|linux-main-modules-*-"$release"|linux-objects-*-"$release"|\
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

ga_candidate_for_running_kernel() {
    local running=$1 candidate dependencies
    candidate=$(apt-cache policy linux-generic | awk '$1=="Candidate:" && !found++ {print $2}') || return
    [[ -n $candidate && $candidate != '(none)' ]] || return 1
    dependencies=$(apt-cache depends linux-image-generic linux-headers-generic) || return
    awk -v running="$running" '
        /^[^[:space:]]/ {package=$1; sub(/:[^:]+$/, "", package)}
        $1=="Depends:" {
            dependency=$2; sub(/:[^:]+$/, "", dependency)
            if (package=="linux-image-generic" && dependency=="linux-image-" running) image=1
            if (package=="linux-headers-generic" && dependency=="linux-headers-" running) headers=1
        }
        END {exit !(image && headers)}
    ' <<< "$dependencies" || return
    printf '%s\n' "$candidate"
}

purge_kernels() {
    local mode=$1 requested=$2 confirmation=$3 release plan action package answer ga_version abi
    local -a targets=() retained=() packages=() transaction=() hwe_meta=()
    local -A allowed=() allowed_installs=()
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
    transaction=(purge -- "${packages[@]}")
    plan=$(apt-get -s "${apt_options[@]}" "${transaction[@]}") || die 'APT 삭제 계획을 계산할 수 없습니다.'

    while read -r action package; do
        [[ $action == Remv || $action == Purg ]] || continue
        package=${package%%:*}
        case "$package" in
            "linux-generic-hwe-$VERSION_ID"|"linux-image-generic-hwe-$VERSION_ID"|"linux-headers-generic-hwe-$VERSION_ID")
                hwe_meta+=("$package")
                ;;
        esac
    done < <(awk '$1=="Remv" || $1=="Purg" {print $1,$2}' <<< "$plan")

    if (( ${#hwe_meta[@]} )); then
        ga_version=$(ga_candidate_for_running_kernel "$running") ||
            die "실행 중인 커널 $running 과 GA 업데이트 후보가 일치하지 않아 HWE 자동 전환을 중단했습니다."
        abi=${running%-*}
        for package in linux-generic linux-image-generic linux-headers-generic \
            "linux-image-$running" "linux-modules-$running" "linux-modules-extra-$running" \
            "linux-headers-$running" "linux-headers-$abi"; do
            allowed_installs[$package]=1
        done
        transaction=(--no-install-recommends --purge install -- "linux-generic=$ga_version")
        for package in "${packages[@]}" "${hwe_meta[@]}"; do
            allowed[$package]=1
            transaction+=("$package-")
        done
        plan=$(apt-get -s "${apt_options[@]}" "${transaction[@]}") ||
            die 'GA 전환과 이전 커널 삭제 계획을 계산할 수 없습니다.'
        printf '커널 업데이트 경로 전환 HWE → GA (linux-generic %s)\n' "$ga_version"
    fi

    while read -r action package; do
        package=${package%%:*}
        if [[ $action == Inst ]]; then
            [[ -n ${allowed_installs[$package]:-} ]] ||
                die "APT가 삭제 대상 외의 패키지를 변경하려고 합니다. $package"
        else
            [[ -n ${allowed[$package]:-} ]] ||
                die "APT가 삭제 대상 외의 패키지를 변경하려고 합니다. $package"
        fi
    done < <(awk '$1=="Remv" || $1=="Purg" || $1=="Inst" {print $1,$2}' <<< "$plan")
    printf '%s\n' "$plan"
    if [[ $confirmation == --dry-run ]]; then return; fi
    if [[ $confirmation != --yes ]]; then
        if [[ ! -t 0 ]]; then die '대화형 실행 또는 --yes를 지정하세요.'; fi
        read -r -p '위 APT 작업을 실행하려면 y를 입력하세요. ' answer || return 0
        if [[ $answer != y && $answer != Y ]]; then printf '삭제를 취소했습니다.\n'; return; fi
    fi
    apt-get -y "${apt_options[@]}" "${transaction[@]}" || return
    clear_removed_grub_entries "${targets[@]}"
}

kernel_menu() {
    [[ -t 0 ]] || { usage; return 2; }
    local choice release
    local -a generic=()
    for release in "${kernels[@]}"; do
        if [[ $release == *-generic ]]; then generic+=("$release"); fi
    done
    list_kernels "$running" "${generic[@]}"
    printf '\n1) 설치\n2) 버전 지정 삭제\n3) 미사용 버전 일괄 삭제\n4) 다음 부팅 커널 선택\n0) 종료\n'
    read -r -p '선택 ' choice || return 0
    case "$choice" in
        1) main install ;;
        2) main remove ;;
        3) main cleanup ;;
        4) main boot ;;
        0) return 0 ;;
        *) die '메뉴 번호를 확인하세요.' ;;
    esac
}

main() {
    local command=${1:-menu} release= confirmation= running candidate listing
    local -a kernels=() choices=()
    case "$command" in
        --help|-h) usage; return 0 ;;
        menu) (( $# <= 1 )) || die '인자를 확인하세요.' ;;
        list) (( $# == 1 )) || die 'list에는 별도 인자가 없습니다.' ;;
        install|boot|remove)
            release=${2:-}
            if [[ $command == remove ]]; then
                (( $#<=3 )) || die '인자를 확인하세요.'
                confirmation=${3:-}
                if (( $#==2 )) && [[ $release == --dry-run || $release == --yes ]]; then
                    confirmation=$release
                    release=
                fi
            else
                (( $#<=2 )) || die '인자를 확인하세요.'
            fi
            if [[ -n $release ]]; then
                [[ $release =~ $kernel_pattern ]] || die 'uname -r 형식의 전체 커널 버전을 지정하세요.'
            elif [[ ! -t 0 ]]; then
                die '대화형 터미널에서 버전을 선택하거나 명령에 VERSION을 지정하세요.'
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
    if [[ $command == install ]]; then
        apt-get -o APT::Update::Error-Mode=any update
        if [[ -z $release ]]; then
            listing=$(available_kernels) || die '저장소에서 커널 버전을 조회할 수 없습니다.'
            [[ -n $listing ]] || die '저장소에서 설치할 수 있는 generic 커널을 찾을 수 없습니다.'
            mapfile -t choices <<< "$listing"
            release=$(choose_version '설치할 Ubuntu 커널' "${choices[@]}") || return 0
        fi
        install_kernel "$release"
        return
    fi
    mapfile -t kernels < <(installed_kernel_packages | installed_kernels)
    if [[ $command != cleanup && -z $release ]]; then
        local prompt='다음 부팅에 사용할 커널'
        for candidate in "${kernels[@]}"; do
            [[ $candidate == *-generic ]] || continue
            if [[ $command != remove || $candidate != "$running" ]]; then choices+=("$candidate"); fi
        done
        if [[ $command == remove ]]; then
            prompt='삭제할 커널'
            if (( ! ${#choices[@]} )); then printf '삭제할 미사용 generic 커널이 없습니다.\n'; return 0; fi
        fi
        (( ${#choices[@]} )) || die '설치된 generic 커널을 찾을 수 없습니다.'
        mapfile -t choices < <(printf '%s\n' "${choices[@]}" | sort -Vr)
        release=$(choose_version "$prompt" "${choices[@]}") || return 0
    fi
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
