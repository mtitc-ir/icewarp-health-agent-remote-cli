#!/bin/bash
# ============================================================
# Anti-Spam Live disable / Cyren removal (Bootstrap TUI item 17).
#
# Every case uses a throwaway IW_ROOT. tool.sh, systemctl, the process table,
# signals and the wait helper are mocks/fixtures: no real IceWarp directory,
# process, unit or /opt/icewarp path is touched.
# ============================================================
set -u
. "$(dirname "${BASH_SOURCE[0]}")/../lib/harness.sh"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/cyren-suite.XXXXXX")" || { echo "mktemp failed" >&2; exit 1; }
export AGENT_DIR="$TMP/agent"
export HEALTH_AGENT_DIR="$TMP/agent"
mkdir -p "$AGENT_DIR" || exit 1
export HEALTH_AGENT_NO_MAIN=1
load_bootstrap
TMP_DIR="$TMP"
LOG_FILE=""

# ---- mock tool.sh ---------------------------------------------------------
cat > "$TMP/mock-tool.sh" <<'TOOL'
#!/bin/sh
root="$(cd "$(dirname "$0")" && pwd)"
case_dir="$(dirname "$root")"
printf '%s\n' "$*" >> "$case_dir/tool_calls"
cmd="${1:-}"
shift 2>/dev/null || true
if [ "$cmd" = "get" ] && [ "${1:-}" = "system" ]; then
    key="${2:-}"
    if [ -f "$case_dir/read_fail" ]; then
        printf 'Property %s not found\n' "$key"
        exit 0
    fi
    if [ -f "$case_dir/legacy_only" ] && [ "$key" = "C_AS_Live_Enable" ]; then
        printf 'Property %s not found\n' "$key"
        exit 0
    fi
    if [ -f "$case_dir/legacy_only" ] && [ "$key" != "C_AS_CommTouch" ]; then
        printf 'Property %s not found\n' "$key"
        exit 0
    fi
    printf '%s: %s\n' "$key" "$(cat "$case_dir/live_value" 2>/dev/null)"
    exit 0
fi
if [ "$cmd" = "set" ] && [ "${1:-}" = "system" ]; then
    key="${2:-}"
    val="${3:-}"
    if [ -f "$case_dir/set_fail" ]; then
        printf 'Settings save problem\n' >&2
        exit 1
    fi
    if [ -f "$case_dir/legacy_only" ] && [ "$key" = "C_AS_Live_Enable" ]; then
        printf 'Settings save problem\n' >&2
        exit 1
    fi
    if [ ! -f "$case_dir/set_ignore" ]; then
        printf '%s' "$val" > "$case_dir/live_value"
    fi
    printf 'Settings saved\n'
    exit 0
fi
printf 'unsupported mock tool call: %s\n' "$*" >&2
exit 1
TOOL
chmod +x "$TMP/mock-tool.sh" || exit 1

# ---- mocks that read the current case's state -----------------------------
# The mock below replaces the real /proc scanner in this shell; keep its body
# so one case can still exercise the real parser against a fixture directory.
_CYREN_SCAN_ROWS_BODY="$(declare -f _cyren_scan_rows | tail -n +2)"
CASE=""
ROOT=""
CONFIRM_RC=1
CONFIRM_CALLS=0
CONFIRM_PROMPT=""
SHOW_PANE_LAST=""

tui_confirm() {
    CONFIRM_CALLS=$(( CONFIRM_CALLS + 1 ))
    CONFIRM_PROMPT="${1:-}"
    return "${CONFIRM_RC:-1}"
}

show_pane() {
    SHOW_PANE_LAST="${1:-}"
    return 0
}

systemctl() {
    printf '%s\n' "$*" >> "$CASE/systemctl_calls"
    case "${1:-}" in
        list-unit-files|list-units)
            cat "$CASE/units_list" 2>/dev/null
            return 0 ;;
        disable)
            if [[ -f "$CASE/systemctl_disable_fail" ]]; then
                printf 'Failed to disable unit\n' >&2
                return 1
            fi
            return 0 ;;
        is-active)
            if [[ -f "$CASE/systemctl_active" ]]; then
                printf 'active\n'
            else
                printf 'inactive\n'
            fi
            return 0 ;;
        is-enabled)
            if [[ -f "$CASE/systemctl_enabled" ]]; then
                cat "$CASE/systemctl_enabled"
            else
                printf 'disabled\n'
            fi
            return 0 ;;
        *) return 0 ;;
    esac
}

_cyren_scan_rows() {
    [[ -f "$CASE/procs" ]] && cat "$CASE/procs"
    return 0
}

_cyren_signal() {
    local _pid="${1:-}" _sig="${2:-}"
    printf '%s %s\n' "$_sig" "$_pid" >> "$CASE/signals"
    if [[ -f "$CASE/ignore_${_sig}" ]]; then
        return 0
    fi
    if [[ -f "$CASE/procs" && -n "$_pid" ]]; then
        awk -F '\t' -v p="$_pid" '$1 != p' "$CASE/procs" > "$CASE/procs.new" 2>/dev/null || true
        mv "$CASE/procs.new" "$CASE/procs" 2>/dev/null || true
    fi
    return 0
}

_cyren_dir_dependents() {
    [[ -f "$CASE/dependents" ]] && cat "$CASE/dependents"
    return 0
}

_cyren_is_mountpoint() {
    [[ -f "$CASE/mountpoint" ]]
}

# ---- helpers ---------------------------------------------------------------
new_case() {
    CASE="$(mktemp -d "$TMP/case.XXXXXX")" || return 1
    ROOT="$CASE/icewarp"
    mkdir -p "$ROOT/cyren" || return 1
    cp "$TMP/mock-tool.sh" "$ROOT/tool.sh" || return 1
    chmod +x "$ROOT/tool.sh" || return 1
    printf '1' > "$CASE/live_value"
    : > "$CASE/procs"
    : > "$CASE/signals"
    : > "$CASE/tool_calls"
    : > "$CASE/systemctl_calls"
    : > "$CASE/units_list"
    IW_ROOT="$ROOT"
    CONFIRM_RC=0
    CONFIRM_CALLS=0
    CONFIRM_PROMPT=""
    SHOW_PANE_LAST=""
    LOG_BUFFER=()
    _cyren_wait_tick() { return 0; }
    return 0
}

out_has() {
    local _l=""
    for _l in "${LOG_BUFFER[@]}"; do
        [[ "$_l" == *"$1"* ]] && return 0
    done
    return 1
}

line_count() {
    local _f="$1" _n=""
    _n="$(wc -l < "$_f" 2>/dev/null | tr -d '[:space:]')"
    printf '%s' "${_n:-0}"
}

procs_with() {
    local _n=""
    _n="$(grep -c -- "$1" "$CASE/procs" 2>/dev/null || true)"
    printf '%s' "${_n:-0}"
}

suite_begin "legacy/antispam_live_cyren"

# ---- 1. menu wiring and pure predicates ------------------------------------
_idx=-1
for (( _i=0; _i<${#MENU_ACTIONS[@]}; _i++ )); do
    if [[ "${MENU_ACTIONS[_i]}" == "antispam_cyren" ]]; then _idx=$_i; break; fi
done
assert_eq "menu exposes a dedicated Anti-Spam/Cyren step" "$_idx" "16"
assert_eq "menu label names the step clearly" "${MENU_LABELS[_idx]:-}" "Disable Anti-Spam Live / Cyren"
assert_eq "menu labels and actions stay aligned" "${#MENU_LABELS[@]}" "${#MENU_ACTIONS[@]}"
assert_eq "activate dispatches through the mouse-safe wrapper" \
    "$(grep -cF 'antispam_cyren) run_with_mouse_off action_disable_antispam_live ;;' bootstrap.sh)" "1"

assert_eq "ctasd by process name is Cyren" \
    "$(_cyren_is_ours ctasd /opt/icewarp/cyren/ctasd /opt/icewarp/cyren && echo yes || echo no)" "yes"
assert_eq "ctipd by process name is Cyren" \
    "$(_cyren_is_ours ctipd /opt/icewarp/cyren/ctipd /opt/icewarp/cyren && echo yes || echo no)" "yes"
assert_eq "a process executable inside the Cyren directory is Cyren" \
    "$(_cyren_is_ours helper /opt/icewarp/cyren/helper /opt/icewarp/cyren && echo yes || echo no)" "yes"
assert_eq "a prefix-collision directory is not Cyren" \
    "$(_cyren_is_ours helper /opt/icewarp/cyren2/helper /opt/icewarp/cyren && echo yes || echo no)" "no"
assert_eq "Sophos savdid is never a Cyren process" \
    "$(_cyren_is_ours savdid /opt/icewarp/sophos/savdid /opt/icewarp/cyren && echo yes || echo no)" "no"
assert_eq "the IceWarp core process is never a Cyren process" \
    "$(_cyren_is_ours icewarp /opt/icewarp/icewarp /opt/icewarp/cyren && echo yes || echo no)" "no"

assert_eq "ctasd.service is a Cyren unit" "$(_cyren_unit_is_ours ctasd.service && echo yes || echo no)" "yes"
assert_eq "ctipd.service is a Cyren unit" "$(_cyren_unit_is_ours ctipd.service && echo yes || echo no)" "yes"
assert_eq "icewarp-cyren.service is a Cyren unit" "$(_cyren_unit_is_ours icewarp-cyren.service && echo yes || echo no)" "yes"
assert_eq "icewarp-sophos.service is not a Cyren unit" "$(_cyren_unit_is_ours icewarp-sophos.service && echo yes || echo no)" "no"
assert_eq "icewarp.service is not a Cyren unit" "$(_cyren_unit_is_ours icewarp.service && echo yes || echo no)" "no"
assert_eq "the core icewarpd unit is not a Cyren unit" "$(_cyren_unit_is_ours icewarpd.service && echo yes || echo no)" "no"

for _case in "0:off" "false:off" "FALSE:off" "off:off" "no:off" "1:on" "true:on" "TRUE:on" "on:on" "yes:on" ":unknown" "2:unknown" "maybe:unknown"; do
    _v="${_case%%:*}"
    _want="${_case#*:}"
    assert_eq "Anti-Spam Live value '$_v' classifies as $_want" "$(_cyren_as_live_state "$_v")" "$_want"
done

# ---- 2. directory already absent -------------------------------------------
new_case
rm -rf "$ROOT/cyren"
action_disable_antispam_live >/dev/null 2>&1; _rc=$?
assert_eq "absent directory: completes without error" "$_rc" "0"
assert_eq "absent directory: no confirmation is asked" "$CONFIRM_CALLS" "0"
assert_true "absent directory: reported as already absent" "$(out_has 'already absent' && echo y)"
assert_eq "absent directory: tool.sh is not consulted" "$(line_count "$CASE/tool_calls")" "0"
assert_eq "absent directory: Anti-Spam setting untouched" "$(cat "$CASE/live_value")" "1"
assert_eq "absent directory: no service action" "$(line_count "$CASE/systemctl_calls") $(line_count "$CASE/signals")" "0 0"

# ---- 3. user declines confirmation -----------------------------------------
new_case
printf '1234\tctasd\t%s/cyren/ctasd\n' "$ROOT" > "$CASE/procs"
printf 'ctasd.service enabled enabled\n' > "$CASE/units_list"
CONFIRM_RC=1
action_disable_antispam_live >/dev/null 2>&1; _rc=$?
assert_eq "declined: returns cancelled" "$_rc" "2"
assert_eq "declined: exactly one confirmation asked" "$CONFIRM_CALLS" "1"
assert_true "declined: prompt names the directory" "$([[ "$CONFIRM_PROMPT" == *"$ROOT/cyren"* ]] && echo y)"
assert_true "declined: directory remains" "$([[ -d "$ROOT/cyren" ]] && echo y)"
assert_eq "declined: Anti-Spam Live setting unchanged" "$(cat "$CASE/live_value")" "1"
assert_eq "declined: tool.sh never called" "$(line_count "$CASE/tool_calls")" "0"
assert_eq "declined: no process signalled" "$(line_count "$CASE/signals")" "0"
assert_eq "declined: systemctl never called" "$(line_count "$CASE/systemctl_calls")" "0"
assert_eq "declined: process table untouched" "$(procs_with 1234)" "1"
assert_true "declined: says nothing was changed" "$(out_has 'no setting, service or file was changed' && echo y)"

# ---- 4. path exists but is not a plain directory ----------------------------
new_case
rm -rf "$ROOT/cyren"
printf 'not a directory' > "$ROOT/cyren"
action_disable_antispam_live >/dev/null 2>&1; _rc=$?
assert_eq "non-directory: fails closed" "$_rc" "1"
assert_true "non-directory: reported" "$(out_has 'is not a directory' && echo y)"
assert_eq "non-directory: file left in place" "$(cat "$ROOT/cyren")" "not a directory"
assert_eq "non-directory: no confirmation" "$CONFIRM_CALLS" "0"
assert_eq "non-directory: tool.sh untouched" "$(line_count "$CASE/tool_calls")" "0"

# ---- 5. already disabled: no write, but services stopped and dir removed ----
new_case
printf '0' > "$CASE/live_value"
printf '4242\tctasd\t%s/cyren/ctasd\n' "$ROOT" > "$CASE/procs"
printf 'icewarp-cyren.service disabled -\n' > "$CASE/units_list"
action_disable_antispam_live >/dev/null 2>&1; _rc=$?
assert_eq "already disabled: succeeds" "$_rc" "0"
assert_eq "already disabled: setting is not modified" "$(cat "$CASE/live_value")" "0"
assert_eq "already disabled: no set command issued" "$(grep -c '^set ' "$CASE/tool_calls" || true)" "0"
assert_true "already disabled: says not modified" "$(out_has 'already disabled' && out_has 'not modified' && echo y)"
assert_eq "already disabled: Cyren unit disabled" "$(grep -c '^disable --now icewarp-cyren.service$' "$CASE/systemctl_calls" || true)" "1"
assert_eq "already disabled: Cyren process stopped" "$(grep -c '^TERM 4242$' "$CASE/signals" || true)" "1"
assert_true "already disabled: directory removed after stop" "$([[ ! -e "$ROOT/cyren" ]] && echo y)"

# ---- 6. enabled: disable, stop, verify, and remove; Sophos untouched --------
new_case
printf '1' > "$CASE/live_value"
mkdir -p "$ROOT/sophos"
printf 'sophos-binary' > "$ROOT/sophos/savdid"
printf 'bin' > "$ROOT/cyren/ctasd"
printf 'bin' > "$ROOT/cyren/ctipd"
{
    printf '4242\tctasd\t%s/cyren/ctasd\n' "$ROOT"
    printf '4243\tctipd\t%s/cyren/ctipd\n' "$ROOT"
    printf '5555\tsavdid\t%s/sophos/savdid\n' "$ROOT"
} > "$CASE/procs"
{
    printf 'icewarp.service loaded active running IceWarp server\n'
    printf 'icewarp-sophos.service loaded active running IceWarp Sophos antivirus service\n'
    printf 'ctasd.service loaded active running Cyren anti-spam\n'
    printf 'ctipd.service loaded active running Cyren IP reputation\n'
    printf 'icewarp-cyren.service loaded inactive dead Cyren\n'
} > "$CASE/units_list"
action_disable_antispam_live >/dev/null 2>&1; _rc=$?
assert_eq "enabled: completes successfully" "$_rc" "0"
assert_eq "enabled: exact API key set to 0" "$(cat "$CASE/live_value")" "0"
assert_eq "enabled: wrote the checklist property once" \
    "$(grep -c '^set system C_AS_Live_Enable 0$' "$CASE/tool_calls" || true)" "1"
assert_true "enabled: read back for verification" \
    "$([[ "$(grep -c '^get system C_AS_Live_Enable$' "$CASE/tool_calls" || true)" -ge 3 ]] && echo y)"
assert_eq "enabled: no unrelated property read or written" \
    "$(grep -vcE ' (C_AS_Live_Enable|C_AS_CommTouch)( |$)' "$CASE/tool_calls" || true)" "0"
assert_true "enabled: disable verified" "$(out_has 'Anti-Spam Live disabled and verified' && echo y)"
assert_eq "enabled: both Cyren processes received SIGTERM" \
    "$(grep -cE '^TERM (4242|4243)$' "$CASE/signals" || true)" "2"
assert_eq "enabled: no SIGKILL was needed" "$(grep -c '^KILL ' "$CASE/signals" || true)" "0"
assert_eq "enabled: Sophos process was never signalled" \
    "$(grep -c '5555' "$CASE/signals" || true)" "0"
assert_eq "enabled: Sophos process still present" "$(procs_with savdid)" "1"
assert_true "enabled: Sophos binary untouched" "$([[ -f "$ROOT/sophos/savdid" ]] && echo y)"
assert_eq "enabled: ctasd.service disabled and stopped" \
    "$(grep -c '^disable --now ctasd.service$' "$CASE/systemctl_calls" || true)" "1"
assert_eq "enabled: ctipd.service disabled and stopped" \
    "$(grep -c '^disable --now ctipd.service$' "$CASE/systemctl_calls" || true)" "1"
assert_eq "enabled: icewarp-cyren.service disabled and stopped" \
    "$(grep -c '^disable --now icewarp-cyren.service$' "$CASE/systemctl_calls" || true)" "1"
assert_eq "enabled: Sophos systemd unit never queried or disabled" \
    "$(grep -c 'icewarp-sophos.service' "$CASE/systemctl_calls" || true)" "0"
assert_eq "enabled: core icewarp.service never queried or disabled" \
    "$(grep -c ' icewarp.service' "$CASE/systemctl_calls" || true)" "0"
assert_true "enabled: Cyren directory removed" "$([[ ! -e "$ROOT/cyren" ]] && echo y)"
assert_true "enabled: post-operation verification reported" \
    "$(out_has 'Verified Anti-Spam Live is disabled' && out_has 'Verified no Cyren process' && out_has 'no longer exists' && echo y)"
assert_true "enabled: final success message" "$(out_has "Anti-Spam Live disabled and $ROOT/cyren removed" && echo y)"
assert_eq "enabled: final pane state" "$SHOW_PANE_LAST" "Cyren removed"

# idempotent second run: nothing left to do, no confirmation, no changes
: > "$CASE/tool_calls"
: > "$CASE/signals"
: > "$CASE/systemctl_calls"
CONFIRM_RC=1
action_disable_antispam_live >/dev/null 2>&1; _rc=$?
assert_eq "second run: absent directory still succeeds" "$_rc" "0"
assert_eq "second run: no additional confirmation" "$CONFIRM_CALLS" "1"
assert_eq "second run: no tool calls" "$(line_count "$CASE/tool_calls")" "0"
assert_eq "second run: no signals" "$(line_count "$CASE/signals")" "0"
assert_eq "second run: no systemctl calls" "$(line_count "$CASE/systemctl_calls")" "0"

# ---- 7. failing to disable Anti-Spam Live prevents deletion ----------------
new_case
printf '4242\tctasd\t%s/cyren/ctasd\n' "$ROOT" > "$CASE/procs"
: > "$CASE/set_fail"
action_disable_antispam_live >/dev/null 2>&1; _rc=$?
assert_eq "set failure: action fails" "$_rc" "1"
assert_eq "set failure: exact API key was attempted" \
    "$(grep -c '^set system C_AS_Live_Enable 0$' "$CASE/tool_calls" || true)" "1"
assert_eq "set failure: setting is still enabled" "$(cat "$CASE/live_value")" "1"
assert_eq "set failure: directory untouched" "$([[ -d "$ROOT/cyren" ]] && echo present || echo missing)" "present"
assert_eq "set failure: no Cyren process signalled" "$(line_count "$CASE/signals")" "0"
assert_eq "set failure: systemctl never called" "$(line_count "$CASE/systemctl_calls")" "0"
assert_true "set failure: reported as not removed" "$(out_has 'NOT removed' && echo y)"

# ---- 8. write accepted but read-back still enabled prevents deletion --------
new_case
: > "$CASE/set_ignore"
action_disable_antispam_live >/dev/null 2>&1; _rc=$?
assert_eq "unverified write: action fails" "$_rc" "1"
assert_true "unverified write: read-back failure reported" "$(out_has 'did not read back disabled' && echo y)"
assert_eq "unverified write: directory untouched" "$([[ -d "$ROOT/cyren" ]] && echo present || echo missing)" "present"
assert_eq "unverified write: no process signalled" "$(line_count "$CASE/signals")" "0"

# ---- 9. Anti-Spam Live property cannot be identified ------------------------
new_case
: > "$CASE/read_fail"
action_disable_antispam_live >/dev/null 2>&1; _rc=$?
assert_eq "unknown property: action fails" "$_rc" "1"
assert_eq "unknown property: both documented keys were probed" \
    "$(grep -cE '^get system (C_AS_Live_Enable|C_AS_CommTouch)$' "$CASE/tool_calls" || true)" "2"
assert_eq "unknown property: nothing was written" "$(grep -c '^set ' "$CASE/tool_calls" || true)" "0"
assert_eq "unknown property: directory untouched" "$([[ -d "$ROOT/cyren" ]] && echo present || echo missing)" "present"
assert_eq "unknown property: no service touched" "$(line_count "$CASE/signals") $(line_count "$CASE/systemctl_calls")" "0 0"
assert_true "unknown property: blocker reported" "$(out_has 'Could not read Anti-Spam Live' && out_has 'NOT removed' && echo y)"

# ---- 10. unrecognised property value is refused -----------------------------
new_case
printf 'perhaps' > "$CASE/live_value"
action_disable_antispam_live >/dev/null 2>&1; _rc=$?
assert_eq "unrecognised value: action fails" "$_rc" "1"
assert_eq "unrecognised value: nothing written" "$(grep -c '^set ' "$CASE/tool_calls" || true)" "0"
assert_true "unrecognised value: refusal reported" "$(out_has 'unrecognised value' && echo y)"
assert_eq "unrecognised value: directory untouched" "$([[ -d "$ROOT/cyren" ]] && echo present || echo missing)" "present"

# ---- 11. documented legacy alias is used when the primary key is absent -----
new_case
: > "$CASE/legacy_only"
action_disable_antispam_live >/dev/null 2>&1; _rc=$?
assert_eq "legacy alias: action succeeds" "$_rc" "0"
assert_eq "legacy alias: primary key probed first" \
    "$(grep -c '^get system C_AS_Live_Enable$' "$CASE/tool_calls" || true)" "1"
assert_true "legacy alias: alias read back for verification" \
    "$([[ "$(grep -c '^get system C_AS_CommTouch$' "$CASE/tool_calls" || true)" -ge 3 ]] && echo y)"
assert_eq "legacy alias: set used the alias key" \
    "$(grep -c '^set system C_AS_CommTouch 0$' "$CASE/tool_calls" || true)" "1"
assert_true "legacy alias: reported" "$(out_has 'documented alias C_AS_CommTouch' && echo y)"
assert_eq "legacy alias: directory removed" "$([[ ! -e "$ROOT/cyren" ]] && echo gone || echo present)" "gone"

# ---- 12. failure to stop Cyren processes prevents deletion ------------------
new_case
printf '4242\tctasd\t%s/cyren/ctasd\n' "$ROOT" > "$CASE/procs"
: > "$CASE/ignore_TERM"
: > "$CASE/ignore_KILL"
action_disable_antispam_live >/dev/null 2>&1; _rc=$?
assert_eq "stop processes failure: action fails" "$_rc" "1"
assert_eq "stop processes failure: setting was disabled" "$(cat "$CASE/live_value")" "0"
assert_true "stop processes failure: SIGTERM and SIGKILL attempted" \
    "$(grep -q '^TERM 4242$' "$CASE/signals" && grep -q '^KILL 4242$' "$CASE/signals" && echo y)"
assert_eq "stop processes failure: process still present in fixture" "$(procs_with 4242)" "1"
assert_eq "stop processes failure: directory untouched" "$([[ -d "$ROOT/cyren" ]] && echo present || echo missing)" "present"
assert_true "stop processes failure: reported as not removed" "$(out_has 'could not be stopped' && echo y)"

# ---- 13. failure to disable a Cyren systemd unit prevents deletion ----------
new_case
printf 'ctasd.service enabled enabled\n' > "$CASE/units_list"
: > "$CASE/systemctl_disable_fail"
action_disable_antispam_live >/dev/null 2>&1; _rc=$?
assert_eq "unit disable failure: action fails" "$_rc" "1"
assert_true "unit disable failure: disable was attempted" \
    "$(grep -q '^disable --now ctasd.service$' "$CASE/systemctl_calls" && echo y)"
assert_eq "unit disable failure: no process signalled" "$(line_count "$CASE/signals")" "0"
assert_eq "unit disable failure: directory untouched" "$([[ -d "$ROOT/cyren" ]] && echo present || echo missing)" "present"
assert_true "unit disable failure: reported" "$(out_has 'Could not disable and stop systemd unit ctasd.service' && echo y)"

# ---- 14. a unit that stays enabled after disable prevents deletion ----------
new_case
printf 'ctipd.service enabled enabled\n' > "$CASE/units_list"
printf 'enabled\n' > "$CASE/systemctl_enabled"
action_disable_antispam_live >/dev/null 2>&1; _rc=$?
assert_eq "unit stays enabled: action fails" "$_rc" "1"
assert_true "unit stays enabled: reported" \
    "$(out_has 'ctipd.service is still active or enabled' && echo y)"
assert_eq "unit stays enabled: no process signalled" "$(line_count "$CASE/signals")" "0"
assert_eq "unit stays enabled: directory untouched" "$([[ -d "$ROOT/cyren" ]] && echo present || echo missing)" "present"

# ---- 15. another live process still uses files under the directory ----------
new_case
printf 'pid 999 maps %s/libctip.so\n' "$ROOT/cyren" > "$CASE/dependents"
action_disable_antispam_live >/dev/null 2>&1; _rc=$?
assert_eq "live dependency: action fails" "$_rc" "1"
assert_true "live dependency: reported with the directory kept" \
    "$(out_has 'still referenced by a running process' && out_has 'NOT removed' && echo y)"
assert_eq "live dependency: directory untouched" "$([[ -d "$ROOT/cyren" ]] && echo present || echo missing)" "present"
assert_eq "live dependency: no removal happened" "$(ls -A "$ROOT/cyren" | wc -l | tr -d '[:space:]')" "0"

# ---- 16. a mount point is refused ------------------------------------------
new_case
: > "$CASE/mountpoint"
action_disable_antispam_live >/dev/null 2>&1; _rc=$?
assert_eq "mount point: action fails" "$_rc" "1"
assert_true "mount point: refusal reported" "$(out_has 'is a mount point' && echo y)"
assert_eq "mount point: directory untouched" "$([[ -d "$ROOT/cyren" ]] && echo present || echo missing)" "present"

# ---- 17. a respawn after stop is detected before deletion -------------------
new_case
printf '4242\tctasd\t%s/cyren/ctasd\n' "$ROOT" > "$CASE/procs"
_cyren_wait_tick() {
    if [[ -s "$CASE/signals" ]]; then
        local _n=0
        [[ -f "$CASE/ticks" ]] && _n="$(cat "$CASE/ticks")"
        _n=$(( _n + 1 ))
        printf '%s' "$_n" > "$CASE/ticks"
        if (( _n == 2 )); then
            printf '7777\tctasd\t%s/cyren/ctasd\n' "$ROOT" >> "$CASE/procs"
        fi
    fi
    return 0
}
action_disable_antispam_live >/dev/null 2>&1; _rc=$?
assert_eq "respawn: action fails" "$_rc" "1"
assert_true "respawn: reported as started again" "$(out_has 'started again after being stopped' && echo y)"
assert_eq "respawn: directory untouched" "$([[ -d "$ROOT/cyren" ]] && echo present || echo missing)" "present"
assert_true "respawn: reported as not removed" "$(out_has 'NOT removed' && echo y)"

# ---- 18. missing tool.sh is a blocker, not a deletion ------------------------
new_case
rm -f "$ROOT/tool.sh"
action_disable_antispam_live >/dev/null 2>&1; _rc=$?
assert_eq "missing tool: action fails" "$_rc" "1"
assert_true "missing tool: reported" "$(out_has 'tool.sh not found' && echo y)"
assert_eq "missing tool: directory untouched" "$([[ -d "$ROOT/cyren" ]] && echo present || echo missing)" "present"
assert_eq "missing tool: no process or unit touched" "$(line_count "$CASE/signals") $(line_count "$CASE/systemctl_calls")" "0 0"

# ---- 19. unsafe root is refused --------------------------------------------
new_case
IW_ROOT="/"
action_disable_antispam_live >/dev/null 2>&1; _rc=$?
assert_eq "unsafe root: action fails" "$_rc" "1"
assert_true "unsafe root: refusal reported" "$(out_has 'Refusing unsafe IceWarp root' && echo y)"
assert_eq "unsafe root: no tool consulted" "$(line_count "$CASE/tool_calls")" "0"

# ---- 20. the /proc scan is silent when a process exits mid-scan ------------
new_case
eval "_cyren_scan_rows_real() ${_CYREN_SCAN_ROWS_BODY}"
_fp="$CASE/fakeproc"
mkdir -p "$_fp/111" "$_fp/222" "$_fp/333" "$_fp/444"
printf 'ctasd\n' > "$_fp/111/comm"
printf '111 (ctasd) S 1 2 3\n' > "$_fp/111/stat"
printf 'slow\n' > "$_fp/222/comm"          # stat gone: exited between the reads
printf 'zombie\n' > "$_fp/333/comm"
printf '333 (zombie) Z 1 2 3\n' > "$_fp/333/stat"
                                    # 444 vanished before comm could be read
_rows="$(_cyren_scan_rows_real "$_fp" 2>"$CASE/scan.err")"
assert_eq "proc scan: a live process is reported" "$(printf '%s\n' "$_rows" | grep -c '^111')" "1"
assert_eq "proc scan: a zombie is skipped" "$(printf '%s\n' "$_rows" | grep -c '^333')" "0"
assert_eq "proc scan: a process that exits mid-scan is silent" \
    "$(wc -c < "$CASE/scan.err" | tr -d '[:space:]')" "0"

rm -rf "$TMP"
suite_end
exit $?