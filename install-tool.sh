#!/usr/bin/env bash
#
# install-tool.sh - Install or update a tool from its GitHub release
#
# Compatibility: Linux (x86_64), Git Bash on Windows
# Requirements: bash 4+, curl, jq, sha256sum, enhanced getopt,
#               tar (Linux) or unzip (Windows); pwsh for Start-menu shortcuts
#
# Usage: install-tool.sh [OPTIONS] OWNER/REPO [VERSION]
#        Use -h or --help for detailed usage
#
# Version: 1.1.1
# Author: Mathias Koch
# Date: 2026-12-21

set -Eeuo pipefail
IFS=$'\n\t'

readonly SCRIPT_NAME="install-tool.sh"
readonly SCRIPT_VERSION="1.1.1"
readonly API_URL="https://api.github.com"

# Options
DRY_RUN=0
VERBOSE=0
FORCE=0
KIND=""
RESTART=0
MODE="release"
FROM_FILE=""
NAME=""
REPO=""
VERSION=""

# Platform (set by detect_platform)
OS_KIND=""
TARGET=""
EXE=""
ARCHIVE_EXT=""
BIN_DIR=""
APP_ROOT=""
DATA_HOME=""

# Working state
TMP_DIR=""
AUTH_HEADER=""
INSTALL_KIND=""
REMOVE_KIND=""

# Colours for output, only on a terminal
if [[ -t 1 && -t 2 ]]; then
    readonly COLOUR_RESET='\033[0m'
    readonly COLOUR_GREEN='\033[0;32m'
    readonly COLOUR_YELLOW='\033[1;33m'
    readonly COLOUR_RED='\033[0;31m'
    readonly COLOUR_BLUE='\033[0;34m'
else
    readonly COLOUR_RESET='' COLOUR_GREEN='' COLOUR_YELLOW='' COLOUR_RED='' COLOUR_BLUE=''
fi

info() {
    printf "${COLOUR_BLUE}•${COLOUR_RESET} %s\n" "$*"
}

success() {
    printf "${COLOUR_GREEN}✓${COLOUR_RESET} %s\n" "$*"
}

warning() {
    printf "${COLOUR_YELLOW}⚠${COLOUR_RESET} %s\n" "$*" >&2
}

# Print an error to STDERR and exit 1.
error() {
    printf "${COLOUR_RED}✗${COLOUR_RESET} %s\n" "$*" >&2
    exit 1
}

verbose() {
    if [[ $VERBOSE -eq 1 ]]; then
        printf "${COLOUR_BLUE}→${COLOUR_RESET} %s\n" "$*"
    fi
    return 0
}

show_help() {
    cat <<EOF
Usage: $SCRIPT_NAME [OPTIONS] OWNER/REPO [VERSION]
       $SCRIPT_NAME [OPTIONS] --from-file FILE
       $SCRIPT_NAME [OPTIONS] --all
       $SCRIPT_NAME --list

Install or update a tool from the archive of its GitHub release. The archive
for this platform is selected by its target triple, verified against the
SHA-256 digest GitHub reports for the asset (or the release's SHA256SUMS),
and installed per user, without admin rights:

  CLI tool         ~/.local/bin/<binary>
  App              Windows: %LOCALAPPDATA%\\Programs\\<binary>\\ plus a
                   Start-menu shortcut
                   Linux:   ~/.local/bin/<binary> plus the archive's share/
                   files in \${XDG_DATA_HOME:-~/.local/share}

The kind is taken from --app or --cli, otherwise from an existing
installation, otherwise from the install-tool.json in the release archive;
without any of these the tool is installed as a CLI tool. --app or --cli
against an existing installation of the other kind moves the tool: the new
kind is installed and the old installation removed.

A running executable is renamed out of the way, so updates never need to
stop a process first. Each installation writes a receipt, which --all and
--list use.

Arguments:
  OWNER/REPO           GitHub repository, e.g. MathiasCodes/repmon-rust
  VERSION              Release version, e.g. 1.2.0 or v1.2.0 (default: latest)

Options:
  -a, --app            Install as an app, overriding the kind found otherwise
  -c, --cli            Install as a CLI tool, overriding the kind found
                       otherwise
  -r, --restart        Restart the tool afterwards if it was running
  -F, --from-file FILE Install a locally built binary instead of a release
  -N, --name NAME      Binary name, if it cannot be derived from the asset
                       or file name
  -A, --all            Update every tool that has a receipt
  -l, --list           List installed tools and exit
  -f, --force          Reinstall even if the version is already installed
  -n, --dry-run        Download and verify, but change nothing
  -v, --verbose        Enable verbose output
  -h, --help           Show this help message and exit
  -V, --version        Show version and exit

Environment:
  GH_TOKEN, GITHUB_TOKEN  Token for private repositories; otherwise the
                          token stored by Git's credential helper for
                          github.com is used if there is one
  INSTALL_TOOL_BIN_DIR    Directory for binaries (default: ~/.local/bin)
  INSTALL_TOOL_APP_DIR    Windows app root (default: %LOCALAPPDATA%\\Programs)
  XDG_DATA_HOME           Linux data directory for share/ files

Examples:
  $SCRIPT_NAME MathiasCodes/repmon-rust
  $SCRIPT_NAME MathiasCodes/repmon-rust 1.2.0
  $SCRIPT_NAME --restart MathiasCodes/vpn-watch
  $SCRIPT_NAME --from-file target/docker-windows/release/vpn-watch.exe
  $SCRIPT_NAME --cli MathiasCodes/repmon-rust
  $SCRIPT_NAME --all
EOF
}

show_usage() {
    printf 'Usage: %s [OPTIONS] OWNER/REPO [VERSION]\n' "$SCRIPT_NAME" >&2
    printf "Try '%s --help' for more information.\n" "$SCRIPT_NAME" >&2
    exit 2
}

show_version() {
    printf '%s version %s\n' "$SCRIPT_NAME" "$SCRIPT_VERSION"
}

cleanup() {
    if [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]]; then
        rm -rf -- "$TMP_DIR"
    fi
    return 0
}

parse_options() {
    local parsed rc=0
    getopt -T >/dev/null 2>&1 || rc=$?
    if [[ $rc -ne 4 ]]; then
        error "enhanced getopt (util-linux) is required"
    fi
    parsed=$(getopt -o acrF:N:Alfnvh --long app,cli,restart,from-file:,name:,all,list,force,dry-run,verbose,help,version \
        -n "$SCRIPT_NAME" -- "$@") || show_usage
    eval set -- "$parsed"

    while true; do
        case "$1" in
            -a|--app|-c|--cli)
                local kind="app"
                if [[ "$1" == -c || "$1" == --cli ]]; then
                    kind="cli"
                fi
                if [[ -n "$KIND" && "$KIND" != "$kind" ]]; then
                    printf '%s: --app and --cli exclude each other\n' "$SCRIPT_NAME" >&2
                    show_usage
                fi
                KIND="$kind"
                shift
                ;;
            -r|--restart) RESTART=1; shift ;;
            -F|--from-file) MODE="file"; FROM_FILE="$2"; shift 2 ;;
            -N|--name) NAME="$2"; shift 2 ;;
            -A|--all) MODE="all"; shift ;;
            -l|--list) MODE="list"; shift ;;
            -f|--force) FORCE=1; shift ;;
            -n|--dry-run) DRY_RUN=1; shift ;;
            -v|--verbose) VERBOSE=1; shift ;;
            -h|--help) show_help; exit 0 ;;
            -V|--version) show_version; exit 0 ;;
            --) shift; break ;;
            *) show_usage ;;
        esac
    done

    case "$MODE" in
        release)
            [[ $# -ge 1 && $# -le 2 ]] || show_usage
            REPO="$1"
            VERSION="${2:-}"
            [[ "$REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || error "not OWNER/REPO: $REPO"
            ;;
        file|all|list)
            [[ $# -eq 0 ]] || show_usage
            ;;
    esac
    return 0
}

# Set target triple, archive type and install directories for this machine.
detect_platform() {
    case "$OSTYPE" in
        msys*|cygwin*)
            OS_KIND="windows"
            TARGET="x86_64-pc-windows-msvc"
            EXE=".exe"
            ARCHIVE_EXT="zip"
            [[ -n "${LOCALAPPDATA:-}" ]] || error "LOCALAPPDATA is not set"
            APP_ROOT="${INSTALL_TOOL_APP_DIR:-$(cygpath -u "$LOCALAPPDATA")/Programs}"
            APP_ROOT="$(cygpath -u "$APP_ROOT")"
            ;;
        linux*)
            OS_KIND="linux"
            [[ "$(uname -m)" == "x86_64" ]] || error "unsupported architecture: $(uname -m)"
            TARGET="x86_64-unknown-linux-gnu"
            EXE=""
            ARCHIVE_EXT="tar.gz"
            DATA_HOME="${XDG_DATA_HOME:-$HOME/.local/share}"
            ;;
        *)
            error "unsupported platform: $OSTYPE (use Linux or Git Bash on Windows)"
            ;;
    esac
    BIN_DIR="${INSTALL_TOOL_BIN_DIR:-$HOME/.local/bin}"
    if [[ "$OS_KIND" == "windows" ]]; then
        BIN_DIR="$(cygpath -u "$BIN_DIR")"
    fi
    verbose "Platform: $OS_KIND ($TARGET), binaries: $BIN_DIR"
    return 0
}

check_requirements() {
    local tool
    local tools=(curl jq sha256sum)
    if [[ "$OS_KIND" == "windows" ]]; then
        tools+=(unzip cygpath tasklist taskkill)
    else
        tools+=(tar)
    fi
    for tool in "${tools[@]}"; do
        command -v "$tool" >/dev/null 2>&1 || error "$tool is required but not installed"
    done
    return 0
}

# Write the GitHub token, if any, to a header file so it never appears on a
# command line.
load_token() {
    local token="${GH_TOKEN:-${GITHUB_TOKEN:-}}"
    if [[ -z "$token" ]] && command -v git >/dev/null 2>&1; then
        token=$(printf 'protocol=https\nhost=github.com\n\n' |
            GIT_TERMINAL_PROMPT=0 GCM_INTERACTIVE=never git credential fill 2>/dev/null |
            sed -n 's/^password=//p') || token=""
    fi
    if [[ -n "$token" ]]; then
        AUTH_HEADER="$TMP_DIR/auth-header"
        (umask 077 && printf 'Authorization: Bearer %s\n' "$token" >"$AUTH_HEADER")
        verbose "Using a GitHub token"
    else
        verbose "No GitHub token found; private repositories are not accessible"
    fi
    return 0
}

# Run curl against the GitHub API.
# Arguments: $1 accept header, remaining arguments passed to curl
github_curl() {
    local accept="$1"
    shift
    local args=(-fsSL -H "Accept: $accept" -H "X-GitHub-Api-Version: 2022-11-28")
    if [[ -n "$AUTH_HEADER" ]]; then
        args+=(-H "@$AUTH_HEADER")
    fi
    curl "${args[@]}" "$@"
}

# Read a receipt field.
# Arguments: $1 receipt file, $2 field name
receipt_field() {
    jq -r --arg f "$2" '.[$f] // ""' "$1"
}

# Print the receipt path for a tool.
# Arguments: $1 binary name, $2 kind (cli|app)
receipt_path() {
    if [[ "$2" == "app" && "$OS_KIND" == "windows" ]]; then
        printf '%s/%s/.%s.install.json\n' "$APP_ROOT" "$1" "$1"
    else
        printf '%s/.%s.install.json\n' "$BIN_DIR" "$1"
    fi
}

# Arguments: $1 binary name, $2 kind, $3 repo, $4 version
write_receipt() {
    local path
    path=$(receipt_path "$1" "$2")
    jq -n --arg name "$1" --arg kind "$2" --arg repo "$3" --arg version "$4" \
        --arg installed "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        '{name: $name, kind: $kind, repo: $repo, version: $version, installed: $installed}' >"$path"
    verbose "Receipt: $path"
}

# Print the receipt files of a tool, at most one per kind. On Linux both
# kinds share one receipt.
# Arguments: $1 binary name
tool_receipts() {
    local cli app
    cli=$(receipt_path "$1" cli)
    app=$(receipt_path "$1" app)
    if [[ -f "$cli" ]]; then
        printf '%s\n' "$cli"
    fi
    if [[ "$app" != "$cli" && -f "$app" ]]; then
        printf '%s\n' "$app"
    fi
    return 0
}

# Decide the kind before anything is downloaded: the requested kind wins,
# otherwise the kind the tool is installed as. Sets INSTALL_KIND (empty when
# the release manifest decides) and REMOVE_KIND (the installation of the
# other kind to remove afterwards, if any).
# Arguments: $1 binary name
plan_kind() {
    local receipt kind
    local -a kinds=()
    while IFS= read -r receipt; do
        kinds+=("$(receipt_field "$receipt" kind)")
    done < <(tool_receipts "$1")
    INSTALL_KIND="$KIND"
    REMOVE_KIND=""
    if [[ -z "$KIND" ]]; then
        [[ ${#kinds[@]} -le 1 ]] || error "$1 is installed as both app and cli; use --app or --cli to keep one"
        INSTALL_KIND="${kinds[0]:-}"
        return 0
    fi
    for kind in "${kinds[@]}"; do
        if [[ "$kind" != "$KIND" ]]; then
            REMOVE_KIND="$kind"
        fi
    done
    return 0
}

# Print the kind a release archive declares in install-tool.json, if any.
# Arguments: $1 extracted archive directory
manifest_kind() {
    local manifest="$1/install-tool.json" kind
    if [[ ! -f "$manifest" ]]; then
        return 0
    fi
    kind=$(jq -r '.kind // ""' "$manifest") || error "install-tool.json in the package is not valid JSON"
    [[ "$kind" == "cli" || "$kind" == "app" ]] || error "invalid kind in install-tool.json: '$kind'"
    printf '%s\n' "$kind"
}

# Print the Start-menu shortcut path of a Windows app.
# Arguments: $1 binary name
shortcut_path() {
    printf '%s/Microsoft/Windows/Start Menu/Programs/%s.lnk\n' "$(cygpath -u "$APPDATA")" "$1"
}

# Remove a tool's installation of the given kind after it was installed as
# the other kind. On Linux both kinds share the binary and the receipt, so
# only an app's share/ files are removed, as far as the payload names them.
# Arguments: $1 binary name, $2 kind to remove, $3 payload directory
remove_installation() {
    local name="$1" kind="$2" payload="$3" path file
    if [[ "$OS_KIND" == "linux" ]]; then
        if [[ "$kind" == "cli" ]]; then
            return 0
        fi
        if [[ ! -d "$payload/share" ]]; then
            warning "Desktop entries and icons of $name in $DATA_HOME are kept"
            return 0
        fi
        while IFS= read -r -d '' file; do
            path="$DATA_HOME/${file#"$payload/share/"}"
            if [[ $DRY_RUN -eq 1 ]]; then
                info "Would remove $path"
            else
                rm -f -- "$path"
                verbose "Removed: $path"
            fi
        done < <(find "$payload/share" -type f -print0)
        return 0
    fi

    if [[ "$kind" == "app" ]]; then
        path="$APP_ROOT/$name"
    else
        path="$BIN_DIR/$name$EXE"
    fi
    if [[ $DRY_RUN -eq 1 ]]; then
        info "Would remove the $kind installation in $path"
        return 0
    fi
    rm -f -- "$(receipt_path "$name" "$kind")"
    if [[ "$kind" == "app" ]]; then
        rm -f -- "$(shortcut_path "$name")"
    fi
    if rm -rf -- "$path" 2>/dev/null; then
        success "Removed the $kind installation in $path"
    else
        warning "Could not remove $path completely; delete it once $name has stopped"
    fi
    return 0
}

# Install a payload as the given kind and remove the installation of the
# other kind, if there is one.
# Arguments: $1 payload directory, $2 binary name, $3 repo, $4 version,
#            $5 kind, $6 kind to remove (may be empty)
install_kind() {
    if [[ -n "$6" ]]; then
        info "Moving $2 from $6 to $5"
    fi
    install_payload "$1" "$2" "$3" "$4" "$5"
    if [[ -n "$6" ]]; then
        remove_installation "$2" "$6" "$1"
    fi
    return 0
}

# Return 0 if a process of the binary is running.
# Arguments: $1 binary name
is_running() {
    if [[ "$OS_KIND" == "windows" ]]; then
        tasklist //FI "IMAGENAME eq $1.exe" //NH 2>/dev/null | grep -qi -- "$1.exe"
    else
        pgrep -x -- "$1" >/dev/null 2>&1
    fi
}

# Replace a file without writing through it: stage beside the destination,
# move a (possibly running) Windows executable out of the way, then rename.
# Arguments: $1 source file, $2 destination file
replace_file() {
    local source="$1"
    local dest="$2"
    local dir
    dir=$(dirname -- "$dest")
    mkdir -p -- "$dir"
    # Leftovers of earlier updates; still locked ones stay until next time.
    rm -f -- "$dest".old-* 2>/dev/null || true

    local staged="$dest.new-$$"
    cp -- "$source" "$staged"
    if [[ "$OS_KIND" == "linux" && -x "$source" ]]; then
        chmod +x -- "$staged"
    fi
    if [[ "$OS_KIND" == "windows" && -e "$dest" ]]; then
        # Windows refuses to overwrite a running executable but allows
        # renaming it.
        mv -f -- "$dest" "$dest.old-$$" || { rm -f -- "$staged"; error "could not move $dest aside"; }
    fi
    mv -f -- "$staged" "$dest" || { rm -f -- "$staged"; error "could not replace $dest"; }
    # Succeeds unless the old executable is still running.
    rm -f -- "$dest.old-$$" 2>/dev/null || true
    verbose "Installed: $dest"
}

# Create or update the Start-menu shortcut for a Windows app.
# Arguments: $1 binary name, $2 executable path
create_shortcut() {
    local shortcut
    shortcut="$(shortcut_path "$1")"
    if ! command -v pwsh >/dev/null 2>&1; then
        warning "pwsh not found; no Start-menu shortcut created"
        return 0
    fi
    SHORTCUT="$(cygpath -w "$shortcut")" \
        SHORTCUT_TARGET="$(cygpath -w "$2")" \
        SHORTCUT_DIR="$(cygpath -w "$(dirname -- "$2")")" \
        pwsh -NoProfile -NonInteractive -Command \
        '$s = (New-Object -ComObject WScript.Shell).CreateShortcut($env:SHORTCUT); $s.TargetPath = $env:SHORTCUT_TARGET; $s.WorkingDirectory = $env:SHORTCUT_DIR; $s.Save()' ||
        error "could not create the Start-menu shortcut"
    verbose "Shortcut: $shortcut"
}

# Install share/ files from an archive on Linux, filling in @BINARY@ in
# desktop entries with the installed binary path.
# Arguments: $1 extracted archive directory, $2 installed binary path
install_share_files() {
    local root="$1/share"
    local file relative dest content
    if [[ ! -d "$root" ]]; then
        return 0
    fi
    while IFS= read -r -d '' file; do
        relative="${file#"$root"/}"
        dest="$DATA_HOME/$relative"
        mkdir -p -- "$(dirname -- "$dest")"
        if [[ "$file" == *.desktop ]]; then
            content="$(<"$file")"
            printf '%s\n' "${content//@BINARY@/\"$2\"}" >"$dest"
        else
            cp -- "$file" "$dest"
        fi
        verbose "Installed: $dest"
    done < <(find "$root" -type f -print0)
    if command -v update-desktop-database >/dev/null 2>&1; then
        update-desktop-database "$DATA_HOME/applications" >/dev/null 2>&1 || true
    fi
    if command -v kbuildsycoca6 >/dev/null 2>&1; then
        kbuildsycoca6 >/dev/null 2>&1 || true
    fi
    return 0
}

# Stop a running instance and start the newly installed one.
# Arguments: $1 binary name, $2 executable path
restart_tool() {
    local i
    info "Restarting $1..."
    if [[ "$OS_KIND" == "windows" ]]; then
        taskkill //IM "$1.exe" //F >/dev/null 2>&1 || true
    else
        pkill -x -- "$1" || true
    fi
    for i in 1 2 3 4 5 6 7 8 9 10; do
        if ! is_running "$1"; then
            break
        fi
        verbose "Waiting for $1 to exit ($i)..."
        sleep 0.5
    done
    if is_running "$1"; then
        error "$1 is still running"
    fi
    if [[ "$OS_KIND" == "windows" ]]; then
        cmd //c start "" "$(cygpath -w "$2")"
    else
        nohup "$2" >/dev/null 2>&1 &
        disown
    fi
    success "Started $1"
}

# Print the path of the installed executable.
# Arguments: $1 binary name, $2 kind (cli|app)
executable_path() {
    if [[ "$2" == "app" && "$OS_KIND" == "windows" ]]; then
        printf '%s\n' "$APP_ROOT/$1/$1$EXE"
    else
        printf '%s\n' "$BIN_DIR/$1$EXE"
    fi
}

# Install an extracted payload (a directory with the binary at its root).
# Arguments: $1 payload directory, $2 binary name, $3 repo, $4 version,
#            $5 kind (cli|app)
install_payload() {
    local payload="$1" name="$2" repo="$3" version="$4" kind="$5"
    local was_running=0 exe file
    [[ -f "$payload/$name$EXE" ]] || error "$name$EXE not found in the package"

    exe=$(executable_path "$name" "$kind")

    if [[ $DRY_RUN -eq 1 ]]; then
        info "Would install $name $version ($kind) to $(dirname -- "$exe")"
        return 0
    fi

    if is_running "$name"; then
        was_running=1
    fi

    if [[ "$kind" == "app" && "$OS_KIND" == "windows" ]]; then
        while IFS= read -r -d '' file; do
            replace_file "$file" "$APP_ROOT/$name/${file#"$payload"/}"
        done < <(find "$payload" -type f ! -path "$payload/install-tool.json" -print0)
        create_shortcut "$name" "$exe"
    else
        replace_file "$payload/$name$EXE" "$exe"
        if [[ "$kind" == "app" ]]; then
            install_share_files "$payload" "$exe"
        fi
    fi
    write_receipt "$name" "$kind" "$repo" "$version"
    success "Installed $name $version to $(dirname -- "$exe")"

    if [[ $was_running -eq 1 ]]; then
        if [[ $RESTART -eq 1 ]]; then
            restart_tool "$name" "$exe"
        else
            warning "$name is still running the previous version; restart it to use $version"
        fi
    fi
    return 0
}

# Print the expected SHA-256 of an asset: the digest GitHub reports, or the
# line in the release's SHA256SUMS.
# Arguments: $1 release JSON file, $2 asset name, $3 asset digest (may be empty)
expected_sha256() {
    local release="$1" asset="$2" digest="$3" sums_id
    if [[ "$digest" == sha256:* ]]; then
        printf '%s\n' "${digest#sha256:}"
        return 0
    fi
    sums_id=$(jq -r '.assets[] | select(.name == "SHA256SUMS") | .id' "$release")
    [[ -n "$sums_id" ]] || error "no checksum available for $asset (no digest, no SHA256SUMS)"
    github_curl "application/octet-stream" "$API_URL/repos/$REPO/releases/assets/$sums_id" \
        -o "$TMP_DIR/SHA256SUMS" || error "could not download SHA256SUMS"
    awk -v a="$asset" '$2 == a || $2 == "*" a { print $1; found = 1 } END { exit !found }' \
        "$TMP_DIR/SHA256SUMS" || error "$asset is not listed in SHA256SUMS"
}

# Install the release of REPO matching VERSION (latest if empty).
install_release() {
    local release="$TMP_DIR/release.json" url tag version
    local matches asset_id asset_name asset_digest expected actual name receipt declared previous_repo=""
    if [[ -z "$VERSION" ]]; then
        url="$API_URL/repos/$REPO/releases/latest"
    else
        url="$API_URL/repos/$REPO/releases/tags/v${VERSION#v}"
    fi
    verbose "Fetching $url"
    github_curl "application/vnd.github+json" "$url" -o "$release" ||
        error "release not found: $REPO ${VERSION:-latest} (private repositories need a token)"
    tag=$(jq -r '.tag_name' "$release")
    version="${tag#v}"

    matches=$(jq -r --arg s "-$TARGET.$ARCHIVE_EXT" \
        '.assets[] | select(.name | endswith($s)) | [.id, .name, (.digest // "")] | @tsv' "$release")
    if [[ -z "$matches" && "$OS_KIND" == "windows" ]]; then
        # winstow's established asset name, kept for its WinGet manifests.
        matches=$(jq -r '.assets[] | select(.name | endswith("-windows-x64.zip")) | [.id, .name, (.digest // "")] | @tsv' "$release")
    fi
    [[ -n "$matches" ]] || error "release $tag of $REPO has no package for $TARGET"
    [[ $(wc -l <<<"$matches") -eq 1 ]] || error "release $tag of $REPO has several packages for $TARGET"
    IFS=$'\t' read -r asset_id asset_name asset_digest <<<"$matches"

    name="$NAME"
    if [[ -z "$name" ]]; then
        name="${asset_name%%-"$version"-*}"
        name="${name%%-v"$version"-*}"
        [[ -n "$name" && "$name" != "$asset_name" ]] || error "cannot derive the binary name from $asset_name; use --name"
    fi

    plan_kind "$name"
    if [[ -n "$INSTALL_KIND" && -z "$REMOVE_KIND" ]]; then
        receipt=$(receipt_path "$name" "$INSTALL_KIND")
        [[ -f "$receipt" ]] && previous_repo=$(receipt_field "$receipt" repo)
        # GitHub repository names are case-insensitive.
        if [[ -n "$previous_repo" && "${previous_repo,,}" != "${REPO,,}" ]]; then
            info "Moving $name from $previous_repo to $REPO"
        elif [[ $FORCE -eq 0 && -f "$receipt" && "$(receipt_field "$receipt" version)" == "$version" ]]; then
            success "$name $version is already installed"
            # A running instance may still be an earlier version that an
            # update without --restart moved aside.
            if [[ $RESTART -eq 1 && $DRY_RUN -eq 0 ]] && is_running "$name"; then
                restart_tool "$name" "$(executable_path "$name" "$INSTALL_KIND")"
            fi
            return 0
        fi
    fi

    info "Downloading $asset_name ($tag)..."
    expected=$(expected_sha256 "$release" "$asset_name" "$asset_digest")
    github_curl "application/octet-stream" "$API_URL/repos/$REPO/releases/assets/$asset_id" \
        -o "$TMP_DIR/$asset_name" || error "could not download $asset_name"
    actual=$(sha256sum -- "$TMP_DIR/$asset_name" | cut -d ' ' -f 1)
    [[ "${actual,,}" == "${expected,,}" ]] || error "checksum mismatch for $asset_name"
    success "Checksum verified"

    mkdir -p -- "$TMP_DIR/payload"
    if [[ "$ARCHIVE_EXT" == "zip" ]]; then
        unzip -q -- "$TMP_DIR/$asset_name" -d "$TMP_DIR/payload"
    else
        tar -xzf "$TMP_DIR/$asset_name" -C "$TMP_DIR/payload"
    fi
    declared=$(manifest_kind "$TMP_DIR/payload")
    if [[ -z "$INSTALL_KIND" ]]; then
        INSTALL_KIND="${declared:-cli}"
    elif [[ -z "$KIND" && -n "$declared" && "$declared" != "$INSTALL_KIND" ]]; then
        warning "$name is installed as $INSTALL_KIND, but the release declares $declared; use --$declared to move it"
    fi
    install_kind "$TMP_DIR/payload" "$name" "$REPO" "$version" "$INSTALL_KIND" "$REMOVE_KIND"
}

# Install a locally built binary; keeps the repo of an existing receipt.
install_file() {
    local file="$FROM_FILE" name="$NAME" receipt repo=""
    if [[ "$OS_KIND" == "windows" ]]; then
        file="$(cygpath -u "$file")"
    fi
    [[ -f "$file" ]] || error "not a file: $FROM_FILE"
    if [[ -z "$name" ]]; then
        name="$(basename -- "$file")"
        name="${name%.[eE][xX][eE]}"
    fi
    plan_kind "$name"
    while IFS= read -r receipt; do
        if [[ -z "$repo" ]]; then
            repo=$(receipt_field "$receipt" repo)
        fi
    done < <(tool_receipts "$name")
    mkdir -p -- "$TMP_DIR/payload"
    cp -- "$file" "$TMP_DIR/payload/$name$EXE"
    install_kind "$TMP_DIR/payload" "$name" "$repo" "local" "${INSTALL_KIND:-cli}" "$REMOVE_KIND"
}

# Print all receipt files, one per line.
find_receipts() {
    local dirs=("$BIN_DIR")
    if [[ "$OS_KIND" == "windows" && -d "$APP_ROOT" ]]; then
        dirs+=("$APP_ROOT")
    fi
    find "${dirs[@]}" -maxdepth 2 -type f -name '.*.install.json' 2>/dev/null | sort
}

list_tools() {
    local receipt found=0
    while IFS= read -r receipt; do
        found=1
        printf '%-16s %-14s %-4s %-36s %s\n' \
            "$(receipt_field "$receipt" name)" "$(receipt_field "$receipt" version)" \
            "$(receipt_field "$receipt" kind)" "$(receipt_field "$receipt" repo)" \
            "$(dirname -- "$receipt")"
    done < <(find_receipts)
    if [[ $found -eq 0 ]]; then
        info "No tools installed with $SCRIPT_NAME"
    fi
    return 0
}

# Update every tool with a receipt in the kind it is installed as; each runs
# in a subshell so one failure does not stop the others.
update_all() {
    local receipt repo name failed=0
    local -A seen=()
    while IFS= read -r receipt; do
        repo=$(receipt_field "$receipt" repo)
        name=$(receipt_field "$receipt" name)
        # A tool installed as both kinds has two receipts; install_release
        # reports that once.
        if [[ -n "${seen[$name]:-}" ]]; then
            continue
        fi
        seen[$name]=1
        if [[ -z "$repo" ]]; then
            warning "Skipping $name: installed from a file without a known repository"
            continue
        fi
        if ! (
            REPO="$repo" VERSION="" NAME="$name" KIND=""
            TMP_DIR="$(mktemp -d "$TMP_DIR/update.XXXXXX")"
            install_release
        ); then
            failed=$((failed + 1))
        fi
    done < <(find_receipts)
    if [[ $failed -gt 0 ]]; then
        error "$failed tool(s) could not be updated"
    fi
    return 0
}

main() {
    parse_options "$@"
    detect_platform
    if [[ "$MODE" == "list" ]]; then
        command -v jq >/dev/null 2>&1 || error "jq is required but not installed"
        list_tools
        exit 0
    fi
    check_requirements

    TMP_DIR="$(mktemp -d)"
    trap cleanup EXIT
    trap 'exit 130' INT TERM

    case "$MODE" in
        release) load_token; install_release ;;
        file) install_file ;;
        all) load_token; update_all ;;
    esac
    if [[ $DRY_RUN -eq 1 ]]; then
        info "Dry run: nothing was changed"
    fi
    return 0
}

main "$@"
