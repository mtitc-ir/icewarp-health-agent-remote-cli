#!/bin/bash
# ============================================================
# Focused regression test: menu 9 (proxy_first_apply) must not
# move IceWarp off ports 80/443 when Nginx is not installed.
# ============================================================
set -u
. "$(dirname "${BASH_SOURCE[0]}")/../lib/harness.sh"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/pf-guard.XXXXXX")" || { echo "mktemp failed" >&2; exit 1; }
export AGENT_DIR="$TMP/agent"
export HEALTH_AGENT_DIR="$TMP/agent"
mkdir -p "$AGENT_DIR" || exit 1
export HEALTH_AGENT_NO_MAIN=1
load_bootstrap
TMP_DIR="$TMP"
LOG_FILE=""

ORIG_PATH="$PATH"

reset_case() {
    LOG_BUFFER=()
    SHOW_PANE_LAST=""
    SVC_LAST=0
    SANITIZE_CALLS=0
    MOVE_CALLS=0
    FW_CALLS=0
    CFG_CALLS=0
    show_pane() { SHOW_PANE_LAST="${1:-}"; }
    read_one_key() { printf '1'; }
    nginx_bind_ip() { printf '192.0.2.10'; }
    nginx_running() { return 1; }
    _nginx_sanitize_port80() { SANITIZE_CALLS=$(( SANITIZE_CALLS + 1 )); return 1; }
    _icewarp_move_web_ports() { MOVE_CALLS=$(( MOVE_CALLS + 1 )); return 1; }
    _fw_close_internal_web() { FW_CALLS=$(( FW_CALLS + 1 )); return 1; }
    configure_nginx() { CFG_CALLS=$(( CFG_CALLS + 1 )); return 1; }
}

out_has() {
    local _l=""
    for _l in "${LOG_BUFFER[@]}"; do
        [[ "$_l" == *"$1"* ]] && return 0
    done
    return 1
}

suite_begin "legacy/proxy_first_guard"

# Case 1: nginx missing -> refuse immediately, touch nothing
reset_case
EMPTY_BIN="$TMP/empty-bin"
mkdir -p "$EMPTY_BIN"
PATH="$EMPTY_BIN"
command() {
    if [[ "${1:-}" == "-v" && "${2:-}" == "nginx" ]]; then
        return 1
    fi
    builtin command "$@"
}
proxy_first_apply >/dev/null 2>&1; _rc=$?
unset -f command
PATH="$ORIG_PATH"

assert_eq "missing nginx: returns 1" "$_rc" "1"
assert_true "missing nginx: explains Nginx is not installed" "$(out_has 'Nginx is not installed' && echo y)"
assert_true "missing nginx: states exact install order" "$(out_has '10) Install ModSecurity -> 11) Configure ModSecurity -> 12) Install Nginx' && echo y)"
assert_eq "missing nginx: does not sanitize port 80" "$SANITIZE_CALLS" "0"
assert_eq "missing nginx: does not move IceWarp ports" "$MOVE_CALLS" "0"
assert_eq "missing nginx: does not modify firewall" "$FW_CALLS" "0"
assert_eq "missing nginx: does not call configure_nginx" "$CFG_CALLS" "0"
assert_eq "missing nginx: shows status message" "$SHOW_PANE_LAST" "Nginx not installed"

# Case 2: nginx present -> passes guard into step 1 (_nginx_sanitize_port80)
reset_case
STUB_BIN="$TMP/stub-bin"
mkdir -p "$STUB_BIN"
printf '#!/bin/sh\nexit 0\n' > "$STUB_BIN/nginx"
chmod +x "$STUB_BIN/nginx"
PATH="$STUB_BIN:$ORIG_PATH"
proxy_first_apply >/dev/null 2>&1; _rc=$?
PATH="$ORIG_PATH"

assert_eq "nginx present: passes guard into sanitize step" "$SANITIZE_CALLS" "1"
assert_true "nginx present: does not emit Nginx-not-installed failure" "$(! out_has 'Nginx is not installed' && echo y)"

suite_end
_rc=$?
rm -rf "$TMP"
exit "$_rc"
