# Prepare Python tooling only when the shared Tenstorrent environment needs it.
ensure_tt_python() {
    local needs_git=${1:-0}
    local -a packages=()
    if ! python3 -c 'import ensurepip, venv' >/dev/null 2>&1; then packages+=(python3-venv); fi
    if (( needs_git )) && ! command -v git >/dev/null; then packages+=(git); fi
    if (( ${#packages[@]} )); then
        apt-get -o APT::Update::Error-Mode=any update || return
        DEBIAN_FRONTEND=noninteractive apt-get install -y "${packages[@]}"
    fi
}
