# Track packages newly installed by setup and filter the full package export for review.
package_origin_dir() {
    local machine
    IFS= read -r machine < /etc/machine-id || return
    [[ $machine =~ ^[a-f0-9]{32}$ ]] || return 1
    printf '%s/package-origins/%s\n' "$manycore_build_dir" "$machine"
}

# Read the complete DB once: a failed single-package query is not evidence
# that the package is absent. All callers use pipefail.
installed_package_rows() {
    local family=${1:-}
    if [[ -z $family ]]; then
        if [[ -r /var/lib/dpkg/status ]]; then family=apt; else family=rpm; fi
    fi
    case $family in
        apt) dpkg-query -W -f='${db:Status-Status}\t${Package}\t${Architecture}\t${Version}\n' |
            awk -F '\t' '$1=="installed" {print $2 "\t" $3 "\t" $4}' ;;
        rpm) rpm -qa --qf '%{NAME}\t%{ARCH}\t%{VERSION}-%{RELEASE}\n' ;;
        *) return 2 ;;
    esac
}

installed_package_keys() {
    installed_package_rows | cut -f1,2 | LC_ALL=C sort -u
}

begin_package_tracking() {
    local directory
    directory=$(package_origin_dir) || return
    ensure_manycore_dir "$manycore_storage_root" || return
    ensure_manycore_dir "$manycore_build_dir" || return
    ensure_manycore_dir "$manycore_build_dir/package-origins" || return
    ensure_manycore_dir "$directory" || return
    exec {package_origin_lock}< "$directory" || return
    if ! flock -x -w 10 "$package_origin_lock"; then
        exec {package_origin_lock}<&-
        return 1
    fi
    package_before=$(mktemp -- "$directory/.before.XXXXXXXX") || package_before=
    if [[ -z $package_before ]] || ! installed_package_keys > "$package_before"; then
        if [[ -n $package_before ]]; then rm -f -- "$package_before"; fi
        package_before=
        exec {package_origin_lock}<&-
        return 1
    fi
}

update_package_origin() (
    local before=$1 directory ledger after merged state=/dev/null
    directory=${before%/*}
    ledger="$directory/inspection-installed.tsv"
    after=$(mktemp -- "$directory/.after.XXXXXXXX") || return
    merged=$(mktemp -- "$directory/.ledger.XXXXXXXX") || { rm -f -- "$after"; return 1; }
    trap 'rm -f -- "$after" "$merged"' EXIT
    if [[ -r $ledger ]]; then state=$ledger; fi
    installed_package_keys > "$after" &&
        LC_ALL=C comm -13 -- "$before" "$after" | LC_ALL=C sort -u -- "$state" - > "$merged" &&
        chmod 0644 -- "$merged" && mv -fT -- "$merged" "$ledger"
)

finish_package_tracking() {
    local rc=0
    [[ -n ${package_before:-} ]] || return 0
    update_package_origin "$package_before" || rc=$?
    rm -f -- "$package_before"
    package_before=
    exec {package_origin_lock}<&-
    if (( rc )); then printf '검수 설치 패키지 이력을 기록하지 못했습니다.\n' >&2; fi
    return "$rc"
}

installer_package_keys() {
    local file=$1
    if [[ $file == *.gz ]]; then gzip -cd -- "$file"; else cat -- "$file"; fi |
        awk -v RS='' -F '\n' '
            {
                name=arch=status=""
                for(i=1;i<=NF;i++) {
                    if ($i ~ /^Package: /) name=substr($i,10)
                    if ($i ~ /^Architecture: /) arch=substr($i,15)
                    if ($i ~ /^Status: /) status=substr($i,9)
                }
                if (name!="" && arch!="" && status=="install ok installed") print name "\t" arch
            }'
}

collect_additional_packages() {
    local inventory=$1 work=$2 id=34_additional_packages path=attachments/additional-packages.tsv
    local baseline="$work/os-package-keys" ledger=/dev/null directory file inventory_header
    local baseline_source= tracking='기록 없음' body count
    IFS= read -r inventory_header < "$inventory" || return
    : > "$baseline"
    if [[ -n ${MANYCORE_OS_BASELINE:-} ]]; then
        if [[ ! -r $MANYCORE_OS_BASELINE ]] ||
            [[ $(head -n 1 -- "$MANYCORE_OS_BASELINE") != "$inventory_header" ]] ||
            ! awk -F '\t' 'NR>2 && NF==4 {print $1 "\t" $3}' "$MANYCORE_OS_BASELINE" > "$baseline" ||
            [[ ! -s $baseline ]]; then
            write_result "$id" error 'OS 기준 목록을 읽을 수 없습니다. 같은 배포판·버전의 패키지 내보내기 파일을 지정하세요.'
            return 0
        fi
        baseline_source='지정한 OS 기준 목록'
    elif [[ $inventory_header == $'# package-inventory-v1\tapt\t'* ]]; then
        for file in /var/log/installer/initial-status.gz /var/log/installer/initial-status; do
            [[ -r $file ]] || continue
            if installer_package_keys "$file" > "$baseline" && [[ -s $baseline ]]; then
                baseline_source='OS 설치 당시 패키지 목록'
                break
            fi
        done
    fi
    if [[ -z $baseline_source ]]; then : > "$baseline"; fi
    if [[ $inventory_header == $'# package-inventory-v1\tapt\t'* ]] && command -v dpkg-query >/dev/null; then
        dpkg-query -W -f='${db:Status-Status}\t${Package}\t${Architecture}\t${Priority}\n' |
            awk -F '\t' '$1=="installed" && $4 ~ /^(required|important|standard)$/ {print $2 "\t" $3}' >> "$baseline" || :
    fi
    if directory=$(package_origin_dir) && [[ -r $directory/inspection-installed.tsv ]]; then
        ledger="$directory/inspection-installed.tsv"
        tracking='기록된 검수 설치분 제외'
    fi
    if ! awk -F '\t' -v baseline="${baseline_source:-missing}" '
        function standard_package(name) {
            # Distribution, boot, locale, and desktop input-method packages.
            if (name ~ /^(ubuntu($|-)|linux-(base|generic|virtual|firmware|image|headers|modules|tools)(-|$)|kernel(-|$)|grub($|-)|shim($|-)|language-pack-|language-support-|locales($|-)|gpg-pubkey$)/) return 1
            if (name ~ /^(ibus($|-)|m17n-db$|lib(chewing|m17n|marisa|opencc|otf|pinyin)[0-9.-]*(-data)?$|w(british|american)$)/) return 1
            if (name ~ /^(rocky-(release|repos|gpg-keys)|redhat-release(-eula)?|basesystem|filesystem)$/) return 1
            # Base shell, account, networking, package management, and editor tools.
            if (name ~ /^(adduser|apt|apt-utils|base-files|base-passwd|bash|bsdutils|coreutils|dash|diffutils|dpkg|efibootmgr|findutils|grep|gzip|hostname|init|login|mawk|passwd|procps(-ng)?|sed|sudo(-ldap)?|tar|util-linux|xz-utils)$/) return 1
            if (name ~ /^(vim($|-)|ncurses($|-)|openssh($|-)|systemd($|-)|ca-certificates($|-)|gnupg($|[0-9]|-)|iproute2?$)/) return 1
            # Tools and runtimes provisioned by the inspection setup.
            if (name ~ /^(bind(-9)?-utils|bind9-dnsutils|build-essential|curl|dkms|dmidecode|ethtool|fio|git|htop|ifupdown-extra|infiniband-diags|ipmitool|jq|lm[-_]sensors|lshw|make|net-tools|nvme-cli|pciutils|sg3-utils|smartmontools|stress(-ng)?|sysstat|tmux|unzip|usbutils)$/) return 1
            if (name ~ /^(gcc(-[0-9]+|-c\+\+|-aarch64-linux-gnu)?|g\+\+(-[0-9]+)?|libclang-dev|python3(\.[0-9]+)?(-(minimal|venv|pip|distutils))?|python3-netifaces)$/) return 1
            if (name ~ /^(docker($|-)|containerd(\.io)?$|pigz$|cuda($|-)|libnccl|libnvidia-|nvidia-(container|driver|open|dkms|kernel|compute-utils|utils|modprobe|persistenced|prime|settings)(-|$)|kmod-nvidia-|storcli(64)?$|tenstorrent-|tt-smi$|tt-burnin$|furiosa-)/) return 1
            return 0
        }
        FILENAME==ARGV[1] || FILENAME==ARGV[2] {excluded[$1 SUBSEP $2]=1; next}
        FNR<=2 {print; next}
        standard_package($1) {next}
        !(($1 SUBSEP $3) in excluded) && (baseline!="missing" || $4=="manual") {print}
    ' "$baseline" "$ledger" "$inventory" > "$run_dir/$path"; then
        write_result "$id" error '추가 패키지 목록 생성 실패'
        return 0
    fi
    count=$(( $(wc -l < "$run_dir/$path") - 2 ))
    if [[ -z $baseline_source ]]; then
        if awk -F '\t' 'NR>2 && $4!="unknown" {known=1} END {exit !known}' "$inventory"; then
            baseline_source='OS 기준 목록 없음 · 수동 설치 후보만 표시'
        else
            baseline_source='OS 기준 목록과 패키지 설치 사유를 확인할 수 없음'
        fi
    fi
    body=$(printf '분류 기준 %s\n공통 제외 OS 기본 도구 및 검수용 패키지\n검수 설치 이력 %s\n표시 항목 %s개\n\n' "$baseline_source" "$tracking" "$count")
    if (( count )); then
        body+=$'\n\n'"$(awk -F '\t' 'BEGIN {print "패키지 | 버전 | 아키텍처"} NR>2 {print $1 " | " $2 " | " $3}' "$run_dir/$path")"
    else
        body+=$'\n\n''표시할 추가 패키지가 없습니다.'
    fi
    write_result "$id" collected "$body" "$path" '' \
        "$(jq -cn --arg path "$path" --argjson size "$(stat -c %s -- "$run_dir/$path")" \
            '[{path:$path,filename:"additional-packages.tsv",media_type:"text/tab-separated-values",size_bytes:$size}]')"
}
