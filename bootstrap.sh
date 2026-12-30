#!/bin/bash
# ============================================================
# IceWarp Health Agent - Bootstrap (premium TrueColor TUI)
# ============================================================
#   curl -sSL https://parsavan.com/support/iceautochecker/linux-agent/bootstrap.sh | bash
#
# Header (4 rows) + left Navigation pane (~18% width) + right Execution
# Output pane (~82%), 1-column drop shadow, rounded borders, full-row
# highlight. One renderer: SIGWINCH only sets a flag; stats refresh
# repaints the header only, so there is no flicker.
#
# All UI text is ASCII: multi-byte glyphs inside a framed region have
# terminal-dependent width (U+2699 U+FE0F rendered 1 column on some
# terminals, 2 on others) which is what broke the right border.
#
# Headless bypass: any argument (--report, --list, --only=...) or a
# non-TTY stdout runs agent.sh directly with no UI at all.
# ============================================================

# CRLF guard. Check BASH_SOURCE (the real script file) rather than $0:
# under `bash -s` / `bash -c`, $0 is the bash binary itself, and grepping it
# for \r false-positives on the ELF file. Under `curl | bash` BASH_SOURCE is
# empty, so the guard is skipped exactly as before.
if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
    if grep -q $'\r' "${BASH_SOURCE[0]}" 2>/dev/null; then
        printf 'ERROR: CRLF line endings in %s - convert to LF.\n' "${BASH_SOURCE[0]}" >&2
        exit 1
    fi
fi

# Our string maths needs the C locale (one byte per ${s:i:1}); agent.sh still
# gets the caller's original locale, so its behaviour is unchanged.
ORIG_LC_ALL="${LC_ALL:-}"
export LC_ALL=C

readonly BASE_URL="https://parsavan.com/support/iceautochecker/linux-agent"
# Download credentials are NEVER hardcoded in this file.
#
# Supply them through the environment (AGENT_DL_USER / AGENT_DL_PASS), or the
# script asks once and keeps the answer in memory only. Reading from /dev/tty
# rather than stdin is deliberate: this script is normally started as
# `curl ... | bash`, where stdin IS the script - a plain `read` would swallow
# the next lines of code instead of an answer.
AUTH_USER="${AGENT_DL_USER:-}"
AUTH_PASS="${AGENT_DL_PASS:-}"

# TLS verification for every download. AGENT_INSECURE_TLS=1 is the ONLY way to
# turn it off, it is never the default, and it announces itself when used.
_TLS_WARNED=0
_tls_opt() {
    [[ "${AGENT_INSECURE_TLS:-0}" == "1" ]] || return 0
    if (( _TLS_WARNED == 0 )); then
        _TLS_WARNED=1
        printf '\n[WARN] AGENT_INSECURE_TLS=1 - TLS certificates are NOT verified.\n' >&2
    fi
    printf '%s' "--no-check-certificate"
}

readonly MIN_COLS=70
readonly MIN_ROWS=16
readonly LOG_CAP=2000
readonly REFRESH_SECS=2

# ------------------------------------------------------------
# State
# ------------------------------------------------------------
START_DIR=""
TMP_DIR=""
# Dedicated working root. Everything this script downloads, extracts or logs
# lives under here - never /tmp. /root/output (the reports) is never touched.
AGENT_DIR="${HEALTH_AGENT_DIR:-/root/agent}"
LOG_FILE="${AGENT_DIR}/bootstrap.log"
# Absolute path to tar, resolved once. A restricted PATH must never turn
# extraction into "tar: command not found".
TAR_BIN=""
# Set when a fatal error (missing tar, unreadable package) must make the
# process exit non-zero instead of reporting success.
FATAL_ERROR=0
# Where agent.sh writes its final artifacts (persistent, not the temp workspace)
REPORT_DIR=""
FIFO=""
STTY_SAVE=""
IS_TTY=0
QUIT=0
RUNNING=0
WINCH_FLAG=0RENDER_NEEDED=1
SCROLL_NEEDED=0
# Right-pane scrolling is OFF by default: the pane always shows the last N
# lines. Set DSH_TUI_SCROLL=1 to re-enable in-memory scrolling.
NO_SCROLL="${DSH_TUI_SCROLL:+0}"
NO_SCROLL="${NO_SCROLL:-1}"
MENU_SEL=0
LOG_BUFFER=()
SCROLL_OFFSET=0
SCROLL_FOLLOW=1
OUT_ROWS=1
AGENT_PID=""
STATUS_MSG="Starting"
OS_NAME=""
OS_VERSION=""
IW_VERSION="Not Installed"
IW_PATH="N/A"
IW_INSTALLED=0
AGENT_VERSION="0.8.1"
TARGET_VERSION=""
VERSION_STALE=0
BLINK_ON=0
# IceWarp package sources, also read from VERSION at runtime.
ICEWARP_OFFICIAL_REPO=""
ICEWARP_PARS_AVAN_URL=""

# Probe results for the IceWarp installer menu.
IW_OFF_OK=0; IW_OFF_VERSION=""; IW_OFF_FILE=""; IW_OFF_CODE=""; IW_OFF_OTHER=""
IW_PA_OK=0;  IW_PA_VERSION="";  IW_PA_FILE="";  IW_PA_CODE=""; IW_PA_OTHER=""
# Human-readable reason for the last ParsAvan failure. The status vocabulary
# alone could not tell a missing file from a rejected password.
IW_PA_MSG=""
# ParsAvan package naming. The mirror names every build after its full
# version; the prefix and suffix live here so the resolver builds a name in
# exactly one place.
PA_PKG_PREFIX="IceWarpServer-"
PA_PKG_SUFFIX="_RHEL9_x64.tar.gz"
# Absolute latest published by VERSION, and the branch-aware target actually
# used for the header warning.
VERSION_FILE_TARGET=""
PROBE_CODE="000"; PST_COLOR=""; PST_TEXT=""

CPU_PCT=-1
CPU_PREV_T=0
CPU_PREV_I=0
RAM_PCT=0
RAM_TOTAL_MB=0
RAM_USED_MB=0
LAST_STATS=0

T_COLS=80
T_LINES=24

# Branding block (built per-frame from the live panel width)
BRAND_LINES=()
BRAND_H=0
SHOW_BRAND=0

# Exit code of the last streamed command
STREAM_RC=0
STREAM_CMD=()
# 1 = child reads from the terminal; keystrokes are forwarded to its stdin
INTERACTIVE=0
# 1 while a single-line progress bar occupies the last output line
PROGRESS_ACTIVE=0
# 1 while the last output line is an unfinished (no newline yet) fragment
PARTIAL_ACTIVE=0
# 1 while a menu action is executing: only the Output pane may be repainted
ACTION_RUNNING=0

# Core IceWarp services shown in the header (only when IceWarp is installed).
# Display name is not always the binary name: the calendar/groupware service
# runs as "cal" and the antivirus daemon lives in sophos/.
IW_SERVICES=(control smtp savdid cal pop3 im)
declare -A SVC_PATH=(
    [control]="control"
    [smtp]="smtp"
    [savdid]="sophos/savdid"
    [cal]="cal"
    [pop3]="pop3"
    [im]="im"
)
# icewarpd.sh knows the calendar service under its product name.
declare -A SVC_CHECK=(
    [cal]="groupware"
)
declare -A SVC_UP=()
# -100 so the very first svc_refresh() always runs, even at SECONDS=0.
SVC_LAST=-100
IN_FIFO=""
ECHO_ACTIVE=0

# ------------------------------------------------------------
# blog — append one timestamped line to the persistent bootstrap log.
# The log is never truncated: it accumulates history across runs.
# ------------------------------------------------------------
blog() {
    [[ -n "${LOG_FILE}" ]] || return 0
    # Never let a missing workdir turn logging into a shell error (this runs
    # before init_workdir on some paths).
    local _d="${LOG_FILE%/*}"
    [[ -n "${_d}" && -d "${_d}" ]] || return 0
    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" "$*" \
        >>"${LOG_FILE}" 2>/dev/null || true
}

# ------------------------------------------------------------
# resolve_tar — locate the tar binary explicitly so a restricted or empty
# PATH cannot break package extraction. Sets TAR_BIN.
# ------------------------------------------------------------
resolve_tar() {
    local _t
    for _t in /bin/tar /usr/bin/tar /usr/local/bin/tar /sbin/tar; do
        if [[ -x "${_t}" ]]; then TAR_BIN="${_t}"; return 0; fi
    done
    _t="$(command -v tar 2>/dev/null)"
    if [[ -n "${_t}" && -x "${_t}" ]]; then TAR_BIN="${_t}"; return 0; fi
    TAR_BIN=""
    return 1
}

# ------------------------------------------------------------
# init_workdir — create /root/agent and its tmp/ subdirectory.
# Everything this script downloads, extracts or logs lives here; nothing goes
# to /tmp. /root/output (the reports) is never created or touched here.
# Falls back to ~/.icewarp-agent only when /root is not writable (non-root).
# ------------------------------------------------------------
init_workdir() {
    if ! mkdir -p "${AGENT_DIR}" 2>/dev/null || [[ ! -w "${AGENT_DIR}" ]]; then
        AGENT_DIR="${HOME:-/root}/.icewarp-agent"
        if ! mkdir -p "${AGENT_DIR}" 2>/dev/null || [[ ! -w "${AGENT_DIR}" ]]; then
            AGENT_DIR=""
            return 1
        fi
    fi
    # One log per session, named to the minute. Append-mode, so two runs in
    # the same minute share a file rather than truncating each other.
    LOG_FILE="${AGENT_DIR}/agent-$(date +%Y%m%d-%H%M 2>/dev/null).log"
    [[ "${LOG_FILE}" == *"agent-.log" ]] && LOG_FILE="${AGENT_DIR}/agent.log"
    TMP_DIR="${AGENT_DIR}/tmp"
    if ! mkdir -p "${TMP_DIR}" 2>/dev/null; then
        TMP_DIR=""
        return 1
    fi
    # Keep the logs across runs, start a fresh tmp/ each time.
    rm -rf "${TMP_DIR:?}"/* 2>/dev/null
    mkdir -p "${TMP_DIR}" 2>/dev/null
    resolve_tar || true
    blog "=== bootstrap start (pid $$) ==="
    blog "agent dir : ${AGENT_DIR}"
    blog "tmp dir   : ${TMP_DIR}"
    blog "log file  : ${LOG_FILE}"
    blog "tar       : ${TAR_BIN:-NOT FOUND}"
    dbg "workdir ${AGENT_DIR} tmp ${TMP_DIR} tar ${TAR_BIN:-none}"
    return 0
}

# ASCII-only labels: ${#s} == display width on every terminal.
# The arrays hold the SELECTABLE items only; the visual grouping comes from
# menu_section_for() below, so headers never affect indexing.
# Entry 0 is ALWAYS "Check available versions" (the mirror browser) and
# entry 1 is the installer. Neither label is context-sensitive any more:
# build_menu() must never rewrite them, or option 1 reads "Update IceWarp"
# on a server that already has IceWarp installed.
MENU_LABELS=(
    "Check available versions"
    "Install / Update IceWarp"
    "Manage SSL"
    "Check Configuration"
    "Apply Configuration"
    "Check Firewall / Ports"
    "Manage Services"
    "Backup / Restore"
    "Proxy-First Mode"
    "Install ModSecurity"
    "Configure ModSecurity"
    "Install Nginx"
    "Configure Nginx"
    "Install CSF"
    "Configure CSF"
    "RPC Access"
    "Disable Anti-Spam Live / Cyren"
    "Manage IceWarp Administrator Account"
    "Resource Overview"
    "Quit"
)
MENU_ACTIONS=(
    "check_versions"
    "icewarp"
    "ssl"
    "config"
    "apply"
    "firewall"
    "services"
    "backup"
    "web_ports"
    "modsec_install"
    "modsec_config"
    "nginx_install"
    "nginx_config"
    "csf_install"
    "csf_config"
    "rpc_config"
    "antispam_cyren"
    "admin_account"
    "resources"
    "quit"
)
# Visual lines of the Navigation pane: headers, spacers and items.
NAV_LINES=()
NAV_ITEM=()

# menu_section_for <item-index> — section header to print before this item.
menu_section_for() {
    case "$1" in
        0)  printf 'Installation' ;;
        2)  printf 'Configuration' ;;
        8)  printf 'Security' ;;
        15) printf 'System' ;;
    esac
}

# _build_menu_impl <mode>
#   mode 0: section headers + blank spacers (the normal look)
#   mode 1: section headers, no blank spacers
#   mode 2: no headers, no spacers (last resort so no item becomes unreachable)
_build_menu_impl() {
    local mode="$1"
    local i n hdr num marker label
    NAV_LINES=()
    NAV_ITEM=()
    n=${#MENU_LABELS[@]}

    for (( i = 0; i < n; i++ )); do
        if (( mode < 2 )); then
            hdr="$(menu_section_for "$i")"
            if [[ -n "$hdr" ]]; then
                if (( mode == 0 )) && (( ${#NAV_LINES[@]} > 0 )); then
                    NAV_LINES+=(""); NAV_ITEM+=(-1)
                fi
                NAV_LINES+=("-- ${hdr} --")
                NAV_ITEM+=(-1)
            fi
        fi

        # Quit is option 0 and sits directly under the last item.
        if (( i == n - 1 )); then
            num="0"
        else
            num="$(( i + 1 ))"
        fi

        marker="${M_OFF}"
        (( i == MENU_SEL )) && marker="${M_SEL}"
        printf -v label '%s %2s) %s' "$marker" "$num" "${MENU_LABELS[i]}"
        NAV_LINES+=("$label")
        NAV_ITEM+=("$i")
    done
}

# build_menu_lines — rebuild NAV_LINES/NAV_ITEM from MENU_LABELS.
# NAV_ITEM[i] is the selectable index of that row, or -1 for a header/spacer.
# The selection marker is baked in, so this runs on every frame.
build_menu_lines() {
    _build_menu_impl 0
    # Short terminal: shed spacers first, then headers, so every item (Quit
    # included) stays reachable no matter how many sections the menu has.
    if (( L_CONTENT_H > 0 )) && (( ${#NAV_LINES[@]} > L_CONTENT_H )); then
        _build_menu_impl 1
    fi
    if (( L_CONTENT_H > 0 )) && (( ${#NAV_LINES[@]} > L_CONTENT_H )); then
        _build_menu_impl 2
    fi
}
readonly M_SEL="[>]" M_OFF="[ ]"

# Strict ANSI codes used by the IceWarp source report.
# These are plain SGR so they render identically on any colour terminal.
readonly A_GREEN=$'\e[32m'
readonly A_YELLOW=$'\e[33m'
readonly A_RED=$'\e[31m'
readonly A_OFF=$'\e[0m'

# Shown on the last content row while the view is scrolled away from the tail.
readonly OVH_TEXT="[↓ New output available]"

# ------------------------------------------------------------
# Palette - Tokyo Night (TrueColor 24-bit)
# ------------------------------------------------------------
readonly C_RESET=$'\e[0m'
readonly C_BOLD=$'\e[1m'

readonly BG_HDR=$'\e[48;2;26;27;38m'      # #1a1b26
readonly BG_NAV=$'\e[48;2;22;22;30m'      # #16161e
readonly BG_EXEC=$'\e[48;2;13;14;20m'     # #0d0e14
readonly BG_SHADOW=$'\e[48;2;6;6;10m'     # #06060a
readonly BG_SEL=$'\e[48;2;125;207;255m'   # #7dcfff neon cyan

readonly FG_TXT=$'\e[38;2;192;202;245m'   # #c0caf5
readonly FG_DIM=$'\e[38;2;86;95;137m'     # #565f89
readonly FG_BORDER=$'\e[38;2;59;66;97m'   # #3b4261
readonly FG_ACC=$'\e[38;2;255;158;100m'   # #ff9e64 orange
readonly FG_TITLE=$'\e[38;2;187;154;247m' # #bb9af7 purple
readonly FG_SEL=$'\e[38;2;13;14;20m'      # #0d0e14 dark text on neon
readonly FG_SHADOW=$'\e[38;2;40;43;62m'

# Semantic log-level accents
readonly FG_OK=$'\e[38;2;158;206;106m'    # #9ece6a bright green
readonly FG_WARN=$'\e[38;2;224;175;104m'  # #e0af68 bright yellow
readonly FG_ERR=$'\e[38;2;247;118;142m'   # #f7768e bright red
readonly FG_INFO=$'\e[38;2;122;162;247m'  # #7aa2f7 blue
readonly FG_RUN=$'\e[38;2;125;207;255m'   # #7dcfff cyan
readonly FG_BRAND=$'\e[38;2;255;138;0m'   # #ff8a00 Pars Avan brand orange

readonly B_TL="╭" B_TR="╮" B_BL="╰" B_BR="╯"
readonly B_H="─"  B_V="│"
readonly SHADOW_CH="░"

# ------------------------------------------------------------
# Debug trace - proves the key handler fires. Uses the printf
# time builtin so it never forks inside the input loop.
#
# OFF by default. This is a development aid: a file of keystrokes and click
# coordinates has no business sitting on a production mail server. Set
# AGENT_TUI_DEBUG=1 to enable it, and note that cleanup() deletes the file
# either way so it never survives a run.
# ------------------------------------------------------------
readonly DBG_LOG="${AGENT_DIR}/tui_debug.log"
dbg() {
    [[ "${AGENT_TUI_DEBUG:-0}" == "1" ]] || return 0
    printf '%(%H:%M:%S)T %s\n' -1 "$*" >>"$DBG_LOG" 2>/dev/null
}

# ------------------------------------------------------------
# Version comparison - `sort -V` semantics (14.3.0.12 < 14.4.0.1)
# ------------------------------------------------------------
version_lt() {
    [[ "$1" == "$2" ]] && return 1
    local first
    first="$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n1)"
    [[ "$first" == "$1" ]]
}

# version_branch <version> <outvar> — Major.Minor.Patch only.
#   14.3.0.13 -> 14.3.0 ; 14.3.0 -> 14.3.0
# Used so a mirror shipping "14.3.0" is not treated as older than the
# official "14.3.0.13": they are the same release branch.
version_branch() {
    local _v="$1" _o="$2"
    local -a _p=()
    IFS='.' read -r -a _p <<< "${_v}"
    printf -v "${_o}" '%s.%s.%s' "${_p[0]:-0}" "${_p[1]:-0}" "${_p[2]:-0}"
}

# ------------------------------------------------------------
# branch_of <version> <outvar> — Major.Minor, e.g. 14.2.0.16 -> "14.2".
# This is the unit IceWarp upgrades within: a server may only move to a newer
# build of its OWN branch, never across branches (14.2 -> 14.3 is forbidden).
# ------------------------------------------------------------
branch_of() {
    local _v="$1" _o="$2"
    local _a="" _b="" _rest=""
    IFS='.' read -r _a _b _rest <<< "${_v}"
    printf -v "${_o}" '%s.%s' "${_a:-0}" "${_b:-0}"
}

# ------------------------------------------------------------
# highest_in_branch <branch> — reads versions on stdin and prints the highest
# one that belongs to <branch>. An empty branch accepts every version (used
# when IceWarp is not installed and the absolute latest is wanted).
# ------------------------------------------------------------
highest_in_branch() {
    local _br="$1" _v="" _best="" _vb=""
    while IFS= read -r _v; do
        [[ -z "${_v}" ]] && continue
        if [[ -n "${_br}" ]]; then
            branch_of "${_v}" _vb
            [[ "${_vb}" != "${_br}" ]] && continue
        fi
        if [[ -z "${_best}" ]] || version_lt "${_best}" "${_v}"; then
            _best="${_v}"
        fi
    done
    printf '%s' "${_best}"
}

# ------------------------------------------------------------
# enumerate_official_versions — list every published
# IceWarpServer-*_RHEL9_x64.tar.gz version, one per line.
# The IceWarp server answers HTTP/0.9, which curl only accepts with
# --http0.9; wget is the fallback.
# ------------------------------------------------------------
enumerate_official_versions() {
    local _base="${ICEWARP_OFFICIAL_REPO%/}"
    local _page=""
    [[ -n "${_base}" ]] || return 1

    if command -v curl >/dev/null 2>&1; then
        _page="$(curl -sL --http0.9 --max-time 10 "${_base}/" 2>/dev/null)"
    fi
    if [[ -z "${_page}" ]] && command -v wget >/dev/null 2>&1; then
        _page="$(wget -q -O - $(_tls_opt) --timeout=10 "${_base}/" 2>/dev/null)"
    fi
    [[ -n "${_page}" ]] || return 1

    printf '%s\n' "${_page}" \
        | grep -oE 'IceWarpServer-[0-9]+(\.[0-9]+)+_RHEL9_x64\.tar\.gz' \
        | sed 's/^IceWarpServer-//; s/_RHEL9_x64\.tar\.gz$//' \
        | sort -u
}

# ---------------------------------------------------------------------------
# _version_files_from_listing <source>
# Read an Apache/Nginx autoindex page (or a plain HTTP/0.9 directory dump)
# from stdin and print one "source|filename" record per IceWarp RHEL9 tarball.
# HTML anchors are parsed explicitly from href="...", because ParsAvan's index
# uses links whose visible text is not always the plain filename. Plain rows
# with the filename as first token are accepted too. A .sha256 sidecar is not
# a package and is skipped. The FILENAME IS ONLY A CANDIDATE - the exact
# version is resolved separately from inside the archive.
# ---------------------------------------------------------------------------
_version_files_from_listing() {
    local _src="$1" _line="" _hrefs="" _plain="" _token=""
    while IFS= read -r _line || [[ -n "${_line}" ]]; do
        _hrefs="$(printf '%s\n' "${_line}" \
                    | grep -oE 'href[[:space:]]*=[[:space:]]*[^[:space:]>]+' \
                    | sed -E 's/^href[[:space:]]*=[[:space:]]*//' \
                    | tr -d '\042\047')"
        _plain="$(printf '%s\n' "${_line}" | awk '{print $1}')"
        while IFS= read -r _token; do
            [[ -z "${_token}" ]] && continue
            _token="${_token%%\?*}"              # drop a query string
            _token="${_token##*/}"                # drop any path prefix
            [[ "${_token}" =~ ^IceWarpServer-[0-9]+(\.[0-9]+)+_RHEL9_x64\.tar\.gz$ ]] || continue
            printf '%s|%s\n' "${_src}" "${_token}"
        done < <(printf '%s\n%s\n' "${_hrefs}" "${_plain}" | sort -u)
    done
}

# ------------------------------------------------------------
# recompute_stale — the header warning only fires when the INSTALLED build is
# older than the newest build of the SAME branch.
# ------------------------------------------------------------
recompute_stale() {
    VERSION_STALE=0
    (( IW_INSTALLED == 1 )) || return 0
    [[ -n "${TARGET_VERSION}" && -n "${IW_VERSION}" ]] || return 0
    case "${IW_VERSION}" in
        "Not Installed"|"Installed"|"unknown"|"") return 0 ;;
    esac
    if version_lt "${IW_VERSION}" "${TARGET_VERSION}"; then
        VERSION_STALE=1
    fi
    return 0
}

# ------------------------------------------------------------
# Target version is read from the downloaded tarball's VERSION file -
# nothing is hardcoded, so a new release updates it automatically.
# Read KEY="value" (or KEY=value) from a version file into the named variable.
# Falls back to the whole file for legacy single-value VERSION files.
version_key() {
    local _file="$1" _key="$2" _v="$3"
    local _line _val=""
    printf -v "$_v" '%s' ""
    [[ -f "$_file" ]] || return 1
    while IFS= read -r _line || [[ -n "$_line" ]]; do
        _line="${_line#"${_line%%[![:space:]]*}"}"      # strip leading spaces
        [[ "$_line" == "${_key}="* ]] || continue
        _val="${_line#*=}"
        _val="${_val%\"}"; _val="${_val#\"}"            # strip double quotes
        _val="${_val%\'}"; _val="${_val#\'}"            # strip single quotes
        _val="${_val//[[:space:]]/}"
        printf -v "$_v" '%s' "$_val"
        return 0
    done < "$_file"
    if [[ "$_key" == "AGENT_VERSION" ]]; then
        # legacy format: the file held a single bare version
        _val="$(tr -d '[:space:]' < "$_file")"
        if [[ -n "$_val" && "$_val" != *"="* ]]; then
            printf -v "$_v" '%s' "$_val"
            return 0
        fi
    fi
    return 1
}

# VERSION holds both values:
#   AGENT_VERSION="0.8.1"
#   ICEWARP_TARGET="14.3.0.13"
# Target is never hardcoded - it ships with the tarball.
read_target_version() {
    local vf="${TMP_DIR}/VERSION"
    TARGET_VERSION=""
    VERSION_STALE=0
    if [[ -f "$vf" ]]; then
        version_key "$vf" ICEWARP_TARGET TARGET_VERSION || true
        version_key "$vf" AGENT_VERSION AGENT_VERSION || true
        version_key "$vf" ICEWARP_OFFICIAL_REPO ICEWARP_OFFICIAL_REPO || true
        version_key "$vf" ICEWARP_PARS_AVAN_URL ICEWARP_PARS_AVAN_URL || true
    fi
    [[ -z "$AGENT_VERSION" ]] && AGENT_VERSION="unknown"

    # NORMALISE THE ParsAvan SOURCE TO A DIRECTORY, HERE AND ONLY HERE.
    # A VERSION that names a .tar.gz is a stale artefact: the mirror renames
    # every package when a build is re-uploaded, so a shipped filename can
    # already be wrong by the time the tarball is unpacked (an old
    # linux-agent.tar.gz still said 14.3.0 while the mirror held 14.3.0.14).
    # Trimming it to its directory makes every consumer - the probe, the
    # install URL, Option 1 - work from the manifest instead of a name.
    if [[ "${ICEWARP_PARS_AVAN_URL}" == *.tar.gz ]]; then
        local _pa_stale="${ICEWARP_PARS_AVAN_URL}"
        ICEWARP_PARS_AVAN_URL="${ICEWARP_PARS_AVAN_URL%/*}/"
        blog "version: ParsAvan URL was a package name (${_pa_stale##*/}); using the directory ${ICEWARP_PARS_AVAN_URL}"
    fi

    # VERSION carries the ABSOLUTE latest build. On an installed server that is
    # only a valid target when it belongs to the SAME branch - IceWarp cannot
    # be upgraded across major branches (14.2 -> 14.3 is forbidden).
    VERSION_FILE_TARGET="$TARGET_VERSION"
    if (( IW_INSTALLED == 1 )) && [[ -n "$IW_VERSION" ]]; then
        local _ib="" _vb=""
        branch_of "$IW_VERSION" _ib
        branch_of "$VERSION_FILE_TARGET" _vb
        if [[ -n "$_vb" && "$_vb" != "$_ib" ]]; then
            # Different branch: the real target is the newest build of the
            # installed branch, which is only known once the repo is probed.
            TARGET_VERSION=""
            blog "version: VERSION points at ${VERSION_FILE_TARGET} (branch $_vb); installed branch is $_ib - target unknown until probed"
        fi
    fi

    recompute_stale

    dbg "version installed=${IW_VERSION} target=${TARGET_VERSION} agent=${AGENT_VERSION} stale=${VERSION_STALE}"
    blog "version: installed=${IW_VERSION} target=${TARGET_VERSION} agent=${AGENT_VERSION} stale=${VERSION_STALE}"
    blog "version: repo=${ICEWARP_OFFICIAL_REPO}"
    blog "version: pars_avan=${ICEWARP_PARS_AVAN_URL}"
}

# ------------------------------------------------------------
# load_version_info — make sure TARGET_VERSION, ICEWARP_OFFICIAL_REPO and
# ICEWARP_PARS_AVAN_URL are populated before the installer probes anything.
#
# VERSION ships INSIDE the agent package, and that package is no longer
# downloaded at startup, so on a fresh server all three values are empty
# until it is fetched. Without them the probe has no URL to test and wrongly
# reports Unreachable / Not Found.
# ------------------------------------------------------------
load_version_info() {
    local _vf

    # 1) the agent package is already extracted
    if [[ -n "${TMP_DIR}" && -f "${TMP_DIR}/VERSION" ]]; then
        read_target_version
        [[ -n "${TARGET_VERSION}" && -n "${ICEWARP_PARS_AVAN_URL}" ]] && return 0
    fi

    # 2) a VERSION file sitting next to where we were started
    _vf="${START_DIR:-$PWD}/VERSION"
    if [[ -f "${_vf}" ]]; then
        version_key "${_vf}" ICEWARP_TARGET TARGET_VERSION || true
        version_key "${_vf}" ICEWARP_OFFICIAL_REPO ICEWARP_OFFICIAL_REPO || true
        version_key "${_vf}" ICEWARP_PARS_AVAN_URL ICEWARP_PARS_AVAN_URL || true
        dbg "version loaded from ${_vf}"
        [[ -n "${TARGET_VERSION}" && -n "${ICEWARP_PARS_AVAN_URL}" ]] && return 0
    fi

    # 3) fetch the agent package so its VERSION becomes available
    ensure_agent || return 1
    [[ -f "${TMP_DIR}/VERSION" ]] && read_target_version
    [[ -n "${TARGET_VERSION}" && -n "${ICEWARP_PARS_AVAN_URL}" ]]
}

# Colour an output line by its level tag.
line_color() {
    case "$1" in
        "[OK"*)                    LINE_FG="$FG_OK" ;;
        "[WARN"*)                  LINE_FG="$FG_WARN" ;;
        "[FAIL"*|"[ERR"*|"[ERROR"*) LINE_FG="$FG_ERR" ;;
        "[RUN"*)                   LINE_FG="$FG_RUN" ;;
        "[INFO"*)                  LINE_FG="$FG_INFO" ;;
        *)                         LINE_FG="$FG_TXT" ;;
    esac
}

# pane_safe <line> <outvar>
# A line may carry its own SGR colours and end a segment with \e[0m. A bare
# reset would also drop the panel background, so every embedded reset is
# followed by the pane background + base foreground again.
pane_safe() {
    local _s="$1" _v="$2" _rep=""
    _rep=$'\e[0m'"${BG_EXEC}${FG_TXT}"
    printf -v "${_v}" '%s' "${_s//$'\e[0m'/${_rep}}"
}

# ------------------------------------------------------------
# Character width (UTF-8 aware) - used for any non-ASCII content,
# e.g. collector output. UI strings themselves are pure ASCII.
# ------------------------------------------------------------
UW_N=1
UW_W=1
uw_at() {
    local s="$1" i="$2" c1 j
    c1="${s:i:1}"
    if   [[ "$c1" < $'\x80' ]]; then UW_N=1; UW_W=1
    elif [[ "$c1" < $'\xC0' ]]; then UW_N=1; UW_W=0
    elif [[ "$c1" < $'\xE0' ]]; then UW_N=2; UW_W=1
    elif [[ "$c1" < $'\xF0' ]]; then
        UW_N=3; UW_W=1
        j=$(( i + 3 ))
        [[ "${s:j:3}" == $'\xEF\xB8\x8F' ]] && { UW_N=6; UW_W=2; }
    else
        UW_N=4; UW_W=2
    fi
}

# sgr_end <string> <index-of-ESC> — sets SGR_END to the index just past the
# escape sequence that starts at <index-of-ESC>. Handles CSI (ESC [ ... final)
# and simple 2-byte escapes. '[' is the introducer, NOT the terminator, so the
# scan starts after it; the final byte is in 0x40..0x7E.
sgr_end() {
    local _s="$1" _i="$2" _n _j _c
    _n=${#_s}
    _j=$(( _i + 1 ))
    if (( _j < _n )) && [[ "${_s:_j:1}" == '[' ]]; then
        _j=$(( _j + 1 ))
        while (( _j < _n )); do
            _c="${_s:_j:1}"
            _j=$(( _j + 1 ))
            [[ "${_c}" > $'\x3F' ]] && break
        done
    elif (( _j < _n )); then
        _j=$(( _j + 1 ))
    fi
    SGR_END=$_j
}

dw() {
    # All internals are _-prefixed so a caller can pass any variable name as
    # the output variable without it being shadowed by a local of the same name.
    local _s="$1" _v="$2"
    local _n=${#_s} _i=0 _w=0
    # Fast path only for pure printable ASCII (no escapes, no multibyte).
    # Space is part of the range, otherwise ordinary log lines would take the
    # slow per-character path. The class is applied through a parameter
    # expansion because a literal space is not allowed inside [[ ]] globs.
    local _pv="${_s//[^ -~]/}"
    if (( ${#_pv} == ${#_s} )); then printf -v "$_v" '%d' "$_n"; return; fi
    while (( _i < _n )); do
        # SGR sequences are zero width.
        if [[ "${_s:_i:1}" == $'\e' ]]; then
            sgr_end "$_s" "$_i"
            _i=$SGR_END
            continue
        fi
        uw_at "$_s" "$_i"
        _w=$(( _w + UW_W )); _i=$(( _i + UW_N ))
    done
    printf -v "$_v" '%d' "$_w"
}

repeat_ch() {
    local ch="$1" n="$2" __v="$3" sp=""
    if (( n <= 0 )); then printf -v "$__v" '%s' ""; return; fi
    printf -v sp '%*s' "$n" ''
    printf -v "$__v" '%s' "${sp// /$ch}"
}

# progress_bar <percent> <outvar> [cells]
# Renders a bar that spans the output pane (default 100 cells), e.g.
# "[##########...----------]  50%". The cell count is reduced automatically
# when the pane is narrower than the requested width, so the bar always fits
# between the borders. The percentage is right-aligned in 3 columns, making
# the total width constant - the line is rewritten in place, so a changing
# width would visibly jitter.
progress_bar() {
    local _pct="$1" _v="$2" _cells="${3:-100}"
    local _filled _empty _fb="" _eb=""

    [[ "${_pct}" =~ ^[0-9]+$ ]] || _pct=0
    (( _pct > 100 )) && _pct=100

    # Keep room for "[" + "]" + " " + "100%" = 7 columns inside the pane.
    local _max="${L_INNER_R:-100}"
    (( _max < 12 )) && _max=12
    _max=$(( _max - 7 ))
    (( _cells > _max )) && _cells="$_max"
    (( _cells < 6 )) && _cells=6

    _filled=$(( _pct * _cells / 100 ))
    _empty=$(( _cells - _filled ))
    if (( _filled > 0 )); then
        printf -v _fb '%*s' "$_filled" ''
        _fb="${_fb// /█}"
    fi
    if (( _empty > 0 )); then
        printf -v _eb '%*s' "$_empty" ''
        _eb="${_eb// /░}"
    fi
    printf -v "${_v}" '[%s%s] %3d%%' "${_fb}" "${_eb}" "$_pct"
}

# stream_handle_line <text>
# Handles one line of child output. A child may emit "@@PROGRESS <pct>" to
# drive a SINGLE-LINE progress bar: instead of appending a new line, the same
# output line is rewritten in place. "@@PROGRESS CLEAR" removes it again.
# This keeps the pane clean - no dots, no scrolling, no thousands of lines.
stream_handle_line() {
    local _line="$1" _pct="" _bar="" _cr=$'\r' _tail="" _head=""
    local _replace=0

    case "${_line}" in
        "@@PROGRESS CLEAR")
            if (( PROGRESS_ACTIVE == 1 )); then
                if (( ${#LOG_BUFFER[@]} > 0 )); then
                    LOG_BUFFER=("${LOG_BUFFER[@]:0:${#LOG_BUFFER[@]}-1}")
                fi
                PROGRESS_ACTIVE=0
            fi
            return 0
            ;;
        "@@PROGRESS "*)
            _pct="${_line#@@PROGRESS }"
            _pct="${_pct%% *}"
            progress_bar "${_pct}" _bar
            if (( PROGRESS_ACTIVE == 1 )) && (( ${#LOG_BUFFER[@]} > 0 )); then
                LOG_BUFFER[-1]="${_bar}"          # update in place
            else
                LOG_BUFFER+=("${_bar}")
                PROGRESS_ACTIVE=1
            fi
            if (( SCROLL_FOLLOW == 1 )); then
                SCROLL_OFFSET=$(( ${#LOG_BUFFER[@]} - OUT_ROWS ))
                (( SCROLL_OFFSET < 0 )) && SCROLL_OFFSET=0
            fi
            return 0
            ;;
    esac

    # The fragment line (if any) already contains the start of this text, so
    # the finished line REPLACES it instead of being appended twice.
    if (( PARTIAL_ACTIVE == 1 )) && (( ${#LOG_BUFFER[@]} > 0 )); then
        PARTIAL_ACTIVE=0
        _replace=1
    fi

    # ---- carriage returns ------------------------------------------------
    # dnf/yum redraw a progress bar with "\r" instead of "\n":
    #     25%\r50%\r100%\n
    # Appending that as separate lines is what filled the pane with hundreds
    # of useless bar fragments and pushed the installer's prompts off screen.
    if [[ "$_line" == *"$_cr"* ]]; then
        _tail="${_line##*"$_cr"}"          # text after the LAST CR
        _head="${_line%"$_cr"}"            # line minus a trailing CR
        if [[ -z "$_tail" ]]; then
            # Ends with CR: the pty turns every "\n" into "\r\n", so this is
            # an ordinary line - drop the CR (and any earlier redraws) and
            # append it normally.
            _head="${_head##*"$_cr"}"
            [[ -z "$_head" ]] && return 0
            PROGRESS_ACTIVE=0
            if (( _replace == 1 )); then LOG_BUFFER[-1]="${_head}"
            else add_output_line "${_head}"; fi
            return 0
        fi
        # Several updates in one read: keep only the final state and OVERWRITE
        # the current line instead of adding a new one.
        if (( _replace == 1 )); then PROGRESS_ACTIVE=1; fi
        if (( PROGRESS_ACTIVE == 1 )) && (( ${#LOG_BUFFER[@]} > 0 )); then
            LOG_BUFFER[-1]="${_tail}"
        else
            LOG_BUFFER+=("${_tail}")
            PROGRESS_ACTIVE=1
        fi
        if (( SCROLL_FOLLOW == 1 )); then
            SCROLL_OFFSET=$(( ${#LOG_BUFFER[@]} - OUT_ROWS ))
            (( SCROLL_OFFSET < 0 )) && SCROLL_OFFSET=0
        fi
        return 0
    fi

    PROGRESS_ACTIVE=0
    if (( _replace == 1 )); then
        LOG_BUFFER[-1]="${_line}"
        if (( SCROLL_FOLLOW == 1 )); then
            SCROLL_OFFSET=$(( ${#LOG_BUFFER[@]} - OUT_ROWS ))
            (( SCROLL_OFFSET < 0 )) && SCROLL_OFFSET=0
        fi
    else
        add_output_line "${_line}"
    fi
}

# stream_handle_partial <text>
# Shows a fragment that has NOT been newline-terminated yet, such as an
# installer prompt ("Press ENTER to accept ..."). Without this it would sit in
# the reader's buffer and stay invisible until the next full line arrives -
# which never happens when the child is waiting for an answer.
stream_handle_partial() {
    local _t="$1"
    [[ -z "$_t" ]] && return 0

    if (( PARTIAL_ACTIVE == 1 )) && (( ${#LOG_BUFFER[@]} > 0 )); then
        LOG_BUFFER[-1]="${_t}"            # grow the live line in place
    else
        LOG_BUFFER+=("${_t}")
        PARTIAL_ACTIVE=1
    fi
    if (( SCROLL_FOLLOW == 1 )); then
        SCROLL_OFFSET=$(( ${#LOG_BUFFER[@]} - OUT_ROWS ))
        (( SCROLL_OFFSET < 0 )) && SCROLL_OFFSET=0
    fi
    SCROLL_NEEDED=1
}

# fitf <string> <width> <fillchar> <outvar>
# Clips to <width> display columns then pads with <fillchar>. The ONLY place
# text touches a border, so a long label can never push an edge out.
fitf() {    local _s="$1" _width="$2" _fill="${3:- }" _v="$4"
    local _n=${#_s} _i=0 _w=0 _out="" _pad="" _limit _j _cc
    if (( _width <= 0 )); then printf -v "$_v" '%s' ""; return; fi

    # Fast path: pure printable ASCII (space..tilde, no SGR, no multibyte).
    # One column per byte, so this is a substring plus padding. Installer
    # output is almost entirely ASCII and this keeps a full pane repaint in the
    # low milliseconds instead of hundreds - which is what makes typing
    # responsive. The class is applied through a parameter expansion because a
    # literal space is not allowed inside [[ ]] globs.
    local _pv="${_s//[^ -~]/}"
    if (( ${#_pv} == ${#_s} )); then
        if (( _n > _width )); then
            if (( _width >= 4 )); then
                printf -v "$_v" '%s...' "${_s:0:$(( _width - 3 ))}"
            else
                printf -v "$_v" '%s' "${_s:0:_width}"
            fi
            return
        fi
        if (( _n < _width )); then
            repeat_ch "$_fill" $(( _width - _n )) _pad
            printf -v "$_v" '%s%s' "$_s" "$_pad"
        else
            printf -v "$_v" '%s' "$_s"
        fi
        return
    fi

    _limit=$_width
    while (( _i < _n )); do
        # SGR colour sequences occupy no columns: copy them verbatim and keep
        # measuring the visible text.
        if [[ "${_s:_i:1}" == $'\e' ]]; then
            sgr_end "$_s" "$_i"
            _out+="${_s:_i:$(( SGR_END - _i ))}"
            _i=$SGR_END
            continue
        fi
        uw_at "$_s" "$_i"
        (( _w + UW_W > _limit )) && break
        _out+="${_s:_i:UW_N}"
        _w=$(( _w + UW_W )); _i=$(( _i + UW_N ))
    done
    if (( _i < _n )); then
        # Truncated: reserve 3 columns for an ASCII marker so no non-ASCII
        # glyph is ever needed inside a framed cell.
        if (( _width >= 4 )); then
            _limit=$(( _width - 3 ))
            _out=""; _w=0; _i=0
            while (( _i < _n )); do
                if [[ "${_s:_i:1}" == $'\e' ]]; then
                    sgr_end "$_s" "$_i"
                    _out+="${_s:_i:$(( SGR_END - _i ))}"
                    _i=$SGR_END
                    continue
                fi
                uw_at "$_s" "$_i"
                (( _w + UW_W > _limit )) && break
                _out+="${_s:_i:UW_N}"
                _w=$(( _w + UW_W )); _i=$(( _i + UW_N ))
            done
            _out+="..."; _w=$(( _w + 3 ))
        fi
    fi
    (( _w < _width )) && repeat_ch "$_fill" $(( _width - _w )) _pad && _out+="$_pad"
    printf -v "$_v" '%s' "$_out"
}

# NOTE: the value parameter must NOT be named "s" - callers pass "s" as the
# output variable name and a local of that name would shadow it.
# SGR colour sequences (\e[...m) are PRESERVED so a line can carry its own
# colours; every other control/escape sequence is stripped so a child process
# can never move the cursor or corrupt the frame.
sanitize() {
    local str="$1" __v="$2"
    local n i c out="" st=0 seq=""
    str="${str//$'\t'/    }"
    str="${str//$'\r'/}"
    if [[ "$str" == *[$'\x01'-$'\x1F']* ]]; then
        n=${#str}
        for (( i = 0; i < n; i++ )); do
            c="${str:i:1}"
            if (( st == 0 )); then
                if [[ "$c" == $'\e' ]]; then st=1; seq=$'\e'; continue; fi
                [[ "$c" < $'\x20' ]] && continue
                out+="$c"
            elif (( st == 1 )); then
                seq+="$c"
                if [[ "$c" == '[' ]]; then
                    st=2
                else
                    st=0; seq=""          # not a CSI - discard
                fi
            else
                seq+="$c"
                if [[ "$c" > $'\x3F' ]]; then
                    [[ "$c" == 'm' ]] && out+="$seq"   # keep SGR only
                    st=0; seq=""
                fi
            fi
        done
        str="$out"
    fi
    printf -v "$__v" '%s' "$str"
}

# ------------------------------------------------------------
# Terminal
# ------------------------------------------------------------
get_size() {
    local sz="" t=""
    T_COLS=0
    T_LINES=0
    if [[ "${IS_TTY:-0}" == "1" ]]; then
        sz="$(stty size 2>/dev/null </dev/tty)"
        if [[ "$sz" =~ ^([0-9]+)[[:space:]]+([0-9]+)$ ]]; then
            T_LINES="${BASH_REMATCH[1]}"
            T_COLS="${BASH_REMATCH[2]}"
        fi
    fi
    if (( T_COLS <= 0 || T_LINES <= 0 )) && command -v tput >/dev/null 2>&1; then
        t="$(tput cols 2>/dev/null)"
        [[ "$t" =~ ^[0-9]+$ ]] && T_COLS="$t"
        t="$(tput lines 2>/dev/null)"
        [[ "$t" =~ ^[0-9]+$ ]] && T_LINES="$t"
    fi
    (( T_COLS <= 0 )) && T_COLS=${COLUMNS:-80}
    (( T_LINES <= 0 )) && T_LINES=${LINES:-24}
    [[ "$T_COLS" =~ ^[0-9]+$ ]] || T_COLS=80
    [[ "$T_LINES" =~ ^[0-9]+$ ]] || T_LINES=24
    (( T_COLS < 1 )) && T_COLS=80
    (( T_LINES < 1 )) && T_LINES=24
}

# ------------------------------------------------------------
# Live stats - pure /proc reads, zero forks, no `top` stall
# ------------------------------------------------------------
read_stats() {
    local -a f
    local i t=0 idle=0
    local k v _rest total=0 avail=0 mfree=0 mbuf=0 mcached=0

    if read -r -a f < /proc/stat 2>/dev/null; then
        for (( i = 1; i <= 8; i++ )); do
            t=$(( t + ${f[i]:-0} ))
        done
        idle=$(( ${f[4]:-0} + ${f[5]:-0} ))
        if (( CPU_PREV_T > 0 && t > CPU_PREV_T )); then
            local dt=$(( t - CPU_PREV_T ))
            local di=$(( idle - CPU_PREV_I ))
            CPU_PCT=$(( (dt - di) * 100 / dt ))
            (( CPU_PCT < 0 )) && CPU_PCT=0
            (( CPU_PCT > 100 )) && CPU_PCT=100
        fi
        CPU_PREV_T=$t
        CPU_PREV_I=$idle
    fi

    while read -r k v _rest 2>/dev/null; do
        case "$k" in
            MemTotal:)     total=$v ;;
            MemAvailable:) avail=$v ;;
            MemFree:)      mfree=$v ;;
            Buffers:)      mbuf=$v ;;
            Cached:)       mcached=$v ;;
        esac
        (( total > 0 && avail > 0 )) && break
    done < /proc/meminfo

    # Older kernels have no MemAvailable; approximate it.
    if (( total > 0 && avail <= 0 )); then
        avail=$(( mfree + mbuf + mcached ))
    fi

    if (( total > 0 )); then
        RAM_TOTAL_MB=$(( total / 1024 ))
        RAM_USED_MB=$(( (total - avail) / 1024 ))
        RAM_PCT=$(( (total - avail) * 100 / total ))
    fi
}

# ------------------------------------------------------------
# Output buffer
# ------------------------------------------------------------
add_output_line() {
    local s
    sanitize "$1" s
    LOG_BUFFER+=("$s")
    if (( ${#LOG_BUFFER[@]} > LOG_CAP )); then
        LOG_BUFFER=("${LOG_BUFFER[@]:1000}")
    fi
    if (( SCROLL_FOLLOW == 1 )); then
        SCROLL_OFFSET=$(( ${#LOG_BUFFER[@]} - OUT_ROWS ))
        (( SCROLL_OFFSET < 0 )) && SCROLL_OFFSET=0
    fi
}

# snap_output_bottom — resume tail-following and jump to the newest line.
# Used whenever the user answers a prompt: they must see the latest output.
snap_output_bottom() {
    SCROLL_FOLLOW=1
    SCROLL_OFFSET=$(( ${#LOG_BUFFER[@]} - OUT_ROWS ))
    (( SCROLL_OFFSET < 0 )) && SCROLL_OFFSET=0
}

scroll() {
    local d="$1" max
    # Scrollback inside the pane is purely in-memory, but the user asked for it
    # to be switchable off; when off the pane simply tails the newest lines.
    [[ "${NO_SCROLL:-0}" == "1" ]] && return 0
    SCROLL_FOLLOW=0
    SCROLL_OFFSET=$(( SCROLL_OFFSET + d ))
    max=$(( ${#LOG_BUFFER[@]} - OUT_ROWS ))
    (( max < 0 )) && max=0
    (( SCROLL_OFFSET > max )) && SCROLL_OFFSET=$max
    (( SCROLL_OFFSET < 0 )) && SCROLL_OFFSET=0
    (( SCROLL_OFFSET >= max )) && SCROLL_FOLLOW=1
    # Only the output pane changes on a scroll, so request a pane repaint
    # rather than a full frame. Critical for mouse-wheel bursts over SSH.
    SCROLL_NEEDED=1
}

# ------------------------------------------------------------
# Geometry helper - single source of truth
# ------------------------------------------------------------
layout() {
    # STRICT DRAWING BOUNDARY
    #   rows : 1 .. LINES-1   (the footer is the last row we touch;
    #                          row LINES is never written at all)
    #   cols : 1 .. COLS-1    (the rightmost terminal column is never written)
    # Writing the bottom-right cell is the one thing that reliably makes a
    # terminal start a new scrollback line / paint its scrollbar, so the whole
    # canvas is inset by one column and the final row is left blank.
    L_COLS=$(( T_COLS - 1 ))
    (( L_COLS < 1 )) && L_COLS=1
    L_LINES=$T_LINES
    L_LEFT=$(( L_COLS * 30 / 100 ))     # wide enough for " 2) Install SSL (..."
    (( L_LEFT < 26 )) && L_LEFT=26
    (( L_LEFT > 40 )) && L_LEFT=40
    (( L_LEFT > L_COLS - 30 )) && L_LEFT=$(( L_COLS - 30 ))
    L_RIGHT=$(( L_COLS - L_LEFT - 1 ))     # 1 column reserved for the shadow
    L_TOP=5
    # Footer on L_LINES-1, bottom border on L_LINES-2, so the LAST text row is
    # L_LINES-3 and the active prompt is never hidden behind the border.
    # Row L_LINES itself is never drawn.
    L_FOOTER=$(( L_LINES - 1 ))
    L_BOTTOM=$(( L_LINES - 2 ))
    L_PANEL_H=$(( L_BOTTOM - L_TOP + 1 ))
    L_CONTENT_H=$(( L_PANEL_H - 2 ))
    (( L_CONTENT_H < 1 )) && L_CONTENT_H=1
    L_INNER_L=$(( L_LEFT - 2 ))
    L_INNER_R=$(( L_RIGHT - 2 ))
    (( L_INNER_L < 1 )) && L_INNER_L=1
    (( L_INNER_R < 1 )) && L_INNER_R=1
    OUT_ROWS=$L_CONTENT_H
}

# ------------------------------------------------------------
# Pars Avan branding block for the bottom of the Navigation pane.
# Pure Bash: the .webp cannot be drawn, so this is block-character art.
# Wrapped to the live pane width and hidden when there is not enough room.
# ------------------------------------------------------------
wrap_add() {
    local text="$1" w="$2"
    local line="" word
    for word in $text; do
        if (( ${#line} == 0 )); then
            line="$word"
        elif (( ${#line} + 1 + ${#word} <= w )); then
            line+=" $word"
        else
            BRAND_LINES+=("$line")
            line="$word"
        fi
    done
    [[ -n "$line" ]] && BRAND_LINES+=("$line")
}

build_branding() {
    local w="$L_INNER_L"
    BRAND_LINES=()
    BRAND_H=0
    SHOW_BRAND=0
    (( w < 8 )) && return 0

    if (( w >= 14 )); then
        BRAND_LINES+=("██████████████")
        BRAND_LINES+=("█ PARS AVAN  █")
    else
        BRAND_LINES+=("PARS AVAN")
    fi
    BRAND_LINES+=("")
    wrap_add "Contact Us:" "$w"
    wrap_add "2nd Floor, No. 333, Shahid Dastgardi (Zafar) St., Jordan, Tehran" "$w"
    wrap_add "Tel: 02191005418" "$w"
    wrap_add "Sales (24/7): 09389094141" "$w"

    BRAND_H=${#BRAND_LINES[@]}
    # only if the menu (headers included) plus a 1-row gap still fits above it
    if (( L_CONTENT_H >= ${#NAV_LINES[@]} + 1 + BRAND_H )); then
        SHOW_BRAND=1
    fi
}

# ------------------------------------------------------------
# Renderer
# ------------------------------------------------------------
render_too_small() {
    local msg buf r tmp w
    msg="Terminal too small: ${T_COLS}x${T_LINES} (need ${MIN_COLS}x${MIN_ROWS}) - enlarge window or press q"
    r=$(( T_LINES / 2 )); (( r < 1 )) && r=1
    # Same strict boundary: never reach the last column.
    w=$(( T_COLS - 1 )); (( w < 1 )) && w=1
    fitf "$msg" "$w" " " tmp
    buf=$'\e[H\e['"$r"';1H'"${FG_ERR}${C_BOLD}${tmp}${C_RESET}"
    printf '\e[?2026h%s\e[1;1H\e[?2026l' "$buf"
}

# ------------------------------------------------------------
# svc_refresh — cache the state of the five core IceWarp services so the header
# can show them at a glance. Refreshed at most every 3 s, because the header is
# repainted once a second and pgrep/icewarpd must not run on every frame.
# ------------------------------------------------------------
svc_refresh() {
    (( IW_INSTALLED == 1 )) || return 0
    local _now=$SECONDS
    (( _now - SVC_LAST < 3 )) && return 0
    SVC_LAST=$_now

    local _root="${IW_ROOT:-/opt/icewarp}"
    local _d="${_root}/icewarpd.sh"
    local _s="" _p="" _c=""

    for _s in "${IW_SERVICES[@]}"; do
        _p="${SVC_PATH[${_s}]:-${_s}}"        # real binary path, e.g. sophos/savdid
        _c="${SVC_CHECK[${_s}]:-${_s}}"       # name icewarpd.sh knows, e.g. groupware

        # Primary: the service process itself.
        if command -v pgrep >/dev/null 2>&1 && pgrep -f "${_root}/${_p}" >/dev/null 2>&1; then
            SVC_UP["${_s}"]=1
            continue
        fi
        # Fallback: IceWarp's own init script.
        if [[ -x "${_d}" ]] \
           && timeout 3 "${_d}" --check "${_c}" >/dev/null 2>&1; then
            SVC_UP["${_s}"]=1
        else
            SVC_UP["${_s}"]=0
        fi
    done
    return 0
}

# Header rows 1..4 only - used for the cheap stats refresh.
render_header() {
    local cols="$L_COLS" buf="" tmp cpu ram info stat
    local prefix suffix p1w=0 vw=0 icol inner

    fitf " IceWarp Health Agent " $(( cols - 2 )) "$B_H" tmp
    buf+=$'\e[1;1H'"${BG_HDR}${FG_TITLE}${B_TL}${FG_BORDER}${tmp}${FG_TITLE}${B_TR}${C_RESET}"

    prefix="OS: ${OS_NAME} ${OS_VERSION}  |  IceWarp: "
    suffix="  |  Path: ${IW_PATH}"
    info="${prefix}${IW_VERSION}${suffix}"
    fitf "$info" $(( cols - 2 )) " " tmp
    buf+=$'\e[2;1H'"${BG_HDR}${FG_BORDER}${B_V}${FG_TXT}${tmp}${FG_BORDER}${B_V}${C_RESET}"

    # Installed IceWarp older than the tarball's VERSION -> blink the value.
    if (( VERSION_STALE == 1 )); then
        dw "$prefix" p1w
        dw "$IW_VERSION" vw
        inner=$(( cols - 2 ))
        if (( p1w + vw <= inner )); then
            icol=$(( 2 + p1w ))
            if (( BLINK_ON == 1 )); then
                buf+=$'\e[2;'"${icol}"'H'"${BG_HDR}${FG_WARN}${C_BOLD}${IW_VERSION}${C_RESET}"
            else
                buf+=$'\e[2;'"${icol}"'H'"${BG_HDR}${FG_ERR}${C_BOLD}${IW_VERSION}${C_RESET}"
            fi
        fi
    fi

    if (( CPU_PCT < 0 )); then cpu="CPU: --"; else cpu="CPU: ${CPU_PCT}%"; fi
    if (( RAM_TOTAL_MB > 0 )); then
        ram="RAM: ${RAM_PCT}% ${RAM_USED_MB}M/${RAM_TOTAL_MB}M"
    else
        ram="RAM: --"
    fi

    if (( IW_INSTALLED == 1 )); then
        # At-a-glance health of the six core IceWarp services. RAM is shown as a
        # percentage only here, so all six fit on a narrow terminal.
        svc_refresh
        local _svc="" _s="" _ram_s=""
        if (( RAM_TOTAL_MB > 0 )); then
            _ram_s="RAM: ${RAM_PCT}%"
        else
            _ram_s="RAM: --"
        fi
        for _s in "${IW_SERVICES[@]}"; do
            if [[ "${SVC_UP[${_s}]:-0}" == "1" ]]; then
                _svc+="${FG_OK}[${_s}:OK]${C_RESET} "
            else
                _svc+="${FG_ERR}[${_s}:DOWN]${C_RESET} "
            fi
        done
        stat="${cpu}  |  ${_ram_s}  |  Services: ${_svc}|  Status: ${STATUS_MSG}"
    else
        stat="${cpu}  |  ${ram}  |  Agent: v${AGENT_VERSION:-0.8.1}  |  Status: ${STATUS_MSG}"
    fi
    fitf "$stat" $(( cols - 2 )) " " tmp
    buf+=$'\e[3;1H'"${BG_HDR}${FG_BORDER}${B_V}${FG_ACC}${tmp}${FG_BORDER}${B_V}${C_RESET}"

    repeat_ch "$B_H" $(( cols - 2 )) tmp
    buf+=$'\e[4;1H'"${BG_HDR}${FG_BORDER}${B_BL}${tmp}${B_BR}${C_RESET}"

    # Build only: the caller appends this to the frame buffer so the WHOLE
    # screen goes out in one write (double buffering - no tearing).
    RH_BUF="$buf"
}

render_stats_only() {
    layout
    if (( L_COLS < MIN_COLS || L_LINES < MIN_ROWS )); then render_too_small; return; fi
    render_header
    # One write for the whole header block.
    printf '\e[?2026h\e[?7l%s\e[1;1H\e[?2026l' "$RH_BUF"
}

# Repaints ONLY the right-hand output pane. Used for scrolling so that a burst
# of mouse-wheel events costs one cheap update instead of N full frames.
render_output_pane() {
    if (( T_COLS < MIN_COLS || T_LINES < MIN_ROWS )); then return 0; fi
    layout
    local col=$(( L_LEFT + 2 ))
    local buf="" rt rb rc rc2 r row i loidx rtitle last

    printf '\e[?2026h\e[?7l'
    for (( r = 0; r < L_PANEL_H; r++ )); do
        row=$(( L_TOP + r ))
        if (( r == 0 )); then
            rtitle=" Execution Output "
            if (( ${#LOG_BUFFER[@]} > OUT_ROWS )); then
                last=$(( SCROLL_OFFSET + OUT_ROWS ))
                (( last > ${#LOG_BUFFER[@]} )) && last=${#LOG_BUFFER[@]}
                rtitle=" Output ${SCROLL_OFFSET}-${last}/${#LOG_BUFFER[@]} "
            fi
            fitf "$rtitle" "$L_INNER_R" "$B_H" rt
            buf+=$'\e['"$row"';'"$col"'H'"${BG_EXEC}${FG_BORDER}${B_TL}${rt}${B_TR}${C_RESET}"
        elif (( r == L_PANEL_H - 1 )); then
            repeat_ch "$B_H" "$L_INNER_R" rb
            buf+=$'\e['"$row"';'"$col"'H'"${BG_EXEC}${FG_BORDER}${B_BL}${rb}${B_BR}${C_RESET}"
        else
            i=$(( r - 1 ))
            loidx=$(( SCROLL_OFFSET + i ))
            if (( loidx < ${#LOG_BUFFER[@]} )); then
                fitf "${LOG_BUFFER[loidx]}" "$L_INNER_R" " " rc
                line_color "${LOG_BUFFER[loidx]}"
                pane_safe "${rc}" rc2
                buf+=$'\e['"$row"';'"$col"'H'"${BG_EXEC}${FG_BORDER}${B_V}${BG_EXEC}${LINE_FG}${rc2}${C_RESET}${FG_BORDER}${B_V}${C_RESET}"
            else
                fitf "" "$L_INNER_R" " " rc
                buf+=$'\e['"$row"';'"$col"'H'"${BG_EXEC}${FG_BORDER}${B_V}${rc}${FG_BORDER}${B_V}${C_RESET}"
            fi
        fi
    done

    # Overflow hint on the last content row while scrolled away from the tail.
    if [[ "${SCROLL_FOLLOW:-1}" == "0" ]] \
       && (( SCROLL_OFFSET + OUT_ROWS < ${#LOG_BUFFER[@]} )) \
       && (( L_PANEL_H > 2 )); then
        fitf "${OVH_TEXT}" "$L_INNER_R" " " rt
        buf+=$'\e['"$(( L_TOP + L_PANEL_H - 2 ))"';'"$(( col + 1 ))"'H'"${BG_EXEC}${FG_WARN}${rt}${FG_BORDER}${B_V}${C_RESET}"
    fi
    printf '%s\e[1;1H\e[?2026l' "$buf"
}

# Cached, fully rendered Navigation pane rows. The pane only changes when the
# selection, the geometry or the menu labels change, so it is built once and
# reused by every repaint during a stream (this is what keeps the per-refresh
# cost low enough that typing stays responsive).
NAV_CACHE_KEY=""
NAV_CACHE_ROWS=()

nav_cache_refresh() {
    local _key="${MENU_SEL}|${IW_INSTALLED}|${L_LEFT}|${L_INNER_L}|${L_CONTENT_H}|${L_PANEL_H}|${SHOW_BRAND}|${BRAND_H}|${#NAV_LINES[@]}"
    if [[ "${_key}" == "${NAV_CACHE_KEY}" && ${#NAV_CACHE_ROWS[@]} -gt 0 ]]; then
        return 0
    fi
    NAV_CACHE_KEY="${_key}"
    NAV_CACHE_ROWS=()

    local r i lc
    for (( r = 0; r < L_PANEL_H; r++ )); do
        if (( r == 0 )); then
            fitf " Navigation " "$L_INNER_L" "$B_H" lc
            NAV_CACHE_ROWS+=("${FG_BORDER}${B_TL}${lc}${B_TR}${C_RESET}")
        elif (( r == L_PANEL_H - 1 )); then
            repeat_ch "$B_H" "$L_INNER_L" lc
            NAV_CACHE_ROWS+=("${FG_BORDER}${B_BL}${lc}${B_BR}${C_RESET}")
        else
            i=$(( r - 1 ))
            if (( i < ${#NAV_LINES[@]} )); then
                fitf "${NAV_LINES[i]}" "$L_INNER_L" " " lc
                if (( i < ${#NAV_ITEM[@]} )) && (( NAV_ITEM[i] >= 0 )) \
                   && (( NAV_ITEM[i] == MENU_SEL )); then
                    NAV_CACHE_ROWS+=("${BG_SEL}${FG_SEL}${C_BOLD}${lc}${BG_NAV}${C_RESET}")
                elif (( i < ${#NAV_ITEM[@]} )) && (( NAV_ITEM[i] < 0 )); then
                    if [[ -n "${NAV_LINES[i]}" ]]; then
                        NAV_CACHE_ROWS+=("${FG_ACC}${C_BOLD}${lc}${C_RESET}")
                    else
                        NAV_CACHE_ROWS+=("${lc}")
                    fi
                else
                    NAV_CACHE_ROWS+=("${FG_TXT}${lc}${C_RESET}")
                fi
            elif (( SHOW_BRAND == 1 && i >= L_CONTENT_H - BRAND_H )); then
                fitf "${BRAND_LINES[i - (L_CONTENT_H - BRAND_H)]}" "$L_INNER_L" " " lc
                NAV_CACHE_ROWS+=("${FG_DIM}${lc}${C_RESET}")
            else
                fitf "" "$L_INNER_L" " " lc
                NAV_CACHE_ROWS+=("${lc}")
            fi
        fi
    done
    return 0
}

# Builds the menu lines and the branding only when something that affects them
# actually changed, then (re)builds the cached Navigation rows. Rebuilding the
# menu on every repaint cost ~265 ms per frame, which starved the input loop
# and made typing crawl.
MENU_BUILD_KEY=""

nav_refresh_all() {
    local _k="${MENU_SEL}|${IW_INSTALLED}|${AGENT_VERSION}|${L_LEFT}|${L_INNER_L}|${L_CONTENT_H}|${L_PANEL_H}|${T_COLS}|${T_LINES}"
    if [[ "${_k}" != "${MENU_BUILD_KEY}" ]]; then
        build_menu_lines
        build_branding
        MENU_BUILD_KEY="${_k}"
        NAV_CACHE_KEY=""        # force the row cache to rebuild
    fi
    nav_cache_refresh
}

# Repaints ONLY the text lines inside the Output pane. No header, no
# navigation menu, no borders, no title - just the ~60x20 text box.
# This is what runs while a module streams: a small region repaint is smooth
# even on Windows Terminal, whereas a full-screen redraw tears and flickers.
render_output_pane_only() {
    if (( T_COLS < MIN_COLS || T_LINES < MIN_ROWS )); then return 0; fi
    layout

    local col=$(( L_LEFT + 2 ))
    local buf="" rc rc2 lc row r i loidx mx navline pad

    # Keep the newest line flush against the bottom border (row L_BOTTOM-1).
    if (( SCROLL_FOLLOW == 1 )); then
        SCROLL_OFFSET=$(( ${#LOG_BUFFER[@]} - OUT_ROWS ))
        (( SCROLL_OFFSET < 0 )) && SCROLL_OFFSET=0
    else
        mx=$(( ${#LOG_BUFFER[@]} - OUT_ROWS ))
        (( mx < 0 )) && mx=0
        (( SCROLL_OFFSET > mx )) && SCROLL_OFFSET=$mx
    fi

    nav_refresh_all        # menu + branding + nav rows, all cached

    buf+=$'\e[?2026h\e[?7l'
    for (( r = 0; r <= L_PANEL_H - 1; r++ )); do
        row=$(( L_TOP + r ))
        navline="${NAV_CACHE_ROWS[r]}"

        # ---- right column: the streamed text
        if (( r == 0 )); then
            fitf " Execution Output " "$L_INNER_R" "$B_H" rc
            buf+=$'\e['"$row"';1H'"${BG_NAV}${FG_BORDER}${B_V}${navline}${FG_BORDER}${B_V}${C_RESET}${BG_SHADOW}${FG_SHADOW}${SHADOW_CH}${C_RESET}${BG_EXEC}${FG_BORDER}${B_TL}${rc}${B_TR}${C_RESET}"
            continue
        elif (( r == L_PANEL_H - 1 )); then
            repeat_ch "$B_H" "$L_INNER_R" rc
            buf+=$'\e['"$row"';1H'"${BG_NAV}${FG_BORDER}${B_V}${navline}${FG_BORDER}${B_V}${C_RESET}${BG_SHADOW}${FG_SHADOW}${SHADOW_CH}${C_RESET}${BG_EXEC}${FG_BORDER}${B_BL}${rc}${B_BR}${C_RESET}"
            continue
        fi

        i=$(( r - 1 ))
        loidx=$(( SCROLL_OFFSET + i ))
        if (( loidx < ${#LOG_BUFFER[@]} )); then
            fitf "${LOG_BUFFER[loidx]}" "$L_INNER_R" " " rc
            line_color "${LOG_BUFFER[loidx]}"
            pane_safe "${rc}" rc2
        else
            fitf "" "$L_INNER_R" " " rc
            rc2="${rc}"
        fi
        # Split the padding off the text and reset in between: a colour that the
        # child opened and never closed is terminated BEFORE the padding, so it
        # can neither tint the empty part of the pane nor bleed into the border.
        pad="${rc2##*[! ]}"
        rc2="${rc2%"${pad}"}"
        buf+=$'\e['"$row"';1H'"${BG_NAV}${FG_BORDER}${B_V}${navline}${FG_BORDER}${B_V}${C_RESET}${BG_SHADOW}${FG_SHADOW}${SHADOW_CH}${C_RESET}${BG_EXEC}${C_RESET}${FG_BORDER}${B_V}${C_RESET}${BG_EXEC}${LINE_FG}${rc2}${C_RESET}${BG_EXEC}${pad}${C_RESET}${FG_BORDER}${B_V}${C_RESET}"
    done
    printf '%s\e[1;1H\e[?2026l' "$buf"
}

render_frame() {
    local _force="${1:-}"
    if (( T_COLS < MIN_COLS || T_LINES < MIN_ROWS )); then
        render_frame_small
        return
    fi
    layout
    if (( L_COLS < MIN_COLS || L_LINES < MIN_ROWS )); then
        render_frame_small
        return
    fi

    # While an action is executing, the header and the Navigation pane are
    # FROZEN. A full repaint here is what made both panes flash on every output
    # chunk, so any request is downgraded to a pane-only repaint. The caller
    # asks for a full frame with `render_frame force` when the action is over.
    if (( ACTION_RUNNING == 1 )) && [[ "$_force" != "force" ]]; then
        render_output_pane_only
        return 0
    fi

    local buf="" tmp lb lt rb rt lc rc rc2 row r i loidx seg lrow rrow bidx pad

    # Keep the window inside the buffer and, when following, flush against the
    # bottom border (newest line on row L_BOTTOM-1, no blank line below it).
    if (( SCROLL_FOLLOW == 1 )); then
        SCROLL_OFFSET=$(( ${#LOG_BUFFER[@]} - OUT_ROWS ))
        (( SCROLL_OFFSET < 0 )) && SCROLL_OFFSET=0
    else
        local _mx=$(( ${#LOG_BUFFER[@]} - OUT_ROWS ))
        (( _mx < 0 )) && _mx=0
        (( SCROLL_OFFSET > _mx )) && SCROLL_OFFSET=$_mx
    fi

    nav_refresh_all       # menu + branding, rebuilt only when they change

    # DOUBLE BUFFERING: the entire frame - prologue, header, both panes,
    # overflow hint and footer - is assembled here in memory and written with
    # ONE printf at the end. Nothing touches the terminal until it is complete,
    # so there is no tearing and no partial repaint.
    #
    # There is deliberately NO \e[2J (would flicker) and NO \e[?1049h either:
    # re-entering the alternate screen buffer CLEARS it on most terminals,
    # which is what produced the black flash every second.
    buf+=$'\e[?2026h\e[?7l\e[1;1H'
    render_header
    buf+="${RH_BUF}"

    # ---- panel body
    for (( r = 0; r < L_PANEL_H; r++ )); do
        row=$(( L_TOP + r ))

        if (( r == 0 )); then
            fitf " Navigation " "$L_INNER_L" "$B_H" lt
            local rtitle=" Execution Output "
            if (( ${#LOG_BUFFER[@]} > OUT_ROWS )); then
                local last=$(( SCROLL_OFFSET + OUT_ROWS ))
                (( last > ${#LOG_BUFFER[@]} )) && last=${#LOG_BUFFER[@]}
                rtitle=" Output ${SCROLL_OFFSET}-${last}/${#LOG_BUFFER[@]} "
            fi
            fitf "$rtitle" "$L_INNER_R" "$B_H" rt
            lrow="${FG_BORDER}${B_TL}${lt}${B_TR}${C_RESET}"
            rrow="${FG_BORDER}${B_TL}${rt}${B_TR}${C_RESET}"
        elif (( r == L_PANEL_H - 1 )); then
            repeat_ch "$B_H" "$L_INNER_L" lb
            repeat_ch "$B_H" "$L_INNER_R" rb
            lrow="${FG_BORDER}${B_BL}${lb}${B_BR}${C_RESET}"
            rrow="${FG_BORDER}${B_BL}${rb}${B_BR}${C_RESET}"
        else
            i=$(( r - 1 ))

            # ---- left: menu (section headers + numbered items), then branding
            if (( i < ${#NAV_LINES[@]} )); then
                if (( i < ${#NAV_ITEM[@]} )) && (( NAV_ITEM[i] >= 0 )) \
                   && (( NAV_ITEM[i] == MENU_SEL )); then
                    fitf "${NAV_LINES[i]}" "$L_INNER_L" " " lc
                    lrow="${FG_BORDER}${B_V}${BG_SEL}${FG_SEL}${C_BOLD}${lc}${BG_NAV}${FG_BORDER}${B_V}${C_RESET}"
                elif (( i < ${#NAV_ITEM[@]} )) && (( NAV_ITEM[i] < 0 )); then
                    # section header / spacer
                    fitf "${NAV_LINES[i]}" "$L_INNER_L" " " lc
                    if [[ -n "${NAV_LINES[i]}" ]]; then
                        lrow="${FG_BORDER}${B_V}${FG_ACC}${C_BOLD}${lc}${FG_BORDER}${B_V}${C_RESET}"
                    else
                        lrow="${FG_BORDER}${B_V}${lc}${FG_BORDER}${B_V}${C_RESET}"
                    fi
                else
                    fitf "${NAV_LINES[i]}" "$L_INNER_L" " " lc
                    lrow="${FG_BORDER}${B_V}${FG_TXT}${lc}${FG_BORDER}${B_V}${C_RESET}"
                fi
            elif (( SHOW_BRAND == 1 && i >= L_CONTENT_H - BRAND_H )); then
                bidx=$(( i - (L_CONTENT_H - BRAND_H) ))
                fitf "${BRAND_LINES[bidx]}" "$L_INNER_L" " " lc
                if (( bidx < 2 )); then
                    lrow="${FG_BORDER}${B_V}${FG_BRAND}${C_BOLD}${lc}${FG_BORDER}${B_V}${C_RESET}"
                else
                    lrow="${FG_BORDER}${B_V}${FG_DIM}${lc}${FG_BORDER}${B_V}${C_RESET}"
                fi
            else
                fitf "" "$L_INNER_L" " " lc
                lrow="${FG_BORDER}${B_V}${lc}${FG_BORDER}${B_V}${C_RESET}"
            fi

            # ---- right: output (windowed by SCROLL_OFFSET)
            loidx=$(( SCROLL_OFFSET + i ))
            if (( loidx < ${#LOG_BUFFER[@]} )); then
                fitf "${LOG_BUFFER[loidx]}" "$L_INNER_R" " " rc
                line_color "${LOG_BUFFER[loidx]}"
                pane_safe "${rc}" rc2
                # Hard reset at the START and END of every line, between the
                # text and its padding: a colour that the child opened and
                # never closed cannot bleed into the border or the next row.
                pad="${rc2##*[! ]}"
                rc2="${rc2%"${pad}"}"
                rrow="${C_RESET}${FG_BORDER}${B_V}${C_RESET}${BG_EXEC}${LINE_FG}${rc2}${C_RESET}${BG_EXEC}${pad}${C_RESET}${FG_BORDER}${B_V}${C_RESET}"
            else
                fitf "" "$L_INNER_R" " " rc
                rrow="${FG_BORDER}${B_V}${rc}${FG_BORDER}${B_V}${C_RESET}"
            fi
        fi

        # drop shadow occupies the 1 column between the panes, offset one row down
        seg=$'\e['"$row"';1H'"${BG_NAV}${lrow}"
        if (( r > 0 )); then
            seg+="${BG_SHADOW}${FG_SHADOW}${SHADOW_CH}${C_RESET}"
        else
            seg+="${BG_SHADOW} ${C_RESET}"
        fi
        seg+="${BG_EXEC}${rrow}"
        buf+="$seg"
    done

    # ---- overflow hint on the last content row (scrolled away from the tail)
    if [[ "${SCROLL_FOLLOW:-1}" == "0" ]] \
       && (( SCROLL_OFFSET + OUT_ROWS < ${#LOG_BUFFER[@]} )) \
       && (( L_PANEL_H > 2 )); then
        fitf "${OVH_TEXT}" "$L_INNER_R" " " tmp
        buf+=$'\e['"$(( L_TOP + L_PANEL_H - 2 ))"';'"$(( L_LEFT + 3 ))"'H'"${BG_EXEC}${FG_WARN}${tmp}${FG_BORDER}${B_V}${C_RESET}"
    fi

    # ---- footer on L_LINES-1; the true last row stays blank forever
    if [[ "${RUNNING:-0}" == "1" ]]; then
        local foot="Running...   [PgUp/PgDn] Scroll   [Esc/Ctrl-C] Abort"
    elif [[ "${NO_SCROLL:-0}" == "1" ]]; then
        local foot="[j/k] or [Up/Down] Navigate   Click/Enter Select   [q] Quit"
    else
        local foot="[j/k] or [Up/Down] Navigate   [PgUp/PgDn] Scroll   Click/Enter Select   [q] Quit"
    fi
    # L_COLS is already COLS-1, so this fills columns 1..COLS-1 and leaves
    # the rightmost terminal column untouched.
    fitf "$foot" "$L_COLS" " " tmp
    buf+=$'\e['"$L_FOOTER"';1H'"${BG_HDR}${FG_DIM}${tmp}${C_RESET}"

    printf '%s\e[1;1H\e[?2026l' "$buf"
}

render_frame_small() {
    render_too_small
}

# ------------------------------------------------------------
# Input
# ------------------------------------------------------------
# ------------------------------------------------------------
# read_escape_rest <outvar> [source]
# Called after an ESC byte has been read. Collects the remainder of the escape
# sequence and stores it WITHOUT the leading ESC ("[B", "[5~", "OA" ...).
#   - a CSI sequence is consumed up to and including its final byte (0x40..0x7E),
#     so the "~" of ESC [ 5 ~ never leaks out as a typed character
#   - sets the outvar to "" when nothing follows (a genuine, bare ESC press)
# The 50 ms window is what distinguishes an arrow key from a lone ESC.
# ------------------------------------------------------------
read_escape_rest() {
    local _v="$1" _src="${2:-/dev/tty}"
    local _seq="" _c="" _i=0
    printf -v "$_v" '%s' ""

    # Both reads must consume the SAME stream. A per-command redirect would
    # re-open a regular file from the start on every read.
    exec 7<"$_src" 2>/dev/null || return 0

    IFS= read -rsn1 -t 0.05 _c <&7 2>/dev/null || _c=""

    if [[ "$_c" == "[" || "$_c" == "O" ]]; then
        _seq="$_c"
        # Consume parameters until the final byte of the sequence.
        while (( _i < 4 )); do
            IFS= read -rsn1 -t 0.05 _c <&7 2>/dev/null || { _c=""; break; }
            [[ -z "$_c" ]] && break
            _seq+="$_c"
            [[ "$_c" > $'\x3F' ]] && break      # 0x40..0x7E = final byte
            _i=$(( _i + 1 ))
        done
    fi

    exec 7<&- 2>/dev/null
    printf -v "$_v" '%s' "$_seq"
    return 0
}

# menu_move — move the selection by d, clamped to the selectable items.
menu_move() {
    local d="$1"
    MENU_SEL=$(( MENU_SEL + d ))
    (( MENU_SEL < 0 )) && MENU_SEL=0
    (( MENU_SEL >= ${#MENU_LABELS[@]} )) && MENU_SEL=$(( ${#MENU_LABELS[@]} - 1 ))
    RENDER_NEEDED=1
}

# Left-click on a Navigation row: first click SELECTS, a second click on the
# already-selected row RUNS it. (Avoids accidental execution on a stray click.)
# Section headers and spacers are not selectable.
handle_click() {
    local mx="$1" my="$2" row idx
    layout
    (( mx < 1 || mx > L_LEFT )) && return 0        # not in the nav pane
    (( my < L_TOP + 1 )) && return 0               # header area
    build_menu_lines
    row=$(( my - L_TOP - 1 ))
    (( row < 0 || row >= ${#NAV_ITEM[@]} )) && return 0
    idx="${NAV_ITEM[row]}"
    (( idx < 0 )) && return 0                      # header / spacer row

    if (( idx == MENU_SEL )); then
        dbg "click x=${mx} y=${my} -> already selected ${idx}:${MENU_ACTIONS[idx]} -> run"
        RENDER_NEEDED=1
        activate
    else
        dbg "click x=${mx} y=${my} -> select ${idx} (not running)"
        MENU_SEL=$idx
        RENDER_NEEDED=1
    fi
}

# Dispatch an already-read escape sequence body (the part after ESC):
#   A / B        arrows
#   5~ / 6~      PgUp / PgDn
#   <b;x;yM      SGR mouse (b=0 left press, b=64 wheel up, b=65 wheel down)
#   <b;x;ym      SGR release - ignored
# Kept separate from handle_key so it can be exercised without a tty.
handle_escape_seq() {
    local seq="$1"
    case "$seq" in
        '[A') menu_move -1 ;;
        '[B') menu_move 1 ;;
        '[5~') scroll $(( -OUT_ROWS )) ;;
        '[6~') scroll "$OUT_ROWS" ;;
        '[<'*[Mm])
            local sfx="${seq: -1}"
            local body="${seq#\[<}"
            body="${body:0:${#body}-1}"
            local mbtn="${body%%;*}"
            local mrest="${body#*;}"
            local mx="${mrest%%;*}"
            local my="${mrest#*;}"
            case "$mbtn" in
                64) scroll -3 ;;                 # wheel up
                65) scroll 3 ;;                  # wheel down
                0)  [[ "$sfx" == "M" ]] && handle_click "$mx" "$my" ;;   # left press
            esac
            ;;
    esac
}

# Consume keys that are already queued, without rendering between them.
# This is what stops a mouse-wheel burst from doing one full repaint per event.
drain_pending_keys() {
    local k="" n=0
    while (( n < 64 )); do
        IFS= read -rsn1 -t 0.005 k </dev/tty 2>/dev/null || break
        handle_key "$k"
        n=$(( n + 1 ))
    done
}

handle_key() {
    local key="$1"
    dbg "key rc=0 len=${#key} hex=$(printf '%s' "$key" | od -An -tx1 | tr -d ' \n')"
    case "$key" in
        q|Q) QUIT=1 ;;
        j)   menu_move 1 ;;
        k)   menu_move -1 ;;
        # Enter arrives as an EMPTY string: `read -n1` strips the newline it
        # just read. It can also arrive as CR or LF on other terminals.
        ''|$'\r'|$'\n')
            dbg "ENTER -> action=${MENU_ACTIONS[MENU_SEL]} sel=${MENU_SEL}"
            activate
            ;;
        $'\e')
            # Consume the complete sequence, then dispatch.
            local seq="" ch=""
            while IFS= read -rsn1 -t 0.05 ch </dev/tty 2>/dev/null; do
                seq+="$ch"
                case "$ch" in
                    [A-Za-z~]) break ;;
                esac
                (( ${#seq} >= 24 )) && break
            done
            dbg "escape seq [${seq}]"
            handle_escape_seq "$seq"
            ;;
    esac
}

# ------------------------------------------------------------
# Command execution (FIFO stream, read in THIS shell)
# ------------------------------------------------------------
# Generic streaming runner: executes STREAM_CMD inside TMP_DIR and appends its
# stdout/stderr to LOG_BUFFER. Sets STREAM_RC. The caller prepares the buffer.
stream_run() {
    local -a cmd=("${STREAM_CMD[@]}")
    local line="" rc=0 partial="" got=0 k="" pid=0 n=0
    local rcfile=""
    STREAM_RC=0
    RUNNING=1

    if [[ -z "${TMP_DIR:-}" || ! -d "$TMP_DIR" ]]; then
        add_output_line "[FAIL] workspace directory is missing"
        RUNNING=0
        return 1
    fi

    FIFO="$TMP_DIR/.ui.fifo"
    rm -f "$FIFO"
    if ! mkfifo "$FIFO" 2>/dev/null; then
        add_output_line "[FAIL] Cannot create FIFO in $TMP_DIR"
        RUNNING=0
        return 1
    fi

    # Interactive mode also needs a stdin pipe so keystrokes can be forwarded
    # to a child that prompts on the terminal (IceWarp's install.sh).
    IN_FIFO=""
    local in_src="/dev/null"
    if (( INTERACTIVE == 1 )); then
        IN_FIFO="$TMP_DIR/.ui.in"
        rm -f "$IN_FIFO"
        if ! mkfifo "$IN_FIFO" 2>/dev/null; then
            add_output_line "[FAIL] Cannot create input FIFO in $TMP_DIR"
            RUNNING=0
            return 1
        fi
        in_src="$IN_FIFO"

        # Mouse reporting MUST be off while an interactive child prompts.
        # Otherwise every mouse movement is delivered as an escape sequence
        # (e.g. "<65;104;39M") and lands in the installer's stdin, corrupting
        # the prompt. Drain whatever is already queued first.
        printf '\e[?1000l\e[?1006l' 2>/dev/null >/dev/tty
        local _drain=""
        while IFS= read -rsn1 -t 0.01 _drain </dev/tty 2>/dev/null; do :; done
        # ISIG is deliberately LEFT ON. Ctrl+C must raise SIGINT in OUR shell
        # (trapped below), not arrive as a raw 0x03 that we would forward into
        # the pty - there the line discipline would turn it into SIGINT for
        # install.sh, which is exactly how it ended up dying with code 130.
    fi

    # A signal during the stream aborts the child; it must not tear down the
    # TUI. The original handler is restored when the stream finishes.
    local STREAM_ABORT=0
    local _last_scrub=$SECONDS
    local _last_render_us=0 _now_us=0
    trap 'STREAM_ABORT=1' INT

    # Child writes its exit status to a file when it finishes. Completion is
    # detected by that file, NOT by EOF (we hold the write end) and NOT by
    # `kill -0` (which still succeeds for an unreaped zombie).
    rcfile="$TMP_DIR/.ui.rc"
    rm -f "$rcfile"
    # Interactive child: build a single shell-quoted command string so it can
    # be executed on a PTY. install.sh and its children (dnf/yum/rpm) draw to
    # /dev/tty unless they are attached to a pty; on a pty their output is
    # captured into the FIFO and lands in the Output pane instead of painting
    # over the Navigation pane.
    local pty_cmd="" a
    if (( INTERACTIVE == 1 )); then
        for a in "${cmd[@]}"; do
            pty_cmd+="$(printf '%q' "$a") "
        done
    fi

    (
        sub_rc=1
        if cd "$TMP_DIR"; then
            if (( INTERACTIVE == 1 )) && [[ -n "$pty_cmd" ]] && command -v script >/dev/null 2>&1; then
                # script(1) gives the child its own pty; setsid additionally
                # detaches it from OUR controlling terminal, so a tool like dnf
                # that opens /dev/tty cannot paint over the navigation pane -
                # it only ever reaches its pty, which we capture into the FIFO.
                if command -v setsid >/dev/null 2>&1; then
                    LC_ALL="$ORIG_LC_ALL" setsid script -q -c "$pty_cmd" /dev/null
                else
                    LC_ALL="$ORIG_LC_ALL" script -q -c "$pty_cmd" /dev/null
                fi
                sub_rc=$?
            elif (( INTERACTIVE == 1 )) && [[ -n "$pty_cmd" ]] && command -v setsid >/dev/null 2>&1; then
                # No pty available: at least detach the controlling terminal so
                # /dev/tty opens fail and the child falls back to stdout/stdin.
                LC_ALL="$ORIG_LC_ALL" setsid sh -c "$pty_cmd"
                sub_rc=$?
            else
                LC_ALL="$ORIG_LC_ALL" "${cmd[@]}"
                sub_rc=$?
            fi
        fi
        printf '%s' "$sub_rc" > "$rcfile"
    ) >"$FIFO" 2>&1 <"$in_src" &
    pid=$!
    AGENT_PID=$pid
    exec 9<>"$FIFO"        # read+write: the open can never block
    if (( INTERACTIVE == 1 )); then
        exec 8>"$IN_FIFO"  # rendezvous with the child's stdin
        ECHO_ACTIVE=0
    fi

    while :; do
        # ESC / Ctrl+C / SIGINT asked for an abort: stop the child, fall out.
        if (( STREAM_ABORT == 1 )); then
            kill "$pid" 2>/dev/null
            break
        fi
        got=0
        n=0
        while (( n < 500 )); do
            IFS= read -r -t 0.1 -u 9 line
            rc=$?
            if (( rc == 0 )); then
                stream_handle_line "${partial}${line}"
                partial=""
                ECHO_ACTIVE=0        # next typed char starts a fresh line
                got=1
            else
                [[ -n "$line" ]] && partial+="$line"
                break
            fi
            n=$(( n + 1 ))
        done

        if [[ -s "$rcfile" ]]; then
            # child finished: drain whatever is still buffered, flush partial
            n=0
            while (( n < 1000 )); do
                IFS= read -r -t 0.05 -u 9 line
                rc=$?
                if (( rc == 0 )); then
                    stream_handle_line "${partial}${line}"
                    partial=""
                    got=1
                else
                    [[ -n "$line" ]] && partial+="$line"
                    break
                fi
                n=$(( n + 1 ))
            done
            [[ -n "$partial" ]] && { add_output_line "$partial"; partial=""; got=1; }
            break
        fi

        # Repaint ONLY the output pane while a command streams, and never
        # faster than ~10 fps: dnf/yum emit thousands of lines and repainting
        # on every chunk is what made the screen flicker.
        (( got == 1 )) && SCROLL_NEEDED=1
        if [[ "${WINCH_FLAG:-0}" == "1" ]]; then
            WINCH_FLAG=0
            get_size
            RENDER_NEEDED=1
        fi

        _now_us="${EPOCHREALTIME//[!0-9]/}"
        [[ -z "$_now_us" ]] && _now_us=0
        if (( _now_us == 0 )) || (( _now_us - _last_render_us >= 100000 )); then
            if [[ "${RENDER_NEEDED:-0}" == "1" ]]; then
                RENDER_NEEDED=0
                SCROLL_NEEDED=0
                render_frame
                _last_render_us=$_now_us
            elif [[ "${SCROLL_NEEDED:-0}" == "1" ]]; then
                SCROLL_NEEDED=0
                # Pane text only: the header, menu and borders stay untouched.
                render_output_pane_only
                _last_render_us=$_now_us
            fi
        fi

        # Belt and braces: a child that still manages to write straight to the
        # terminal (dnf ignoring the pty) can smudge the navigation pane. Every
        # 5 s the whole frame is repainted with `force` so any stray output is
        # scrubbed and the menu is restored.
        if (( SECONDS - _last_scrub >= 5 )); then
            _last_scrub=$SECONDS
            RENDER_NEEDED=0
            SCROLL_NEEDED=0
            render_frame force
            _last_render_us=0
        fi

        # A prompt written WITHOUT a trailing newline ("Press ENTER to ...")
        # never reaches the line reader, so it would stay invisible. Show the
        # pending fragment live as the last line of the pane.
        if [[ -n "$partial" ]]; then
            stream_handle_partial "$partial"
        fi

        k=""
        IFS= read -rsn1 -t 0.02 k </dev/tty 2>/dev/null
        rc=$?
        if (( rc == 0 )); then
            case "$k" in
                $'\e')
                    # ESC starts a sequence. PageUp/PageDown belong to the TUI
                    # pane; everything else (arrows) goes to the installer.
                    local _seq="" _maxoff=0
                    read_escape_rest _seq /dev/tty
                    case "$_seq" in
                        '[5~')
                            # PageUp: stop following the tail, scroll back.
                            SCROLL_FOLLOW=0
                            SCROLL_OFFSET=$(( SCROLL_OFFSET - OUT_ROWS ))
                            (( SCROLL_OFFSET < 0 )) && SCROLL_OFFSET=0
                            dbg "pageup -> offset ${SCROLL_OFFSET}"
                            SCROLL_NEEDED=1
                            ;;
                        '[6~')
                            # PageDown: scroll forward, resume tail at the end.
                            SCROLL_OFFSET=$(( SCROLL_OFFSET + OUT_ROWS ))
                            _maxoff=$(( ${#LOG_BUFFER[@]} - OUT_ROWS ))
                            (( _maxoff < 0 )) && _maxoff=0
                            if (( SCROLL_OFFSET >= _maxoff )); then
                                SCROLL_OFFSET=$_maxoff
                                SCROLL_FOLLOW=1
                            fi
                            dbg "pagedown -> offset ${SCROLL_OFFSET} follow ${SCROLL_FOLLOW}"
                            SCROLL_NEEDED=1
                            ;;
                        '')
                            # Bare ESC cancels the running task (any mode).
                            dbg "ESC -> abort requested"
                            printf '\e[?1000h\e[?1006h' 2>/dev/null >/dev/tty
                            STREAM_ABORT=1
                            ;;
                        *)
                            if (( INTERACTIVE == 1 )); then
                                printf '%s%s' $'\e' "$_seq" >&8 2>/dev/null
                                dbg "forwarded escape sequence ESC${_seq}"
                            fi
                            ;;
                    esac
                    ;;
                $'\x03')
                    # Ctrl+C: abort the child and stay in the TUI.
                    dbg "CTRL-C -> abort requested"
                    printf '\e[?1000h\e[?1006h' 2>/dev/null >/dev/tty
                    STREAM_ABORT=1
                    ;;
                ''|$'\r'|$'\n')
                    # Enter. `read -n1` strips the newline, so Enter normally
                    # arrives as an EMPTY string; some terminals deliver CR/LF.
                    # The child lives on a pty, where a prompt is submitted with
                    # CR (0x0d) - sending LF would make install.sh ignore it.
                    if (( INTERACTIVE == 1 )); then
                        printf '\r' >&8 2>/dev/null
                        ECHO_ACTIVE=0
                        # No repaint here either: the pty echoes the newline
                        # and that output drives the next refresh.
                    fi
                    ;;
                *)
                    if (( INTERACTIVE == 1 )); then
                        if [[ "$k" == $'\x7f' || "$k" == $'\x08' ]]; then
                            printf '\x7f' >&8 2>/dev/null
                        elif [[ "$k" == [[:print:]] ]]; then
                            printf '%s' "$k" >&8 2>/dev/null
                        fi
                        # Deliberately NO local echo. The pty echoes the
                        # character back and stream_handle_partial draws it on
                        # the SAME line as the prompt; echoing it here as well
                        # is what produced the duplicated / next-line copy.
                        #
                        # Also NO repaint here: rendering on a keystroke blocks
                        # the input loop and makes typing crawl. The screen is
                        # refreshed only when the child actually writes output.
                    elif [[ "$k" == "q" || "$k" == "Q" ]]; then
                        dbg "abort requested"
                        kill "$pid" 2>/dev/null
                    fi
                    ;;
            esac
        fi
    done

    exec 9<&-
    exec 8>&- 2>/dev/null
    [[ -n "$IN_FIFO" && -f "$IN_FIFO" ]] && rm -f "$IN_FIFO" 2>/dev/null
    IN_FIFO=""
    rm -f "$FIFO" 2>/dev/null
    FIFO=""
    wait "$pid" 2>/dev/null
    STREAM_RC="$(cat "$rcfile" 2>/dev/null)"
    [[ -z "$STREAM_RC" ]] && STREAM_RC=130
    rm -f "$rcfile" 2>/dev/null
    AGENT_PID=""
    RUNNING=0

    # Interactive child is gone: give mouse reporting back to the TUI and
    # drop any keystrokes it left queued, so the next menu action starts clean.
    if (( INTERACTIVE == 1 )); then
        local _drain2=""
        while IFS= read -rsn1 -t 0.01 _drain2 </dev/tty 2>/dev/null; do :; done
        printf '\e[?1000h\e[?1006h' 2>/dev/null >/dev/tty
        # The installer may have left the screen in any state. Re-enter the
        # alternate buffer ONCE here (not on every frame - re-entering clears
        # it, which is what caused the black flash), then repaint fully.
        printf '\e[?1049h\e[2J\e[H' 2>/dev/null >/dev/tty
        RENDER_NEEDED=0
        SCROLL_NEEDED=0
        render_frame
        RENDER_NEEDED=1
    fi
    # Restore the application-level SIGINT handler for the menu.
    trap 'exit 130' INT

    dbg "stream finished rc=${STREAM_RC} lines=${#LOG_BUFFER[@]}"
    return 0
}

# ---- agent actions ------------------------------------------------
# ------------------------------------------------------------
# ensure_agent — make ./agent.sh available in TMP_DIR.
# Called LAZILY, only when an action actually needs the agent. Nothing is
# downloaded at startup or on menu render.
# ------------------------------------------------------------
ensure_agent() {
    local f

    [[ -x "${TMP_DIR}/agent.sh" ]] && return 0

    # 1) The package may already be extracted next to where we were started.
    if [[ -x "${START_DIR}/agent.sh" ]]; then
        for f in agent.sh VERSION config lib collectors; do
            [[ -e "${START_DIR}/${f}" ]] && cp -R "${START_DIR}/${f}" "${TMP_DIR}/" 2>/dev/null
        done
        if [[ -x "${TMP_DIR}/agent.sh" ]]; then
            [[ -n "${TMP_DIR}/VERSION" ]] && read_target_version
            return 0
        fi
    fi

    # 2) Fetch it now - this is a user-initiated action.
    add_output_line "[INFO] Fetching the agent package..."
    RENDER_NEEDED=1
    render_frame
    RENDER_NEEDED=0

    if ! fetch_package; then
        add_output_line "[FAIL] Could not fetch the agent package."
        add_output_line "[INFO] Log: ${LOG_FILE}"
        RENDER_NEEDED=1
        render_frame
        RENDER_NEEDED=0
        return 1
    fi

    read_target_version
    add_output_line "[OK] Agent package ready (v${AGENT_VERSION:-unknown})"
    RENDER_NEEDED=1
    render_frame
    RENDER_NEEDED=0
    return 0
}

run_and_stream() {
    local -a args=("$@")
    LOG_BUFFER=()
    SCROLL_OFFSET=0
    SCROLL_FOLLOW=1
    STATUS_MSG="Running..."
    RENDER_NEEDED=1
    render_frame
    RENDER_NEEDED=0

    if ! ensure_agent; then
        STATUS_MSG="Agent unavailable"
        return 1
    fi

    add_output_line "[INFO] Running: ./agent.sh ${args[*]}"
    RENDER_NEEDED=1
    render_frame
    RENDER_NEEDED=0

    STREAM_CMD=(./agent.sh "${args[@]}")
    stream_run
    copy_output
    if [[ "$STREAM_RC" == "0" ]]; then
        add_output_line "[OK] agent.sh completed (exit 0)"
        STATUS_MSG="Ready"
    else
        add_output_line "[FAIL] agent.sh exited ${STREAM_RC}"
        STATUS_MSG="Command failed (${STREAM_RC})"
    fi
    add_output_line "[INFO] Reports: ${REPORT_DIR}/"
    RENDER_NEEDED=1
    render_frame
    RENDER_NEEDED=0
    return 0
}

# ------------------------------------------------------------
# Line input for the Execution Output pane.
# The terminal is in -icanon -echo, so characters are echoed manually.
# Enter submits (read -n1 strips the newline -> empty string), ESC cancels.
# ------------------------------------------------------------
prompt_input() {
    local prompt="$1" __v="$2" prefill="${3:-}"
    local buf="$prefill" key="" rc=0 done=0 status=1
    printf -v "$__v" '%s' ""

    # Typing mode: switch mouse reporting off. Otherwise a stray click would
    # stream "[<0;12;5M" into the buffer as printable characters.
    printf '\e[?1000l\e[?1006l'

    LOG_BUFFER=("$prompt" "" "> ${buf}_")
    SCROLL_OFFSET=0
    SCROLL_FOLLOW=1
    RENDER_NEEDED=1
    render_frame
    RENDER_NEEDED=0

    while (( done == 0 )); do
        key=""
        IFS= read -rsn1 -t 120 key </dev/tty
        rc=$?
        if (( rc > 128 )); then
            done=1; status=1                 # idle timeout -> cancel
            continue
        fi
        if (( rc != 0 )); then
            done=1; status=1                 # tty gone
            continue
        fi
        case "$key" in
            "")                              # Enter
                printf -v "$__v" '%s' "$buf"
                done=1; status=0
                continue
                ;;
            $'\e')                           # ESC
                done=1; status=1
                continue
                ;;
            $'\x7f'|$'\x08')                 # Backspace
                buf="${buf%?}"
                ;;
            *)
                [[ "$key" == [[:print:]] ]] && buf+="$key"
                ;;
        esac
        LOG_BUFFER=("$prompt" "" "> ${buf}_")
        RENDER_NEEDED=1
        render_frame
        RENDER_NEEDED=0
    done

    printf '\e[?1000h\e[?1006h'              # back to click/wheel mode
    return $status
}

# "Run Filtered Collectors" -> agent.sh --report --only=<filter>
run_only_prompt() {
    local f=""
    if ! prompt_input "Collector filter (e.g. dns,backup) then Enter, Esc cancels:" f; then
        LOG_BUFFER=("[INFO] Cancelled.")
        STATUS_MSG="Ready"
        RENDER_NEEDED=1
        render_frame
        RENDER_NEEDED=0
        return 1
    fi
    [[ -z "$f" ]] && f="all"
    run_and_stream --report "--only=${f}"
}

# ------------------------------------------------------------
# split_mmp <version> <mmp-outvar> <build-outvar>
#   14.3.0.13 -> mmp=14.3.0 build=13
#   14.3.0    -> mmp=14.3.0 build=0   (no build number)
# ------------------------------------------------------------
split_mmp() {
    local _v="$1" _mo="$2" _bo="$3"
    local -a _p=()
    IFS='.' read -r -a _p <<< "${_v}"
    printf -v "${_mo}" '%s.%s.%s' "${_p[0]:-0}" "${_p[1]:-0}" "${_p[2]:-0}"
    printf -v "${_bo}" '%s' "${_p[3]:-0}"
}

# NOTE: the old multi-version picker (highest Major.Minor.Patch, then highest
# build) was removed together with directory scraping: it needs a file listing
# to choose from, and the official index is no longer read. Candidate versions
# are now constructed directly and verified one by one with probe_url().

# ------------------------------------------------------------
# probe_url <url> [auth]
#   auth=1 -> send the Basic Auth credentials
# Sets PROBE_CODE to 200 / 404 / 401 / 403 / 000 / nover / nobinary.
#
# wget ONLY. No curl and no HEAD: both servers reject HEAD, and curl fails
# on this network. This is a real GET whose body goes to /dev/null.
#
# The Range header makes wget ask for a single byte, so the reply is
# "206 Partial Content" and the 645 MB package is never transferred. -S
# prints the response headers, which is what we classify.
#
# wget's EXIT CODE IS DELIBERATELY IGNORED - a 401 retry or an early close
# changes it even when the request succeeded. Only the printed status lines
# are trusted.
# ------------------------------------------------------------
probe_url() {
    local _url="$1" _auth="${2:-0}" _out="" _c=""
    local -a _cargs=()

    PROBE_CODE="000"

    if [[ -z "${_url}" ]]; then
        PROBE_CODE="nover"      # no URL to test - VERSION was not loaded
        return 1
    fi
    if ! command -v wget >/dev/null 2>&1 && ! command -v curl >/dev/null 2>&1; then
        PROBE_CODE="nobinary"
        return 1
    fi

    # wget is tried FIRST because dl.icewarp.com answers HTTP/0.9 and wget
    # handles that natively. curl is the FALLBACK - and the PRIMARY probe on a
    # host without wget.
    #
    # That fallback is the bug this fixes: the old function returned
    # PROBE_CODE="nobinary" the moment wget was missing, so on a curl-only
    # server Option 2 reported the ParsAvan mirror as unprobeable while
    # Option 1 - which always used curl - listed the very same package.
    # Two downloaders, two answers. Now there is one code path.
    if command -v wget >/dev/null 2>&1; then
        if (( _auth == 1 )) && [[ -n "${AUTH_USER}" ]]; then
            _out="$(wget -S -O /dev/null --timeout=10 --tries=1 \
                        --header='Range: bytes=0-0' \
                        --user="${AUTH_USER}" --password="${AUTH_PASS}" \
                        "${_url}" 2>&1)"
        else
            _out="$(wget -S -O /dev/null --timeout=10 --tries=1 \
                        --header='Range: bytes=0-0' \
                        "${_url}" 2>&1)"
        fi

        # 200/206 is tested FIRST. The Pars Avan mirror answers 401, then
        # retries with the credentials and answers 206 - that is a SUCCESS.
        if printf '%s' "${_out}" | grep -qE 'HTTP/1\.[01] (200|206)'; then
            PROBE_CODE="200"
        elif printf '%s' "${_out}" | grep -q 'HTTP/1\.[01] 404'; then
            PROBE_CODE="404"
        elif printf '%s' "${_out}" | grep -q 'HTTP/1\.[01] 401'; then
            PROBE_CODE="401"
        elif printf '%s' "${_out}" | grep -q 'HTTP/1\.[01] 403'; then
            PROBE_CODE="403"
        else
            PROBE_CODE="000"    # timeout, DNS failure, connection refused...
        fi
    fi

    # curl covers the two cases wget cannot: no wget installed at all, and a
    # reply wget could not classify (HTTP/0.9 arrives without a status line).
    if [[ "${PROBE_CODE}" == "000" ]] && command -v curl >/dev/null 2>&1; then
        _cargs=(--range 0-0 --max-time 20 -A 'Mozilla/5.0')
        if (( _auth == 1 )) && [[ -n "${AUTH_USER}" ]]; then
            _cargs+=(-u "${AUTH_USER}:${AUTH_PASS}")
        fi
        _c="$(curl -sL --http0.9 "${_cargs[@]}" \
                  -o /dev/null -w '%{http_code}' "${_url}" 2>/dev/null)"
        case "${_c}" in
            200|206) PROBE_CODE="200" ;;
            401)     PROBE_CODE="401" ;;
            403)     PROBE_CODE="403" ;;
            404)     PROBE_CODE="404" ;;
        esac
    fi

    dbg "probe ${_url##*/} -> ${PROBE_CODE}"
    blog "probe: ${PROBE_CODE} ${_url}"
    return 0
}

# ------------------------------------------------------------
# probe_status <code> <ok>
# Maps a probe result to the colour + text used by the report.
#   green  : 200
#   yellow : 404 (host answered, file missing)
#   red    : 401 / 403 / timeout
# Sets PST_COLOR and PST_TEXT.
# ------------------------------------------------------------
probe_status() {
    local _code="$1" _ok="$2"
    if (( _ok == 1 )); then
        PST_COLOR="${A_GREEN}"; PST_TEXT="Reachable - OK"
        return 0
    fi
    case "${_code}" in
        404)      PST_COLOR="${A_YELLOW}"; PST_TEXT="Reachable - Not Found" ;;
        401)      PST_COLOR="${A_RED}";    PST_TEXT="Reachable - Auth Failed (401)" ;;
        403)      PST_COLOR="${A_RED}";    PST_TEXT="Forbidden" ;;
        branch)   PST_COLOR="${A_YELLOW}"; PST_TEXT="Different major branch - not installable" ;;
        nover)    PST_COLOR="${A_RED}";    PST_TEXT="VERSION not loaded - no URL" ;;
        nobinary) PST_COLOR="${A_RED}";    PST_TEXT="wget not installed" ;;
        *)        PST_COLOR="${A_RED}";    PST_TEXT="UnReachable" ;;
    esac
}

# ---------------------------------------------------------------------------
# archive_exact_version <url> [with_auth] -- print the version INSIDE a package.
# NEVER derive it from the filename: IceWarpServer-14.3.0_RHEL9_x64.tar.gz
# really contains 14.3.0.13. Only the first 1 MB is requested with an HTTP
# Range, enough to reach the gzip stream's first tar header, whose directory is
# "IceWarpServer-<exact.version>_RHEL9_x64/". An internal VERSION file is the
# second source when the folder name is generic. --max-filesize stops a server
# that ignores Range from ever shipping the whole 600 MB archive.
# with_auth=1 sends Basic Auth (ParsAvan). Prints nothing when unreadable.
# ---------------------------------------------------------------------------
archive_exact_version() {
    local url="$1" with_auth="${2:-0}"
    local tmp_file="" first="" folder="" version="" vtext="" probe_dir=""

    probe_dir="${AGENT_DIR:-/root/agent}"
    [[ -d "${probe_dir}" && -w "${probe_dir}" ]] || probe_dir="${TMPDIR:-/tmp}"
    tmp_file="$(mktemp "${probe_dir}/icewarp_exact_XXXXXX.tar.gz" 2>/dev/null)" || tmp_file=""
    [[ -n "${tmp_file}" ]] || return 1

    if command -v curl >/dev/null 2>&1; then
        if (( with_auth == 1 )); then
            curl -sL --http0.9 --range "0-1048575" --max-time 30 \
                 --max-filesize 8388608 -u "${AUTH_USER}:${AUTH_PASS}" \
                 -o "${tmp_file}" "${url}" 2>/dev/null
        else
            curl -sL --http0.9 --range "0-1048575" --max-time 30 \
                 --max-filesize 8388608 -o "${tmp_file}" "${url}" 2>/dev/null
        fi
    fi
    if [[ ! -s "${tmp_file}" ]] && command -v wget >/dev/null 2>&1; then
        if (( with_auth == 1 )); then
            wget -q $(_tls_opt) --timeout=30 \
                 --header="Range: bytes=0-1048575" \
                 --user="${AUTH_USER}" --password="${AUTH_PASS}" \
                 -O "${tmp_file}" "${url}" 2>/dev/null
        else
            wget -q $(_tls_opt) --timeout=30 \
                 --header="Range: bytes=0-1048575" \
                 -O "${tmp_file}" "${url}" 2>/dev/null
        fi
    fi
    if [[ ! -s "${tmp_file}" ]]; then
        rm -f "${tmp_file}" 2>/dev/null
        return 1
    fi

    first="$("${TAR_BIN:-tar}" -tzf "${tmp_file}" 2>/dev/null | head -n 1)"
    folder="${first%%/*}"
    if [[ -n "${folder}" ]]; then
        version="$(printf '%s' "${folder}" \
            | grep -oE '[0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n 1)"
    fi
    if [[ -z "${version}" && -n "${folder}" ]]; then
        vtext="$("${TAR_BIN:-tar}" -xOzf "${tmp_file}" "${folder}/VERSION" 2>/dev/null | head -c 4096)"
        version="$(printf '%s' "${vtext}" \
            | grep -oE '[0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n 1)"
    fi
    rm -f "${tmp_file}" 2>/dev/null
    [[ -n "${version}" ]] || return 1
    printf '%s' "${version}"
    return 0
}

# ------------------------------------------------------------
# get_exact_remote_version <url> [with_auth] — report the REAL version carried
# inside the package without downloading all 650 MB.
#
# Only the first 2 MB are fetched with an HTTP Range request. That is always
# enough to reach the first tar header, whose entry is the versioned root
# folder (e.g. "IceWarpServer-<version>_RHEL9_x64/"). The version is parsed
# from that folder name, so whatever build the archive really contains is
# what gets reported - nothing is assumed or hardcoded.
#
# with_auth=1 sends the Basic Auth credentials (required by the Pars Avan
# mirror, which answers 401 and would otherwise leave an error page behind).
#
# --http0.9 is required: the IceWarp server answers with HTTP/0.9, which curl
# refuses by default.
#
# Echoes the version. Falls back to the version embedded in the URL filename
# when the probe cannot be read.
# ------------------------------------------------------------
get_exact_remote_version() {
    local url="$1"
    local with_auth="${2:-0}"
    local tmp_file="" version="" first_entry="" folder=""
    local block_size=2097151
    local probe_dir url_ver=""

    # Version embedded in the filename - always available as a fallback.
    url_ver="${url%%\?*}"
    url_ver="${url_ver##*/}"
    url_ver="$(printf '%s' "${url_ver}" \
        | grep -oE '[0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n 1)"

    if [[ -z "${url}" ]]; then
        printf '%s' "${url_ver}"
        return 1
    fi

    # Probe file lives in the agent workspace; /tmp only as a last resort.
    probe_dir="${AGENT_DIR:-/root/agent}"
    [[ -d "${probe_dir}" && -w "${probe_dir}" ]] || probe_dir="${TMPDIR:-/tmp}"
    tmp_file="$(mktemp "${probe_dir}/icewarp_probe_XXXXXX.tar.gz" 2>/dev/null)" || tmp_file=""
    if [[ -z "${tmp_file}" ]]; then
        tmp_file="$(mktemp 2>/dev/null)" || tmp_file=""
    fi
    if [[ -z "${tmp_file}" ]]; then
        printf '%s' "${url_ver}"
        return 1
    fi

    # Fetch just the head of the archive. A protected mirror answers
    # 401 without credentials, which would leave an HTML error page in the
    # probe file - so the credentials must be sent whenever auth is asked for.
    if command -v curl >/dev/null 2>&1; then
        if (( with_auth == 1 )); then
            curl -sL --http0.9 --range "0-${block_size}" \
                 -u "${AUTH_USER}:${AUTH_PASS}" \
                 -o "${tmp_file}" "${url}" 2>/dev/null
        else
            curl -sL --http0.9 --range "0-${block_size}" \
                 -o "${tmp_file}" "${url}" 2>/dev/null
        fi
    fi
    if [[ ! -s "${tmp_file}" ]] && command -v wget >/dev/null 2>&1; then
        if (( with_auth == 1 )); then
            wget -q $(_tls_opt) \
                 --header="Range: bytes=0-${block_size}" \
                 --user="${AUTH_USER}" --password="${AUTH_PASS}" \
                 -O "${tmp_file}" "${url}" 2>/dev/null
        else
            wget -q $(_tls_opt) \
                 --header="Range: bytes=0-${block_size}" \
                 -O "${tmp_file}" "${url}" 2>/dev/null
        fi
    fi

    first_entry="$("${TAR_BIN:-tar}" -tzf "${tmp_file}" 2>/dev/null | head -n 1)"
    rm -f "${tmp_file}" 2>/dev/null

    if [[ -n "${first_entry}" ]]; then
        folder="$(printf '%s' "${first_entry}" | sed 's:/*$::')"
        version="$(printf '%s' "${folder}" \
            | grep -oE '[0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n 1)"
        dbg "exact version probe: ${folder} -> ${version}"
        blog "exact version: ${version:-none} (folder=${folder}) url=${url}"
    fi

    [[ -n "${version}" ]] || version="${url_ver}"
    printf '%s' "${version}"
    [[ -n "${version}" ]]
}

# ------------------------------------------------------------
# probe_official_repo — verify the OFFICIAL package URL.
# The directory index is NOT scraped (listing is disabled upstream); the
# candidate URL is constructed first and then verified with probe_url().
# Sets IW_OFF_OK / IW_OFF_VERSION / IW_OFF_FILE / IW_OFF_CODE.
# ------------------------------------------------------------
probe_official_repo() {
    IW_OFF_OK=0
    IW_OFF_VERSION=""
    IW_OFF_FILE=""
    IW_OFF_CODE="000"
    IW_OFF_OTHER=""

    local _base="${ICEWARP_OFFICIAL_REPO%/}"
    if [[ -z "${_base}" ]]; then
        IW_OFF_CODE="nover"
        return 1
    fi

    # Which branch may we install? The installed one, or none (= newest
    # overall) on a fresh server.
    local _br=""
    (( IW_INSTALLED == 1 )) && branch_of "$IW_VERSION" _br

    # Collect every published version, then pick the highest of the branch.
    local _list=""
    _list="$(enumerate_official_versions 2>/dev/null)" || _list=""
    if [[ -z "${_list}" && -n "${VERSION_FILE_TARGET}" ]]; then
        _list="${VERSION_FILE_TARGET}"      # offline fallback
    fi
    if [[ -z "${_list}" ]]; then
        IW_OFF_CODE="nover"
        return 1
    fi

    local _pick=""
    _pick="$(printf '%s\n' "${_list}" | highest_in_branch "${_br}")"
    if [[ -z "${_pick}" ]]; then
        # Nothing in this branch: report what the newest overall is so the UI
        # can explain why it is not offered.
        IW_OFF_OTHER="$(printf '%s\n' "${_list}" | highest_in_branch "")"
        IW_OFF_CODE="branch"
        blog "official: no package in branch ${_br}; newest overall ${IW_OFF_OTHER}"
        return 1
    fi

    local _f="IceWarpServer-${_pick}_RHEL9_x64.tar.gz"
    probe_url "${_base}/${_f}" 0
    IW_OFF_CODE="${PROBE_CODE}"
    if [[ "${PROBE_CODE}" != "200" ]]; then
        blog "official: ${_f} -> ${PROBE_CODE}"
        return 1
    fi

    IW_OFF_OK=1
    IW_OFF_FILE="${_f}"
    IW_OFF_VERSION="${_pick}"

    # Read the REAL build from inside the archive (2 MB range fetch) and prefer
    # it over the filename, which may omit the build.
    local _exact=""
    _exact="$(get_exact_remote_version "${_base}/${_f}")"
    [[ -n "${_exact}" ]] && IW_OFF_VERSION="${_exact}"
    blog "official: branch=${_br:-any} file=${_f} version=${IW_OFF_VERSION}"
    return 0
}

# ------------------------------------------------------------
# probe_pars_avan — verify the Pars Avan mirror URL.
# The mirror needs Basic Auth, so the credentials are passed.
# Sets IW_PA_OK / IW_PA_VERSION / IW_PA_FILE / IW_PA_CODE.
# ------------------------------------------------------------
probe_pars_avan() {
    IW_PA_OK=0
    IW_PA_VERSION=""
    IW_PA_FILE=""
    IW_PA_URL=""
    IW_PA_CODE="000"
    IW_PA_MSG=""

    # Credentials FIRST: ParsAvan answers 401 without them, and a 401 must
    # never be reported as a missing file.
    _dl_creds_ensure >/dev/null 2>&1 || true

    _pa_trace_reset

    if [[ -z "${AUTH_USER}" || -z "${AUTH_PASS}" ]]; then
        _pa_trace "creds" "${DL_CRED_FILE:-<none>}" "MISSING"
        IW_PA_CODE="401"
        IW_PA_MSG="no download credentials (see ${DL_CRED_FILE:-the credential file})"
        blog "pars avan: no credentials - cannot authenticate"
        return 1
    fi
    _pa_trace "creds" "user=${AUTH_USER}" "present"

    # THE MIRROR DIRECTORY IS DERIVED FROM THIS ONE CONSTANT AND NOTHING
    # ELSE. A VERSION file shipped inside an old tarball may name a
    # package that has since been renamed - a stale linux-agent.tar.gz
    # pointed at IceWarpServer-14.3.0_RHEL9_x64.tar.gz while the mirror
    # already held 14.3.0.14 - and taking that value verbatim turned a
    # perfectly good mirror into a permanent HTTP 404. A local .tar.gz
    # value is therefore IGNORED here: the operator-maintained remote
    # manifest is the only authority on which packages exist.
    local _dir=""
    _dir="${ICEWARP_PARS_AVAN_URL%/}"
    if [[ "${_dir}" == *.tar.gz ]]; then
        _dir="${_dir%/*}"
    fi
    _pa_trace "manifest" "${_dir}/VERSION" "-"

    if [[ -z "${_dir}" ]]; then
        IW_PA_CODE="nover"
        IW_PA_MSG="VERSION carries no ParsAvan source directory"
        return 1
    fi

    # The manifest is fetched FRESH on every run. Every candidate it lists is
    # probed, newest first, and the first one that really answers wins - so a
    # renamed file simply drops out instead of failing the mirror.
    local _list="" _pick="" _pick_ver=""
    _list="$(pars_avan_list_packages "${_dir}" 1 2>/dev/null)" || _list=""
    _pa_trace "listed" "${_dir}" "$(printf '%s' "${_list}" | grep -c .)"

    # NEWEST FIRST: the list is already sorted by the manifest read, so the
    # first record is the newest build the mirror really serves.
    if [[ -n "${_list}" ]]; then
        local _first=""
        _first="$(printf '%s\n' "${_list}" | head -n 1)"
        _pick_ver="${_first%%|*}"
        local _rest="${_first#*|}"
        _pick="${_rest#*|}"
    else
        # Nothing the manifest named answered. Try the newest build the
        # OFFICIAL mirror listed as a last resort, then classify honestly.
        _pick="$(pars_avan_resolve_package "${_dir}" "${TARGET_VERSION:-}" 2>/dev/null)" || _pick=""
    fi

    if [[ -z "${_pick}" ]]; then
        local _mf=""
        _mf="$(pars_avan_manifest_code)"
        _pa_trace "resolve" "${_dir}" "no-package"
        case "${_mf}" in
            401) IW_PA_CODE="401"
                 IW_PA_MSG="the manifest rejected the credentials (HTTP 401 on ${_dir}/VERSION)" ;;
            403) IW_PA_CODE="403"
                 IW_PA_MSG="the manifest refused the request (HTTP 403 on ${_dir}/VERSION)" ;;
            000) IW_PA_CODE="000"
                 IW_PA_MSG="no HTTP reply from ${_dir} (DNS, TLS or timeout)" ;;
            *)   IW_PA_CODE="404"
                 IW_PA_MSG="the manifest answered ${_mf} but lists no reachable package" ;;
        esac
        blog "pars avan: no reachable package under ${_dir} (manifest=${_mf})"
        return 1
    fi

    # The chosen file was already probed by pars_avan_list_packages; verify
    # once more so a race between listing and selection cannot slip through.
    probe_url "${_pick}" 1
    IW_PA_CODE="${PROBE_CODE}"
    _pa_trace "package" "${_pick}" "${PROBE_CODE}"
    if [[ "${PROBE_CODE}" != "200" && "${PROBE_CODE}" != "206" ]]; then
        case "${PROBE_CODE}" in
            401) IW_PA_MSG="the package refused the credentials (HTTP 401)" ;;
            403) IW_PA_MSG="the package is forbidden (HTTP 403)" ;;
            404) IW_PA_MSG="the package vanished between listing and probing (HTTP 404)" ;;
            000) IW_PA_MSG="no reply from the mirror (DNS, TLS or timeout)" ;;
            *)   IW_PA_MSG="unexpected reply ${PROBE_CODE}" ;;
        esac
        return 1
    fi

    IW_PA_OK=1
    IW_PA_URL="${_pick}"
    IW_PA_FILE="${_pick##*/}"

    # The REAL build is read from inside the archive; the filename is never
    # trusted, and the manifest version is only a fallback.
    local _ver=""
    _ver="$(get_exact_remote_version "${_pick}" 1)"
    [[ -n "${_ver}" ]] || _ver="${_pick_ver}"
    [[ -n "${_ver}" ]] || _ver="unknown"
    IW_PA_VERSION="${_ver}"
    blog "pars avan: dir=${_dir} file=${IW_PA_FILE} version=${IW_PA_VERSION}"

    if (( IW_INSTALLED == 1 )); then
        local _ib="" _pb=""
        branch_of "${IW_VERSION}" _ib
        branch_of "${IW_PA_VERSION}" _pb
        if [[ -n "${_pb}" && "${_pb}" != "${_ib}" ]]; then
            IW_PA_OK=0
            IW_PA_CODE="branch"
            IW_PA_OTHER="${IW_PA_VERSION}"
            blog "pars avan: ${IW_PA_VERSION} is outside branch ${_ib} - not offered"
            return 1
        fi
    fi
    return 0
}
# ------------------------------------------------------------
# prompt_key <prompt> <allowed-chars> <outvar> [keep]
# Read ONE keypress from an allowed set, drawn in the output pane.
#   keep=0 (default) : the prompt replaces the pane contents
#   keep=1           : the prompt is appended below what is already there,
#                      so a list of options stays visible while choosing
# ------------------------------------------------------------
prompt_key() {
    local _q="$1" _allow="$2" _v="$3" _keep="${4:-0}"
    local _key="" _rc=0 _done=0
    printf -v "${_v}" '%s' ""
    printf '\e[?1000l\e[?1006l'
    if (( _keep == 1 )); then
        add_output_line ""
        add_output_line "${_q}"
    else
        LOG_BUFFER=("${_q}" "" "  > _")
        SCROLL_OFFSET=0
        SCROLL_FOLLOW=1
    fi
    RENDER_NEEDED=1
    render_frame
    RENDER_NEEDED=0

    while (( _done == 0 )); do
        _key=""
        IFS= read -rsn1 -t 120 _key </dev/tty
        _rc=$?
        (( _rc != 0 )) && { printf '\e[?1000h\e[?1006h'; return 1; }
        [[ -z "${_key}" ]] && continue
        case "${_allow}" in
            *"${_key}"*)
                printf -v "${_v}" '%s' "${_key}"
                if (( _keep == 1 )); then
                    LOG_BUFFER[-1]="${_q}${_key}"
                else
                    LOG_BUFFER=("${_q}" "" "  > ${_key}")
                fi
                RENDER_NEEDED=1
                render_frame
                RENDER_NEEDED=0
                _done=1
                ;;
        esac
    done
    printf '\e[?1000h\e[?1006h'
    return 0
}

# ------------------------------------------------------------
# update_agent — "Install / Update IceWarp".
# Probes both sources, applies the SAFE version selection, lets the operator
# choose, then downloads to /root, extracts there, cd's in and runs
# ./install.sh interactively through the dual-FIFO engine.
# ------------------------------------------------------------
update_agent() {
    local dest="${AGENT_DIR:-/root/agent}" choice="" url="" src=""

    if [[ ! -w "${dest}" ]]; then
        LOG_BUFFER=("[FAIL] ${dest} is not writable - the IceWarp update needs root.")
        STATUS_MSG="Ready"
        RENDER_NEEDED=1
        render_frame
        RENDER_NEEDED=0
        return 1
    fi

    # ---- probe both sources -------------------------------------------
    LOG_BUFFER=()
    SCROLL_OFFSET=0
    SCROLL_FOLLOW=1
    STATUS_MSG="Checking sources..."
    add_output_line "[INFO] Checking IceWarp package sources..."
    RENDER_NEEDED=1
    render_frame
    RENDER_NEEDED=0

    # The source URLs live in VERSION, which ships inside the agent package.
    # Make sure it is loaded before probing, otherwise there is no URL to test.
    if [[ -z "${TARGET_VERSION}" || -z "${ICEWARP_PARS_AVAN_URL}" ]]; then
        STATUS_MSG="Loading VERSION..."
        add_output_line "[INFO] Loading VERSION (package source URLs)..."
        RENDER_NEEDED=1
        render_frame
        RENDER_NEEDED=0
        if ! load_version_info; then
            add_output_line "[FAIL] VERSION is unavailable - cannot determine package URLs."
            STATUS_MSG="Ready"
            RENDER_NEEDED=1
            render_frame
            RENDER_NEEDED=0
            return 1
        fi
    fi

    # Warm the DNS cache before probing. On networks with slow resolvers
    # (e.g. inside Iran) the first lookup alone can exceed a few seconds.
    getent hosts parsavan.com >/dev/null 2>&1

    # Credentials BEFORE any probe. ParsAvan answers 401 without them, and a
    # 401 was being reported as "Reachable - Not Found" while Option 1 - which
    # does ask for them - listed the very same package.
    if ! _dl_creds_ensure >/dev/null 2>&1; then
        add_output_line "[WARN] Download credentials unavailable - the ParsAvan"
        add_output_line "[WARN] mirror cannot be checked without them."
    fi

    probe_official_repo
    probe_pars_avan

    # The newest build of the INSTALLED branch is now known: that - not the
    # absolute latest - is what the header warning compares against.
    if (( IW_OFF_OK == 1 )) && [[ -n "${IW_OFF_VERSION}" ]]; then
        TARGET_VERSION="${IW_OFF_VERSION}"
        recompute_stale
    fi

    # ---- render the source report --------------------------------------
    # Colour rules (from the probe result):
    #   green  : 200 -> show the extracted version
    #   yellow : 404 -> no version
    #   red    : 401 / 403 / timeout -> no version
    probe_status "${IW_OFF_CODE}" "${IW_OFF_OK}"
    local off_color="${PST_COLOR}" off_status="${PST_TEXT}"
    probe_status "${IW_PA_CODE}" "${IW_PA_OK}"
    local pa_color="${PST_COLOR}" pa_status="${PST_TEXT}"

    LOG_BUFFER=()
    add_output_line "[INFO] IceWarp package sources:"
    if (( IW_INSTALLED == 1 )); then
        local _eb=""
        branch_of "${IW_VERSION}" _eb
        add_output_line "[INFO] Installed: ${IW_VERSION} - updates must stay in branch ${_eb}"
    else
        add_output_line "[INFO] IceWarp not installed - newest available build is offered"
    fi
    add_output_line ""

    if (( IW_OFF_OK == 1 )); then
        add_output_line "[${A_GREEN}OK${A_OFF}] 1) Official Server"
        add_output_line "        Status: ${A_GREEN}Reachable - OK${A_OFF}"
        add_output_line "        Version: ${A_GREEN}${IW_OFF_VERSION}${A_OFF} Found"
    else
        add_output_line "[${off_color}FAIL${A_OFF}] 1) Official Server"
        add_output_line "        Status: ${off_color}${off_status}${A_OFF}"
        if [[ "${IW_OFF_CODE}" == "branch" && -n "${IW_OFF_OTHER}" ]]; then
            add_output_line "        Newest: ${A_YELLOW}${IW_OFF_OTHER}${A_OFF} (other branch)"
        fi
    fi
    add_output_line ""

    if (( IW_PA_OK == 1 )); then
        add_output_line "[${A_GREEN}OK${A_OFF}] 2) Pars Avan Mirror"
        add_output_line "        Status: ${A_GREEN}Reachable - OK${A_OFF}"
        add_output_line "        Version: ${A_GREEN}${IW_PA_VERSION}${A_OFF} Found"
        add_output_line "        URL: ${IW_PA_URL}"
    else
        add_output_line "[${pa_color}FAIL${A_OFF}] 2) Pars Avan Mirror"
        add_output_line "        Status: ${pa_color}${pa_status}${A_OFF}"
        # The reason, in words. "Not Found" alone sent the operator hunting
        # for a renamed file when the mirror had actually rejected the
        # credentials, so the status is always accompanied by what it means.
        [[ -n "${IW_PA_MSG}" ]] && add_output_line "        Reason: ${A_YELLOW}${IW_PA_MSG}${A_OFF}"
        if [[ "${IW_PA_CODE}" == "branch" && -n "${IW_PA_OTHER}" ]]; then
            add_output_line "        Newest: ${A_YELLOW}${IW_PA_OTHER}${A_OFF} (other branch)"
        fi
        # The debug trace: every URL that was tried and the status it gave.
        local _tr="" _tl="" _tu="" _tc=""
        _tr="$(_pa_trace_file)"
        if [[ -r "${_tr}" ]] && [[ -s "${_tr}" ]]; then
            add_output_line ""
            add_output_line "[DEBUG] ParsAvan probe trace:"
            while IFS='|' read -r _tl _tu _tc; do
                [[ -z "${_tl}" ]] && continue
                case "${_tl}" in
                    creds) add_output_line "[DEBUG]   creds: ${_tu}" ;;
                    *)     add_output_line "[DEBUG]   ${_tl}: ${_tu} -> HTTP ${_tc}" ;;
                esac
            done < "${_tr}"
        fi
    fi
    add_output_line ""

    add_output_line "3) Enter Custom URL"
    add_output_line "4) Cancel"
    RENDER_NEEDED=1
    render_frame
    RENDER_NEEDED=0

    # ---- let the operator choose (the report stays visible above) -------
    if ! prompt_key "Select source [1-4]:" "1234" choice 1; then
        choice="4"
    fi
    local custom=""
    case "${choice}" in
        1)
            if (( IW_OFF_OK == 0 )); then
                add_output_line "[FAIL] Official source is unreachable."
                STATUS_MSG="Ready"
                RENDER_NEEDED=1
                render_frame
                RENDER_NEEDED=0
                return 1
            fi
            url="${ICEWARP_OFFICIAL_REPO}${IW_OFF_FILE}"
            src="official (${IW_OFF_VERSION})"
            ;;
        2)
            if (( IW_PA_OK == 0 )); then
                add_output_line "[FAIL] Pars Avan source is unreachable (${pa_status})."
                STATUS_MSG="Ready"
                RENDER_NEEDED=1
                render_frame
                RENDER_NEEDED=0
                return 1
            fi
            # The URL the PROBE resolved for this run, never the raw
            # VERSION constant: that value can name a renamed file, and
            # downloading it would fail after a successful probe.
            url="${IW_PA_URL}"
            src="Pars Avan (${IW_PA_VERSION})"
            ;;
        3)
            if ! prompt_input "Enter the full .tar.gz URL then press Enter:" custom ""; then
                custom=""
            fi
            case "${custom}" in
                http://*|https://*)
                    # A custom URL must respect the same branch rule: a
                    # cross-branch package cannot be installed directly.
                    if (( IW_INSTALLED == 1 )); then
                        local _cur_ver="" _cur_b="" _wb=""
                        _cur_ver="$(get_exact_remote_version "${custom}" 1)"
                        [[ -z "${_cur_ver}" ]] && \
                            _cur_ver="$(get_exact_remote_version "${custom}" 0)"
                        if [[ -n "${_cur_ver}" ]]; then
                            branch_of "${IW_VERSION}" _cur_b
                            branch_of "${_cur_ver}" _wb
                            if [[ -n "${_wb}" && "${_wb}" != "${_cur_b}" ]]; then
                                add_output_line "[WARN] Major version jumps are not supported directly. You must update within the ${_cur_b} branch first."
                                add_output_line "[WARN] That URL contains ${_cur_ver} (branch ${_wb})."
                                STATUS_MSG="Ready"
                                RENDER_NEEDED=1
                                render_frame
                                RENDER_NEEDED=0
                                return 1
                            fi
                        fi
                    fi
                    url="${custom}"
                    src="custom URL"
                    ;;
                "")
                    add_output_line "[INFO] Cancelled - nothing was copied."
                    STATUS_MSG="Ready"
                    RENDER_NEEDED=1
                    render_frame
                    RENDER_NEEDED=0
                    return 0
                    ;;
                *)
                    add_output_line "[FAIL] Not a valid http(s) URL: ${custom}"
                    STATUS_MSG="Ready"
                    RENDER_NEEDED=1
                    render_frame
                    RENDER_NEEDED=0
                    return 1
                    ;;
            esac
            ;;
        *)
            add_output_line "[INFO] Cancelled - nothing was installed."
            STATUS_MSG="Ready"
            RENDER_NEEDED=1
            render_frame
            RENDER_NEEDED=0
            return 0
            ;;
    esac

    cat > "$TMP_DIR/.ui_icewarp_update.sh" <<'UPD'
#!/bin/bash
url="$1"; dest="$2"; au="$3"; ap="$4"; log="${5:-/dev/null}"
cd "$dest" || { echo "[FAIL] cannot cd to $dest"; exit 1; }

pkg="${url%%\?*}"
pkg="${pkg##*/}"
[ -n "$pkg" ] || pkg="icewarp-update.tar.gz"

# Resolve tar FIRST: it is needed both to validate a cached package and to
# extract it, and a restricted PATH must not turn that into "command not found".
TAR=""
for t in /bin/tar /usr/bin/tar /usr/local/bin/tar /sbin/tar; do
    [ -x "$t" ] && { TAR="$t"; break; }
done
if [ -z "$TAR" ]; then
    t="$(command -v tar 2>/dev/null)"
    [ -n "$t" ] && [ -x "$t" ] && TAR="$t"
fi
if [ -z "$TAR" ]; then
    echo "[FAIL] tar is missing - cannot extract the package"
    exit 1
fi

dest_file="$dest/$pkg"
tmp_file="${dest_file}.tmp"

# --- cached package: never download 650 MB twice --------------------------
cached=0
if [ -s "$dest_file" ]; then
    if "$TAR" -tzf "$dest_file" 2>/dev/null | head -n 1 | grep -q .; then
        cached=1
        echo "[INFO] Using cached package: $(basename "$dest_file")"
        echo "[INFO] $(wc -c < "$dest_file") bytes already present in $dest"
    else
        echo "[WARN] Cached package is unreadable - downloading it again."
        rm -f "$dest_file"
    fi
fi

if [ "$cached" -eq 0 ]; then
    # The downloader is ALWAYS silenced and its output redirected to the log.
    # wget's progress bar writes hundreds of lines; letting it reach the pane
    # floods the TUI and makes the screen unreadable.
    echo "[INFO] Downloading IceWarp package (approx. 650MB). Please wait..."
    echo "[INFO] Source: $url"

    # ATOMIC DOWNLOAD: write to <file>.tmp and only publish it once the
    # transfer completed and produced a non-empty file. An interrupted run can
    # never leave a truncated .tar.gz behind that breaks the next attempt.
    rm -f "$tmp_file" "$dest_file"

    # --- total size for the progress bar (Content-Length), 650 MB fallback --
    total=""
    if command -v curl >/dev/null 2>&1; then
        total="$(curl -sIL --http0.9 -u "$au:$ap" "$url" 2>/dev/null \
                 | grep -i '^content-length:' | awk '{print $2}' | tr -d '\r' | head -n 1)"
    fi
    case "$total" in
        ''|*[!0-9]*) total=$((650 * 1024 * 1024)) ;;
    esac
    [ "$total" -lt 1 ] && total=$((650 * 1024 * 1024))

    # --- start the transfer in the background so progress can be sampled ---
    dl_pid=""
    if command -v wget >/dev/null 2>&1; then
        # TLS is verified; AGENT_INSECURE_TLS=1 is the explicit opt-out for a
        # mirror whose chain the host cannot verify.
        # Run inside a subshell with ALL THREE descriptors redirected: the
        # downloader must have no way at all to reach the terminal, so its
        # native progress bar can never overwrite the TUI. Only our
        # @@PROGRESS line is shown.
        (
            exec </dev/null >>"$log" 2>&1
            wget -q $(_tls_opt) \
                 --user="$au" --password="$ap" \
                 --timeout=15 --tries=1 \
                 -O "$tmp_file" "$url"
        ) &
        dl_pid=$!
    fi
    if [ -z "$dl_pid" ] && command -v curl >/dev/null 2>&1; then
        (
            exec </dev/null >>"$log" 2>&1
            curl -fsSL --http0.9 --connect-timeout 15 "$(_curl_tls_opt)" -u "$au:$ap" \
                 -o "$tmp_file" "$url"
        ) &
        dl_pid=$!
    fi

    dl_status=1
    if [ -n "$dl_pid" ]; then
        # One line per second; the TUI rewrites the SAME output line in place,
        # producing a single-line bar instead of thousands of progress lines.
        while kill -0 "$dl_pid" 2>/dev/null; do
            cur="$(stat -c %s "$tmp_file" 2>/dev/null || echo 0)"
            case "$cur" in ''|*[!0-9]*) cur=0 ;; esac
            pct=$(( cur * 100 / total ))
            [ "$pct" -gt 100 ] && pct=100
            printf '@@PROGRESS %d\n' "$pct"
            sleep 1
        done
        wait "$dl_pid"
        dl_status=$?
    fi

    if [ "$dl_status" -ne 0 ] || [ ! -s "$tmp_file" ]; then
        printf '@@PROGRESS CLEAR\n'
        rm -f "$tmp_file"
        echo "[FAIL] Download failed or interrupted. Temporary file removed."
        exit 1
    fi

    # Final 100% frame, then remove the bar line and report success.
    printf '@@PROGRESS 100\n'
    printf '@@PROGRESS CLEAR\n'
    mv -f "$tmp_file" "$dest_file"
    echo "[OK] Download complete."
    echo "[INFO] $(wc -c < "$dest_file") bytes -> $dest_file"
fi

# NOTE: from here on use "$dest_file" (absolute). "pkg" is only the basename.
top="$("$TAR" -tzf "$dest_file" 2>/dev/null | head -n1 | cut -d/ -f1)"
if [ -z "$top" ]; then
    echo "[FAIL] Not a readable .tar.gz archive"
    exit 1
fi

echo "[INFO] Extracting into $dest"
if ! "$TAR" -xzf "$dest_file" -C "$dest"; then
    echo "[FAIL] Extraction failed"
    exit 1
fi

dir="$dest/$top"
[ -d "$dir" ] || dir="$dest"
if [ ! -f "$dir/install.sh" ]; then
    echo "[FAIL] No install.sh found in $dir"
    echo "[INFO] Directory listing of $dir:"
    ls -1 "$dir" 2>/dev/null | head -20
    exit 1
fi

chmod +x "$dir/install.sh" 2>/dev/null || true
echo "[INFO] Extracted to $dir"
echo "[INFO] Starting install.sh - answer the prompts right here."
echo ""
cd "$dir" || exit 1

if head -n1 ./install.sh 2>/dev/null | grep -q '^#!'; then
    ./install.sh
    rc=$?
else
    sh ./install.sh
    rc=$?
fi
exit "$rc"
UPD

    LOG_BUFFER=()
    SCROLL_OFFSET=0
    SCROLL_FOLLOW=1
    STATUS_MSG="Installing IceWarp..."
    blog "install: source=${src}"
    blog "install: url=${url}"
    blog "install: dest=${dest}"
    add_output_line "[INFO] Source : ${src}"
    add_output_line "[INFO] Package: ${url}"
    add_output_line "[INFO] Target : ${dest}"
    add_output_line "[INFO] install.sh is interactive - answer its prompts here."
    RENDER_NEEDED=1
    render_frame
    RENDER_NEEDED=0

    STREAM_CMD=(bash "$TMP_DIR/.ui_icewarp_update.sh" "$url" "$dest" "${AUTH_USER}" "${AUTH_PASS}" "${LOG_FILE}")
    INTERACTIVE=1
    stream_run
    INTERACTIVE=0

    if [[ "$STREAM_RC" == "0" ]]; then
        add_output_line "[OK] install.sh finished (exit 0)"
        STATUS_MSG="Ready"
        detect_system
        read_target_version
        # An upgrade rewrites service ports and restarts IceWarp, so the
        # proxy-first layout must be proven again - never assumed to survive.
        # The guard restores the firewall rules itself and says so loudly when
        # the full menu item is required.
        proxy_first_guard || true
    else
        add_output_line "[FAIL] install.sh exited ${STREAM_RC}"
        STATUS_MSG="Ready"     # the agent itself is fine; only this action failed
    fi
    RENDER_NEEDED=1
    render_frame
    RENDER_NEEDED=0
    return 0
}

# ------------------------------------------------------------
# action_placeholder <message> — shared body for the not-yet-implemented
# modules. Keeps the menu wiring testable before the real logic lands.
# ------------------------------------------------------------
action_placeholder() {
    local _msg="$1"
    LOG_BUFFER=()
    SCROLL_OFFSET=0
    SCROLL_FOLLOW=1
    add_output_line "[INFO] ${_msg}"
    STATUS_MSG="Ready"
    RENDER_NEEDED=1
    render_frame
    RENDER_NEEDED=0
    return 0
}

# ---------------------------------------------------------------------------
# Proxy-first safety guard, run after every IceWarp install/update.
#
# An upgrade does not merely replace binaries: install.sh rewrites the service
# ports through IceWarp's own tooling and restarts it, so the Web service can
# come back on 80/443 and fight Nginx for the public sockets (Nginx loses, or
# IceWarp answers directly and bypasses ModSecurity), and a restart does not
# reload our iptables rules. Both regressions are silent: the console looks
# fine and the server is simply less safe.
#
# proxy_first_state inspects what is ACTUALLY listening (ss) and what is
# ACTUALLY in the firewall (iptables -C) - never a marker file, because a marker
# only records that the step once ran.
#   0 = proxy-first layout intact
#   1 = IceWarp's Web service holds 80/443 again (Nginx lost the public sockets)
#   2 = the 8080/8443 DROP rules are missing (origin ports exposed)
#   3 = nothing was ever applied here; this is not a proxy-first server
# ---------------------------------------------------------------------------
proxy_first_state() {
    local _http="${IW_HTTP_PORT:-8080}" _https="${IW_HTTPS_PORT:-8443}"
    local _dump="" _ipt="" _p="" _owner="" _web_public=0 _fw_ok=1

    [[ "${PROXY_FIRST_ACTIVE:-0}" == "1" ]] || return 3
    [[ "${IW_INSTALLED:-0}" == "1" ]] || return 3

    _dump="$(port_snapshot 2>/dev/null)" || _dump=""
    [[ -n "${_dump}" ]] || return 3

    # If IceWarp owns a public Web socket, the proxy is no longer the front door.
    for _p in 80 443; do
        _owner="$(port_owner_name "${_p}" "${_dump}" 2>/dev/null)" || _owner=""
        case "${_owner}" in
            ""|*nginx*|*stream*) : ;;
            *)                   _web_public=1 ;;
        esac
    done
    (( _web_public == 1 )) && return 1

    # The internal Web ports must be closed to the outside world.
    _ipt="$(_iptables_bin 2>/dev/null)" || _ipt=""
    [[ -n "${_ipt}" ]] || return 2
    for _p in "${_http}" "${_https}"; do
        if ! "${_ipt}" -C INPUT -p tcp --dport "${_p}" ! -i lo -j DROP 2>/dev/null; then
            _fw_ok=0
        fi
    done
    (( _fw_ok == 1 )) && return 0
    return 2
}

# proxy_first_guard - called by update_agent once install.sh has returned.
# Re-applies the firewall half of proxy-first automatically; the port half is
# the full menu item, which it tells the operator to run when needed.
proxy_first_guard() {
    local _st=0 _ipt="" _p="" _ok=1
    local _http="${IW_HTTP_PORT:-8080}" _https="${IW_HTTPS_PORT:-8443}"

    proxy_first_state || _st=$?
    add_output_line ""

    case "${_st}" in
        0)
            add_output_line "[OK] Proxy-first mode intact after the update:"
            add_output_line "     IceWarp on ${_http}/${_https}, firewall drop present, Nginx owns 80/443."
            return 0
            ;;
        3)
            add_output_line "[INFO] Proxy-first mode is not active on this host - nothing to restore."
            return 0
            ;;
        1)
            add_output_line "[WARN] IceWarp update may have reset web bindings."
            add_output_line "[WARN] Its Web service is answering on 80/443 again, so Nginx is bypassed."
            add_output_line "[WARN] !!! Re-run menu item 9 (Proxy-First Mode) IMMEDIATELY. !!!"
            SVC_LAST=-100
            return 1
            ;;
        2)
            add_output_line "[WARN] IceWarp update may have reset web bindings:"
            add_output_line "[WARN] the firewall no longer drops ${_http}/${_https} from outside."
            add_output_line "[INFO] Re-applying the firewall rules automatically..."
            ;;
    esac

    _ipt="$(_iptables_bin 2>/dev/null)" || _ipt=""
    if [[ -z "${_ipt}" ]]; then
        add_output_line "[FAIL] iptables is not installed - cannot restore the rules."
        add_output_line "[WARN] Re-run 'Proxy-First Mode' (menu item 9) IMMEDIATELY!"
        SVC_LAST=-100
        return 1
    fi

    for _p in "${_http}" "${_https}"; do
        if "${_ipt}" -C INPUT -p tcp --dport "${_p}" ! -i lo -j DROP 2>/dev/null; then
            add_output_line "[OK] ${_p}/tcp is already dropped from outside."
            continue
        fi
        if "${_ipt}" -A INPUT -p tcp --dport "${_p}" ! -i lo -j DROP 2>/dev/null; then
            add_output_line "[OK] Restored: ${_p}/tcp dropped from outside."
        else
            add_output_line "[FAIL] Could not restore the DROP rule for ${_p}/tcp."
            _ok=0
        fi
    done

    # Save-then-enable, the same order menu 9 uses: enable --now restores the
    # saved file, so it must never run before a successful save.
    local _save="" _persist=""
    _save="$(_iptables_save_bin 2>/dev/null)" || _save=""
    _persist="$(_ipt_persist_path 2>/dev/null)" || _persist=""
    if (( _ok == 1 )) && [[ -n "${_save}" && -n "${_persist}" ]]; then
        [[ -f "${_persist}" ]] && cp -f "${_persist}" "${_persist}.agent-bak" 2>/dev/null
        if "${_save}" > "${_persist}.agent-tmp" 2>/dev/null \
           && mv -f "${_persist}.agent-tmp" "${_persist}" 2>/dev/null; then
            add_output_line "[OK] Firewall rules saved to ${_persist} - they persist across reboots."
        else
            rm -f "${_persist}.agent-tmp" 2>/dev/null
            add_output_line "[WARN] Rules are live but could not be saved - they last until reboot."
        fi
    fi

    proxy_first_state
    case "$?" in
        0)
            add_output_line "[OK] Proxy-first mode restored after the update."
            return 0
            ;;
        *)
            add_output_line "[FAIL] Proxy-first mode is NOT fully restored."
            add_output_line "[WARN] IceWarp update may have reset web bindings."
            add_output_line "[WARN] !!! Re-run menu item 9 (Proxy-First Mode) IMMEDIATELY. !!!"
            add_output_line "[INFO] Until it succeeds Webmail/WebAdmin may bypass Nginx and ModSecurity."
            SVC_LAST=-100
            return 1
            ;;
    esac
}
# ---------------------------------------------------------------------------
# pars_avan_list_packages <dir-url> [with_auth] - the ONE ParsAvan list.
#
# Prints "version|filename|url" for every package that really answers, newest
# first. Both menu items call this so they can never drift apart again:
# Option 1 renders these rows, Option 2 takes the first line as its default.
# The manifest names the candidates; each one is probed before being offered,
# so a stale or renamed entry simply drops out instead of failing the mirror.
# ---------------------------------------------------------------------------
pars_avan_list_packages() {
    local _dir="${1%/}" _auth="${2:-1}" _manifest="" _v="" _url="" _code=""

    # A failed read is NOT classified here. The status it answered is already
    # in the trace file, and the caller reads it from there - a variable set
    # inside this subshell could never reach it anyway.
    _manifest="$(pars_avan_versions_from_manifest "${_dir}" 2>/dev/null)" || _manifest=""
    [[ -n "${_manifest}" ]] || return 1

    while IFS= read -r _v; do
        [[ -z "${_v}" ]] && continue
        _url="${_dir}/${PA_PKG_PREFIX}${_v}${PA_PKG_SUFFIX}"
        _code="$(_http_code_of "${_url}" "${_auth}")"
        _pa_trace "package" "${_url}" "${_code}"
        case "${_code}" in
            200|206) printf '%s|%s|%s\n' "${_v}" "${_url##*/}" "${_url}" ;;
        esac
    done <<< "${_manifest}"
    return 0
}
# ---------------------------------------------------------------------------
# pars_avan_resolve_package <dir-url> <seed-version> - the newest package.
#
# The manifest is the list of what the mirror SHOULD hold, but it can lag
# behind a rename: a stale entry such as "14.3.0" resolves to a file that no
# longer exists and the probe answers 404, which used to surface as a false
# "ParsAvan: Reachable - Not Found". So every candidate is PROBED, newest
# first, and the first one that answers 200 wins. The seed version is the
# newest build the official mirror listed, and is tried last as a safety net.
# Prints the resolved URL; returns 1 when nothing answers.
# ---------------------------------------------------------------------------
pars_avan_resolve_package() {
    local _dir="${1%/}" _seed="${2:-}" _list="" _v="" _url=""
    local -a _tries=()

    _list="$(pars_avan_versions_from_manifest "${_dir}" 2>/dev/null)" || _list=""
    if [[ -n "${_list}" ]]; then
        while IFS= read -r _v; do
            [[ -n "${_v}" ]] && _tries+=("${_v}")
        done <<< "${_list}"
    fi

    # The official mirror's newest build is the best guess when the manifest
    # is empty or all of its entries were renamed away.
    if [[ -n "${_seed}" ]]; then
        local _dup=0 _t=""
        for _t in "${_tries[@]}"; do
            [[ "${_t}" == "${_seed}" ]] && _dup=1
        done
        (( _dup == 0 )) && _tries+=("${_seed}")
    fi

    for _v in "${_tries[@]}"; do
        _url="${_dir}/IceWarpServer-${_v}_RHEL9_x64.tar.gz"
        probe_url "${_url}" 1
        case "${PROBE_CODE}" in
            200|206)
                blog "pars avan: resolved ${_url}"
                printf '%s' "${_url}"
                return 0
                ;;
        esac
    done
    return 1
}
# ---------------------------------------------------------------------------
# _versions_from_text - print the version numbers found in a VERSION file.
#
# The ParsAvan mirror cannot be listed (403), so the operator maintains a small
# VERSION file next to the packages instead. It is parsed TOLERANTLY because the
# exact shape is the operator's choice, and every one of these must work:
#   14.3.0.14                      bare list, one per line
#   ICEWARP_TARGET="14.3.0.14"     KEY=value, quoted or bare
#   IceWarpServer-14.3.0.14_RHEL9_x64.tar.gz   full filenames
# Comments (#), blank lines, duplicates and an HTML 401 page are all handled.
# Only a real dotted version is emitted; anything else is ignored.
# ---------------------------------------------------------------------------
_versions_from_text() {
    local _line="" _v=""
    while IFS= read -r _line || [[ -n "${_line}" ]]; do
        # Strip CR (a Windows-edited VERSION file) and a UTF-8 BOM.
        _line="${_line%$'\r'}"
        _line="${_line#${_line%%[!$'\xef\xbb\xbf']*}}"
        # A comment or an HTML page is not data.
        case "${_line}" in
            \#*|'<'+'*'|'') continue ;;
        esac
        # Take the FIRST dotted version on the line: that also turns
        # IceWarpServer-14.3.0.14_RHEL9_x64.tar.gz and KEY="14.3.0.14"
        # into the same answer, and cannot pick up a trailing date.
        _v="$(printf '%s' "${_line}" \
             | grep -oE '[0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n 1)"
        [[ -n "${_v}" ]] || continue
        printf '%s\n' "${_v}"
    done
}

# ---------------------------------------------------------------------------
# pars_avan_versions_from_manifest <source-dir-url> - the authoritative list.
# Returns non-zero when the manifest is absent, unreadable or empty, which is
# the signal for the caller to fall back to probing fixed names.
# ---------------------------------------------------------------------------
pars_avan_versions_from_manifest() {
    local _dir="${1%/}" _body="" _out="" _code="000" _resp=""
    local _url="${_dir}/VERSION"
    local -a _creds=()

    # Send Basic Auth ONLY when a credential pair exists. An empty pair used
    # to be sent as "-u :" , which is a malformed header that some servers
    # answer with 400 instead of a clean 401 - and that turned into "file not
    # found" further down.
    [[ -n "${AUTH_USER}" ]] && _creds=(-u "${AUTH_USER}:${AUTH_PASS}")

    if command -v curl >/dev/null 2>&1; then
        # Body AND status in ONE request: -w appends the code on its own line,
        # so the manifest and the reason it could not be read never come from
        # two different round trips.
        _resp="$(curl -sL --http0.9 --max-time 20 -A 'Mozilla/5.0' \
                    "${_creds[@]}" -w '\n%{http_code}' "${_url}" 2>/dev/null)"
        case "${_resp}" in
            *$'\n'*)
                _code="${_resp##*$'\n'}"
                _body="${_resp%$'\n'*}"
                ;;
            *)
                _body="${_resp}"
                ;;
        esac
    fi
    if [[ -z "${_body}" ]] && command -v wget >/dev/null 2>&1; then
        local -a _wcreds=()
        [[ -n "${AUTH_USER}" ]] && _wcreds=(--user="${AUTH_USER}" --password="${AUTH_PASS}")
        _body="$(wget -q -O - --timeout=20 "${_wcreds[@]}" "${_url}" 2>&1)"
        [[ -n "${_body}" ]] && [[ -z "${_code}" || "${_code}" == "000" ]] && _code="200"
    fi

    [[ "${_code}" =~ ^[0-9][0-9][0-9]$ ]] || _code="000"
    _pa_trace "manifest" "${_url}" "${_code}"

    [[ -n "${_body}" ]] || return 1
    # An error PAGE (401/403/404) is not a manifest.
    printf '%s' "${_body}" | grep -qiE '401 Unauthorized|403 Forbidden|404 Not Found|^<!DOCTYPE|<html' && return 1

    _out="$(printf '%s\n' "${_body}" | _versions_from_text | sort -uVr)"
    [[ -n "${_out}" ]] || return 1
    printf '%s\n' "${_out}"
    return 0
}

# ---------------------------------------------------------------------------
# ParsAvan probe trace.
#
# The mirror failed twice on a live server while saying only "Reachable - Not
# Found" - one message for a missing file, a wrong password and a dead host.
# Every probe records "<label>|<url>|<status>" in a small file (a subshell
# cannot append to an array in the caller), and the installer prints the
# trace, so the exact request and the exact reply are visible.
# ---------------------------------------------------------------------------
_pa_trace_file() {
    local _d="${TMP_DIR:-}"
    [[ -n "${_d}" && -d "${_d}" ]] || _d="${AGENT_DIR:-/root/agent}/tmp"
    [[ -d "${_d}" ]] || _d="${TMPDIR:-/tmp}"
    printf '%s' "${_d}/.pa_probe.trace"
}

_pa_trace_reset() {
    : > "$(_pa_trace_file)" 2>/dev/null || true
}

_pa_trace() {
    local _label="$1" _url="$2" _code="$3"
    printf '%s|%s|%s\n' "${_label}" "${_url}" "${_code}" \
        >> "$(_pa_trace_file)" 2>/dev/null || true
    blog "pars avan trace: ${_label} ${_url} -> ${_code}"
}

# pars_avan_manifest_code - the HTTP status of the LAST manifest read.
# Reads the trace file rather than repeating the request, so the number
# reported is the one that actually decided the outcome.
pars_avan_manifest_code() {
    local _f="" _label="" _url="" _code="" _last="000"
    _f="$(_pa_trace_file)"
    [[ -r "${_f}" ]] || { printf '000'; return 0; }
    while IFS='|' read -r _label _url _code; do
        [[ "${_label}" == "manifest" ]] || continue
        _last="${_code}"
    done < "${_f}"
    [[ "${_last}" =~ ^[0-9][0-9][0-9]$ ]] || _last="000"
    printf '%s' "${_last}"
}

# ---------------------------------------------------------------------------
# _http_code_of <url> [auth] - print the HTTP status the server returns.
# Tells "the mirror refuses listings" (403) apart from "the file is there but
# needs credentials" (401 -> 200). Only a 1-byte range is requested.
# ---------------------------------------------------------------------------
_http_code_of() {
    local _u="$1" _a="${2:-0}" _c=""

    if command -v curl >/dev/null 2>&1; then
        if (( _a == 1 )); then
            _c="$(curl -sL --http0.9 --max-time 20 --range 0-0 \
                        -o /dev/null -w '%{http_code}' \
                        -u "${AUTH_USER}:${AUTH_PASS}" "${_u}" 2>/dev/null)"
        else
            _c="$(curl -sL --http0.9 --max-time 20 --range 0-0 \
                        -o /dev/null -w '%{http_code}' "${_u}" 2>/dev/null)"
        fi
    elif command -v wget >/dev/null 2>&1; then
        _c="$(wget -S --spider --timeout=20 --tries=1 \
                    --user="${AUTH_USER}" --password="${AUTH_PASS}" \
                    "${_u}" 2>&1 | grep -oE 'HTTP/1\.[01] [0-9]{3}' \
                    | tail -n 1 | awk '{print $2}')"
    fi
    [[ "${_c}" =~ ^[0-9]{3}$ ]] || _c="000"
    printf '%s' "${_c}"
}

# ------------------------------------------------------------
# _wait_return - hold the pane until the operator dismisses it.
#
# Option 1 is a static browser: it prints the tables and waits. Enter or 0
# returns to the menu, exactly as the footer says. The read is a plain
# `read -r` on /dev/tty so a lone Enter (an empty line) is a valid answer -
# unlike the TUI key loop, this is a one-shot prompt with its own line
# discipline restored.
# ------------------------------------------------------------
_wait_return() {
    local _stty_save=""

    _stty_save="$(stty -g 2>/dev/null </dev/tty || true)"
    # icanon: the terminal must assemble a full line and echo it, so Enter
    # alone is delivered as an empty string rather than nothing at all.
    stty icanon echo 2>/dev/null </dev/tty || true

    printf '\nPress Enter (or 0) to return to the main menu... ' > /dev/tty
    # Enter and 0 are BOTH just "a line arrived": the value is not used,
    # which is why neither can be rejected.
    IFS= read -r _ < /dev/tty || true

    if [[ -n "${_stty_save}" ]]; then
        stty "${_stty_save}" 2>/dev/null </dev/tty || true
    fi
    stty -icanon -echo min 1 time 0 2>/dev/null </dev/tty || true
    return 0
}

# action_check_versions -- list every published IceWarp package with the
# EXACT version read from inside each archive (HTTP Range), never from its
# filename. ParsAvan needs Basic Auth, so _dl_creds_ensure runs first.
# Copies the selected download URL via OSC 52. Does NOT download the package.
# ---------------------------------------------------------------------------
action_check_versions() {
    local _ua='Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36'
    local _official_base="${ICEWARP_OFFICIAL_REPO:-}"
    local _pa_pkg="${ICEWARP_PARS_AVAN_URL:-}"
    local _pa_dir="" _official_rows=() _pa_rows=()
    local _url="" _file="" _exact="" _key="" _cred_ok=0
    # Raw manifest evidence for the [DEBUG] lines printed with the tables.
    local _raw_manifest="" _mf_status=""
    local -A _have=()

    # VERSION ships the authoritative mirror URLs; fetch only that tiny file.
    if [[ -z "${_official_base}" || -z "${_pa_pkg}" ]]; then
        load_target_only >/dev/null 2>&1 || true
        [[ -n "${TMP_DIR:-}" && -f "${TMP_DIR}/VERSION" ]] && read_target_version
        _official_base="${ICEWARP_OFFICIAL_REPO:-${_official_base}}"
        _pa_pkg="${ICEWARP_PARS_AVAN_URL:-${_pa_pkg}}"
    fi
    _official_base="${_official_base:-https://dl.icewarp.com/server/RedHat/RedHat9/icewarp14/}"
    # No package is guessed here: ParsAvan's file names change with every
    # upload, so only the DIRECTORY is a stable default. The manifest decides
    # which files exist.
    _pa_pkg="${_pa_pkg:-https://parsavan.com/support/iceautochecker/linux-agent/source/}"
    _pa_dir="${_pa_pkg%/*}"

    LOG_BUFFER=()
    add_output_line "[INFO] Fetching available versions from mirrors..."
    add_output_line "[INFO] Exact versions are read from inside each archive (HTTP Range); filenames are never trusted."
    show_pane "Fetching versions..."

    # ---- 1. the OFFICIAL mirror: a real directory listing ------------------
    local _ob="" _bases=("${_official_base%/}" "https://dl.icewarp.com")
    local _page="" _files=""
    for _ob in "${_bases[@]}"; do
        _page=""
        if command -v curl >/dev/null 2>&1; then
            _page="$(curl -sL --http0.9 --max-time 30 -A "${_ua}" "${_ob%/}/" 2>/dev/null)"
        fi
        if [[ -z "${_page}" ]] && command -v wget >/dev/null 2>&1; then
            _page="$(wget -q -O - --timeout=30 --header="User-Agent: ${_ua}" "${_ob%/}/" 2>/dev/null)"
        fi
        _files="$(printf '%s\n' "${_page}" | _version_files_from_listing Official)"
        [[ -n "${_files}" ]] && break
    done

    if [[ -n "${_files}" ]]; then
        while IFS='|' read -r _src _file; do
            [[ -z "${_file}" ]] && continue
            _key="Official|${_file}"
            [[ -n "${_have[${_key}]:-}" ]] && continue
            _have["${_key}"]=1
            _exact="$(archive_exact_version "${_ob%/}/${_file}" 0)" || _exact="unknown"
            _official_rows+=("${_exact}|${_file}|${_ob%/}/${_file}")
        done <<< "${_files}"
        add_output_line "[OK] Official: ${#_official_rows[@]} package(s) listed."
    else
        add_output_line "[WARN] The official mirror returned no listing."
    fi

    # Newest 14.3 build anywhere on the official mirror: the seed for the
    # ParsAvan previous-patch probes.
    local _r="" _ev="" _best=""
    for _r in "${_official_rows[@]}"; do
        IFS='|' read -r _ev _file _url <<< "${_r}"
        [[ "${_ev}" =~ ^14\.3\. ]] || continue
        if [[ -z "${_best}" ]] || version_lt "${_best}" "${_ev}"; then
            _best="${_ev}"
        fi
    done

    # Seed fallback: the FILENAME still carries a version, and although it is
    # never displayed as the exact build, it is good enough to decide which
    # previous patches to probe. Without this, one unreadable archive would
    # suppress every previous-patch probe.
    if [[ -z "${_best}" ]]; then
        local _fv=""
        for _r in "${_official_rows[@]}"; do
            IFS='|' read -r _ev _file _url <<< "${_r}"
            _fv="$(printf '%s' "${_file}" \
                | grep -oE '[0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n 1)"
            [[ "${_fv}" =~ ^14\.3\. ]] || continue
            [[ -z "${_best}" ]] || version_lt "${_best}" "${_fv}" || continue
            _best="${_fv}"
        done
    fi

    # ---- 2. the ParsAvan mirror -------------------------------------------
    # It has NO directory listing (403), and every package it carries has its
    # full version in the name. The operator-maintained VERSION manifest is the
    # only authority on what exists there.
    if _dl_creds_ensure; then
        _cred_ok=1
    else
        add_output_line ""
        add_output_line "[WARN] ParsAvan needs credentials - skipping that mirror."
        add_output_line "[INFO] Export AGENT_DL_USER / AGENT_DL_PASS or cache them in ${DL_CRED_FILE}."
    fi

    if (( _cred_ok == 1 )); then
        # ONE implementation for both menu items: pars_avan_list_packages reads
        # the operator manifest, probes every candidate and prints what really
        # answers. Option 1 renders these rows; Option 2 takes the first one.
        local _pa_list="" _pv="" _pf="" _pu=""
        # Captured here, PRINTED after the pane is cleared further down:
        # LOG_BUFFER is reset when the tables are drawn, so a line added
        # now would be wiped before the operator ever saw it.
        _mf_status="$(pars_avan_manifest_code)"
        _raw_manifest="$(pars_avan_versions_from_manifest "${_pa_dir}" 2>/dev/null)" || _raw_manifest=""
        _pa_list="$(pars_avan_list_packages "${_pa_dir}" 1 2>/dev/null)" || _pa_list=""

        if [[ -n "${_pa_list}" ]]; then
            add_output_line "[OK] ParsAvan: $(printf '%s\n' "${_pa_list}" | grep -c .) package(s) available."
            while IFS='|' read -r _pv _pf _pu; do
                [[ -z "${_pf}" ]] && continue
                _key="ParsAvan|${_pf}"
                [[ -n "${_have[${_key}]:-}" ]] && continue
                _have["${_key}"]=1
                _exact="$(archive_exact_version "${_pu}" 1)" || _exact="${_pv}"
                _pa_rows+=("${_exact}|${_pf}|${_pu}")
                add_output_line "[OK] ParsAvan: ${_pf} (v${_exact})."
            done <<< "${_pa_list}"
        else
            add_output_line "[WARN] ParsAvan: no package answered (manifest unreadable or empty)."
            add_output_line "[INFO] The manifest needs Basic Auth: ${_pa_dir%/}/VERSION"
        fi

        if (( ${#_pa_rows[@]} == 0 )); then
            add_output_line "[WARN] ParsAvan returned no packages."
        fi
    fi

    # ---- 3. one numbered list across both tables ---------------------------
    # The numbers are assigned AFTER both tables are known, so a selection
    # can never be ambiguous about which mirror it means.
    _all=()
    _r=""
    for _r in "${_official_rows[@]}"; do _all+=("Official|${_r}"); done
    for _r in "${_pa_rows[@]}"; do _all+=("ParsAvan|${_r}"); done

    if (( ${#_all[@]} == 0 )); then
        add_output_line ""
        add_output_line "[FAIL] No versions found on either mirror."
        add_output_line "[INFO] Check the mirror URLs in VERSION, network access, and Basic Auth."
        show_pane "No versions found"
        return 1
    fi

    # ---- 3. render the tables ----------------------------------------------
    # ONE numbered list across both mirrors, newest first within each. The
    # numbers are assigned only after both tables are known, so a number can
    # never be ambiguous about which mirror it means.
    local -a _ord=()
    local _i=0 _r="" _exact="" _file="" _url="" _line=""
    local _sorted_official=() _sorted_pa=()

    while IFS= read -r _line; do
        [[ -n "${_line}" ]] && _sorted_official+=("${_line}")
    done < <(printf '%s\n' "${_official_rows[@]}" | grep -v '^$' | sort -t'|' -k1,1Vr)
    while IFS= read -r _line; do
        [[ -n "${_line}" ]] && _sorted_pa+=("${_line}")
    done < <(printf '%s\n' "${_pa_rows[@]}" | grep -v '^$' | sort -t'|' -k1,1Vr)

    LOG_BUFFER=()
    add_output_line "[INFO] Exact versions are read from inside each archive; filenames are never trusted."
    add_output_line ""

    # ---- Official mirror --------------------------------------------------
    add_output_line "--- Official Mirror ---"
    if (( ${#_sorted_official[@]} == 0 )); then
        add_output_line "    (no packages listed)"
        add_output_line ""
    fi
    for _r in "${_sorted_official[@]}"; do
        IFS='|' read -r _exact _file _url <<< "${_r}"
        _i=$(( _i + 1 ))
        _ord+=("Official|${_r}")
        printf -v _line '[%d] %s' "${_i}" "${_exact}"
        add_output_line "${_line}"
        add_output_line "    URL: ${_url}"
        add_output_line ""
    done

    # ---- ParsAvan mirror --------------------------------------------------
    add_output_line "--- ParsAvan Mirror ---"
    if (( ${#_sorted_pa[@]} == 0 )); then
        add_output_line "    (no packages listed)"
        add_output_line ""
    fi
    for _r in "${_sorted_pa[@]}"; do
        IFS='|' read -r _exact _file _url <<< "${_r}"
        _i=$(( _i + 1 ))
        _ord+=("ParsAvan|${_r}")
        printf -v _line '[%d] %s' "${_i}" "${_exact}"
        add_output_line "${_line}"
        add_output_line "    URL: ${_url}"
        add_output_line ""
    done

    if (( ${#_ord[@]} == 0 )); then
        add_output_line "[FAIL] No versions found on either mirror."
        add_output_line "[INFO] Check the mirror URLs in VERSION, network access, and Basic Auth."
        show_pane "No versions found"
        _wait_return
        return 1
    fi

    # ---- 4. a static browser, then back to the menu ------------------------
    # No selection prompt and no OSC 52 any more. The pane is ordinary text
    # in an ordinary terminal, so the URL line can be selected with the mouse
    # and copied like any other output - which is why every URL is on a line
    # of its own, with no table borders or padding around it.
    add_output_line "[INFO] You can select and copy the URLs directly from the logs above."
    add_output_line "[INFO] Install one with Option 2 -> 3) Enter Custom URL."
    add_output_line ""
    show_pane "Available versions"
    _wait_return
    return 0
}

# ---------------------------------------------------------------------------
# Security stack: CSF firewall, Nginx reverse proxy, ModSecurity + OWASP CRS.
# All sources are bundled in a single password-protected ZIP to avoid AV
# false positives on shared hosting. Override the URL by exporting the
# variable before running the agent.
# ---------------------------------------------------------------------------
SEC_BUNDLE_URL="https://parsavan.com/support/iceautochecker/linux-agent/source/icewarp-sec-sources.zip"
# The bundle password is a download secret, not source: it comes from the
# environment (AGENT_BUNDLE_PASS) and is asked for on the terminal if needed.
SEC_BUNDLE_PASS="${AGENT_BUNDLE_PASS:-}"

# DO NOT assign SEC_BUNDLE_DIR here. TMP_DIR is empty at load time (it is set
# later by init_env), so a top-level assignment would freeze as "/sec-sources"
# at the root of the filesystem. Resolve the path lazily instead.
sec_bundle_dir() {
    printf '%s' "${TMP_DIR}/sec-sources"
}

# Exact archive names inside the bundle. The ZIP is FLAT (no top-level dir).
SEC_CSF_NAME="csf-firewall-v15.10.tgz"
SEC_NGINX_NAME="nginx-1.30.6.tar.gz"
SEC_MODSEC_NAME="modsecurity-v3.0.17.tar.gz"
SEC_MODSEC_NGINX_NAME="ModSecurity-nginx-v1.0.4.tar.gz"
SEC_CRS_NAME="coreruleset-4.25.2-minimal.tar.gz"

# Minimal build toolchain for Nginx + ModSecurity. Deliberately an explicit
# list - NEVER a dnf group ("Development Tools") and NEVER doxygen: those pull
# in documentation and desktop stacks (flatpak, pipewire, xdg-desktop-portal,
# tracker, X fonts) that are useless on a mail server and time out from slow
# mirrors. Keep this list tight; it is used by both build steps.
SEC_BUILD_PKGS=(
    gcc gcc-c++
    make cmake
    flex bison
    pcre2-devel libxml2-devel yajl-devel
    curl-devel openssl-devel zlib-devel
    libtool autoconf automake
)

# Tools that MUST exist after the install. `libtoolize` comes from libtool,
# `autoreconf`/`aclocal` from autoconf/automake, `g++` from gcc-c++ - all of them
# are needed by ModSecurity's build.sh, so their absence is fatal and must be
# reported instead of letting configure fail with "C++ compiler cannot create
# executables".
SEC_BUILD_TOOLS=(gcc g++ make libtoolize autoconf automake)

# CSF is a big Perl program and a minimal Rocky 9 install has no Perl at all.
# Verified against the bundled csf-firewall-v15.10.tgz, whose csf.pl opens
# with `use lib '/usr/local/csf/lib'` (the CORE module lib.pm), then needs
# Net::CIDR::Lite, Crypt::CBC, GD::Graph, LWP::UserAgent and something to
# serve HTTPS. Without them the binary installs and then cannot even print
# its version: "Can't locate lib.pm in @INC". Package names map to modules
# as follows (dnf, RHEL/Rocky 9):
#   perl-core             -> lib.pm and the rest of the core modules
#   perl-Net-CIDR-Lite    -> Net::CIDR::Lite      (required at load)
#   perl-Crypt-CBC        -> Crypt::CBC           (DNS/CloudFlare helpers)
#   perl-GDGraph          -> GD::Graph            (csf -g / lfd graphs)
#   perl-libwww-perl      -> LWP::UserAgent      (RBL lookups, URLGet)
#   perl-LWP-Protocol-https -> https support for LWP
#   perl-IO-Socket-SSL    -> TLS for LWP and lfd
#   perl-MIME-Base64      -> MIME::Base64
#   perl-Net-SSLeay       -> the crypto library behind all of the above
# epel-release is deliberately NOT here: it is added separately, because the
# perl-* packages below come from the base AppStream repository, while GD
# and some Net::* builds live in EPEL. Both are attempted, base first.
SEC_CSF_PKGS=(
    perl-core
    perl-libwww-perl
    perl-LWP-Protocol-https
    perl-IO-Socket-SSL
    perl-Net-SSLeay
    perl-MIME-Base64
    perl-Crypt-CBC
    perl-Net-CIDR-Lite
    perl-GDGraph
)
# Modules that must resolve after the install. A missing one is fatal and
# named, instead of surfacing later as "Can't locate X.pm in @INC".
SEC_CSF_MODULES=(lib Net::CIDR::Lite Crypt::CBC GD::Graph LWP::UserAgent)

# The firewall package menu 8 installs. iptables-services is the right one
# name for the job on RHEL/Rocky 9: it Requires iptables (so the binary comes
# with it) and it owns the systemd unit that reloads the saved rules at boot.
# Minimal Rocky 9 installations do NOT ship either, which is exactly the state
# that left 8080/8443 open on icemail3.
# iptables-nft is what actually Provides the binary on RHEL/Rocky 9;
# iptables-services ships only the unit files. Installing the service alone
# leaves "iptables: command not found" - which is exactly what happened on the
# first live run, after a completely successful transaction.
SEC_FIREWALL_PKGS=(iptables-nft iptables-services)
# Older/other builds name the binary package differently; this is the retry.
SEC_FIREWALL_PKGS_ALT=(iptables iptables-services)

# Hard ceiling for one build-tool dnf transaction. A hung mirror or a prompt
# waiting on stdin must never wedge the menu: `timeout` ends it and the caller
# reports exit 124 as a timeout rather than an unexplained failure.
DNF_TIMEOUT="${DNF_TIMEOUT:-300}"

# Set DNF_NOGPGCHECK=1 to skip RPM signature verification for the build-tool
# transaction. Only needed when a mirror's GPG key cannot be imported; the key
# path is preferred and a GPG failure retries this way once, with a warning.
DNF_NOGPGCHECK="${DNF_NOGPGCHECK:-0}"

# Individual source paths inside the extracted bundle (populated by
# fetch_and_extract_security_sources).
CSF_SRC_FILE=""
NGINX_SRC_FILE=""
MODSEC_SRC_FILE=""
MODSEC_NGINX_FILE=""
CRS_SRC_FILE=""

# Paths (overridable so the modules can be exercised off-server).
CSF_CONF="${CSF_CONF:-/etc/csf/csf.conf}"
CSF_ALLOW="${CSF_ALLOW:-/etc/csf/csf.allow}"
NGINX_PREFIX="${NGINX_PREFIX:-/etc/nginx}"
NGINX_CONF_DIR="${NGINX_CONF_DIR:-/etc/nginx/conf.d}"
NGINX_CONF="${NGINX_CONF:-/etc/nginx/nginx.conf}"
MODSEC_DIR="${MODSEC_DIR:-/etc/nginx/modsec}"
NGINX_SRC_DIR="${NGINX_SRC_DIR:-/usr/src}"
# Where nginx keeps its temp directories. nginx does NOT create missing parents
# at config-test time, so they are created here before `nginx -t`.
NGINX_CACHE_BASE="${NGINX_CACHE_BASE:-/var/cache/nginx}"

# ---------------------------------------------------------------------------
# The PUBLIC IPv4/IPv6 surface CSF is told to allow.
#
# 22            SSH - and configure_csf MERGES the ports sshd really holds,
#               so a non-standard Port is covered without editing this list.
# 80,443        Nginx. The IceWarp console shares 443 (SNI routing), so no
#               separate console port is public.
# 25,465,587    SMTP, SMTPS, submission.
# 110,995       POP3, POP3S.      143,993  IMAP, IMAPS.
# 5060,5061     SIP/IM.
# 32000,32001   IceWarp Control. It is kept PUBLIC deliberately: the Remote
#               Console connects to it directly, and removing it would break
#               an existing working setup. See the note about 8080/8443.
# 1080          IceWarp Socks.
#
# 8080 / 8443 are deliberately ABSENT. Those are IceWarp's internal Web
# ports after Proxy-First (menu 9), reached only from loopback by Nginx, and
# the iptables rule menu 9 adds keeps them off every other interface.
# Listing them here would publish exactly what that rule closes.
#
# Loopback is never filtered, so the CSF host talks to 8080/8443 itself.
# ---------------------------------------------------------------------------
CSF_PORTS="22,80,443,25,110,143,465,587,993,995,32000,32001,5060,5061,1080"
# UDP inbound: SIP and the IceWarp control channel.
CSF_UDP_PORTS="5060,32002"
# UDP outbound: 53/853 DNS, 123 NTP, 113 ident - what a mail server needs to
# resolve and deliver. Left at CSF's default set rather than narrowed, because
# an outbound rule that is too tight breaks delivery silently.
CSF_UDP_OUT="${CSF_UDP_OUT:-20,21,53,853,113,123}"

# ---------------------------------------------------------------------------
# _curl_tls_opt — the curl equivalent of _tls_opt: empty unless the operator
# explicitly accepted an unverified mirror. Never a hardcoded -k in a command.
_curl_tls_opt() {
    [[ "${AGENT_INSECURE_TLS:-0}" == "1" ]] || return 0
    printf '%s' "--insecure"
}

# Credential cache. A hidden file with root-only permissions, NOT encryption:
# anything XORed or "encrypted" with a key that ships in this repository is
# plaintext with extra steps. What actually protects it is mode 600 and
# root:root on a file that never leaves the host.
readonly DL_CRED_FILE="${DL_CRED_FILE:-"${AGENT_DIR:-/root/agent}/.sys_profile"}"

# _dl_creds_load — read AGENT_DL_USER / AGENT_DL_PASS from the cache.
# Parsed line by line rather than sourced: the file holds secrets and should
# never be able to execute anything, even if something else wrote to it.
_dl_creds_load() {
    local _line="" _u="" _p=""
    # The old failure warning printed BEFORE this test, so a successful load
    # announced both a missing-file warning and "Loaded ...". Nothing is logged
    # while this function merely probes: the caller prints the message that
    # matches the outcome it actually got.
    [[ -r "${DL_CRED_FILE}" ]] || return 1
    while IFS= read -r _line; do
        case "${_line}" in
            AGENT_DL_USER=*) _u="${_line#AGENT_DL_USER=}" ;;
            AGENT_DL_PASS=*) _p="${_line#AGENT_DL_PASS=}" ;;
        esac
    done < "${DL_CRED_FILE}"
    # Strip one layer of surrounding single quotes, if present.
    _u="${_u#\'}"; _u="${_u%\'}"
    _p="${_p#\'}"; _p="${_p%\'}"
    [[ -n "${_u}" && -n "${_p}" ]] || return 1
    AUTH_USER="${_u}"
    AUTH_PASS="${_p}"
    return 0
}

# _dl_creds_save — persist the credentials with root-only permissions.
# umask 077 applies BEFORE the file is created, so there is no window in which
# it exists world-readable; chmod/chown then make that explicit.
_dl_creds_save() {
    local _dir=""
    _dir="$(dirname "${DL_CRED_FILE}")"
    mkdir -p "${_dir}" 2>/dev/null || return 1
    ( umask 077; : > "${DL_CRED_FILE}" ) 2>/dev/null || return 1
    chmod 600 "${DL_CRED_FILE}" 2>/dev/null
    chown root:root "${DL_CRED_FILE}" 2>/dev/null
    printf "AGENT_DL_USER='%s'\nAGENT_DL_PASS='%s'\n" \
        "${AUTH_USER}" "${AUTH_PASS}" >> "${DL_CRED_FILE}" 2>/dev/null || return 1
    chmod 600 "${DL_CRED_FILE}" 2>/dev/null
    return 0
}

# _dl_creds_ensure — populate AUTH_USER / AUTH_PASS. rc 0 when they are set.
#
# Order: environment, then the cache, then a prompt on /dev/tty.
#
# The prompt reads /dev/tty, never stdin: under `curl | bash` stdin IS the
# script, and `read` would consume the following lines of code as if they were
# the answer. The values are never echoed, never logged, and never passed on a
# command line where ps could see them.
_dl_creds_ensure() {
    [[ -n "${AUTH_USER}" && -n "${AUTH_PASS}" ]] && return 0

    if _dl_creds_load; then
        _sec_msg "[OK] Loaded download credentials from ${DL_CRED_FILE}."
        return 0
    fi

    if [[ ! -r /dev/tty ]]; then
        _sec_msg "[FAIL] Download credentials are not set and no terminal is available."
        _sec_msg "[INFO] Export them and re-run, or write ${DL_CRED_FILE}:"
        _sec_msg "       AGENT_DL_USER='...'"
        _sec_msg "       AGENT_DL_PASS='...'"
        return 1
    fi

    # Only now, with the load really failed, is a "not found" true - and only
    # when nothing exists at the absolute path. A file that exists but is
    # incomplete gets a different, honest message.
    if [[ ! -e "${DL_CRED_FILE}" ]]; then
        _sec_msg "[WARN] Credentials file ${DL_CRED_FILE} not found - credentials will be asked once here."
    else
        _sec_msg "[WARN] ${DL_CRED_FILE} exists but carries no complete credential pair."
    fi
    _sec_msg "[WARN] Download credentials are not set."
    _sec_msg "[WARN] Never commit credentials to git - they are cached locally instead."
    printf 'Download user: ' > /dev/tty
    IFS= read -r AUTH_USER < /dev/tty || AUTH_USER=""
    printf 'Download password: ' > /dev/tty
    IFS= read -rs AUTH_PASS < /dev/tty || AUTH_PASS=""
    printf '\n' > /dev/tty

    if [[ -z "${AUTH_USER}" || -z "${AUTH_PASS}" ]]; then
        _sec_msg "[FAIL] No credentials entered - authenticated downloads will fail."
        return 1
    fi

    if _dl_creds_save; then
        _sec_msg "[OK] Credentials cached in ${DL_CRED_FILE} (root only, mode 600)."
    else
        _sec_msg "[WARN] Could not write ${DL_CRED_FILE} - credentials kept for this run only."
    fi
    return 0
}
# _bundle_pass_save <value> - persist AGENT_BUNDLE_PASS without clobbering
# the download pair that lives in the same file.
#
# _dl_creds_save TRUNCATES the profile and writes only AGENT_DL_USER/PASS, so
# reusing it here would silently delete the credentials that ParsAvan needs.
# This rewrites every line except the bundle one, then appends the new value.
# ---------------------------------------------------------------------------
_bundle_pass_save() {
    local _val="$1" _tmp="" _line=""
    [[ -n "${_val}" ]] || return 1
    _tmp="${DL_CRED_FILE}.tmp"
    ( umask 077; : > "${_tmp}" ) 2>/dev/null || return 1
    if [[ -r "${DL_CRED_FILE}" ]]; then
        while IFS= read -r _line; do
            case "${_line}" in
                AGENT_BUNDLE_PASS=*) continue ;;   # replaced below
            esac
            printf '%s\n' "${_line}" >> "${_tmp}"
        done < "${DL_CRED_FILE}"
    fi
    printf "AGENT_BUNDLE_PASS='%s'\n" "${_val}" >> "${_tmp}" 2>/dev/null || {
        rm -f "${_tmp}" 2>/dev/null
        return 1
    }
    chmod 600 "${_tmp}" 2>/dev/null
    chown root:root "${_tmp}" 2>/dev/null
    mv -f "${_tmp}" "${DL_CRED_FILE}" 2>/dev/null || {
        rm -f "${_tmp}" 2>/dev/null
        return 1
    }
    chmod 600 "${DL_CRED_FILE}" 2>/dev/null
    return 0
}

# ---------------------------------------------------------------------------
# _bundle_pass_ensure - populate SEC_BUNDLE_PASS. rc 0 when it is set.
#
# The bundle is a password-protected ZIP, and unzip cannot prompt for that
# password in this TUI: with no password it exits 82, which surfaced as
# "unzip failed (exit 82)" with no hint that a password was the missing
# piece. Order: environment, then the cached profile, then one prompt on
# /dev/tty - never stdin, which under `curl | bash` is the script itself.
# ---------------------------------------------------------------------------
_bundle_pass_ensure() {
    [[ -n "${SEC_BUNDLE_PASS}" ]] && return 0

    # 1) the cached profile
    if [[ -r "${DL_CRED_FILE}" ]]; then
        local _line="" _p=""
        while IFS= read -r _line; do
            case "${_line}" in
                AGENT_BUNDLE_PASS=*) _p="${_line#AGENT_BUNDLE_PASS=}" ;;
            esac
        done < "${DL_CRED_FILE}"
        _p="${_p#\'}"; _p="${_p%\'}"
        if [[ -n "${_p}" ]]; then
            SEC_BUNDLE_PASS="${_p}"
            _sec_msg "[OK] Loaded security bundle password from ${DL_CRED_FILE}."
            return 0
        fi
    fi

    # 2) one prompt, on the terminal.
    # -r alone is not enough: /dev/tty can exist and be readable while no
    # controlling terminal is attached, and the write then fails with
    # "No such device or address". Probe the WRITE the prompt will do.
    if [[ ! -r /dev/tty ]] || ! printf '' 2>/dev/null >/dev/tty; then
        _sec_msg "[FAIL] Security bundle password is not set and no terminal is available."
        _sec_msg "[INFO] Add it to ${DL_CRED_FILE} and re-run:"
        _sec_msg "       AGENT_BUNDLE_PASS='...'"
        return 1
    fi
    _sec_msg "[WARN] Security bundle password is not set."
    _sec_msg "[INFO] It unlocks ${SEC_BUNDLE_URL##*/} - asked once, then cached."
    printf 'Security bundle password: ' > /dev/tty
    IFS= read -rs SEC_BUNDLE_PASS < /dev/tty || SEC_BUNDLE_PASS=""
    printf '\n' > /dev/tty

    if [[ -z "${SEC_BUNDLE_PASS}" ]]; then
        _sec_msg "[FAIL] No password entered - the bundle cannot be extracted."
        return 1
    fi

    if _bundle_pass_save "${SEC_BUNDLE_PASS}"; then
        _sec_msg "[OK] Security bundle password cached in ${DL_CRED_FILE} (root only, mode 600)."
    else
        _sec_msg "[WARN] Could not write ${DL_CRED_FILE} - password kept for this run only."
    fi
    return 0
}
# _sec_msg — report through the TUI when it exists, stderr otherwise.
_sec_msg() {
    if declare -F add_output_line >/dev/null 2>&1; then
        add_output_line "$*"
    else
        printf '%s\n' "$*" >&2
    fi
}

# TLS is verified by default. AGENT_INSECURE_TLS=1 is an explicit, announced
# opt-out for a mirror whose chain the host cannot verify - it is never the
# default, and the script says so every time it is used.
_sec_tls_init() {
    if [[ "${AGENT_INSECURE_TLS:-0}" == "1" ]]; then
        _CURL_TLS=("--insecure")
        _WGET_TLS=("--no-check-certificate")
        _sec_msg "[WARN] AGENT_INSECURE_TLS=1 - TLS certificates are NOT being verified."
    else
        _CURL_TLS=()
        _WGET_TLS=()
    fi
}

# Pinned checksums. Checked with sha256sum 2>/dev/null
#   key = basename of the archive, value = hex digest
declare -A SEC_SHA256=(
  [icewarp-sec-sources.zip]="f0705be4b4fad9f82e600ebf06f26f9ef5c5c2c53f222c98e763e15ebd142581"
  [modsecurity-v3.0.17.tar.gz]="f283b33d5c21130fd3a15c84a93a1abe12bd1949edaf44288b12af571b671a50"
  [nginx-1.30.6.tar.gz]="3cf46f5ed7504d460125866b7bea99fb357f31d887e2e63b35503310e9b8b6c8"
  [csf-firewall-v15.10.tgz]="788317da71d31a338da4cff3bdae9471137efc3978436692fe9d005eb70f54b3"
  [ModSecurity-nginx-v1.0.4.tar.gz]="6bdc7570911be884c1e43aaf85046137f9fde0cfa0dd4a55b853c81c45a13313"
  [coreruleset-4.25.2-minimal.tar.gz]="a2d4b2a5bb4f397f7e40d4e22d0346350706a5f17c1cfefc09e8b9740e00d87e"
)

# ---------------------------------------------------------------------------
# sec_fetch <url> <dest> [sha256] — download and VERIFY one archive.
#
# The failure this replaces: a protected mirror answers 401, and that HTML page
# is a perfectly valid 802-byte "download". Neither -s nor -f can tell it from
# a tarball, so the build would run `tar xzf` on HTML and fail obscurely - or
# accept whatever a MITM served, because TLS was not verified at all.
#
# Every download is now:
#   1. TLS-verified (the $(_tls_opt) flag is gone);
#   2. rejected if it looks like an HTML/XML page rather than an archive;
#   3. checked against the magic number for its extension;
#   4. checked against the pinned SHA-256 when one is known.
#
# rc 0 only when a verified archive is in place.
sec_fetch() {
    local _u="$1" _d="$2" _want="${3:-}" _tmp="" _got="" _magic="" _base=""
    [[ -n "$_u" && -n "$_d" ]] || return 1

    _dl_creds_ensure || return 1
    declare -p _CURL_TLS >/dev/null 2>&1 || _sec_tls_init

    _base="$(basename "$_d")"
    _tmp="${_d}.part"
    rm -f "$_tmp"

    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --max-time 300 "${_CURL_TLS[@]}" -u "${AUTH_USER}:${AUTH_PASS}" \
             -o "$_tmp" "$_u" 2>/dev/null || true
    fi
    if [[ ! -s "$_tmp" ]] && command -v wget >/dev/null 2>&1; then
        wget -q --timeout=30 --tries=2 "${_WGET_TLS[@]}" \
             --user="${AUTH_USER}" --password="${AUTH_PASS}" \
             -O "$_tmp" "$_u" >/dev/null 2>&1 || true
    fi
    if [[ ! -s "$_tmp" ]]; then
        rm -f "$_tmp"
        _sec_msg "[FAIL] Download failed: ${_base}"
        return 1
    fi

    # 2. an error page, not an archive
    if head -c 256 "$_tmp" 2>/dev/null | grep -qiE '<(!doctype|html|head|body|\?xml)'; then
        rm -f "$_tmp"
        _sec_msg "[FAIL] ${_base} is an HTML/XML page, not an archive."
        _sec_msg "[INFO] The mirror answered with a login page or an error."
        _sec_msg "[INFO] Check AGENT_DL_USER / AGENT_DL_PASS and the URL."
        return 1
    fi

    # 3. the magic number must match the extension
    _magic="$(od -An -tx1 -N6 "$_tmp" 2>/dev/null | tr -d ' \n')"
    case "$_base" in
        *.tar.gz|*.tgz)
            [[ "$_magic" == 1f8b* ]] || _magic="bad" ;;
        *.tar.xz)
            [[ "$_magic" == fd377a585a00 ]] || _magic="bad" ;;
        *.zip)
            [[ "$_magic" == 504b0304* ]] || _magic="bad" ;;
    esac
    if [[ "$_magic" == "bad" ]]; then
        rm -f "$_tmp"
        _sec_msg "[FAIL] ${_base} is not the archive type its name promises."
        return 1
    fi

    # 4. pinned checksum
    if [[ -n "$_want" ]]; then
        if ! command -v sha256sum >/dev/null 2>&1; then
            rm -f "$_tmp"
            _sec_msg "[FAIL] sha256sum is missing - cannot verify ${_base}."
            return 1
        fi
        _got="$(sha256sum "$_tmp" 2>/dev/null | awk '{print $1}')"
        if [[ "$_got" != "$_want" ]]; then
            rm -f "$_tmp"
            _sec_msg "[FAIL] Checksum mismatch for ${_base} - file deleted."
            _sec_msg "[INFO] expected: $_want"
            _sec_msg "[INFO] got:      ${_got:-<none>}"
            _sec_msg "[INFO] Either the mirror changed the file, or it was tampered with."
            return 1
        fi
        _sec_msg "[OK] ${_base}: checksum verified."
    fi

    mv -f "$_tmp" "$_d" || { rm -f "$_tmp"; return 1; }
    return 0
}

# ---------------------------------------------------------------------------
# sec_extract <archive> <destdir> — unpack .tar.gz/.tgz/.tar.xz/.zip.
# ---------------------------------------------------------------------------
sec_extract() {
    local _a="$1" _d="$2"
    [[ -f "${_a}" ]] || return 1
    mkdir -p "${_d}" || return 1
    case "${_a}" in
        *.tar.gz|*.tgz) tar -xzf "${_a}" -C "${_d}" 2>/dev/null ;;
        *.tar.xz)       tar -xJf "${_a}" -C "${_d}" 2>/dev/null ;;
        *.zip)          unzip -q "${_a}" -d "${_d}" 2>/dev/null || return 1 ;;
        *)              return 1 ;;
    esac
}

# ---------------------------------------------------------------------------
# sec_find_srcdir <extract_dir> <marker_file> — print the source root inside an
# extracted tarball. The folder name is NEVER assumed: releases ship as
# ModSecurity-3.0.17/, modsecurity-3.0.17/ or even flat (files at the archive
# root), so the location is derived from where <marker_file> actually lives.
# Returns 1 when the marker is nowhere to be found.
# ---------------------------------------------------------------------------
sec_find_srcdir() {
    local _base="$1" _marker="$2" _hit=""

    [[ -d "${_base}" ]] || return 1

    # 1. Flat archive: the marker sits at the extraction root.
    if [[ -e "${_base}/${_marker}" ]]; then
        printf '%s' "${_base}"
        return 0
    fi

    # 2. Single top-level directory that contains the marker.
    _hit="$(find "${_base}" -mindepth 2 -maxdepth 2 -iname "${_marker}" 2>/dev/null | head -1)"
    if [[ -n "${_hit}" ]]; then
        printf '%s' "$(dirname "${_hit}")"
        return 0
    fi

    # 3. Marker deeper down (e.g. a repackaged archive with an extra level).
    _hit="$(find "${_base}" -mindepth 2 -maxdepth 4 -iname "${_marker}" 2>/dev/null | head -1)"
    if [[ -n "${_hit}" ]]; then
        printf '%s' "$(dirname "${_hit}")"
        return 0
    fi

    return 1
}

# ---------------------------------------------------------------------------
# sec_install_connector — place the ModSecurity-nginx connector so that
# ${NGINX_SRC_DIR}/ModSecurity-nginx/config exists. nginx's
# --add-dynamic-module requires exactly that file, and the tarball ships it one
# level down (ModSecurity-nginx-<version>/config), so the CONTENTS of the
# detected root are copied - never the directory itself.
# Idempotent and self-healing. Returns 0 only when <target>/config is present.
# ---------------------------------------------------------------------------
sec_install_connector() {
    local _srcdir="${NGINX_SRC_DIR:-/usr/src}"
    local _target="${_srcdir}/ModSecurity-nginx"
    local _cbuild="${TMP_DIR:-/tmp}/modsec-nginx-build"
    local _src=""

    # Already in place.
    [[ -f "${_target}/config" ]] && return 0

    [[ -n "${MODSEC_NGINX_FILE:-}" && -f "${MODSEC_NGINX_FILE}" ]] || return 1

    rm -rf "${_cbuild}" "${_target}"
    if ! mkdir -p "${_cbuild}" "${_srcdir}" 2>/dev/null; then
        rm -rf "${_cbuild}"
        return 1
    fi

    if ! tar -xzf "${MODSEC_NGINX_FILE}" -C "${_cbuild}" 2>/dev/null; then
        rm -rf "${_cbuild}"
        return 1
    fi

    # Locate the root by the file nginx needs, not by the folder name.
    if ! _src="$(sec_find_srcdir "${_cbuild}" config)"; then
        rm -rf "${_cbuild}"
        return 1
    fi

    mkdir -p "${_target}" 2>/dev/null
    # Copy the CONTENTS so <target>/config is exactly where nginx looks.
    if ! cp -a "${_src}/." "${_target}/" 2>/dev/null; then
        rm -rf "${_cbuild}" "${_target}"
        return 1
    fi
    rm -rf "${_cbuild}"

    [[ -f "${_target}/config" ]]
}

# ---------------------------------------------------------------------------
# sec_libmodsec_installed — true ONLY when the shared library really exists.
# Headers and ldconfig are deliberately NOT accepted here: a half-finished
# `make install` can leave /usr/local/include/modsecurity behind without the
# library, and trusting that made the agent skip the build and stay broken.
# ---------------------------------------------------------------------------
sec_libmodsec_installed() {
    local _f=""

    for _f in /usr/local/lib/libmodsecurity.so \
              /usr/local/lib64/libmodsecurity.so \
              /usr/lib/libmodsecurity.so \
              /usr/lib64/libmodsecurity.so ; do
        [[ -f "${_f}" ]] && return 0
    done
    for _f in /usr/local/lib/libmodsecurity.so.* \
              /usr/local/lib64/libmodsecurity.so.* \
              /usr/lib/libmodsecurity.so.* \
              /usr/lib64/libmodsecurity.so.* ; do
        [[ -f "${_f}" ]] && return 0
    done
    return 1
}

# ---------------------------------------------------------------------------
# sec_libmodsec_path — print the libmodsecurity file that was found (for logs).
# ---------------------------------------------------------------------------
sec_libmodsec_path() {
    local _f=""
    for _f in /usr/local/lib/libmodsecurity.so \
              /usr/local/lib/libmodsecurity.so.* \
              /usr/local/lib64/libmodsecurity.so \
              /usr/local/lib64/libmodsecurity.so.* \
              /usr/lib/libmodsecurity.so \
              /usr/lib/libmodsecurity.so.* \
              /usr/lib64/libmodsecurity.so \
              /usr/lib64/libmodsecurity.so.* ; do
        [[ -e "${_f}" ]] && { printf '%s' "${_f}"; return 0; }
    done
    printf 'ldconfig'
    return 0
}

# ---------------------------------------------------------------------------
# fetch_and_extract_security_sources — download the single password-protected
# ZIP bundle and extract ALL 5 source archives into ${TMP_DIR}/sec-sources/.
#
# Call once before any security-module install; repeat calls are cheap no-ops.
# The ZIP is FLAT: 5 files at the root, no top-level directory.
# The destination is resolved at CALL time via sec_bundle_dir(); never use a
# load-time variable here (TMP_DIR is still empty when this file is sourced,
# which previously produced the bogus "/sec-sources" path at the fs root).
# ---------------------------------------------------------------------------
fetch_and_extract_security_sources() {
    if [[ -z "${TMP_DIR:-}" ]]; then
        add_output_line "[FAIL] TMP_DIR is not initialised - cannot unpack the bundle."
        show_pane "Failed"
        return 1
    fi

    local _dir=""
    _dir="$(sec_bundle_dir)"

    # Contract: the five exact paths inside the bundle directory.
    CSF_SRC_FILE="${_dir}/${SEC_CSF_NAME}"
    NGINX_SRC_FILE="${_dir}/${SEC_NGINX_NAME}"
    MODSEC_SRC_FILE="${_dir}/${SEC_MODSEC_NAME}"
    MODSEC_NGINX_FILE="${_dir}/${SEC_MODSEC_NGINX_NAME}"
    CRS_SRC_FILE="${_dir}/${SEC_CRS_NAME}"

    # Already extracted and complete? Nothing to do.
    if [[ -f "${CSF_SRC_FILE}" && -f "${NGINX_SRC_FILE}" \
          && -f "${MODSEC_SRC_FILE}" && -f "${MODSEC_NGINX_FILE}" \
          && -f "${CRS_SRC_FILE}" ]]; then
        add_output_line "[OK] Security sources already present at ${_dir}"
        return 0
    fi

    # A directory that exists but is incomplete is stale (an earlier failure
    # left it behind). Remove it so unzip starts from a clean target.
    if [[ -d "${_dir}" ]]; then
        add_output_line "[INFO] Stale bundle found at ${_dir} - forcing fresh download..."
        rm -rf "${_dir}"
    fi
    if ! mkdir -p "${_dir}" 2>/dev/null; then
        add_output_line "[FAIL] Cannot create ${_dir}"
        show_pane "Failed"
        return 1
    fi

    # unzip is required for the password-protected bundle.
    if ! command -v unzip >/dev/null 2>&1; then
        add_output_line "[INFO] unzip is missing - installing it..."
        show_pane "Installing unzip..."
        stream_cmd --keep 0 dnf install -y unzip
        if ! command -v unzip >/dev/null 2>&1; then
            add_output_line "[FAIL] unzip is still unavailable - cannot extract the bundle."
            show_pane "Failed"
            return 1
        fi
    fi

    local _zip="${TMP_DIR}/icewarp-sec-sources.zip"
    add_output_line "[INFO] Downloading security sources bundle..."
    show_pane "Downloading security bundle..."
    # Pinned checksum: this archive decides what gets compiled and run as root,
    # so it is never accepted on "the download was non-empty".
    if ! sec_fetch "${SEC_BUNDLE_URL}" "${_zip}" "${SEC_SHA256[icewarp-sec-sources.zip]:-}"; then
        add_output_line "[FAIL] Could not download ${SEC_BUNDLE_URL}"
        show_pane "Failed"
        return 1
    fi

    # THE PASSWORD MUST EXIST BEFORE unzip RUNS. A password-protected ZIP
    # cannot prompt inside this TUI, and unzip exits 82 without saying why -
    # which is exactly how this surfaced: "unzip failed (exit 82)" with the
    # real cause (no password) nowhere on screen.
    if ! _bundle_pass_ensure; then
        add_output_line "[FAIL] Security bundle password is not set."
        add_output_line "[INFO] Add AGENT_BUNDLE_PASS to ${DL_CRED_FILE} and retry:"
        add_output_line "       AGENT_BUNDLE_PASS='...'"
        rm -f "${_zip}" 2>/dev/null
        show_pane "Failed"
        return 1
    fi

    add_output_line "[INFO] Extracting bundle into ${_dir}"
    show_pane "Extracting bundle..."

    # -P passes the password non-interactively; -o allows overwrite; stdin is
    # /dev/null so a missing or wrong password can never hang the TUI on a
    # prompt that has nowhere to display.
    local _out="" _rc=0
    _out="$(unzip -q -o -P "${SEC_BUNDLE_PASS}" "${_zip}" -d "${_dir}" < /dev/null 2>&1)"
    _rc=$?
    if (( _rc != 0 )); then
        add_output_line "[FAIL] unzip failed (exit ${_rc})."
        [[ -n "${_out}" ]] && add_output_line "[INFO] ${_out}"
        # Exit 82 is unzip's "no/invalid password"; say so instead of
        # blaming a corrupt download.
        case "${_rc}" in
            82) add_output_line "[FAIL] The bundle password is wrong."
                add_output_line "[INFO] Fix AGENT_BUNDLE_PASS in ${DL_CRED_FILE} and retry."
                # A wrong password is not a corrupt file, but the cached ZIP
                # must not survive either: it would be retried next run.
                rm -f "${_zip}" 2>/dev/null ;;
            *)  add_output_line "[INFO] Wrong password or corrupt download: ${_zip}" ;;
        esac
        show_pane "Failed"
        return 1
    fi

    # Verify all five archives landed in the bundle directory.
    local _missing=""
    [[ -f "${CSF_SRC_FILE}" ]]         || _missing+="${SEC_CSF_NAME} "
    [[ -f "${NGINX_SRC_FILE}" ]]       || _missing+="${SEC_NGINX_NAME} "
    [[ -f "${MODSEC_SRC_FILE}" ]]      || _missing+="${SEC_MODSEC_NAME} "
    [[ -f "${MODSEC_NGINX_FILE}" ]]    || _missing+="${SEC_MODSEC_NGINX_NAME} "
    [[ -f "${CRS_SRC_FILE}" ]]         || _missing+="${SEC_CRS_NAME} "

    if [[ -n "${_missing}" ]]; then
        add_output_line "[FAIL] Security bundle incomplete - missing: ${_missing}"
        add_output_line "[INFO] Contents of ${_dir}:"
        # Process substitution, NOT a pipe: a pipeline would run the loop in a
        # subshell and every add_output_line would be lost.
        while IFS= read -r _line; do
            add_output_line "       ${_line}"
        done < <(ls -la "${_dir}" 2>/dev/null)
        show_pane "Failed"
        return 1
    fi

    add_output_line "[OK] All 5 security sources extracted to ${_dir}"
    return 0
}


# ---------------------------------------------------------------------------
# IceWarp web-port switching.
#
# The config property names for the HTTP/HTTPS listener differ between IceWarp
# builds: 14.3.0.13 has no c_server_http_port, and writing an unknown key makes
# tool.sh answer "Property ... not found" / "Settings save problem". The names
# are therefore DISCOVERED at runtime - the documented convention is
# c_config_services_<service>_port / _sslport - and every write is verified by
# reading the value back.
#
# SAFETY RULE: IceWarp is stopped only AFTER both new ports are written and
# confirmed, and it is always started again before this function returns.
# A failed switch must never leave the mail server down.
# ---------------------------------------------------------------------------

# port_snapshot — "ss -tulpn" output, netstat as fallback, empty when neither.
port_snapshot() {
    local _out=""
    if command -v ss >/dev/null 2>&1; then
        _out="$(ss -tulpn 2>/dev/null)"
    fi
    if [[ -z "${_out}" ]] && command -v netstat >/dev/null 2>&1; then
        _out="$(netstat -tulpn 2>/dev/null)"
    fi
    printf '%s' "${_out}"
}

# ---------------------------------------------------------------------------
# nginx_bind_ip — the address Nginx should listen on for 443.
#
# Preference: the PUBLIC address, so the listen directive names what clients
# actually use - but only when that address is really configured on this host
# (`ip_is_local`). On AWS/Azure/GCP the public IPv4 is 1:1 NAT and is NOT on
# any interface: `listen <public>:443` then fails with EADDRNOTAVAIL and nginx
# never starts. In that case - and whenever detection fails - the answer is
# 0.0.0.0, which receives the NAT'd traffic perfectly well.
#
# The probe is cached because configure_nginx and the stream writer both call
# it, and NGINX_LISTEN_IP overrides everything (0.0.0.0 included).
# ---------------------------------------------------------------------------
nginx_bind_ip() {
    local _ip=""

    # Nginx takes the PRIVATE address: it is what the provider delivers traffic
    # to (a cloud public IPv4 is 1:1 NAT), and it leaves 127.0.0.1 free for
    # IceWarp's own 443 listener.
    if [[ -n "${_NGINX_BIND_IP_CACHED:-}" ]]; then
        printf '%s' "${_NGINX_BIND_IP_CACHED}"
        return 0
    fi

    if command -v ip >/dev/null 2>&1; then
        _ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i=1;i<=NF;i++) if ($i=="src") {print $(i+1); exit}}')"
        [[ -z "${_ip}" ]] && _ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{print $7}')"
    fi
    [[ -z "${_ip}" ]] && _ip="$(hostname -I 2>/dev/null | awk '{print $1}')"

    if [[ -z "${_ip}" ]]; then
        add_output_line "[WARN] Could not detect the private IP - Nginx binds all addresses."
        _NGINX_BIND_IP_CACHED="0.0.0.0"
        printf '%s' "${_NGINX_BIND_IP_CACHED}"
        return 0
    fi
    add_output_line "[OK] Nginx will listen on ${_ip}:443 (private address)."
    _NGINX_BIND_IP_CACHED="${_ip}"
    printf '%s' "${_NGINX_BIND_IP_CACHED}"
}


# icewarp_tool — absolute path to tool.sh, empty (rc 1) when not installed.
icewarp_tool() {
    local _root="${IW_ROOT:-/opt/icewarp}"
    if [[ -x "${_root}/tool.sh" ]]; then
        printf '%s' "${_root}/tool.sh"
        return 0
    fi
    if command -v tool.sh >/dev/null 2>&1; then
        command -v tool.sh
        return 0
    fi
    return 1
}

# iw_run_tool <tool> <args...> — run tool.sh with a timeout, stdout+stderr.
iw_run_tool() {
    local _tool="$1"
    shift
    if command -v timeout >/dev/null 2>&1; then
        timeout 15 "${_tool}" "$@" 2>&1
    else
        "${_tool}" "$@" 2>&1
    fi
}

# iw_tool_get <tool> <property> — current value, rc 1 when this build does not
# know the property (tool.sh prints "Property <name> not found").
iw_tool_get() {
    local _tool="$1" _key="$2" _out=""

    _out="$(iw_run_tool "${_tool}" get system "${_key}")"
    [[ -n "${_out}" ]] || return 1
    printf '%s' "${_out}" | grep -qi 'not found' && return 1

    _out="${_out%%$'\n'*}"            # first line only
    _out="${_out#*${_key}:}"          # tool.sh prefixes "<key>: "
    _out="${_out#*${_key}=}"
    _out="${_out//[[:space:]]/}"
    [[ "${_out}" =~ ^[0-9]+$ ]] || return 1
    printf '%s' "${_out}"
}

# iw_tool_set_verified <tool> <property> <value> — write a property and confirm
# it by reading it back. Deletion-proof: a silent "save problem" is a failure.
iw_tool_set_verified() {
    local _tool="$1" _key="$2" _want="$3" _out="" _now=""

    _out="$(iw_run_tool "${_tool}" set system "${_key}" "${_want}")"
    printf '%s\n' "${_out}" | grep -qiE 'not found|save problem|failed|error' && return 1

    _now="$(iw_tool_get "${_tool}" "${_key}")" || return 1
    (( 10#${_now} == 10#${_want} ))
}

# iw_pick_prop <tool> <http|https> — print the property name this build really
# has, preferring the one whose current value is a known listener port (80/8080
# for HTTP, 443/8443 for HTTPS). That value check is what stops us from grabbing
# a look-alike key such as the second port (32000/32001).
iw_pick_prop() {
    local _tool="$1" _kind="$2" _name="" _val="" _lname="" _fallback=""
    local _sane_a="80" _sane_b="8080"
    local -a _list=()

    if [[ "${_kind}" == "https" ]]; then
        _sane_a="443"
        _sane_b="8443"
        _list=(c_config_services_control_sslport c_system_services_control_sslport
               c_config_services_control_https_port c_config_services_http_sslport
               c_config_services_https_port c_system_services_https_port
               c_server_https_port C_Server_HTTPS_Port c_server_port_https)
    else
        _list=(c_config_services_control_port c_system_services_control_port
               c_config_services_http_port c_system_services_http_port
               c_config_services_web_port c_server_http_port
               C_Server_HTTP_Port c_server_port_http)
    fi

    for _name in "${IW_HARVESTED[@]}" "${_list[@]}"; do
        [[ -n "${_name}" ]] || continue
        _lname="${_name,,}"
        case "${_lname}" in
            *altport*|*port2*|*second*) continue ;;
        esac
        if [[ "${_kind}" == "https" ]]; then
            [[ "${_lname}" == *https* || "${_lname}" == *ssl* ]] || continue
        else
            [[ "${_lname}" == *https* || "${_lname}" == *ssl* ]] && continue
        fi

        _val="$(iw_tool_get "${_tool}" "${_name}")" || continue
        if [[ "${_val}" == "${_sane_a}" || "${_val}" == "${_sane_b}" ]]; then
            printf '%s' "${_name}"
            return 0
        fi
        [[ -z "${_fallback}" ]] && _fallback="${_name}"
    done

    [[ -n "${_fallback}" ]] || return 1
    printf '%s' "${_fallback}"
}

# iw_find_port_props <tool> — sets IW_HTTP_PROP / IW_HTTPS_PROP.
# Harvests candidate names from the full "display system" dump first (this is
# the "find the correct name dynamically" step), then falls back to the
# documented and legacy naming schemes.
iw_find_port_props() {
    local _tool="$1" _dump="" _line="" _name=""

    IW_HTTP_PROP=""
    IW_HTTPS_PROP=""
    IW_HARVESTED=()

    _dump="$(iw_run_tool "${_tool}" display system)"
    if [[ -n "${_dump}" ]]; then
        while IFS= read -r _line; do
            _name="${_line%%[:=]*}"
            _name="${_name//[[:space:]]/}"
            [[ -n "${_name}" ]] && IW_HARVESTED+=("${_name}")
        done < <(printf '%s\n' "${_dump}" | grep -i 'port' | grep -iE 'http|control|web' | grep -E '[:=]')
    fi

    IW_HTTP_PROP="$(iw_pick_prop "${_tool}" http)"
    IW_HTTPS_PROP="$(iw_pick_prop "${_tool}" https)"
}

# icewarp_ensure_running <init> — last-resort guard: if no IceWarp listener is
# visible, start the server so the TUI never returns with the mail server down.
icewarp_ensure_running() {
    local _init="$1" _dump="" _p=""

    _dump="$(port_snapshot)"
    for _p in 25 143 993 110 995 32000 32001 8080 8443; do
        if port_is_listening "${_p}" "${_dump}"; then
            return 0
        fi
    done
    add_output_line "[WARN] No IceWarp listener detected - starting IceWarp again."
    stream_cmd --keep 0 "${_init}" --start
    return 0
}
# ---------------------------------------------------------------------------
# _iw_get_raw <tool> <property> — the property's value as a string.
# `iw_tool_get` only accepts digits (built for ports); addresses and
# "<All Available>" need their own reader. rc 1 = this build does not know it.
# ---------------------------------------------------------------------------
_iw_get_raw() {
    local _tool="$1" _key="$2" _out=""
    _out="$(iw_run_tool "${_tool}" get system "${_key}")"
    [[ -n "${_out}" ]] || return 1
    printf '%s' "${_out}" | grep -qi 'not found' && return 1
    _out="${_out%%$'\n'*}"
    _out="${_out#*${_key}:}"
    _out="${_out#*${_key}=}"
    _out="${_out#"${_out%%[![:space:]]*}"}"
    _out="${_out%"${_out##*[![:space:]]}"}"
    printf '%s' "${_out}"
}

# ---------------------------------------------------------------------------
# IceWarp's Web ports — 8080/8443 on every address, and why.
#
# Three arrangements have been tried on live servers. Two are dead, and it is
# worth recording exactly why so nobody tries them a fourth time:
#
#   1. "webserver.dat" <IP>127.0.0.1</IP> (+ <IPNOT>1</IPNOT>) - ignored. The
#      console's own pair was written and IceWarp still bound 0.0.0.0.
#   2. The global C_System_Services_BindIPAddress=127.0.0.1 - honoured, but it
#      applies to EVERY service, so SMTP/IMAP/POP3 moved to loopback and mail
#      went dark. servicebind.dat was meant to be the per-service override; this
#      build ignores it for mail, with lowercase and with the console's
#      capitalised names alike.
#
# What is left is the standard Linux arrangement, and it needs no IceWarp
# cooperation at all:
#
#   IceWarp  ->  0.0.0.0:8080 and 0.0.0.0:8443   (Web, every address)
#   Nginx    ->  <primary>:80 and <primary>:443  (public, TLS + WAF)
#   Firewall ->  rejects 8080 and 8443 from outside; loopback is untouched
#   Mail     ->  0.0.0.0:25/143/993, because the global bind stays EMPTY
#
# The cost is honest and stays visible: with the Web service on 8443, IceWarp
# builds absolute URLs from that port unless the console's SmartDiscover public
# URLs say otherwise. _url_port_check reports that once Nginx is up, and the run
# prints the console path that fixes it.
# ---------------------------------------------------------------------------

# _pids_of <comm> — PIDs of a process by exact name, space-separated.
# Used to prove that a "restart control" did not take mail down with it.
_pids_of() {
    local _n="$1"
    if command -v pgrep >/dev/null 2>&1; then
        pgrep -x "$_n" 2>/dev/null | sort -n | tr '\n' ' '
    else
        ps -eo comm=,pid= 2>/dev/null | awk -v n="$_n" '$1 == n { print $2 }' | sort -n | tr '\n' ' '
    fi
}

# _icewarp_restart_web <init> — restart ONLY the control (Web/Admin) service.
#
# Changing Control_Port/SSLPort concerns the control module alone. The suite
# restart (--stop / --start) also drops SMTP, POP3 and IMAP for a minute, which
# is mail downtime nobody asked for on a production relay — and the previous
# implementation did exactly that on every port change.
#
# The targeted restart is tried first and then PROVEN: the Web ports must come
# back and the mail PIDs must be unchanged. If this build does not support the
# targeted form, the full restart is used and reported, so the log never claims
# a control-only restart that did not happen.
_icewarp_restart_web() {
    local _init="$1" _i=0 _ok=0 _before="" _after="" _dump=""
    local _hp="${IW_HTTP_PORT}" _sp="${IW_HTTPS_PORT}"

    _before="$(_pids_of smtp)$(_pids_of pop3)"

    add_output_line "[INFO] Restarting only the control service (Web/Admin)..."
    stream_cmd --keep 0 "$_init" --restart control

    for _i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
        sleep 1
        _dump="$(port_snapshot)"
        _ok=0
        _port_wildcard_bound "$_hp" "$_dump" && \
            _port_wildcard_bound "$_sp" "$_dump" && _ok=1
        (( _ok == 1 )) && break
    done

    if (( _ok == 1 )); then
        _after="$(_pids_of smtp)$(_pids_of pop3)"
        if [[ "$_before" == "$_after" ]]; then
            add_output_line "[OK] Web service restarted on its own - SMTP and POP3 kept running."
        else
            add_output_line "[WARN] Mail processes changed during the restart."
            add_output_line "[WARN] A targeted restart should not touch them - check the suite."
        fi
        return 0
    fi

    # This build does not support "--restart control": it exited without
    # rebinding. Fall back, and say so rather than pretending.
    add_output_line "[WARN] This build did not honour a control-only restart."
    add_output_line "[INFO] Falling back to a full IceWarp restart..."
    stream_cmd --keep 0 "$_init" --stop
    sleep 2
    stream_cmd --keep 0 "$_init" --start
    return 0
}
# _icewarp_move_web_ports — Web service on 0.0.0.0:8080 and 0.0.0.0:8443.
#
# The global bind is CLEARED here, never set to an address: empty is exactly the
# state that keeps mail on 0.0.0.0 and lets the Web service listen everywhere.
#
# rc 0 = done, 2 = declined (nothing touched), 1 = failed.
# IceWarp is running on every return path.
_icewarp_move_web_ports() {
    local _tool="" _init="" _rc=0 _i=0 _ok_http=0 _ok_https=0 _dump="" _line=""
    local _g_now="" _http_now="" _https_now="" _orig_http="" _orig_https="" _changed=0 _mail_ok=1
    local _target_http="8080" _target_https="8443"
    local _root="${IW_ROOT:-/opt/icewarp}"

    LOG_BUFFER=()
    add_output_line "[INFO] === IceWarp Web -> ${_target_http}/${_target_https} on all addresses ==="
    add_output_line ""

    if ! _tool="$(icewarp_tool)"; then
        add_output_line "[FAIL] tool.sh not found (${_root}/tool.sh and not on PATH)."
        show_pane "Failed"
        return 1
    fi
    _init="${_root}/icewarpd.sh"

    iw_find_port_props "${_tool}"
    [[ -n "${IW_HTTP_PROP}" ]]  || IW_HTTP_PROP="C_System_Services_Control_Port"
    [[ -n "${IW_HTTPS_PROP}" ]] || IW_HTTPS_PROP="C_System_Services_Control_SSLPort"
    _http_now="$(iw_tool_get "${_tool}" "${IW_HTTP_PROP}")"   || _http_now=""
    _https_now="$(iw_tool_get "${_tool}" "${IW_HTTPS_PROP}")" || _https_now=""
    _orig_http="${_http_now}"
    _orig_https="${_https_now}"
    _g_now="$(_iw_get_raw "${_tool}" "C_System_Services_BindIPAddress")" || _g_now=""

    add_output_line "[INFO] ${IW_HTTP_PROP}  = ${_http_now:-?}"
    add_output_line "[INFO] ${IW_HTTPS_PROP} = ${_https_now:-?}"
    add_output_line "[INFO] C_System_Services_BindIPAddress = ${_g_now:-<empty>}"
    add_output_line ""

    if ! tui_confirm "Move IceWarp Web to ${_target_http}/${_target_https} (stop/start, ~1-2 min)?"; then
        add_output_line "[INFO] Cancelled - IceWarp was not touched."
        show_pane
        return 2
    fi

    # ---- 1. the global bind must be EMPTY ----------------------------------
    # Empty (or 0.0.0.0) means "all addresses" for every service. Anything
    # specific would drag mail to that address - that is how 25/143/993 ended up
    # on loopback once already.
    if [[ -n "${_g_now}" && "${_g_now}" != "0.0.0.0" ]]; then
        add_output_line "[INFO] Clearing C_System_Services_BindIPAddress (was '${_g_now}')"
        iw_run_tool "${_tool}" set system "C_System_Services_BindIPAddress" "" >/dev/null 2>&1
        _g_now="$(_iw_get_raw "${_tool}" "C_System_Services_BindIPAddress")" || _g_now=""
        if [[ -n "${_g_now}" && "${_g_now}" != "0.0.0.0" ]]; then
            add_output_line "[INFO] Empty value refused - writing 0.0.0.0 instead."
            iw_run_tool "${_tool}" set system "C_System_Services_BindIPAddress" "0.0.0.0" >/dev/null 2>&1
            _g_now="$(_iw_get_raw "${_tool}" "C_System_Services_BindIPAddress")" || _g_now=""
        fi
        if [[ -n "${_g_now}" && "${_g_now}" != "0.0.0.0" ]]; then
            add_output_line "[FAIL] The global bind is still '${_g_now}' - mail would stay there."
            add_output_line "[INFO] Nothing was restarted. Clear it by hand and retry:"
            add_output_line "       tool.sh set system C_System_Services_BindIPAddress \"\""
            show_pane "Failed"
            return 1
        fi
        add_output_line "[OK] Global bind cleared - every service listens on all addresses."
    else
        add_output_line "[OK] Global bind is already empty - every service will listen"
        add_output_line "     on all addresses, so mail stays reachable."
    fi

    # ---- 2. the ports ------------------------------------------------------
    add_output_line "[INFO] Setting ${IW_HTTP_PROP} = ${_target_http}"
    iw_tool_set_verified "${_tool}" "${IW_HTTP_PROP}" "${_target_http}" || _rc=1
    add_output_line "[INFO] Setting ${IW_HTTPS_PROP} = ${_target_https}"
    iw_tool_set_verified "${_tool}" "${IW_HTTPS_PROP}" "${_target_https}" || _rc=1
    if (( _rc != 0 )); then
        add_output_line "[FAIL] A port write was rejected - IceWarp keeps its old ports."
        add_output_line "[INFO] Nothing was restarted."
        show_pane "Failed"
        return 1
    fi
    _http_now="$(iw_tool_get "${_tool}" "${IW_HTTP_PROP}")"   || _http_now=""
    _https_now="$(iw_tool_get "${_tool}" "${IW_HTTPS_PROP}")" || _https_now=""
    add_output_line "[OK] ${IW_HTTP_PROP} = ${_http_now} (verified)"
    add_output_line "[OK] ${IW_HTTPS_PROP} = ${_https_now} (verified)"

    # ---- 3. persist the ports NOW, before anything can fail later ----------
    # configure_nginx reads the live values first and this file second, but a
    # stale file must never be the only record of what was decided here.
    mkdir -p "$(dirname "${IW_WEB_PORT_FILE}")" 2>/dev/null
    printf '%s\n%s\n' "${_http_now}" "${_https_now}" > "${IW_WEB_PORT_FILE}" 2>/dev/null
    IW_HTTP_PORT="${_http_now}"
    IW_HTTPS_PORT="${_https_now}"

    # ---- 4. restart only when the ports actually changed -------------------
    if [[ "${_http_now}" != "${_orig_http}" || "${_https_now}" != "${_orig_https}" ]]; then
        _changed=1
    fi
    if (( _changed == 1 )); then
        if [[ -x "${_init}" ]]; then
            # Control only: mail must not be interrupted by a Web port change.
            _icewarp_restart_web "${_init}"
        else
            add_output_line "[WARN] ${_init} not found - the ports apply on the next restart."
        fi
    else
        add_output_line "[OK] Ports were already ${_target_http}/${_target_https} - no restart."
    fi

    # ---- 5. verify: the Web service is wildcard on both ports --------------
    for _i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
        sleep 1
        _dump="$(port_snapshot)"
        _ok_http=0
        _ok_https=0
        _port_wildcard_bound "${IW_HTTP_PORT}"  "${_dump}" && _ok_http=1
        _port_wildcard_bound "${IW_HTTPS_PORT}" "${_dump}" && _ok_https=1
        (( _ok_http == 1 && _ok_https == 1 )) && break
    done
    _dump="$(port_snapshot)"

    if (( _ok_http == 0 || _ok_https == 0 )); then
        add_output_line ""
        add_output_line "[FAIL] IceWarp is not listening on 0.0.0.0:${IW_HTTP_PORT} and"
        add_output_line "[FAIL] 0.0.0.0:${IW_HTTPS_PORT}."
        add_output_line "[INFO] Where the Web service actually listens:"
        while IFS= read -r _line; do
            [[ -n "${_line}" ]] && add_output_line "       ${_line}"
        done < <(printf '%s\n' "${_dump}" | grep -i 'control')
        add_output_line "[INFO] Check: ss -lntp | grep -E ':${IW_HTTP_PORT}|:${IW_HTTPS_PORT}'"
        show_pane "Check manually"
        return 1
    fi
    add_output_line "[OK] IceWarp Web is on 0.0.0.0:${IW_HTTP_PORT} and 0.0.0.0:${IW_HTTPS_PORT}."

    # ---- 6. mail, as a regression check ------------------------------------
    # The global bind being empty is what keeps mail reachable; this proves it
    # rather than assuming it.
    for _line in 25 143 993; do
        _port_v4_wildcard_bound "${_line}" "${_dump}" || _mail_ok=0
    done
    if (( _mail_ok == 1 )); then
        add_output_line "[OK] Mail is on all addresses (0.0.0.0:25/143/993)."
    else
        add_output_line "[WARN] Mail is not wildcard-bound - check it before leaving:"
        add_output_line "       ss -lntp | grep -E ':(25|143|993) '"
        add_output_line "       tool.sh set system C_System_Services_BindIPAddress \"\""
    fi

    return 0
}

# _iptables_bin / _iptables_save_bin — absolute path to the tool, or nothing.
#
# Two reasons this is not just "command -v":
#  1. on RHEL/Rocky 9 the binaries live in /usr/sbin, which is NOT always on
#     PATH for a script started from a minimal or non-login shell - the first
#     live run installed the package fine and then failed "still missing";
#  2. iptables-services ships ONLY the systemd unit. The binary is in
#     iptables-nft (which Provides: iptables), so installing the service alone
#     can never make the command appear.
_iptables_bin() {
    local _c=""
    _c="$(command -v iptables 2>/dev/null)" && [[ -n "$_c" ]] && { printf '%s' "$_c"; return 0; }
    for _c in /usr/sbin/iptables /sbin/iptables /usr/bin/iptables; do
        [[ -x "$_c" ]] && { printf '%s' "$_c"; return 0; }
    done
    return 1
}

_iptables_save_bin() {
    local _c=""
    _c="$(command -v iptables-save 2>/dev/null)" && [[ -n "$_c" ]] && { printf '%s' "$_c"; return 0; }
    for _c in /usr/sbin/iptables-save /sbin/iptables-save /usr/bin/iptables-save; do
        [[ -x "$_c" ]] && { printf '%s' "$_c"; return 0; }
    done
    return 1
}

# ---------------------------------------------------------------------------
# _pkg_ensure_iptables — make sure the iptables binary exists. rc 0 = usable.
#
# These servers are minimal Rocky 9 installs where iptables is NOT present
# (`bash: iptables: command not found`). Treating that as a warning is how
# IceWarp's admin and webmail ports stayed open to the internet on icemail3 -
# worse than any menu failing, because nothing else is watching those ports.
#
# iptables-services is installed with it because that package owns
# /usr/lib/systemd/system/iptables.service, which is what makes the rules
# survive a reboot. Both names are explicit (SEC_FIREWALL_PKGS), weak deps are
# off, stdin is /dev/null and the transaction is wrapped in a timeout - all of
# that comes from _dnf_install_pkgs, not from a second copy here.
# ---------------------------------------------------------------------------
# _ipt_persist_path — where iptables-save output belongs on this distribution.
# Prints nothing when there is no known location, which the caller reports as
# LOST ON REBOOT rather than writing the rules somewhere nothing reads.
_ipt_persist_path() {
    if [[ -d "/etc/sysconfig" ]]; then
        printf '/etc/sysconfig/iptables'
    elif [[ -d "/etc/iptables" ]]; then
        printf '/etc/iptables/rules.v4'
    fi
}

_pkg_ensure_iptables() {
    local _log="" _rc=0 _have_keys=0 _pkgset=""
    local -a _args=()

    _iptables_bin >/dev/null 2>&1 && return 0

    TMP_DIR="${TMP_DIR:-${AGENT_DIR}/tmp}"
    mkdir -p "${TMP_DIR}" 2>/dev/null
    _log="${TMP_DIR}/dnf-firewall.log"

    if ! command -v dnf >/dev/null 2>&1; then
        add_output_line "[FAIL] iptables is not installed and dnf is unavailable."
        add_output_line "[INFO] Install it by hand, then re-run this step:"
        add_output_line "       dnf install -y ${SEC_FIREWALL_PKGS[*]}"
        return 1
    fi

    add_output_line "[INFO] iptables is not installed. Installing ${SEC_FIREWALL_PKGS[*]}..."
    show_pane "Installing iptables..."
    : > "${_log}" 2>/dev/null

    # Same signature decision as the build-tool install: settled from the
    # keyring before the transaction, never guessed from the log afterwards.
    if _dnf_repo_keys_import >/dev/null 2>&1 || _dnf_repo_keys_present >/dev/null 2>&1; then
        _have_keys=1
    else
        _args+=(--nogpgcheck)
        add_output_line "[WARN] No usable repository signing key was found."
        add_output_line "[WARN] RPM signatures will NOT be verified for this transaction."
    fi

    _dnf_install_pkgs "${_log}" "${_args[@]}" "${SEC_FIREWALL_PKGS[@]}"
    _rc=$?

    if (( _rc == 124 )); then
        add_output_line "[FAIL] dnf install timed out after ${DNF_TIMEOUT}s."
        _dnf_log_tail "${_log}" 10
        return 1
    fi

    # Verify, never assume: dnf exits 0 for a transaction that installed only
    # iptables-services, which carries no binary at all. That is a real failure
    # the first live run hit, so the check is the tool itself, not the RPM.
    if ! _iptables_bin >/dev/null 2>&1; then
        # One retry with the older package name: some builds provide the binary
        # from "iptables" rather than "iptables-nft".
        add_output_line "[WARN] iptables is still missing after ${SEC_FIREWALL_PKGS[*]}."
        add_output_line "[INFO] Retrying with ${SEC_FIREWALL_PKGS_ALT[*]}..."
        _dnf_install_pkgs "${_log}" "${_args[@]}" "${SEC_FIREWALL_PKGS_ALT[@]}"
    fi

    if ! _iptables_bin >/dev/null 2>&1; then
        add_output_line "[FAIL] iptables is still missing after the install."
        add_output_line "[INFO] /usr/sbin is checked explicitly, so this is not a PATH issue."
        _dnf_log_tail "${_log}" 15
        add_output_line "[INFO] Install it by hand, then re-run this step:"
        add_output_line "       dnf install -y iptables-nft iptables-services"
        return 1
    fi
    (( _have_keys == 1 )) || true
    add_output_line "[OK] iptables installed: $(_iptables_bin)"
    return 0
}

# _fw_close_internal_web <port> [port...] — keep 8080/8443 off the public
# interface with iptables.
#
# These servers are minimal Rocky 9: no firewalld, no iptables, nothing. This
# step therefore owns the whole job and assumes nothing is installed:
#
#   1. install iptables-services (it Provides/Requires iptables, and it is the
#      package that owns the systemd unit);
#   2. append the two DROP rules, guarded so a re-run cannot duplicate them;
#   3. save with iptables-save to /etc/sysconfig/iptables;
#   4. systemctl enable --now iptables, but only after a successful save --
#      "--now" runs iptables-restore, so doing it after a failed save would
#      reload an older file and wipe the rules that were just added;
#   5. verify with the command an operator would type.
#
# CSF is deliberately NOT considered here. It is installed later from menu 13,
# and CSF builds its ruleset from the live iptables configuration, so these
# rules are picked up then rather than fought with now.
#
# rc 0 = closed and verified, 1 = could not close -> the caller must abort.
_fw_close_internal_web() {
    local _p="" _rc=0 _ipt="" _tool="" _persist="" _policy="" _saved=0 _list=""

    # ---- 1. iptables must exist; install it on a minimal image ------------
    if ! _iptables_bin >/dev/null 2>&1; then
        if ! _pkg_ensure_iptables; then
            add_output_line ""
            add_output_line "[FAIL] Firewall rules failed to apply. IceWarp is exposed."
            add_output_line "[FAIL] 8080/8443 are reachable from the network without"
            add_output_line "[FAIL] Nginx or ModSecurity in front of them."
            add_output_line "[INFO] Install by hand, then re-run this item:"
            add_output_line "       dnf install -y iptables-services"
            return 1
        fi
    fi
    _ipt="$(_iptables_bin)"

    # ---- 2. can the chain be read? ----------------------------------------
    if ! "$_ipt" -S INPUT >/dev/null 2>&1; then
        add_output_line "[FAIL] Cannot read the iptables INPUT chain."
        add_output_line "[INFO] Refusing to add a rule to a firewall it cannot inspect."
        return 1
    fi
    _policy="$("$_ipt" -S INPUT 2>/dev/null | awk '/^-P INPUT /{print $3}')"

    # ---- 3. already closed by policy? -------------------------------------
    # A DROP/REJECT policy covers the ports already, so no rule is needed. This
    # is also what a CSF-managed chain looks like, which is why menu 8 stays
    # harmless after menu 13 has run.
    if [[ "$_policy" == "DROP" || "$_policy" == "REJECT" ]]; then
        for _p in "$@"; do
            add_output_line "[OK] ${_p}/tcp is already closed: INPUT policy is ${_policy}."
        done
        return 0
    fi

    # ---- 4. prove the syntax on a scratch chain ---------------------------
    # A broken rule appended to INPUT protects nothing, or drops everything.
    "$_ipt" -N AGENT_FW_PROBE 2>/dev/null
    if "$_ipt" -A AGENT_FW_PROBE -p tcp --dport 8443 ! -i lo -j DROP 2>/dev/null; then
        "$_ipt" -F AGENT_FW_PROBE 2>/dev/null
        "$_ipt" -X AGENT_FW_PROBE 2>/dev/null
    else
        "$_ipt" -X AGENT_FW_PROBE 2>/dev/null
        add_output_line "[FAIL] iptables rejects the rule syntax on this host."
        add_output_line "[INFO] Close 8080/8443 with the server firewall:"
        add_output_line "       iptables -A INPUT -p tcp --dport 8080 ! -i lo -j DROP"
        add_output_line "       iptables -A INPUT -p tcp --dport 8443 ! -i lo -j DROP"
        return 1
    fi

    # ---- 5. append, once per port ------------------------------------------
    # "! -i lo" is the whole point: Nginx connects to 127.0.0.1:8443 over
    # loopback, which this rule never matches, so the proxy keeps working while
    # the outside world is refused. -C first, so a re-run cannot stack copies.
    for _p in "$@"; do
        if "$_ipt" -C INPUT -p tcp --dport "${_p}" ! -i lo -j DROP 2>/dev/null; then
            add_output_line "[OK] ${_p}/tcp is already dropped from outside."
            continue
        fi
        if "$_ipt" -A INPUT -p tcp --dport "${_p}" ! -i lo -j DROP 2>/dev/null; then
            add_output_line "[OK] ${_p}/tcp dropped from outside (loopback still allowed)."
        else
            add_output_line "[FAIL] Could not add the DROP rule for ${_p}/tcp."
        fi
    done

    # ---- 6. verify with the exact command an operator would run -----------
    _list="$("$_ipt" -L INPUT -v -n 2>/dev/null)"
    for _p in "$@"; do
        printf '%s\n' "${_list}" | grep -qE "dpt:${_p}\\b" || _rc=1
    done
    if (( _rc != 0 )); then
        add_output_line "[FAIL] Rules missing."
        add_output_line "[FAIL] Firewall rules failed to apply. IceWarp is exposed."
        add_output_line "[INFO] Check by hand:"
        add_output_line "       iptables -L INPUT -v -n | grep -E 'dpt:(8080|8443)'"
        return 1
    fi
    add_output_line "[OK] Firewall rules verified."

    # ---- 7. persist -------------------------------------------------------
    _persist="$(_ipt_persist_path)"
    _tool="$(_iptables_save_bin)"
    if [[ -z "$_persist" || -z "$_tool" ]]; then
        add_output_line "[WARN] No usable save path - rules last until the next reboot."
        add_output_line "[INFO] Install iptables-services, which provides both the"
        add_output_line "[INFO] binary and the unit that reloads the saved file."
        return 0
    fi
    # After a reboot this file IS the firewall, so never overwrite it blind.
    [[ -f "$_persist" ]] && cp -f "$_persist" "$_persist.agent-bak" 2>/dev/null
    if "$_tool" > "$_persist.agent-tmp" 2>/dev/null \
       && mv -f "$_persist.agent-tmp" "$_persist" 2>/dev/null; then
        _saved=1
        add_output_line "[OK] iptables rules applied and saved."
    else
        rm -f "$_persist.agent-tmp" 2>/dev/null
        add_output_line "[WARN] Could not save to ${_persist} - rules last until reboot."
        add_output_line "[INFO] Save them by hand: iptables-save > ${_persist}"
        return 0
    fi

    # ---- 8. load the saved file at boot -----------------------------------
    if (( _saved == 1 )) && command -v systemctl >/dev/null 2>&1; then
        if systemctl is-enabled iptables >/dev/null 2>&1 \
           && systemctl is-active iptables >/dev/null 2>&1; then
            add_output_line "[OK] iptables.service is enabled and running."
        elif systemctl enable --now iptables >/dev/null 2>&1; then
            add_output_line "[OK] iptables.service enabled and started - rules persist."
        else
            add_output_line "[WARN] iptables.service could not be enabled."
            add_output_line "[WARN] The saved rules will NOT be reapplied on reboot."
            add_output_line "[INFO] systemctl enable --now iptables"
        fi
    fi
    return 0
}

# _url_port_check — does IceWarp still put its internal port in absolute URLs?
#
# With the Web service on 8443 IceWarp builds absolute URLs from that port; the
# browser then goes cross-origin to :8443 and the login fails exactly as it did
# before this proxy existed. The console's SmartDiscover "Public URL" fields are
# the only thing that changes it, and they are operator settings.
#
# This never fails the run: the proxy is correct either way, and this is advice.
_url_port_check() {
    local _port="${IW_HTTPS_PORT}" _body="" _hits="" _line=""

    command -v curl >/dev/null 2>&1 || return 0

    # Ask the question the BROWSER asks: through Nginx, with the webmail
    # hostname. Curling IceWarp directly on loopback sends
    # "Host: 127.0.0.1:8443" and IceWarp then echoes that host back in its own
    # absolute URLs - which is a property of the probe, not of the deployment.
    # That mistake produced a scary :8443 warning on a working server.
    local _host="" _scheme="https" _target=""
    _host="$(webmail_domain_get 2>/dev/null)" || _host=""
    if command -v nginx_bind_ip >/dev/null 2>&1; then
        _target="$(nginx_bind_ip 2>/dev/null)" || _target=""
    fi
    [[ -n "${_target}" && "${_target}" != "0.0.0.0" ]] || _target="127.0.0.1"

    if [[ -n "${_host}" && "${_target}" != "127.0.0.1" ]]; then
        _body="$(curl -sk --max-time 5 --resolve "${_host}:443:${_target}" "https://${_host}/webmail/" 2>/dev/null)" || _body=""
    fi
    if [[ -z "${_body}" ]]; then
        # No hostname knowledge yet, or the proxied call failed: fall back to
        # the direct hop, and label the result accordingly.
        _body="$(curl -sk --max-time 5 "https://127.0.0.1:${_port}/webmail/" 2>/dev/null)" || _body=""
        _host=""
    fi
    if [[ -z "${_body}" ]]; then
        add_output_line "[INFO] Could not read IceWarp's login page - URL port unchecked."
        return 0
    fi

    _hits="$(printf '%s' "${_body}" | grep -oE "https?://[^\"'<> ]*:${_port}" 2>/dev/null | head -n 3)"

    if [[ -n "${_hits}" ]]; then
        add_output_line ""
        if [[ -n "${_host}" ]]; then
            add_output_line "[WARN] IceWarp writes :${_port} into its absolute URLs when"
            add_output_line "[WARN] reached as ${_host} through the proxy:"
        else
            add_output_line "[WARN] IceWarp writes :${_port} into its absolute URLs. This was"
            add_output_line "[WARN] measured on the DIRECT loopback hop, where the Host header"
            add_output_line "[WARN] carries :${_port} - so it may be an artefact of the probe."
        fi
        while IFS= read -r _line; do
            [[ -n "${_line}" ]] && add_output_line "       ${_line}"
        done < <(printf '%s\n' "${_hits}")
        add_output_line "[WARN] The browser will follow those cross-origin, which is the"
        add_output_line "[WARN] CORS failure this proxy exists to prevent."
        add_output_line "[INFO] Fix it in the console - the agent cannot:"
        add_output_line "[INFO]   Domains & Accounts -> <domain> -> SmartDiscover"
        add_output_line "[INFO]   Public URL = https://<webmail-host>/webmail/   (no port)"
        add_output_line "[INFO]   ...and the same for the other public URL fields."
    else
        add_output_line "[OK] IceWarp's login page carries no :${_port} in its URLs."
    fi
    return 0
}
# ---------------------------------------------------------------------------
# action_web_ports — proxy-first: IceWarp on 127.0.0.1:80 and :443, Nginx on the
# primary address. The order is the whole trick, and it is fixed here:
#   1. every wildcard port-80 listener is removed from Nginx's configuration,
#   2. Nginx is stopped, so 0.0.0.0:80 and the primary address on 80/443 are
#      actually released (a reload cannot relabel a bound wildcard socket),
#   3. IceWarp is rebound (servicebind.dat, ports 80/443, global bind on
#      loopback) and restarted - it needs 127.0.0.1:80 to be free or control
#      aborts and takes
#      443 with it,
#   4. the vhost + stream block are written and Nginx is started again,
#   5. all five listeners are verified strictly, with ss -lntp on failure.
# ---------------------------------------------------------------------------
# ---------------------------------------------------------------------------
# proxy_first_apply - the rewire itself, with no menu in front of it.
# Split out of action_web_ports so the pre-flight and the post-update guard
# reuse the SAME order, which is the whole trick:
#   1. wildcard port-80 listeners removed from Nginx config,
#   2. Nginx stopped so the primary address on 80/443 is really released,
#   3. IceWarp Web ports -> 8080/8443 and the global bind cleared,
#   4. IceWarp restarted only when the ports changed,
#   5. iptables drops 8080/8443 from outside,
#   6. vhost + stream block written and Nginx started,
#   7. all five listeners verified strictly, ss -lntp on failure.
# ---------------------------------------------------------------------------
proxy_first_apply() {
    local k="" _i=0 _dump="" _ip="" _rc=0 _line="" _ng_was=0 _fw_rc=0

    LOG_BUFFER=()
    add_output_line "[INFO] Configure Proxy-First Mode"
    add_output_line ""
    add_output_line "IceWarp keeps 0.0.0.0 and moves its Web service to 8080/8443,"
    add_output_line "which frees 80/443 for Nginx. The firewall then keeps 8080/8443"
    add_output_line "unreachable from outside, and Nginx proxies over loopback."
    add_output_line ""
    add_output_line "[WARN] This will briefly take Webmail and WebAdmin offline for"
    add_output_line "[WARN] 1-2 minutes while IceWarp and Nginx restart."
    add_output_line ""
    add_output_line "1) Apply proxy-first mode (IceWarp loopback + Nginx private IP)"
    add_output_line "2) Cancel"
    add_output_line ""
    add_output_line "Press 1-2 (Esc cancels)."
    show_pane "Choose 1-2"

    k="$(read_one_key 60)"

    case "${k}" in
        1) ;;
        *)
            add_output_line ""
            add_output_line "[INFO] Cancelled - no change."
            show_pane
            return 0
            ;;
    esac

    add_output_line ""

    # ---- 0. preflight: never move IceWarp off 80/443 without Nginx ----------
    # Moving IceWarp to 8080/8443 and closing those ports in iptables before
    # Nginx is installed leaves Webmail/WebAdmin unreachable.
    if ! command -v nginx >/dev/null 2>&1; then
        add_output_line "[FAIL] Nginx is not installed - refusing to move IceWarp off ports 80/443."
        add_output_line "[INFO] Install the stack first: 10) Install ModSecurity -> 11) Configure ModSecurity -> 12) Install Nginx."
        add_output_line "[INFO] Then re-run 9) Proxy-First Mode. Nothing was changed."
        SVC_LAST=-100
        show_pane "Nginx not installed"
        return 1
    fi

    # ---- 1. free port 80 in the configuration -------------------------------
    _ip="$(nginx_bind_ip)"
    if [[ -z "${_ip}" || "${_ip}" == "0.0.0.0" ]]; then
        add_output_line "[FAIL] Nginx has no specific address to bind."
        add_output_line "[INFO] A wildcard listener would take 127.0.0.1:80 from"
        add_output_line "[INFO] IceWarp and kill its control process."
        add_output_line "[INFO] Set NGINX_LISTEN_IP to the server's address and retry."
        SVC_LAST=-100
        show_pane "No bind address"
        return 1
    fi
    if ! _nginx_sanitize_port80 "${_ip}"; then
        add_output_line ""
        add_output_line "[FAIL] Port 80 cannot be freed - nothing was restarted."
        SVC_LAST=-100
        show_pane "Failed"
        return 1
    fi

    # ---- 2. release the sockets --------------------------------------------
    add_output_line ""
    if nginx_running; then
        _ng_was=1
        add_output_line "[INFO] Stopping Nginx to release 80 and 443..."
        stream_cmd --keep 0 nginx -s stop
        for _i in 1 2 3 4 5 6 7 8 9 10; do
            sleep 1
            _dump="$(port_snapshot)"
            if ! _port_on_addr "${_ip}" 80 "${_dump}" \
               && ! _port_on_addr "${_ip}" 443 "${_dump}"; then
                break
            fi
        done
        add_output_line "[OK] Nginx released 80 and 443."
    else
        add_output_line "[INFO] Nginx is not running - nothing to release."
    fi

    # ---- 3. IceWarp: ports 8080/8443 on all addresses ------------------------
    _rc=0
    _icewarp_move_web_ports || _rc=$?
    if (( _rc == 2 )); then
        add_output_line ""
        add_output_line "[INFO] Cancelled at the IceWarp prompt - IceWarp was not touched."
        # Nginx was stopped in step 2; IceWarp is unchanged, so bring it back.
        if (( _ng_was == 1 )); then
            add_output_line "[INFO] Starting Nginx again (it was stopped in step 2)..."
            stream_cmd --keep 0 nginx
        fi
        show_pane
        return 0
    fi
    if (( _rc != 0 )); then
        add_output_line ""
        add_output_line "[FAIL] IceWarp's Web ports were not moved to 8080/8443."
        # 80/443 are only free if IceWarp is not sitting on them.
        _dump="$(port_snapshot)"
        if _port_wildcard_bound 80 "${_dump}" || _port_wildcard_bound 443 "${_dump}"; then
            add_output_line "[FAIL] IceWarp still holds 0.0.0.0:80/443, so Nginx cannot bind."
            add_output_line "[FAIL] Nginx will not be started to avoid conflict."
        else
            if (( _ng_was == 1 )); then
                add_output_line "[INFO] 80/443 are free - starting Nginx again with its"
                add_output_line "[INFO] previous vhost, so the site stays up."
                stream_cmd --keep 0 nginx
            fi
        fi
        SVC_LAST=-100
        show_pane "Failed"
        return 1
    fi

    # Defense in depth: never hand a wrong listener set to configure_nginx.
    # Its upstream and its console hop both point at IceWarp's own TLS port, so
    # a half-moved service would produce a vhost that answers 502.
    _dump="$(port_snapshot)"
    if ! _port_wildcard_bound "${IW_HTTPS_PORT}" "${_dump}" \
       || ! _port_wildcard_bound "${IW_HTTP_PORT}" "${_dump}"; then
        add_output_line ""
        add_output_line "[FAIL] IceWarp is not on 0.0.0.0:${IW_HTTP_PORT} and 0.0.0.0:${IW_HTTPS_PORT}."
        add_output_line "[FAIL] Nginx will not be started."
        add_output_line "[INFO] Where the Web service actually listens:"
        while IFS= read -r _line; do
            [[ -n "${_line}" ]] && add_output_line "       ${_line}"
        done < <(printf '%s\n' "${_dump}" | grep -i 'control')
        SVC_LAST=-100
        show_pane "Failed"
        return 1
    fi

    # ---- 3b. the firewall is what keeps 8080/8443 private --------------------
    add_output_line ""
    _fw_close_internal_web "${IW_HTTP_PORT}" "${IW_HTTPS_PORT}"
    _fw_rc=$?
    if (( _fw_rc != 0 )); then
        add_output_line ""
        add_output_line "[FAIL] The internal Web ports could not be closed."
        add_output_line "[INFO] IceWarp is reachable on 8080/8443 from outside until"
        add_output_line "[INFO] this is fixed - it bypasses Nginx and ModSecurity."
        # The site must not be a casualty of a firewall problem: IceWarp is on
        # 8080/8443 and 80/443 are free, so the previous vhost still works and
        # Nginx (stopped in step 2) goes back up. The exposure is reported above
        # and stays unfixed, but taking webmail down as well would help nobody.
        if (( _ng_was == 1 )); then
            add_output_line "[INFO] Starting Nginx again with its previous vhost so the"
            add_output_line "[INFO] site stays up. Fix the firewall, then run 12) Configure Nginx."
            stream_cmd --keep 0 nginx
        fi
        SVC_LAST=-100
        show_pane "Firewall"
        return 1
    fi


    PROXY_FIRST_ACTIVE=1
    if ! configure_nginx; then
        PROXY_FIRST_ACTIVE=0
        add_output_line ""
        add_output_line "[FAIL] Nginx failed to start."
        add_output_line "[INFO] Required: IceWarp on 0.0.0.0:${IW_HTTP_PORT} and 0.0.0.0:${IW_HTTPS_PORT},"
        add_output_line "[INFO] Nginx on ${_ip}:80 and ${_ip}:443, no wildcard."
        add_output_line "       ss -lntp | grep -E ':(80|443|${IW_HTTP_PORT}|${IW_HTTPS_PORT}) '"
        SVC_LAST=-100
        show_pane "Failed"
        return 1
    fi

    PROXY_FIRST_ACTIVE=0

    # ---- 4b. the honest caveat: does IceWarp still emit :8443? --------------
    _url_port_check

    # ---- 5. the listeners, strictly ----------------------------------------
    if ! _proxy_first_verify "${_ip}"; then
        add_output_line ""
        add_output_line "[FAIL] Proxy-first mode is NOT active - see the dump above."
        SVC_LAST=-100
        show_pane "Layout wrong"
        return 1
    fi

    add_output_line ""
    add_output_line "[OK] Proxy-first mode is active:"
    add_output_line "       IceWarp  -> 0.0.0.0:${IW_HTTP_PORT} and 0.0.0.0:${IW_HTTPS_PORT} (firewall-closed)"
    add_output_line "       Nginx    -> ${_ip}:80 and ${_ip}:443 -> 127.0.0.1:10443 -> 127.0.0.1:443"
    add_output_line "       Mail     -> 0.0.0.0:25, 0.0.0.0:143, 0.0.0.0:993"
    SVC_LAST=-100
    show_pane "Proxy-first active"
    return 0
}

# ---------------------------------------------------------------------------
# proxy_first_preflight - decide whether there is anything to do at all.
# Runs BEFORE anything is stopped, restarted or rewritten.
#   0 = standard layout already active   -> caller returns to the menu
#   1 = non-standard, operator confirmed -> caller runs proxy_first_apply
#   2 = operator cancelled               -> nothing was touched
# ---------------------------------------------------------------------------
proxy_first_preflight() {
    local _ip="" _dump="" _own80="" _own443="" _ok=1 _k=""
    local _hp="${IW_HTTP_PORT:-8080}" _sp="${IW_HTTPS_PORT:-8443}"

    _ip="$(nginx_bind_ip)" || _ip=""
    _dump="$(port_snapshot)" || _dump=""
    _own80="$(_port_owner_on "${_ip}" 80 "${_dump}" 2>/dev/null)" || _own80=""
    _own443="$(_port_owner_on "${_ip}" 443 "${_dump}" 2>/dev/null)" || _own443=""

    add_output_line "[INFO] Current listeners:"
    add_output_line "       ${_ip:-<no address>}:80  -> ${_own80:-nothing}"
    add_output_line "       ${_ip:-<no address>}:443 -> ${_own443:-nothing}"
    add_output_line "       0.0.0.0:${_hp}      -> $(port_owner_name "${_hp}" "${_dump}" 2>/dev/null || echo nothing)"
    add_output_line "       0.0.0.0:${_sp}      -> $(port_owner_name "${_sp}" "${_dump}" 2>/dev/null || echo nothing)"

    # Standard = Nginx owns the public sockets AND IceWarp owns 8080/8443.
    [[ "${_own80}" == "nginx" && "${_own443}" == "nginx" ]] || _ok=0
    _port_wildcard_bound "${_hp}" "${_dump}" || _ok=0
    _port_wildcard_bound "${_sp}" "${_dump}" || _ok=0

    if (( _ok == 1 )); then
        add_output_line ""
        add_output_line "[OK] Standard Proxy-First layout is already active."
        add_output_line "[OK] Nginx owns 80/443; IceWarp owns ${_hp}/${_sp}."
        add_output_line "[INFO] Nothing was restarted - nothing needed changing."
        SVC_LAST=-100
        show_pane "Proxy-first already active"
        return 0
    fi

    add_output_line ""
    add_output_line "[WARN] The layout is NOT the standard proxy-first one:"
    [[ "${_own80}" != "nginx" ]] && add_output_line "[WARN]   ${_ip}:80 is held by '$(_port_owner_on "${_ip}" 80 "${_dump}" 2>/dev/null)', not Nginx."
    [[ "${_own443}" != "nginx" ]] && add_output_line "[WARN]   ${_ip}:443 is held by '$(_port_owner_on "${_ip}" 443 "${_dump}" 2>/dev/null)', not Nginx."
    _port_wildcard_bound "${_hp}" "${_dump}" || add_output_line "[WARN]   nothing listens on 0.0.0.0:${_hp} (IceWarp Web)."
    _port_wildcard_bound "${_sp}" "${_dump}" || add_output_line "[WARN]   nothing listens on 0.0.0.0:${_sp} (IceWarp Web SSL)."
    add_output_line ""
    add_output_line "[WARN] Applying it takes Webmail/WebAdmin offline for 1-2 minutes."
    add_output_line ""
    add_output_line "Press [Enter] to apply the standard Proxy-First layout, or c to cancel."
    show_pane "[Enter] Apply   c) Cancel"

    _k="$(read_one_key 120)" || _k=""
    case "${_k}" in
        c|C)
            add_output_line ""
            add_output_line "[INFO] Cancelled - nothing was changed."
            show_pane
            return 2
            ;;
    esac
    return 1
}

# ---------------------------------------------------------------------------
# action_web_ports - menu 9. Pre-flight first: when the standard layout is
# already in place this returns immediately and restarts nothing.
# ---------------------------------------------------------------------------
action_web_ports() {
    local _pf=0
    LOG_BUFFER=()
    add_output_line "[INFO] Proxy-First Mode"
    add_output_line ""
    proxy_first_preflight || _pf=$?
    (( _pf == 0 )) && return 0
    (( _pf == 2 )) && return 0
    add_output_line ""
    proxy_first_apply
}

# ---------------------------------------------------------------------------
# ---------------------------------------------------------------------------
# _pkg_install_csf_deps - install CSF's Perl runtime and PROVE it loads.
#
# CSF is Perl and a minimal Rocky 9 has none of it. The install itself used
# to succeed and then the binary was dead on arrival:
#     Can't locate lib.pm in @INC ... at /sbin/csf line 30.
# line 30 is `use lib '/usr/local/csf/lib'`, so EVERY CSF invocation fails,
# including `csf -s` and `csf -f`. Nothing in the run said Perl was missing.
#
# Same discipline as the build tools: skip when already satisfied, import the
# repository keys first, keep the dnf log, honour the exit status, then verify
# by actually LOADING each module with perl rather than trusting dnf.
# Returns 0 only when every module in SEC_CSF_MODULES compiles.
# ---------------------------------------------------------------------------
_pkg_install_csf_deps() {
    local _m="" _rc=0 _log="" _missing=() _still=()
    local -a _pkgs=()

    TMP_DIR="${TMP_DIR:-${AGENT_DIR}/tmp}"
    mkdir -p "${TMP_DIR}" 2>/dev/null
    _log="${TMP_DIR}/dnf-csf-deps.log"

    if ! command -v perl >/dev/null 2>&1; then
        add_output_line "[WARN] perl is not installed - the whole CSF package set is needed."
    else
        # Something to do? A module that compiles needs no package.
        for _m in "${SEC_CSF_MODULES[@]}"; do
            perl -e "use ${_m};" >/dev/null 2>&1 || _missing+=("${_m}")
        done
        if (( ${#_missing[@]} == 0 )); then
            add_output_line "[OK] CSF Perl modules already present: ${SEC_CSF_MODULES[*]}"
            return 0
        fi
        add_output_line "[INFO] Missing Perl modules: ${_missing[*]}"
    fi

    if ! command -v dnf >/dev/null 2>&1; then
        add_output_line "[FAIL] dnf is not available - cannot install the CSF dependencies."
        return 1
    fi

    # ---- signature trust, decided from the keyring (never from the log) --
    local -a _dnf_args=()
    local _gpg_off=0 _keys_trusted=0
    if _dnf_repo_keys_import; then
        _keys_trusted=1
        add_output_line "[OK] Repository GPG keys imported."
    elif _dnf_repo_keys_present; then
        _keys_trusted=1
        add_output_line "[OK] Repository GPG keys already trusted."
    fi
    if [[ "${DNF_NOGPGCHECK}" == "1" ]]; then
        _dnf_args+=(--nogpgcheck)
        _gpg_off=1
        add_output_line "[WARN] DNF_NOGPGCHECK=1 - RPM signatures will NOT be verified."
    elif (( _keys_trusted == 0 )); then
        _dnf_args+=(--nogpgcheck)
        _gpg_off=1
        add_output_line "[WARN] No usable repository signing key - signatures will NOT be verified."
    fi

    # ---- 1) the base-repository set --------------------------------------
    show_pane "Installing CSF dependencies..."
    : > "${_log}" 2>/dev/null
    _pkgs=("${SEC_CSF_PKGS[@]}")
    add_output_line "[INFO] Packages: ${_pkgs[*]}"
    _dnf_install_pkgs "${_log}" "${_dnf_args[@]}" "${_pkgs[@]}"
    _rc=$?

    # ---- 2) EPEL, only for what is not already satisfied ----------------
    # GD and a few Net::* builds are EPEL-only. EPEL is installed LAST so a
    # broken or slow EPEL mirror cannot block the base packages, which are
    # what make `csf -v` work at all.
    if (( _rc != 0 )) || ! perl -e "use GD::Graph;" >/dev/null 2>&1; then
        add_output_line "[INFO] Installing epel-release for the remaining modules..."
        local _elog="${TMP_DIR}/dnf-epel.log"
        : > "${_elog}" 2>/dev/null
        _dnf_install_pkgs "${_elog}" "${_dnf_args[@]}" epel-release
        local _erc=$?
        if (( _erc == 0 )); then
            _dnf_install_pkgs "${_log}" "${_dnf_args[@]}" "${_pkgs[@]}"
            _rc=$?
        else
            add_output_line "[WARN] epel-release could not be installed (exit ${_erc})."
            add_output_line "[INFO] perl-GDGraph may stay unavailable - see the note at the end."
            _dnf_log_tail "${_elog}" 10
        fi
    fi

    # ---- 3) prove it: load every module with perl -----------------------
    if command -v perl >/dev/null 2>&1; then
        for _m in "${SEC_CSF_MODULES[@]}"; do
            perl -e "use ${_m};" >/dev/null 2>&1 || _still+=("${_m}")
        done
    else
        _still=("${SEC_CSF_MODULES[@]}")
    fi

    if (( ${#_still[@]} > 0 )); then
        add_output_line ""
        add_output_line "[FAIL] Perl module(s) still missing: ${_still[*]}"
        if (( _rc == 124 )); then
            add_output_line "[FAIL] dnf timed out after ${DNF_TIMEOUT}s - a slow mirror."
        fi
        _dnf_log_tail "${_log}" 20
        add_output_line "[INFO] CSF cannot run without them: /sbin/csf dies at"
        add_output_line "[INFO] the 'use lib' line with: Can't locate lib.pm in @INC."
        add_output_line "[INFO] Install them manually, then retry this menu item:"
        add_output_line "       dnf install -y epel-release"
        add_output_line "       dnf install -y ${SEC_CSF_PKGS[*]}"
        return 1
    fi

    add_output_line "[OK] CSF Perl modules verified: ${SEC_CSF_MODULES[*]}"
    if (( _gpg_off == 1 )); then
        add_output_line "[INFO] Re-enable RPM verification when convenient:"
        add_output_line "       rpm --import /etc/pki/rpm-gpg/RPM-GPG-KEY-Rocky-*"
    fi
    return 0
}
# install_csf — replace firewalld with CSF.
# ---------------------------------------------------------------------------
install_csf() {
    LOG_BUFFER=()
    add_output_line "[INFO] CSF - ConfigServer Security & Firewall"
    show_pane "Disabling firewalld..."

    if command -v firewall-cmd >/dev/null 2>&1; then
        stream_cmd --keep 0 systemctl disable --now firewalld
        add_output_line "[OK] firewalld disabled - CSF takes over."
        show_pane
    else
        add_output_line "[INFO] firewalld is not installed - nothing to disable."
        show_pane
    fi

    # PERL FIRST. CSF is a Perl program and a minimal Rocky 9 ships no Perl
    # at all, so the installer used to complete and then leave a binary that
    # died at its own `use lib` line. Dependencies must exist BEFORE
    # install.sh runs, because install.sh itself cannot fix that afterwards.
    if ! _pkg_install_csf_deps; then
        add_output_line "[FAIL] CSF dependencies are missing - installation aborted."
        add_output_line "[INFO] Check Perl with: perl -e 'use lib;'"
        show_pane "Failed"
        return 1
    fi

    if ! fetch_and_extract_security_sources; then
        return 1
    fi
    add_output_line "[INFO] Using CSF archive: ${CSF_SRC_FILE}"
    show_pane "Extracting CSF..."

    local _work="${TMP_DIR}/csf-build"
    rm -rf "${_work}"
    if ! sec_extract "${CSF_SRC_FILE}" "${_work}"; then
        add_output_line "[FAIL] Could not extract ${CSF_SRC_NAME}"
        show_pane "Failed"
        return 1
    fi

    local _sh=""
    _sh="$(find "${_work}" -maxdepth 3 -type f -name install.sh 2>/dev/null | head -1)"
    if [[ -z "${_sh}" ]]; then
        add_output_line "[FAIL] install.sh not found inside ${CSF_SRC_NAME}"
        show_pane "Failed"
        return 1
    fi

    add_output_line "[INFO] Running ${_sh} (answer its prompts below)"
    show_pane "Installing CSF..."
    stream_cmd --keep 1 sh -c "cd '$(dirname "${_sh}")' && sh ./install.sh"

    add_output_line ""
    if ! command -v csf >/dev/null 2>&1; then
        add_output_line "[FAIL] csf command not found after the installer finished."
        show_pane "Failed"
        return 1
    fi

    # PROVE the binary RUNS. `command -v` only proves the file exists, and a
    # broken Perl environment leaves it exactly there while every call fails
    # with "Can't locate lib.pm in @INC" - which is how this was discovered.
    local _cv="" _crc=0 _cline=""
    _cv="$(csf -v 2>&1)"
    _crc=$?
    if (( _crc != 0 )) || printf '%s' "${_cv}" | grep -qiE "Can't locate|BEGIN failed"; then
        add_output_line "[FAIL] csf is installed but cannot run (exit ${_crc})."
        add_output_line "[INFO] ${_cv}"
        add_output_line "[FAIL] Check Perl dependencies: csf needs perl-core,"
        add_output_line "[FAIL] perl-Net-CIDR-Lite, perl-Crypt-CBC, perl-GDGraph"
        add_output_line "[FAIL] and perl-libwww-perl. Install them and retry:"
        add_output_line "       dnf install -y ${SEC_CSF_PKGS[*]}"
        show_pane "Failed"
        return 1
    fi
    _cline="$(printf '%s' "${_cv}" | head -n 1)"
    add_output_line "[OK] CSF installed and verified: ${_cline}"
    add_output_line "[OK] Next: menu item 15) Configure CSF."
    show_pane "CSF installed"
    return 0
}

# ---------------------------------------------------------------------------
# ---------------------------------------------------------------------------
# CSF / firewall safety layer.
#
# Menu 15 switching TESTING to 0 made CSF rebuild the live ruleset from
# csf.conf, which REPLACES whatever iptables-services had installed. Anything
# not in TCP_IN is dropped - and the established connections are dropped with
# it, which is how an SSH session died even though TCP_IN contained 22. A port
# in TCP_IN is necessary but it is NOT proof the session survives.
# ---------------------------------------------------------------------------

# _ssh_ports - TCP ports sshd is really listening on (never assume 22).
# `ss -lntp` names the owning process, so a non-standard Port works too.
_ssh_ports() {
    local _out="" _port="" _seen=" "
    local -a _ports=()

    if command -v ss >/dev/null 2>&1; then
        _out="$(ss -lntp 2>/dev/null)"
    elif command -v netstat >/dev/null 2>&1; then
        _out="$(netstat -lntp 2>/dev/null)"
    fi

    # The process column is the only reliable signal: the port a rule names
    # must be the port sshd actually holds.
    while IFS= read -r _port; do
        [[ -z "${_port}" ]] && continue
        case "${_seen}" in *" ${_port} "*) continue ;; esac
        _seen="${_seen}${_port} "
        _ports+=("${_port}")
    done < <(printf '%s\n' "${_out}" | _ssh_ports_from_ss)

    if (( ${#_ports[@]} == 0 )); then
        # No process visibility: fall back to the documented default rather
        # than claiming there is no SSH at all.
        if command -v sshd >/dev/null 2>&1 || [[ -x /usr/sbin/sshd ]]; then
            printf '22\n'
        fi
        return 0
    fi
    printf '%s\n' "${_ports[@]}" | sort -n -u
    return 0
}
# _ssh_ports_from_ss - stdin: ss/netstat output. stdout: sshd listening ports.
# Split out so the parsing is testable without a real listener.
_ssh_ports_from_ss() {
    awk '
        /sshd/ {
            for (i = 1; i <= NF; i++) {
                if ($i ~ /:[0-9]+$/) {
                    n = split($i, a, ":");
                    print a[n];
                    break
                }
            }
        }'
}

# _is_ip_addr <text> - is this a syntactically valid IPv4 or IPv6 address?
#
# Used before an address is written into CSF configuration. A bad value in
# csf.allow or an iptables rule is accepted silently by some builds and then
# silently matches nothing, which is worse than no rule at all.
_is_ip_addr() {
    local _a="$1" _o1 _o2 _o3 _o4 _n
    [[ -n "${_a}" ]] || return 1
    # IPv6: hex groups, optional ::, no zone id, no brackets.
    if [[ "${_a}" == *:* ]]; then
        [[ "${_a}" =~ ^[0-9A-Fa-f:]+$ ]] || return 1
        [[ "${_a}" != *":::"* ]] || return 1
        [[ "${_a}" != :* || "${_a}" == ::* ]] || return 1
        [[ "${_a}" != *: || "${_a}" == *:: ]] || return 1
        _n="$(printf '%s' "${_a}" | awk -F: '{print NF}')"
        (( _n >= 2 && _n <= 8 )) || return 1
        return 0
    fi
    # IPv4: four decimal octets, each 0-255, no leading zeros to avoid an
    # octal surprise.
    [[ "${_a}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    IFS=. read -r _o1 _o2 _o3 _o4 <<< "${_a}"
    local _o=""
    for _o in "${_o1}" "${_o2}" "${_o3}" "${_o4}"; do
        [[ "${_o}" =~ ^[0-9]{1,3}$ ]] || return 1
        (( 10#${_o} <= 255 )) || return 1
        [[ "${_o}" != 0?* ]] || return 1
    done
    return 0
}

# _ssh_peer_candidates <csv-ports> - stdin: `ss -tn state established`.
#
# Prints the peer address of every established session whose LOCAL port is
# one of the SSH ports. Bracketed IPv6 ("[2001:db8::1]:54321") is unwrapped,
# because the brackets belong to ss's formatting, not to the address.
#
# ALL matches are printed. Deciding which one is "this" session is the
# caller's job: with more than one, there is no reliable way to tell.
_ssh_peer_candidates() {
    awk -v ports="$1" '
        BEGIN { n = split(ports, P, ",") }
        {
            # columns: State Recv-Q Send-Q Local Peer
            lp = $4;
            ip = $5;
            sub(/^.*:/, "", lp);
            for (i = 1; i <= n; i++) {
                if (P[i] == "" || lp != P[i]) continue;
                # Bracketed IPv6: "[2001:db8::9]:54321" -> strip the bracket
                # and the port TOGETHER, before any colon splitting.
                if (ip ~ /^\[/) {
                    sub(/^\[/, "", ip);
                    sub(/\]:[0-9]+$/, "", ip);
                } else {
                    sub(/:[0-9]+$/, "", ip);
                }
                if (ip != "") print ip;
                break;
            }
        }'
}

# _ssh_peer_ip - the source of THIS management session, or nothing.
#
# Order: SSH_CONNECTION, then the ONLY established session on an SSH port.
# With two or more candidates the function refuses to guess and returns
# empty, because picking one at random would whitelist the wrong address -
# the operator is asked instead.
_ssh_peer_ip() {
    local _ip="" _ports="" _list="" _count=0 _first=""

    if [[ -n "${SSH_CONNECTION:-}" ]]; then
        _ip="${SSH_CONNECTION%% *}"
        if _is_ip_addr "${_ip}"; then
            printf '%s' "${_ip}"
            return 0
        fi
        # Malformed SSH_CONNECTION: fall through to ss rather than trust it.
    fi

    _ports="$(_ssh_ports 2>/dev/null | tr '\n' ',')"
    [[ -n "${_ports}" ]] || _ports="22"

    if command -v ss >/dev/null 2>&1; then
        _list="$(ss -tn state established 2>/dev/null | _ssh_peer_candidates "${_ports}")"
    fi
    [[ -n "${_list}" ]] || return 0

    _count="$(printf '%s\n' "${_list}" | grep -c .)"
    if (( _count == 1 )); then
        _first="$(printf '%s\n' "${_list}" | head -n 1)"
        if _is_ip_addr "${_first}"; then
            printf '%s' "${_first}"
        fi
        return 0
    fi

    # Several sessions: ambiguous on purpose, no answer is the safe answer.
    return 0
}
# ---------------------------------------------------------------------------
# RULE VERIFICATION - what it can and cannot decide.
#
# A rule LIST is not a verdict. "22 appears in an ACCEPT line" proves nothing
# if an earlier rule drops the packet, if the rule sits in OUTPUT, if the
# protocol is UDP, or if the ACCEPT lives in a chain nothing jumps to. The
# verifier below WALKS the INPUT chain in order, the way the kernel does, for
# one concrete packet: proto=tcp, dport=<port>, source=<peer or unknown>,
# state=NEW.
#
# WHAT IS EVALUATED CORRECTLY
#   * rule order; the first terminal match wins
#   * -p tcp. An absent -p does NOT count: SSH is TCP and the check demands it
#   * --dport / --dports / --destination-port, single, list and lo:hi range
#   * -s / --source, exact address and IPv4 CIDR, when a peer is supplied
#   * -m iprange --src-range, when the range is IPv4
#   * -m conntrack --ctstate / -m state: a rule matching only ESTABLISHED,
#     RELATED cannot admit a NEW connection, so it does not satisfy the check
#   * --tcp-flags SYN,SYN and --syn
#   * -i lo, which matches only a loopback peer
#   * -j ACCEPT / DROP / REJECT / RETURN
#   * -j <user chain> and -g, recursed up to depth 8 (CSF's LOGDROPIN, ALLOWIN,
#     DENYIN, LOCALINPUT, INVALID and friends)
#   * the chain policy (-P INPUT) when nothing matched
#
# WHAT IS *NOT* EVALUATED - the result is UNVERIFIABLE, which counts as a
# FAILURE, never as a pass:
#   * -m set (ipset), -m recent, -m geoip, -m owner, -m mac, -m ttl,
#     -m length, -m pkttype, -m tos and any other opaque match
#   * -i <iface> for anything but lo (the ingress interface of the management
#     host is not knowable from inside the server)
#   * -d <address> unless it is provably not a unicast destination
#   * an IPv6 CIDR source constraint
#   * a jump to a chain that is absent from the dump
#   * a negated match ("! --dport 22")
#   * an unknown policy value
#   * jump depth beyond 8
#
# WHAT NO STATIC INSPECTION CAN PROVE, IN ANY IMPLEMENTATION
#   * that an EXISTING TCP session survives - that is conntrack state, which
#     the reload may clear independently of the rules
#   * that a NEW connection actually completes - only a probe from the
#     management host can show that, and the server cannot make it to itself
#   * that another tool (docker, k8s, a native nftables table) does not drop
#     the packet before iptables sees it
# This is a rule check. It is never described as an end-to-end proof.
# ---------------------------------------------------------------------------

# _fw_rules_dump <binary> - the FULL rule set, every chain.
#
# Jumps cannot be resolved from the INPUT chain alone: CSF puts the port opens
# in INPUT and the terminal DROP in LOGDROPIN, so a verifier that reads only
# INPUT sees an ACCEPT and never sees the chain that decides afterwards.
_fw_rules_dump() {
    local _bin="$1"
    [[ -n "${_bin}" ]] || return 1
    "${_bin}" -S 2>/dev/null
}

# _fw_input_rules <binary> - ONLY the INPUT chain's own rules, for reporting.
_fw_input_rules() {
    local _bin="$1" _out=""
    [[ -n "${_bin}" ]] || return 0
    _out="$("${_bin}" -S INPUT 2>/dev/null)" || _out=""
    printf '%s\n' "${_out}" | grep -v "^-P " | grep -v "^$"
    return 0
}

# _fw_ip2int <dotted-quad> - 32-bit integer, or rc 1 when it is not one.
_fw_ip2int() {
    local _ip="$1" _o="" _n=0 _i=0
    local IFS=.
    local -a _p=()
    read -r -a _p <<< "${_ip}"
    (( ${#_p[@]} == 4 )) || return 1
    for _i in 0 1 2 3; do
        _o="${_p[_i]}"
        [[ "${_o}" =~ ^(0|[1-9][0-9]{0,2})$ ]] || return 1
        (( _o <= 255 )) || return 1
        _n=$(( (_n << 8) | _o ))
    done
    printf '%s' "${_n}"
}

# _fw_ip_in <ip> <spec> - exact address or IPv4 CIDR.
# rc 0 match, 1 no match, 2 undecidable. An undecidable SOURCE makes its rule
# unverifiable, because it could be either the admitting or the dropping one.
_fw_ip_in() {
    local _ip="$1" _spec="$2" _base="" _pfx="" _a="" _b="" _mask=0
    [[ -n "${_ip}" && -n "${_spec}" ]] || return 2
    [[ "${_ip}" == "${_spec}" ]] && return 0
    case "${_spec}" in
        */*) : ;;
        *) return 1 ;;
    esac
    _base="${_spec%%/*}"
    _pfx="${_spec##*/}"
    [[ "${_pfx}" =~ ^[0-9]+$ ]] || return 2
    case "${_ip}:${_base}" in
        *:*:*) return 2 ;;   # IPv6: exact match only, never guessed
    esac
    (( _pfx <= 32 )) || return 2
    _a="$(_fw_ip2int "${_ip}")" || return 2
    _b="$(_fw_ip2int "${_base}")" || return 2
    if (( _pfx > 0 )); then
        _mask=$(( (0xFFFFFFFF << (32 - _pfx)) & 0xFFFFFFFF ))
    fi
    (( (_a & _mask) == (_b & _mask) )) && return 0
    return 1
}

# _fw_ip_range <ip> <lo-hi> - the -m iprange form. Same rc codes.
_fw_ip_range() {
    local _ip="$1" _r="$2" _lo="" _hi="" _n=0 _a=0 _b=0
    _lo="${_r%%-*}"
    _hi="${_r##*-}"
    _n="$(_fw_ip2int "${_ip}")" || return 2
    _a="$(_fw_ip2int "${_lo}")" || return 2
    _b="$(_fw_ip2int "${_hi}")" || return 2
    (( _n >= _a && _n <= _b )) && return 0
    return 1
}

# _fw_port_in <port> <spec> - single port, comma list, or lo:hi range.
_fw_port_in() {
    local _p="$1" _spec="$2" _lo="" _hi="" _x=""
    [[ "${_p}" =~ ^[0-9]+$ ]] || return 1
    [[ -n "${_spec}" ]] || return 1
    case "${_spec}" in
        *:*)
            _lo="${_spec%%:*}"
            _hi="${_spec##*:}"
            [[ -z "${_lo}" ]] && _lo=0
            [[ -z "${_hi}" ]] && _hi=65535
            [[ "${_lo}" =~ ^[0-9]+$ && "${_hi}" =~ ^[0-9]+$ ]] || return 1
            (( _p >= _lo && _p <= _hi )) && return 0
            return 1
            ;;
        *,*)
            local IFS=,
            for _x in ${_spec}; do
                [[ "${_x}" == "${_p}" ]] && return 0
            done
            return 1
            ;;
    esac
    [[ "${_spec}" == "${_p}" ]]
}

# _fw_dest_nonunicast <spec> - rc 0 when this destination cannot be the unicast
# address a management client connects to (multicast, broadcast). Without it
# every CSF multicast guard would make the whole walk undecidable.
_fw_dest_nonunicast() {
    local _d="$1"
    case "${_d}" in
        224.*|239.*|255.255.255.255) return 0 ;;
        *.255) return 0 ;;
    esac
    return 1
}

# _fw_rule_matches <rule-line> <port> - is this ONE rule an inbound TCP accept?
#
# The primitive behind the simple listing checks. Every clause is required and
# each is tested on TOKENS, so "--dport 22" is not satisfied by "--dport 2222",
# and "-p tcp" is not satisfied by the word tcp inside a comment. The protocol
# must be TCP EXPLICITLY: a rule with no -p lets every protocol through the
# same port number and proves nothing about SSH.
_fw_rule_matches() {
    local _rule="$1" _port="$2" _chain="" _proto="" _verdict="" _dport=""
    _chain="$(printf '%s\n' "${_rule}" | awk '{ for (i=1;i<NF;i++) if ($i=="-A") { print $(i+1); exit } }')"
    [[ "${_chain}" == "INPUT" ]] || return 1
    _verdict="$(printf '%s\n' "${_rule}" | awk '{ for (i=1;i<NF;i++) if ($i=="-j" || $i=="--jump") { print $(i+1); exit } }')"
    [[ "${_verdict}" == "ACCEPT" ]] || return 1
    _proto="$(printf '%s\n' "${_rule}" | awk '{ for (i=1;i<NF;i++) if ($i=="-p" || $i=="--protocol") { print $(i+1); exit } }')"
    case "${_proto}" in
        tcp|6) : ;;
        *)     return 1 ;;   # absent or UDP: not an SSH accept
    esac
    _dport="$(printf '%s\n' "${_rule}" | awk '{ for (i=1;i<NF;i++) if ($i=="--dport" || $i=="--destination-port") { print $(i+1); exit } }')"
    [[ "${_dport}" == "${_port}" ]] || return 1
    return 0
}

# _fw_rule_eval <rule-line> <port> <peer> - evaluate ONE rule for the packet.
# rc 0 ACCEPT, 1 DROP/REJECT, 2 UNVERIFIABLE, 3 no match, 4 jump, 5 RETURN.
# Sets FW_EV_TARGET for a jump.
_fw_rule_eval() {
    local _line="$1" _port="$2" _peer="$3"
    local _i=2 _n=0 _tok="" _val="" _nxt="" _target="" _unknown=0 _jump=0 _q=""
    local _tcp=0
    local -a _t=()
    read -r -a _t <<< "${_line}"
    _n=${#_t[@]}
    (( _n >= 3 )) || return 3

    while (( _i < _n )); do
        _tok="${_t[_i]}"
        case "${_tok}" in
            -p|--protocol)
                _i=$((_i+1)); _val="${_t[_i]:-}"
                # Only an EXPLICIT tcp counts. A rule with no -p (or -p all)
                # admits every protocol, so it cannot be evidence that TCP
                # specifically reaches SSH - it is marked unverifiable below.
                case "${_val}" in
                    tcp|6) _tcp=1 ;;
                    all|0) : ;;
                    *) return 3 ;;
                esac
                ;;
            -s|--source)
                _i=$((_i+1)); _val="${_t[_i]:-}"
                if [[ -n "${_peer}" ]]; then
                    _fw_ip_in "${_peer}" "${_val}"
                    case $? in
                        0) : ;;
                        1) return 3 ;;
                        *) _unknown=1 ;;
                    esac
                fi
                # No peer supplied: a source-restricted rule is conditional on
                # an address we do not have, so it cannot be relied on to
                # admit the client. It is skipped and the pane says so.
                ;;
            -d|--destination)
                _i=$((_i+1)); _val="${_t[_i]:-}"
                _fw_dest_nonunicast "${_val}" || _unknown=1
                ;;
            -i|--in-interface)
                _i=$((_i+1)); _val="${_t[_i]:-}"
                case "${_val}" in
                    lo)
                        case "${_peer}" in
                            127.*|::1) : ;;
                            *) return 3 ;;
                        esac
                        ;;
                    +) : ;;
                    *) _unknown=1 ;;
                esac
                ;;
            -o|--out-interface) return 3 ;;
            --dport|--destination-port|--dports|--destination-ports)
                _i=$((_i+1)); _val="${_t[_i]:-}"
                _fw_port_in "${_port}" "${_val}" || return 3
                ;;
            --sport|--source-port|--sports|--source-ports)
                _i=$((_i+1)); _unknown=1 ;;
            --src-range)
                _i=$((_i+1)); _val="${_t[_i]:-}"
                if [[ -n "${_peer}" ]]; then
                    _fw_ip_range "${_peer}" "${_val}"
                    case $? in
                        0) : ;;
                        1) return 3 ;;
                        *) _unknown=1 ;;
                    esac
                fi
                ;;
            -f|--fragment) return 3 ;;
            --syn) : ;;
            --tcp-flags)
                _i=$((_i+1)); _val="${_t[_i]:-}"
                _i=$((_i+1)); _nxt="${_t[_i]:-}"
                [[ "${_nxt}" == "SYN" && "${_val}" == *SYN* ]] || return 3
                ;;
            --ctstate|--state)
                _i=$((_i+1)); _val="${_t[_i]:-}"
                case ",${_val}," in
                    *,NEW,*|*,UNTRACKED,*) : ;;
                    *) return 3 ;;
                esac
                ;;
            -m|--match)
                _i=$((_i+1)); _val="${_t[_i]:-}"
                case "${_val}" in
                    tcp|udp|multiport|comment|conntrack|state|limit|iprange|icmp|icmp6|esp|ah) : ;;
                    *) _unknown=1 ;;
                esac
                ;;
            -j|--jump|-g|--goto)
                _i=$((_i+1)); _target="${_t[_i]:-}"; _jump=1
                ;;
            --comment|--reject-with|--log-prefix|--log-level|--log-tcp-options|--log-ip-options|--limit|--limit-burst|--name|--update|--seconds|--hitcount|--icmp-type|--dst-range|--mac-source|--pkt-type|--to-ports|--to-destination)
                _i=$((_i+1)) ;;
            !)  _unknown=1 ;;
            -*) _unknown=1 ;;
            *)
                # Free text (an unquoted comment value). Never let a comment
                # that happens to contain "-j DROP" become a verdict.
                case "${_tok}" in
                    \"*) [[ "${_tok}" == *\" ]] || {
                            while (( _i + 1 < _n )); do
                                _i=$((_i+1)); _q="${_t[_i]}"
                                [[ "${_q}" == *\" ]] && break
                            done
                        } ;;
                    \'*) [[ "${_tok}" == *\' ]] || {
                            while (( _i + 1 < _n )); do
                                _i=$((_i+1)); _q="${_t[_i]}"
                                [[ "${_q}" == *\' ]] && break
                            done
                        } ;;
                esac
                ;;
        esac
        _i=$((_i+1))
    done

    (( _unknown == 1 )) && return 2
    (( _jump == 1 )) || return 3
    case "${_target}" in
        ACCEPT)
            # The SSH check is a TCP check. An ACCEPT that does not name tcp
            # cannot prove TCP access even though it would also admit it, so it
            # is UNVERIFIABLE rather than a pass. CSF always emits
            # "-p tcp -m tcp", so this never rejects a valid CSF structure.
            # The requirement is on the TERMINAL accept only: a bare jump
            # ("-A INPUT -j LOGDROPIN") carries no protocol of its own and the
            # constraint rightly lives in the chain it jumps to.
            (( _tcp == 1 )) || return 2
            return 0
            ;;
        DROP|REJECT) return 1 ;;
        RETURN)      return 5 ;;
        LOG|NFLOG|ULOG|MARK|CONNMARK|TCPMSS|TOS|DSCP|CLASSIFY|SECMARK|SET|AUDIT|TRACE|NOTRACK|CT)
                     return 3 ;;
        "")          return 3 ;;
    esac
    FW_EV_TARGET="${_target}"
    return 4
}

# _fw_chain_walk <dump> <chain> <port> <peer> <depth>
# rc 0 ACCEPT, 1 blocked, 2 unverifiable, 3 fell through.
_fw_chain_walk() {
    local _dump="$1" _chain="$2" _port="$3" _peer="$4" _depth="$5"
    local _line="" _rc=0 _policy="" _present=""
    local -a _rules=()

    (( _depth <= 8 )) || { FW_WALK_WHY="jump depth exceeded in ${_chain}"; return 2; }

    _present="$(printf '%s\n' "${_dump}" | awk -v c="${_chain}" '
        ($1=="-N" && $2==c) || ($1=="-P" && $2==c) || ($1=="-A" && $2==c) { print "y"; exit }
        ($1==":" c) { print "y"; exit }')"
    [[ -n "${_present}" ]] || { FW_WALK_WHY="chain ${_chain} is absent from the dump"; return 2; }

    while IFS= read -r _line; do
        [[ -n "${_line}" ]] && _rules+=("${_line}")
    done < <(printf '%s\n' "${_dump}" | awk -v c="${_chain}" '$1=="-A" && $2==c')

    for _line in "${_rules[@]}"; do
        _fw_rule_eval "${_line}" "${_port}" "${_peer}"; _rc=$?
        case "${_rc}" in
            0) FW_WALK_WHY="ACCEPT by ${_line}"; return 0 ;;
            1) FW_WALK_WHY="blocked by ${_line}"; return 1 ;;
            2) FW_WALK_WHY="undecidable rule ${_line}"; return 2 ;;
            4)
                _fw_chain_walk "${_dump}" "${FW_EV_TARGET}" "${_port}" "${_peer}" $((_depth + 1))
                _rc=$?
                case "${_rc}" in
                    0|1|2) return "${_rc}" ;;
                    *) : ;;
                esac
                ;;
            5)
                # RETURN in INPUT applies the policy now; inside a user chain
                # it returns to the caller and the scan continues.
                [[ "${_chain}" == "INPUT" ]] && break
                ;;
            *) : ;;
        esac
    done

    # Both formats again: "-P INPUT DROP" from -S, ":INPUT DROP [0:0]" from
    # iptables-save. A user chain shows "-" there, which is "no policy".
    _policy="$(printf '%s\n' "${_dump}" | awk -v c="${_chain}" '
        $1=="-P" && $2==c { print $3; exit }
        $1==":" c       { print $2; exit }')"
    case "${_policy}" in
        ACCEPT)      FW_WALK_WHY="policy ACCEPT of ${_chain}"; return 0 ;;
        DROP|REJECT) FW_WALK_WHY="policy ${_policy} of ${_chain}"; return 1 ;;
        ""|"-")     return 3 ;;   # a user chain ends by returning to its caller
        *)           FW_WALK_WHY="unknown policy '${_policy}' on ${_chain}"; return 2 ;;
    esac
}

# _fw_input_verdict <dump> <port> [peer] - the decision for ONE packet.
# rc 0 ACCEPT, 1 blocked, 2 unverifiable. Sets FW_WALK_WHY either way.
_fw_input_verdict() {
    FW_WALK_WHY=""
    [[ -n "$1" ]] || { FW_WALK_WHY="the rule dump is empty"; return 2; }
    _fw_chain_walk "$1" INPUT "$2" "${3:-}" 0
}

# _fw_chain_allows_port <dump> <port> - port-only entry point.
_fw_chain_allows_port() {
    local _rc=0
    _fw_input_verdict "$1" "$2" "" || _rc=$?
    (( _rc == 0 ))
}

# _fw_peer_reaches_port <dump> <port> <peer> - the peer AND the port together,
# the only form that proves a source can reach SSH.
_fw_peer_reaches_port() {
    local _rc=0
    _fw_input_verdict "$1" "$2" "$3" || _rc=$?
    (( _rc == 0 ))
}

# _fw_verify_access <ports-csv> [peer] - did the reload keep INBOUND access?
#
# WHAT THIS PROVES: for each SSH port, against the management source when one
# is supplied, the live INPUT chain of each address family ACCEPTS a NEW TCP
# packet to that port from that source - evaluated in rule order, so an
# earlier DROP, REJECT or a jump into a dropping chain fails the check even
# when a later ACCEPT names the port.
#
# WHAT IT CANNOT PROVE: that an existing session survives (that is conntrack),
# or that a new connection really completes (only a probe from the management
# host can show that, and the server cannot make it to itself). An
# UNVERIFIABLE chain is a FAILURE, never a pass: a firewall whose behaviour
# cannot be decided has not been verified.
_fw_verify_access() {
    local _ports="$1" _peer="${2:-}" _bad=0 _p="" _dump="" _bin="" _rc=0
    local _v4peer="" _v6peer=""
    local -a _miss=()

    case "${_peer}" in
        "")  : ;;
        *:*) _v6peer="${_peer}" ;;
        *)   _v4peer="${_peer}" ;;
    esac

    # ---- IPv4 ------------------------------------------------------------
    _bin="$(_iptables_bin 2>/dev/null)" || _bin=""
    if [[ -z "${_bin}" ]]; then
        add_output_line "[FAIL] iptables not found - IPv4 access cannot be verified."
        _bad=1
    else
        _dump="$(_fw_rules_dump "${_bin}")"
        if [[ -z "${_dump}" ]]; then
            add_output_line "[FAIL] The IPv4 rule set could not be read."
            _bad=1
        else
            for _p in ${_ports//,/ }; do
                _rc=0
                _fw_input_verdict "${_dump}" "${_p}" "${_v4peer}" || _rc=$?
                case "${_rc}" in
                    0) add_output_line "[OK] IPv4 INPUT admits NEW TCP/${_p}${_v4peer:+ from ${_v4peer}}" ;;
                    1) add_output_line "[FAIL] IPv4 INPUT blocks TCP/${_p}: ${FW_WALK_WHY}"
                       _miss+=("4:${_p}") ;;
                    *) add_output_line "[FAIL] IPv4 TCP/${_p} is UNVERIFIABLE: ${FW_WALK_WHY}"
                       _miss+=("4:${_p}:unverifiable") ;;
                esac
            done
        fi
    fi

    # ---- IPv6 ------------------------------------------------------------
    _bin="$(_ip6tables_bin 2>/dev/null)" || _bin=""
    if [[ -z "${_bin}" ]]; then
        if [[ -f /proc/net/if_inet6 ]]; then
            add_output_line "[FAIL] IPv6 is active but ip6tables is missing - unverifiable."
            _bad=1
        fi
    else
        _dump="$(_fw_rules_dump "${_bin}")"
        if [[ -z "${_dump}" ]]; then
            add_output_line "[FAIL] The IPv6 rule set could not be read."
            _miss+=("6:dump")
        else
            for _p in ${_ports//,/ }; do
                _rc=0
                _fw_input_verdict "${_dump}" "${_p}" "${_v6peer}" || _rc=$?
                case "${_rc}" in
                    0) add_output_line "[OK] IPv6 INPUT admits NEW TCP/${_p}${_v6peer:+ from ${_v6peer}}" ;;
                    1) add_output_line "[FAIL] IPv6 INPUT blocks TCP/${_p}: ${FW_WALK_WHY}"
                       _miss+=("6:${_p}") ;;
                    *) add_output_line "[FAIL] IPv6 TCP/${_p} is UNVERIFIABLE: ${FW_WALK_WHY}"
                       _miss+=("6:${_p}:unverifiable") ;;
                esac
            done
        fi
    fi

    if (( ${#_miss[@]} > 0 )); then
        add_output_line "[FAIL] Inbound access not confirmed: ${_miss[*]}"
        _bad=1
    fi
    if [[ -z "${_peer}" ]]; then
        add_output_line "[INFO] No management source was supplied: this proves the PORT is"
        add_output_line "[INFO] open, not that a specific client reaches it. Source-restricted"
        add_output_line "[INFO] rules were skipped; it is pure static rule inspection."
    fi
    return "${_bad}"
}
# ---------------------------------------------------------------------------
# Independent rollback watchdog.
#
# The rollback inside configure_csf runs in the SAME process as the reload. If
# the reload drops the SSH session, that process can be killed before it ever
# reaches the rollback - so the protection it appears to offer depends on the
# very thing it is meant to protect. The watchdog removes that dependency.
#
# WHY systemd-run AND NOT A BACKGROUND SUBSHELL
#   A plain "( sleep 90; restore ) &" is still a child of this shell and lives
#   in the same session and cgroup. When the SSH channel closes, the kernel
#   sends SIGHUP to the session; with no terminal-attached process left to
#   answer it, the whole process group - including the watcher - is torn down.
#   "systemd-run --scope" would have the same flaw: a scope is still bound to
#   the caller. A TRANSIENT SERVICE puts the watcher in its own unit, own
#   cgroup, own session, reparented to PID 1, so it survives the session that
#   started it. It also gives the log a home (the journal).
#
#   The fallback when systemd-run is unavailable is "setsid" + "nohup", which
#   detaches from the terminal and the process group. It is weaker than a
#   transient unit (same cgroup, no journal entry, gone on reboot) and the
#   code says so at the point of use rather than pretending they are equal.
#
# PER-EXECUTION STATE - WHY EVERY RUN GETS ITS OWN DIRECTORY
#   The first version kept ONE shared state directory. Every marker in it was
#   therefore ambiguous: a "restored" left by run N made run N+1 exit without
#   restoring, a "confirmed" from a previous run could cancel a new one, and a
#   new run overwrote the token of a watcher that was still alive, leaving a
#   process nobody could stop. Each execution now owns
#
#       <AGENT_DIR>/fw/watch/<id>/   id = <epoch>-<pid>-<random>
#
#   holding its own snapshot reference, token, confirmation, rollback lock,
#   restored marker, logs, unit name and pid. Nothing is shared, so no run can
#   be cancelled, resurrected or silenced by the leftovers of another. The only
#   cross-execution objects are "active.lock" (which serialises two concurrent
#   configure attempts), "restore.lock" (the host-wide rollback exclusion) and
#   "latest" (a pointer for the operator, never read by a decision).
#
#   RETENTION - the two lock files are PERSISTENT and are NEVER unlinked, not
#   by cleanup, not when empty, and not to resolve contention: unlinking a
#   flock target lets a second process lock a fresh inode and breaks exclusion.
#   "latest" is overwritten by every arm and is intentionally never removed,
#   so an operator can always see which execution last armed a watchdog. It
#   carries no decision weight.
#
# CONTRACT
#   * armed BEFORE the firewall is touched, from a snapshot that already exists
#   * restores only if no explicit confirmation arrives within the timeout
#   * confirmation is a FILE in that run's directory, so it works across
#     process boundaries and cannot be confused with another run
#   * idempotent: the restore path is safe to run twice, and a late
#     confirmation after a restore does not re-apply anything
#   * logs every step to the journal (systemd) or a file (fallback)
# ---------------------------------------------------------------------------

# _fw_watch_root - the parent that holds one directory per execution.
_fw_watch_root() {
    printf '%s' "${AGENT_DIR:-/root/agent}/fw/watch"
}

# _fw_watch_new_id - unique, sortable identifier for one execution.
_fw_watch_new_id() {
    printf '%s-%s-%s' "$(date +%s 2>/dev/null || echo 0)" "$$" "${RANDOM}${RANDOM}"
}

# _fw_watch_dir - THIS shell's execution directory.
#
# Empty when this shell never armed a watchdog: callers must handle that
# rather than falling back to some other run's directory, which is exactly the
# bug the per-execution layout removes.
_fw_watch_dir() {
    printf '%s' "${FW_WATCH_DIR:-}"
}

# _fw_lock_owner <lockpath> - print "token pid started" for the current holder.
#
# INFORMATIONAL ONLY. Exclusion is the kernel's (flock) or the directory's
# (mkdir fallback), never this line. Two consequences are relied on everywhere:
#
#   * an EMPTY owner line means "held, identity not recorded yet" - it NEVER
#     means "free". Only a successful flock/mkdir proves a lock is free.
#   * the line is written AFTER the lock is held, so it can only ever lag the
#     truth by the length of one printf.
_fw_lock_owner() {
    local _f="$1"
    [[ -f "${_f}" ]] && { head -n 1 "${_f}" 2>/dev/null; return 0; }
    [[ -f "${_f}/owner" ]] && { head -n 1 "${_f}/owner" 2>/dev/null; return 0; }
    return 0
}

# In-process registry of the locks THIS shell holds:
#     FW_LOCK_FDS[<path>]    = file descriptor (flock mode only)
#     FW_LOCK_TOKENS[<path>] = the token it was taken under
#
# It is consulted BEFORE any file is opened, and that ordering is the fix for
# a real defect: configure_csf takes the single-configure slot and then arms
# the watchdog, both on active.lock. The second call used to re-open the lock
# file in TRUNCATE mode, which wiped the owner line of a lock this very
# execution already held, and the failed flock then reported "Another
# Configure CSF run is still active" - aborting a run that was healthy.
# "declare -g" is required, not cosmetic: bootstrap.sh is SOURCED from inside
# a function by the test harness (and by any caller that does the same), and a
# plain "declare -A" there creates FUNCTION-LOCAL arrays that vanish on
# return, after which the subscripts are evaluated arithmetically and a path
# like ".../restore.lock" raises "arithmetic syntax error".
if ! declare -p FW_LOCK_FDS >/dev/null 2>&1; then
    declare -gA FW_LOCK_FDS=()
    declare -gA FW_LOCK_TOKENS=()
fi

# _fw_pid_state <pid> [proc-dir] - 0 alive, 1 DEFINITELY dead, 2 undecidable.
#
# "Definitely dead" is the only state that could ever justify taking a lock
# from its recorded owner, so it must be established without inference:
#   * /proc/<pid> present  -> the process EXISTS (alive, whatever kill says;
#     a failed kill -0 is then EPERM, which means it is somebody else's and
#     very much alive),
#   * /proc/<pid> absent   -> the kernel has reaped it: dead, and a reaped
#     pid cannot be resumed,
#   * no /proc at all      -> nothing is decidable.
# A timeout is NOT evidence of death: a SIGSTOPped or merely delayed process
# is alive, resumes, and would then run a critical section another process
# had already claimed.
#
# THE SECOND ARGUMENT IS A TEST-ONLY SEAM AND THE DIRECTORY IS NOT CONFIGURABLE
# FROM THE ENVIRONMENT. Production callers pass ONE argument, so the tree read
# is the literal /proc. That matters: an inherited or exported variable (an
# FW_PROC_ROOT-style knob) could point a liveness test at /nonexistent - which
# silently turns every dead owner into "unknowable" - or at a populated tree,
# which could turn an unknown owner into "dead" and authorise a removal. An
# argument can only come from the caller's own code, so no environment can
# reach this decision. The suite passes the second argument to prove the
# no-/proc branch degrades to UNKNOWN.
_fw_pid_state() {
    local _p="$1" _pr="${2:-/proc}"
    # A pid that is not a plain positive decimal NAMES NO PROCESS. "not-a-pid"
    # and "0" must be undecidable, never dead: /proc/<garbage> is absent for
    # exactly the same reason a typo is absent, so testing it would turn a
    # malformed owner record into a "provably dead" one. The digit bound keeps
    # the arithmetic below well away from any overflow.
    [[ "${_p}" =~ ^[1-9][0-9]{0,8}$ ]] || return 2
    (( _p > 1 )) || return 2
    if [[ -d "${_pr}" ]]; then
        [[ -d "${_pr}/${_p}" ]] && return 0
        return 1
    fi
    kill -0 "${_p}" 2>/dev/null && return 0
    return 2
}

# _fw_lock_held_by_me <lockpath> - does THIS shell currently hold this path?
_fw_lock_held_by_me() {
    local _lf="$1"
    [[ -n "${_lf}" ]] || return 1
    [[ -n "${FW_LOCK_TOKENS[${_lf}]:-}" ]]
}

# _fw_lock_acquire <lockpath> <token> [max-age-seconds]
#
# REAL mutual exclusion, and the choice of primitive is deliberate:
#
#   PRIMARY - flock(1) on a persistent lock FILE. The kernel owns the
#   exclusion through the open file description, so it is atomic across
#   processes by construction, and it is released when the holder dies for
#   ANY reason (exit, SIGKILL, reboot). That removes stale-lock recovery
#   entirely: there is no window between "taken" and "recorded", because the
#   holder identity is written AFTER the kernel granted the lock. util-linux
#   ships flock on every Rocky 9 install. The lock file is NEVER deleted:
#   unlinking a flock target is the documented way to hand the same lock to
#   two processes.
#
#   FALLBACK - mkdir, for a filesystem where flock is unavailable. mkdir is
#   atomic too, but a crashed holder leaves the DIRECTORY behind and there is
#   no kernel to release it. This path therefore has NO automatic recovery:
#   removing another process's lock safely needs an atomic "remove only if it
#   is still the same owner", which the shell cannot express, and a timeout is
#   not evidence of death. It fails closed and hands the decision to an
#   operator, who is shown the primitive-specific procedure (see
#   _fw_lock_recovery_hint).
#
# rc 0 acquired by THIS shell now; 1 not available to it (a foreign holder, or
# an owner record that cannot prove otherwise); 2 already held by THIS shell.
#
# rc 2 COMES FROM EXACTLY ONE PLACE: the in-process registry below, which is
# consulted BEFORE any file is opened. A token read back from the lock file is
# NOT ownership evidence and never produces 2. Pid reuse after a crash and a
# stale owner line left by an earlier release both make a FOREIGN lock look
# like "ours" - and _fw_watch_claim treats 0 and 2 as "the slot is mine", so a
# guess here would let two configure attempts run at once.
_fw_lock_acquire() {
    # $3 is accepted for call-site compatibility only. No age bound exists:
    # age never authorises touching another execution's lock.
    local _lf="$1" _tok="$2" _max="${3:-900}" _try=0 _fd="" _empty=0
    local _own="" _otok="" _opid="" _ostart="" _now=0 _age=0 _pst=0
    [[ -n "${_lf}" && -n "${_tok}" ]] || return 1

    # ---- RE-ENTRY FIRST, BEFORE ANY FILE IS OPENED ----------------------
    # A second acquisition by the SAME execution is a supported case, not an
    # error, and it must not touch the lock file at all. Returning here keeps
    # the descriptor and the owner line exactly as the first call left them.
    if _fw_lock_held_by_me "${_lf}"; then
        if [[ "${FW_LOCK_TOKENS[${_lf}]:-}" == "${_tok}" ]]; then
            return 2
        fi
        # This shell holds the path under a DIFFERENT token. Two live owners
        # in one process is a programming error: refuse rather than pretend.
        return 1
    fi

    mkdir -p "$(dirname "${_lf}")" 2>/dev/null || true

    if command -v flock >/dev/null 2>&1; then
        # APPEND, never truncate. A FAILED attempt must leave the current
        # holder's identity readable - truncate-open destroyed it, and that
        # is what made a healthy run reject itself.
        exec {_fd}>>"${_lf}" 2>/dev/null || return 1
        if flock -n "${_fd}" 2>/dev/null; then
            # Only now, with the kernel lock held, is the identity written.
            printf '%s %s %s\n' "${_tok}" "$$" "$(date +%s 2>/dev/null || echo 0)" \
                > "${_lf}" 2>/dev/null
            FW_LOCK_FDS["${_lf}"]="${_fd}"
            FW_LOCK_TOKENS["${_lf}"]="${_tok}"
            return 0
        fi
        exec {_fd}>&- 2>/dev/null || true
        # THE KERNEL REFUSED IT, and that is the whole decision: another open
        # file description holds the lock RIGHT NOW. A token read back from the
        # file cannot override the kernel - if this shell held the lock, the
        # registry above would have answered before the descriptor was opened.
        # A matching line here is a STALE one (left by an earlier release) or
        # belongs to another process that reused our pid, so it is reported as
        # held, never as "already ours".
        FW_LOCK_BLOCKED="${_lf}"
        FW_LOCK_WHY="held by another process (the kernel refused the lock)"
        return 1
    fi

    # ---- mkdir fallback ---------------------------------------------------
    # One attempt, then a short grace for the "directory exists, owner not yet
    # written" window. Anything else FAILS CLOSED - see above.
    while (( _try < 10 )); do
        if mkdir "${_lf}" 2>/dev/null; then
            printf '%s %s %s\n' "${_tok}" "$$" "$(date +%s 2>/dev/null || echo 0)" \
                > "${_lf}/owner" 2>/dev/null
            # No descriptor in this mode, but the token still registers the
            # hold so re-entry is recognised exactly as it is under flock.
            FW_LOCK_TOKENS["${_lf}"]="${_tok}"
            return 0
        fi

        _own="$(_fw_lock_owner "${_lf}")"
        _otok=""; _opid=""; _ostart=""
        [[ -n "${_own}" ]] && read -r _otok _opid _ostart <<< "${_own}"

        # NO TOKEN SHORTCUT HERE EITHER. The directory exists, so mkdir - the
        # atomic primitive - refused us; a line inside it that happens to name
        # our token proves nothing (see the header). Re-entry is the registry's
        # answer and was already handled above.

        if [[ -z "${_otok}" ]]; then
            # A holder may be mid-acquire. Wait briefly, then give up:
            # removing it would be a guess, and a guess is how two holders
            # appear.
            _try=$(( _try + 1 ))
            sleep 0.2 2>/dev/null || sleep 1
            continue
        fi

        # ---- NO AUTOMATIC TAKEOVER IN THE FALLBACK ----------------------
        # Taking a lock from a process that is merely SLOW is indistinguishable
        # from taking it from one that is dead, unless the shell can test and
        # remove the SAME lock in one indivisible step. It cannot: every
        # "look, then remove" leaks a window in which another process removes
        # what a previous winner just created, and two holders appear.
        #
        # A guard around the removal only moves the problem: the guard needs
        # the same recovery, and recovering it by a timeout is exactly the
        # assumption that a SIGSTOPped (but alive) owner is dead. It is not.
        #
        # So this path FAILS CLOSED. The lock is preserved, the caller is told
        # which lock and which pid, and an operator decides. On the supported
        # platform flock is present, where the kernel releases a dead holder
        # by itself and none of this arises.
        FW_LOCK_BLOCKED="${_lf}/owner"
        _fw_pid_state "${_opid}"; _pst=$?
        case "${_pst}" in
            0) FW_LOCK_WHY="held by live pid ${_opid}" ;;
            1) FW_LOCK_WHY="owner pid ${_opid} is GONE (left by a crashed run)" ;;
            *) FW_LOCK_WHY="owner pid ${_opid} cannot be checked" ;;
        esac
        return 1
    done

    FW_LOCK_BLOCKED="${_lf}/owner"
    FW_LOCK_WHY="no owner recorded after ${_try} waits"
    return 1
}

# _fw_lock_owner_state <lockpath> [proc-dir] - tri-state classification.
#
#   rc 0 / FW_LOCK_OWNER_STATE=ALIVE    the recorded pid is demonstrably present
#   rc 1 / FW_LOCK_OWNER_STATE=DEAD     the recorded pid has been reaped
#   rc 2 / FW_LOCK_OWNER_STATE=UNKNOWN  ownership cannot be established
#
# UNKNOWN is NOT dead, and must never be reported as an abandoned lock. It
# covers the empty owner line that exists for an instant after a flock is
# taken and before its metadata is written, a missing lock, a host without
# /proc where liveness cannot be decided, and ANY record that does not match
# the canonical form below. All three states fail closed; only the WORDING
# differs, so an operator is never told that something is abandoned when
# nobody can prove it is.
#
# THE CANONICAL RECORD. All four writers - _fw_lock_acquire in both of its
# branches, and the generated watchdog's lock_acquire in both of its - write
# exactly this, via "printf '%s %s %s\n'":
#
#     <token> <pid> <start-epoch>      e.g.  arm-4711 4711 1765000000
#
# Three fields, one space between them, nothing else on the line. The token is
# caller-generated (arm-<pid>, tui-<token>, <epoch>-<pid>-<random>-<random>);
# the pid is "$$"; the start is "date +%s".
#
# "Exactly three" is a SAFETY property, not pedantry: a record is the only
# evidence that a pid belongs to this lock, so a record this function cannot
# fully account for must never be treated as proof of death. The pid alone is
# not enough - "token not-a-pid 1700000000" and "token 4711 1700000000 junk"
# both fail here and fall to UNKNOWN instead of authorising a removal.
#
# A pid or timestamp with a leading zero, a sign, a CR (a record edited on
# Windows), an empty field, or a fourth field is malformed. The timestamp also
# has a fixed sanity floor: "date +%s" cannot return 0 on a host whose clock
# works, so 0 (the "|| echo 0" fallback) is not a plausible start time, and
# nothing below 2001-09-09 is either. The floor is a CONSTANT, never "now":
# classification must not depend on the clock, and it does not.
FW_LOCK_OWNER_STATE="UNKNOWN"
FW_LOCK_OWNER_PID=""
FW_LOCK_OWNER_RECORD=""
_fw_lock_owner_state() {
    local _lf="$1" _pr="${2:-/proc}" _own="" _tok="" _pid="" _start="" _extra="" _pst=0
    FW_LOCK_OWNER_STATE="UNKNOWN"
    FW_LOCK_OWNER_PID=""
    FW_LOCK_OWNER_RECORD=""
    [[ -e "${_lf}" ]] || return 2
    _own="$(_fw_lock_owner "${_lf}")"
    # The raw record is published so a caller can SHOW the operator what was
    # classified, instead of classifying and then printing something else.
    FW_LOCK_OWNER_RECORD="${_own}"
    [[ -n "${_own}" ]] || return 2

    # ---- the record itself, before any liveness claim ---------------------
    _tok=""; _pid=""; _start=""; _extra=""
    # read, never "set --": a tampered record must not be glob-expanded, and
    # -r keeps a backslash literal.
    read -r _tok _pid _start _extra <<< "${_own}"
    # Exactly three non-empty fields, no fourth: "<token> <pid> <start>".
    [[ -n "${_tok}" && -n "${_pid}" && -n "${_start}" && -z "${_extra}" ]] || return 2
    # Token: what the writers produce, and nothing that could look like a path,
    # a glob, an option or shell syntax.
    [[ "${_tok}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ ]] || return 2
    # PID: canonical positive decimal, no leading zero, bounded, and > 1.
    [[ "${_pid}" =~ ^[1-9][0-9]{0,8}$ ]] || return 2
    (( _pid > 1 )) || return 2
    # Start time: canonical positive decimal, and not the "|| echo 0" fallback.
    [[ "${_start}" =~ ^[1-9][0-9]{0,11}$ ]] || return 2
    (( _start >= 1000000000 )) || return 2

    FW_LOCK_OWNER_PID="${_pid}"
    # _fw_pid_state reports a STATUS, not output: compare the status.
    _fw_pid_state "${_pid}" "${_pr}"; _pst=$?
    case "${_pst}" in
        0) FW_LOCK_OWNER_STATE="ALIVE"; return 0 ;;
        1) FW_LOCK_OWNER_STATE="DEAD";  return 1 ;;
        *) FW_LOCK_OWNER_STATE="UNKNOWN"; return 2 ;;
    esac
}

# _fw_lock_recovery_hint <lockpath> - tell the operator what they may SAFELY do.
#
# Two decisions, in this order, and BOTH must pass before a removal command is
# printed:
#
#   1. WHICH PRIMITIVE. The advice is opposite, and giving one command for both
#      was a real defect: deleting the lock path is correct for the mkdir
#      fallback and catastrophic for a flock target, because unlinking the file
#      lets the next process lock a fresh inode while the current holder still
#      holds the old one.
#   2. WHICH OWNERSHIP. Only a demonstrably DEAD owner may be removed. ALIVE
#      (including a SIGSTOPped process) and UNKNOWN both print NO removal
#      command at all - printing one from a non-empty owner record was the
#      second defect, because "partial-token" is not a process and a malformed
#      pid is absent from /proc for the wrong reason.
#
# So the classification comes from _fw_lock_owner_state, the same helper the
# acquire path and the rollback path use, and the only removal command this
# function can emit is the DEAD branch's `[ -d ]`-guarded one.
#
# The optional second argument is _fw_pid_state's test-only proc-dir seam,
# forwarded unchanged; production passes ONE argument and therefore reads the
# real /proc.
_fw_lock_recovery_hint() {
    local _lf="$1" _pr="${2:-/proc}" _st=0
    if [[ -d "${_lf}" ]]; then
        add_output_line "[INFO] ${_lf} is a DIRECTORY: the mkdir fallback."
        add_output_line "[INFO] Used only where util-linux flock is missing."
        _fw_lock_owner_state "${_lf}" "${_pr}"; _st=$?
        if [[ -n "${FW_LOCK_OWNER_RECORD}" ]]; then
            add_output_line "[INFO] Owner record: ${FW_LOCK_OWNER_RECORD}"
        else
            add_output_line "[INFO] Owner record is missing or empty."
        fi
        case "${_st}" in
            0)
                add_output_line "[INFO] Owner pid ${FW_LOCK_OWNER_PID} is ALIVE: the lock is still held, so do NOT remove it."
                add_output_line "[INFO] A suspended process still exists (state T) and may resume, so a quiet ps"
                add_output_line "[INFO] is no proof of death. Wait for it to finish, or stop it deliberately."
                add_output_line "[INFO]   ps -o pid,stat,cmd -p ${FW_LOCK_OWNER_PID}"
                ;;
            1)
                add_output_line "[INFO] Owner pid ${FW_LOCK_OWNER_PID} is DEAD: /proc/${FW_LOCK_OWNER_PID} is absent, so the kernel"
                add_output_line "[INFO] reaped it and it cannot still hold the lock."
                add_output_line "[INFO] Confirm with (it must print nothing):"
                add_output_line "[INFO]   ps -o pid,stat,cmd -p ${FW_LOCK_OWNER_PID}"
                add_output_line "[INFO] Then remove THAT DIRECTORY. The [ -d ] guard makes this a no-op if the"
                add_output_line "[INFO] path is not a directory:"
                add_output_line "[INFO]   [ -d '${_lf}' ] && rm -rf '${_lf}'"
                ;;
            *)
                add_output_line "[INFO] Ownership is UNKNOWN: the record does not name a process that can be checked."
                add_output_line "[INFO] UNKNOWN is NOT dead: an empty record also exists for an instant between"
                add_output_line "[INFO] taking the lock and recording its owner, and a malformed one names no"
                add_output_line "[INFO] process at all. Removing it would be a guess that can give the lock to two"
                add_output_line "[INFO] processes at once."
                add_output_line "[INFO] Do NOT remove it. Re-check in a moment; if it persists, inspect the command"
                add_output_line "[INFO] by hand before doing anything."
                ;;
        esac
        return 0
    fi
    if [[ -e "${_lf}" ]]; then
        add_output_line "[INFO] ${_lf} is a REGULAR FILE: the flock target used on Rocky Linux 9."
        add_output_line "[INFO] NEVER delete it. The kernel releases the lock when the holder exits, so a"
        add_output_line "[INFO] surviving file is NOT evidence of a stuck run, and unlinking it would let"
        add_output_line "[INFO] another process lock a DIFFERENT inode at the same path - two holders."
        add_output_line "[INFO] If this seems stuck, inspect the owning process; do not touch the file."
        return 0
    fi
    add_output_line "[INFO] No lock file or directory is present at ${_lf}."
    return 0
}

# _fw_release_name <lockpath> - the PRIVATE name a release reserves.
# A function, not inline text, so a test can force a collision by overriding
# it - the same seam convention as _fw_lock_owner, and never an
# environment variable that could change production behaviour.
_fw_release_name() {
    printf '%s.releasing.%s.%s%s' "$1" "$$" "${RANDOM}" "${RANDOM}"
}

# _fw_lock_release <lockpath> <token> - release ONLY what this shell acquired.
#
# rc 0 released (or there was nothing of ours to release), 1 this shell does
# NOT hold that path and NOTHING was touched. The token argument can only
# narrow a release the registry already authorises; it never widens one.
_fw_lock_release() {
    local _lf="$1" _tok="$2" _fd=""
    [[ -n "${_lf}" ]] || return 0

    # ---- held through a registered descriptor ---------------------------
    if _fw_lock_held_by_me "${_lf}"; then
        if [[ -n "${_tok}" && "${FW_LOCK_TOKENS[${_lf}]:-}" != "${_tok}" ]]; then
            # NOT our token: releasing would hand someone else's lock away.
            return 1
        fi
        _fd="${FW_LOCK_FDS[${_lf}]:-}"
        if [[ -n "${_fd}" ]]; then
            # flock mode: closing the descriptor is the release.
            flock -u "${_fd}" 2>/dev/null || true
            exec {_fd}>&- 2>/dev/null || true
        elif [[ -d "${_lf}" ]]; then
            # mkdir fallback: the DIRECTORY is the lock, so removing it is
            # the release - but ONLY the directory this process took.
            #
            # A check followed by "rm -rf" is a TOCTOU: the path can be
            # replaced in between, and the delete then destroys the NEW
            # owner's lock. So the directory is RENAMED first (rename(2) is
            # atomic): once it carries a private name, nobody can replace
            # what is being inspected, and the original path is either free
            # or belongs to somebody new. The private name is RESERVED with
            # mkdir, which is exclusive, so the rename cannot replace an
            # object somebody else created there. Only that private name is
            # ever deleted, and only after its record proved it is ours.
            local _own="" _otok="" _rel=""
            # BEFORE MOVING ANYTHING: does the record still name this
            # process? If not, the directory is not ours to move - moving it
            # would free the path while its owner still believes it holds the
            # lock, and the next process would acquire it too. Leave it
            # exactly where it is.
            _own="$(_fw_lock_owner "${_lf}")"
            [[ -n "${_own}" ]] && read -r _otok _ <<< "${_own}"
            if [[ "${_otok}" != "${FW_LOCK_TOKENS[${_lf}]:-}" ]]; then
                add_output_line "[FAIL] The lock at ${_lf} no longer names this process:"
                add_output_line "[FAIL]   ${_own:-no owner recorded}"
                add_output_line "[INFO] It is left in place: it may still be held by that owner."
                return 1
            fi
            _rel="$(_fw_release_name "${_lf}")"
            if ! mkdir "${_rel}" 2>/dev/null; then
                add_output_line "[FAIL] Could not reserve the private release path: ${_rel}"
                add_output_line "[FAIL] Nothing was deleted; the lock is left in place."
                return 1
            fi
            if ! mv -T "${_lf}" "${_rel}/lock" 2>/dev/null; then
                # Nothing was moved, so nothing may be deleted. A path
                # that is already gone leaves no hold to keep.
                rmdir "${_rel}" 2>/dev/null || true
                [[ -e "${_lf}" ]] || unset "FW_LOCK_TOKENS[${_lf}]" 2>/dev/null || true
                return 1
            fi
            _own="$(_fw_lock_owner "${_rel}/lock")"
            [[ -n "${_own}" ]] && read -r _otok _ <<< "${_own}"
            if [[ "${_otok}" != "${FW_LOCK_TOKENS[${_lf}]:-}" ]]; then
                # We moved somebody else's directory. It is NEVER renamed
                # back: rename REPLACES an existing EMPTY directory, so a
                # process that acquired the path in that window would lose
                # its fresh lock. The path is RE-OCCUPIED instead with
                # mkdir - the one atomic, no-replace primitive - and the
                # displaced record is put back into it. Best effort, not a
                # guarantee: if somebody already holds the path, the lock
                # is preserved under the private name and reported.
                if mkdir "${_lf}" 2>/dev/null; then
                    if mv -f "${_rel}/lock/owner" "${_lf}/owner" 2>/dev/null; then
                        rmdir "${_rel}/lock" 2>/dev/null || true
                        rmdir "${_rel}" 2>/dev/null || true
                        add_output_line "[WARN] The lock at ${_lf} did not name this process;"
                        add_output_line "[WARN] its record was put back and it is NOT released."
                    else
                        add_output_line "[FAIL] Could not restore the displaced record."
                        add_output_line "[FAIL] It is preserved at ${_rel}/lock"
                    fi
                else
                    add_output_line "[FAIL] The lock at ${_lf} was not ours and the path"
                    add_output_line "[FAIL] was taken again: it is preserved at ${_rel}/lock"
                fi
                unset "FW_LOCK_TOKENS[${_lf}]" 2>/dev/null || true
                return 1
            fi
            rm -rf "${_rel}" 2>/dev/null || true
        fi
        unset "FW_LOCK_FDS[${_lf}]" 2>/dev/null || true
        unset "FW_LOCK_TOKENS[${_lf}]" 2>/dev/null || true
        # The lock FILE stays. Unlinking a flock target lets the next process
        # lock a fresh inode while this one still holds the old one, which is
        # exactly how two holders appear.
        return 0
    fi

    # ---- NOT held by this shell: NOTHING may be removed ------------------
    # The token in the owner record is NOT ownership evidence. Pid reuse, a
    # stale line left behind by an earlier release, and a hand-edited record
    # can all spell our token, and removing the directory on that basis hands
    # a lock somebody else holds to the next process. A REGULAR FILE is a
    # flock target and is never unlinked at all. So: report not-ours, touch
    # nothing, and leave the decision where it belongs - with an operator.
    [[ -e "${_lf}" ]] || return 0
    return 1
}

# _fw_watch_live_elsewhere - the first execution directory whose watcher is
# still alive, described for the operator, or nothing.
_fw_watch_live_elsewhere() {
    local _root="" _d="" _pid="" _mine="${FW_WATCH_DIR:-}"
    _root="$(_fw_watch_root)"
    [[ -d "${_root}" ]] || return 0
    while IFS= read -r _d; do
        [[ -n "${_d}" && -d "${_d}" ]] || continue
        [[ "${_d}" == "${_mine}" ]] && continue
        _pid="$(cat "${_d}/watch.pid" 2>/dev/null)"
        [[ "${_pid}" =~ ^[0-9]+$ ]] || continue
        if kill -0 "${_pid}" 2>/dev/null; then
            printf '%s (pid %s)' "${_d##*/}" "${_pid}"
            return 0
        fi
    done < <(find "${_root}" -mindepth 1 -maxdepth 1 -type d -name '*-*-*' 2>/dev/null | sort)
    return 0
}

# _fw_watch_armed_elsewhere - rc 0 when another live watcher exists.
_fw_watch_armed_elsewhere() {
    [[ -n "$(_fw_watch_live_elsewhere)" ]]
}

# _fw_watch_reap - drop execution directories that are conclusively finished.
#
# Only a directory that carries an "ended" marker (written when the watcher
# exited on its own, the restore finished, or the run was disarmed and the
# watcher proven gone) is removed. Anything else - a failed startup, a partial
# rollback, a crashed watcher - is KEPT, because that directory is the only
# record of what happened.
_fw_watch_reap() {
    local _root="" _d="" _keep=5 _i=0 _n=0
    local -a _done=()
    _root="$(_fw_watch_root)"
    [[ -d "${_root}" ]] || return 0

    while IFS= read -r _d; do
        [[ -n "${_d}" && -d "${_d}" ]] || continue
        [[ -f "${_d}/ended" ]] && _done+=("${_d}")
    done < <(find "${_root}" -mindepth 1 -maxdepth 1 -type d -name '*-*-*' 2>/dev/null | sort)

    _n=${#_done[@]}
    (( _n > _keep )) || return 0
    for (( _i = 0; _i < _n - _keep; _i++ )); do
        rm -rf "${_done[_i]}" 2>/dev/null
    done
    return 0
}

# _fw_watch_arm <snapshot-dir> <timeout-seconds> - start the independent watcher.
#
# Returns 0 only when the watcher is demonstrably detached AND alive. Printing
# "watchdog armed" without proof is the failure mode this function exists to
# avoid.
_fw_watch_arm() {
    local _snap="$1" _timeout="${2:-120}" _id="${3:-}" _root="" _dir="" _token="" _script=""
    local _lrc=0 _ok=0
    local _unit="" _mode="" _out=""

    _root="$(_fw_watch_root)"
    mkdir -p "${_root}" 2>/dev/null || return 1

    # ---- one configure attempt at a time ---------------------------------
    # Two concurrent attempts would both snapshot, both write csf.conf and
    # both reload. The loser here is turned away BEFORE it touches anything.
    _fw_lock_acquire "${_root}/active.lock" "arm-$$" 900 || _lrc=$?
    # rc 0: granted to this shell now. rc 2: this shell ALREADY holds it - an
    # answer that comes only from the in-process registry, but it is re-proved
    # here, so no future disk-token shortcut can turn "a line in the file
    # spells our name" into a claimed slot.
    _ok=0
    (( _lrc == 0 )) && _ok=1
    (( _lrc == 2 )) && _fw_lock_held_by_me "${_root}/active.lock" && _ok=1
    if (( _ok == 0 )); then
        add_output_line "[FAIL] Another Configure CSF run is still active or a lock was left behind:"
        [[ -n "${FW_LOCK_WHY:-}" ]] && add_output_line "[INFO]   ${FW_LOCK_WHY}"
        add_output_line "[INFO] No lock is ever removed automatically: what you may do"
        add_output_line "[INFO] is decided by the primitive and by the owner's state."
        _fw_lock_recovery_hint "${_root}/active.lock"
        return 1
    fi

    # NO SECOND WATCHDOG ON THE SAME HOST. Separate directories satisfy
    # "no new execution may overwrite another one's state", but not "no new
    # execution may interfere with one that is still alive": two watchers
    # pointing at different snapshots would both decide to restore. The
    # single-configure lock cannot carry this alone, because a crashed run
    # must stay recoverable - so the WATCHER PROCESS is checked directly.
    if _fw_watch_armed_elsewhere; then
        add_output_line "[FAIL] A rollback watchdog from an earlier run is still alive:"
        add_output_line "[INFO]   $(_fw_watch_live_elsewhere)"
        add_output_line "[INFO] Arming a second watcher would give two processes the rollback."
        add_output_line "[INFO] Wait for it to finish, or stop it: systemctl stop <unit>"
        _fw_lock_release "${_root}/active.lock" "arm-$$"
        return 1
    fi

    _fw_watch_reap

    [[ -n "${_id}" ]] || _id="$(_fw_watch_new_id)"
    _dir="${_root}/${_id}"
    mkdir -p "${_dir}" 2>/dev/null || { _fw_lock_release "${_root}/active.lock" "arm-$$"; return 1; }

    # A fresh token per execution: the watcher only accepts the token it was
    # armed with, and it lives in THIS directory, so a token from any other run
    # is not even visible to it.
    _token="${_id}-${RANDOM}"
    printf '%s\n' "${_token}" > "${_dir}/watch.token" 2>/dev/null \
        || { rm -rf "${_dir}"; _fw_lock_release "${_root}/active.lock" "arm-$$"; return 1; }
    printf '%s\n' "${_snap}"  > "${_dir}/watch.snapshot" 2>/dev/null
    printf '%s\n' "$$"        > "${_dir}/watch.owner"    2>/dev/null
    printf '%s\n' "${_token}" > "${_root}/latest"        2>/dev/null || true

    # The watcher body. Deliberately a standalone FILE: systemd-run cannot
    # carry a shell function, and a file is auditable by the operator.
    _script="${_dir}/restore-watchdog.sh"
    cat > "${_script}" << 'FWWD'
#!/bin/bash
# IceWarp agent firewall rollback watchdog. Written by bootstrap.sh.
# Arguments: <snapshot-dir> <state-dir> <token> <timeout>
#
# Everything below is self-contained on purpose: this file runs as its own
# unit, so it cannot call anything from bootstrap.sh.
set -u
snap="$1"; state="$2"; token="$3"; timeout="$4"
# ONE rollback lock for the whole host, shared with the interactive path and
# with any OLDER watchdog that is still alive. A per-execution lock would let
# two runs restore the tables concurrently, which is the race it exists to
# prevent.
lock="${state%/*}/restore.lock"


log() { printf '[fw-watchdog] %s\n' "$*" ; }

log "armed: snapshot=${snap} state=${state} timeout=${timeout}s token=${token}"

confirmation() {
    [ -r "${state}/confirmed" ] || return 1
    [ "$(cat "${state}/confirmed" 2>/dev/null)" = "${token}" ]
}

# --- atomic rollback lock ---------------------------------------------------
# The owner file carries the token, the pid and the start time, so a lock can
# be IDENTIFIED. It is never removed automatically: on flock the kernel
# releases a dead holder, and in the mkdir fallback an automatic takeover
# cannot be made race-free, so that path fails closed and says which lock and
# which pid are in the way.
# release_name <lockpath> - the private name a release reserves. mkdir on it
# is exclusive, so the rename that follows can never replace a foreign object.
release_name() { printf '%s.releasing.%s.%s%s' "$1" "$$" "${RANDOM}" "${RANDOM}"; }

lock_owner() {
    # Two forms: a FILE when flock is the primitive, a DIRECTORY with an
    # owner inside when the mkdir fallback is in use. Reading only one of
    # them makes release silently skip and leaves a lock nobody can reuse.
    # The path is an ARGUMENT so a release can ask about the private name it
    # moved the lock to, not only about ${lock}.
    local _p="${1:-${lock}}"
    [ -f "${_p}" ] && { head -n 1 "${_p}" 2>/dev/null; return 0; }
    [ -f "${_p}/owner" ] && { head -n 1 "${_p}/owner" 2>/dev/null; return 0; }
    return 0
}

# pid_state <pid> [proc-dir] - 0 alive, 1 DEFINITELY dead, 2 undecidable.
#
# Mirrors the main implementation exactly. A pid that is not a plain positive
# decimal NAMES NO PROCESS: "not-a-pid" must be undecidable, never dead, even
# though /proc/not-a-pid is absent for exactly the same reason a typo is.
#
# The second argument is the MAIN implementation's test-only seam and nothing
# else: this script passes ONE argument, so it always reads the real /proc. It
# is not an environment variable on purpose - an inherited or exported knob
# could point a liveness test at an empty tree and turn an unknown owner into
# a "proven dead" one.
pid_state() {
    local _p="$1" _pr="${2:-/proc}"
    case "${_p}" in ''|*[!0-9]*) return 2 ;; esac
    case "${_p}" in 0*) return 2 ;; esac
    [ "${#_p}" -le 9 ] || return 2
    [ "${_p}" -gt 1 ] 2>/dev/null || return 2
    if [ -d "${_pr}" ]; then
        [ -d "${_pr}/${_p}" ] && return 0
        return 1
    fi
    kill -0 "${_p}" 2>/dev/null && return 0
    return 2
}

# lock_owner_state [proc-dir] - ALIVE / DEAD / UNKNOWN for the recorded owner,
# classified exactly as the main implementation does it. Sets OWNER_STATE,
# OWNER_PID and OWNER_RECORD.
#
# THE CANONICAL RECORD is the one this script and bootstrap.sh both write:
#
#     <token> <pid> <start-epoch>\n          e.g.  arm-4711 4711 1765000000
#
# exactly three fields, one space between them. Anything else - a missing
# field, a fourth field, a token that is not the shape the writers produce, a
# pid or timestamp with a leading zero or a sign, the "|| echo 0" timestamp -
# is UNKNOWN, and NEVER dead: the record is the only evidence tying a pid to
# this lock, so a record that cannot be fully accounted for cannot be used to
# authorise a removal. The timestamp floor is a constant, never "now", so the
# classification does not depend on the clock.
OWNER_STATE="UNKNOWN"; OWNER_PID=""; OWNER_RECORD=""
lock_owner_state() {
    local _pr="${1:-/proc}" _o="" _tok="" _pid="" _start="" _extra="" _st=0
    OWNER_STATE="UNKNOWN"; OWNER_PID=""; OWNER_RECORD=""
    _o="$(lock_owner)"
    OWNER_RECORD="${_o}"
    [ -n "${_o}" ] || return 2
    _tok=""; _pid=""; _start=""; _extra=""
    read -r _tok _pid _start _extra <<< "${_o}" || true
    # Exactly three non-empty fields, no fourth.
    [ -n "${_tok}" ] && [ -n "${_pid}" ] && [ -n "${_start}" ] && [ -z "${_extra}" ] || return 2
    # Token: <alnum><alnum . _ -> and at most 128 characters.
    case "${_tok}" in ''|*[!A-Za-z0-9._-]*) return 2 ;; esac
    case "${_tok}" in [A-Za-z0-9]*) : ;; *) return 2 ;; esac
    [ "${#_tok}" -le 128 ] || return 2
    # PID: canonical positive decimal, no leading zero, bounded, and > 1.
    case "${_pid}" in ''|*[!0-9]*) return 2 ;; esac
    case "${_pid}" in 0*) return 2 ;; esac
    [ "${#_pid}" -le 9 ] || return 2
    [ "${_pid}" -gt 1 ] 2>/dev/null || return 2
    # Start time: canonical positive decimal, not the "|| echo 0" fallback.
    case "${_start}" in ''|*[!0-9]*) return 2 ;; esac
    case "${_start}" in 0*) return 2 ;; esac
    [ "${#_start}" -le 12 ] || return 2
    [ "${_start}" -ge 1000000000 ] 2>/dev/null || return 2

    pid_state "${_pid}" "${_pr}"; _st=$?
    [ "${_st}" -eq 2 ] && return 2
    OWNER_PID="${_pid}"
    if [ "${_st}" -eq 0 ]; then OWNER_STATE="ALIVE"; return 0; fi
    OWNER_STATE="DEAD"; return 1
}

# lock_hint - what the operator may SAFELY do, decided by the PRIMITIVE and by
# a PROVEN owner state.
#
# The two primitives need OPPOSITE advice: a flock target must never be
# unlinked, because the kernel releases it and unlinking lets another process
# lock a fresh inode at the same path. The fallback DIRECTORY may be removed,
# but ONLY when the recorded owner is demonstrably DEAD. An ALIVE (including
# SIGSTOPped) or UNKNOWN owner produces NO removal command at all.
#
# The optional argument is lock_owner_state's test-only proc-dir seam and is
# forwarded unchanged; lock_acquire calls this with NO argument.
lock_hint() {
    local _pr="${1:-/proc}" _st=0
    if [ -d "${lock}" ]; then
        log "${lock} is a DIRECTORY: the mkdir fallback."
        log "Used only where util-linux flock is missing."
        lock_owner_state "${_pr}"; _st=$?
        if [ -n "${OWNER_RECORD}" ]; then
            log "Owner record: ${OWNER_RECORD}"
        else
            log "Owner record is missing or empty."
        fi
        case "${_st}" in
            0)
                log "Owner pid ${OWNER_PID} is ALIVE: the lock is still held, so do NOT remove it."
                log "A suspended process still exists (state T) and may resume, so a quiet ps"
                log "is no proof of death. Wait for it to finish, or stop it deliberately."
                log "  ps -o pid,stat,cmd -p ${OWNER_PID}"
                ;;
            1)
                log "Owner pid ${OWNER_PID} is DEAD: /proc/${OWNER_PID} is absent, so the kernel"
                log "reaped it and it cannot still hold the lock."
                log "Confirm with (it must print nothing):"
                log "  ps -o pid,stat,cmd -p ${OWNER_PID}"
                log "Then remove THAT DIRECTORY. The [ -d ] guard makes this a no-op if the"
                log "path is not a directory:"
                log "  [ -d '${lock}' ] && rm -rf '${lock}'"
                ;;
            *)
                log "Ownership is UNKNOWN: the record does not name a process that can be checked."
                log "UNKNOWN is NOT dead: an empty record also exists for an instant between"
                log "taking the lock and recording its owner, and a malformed one names no"
                log "process at all. Removing it would be a guess that can give the lock to two"
                log "processes at once."
                log "Do NOT remove it. Re-check in a moment; if it persists, inspect the command"
                log "by hand before doing anything."
                ;;
        esac
    elif [ -e "${lock}" ]; then
        log "${lock} is a REGULAR FILE: the flock target used on Rocky Linux 9."
        log "NEVER delete it. The kernel releases the lock when the holder exits, so a"
        log "surviving file is NOT evidence of a stuck run, and unlinking it would let"
        log "another process lock a DIFFERENT inode at the same path - two holders."
        log "If this seems stuck, inspect the owning process; do not touch the file."
    else
        log "No lock file or directory is present at ${lock}."
    fi
}

# EXCLUSION IS THE KERNEL'S JOB. flock(1) on a persistent lock FILE is
# atomic across processes and is released when the holder dies for any
# reason, so there is no stale-lock case to recover from and no window
# between "taken" and "recorded". The identity line is written only AFTER
# the kernel granted the lock, so it can never describe a lock nobody holds.
# The file is never deleted: unlinking a flock target is how the same lock
# ends up held by two processes.
#
# LOCK_HELD is THIS PROCESS'S PROOF that it took the lock, set only by a
# successful acquisition and cleared by lock_release. rc 2 ("already mine")
# comes from it and from nowhere else: a token read back from the owner record
# is a NAME, not a fact - a previous holder, a reused pid or a hand-edited
# record can all spell ours, and acting on that would let this process restore
# beside the process that really holds the rollback lock.
LOCK_HELD=0

lock_acquire() {
    local own otok opid ostart now age tries=0 empty=0 fd="" lst=0
    # Already held by THIS process: answerable without reading anything.
    [ "${LOCK_HELD}" -eq 1 ] && return 2
    if command -v flock >/dev/null 2>&1; then
        # APPEND, never truncate: a FAILED attempt must leave the current
        # holder's identity readable instead of wiping it.
        exec {fd}>>"${lock}" 2>/dev/null || return 1
        if flock -n "${fd}" 2>/dev/null; then
            printf '%s %s %s\n' "${token}" "$$" "$(date +%s 2>/dev/null || echo 0)" \
                > "${lock}" 2>/dev/null
            LOCK_FD="${fd}"
            LOCK_HELD=1
            return 0
        fi
        exec {fd}>&- 2>/dev/null || true
        # THE KERNEL REFUSED IT, and nothing in the file can overrule that:
        # if this process held the lock, LOCK_HELD would have answered above.
        # A matching token here is a stale line or another process's reused
        # pid, so it is reported as held - never as "already ours".
        log "rollback lock held by another process (the kernel refused it) - standing down"
        return 1
    fi

    while [ "${tries}" -lt 40 ]; do
        if mkdir "${lock}" 2>/dev/null; then
            printf '%s %s %s\n' "${token}" "$$" "$(date +%s 2>/dev/null || echo 0)" \
                > "${lock}/owner" 2>/dev/null
            LOCK_HELD=1
            return 0
        fi
        own="$(lock_owner)"; otok=""; opid=""; ostart=""
        # read, not "set --": a tampered record must not be glob-expanded.
        if [ -n "${own}" ]; then read -r otok opid ostart <<< "${own}" || true; fi
        # NO TOKEN SHORTCUT. mkdir - the atomic primitive - refused us, so the
        # directory belongs to somebody else; a line inside it that spells our
        # token proves nothing (see LOCK_HELD above). Re-entry was answered
        # before this loop was ever entered.
        # "Directory exists, owner not yet written": give it a short grace
        # period, then FAIL CLOSED rather than guess.
        if [ -z "${otok}" ]; then
            empty=$((empty + 1))
            if [ "${empty}" -lt 10 ]; then
                sleep 0.2 2>/dev/null || sleep 1
                tries=$((tries + 1))
                continue
            fi
            log "rollback lock ownership UNKNOWN: no owner recorded - refusing to take it over"
            lock_hint
            return 1
        fi
        # ---- NO AUTOMATIC TAKEOVER IN THE FALLBACK ----------------------
        # Taking a lock from a merely SLOW process is indistinguishable from
        # taking it from a dead one unless the same lock can be tested and
        # removed in one indivisible step, which the shell cannot do. A guard
        # around the removal only moves the problem: the guard needs the same
        # recovery, and recovering it by a TIMEOUT assumes a SIGSTOPped but
        # alive owner is dead. It is not, and it would resume and restore
        # beside the process that took over.
        #
        # So this refuses. flock, which is what Rocky 9 provides, has none of
        # this: the kernel releases a dead holder itself.
        #
        # TRI-STATE, all failing closed, and the CLASSIFICATION IS THE SAME ONE
        # THE MAIN IMPLEMENTATION USES. Testing /proc/<pid> directly was wrong:
        # a malformed record ("token not-a-pid 1700000000") has no /proc entry
        # for the same reason a typo has none, so it fell into the DEAD branch
        # and this process was told to remove a lock nobody could prove was
        # abandoned. lock_owner_state validates the record first and answers
        # UNKNOWN for anything that does not name a real process.
        lock_owner_state; lst=$?
        case "${lst}" in
            0) log "rollback lock held by LIVE pid ${OWNER_PID} - standing down" ;;
            1) log "rollback lock owner pid ${OWNER_PID} is DEAD - not taking it over"
               lock_hint ;;
            *) log "rollback lock ownership UNKNOWN - refusing to take it over"
               lock_hint ;;
        esac
        return 1
    done
    # The lock directory existed through the whole grace period and never
    # produced an owner: fail closed, and say WHY without guessing.
    log "rollback lock ownership UNKNOWN: no owner recorded - refusing to take it over"
    lock_hint
    return 1
}

# Release only OUR hold. The flock is dropped by closing our descriptor, and
# the DIRECTORY is removed only when THIS PROCESS took it - LOCK_HELD - and the
# record still names its token. A matching token alone is permission to NOTHING:
# it is a name that a previous holder, a reused pid or a hand-edited record can
# spell just as easily.
lock_release() {
    local own="" otok="" rel=""
    if [ -n "${LOCK_FD:-}" ]; then
        flock -u "${LOCK_FD}" 2>/dev/null || true
        exec {LOCK_FD}>&- 2>/dev/null || true
        LOCK_FD=""
        LOCK_HELD=0
        return 0
    fi
    # ---- nothing acquired by THIS process --------------------------------
    # Nothing on disk means there is nothing to release, and that is not an
    # error. A lock that EXISTS is somebody else's (or a name we cannot prove
    # we created), so the attempt is reported as not-ours and nothing is
    # touched - a matching token included.
    if [ "${LOCK_HELD}" -ne 1 ]; then
        [ -e "${lock}" ] || return 0
        return 1
    fi

    # ---- a REGULAR FILE is a flock target we do not hold -----------------
    # It is never unlinked (that would let the next process lock a fresh
    # inode), and the attempt is REPORTED as not-ours rather than silently
    # reported as success.
    [ -d "${lock}" ] || return 1

    # RENAME FIRST - the same rule as the main implementation: a check
    # followed by a recursive delete can destroy a directory that was
    # replaced in between. The private name is reserved with mkdir
    # (exclusive), so the
    # rename cannot replace a foreign object, and only that private name is
    # ever deleted - after its record proved it is ours.
    # BEFORE MOVING ANYTHING: the record must still name this execution.
    # Moving a foreign directory would free the path while its owner still
    # believes it holds the lock.
    own="$(lock_owner)"
    if [ -n "${own}" ]; then read -r otok _ <<< "${own}" || true; fi
    if [ "${otok}" != "${token}" ]; then
        log "rollback lock release: the record does not name this execution - leaving it"
        return 1
    fi
    rel="$(release_name "${lock}")"
    if ! mkdir "${rel}" 2>/dev/null; then
        log "rollback lock release: private path exists (${rel}) - nothing deleted"
        return 1
    fi
    if ! mv -T "${lock}" "${rel}/lock" 2>/dev/null; then
        rmdir "${rel}" 2>/dev/null || true
        [ -e "${lock}" ] || LOCK_HELD=0
        return 1
    fi
    own="$(lock_owner "${rel}/lock")"
    if [ -n "${own}" ]; then read -r otok _ <<< "${own}" || true; fi
    # The record must still name this execution; otherwise the lock is no
    # longer ours: put it back, never delete it.
    if [ "${otok}" != "${token}" ]; then
        # Never renamed back: rename REPLACES an empty directory, so a lock
        # acquired in that window would be destroyed. Re-occupy the path
        # with mkdir (atomic, no-replace) and put the record back. Best
        # effort: if the path is already held, preserve and report.
        if mkdir "${lock}" 2>/dev/null; then
            if mv -f "${rel}/lock/owner" "${lock}/owner" 2>/dev/null; then
                rmdir "${rel}/lock" 2>/dev/null || true
                rmdir "${rel}" 2>/dev/null || true
                log "WARN: the lock did not name this execution; its record was put back"
            else
                log "FAIL: could not restore the displaced record - it is at ${rel}/lock"
            fi
        else
            log "FAIL: the lock was not ours and the path was taken again"
            log "FAIL: it is preserved at ${rel}/lock - move it back by hand"
        fi
        LOCK_HELD=0
        return 1
    fi
    rm -rf "${rel}" 2>/dev/null || true
    LOCK_HELD=0
    return 0
}

# finish - mark this execution concluded and drop OUR lock.
#
# The release status is REPORTED, never propagated: every caller does
# "finish; exit N" with an explicit N, and a lock that could not be released
# must not turn a completed rollback into a failure - nor hide a failed one.
# The reason is logged so a lock left behind stays diagnosable.
finish() {
    : > "${state}/ended" 2>/dev/null
    # Only report a release the process could have performed: a run that never
    # took the lock (confirmed in time, already restored) has nothing to drop,
    # and saying otherwise would turn a clean standdown into a scary note.
    if [ -n "${LOCK_FD:-}" ] || [ "${LOCK_HELD}" -eq 1 ]; then
        lock_release || log "note: the rollback lock was not released by this process"
    fi
    return 0
}

restore_rules() {
    local rc=0 tool f t line n=0
    local -a want=()

    # THE MANIFEST IS THE CONTRACT. Restoring a hardcoded list means a backend
    # that WAS captured can be silently skipped - rules.legacy.v6 was missing
    # from the old fixed list, so a legacy IPv6 table would never come back
    # while the script still reported success.
    [ -s "${snap}/MANIFEST" ] || { log "FAIL: ${snap}/MANIFEST is missing or empty"; return 1; }

    while IFS= read -r line; do
        # Tolerate trailing whitespace and CR (a manifest edited on Windows).
        line="$(printf '%s' "${line}" | tr -d '\r' | sed 's/[[:space:]]*$//')"
        [ -n "${line}" ] || continue
        case "${line}" in
            csf.conf|rules.v4|rules.v6|rules.legacy.v4|rules.legacy.v6) want+=("${line}") ;;
            *) log "FAIL: MANIFEST entry not recognised: [${line}]"; rc=1 ;;
        esac
        n=$((n + 1))
    done < "${snap}/MANIFEST"

    [ "${n}" -gt 0 ] || { log "FAIL: MANIFEST holds no entries"; return 1; }
    if [ "${rc}" -ne 0 ]; then log "REFUSING to restore from a malformed manifest"; return 1; fi

    # Every listed file must exist and be non-empty BEFORE anything is applied:
    # a half-restored firewall is worse than an untouched one.
    for f in "${want[@]}"; do
        [ "${f}" = csf.conf ] && continue
        [ -s "${snap}/${f}" ] || { log "FAIL: snapshot file missing or empty: ${f}"; rc=1; }
    done
    if [ "${rc}" -ne 0 ]; then log "REFUSING to restore - snapshot is incomplete"; return 1; fi

    # Each file goes through the binary of ITS OWN backend. Mixing them writes
    # nft syntax into a legacy table, which silently does nothing.
    for f in "${want[@]}"; do
        case "${f}" in
            csf.conf)        continue ;;
            rules.v4)        t=iptables-restore ;;
            rules.v6)        t=ip6tables-restore ;;
            rules.legacy.v4) t=iptables-legacy-restore ;;
            rules.legacy.v6) t=ip6tables-legacy-restore ;;
        esac
        tool=""
        command -v "${t}" >/dev/null 2>&1 && tool="$(command -v "${t}")"
        if [ -z "${tool}" ]; then
            for c in /usr/sbin/${t} /sbin/${t} /usr/bin/${t}; do
                [ -x "${c}" ] && { tool="${c}"; break; }
            done
        fi
        if [ -z "${tool}" ]; then
            log "FAIL: ${t} not found - cannot restore ${f}"
            rc=1
            continue
        fi
        if "${tool}" < "${snap}/${f}" 2>/dev/null; then
            log "restored ${f} via ${tool}"
        else
            log "FAIL: ${tool} < ${f} returned non-zero"
            rc=1
        fi
    done

    # csf.conf last: the live rules and the file that regenerates them must not
    # disagree after a rollback. Written to a sibling, renamed, then compared
    # byte-for-byte - "cp exited 0" is not proof.
    case " ${want[*]} " in
        *" csf.conf "*)
            if [ -z "${CSF_CONF_DST:-}" ]; then
                log "FAIL: csf.conf is in the manifest but no destination was given"
                rc=1
            elif ! cp -f "${snap}/csf.conf" "${CSF_CONF_DST}.fw-wd-tmp" 2>/dev/null; then
                log "FAIL: could not stage the restored csf.conf"
                rm -f "${CSF_CONF_DST}.fw-wd-tmp" 2>/dev/null
                rc=1
            elif ! mv -f "${CSF_CONF_DST}.fw-wd-tmp" "${CSF_CONF_DST}" 2>/dev/null; then
                log "FAIL: could not publish the restored csf.conf"
                rm -f "${CSF_CONF_DST}.fw-wd-tmp" 2>/dev/null
                rc=1
            elif ! cmp -s "${snap}/csf.conf" "${CSF_CONF_DST}" 2>/dev/null; then
                log "FAIL: restored csf.conf does not match the snapshot byte-for-byte"
                rc=1
            else
                log "restored csf.conf (verified byte-identical)"
            fi
            ;;
    esac

    return "${rc}"
}

# This directory belongs to ONE execution, so this marker can only ever mean
# "this run already restored". It cannot silence a later run.
if [ -e "${state}/restored" ]; then
    log "already restored by an earlier invocation of this run - nothing to do"
    finish
    exit 0
fi

# Deadline on a monotonic seconds counter, NOT a wall clock: a clock step
# (NTP, DST) must not extend or collapse the window.
started=${SECONDS}
deadline=$((started + timeout))

while [ "${SECONDS}" -lt "${deadline}" ]; do
    if confirmation; then
        log "confirmed after $((SECONDS - started))s - NOT restoring"
        finish
        exit 0
    fi
    # Sleep in short steps so a confirmation arriving mid-wait is seen fast,
    # and never oversleep past the deadline.
    remain=$((deadline - SECONDS))
    [ "${remain}" -gt 0 ] || break
    [ "${remain}" -gt 2 ] && remain=2
    sleep "${remain}"
done

# FINAL DECISION, made exactly once, after the loop. This is the deterministic
# boundary: whatever the timing, a confirmation written before this point wins
# and a missing one loses. There is no window in which both can be true.
if confirmation; then
    log "confirmed at the deadline - NOT restoring"
    finish
    exit 0
fi

lock_acquire; lrc=$?
if [ "${lrc}" -ne 0 ]; then
    log "could not claim the rollback (rc=${lrc}) - refusing to restore"
    finish
    exit 1
fi

if [ -e "${state}/restored" ]; then
    log "another restorer already completed the rollback - standing down"
    finish
    exit 0
fi

log "TIMEOUT after ${timeout}s with no confirmation - rolling back"
if restore_rules; then
    : > "${state}/restored" 2>/dev/null
    log "rollback complete"
    finish
    exit 0
fi
log "ROLLBACK FAILED - partial restore, restore by hand using the manifest:"
log "  cat ${snap}/MANIFEST"
log "  iptables-restore < ${snap}/rules.v4   (and the matching tool per file)"
log "diagnostic state kept in ${state}"
finish
exit 1
FWWD
    chmod 700 "${_script}" 2>/dev/null || return 1

    # ---- preferred: a transient systemd unit, detached from this session --
    if command -v systemd-run >/dev/null 2>&1 && command -v systemctl >/dev/null 2>&1; then
        _unit="icewarp-fw-watchdog-${_id}"
        _out="$(systemd-run --unit="${_unit}" --collect --quiet \
                    --description="IceWarp firewall rollback watchdog" \
                    --setenv="CSF_CONF_DST=${CSF_CONF}" \
                    /bin/bash "${_script}" "${_snap}" "${_dir}" "${_token}" "${_timeout}" 2>&1)" || true

        # PROOF OF RUNNING, not proof of existence. "list-units" lists a unit
        # that ALREADY EXITED - it proves the command was accepted, nothing
        # more. Ask for ActiveState directly and require "active".
        local _state="" _try=0 _pid=""
        while (( _try < 10 )); do
            _state="$(systemctl show -p ActiveState --value "${_unit}" 2>/dev/null)"
            [[ "${_state}" == "active" ]] && break
            sleep 0.3 2>/dev/null || sleep 1
            _try=$((_try + 1))
        done

        if [[ "${_state}" == "active" ]]; then
            # A unit can be active with no useful process; confirm one exists.
            _pid="$(systemctl show -p MainPID --value "${_unit}" 2>/dev/null)"
            if [[ -n "${_pid}" && "${_pid}" != "0" ]]; then
                printf '%s\n' "${_unit}" > "${_dir}/watch.unit" 2>/dev/null
                printf '%s\n' "systemd"  > "${_dir}/watch.mode" 2>/dev/null
                printf '%s\n' "${_pid}"  > "${_dir}/watch.pid"  2>/dev/null
                _mode="systemd"
                add_output_line "[OK] Watchdog unit ${_unit} active (MainPID ${_pid})."
            else
                add_output_line "[FAIL] Watchdog unit is active but has no MainPID."
            fi
        else
            add_output_line "[WARN] Watchdog unit did not reach active state (got '${_state}')."
            [[ -n "${_out}" ]] && add_output_line "[INFO] ${_out}"
        fi
    fi

    # ---- fallback: setsid + nohup, weaker but still detached from the tty --
    if [[ -z "${_mode}" ]]; then
        if command -v setsid >/dev/null 2>&1; then
            CSF_CONF_DST="${CSF_CONF}" setsid nohup /bin/bash "${_script}" \
                "${_snap}" "${_dir}" "${_token}" "${_timeout}" \
                >> "${_dir}/watchdog.log" 2>&1 < /dev/null &
            _mode="setsid"
        else
            CSF_CONF_DST="${CSF_CONF}" nohup /bin/bash "${_script}" \
                "${_snap}" "${_dir}" "${_token}" "${_timeout}" \
                >> "${_dir}/watchdog.log" 2>&1 < /dev/null &
            _mode="nohup"
        fi
        # PROOF for the fallback too: the child must be alive a moment later.
        # A nohup/setsid launch can die instantly (bad interpreter, missing
        # /bin/bash, unreadable script) and the arm would otherwise report
        # success for a watchdog that does not exist.
        local _wpid=$! _alive=0 _try2=0
        while (( _try2 < 10 )); do
            if kill -0 "${_wpid}" 2>/dev/null; then _alive=1; break; fi
            sleep 0.2 2>/dev/null || sleep 1
            _try2=$((_try2 + 1))
        done
        if (( _alive == 1 )); then
            printf '%s\n' "${_mode}" > "${_dir}/watch.mode" 2>/dev/null
            : > "${_dir}/watch.unit" 2>/dev/null
            printf '%s\n' "${_wpid}" > "${_dir}/watch.pid"  2>/dev/null
        else
            add_output_line "[WARN] The ${_mode} watchdog exited immediately."
            _mode=""
        fi
    fi

    # NO MODE MEANS NO PROTECTION. Refusing here is the whole point: without a
    # watcher the rollback depends on this session, which is the failure the
    # watchdog exists to remove. The state directory stays for diagnosis.
    if [[ -z "${_mode}" ]]; then
        add_output_line "[FAIL] Could not start an independent rollback watchdog."
        add_output_line "[INFO] State preserved for diagnosis: ${_dir}"
        add_output_line "[INFO] Log: ${_dir}/watchdog.log"
        _fw_lock_release "${_root}/active.lock" "arm-$$"
        return 1
    fi

    # watch.active is published only once a watcher is PROVEN alive, so a later
    # confirm can never be satisfied by a file with nothing behind it.
    printf '%s\n' "${_token}" > "${_dir}/watch.active" 2>/dev/null
    FW_WATCH_DIR="${_dir}"
    FW_WATCH_TOKEN="${_token}"
    FW_WATCH_MODE="${_mode}"
    case "${_mode}" in
        systemd) add_output_line "[OK] Rollback watchdog active (${_mode}, transient unit), timeout ${_timeout}s." ;;
        *)       add_output_line "[OK] Rollback watchdog active (${_mode}), timeout ${_timeout}s."
                 add_output_line "[WARN] ${_mode} is WEAKER than a systemd unit: same cgroup,"
                 add_output_line "[WARN] no journal entry, and it does NOT survive a reboot." ;;
    esac
    add_output_line "[INFO] State: ${_dir}"
    return 0
}

# _fw_watch_proven_stopped <dir> - rc 0 only when the watcher is conclusively gone.
#
# "I asked it to stop" is not "it stopped". Until the process is really gone,
# removing its state directory would delete the evidence AND could leave a
# watcher that restores from a snapshot nobody can see any more.
_fw_watch_proven_stopped() {
    local _dir="$1" _mode="" _pid="" _unit="" _try=0
    [[ -d "${_dir}" ]] || return 0
    _mode="$(cat "${_dir}/watch.mode" 2>/dev/null)"
    _pid="$(cat "${_dir}/watch.pid" 2>/dev/null)"
    _unit="$(cat "${_dir}/watch.unit" 2>/dev/null)"

    while (( _try < 25 )); do
        case "${_mode}" in
            systemd)
                [[ -n "${_unit}" ]] || return 0
                systemctl is-active --quiet "${_unit}" 2>/dev/null || return 0
                ;;
            *)
                [[ -n "${_pid}" ]] || return 0
                kill -0 "${_pid}" 2>/dev/null || return 0
                ;;
        esac
        sleep 0.2 2>/dev/null || sleep 1
        _try=$((_try + 1))
    done
    return 1
}

# _fw_watch_confirm - tell THIS run's watchdog the reload succeeded and verified.
#
# The confirmation is a token written to a file, because the watcher is a
# separate process and may be a separate unit: environment and shell variables
# do not cross that boundary, a file does - and it lives in the execution
# directory, so it can only ever address the watcher that was armed here.
_fw_watch_confirm() {
    local _dir="" _token="" _tmp=""
    _dir="$(_fw_watch_dir)"
    # Nothing armed by this shell: nothing to cancel. Not an error.
    [[ -n "${_dir}" && -f "${_dir}/watch.active" ]] || return 0

    _token="$(cat "${_dir}/watch.token" 2>/dev/null)"
    if [[ -z "${_token}" ]]; then
        add_output_line "[FAIL] The watchdog token is unreadable - it cannot be told to stand down."
        return 1
    fi

    # Write to a temp file and rename: a half-written confirmation would be
    # read as "wrong token" by the watcher, which would then restore a
    # firewall that was already verified good.
    _tmp="${_dir}/confirmed.tmp"
    if ! printf '%s\n' "${_token}" > "${_tmp}" 2>/dev/null; then
        add_output_line "[FAIL] Could not write the watchdog confirmation."
        return 1
    fi
    if ! mv -f "${_tmp}" "${_dir}/confirmed" 2>/dev/null; then
        rm -f "${_tmp}" 2>/dev/null
        add_output_line "[FAIL] Could not publish the watchdog confirmation."
        return 1
    fi

    # PROVE the watcher will see it: read the file back and compare.
    if [[ "$(cat "${_dir}/confirmed" 2>/dev/null)" != "${_token}" ]]; then
        add_output_line "[FAIL] The watchdog confirmation did not persist."
        return 1
    fi

    rm -f "${_dir}/watch.active" 2>/dev/null
    _fw_lock_release "$(_fw_watch_root)/active.lock" "arm-$$"

    # Give the watcher a moment to observe the file before the pane moves on,
    # and only then decide whether the state directory may be dropped.
    sleep 1 2>/dev/null || true
    if _fw_watch_proven_stopped "${_dir}"; then
        : > "${_dir}/ended" 2>/dev/null
        _fw_watch_reap
    else
        add_output_line "[WARN] The watchdog has not exited yet - its state is kept:"
        add_output_line "[INFO]   ${_dir}"
    fi
    add_output_line "[OK] Watchdog informed: rollback will NOT run."
    return 0
}

# _fw_watch_disarm - cancel THIS run's watcher WITHOUT restoring.
#
# Used when preparation fails before the firewall was touched: there is nothing
# to roll back, so confirming is correct and stopping the unit prevents a later
# spurious restore.
_fw_watch_disarm() {
    local _dir="" _unit="" _token=""
    _dir="$(_fw_watch_dir)"
    [[ -n "${_dir}" && -d "${_dir}" ]] || return 0

    _token="$(cat "${_dir}/watch.token" 2>/dev/null)"
    [[ -n "${_token}" ]] && printf '%s\n' "${_token}" > "${_dir}/confirmed" 2>/dev/null

    _unit="$(cat "${_dir}/watch.unit" 2>/dev/null)"
    case "${_unit}" in
        *icewarp-fw-watchdog-*) systemctl stop "${_unit}" >/dev/null 2>&1 || true ;;
    esac

    # Mark restored so a watcher that raced us does not apply the snapshot.
    # Scoped to THIS execution directory: it cannot silence a later run.
    : > "${_dir}/restored" 2>/dev/null
    rm -f "${_dir}/watch.active" 2>/dev/null
    _fw_lock_release "$(_fw_watch_root)/active.lock" "arm-$$"

    if _fw_watch_proven_stopped "${_dir}"; then
        : > "${_dir}/ended" 2>/dev/null
        _fw_watch_reap
    else
        add_output_line "[WARN] The watchdog did not stop cleanly - state kept: ${_dir}"
    fi
    FW_WATCH_DIR=""
    return 0
}
# _fw_atomic_write <file> <key> <value> - replace KEY = "value" atomically.
#
# Write to a sibling temporary file, verify the result by RE-READING it, then
# rename into place. A rename is atomic on the same filesystem, so a failed
# write can never leave a half-written csf.conf behind - which is the state
# that would make the next csf -r rebuild from rubbish.
_fw_atomic_write() {
    local _file="$1" _key="$2" _value="$3" _tmp="" _back="" _got=""
    [[ -f "${_file}" ]] || return 1
    _tmp="${_file}.agent-tmp"
    _back="${_file}.agent-bak"

    cp -f "${_file}" "${_back}" 2>/dev/null || return 1

    if grep -qE "^[[:space:]]*${_key}[[:space:]]*=" "${_file}" 2>/dev/null; then
        sed -E "s|^[[:space:]]*${_key}[[:space:]]*=.*|${_key} = \"${_value}\"|" \
            "${_file}" > "${_tmp}" 2>/dev/null || return 1
    else
        cat "${_file}" > "${_tmp}" 2>/dev/null || return 1
        printf '%s = "%s"\n' "${_key}" "${_value}" >> "${_tmp}" 2>/dev/null || return 1
    fi

    [[ -s "${_tmp}" ]] || { rm -f "${_tmp}" 2>/dev/null; return 1; }

    # Read the value back OUT of the temporary file before it is published.
    _got="$(grep -E "^[[:space:]]*${_key}[[:space:]]*=" "${_tmp}" 2>/dev/null \
            | head -n 1 | sed -E 's/^[^=]*=[[:space:]]*//; s/^"//; s/"$//')"
    if [[ "${_got}" != "${_value}" ]]; then
        rm -f "${_tmp}" 2>/dev/null
        return 1
    fi

    mv -f "${_tmp}" "${_file}" 2>/dev/null || { rm -f "${_tmp}" 2>/dev/null; return 1; }

    # Confirm the published file holds it, not just the temporary one.
    _got="$(grep -E "^[[:space:]]*${_key}[[:space:]]*=" "${_file}" 2>/dev/null \
            | head -n 1 | sed -E 's/^[^=]*=[[:space:]]*//; s/^"//; s/"$//')"
    [[ "${_got}" == "${_value}" ]]
}

# _fw_conf_restore <authoritative-snapshot> - put the ORIGINAL csf.conf back.
#
# Exactly ONE source. The previous version accepted several backups and copied
# each in turn, so a later (possibly newer, possibly partial) backup silently
# overwrote the authoritative original - a rollback that restored the wrong
# file while reporting success.
#
# The destination is verified BYTE-FOR-BYTE with cmp, so "cp exited 0" is not
# accepted as proof, and the original permissions/ownership are carried over.
_fw_conf_restore() {
    local _src="$1" _dst="${CSF_CONF:-}" _mode="" _uid="" _gid=""
    if [[ -z "${_dst}" ]]; then
        add_output_line "[FAIL] _fw_conf_restore: CSF_CONF is not set - no destination."
        return 1
    fi
    if [[ $# -ne 1 ]]; then
        add_output_line "[FAIL] _fw_conf_restore takes exactly one snapshot, got $#."
        return 1
    fi
    if [[ ! -s "${_src}" ]]; then
        add_output_line "[FAIL] Authoritative snapshot is missing or empty: ${_src}"
        return 1
    fi

    # Remember what the destination looked like, so permissions survive.
    [[ -f "${_dst}" ]] && _mode="$(stat -c %a "${_dst}" 2>/dev/null)"
    [[ -f "${_dst}" ]] && _uid="$(stat -c %u "${_dst}" 2>/dev/null)"
    [[ -f "${_dst}" ]] && _gid="$(stat -c %g "${_dst}" 2>/dev/null)"

    if ! cp -f "${_src}" "${_dst}.restore-tmp" 2>/dev/null; then
        rm -f "${_dst}.restore-tmp" 2>/dev/null
        add_output_line "[FAIL] Could not write the restored csf.conf."
        return 1
    fi
    if ! mv -f "${_dst}.restore-tmp" "${_dst}" 2>/dev/null; then
        rm -f "${_dst}.restore-tmp" 2>/dev/null
        add_output_line "[FAIL] Could not publish the restored csf.conf."
        return 1
    fi

    if ! cmp -s "${_src}" "${_dst}" 2>/dev/null; then
        add_output_line "[FAIL] Restored csf.conf is NOT identical to the snapshot."
        return 1
    fi

    [[ -n "${_mode}" ]] && chmod "${_mode}" "${_dst}" 2>/dev/null
    [[ -n "${_uid}" && -n "${_gid}" ]] && chown "${_uid}:${_gid}" "${_dst}" 2>/dev/null

    add_output_line "[OK] csf.conf restored from the authoritative snapshot (byte-identical)."
    return 0
}
# _fw_snapshot_dir - where snapshots live.
#
# Under <AGENT_DIR>/fw, which cleanup() preserves (see CLAUDE.md 5.3). A
# snapshot that the exit handler deletes is not a snapshot.
_fw_snapshot_dir() {
    printf '%s' "${AGENT_DIR:-/root/agent}/fw"
}
# ---------------------------------------------------------------------------
# FIREWALL COVERAGE - exactly what this safety layer does and does not cover.
#
# CAPTURED AND RESTORED (the "csf" contract):
#   rules.v4          iptables-restore          nft backend, IPv4
#   rules.v6          ip6tables-restore         nft backend, IPv6
#   rules.legacy.v4   iptables-legacy-restore   legacy backend, IPv4
#   rules.legacy.v6   ip6tables-legacy-restore  legacy backend, IPv6
#   csf.conf          file copy, byte-compared
#
# CSF ON ROCKY LINUX 9 - how the backends interact
#   * The xtables binaries are alternatives-managed. On a stock Rocky 9
#     install "iptables" is the nft shim (iptables-nft), which translates each
#     rule into a native nftables rule inside the "ip filter" table. CSF shells
#     out to whatever binary the alternatives system points at, so a CSF
#     reload lands in the nft backend, NOT in the legacy one.
#   * Where iptables-legacy is also installed, it owns a SEPARATE set of
#     tables in the same kernel. The two are mutually exclusive per packet:
#     the kernel picks the backend by the rule's owner at hook registration,
#     so a stale legacy DROP can still drop traffic while the nft tables look
#     correct. That is why a legacy backend that holds rules is snapshotted
#     and reported instead of ignored.
#   * CSF never reads the legacy tables. It rebuilds from csf.conf through the
#     default binary only, so this agent does not migrate rules between the
#     two either - it captures both and restores both, unchanged.
#
# A backend is captured only when its save binary exists AND produces a
# non-empty dump; an absent backend is not an error, an unreadable one is.
# Restore goes through the matching restore binary for each file.
#
# NOT COVERED, deliberately:
#   * NATIVE nftables rules (a /etc/nftables.conf ruleset managed outside
#     iptables). CSF does not read or write them, and this agent does not
#     either. A "nft flush ruleset" would destroy rules nobody asked us to
#     touch AND would take the iptables-nft tables with it, since those ARE
#     nft tables, so none is ever issued. If a host runs native nft, the
#     rollback restores the iptables views ONLY; the native ruleset is changed
#     by neither the reload nor the rollback, so it stays consistent.
#   * nftables tables created by other tools (firewalld, docker, k8s) are
#     untouched for the same reason.
#   * conntrack state. A restore replaces rules; it cannot bring back a
#     connection that was dropped while the rules were wrong.
#   * The fact that THIS SSH session survives. See _fw_verify_access.
#
# The application must therefore never claim "complete firewall rollback":
# it claims rollback of the iptables views it captured, listed in MANIFEST.
# ---------------------------------------------------------------------------

# _fw_manifest_read <snapshot-dir> - print the validated manifest entries.
#
# The manifest is the restore CONTRACT. Reading it once, validating it fully
# and only then acting is what stops a half-known snapshot from being applied
# one file at a time. rc 1 on any problem, with FW_MANIFEST_WHY explaining it.
_fw_manifest_read() {
    local _dir="$1" _line="" _n=0 _bad=0 _csf=0
    FW_MANIFEST_WHY=""
    local -a _out=()

    if [[ ! -s "${_dir}/MANIFEST" ]]; then
        FW_MANIFEST_WHY="MANIFEST is missing or empty"
        return 1
    fi

    while IFS= read -r _line; do
        _line="$(printf '%s' "${_line}" | tr -d '\r' | sed 's/[[:space:]]*$//')"
        [[ -n "${_line}" ]] || continue
        _n=$((_n + 1))
        case "${_line}" in
            csf.conf|rules.v4|rules.v6|rules.legacy.v4|rules.legacy.v6)
                _out+=("${_line}")
                [[ "${_line}" == "csf.conf" ]] && _csf=1
                ;;
            *)
                FW_MANIFEST_WHY="unrecognised MANIFEST entry [${_line}]"
                _bad=1
                ;;
        esac
    done < "${_dir}/MANIFEST"

    (( _n > 0 )) || { FW_MANIFEST_WHY="MANIFEST holds no entries"; return 1; }
    (( _bad == 0 )) || return 1
    # configure_csf always books csf.conf, so a manifest without it describes a
    # snapshot this operation cannot roll back to.
    (( _csf == 1 )) || { FW_MANIFEST_WHY="MANIFEST does not list csf.conf"; return 1; }

    printf '%s\n' "${_out[@]}"
    return 0
}

# _fw_restore_tool_for <manifest-name> - the restore binary of THAT backend.
_fw_restore_tool_for() {
    case "$1" in
        rules.v4)        _fw_tool iptables-restore ;;
        rules.v6)        _fw_tool ip6tables-restore ;;
        rules.legacy.v4) _fw_tool iptables-legacy-restore ;;
        rules.legacy.v6) _fw_tool ip6tables-legacy-restore ;;
        *)               return 1 ;;
    esac
}

# _fw_save_tool_for <manifest-name> - the SAVE binary of the same backend, used
# to re-read the live state after a restore. Matching the snapshot's own
# producer is what makes the comparison meaningful.
_fw_save_tool_for() {
    case "$1" in
        rules.v4)        _iptables_save_bin ;;
        rules.v6)        _fw_tool ip6tables-save ;;
        rules.legacy.v4) _fw_tool iptables-legacy-save ;;
        rules.legacy.v6) _fw_tool ip6tables-legacy-save ;;
        *)               return 1 ;;
    esac
}

# _fw_restore_verify <snapshot-file> <save-binary> - is the LIVE state the one
# we just restored? rc 0 identical, 1 different, 2 cannot be read.
#
# A restore command that exits 0 is not proof: the binary parses the file,
# prints its own errors, and can still return success with rules rejected. So
# the same backend's save binary is run again and the result compared with the
# snapshot. This is the strongest check available without a second host.
_fw_restore_verify() {
    local _want="$1" _save="$2" _tmp=""
    [[ -n "${_save}" && -x "${_save}" ]] || return 2
    _tmp="$(mktemp "${TMPDIR:-/tmp}/fwverify.XXXXXX" 2>/dev/null)" || return 2
    if ! "${_save}" > "${_tmp}" 2>/dev/null; then
        rm -f "${_tmp}" 2>/dev/null
        return 2
    fi
    if cmp -s "${_want}" "${_tmp}"; then
        rm -f "${_tmp}" 2>/dev/null
        return 0
    fi
    rm -f "${_tmp}" 2>/dev/null
    return 1
}

# _fw_restore <snapshot-dir> - put every saved backend back, and PROVE it.
#
# THE CONTRACT, identical to the watchdog's restore_rules():
#   * the MANIFEST is the only source of truth; an absent, empty or malformed
#     manifest refuses the whole restore
#   * unknown entries are rejected, not ignored
#   * every listed file is checked readable and non-empty BEFORE anything is
#     applied - a half-restored firewall is worse than an untouched one
#   * each file goes through the restore binary of ITS OWN backend
#   * csf.conf is restored from the single authoritative snapshot and compared
#     byte-for-byte, with mode and owner preserved
#   * a partial restore is reported as partial, never as success
#
# Sets FW_RESTORE_DONE / FW_RESTORE_EXPECT / FW_RESTORE_FAILED /
# FW_RESTORE_UNVERIFIED for the caller's report.
_fw_restore() {
    local _dir="$1" _f="" _tool="" _save="" _rc=0 _done=0 _fail="" _expect=0 _vrc=0
    local _unverified="" _mlist=""
    local -a _files=() _raw=()

    FW_RESTORE_DONE=0; FW_RESTORE_EXPECT=0; FW_RESTORE_FAILED=""; FW_RESTORE_UNVERIFIED=""

    [[ -d "${_dir}" ]] || {
        add_output_line "[FAIL] Snapshot directory does not exist: ${_dir}"
        return 1
    }

    # NO fallback list. An older snapshot without a manifest cannot be
    # validated, and guessing what it holds is how a backend gets skipped.
    # The manifest is read into a TEMP FILE rather than a process substitution:
    # a subshell would swallow FW_MANIFEST_WHY, and the operator would be told
    # "unusable" instead of which entry was rejected.
    _mlist="$(mktemp "${TMPDIR:-/tmp}/fwmanifest.XXXXXX" 2>/dev/null)" || {
        add_output_line "[FAIL] Could not create a temporary file for the manifest."
        return 1
    }
    if ! _fw_manifest_read "${_dir}" > "${_mlist}" 2>/dev/null; then
        add_output_line "[FAIL] Refusing to restore: ${FW_MANIFEST_WHY:-MANIFEST unusable}"
        rm -f "${_mlist}" 2>/dev/null
        return 1
    fi
    mapfile -t _raw < "${_mlist}" 2>/dev/null
    rm -f "${_mlist}" 2>/dev/null
    if (( ${#_raw[@]} == 0 )); then
        add_output_line "[FAIL] Refusing to restore: the MANIFEST names no files."
        return 1
    fi
    _files=("${_raw[@]}")

    # ---- pre-flight: nothing is applied until everything is known-good -----
    for _f in "${_files[@]}"; do
        _expect=$((_expect + 1))
        if [[ ! -s "${_dir}/${_f}" ]]; then
            _fail+="${_f}(missing or empty) "
            _rc=1
            continue
        fi
        case "${_f}" in
            csf.conf) continue ;;
        esac
        _tool="$(_fw_restore_tool_for "${_f}")" || _tool=""
        if [[ -z "${_tool}" || ! -x "${_tool}" ]]; then
            _fail+="${_f}(no restore tool) "
            _rc=1
        fi
    done
    if (( _rc != 0 )); then
        FW_RESTORE_EXPECT="${_expect}"
        FW_RESTORE_FAILED="${_fail}"
        add_output_line "[FAIL] Refusing to restore - snapshot is incomplete or a"
        add_output_line "[FAIL] backend has no restore binary: ${_fail}"
        return 1
    fi

    # ---- apply ------------------------------------------------------------
    for _f in "${_files[@]}"; do
        if [[ "${_f}" == "csf.conf" ]]; then
            if _fw_conf_restore "${_dir}/csf.conf"; then
                _done=$((_done + 1))
            else
                _rc=1; _fail+="${_f} "
            fi
            continue
        fi
        _tool="$(_fw_restore_tool_for "${_f}")"
        if "${_tool}" < "${_dir}/${_f}" 2>/dev/null; then
            _done=$((_done + 1))
            # PROOF, not hope: re-read the live state through the same save
            # binary and compare it with what we asked for.
            _save="$(_fw_save_tool_for "${_f}")" || _save=""
            _vrc=0
            _fw_restore_verify "${_dir}/${_f}" "${_save}" || _vrc=$?
            case "${_vrc}" in
                0) add_output_line "[OK] ${_f} restored and matches the snapshot." ;;
                1) add_output_line "[WARN] ${_f} applied, but the live table differs from the snapshot."
                   _unverified+="${_f}(differs) " ;;
                *) add_output_line "[WARN] ${_f} applied; its live state could not be re-read."
                   _unverified+="${_f}(unreadable) " ;;
            esac
        else
            _rc=1; _fail+="${_f} "
        fi
    done

    FW_RESTORE_DONE="${_done}"
    FW_RESTORE_EXPECT="${_expect}"
    FW_RESTORE_FAILED="${_fail}"
    FW_RESTORE_UNVERIFIED="${_unverified}"
    (( _done == _expect )) || _rc=1
    return "${_rc}"
}

# _fw_snapshot <tag> - capture every backend that holds rules.
# rc 0 only when the snapshot is COMPLETE, and only when csf.conf - which this
# operation cannot proceed without - is captured non-empty and readable.
#
# Completeness is the contract: _fw_restore can only restore what was saved, so
# a snapshot missing a backend must fail here rather than be described as a
# full backup. A backend that is absent from the system is not an error; a
# backend that exists but cannot be saved IS.
_fw_snapshot() {
    local _tag="$1" _dir="" _tmp="" _f="" _missing=""
    local -a _want=()

    [[ -n "${_tag}" ]] || return 1
    _dir="$(_fw_snapshot_dir)/${_tag}"
    rm -rf "${_dir}" 2>/dev/null
    mkdir -p "${_dir}" 2>/dev/null || return 1

    # ---- csf.conf is REQUIRED, not optional -------------------------------
    # It is the file the reload is built from, so a snapshot without it cannot
    # roll the configuration back. Missing, empty, unreadable or not a CSF
    # config all abort here instead of producing a snapshot that looks whole.
    if [[ ! -f "${CSF_CONF}" ]]; then
        add_output_line "[FAIL] ${CSF_CONF} does not exist - nothing to snapshot."
        rm -rf "${_dir}" 2>/dev/null
        return 1
    fi
    if [[ ! -r "${CSF_CONF}" || ! -s "${CSF_CONF}" ]]; then
        add_output_line "[FAIL] ${CSF_CONF} is empty or unreadable - refusing to snapshot."
        rm -rf "${_dir}" 2>/dev/null
        return 1
    fi
    if ! grep -qE '^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*[[:space:]]*=' "${CSF_CONF}" 2>/dev/null; then
        add_output_line "[FAIL] ${CSF_CONF} holds no KEY = value lines - not a CSF config."
        rm -rf "${_dir}" 2>/dev/null
        return 1
    fi
    if ! cp -f "${CSF_CONF}" "${_dir}/csf.conf" 2>/dev/null; then
        add_output_line "[FAIL] Could not copy ${CSF_CONF} into the snapshot."
        rm -rf "${_dir}" 2>/dev/null
        return 1
    fi
    if ! cmp -s "${CSF_CONF}" "${_dir}/csf.conf" 2>/dev/null; then
        add_output_line "[FAIL] The csf.conf copy does not match the original."
        rm -rf "${_dir}" 2>/dev/null
        return 1
    fi
    _want+=("csf.conf")

    # ---- every backend that is actually present and holds rules ----------
    # A binary that exists but produces an EMPTY dump is skipped: restoring an
    # empty file would wipe a backend that was fine.
    # A partial snapshot must not survive: it looks complete to a later
    # restore and would restore only half of the firewall.
    _fw_snap_fail() { rm -rf "${_dir}" 2>/dev/null; return 1; }
    _fw_snap_one "$(_iptables_save_bin 2>/dev/null)" "${_dir}/rules.v4"        "4"  _want || { _fw_snap_fail; return 1; }
    _fw_snap_one "$(_fw_tool ip6tables-save)"        "${_dir}/rules.v6"        "6"  _want || { _fw_snap_fail; return 1; }
    _fw_snap_one "$(_fw_tool iptables-legacy-save)"  "${_dir}/rules.legacy.v4" "L4" _want || { _fw_snap_fail; return 1; }
    _fw_snap_one "$(_fw_tool ip6tables-legacy-save)" "${_dir}/rules.legacy.v6" "L6" _want || { _fw_snap_fail; return 1; }

    # ---- verify: every file named in _want exists, is readable, non-empty --
    for _f in "${_want[@]}"; do
        if [[ ! -s "${_dir}/${_f}" ]] || [[ ! -r "${_dir}/${_f}" ]]; then
            _missing+="${_f} "
        fi
    done
    if [[ -n "${_missing}" ]]; then
        add_output_line "[FAIL] Snapshot is incomplete: ${_missing}"
        rm -rf "${_dir}" 2>/dev/null
        return 1
    fi

    # ---- manifest, written atomically -------------------------------------
    # A truncated manifest is worse than none: it would pass a loose reader and
    # silently drop a backend. Temp file, re-read, rename, re-read.
    _tmp="${_dir}/MANIFEST.agent-tmp"
    printf '%s\n' "${_want[@]}" > "${_tmp}" 2>/dev/null || { _fw_snap_fail; return 1; }
    if ! diff -q <(printf '%s\n' "${_want[@]}") "${_tmp}" >/dev/null 2>&1; then
        _fw_snap_fail; return 1
    fi
    mv -f "${_tmp}" "${_dir}/MANIFEST" 2>/dev/null || { _fw_snap_fail; return 1; }
    if ! diff -q <(printf '%s\n' "${_want[@]}") "${_dir}/MANIFEST" >/dev/null 2>&1; then
        _fw_snap_fail; return 1
    fi

    printf '%s' "${_dir}"
    return 0
}

# _fw_snap_one <save-binary> <dest> <label> <want-array-name>
#
# Saves one backend, or records nothing when the backend is absent. Returns
# non-zero when the backend EXISTS but the save failed or produced no rules.
_fw_snap_one() {
    local _save="$1" _dest="$2" _label="$3" _arr="$4" _tmp=""
    [[ -n "${_save}" && -x "${_save}" ]] || return 0

    _tmp="${_dest}.tmp"
    if ! "${_save}" > "${_tmp}" 2>/dev/null; then
        rm -f "${_tmp}" 2>/dev/null
        add_output_line "[FAIL] ${_save} failed - the ${_label} backend cannot be saved."
        return 1
    fi
    # Only a dump with at least one rule or table line is worth keeping.
    if [[ ! -s "${_tmp}" ]] || ! grep -qE '^(\*|-A |-P )' "${_tmp}" 2>/dev/null; then
        rm -f "${_tmp}" 2>/dev/null
        return 0
    fi
    mv -f "${_tmp}" "${_dest}" 2>/dev/null || return 1
    eval "${_arr}+=(\"${_dest##*/}\")"
    return 0
}
# _ip6tables_bin - the IPv6 counterpart, same /usr/sbin reasoning.
_ip6tables_bin() {
    local _c=""
    _c="$(command -v ip6tables 2>/dev/null)" && [[ -n "${_c}" ]] && { printf '%s' "${_c}"; return 0; }
    for _c in /usr/sbin/ip6tables /sbin/ip6tables /usr/bin/ip6tables; do
        [[ -x "${_c}" ]] && { printf '%s' "${_c}"; return 0; }
    done
    return 1
}
# _fw_backend_of <binary> - nft, legacy or unknown, for one iptables flavour.
#
# Asks the BINARY first: `iptables --version` prints "(nf_tables)" or
# "(legacy)", which is authoritative. The symlink target is only the fallback,
# because a filesystem that copies instead of linking hides it.
_fw_backend_of() {
    local _bin="$1" _real="" _ver=""
    [[ -n "${_bin}" ]] || { printf 'unknown'; return 0; }
    _ver="$("${_bin}" --version 2>/dev/null)"
    case "${_ver}" in
        *nf_tables*) printf 'nft';    return 0 ;;
        *legacy*)    printf 'legacy'; return 0 ;;
    esac
    _real="$(readlink -f "${_bin}" 2>/dev/null)" || _real="${_bin}"
    case "${_real}" in
        *xtables-nft-multi*)    printf 'nft' ;;
        *xtables-legacy-multi*) printf 'legacy' ;;
        *) printf 'unknown' ;;
    esac
    return 0
}

# _fw_backend_report - state the backend facts. NEVER flushes or migrates.
_fw_backend_report() {
    local _four="" _six="" _rules="" _b2="" _stale=0
    _four="$(_iptables_bin 2>/dev/null)" || _four=""
    _six="$(_ip6tables_bin 2>/dev/null)" || _six=""
    if [[ -z "${_four}" ]]; then
        add_output_line "[WARN] iptables not found - CSF manages its own tables."
        return 0
    fi
    add_output_line "[INFO] iptables  ${_four} -> $(_fw_backend_of "${_four}") backend"
    if [[ -n "${_six}" ]]; then
        add_output_line "[INFO] ip6tables ${_six} -> $(_fw_backend_of "${_six}") backend"
    else
        add_output_line "[WARN] ip6tables not found - IPv6 rules cannot be checked."
    fi
    for _b2 in /usr/sbin/iptables-legacy /sbin/iptables-legacy /usr/bin/iptables-legacy; do
        [[ -x "${_b2}" ]] || continue
        _rules="$("${_b2}" -S 2>/dev/null | grep -v "^-P" | head -n 1)"
        if [[ -n "${_rules}" ]]; then
            _stale=1
            add_output_line "[WARN] Stale rules exist in the LEGACY tables."
            add_output_line "[INFO] Inspect only: sudo ${_b2} -S   (never flushed)"
        fi
    done
    if (( _stale == 1 )); then
        add_output_line "[INFO] CSF writes through the DEFAULT binary only; legacy tables are"
        add_output_line "[INFO] not consulted by CSF and are left untouched."
    fi
    return 0
}
# _fw_tool <name> - absolute path to an xtables helper, or nothing.
#
# Same /usr/sbin reasoning as _iptables_bin: a minimal or non-login shell does
# not always have the sbin directories on PATH.
_fw_tool() {
    local _n="$1" _c=""
    _c="$(command -v "${_n}" 2>/dev/null)" && [[ -n "${_c}" ]] && { printf '%s' "${_c}"; return 0; }
    for _c in "/usr/sbin/${_n}" "/sbin/${_n}" "/usr/bin/${_n}"; do
        [[ -x "${_c}" ]] && { printf '%s' "${_c}"; return 0; }
    done
    return 1
}
# _csf_allow_add <ip> <ports-csv> - whitelist the management source in CSF.
#
# csf.allow is CSF-aware: it is re-applied on every rebuild, so unlike a raw
# `iptables -I INPUT -s <ip> -j ACCEPT` it cannot be wiped by the reload it is
# meant to protect against. Format: `<ip> # comment` on its own line; a port
# list is not supported there, so the entry is an unrestricted allow and the
# SSH ports stay governed by TCP_IN.
#
# Idempotent: an address already present is not appended twice.
_csf_allow_add() {
    local _ip="$1" _ports="$2" _file="${CSF_ALLOW:-/etc/csf/csf.allow}" _dir=""
    [[ -n "${_ip}" ]] || return 1
    _dir="${_file%/*}"
    mkdir -p "${_dir}" 2>/dev/null || return 1

    # Already allowed? csf.allow is plain text, so a plain match is enough.
    if [[ -r "${_file}" ]] && grep -qE "^[[:space:]]*${_ip//./\.}([[:space:]]|$)" "${_file}" 2>/dev/null; then
        add_output_line "[OK] ${_ip} already present in ${_file}"
        return 0
    fi

    if printf '%s # icewarp-agent: management access (ssh %s)\n' "${_ip}" "${_ports}" >> "${_file}" 2>/dev/null; then
        add_output_line "[OK] Whitelisted ${_ip} in ${_file}"
        return 0
    fi
    return 1
}

# _csf_lfd_state - report whether lfd is really running.
#
# "systemctl enabled" is NOT proof: the unit is enabled by the installer while
# LFDSTART=0 stops lfd from ever starting, so `systemctl status` says inactive
# with no journal entries - exactly the state observed on icemail3.
_csf_lfd_state() {
    local _rc=1
    if command -v systemctl >/dev/null 2>&1; then
        systemctl is-active --quiet lfd 2>/dev/null && _rc=0
    fi
    return "${_rc}"
}

# _csf_lfd_enable - start lfd and prove it, instead of trusting the unit file.
_csf_lfd_enable() {
    local _out="" _rc=0
    if _csf_lfd_state; then
        add_output_line "[OK] lfd is already running."
        return 0
    fi
    if ! command -v systemctl >/dev/null 2>&1; then
        add_output_line "[WARN] systemctl is unavailable - lfd was not started."
        return 1
    fi
    _out="$(systemctl enable --now lfd 2>&1)" || _rc=$?
    # The unit can start and die immediately; is-active is the real answer.
    if _csf_lfd_state; then
        add_output_line "[OK] lfd started and running."
        return 0
    fi
    add_output_line "[FAIL] lfd did not stay running (systemctl rc=${_rc})."
    [[ -n "${_out}" ]] && add_output_line "[INFO] ${_out}"
    add_output_line "[INFO] Check: journalctl -u lfd -n 40 --no-pager"
    return 1
}
# configure_csf — open exactly the IceWarp ports and switch TESTING off.
# _fw_watch_claim <execution-id> - take the single-configure slot BEFORE any
# snapshot is taken or any file is written.
#
# The lock is what makes "two concurrent configure attempts" safe: the second
# one is rejected here, before it can snapshot over the first one's state,
# write csf.conf or reload the firewall.
_fw_watch_claim() {
    local _id="$1" _root="" _rc=0 _ok=0
    [[ -n "${_id}" ]] || return 1
    _root="$(_fw_watch_root)"
    mkdir -p "${_root}" 2>/dev/null || return 1

    _fw_lock_acquire "${_root}/active.lock" "arm-$$" 900 || _rc=$?
    # rc 2 must be EVIDENCE, not a word in a file: it is accepted only when the
    # in-process registry confirms that this shell still holds the slot. The
    # registry is what makes claim-then-arm legitimate; the on-disk token never
    # does.
    _ok=0
    (( _rc == 0 )) && _ok=1
    (( _rc == 2 )) && _fw_lock_held_by_me "${_root}/active.lock" && _ok=1
    if (( _ok == 0 )); then
        add_output_line "[FAIL] Another Configure CSF run is still active or a lock was left behind:"
        [[ -n "${FW_LOCK_WHY:-}" ]] && add_output_line "[INFO]   ${FW_LOCK_WHY}"
        add_output_line "[INFO] No lock is ever removed automatically: what you may do"
        add_output_line "[INFO] is decided by the primitive and by the owner's state."
        _fw_lock_recovery_hint "${_root}/active.lock"
        # Do NOT touch active.id: it belongs to the execution that really
        # owns the slot, and this process does not.
        return 1
    fi

    # THE SLOT IS OURS, so any active.id still on disk belongs to an execution
    # that no longer holds it. Replacing it recovers a stale pointer WITHOUT
    # unlinking the lock itself - the inode must survive so that exclusion
    # keeps working across runs.
    printf '%s\n' "${_id}" > "${_root}/active.id" 2>/dev/null
    return 0
}

# _fw_snapshot_reap - keep the newest few snapshots, drop older ones.
#
# Per-execution snapshot directories are what stop a new run from deleting the
# snapshot an older watchdog is still holding. They must not accumulate for
# ever, so the newest five are kept and the rest removed AFTER a run has
# conclusively finished.
_fw_snapshot_reap() {
    local _base="" _root="" _d="" _s="" _keep=5 _i=0 _n=0
    local -a _all=() _busy=() _cand=()
    _base="$(_fw_snapshot_dir)"
    [[ -d "${_base}" ]] || return 0

    # A snapshot is PROTECTED while any execution that has not finished still
    # points at it: deleting it would leave a watchdog armed with nothing to
    # restore from, which is the one guarantee this layer exists to keep.
    _root="$(_fw_watch_root)"
    if [[ -d "${_root}" ]]; then
        while IFS= read -r _d; do
            [[ -n "${_d}" && -d "${_d}" ]] || continue
            [[ -f "${_d}/ended" ]] && continue
            _s="$(cat "${_d}/watch.snapshot" 2>/dev/null)"
            [[ -n "${_s}" ]] && _busy+=("${_s%/}")
        done < <(find "${_root}" -mindepth 1 -maxdepth 1 -type d -name '*-*-*' 2>/dev/null)
    fi

    while IFS= read -r _d; do
        [[ -n "${_d}" && -d "${_d}" ]] || continue
        local _skip=0 _b=""
        for _b in "${_busy[@]:-}"; do
            [[ -n "${_b}" && "${_d}" == "${_b}" ]] && { _skip=1; break; }
        done
        (( _skip == 0 )) && _cand+=("${_d}")
    done < <(find "${_base}" -mindepth 1 -maxdepth 1 -type d -name 'pre-*' 2>/dev/null | sort)

    _all=("${_cand[@]:-}")
    _n=${#_all[@]}
    (( _n > _keep )) || return 0
    for (( _i = 0; _i < _n - _keep; _i++ )); do
        [[ -n "${_all[_i]}" ]] || continue
        rm -rf "${_all[_i]}" 2>/dev/null
    done
    return 0
}

# _fw_watch_await_restore <dir> <max-seconds> - wait for the WATCHDOG's restore.
#
# Used when this process lost the rollback lock: the watchdog owns the restore,
# so the only correct behaviour is to wait for its verdict and report it, never
# to start a second restore beside it.
_fw_watch_await_restore() {
    local _dir="$1" _max="${2:-180}" _t=0
    [[ -d "${_dir}" ]] || return 2
    while (( _t < _max )); do
        [[ -f "${_dir}/restored" ]] && return 0
        _fw_watch_proven_stopped "${_dir}" && break
        sleep 1 2>/dev/null || true
        _t=$((_t + 1))
    done
    [[ -f "${_dir}/restored" ]] && return 0
    return 1
}

# _fw_rollback <snapshot-dir> - restore, with EXACTLY ONE owner.
#
# Both restore paths (this one and the watchdog's) take the same atomic lock,
# so they can never write the tables at the same time. Outcomes:
#   0  this process restored, and FW_ROLLBACK_BY says so
#   3  the watchdog holds the lock: this process stands down, by design
#   1  this process tried and the restore was partial or failed
_fw_rollback() {
    local _snap="$1" _dir="" _lock="" _tok="" _lrc=0 _rc=0 _ost=0
    FW_ROLLBACK_BY=""

    _dir="$(_fw_watch_dir)"
    # No watchdog armed by this shell: this process is the only restorer.
    if [[ -z "${_dir}" || ! -d "${_dir}" ]]; then
        _fw_restore "${_snap}" || _rc=$?
        FW_ROLLBACK_BY="interactive (no watchdog armed)"
        return "${_rc}"
    fi

    _lock="$(_fw_watch_root)/restore.lock"
    _tok="tui-${FW_WATCH_TOKEN:-$$}"
    _fw_lock_acquire "${_lock}" "${_tok}" 900 || _lrc=$?
    case "${_lrc}" in
        0)
            _fw_restore "${_snap}" || _rc=$?
            # Record the outcome INSIDE the lock: once the watchdog takes the
            # lock it re-reads this marker and stands down instead of applying
            # the same snapshot a second time.
            if (( _rc == 0 )); then : > "${_dir}/restored" 2>/dev/null; fi
            _fw_lock_release "${_lock}" "${_tok}"
            FW_ROLLBACK_BY="interactive"
            return "${_rc}"
            ;;
        2)
            FW_ROLLBACK_BY="interactive (lock already held by this run)"
            return 0
            ;;
        *)
            # Somebody else holds the rollback lock. WHO matters: a live
            # holder means the watchdog owns the rollback and this process
            # must stand down (rc 3); an ABANDONED lock means nobody can
            # restore, which is a different failure and must not be dressed
            # up as "the watchdog is handling it".
            _fw_lock_owner_state "${_lock}"; _ost=$?
            case "${_ost}" in
                0)
                    # ALIVE: somebody is restoring right now. Stand down.
                    FW_ROLLBACK_BY="watchdog"
                    return 3
                    ;;
                1)
                    # DEAD: provably reaped. Nobody can be restoring, and the
                    # fallback will not take it over, so say exactly that.
                    FW_ROLLBACK_BY="blocked (abandoned rollback lock)"
                    return 1
                    ;;
                *)
                    # UNKNOWN is not DEAD: an empty or unreadable record may be
                    # a holder that has not finished writing it.
                    FW_ROLLBACK_BY="blocked (rollback lock ownership cannot be determined)"
                    return 1
                    ;;
            esac
            ;;
    esac
}

configure_csf() {
    LOG_BUFFER=()
    add_output_line "[INFO] Configuring CSF: ${CSF_CONF}"
    if [[ ! -f "${CSF_CONF}" ]]; then
        add_output_line "[FAIL] ${CSF_CONF} not found - install CSF first."
        show_pane "Failed"
        return 1
    fi

    # ---- 0. per-execution identity, and the single-configure slot ---------
    # Every run owns its own state directory and its own snapshot directory.
    # Nothing here can be overwritten by, or inherited from, another run.
    FW_WATCH_DIR=""
    FW_WATCH_TOKEN=""
    FW_WATCH_MODE=""
    local _wid="" _snap="" _wdir="" _slot="arm-$$"
    _wid="$(_fw_watch_new_id)"
    if ! _fw_watch_claim "${_wid}"; then
        show_pane "Failed"
        return 1
    fi

    # ---- 1. what the server really needs --------------------------------
    local _ssh_raw="" _peer="" _ssh_csv=""
    _ssh_raw="$(_ssh_ports 2>/dev/null)"
    _ssh_csv="$(printf '%s' "${_ssh_raw}" | tr '\n' ',' | sed 's/,$//')"
    if [[ -z "${_ssh_csv}" ]]; then
        add_output_line "[WARN] Could not detect the SSH listening port."
        add_output_line "[INFO] Falling back to 22 - confirm it is right BEFORE the reload."
        _ssh_csv="22"
    fi
    add_output_line "[OK] SSH listening on TCP: ${_ssh_csv}"

    # The peer is a convenience, not a requirement: without it the SSH ports
    # alone must carry the access, which the verification checks directly.
    _peer="$(_ssh_peer_ip 2>/dev/null)"
    if [[ -n "${_peer}" ]]; then
        add_output_line "[OK] Management source address: ${_peer}"
    else
        add_output_line "[WARN] The management source address is unknown here."
        add_output_line "[INFO] SSH_CONNECTION is empty after sudo su, there is no"
        add_output_line "[INFO] unique established session, or this is a console."
        add_output_line "[INFO] None of that is a fault. The SSH ports above are the"
        add_output_line "[INFO] access path; a source address is an extra safeguard."
        local _ask=""
        if prompt_input "Management source IP to whitelist (blank = none):" _ask ""; then
            _ask="${_ask//[[:space:]]/}"
        fi
        if [[ -n "${_ask}" ]]; then
            if _is_ip_addr "${_ask}"; then
                _peer="${_ask}"
                add_output_line "[OK] Will whitelist ${_peer}"
            else
                add_output_line "[FAIL] '${_ask}' is not a valid IP address - ignoring it."
            fi
        fi
    fi

    # ---- 2. IPv4 + IPv6 are managed together -----------------------------
    local _ipv6="0"
    if [[ -f /proc/net/if_inet6 ]] || [[ "$(_ip6tables_bin 2>/dev/null)" != "" ]]; then
        _ipv6="1"
    fi
    add_output_line "[INFO] IPV6 will be set to \"${_ipv6}\" on this host."

    # ---- 3. the port set (SSH ports merged, never duplicated) -------------
    local _tcp_in="${CSF_PORTS}" _p=""
    for _p in ${_ssh_csv//,/ }; do
        case ",${_tcp_in}," in
            *",${_p},"*) : ;;
            *) _tcp_in="${_tcp_in},${_p}" ;;
        esac
    done

    # ---- 4. snapshot BEFORE anything is written --------------------------
    # No snapshot means no way back, and the watchdog needs one to exist
    # before it is armed, so this is fatal rather than a warning. The tag is
    # per execution: an older run's snapshot is never deleted from under it.
    _snap="$(_fw_snapshot "pre-${_wid}" 2>/dev/null)" || _snap=""
    if [[ -z "${_snap}" ]] || [[ ! -d "${_snap}" ]] || [[ ! -s "${_snap}/csf.conf" ]]; then
        add_output_line "[FAIL] Could not take a complete firewall snapshot."
        add_output_line "[INFO] Without one a failed reload cannot be undone - aborting."
        add_output_line "[INFO] Check that iptables-save works, ${CSF_CONF} is readable"
        add_output_line "[INFO] and ${AGENT_DIR} is writable."
        _fw_lock_release "$(_fw_watch_root)/active.lock" "arm-$$"
        show_pane "Failed"
        return 1
    fi
    add_output_line "[OK] Snapshot: ${_snap}"
    if [[ -s "${_snap}/MANIFEST" ]]; then
        add_output_line "[INFO] Captured: $(tr '\n' ' ' < "${_snap}/MANIFEST")"
    else
        add_output_line "[FAIL] The snapshot has no MANIFEST - cannot restore from it."
        _fw_lock_release "$(_fw_watch_root)/active.lock" "arm-$$"
        show_pane "Failed"
        return 1
    fi

    # ---- 5. arm the INDEPENDENT watchdog before touching the firewall -----
    local _timeout="${CSF_ROLLBACK_TIMEOUT:-120}"
    if ! _fw_watch_arm "${_snap}" "${_timeout}" "${_wid}"; then
        add_output_line "[FAIL] Could not start the rollback watchdog."
        add_output_line "[INFO] The firewall was NOT changed - refusing to reload without it."
        add_output_line "[INFO] A rollback that depends on this session is not a rollback."
        show_pane "Failed"
        return 1
    fi
    _wdir="$(_fw_watch_dir)"

    # ---- 6. write the configuration, atomically and verified -------------
    local _orig="${_snap}/csf.conf"
    local _wfail=0
    _fw_atomic_write "${CSF_CONF}" TESTING  "0"               || _wfail=1
    _fw_atomic_write "${CSF_CONF}" TCP_IN   "${_tcp_in}"       || _wfail=1
    _fw_atomic_write "${CSF_CONF}" TCP_OUT  "${_tcp_in}"       || _wfail=1
    _fw_atomic_write "${CSF_CONF}" UDP_IN   "${CSF_UDP_PORTS}" || _wfail=1
    _fw_atomic_write "${CSF_CONF}" UDP_OUT  "${CSF_UDP_OUT}"   || _wfail=1
    _fw_atomic_write "${CSF_CONF}" IPV6     "${_ipv6}"         || _wfail=1
    _fw_atomic_write "${CSF_CONF}" TCP6_IN  "${_tcp_in}"       || _wfail=1
    _fw_atomic_write "${CSF_CONF}" TCP6_OUT "${_tcp_in}"       || _wfail=1

    if (( _wfail != 0 )); then
        add_output_line "[FAIL] Could not write ${CSF_CONF} - nothing was reloaded."
        # ONE authoritative source. The failure handler never falls back to the
        # .agent-bak copy: that file is produced by each individual write and
        # may hold a PARTIAL state, which would be a rollback to a half-written
        # configuration. The snapshot is the only trustworthy original.
        if _fw_conf_restore "${_orig}"; then
            add_output_line "[OK] csf.conf restored from the snapshot."
        else
            add_output_line "[FAIL] Could not restore csf.conf from ${_orig}"
            add_output_line "[FAIL] Restore by hand: cp -f ${_orig} ${CSF_CONF}"
        fi
        _fw_watch_disarm
        show_pane "Failed"
        return 1
    fi

    # A source-restricted emergency allow is OPT-IN and explained, never silent:
    # csf.allow grants that address UNRESTRICTED access to every port.
    if [[ -n "${_peer}" ]]; then
        add_output_line ""
        add_output_line "[WARN] csf.allow would grant ${_peer} access to EVERY port,"
        add_output_line "[WARN] not just SSH - that is wider than a lockout guard needs."
        local _allow_ans=""
        if prompt_input "Grant ${_peer} unrestricted access in csf.allow? (y/N):" _allow_ans ""; then
            case "${_allow_ans}" in
                y|Y|yes|YES)
                    _csf_allow_add "${_peer}" "${_ssh_csv}" \
                        || add_output_line "[WARN] Could not add ${_peer} to csf.allow."
                    ;;
                *)
                    add_output_line "[INFO] Not added - SSH port rules remain the guard."
                    ;;
            esac
        fi
    fi

    add_output_line ""
    add_output_line "[OK] TESTING  = \"0\"  (live firewall)"
    add_output_line "[OK] TCP_IN   = \"${_tcp_in}\""
    add_output_line "[OK] UDP_IN   = \"${CSF_UDP_PORTS}\""
    add_output_line "[OK] UDP_OUT  = \"${CSF_UDP_OUT}\""
    add_output_line "[OK] IPV6     = \"${_ipv6}\""

    if ! command -v csf >/dev/null 2>&1; then
        add_output_line "[WARN] csf command not found - rules written but not loaded."
        _fw_watch_disarm
        show_pane "CSF not installed"
        return 1
    fi

    # ---- 7. apply, verify, then confirm or roll back ---------------------
    add_output_line ""
    add_output_line "[INFO] Reloading CSF rules (csf -r)..."
    add_output_line "[INFO] Watchdog ${FW_WATCH_MODE} armed for ${_timeout}s:"
    add_output_line "[INFO]   if this session dies, ${_snap} is restored automatically."
    show_pane "Applying CSF rules..."

    stream_cmd --keep 0 csf -r
    local _rc=$?
    add_output_line ""

    local _ver_rc=0
    _fw_verify_access "${_ssh_csv}" "${_peer}" || _ver_rc=$?

    if (( _rc == 0 )) && (( _ver_rc == 0 )); then
        # EXPLICIT confirmation is what cancels the rollback, so its FAILURE is
        # not cosmetic: an unconfirmed watchdog will restore the old rules
        # while this pane says everything is fine. Treat it as failure, and do
        # NOT restore from here - the watchdog may already own the rollback and
        # two restorers on one table is exactly what the lock exists to stop.
        if ! _fw_watch_confirm; then
            add_output_line ""
            add_output_line "[FAIL] The reload looked good but the watchdog could NOT be"
            add_output_line "[FAIL] told to stand down. It will restore ${_snap}."
            add_output_line "[INFO] This process will NOT restore alongside it."
            local _awrc=0
            _fw_watch_await_restore "${_wdir}" "${_timeout}" || _awrc=$?
            if (( _awrc == 0 )); then
                add_output_line "[INFO] The watchdog completed the rollback."
            else
                add_output_line "[WARN] The watchdog's outcome is not recorded yet."
                add_output_line "[INFO] State: ${_wdir}"
            fi
            add_output_line "[INFO] Re-run this item once the session is stable."
            show_pane "Failed"
            return 1
        fi
        add_output_line ""
        add_output_line "[OK] CSF rules reloaded and verified."
        add_output_line "[INFO] This confirms the RULES, not a live SSH connection."
        add_output_line "[INFO] Truly proven when this session survives the next minute."
        _fw_snapshot_reap
    else
        add_output_line ""
        if (( _rc != 0 )); then
            add_output_line "[FAIL] csf -r exited ${_rc}."
        else
            add_output_line "[FAIL] Verification failed - inbound SSH access not confirmed."
        fi
        add_output_line ""

        # The watchdog must be silenced BEFORE this process restores; if it
        # cannot be, this process must not restore at all.
        local _silenced=0 _rrc=0
        _fw_watch_confirm && _silenced=1
        if (( _silenced == 0 )); then
            add_output_line "[WARN] Could not silence the watchdog before rollback."
        fi

        add_output_line "[WARN] Rolling back the firewall to ${_snap}..."
        _fw_rollback "${_snap}" || _rrc=$?
        case "${_rrc}" in
            0)
                add_output_line "[OK] Rollback performed by ${FW_ROLLBACK_BY}."
                add_output_line "[OK] Restored ${FW_RESTORE_DONE}/${FW_RESTORE_EXPECT} files."
                if [[ -n "${FW_RESTORE_UNVERIFIED}" ]]; then
                    add_output_line "[WARN] Applied but NOT proven against the snapshot:"
                    add_output_line "[WARN]   ${FW_RESTORE_UNVERIFIED}"
                fi
                local _vrc=0
                _fw_verify_access "${_ssh_csv}" "${_peer}" || _vrc=$?
                if (( _vrc == 0 )); then
                    add_output_line "[OK] Management access verified after rollback."
                else
                    add_output_line "[WARN] The restored rules still do not show the SSH port."
                    add_output_line "[INFO] Your session is evidence it works; if it drops, run:"
                    add_output_line "[INFO]   iptables-restore < ${_snap}/rules.v4"
                fi
                _fw_snapshot_reap
                ;;
            3)
                # The watchdog holds the lock, so IT owns the rollback.
                add_output_line "[INFO] Rollback owner: ${FW_ROLLBACK_BY} (not this process)."
                add_output_line "[INFO] This process did NOT restore - two restorers on one"
                add_output_line "[INFO] table is the race the rollback lock prevents."
                local _awrc2=0
                _fw_watch_await_restore "${_wdir}" "${_timeout}" || _awrc2=$?
                if (( _awrc2 == 0 )); then
                    add_output_line "[OK] The watchdog completed the rollback."
                else
                    add_output_line "[WARN] The watchdog reported no completed rollback yet."
                    add_output_line "[INFO] State: ${_wdir}"
                fi
                ;;
            *)
                add_output_line "[FAIL] Rollback PARTIAL (${FW_RESTORE_DONE}/${FW_RESTORE_EXPECT})"
                add_output_line "[FAIL] by ${FW_ROLLBACK_BY:-unknown}."
                [[ -n "${FW_RESTORE_FAILED}" ]] && \
                    add_output_line "[FAIL] Could not restore: ${FW_RESTORE_FAILED}"
                add_output_line "[FAIL] Restore by hand NOW:"
                add_output_line "       iptables-restore < ${_snap}/rules.v4"
                add_output_line "[INFO] If IPv6 matters: ip6tables-restore < ${_snap}/rules.v6"
                add_output_line "[INFO] Diagnostic state kept: ${_wdir}"
                ;;
        esac
        _fw_lock_release "$(_fw_watch_root)/active.lock" "${_slot}"
        show_pane "CSF reload rolled back"
        return 1
    fi

    # ---- 8. lfd -----------------------------------------------------------
    _fw_atomic_write "${CSF_CONF}" LFDSTART "1" \
        || add_output_line "[WARN] Could not set LFDSTART."
    _csf_lfd_enable \
        || add_output_line "[WARN] lfd is not running - intrusion detection is OFF."

    add_output_line ""
    add_output_line "[OK] CSF configured."
    add_output_line "[INFO] Review the live rules with: csf -l | head -60"
    _fw_lock_release "$(_fw_watch_root)/active.lock" "${_slot}"
    show_pane "CSF configured"
    return 0
}
# ---------------------------------------------------------------------------
# install_nginx — build Nginx from source, with the ModSecurity connector as a
# dynamic module when it has already been downloaded.
# ---------------------------------------------------------------------------
# ---------------------------------------------------------------------------
# _nginx_ensure_modsec_ldpath — make libmodsecurity visible to the dynamic
# linker. ModSecurity installs into /usr/local/lib, which is NOT searched by
# default, so nginx aborts with
#   dlopen(...ngx_http_modsecurity_module.so) failed
#   (libmodsecurity.so.3: cannot open shared object file)
# Writes /etc/ld.so.conf.d/modsecurity.conf, re-runs ldconfig and verifies.
# Idempotent. Returns 0 only when the linker can resolve the library.
# ---------------------------------------------------------------------------
_nginx_ensure_modsec_ldpath() {
    local _conf="${MODSEC_LD_CONF:-/etc/ld.so.conf.d/modsecurity.conf}"
    local _d="" _want="" _cur="" _ok=0
    local -a _dirs=()

    # Prefer the directories that really contain the library.
    for _d in /usr/local/lib /usr/local/lib64 /usr/lib64 /usr/lib; do
        if compgen -G "${_d}/libmodsecurity.so*" >/dev/null 2>&1; then
            _dirs+=("${_d}")
        fi
    done
    # Nothing on disk yet: still point at the default install prefix so a
    # later build is picked up without another edit.
    (( ${#_dirs[@]} == 0 )) && _dirs=("/usr/local/lib")

    if ! mkdir -p /etc/ld.so.conf.d 2>/dev/null; then
        return 1
    fi

    _want="$(printf '%s\n' "${_dirs[@]}")"
    if [[ -r "${_conf}" ]]; then
        _cur="$(grep -v '^[[:space:]]*#' "${_conf}" 2>/dev/null | grep -v '^[[:space:]]*$')"
    fi

    if [[ "${_cur}" == "${_want}" ]]; then
        add_output_line "[OK] Linker path already set in ${_conf}"
    else
        if ! printf '%s\n' "${_dirs[@]}" > "${_conf}" 2>/dev/null; then
            add_output_line "[FAIL] Cannot write ${_conf}"
            return 1
        fi
        add_output_line "[OK] Linker path written: ${_conf} -> ${_dirs[*]}"
    fi

    if command -v ldconfig >/dev/null 2>&1; then
        ldconfig 2>/dev/null || true
        if ldconfig -p 2>/dev/null | grep -q 'libmodsecurity'; then
            _ok=1
        fi
        if (( _ok == 1 )); then
            add_output_line "[OK] libmodsecurity is visible to the dynamic linker."
            return 0
        fi
        add_output_line "[FAIL] ldconfig -p does not list libmodsecurity."
        add_output_line "[INFO] Searched: ${_dirs[*]}"
        return 1
    fi

    # No ldconfig available: fall back to checking the soname on disk.
    if compgen -G "/usr/local/lib/libmodsecurity.so*" >/dev/null 2>&1; then
        return 0
    fi
    return 1
}

# ---------------------------------------------------------------------------
# _nginx_modsec_diag — dump the two locations the ModSecurity check uses.
# Printed whenever the dynamic module cannot be enabled, so the reason is
# visible in the pane instead of being guessed at.
# ---------------------------------------------------------------------------
_nginx_modsec_diag() {
    local _l=""

    add_output_line "[DEBUG] ls -la /usr/src/ModSecurity-nginx/"
    if [[ -d /usr/src/ModSecurity-nginx ]]; then
        while IFS= read -r _l; do
            add_output_line "       ${_l}"
        done < <(ls -la /usr/src/ModSecurity-nginx/ 2>&1)
    else
        add_output_line "       (directory does not exist)"
    fi

    add_output_line "[DEBUG] ls -la /usr/local/lib/ | grep modsecurity"
    local _g=""
    _g="$(ls -la /usr/local/lib/ 2>/dev/null | grep -i modsecurity)"
    if [[ -n "${_g}" ]]; then
        while IFS= read -r _l; do
            add_output_line "       ${_l}"
        done < <(printf '%s\n' "${_g}")
    else
        add_output_line "       (no libmodsecurity in /usr/local/lib)"
    fi
}

# ---------------------------------------------------------------------------
# _ask_force_rebuild <message> — ask a yes/no question and read ONE key.
# Returns 0 for y/Y. Mouse reporting is disabled while reading so a stray click
# cannot inject escape bytes. Empty or any other key means "no".
# ---------------------------------------------------------------------------
_ask_force_rebuild() {
    local _msg="$1" _k=""

    add_output_line "[INFO] ${_msg}"
    show_pane "Force rebuild?"

    printf '\e[?1000l\e[?1006l' 2>/dev/null >/dev/tty
    if [[ -r /dev/tty ]]; then
        IFS= read -rsn1 -t 60 _k </dev/tty || _k=""
    else
        IFS= read -rsn1 -t 60 _k || _k=""
    fi
    printf '\e[?1000h\e[?1006h' 2>/dev/null >/dev/tty

    case "${_k}" in
        y|Y) return 0 ;;
        *)   return 1 ;;
    esac
}

# ---------------------------------------------------------------------------
# _dnf_log_tail <file> [n] — echo the last lines of a captured dnf log.
# Used to explain a failed install instead of silently continuing to ./configure.
# ---------------------------------------------------------------------------
_dnf_log_tail() {
    local _log="$1" _n="${2:-15}" _line=""
    [[ -s "${_log}" ]] || return 0
    add_output_line "[INFO] Last ${_n} lines of $(basename "${_log}"):"
    while IFS= read -r _line; do
        add_output_line "       ${_line}"
    done < <(tail -n "${_n}" "${_log}" 2>/dev/null)
}

# ---------------------------------------------------------------------------
# _dnf_install_pkgs <logfile> <arg> [arg...]
#
# The one dnf transaction every caller shares: the remaining arguments are
# whatever dnf should receive (flags AND package names). Keeping a single
# implementation is what keeps --setopt=install_weak_deps=False, </dev/null and
# the timeout on every install, instead of on whichever caller was written
# most recently.
# `set -o pipefail` inside the child makes the pipeline report dnf's status
# rather than tee's, so a repo/network error cannot be mistaken for success.
# ---------------------------------------------------------------------------
_dnf_install_pkgs() {
    local _log="$1"
    shift
    # Layered defence against every way dnf can block or die on a prompt:
    #   </dev/null            stdin can never supply an answer, so a prompt fails
    #                         immediately instead of hanging the TUI forever
    #   --setopt=assumeyes=1  belt-and-braces with -y; some paths only honour the
    #                         option form, and GPG key import asks separately
    #   timeout N             a hung mirror or a stuck transaction cannot wedge
    #                         the menu for ever (exit 124 is reported distinctly)
    # Extra args (--allowerasing / --nogpgcheck) arrive from the caller.
    stream_cmd --keep 0 bash -c '
        log="$1"; shift
        tmo="$1"; shift
        set -o pipefail
        # dnf is Python and block-buffers its stdout when it is a pipe, so the
        # pane and the log stayed empty until the transaction ended - and were
        # lost outright when the child was killed mid-prompt. Unbuffered writes
        # from dnf plus an unbuffered tee make both streams current per line.
        export PYTHONUNBUFFERED=1
        _tee_to() {
            if command -v stdbuf >/dev/null 2>&1; then
                stdbuf -o0 -e0 tee -a "$1"
            else
                tee -a "$1"
            fi
        }
        if command -v timeout >/dev/null 2>&1; then
            timeout "$tmo" dnf install -y \
                --setopt=assumeyes=1 --setopt=install_weak_deps=False \
                "$@" </dev/null 2>&1 | _tee_to "$log"
        else
            dnf install -y \
                --setopt=assumeyes=1 --setopt=install_weak_deps=False \
                "$@" </dev/null 2>&1 | _tee_to "$log"
        fi
    ' _ "${_log}" "${DNF_TIMEOUT}" "$@"
}

# _dnf_install_build_pkgs <logfile> [extra dnf args...] — the toolchain only.
_dnf_install_build_pkgs() {
    local _log="$1"
    shift
    _dnf_install_pkgs "${_log}" "$@" "${SEC_BUILD_PKGS[@]}"
}

# ---------------------------------------------------------------------------
# _dnf_repo_keys_import — trust the repository signing keys BEFORE dnf runs.
#
# Root cause of the exit-130 reports on fresh servers: the repository key is
# not imported yet, so `dnf install` stops at
#     Importing GPG key 0x...: Is this ok [y/N]:
# and even -y/assumeyes does not always satisfy that particular prompt. stdin
# is bound to /dev/null (a prompt must never hang the TUI), the prompt reads
# EOF, and the transaction dies as 130 (SIGINT) having installed nothing.
#
# Importing the keys up front is idempotent, needs no transaction, and removes
# the prompt from the picture. Returns 0 only when at least one key file was
# present AND at least one `rpm --import` succeeded.
# ---------------------------------------------------------------------------
_dnf_repo_keys_import() {
    local _k="" _seen=0 _ok=0
    [[ -d /etc/pki/rpm-gpg ]] || return 1
    for _k in /etc/pki/rpm-gpg/RPM-GPG-KEY-* /etc/pki/rpm-gpg/*.asc; do
        [[ -f "${_k}" ]] || continue
        _seen=1
        rpm --import "${_k}" >/dev/null 2>&1 && _ok=$((_ok + 1))
    done
    (( _seen == 1 )) || return 1
    (( _ok > 0 ))
}

# ---------------------------------------------------------------------------
# _dnf_repo_keys_present — is ANY rpm public key already trusted?
# Fallback for the (rare) image with no importable key file under
# /etc/pki/rpm-gpg: a keyring that already holds a key needs no downgrade.
# ---------------------------------------------------------------------------
_dnf_repo_keys_present() {
    rpm -qa 'gpg-pubkey*' 2>/dev/null | head -n 1 | grep -q .
}

# ---------------------------------------------------------------------------
# _pkg_install_build_tools — install SEC_BUILD_PKGS and PROVE it worked.
#
# This used to be an unchecked `stream_cmd dnf install ...` whose output was
# then wiped by the next quiet `stream_cmd --keep 0`, so a failed install left
# no trace and the build died later with "gcc: command not found" /
# "C++ compiler cannot create executables". Four rules now:
#   1. skip the transaction when every tool is already present;
#   2. import the repository GPG keys first, so no prompt can ever appear;
#   3. keep the dnf output in a log file (the pane buffer can be cleared);
#   4. honour the exit status AND verify each tool, aborting with the reason.
# The GPG decision is made from the keyring, never from the log: dnf dies with
# a truncated log precisely when a prompt kills it, so a log-driven retry is
# unreliable by construction.
# Returns 0 only when every tool in SEC_BUILD_TOOLS resolves.
# ---------------------------------------------------------------------------
_pkg_install_build_tools() {
    local _t="" _rc=0 _log="" _missing=() _still=()

    TMP_DIR="${TMP_DIR:-${AGENT_DIR}/tmp}"
    mkdir -p "${TMP_DIR}" 2>/dev/null
    _log="${TMP_DIR}/dnf-build-tools.log"

    # 1) Anything to do?
    for _t in "${SEC_BUILD_TOOLS[@]}"; do
        command -v "${_t}" >/dev/null 2>&1 || _missing+=("${_t}")
    done
    if (( ${#_missing[@]} == 0 )); then
        add_output_line "[OK] Build tools already installed: ${SEC_BUILD_TOOLS[*]}"
        return 0
    fi

    add_output_line "[INFO] Missing build tools: ${_missing[*]}"
    add_output_line "[INFO] Packages: ${SEC_BUILD_PKGS[*]}"

    if ! command -v dnf >/dev/null 2>&1; then
        add_output_line "[FAIL] dnf is not available on this system."
        add_output_line "[INFO] The security-module build supports RHEL/Rocky/AlmaLinux 9."
        return 1
    fi

    show_pane "Installing prerequisites..."
    : > "${_log}" 2>/dev/null

    # ---- Signature verification (decided from the keyring, not the log) ----
    # The failure this replaces: the transaction aborted on the GPG import
    # prompt with exit 130, and the retry that was supposed to rescue it never
    # fired, because it looked for "GPG" in a log that dnf had never flushed.
    # Key trust is observable before the transaction starts, so it is settled
    # here and no failure path has to guess.
    #
    #   DNF_NOGPGCHECK=1        -> operator asked; announced.
    #   key importable/present  -> normal, fully verified transaction.
    #   no trusted key at all   -> a verified transaction cannot succeed, so
    #                              --nogpgcheck is set up front and announced,
    #                              with the exact command to restore checks.
    local -a _dnf_args=()
    local _gpg_off=0 _keys_trusted=0
    if _dnf_repo_keys_import; then
        _keys_trusted=1
        add_output_line "[OK] Repository GPG keys imported."
    elif _dnf_repo_keys_present; then
        _keys_trusted=1
        add_output_line "[OK] Repository GPG keys already trusted."
    fi

    if [[ "${DNF_NOGPGCHECK}" == "1" ]]; then
        _dnf_args+=(--nogpgcheck)
        _gpg_off=1
        add_output_line "[WARN] DNF_NOGPGCHECK=1 - RPM signatures will NOT be verified."
    elif (( _keys_trusted == 0 )); then
        _dnf_args+=(--nogpgcheck)
        _gpg_off=1
        add_output_line "[WARN] No usable repository signing key was found or imported."
        add_output_line "[WARN] RPM signatures will NOT be verified for this transaction."
        add_output_line "[INFO] Without a trusted key a verified transaction cannot succeed."
        add_output_line "[INFO] To restore verification afterwards:"
        add_output_line "       rpm --import /etc/pki/rpm-gpg/RPM-GPG-KEY-Rocky-*"
    fi

    _dnf_install_build_pkgs "${_log}" "${_dnf_args[@]}"
    _rc=$?

    # A distinct message per failure mode. 124 is `timeout`; 130 is SIGINT, which
    # is what a child killed by a prompt/abort looks like.
    if (( _rc == 124 )); then
        add_output_line ""
        add_output_line "[FAIL] dnf install timed out after ${DNF_TIMEOUT}s."
        add_output_line "[INFO] A slow or unreachable mirror is the usual cause."
        _dnf_log_tail "${_log}" 20
        add_output_line "[INFO] Check the repositories, then retry:"
        add_output_line "       dnf repolist"
        return 1
    fi

    # One automatic retry, never gated on the log: a GPG/key failure leaves a
    # truncated log, and a conflict only decides which extra flag is added.
    if (( _rc != 0 )); then
        local -a _retry=()
        local _first_log="${_log}"
        if (( _gpg_off == 0 )); then
            _retry+=(--nogpgcheck)
            add_output_line ""
            add_output_line "[WARN] dnf failed with signature verification enabled."
            add_output_line "[WARN] Retrying once with --nogpgcheck: RPM signatures will"
            add_output_line "[WARN] NOT be verified for this transaction."
            add_output_line "[INFO] Import the repository key and retry to keep them verified:"
            add_output_line "       rpm --import /etc/pki/rpm-gpg/RPM-GPG-KEY-*"
        fi
        if grep -qiE 'conflict|obsolet|allowerasing' "${_first_log}" 2>/dev/null; then
            _retry+=(--allowerasing)
            add_output_line ""
            add_output_line "[WARN] Package conflict detected - retrying with --allowerasing."
            add_output_line "[WARN] A package may be replaced; see the log below."
        fi
        if (( ${#_retry[@]} > 0 )); then
            _log="${_first_log}.retry"
            : > "${_log}" 2>/dev/null
            _dnf_install_build_pkgs "${_log}" "${_retry[@]}"
            _rc=$?
        fi
    fi

    if (( _rc != 0 )); then
        add_output_line ""
        if (( _rc == 130 )); then
            add_output_line "[FAIL] dnf was interrupted (SIGINT, exit 130)."
            add_output_line "[INFO] Repository keys are imported before the transaction, so"
            add_output_line "[INFO] this is no longer the GPG prompt that aborted fresh"
            add_output_line "[INFO] servers. A prompt from another source (disabled repo,"
            add_output_line "[INFO] package conflict, mirror credentials) still can."
            add_output_line "[INFO] Nothing was installed."
        else
            add_output_line "[FAIL] dnf install failed (exit ${_rc})."
        fi
        add_output_line "[INFO] Build tools were NOT installed - the build cannot work."
        _dnf_log_tail "${_log}" 20
        add_output_line "[INFO] Check network access and the configured dnf repositories:"
        add_output_line "       dnf repolist"
        add_output_line "       dnf install -y ${SEC_BUILD_PKGS[*]}"
        return 1
    fi

    # 3) Prove it. dnf can exit 0 while a package was skipped (module filtering,
    #    a broken mirror returning an empty transaction, etc).
    for _t in "${SEC_BUILD_TOOLS[@]}"; do
        command -v "${_t}" >/dev/null 2>&1 || _still+=("${_t}")
    done
    if (( ${#_still[@]} > 0 )); then
        add_output_line ""
        add_output_line "[FAIL] Build tool(s) still missing after dnf install: ${_still[*]}"
        add_output_line "[INFO] Refusing to start the build - it would fail with"
        add_output_line "[INFO] 'C++ compiler cannot create executables'."
        _dnf_log_tail "${_log}" 20
        add_output_line "[INFO] Install them manually, then retry this menu item:"
        add_output_line "       dnf install -y ${SEC_BUILD_PKGS[*]}"
        return 1
    fi

    add_output_line "[OK] All build tools verified: ${SEC_BUILD_TOOLS[*]}"
    return 0
}

# ---------------------------------------------------------------------------
# install_nginx — build Nginx from source, with the ModSecurity connector as a
# dynamic module when it is installed.
# ---------------------------------------------------------------------------
install_nginx() {
    LOG_BUFFER=()
    add_output_line "[INFO] Nginx will become the reverse proxy on 80/443."

    # ---- Optional clean rebuild -------------------------------------------
    if command -v nginx >/dev/null 2>&1; then
        if _ask_force_rebuild "Nginx is currently installed. Do you want to force a complete clean rebuild? (y/N)"; then
            add_output_line "[INFO] Removing the previous Nginx build artefacts..."
            rm -f "${NGINX_PREFIX:-/etc/nginx}/modules/ngx_http_modsecurity_module.so" 2>/dev/null
            rm -rf "${TMP_DIR:-/tmp}/nginx-build" 2>/dev/null
            rm -rf "${TMP_DIR:-/tmp}/modsec-nginx-build" 2>/dev/null
            add_output_line "[OK] Cleared - a full clean build will run."
        fi
    fi

    # ---- ModSecurity presence: ABSOLUTE paths, decided up front ------------
    # Deliberately hardcoded and evaluated FIRST, so the result is always visible
    # in the pane even when a later step fails.
    local _ms_lib="NO" _ms_conn="NO"
    if [[ -f /usr/local/lib/libmodsecurity.so ]] \
       || compgen -G "/usr/local/lib/libmodsecurity.so.*" >/dev/null 2>&1 \
       || [[ -f /usr/local/lib64/libmodsecurity.so ]] \
       || compgen -G "/usr/local/lib64/libmodsecurity.so.*" >/dev/null 2>&1 \
       || [[ -f /usr/lib64/libmodsecurity.so ]] \
       || [[ -f /usr/lib/libmodsecurity.so ]]; then
        _ms_lib="YES"
    fi
    [[ -f /usr/src/ModSecurity-nginx/config ]] && _ms_conn="YES"

    add_output_line "[DEBUG] Check: lib exists? ${_ms_lib}, connector exists? ${_ms_conn}"
    add_output_line "[DEBUG] Paths: /usr/local/lib/libmodsecurity.so* and /usr/src/ModSecurity-nginx/config"

    show_pane "Checking ports..."

    # 80/443 must already be free of IceWarp's PUBLIC listeners. The proxy-first
    # step (menu 8) binds IceWarp to 127.0.0.1, so nothing is changed behind the
    # operator's back here. Crucially, the LISTENER IS IDENTIFIED first: when
    # nginx already owns 80/443 (a re-run) there is no conflict and no prompt.
    local _dump=""
    if command -v ss >/dev/null 2>&1; then
        _dump="$(ss -lntp 2>/dev/null)"
    fi
    if [[ -z "${_dump}" ]] && command -v netstat >/dev/null 2>&1; then
        _dump="$(netstat -lntp 2>/dev/null)"
    fi

    # Process names holding 80 and 443 (from users:(("name",pid=..)) columns).
    local _own80="" _own443=""
    _own80="$(printf '%s\n' "${_dump}" | grep -E '[:.]80[[:space:]]' \
              | sed -n 's/.*users:((\"\([^"]*\)\".*/\1/p' | sort -u | tr '\n' ' ')"
    _own443="$(printf '%s\n' "${_dump}" | grep -E '[:.]443[[:space:]]' \
              | sed -n 's/.*users:((\"\([^"]*\)\".*/\1/p' | sort -u | tr '\n' ' ')"

    local _busy80=0 _busy443=0 _o=""
    port_is_listening 80  "${_dump}" && _busy80=1
    port_is_listening 443 "${_dump}" && _busy443=1

    # Ignore nginx itself: it legitimately owns these ports on a re-run.
    local _conflict=0
    for _o in ${_own80} ${_own443}; do
        [[ "${_o}" == "nginx" ]] && continue
        _conflict=1
    done
    # Port held by an unidentified process -> treat as a conflict.
    if (( _busy80 || _busy443 )) && [[ -z "${_own80}${_own443}" ]]; then
        _conflict=1
    fi
    # Nothing listening at all -> no conflict.
    if (( _busy80 == 0 && _busy443 == 0 )); then
        _conflict=0
    fi

    if (( _conflict == 0 )); then
        if (( _busy80 || _busy443 )); then
            add_output_line "[OK] Ports 80/443 are already served by nginx - no conflict."
        else
            add_output_line "[OK] Ports 80/443 are free."
        fi
    else
        add_output_line "[WARN] Ports 80/443 are in use by: ${_own80}${_own443:-unknown}"
        add_output_line "[WARN] Run menu 8 -> 1) Bind IceWarp Web to 127.0.0.1 first."
        add_output_line ""
        add_output_line "Do you want to continue anyway? (y/N)"
        show_pane "Ports in use"

        local _ans=""
        printf '\e[?1000l\e[?1006l' 2>/dev/null >/dev/tty
        if [[ -r /dev/tty ]]; then
            IFS= read -rsn1 -t 60 _ans </dev/tty || _ans=""
        else
            IFS= read -rsn1 -t 60 _ans || _ans=""
        fi
        printf '\e[?1000h\e[?1006h' 2>/dev/null >/dev/tty

        case "${_ans}" in
            y|Y)
                add_output_line "[INFO] Continuing at operator request."
                show_pane
                ;;
            *)
                add_output_line ""
                add_output_line "[INFO] Aborted - free ports 80/443 first."
                show_pane "Aborted"
                return 1
                ;;
        esac
    fi
    add_output_line ""

    add_output_line ""
    add_output_line "[INFO] Installing build prerequisites..."
    # Installs SEC_BUILD_PKGS and verifies every tool actually resolves before
    # the build starts. A failed/short install aborts here, with the dnf reason.
    if ! _pkg_install_build_tools; then
        show_pane "Prerequisites failed"
        return 1
    fi

    if ! fetch_and_extract_security_sources; then
        return 1
    fi
    add_output_line "[INFO] Using Nginx archive: ${NGINX_SRC_FILE}"
    show_pane "Extracting Nginx..."

    # Unpack into a scratch dir; the tarball holds a single nginx-<version>/.
    local _build="${TMP_DIR}/nginx-build"
    rm -rf "${_build}"
    if ! mkdir -p "${_build}" 2>/dev/null; then
        add_output_line "[FAIL] Cannot create ${_build}"
        rm -rf "${_build}"
        show_pane "Failed"
        return 1
    fi
    if ! tar -xzf "${NGINX_SRC_FILE}" -C "${_build}" 2>/dev/null; then
        add_output_line "[FAIL] Could not extract ${SEC_NGINX_NAME}"
        rm -rf "${_build}"
        show_pane "Failed"
        return 1
    fi

    local _dir=""
    if ! _dir="$(sec_find_srcdir "${_build}" configure)"; then
        add_output_line "[FAIL] ./configure not found - unexpected ${SEC_NGINX_NAME} layout."
        add_output_line "[INFO] Extracted into ${_build}:"
        while IFS= read -r _line; do
            add_output_line "       ${_line}"
        done < <(find "${_build}" -maxdepth 2 2>/dev/null)
        rm -rf "${_build}"
        show_pane "Failed"
        return 1
    fi
    add_output_line "[OK] Nginx source ready: ${_dir}"

    local _cfg="--prefix=${NGINX_PREFIX:-/etc/nginx} --sbin-path=/usr/sbin/nginx"
    _cfg+=" --conf-path=${NGINX_CONF} --pid-path=/run/nginx.pid"
    _cfg+=" --with-http_ssl_module --with-http_realip_module --with-http_v2_module"
    # Layer-4 routing for the IceWarp Remote Console: the stream layer reads the
    # TLS ClientHello (SNI) and the client IP, then decides console vs webmail.
    # ssl_preread is what makes SNI routing possible without terminating TLS.
    _cfg+=" --with-stream --with-stream_ssl_module --with-stream_ssl_preread_module"
    local _conn="/usr/src/ModSecurity-nginx"
    local _want_module=0

    # Both halves present -> force the module on. Paths are absolute by design.
    if [[ "${_ms_lib}" == "YES" && "${_ms_conn}" == "YES" ]]; then
        _cfg+=" --add-dynamic-module=${_conn}"
        _want_module=1
        add_output_line "[OK] ModSecurity found - building the dynamic module from ${_conn}."
    else
        add_output_line "[WARN] Building Nginx WITHOUT ModSecurity."
        add_output_line "[WARN] Reason: lib=${_ms_lib} (/usr/local/lib/libmodsecurity.so), connector=${_ms_conn} (/usr/src/ModSecurity-nginx/config)"
        _nginx_modsec_diag
        # Last chance: try to restore the connector from the bundle.
        if [[ "${_ms_lib}" == "YES" && "${_ms_conn}" == "NO" ]]; then
            add_output_line "[INFO] Attempting to restore the connector from the bundle..."
            if sec_install_connector && [[ -f "${_conn}/config" ]]; then
                _cfg+=" --add-dynamic-module=${_conn}"
                _want_module=1
                _ms_conn="YES"
                add_output_line "[OK] Connector restored - building the dynamic module."
            else
                add_output_line "[FAIL] Could not restore /usr/src/ModSecurity-nginx/config"
            fi
        fi
    fi

    add_output_line "[INFO] ./configure ${_cfg}"
    show_pane "Compiling Nginx..."
    stream_cmd --keep 1 sh -c "cd '${_dir}' && ./configure ${_cfg} && make && make install"

    local _rc=$?
    add_output_line ""

    # The dynamic module is produced in <source>/objs. `make install` may not
    # copy it, so save it to a stable location BEFORE the build tree is removed.
    if (( _rc == 0 )); then
        local _so="" _prefix="${NGINX_PREFIX:-/etc/nginx}"
        local _dst="${_prefix}/modules/ngx_http_modsecurity_module.so"
        _so="$(find "${_build}" -maxdepth 3 -type f -name 'ngx_http_modsecurity_module.so' 2>/dev/null | head -1)"
        if [[ -n "${_so}" ]]; then
            if mkdir -p "${_prefix}/modules" 2>/dev/null \
               && cp -f "${_so}" "${_dst}" 2>/dev/null \
               && [[ -f "${_dst}" ]]; then
                add_output_line "[OK] ModSecurity module saved: ${_dst}"
            else
                add_output_line "[FAIL] Could not copy the module to ${_dst}"
                (( _want_module )) && _rc=1
            fi
        elif (( _want_module )); then
            # We asked for the module: silence here means Configure Nginx will
            # later fail with "unknown directive modsecurity".
            add_output_line "[FAIL] The ModSecurity module was requested but was not built."
            add_output_line "[INFO] Check the ./configure output above for connector errors."
            _rc=1
        else
            add_output_line "[INFO] Built without ModSecurity - no module to save."
        fi
    fi

    # Remove the build tree on both outcomes so the next run starts clean.
    rm -rf "${_build}"
    if (( _rc == 0 )) && command -v nginx >/dev/null 2>&1; then
        if (( _want_module )); then
            add_output_line "[OK] Dynamic module in place: ${_prefix}/modules/ngx_http_modsecurity_module.so"
        fi
        add_output_line ""
        add_output_line "[WARN] If Nginx fails to start, ensure IceWarp is bound to"
        add_output_line "[WARN] 127.0.0.1:443 and NOT *:443 (menu 8 -> 1)."
        add_output_line "[INFO] Check with: ss -lntp | grep ':443'"
        add_output_line "[OK] Nginx installed. Next: 'Configure Nginx'."
        show_pane "Nginx installed"
        return 0
    fi
    add_output_line "[FAIL] Nginx build failed (exit ${_rc})."
    add_output_line "[INFO] Full log is in the pane above."
    show_pane "Failed"
    return 1
}

# ---------------------------------------------------------------------------
# nginx_running — true when an nginx master process is alive.
# A stale /run/nginx.pid left behind by a crash contains an empty or dead PID;
# `nginx -s reload` then fails with 'invalid PID number ""'. Check the process,
# not just the pid file.
# ---------------------------------------------------------------------------
nginx_running() {
    if command -v pgrep >/dev/null 2>&1; then
        pgrep -x nginx >/dev/null 2>&1 && return 0
    fi
    local _pidf="${NGINX_PID:-/run/nginx.pid}" _pid=""
    if [[ -r "${_pidf}" ]]; then
        _pid="$(head -n 1 "${_pidf}" 2>/dev/null | tr -d '[:space:]')"
        if [[ -n "${_pid}" ]] && kill -0 "${_pid}" 2>/dev/null; then
            return 0
        fi
    fi
    return 1
}

# ---------------------------------------------------------------------------
# _nginx_log_tail — print the last error-log lines so a failed start or a
# missing listener can be diagnosed without leaving the TUI.
# ---------------------------------------------------------------------------
_nginx_log_tail() {
    local _log="${NGINX_ERROR_LOG:-/var/log/nginx/error.log}"
    [[ -r "${_log}" ]] || return 0
    add_output_line "[INFO] Last lines of ${_log}:"
    while IFS= read -r _line; do
        add_output_line "       ${_line}"
    done < <(tail -n 12 "${_log}" 2>/dev/null)
}

# ---------------------------------------------------------------------------
# Remote Console (RPC) routing — SNI-based, no extra public port.
#
# The IceWarp Remote Console speaks a raw TCP protocol that the HTTP core cannot
# proxy, so Nginx needs the stream module. Instead of exposing a second public
# port, the stream layer routes purely on the TLS ClientHello:
#
#   443/TCP ──▶ stream (ssl_preread)
#                  ├─ admin IP + console SNI ──▶ 127.0.0.1:10444 ──▶ IceWarp 127.0.0.1:443
#                  └─ everything else ─────────▶ 127.0.0.1:10443 (HTTPS + ModSecurity)
#
# Why this is better than a dedicated 4443 listener:
#   * only 80/443 stay public, so the firewall surface does not grow;
#   * webmail keeps its vhost, certificate and FULL ModSecurity inspection,
#     because it still terminates as HTTP (on loopback port 10443);
#   * the console hop is guarded by TWO independent conditions - a trusted
#     source IP (geo $admin_ip) AND a dedicated SNI - so a port scan or a
#     normal browser hitting the webmail name never reaches it.
#
# ModSecurity CANNOT inspect the console hop: it is a Layer-7 HTTP WAF and the
# stream module forwards bytes without ever parsing a request. That is by
# design; the IP allow-list, the SNI match, the firewall and IceWarp's own
# authentication are what protect it.
# ---------------------------------------------------------------------------
STREAM_CONSOLE_PORT=10444          # loopback: raw TCP -> IceWarp's TLS port
STREAM_HTTPS_PORT=10443            # loopback: internal HTTPS server (ModSecurity)

# IceWarp's own listener ports, as set by the proxy-first step (menu 8).
#
# The webmail vhost proxies to IW_HTTPS_PORT over TLS whenever IceWarp's TLS
# listener is up, and falls back to plain IW_HTTP_PORT only when it is not.
# Speaking TLS is what stops IceWarp answering with 301s to its own https
# origin; on the plain-HTTP fallback that behaviour returns, and the remedy is
# IceWarp console setting "Require SSL" on that port.
# Where IceWarp's Web (Control) service listens. Fresh installs are 80/443;
# the proxy-first step keeps those ports and only binds them to loopback, so
# the choice is recorded next to the other persistent settings and becomes the
# default on every later run.
# Set while menu 8 drives configure_nginx. User-facing hints must then say
# what actually went wrong instead of "run 8) Proxy-First", which would be
# advice to re-run the very action already in progress.
PROXY_FIRST_ACTIVE=0
IW_WEB_PORT_FILE="${IW_WEB_PORT_FILE:-${AGENT_DIR:-/root/agent}/config/icewarp_web_port.conf}"
_iw_saved_http="$(sed -n 1p "${IW_WEB_PORT_FILE}" 2>/dev/null | tr -d '[:space:]')"
_iw_saved_https="$(sed -n 2p "${IW_WEB_PORT_FILE}" 2>/dev/null | tr -d '[:space:]')"
IW_HTTP_PORT="${IW_HTTP_PORT:-${_iw_saved_http:-8080}}"
IW_HTTPS_PORT="${IW_HTTPS_PORT:-${_iw_saved_https:-8443}}"

# PROXY protocol on the loopback hop (443 -> 10443) is what keeps the real
# client IP available to ModSecurity: without it, every request would appear to
# come from 127.0.0.1 and CRS IP rules / rate limiting would be useless.
#
# ONE switch drives BOTH sides - the sender in the stream block and the
# receivers (10443 and 10444). A sender without a receiver (or the reverse) is
# what breaks the proxy, so they must never be edited independently.
#
# Set to 0 only if something in front of Nginx already speaks PROXY protocol or
# you deliberately accept losing client IPs.
STREAM_USE_PROXY_PROTOCOL="${STREAM_USE_PROXY_PROTOCOL:-1}"
CONSOLE_SNI_FILE="${CONSOLE_SNI_FILE:-${AGENT_DIR:-/root/agent}/config/console_sni.conf}"
ADMIN_IPS_FILE="${ADMIN_IPS_FILE:-${AGENT_DIR:-/root/agent}/config/admin_ips.conf}"
CONSOLE_SNI_DEFAULT="console.example.com"

# console_sni_get — dedicated DNS name routed to the console, or the default.
console_sni_get() {
    local _s=""
    if [[ -r "${CONSOLE_SNI_FILE}" ]]; then
        _s="$(head -n 1 "${CONSOLE_SNI_FILE}" 2>/dev/null | tr -d '[:space:]')"
    fi
    if [[ -n "${_s}" ]]; then
        printf '%s' "${_s}"
        return 0
    fi
    printf '%s' "${CONSOLE_SNI_DEFAULT}"
}

# admin_ips_list — trusted networks for the console, one per line.
# Accepts a comma-separated file too, so a hand-edited list still works.
# Missing file -> loopback plus the lab subnet.
admin_ips_list() {
    local _l="" _t=""
    if [[ -r "${ADMIN_IPS_FILE}" ]]; then
        while IFS= read -r _l; do
            _l="${_l%%#*}"
            _l="${_l//[[:space:]]/}"
            [[ -n "${_l}" ]] || continue
            # Split on commas so "10.0.0.0/8,192.168.1.0/24" is valid input.
            while IFS= read -r _t; do
                [[ -n "${_t}" ]] && printf '%s\n' "${_t}"
            done < <(printf '%s\n' "${_l}" | tr ',' '\n')
        done < "${ADMIN_IPS_FILE}"
        return 0
    fi
    printf '%s\n' "127.0.0.1" "192.168.75.0/24"
}

# console_sni_save <domain> — persist the console DNS name.
console_sni_save() {
    local _d="$1"
    [[ -n "${_d}" ]] || return 1
    mkdir -p "$(dirname "${CONSOLE_SNI_FILE}")" 2>/dev/null || return 1
    printf '%s\n' "${_d}" > "${CONSOLE_SNI_FILE}" 2>/dev/null
}

# ---------------------------------------------------------------------------
# Webmail hostname.
#
# The vhost serves the WEBMAIL name (icemail2.example.com), and its certificate
# must match that name. Serving the console certificate here gives every browser
# a name-mismatch error - and if that name has ever been pinned by HSTS the user
# cannot even click through.
# ---------------------------------------------------------------------------
WEBMAIL_DOMAIN_FILE="${WEBMAIL_DOMAIN_FILE:-${AGENT_DIR:-/root/agent}/config/webmail_domain.conf}"

# webmail_domain_get — the hostname the webmail vhost serves, or empty.
#   1. WEBMAIL_DOMAIN (environment override, also used by the tests)
#   2. ${AGENT_DIR}/config/webmail_domain.conf
#   3. a domain certificate already in the store that is NOT the console name
# The console name is never returned: it is a different hostname.
webmail_domain_get() {
    local _d="" _c="" _dir="" _name="" _cand=""

    if [[ -n "${WEBMAIL_DOMAIN:-}" ]]; then
        printf '%s' "${WEBMAIL_DOMAIN}"
        return 0
    fi

    if [[ -r "${WEBMAIL_DOMAIN_FILE}" ]]; then
        _d="$(head -n 1 "${WEBMAIL_DOMAIN_FILE}" 2>/dev/null | tr -d '[:space:]')"
        if [[ -n "${_d}" ]]; then
            printf '%s' "${_d}"
            return 0
        fi
    fi

    _c="$(console_sni_get)"
    for _dir in "$(ssl_store)"/*/; do
        [[ -d "${_dir}" ]] || continue
        [[ -f "${_dir}fullchain.pem" && -f "${_dir}privkey.pem" ]] || continue
        _name="$(basename "${_dir}")"
        _name="${_name#self-signed-}"
        # Skip IP certificates and the console's own certificate.
        [[ "${_name}" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] && continue
        [[ "${_name}" == "${_c}" ]] && continue
        _cand="${_name}"
        break
    done
    [[ -n "${_cand}" ]] && printf '%s' "${_cand}"
}

# admin_ips_save <comma-or-space separated list> — persist one CIDR per line.
admin_ips_save() {
    local _in="$1" _t=""
    local -a _out=()
    [[ -n "${_in}" ]] || return 1
    while IFS= read -r _t; do
        _t="${_t//[[:space:]]/}"
        [[ -n "${_t}" ]] && _out+=("${_t}")
    done < <(printf '%s\n' "${_in}" | tr ',' '\n')
    (( ${#_out[@]} > 0 )) || return 1
    mkdir -p "$(dirname "${ADMIN_IPS_FILE}")" 2>/dev/null || return 1
    printf '%s\n' "${_out[@]}" > "${ADMIN_IPS_FILE}" 2>/dev/null
}

# ---------------------------------------------------------------------------
# action_configure_rpc — edit the console DNS name and the trusted admin list
# from the TUI. Nothing about RPC access is hand-edited on disk.
# ---------------------------------------------------------------------------
action_configure_rpc() {
    LOG_BUFFER=()
    local _sni="" _ips="" _ans="" _t="" _bad=""

    _sni="$(console_sni_get)"
    _ips="$(admin_ips_list | tr '\n' ',' | sed 's/,$//')"

    add_output_line "[INFO] === RPC Access (Remote Console) ==="
    add_output_line "[INFO] The console is reached on 443 and selected by TLS SNI."
    add_output_line "[INFO] It is allowed only from the addresses listed below."
    add_output_line "[INFO] Console Domain (SNI): ${_sni}"
    add_output_line "[INFO] Allowed Admin IPs : ${_ips}"
    show_pane "RPC access"

    # ---- console DNS name --------------------------------------------------
    if ! prompt_input "[INFO] Enter the Console Domain (SNI) [current: ${_sni}]:" _ans; then
        LOG_BUFFER=()
        add_output_line "[INFO] Cancelled - nothing was changed."
        show_pane
        return 1
    fi
    _ans="${_ans#"${_ans%%[![:space:]]*}"}"
    _ans="${_ans%"${_ans##*[![:space:]]}"}"
    if [[ -n "${_ans}" ]]; then
        if ! [[ "${_ans}" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || [[ "${_ans}" != *.* ]]; then
            add_output_line "[FAIL] '${_ans}' is not a valid hostname (expected e.g. console.example.com)."
            show_pane "Failed"
            return 1
        fi
        _sni="${_ans}"
    fi

    # ---- allowed admin networks -------------------------------------------
    if ! prompt_input "[INFO] Enter Allowed Admin IPs/CIDRs (comma separated) [current: ${_ips}]:" _ans; then
        LOG_BUFFER=()
        add_output_line "[INFO] Cancelled - nothing was changed."
        show_pane
        return 1
    fi
    _ans="${_ans//[[:space:]]/}"
    if [[ -n "${_ans}" ]]; then
        # Permit IPv4/IPv6 literals and CIDR prefixes; reject anything else.
        _bad=""
        while IFS= read -r _t; do
            [[ -z "${_t}" ]] && continue
            if ! [[ "${_t}" =~ ^[0-9A-Fa-f:.]+(/[0-9]{1,3})?$ ]]; then
                _bad="${_t}"
                break
            fi
        done < <(printf '%s\n' "${_ans}" | tr ',' '\n')
        if [[ -n "${_bad}" ]]; then
            add_output_line "[FAIL] '${_bad}' is not an IP address or CIDR."
            show_pane "Failed"
            return 1
        fi
        _ips="${_ans}"
    fi

    # ---- persist -----------------------------------------------------------
    if ! console_sni_save "${_sni}"; then
        add_output_line "[FAIL] Could not write ${CONSOLE_SNI_FILE}"
        show_pane "Failed"
        return 1
    fi
    if ! admin_ips_save "${_ips}"; then
        add_output_line "[FAIL] Could not write ${ADMIN_IPS_FILE}"
        show_pane "Failed"
        return 1
    fi
    add_output_line "[OK] Saved:"
    add_output_line "       ${CONSOLE_SNI_FILE} = ${_sni}"
    add_output_line "       ${ADMIN_IPS_FILE} = $(admin_ips_list | tr '\n' ' ')"

    # ---- apply -------------------------------------------------------------
    add_output_line ""
    add_output_line "[INFO] Applying to Nginx..."
    if ! configure_nginx; then
        add_output_line "[WARN] Saved, but Nginx was not reconfigured."
        add_output_line "[INFO] Fix the reported problem, then run 'Configure Nginx'."
        return 1
    fi

    add_output_line ""
    add_output_line "[OK] RPC Access updated. Console Domain: ${_sni}, Allowed IPs: ${_ips}"
    show_pane "RPC access updated"
    return 0
}

# ---------------------------------------------------------------------------
# _nginx_has_stream — true when this nginx has both stream and ssl_preread.
# ---------------------------------------------------------------------------
_nginx_has_stream() {
    local _v=""
    _v="$(nginx -V 2>&1)"
    [[ "${_v}" == *--with-stream* ]] || return 1
    [[ "${_v}" == *--with-stream_ssl_preread_module* ]] || return 1
    return 0
}

# ---------------------------------------------------------------------------
# _nginx_write_stream_routing — (re)write the managed stream{} block that does
# the SNI routing. The block lives in the MAIN context and is replaced between
# the BEGIN/END markers, so an older 4443-style block disappears on upgrade.
# ---------------------------------------------------------------------------
_nginx_write_stream_routing() {
    local _conf="${NGINX_CONF:-/etc/nginx/nginx.conf}"
    local _tmp="${_conf}.stream.$$"
    local _sni="" _ip="" _listen_addr=""

    [[ -f "${_conf}" ]] || return 1
    _sni="$(console_sni_get)"
    _listen_addr="$(nginx_bind_ip)"

    # Keep a copy of the live file BEFORE touching it. A generated block that
    # fails `nginx -t` must never be left on disk: nginx would keep running on
    # its in-memory config, but the next restart or reboot would refuse to start
    # and take 443 - and with it every site and the console - offline.
    cp -a "${_conf}" "${_conf}.agent-prev" 2>/dev/null

    # Drop any previous managed block first (idempotent rewrite).
    awk '
        /^# BEGIN IceWarp RPC stream/ { skip = 1; next }
        /^# END IceWarp RPC stream/   { skip = 0; next }
        skip != 1 { print }
    ' "${_conf}" > "${_tmp}" 2>/dev/null || { rm -f "${_tmp}"; return 1; }

    {
        printf '\n'
        printf '# BEGIN IceWarp RPC stream (managed by the IceWarp Health Agent)\n'
        printf '# 443 is routed on the TLS ClientHello (SNI + source IP):\n'
        printf '#   admin IP + console SNI -> 127.0.0.1:%s -> IceWarp TLS (raw TCP)\n' "${STREAM_CONSOLE_PORT}"
        printf '#   everything else        -> 127.0.0.1:%s (HTTPS + ModSecurity)\n' "${STREAM_HTTPS_PORT}"
        printf '#\n'
        printf '# The console branch needs BOTH conditions. Traffic that matches is raw\n'
        printf '# TCP and is NOT inspected by ModSecurity (a Layer-7 WAF sees no HTTP).\n'
        printf '# Webmail stays on the HTTP path and keeps full CRS inspection.\n'
        printf '#\n'
        printf '# PROXY protocol, per the nginx docs (ngx_stream_proxy_module):\n'
        printf '#   "proxy_protocol ... Enables the PROXY protocol for connections to a\n'
        printf '#    proxied server."\n'
        printf '# In a stream server it is a SENDER setting: it prepends the client\n'
        printf '# address when connecting to the backend. It does NOT ask the client for\n'
        printf '# a header, so browsers keep sending a normal TLS ClientHello to 443.\n'
        printf '#\n'
        printf '# The pair must stay consistent: 443 sends -> 10443 and 10444 accept.\n'
        printf '# Removing the sender while the receivers still expect it breaks every\n'
        printf '# webmail connection; forwarding it to IceWarp breaks the console.\n'
        printf 'stream {\n'
        printf '    geo $admin_ip {\n'
        printf '        default 0;\n'
        while IFS= read -r _ip; do
            [[ -n "${_ip}" ]] && printf '        %s 1;\n' "${_ip}"
        done < <(admin_ips_list)
        printf '    }\n'
        printf '\n'
        printf '    map "$admin_ip:$ssl_preread_server_name" $icewarp_route {\n'
        printf '        "1:%s" 127.0.0.1:%s;\n' "${_sni}" "${STREAM_CONSOLE_PORT}"
        printf '        default 127.0.0.1:%s;\n' "${STREAM_HTTPS_PORT}"
        printf '    }\n'
        printf '\n'
        printf '    server {\n'
        if [[ "${_listen_addr}" == "0.0.0.0" ]]; then
            printf '        listen 443;\n'
        else
            printf '        listen %s:443;\n' "${_listen_addr}"
        fi
        printf '        ssl_preread on;\n'
        printf '        # Public listener: standard TLS in, no PROXY header expected.\n'
        printf '        # The next line only makes US send a header to the backend.\n'
        if [[ "${STREAM_USE_PROXY_PROTOCOL}" == "1" ]]; then
            printf '        proxy_protocol on;\n'
        else
            printf '        # proxy_protocol disabled by STREAM_USE_PROXY_PROTOCOL=0\n'
        fi
        printf '        proxy_connect_timeout 10s;\n'
        printf '        proxy_pass $icewarp_route;\n'
        printf '    }\n'
        printf '\n'
        printf '    # Console hop. It CONSUMES the PROXY header (when enabled) and\n'
        printf '    # forwards RAW TCP: IceWarp does not speak PROXY protocol, so the\n'
        printf '    # header must never be re-sent - hence no "proxy_protocol on" here.\n'
        printf '    #\n'
        printf '    # The Remote Console therefore stays on HTTPS end to end: the client\n'
        printf '    # opens TLS on 443 (SNI = the console name), nginx forwards the still-\n'
        printf '    # encrypted byte stream untouched, and IceWarp terminates that TLS\n'
        printf '    # itself on its TLS port. Nothing here decrypts it, nothing downgrades it\n'
        printf '    # to http - which is why no ssl_* or HTTP directive is used on this\n'
        printf '    # path (they would be meaningless on raw TLS bytes).\n'
        printf '    server {\n'
        if [[ "${STREAM_USE_PROXY_PROTOCOL}" == "1" ]]; then
            printf '        listen 127.0.0.1:%s proxy_protocol;\n' "${STREAM_CONSOLE_PORT}"
        else
            printf '        listen 127.0.0.1:%s;\n' "${STREAM_CONSOLE_PORT}"
        fi
        printf '        proxy_timeout 15m;\n'
        printf '        proxy_connect_timeout 10s;\n'
        printf '        # %s is IceWarp SSL: TLS is terminated there, not here.\n' "${IW_HTTPS_PORT}"
        printf '        proxy_pass 127.0.0.1:%s;\n' "${IW_HTTPS_PORT}"
        printf '    }\n'
        printf '}\n'
        printf '# END IceWarp RPC stream\n'
    } >> "${_tmp}"

    mv "${_tmp}" "${_conf}" 2>/dev/null || { rm -f "${_tmp}"; return 1; }
    return 0
}

# ---------------------------------------------------------------------------
# _nginx_stream_rollback — restore nginx.conf from the pre-write backup.
# Used when the freshly written stream block fails `nginx -t`, so the daemon can
# still be restarted safely. Returns 0 when a backup was restored.
# ---------------------------------------------------------------------------
_nginx_stream_rollback() {
    local _conf="${NGINX_CONF:-/etc/nginx/nginx.conf}"
    [[ -f "${_conf}.agent-prev" ]] || return 1
    cp -a "${_conf}.agent-prev" "${_conf}" 2>/dev/null || return 1
    rm -f "${_conf}.agent-prev" 2>/dev/null
    return 0
}

# ---------------------------------------------------------------------------
# _nginx_stream_matrix_ok — verify the PROXY send/receive matrix in the
# generated configuration. Returns 0 when consistent, 1 otherwise; the reason is
# printed on stdout so the caller can show it verbatim.
#
# The rule: if the 443 listener sends the PROXY header, every backend it can
# route to must accept it. The console hop must never send one onward.
# ---------------------------------------------------------------------------
_nginx_stream_matrix_ok() {
    local _conf="${NGINX_CONF:-/etc/nginx/nginx.conf}"
    local _block="" _sends=0 _console_accepts=0 _webmail_accepts=0

    [[ -f "${_conf}" ]] && _block="$(awk '
        /^# BEGIN IceWarp RPC stream/ { f = 1 }
        f { print }
        /^# END IceWarp RPC stream/ { f = 0 }
    ' "${_conf}" 2>/dev/null)"

    grep -q -- 'proxy_protocol on;' <<<"${_block}" && _sends=1
    grep -qE "listen 127\.0\.0\.1:${STREAM_CONSOLE_PORT} proxy_protocol" <<<"${_block}" && _console_accepts=1

    # The webmail receiver lives in the vhost, not in nginx.conf.
    local _vhost="${NGINX_CONF_DIR:-/etc/nginx/conf.d}/icewarp.conf"
    if [[ -f "${_vhost}" ]]; then
        grep -qE "listen 127\.0\.0\.1:${STREAM_HTTPS_PORT} ssl proxy_protocol" "${_vhost}" 2>/dev/null \
            && _webmail_accepts=1
    fi

    if (( _sends == 1 && _console_accepts == 0 )); then
        printf 'console hop does not accept the PROXY header that 443 sends'
        return 1
    fi
    if (( _sends == 1 && _webmail_accepts == 0 )); then
        printf 'webmail listener does not accept the PROXY header that 443 sends'
        return 1
    fi
    if (( _sends == 0 && _console_accepts == 1 )); then
        printf 'console hop expects a PROXY header that 443 never sends'
        return 1
    fi
    if (( _sends == 0 && _webmail_accepts == 1 )); then
        printf 'webmail listener expects a PROXY header that 443 never sends'
        return 1
    fi
    return 0
}

# ---------------------------------------------------------------------------
# _nginx_ensure_confd_include — make nginx.conf include ${NGINX_CONF_DIR}/*.conf.
# A source-built nginx ships a minimal nginx.conf with no conf.d include, so the
# vhost we write is never loaded: nginx then serves its built-in default server
# on 80 and nothing on 443.
# Adds the line right after "http {" via awk (no sed escaping pitfalls), keeps a
# timestamped backup and never adds a second copy.
# Returns 0 when a conf.d include is present afterwards.
# ---------------------------------------------------------------------------
_nginx_ensure_confd_include() {
    local _conf="${NGINX_CONF:-/etc/nginx/nginx.conf}"
    local _dir="${NGINX_CONF_DIR:-/etc/nginx/conf.d}"
    local _inc="    include ${_dir}/*.conf;"

    [[ -f "${_conf}" ]] || return 1

    # Any include of a conf.d directory already there -> idempotent no-op.
    if grep -qE "^[[:space:]]*include[[:space:]]+[^;]*conf\.d[^;]*;" "${_conf}"; then
        return 0
    fi

    # Without an http { } block there is nowhere safe to put it.
    if ! grep -qE "^[[:space:]]*http[[:space:]]*\{" "${_conf}"; then
        return 1
    fi

    local _bak="${_conf}.bak.$(date +%Y%m%d-%H%M%S)"
    cp -a "${_conf}" "${_bak}" 2>/dev/null || true

    local _tmp="${_conf}.new.$$"
    if ! awk -v inc="${_inc}" '
            { print }
            !done && /^[[:space:]]*http[[:space:]]*\{/ { print inc; done = 1 }
            END { exit(done ? 0 : 1) }
        ' "${_conf}" > "${_tmp}" 2>/dev/null; then
        rm -f "${_tmp}"
        return 1
    fi
    if ! mv "${_tmp}" "${_conf}" 2>/dev/null; then
        rm -f "${_tmp}"
        return 1
    fi

    add_output_line "[OK] Added include to ${_conf}: ${_inc}"
    [[ -f "${_bak}" ]] && add_output_line "[INFO] Backup: ${_bak}"
    return 0
}

# ---------------------------------------------------------------------------
# _nginx_ensure_cache_dirs — create nginx's cache/temp directories.
# nginx only creates the last path component of a *_temp_path, so a missing
# parent fails `nginx -t` / startup with
#   mkdir() "/var/cache/nginx/client_temp" failed (2: No such file or directory)
# The worker user must be able to write there too.
# ---------------------------------------------------------------------------
_nginx_ensure_cache_dirs() {
    local _base="${NGINX_CACHE_BASE:-/var/cache/nginx}"
    local _d=""

    if ! mkdir -p "${_base}" 2>/dev/null; then
        return 1
    fi
    for _d in client_temp proxy_temp fastcgi_temp uwsgi_temp scgi_temp icewarp; do
        if ! mkdir -p "${_base}/${_d}" 2>/dev/null; then
            return 1
        fi
    done

    # Hand ownership to the nginx worker account when one exists.
    local _u=""
    for _u in nginx www-data wwwrun; do
        if id -u "${_u}" >/dev/null 2>&1; then
            chown -R "${_u}:${_u}" "${_base}" 2>/dev/null || true
            break
        fi
    done
    chmod -R 755 "${_base}" 2>/dev/null || true
    return 0
}

# ---------------------------------------------------------------------------
# _nginx_find_modsec_module — print the path of ngx_http_modsecurity_module.so.
# Nginx built with --add-dynamic-module leaves it in <build>/objs and may or may
# not copy it to the prefix, so every plausible location is checked.
# ---------------------------------------------------------------------------
_nginx_find_modsec_module() {
    local _name="ngx_http_modsecurity_module.so" _c=""
    local _prefix="${NGINX_PREFIX:-/etc/nginx}"
    local _srcdir="${NGINX_SRC_DIR:-/usr/src}"

    for _c in \
        "${_prefix}/modules/${_name}" \
        "/usr/lib64/nginx/modules/${_name}" \
        "/usr/lib/nginx/modules/${_name}" \
        "/usr/local/nginx/modules/${_name}" \
        "/etc/nginx/modules/${_name}" \
        ; do
        [[ -f "${_c}" ]] && { printf '%s' "${_c}"; return 0; }
    done

    local _hit=""
    _hit="$(find "${TMP_DIR:-/tmp}" "${_srcdir}" -maxdepth 4 -type f -name "${_name}" 2>/dev/null | head -1)"
    [[ -n "${_hit}" ]] && { printf '%s' "${_hit}"; return 0; }

    return 1
}

# ---------------------------------------------------------------------------
# _nginx_ensure_load_module <nginx.conf> <module.so> — guarantee that nginx.conf
# loads the ModSecurity module. load_module is only valid in the main context,
# so it is written on the very first line. Idempotent: an existing load_module
# for this module is reused, and rewritten in place if it points elsewhere.
# ---------------------------------------------------------------------------
_nginx_ensure_load_module() {
    local _conf="$1" _so="$2"
    local _line="load_module ${_so};"
    local _pat='^[[:space:]]*load_module[[:space:]]+.*ngx_http_modsecurity_module\.so'

    [[ -f "${_conf}" && -f "${_so}" ]] || return 1

    local _tmp="${_conf}.ld.$$"

    if grep -qE "${_pat}" "${_conf}"; then
        # Already present: only rewrite when it points at a different file.
        local _cur=""
        _cur="$(grep -E "${_pat}" "${_conf}" | head -1 | sed -E 's/^[[:space:]]*load_module[[:space:]]+//; s/;[[:space:]]*$//; s/^"(.*)"$/\1/')"
        [[ "${_cur}" == "${_so}" ]] && return 0
        awk -v new="${_line}" -v pat="${_pat}" '
            !done && $0 ~ pat { print new; done = 1; next }
            { print }
        ' "${_conf}" > "${_tmp}" 2>/dev/null || { rm -f "${_tmp}"; return 1; }
    else
        awk -v new="${_line}" 'NR == 1 { print new } { print }' "${_conf}" > "${_tmp}" 2>/dev/null \
            || { rm -f "${_tmp}"; return 1; }
    fi

    mv "${_tmp}" "${_conf}" 2>/dev/null || { rm -f "${_tmp}"; return 1; }
    return 0
}





# ---------------------------------------------------------------------------
# Nginx must never own port 80 on every address.
#
# A stock nginx.conf ships `listen 80 default_server;` (usually with a
# `listen [::]:80 default_server;` beside it). That socket answers on
# 127.0.0.1:80 as well, so IceWarp - which binds its Web service to loopback -
# fails with "Address already in use" and the control process aborts, taking 443
# down with it. Verified on the live server: with Nginx on 0.0.0.0:80 there was
# no 127.0.0.1:80 listener at all.
#
# Every wildcard port-80 listener is re-pointed at the primary address:
#   listen 80;                   -> listen <ip>:80;
#   listen 0.0.0.0:80;           -> listen <ip>:80;
#   listen [::]:80;              -> listen <ip>:80;
#   listen *:80 default_server;  -> listen <ip>:80;
# An address-qualified listener is left alone, and a second wildcard listener in
# the same server block is commented out, because both would land on the same
# socket. default_server is dropped from the rewritten line: our vhost owns it.
# ---------------------------------------------------------------------------
NGINX_PORT80_RE='^[[:space:]]*listen[[:space:]]+(\*|0\.0\.0\.0|\[::\])?:?80([[:space:]][^;]*)?;[[:space:]]*(#.*)?$'

# _nginx_conf_files — nginx.conf plus every vhost fragment that can hold a
# listen directive. Our own *.agent-bak copies are never included.
_nginx_conf_files() {
    local _f=""

    [[ -f "${NGINX_CONF}" ]] && printf '%s\n' "${NGINX_CONF}"
    if [[ -d "${NGINX_CONF_DIR}" ]]; then
        while IFS= read -r _f; do
            printf '%s\n' "${_f}"
        done < <(find "${NGINX_CONF_DIR}" -maxdepth 1 -type f -name '*.conf' \
                      ! -name '*.agent-bak' 2>/dev/null | sort)
    fi
    return 0
}

# _nginx_port80_left — every wildcard port-80 listener still configured, as
# "file:line:text". Empty means every listen on 80 is address-qualified.
_nginx_port80_left() {
    local _f="" _hit="" _l=""

    while IFS= read -r _f; do
        [[ -f "${_f}" ]] || continue
        _hit="$(grep -nE "${NGINX_PORT80_RE}" "${_f}" 2>/dev/null)"
        [[ -z "${_hit}" ]] && continue
        while IFS= read -r _l; do
            [[ -n "${_l}" ]] && printf '%s:%s\n' "${_f}" "${_l}"
        done < <(printf '%s\n' "${_hit}")
    done < <(_nginx_conf_files)
    return 0
}

# _nginx_sanitize_port80 <primary-ip> — rewrite wildcard port-80 listeners.
#
# The file is backed up once as <file>.agent-bak and rewritten through its inode,
# so owner, mode and SELinux context survive. Idempotent: after the first run
# there is nothing wildcard-carded left to rewrite.
# 0 = no wildcard port-80 listener remains, 1 = one is still there.
_nginx_sanitize_port80() {
    local _ip="$1" _f="" _tmp="" _rep="" _l="" _changed=0 _left=""
    local -a _files=()

    # Without a specific address there is nothing better to bind than the
    # wildcard, so this fix only applies when Nginx has a real address.
    if [[ -z "${_ip}" || "${_ip}" == "0.0.0.0" ]]; then
        return 0
    fi

    while IFS= read -r _f; do
        [[ -n "${_f}" ]] && _files+=("${_f}")
    done < <(_nginx_conf_files)
    (( ${#_files[@]} > 0 )) || return 0

    for _f in "${_files[@]}"; do
        [[ -f "${_f}" ]] || continue
        _tmp="${_f}.agent.$$"
        _rep="${_f}.agentrep.$$"
        : > "${_rep}" 2>/dev/null

        if ! awk -v ip="${_ip}" -v rep="${_rep}" '
                function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
                BEGIN { seen = 0 }
                {
                    line = $0
                    # a new server block starts with a clean slate
                    if (line ~ /^[ \t]*server[ \t]*\{/) seen = 0

                    if (line ~ /^[ \t]*listen[ \t]+(\*|0\.0\.0\.0|\[::\])?:?80([ \t][^;]*)?;[ \t]*(#.*)?$/) {
                        indent = line
                        sub(/[^ \t].*$/, "", indent)
                        if (seen == 0) {
                            # The note never repeats the original directive: a
                            # checker looking for an unqualified port-80 listener
                            # must not find one inside a comment either.
                            print indent "listen " ip ":80;    # [agent] was wildcard (all addresses)"
                            printf "line %d: %s -> listen %s:80;\n", NR, trim(line), ip > rep
                            seen = 1
                        } else {
                            print indent "# [agent] duplicate wildcard port-80 listener removed"
                            printf "line %d: %s -> commented out (duplicate)\n", NR, trim(line) > rep
                        }
                        next
                    }
                    print line
                }' "${_f}" > "${_tmp}" 2>/dev/null; then
            rm -f "${_tmp}" "${_rep}"
            continue
        fi

        if cmp -s "${_tmp}" "${_f}"; then
            rm -f "${_tmp}" "${_rep}"
            continue
        fi

        if [[ ! -f "${_f}.agent-bak" ]]; then
            cp -p "${_f}" "${_f}.agent-bak" 2>/dev/null || true
        fi
        if ! cat "${_tmp}" > "${_f}" 2>/dev/null; then
            rm -f "${_tmp}" "${_rep}"
            continue
        fi

        _changed=$((_changed + 1))
        add_output_line "[FIX] ${_f}: wildcard port-80 listener re-pointed at ${_ip}"
        while IFS= read -r _l; do
            [[ -n "${_l}" ]] && add_output_line "       ${_l}"
        done < <(cat "${_rep}" 2>/dev/null)
        rm -f "${_tmp}" "${_rep}"
    done

    _left="$(_nginx_port80_left)"
    if [[ -n "${_left}" ]]; then
        add_output_line "[FAIL] A wildcard port-80 listener is still configured:"
        while IFS= read -r _l; do
            [[ -n "${_l}" ]] && add_output_line "       ${_l}"
        done < <(printf '%s\n' "${_left}")
        add_output_line "[INFO] Bind it to ${_ip}:80 or delete it, then retry."
        return 1
    fi

    if (( _changed == 0 )); then
        add_output_line "[OK] No wildcard port-80 listener in Nginx's configuration."
    fi
    return 0
}

# _nginx_port80_violations — the same check against the RUNNING configuration
# (`nginx -T`), one line per offending directive. Empty means every
# port-80 listener is address-qualified.
_nginx_port80_violations() {
    command -v nginx >/dev/null 2>&1 || return 0
    # `nginx -T` marks every included file, so each offending line can name
    # the file it came from instead of sending the operator hunting.
    # The pattern travels through the environment: awk rewrites escape
    # sequences in a `-v` assignment, which would turn `*` into `*` and
    # break the regular expression ("invalid regexp: ? * + ...").
    export NGINX_PORT80_RE
    nginx -T 2>/dev/null | awk '
        /^# configuration file / {
            f = $0
            sub(/^# configuration file /, "", f)
            sub(/:$/, "", f)
            next
        }
        $0 ~ ENVIRON["NGINX_PORT80_RE"] { print f ": " $0 }
    '
    return 0
}

# _port_owner_on <address> <port> [dump] — process bound to exactly addr:port.
# port_owner_name takes the first line that mentions the port, which is
# ambiguous when two processes listen on the same port on different addresses.
_port_owner_on() {
    local _a="$1" _p="$2" _dump="${3:-}" _line=""

    [[ -n "${_a}" && -n "${_p}" ]] || return 1
    [[ -n "${_dump}" ]] || _dump="$(port_snapshot)"
    [[ -n "${_dump}" ]] || return 1

    _line="$(printf '%s\n' "${_dump}" \
        | grep -E "${_a//./\\.}[:.]${_p}[[:space:]]" | head -n 1)"
    [[ -n "${_line}" ]] || return 1
    printf '%s' "$(printf '%s' "${_line}" | sed -nE 's/.*users:\(\("([^"]+)".*/\1/p')"
    return 0
}

# _proxy_first_verify <primary-ip> — the five listeners the layout must produce:
#
#   <ip>:80  and <ip>:443             Nginx
#   127.0.0.1:80 and 127.0.0.1:443    IceWarp control
#   0.0.0.0:25, :143, :993            mail
#
# A listener on the wrong address is a failure, never a warning: IceWarp on
# 0.0.0.0 means Nginx never took the address, and mail on 127.0.0.1 means the
# global bind was left set. On failure the whole `ss -lntp` is printed, because
# that is the only thing that explains which socket went where.
# ---------------------------------------------------------------------------
_proxy_first_verify() {
    local _ip="$1" _dump="" _i=0 _bad=1 _line="" _own="" _hp="${IW_HTTP_PORT}" _sp="${IW_HTTPS_PORT}"
    local -a _fail=()

    for _i in 1 2 3 4 5 6 7 8 9 10; do
        _dump="$(port_snapshot)"
        _fail=()

        # Nginx owns the primary address on 80/443. IceWarp must NOT be there:
        # a wildcard 443 from IceWarp is exactly the state this step replaces.
        if _port_on_addr "${_ip}" 80 "${_dump}"; then
            _own="$(_port_owner_on "${_ip}" 80 "${_dump}")"
            if [[ -n "${_own}" && "${_own}" != "nginx" ]]; then
                _fail+=("${_ip}:80 is held by '${_own}', not Nginx")
            fi
        else
            _fail+=("${_ip}:80 (Nginx)")
        fi
        if _port_on_addr "${_ip}" 443 "${_dump}"; then
            _own="$(_port_owner_on "${_ip}" 443 "${_dump}")"
            if [[ -n "${_own}" && "${_own}" != "nginx" ]]; then
                _fail+=("${_ip}:443 is held by '${_own}', not Nginx")
            fi
        else
            _fail+=("${_ip}:443 (Nginx)")
        fi

        # IceWarp owns its own ports on every address. The owner check matters
        # here too: "something listens on 8443" is not "IceWarp listens on 8443".
        if _port_wildcard_bound "${_hp}" "${_dump}"; then
            _own="$(port_owner_name "${_hp}" "${_dump}")"
            if [[ -n "${_own}" && "${_own}" != "control" ]]; then
                _fail+=("0.0.0.0:${_hp} is held by '${_own}', not IceWarp")
            fi
        else
            _fail+=("0.0.0.0:${_hp} (IceWarp control)")
        fi
        if _port_wildcard_bound "${_sp}" "${_dump}"; then
            _own="$(port_owner_name "${_sp}" "${_dump}")"
            if [[ -n "${_own}" && "${_own}" != "control" ]]; then
                _fail+=("0.0.0.0:${_sp} is held by '${_own}', not IceWarp")
            fi
        else
            _fail+=("0.0.0.0:${_sp} (IceWarp control)")
        fi

        _port_v4_wildcard_bound 25  "${_dump}" || _fail+=("0.0.0.0:25 (SMTP)")
        _port_v4_wildcard_bound 143 "${_dump}" || _fail+=("0.0.0.0:143 (IMAP)")
        _port_v4_wildcard_bound 993 "${_dump}" || _fail+=("0.0.0.0:993 (IMAPS)")
        if (( ${#_fail[@]} == 0 )); then
            _bad=0
            break
        fi
        sleep 1
    done

    if (( _bad == 1 )); then
        add_output_line "[FAIL] The proxy-first layout is incomplete:"
        for _line in "${_fail[@]}"; do
            add_output_line "[FAIL]   missing: ${_line}"
        done
        add_output_line ""
        add_output_line "[INFO] ss -lntp:"
        while IFS= read -r _line; do
            [[ -n "${_line}" ]] && add_output_line "       ${_line}"
        done < <(ss -lntp 2>/dev/null || netstat -lntp 2>/dev/null)
        return 1
    fi

    add_output_line "[OK] Layout verified:"
    add_output_line "       Nginx     ${_ip}:80 and ${_ip}:443"
    add_output_line "       IceWarp   0.0.0.0:${_hp} and 0.0.0.0:${_sp} (reached over loopback)"
    add_output_line "       Mail      0.0.0.0:25, 0.0.0.0:143, 0.0.0.0:993"
    return 0
}

# ---------------------------------------------------------------------------
# configure_nginx — IceWarp virtual host as a reverse proxy + module load.
# SSL certificate path is resolved dynamically:
#  1) Use an existing self-signed cert from ${AGENT_DIR}/ssl/self-signed-*/
#  2) Otherwise generate a temporary self-signed cert in /etc/nginx/ssl/
# ---------------------------------------------------------------------------
configure_nginx() {
    LOG_BUFFER=()

    # ---- pre-flight --------------------------------------------------------
    # A transparent proxy cannot rescue IceWarp URLs that point at http:// or
    # at an internal port: those are what the browser follows, whatever the
    # vhost says. Verify them before touching a single file.


    # ---- address pre-flight ------------------------------------------------
    # Proxy-first shares 443: IceWarp on 127.0.0.1, Nginx on the public address.
    # nginx_bind_ip returns a PUBLIC address only when it is really on this host
    # (a cloud public IPv4 is 1:1 NAT and unbindable), otherwise the local
    # route-source address, otherwise every address.
    NGINX_BIND_IP="$(nginx_bind_ip)"

    # The upstream and the console hop must match the ports IceWarp really has.
    # The saved port file goes stale whenever the ports change outside menu 8,
    # so the live value from tool.sh wins when it can be read.
    local _iwt="" _lp=""
    if _iwt="$(icewarp_tool)"; then
        iw_find_port_props "${_iwt}"
        if [[ -n "${IW_HTTP_PROP}" ]] && _lp="$(iw_tool_get "${_iwt}" "${IW_HTTP_PROP}")" \
           && [[ "${_lp}" != "${IW_HTTP_PORT}" ]]; then
            add_output_line "[INFO] IceWarp HTTP port is ${_lp} (saved: ${IW_HTTP_PORT}) - using ${_lp}."
            IW_HTTP_PORT="${_lp}"
        fi
        if [[ -n "${IW_HTTPS_PROP}" ]] && _lp="$(iw_tool_get "${_iwt}" "${IW_HTTPS_PROP}")" \
           && [[ "${_lp}" != "${IW_HTTPS_PORT}" ]]; then
            add_output_line "[INFO] IceWarp HTTPS port is ${_lp} (saved: ${IW_HTTPS_PORT}) - using ${_lp}."
            IW_HTTPS_PORT="${_lp}"
        fi
    fi

    if [[ "${NGINX_BIND_IP}" == "0.0.0.0" ]]; then
        if [[ "${IW_HTTPS_PORT}" == "443" ]]; then
            add_output_line "[FAIL] IceWarp is on 443 but Nginx has no specific address."
            add_output_line "[INFO] A wildcard listener would cover 127.0.0.1 and take"
            add_output_line "[INFO] IceWarp's own port away. Set NGINX_LISTEN_IP to the"
            add_output_line "[INFO] address clients use, then retry."
            show_pane "Aborted"
            return 1
        fi
        add_output_line "[INFO] Nginx will listen on all local addresses at 443."
    else
        add_output_line "[INFO] Nginx will listen on ${NGINX_BIND_IP}:80 and :443"
        if port_is_listening 80 "$(port_snapshot)"; then
            add_output_line "[WARN] Something is already listening on 80."
        fi
    fi
    # IceWarp sits on 8080/8443 on purpose: that is what leaves 80/443 to Nginx,
    # because IceWarp's bind cannot be split per service on this build. The port
    # is therefore never "wrong" here - but absolute URLs are built from it, so
    # it is worth stating plainly and checking afterwards.
    add_output_line "[INFO] IceWarp Web is on ${IW_HTTP_PORT}/${IW_HTTPS_PORT} (all addresses)."
    if [[ "${IW_HTTPS_PORT}" != "443" ]]; then
        add_output_line "[WARN] Absolute URLs are built from port ${IW_HTTPS_PORT}, so IceWarp may"
        add_output_line "[WARN] emit https://host:${IW_HTTPS_PORT}/... unless the console's"
        add_output_line "[WARN] SmartDiscover public URLs are set - checked at the end of this run."
    fi
    add_output_line ""

    # ---- port 80 is kept address-qualified --------------------------------
    # IceWarp no longer lives on 80, so a wildcard listener would not hurt it -
    # but an address-qualified listener is what the rest of this step verifies,
    # and it stops Nginx from answering on interfaces nobody asked about.
    if ! _nginx_sanitize_port80 "${NGINX_BIND_IP}"; then
        add_output_line ""
        add_output_line "[FAIL] Refusing to start Nginx while it owns port 80 on"
        add_output_line "[FAIL] every address - the vhost binds ${NGINX_BIND_IP}:80."
        show_pane "Port 80 busy"
        return 1
    fi

    add_output_line "[INFO] Writing ${NGINX_CONF_DIR}/icewarp.conf"
    if ! mkdir -p "${NGINX_CONF_DIR}" 2>/dev/null; then
        add_output_line "[FAIL] Cannot create ${NGINX_CONF_DIR}"
        show_pane "Failed"
        return 1
    fi

    # -----------------------------------------------------------------------
    # Determine SSL certificate paths FOR THE WEBMAIL NAME.
    #
    # The browser validates the certificate against the name it requested. This
    # vhost serves the webmail host, so it must use the webmail certificate -
    # never the console's. Priority:
    #   1. ${SSL_STORE}/self-signed-<webmail>/   (Manage SSL option 3)
    #   2. ${SSL_STORE}/<webmail>/               (Let's Encrypt)
    #   3. any other non-console domain certificate (warns: name mismatch)
    #   4. an IP certificate (warns)
    #   5. a temporary self-signed certificate (warns)
    # The console name is excluded from 3-5 so it can never be served here.
    # -----------------------------------------------------------------------
    local _ssl_cert="" _ssl_key="" _ssl_store="" _ssl_kind="" _ssl_name=""
    local _wm_domain="" _console_name=""
    _ssl_store="$(ssl_store)"   # ${AGENT_DIR}/ssl
    _console_name="$(console_sni_get)"
    _wm_domain="$(webmail_domain_get)"

    local _found="" _cand_dir=""

    # 1+2) exact match for the webmail hostname
    if [[ -n "${_wm_domain}" ]]; then
        for _cand_dir in "${_ssl_store}/self-signed-${_wm_domain}" \
                         "${_ssl_store}/${_wm_domain}"; do
            if [[ -f "${_cand_dir}/fullchain.pem" && -f "${_cand_dir}/privkey.pem" ]]; then
                _ssl_cert="${_cand_dir}/fullchain.pem"
                _ssl_key="${_cand_dir}/privkey.pem"
                _found="${_cand_dir}/"
                _ssl_kind="domain"
                _ssl_name="${_wm_domain}"
                break
            fi
        done
    fi

    # 3+4+5) No certificate is named after the webmail host, so fall back - but
    # say so loudly. Two rules, in this order:
    #   * ANY domain certificate beats ANY IP certificate. A browser that asked
    #     for a hostname (icemail3.designhost.ir) can never accept CN=172.31.x.x,
    #     so serving the IP certificate is a guaranteed name mismatch.
    #   * among domain certificates, one whose SAN actually covers the webmail
    #     name wins over one that merely sorts first - the directory name is not
    #     proof of what the certificate contains.
    if [[ -z "${_ssl_cert}" ]]; then
        local _pick="" _ip_cert="" _ip_key="" _ip_name="" _dir=""
        local _dom_cert="" _dom_key="" _dom_found="" _dom_name=""
        for _dir in "${_ssl_store}"/*/; do
            [[ -d "${_dir}" ]] || continue
            [[ -f "${_dir}fullchain.pem" && -f "${_dir}privkey.pem" ]] || continue

            _pick="$(basename "${_dir}")"
            _pick="${_pick#self-signed-}"

            if [[ "${_pick}" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
                # Among IP certificates prefer a public address: on a cloud box
                # the private one is the older, unreachable leftover.
                if [[ -z "${_ip_cert}" ]] \
                   || { ip_is_private "${_ip_name}" && ! ip_is_private "${_pick}"; }; then
                    _ip_cert="${_dir}fullchain.pem"
                    _ip_key="${_dir}privkey.pem"
                    _ip_name="${_pick}"
                fi
                continue
            fi

            # Never serve the console's certificate on the webmail vhost.
            [[ "${_pick}" == "${_console_name}" ]] && continue

            if [[ -z "${_dom_cert}" ]]; then
                _dom_cert="${_dir}fullchain.pem"
                _dom_key="${_dir}privkey.pem"
                _dom_found="${_dir}"
                _dom_name="${_pick}"
            fi
            if [[ -n "${_wm_domain}" ]] \
               && ssl_cert_covers "${_dir}fullchain.pem" "${_wm_domain}"; then
                _dom_cert="${_dir}fullchain.pem"
                _dom_key="${_dir}privkey.pem"
                _dom_found="${_dir}"
                _dom_name="${_pick}"
                break
            fi
        done

        if [[ -n "${_dom_cert}" ]]; then
            _ssl_cert="${_dom_cert}"
            _ssl_key="${_dom_key}"
            _found="${_dom_found}"
            _ssl_kind="domain"
            _ssl_name="${_dom_name}"
        elif [[ -n "${_ip_cert}" ]]; then
            _ssl_cert="${_ip_cert}"
            _ssl_key="${_ip_key}"
            _found="$(dirname "${_ip_cert}")/"
            _ssl_kind="ip"
            _ssl_name="${_ip_name}"
            add_output_line ""
            add_output_line "[WARN] Only an IP certificate (${_ip_name}) exists in ${_ssl_store}/."
            add_output_line "[WARN] A browser that reached this server by NAME will report a"
            add_output_line "[WARN] certificate mismatch, and on a cloud server the address"
            add_output_line "[WARN] may be private and unreachable from outside."
            add_output_line "[INFO] Fix: 'Manage SSL' -> '3) Self-Signed (Custom Domain)'"
            add_output_line "[INFO] with the name users type (e.g. icemail3.designhost.ir),"
            add_output_line "[INFO] then run 'Configure Nginx' again."
        fi
    fi

    # 5) nothing usable: generate a temporary certificate in /etc/nginx/ssl/
    if [[ -z "${_ssl_cert}" ]]; then
        local _nginx_ssl_dir="/etc/nginx/ssl"
        mkdir -p "${_nginx_ssl_dir}" 2>/dev/null
        _ssl_cert="${_nginx_ssl_dir}/default-fullchain.pem"
        _ssl_key="${_nginx_ssl_dir}/default-privkey.pem"
        _ssl_kind="temporary"

        if [[ ! -f "${_ssl_cert}" || ! -f "${_ssl_key}" ]]; then
            add_output_line "[WARN] No certificate found in ${_ssl_store}/ - using a temporary one."
            show_pane "Generating temporary SSL certificate..."

            local _ip="" _subj=""
            _ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
            [[ -z "${_ip}" ]] && _ip="127.0.0.1"
            _subj="/C=IR/ST=Tehran/L=Tehran/O=Pars Avan/CN=${_ip}"

            stream_cmd --keep 0 openssl req -x509 -nodes -days 365 -newkey rsa:2048 \
                -keyout "${_ssl_key}" -out "${_ssl_cert}" -subj "${_subj}" 2>/dev/null
            local _rc=$?
            if (( _rc != 0 )) || [[ ! -f "${_ssl_cert}" || ! -f "${_ssl_key}" ]]; then
                add_output_line "[FAIL] Could not generate temporary SSL certificate."
                show_pane "Failed"
                return 1
            fi
            add_output_line "[OK] Temporary certificate generated: ${_ssl_cert}"
        fi
    else
        add_output_line "[OK] Using ${_ssl_kind} certificate (${_ssl_name}) from: ${_found}"
    fi

    # The certificate must match the name the browser asks for. Say so, and say
    # exactly how to fix it - a silent name mismatch costs hours. Two distinct
    # failures are reported: the wrong file was selected, or the right directory
    # holds a certificate whose SAN does not actually name the host.
    local _cert_names_hostname=0
    if [[ -n "${_wm_domain}" && "${_ssl_name}" == "${_wm_domain}" ]]; then
        _cert_names_hostname=1
        ssl_cert_covers "${_ssl_cert}" "${_wm_domain}"
        if (( $? == 1 )); then
            _cert_names_hostname=0
            add_output_line ""
            add_output_line "[WARN] ${_ssl_cert} is stored as '${_wm_domain}' but its"
            add_output_line "[WARN] subjectAltName does not cover that name, so browsers"
            add_output_line "[WARN] will reject it."
            add_output_line "[INFO] Regenerate it: 'Manage SSL' -> '3) Custom Domain'."
        fi
    fi

    if [[ -n "${_wm_domain}" ]] && (( _cert_names_hostname == 0 )); then
        add_output_line ""
        add_output_line "[FAIL] No certificate for the webmail host '${_wm_domain}'."
        add_output_line "[WARN] Serving '${_ssl_name:-temporary}' instead - browsers will"
        add_output_line "[WARN] report a certificate name mismatch on ${_wm_domain}."
        add_output_line "[INFO] Run 'Manage SSL' -> '3) Self-Signed (Custom Domain)'"
        add_output_line "[INFO] with '${_wm_domain}', then run this again."
    elif [[ -z "${_wm_domain}" ]]; then
        add_output_line ""
        add_output_line "[WARN] Could not determine the webmail hostname."
        add_output_line "[INFO] The certificate is chosen from what is available, and may"
        add_output_line "[INFO] not match the name users browse to."
        add_output_line "[INFO] Fix: 'Manage SSL' -> '3) Self-Signed (Custom Domain)' with"
        add_output_line "[INFO] the webmail name (e.g. icemail2.example.com), or write it to"
        add_output_line "[INFO] ${WEBMAIL_DOMAIN_FILE}"
    fi

    # Browsers cache HSTS per hostname. A previously pinned host refuses to let
    # the user accept a self-signed certificate until that entry is cleared.
    add_output_line ""
    add_output_line "[NOTE] If the browser already pinned HSTS for the webmail name,"
    add_output_line "[NOTE] clear it first or the page stays blocked:"
    add_output_line "[NOTE]   chrome://net-internals/#hsts -> Delete domain security policies"

    # -----------------------------------------------------------------------
    # ModSecurity module. It is built as a DYNAMIC module, so 'modsecurity on;'
    # is an unknown directive until nginx.conf loads the .so. Resolve the module,
    # copy it to a stable path, and register load_module at the very top of
    # nginx.conf BEFORE the vhost is written and tested.
    # -----------------------------------------------------------------------
    local _mod_so="" _ms_block="" _ms_note=""
    _mod_so="$(_nginx_find_modsec_module)" || _mod_so=""

    if [[ -n "${_mod_so}" ]]; then
        local _stable="${NGINX_PREFIX:-/etc/nginx}/modules/ngx_http_modsecurity_module.so"
        if [[ "${_mod_so}" != "${_stable}" ]]; then
            if mkdir -p "$(dirname "${_stable}")" 2>/dev/null \
               && cp -f "${_mod_so}" "${_stable}" 2>/dev/null; then
                add_output_line "[OK] Module copied to ${_stable}"
                _mod_so="${_stable}"
            fi
        fi
        if _nginx_ensure_load_module "${NGINX_CONF}" "${_mod_so}"; then
            add_output_line "[OK] load_module ${_mod_so};"
        else
            add_output_line "[WARN] Could not register load_module in ${NGINX_CONF}"
            _mod_so=""
        fi

        # The module is linked against libmodsecurity.so.3, which lives in
        # /usr/local/lib. That directory is not on the default loader path, so
        # nginx fails at dlopen() with
        #   libmodsecurity.so.3: cannot open shared object file
        # even though the .so is present. Register it with the dynamic linker
        # BEFORE `nginx -t` (the config test loads the module).
        if [[ -n "${_mod_so}" ]]; then
            if ! _nginx_ensure_modsec_ldpath; then
                add_output_line "[FAIL] libmodsecurity is not resolvable by the dynamic linker."
                add_output_line "[INFO] ${_mod_so} cannot load without it."
                add_output_line "[INFO] Rebuild it with 'Install ModSecurity' (force rebuild)."
                show_pane "Failed"
                return 1
            fi
        fi
    fi

    if [[ -n "${_mod_so}" ]]; then
        if [[ -f "${MODSEC_DIR}/modsec.conf" ]]; then
            _ms_block="    modsecurity on;
    modsecurity_rules_file ${MODSEC_DIR}/modsec.conf;"
        else
            _ms_block="    modsecurity on;"
            _ms_note="modsec.conf is missing - run 'Configure ModSecurity' for the rules."
        fi
    else
        _ms_block="    # ModSecurity omitted: the dynamic module is not available."
        _ms_note="ModSecurity module not found. Run 'Install ModSecurity' then 'Install Nginx' again to enable it."
    fi

    # -----------------------------------------------------------------------
    # Write the vhost configuration with the resolved certificate paths
    # -----------------------------------------------------------------------
    local _vhost="${NGINX_CONF_DIR}/icewarp.conf"
    # The webmail listener sits behind the stream layer, so its listen suffix and
    # the real-IP recovery must match whether 443 sends a PROXY header. Both are
    # derived from the same switch as the sender - they can never drift apart.
    local _listen_pp=""
    local _realip_block=""
    if [[ "${STREAM_USE_PROXY_PROTOCOL}" == "1" ]]; then
        _listen_pp=" proxy_protocol"
        _realip_block="    set_real_ip_from 127.0.0.1;
    real_ip_header proxy_protocol;"
    else
        _realip_block="    # PROXY protocol disabled: every client appears as 127.0.0.1."
    fi

    # -----------------------------------------------------------------------
    # Upstream: IceWarp's TLS port, 127.0.0.1:${IW_HTTPS_PORT} in proxy-first mode.
    #
    # Speaking TLS to IceWarp makes it treat the request as secure, so it stops
    # answering with 301s to its own https origin - which is what produced the
    # redirect loops and the CORS failures. The certificate is IceWarp's
    # self-signed one, so verification is off; the hop never leaves loopback.
    #
    # If IceWarp's TLS port is not listening (menu 8 not run), fall back to the
    # plain HTTP port rather than writing a config that answers 502 everywhere.
    # The "Require SSL" advice printed below follows _up_scheme accordingly.
    # -----------------------------------------------------------------------
    local _up_scheme="https"
    local _up_port="${IW_HTTPS_PORT}"
    if ! port_is_listening "${IW_HTTPS_PORT}" "$(port_snapshot)"; then
        add_output_line "[WARN] Nothing is listening on IceWarp's TLS port ${IW_HTTPS_PORT}."
        add_output_line "[INFO] Falling back to http://127.0.0.1:${IW_HTTP_PORT}."
        if [[ "${PROXY_FIRST_ACTIVE}" == "1" ]]; then
            add_output_line "[INFO] This is the proxy-first step itself: IceWarp should be on"
            add_output_line "[INFO] 127.0.0.1:443 by now, and it is not."
        else
            add_output_line "[INFO] Run '9) Proxy-First' to bind IceWarp to 127.0.0.1:443."
        fi
        _up_scheme="http"
        _up_port="${IW_HTTP_PORT}"
    fi
    local _upstream_tls=""
    if [[ "${_up_scheme}" == "https" ]]; then
        _upstream_tls="        # IceWarp's certificate is self-signed; loopback-only hop.
        proxy_ssl_verify off;
        proxy_ssl_server_name on;
        proxy_ssl_session_reuse on;"
    fi

    # 80 shares the same situation as 443: IceWarp may hold 127.0.0.1:80, so a
    # wildcard `listen 80` would collide. Bind the chosen address when there is
    # one, and the wildcard only when IceWarp is not on the standard ports.
    local _listen80="80"
    if [[ "${NGINX_BIND_IP}" != "0.0.0.0" ]]; then
        _listen80="${NGINX_BIND_IP}:80"
    fi

    # Keep a copy of the previous vhost. If the freshly generated file fails
    # `nginx -t`, a bad vhost left on disk would keep nginx down across a
    # restart; the rollback below restores the last one that worked.
    local _vhost_bak="${_vhost}.agent-prev"
    [[ -f "${_vhost}" ]] && cp -a "${_vhost}" "${_vhost_bak}" 2>/dev/null

    cat > "${_vhost}" <<NGINXCONF
# IceWarp behind Nginx - managed by the IceWarp Health Agent.
# Nginx owns 80/443 and terminates TLS for the client, then proxies to IceWarp
# over loopback (${_up_scheme}://127.0.0.1:${_up_port}). This is a straightforward
# reverse proxy: IceWarp generates its own absolute URLs (SmartDiscover) and its
# own CORS headers, so nothing here rewrites them.
# The Remote Console is not proxied here: the stream block tunnels it as raw TLS
# straight to IceWarp, end to end.

upstream icewarp_backend {
    server 127.0.0.1:${_up_port};
    keepalive 32;
}

server {
    listen ${_listen80} default_server;
    server_name _;

    # Plain HTTP goes to HTTPS. 308 (not 301) so a POST keeps its method and
    # body instead of being downgraded to a bodiless GET.
    return 308 https://\$host\$request_uri;
}

server {
    # Reached only through the stream layer on 443 (see the stream{} block in
    # nginx.conf). That hop prepends the real client address with the PROXY
    # protocol, so the listener accepts it and the address is restored below -
    # without this ModSecurity would see 127.0.0.1 for every request.
    listen 127.0.0.1:${STREAM_HTTPS_PORT} ssl${_listen_pp};
    server_name _;

${_realip_block}

    ssl_certificate     ${_ssl_cert};
    ssl_certificate_key ${_ssl_key};

    ssl_protocols       TLSv1.2 TLSv1.3;
    ssl_ciphers         HIGH:!aNULL:!MD5:!RC4:!3DES;
    ssl_prefer_server_ciphers on;

${_ms_block}

    client_max_body_size 100m;

    location / {
        # Standard reverse proxy. Deliberately no sub_filter and no synthetic
        # CORS headers: those fought IceWarp's own responses and broke its SPA.
        #
        # IceWarp builds absolute URLs from the Host header it receives. Passing
        # the raw one ("host:8443" on the direct hop, or any port a client types)
        # made it emit https://host:8443/... which the browser then followed
        # cross-origin - the CORS failure this proxy exists to prevent. Sending
        # the bare hostname fixes that at the source: IceWarp never learns a
        # port, so it never writes one. That is why no response rewriting is
        # needed here.
        proxy_pass ${_up_scheme}://icewarp_backend;

        proxy_http_version 1.1;

${_upstream_tls}

        # We serve self-signed certificates, so HSTS would pin the hostname and
        # make the certificate warning impossible to click through. IceWarp may
        # still send the header - hide it so browsers never cache it.
        proxy_hide_header Strict-Transport-Security;

        # Forwarded headers. IceWarp's own URL configuration (SmartDiscover)
        # is now correct, so these are informational: they let IceWarp see the
        # real client and the real scheme instead of the loopback hop.
        # $host, not $http_host: no port. This is the whole :8443 fix.
        proxy_set_header Host              \$host;
        proxy_set_header X-Real-IP         \$remote_addr;
        # $remote_addr, not $proxy_add_x_forwarded_for: appending to a
        # client-supplied X-Forwarded-For lets anyone forge the address that
        # IceWarp logs and bans. real_ip has already restored the true client.
        proxy_set_header X-Forwarded-For   \$remote_addr;
        proxy_set_header X-Forwarded-Proto \$scheme;
        # $host, not $http_host: IceWarp must never learn a port from this
        # header either, or it writes :8443 into its own absolute URLs again.
        proxy_set_header X-Forwarded-Host  \$host;
        proxy_set_header X-Forwarded-Port  443;

        # WebSocket / long-poll upgrade. IceWarp's admin and webmail clients
        # hold a socket open; without these two lines they fall back or fail.
        proxy_set_header Upgrade    \$http_upgrade;
        proxy_set_header Connection "upgrade";

        proxy_read_timeout 300s;
        proxy_send_timeout 300s;
    }
}
NGINXCONF

    add_output_line "[OK] ${_vhost}"
    add_output_line "[INFO] Backend ${_up_scheme}://127.0.0.1:${_up_port} (loopback)"
    add_output_line "[INFO] No sub_filter / synthetic CORS headers; the upstream Host"
    add_output_line "[INFO] header is sent without a port, so IceWarp writes no :port."
    add_output_line "[INFO] Strict-Transport-Security is stripped from responses."
    [[ -n "${_ms_note}" ]] && add_output_line "[WARN] ${_ms_note}"

    # The manual prerequisites. Printing them here is the only reliable way to
    # reach the operator: both are IceWarp console settings the proxy cannot set.
    add_output_line ""
    add_output_line "[ACTION REQUIRED] In the IceWarp console:"
    add_output_line "  1. WebAdmin -> Web Service -> General"
    # "Require SSL" follows the BACKEND scheme - it is not a constant. Over plain
    # HTTP with the flag ON, IceWarp 301-redirects every request to its https
    # origin (the original CORS storm). Over TLS the flag must stay ON, because
    # the loopback hop really is TLS; telling the operator to uncheck it there
    # would weaken a working hop.
    if [[ "${_up_scheme}" == "https" ]]; then
        add_output_line "     -> CHECK 'Require SSL' for port ${_up_port}"
        add_output_line "     (the proxy speaks TLS to IceWarp - leave it ON)"
    else
        add_output_line "     -> UNCHECK 'Require SSL' for port ${_up_port}"
        add_output_line "     (proxying over plain HTTP: left on, IceWarp 301-redirects"
        add_output_line "      every request to its https origin)"
    fi
    add_output_line "  2. System -> Advanced -> General"
    add_output_line "     -> CHECK 'Use X-Forwarded-For IP address'"
    add_output_line "     (needed so logs and bans see the real client IP)"

    add_output_line ""
    add_output_line "[INFO] SSL certificate: ${_ssl_cert}"
    add_output_line "[INFO] SSL key:         ${_ssl_key}"

    # -----------------------------------------------------------------------
    # Cache/temp directories must exist before `nginx -t`: proxy_cache_path is
    # validated there, and nginx does not create the parent directories.
    # -----------------------------------------------------------------------
    show_pane "Preparing cache directories..."
    if _nginx_ensure_cache_dirs; then
        add_output_line "[OK] Cache directories ready under ${NGINX_CACHE_BASE}"
    else
        add_output_line "[FAIL] Could not create ${NGINX_CACHE_BASE} - nginx -t would fail."
        add_output_line "[INFO] Create it manually, then retry:"
        add_output_line "       mkdir -p ${NGINX_CACHE_BASE}/{client_temp,proxy_temp,fastcgi_temp,uwsgi_temp,scgi_temp,icewarp}"
        show_pane "Failed"
        return 1
    fi

    # -----------------------------------------------------------------------
    # The certificate must be readable, otherwise nginx cannot bind 443.
    # -----------------------------------------------------------------------
    if [[ ! -r "${_ssl_cert}" || ! -r "${_ssl_key}" ]] \
       || [[ ! -s "${_ssl_cert}" || ! -s "${_ssl_key}" ]]; then
        add_output_line "[FAIL] Certificate or key missing/unreadable:"
        add_output_line "       cert: ${_ssl_cert}"
        add_output_line "       key : ${_ssl_key}"
        add_output_line "[INFO] Fix it with 'Manage SSL', then run this again."
        show_pane "SSL missing"
        return 1
    fi

    # The paths are written unquoted into the vhost, so they must have no spaces.
    if [[ "${_ssl_cert}" == *[[:space:]]* || "${_ssl_key}" == *[[:space:]]* ]]; then
        add_output_line "[FAIL] Certificate path contains whitespace - nginx cannot use it."
        show_pane "Failed"
        return 1
    fi

    if ! command -v nginx >/dev/null 2>&1; then
        add_output_line "[FAIL] nginx binary not found - install it first."
        show_pane "Failed"
        return 1
    fi

    # A modsec.conf left by an older build may still contain v2-only directives,
    # which abort `nginx -t` ("As of ModSecurity version 3.0, ... is no longer").
    # Strip them here so Configure Nginx does not fail for that reason.
    if [[ -f "${MODSEC_DIR}/modsec.conf" ]] \
       && grep -qE '^[[:space:]]*(SecRequestBodyInMemoryLimit|SecRequestBodyNoFilesLimit)' \
                  "${MODSEC_DIR}/modsec.conf" 2>/dev/null; then
        sed -i -E '/^[[:space:]]*(SecRequestBodyInMemoryLimit|SecRequestBodyNoFilesLimit)/d' \
            "${MODSEC_DIR}/modsec.conf" 2>/dev/null
        add_output_line "[OK] Removed deprecated ModSecurity v2 directives from modsec.conf"
    fi

    # -----------------------------------------------------------------------
    # Remote Console (RPC) SNI routing on 443.
    # The console is raw TCP; webmail stays HTTP. Both enter through 443 and the
    # stream layer decides after reading the TLS ClientHello.
    # -----------------------------------------------------------------------
    local _csrf_sni=""
    _csrf_sni="$(console_sni_get)"

    # 443 is SHARED: IceWarp owns 127.0.0.1:443 and Nginx owns the public
    # address on the same port. Two conditions make that impossible, and both
    # are caught here instead of at nginx start:
    #   * something holds *:443 (a wildcard listener owns loopback too), or
    #   * the address Nginx is about to bind is already taken by a non-nginx.
    local _dump443="" _owner443=""
    _dump443="$(port_snapshot)"
    if port_is_listening 443 "${_dump443}"; then
        if _port_wildcard_bound 443 "${_dump443}"; then
            _owner443="$(port_owner_name 443 "${_dump443}")"
            if [[ "${_owner443}" != "nginx" ]]; then
                add_output_line "[FAIL] Port 443 is bound on ALL addresses by '${_owner443:-unknown}'."
                add_output_line "[INFO] Nginx needs ${NGINX_BIND_IP}:443, and a wildcard listener"
                add_output_line "[INFO] owns that address too. Nginx is not started."
                if [[ "${PROXY_FIRST_ACTIVE}" == "1" ]]; then
                    add_output_line "[INFO] IceWarp should be on ${IW_HTTPS_PORT}, not 443 - the port"
                    add_output_line "[INFO] move did not take effect. Re-run 9) Proxy-First."
                else
                    add_output_line "[INFO] Run '9) Proxy-First' to move IceWarp off 80/443,"
                    add_output_line "[INFO] or stop the other listener, then retry."
                fi
                show_pane "Port 443 busy"
                return 1
            fi
        elif [[ "${NGINX_BIND_IP}" != "0.0.0.0" ]] \
             && _port_on_addr "${NGINX_BIND_IP}" 443 "${_dump443}"; then
            _owner443="$(port_owner_name 443 "${_dump443}")"
            if [[ "${_owner443}" != "nginx" ]]; then
                add_output_line "[FAIL] ${NGINX_BIND_IP}:443 is already held by '${_owner443:-unknown}'."
                add_output_line "[INFO] Stop it, or pick another address with NGINX_LISTEN_IP."
                show_pane "Port 443 busy"
                return 1
            fi
        fi
    fi

    # 80 is shared the same way, and the failure is louder: a wildcard listener
    # held by IceWarp means Nginx cannot take the primary address at all, and
    # 127.0.0.1:80 is not IceWarp's either - it is on 0.0.0.0 because the global
    # bind is not applying to the Web service.
    local _dump80="" _own80=""
    _dump80="$(port_snapshot)"
    if _port_wildcard_bound 80 "${_dump80}"; then
        _own80="$(port_owner_name 80 "${_dump80}")"
        if [[ -n "${_own80}" && "${_own80}" != "nginx" ]]; then
            add_output_line "[FAIL] Port 80 is bound on ALL addresses by '${_own80}'."
            add_output_line "[INFO] IceWarp must listen on 127.0.0.1:80 while Nginx takes"
            add_output_line "[INFO] ${NGINX_BIND_IP}:80 - a wildcard listener owns both."
            if [[ "${PROXY_FIRST_ACTIVE}" == "1" ]]; then
                add_output_line "[INFO] The bind reported success but 80 is still wildcard -"
                add_output_line "[INFO] the global bind did not reach the Web service."
            else
                add_output_line "[INFO] Run '9) Proxy-First' so IceWarp binds loopback only,"
                add_output_line "[INFO] then retry."
            fi
            show_pane "Port 80 busy"
            return 1
        fi
    fi

    if _nginx_has_stream; then
        if _nginx_write_stream_routing; then
            add_output_line "[OK] SNI routing on 443:"
            add_output_line "       admin IP + ${_csrf_sni} -> 127.0.0.1:${STREAM_CONSOLE_PORT} -> IceWarp:${IW_HTTPS_PORT}"
            add_output_line "       everything else         -> 127.0.0.1:${STREAM_HTTPS_PORT} (HTTPS + ModSecurity)"
            add_output_line "[INFO] Trusted admin sources:"
            while IFS= read -r _line; do
                [[ -n "${_line}" ]] && add_output_line "       ${_line}"
            done < <(admin_ips_list)
            if [[ "${_csrf_sni}" == "${CONSOLE_SNI_DEFAULT}" ]]; then
                add_output_line "[WARN] Console SNI is still the placeholder '${CONSOLE_SNI_DEFAULT}'."
                add_output_line "[INFO] Set the real name with 'Configure RPC Access' (menu 15)."
            fi
            if [[ "${STREAM_USE_PROXY_PROTOCOL}" == "1" ]]; then
                add_output_line "[INFO] PROXY protocol on the loopback hop: client IPs reach"
                add_output_line "[INFO] ModSecurity intact. 443 still accepts plain TLS."
            else
                add_output_line "[WARN] PROXY protocol disabled - ModSecurity will see 127.0.0.1"
            fi
            add_output_line "[INFO] ModSecurity inspects webmail; the console hop is"
            add_output_line "[INFO] raw TCP and is protected by IP + SNI instead."

            # The sender and the receivers must agree, or the proxy dies. Check
            # the matrix before nginx -t so the message is actionable.
            local _matrix_reason=""
            if ! _matrix_reason="$(_nginx_stream_matrix_ok)"; then
                add_output_line "[FAIL] PROXY protocol mismatch: ${_matrix_reason}"
                add_output_line "[INFO] 443 must either send the header to BOTH backends or"
                add_output_line "[INFO] to neither; the console hop must never send it onward."
                _nginx_stream_rollback \
                    && add_output_line "[OK] Restored the previous ${NGINX_CONF}."
                show_pane "PROXY protocol mismatch"
                return 1
            fi
            add_output_line "[OK] PROXY protocol matrix is consistent."
        else
            add_output_line "[FAIL] Could not write the stream block into ${NGINX_CONF}"
            show_pane "Failed"
            return 1
        fi
    else
        add_output_line "[WARN] This Nginx lacks --with-stream / --with-stream_ssl_preread_module."
        add_output_line "[INFO] The console cannot be routed; webmail still works."
        add_output_line "[INFO] Run 'Install Nginx' (force rebuild) to add them."
    fi

    show_pane "Testing Nginx config..."
    stream_cmd --keep 0 nginx -t
    local _rc=$?
    add_output_line ""
    if (( _rc != 0 )); then
        add_output_line "[FAIL] nginx -t failed - not starting/reloading."
        _nginx_log_tail
        # A rejected block must not survive on disk: nginx still runs on its
        # in-memory config, but the next restart would refuse to start.
        if _nginx_stream_rollback; then
            add_output_line "[OK] Rolled ${NGINX_CONF} back to the previous version."
        fi
        # The vhost is also on-disk config: restore the last good one.
        if [[ -f "${_vhost_bak}" ]]; then
            if mv -f "${_vhost_bak}" "${_vhost}" 2>/dev/null; then
                add_output_line "[OK] Restored the previous ${_vhost}."
            fi
        fi
        if nginx -t >/dev/null 2>&1; then
            add_output_line "[OK] The restored configuration is valid - Nginx stays usable."
        else
            add_output_line "[WARN] The restored configuration is still invalid -"
            add_output_line "[INFO] the cause is elsewhere (certificate, modsec.conf)."
        fi
        show_pane "Config invalid"
        return 1
    fi
    add_output_line "[OK] Configuration is valid."
    rm -f "${_vhost_bak}" 2>/dev/null
    rm -f "${NGINX_CONF}.agent-prev" 2>/dev/null

    # -----------------------------------------------------------------------
    # Is our vhost actually included? A source build has no conf.d include, so
    # nginx would serve its built-in default server on 80 and nothing on 443.
    # Repair nginx.conf automatically, then re-test and re-check.
    # -----------------------------------------------------------------------
    if ! nginx -T 2>/dev/null | grep -q 'icewarp_backend'; then
        add_output_line "[WARN] ${_vhost} is not loaded by nginx yet."

        if _nginx_ensure_confd_include; then
            add_output_line "[INFO] Re-testing the configuration after the change..."
            stream_cmd --keep 0 nginx -t
            _rc=$?
            add_output_line ""
            if (( _rc != 0 )); then
                add_output_line "[FAIL] nginx -t failed after adding the conf.d include."
                _nginx_log_tail
                show_pane "Config invalid"
                return 1
            fi
            add_output_line "[OK] Configuration is still valid."

            if ! nginx -T 2>/dev/null | grep -q 'icewarp_backend'; then
                add_output_line "[FAIL] Still not loaded after adding the include."
                add_output_line "[INFO] Check ${NGINX_CONF} manually for a nested or commented http block."
                show_pane "Vhost not loaded"
                return 1
            fi
            add_output_line "[OK] conf.d include added - vhost is now loaded."
        else
            add_output_line "[FAIL] Could not add the conf.d include to ${NGINX_CONF}"
            add_output_line "[INFO] Add this line inside the http { } block and retry:"
            add_output_line "       include ${NGINX_CONF_DIR}/*.conf;"
            show_pane "Vhost not loaded"
            return 1
        fi
    fi
    add_output_line "[OK] Vhost is included in the running configuration."

    # -----------------------------------------------------------------------
    # A reload cannot relabel a bound wildcard socket: the old master keeps
    # 0.0.0.0:80 while the new one asks for ${NGINX_BIND_IP}:80, and the reload
    # fails. Stop once so the next start binds the sanitized layout.
    # -----------------------------------------------------------------------
    if nginx_running && _port_wildcard_bound 80 "$(port_snapshot)"; then
        add_output_line "[INFO] Nginx holds 0.0.0.0:80 - stopping it so it can"
        add_output_line "[INFO] rebind ${NGINX_BIND_IP}:80 and leave 127.0.0.1:80"
        add_output_line "[INFO] to IceWarp."
        stream_cmd --keep 0 nginx -s stop
        sleep 2
    fi

    # -----------------------------------------------------------------------
    # Start a dead nginx, reload a live one. Never reload a stale PID file.
    # -----------------------------------------------------------------------
    if nginx_running; then
        add_output_line "[INFO] Nginx is running - reloading..."
        stream_cmd --keep 0 nginx -s reload
        _rc=$?
        if (( _rc != 0 )); then
            add_output_line "[WARN] Reload failed (exit ${_rc}) - doing a full start instead."
            stream_cmd --keep 0 nginx
            _rc=$?
        fi
    else
        add_output_line "[INFO] Nginx is not running - starting it..."
        # A stale pid file makes the next start complain about an empty PID.
        if [[ -f "${NGINX_PID:-/run/nginx.pid}" && ! -s "${NGINX_PID:-/run/nginx.pid}" ]]; then
            rm -f "${NGINX_PID:-/run/nginx.pid}" 2>/dev/null
        fi
        stream_cmd --keep 0 nginx
        _rc=$?
    fi

    if (( _rc != 0 )); then
        add_output_line "[FAIL] Could not start/reload nginx (exit ${_rc})."
        _nginx_log_tail
        show_pane "Failed"
        return 1
    fi

    # -----------------------------------------------------------------------
    # Verify BOTH listeners before claiming success.
    # -----------------------------------------------------------------------
    local _i=0 _dump="" _have80=0 _have443=0 _p80bad="" _l80=""
    for _i in 1 2 3 4 5 6 7 8; do
        sleep 1
        _dump="$(port_snapshot)"
        _have80=0
        _have443=0
        _port_on_addr "${NGINX_BIND_IP}" 80  "${_dump}" && _have80=1
        _port_on_addr "${NGINX_BIND_IP}" 443 "${_dump}" && _have443=1
        (( _have80 == 1 && _have443 == 1 )) && break
    done

    if (( _have80 == 1 && _have443 == 1 )); then
        # The contract: IceWarp on 127.0.0.1:80+443, Nginx on the primary
        # address, and NOTHING on either wildcard (a wildcard 80 would have
        # taken loopback - and IceWarp's control process - down).
        _p80bad="$(_nginx_port80_violations)"
        if [[ -n "${_p80bad}" ]]; then
            add_output_line "[FAIL] Nginx is still listening on port 80 unqualified:"
            while IFS= read -r _l80; do
                [[ -n "${_l80}" ]] && add_output_line "       ${_l80}"
            done < <(printf '%s\n' "${_p80bad}")
            add_output_line "[INFO] IceWarp cannot bind 127.0.0.1:80 while such a"
            add_output_line "[INFO] listener exists - control would abort."
            show_pane "Wildcard port 80"
            return 1
        fi
        if _port_wildcard_bound 443 "${_dump}"; then
            add_output_line "[FAIL] Something is bound to 0.0.0.0:443."
            add_output_line "[INFO] Nginx must bind ${NGINX_BIND_IP}:443 and IceWarp"
            add_output_line "[INFO] 127.0.0.1:443 - a wildcard listener owns both."
            add_output_line "[INFO] Check: ss -lntp | grep ':443'"
            show_pane "Wildcard 443"
            return 1
        fi
        add_output_line "[OK] Nginx is serving ${NGINX_BIND_IP}:80 and :443, proxying to IceWarp:${IW_HTTPS_PORT}."
        add_output_line "[OK] No wildcard port-80 listener - 127.0.0.1:80 stays IceWarp's."
        add_output_line "[OK] Nothing listens on 0.0.0.0:443 - IceWarp keeps 127.0.0.1:443."
        show_pane "Nginx configured"
        return 0
    fi

    if (( _have80 == 1 && _have443 == 0 )); then
        add_output_line "[FAIL] Nginx started, but ${NGINX_BIND_IP}:443 is not listening."
        add_output_line "[INFO] Check the SSL config and: ss -lntp | grep ':443'"
    else
        add_output_line "[FAIL] Nginx is not listening on ${NGINX_BIND_IP}:80 and :443."
        add_output_line "[INFO] A wildcard port-80 listener in ${NGINX_CONF} would also"
        add_output_line "[INFO] make IceWarp unable to bind 127.0.0.1:80."
    fi
    add_output_line "[INFO] Certificate used by the vhost:"
    add_output_line "       ssl_certificate     ${_ssl_cert}"
    add_output_line "       ssl_certificate_key ${_ssl_key}"
    if [[ -r "${_ssl_cert}" ]]; then
        add_output_line "[INFO] cert file is readable ($(wc -c < "${_ssl_cert}" 2>/dev/null | tr -d ' ') bytes)"
    else
        add_output_line "[INFO] cert file is NOT readable"
    fi
    _nginx_log_tail
    show_pane "Ports not listening"
    return 1
}

# ---------------------------------------------------------------------------
# install_modsecurity — libmodsecurity v3 + the Nginx connector.
# Must run BEFORE install_nginx: the connector is needed at Nginx configure time.
# ---------------------------------------------------------------------------
install_modsecurity() {
    LOG_BUFFER=()
    add_output_line "[INFO] ModSecurity v3 (libmodsecurity) + Nginx connector"

    local _srcdir="${NGINX_SRC_DIR:-/usr/src}"

    # ---- 0a. Optional clean rebuild ---------------------------------------
    # Anything left behind by an earlier attempt (headers, library, connector,
    # build tree) can make the cache look satisfied while the server is broken.
    local _installed=0
    sec_libmodsec_installed && _installed=1
    [[ -f "${_srcdir}/ModSecurity-nginx/config" ]] && _installed=1
    [[ -d /usr/local/include/modsecurity ]] && _installed=1

    if (( _installed == 1 )); then
        if _ask_force_rebuild "ModSecurity is currently installed. Do you want to force a complete clean rebuild? (y/N)"; then
            add_output_line "[INFO] Removing the previous ModSecurity build..."
            rm -f /usr/local/lib/libmodsecurity.so* 2>/dev/null
            rm -f /usr/local/lib64/libmodsecurity.so* 2>/dev/null
            rm -rf /usr/local/include/modsecurity 2>/dev/null
            rm -rf "${_srcdir}/ModSecurity-nginx" 2>/dev/null
            rm -rf "${TMP_DIR:-/tmp}/modsecurity-build" 2>/dev/null
            add_output_line "[OK] Previous build removed - a clean build will run."
        fi
    fi

    # ---- 0b. Build cache --------------------------------------------------
    # Compiling libmodsecurity takes ~15 minutes. Skip only when the shared
    # library AND the connector are both present.
    local _lib_yes="NO" _conn_yes="NO"
    sec_libmodsec_installed && _lib_yes="YES"
    [[ -f "${_srcdir}/ModSecurity-nginx/config" ]] && _conn_yes="YES"
    add_output_line "[DEBUG] Installed check: libmodsecurity? ${_lib_yes}, connector? ${_conn_yes}"

    if [[ "${_lib_yes}" == "YES" && "${_conn_yes}" == "YES" ]]; then
        add_output_line "[OK] ModSecurity and Connector are already built - skipping compilation."
        add_output_line "[INFO] libmodsecurity: $(sec_libmodsec_path)"
        add_output_line "[INFO] connector:      ${_srcdir}/ModSecurity-nginx/config"
        show_pane "ModSecurity already built"
        return 0
    fi

    add_output_line "[INFO] Installing build prerequisites..."
    # Installs SEC_BUILD_PKGS and verifies every tool actually resolves before
    # configure/build.sh runs. Without this a failed install surfaced much later
    # as "C++ compiler cannot create executables".
    if ! _pkg_install_build_tools; then
        show_pane "Prerequisites failed"
        return 1
    fi

    if ! fetch_and_extract_security_sources; then
        return 1
    fi

    # ---- 1. libmodsecurity ------------------------------------------------
    add_output_line "[INFO] Using ModSecurity archive: ${MODSEC_SRC_FILE}"
    show_pane "Extracting ModSecurity..."

    local _build="${TMP_DIR}/modsecurity-build"
    rm -rf "${_build}"
    if ! mkdir -p "${_build}" 2>/dev/null; then
        add_output_line "[FAIL] Cannot create ${_build}"
        rm -rf "${_build}"
        show_pane "Failed"
        return 1
    fi
    if ! tar -xzf "${MODSEC_SRC_FILE}" -C "${_build}" 2>/dev/null; then
        add_output_line "[FAIL] Could not extract ${SEC_MODSEC_NAME}"
        rm -rf "${_build}"
        show_pane "Failed"
        return 1
    fi

    local _dir=""
    if ! _dir="$(sec_find_srcdir "${_build}" build.sh)"; then
        add_output_line "[FAIL] Could not locate the ModSecurity source root in ${_build}"
        add_output_line "[INFO] Looking for build.sh (any folder name, any depth)."
        add_output_line "[INFO] Archive contents:"
        while IFS= read -r _line; do
            add_output_line "       ${_line}"
        done < <(find "${_build}" -maxdepth 2 2>/dev/null)
        rm -rf "${_build}"
        show_pane "Failed"
        return 1
    fi
    add_output_line "[OK] ModSecurity source ready: ${_dir}"

    # ModSecurity's autotools step calls `git describe` to learn its version.
    # git is NOT a build dependency (configure falls back to a default) and it
    # must never be installed on a production mail server. A tiny PATH shim
    # answers the version query with the real version: no package, no
    # "git: command not found" noise, and a correct version string. The shim
    # lives inside the build tree, so it disappears with the usual cleanup.
    local _shim="${_build}/.gitshim"
    rm -rf "${_shim}"
    if mkdir -p "${_shim}" 2>/dev/null; then
        cat > "${_shim}/git" <<'GITSHIM'
#!/bin/sh
# Minimal git stand-in for ModSecurity's version probe.
case "$1" in
    describe)  echo "v3.0.17" ;;
    rev-parse) echo "0000000" ;;
    rev-list)  echo "1" ;;
esac
exit 0
GITSHIM
        chmod +x "${_shim}/git" 2>/dev/null
        add_output_line "[INFO] git is not installed (by design) - using a version shim."
    fi

    add_output_line "[INFO] ./configure --prefix=/usr/local --with-yajl  (this takes a few minutes)"
    show_pane "Compiling ModSecurity..."
    stream_cmd --keep 1 sh -c "export PATH='${_shim}:'\"\$PATH\"; cd '${_dir}' && ./build.sh && ./configure --prefix=/usr/local --with-yajl && make && make install && ldconfig"
    local _rc=$?

    add_output_line ""
    if (( _rc != 0 )); then
        add_output_line "[FAIL] ModSecurity build failed (exit ${_rc})."
        add_output_line "[INFO] Full log is in the pane above."
        rm -rf "${_build}"
        show_pane "Failed"
        return 1
    fi

    # A successful `make` does not prove the library was installed: a partial
    # install leaves headers behind and breaks every later step. Verify the .so.
    if [[ ! -f /usr/local/lib/libmodsecurity.so && ! -f /usr/local/lib64/libmodsecurity.so ]] \
       && ! compgen -G "/usr/local/lib/libmodsecurity.so.*" >/dev/null 2>&1 \
       && ! compgen -G "/usr/local/lib64/libmodsecurity.so.*" >/dev/null 2>&1; then
        add_output_line "[FAIL] ModSecurity built, but libmodsecurity.so is MISSING!"
        add_output_line "[INFO] Looked for /usr/local/lib/libmodsecurity.so and /usr/local/lib64/libmodsecurity.so"
        _nginx_modsec_diag
        rm -rf "${_build}"
        show_pane "Failed"
        return 1
    fi
    add_output_line "[OK] libmodsecurity.so installed: $(sec_libmodsec_path)"

    # ---- 2. Nginx connector (needed before Nginx is built) ----------------
    add_output_line "[INFO] Using connector archive: ${MODSEC_NGINX_FILE}"
    show_pane "Extracting connector..."

    if ! sec_install_connector; then
        add_output_line "[FAIL] Could not install the connector into ${_srcdir}/ModSecurity-nginx"
        add_output_line "[INFO] nginx --add-dynamic-module needs <dir>/config to exist."
        add_output_line "[INFO] Archive: ${MODSEC_NGINX_FILE}"
        rm -rf "${_build}"
        show_pane "Failed"
        return 1
    fi
    add_output_line "[OK] Connector ready: ${_srcdir}/ModSecurity-nginx/config"
    add_output_line "[INFO] Now run 'Install Nginx' so the module is compiled in."

    # Build tree no longer needed.
    rm -rf "${_build}"
    show_pane "ModSecurity installed"
    return 0
}

# ---------------------------------------------------------------------------
# configure_modsecurity — OWASP CRS + IceWarp exclusions (no conflict with the
# built-in Sophos AV: uploads are left to IceWarp, ModSecurity blocks the rest).
# ---------------------------------------------------------------------------
configure_modsecurity() {
    LOG_BUFFER=()
    add_output_line "[INFO] OWASP CRS -> ${MODSEC_DIR}"
    show_pane "Downloading OWASP CRS..."

    if ! fetch_and_extract_security_sources; then
        return 1
    fi
    add_output_line "[INFO] Using CRS archive: ${CRS_SRC_FILE}"

    if ! mkdir -p "${MODSEC_DIR}" 2>/dev/null; then
        add_output_line "[FAIL] Cannot create ${MODSEC_DIR}"
        show_pane "Failed"
        return 1
    fi

    rm -rf "${MODSEC_DIR}/crs"
    if ! sec_extract "${CRS_SRC_FILE}" "${MODSEC_DIR}"; then
        add_output_line "[FAIL] Could not extract ${SEC_CRS_NAME}"
        show_pane "Failed"
        return 1
    fi
    if [[ ! -f "${MODSEC_DIR}/crs/crs-setup.conf.example" ]]; then
        local _cd=""
        _cd="$(find "${MODSEC_DIR}" -maxdepth 2 -type f -name 'crs-setup.conf.example' 2>/dev/null | head -1)"
        if [[ -n "${_cd}" ]]; then
            mv "$(dirname "${_cd}")" "${MODSEC_DIR}/crs" 2>/dev/null
        fi
    fi
    if [[ -f "${MODSEC_DIR}/crs/crs-setup.conf.example" \
          && ! -f "${MODSEC_DIR}/crs/crs-setup.conf" ]]; then
        cp "${MODSEC_DIR}/crs/crs-setup.conf.example" "${MODSEC_DIR}/crs/crs-setup.conf"
    fi

    # The CRS exclusion hooks must exist before they are included. Minimal
    # bundles sometimes ship only the .example file.
    local _rules="${MODSEC_DIR}/crs/rules"
    local _hook _base
    for _hook in "REQUEST-900-EXCLUSION-RULES-BEFORE-CRS" \
                 "RESPONSE-999-EXCLUSION-RULES-AFTER-CRS"; do
        _base="${_rules}/${_hook}"
        if [[ ! -f "${_base}.conf" ]]; then
            if [[ -f "${_base}.conf.example" ]]; then
                cp "${_base}.conf.example" "${_base}.conf"
            else
                printf '# %s - created by the IceWarp Health Agent\n' "${_hook}" > "${_base}.conf"
            fi
        fi
    done
    add_output_line "[OK] CRS extracted to ${MODSEC_DIR}/crs"

    # Build the rule include list explicitly, so REQUEST-900 is loaded first and
    # RESPONSE-999 last WITHOUT listing them twice (duplicate rule IDs make
    # ModSecurity refuse to load).
    local _incs="" _f="" _b=""
    if [[ -d "${_rules}" ]]; then
        for _f in "${_rules}"/*.conf; do
            [[ -f "${_f}" ]] || continue
            _b="$(basename "${_f}")"
            case "${_b}" in
                REQUEST-900-*|RESPONSE-999-*) continue ;;
            esac
            _incs+="Include ${_f}"$'\n'
        done
    fi

    {
        cat <<'MODSECCONF'
# ModSecurity - managed by the IceWarp Health Agent.
# Directives here must be valid for ModSecurity v3 (libmodsecurity).
# SecRequestBodyInMemoryLimit and SecRequestBodyNoFilesLimit were REMOVED in
# v3; leaving them in aborts `nginx -t` with:
#   "As of ModSecurity version 3.0, SecRequestBodyInMemoryLimit is no longer..."
# Start in DetectionOnly, review /var/log/nginx/modsecurity_audit.log, then
# switch SecRuleEngine to On.
SecRuleEngine DetectionOnly
SecRequestBodyAccess On
SecResponseBodyAccess Off
SecRequestBodyLimit 13107200
SecRequestBodyLimitAction Reject
SecResponseBodyLimit 1048576
SecResponseBodyLimitAction ProcessPartial
SecTmpDir /tmp/
SecDataDir /tmp/
SecAuditEngine RelevantOnly
SecAuditLogRelevantStatus "^(?:5|4(?!04))"
SecAuditLogParts ABIJDEFHZ
SecAuditLogType Serial
SecAuditLog /var/log/nginx/modsecurity_audit.log

MODSECCONF
        printf 'Include %s/crs/crs-setup.conf\n' "${MODSEC_DIR}"
        printf 'Include %s/crs/rules/REQUEST-900-EXCLUSION-RULES-BEFORE-CRS.conf\n' "${MODSEC_DIR}"
        printf '%s' "${_incs}"
        printf 'Include %s/crs/rules/RESPONSE-999-EXCLUSION-RULES-AFTER-CRS.conf\n' "${MODSEC_DIR}"
        printf 'Include %s/icewarp-exclusions.conf\n' "${MODSEC_DIR}"
    } > "${MODSEC_DIR}/modsec.conf"

    # Defensive: strip v2-only directives if any survived an older file/merge.
    # They are fatal for ModSecurity v3 and would block nginx -t.
    if grep -qE '^[[:space:]]*(SecRequestBodyInMemoryLimit|SecRequestBodyNoFilesLimit)' \
              "${MODSEC_DIR}/modsec.conf" 2>/dev/null; then
        sed -i -E '/^[[:space:]]*(SecRequestBodyInMemoryLimit|SecRequestBodyNoFilesLimit)/d' \
            "${MODSEC_DIR}/modsec.conf" 2>/dev/null
        add_output_line "[OK] Removed deprecated ModSecurity v2 directives."
    fi

    # Trusted console sources for the /RPC/ rule below. Generated, not
    # hardcoded: REMOTE_ADDR is the real client after the PROXY protocol, and
    # the console is normally reached from a public admin address.
    local _adm=""
    _adm="$(admin_ips_list 2>/dev/null | tr '\n' ',' | sed 's/,$//')"
    case ",${_adm}," in
        *,127.0.0.1,*) ;;
        *) _adm="${_adm:+,}$127.0.0.1" ;;
    esac

    cat > "${MODSEC_DIR}/icewarp-exclusions.conf" <<EXCLUSIONSCONF
# ---------------------------------------------------------------------------
# IceWarp tuning for the OWASP CRS.
#
# Scope: ModSecurity guards the WEBMAIL / ADMIN web surface only. Mail protocol
# traffic (SMTP/IMAP/POP3) never passes through Nginx, so nothing here affects
# it.
#
# 1) FILE UPLOADS - scoped, never global.
#    The previous rule disabled the engine (DetectionOnly) for ANY multipart
#    request. The attacker controls that header, so it was a global WAF bypass
#    with one extra line of curl. It is now limited to the real upload
#    endpoints AND requires multipart, chained, so both must match.
#
#    The engine is not switched off here at all: uploads keep every other CRS
#    rule, and only the two that misread legitimate business files are
#    candidates for removal - see the commented ctl below.
SecRule REQUEST_URI "@rx ^/webmail/(upload|attachment|calendar/upload)" \
    "id:1000001,phase:1,pass,nolog,chain"
    SecRule REQUEST_HEADERS:Content-Type "@rx ^multipart/form-data" \
        "ctl:ruleEngine=DetectionOnly"

# 1a) Optional tuning, per endpoint only. Enable after reviewing the audit log,
#     never globally:
#     920420 - request content-type is not allowed by policy
#     920440 - URL file extension is restricted by policy
#    Append to the chained rule above:
#     ctl:ruleRemoveById=920420,ctl:ruleRemoveById=920440

# 1b) /RPC/ - the Remote Console and webmail client send proprietary payloads
#     that the CRS misreads. The engine is NOT disabled: the path is restricted
#     to the trusted console sources and only then relaxed to DetectionOnly, so
#     the same URI from anywhere else is still inspected and blocked.
#
#     REMOTE_ADDR is the REAL client here (PROXY protocol + real_ip), which is
#     why the list is generated from admin_ips.conf rather than hardcoded: a
#     hardcoded RFC1918 list would lock out an admin connecting from a public
#     address - which is the normal case for this console.
SecRule REQUEST_URI "@beginsWith /RPC/" \
    "id:1000002,phase:1,pass,nolog,chain"
    SecRule REMOTE_ADDR "@ipMatch ${_adm}" \
        "ctl:ruleEngine=DetectionOnly"

# 2) CRS protocol checks that fight the webmail file picker.
#    920440 - URL file-extension restriction
#    920450 - HTTP header injection via file name
#    921110 - HTTP request smuggling (breaks some reverse-proxy POSTs)
# Uncomment the ones your audit log flags; they are not disabled by default so
# the generic protections stay intact.
#SecRuleRemoveById 920440
#SecRuleRemoveById 920450
#SecRuleRemoveById 921110

# 3) RCE rules. Keep them ON in general: they are the ones that stop a
#    compromised webmail. Only the specific IDs that fire on legitimate admin
#    commands should be relaxed, and only after reviewing the audit log:
#    932xxx - remote command execution
#    933xxx - PHP injection
#SecRuleRemoveById 932230
#SecRuleRemoveById 932235

# 4) Admin console endpoints can be excluded per location instead of globally.
#    Prefer a location block in icewarp.conf:
#      location /admin/ { modsecurity off; ... }
#    A blanket rule removal for the whole site is deliberately NOT applied.

# 5) Nuclear option - DISABLES EVERY CRS RULE. Only for triage; never leave it
#    enabled, it removes XSS/SQLi/RCE protection entirely:
#SecRuleRemoveById 900000-999999
EXCLUSIONSCONF

    add_output_line "[OK] ${MODSEC_DIR}/modsec.conf (SecRuleEngine DetectionOnly)"
    add_output_line "[OK] CRS hooks: REQUEST-900 (before) + RESPONSE-999 (after)"
    add_output_line "[OK] ${MODSEC_DIR}/icewarp-exclusions.conf (uploads -> Sophos)"

    if [[ -f "${NGINX_CONF_DIR}/icewarp.conf" ]] \
       && ! grep -q 'modsecurity_rules_file' "${NGINX_CONF_DIR}/icewarp.conf"; then
        add_output_line "[WARN] icewarp.conf does not load ModSecurity - run 'Configure Nginx'."
    fi

    add_output_line ""
    add_output_line "[INFO] Testing and reloading Nginx..."
    show_pane "Reloading Nginx..."
    if ! command -v nginx >/dev/null 2>&1; then
        add_output_line "[WARN] nginx not installed - configuration written only."
        show_pane "ModSecurity configured"
        return 0
    fi
    stream_cmd --keep 0 nginx -t
    if (( STREAM_RC != 0 )); then
        add_output_line "[FAIL] nginx -t failed after writing ${MODSEC_DIR}/modsec.conf"
        _nginx_log_tail
        show_pane "Config invalid"
        return 1
    fi
    stream_cmd --keep 0 nginx -s reload
    add_output_line "[OK] ModSecurity active (DetectionOnly). Switch to On after review."
    show_pane "ModSecurity configured"
    return 0
}

# ---------------------------------------------------------------------------
# action_resources — CPU / RAM / disk / block devices / uptime at a glance.
# Every probe is guarded so a minimal host still produces a readable report.
# ---------------------------------------------------------------------------
# ---------------------------------------------------------------------------
# Table helpers for the Resource Overview. Columns are fixed at 20 + 48 visible
# characters so every border lines up; fitf() truncates with "..." when a value
# is too long and pads when it is too short.
# ---------------------------------------------------------------------------
TBL_W1=20
TBL_W2=48

tbl_border() {
    local _s1="" _s2=""
    repeat_ch "-" $(( TBL_W1 + 2 )) _s1
    repeat_ch "-" $(( TBL_W2 + 2 )) _s2
    add_output_line "+${_s1}+${_s2}+"
}

tbl_row() {
    local _a="" _b=""
    fitf "$1" "${TBL_W1}" " " _a
    fitf "$2" "${TBL_W2}" " " _b
    add_output_line "| ${_a} | ${_b} |"
}

# ---------------------------------------------------------------------------
# action_resources — CPU / memory / disk / network / uptime as an ASCII table.
# Every probe is guarded so a minimal host still produces a readable report.
# ---------------------------------------------------------------------------
action_resources() {
    local _os="" _kern="" _cores="" _model="" _load="" _line=""
    local _mt="" _mu="" _mf="" _ma="" _swp=""
    local _devs="" _nets="" _up="" _u="" _t="" _p="" _m="" _item=""

    LOG_BUFFER=()
    add_output_line "[INFO] === System Resources ==="
    add_output_line ""
    tbl_border
    tbl_row "System Information" "Value"
    tbl_border

    # ---- OS / kernel
    if [[ -r /etc/os-release ]]; then
        _os="$(awk -F= '/^PRETTY_NAME=/{gsub(/"/,"",$2); print $2; exit}' /etc/os-release 2>/dev/null)"
    fi
    tbl_row "OS" "${_os:-n/a}"

    _kern="$(uname -r 2>/dev/null)"
    tbl_row "Kernel" "${_kern:-n/a}"

    # ---- CPU
    _cores="$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || true)"
    tbl_row "CPU Cores" "${_cores:-n/a}"

    if command -v lscpu >/dev/null 2>&1; then
        _model="$(lscpu 2>/dev/null | sed -n 's/^Model name: *//p' | head -1)"
    fi
    if [[ -z "${_model}" && -r /proc/cpuinfo ]]; then
        _model="$(awk -F: '/model name/{sub(/^[ \t]+/,"",$2); print $2; exit}' /proc/cpuinfo 2>/dev/null)"
    fi
    tbl_row "CPU Model" "${_model:-n/a}"

    if [[ -r /proc/loadavg ]]; then
        _load="$(awk '{print $1", "$2", "$3}' /proc/loadavg 2>/dev/null)"
    fi
    tbl_row "Load Average" "${_load:-n/a}"

    # ---- Memory
    if command -v free >/dev/null 2>&1; then
        read -r _mt _mu _mf _ma <<< "$(free -h 2>/dev/null | awk '/^Mem:/{print $2, $3, $4, $7; exit}')"
        _swp="$(free -h 2>/dev/null | awk '/^Swap:/{print $3" / "$2; exit}')"
    fi
    tbl_row "Memory (Total)"     "${_mt:-n/a}"
    tbl_row "Memory (Used)"      "${_mu:-n/a}"
    tbl_row "Memory (Free)"      "${_mf:-n/a}"
    tbl_row "Memory (Available)" "${_ma:-n/a}"
    tbl_row "Swap (Used/Total)"  "${_swp:-n/a}"

    # ---- Disk (only distinct mount points; /opt often lives on /)
    if command -v df >/dev/null 2>&1; then
        local _lastmnt=""
        while IFS= read -r _line; do
            [[ -z "${_line}" ]] && continue
            read -r _u _t _p _m <<< "${_line}"
            [[ "${_m}" == "${_lastmnt}" ]] && continue
            _lastmnt="${_m}"
            tbl_row "Disk (${_m})" "${_u} used / ${_t} total (${_p})"
        done < <(df -hP / /opt 2>/dev/null | awk 'NR>1{print $3, $2, $5, $6}')
    fi

    # ---- Block devices, joined into one row
    if command -v lsblk >/dev/null 2>&1; then
        while IFS= read -r _line; do
            [[ -z "${_line}" ]] && continue
            read -r _n _sz _ty <<< "${_line}"
            [[ -z "${_n}" ]] && continue
            [[ -n "${_devs}" ]] && _devs+=", "
            _devs+="${_n} (${_sz} ${_ty})"
        done < <(lsblk -d -o NAME,SIZE,TYPE --noheadings 2>/dev/null)
    fi
    tbl_row "Block Devices" "${_devs:-n/a}"

    # ---- Network interfaces with their first address
    if command -v ip >/dev/null 2>&1; then
        while IFS= read -r _line; do
            [[ -z "${_line}" ]] && continue
            read -r _n _st _a _rest <<< "${_line}"
            [[ -z "${_n}" || -z "${_a}" ]] && continue
            [[ -n "${_nets}" ]] && _nets+=", "
            _nets+="${_n} (${_a})"
        done < <(ip -br a 2>/dev/null)
    fi
    tbl_row "Network" "${_nets:-n/a}"

    # ---- Uptime
    if command -v uptime >/dev/null 2>&1; then
        _up="$(uptime -p 2>/dev/null)"
    fi
    tbl_row "Uptime" "${_up:-n/a}"

    tbl_border
    show_pane "Ready"
    return 0
}

# show_pane [status] — repaint after LOG_BUFFER has been filled by hand.
show_pane() {
    STATUS_MSG="${1:-Ready}"
    RENDER_NEEDED=1
    render_frame
    RENDER_NEEDED=0
    return 0
}

# stream_cmd [--keep] <interactive:0|1> <command...>
# Runs an ordinary system command through the same pty/FIFO engine the agent
# uses, so its output lands in the Output pane instead of on the raw terminal.
# --keep preserves the lines already in the pane (prompts printed just before
# the command, e.g. the DNS instructions shown before certbot runs).
stream_cmd() {
    local _keep=0
    if [[ "${1:-}" == "--keep" ]]; then
        _keep=1
        shift
    fi
    local _inter="$1"
    shift
    if (( _keep == 0 )); then
        LOG_BUFFER=()
    fi
    SCROLL_OFFSET=0
    SCROLL_FOLLOW=1
    STATUS_MSG="Running..."
    RENDER_NEEDED=1
    render_frame
    RENDER_NEEDED=0
    INTERACTIVE="${_inter}"
    STREAM_CMD=("$@")
    stream_run
    INTERACTIVE=0
    return "${STREAM_RC:-0}"
}

# valid_domain <name> — hostname check for the SSL module. Every label must
# start and end with an alphanumeric, and the TLD is alphabetic.
valid_domain() {
    local _d="$1"
    [[ -n "${_d}" && ${#_d} -le 253 ]] || return 1
    [[ "${_d}" == *.* ]] || return 1
    [[ "${_d}" =~ ^([A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$ ]] || return 1
    return 0
}

# port_is_listening <port> <ss|netstat output>
# A port matches only as a whole token (":25 " / ".25 "), so 80 does not match
# 8080 and 25 does not match 1025.
port_is_listening() {
    local _p="$1" _dump="$2"
    [[ -n "${_dump}" ]] || return 1
    printf '%s\n' "${_dump}" | grep -qE "[.:]${_p}[[:space:]]"
}

# _port_on_addr <address> <port> [dump] — is exactly this address:port bound?
# Used to prove IceWarp took 127.0.0.1:443 rather than every address.
_port_on_addr() {
    local _a="$1" _p="$2" _dump="${3:-}"
    [[ -n "${_a}" && -n "${_p}" ]] || return 1
    [[ -n "${_dump}" ]] || _dump="$(port_snapshot)"
    [[ -n "${_dump}" ]] || return 1
    printf '%s\n' "${_dump}" | grep -qE "${_a//./\\.}[:.]${_p}[[:space:]]"
}

# _port_wildcard_bound <port> [dump] — is any address (0.0.0.0 / * / [::])
# listening on this port? A wildcard listener owns loopback too, so IceWarp
# could not bind 127.0.0.1:<port> while one exists. Guard only - nothing is
# rolled back on the strength of it.
_port_wildcard_bound() {
    local _p="$1" _dump="${2:-}"
    [[ -n "${_dump}" ]] || _dump="$(port_snapshot)"
    [[ -n "${_dump}" ]] || return 1
    printf '%s\n' "${_dump}" \
        | grep -E "[.:]${_p}[[:space:]]" \
        | grep -qE "(0\.0\.0\.0|\*|\[::\])(%[^:[:space:]]+)?[.:]${_p}[[:space:]]"
}

# _port_v4_wildcard_bound <port> [dump] — IPv4 wildcard only. The mail guard
# uses it: an IPv6 [::]:25 says nothing about IPv4 mail that the global
# 127.0.0.1 bind may have moved to loopback.
_port_v4_wildcard_bound() {
    local _p="$1" _dump="${2:-}"
    [[ -n "${_dump}" ]] || _dump="$(port_snapshot)"
    [[ -n "${_dump}" ]] || return 1
    printf '%s\n' "${_dump}" \
        | grep -qE "(^|[[:space:]])(0\.0\.0\.0|\*)(%[^:[:space:]]+)?[.:]${_p}[[:space:]]"
}


# port_owner_name <port> [dump] — process name holding a listening port.
# Understands both `ss -tulpn` (users:(("nginx",pid=..))) and the older
# netstat style (1234/nginx). Prints nothing when the owner is unknown.
port_owner_name() {
    local _p="$1" _dump="${2:-}" _line="" _name=""
    [[ -n "${_dump}" ]] || _dump="$(port_snapshot)"
    [[ -n "${_dump}" ]] || return 1
    _line="$(printf '%s\n' "${_dump}" | grep -E "[.:]${_p}[[:space:]]" | head -n 1)"
    [[ -n "${_line}" ]] || return 1
    _name="$(printf '%s' "${_line}" | sed -nE 's/.*users:\(\("([^"]+)".*/\1/p')"
    if [[ -z "${_name}" ]]; then
        _name="$(printf '%s' "${_line}" | sed -nE 's#.*[0-9]+/([A-Za-z0-9_.-]+).*#\1#p')"
    fi
    [[ -n "${_name}" ]] || return 1
    printf '%s' "${_name}"
}

# icewarp_svc <verb> — start/stop/restart through IceWarp's own init script
# (/opt/icewarp/icewarpd.sh). systemctl/service are NOT used: IceWarp ships its
# own service manager.
icewarp_svc() {
    local _verb="$1"
    local _root="${IW_ROOT:-/opt/icewarp}"
    local _init="${_root}/icewarpd.sh"

    LOG_BUFFER=()
    if [[ ! -x "${_init}" ]]; then
        add_output_line "[FAIL] ${_init} not found or not executable."
        add_output_line "[INFO] IceWarp uses its own init script, not systemctl."
        show_pane "Failed"
        return 1
    fi

    add_output_line "[INFO] ${_verb} IceWarp: ${_init} --${_verb}"
    stream_cmd --keep 0 "${_init}" "--${_verb}"
    local _rc=$?

    add_output_line ""
    if (( _rc == 0 )); then
        add_output_line "[OK] ${_init} --${_verb} finished (exit 0)"
    else
        add_output_line "[FAIL] --${_verb} failed (exit ${_rc})"
    fi

    # --check with no argument reports the overall state (0 = running).
    if timeout 5 "${_init}" --check >/dev/null 2>&1; then
        add_output_line "[INFO] Current state: running"
    else
        add_output_line "[INFO] Current state: stopped"
    fi
    SVC_LAST=-100             # force the header to re-read the service states
    show_pane "Ready"
    return "${_rc}"
}

# ---------------------------------------------------------------------------
# SSL certificates. Everything is written to the agent's own store and is NOT
# installed into IceWarp: the operator copies the .pem files manually.
# ---------------------------------------------------------------------------

# ssl_store — directory that holds every generated certificate.
# Directory that holds every generated certificate. Nothing is installed into
# IceWarp: the files are left here for manual installation.
# ALWAYS under ${AGENT_DIR}/ssl so cleanup() preserves it (see cleanup()).
ssl_store() {
    printf '%s' "${SSL_STORE:-${AGENT_DIR:-/root/agent}/ssl}"
}

# ---------------------------------------------------------------------------
# ip_is_private <ip> — true for an address that cannot be reached from the
# public internet: RFC1918 (10/8, 172.16-31, 192.168/16), CGNAT (100.64/10),
# loopback (127/8) and link-local (169.254/16).
#
# Cloud instances hand exactly these out on their VPC interface, which is why
# `hostname -I | awk '{print $1}'` produced CN=172.31.x.x on AWS: the address is
# real, it is simply unreachable from the browser.
# ---------------------------------------------------------------------------
ip_is_private() {
    local _ip="${1:-}" _a=0 _b=0
    [[ "${_ip}" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    _a=$((10#${BASH_REMATCH[1]}))
    _b=$((10#${BASH_REMATCH[2]}))
    (( _a == 10 )) && return 0
    (( _a == 127 )) && return 0
    (( _a == 169 && _b == 254 )) && return 0
    (( _a == 172 && _b >= 16 && _b <= 31 )) && return 0
    (( _a == 192 && _b == 168 )) && return 0
    (( _a == 100 && _b >= 64 && _b <= 127 )) && return 0
    return 1
}

# ---------------------------------------------------------------------------
# public_ip_get — best-effort public IPv4 of this host; prints nothing when it
# cannot be determined. The kernel route lookup is tried first, then a few
# well-known echo services. Every probe is bounded to a few seconds so a
# filtered cloud egress cannot stall the TUI.
# ---------------------------------------------------------------------------
public_ip_get() {
    local _ip="" _url=""
    if command -v ip >/dev/null 2>&1; then
        _ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i=1;i<=NF;i++) if ($i=="src") {print $(i+1); exit}}')"
        if [[ -n "${_ip}" ]] && ! ip_is_private "${_ip}"; then
            printf '%s' "${_ip}"
            return 0
        fi
    fi
    for _url in https://api.ipify.org https://ifconfig.me/ip https://icanhazip.com; do
        _ip=""
        if command -v curl >/dev/null 2>&1; then
            _ip="$(curl -fsS --max-time 4 "${_url}" 2>/dev/null | tr -d '[:space:]')"
        elif command -v wget >/dev/null 2>&1; then
            _ip="$(wget -q -T 4 -t 1 -O - "${_url}" 2>/dev/null | tr -d '[:space:]')"
        fi
        if [[ "${_ip}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] && ! ip_is_private "${_ip}"; then
            printf '%s' "${_ip}"
            return 0
        fi
    done
    return 1
}

# ---------------------------------------------------------------------------
# ssl_cert_covers <cert> <host> — does the certificate name this host?
# Browser rule: when a SAN extension is present the CN is ignored completely,
# and a certificate with no SAN is rejected outright. So the SAN is checked
# first and the CN only when there is no SAN at all.
# ---------------------------------------------------------------------------
ssl_cert_covers() {
    local _cert="${1:-}" _host="${2:-}" _text="" _san=""
    # Exit codes: 0 covered, 1 not covered, 2 impossible to tell (no openssl,
    # no file, unreadable certificate). Callers must not turn 2 into a warning.
    [[ -f "${_cert}" && -n "${_host}" ]] || return 2
    command -v openssl >/dev/null 2>&1 || return 2
    _text="$(openssl x509 -in "${_cert}" -noout -text 2>/dev/null)" || return 2
    [[ -n "${_text}" ]] || return 2
    if printf '%s\n' "${_text}" | grep -q 'X509v3 Subject Alternative Name'; then
        _san="$(printf '%s\n' "${_text}" | grep -A1 'X509v3 Subject Alternative Name' | tail -n 1)"
        printf '%s' "${_san}" | tr ',' '\n' \
            | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' \
                  -e 's/^DNS://' -e 's/^IP Address://' \
            | grep -qxF -- "${_host}"
        return $?
    fi
    printf '%s\n' "${_text}" | grep -qE "CN *= *${_host//./\\.}([[:space:]]|,|$)"
}

# read_one_key [timeout] — read a single key, preferring the terminal.
read_one_key() {
    local _t="${1:-60}" _k=""
    printf '\e[?1000l\e[?1006l' 2>/dev/null >/dev/tty
    if [[ -r /dev/tty ]]; then
        IFS= read -rsn1 -t "${_t}" _k </dev/tty || _k=""
    else
        IFS= read -rsn1 -t "${_t}" _k || _k=""
    fi
    printf '\e[?1000h\e[?1006h' 2>/dev/null >/dev/tty
    printf '%s' "${_k}"
}

# ---------------------------------------------------------------------------
# tui_confirm <prompt> — single-key Yes/No inside the TUI.
#
# Never use a bare `read -r -p` here: it fights the TUI for the terminal, the
# prompt is drawn behind the pane, and a stray mouse click can answer it.
# read_one_key() already suspends mouse reporting and reads from /dev/tty with
# a timeout, so Enter, Esc, any other key and the idle timeout all mean NO.
# Returns 0 for yes, 1 for no.
# ---------------------------------------------------------------------------
tui_confirm() {
    local _prompt="${1:-Continue?}" _k=""
    add_output_line ""
    add_output_line "${_prompt} [y/N]"
    show_pane "y) Yes   n) No"
    _k="$(read_one_key 120)"
    case "${_k}" in
        y|Y)
            add_output_line "[INPUT] Yes"
            return 0
            ;;
        *)
            add_output_line "[INPUT] No"
            return 1
            ;;
    esac
}

# ---------------------------------------------------------------------------
# _ssl_target_is_nginx — true when the operator chose the Nginx target.
# ---------------------------------------------------------------------------
_ssl_target_is_nginx() {
    [[ "${SSL_TARGET:-icewarp}" == "nginx" ]]
}

# ---------------------------------------------------------------------------
# _ssl_apply_to_nginx <cert> <key> — point the icewarp vhost at this
# certificate, test, and reload. The previous vhost is backed up and restored
# when `nginx -t` rejects the change.
# ---------------------------------------------------------------------------
_ssl_apply_to_nginx() {
    local _cert="$1" _key="$2"
    local _vhost="${NGINX_CONF_DIR:-/etc/nginx/conf.d}/icewarp.conf"
    local _bak="" _rc=0

    if [[ ! -f "${_vhost}" ]]; then
        add_output_line "[FAIL] ${_vhost} not found - run 'Configure Nginx' first."
        return 1
    fi
    if ! command -v nginx >/dev/null 2>&1; then
        add_output_line "[FAIL] nginx is not installed."
        return 1
    fi

    # A certificate is only as good as the name inside it. If the webmail host
    # has its own certificate, that one is served here no matter which type was
    # just generated: an IP certificate can never satisfy a browser that asked
    # for https://icemail3.designhost.ir, and on a cloud instance that IP is
    # private and unreachable from outside anyway.
    local _wm="" _wm_dir=""
    _wm="$(webmail_domain_get)"
    if [[ -n "${_wm}" ]]; then
        for _wm_dir in "$(ssl_store)/self-signed-${_wm}" "$(ssl_store)/${_wm}"; do
            [[ -f "${_wm_dir}/fullchain.pem" && -f "${_wm_dir}/privkey.pem" ]] || continue
            if [[ "${_cert}" != "${_wm_dir}/fullchain.pem" ]]; then
                add_output_line ""
                add_output_line "[WARN] A certificate for '${_wm}' exists - serving that one"
                add_output_line "[WARN] instead of ${_cert}"
                add_output_line "[INFO] Only a certificate that names '${_wm}' avoids a"
                add_output_line "[INFO] browser name-mismatch error."
                _cert="${_wm_dir}/fullchain.pem"
                _key="${_wm_dir}/privkey.pem"
            fi
            break
        done
    fi

    # Installing an IP certificate is legitimate (accessing the box by address),
    # but on a cloud instance that address is private, so say what will happen.
    local _cname=""
    _cname="$(basename "$(dirname "${_cert}")")"
    _cname="${_cname#self-signed-}"
    if [[ "${_cname}" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] && ip_is_private "${_cname}"; then
        add_output_line "[WARN] ${_cname} is a private address: a browser outside this"
        add_output_line "[WARN] network cannot reach it, and the certificate will never"
        add_output_line "[WARN] match a public hostname."
        add_output_line "[INFO] For public access use 'Manage SSL' -> '3) Custom Domain'."
    fi

    _bak="${_vhost}.bak.$(date +%Y%m%d-%H%M%S)"
    cp -a "${_vhost}" "${_bak}" 2>/dev/null || true

    # Replace the existing pairs, or insert them right after the 443 listener.
    if grep -qE '^[[:space:]]*ssl_certificate[[:space:]]' "${_vhost}"; then
        sed -i -E "s|^[[:space:]]*ssl_certificate[[:space:]]+[^;]*;|    ssl_certificate     ${_cert};|" "${_vhost}"
    else
        sed -i -E "/^[[:space:]]*listen[[:space:]]+443/a\\    ssl_certificate     ${_cert};" "${_vhost}"
    fi
    if grep -qE '^[[:space:]]*ssl_certificate_key[[:space:]]' "${_vhost}"; then
        sed -i -E "s|^[[:space:]]*ssl_certificate_key[[:space:]]+[^;]*;|    ssl_certificate_key ${_key};|" "${_vhost}"
    else
        sed -i -E "/^[[:space:]]*listen[[:space:]]+443/a\\    ssl_certificate_key ${_key};" "${_vhost}"
    fi

    add_output_line "[OK] ${_vhost} now uses:"
    add_output_line "       ssl_certificate     ${_cert}"
    add_output_line "       ssl_certificate_key ${_key}"

    show_pane "Testing Nginx config..."
    stream_cmd --keep 0 nginx -t
    _rc=$?
    if (( _rc != 0 )); then
        add_output_line "[FAIL] nginx -t rejected the new certificate."
        [[ -n "${_bak}" && -f "${_bak}" ]] && cp -a "${_bak}" "${_vhost}" 2>/dev/null \
            && add_output_line "[INFO] Restored the previous vhost from ${_bak}"
        return 1
    fi

    if command -v pgrep >/dev/null 2>&1 && pgrep -x nginx >/dev/null 2>&1; then
        stream_cmd --keep 0 nginx -s reload
    else
        stream_cmd --keep 0 nginx
    fi
    add_output_line "[OK] Nginx reloaded with the new certificate."
    return 0
}

# ---------------------------------------------------------------------------
# _ssl_finish <certdir> — common tail for every certificate type. Prints the
# outcome for the chosen target and installs into Nginx when requested.
# ---------------------------------------------------------------------------
_ssl_finish() {
    local _dir="$1"

    if _ssl_target_is_nginx; then
        add_output_line ""
        add_output_line "[INFO] Installing the certificate into Nginx..."
        if _ssl_apply_to_nginx "${_dir}/fullchain.pem" "${_dir}/privkey.pem"; then
            add_output_line "[OK] Certificate installed and Nginx reconfigured."
            show_pane "Certificate installed"
            return 0
        fi
        add_output_line "[FAIL] Nginx was not reconfigured - the files are still in ${_dir}"
        show_pane "Failed"
        return 1
    fi

    add_output_line "[OK] Certificate saved to ${_dir}"
    add_output_line "[INFO] You can manually install it in IceWarp."
    show_pane "Certificate saved"
    return 0
}

# ---------------------------------------------------------------------------
# ssl_letsencrypt — Let's Encrypt via DNS-01, then copy the issued .pem files
# into the agent store.
# ---------------------------------------------------------------------------
ssl_letsencrypt() {
    local domain="" _store="" _rc=0 _live=""

    if ! prompt_input "Domain for the certificate (e.g. mail.example.com), Esc cancels:" domain; then
        LOG_BUFFER=()
        add_output_line "[INFO] Cancelled."
        show_pane
        return 1
    fi
    domain="${domain// /}"
    if [[ -z "${domain}" ]]; then
        LOG_BUFFER=()
        add_output_line "[WARN] No domain entered - nothing to do."
        show_pane
        return 1
    fi
    if ! valid_domain "${domain}"; then
        LOG_BUFFER=()
        add_output_line "[FAIL] '${domain}' is not a valid domain name."
        show_pane "Failed"
        return 1
    fi

    LOG_BUFFER=()
    add_output_line "[INFO] Requesting a Let's Encrypt certificate for ${domain}"
    add_output_line "[INFO] Challenge type: DNS-01 (IceWarp serves its own HTTP)"
    show_pane "Checking certbot..."

    if ! command -v certbot >/dev/null 2>&1; then
        add_output_line "[INFO] certbot is not installed - installing it now..."
        stream_cmd --keep 0 dnf install -y certbot
        if ! command -v certbot >/dev/null 2>&1; then
            add_output_line "[FAIL] certbot is still unavailable - cannot continue."
            show_pane "Failed"
            return 1
        fi
        add_output_line "[OK] certbot installed."
        show_pane
    else
        add_output_line "[OK] certbot is already installed."
        show_pane
    fi

    add_output_line ""
    add_output_line "[WAIT] certbot will print a TXT record below."
    add_output_line "[WAIT] Please add the TXT record to your DNS, then press Enter to continue validation..."
    show_pane "Waiting for DNS..."

    # certbot prompts on the terminal, so this stream is interactive.
    stream_cmd --keep 1 certbot certonly --manual --preferred-challenges dns -d "${domain}" \
        --agree-tos --register-unsafely-without-email
    _rc=$?

    _live="/etc/letsencrypt/live/${domain}"
    _store="$(ssl_store)/${domain}"
    add_output_line ""
    if (( _rc == 0 )); then
        add_output_line "[OK] Certificate issued for ${domain}"
        if mkdir -p "${_store}" 2>/dev/null \
           && cp -a "${_live}/"*.pem "${_store}/" 2>/dev/null; then
            add_output_line "[OK] Certificates copied to ${_store}/"
        else
            add_output_line "[WARN] Could not copy the .pem files to ${_store}/"
            add_output_line "[INFO] They remain in ${_live}/"
        fi
    else
        add_output_line "[FAIL] certbot exited ${_rc} - no certificate was issued."
    fi

    add_output_line ""
    add_output_line "[INFO] Certificate files:"
    add_output_line "        ${_store}/fullchain.pem"
    add_output_line "        ${_store}/privkey.pem"
    add_output_line "        ${_store}/chain.pem"
    add_output_line "        ${_store}/cert.pem"
    if (( _rc != 0 )); then
        add_output_line ""
        show_pane "SSL failed"
        return "${_rc}"
    fi
    _ssl_finish "${_store}"
    return $?
}

# ---------------------------------------------------------------------------
# ssl_self_signed — 10-year self-signed certificate for the server IP.
# ---------------------------------------------------------------------------
ssl_self_signed() {
    local _detected="" _vpc="" _pub="" _cn="" _dir="" _rc=0 _san_str=""
    local -a _san=() _addext=()

    # The kernel knows which address the default route leaves from; `hostname -I`
    # only lists configured addresses, and on AWS/Azure/GCP the first of those is
    # the VPC interface (172.31.x.x) that no browser outside the subnet reaches.
    if command -v ip >/dev/null 2>&1; then
        _detected="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i=1;i<=NF;i++) if ($i=="src") {print $(i+1); exit}}')"
    fi
    [[ -z "${_detected}" ]] && _detected="$(hostname -I 2>/dev/null | awk '{print $1}')"
    [[ -z "${_detected}" ]] && _detected="127.0.0.1"

    LOG_BUFFER=()

    if ip_is_private "${_detected}"; then
        _vpc="${_detected}"
        add_output_line ""
        add_output_line "[WARN] ================================================================="
        add_output_line "[WARN] You are generating an SSL certificate for a Private IP (${_vpc})."
        add_output_line "[WARN] If this is a Cloud server (AWS/Azure), this will NOT work for"
        add_output_line "[WARN] public access: the certificate carries the private address while"
        add_output_line "[WARN] the browser asks for the public name or address."
        add_output_line "[WARN] Please use 'Custom Domain' instead:"
        add_output_line "[WARN]     Manage SSL -> 3) Self-Signed Certificate (Custom Domain)"
        add_output_line "[WARN] ================================================================="
        add_output_line ""

        # The address the provider NATs to is the only one worth certifying.
        _pub="$(public_ip_get)"
        if [[ -n "${_pub}" ]]; then
            _cn="${_pub}"
            add_output_line "[INFO] Public address detected: ${_pub}"
            add_output_line "[INFO] The certificate will name it, and keep ${_vpc} as a second SAN."
        else
            _cn="${_vpc}"
            add_output_line "[INFO] Could not detect a public address - using ${_vpc}."
            add_output_line "[INFO] This certificate is only valid inside the private network."
        fi
    else
        _cn="${_detected}"
    fi

    _dir="$(ssl_store)/self-signed-${_cn}"
    add_output_line "[INFO] Self-signed certificate for ${_cn}"
    add_output_line "[INFO] Target: ${_dir}"

    if ! mkdir -p "${_dir}" 2>/dev/null; then
        add_output_line "[FAIL] Cannot create ${_dir}"
        show_pane "Failed"
        return 1
    fi
    show_pane "Generating certificate..."

    # A certificate with a CN and no SAN is rejected by current browsers, and
    # with a SAN the CN is ignored entirely - so both addresses go in the SAN.
    _san=("IP:${_cn}")
    if [[ -n "${_vpc}" && "${_vpc}" != "${_cn}" ]]; then
        _san+=("IP:${_vpc}")
    fi
    _san_str="${_san[0]}"
    local _s=""
    for _s in "${_san[@]:1}"; do
        _san_str="${_san_str},${_s}"
    done
    if openssl req -help 2>&1 | grep -q -- '-addext'; then
        _addext=(-addext "subjectAltName=${_san_str}")
    fi

    stream_cmd --keep 0 openssl req -x509 -nodes -days 3650 -newkey rsa:2048 \
        -keyout "${_dir}/privkey.pem" -out "${_dir}/fullchain.pem" \
        -subj "/C=IR/ST=Tehran/L=Tehran/O=Pars Avan/CN=${_cn}" "${_addext[@]}"
    _rc=$?

    add_output_line ""
    if (( _rc == 0 )) && [[ -f "${_dir}/fullchain.pem" && -f "${_dir}/privkey.pem" ]]; then
        add_output_line "[OK] Self-signed certificate created."
        add_output_line "[INFO] Certificate files:"
        add_output_line "        ${_dir}/fullchain.pem"
        add_output_line "        ${_dir}/privkey.pem"
        add_output_line ""
        add_output_line "[INFO] CN=${_cn}, SAN=${_san_str}, valid 3650 days, RSA 2048."
        if [[ -n "${_vpc}" && "${_vpc}" == "${_cn}" ]]; then
            add_output_line "[WARN] This certificate cannot satisfy a browser on a public"
            add_output_line "[WARN] name. Generate one with option 3) Custom Domain."
        fi
        _ssl_finish "${_dir}"
        return $?
    fi
    add_output_line "[FAIL] openssl failed (exit ${_rc})."
    show_pane "Failed"
    return 1
}

# ---------------------------------------------------------------------------
# ssl_self_signed_domain — 10-year self-signed certificate for a CUSTOM DOMAIN.
# Needed when the domain cannot be validated for Let's Encrypt (no DNS control,
# no spare host to point at the server). Written to
# ${AGENT_DIR}/ssl/self-signed-<domain>/ and never installed into IceWarp.
# ---------------------------------------------------------------------------
ssl_self_signed_domain() {
    local domain="" _store="" _dir="" _rc=0
    local -a _san=()

    if ! prompt_input "Domain for the certificate (e.g. mail.example.com), Esc cancels:" domain; then
        LOG_BUFFER=()
        add_output_line "[INFO] Cancelled."
        show_pane
        return 1
    fi
    # Trim only leading/trailing whitespace: removing every space would silently
    # turn a typo like "mail.exa mple.com" into a different, valid domain.
    domain="${domain#"${domain%%[![:space:]]*}"}"
    domain="${domain%"${domain##*[![:space:]]}"}"
    domain="${domain%.}"          # tolerate a trailing root dot

    if [[ -z "${domain}" ]]; then
        LOG_BUFFER=()
        add_output_line "[WARN] No domain entered - nothing to do."
        show_pane
        return 1
    fi
    if [[ "${domain}" != *.* ]]; then
        LOG_BUFFER=()
        add_output_line "[FAIL] '${domain}' must be a full domain name (e.g. mail.example.com)."
        show_pane "Failed"
        return 1
    fi
    if ! valid_domain "${domain}"; then
        LOG_BUFFER=()
        add_output_line "[FAIL] '${domain}' is not a valid domain name."
        show_pane "Failed"
        return 1
    fi
    if ! command -v openssl >/dev/null 2>&1; then
        LOG_BUFFER=()
        add_output_line "[FAIL] openssl is not installed - cannot generate a certificate."
        show_pane "Failed"
        return 1
    fi

    _store="$(ssl_store)"                     # ${AGENT_DIR}/ssl
    _dir="${_store}/self-signed-${domain}"

    LOG_BUFFER=()
    add_output_line "[INFO] Self-signed certificate for ${domain}"
    add_output_line "[INFO] Target: ${_dir}"

    if ! mkdir -p "${_dir}" 2>/dev/null; then
        add_output_line "[FAIL] Cannot create ${_dir}"
        show_pane "Failed"
        return 1
    fi
    show_pane "Generating certificate..."

    # Modern clients ignore CN and validate subjectAltName only, so add a DNS
    # SAN when the local OpenSSL supports it (1.1.1+; older builds reject the
    # option outright and would make the whole command fail).
    if openssl req -help 2>&1 | grep -q -- '-addext'; then
        _san=(-addext "subjectAltName=DNS:${domain}")
    fi

    stream_cmd --keep 0 openssl req -x509 -nodes -days 3650 -newkey rsa:2048 \
        -keyout "${_dir}/privkey.pem" -out "${_dir}/fullchain.pem" \
        -subj "/C=IR/ST=Tehran/L=Tehran/O=Pars Avan/CN=${domain}" "${_san[@]}"
    _rc=$?

    add_output_line ""
    if (( _rc == 0 )) && [[ -f "${_dir}/fullchain.pem" && -f "${_dir}/privkey.pem" ]]; then
        add_output_line "[OK] Self-signed certificate created."
        add_output_line "[INFO] Certificate files:"
        add_output_line "        ${_dir}/fullchain.pem"
        add_output_line "        ${_dir}/privkey.pem"
        add_output_line ""
        add_output_line "[INFO] CN=${domain}, valid 3650 days, RSA 2048."
        _ssl_finish "${_dir}"
        return $?
    fi
    add_output_line "[FAIL] openssl failed (exit ${_rc})."
    show_pane "Failed"
    return 1
}

# ---------------------------------------------------------------------------
# action_ssl — two-stage flow:
#   1. pick the certificate type
#   2. pick the target (IceWarp files only, or install into Nginx)
# The target is exported through SSL_TARGET and consumed by _ssl_finish().
# ---------------------------------------------------------------------------
action_ssl() {
    local k="" kind=""

    # ---- stage 1: certificate type ----------------------------------------
    LOG_BUFFER=()
    add_output_line "[INFO] === SSL Management ==="
    add_output_line "1) Let's Encrypt (Domain)"
    add_output_line "2) Self-Signed Certificate (Server IP)"
    add_output_line "3) Self-Signed Certificate (Custom Domain)"
    add_output_line "4) Cancel"
    add_output_line "Select [1-4]:"
    show_pane "Select 1-4"

    k="$(read_one_key 60)"

    case "${k}" in
        1) kind="letsencrypt" ;;
        2) kind="ip" ;;
        3) kind="domain" ;;
        *)
            add_output_line ""
            add_output_line "[INFO] Cancelled - no certificate was generated."
            show_pane
            return 0
            ;;
    esac

    # ---- stage 2: where to install it -------------------------------------
    add_output_line ""
    add_output_line "Where do you want to install this certificate?"
    add_output_line "1) For IceWarp (Save to ${AGENT_DIR:-/root/agent}/ssl/ for manual installation)"
    add_output_line "2) For Nginx (Auto-install and configure Nginx)"
    add_output_line "3) Cancel"
    add_output_line "Select [1-3]:"
    show_pane "Select target 1-3"

    k="$(read_one_key 60)"

    case "${k}" in
        1) SSL_TARGET="icewarp" ;;
        2) SSL_TARGET="nginx" ;;
        *)
            add_output_line ""
            add_output_line "[INFO] Cancelled - no certificate was generated."
            show_pane
            return 0
            ;;
    esac

    add_output_line ""
    if _ssl_target_is_nginx; then
        add_output_line "[INFO] Target: Nginx (certificate will be installed and Nginx reloaded)"
    else
        add_output_line "[INFO] Target: IceWarp (files only, manual installation)"
    fi

    case "${kind}" in
        letsencrypt) ssl_letsencrypt; return $? ;;
        ip)          ssl_self_signed; return $? ;;
        domain)      ssl_self_signed_domain; return $? ;;
    esac
    return 0
}

# ---------------------------------------------------------------------------
# Check Firewall / Ports (report only - nothing is modified)
# ---------------------------------------------------------------------------
action_firewall() {
    # Ports IceWarp must be listening on.
    local -a required=("25:SMTP" "110:POP3" "143:IMAP" "465:SMTPS" "587:Submission" \
                       "993:IMAPS" "995:POP3S" "80:HTTP" "443:HTTPS")
    local entry port label probe="" open=0 closed=0 bad=0

    if command -v ss >/dev/null 2>&1; then
        probe="$(ss -tulpn 2>/dev/null)"
    fi
    if [[ -z "${probe}" ]] && command -v netstat >/dev/null 2>&1; then
        probe="$(netstat -tulpn 2>/dev/null)"
    fi

    LOG_BUFFER=()
    add_output_line "[INFO] IceWarp port checks:"
    add_output_line ""

    if [[ -z "${probe}" ]]; then
        add_output_line "[WARN] Could not read the listening ports (ss/netstat unavailable)."
        show_pane "Unknown"
        return 1
    fi

    for entry in "${required[@]}"; do
        port="${entry%%:*}"
        label="${entry#*:}"
        if port_is_listening "${port}" "${probe}"; then
            add_output_line "${A_GREEN}[OK] Port ${port} (${label}) is open${A_OFF}"
            open=$(( open + 1 ))
        else
            add_output_line "${A_RED}[FAIL] Port ${port} (${label}) is closed or blocked${A_OFF}"
            closed=$(( closed + 1 ))
            bad=$(( bad + 1 ))
        fi
    done

    add_output_line ""
    # 9001 is the legacy direct-control port: it must NOT be reachable.
    if port_is_listening 9001 "${probe}"; then
        add_output_line "${A_RED}[FAIL] Port 9001 is OPEN (Security Risk)${A_OFF}"
        bad=$(( bad + 1 ))
    else
        add_output_line "${A_GREEN}[OK] Port 9001 is correctly closed${A_OFF}"
    fi

    add_output_line ""
    add_output_line "[INFO] Open: ${open}   Closed: ${closed}   (report only, nothing changed)"
    if command -v firewall-cmd >/dev/null 2>&1; then
        local _fws=""
        _fws="$(firewall-cmd --state 2>/dev/null || true)"
        add_output_line "[INFO] firewalld: ${_fws:-not running}"
    fi
    if (( bad == 0 )); then
        show_pane "All ports correct"
        return 0
    fi
    show_pane "${bad} port issue(s)"
    return 1
}

# ---------------------------------------------------------------------------
# Manage IceWarp Services
# ---------------------------------------------------------------------------
action_services() {
    local k=""

    LOG_BUFFER=()
    add_output_line "[INFO] Manage IceWarp services:"
    add_output_line ""
    add_output_line "1) Restart IceWarp"
    add_output_line "2) Stop IceWarp"
    add_output_line "3) Start IceWarp"
    add_output_line "4) Cancel"
    add_output_line ""
    add_output_line "Press 1-4 (Esc cancels)."
    show_pane "Choose 1-4"

    printf '\e[?1000l\e[?1006l' 2>/dev/null >/dev/tty
    if [[ -r /dev/tty ]]; then
        IFS= read -rsn1 -t 60 k </dev/tty || k=""
    else
        IFS= read -rsn1 -t 60 k || k=""
    fi
    printf '\e[?1000h\e[?1006h' 2>/dev/null >/dev/tty

    case "${k}" in
        1) icewarp_svc restart ;;
        2) icewarp_svc stop ;;
        3) icewarp_svc start ;;
        *)
            # Keep the menu on screen and just note the cancellation.
            add_output_line ""
            add_output_line "[INFO] Cancelled - no service action taken."
            show_pane
            return 0
            ;;
    esac
}

# ---------------------------------------------------------------------------
# Backup / Restore (backup only for now)
# ---------------------------------------------------------------------------
action_backup() {
    local _root="${IW_ROOT:-/opt/icewarp}"
    local _dir="${AGENT_DIR}/backups"
    local _stamp="" _out=""

    LOG_BUFFER=()
    if [[ ! -d "${_root}" ]]; then
        add_output_line "[FAIL] ${_root} does not exist - is IceWarp installed?"
        show_pane "Failed"
        return 1
    fi

    if ! mkdir -p "${_dir}" 2>/dev/null; then
        add_output_line "[FAIL] Cannot create ${_dir}"
        show_pane "Failed"
        return 1
    fi

    _stamp="$(date +%Y%m%d-%H%M)"
    _out="${_dir}/icewarp_backup_${_stamp}.tar.gz"

    add_output_line "[INFO] Backing up ${_root}"
    add_output_line "[INFO] Target: ${_out}"
    add_output_line "[INFO] Excluding ${_root}/logs and ${_root}/tmp"
    show_pane "Backing up..."

    stream_cmd --keep 0 tar -czf "${_out}" --exclude="${_root}/logs" --exclude="${_root}/tmp" "${_root}"
    local _rc=$?

    add_output_line ""
    if (( _rc == 0 )) && [[ -f "${_out}" ]]; then
        local _size=""
        _size="$(du -h "${_out}" 2>/dev/null | awk '{print $1}')"
        add_output_line "[OK] Backup created: ${_out} (${_size:-size unknown})"
        add_output_line "[INFO] Backup module complete. To restore, contact support."
        show_pane "Backup complete"
        return 0
    fi
    add_output_line "[FAIL] Backup failed (tar exit ${_rc})."
    show_pane "Failed"
    return 1
}

# ---------------------------------------------------------------------------
# Disable Anti-Spam Live / Remove Cyren  (menu item 17: antispam_cyren)
#
# IceWarp facts this step relies on (checklist, tool.help history and IceWarp
# documentation - verified, not guessed):
#   * Anti-Spam Live is the boolean system property C_AS_Live_Enable (alias of
#     the older C_AS_CommTouch in tool.help). 0 disables it and is the value
#     config/recommended.conf uses; the checklist collector reads the same key.
#     Other Anti-Spam settings are never touched.
#   * Cyren's processes are ctasd (anti-spam) and ctipd (IP reputation); Epos
#     keeps their binaries in /opt/icewarp/cyren and the spam databases
#     separately in /opt/icewarp/spam, which this step leaves alone.
#   * Sophos Antivirus is a different engine/service (savdid,
#     icewarp-sophos.service) and is never matched, stopped or removed.
#   * icewarpd.sh documents no Cyren service name, so this step never runs
#     "icewarpd.sh --stop": stopping the whole server would interrupt mail and
#     every other service. Only Cyren processes are signalled, and only systemd
#     units whose own name is specifically Cyren's are disabled.
#
# Nothing is deleted until every earlier step has succeeded and the
# post-conditions have been verified. If the property cannot be identified or
# changed, or any stop/verification fails, the directory is left intact.
# ---------------------------------------------------------------------------

# _cyren_as_live_state <value> - off / on / unknown. Only the values
# IceWarp's boolean properties are known to take are accepted; anything else is
# UNKNOWN and the caller refuses to continue rather than guess.
_cyren_as_live_state() {
    local _v="${1:-}"
    _v="${_v//[[:space:]]/}"
    _v="${_v,,}"
    case "${_v}" in
        0|false|off|no)   printf 'off' ;;
        1|true|on|yes)    printf 'on' ;;
        *)                printf 'unknown' ;;
    esac
}

# _cyren_is_ours <comm> <exe> <cyren-dir> - is this a Cyren process?
# The process names verified in IceWarp's logs and documentation are ctasd and
# ctipd; Epos keeps their executables under the Cyren directory, so an
# executable inside that directory also matches. Sophos's savdid and every
# other process fall through to "no".
_cyren_is_ours() {
    local _comm="${1:-}" _exe="${2:-}" _dir="${3:-}" _prefix=""
    [[ -n "${_dir}" ]] || return 1
    if [[ -n "${_exe}" ]]; then
        _prefix="${_dir%/}/"
        [[ "${_exe}" == "${_prefix}"* ]] && return 0
    fi
    case "${_comm}" in
        ctasd|ctipd) return 0 ;;
    esac
    return 1
}

# _cyren_unit_is_ours <unit> - only a systemd service unit whose name has a
# Cyren token (ctasd, ctipd or cyren). This excludes icewarp.service,
# icewarpd.service and icewarp-sophos.service by construction.
_cyren_unit_is_ours() {
    local _u="${1:-}" _base="" _tok="" _ifs_save=""
    _u="${_u,,}"
    [[ "${_u}" == *.service ]] || return 1
    _base="${_u%.service}"
    _ifs_save="$IFS"
    local IFS='-_.@'
    for _tok in ${_base}; do
        case "${_tok}" in
            ctasd|ctipd|cyren) IFS="${_ifs_save}"; return 0 ;;
        esac
    done
    IFS="${_ifs_save}"
    return 1
}

# _cyren_units - list (one per line, unique) systemd service units that belong
# specifically to Cyren. Empty when systemctl is absent or no such unit exists.
# Reads both unit files and loaded units so an inactive enabled unit is found.
_cyren_units() {
    command -v systemctl >/dev/null 2>&1 || return 0
    {
        systemctl list-unit-files --type=service --no-legend --no-pager 2>/dev/null
        systemctl list-units --type=service --all --no-legend --no-pager 2>/dev/null
    } | awk '{
        for (i = 1; i <= NF; i++)
            if ($i ~ /\.service$/) { print $i; break }
    }' | while IFS= read -r _u; do
        [[ -n "${_u}" ]] || continue
        _cyren_unit_is_ours "${_u}" && printf '%s\n' "${_u}"
    done | sort -u
    return 0
}

# _cyren_unit_inactive_disabled <unit> - not active and not in an enabled state.
# "static"/"indirect" are not enablement symlinks; the states listed below are
# how systemd starts a unit automatically. A state that cannot be read is not
# proof of anything and therefore fails closed.
_cyren_unit_inactive_disabled() {
    local _u="${1:-}" _st="" _act=""
    command -v systemctl >/dev/null 2>&1 || return 1
    _act="$(systemctl is-active "${_u}" 2>/dev/null | head -n 1 | tr -d '[:space:]')"
    case "${_act}" in
        active|activating|reloading|deactivating|refreshing) return 1 ;;
        inactive|failed|dead|unknown) ;;
        *) return 1 ;;
    esac
    _st="$(systemctl is-enabled "${_u}" 2>/dev/null | head -n 1 | tr -d '[:space:]')"
    case "${_st}" in
        enabled|enabled-runtime|linked|linked-runtime|alias) return 1 ;;
    esac
    return 0
}

# _cyren_disable_unit <unit> - disable and stop one Cyren systemd unit and
# verify both. A failure is fatal to the whole step.
_cyren_disable_unit() {
    local _u="${1:-}" _out="" _rc=0
    if ! command -v systemctl >/dev/null 2>&1; then
        add_output_line "[FAIL] Cannot disable ${_u}: systemctl is not available."
        return 1
    fi
    _out="$(systemctl disable --now "${_u}" 2>&1)" || _rc=$?
    if (( _rc != 0 )); then
        add_output_line "[FAIL] Could not disable and stop systemd unit ${_u} (rc=${_rc})."
        [[ -n "${_out}" ]] && add_output_line "[INFO] ${_out}"
        return 1
    fi
    if ! _cyren_unit_inactive_disabled "${_u}"; then
        add_output_line "[FAIL] Systemd unit ${_u} is still active or enabled after disable --now."
        return 1
    fi
    add_output_line "[OK] Disabled and stopped systemd unit ${_u}."
    return 0
}

# _cyren_scan_rows [proc-root] - print "<pid>\t<comm>\t<exe>" for every live
# process under the proc root (default /proc; zombies and dead tasks skipped).
# Exe is the <pid>/exe link. The root is an ARGUMENT (test seam), never an
# environment variable, and tests also override this function so no test reads
# or signals host processes.
_cyren_scan_rows() {
    local _proc="${1:-/proc}" _p="" _pid="" _comm="" _stat="" _state="" _exe=""
    [[ -d "${_proc}" ]] || return 0
    for _p in "${_proc}"/[0-9]*; do
        [[ -d "${_p}" ]] || continue
        _pid="${_p##*/}"
        # 2>/dev/null comes FIRST: a process can exit between the glob and the
        # read, and a failed redirection is reported before a later
        # redirection (2>/dev/null < file) could suppress it.
        IFS= read -r _comm 2>/dev/null < "${_p}/comm" || continue
        IFS= read -r _stat 2>/dev/null < "${_p}/stat" || continue
        _state="${_stat##*) }"
        _state="${_state%% *}"
        case "${_state}" in
            Z|X|x) continue ;;
        esac
        _exe="$(readlink "${_p}/exe" 2>/dev/null || true)"
        printf '%s\t%s\t%s\n' "${_pid}" "${_comm}" "${_exe}"
    done
    return 0
}

# _cyren_live_rows <cyren-dir> - the rows above that really are Cyren.
_cyren_live_rows() {
    local _dir="${1:-}" _pid="" _comm="" _exe=""
    while IFS=$'\t' read -r _pid _comm _exe; do
        [[ -n "${_pid}" ]] || continue
        _cyren_is_ours "${_comm}" "${_exe}" "${_dir}" && \
            printf '%s\t%s\t%s\n' "${_pid}" "${_comm}" "${_exe}"
    done < <(_cyren_scan_rows)
    return 0
}

# _cyren_signal <pid> <TERM|KILL> - signal one identified Cyren process.
_cyren_signal() {
    local _pid="${1:-}" _sig="${2:-}"
    case "${_pid}" in
        ''|*[!0-9]*) return 1 ;;
    esac
    (( _pid > 1 )) || return 1
    kill -s "${_sig}" "${_pid}" 2>/dev/null
}

# _cyren_wait_tick - one short wait step (overridden to a no-op in tests).
_cyren_wait_tick() { sleep 0.2; }

# _cyren_stop_processes <cyren-dir> - TERM every Cyren process, wait for exit,
# KILL any that remain, then wait for a short settle window to catch a respawn.
# Returns 1 if any Cyren process is still running or comes back.
_cyren_stop_processes() {
    local _dir="${1:-}" _rows="" _pid="" _comm="" _exe="" _i=0
    _rows="$(_cyren_live_rows "${_dir}")"
    if [[ -z "${_rows}" ]]; then
        add_output_line "[OK] No Cyren processes are running."
        return 0
    fi

    add_output_line "[INFO] Stopping Cyren processes (ctasd, ctipd):"
    while IFS=$'\t' read -r _pid _comm _exe; do
        [[ -n "${_pid}" ]] || continue
        add_output_line "[INFO]   SIGTERM ${_comm:-process} (pid ${_pid})"
        _cyren_signal "${_pid}" TERM 2>/dev/null || true
    done <<< "${_rows}"
    for _i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25; do
        _cyren_wait_tick
        [[ -z "$(_cyren_live_rows "${_dir}")" ]] && break
    done

    _rows="$(_cyren_live_rows "${_dir}")"
    if [[ -n "${_rows}" ]]; then
        add_output_line "[WARN] Some Cyren processes ignored SIGTERM - sending SIGKILL."
        while IFS=$'\t' read -r _pid _comm _exe; do
            [[ -n "${_pid}" ]] || continue
            add_output_line "[INFO]   SIGKILL ${_comm:-process} (pid ${_pid})"
            _cyren_signal "${_pid}" KILL 2>/dev/null || true
        done <<< "${_rows}"
        for _i in 1 2 3 4 5 6 7 8 9 10; do
            _cyren_wait_tick
            [[ -z "$(_cyren_live_rows "${_dir}")" ]] && break
        done
    fi

    _rows="$(_cyren_live_rows "${_dir}")"
    if [[ -n "${_rows}" ]]; then
        add_output_line "[FAIL] Cyren processes are still running after SIGKILL:"
        while IFS=$'\t' read -r _pid _comm _exe; do
            [[ -n "${_pid}" ]] || continue
            add_output_line "[FAIL]   ${_comm:-process} (pid ${_pid})"
        done <<< "${_rows}"
        return 1
    fi

    # A respawn here means IceWarp's automatic startup is still active.
    for _i in 1 2 3 4 5 6 7 8 9 10; do
        _cyren_wait_tick
        _rows="$(_cyren_live_rows "${_dir}")"
        [[ -n "${_rows}" ]] && break
    done
    if [[ -n "${_rows}" ]]; then
        add_output_line "[FAIL] A Cyren process started again after being stopped:"
        while IFS=$'\t' read -r _pid _comm _exe; do
            [[ -n "${_pid}" ]] || continue
            add_output_line "[FAIL]   ${_comm:-process} (pid ${_pid})"
        done <<< "${_rows}"
        return 1
    fi
    add_output_line "[OK] Cyren processes were stopped and stayed stopped."
    return 0
}

# _cyren_dir_dependents <cyren-dir> - live processes whose executable, working
# directory or memory map is inside the Cyren directory. Any output blocks
# deletion: a service still depends on files that would be removed.
_cyren_dir_dependents() {
    local _dir="${1%/}" _p="" _pid="" _t="" _link=""
    [[ -n "${_dir}" && -d /proc ]] || return 0
    for _p in /proc/[0-9]*; do
        [[ -d "${_p}" ]] || continue
        _pid="${_p##*/}"
        for _t in exe cwd; do
            _link="$(readlink "${_p}/${_t}" 2>/dev/null || true)"
            case "${_link}" in
                "${_dir}"|"${_dir}"/*) printf 'pid %s %s -> %s\n' "${_pid}" "${_t}" "${_link}" ;;
            esac
        done
    done
    grep -laF -e "${_dir}/" /proc/[0-9]*/maps 2>/dev/null | while IFS= read -r _p; do
        _pid="${_p#/proc/}"
        _pid="${_pid%%/*}"
        printf 'pid %s maps %s\n' "${_pid}" "${_dir}"
    done
    return 0
}

# _cyren_is_mountpoint <path> - true when the directory is a mount point.
_cyren_is_mountpoint() {
    local _d="${1:-}" _dev="" _pdev=""
    [[ -n "${_d}" ]] || return 1
    if command -v mountpoint >/dev/null 2>&1 && mountpoint -q "${_d}" 2>/dev/null; then
        return 0
    fi
    _dev="$(stat -c '%d' "${_d}" 2>/dev/null || true)"
    _pdev="$(stat -c '%d' "$(dirname "${_d}")" 2>/dev/null || true)"
    [[ -n "${_dev}" && -n "${_pdev}" && "${_dev}" != "${_pdev}" ]]
}

# action_disable_antispam_live - menu item 17. Disable IceWarp Anti-Spam Live,
# stop Cyren, disable its automatic startup, then remove <IW_ROOT>/cyren.
# rc 0 = done or already absent, 2 = cancelled, 1 = failed (directory intact
# unless a post-removal verification fails; any such failure is reported).
action_disable_antispam_live() {
    local _root="${IW_ROOT:-/opt/icewarp}"
    local _cyren="" _tool="" _key="" _val="" _state="" _out="" _rc=0
    local _u="" _line=""
    local -a _units=()

    LOG_BUFFER=()
    add_output_line "[INFO] === Disable Anti-Spam Live and Remove Cyren ==="
    if [[ -z "${_root}" || "${_root}" == "/" ]]; then
        add_output_line "[FAIL] Refusing unsafe IceWarp root '${_root}'."
        show_pane "Failed"
        return 1
    fi
    _root="${_root%/}"
    _cyren="${_root}/cyren"
    add_output_line "[INFO] Cyren directory: ${_cyren}"

    if [[ ! -e "${_cyren}" && ! -L "${_cyren}" ]]; then
        add_output_line "[OK] Cyren is already absent (${_cyren} does not exist) - nothing to do."
        show_pane "Already absent"
        return 0
    fi
    if [[ -L "${_cyren}" ]]; then
        add_output_line "[FAIL] ${_cyren} is a symlink - refusing to remove it."
        show_pane "Failed"
        return 1
    fi
    if [[ ! -d "${_cyren}" ]]; then
        add_output_line "[FAIL] ${_cyren} exists but is not a directory - refusing to touch it."
        show_pane "Failed"
        return 1
    fi

    add_output_line "[INFO] Anti-Spam Live will be disabled (C_AS_Live_Enable=0)."
    add_output_line "[INFO] Only Cyren processes (ctasd, ctipd) are stopped; the"
    add_output_line "[INFO] Anti-Spam rules and Sophos Antivirus are not changed."
    add_output_line "[WARN] ${_cyren} will be PERMANENTLY removed after the stop succeeds."
    show_pane "Confirm"
    if ! tui_confirm "Disable Anti-Spam Live and remove ${_cyren}?"; then
        add_output_line "[INFO] Cancelled - no setting, service or file was changed."
        show_pane "Cancelled"
        return 2
    fi

    # ---- 1. locate tool.sh and identify the Anti-Spam Live property --------
    if ! _tool="$(icewarp_tool)"; then
        add_output_line "[FAIL] tool.sh not found under ${_root} or on PATH."
        add_output_line "[FAIL] Anti-Spam Live was not changed; ${_cyren} was NOT removed."
        show_pane "Failed"
        return 1
    fi
    add_output_line "[INFO] IceWarp tool: ${_tool}"

    _val=""
    if _val="$(_iw_get_raw "${_tool}" "C_AS_Live_Enable")"; then
        _key="C_AS_Live_Enable"
    elif _val="$(_iw_get_raw "${_tool}" "C_AS_CommTouch")"; then
        _key="C_AS_CommTouch"
        add_output_line "[INFO] C_AS_Live_Enable is not exposed by this build;"
        add_output_line "[INFO] using its documented alias C_AS_CommTouch."
    else
        add_output_line "[FAIL] Could not read Anti-Spam Live (C_AS_Live_Enable) through tool.sh."
        add_output_line "[FAIL] Nothing further was changed; ${_cyren} was NOT removed."
        show_pane "Failed"
        return 1
    fi
    _state="$(_cyren_as_live_state "${_val}")"
    if [[ "${_state}" == "unknown" ]]; then
        add_output_line "[FAIL] ${_key} returned an unrecognised value: '${_val}'"
        add_output_line "[FAIL] Refusing to guess; ${_cyren} was NOT removed."
        show_pane "Failed"
        return 1
    fi
    add_output_line "[INFO] ${_key} = ${_val} (${_state})"

    if [[ "${_state}" == "on" ]]; then
        add_output_line "[INFO] Disabling Anti-Spam Live: ${_key} = 0"
        _rc=0
        _out="$(iw_run_tool "${_tool}" set system "${_key}" "0")" || _rc=$?
        if (( _rc != 0 )) || printf '%s\n' "${_out}" | grep -qiE 'not found|save problem|failed|error'; then
            add_output_line "[FAIL] tool.sh could not set ${_key} = 0."
            [[ -n "${_out}" ]] && add_output_line "[INFO] ${_out}"
            add_output_line "[FAIL] Anti-Spam Live was not disabled; ${_cyren} was NOT removed."
            show_pane "Failed"
            return 1
        fi
        _val="$(_iw_get_raw "${_tool}" "${_key}")" || _val="__READ_FAILED__"
        if [[ "$(_cyren_as_live_state "${_val}")" != "off" ]]; then
            add_output_line "[FAIL] ${_key} did not read back disabled (read '${_val}')."
            add_output_line "[FAIL] ${_cyren} was NOT removed."
            show_pane "Failed"
            return 1
        fi
        add_output_line "[OK] Anti-Spam Live disabled and verified (${_key} = ${_val})."
    else
        add_output_line "[OK] Anti-Spam Live is already disabled (${_key} = ${_val}) - not modified."
    fi

    # ---- 2. disable and stop every Cyren-specific systemd unit -------------
    while IFS= read -r _u; do
        [[ -n "${_u}" ]] && _units+=("${_u}")
    done < <(_cyren_units)
    if (( ${#_units[@]} == 0 )); then
        add_output_line "[INFO] No Cyren systemd units were found."
    else
        for _u in "${_units[@]}"; do
            if ! _cyren_disable_unit "${_u}"; then
                add_output_line "[FAIL] Stopping/disabling ${_u} failed; ${_cyren} was NOT removed."
                show_pane "Failed"
                return 1
            fi
        done
    fi

    # ---- 3. stop every Cyren process and prove it stayed stopped ------------
    if ! _cyren_stop_processes "${_cyren}"; then
        add_output_line "[FAIL] Cyren processes could not be stopped; ${_cyren} was NOT removed."
        show_pane "Failed"
        return 1
    fi

    # ---- 4. verify the preconditions again immediately before deletion -----
    _val="$(_iw_get_raw "${_tool}" "${_key}")" || _val="__READ_FAILED__"
    if [[ "$(_cyren_as_live_state "${_val}")" != "off" ]]; then
        add_output_line "[FAIL] ${_key} is not disabled ('${_val}') - ${_cyren} was NOT removed."
        show_pane "Failed"
        return 1
    fi
    for _u in "${_units[@]}"; do
        if ! _cyren_unit_inactive_disabled "${_u}"; then
            add_output_line "[FAIL] ${_u} is active or enabled again - ${_cyren} was NOT removed."
            show_pane "Failed"
            return 1
        fi
    done
    if [[ -n "$(_cyren_live_rows "${_cyren}")" ]]; then
        add_output_line "[FAIL] A Cyren process is running again - ${_cyren} was NOT removed."
        show_pane "Failed"
        return 1
    fi
    _out="$(_cyren_dir_dependents "${_cyren}")"
    if [[ -n "${_out}" ]]; then
        add_output_line "[FAIL] ${_cyren} is still referenced by a running process:"
        while IFS= read -r _line; do
            [[ -n "${_line}" ]] && add_output_line "       ${_line}"
        done <<< "${_out}"
        add_output_line "[FAIL] The directory was NOT removed."
        show_pane "Failed"
        return 1
    fi
    if _cyren_is_mountpoint "${_cyren}"; then
        add_output_line "[FAIL] ${_cyren} is a mount point - refusing to delete it."
        show_pane "Failed"
        return 1
    fi

    # ---- 5. remove the directory only now -----------------------------------
    add_output_line "[INFO] Removing ${_cyren} ..."
    if ! rm -rf -- "${_cyren}" 2>/dev/null; then
        add_output_line "[FAIL] Could not remove ${_cyren} (rm -rf failed)."
        show_pane "Failed"
        return 1
    fi
    if [[ -e "${_cyren}" || -L "${_cyren}" ]]; then
        add_output_line "[FAIL] ${_cyren} still exists after removal."
        show_pane "Failed"
        return 1
    fi

    # ---- 6. post-operation verification --------------------------------------
    _val="$(_iw_get_raw "${_tool}" "${_key}")" || _val="__READ_FAILED__"
    if [[ "$(_cyren_as_live_state "${_val}")" != "off" ]]; then
        add_output_line "[FAIL] Post-check: ${_key} is not disabled (read '${_val}')."
        show_pane "Failed"
        return 1
    fi
    add_output_line "[OK] Verified Anti-Spam Live is disabled (${_key} = ${_val})."

    for _u in "${_units[@]}"; do
        if ! _cyren_unit_inactive_disabled "${_u}"; then
            add_output_line "[FAIL] Post-check: ${_u} is active or enabled again."
            show_pane "Failed"
            return 1
        fi
    done
    if (( ${#_units[@]} > 0 )); then
        add_output_line "[OK] Verified Cyren systemd units are stopped and disabled: ${_units[*]}"
    fi

    if [[ -n "$(_cyren_live_rows "${_cyren}")" ]]; then
        add_output_line "[FAIL] Post-check: Cyren processes are running again."
        show_pane "Failed"
        return 1
    fi
    add_output_line "[OK] Verified no Cyren process (ctasd/ctipd) is running."

    if [[ -e "${_cyren}" || -L "${_cyren}" ]]; then
        add_output_line "[FAIL] Post-check: ${_cyren} still exists."
        show_pane "Failed"
        return 1
    fi
    add_output_line "[OK] Verified ${_cyren} no longer exists."

    add_output_line "[OK] Anti-Spam Live disabled and ${_cyren} removed."
    show_pane "Cyren removed"
    return 0
}

# ------------------------------------------------------------
# IceWarp administrator account management (menu item 18)
#
# Account model (verified on IceWarp 14.3.0.16, Rocky 9.9, and in the
# installed manual / API help):
#   u_admin=1        Administrator permissions (system admin class)
#   u_domainadmin=1  Domain administrator permissions (NOT system admin)
#   u_webadmin=1     Web administrator permission (NOT full system admin)
#   adminperm.dat    in <u_fullmailboxpath> can restrict even u_admin=1
#                    accounts (manual: "Domain Admin Rights - adminperm.dat").
#   a_admintype      is exposed by the API help, but returns empty on this
#                    build for every account; it is never used as a decision.
# The live primary-domain account admin@designhost.ir has u_admin=1,
# u_domainadmin=0, u_webadmin=0, u_accountdisabled=0, no adminperm.dat, and
# is d_adminemail of its domain.
#
# Password verification limitation:
#   tool.sh has no safe authentication-check command (only check ... passpolicy).
#   AuthenticateUser exists only in the COM/PHP/XML-RPC API, not tool.sh.
#   Therefore password changes report only that tool.sh accepted the update
#   and flags remained unchanged; login is NOT independently verified.
#
# Supported write mechanism (manual, "IceWarp Server Databases"):
#   tool create account <email> u_name <name> u_password <pw> u_admin 1
#   tool set    account <email> u_password <pw>
#   tool file batch  (commands read from stdin)
# Passwords are sent ONLY through the batch stdin pipe. They are never put on
# argv, in the environment, in a file, in the pane, in the debug trace or in
# the log. Double quotes, backslashes and control characters are refused
# because the batch command language has no verified escaping for them.
# Only u_password (or, for creation, u_admin=1) is written; no other admin's
# flags or account are touched, and no account is deleted or disabled.
# ------------------------------------------------------------

_admin_is_root() {
    local _uid="${EUID:-}"
    if [[ -z "${_uid}" ]]; then
        _uid="$(id -u 2>/dev/null || true)"
    fi
    [[ "${_uid}" == "0" ]]
}

_admin_kind_from_flags() {
    local _ua="${1:-}" _da="${2:-}" _wa="${3:-0}" _rest="${4:-0}"
    [[ "${_ua}" =~ ^[01]$ && "${_da}" =~ ^[01]$ && "${_wa}" =~ ^[01]$ ]] || {
        printf 'unknown'
        return 0
    }
    case "${_rest}" in
        0|1|2|unknown) ;;
        *) printf 'unknown'; return 0 ;;
    esac
    if [[ "${_ua}" == "1" && "${_da}" == "1" ]]; then printf 'both'; return 0; fi
    if [[ "${_ua}" == "1" && "${_wa}" == "1" ]]; then printf 'server_web'; return 0; fi
    if [[ "${_ua}" == "1" && "${_rest}" == "1" ]]; then printf 'server_restricted'; return 0; fi
    if [[ "${_ua}" == "1" && ( "${_rest}" == "2" || "${_rest}" == "unknown" ) ]]; then printf 'server_unknown'; return 0; fi
    if [[ "${_ua}" == "1" ]]; then printf 'server'; return 0; fi
    if [[ "${_da}" == "1" ]]; then printf 'domain'; return 0; fi
    if [[ "${_wa}" == "1" ]]; then printf 'web'; return 0; fi
    printf 'user'
}

_admin_kind_label() {
    case "${1:-unknown}" in
        server)            printf 'System administrator (unrestricted)' ;;
        server_restricted) printf 'System administrator (restricted by adminperm.dat)' ;;
        server_unknown)    printf 'System administrator (permission state unknown - adminperm.dat not verified)' ;;
        server_web)        printf 'System and web administrator' ;;
        both)              printf 'System and domain administrator' ;;
        domain)            printf 'Domain administrator' ;;
        web)               printf 'Web administrator' ;;
        user)              printf 'Plain user' ;;
        *)                 printf 'Unknown administrator type' ;;
    esac
}

_admin_account_valid() {
    local _e="${1:-}" _local="" _domain=""
    [[ -n "${_e}" && ${#_e} -le 254 ]] || return 1
    [[ "${_e}" == *" "* || "${_e}" == *$'\t'* || "${_e}" == *$'\n'* ]] && return 1
    [[ "${_e}" == *@*@* ]] && return 1
    [[ "${_e}" =~ ^([A-Za-z0-9._%+-]+)@([A-Za-z0-9.-]+)$ ]] || return 1
    _local="${_e%%@*}"
    _domain="${_e#*@}"
    [[ -n "${_local}" && -n "${_domain}" ]] || return 1
    [[ "${_local}" != .* && "${_local}" != *. ]] || return 1
    [[ "${_domain}" == *.* ]] || return 1
    [[ "${_domain}" =~ ^([A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$ ]] || return 1
    return 0
}

# _admin_password_safe <password> - only characters the batch language can
# carry without an escaping rule we have verified. Refuse, don't guess.
_admin_password_safe() {
    local _pw="${1:-}" _i=0 _ch=""
    [[ -n "${_pw}" ]] || return 1
    if printf '%s' "${_pw}" | grep -qF '"'; then return 1; fi
    if printf '%s' "${_pw}" | grep -qF '\'; then return 1; fi
    for (( _i = 0; _i < ${#_pw}; _i++ )); do
        _ch="${_pw:_i:1}"
        [[ "${_ch}" == [[:print:]] ]] || return 1
    done
    return 0
}

# _admin_password_validate <password> <email> <enable|min|digits|nonalphanum|useralias|alpha|upper>
# Pure policy check; sets ADMIN_PW_REASON (never the password). Returns 0/1.
_admin_password_validate() {
    local _pw="${1:-}" _email="${2:-}" _policy="${3:-}"
    local _enable="" _min="" _digits="" _nonal="" _useralias="" _alpha="" _upper=""
    local _v="" _i=0 _ch="" _nd=0 _nn=0 _na=0 _nu=0 _len=0 _low="" _local=""
    ADMIN_PW_REASON=""
    [[ -n "${_pw}" ]] || { ADMIN_PW_REASON="Password is empty."; return 1; }
    IFS='|' read -r _enable _min _digits _nonal _useralias _alpha _upper <<< "${_policy}"
    case "${_enable}" in 0|1) ;; *) ADMIN_PW_REASON="Unrecognised password policy."; return 1 ;; esac
    [[ "${_enable}" == "1" ]] || return 0
    for _v in "${_min}" "${_digits}" "${_nonal}" "${_alpha}" "${_upper}"; do
        [[ "${_v}" =~ ^[0-9]+$ ]] || { ADMIN_PW_REASON="Unrecognised password policy."; return 1; }
    done
    case "${_useralias}" in 0|1) ;; *) ADMIN_PW_REASON="Unrecognised password policy."; return 1 ;; esac
    _len=${#_pw}
    for (( _i = 0; _i < _len; _i++ )); do
        _ch="${_pw:_i:1}"
        if [[ "${_ch}" == [A-Za-z0-9] ]]; then
            if [[ "${_ch}" == [A-Za-z] ]]; then
                _na=$(( _na + 1 ))
                [[ "${_ch}" == [A-Z] ]] && _nu=$(( _nu + 1 ))
            fi
            [[ "${_ch}" == [0-9] ]] && _nd=$(( _nd + 1 ))
        else
            _nn=$(( _nn + 1 ))
        fi
    done
    if (( _len < _min )); then
        ADMIN_PW_REASON="Password is too short: the IceWarp policy requires a minimum of ${_min} characters."
        return 1
    fi
    if (( _nd < _digits )); then
        ADMIN_PW_REASON="Password must contain at least ${_digits} numeric character(s)."
        return 1
    fi
    if (( _nn < _nonal )); then
        ADMIN_PW_REASON="Password must contain at least ${_nonal} non-alphanumeric character(s)."
        return 1
    fi
    if (( _na < _alpha )); then
        ADMIN_PW_REASON="Password must contain at least ${_alpha} letter(s)."
        return 1
    fi
    if (( _nu < _upper )); then
        ADMIN_PW_REASON="Password must contain at least ${_upper} uppercase letter(s)."
        return 1
    fi
    if [[ "${_useralias}" == "1" ]]; then
        _local="${_email%%@*}"
        if [[ -n "${_local}" ]]; then
            _low="${_local,,}"
            if [[ "${_pw,,}" == *"${_low}"* ]]; then
                ADMIN_PW_REASON="Password must not contain the username or alias."
                return 1
            fi
        fi
    fi
    return 0
}

# _admin_redact <text> <secret> - replace any literal occurrence of the secret.
_admin_redact() {
    local _t="${1:-}" _s="${2:-}"
    if [[ -n "${_s}" ]]; then
        _t="${_t//"${_s}"/<redacted>}"
    fi
    printf '%s' "${_t}"
}

# _admin_read_policy <tool> - print enable|min|digits|nonalphanum|useralias|alpha|upper.
# Fails (rc 1) when any property is missing, unreadable or not numeric.
_admin_read_policy() {
    local _tool="${1:-}" _out="" _rc=0 _line="" _key="" _val=""
    local _enable="" _min="" _digits="" _nonal="" _useralias="" _alpha="" _upper="" _v=""
    _out="$(iw_run_tool "${_tool}" get system c_accounts_policies_pass_enable c_accounts_policies_pass_minlength c_accounts_policies_pass_digits c_accounts_policies_pass_nonalphanum c_accounts_policies_pass_useralias c_accounts_policies_pass_alpha c_accounts_policies_pass_upperalpha 2>&1)" || _rc=$?
    (( _rc == 0 )) || return 1
    if printf '%s\n' "${_out}" | grep -qE 'not found|^Error|^Failed|save problem'; then return 1; fi
    while IFS= read -r _line; do
        _line="${_line%$'\r'}"
        _key="${_line%%:*}"
        _val="${_line#*:}"
        _val="${_val// /}"
        case "${_key}" in
            c_accounts_policies_pass_enable)       _enable="${_val}" ;;
            c_accounts_policies_pass_minlength)    _min="${_val}" ;;
            c_accounts_policies_pass_digits)       _digits="${_val}" ;;
            c_accounts_policies_pass_nonalphanum)  _nonal="${_val}" ;;
            c_accounts_policies_pass_useralias)    _useralias="${_val}" ;;
            c_accounts_policies_pass_alpha)        _alpha="${_val}" ;;
            c_accounts_policies_pass_upperalpha)   _upper="${_val}" ;;
        esac
    done <<< "${_out}"
    case "${_enable}" in 0|1) ;; *) return 1 ;; esac
    for _v in "${_min}" "${_digits}" "${_nonal}" "${_alpha}" "${_upper}"; do
        [[ "${_v}" =~ ^[0-9]+$ ]] || return 1
    done
    case "${_useralias}" in 0|1) ;; *) return 1 ;; esac
    printf '%s|%s|%s|%s|%s|%s|%s' "${_enable}" "${_min}" "${_digits}" "${_nonal}" "${_useralias}" "${_alpha}" "${_upper}"
    return 0
}

# _admin_has_adminperm <tool> <email> - check whether <u_fullmailboxpath>/adminperm.dat
# exists for this account. Per the IceWarp manual, adminperm.dat can restrict
# even a u_admin=1 server administrator.
# rc 0 = present or symlink (restricted / conservative),
# rc 1 = confirmed absent inside an existing, readable, searchable mailbox dir,
# rc 2 = path unavailable, malformed, missing, or not safely inspectable (unknown).
_admin_has_adminperm() {
    local _tool="${1:-}" _email="${2:-}" _out="" _rc=0 _line="" _path="" _perm="" _seen=0
    _out="$(iw_run_tool "${_tool}" get account "${_email}" u_fullmailboxpath 2>&1)" || _rc=$?
    (( _rc == 0 )) || return 2
    if printf '%s\n' "${_out}" | grep -qE '^Account .* not found|save problem|^Error|^Failed|Property [^ ]+ not found'; then
        return 2
    fi
    while IFS= read -r _line; do
        _line="${_line%$'\r'}"
        case "${_line}" in
            u_fullmailboxpath:*)
                _seen=$(( _seen + 1 ))
                _path="${_line#u_fullmailboxpath:}"
                _path="${_path#"${_path%%[![:space:]]*}"}"
                _path="${_path%"${_path##*[![:space:]]}"}"
                ;;
        esac
    done <<< "${_out}"
    (( _seen == 1 )) || return 2
    # Must be a safe, absolute, non-empty path without parent-dir traversal.
    [[ -n "${_path}" && "${_path}" == /* ]] || return 2
    case "${_path}" in
        *"/.."/*|*"/.."|".."/*|*$'\n'*|*$'\t'*) return 2 ;;
    esac
    _path="${_path%/}"
    [[ -n "${_path}" ]] || return 2
    # Parent mailbox directory must exist and be readable/searchable; otherwise
    # missing adminperm.dat does NOT prove the account is unrestricted.
    [[ -d "${_path}" && -r "${_path}" && -x "${_path}" ]] || return 2
    _perm="${_path}/adminperm.dat"
    # Treat symlinks (including dangling symlinks) conservatively as restricted.
    if [[ -e "${_perm}" || -L "${_perm}" ]]; then
        return 0
    fi
    return 1
}

# _admin_list_admins <tool> - print one
# "email|u_admin|u_domainadmin|u_webadmin|u_accountdisabled" row per account
# that has u_admin=1, u_domainadmin=1 or u_webadmin=1. Nothing printed means
# "no administrator accounts", not a failure. rc 1 = could not read.
_admin_list_admins() {
    local _tool="${1:-}" _out="" _rc=0 _line="" _cur="" _ua="" _da="" _wa="" _dis="" _v=""
    _out="$(iw_run_tool "${_tool}" get account "*@*" u_admin u_domainadmin u_webadmin u_accountdisabled 2>&1)" || _rc=$?
    if (( _rc != 0 )); then return 1; fi
    if printf '%s\n' "${_out}" | grep -qE 'save problem|^Error|^Failed|Property [^ ]+ not found'; then return 1; fi
    while IFS= read -r _line; do
        _line="${_line%$'\r'}"
        [[ -z "${_line}" ]] && continue
        case "${_line}" in
            u_admin:*|u_admin=*)
                _v="${_line#*[:=]}"; _ua="${_v// /}" ;;
            u_domainadmin:*|u_domainadmin=*)
                _v="${_line#*[:=]}"; _da="${_v// /}" ;;
            u_webadmin:*|u_webadmin=*)
                _v="${_line#*[:=]}"; _wa="${_v// /}" ;;
            u_accountdisabled:*|u_accountdisabled=*)
                _v="${_line#*[:=]}"; _dis="${_v// /}" ;;
            *)
                if [[ -n "${_cur}" ]] && { [[ "${_ua}" == "1" ]] || [[ "${_da}" == "1" ]] || [[ "${_wa}" == "1" ]]; }; then
                    printf '%s|%s|%s|%s|%s\n' "${_cur}" "${_ua:-0}" "${_da:-0}" "${_wa:-0}" "${_dis:-0}"
                fi
                _cur="${_line##* }"; _ua=""; _da=""; _wa=""; _dis="" ;;
        esac
    done <<< "${_out}"
    if [[ -n "${_cur}" ]] && { [[ "${_ua}" == "1" ]] || [[ "${_da}" == "1" ]] || [[ "${_wa}" == "1" ]]; }; then
        printf '%s|%s|%s|%s|%s\n' "${_cur}" "${_ua:-0}" "${_da:-0}" "${_wa:-0}" "${_dis:-0}"
    fi
    return 0
}

# _admin_get_flags <tool> <email> - print u_admin|u_domainadmin|u_webadmin|u_accountdisabled.
# rc 0 = found, 3 = account not found, 1 = unreadable/invalid answer (fail closed).
_admin_get_flags() {
    local _tool="${1:-}" _email="${2:-}" _out="" _rc=0 _line="" _v=""
    local _ua="" _da="" _wa="" _dis=""
    _out="$(iw_run_tool "${_tool}" get account "${_email}" u_admin u_domainadmin u_webadmin u_accountdisabled 2>&1)" || _rc=$?
    if printf '%s\n' "${_out}" | grep -qE '^Account .* not found'; then return 3; fi
    if (( _rc != 0 )); then return 1; fi
    if printf '%s\n' "${_out}" | grep -qE 'save problem|^Error|^Failed|Property [^ ]+ not found'; then return 1; fi
    while IFS= read -r _line; do
        _line="${_line%$'\r'}"
        case "${_line}" in
            u_admin:*)             _v="${_line#u_admin:}"; _ua="${_v// /}" ;;
            u_domainadmin:*)       _v="${_line#u_domainadmin:}"; _da="${_v// /}" ;;
            u_webadmin:*)          _v="${_line#u_webadmin:}"; _wa="${_v// /}" ;;
            u_accountdisabled:*)   _v="${_line#u_accountdisabled:}"; _dis="${_v// /}" ;;
        esac
    done <<< "${_out}"
    [[ "${_ua}" =~ ^[01]$ && "${_da}" =~ ^[01]$ && "${_wa}" =~ ^[01]$ && "${_dis}" =~ ^[01]$ ]] || return 1
    printf '%s|%s|%s|%s' "${_ua}" "${_da}" "${_wa}" "${_dis}"
    return 0
}

# _admin_batch_write <tool> <command> - send ONE tool command through stdin.
# Sets ADMIN_LAST_OUT and ADMIN_LAST_RC. rc 1 when tool.sh fails or reports an
# error; the output is kept only for redacted failure reporting.
_admin_batch_write() {
    local _tool="${1:-}" _cmd="${2:-}" _out="" _rc=0
    _out="$(printf '%s\n' "${_cmd}" | iw_run_tool "${_tool}" file batch 2>&1)" || _rc=$?
    ADMIN_LAST_OUT="${_out}"
    ADMIN_LAST_RC="${_rc}"
    (( _rc == 0 )) || return 1
    if printf '%s\n' "${_out}" | grep -qE 'save problem|^Account .* not found|^Error|^Failed|already exists'; then
        return 1
    fi
    return 0
}

# prompt_secret <varname> [prompt] - hidden line input for passwords.
# Keystrokes come from /dev/tty, one plain character per keypress; nothing is
# echoed, added to LOG_BUFFER, logged or dbg()'d. Enter submits, Esc/cancel/
# timeout/tty loss returns 1 with the variable empty.
prompt_secret() {
    set +x                         # never let a caller's xtrace print a keystroke value
    local __v="${1:-}" _prompt="${2:-Password:}" _buf="" _key="" _rc=0 _done=0 _status=1
    [[ -n "${__v}" ]] || return 1
    printf -v "${__v}" '%s' ""
    printf '\e[?1000l\e[?1006l' 2>/dev/null >/dev/tty
    add_output_line ""
    add_output_line "${_prompt}"
    RENDER_NEEDED=1
    render_frame 2>/dev/null || true
    RENDER_NEEDED=0
    if [[ ! -r /dev/tty ]]; then
        printf '\e[?1000h\e[?1006h' 2>/dev/null >/dev/tty
        return 1
    fi
    while (( _done == 0 )); do
        _key=""
        IFS= read -rsn1 -t 120 _key </dev/tty
        _rc=$?
        if (( _rc > 128 )); then _done=1; _buf=""; _status=1; continue; fi
        if (( _rc != 0 )); then _done=1; _buf=""; _status=1; continue; fi
        case "${_key}" in
            "") _done=1; _status=0 ;;
            $'\e') _done=1; _buf=""; _status=1 ;;
            $'\x03') _done=1; _buf=""; _status=1 ;;
            $'\x7f'|$'\x08') _buf="${_buf%?}" ;;
            *) [[ "${_key}" == [[:print:]] ]] && _buf+="${_key}" ;;
        esac
    done
    printf '\e[?1000h\e[?1006h' 2>/dev/null >/dev/tty
    printf -v "${__v}" '%s' "${_buf}"
    _buf=""
    return "${_status}"
}

_adm_action_status() {
    local _tool="" _rows="" _line="" _email="" _ua="" _da="" _wa="" _dis="" _role=""
    local _perm_rc=0 _rest="0" _perm_note=""
    local _sys=0 _sys_rest=0 _sys_unk=0 _dom=0 _web=0 _disa=0
    LOG_BUFFER=()
    add_output_line "[INFO] === IceWarp Administrator Account Status ==="
    if ! _tool="$(icewarp_tool)"; then
        add_output_line "[FAIL] IceWarp tool.sh was not found; cannot read administrator accounts."
        show_pane "Failed"
        return 1
    fi
    add_output_line "[INFO] IceWarp tool: ${_tool}"
    if ! _rows="$(_admin_list_admins "${_tool}")"; then
        add_output_line "[FAIL] Could not read administrator accounts via tool.sh - status unknown."
        show_pane "Failed"
        return 1
    fi
    if [[ -z "${_rows}" ]]; then
        add_output_line "[INFO] No IceWarp system administrator account was found."
        add_output_line "[INFO] No account was modified. Use option 3 to create a system administrator."
        show_pane "Ready"
        return 0
    fi
    while IFS='|' read -r _email _ua _da _wa _dis; do
        [[ -n "${_email}" ]] || continue
        _rest="0"
        _perm_note="adminperm.dat=not-checked"
        if [[ "${_ua}" == "1" ]]; then
            _admin_has_adminperm "${_tool}" "${_email}"
            _perm_rc=$?
            case "${_perm_rc}" in
                0) _rest="1"; _perm_note="adminperm.dat=PRESENT" ;;
                1) _rest="0"; _perm_note="adminperm.dat=absent" ;;
                *) _rest="2"; _perm_note="adminperm.dat=UNKNOWN" ;;
            esac
        fi
        _role="$(_admin_kind_from_flags "${_ua}" "${_da}" "${_wa}" "${_rest}")"
        add_output_line "[INFO] ${_email} - $(_admin_kind_label "${_role}") (u_admin=${_ua}, u_domainadmin=${_da}, u_webadmin=${_wa}, u_accountdisabled=${_dis}, ${_perm_note})"
        case "${_role}" in
            server)            _sys=$(( _sys + 1 )) ;;
            server_restricted) _sys_rest=$(( _sys_rest + 1 )) ;;
            server_unknown)    _sys_unk=$(( _sys_unk + 1 )) ;;
            domain)            _dom=$(( _dom + 1 )) ;;
            web)               _web=$(( _web + 1 )) ;;
        esac
        [[ "${_dis}" == "1" ]] && _disa=$(( _disa + 1 ))
    done <<< "${_rows}"
    if (( _sys == 0 && _sys_rest == 0 && _sys_unk == 0 )); then
        add_output_line "[INFO] No IceWarp system administrator account was found."
        add_output_line "[INFO] Domain administrators: ${_dom}; web administrators: ${_web}; disabled: ${_disa}."
        add_output_line "[INFO] No account was modified. Use option 3 to create a system administrator."
    elif (( _sys == 1 && _sys_rest == 0 && _sys_unk == 0 )); then
        add_output_line "[OK] 1 unrestricted IceWarp system administrator account found. No account was modified."
    elif (( _sys + _sys_rest + _sys_unk == 1 && _sys_rest == 1 )); then
        add_output_line "[WARN] 1 system administrator found, but it is restricted by adminperm.dat. No account was modified."
    elif (( _sys + _sys_rest + _sys_unk == 1 && _sys_unk == 1 )); then
        add_output_line "[WARN] 1 system administrator found, but its permission state is UNKNOWN (adminperm.dat could not be verified). No account was modified."
    else
        add_output_line "[WARN] $(( _sys + _sys_rest + _sys_unk )) IceWarp system administrator accounts found (${_sys} unrestricted, ${_sys_rest} restricted, ${_sys_unk} permission-state unknown)."
        add_output_line "[INFO] No account was modified. Use option 2 to choose an eligible account explicitly."
    fi
    show_pane "Ready"
    return 0
}

_adm_action_change() {
    local _tool="" _rows="" _line="" _email="" _ua="" _da="" _wa="" _dis="" _role=""
    local _perm_rc=0 _rest="0" _excluded=0
    local _sel="" _i=0 _n=0 _pre="" _after="" _grc=0 _policy="" _rc=0
    local _enable="" _min="" _digits="" _nonal="" _useralias="" _alpha="" _upper=""
    local _pw="" _pw2="" _cmd="" _safe_out="" _one=""
    local -a _e=() _f=() _r=()
    LOG_BUFFER=()
    add_output_line "[INFO] === Change / Reset a System Administrator Password ==="
    if ! _tool="$(icewarp_tool)"; then
        add_output_line "[FAIL] IceWarp tool.sh was not found; no password was changed."
        show_pane "Failed"
        return 1
    fi
    if ! _rows="$(_admin_list_admins "${_tool}")"; then
        add_output_line "[FAIL] Could not read administrator accounts via tool.sh; no password was changed."
        show_pane "Failed"
        return 1
    fi
    if [[ -z "${_rows}" ]]; then
        add_output_line "[FAIL] No IceWarp system administrator account was found; use option 3 to create one."
        show_pane "Failed"
        return 1
    fi
    while IFS='|' read -r _email _ua _da _wa _dis; do
        [[ -n "${_email}" ]] || continue
        _rest="0"
        if [[ "${_ua}" == "1" ]]; then
            _admin_has_adminperm "${_tool}" "${_email}"
            _perm_rc=$?
            case "${_perm_rc}" in
                0) _rest="1" ;;
                1) _rest="0" ;;
                *) _rest="2" ;;
            esac
        fi
        _role="$(_admin_kind_from_flags "${_ua}" "${_da}" "${_wa}" "${_rest}")"
        if [[ "${_role}" == "server_unknown" ]]; then
            _excluded=$(( _excluded + 1 ))
            add_output_line "[FAIL] Excluded (permission state unknown; adminperm.dat could not be verified): ${_email}"
            continue
        fi
        if [[ "${_role}" != "server" && "${_role}" != "server_restricted" ]]; then
            _excluded=$(( _excluded + 1 ))
            add_output_line "[INFO] Excluded (not a system administrator): ${_email} - $(_admin_kind_label "${_role}")"
            continue
        fi
        _e+=("${_email}"); _f+=("${_ua}|${_da}|${_wa}|${_dis}"); _r+=("${_role}")
        _n=$(( _n + 1 ))
        add_output_line "[INFO] ${_n}) ${_email} - $(_admin_kind_label "${_role}") (u_admin=${_ua}, u_domainadmin=${_da}, u_webadmin=${_wa}, disabled=${_dis})"
    done <<< "${_rows}"
    if (( _n == 0 )); then
        add_output_line "[FAIL] No eligible IceWarp system administrator account was found (domain/web administrators are excluded)."
        show_pane "Failed"
        return 1
    fi
    if (( _n == 1 )); then
        _email="${_e[0]}"
        _pre="${_f[0]}"
        _role="${_r[0]}"
    else
        add_output_line ""
        add_output_line "[INFO] More than one system administrator exists - you must choose one."
        add_output_line "Select a system administrator account (number or email):"
        show_pane "Select administrator"
        if ! prompt_input "Selection: " _sel; then
            add_output_line "[INFO] Cancelled - nothing was changed."
            show_pane "Cancelled"
            return 2
        fi
        if [[ "${_sel}" =~ ^[0-9]+$ ]]; then
            if (( _sel >= 1 && _sel <= _n )); then _email="${_e[$(( _sel - 1 ))]}"; fi
        else
            for (( _i = 0; _i < _n; _i++ )); do
                if [[ "${_e[_i],,}" == "${_sel,,}" ]]; then _email="${_e[_i]}"; break; fi
            done
        fi
        if [[ -z "${_email}" ]]; then
            add_output_line "[FAIL] Invalid system administrator selection - nothing was changed."
            show_pane "Cancelled"
            return 2
        fi
        for (( _i = 0; _i < _n; _i++ )); do
            if [[ "${_e[_i]}" == "${_email}" ]]; then _pre="${_f[_i]}"; _role="${_r[_i]}"; break; fi
        done
    fi
    add_output_line ""
    show_pane "Confirm"
    if ! tui_confirm "Change the password for ${_email} ($(_admin_kind_label "${_role}"))?"; then
        add_output_line "[INFO] Cancelled - nothing was changed."
        show_pane "Cancelled"
        return 2
    fi
    if ! _policy="$(_admin_read_policy "${_tool}")"; then
        add_output_line "[FAIL] Could not read the IceWarp password policy; refusing to change the password."
        show_pane "Failed"
        return 1
    fi
    IFS='|' read -r _enable _min _digits _nonal _useralias _alpha _upper <<< "${_policy}"
    if ! prompt_secret _pw "New password (hidden, then Enter; Esc cancels):"; then
        add_output_line "[INFO] Cancelled - nothing was changed."
        show_pane "Cancelled"
        return 2
    fi
    if ! prompt_secret _pw2 "Confirm new password (hidden, then Enter):"; then
        _pw=""
        add_output_line "[INFO] Cancelled - nothing was changed."
        show_pane "Cancelled"
        return 2
    fi
    if [[ "${_pw}" != "${_pw2}" ]]; then
        _pw=""; _pw2=""
        add_output_line "[FAIL] The passwords do not match - nothing was changed."
        show_pane "Cancelled"
        return 2
    fi
    if ! _admin_password_safe "${_pw}"; then
        _pw=""; _pw2=""
        add_output_line "[FAIL] The password contains a character (double quote, backslash or control character) that cannot be passed safely to IceWarp tool.sh - nothing was changed."
        show_pane "Cancelled"
        return 2
    fi
    if ! _admin_password_validate "${_pw}" "${_email}" "${_policy}"; then
        _pw=""; _pw2=""
        add_output_line "[FAIL] Password does not meet the IceWarp password policy: ${ADMIN_PW_REASON}"
        show_pane "Rejected"
        return 2
    fi
    _cmd="set account ${_email} u_password \"${_pw}\""
    ADMIN_LAST_OUT=""
    ADMIN_LAST_RC=0
    _admin_batch_write "${_tool}" "${_cmd}"
    _rc=$?
    if (( _rc != 0 )); then
        _safe_out="$(_admin_redact "${ADMIN_LAST_OUT}" "${_pw}")"
        _one="$(printf '%s' "${_safe_out}" | tr '\n' ' ')"
        _pw=""; _pw2=""; _cmd=""
        add_output_line "[FAIL] tool.sh could not update the password for ${_email} (rc=${ADMIN_LAST_RC})."
        [[ -n "${_one}" ]] && add_output_line "[INFO] tool.sh said: ${_one}"
        add_output_line "[FAIL] The password was not changed; the account's administrator flags were not modified."
        show_pane "Failed"
        return 1
    fi
    ADMIN_LAST_OUT=""
    _after="$(_admin_get_flags "${_tool}" "${_email}")"
    _grc=$?
    _pw=""; _pw2=""; _cmd=""
    if (( _grc != 0 )) || [[ "${_after}" != "${_pre}" ]]; then
        add_output_line "[FAIL] Verification failed: the account could not be read back, or its administrator flags changed."
        add_output_line "[WARN] The password write may have been applied. Check ${_email} in IceWarp Console before relying on it."
        show_pane "Failed"
        return 1
    fi
    add_output_line "[OK] tool.sh accepted the password update for ${_email} and administrator flags remained unchanged."
    add_output_line "[INFO] Authentication with the new password was not independently verified (tool.sh provides no safe password-verification command)."
    add_output_line "[INFO] Verify login in IceWarp Console / WebAdmin. The new password was not displayed, logged or stored."
    show_pane "Done"
    return 0
}

_adm_action_create() {
    local _tool="" _rows="" _line="" _email="" _ua="" _da="" _wa="" _dis="" _names=""
    local _sel="" _existing="" _erc=0 _local="" _pre="" _after="" _grc=0 _perm_rc=0 _policy="" _rc=0
    local _enable="" _min="" _digits="" _nonal="" _useralias="" _alpha="" _upper=""
    local _pw="" _pw2="" _cmd="" _safe_out="" _one=""
    local _sys_count=0 _any_admin=0 _role="" _rest="0" _perm_note=""
    LOG_BUFFER=()
    add_output_line "[INFO] === Create a System Administrator ==="
    if ! _tool="$(icewarp_tool)"; then
        add_output_line "[FAIL] IceWarp tool.sh was not found; no account was created."
        show_pane "Failed"
        return 1
    fi
    if ! _rows="$(_admin_list_admins "${_tool}")"; then
        add_output_line "[FAIL] Could not read administrator accounts via tool.sh; no account was created."
        show_pane "Failed"
        return 1
    fi
    while IFS='|' read -r _email _ua _da _wa _dis; do
        [[ -n "${_email}" ]] || continue
        _any_admin=$(( _any_admin + 1 ))
        _rest="0"
        _perm_note="adminperm.dat=not-checked"
        if [[ "${_ua}" == "1" ]]; then
            _sys_count=$(( _sys_count + 1 ))
            _admin_has_adminperm "${_tool}" "${_email}"
            _perm_rc=$?
            case "${_perm_rc}" in
                0) _rest="1"; _perm_note="adminperm.dat=PRESENT" ;;
                1) _rest="0"; _perm_note="adminperm.dat=absent" ;;
                *) _rest="2"; _perm_note="adminperm.dat=UNKNOWN" ;;
            esac
        fi
        _role="$(_admin_kind_from_flags "${_ua}" "${_da}" "${_wa}" "${_rest}")"
        add_output_line "[INFO] Existing: ${_email} - $(_admin_kind_label "${_role}") (u_admin=${_ua}, u_domainadmin=${_da}, u_webadmin=${_wa}, disabled=${_dis}, ${_perm_note})"
    done <<< "${_rows}"
    if (( _sys_count == 0 && _any_admin == 0 )); then
        add_output_line "[INFO] No IceWarp system administrator account currently exists."
    elif (( _sys_count == 0 )); then
        add_output_line "[INFO] No IceWarp system administrator account currently exists (other admin roles listed above)."
    else
        add_output_line "[WARN] ${_sys_count} system administrator account(s) already exist. Multiple system administrators will exist after creation."
    fi
    add_output_line ""
    add_output_line "System administrator email address (must belong to an existing IceWarp domain):"
    show_pane "Enter email"
    if ! prompt_input "Email: " _email; then
        add_output_line "[INFO] Cancelled - no account was created."
        show_pane "Cancelled"
        return 2
    fi
    _email="$(printf '%s' "${_email}" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    if ! _admin_account_valid "${_email}"; then
        add_output_line "[FAIL] Invalid email address - no account was created."
        show_pane "Cancelled"
        return 2
    fi
    _existing="$(_admin_get_flags "${_tool}" "${_email}")"
    _erc=$?
    if (( _erc == 0 )); then
        add_output_line "[FAIL] Account ${_email} already exists. Refusing to create it."
        show_pane "Refused"
        return 1
    elif (( _erc != 3 )); then
        add_output_line "[FAIL] Could not check whether ${_email} already exists; refusing to create it."
        show_pane "Failed"
        return 1
    fi
    _local="${_email%%@*}"
    add_output_line ""
    add_output_line "[INFO] This will create ${_email} with full system-administrator privileges (u_admin=1, u_domainadmin=0, u_webadmin=0, no adminperm.dat)."
    if (( _sys_count > 0 )); then
        add_output_line "[WARN] Existing administrator accounts will NOT be modified. After creation, $(( _sys_count + 1 )) system administrators will exist."
    fi
    show_pane "Confirm"
    if (( _sys_count > 0 )); then
        if ! tui_confirm "Create additional system administrator ${_email} (multiple system admins will exist)?"; then
            add_output_line "[INFO] Cancelled - no account was created."
            show_pane "Cancelled"
            return 2
        fi
    elif ! tui_confirm "Create system administrator ${_email} with full administrator rights?"; then
        add_output_line "[INFO] Cancelled - no account was created."
        show_pane "Cancelled"
        return 2
    fi
    if ! _policy="$(_admin_read_policy "${_tool}")"; then
        add_output_line "[FAIL] Could not read the IceWarp password policy; refusing to create the account."
        show_pane "Failed"
        return 1
    fi
    IFS='|' read -r _enable _min _digits _nonal _useralias _alpha _upper <<< "${_policy}"
    if ! prompt_secret _pw "New password for ${_email} (hidden, then Enter; Esc cancels):"; then
        add_output_line "[INFO] Cancelled - no account was created."
        show_pane "Cancelled"
        return 2
    fi
    if ! prompt_secret _pw2 "Confirm new password (hidden, then Enter):"; then
        _pw=""
        add_output_line "[INFO] Cancelled - no account was created."
        show_pane "Cancelled"
        return 2
    fi
    if [[ "${_pw}" != "${_pw2}" ]]; then
        _pw=""; _pw2=""
        add_output_line "[FAIL] The passwords do not match - no account was created."
        show_pane "Cancelled"
        return 2
    fi
    if ! _admin_password_safe "${_pw}"; then
        _pw=""; _pw2=""
        add_output_line "[FAIL] The password contains a character (double quote, backslash or control character) that cannot be passed safely to IceWarp tool.sh - no account was created."
        show_pane "Cancelled"
        return 2
    fi
    if ! _admin_password_validate "${_pw}" "${_email}" "${_policy}"; then
        _pw=""; _pw2=""
        add_output_line "[FAIL] Password does not meet the IceWarp password policy: ${ADMIN_PW_REASON}"
        show_pane "Rejected"
        return 2
    fi
    _cmd="create account ${_email} u_name \"${_local}\" u_password \"${_pw}\" u_admin 1"
    ADMIN_LAST_OUT=""
    ADMIN_LAST_RC=0
    _admin_batch_write "${_tool}" "${_cmd}"
    _rc=$?
    if (( _rc != 0 )); then
        _safe_out="$(_admin_redact "${ADMIN_LAST_OUT}" "${_pw}")"
        _one="$(printf '%s' "${_safe_out}" | tr '\n' ' ')"
        _pw=""; _pw2=""; _cmd=""
        add_output_line "[FAIL] tool.sh could not create ${_email} (rc=${ADMIN_LAST_RC})."
        [[ -n "${_one}" ]] && add_output_line "[INFO] tool.sh said: ${_one}"
        add_output_line "[FAIL] The account was not created."
        show_pane "Failed"
        return 1
    fi
    ADMIN_LAST_OUT=""
    _after="$(_admin_get_flags "${_tool}" "${_email}")"
    _grc=$?
    _pw=""; _pw2=""; _cmd=""
    if (( _grc != 0 )); then
        add_output_line "[FAIL] Verification failed: ${_email} could not be read back after creation."
        show_pane "Failed"
        return 1
    fi
    IFS='|' read -r _ua _da _wa _dis <<< "${_after}"
    if [[ "${_ua}" != "1" || "${_da}" != "0" || "${_wa}" != "0" || "${_dis}" != "0" ]]; then
        add_output_line "[FAIL] Verification failed: ${_email} does not have the expected unrestricted system-administrator flags (u_admin=${_ua}, u_domainadmin=${_da}, u_webadmin=${_wa}, disabled=${_dis})."
        add_output_line "[WARN] Check the account in IceWarp Console; it may have been created without the expected rights."
        show_pane "Failed"
        return 1
    fi
    _admin_has_adminperm "${_tool}" "${_email}"
    _perm_rc=$?
    if (( _perm_rc != 1 )); then
        add_output_line "[FAIL] Verification failed: could not confirm ${_email} is unrestricted (adminperm.dat check rc=${_perm_rc})."
        add_output_line "[WARN] Check ${_email} in IceWarp Console before relying on it."
        show_pane "Failed"
        return 1
    fi
    add_output_line "[OK] System administrator ${_email} created and verified (u_admin=1, u_domainadmin=0, u_webadmin=0, disabled=0, no adminperm.dat)."
    add_output_line "[INFO] Authentication with the new password was not independently verified. The password was not displayed, logged or stored."
    show_pane "Done"
    return 0
}

# action_manage_admin_account - menu item 18. One-shot submenu:
#   1) status  2) change/reset existing system admin password
#   3) create a system administrator (additional admins allowed with confirmation)
#   4) return to the main menu.
# rc 0 = completed/cancelled/returned, 1 = failed/refused, 2 = cancelled or
# validation failure. Never deletes, disables or demotes any account.
action_manage_admin_account() {
    local _choice="" _rc=0
    # Password handling must never be traced, even if bootstrap was started with bash -x.
    set +x
    if ! _admin_is_root; then
        LOG_BUFFER=()
        add_output_line "[INFO] === Manage IceWarp Administrator Account ==="
        add_output_line "[FAIL] This operation requires root (uid 0) privileges to manage IceWarp administrator accounts."
        show_pane "Failed"
        return 1
    fi
    LOG_BUFFER=()
    add_output_line "[INFO] === Manage IceWarp Administrator Account ==="
    add_output_line "1) Check administrator account status"
    add_output_line "2) Change / reset an existing administrator password"
    add_output_line "3) Create a system administrator"
    add_output_line "4) Return to the main menu"
    add_output_line "Select [1-4]:"
    show_pane "Select 1-4"
    _choice="$(read_one_key 120)"
    case "${_choice}" in
        1) _adm_action_status; _rc=$? ;;
        2) _adm_action_change; _rc=$? ;;
        3) _adm_action_create; _rc=$? ;;
        4)
            LOG_BUFFER=("[INFO] Return to the main menu.")
            show_pane "Ready"
            return 0
            ;;
        *)
            LOG_BUFFER=("[INFO] Cancelled - return to the main menu.")
            show_pane "Cancelled"
            return 0
            ;;
    esac
    return "${_rc}"
}


# ------------------------------------------------------------
# run_with_mouse_off — wrap EVERY action execution.
# Mouse reporting is disabled for the whole action so no escape sequence can
# leak into a child process's stdin or the pane, then restored and the TUI is
# repainted. Works for any action, interactive or not.
# ------------------------------------------------------------
run_with_mouse_off() {
    local _rc=0
    printf '\e[?1000l\e[?1006l' 2>/dev/null >/dev/tty
    # From here until the action returns, the header and the Navigation pane
    # are frozen: render_frame() is redirected to a pane-only repaint (see the
    # guard at the top of render_frame). Only the Output pane updates, which is
    # what keeps the rest of the screen from flickering.
    ACTION_RUNNING=1
    "$@" || _rc=$?
    ACTION_RUNNING=0
    printf '\e[?1000h\e[?1006h' 2>/dev/null >/dev/tty
    # One full repaint now that the action is over: menu, header and borders
    # are restored in a single write.
    RENDER_NEEDED=0
    SCROLL_NEEDED=0
    render_frame force
    return "$_rc"
}

activate() {
    case "${MENU_ACTIONS[MENU_SEL]}" in
        check_versions)  run_with_mouse_off action_check_versions ;;
        quit)     QUIT=1 ;;
        icewarp)  run_with_mouse_off update_agent ;;
        config)   run_with_mouse_off run_and_stream --config ;;
        apply)    run_with_mouse_off run_and_stream --config --apply ;;
        ssl)      run_with_mouse_off action_ssl ;;
        firewall) run_with_mouse_off action_firewall ;;
        services) run_with_mouse_off action_services ;;
        backup)   run_with_mouse_off action_backup ;;
        csf_install)    run_with_mouse_off install_csf ;;
        csf_config)     run_with_mouse_off configure_csf ;;
        rpc_config)     run_with_mouse_off action_configure_rpc ;;
        antispam_cyren) run_with_mouse_off action_disable_antispam_live ;;
        admin_account) run_with_mouse_off action_manage_admin_account ;;
        web_ports)      run_with_mouse_off action_web_ports ;;
        nginx_install)  run_with_mouse_off install_nginx ;;
        nginx_config)   run_with_mouse_off configure_nginx ;;
        modsec_install) run_with_mouse_off install_modsecurity ;;
        modsec_config)  run_with_mouse_off configure_modsecurity ;;
        resources)      run_with_mouse_off action_resources ;;
        health)   run_with_mouse_off run_and_stream --report ;;
        list)     run_with_mouse_off run_and_stream --list ;;
        only)     run_with_mouse_off run_only_prompt ;;
    esac
    RENDER_NEEDED=1
}

# ------------------------------------------------------------
# Environment detection (once)
# ------------------------------------------------------------
detect_system() {
    local k v p t=""
    if [[ -f /etc/os-release ]]; then
        while IFS='=' read -r k v; do
            case "$k" in
                NAME)       OS_NAME="${v//\"/}" ;;
                VERSION_ID) OS_VERSION="${v//\"/}" ;;
            esac
        done < /etc/os-release
    fi
    [[ -z "$OS_NAME" ]] && OS_NAME="Linux"

    # ---- IceWarp presence -------------------------------------------
    # A fresh server has no IceWarp at all. Say "Not Installed" / "N/A" -
    # never "unknown" or "not found".
    IW_INSTALLED=0
    IW_PATH=""
    for p in /opt/icewarp /usr/local/icewarp /var/icewarp /home/icewarp; do
        if [[ -d "$p" ]]; then IW_PATH="$p"; break; fi
    done

    IW_VERSION="Not Installed"
    if [[ -n "$IW_PATH" && -x "$IW_PATH/tool.sh" ]]; then
        IW_INSTALLED=1
        if command -v timeout >/dev/null 2>&1; then
            t="$(timeout 5 "$IW_PATH/tool.sh" get system C_Version 2>/dev/null | head -n1 | tr -d '[:space:]')"
        else
            t="$("$IW_PATH/tool.sh" get system C_Version 2>/dev/null | head -n1 | tr -d '[:space:]')"
        fi
        t="${t#C_Version:}"          # tool.sh prefixes the key name
        t="${t#C_Version=}"
        if [[ -n "$t" ]]; then IW_VERSION="$t"; else IW_VERSION="Installed"; fi
    elif command -v icewarp >/dev/null 2>&1; then
        # Binary present but no known install directory.
        IW_INSTALLED=1
        [[ -z "$IW_PATH" ]] && IW_PATH="$(command -v icewarp 2>/dev/null)"
        IW_VERSION="Installed"
    fi

    if (( IW_INSTALLED == 0 )); then
        IW_PATH="N/A"
        IW_VERSION="Not Installed"
    fi

    blog "system: ${OS_NAME} ${OS_VERSION} | IceWarp ${IW_VERSION} | ${IW_PATH}"

    build_menu
}

# ------------------------------------------------------------
# load_target_only — populate TARGET_VERSION at startup WITHOUT downloading the
# agent package. Tries a VERSION file next to the starting directory, then the
# tiny VERSION file from BASE_URL (never the 650 MB tarball).
# Without this the header has no target to compare against and the
# "installed version is old" warning can never fire on a fresh start.
# ------------------------------------------------------------
load_target_only() {
    [[ -n "${TMP_DIR}" ]] || return 1
    local _dst="${TMP_DIR}/VERSION"
    local _src="${START_DIR:-$PWD}/VERSION"

    if [[ -f "${_src}" ]]; then
        cp -f "${_src}" "${_dst}" 2>/dev/null || return 1
    else
        rm -f "${_dst}"
        # No local VERSION - the normal case for `curl | bash`. Pull the tiny
        # VERSION file straight from the web server; the version itself is
        # never hardcoded anywhere.
        if command -v curl >/dev/null 2>&1; then
            _dl_creds_ensure >/dev/null 2>&1 || true
            curl -sL --http0.9 "$(_curl_tls_opt)" -u "${AUTH_USER}:${AUTH_PASS}" \
                 "${BASE_URL}/VERSION" -o "${_dst}" 2>/dev/null || true
        fi
        if [[ ! -s "${_dst}" ]] && command -v wget >/dev/null 2>&1; then
            wget -q $(_tls_opt) --timeout=5 \
                 --user="${AUTH_USER}" --password="${AUTH_PASS}" \
                 -O "${_dst}" "${BASE_URL}/VERSION" >/dev/null 2>&1 || true
        fi
        # Server offline or 404: no target, therefore no warning. Never guess.
        if [[ ! -s "${_dst}" ]]; then
            rm -f "${_dst}"
            blog "target version: ${BASE_URL}/VERSION unavailable - no stale check"
            return 1
        fi
    fi

    read_target_version
    blog "target version loaded from VERSION: ${TARGET_VERSION:-none} (stale=${VERSION_STALE})"
    [[ -n "${TARGET_VERSION}" ]]
}

# ------------------------------------------------------------
# build_menu - refresh the navigation pane.
# Labels are fixed: option 1 is the version browser, option 2 the installer.
# The old context-sensitive rewrite of MENU_LABELS[0] hid the version browser
# behind "Update IceWarp" on every server with IceWarp installed - the reported TUI bug.
# Called by detect_system (and after a successful install).
# ------------------------------------------------------------
build_menu() {
    (( MENU_SEL >= ${#MENU_LABELS[@]} )) && MENU_SEL=$((${#MENU_LABELS[@]} - 1))
    (( MENU_SEL < 0 )) && MENU_SEL=0
    build_menu_lines
}

# ------------------------------------------------------------
# Package fetch (output to a hidden log, never to the TUI)
# ------------------------------------------------------------
fetch_package() {
    local pkg="$TMP_DIR/linux-agent.tar.gz"
    local tmp="${pkg}.tmp"
    local log="${LOG_FILE:-$TMP_DIR/bootstrap.log}"
    local url="${BASE_URL}/linux-agent.tar.gz"
    local dl_ok=0
    rm -f "$tmp" "$pkg"

    # tar must be resolvable BEFORE we download, so a missing tar fails fast
    # with a clear message instead of after a 30 MB transfer.
    if [[ -z "${TAR_BIN}" ]] && ! resolve_tar; then
        echo "[FAIL] tar is missing - cannot extract the agent package" >>"$log"
        blog "fetch_package: FAILED - tar not found (PATH=${PATH})"
        FATAL_ERROR=1
        return 1
    fi

    blog "fetch_package: url=${url}"
    blog "fetch_package: dest=${pkg}"
    blog "fetch_package: tar=${TAR_BIN}"

    # The package is behind the same authentication as everything else, so the
    # credentials must exist BEFORE the transfer. Without this the mirror
    # answered 401 and the run failed at "could not fetch the agent package"
    # with no hint that a credential was the missing piece.
    if ! _dl_creds_ensure; then
        echo "[FAIL] No download credentials - cannot fetch the agent package" >>"${log}"
        blog "fetch_package: FAILED - no credentials"
        FATAL_ERROR=1
        return 1
    fi
    {
        # ATOMIC DOWNLOAD: the .tmp file is only renamed into place after the
        # transfer succeeded and produced a non-empty file, so an interrupted
        # run never leaves a truncated tarball that breaks the next attempt.
        # TLS is verified; AGENT_INSECURE_TLS=1 is the explicit opt-out for a
        # mirror whose chain the host cannot verify.
        if command -v wget >/dev/null 2>&1; then
            # Completely silent: the whole block is redirected to the log, and
            # --show-progress is deliberately NOT used (its progress bar would
            # flood the log and, if the redirect ever broke, the TUI pane).
            wget -q $(_tls_opt) \
                 --user="${AUTH_USER}" --password="${AUTH_PASS}" \
                 --timeout=15 --tries=1 \
                 -O "$tmp" "${url}" </dev/null && dl_ok=1
        fi
        if [[ "$dl_ok" -eq 0 ]] && command -v curl >/dev/null 2>&1; then
            echo "[INFO] wget unavailable or failed - falling back to curl"
            curl -fsSL --connect-timeout 15 "$(_curl_tls_opt)" \
                 -u "${AUTH_USER}:${AUTH_PASS}" \
                 -o "$tmp" "${url}" </dev/null && dl_ok=1
        fi

        if [[ "$dl_ok" -eq 1 && -s "$tmp" ]]; then
            mv -f "$tmp" "$pkg" &&
            "${TAR_BIN}" -xzf "$pkg" -C "$TMP_DIR" &&
            rm -f "$pkg" &&
            chmod +x "$TMP_DIR/agent.sh"
        else
            rm -f "$tmp"
            echo "[FAIL] Download failed or interrupted. Temporary file removed."
            false
        fi
    } >>"$log" 2>&1

    if [[ -x "$TMP_DIR/agent.sh" ]]; then
        blog "fetch_package: OK (agent.sh extracted into ${TMP_DIR})"
        return 0
    fi
    # Distinguish a failed download from a failed extraction for the log.
    if [[ -s "$TMP_DIR/linux-agent.tar.gz" ]]; then
        blog "fetch_package: FAILED - archive present but extraction produced no agent.sh"
    else
        blog "fetch_package: FAILED - download unsuccessful"
    fi
    FATAL_ERROR=1
    return 1
}

copy_output() {
    [[ -d "$TMP_DIR/output" ]] || return 0
    mkdir -p "$START_DIR/output" 2>/dev/null || return 0
    cp -R "$TMP_DIR/output/." "$START_DIR/output/" 2>/dev/null || true
}

# ------------------------------------------------------------
# Cleanup
# ------------------------------------------------------------
cleanup() {
    # Capture the REAL exit status first - any command below would clobber $?.
    local _rc=$?
    trap - EXIT INT TERM WINCH

    [[ -n "$AGENT_PID" ]] && kill "$AGENT_PID" 2>/dev/null
    exec 9<&- 2>/dev/null
    exec 8>&- 2>/dev/null
    [[ -n "$IN_FIFO" && -f "$IN_FIFO" ]] && rm -f "$IN_FIFO" 2>/dev/null
    [[ -n "$FIFO" && -f "$FIFO" ]] && rm -f "$FIFO" 2>/dev/null

    # Interrupted atomic downloads leave <name>.tmp behind - never the real
    # package - so sweep them before the workspace is wiped.
    if [[ -n "${AGENT_DIR}" && -d "${AGENT_DIR}" ]]; then
        rm -f "${AGENT_DIR}"/*.tmp 2>/dev/null

        # The TUI debug trace is a development aid, not operator data: delete
        # it so it cannot accumulate on a production server (the *.log sweep
        # below would otherwise keep it, because it is a log file too).
        rm -f "${DBG_LOG}" 2>/dev/null
    fi

    if [[ "${IS_TTY:-0}" == "1" ]]; then
        # Restore the terminal only when /dev/tty is actually usable.
        if { : </dev/tty; } 2>/dev/null; then
            # Restore mouse reporting FIRST, then cursor/wrap/alt-screen.
            # Without ?1000l/?1006l the shell would keep receiving mouse
            # escape sequences after we exit.
            if command -v tput >/dev/null 2>&1; then
                tput rmcup 2>/dev/null >/dev/tty || true
            fi
            printf '\e[?1000l\e[?1006l\e[r\e[?7h\e[?25h\e[0m\e[?1049l' 2>/dev/null >/dev/tty
            [[ -n "$STTY_SAVE" ]] && stty "$STTY_SAVE" 2>/dev/null </dev/tty
            stty sane 2>/dev/null </dev/tty
        fi
    fi

    # Wipe the working tree, but NEVER the operator's data.
    #
    # PERSISTENT (must survive every run):
    #   ${AGENT_DIR}/ssl/       generated certificates
    #   ${AGENT_DIR}/backups/   IceWarp backups
    #   ${AGENT_DIR}/config/    agent settings (console_sni.conf, admin_ips.conf)
    #   ${AGENT_DIR}/*.tar.gz   cached installers
    #   ${AGENT_DIR}/*.log      agent logs
    # DISPOSABLE (safe to delete): tmp/ and every extracted installer tree.
    if [[ -n "${AGENT_DIR}" && -d "${AGENT_DIR}" ]]; then
        blog "=== bootstrap end (rc=${_rc}) ==="
        find "${AGENT_DIR}" -mindepth 1 -maxdepth 1 -type d ! -name 'ssl' ! -name 'backups' ! -name 'config' ! -name 'fw' -exec rm -rf {} + 2>/dev/null
        find "${AGENT_DIR}" -mindepth 1 -maxdepth 1 -type f -name '*.tmp' -delete 2>/dev/null
        find "${AGENT_DIR}" -mindepth 1 -maxdepth 1 -type f ! -name '*.log' ! -name '*.tar.gz' ! -name '.sys_profile' -delete 2>/dev/null
    fi
    TMP_DIR=""
    return 0
}

# ------------------------------------------------------------
# TUI
# ------------------------------------------------------------
tui_init() {
    # Create /root/agent + tmp/ BEFORE anything else, so the log and every
    # later download/extraction has a home.
    if ! init_workdir; then
        printf 'ERROR: cannot create the working directory %s\n' "${AGENT_DIR}" >&2
        return 1
    fi
    if [[ "${AGENT_TUI_DEBUG:-0}" == "1" ]]; then
        : >"$DBG_LOG" 2>/dev/null
    fi
    dbg "=== TUI start (bash ${BASH_VERSION}) ==="

    # Enter the alternate screen buffer, written straight to /dev/tty so it
    # cannot be swallowed by a redirected stdout. tput smcup first (portable),
    # then the raw escape as an unconditional fallback: the shell prompt and
    # the window title must never be visible behind the TUI.
    { command -v tput >/dev/null 2>&1 && tput smcup; } 2>/dev/null >/dev/tty || true
    printf '\e[?1049h' >/dev/tty
    # Wipe the alternate buffer and home the cursor.
    printf '\e[2J\e[H' >/dev/tty
    printf '\e[3J' >/dev/tty
    # \e[r resets any DECSTBM scroll region a previous program may have left
    # set; a stale region makes writes scroll instead of overwrite in place.
    printf '\e[r' >/dev/tty
    printf '\e[?1049h\e[?7l\e[?25l' >/dev/tty
    # Mouse: ?1000 = button events, ?1006 = SGR extended coordinates, which
    # is what lets us parse wheel up (?64) / down (?65) reliably.
    printf '\e[?1000h\e[?1006h' >/dev/tty
    # Explicit non-canonical mode: one byte per read, no echo, no line
    # buffering. This is what makes j/k/Enter work without a newline.
    stty -icanon -echo min 1 time 0 2>/dev/null </dev/tty

    get_size
    dbg "terminal ${T_COLS}x${T_LINES}"
    read_stats
    LAST_STATS=$SECONDS
    STATUS_MSG="Detecting system"
    render_frame
    RENDER_NEEDED=0

    detect_system
    build_menu

    # With IceWarp installed we need the target version at startup, otherwise
    # the header has nothing to compare against and the stale-version warning
    # can never fire. This loads only the small VERSION file (no tarball).
    if (( IW_INSTALLED == 1 )) && [[ -z "${TARGET_VERSION}" ]]; then
        STATUS_MSG="Loading VERSION..."
        render_stats_only
        load_target_only || true
        build_menu
    fi

    # NO download happens at startup. The agent package is fetched lazily by
    # ensure_agent() the first time an action actually needs it.
    STATUS_MSG="Ready"
    add_output_line "[INFO] ${OS_NAME} ${OS_VERSION} | IceWarp: ${IW_VERSION} | Path: ${IW_PATH}"
    if (( IW_INSTALLED == 0 )); then
        add_output_line "[INFO] IceWarp is not installed - choose option 2 to install it."
    fi
    add_output_line "[INFO] j/k or arrows to move, Enter to run, q to quit."
    RENDER_NEEDED=1
    render_frame
    RENDER_NEEDED=0
    return 0
}

tui_loop() {
    local key="" rc=0
        while [[ "${QUIT:-0}" == "0" ]]; do
        if [[ "${WINCH_FLAG:-0}" == "1" ]]; then
            WINCH_FLAG=0
            get_size
            RENDER_NEEDED=1
        fi

        if (( SECONDS - LAST_STATS >= REFRESH_SECS )); then
            LAST_STATS=$SECONDS
            read_stats
            if [[ "${RENDER_NEEDED:-0}" == "0" ]]; then
                render_stats_only     # repaint the header only: no flicker
            fi
        fi

        if [[ "${RENDER_NEEDED:-0}" == "1" ]]; then
            RENDER_NEEDED=0
            SCROLL_NEEDED=0
            render_frame
        elif [[ "${SCROLL_NEEDED:-0}" == "1" ]]; then
            SCROLL_NEEDED=0
            render_output_pane      # cheap: only the right pane
        fi

        IFS= read -rsn1 -t 1 key </dev/tty
        rc=$?
        if (( rc == 0 )); then
            handle_key "$key"
            drain_pending_keys      # coalesce queued wheel/click events
        elif (( rc > 128 )); then
            # 1s tick (no key pressed): blink the stale-version warning.
            # Only the header is repainted, so the panes never flicker.
            if (( VERSION_STALE == 1 )); then
                BLINK_ON=$(( 1 - BLINK_ON ))
                if [[ "${RENDER_NEEDED:-0}" == "0" ]]; then
                    render_stats_only
                fi
            fi
            continue
        else
            break
        fi
    done
}

# ------------------------------------------------------------
# Headless path
# ------------------------------------------------------------
headless() {
    local -a args=("$@")
    local rc=0
    (( ${#args[@]} )) || args=(--report)

    if ! init_workdir; then
        printf 'ERROR: cannot create the working directory %s\n' "${AGENT_DIR}" >&2
        return 1
    fi

    printf '[bootstrap] downloading package...\n' >&2
    if ! fetch_package; then
        printf '[bootstrap] download/extract failed\n' >&2
        printf '[bootstrap] see %s\n' "${LOG_FILE}" >&2
        return 1
    fi

    printf '[bootstrap] running ./agent.sh %s\n' "${args[*]}" >&2
    ( cd "$TMP_DIR" && LC_ALL="$ORIG_LC_ALL" ./agent.sh "${args[@]}" ) </dev/null
    rc=$?

    copy_output
    printf '[bootstrap] reports in %s\n' "$REPORT_DIR" >&2
    return "$rc"
}

# ------------------------------------------------------------
# Entry point
# ------------------------------------------------------------
main() {
    START_DIR="$(pwd)"
    # agent.sh writes its final artifacts here (persistent, survives cleanup)
    REPORT_DIR="${HEALTH_AGENT_OUTPUT_DIR:-${HOME:-/root}/output}"

    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    if (( $# > 0 )) || [[ ! -t 1 ]] || [[ ! -r /dev/tty ]]; then
        local hrc=0
        headless "$@" || hrc=$?
        return "$hrc"
    fi

    IS_TTY=1
    STTY_SAVE="$(stty -g 2>/dev/null </dev/tty || true)"
    trap 'WINCH_FLAG=1' WINCH        # flag only - never render from the trap

    if ! tui_init; then
        return 1
    fi
    tui_loop
    copy_output

    # A fatal error during the session (package could not be fetched or
    # extracted) must be reflected in the exit status, not hidden behind rc=0.
    if [[ "${FATAL_ERROR:-0}" == "1" ]]; then
        return 1
    fi
    return 0
}

[[ "${HEALTH_AGENT_NO_MAIN:-0}" == "1" ]] || main "$@"
