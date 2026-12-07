choose_version() {
    local title=$1 key first=0 selected=0 rows index
    shift
    local -a versions=("$@")
    rows=${#versions[@]}
    if (( rows > 8 )); then rows=8; fi

    printf '\n%s. Up/Down to move, Enter to select, q to cancel.\n' "$title" >&2
    while true; do
        for ((index = first; index < first + rows; index++)); do
            if (( index == selected )); then
                printf '\033[2K\r> \033[7m%s\033[0m  (%d/%d)\n' "${versions[index]}" "$((index + 1))" "${#versions[@]}" >&2
            else
                printf '\033[2K\r  %s\n' "${versions[index]}" >&2
            fi
        done
        read -rsn1 key || return 1
        case $key in
            '') printf '%s\n' "${versions[selected]}"; return 0 ;;
            q|Q) return 1 ;;
            $'\e')
                read -rsn2 -t 0.2 key || return 1
                case $key in
                    '[A'|'OA') if (( selected > 0 )); then selected=$((selected - 1)); fi ;;
                    '[B'|'OB') if (( selected + 1 < ${#versions[@]} )); then selected=$((selected + 1)); fi ;;
                esac
                ;;
        esac
        if (( selected < first )); then first=$selected; fi
        if (( selected >= first + rows )); then first=$((selected - rows + 1)); fi
        printf '\033[%dA' "$rows" >&2
    done
}
