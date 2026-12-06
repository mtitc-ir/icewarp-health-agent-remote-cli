#!/bin/bash
# ============================================================
# OWNERSHIP CLASSIFICATION and OPERATOR GUIDANCE.
#
# Two defects these cases exist to prevent:
#
#   1. Telling an operator to "rm -rf active.lock". Correct for the mkdir
#      fallback, catastrophic for a flock target: unlinking the file lets the
#      next process lock a DIFFERENT inode while the current holder still holds
#      the old one, so both believe they own it.
#
#   2. Calling every unverifiable owner "abandoned". An empty owner line exists
#      for an instant between taking a flock and writing its metadata; it is
#      UNKNOWN, not dead, and the wording decides what an operator does next.
#
# Both implementations are covered: the main one directly, the generated
# watchdog through its own extracted lock functions.
# ============================================================
set -u
. "$(dirname "${BASH_SOURCE[0]}")/../lib/harness.sh"
. "$TESTS_DIR/lib/sandbox.sh"

sandbox_init || { echo "sandbox_init failed" >&2; exit 1; }
load_bootstrap

suite_begin "firewall/lock_ownership"

# a pid that cannot exist, so /proc/<pid> is absent and it is provably reaped:
# no reuse race, no dependence on how quickly this host reaps
DEADPID=4194303

# NOT a function returning via $( ): the state is a GLOBAL, so it must be read
# in the caller's shell, not in a subshell that throws it away.
classify() {
    _fw_lock_owner_state "$1"
    CLASS_RC=$?
}

# ---------------------------------------------------------------- ALIVE
L="$SANDBOX/alive/active.lock"; mkdir -p "$(dirname "$L")"
mkdir -p "$L"; printf 'tok %s %s\n' "$$" "$(date +%s)" > "$L/owner"
classify "$L"
assert_eq "a live owner classifies as ALIVE" "$CLASS_RC" "0"
assert_eq "and the state string says so" "$FW_LOCK_OWNER_STATE" "ALIVE"

# ---------------------------------------------------------------- DEAD
L="$SANDBOX/dead/active.lock"; mkdir -p "$(dirname "$L")"
mkdir -p "$L"; printf 'tok %s 1700000000\n' "$DEADPID" > "$L/owner"
classify "$L"
assert_eq "a reaped owner classifies as DEAD" "$CLASS_RC" "1"
assert_eq "and the state string says so" "$FW_LOCK_OWNER_STATE" "DEAD"

# ------------------------------------- UNKNOWN: empty (flock mid-write window)
L="$SANDBOX/empty/active.lock"; mkdir -p "$(dirname "$L")"
: > "$L"
classify "$L"
assert_eq "a lock FILE with no metadata is UNKNOWN, not DEAD" "$CLASS_RC" "2"
assert_eq "and the state string says UNKNOWN" "$FW_LOCK_OWNER_STATE" "UNKNOWN"

# ------------------------------------------------- UNKNOWN: partial record
L="$SANDBOX/partial/active.lock"; mkdir -p "$(dirname "$L")"
printf 'half-a-token-no-pid\n' > "$L"
classify "$L"
assert_eq "a partial owner record classifies as UNKNOWN" "$CLASS_RC" "2"

# ------------------------------------------------- UNKNOWN: nothing there
classify "$SANDBOX/nothing/active.lock"
assert_eq "a missing lock classifies as UNKNOWN" "$CLASS_RC" "2"

# -------------------------- classification never authorises a removal
L="$SANDBOX/nodelete/active.lock"; mkdir -p "$(dirname "$L")"
mkdir -p "$L"; printf 'tok %s 1700000000\n' "$DEADPID" > "$L/owner"
assert_eq "a DEAD fallback owner is not taken over" \
    "$( _fw_lock_acquire "$L" "intruder" 900; echo $? )" "1"
assert_true "the DEAD owner's directory is preserved" "$([ -d "$L" ] && echo y)"
assert_eq "and its record is byte-identical" "$(cat "$L/owner")" "tok $DEADPID 1700000000"

# -------------------------------- a flock target is NEVER deleted by error paths
L="$SANDBOX/flock/active.lock"; mkdir -p "$(dirname "$L")"
printf 'holder %s 1700000000\n' "$DEADPID" > "$L"
_BEFORE="$(cat "$L")"
_fw_lock_acquire "$L" "intruder" 900 >/dev/null 2>&1
assert_fail "an acquisition against a held flock target fails closed" "$?"
assert_true "the flock target still exists" "$([ -f "$L" ] && echo y)"
assert_eq "and its content is untouched" "$(cat "$L")" "$_BEFORE"

_fw_lock_release "$L" "somebody-else" >/dev/null 2>&1
assert_fail "a foreign release refuses" "$?"
assert_eq "the flock target survives a foreign release" "$(cat "$L")" "$_BEFORE"
assert_true "it is still a regular file, not a directory" "$([ -f "$L" ] && echo y)"

# ------------------------------------------------------ operator guidance
L="$SANDBOX/flock/restore.lock"; printf 'holder 12345 1700000000\n' > "$L"
LOG_BUFFER=()
_fw_lock_recovery_hint "$L"
_G="$(printf '%s\n' "${LOG_BUFFER[@]}")"
assert_true "flock guidance says the file must never be deleted" \
    "$(printf '%s' "$_G" | grep -c 'NEVER delete it')"
assert_eq "flock guidance prints NO rm command" \
    "$(printf '%s' "$_G" | grep -c 'rm -rf')" "0"
assert_eq "flock guidance prints no rmdir either" \
    "$(printf '%s' "$_G" | grep -c 'rmdir')" "0"
assert_true "flock guidance names the primitive" \
    "$(printf '%s' "$_G" | grep -c 'REGULAR FILE')"

L="$SANDBOX/dirguid/restore.lock"; mkdir -p "$(dirname "$L")"
mkdir -p "$L"; printf 'tok %s 1700000000\n' "$DEADPID" > "$L/owner"
LOG_BUFFER=()
_fw_lock_recovery_hint "$L"
_G="$(printf '%s\n' "${LOG_BUFFER[@]}")"
assert_true "directory guidance names the primitive" \
    "$(printf '%s' "$_G" | grep -c 'DIRECTORY')"
assert_true "directory guidance warns that a suspended process still exists" \
    "$(printf '%s' "$_G" | grep -c 'SUSPENDED')"
assert_true "directory guidance requires proof of a missing pid" \
    "$(printf '%s' "$_G" | grep -c 'ps -o pid,stat,cmd')"
assert_true "any removal command it prints is guarded" \
    "$(printf '%s' "$_G" | grep 'rm -rf' | grep -c '\[ -d')"

# ------------------------------- ownerless guidance must forbid removal too
L="$SANDBOX/dirguid2/restore.lock"; mkdir -p "$(dirname "$L")"
mkdir -p "$L"
LOG_BUFFER=()
_fw_lock_recovery_hint "$L"
_G="$(printf '%s\n' "${LOG_BUFFER[@]}")"
assert_eq "ownerless directory guidance prints NO removal command" \
    "$(printf '%s' "$_G" | grep -c 'rm -rf')" "0"
assert_true "ownerless directory guidance says do not remove" \
    "$(printf '%s' "$_G" | grep -c 'Do NOT remove')"

# ------------------------------------------------- generated watchdog parity
_fw_watch_arm "$SANDBOX/snap" 30 "own-lib" >/dev/null 2>&1
SRC="$(_fw_watch_dir)/restore-watchdog.sh"
_fw_watch_disarm >/dev/null 2>&1
LIB="$SANDBOX/wd-lib.sh"
awk '/^# This directory belongs to ONE execution/{exit} {print}' "$SRC" > "$LIB"

wd_try() {
    local lock="$1" tok="$2" st=""
    st="$(dirname "$lock")/st-$(echo "$tok" | tr -cd 'a-z0-9')"
    mkdir -p "$st"
    (
        set +u
        . "$LIB" "$SANDBOX/snap" "$st" "$tok" 900 2>/dev/null
        lock_acquire
        echo "rc=$?"
    ) 2>&1
}

L="$SANDBOX/wd-dead/restore.lock"; mkdir -p "$(dirname "$L")"
mkdir -p "$L"; printf 'tok %s 1700000000\n' "$DEADPID" > "$L/owner"
_W="$(wd_try "$L" "wdintruder")"
assert_true "watchdog: a DEAD owner is refused" "$(printf '%s' "$_W" | grep -c 'rc=1')"
assert_true "watchdog: classified DEAD" "$(printf '%s' "$_W" | grep -c 'DEAD')"
assert_true "watchdog: the lock directory is preserved" "$([ -d "$L" ] && echo y)"
assert_eq "watchdog: nothing was removed" "$(head -n 1 "$L/owner")" "tok $DEADPID 1700000000"

L="$SANDBOX/wd-unknown/restore.lock"; mkdir -p "$(dirname "$L")"
mkdir -p "$L"
_W="$(wd_try "$L" "wdintruder2")"
assert_true "watchdog: an ownerless lock is refused" "$(printf '%s' "$_W" | grep -c 'rc=1')"
assert_true "watchdog: classified UNKNOWN" "$(printf '%s' "$_W" | grep -c 'UNKNOWN')"
assert_eq "watchdog: never calls an unknown owner DEAD" \
    "$(printf '%s' "$_W" | grep -c 'is DEAD')" "0"
assert_true "watchdog: the directory is preserved" "$([ -d "$L" ] && echo y)"

assert_true "watchdog guidance forbids deleting a flock target" \
    "$(grep -c 'NEVER delete it' "$SRC")"
# Inspect lock_release ITSELF: the only removal it may perform is a DIRECTORY
# that still names its own token.
awk '/^lock_release\(\) \{/,/^\}/' "$SRC" > "$SANDBOX/rel.txt"
assert_eq "watchdog release guards on a directory" \
    "$(grep -c '\[ -d "${lock}" \] || return 1' "$SANDBOX/rel.txt")" "1"
assert_eq "watchdog release has exactly one removal" \
    "$(grep -c 'rm -rf' "$SANDBOX/rel.txt")" "1"

sandbox_destroy
suite_end
exit $?
