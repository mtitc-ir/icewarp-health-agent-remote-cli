#!/bin/bash
# ============================================================
# LOCK LIFECYCLE: re-entry, ownership, and cleanup safety.
#
# The defect these cases exist to prevent: configure_csf takes the
# single-configure slot and then arms the watchdog, BOTH on active.lock. The
# second acquisition used to re-open the lock file in truncate mode, wiping the
# owner line of a lock this very execution held, after which the failed flock
# reported "Another Configure CSF run is still active" and aborted a healthy
# run.
#
# The cleanup cases protect a separate invariant: the two lock files are
# PERSISTENT. Unlinking a flock target lets a second process lock a fresh
# inode while the first still holds the old one, which is exactly how two
# holders appear.
# ============================================================
set -u
. "$(dirname "${BASH_SOURCE[0]}")/../lib/harness.sh"
. "$TESTS_DIR/lib/sandbox.sh"

sandbox_init || { echo "sandbox_init failed" >&2; exit 1; }
load_bootstrap

suite_begin "firewall/lock_lifecycle"

ROOT="$SANDBOX/agent/fw/watch"
mkdir -p "$ROOT"
LK="$ROOT/active.lock"

# ---------------------------------------------------------------- 1. first
_fw_lock_acquire "$LK" "exec-one" 900
assert_ok "the first acquisition of a free lock succeeds" "$?"
assert_eq "the owner line names this execution" \
    "$(_fw_lock_owner "$LK" | grep -c 'exec-one')" "1"

# ------------------------------------------------- 2. SAME execution, again
# This is the exact shape of claim-then-arm.
_fw_lock_acquire "$LK" "exec-one" 900
assert_eq "a second acquisition by the SAME execution is recognised" "$?" "2"
assert_eq "the owner line still names this execution after re-entry" \
    "$(_fw_lock_owner "$LK" | grep -c 'exec-one')" "1"
_fw_lock_release "$LK" "exec-one"
assert_ok "the owner releases cleanly" "$?"

# -------------------------------------- 3. the REAL configure_csf sequence
_fw_watch_claim "lifecycle-id" >/dev/null 2>&1
assert_ok "claiming the single-configure slot succeeds" "$?"
_fw_watch_arm "$SANDBOX/snap" 30 "lifecycle-id" >/dev/null 2>&1
_armrc=$?
assert_ok "arming AFTER claiming is not rejected as another run" "$_armrc"
assert_true "the watchdog really started" \
    "$([ -n "$(_fw_watch_dir)" ] && [ -d "$(_fw_watch_dir)" ] && echo y)"
_fw_watch_disarm >/dev/null 2>&1
_fw_lock_release "$(_fw_watch_root)/active.lock" "arm-$$" >/dev/null 2>&1 || true

# ------------------------------------------- 4. a DIFFERENT execution loses
_fw_lock_acquire "$LK" "exec-A" 900
_fw_lock_acquire "$LK" "exec-B" 900
assert_eq "a different execution is rejected" "$?" "1"
assert_eq "the holder was not displaced" "$(_fw_lock_owner "$LK" | grep -c 'exec-A')" "1"
_fw_lock_release "$LK" "exec-A"

# ------------------------------------ 5. a FAILED acquisition does not truncate
# Runs the flock branch through a shim that always refuses, so the open mode
# is exercised for real: append must preserve, truncate would wipe.
printf 'holder 999999 %s\n' "$(date +%s)" > "$LK"
sandbox_flock_shim always-deny
_fw_lock_acquire "$LK" "exec-C" 900
_denyrc=$?
sandbox_flock_unshim
assert_eq "a refused acquisition reports the lock as held" "$_denyrc" "1"
# A FIXED sentinel, not a value read back from the file: comparing the file
# with itself would pass even if the open truncated it. The third field is a
# constant so the expectation is independent of the clock.
printf 'holder 999999 1700000000\n' > "$LK"
sandbox_flock_shim always-deny
_fw_lock_acquire "$LK" "exec-D" 900 >/dev/null 2>&1
sandbox_flock_unshim
assert_eq "a refused acquisition leaves the owner line intact" \
    "$(cat "$LK")" "holder 999999 1700000000"

# and the holder is still identifiable by the same reader the code uses
assert_eq "the holder is still reported by _fw_lock_owner" \
    "$(_fw_lock_owner "$LK")" "holder 999999 1700000000"

# --------------------------------------- 6. an EMPTY lock file is NOT free
: > "$LK"
sandbox_flock_shim always-deny
_fw_lock_acquire "$LK" "exec-E" 900
_emptyrc=$?
sandbox_flock_unshim
assert_eq "an empty lock file is reported as HELD, never as free" "$_emptyrc" "1"

# ------------------------------------------------- 7. release is owner-only
printf 'owner-token 12345 %s\n' "$(date +%s)" > "$LK"
_fw_lock_release "$LK" "intruder-token"
assert_fail "a non-owner cannot release a lock file" "$?"
assert_true "the lock file still exists after a refused release" \
    "$([ -f "$LK" ] && echo y)"

# --------------------------------------------------- 8. cleanup keeps locks
: > "$ROOT/restore.lock"
mkdir -p "$SANDBOX/agent/fw/pre-old"
_fw_watch_reap
_fw_snapshot_reap
assert_true "cleanup leaves active.lock in place" "$([ -f "$LK" ] && echo y)"
assert_true "cleanup leaves restore.lock in place" \
    "$([ -f "$ROOT/restore.lock" ] && echo y)"

# ------------------------------------- 9. a live watchdog's state is preserved
LIVE="$ROOT/9999999999-1234-5678"
mkdir -p "$LIVE"
printf '%s\n' "$SANDBOX/snap" > "$LIVE/watch.snapshot"
# a pid that is certainly alive: this shell
printf '%s\n' "$$" > "$LIVE/watch.pid"
_fw_watch_reap
assert_true "cleanup keeps a LIVE watchdog's execution state" \
    "$([ -d "$LIVE" ] && echo y)"

# ------------------------------- 10. a snapshot a live execution needs is kept
# Seven snapshots, the OLDEST of which is still referenced by the live watcher.
rm -rf "$SANDBOX/agent/fw"/pre-*
for i in 1 2 3 4 5 6 7; do mkdir -p "$SANDBOX/agent/fw/pre-$i"; done
printf '%s\n' "$SANDBOX/agent/fw/pre-1" > "$LIVE/watch.snapshot"
_fw_snapshot_reap
assert_true "a snapshot a live watchdog still needs is NOT reaped" \
    "$([ -d "$SANDBOX/agent/fw/pre-1" ] && echo y)"
assert_true "the surplus snapshots were still trimmed" \
    "$([ ! -d "$SANDBOX/agent/fw/pre-2" ] && echo y)"

# ------------------------------------- 11. a finished execution CAN be reaped
for i in 1 2 3 4 5 6 7 8; do
    d="$ROOT/100000000$i-1-1"
    mkdir -p "$d"
    : > "$d/ended"
done
_fw_watch_reap
# Count FINISHED state only: the live watcher's directory matches the same
# glob and must NOT be counted as a reaped candidate.
# Count only directories the REAPER considers - the same '*-*-*' shape it
# globs - so an unrelated directory that happens to carry "ended" cannot skew
# the count.
_count_ended() {
    local d
    for d in "$ROOT"/*-*-*; do
        [ -d "$d" ] && [ -f "$d/ended" ] && echo x
    done 2>/dev/null | wc -l | tr -d ' '
}
assert_eq "finished executions are reaped down to the keep count" \
    "$(printf '%s' "$(_count_ended)")" "5"
assert_true "the oldest finished execution is gone" \
    "$([ ! -d "$ROOT/1000000001-1-1" ] && echo y)"
assert_true "the live watchdog's state survived the reap" \
    "$([ -d "$LIVE" ] && echo y)"

# ------------------------------- 12. stale active.id recovered, inode kept
# A crashed run released its flock in the kernel but left its POINTER behind.
# The pointer must not block the next claim, and the lock inode must survive.
# NOTE: the flock-shim cases above leave a REGULAR FILE behind, and a flock
# target is never deleted - not even by a test. So this case runs in its own
# agent root instead of clearing the shared one. That IS the production rule.
OLD_AGENT="$AGENT_DIR"
AGENT_DIR="$SANDBOX/claimbase"
mkdir -p "$AGENT_DIR"
CR="$(_fw_watch_root)"
mkdir -p "$CR"
printf 'dead-exec\n' > "$CR/active.id"
_fw_watch_claim "fresh-exec" >/dev/null 2>&1
_claimrc=$?
assert_ok "a stale active.id does not block a new claim" "$_claimrc"
assert_eq "the stale active.id was replaced" \
    "$(cat "$CR/active.id" 2>/dev/null)" "fresh-exec"
assert_true "the lock itself still exists (inode preserved)" \
    "$([ -e "$CR/active.lock" ] && echo y)"
assert_eq "the lock now names the new owner" \
    "$(_fw_lock_owner "$CR/active.lock" | cut -d' ' -f1)" "arm-$$"
_fw_lock_release "$CR/active.lock" "arm-$$"
AGENT_DIR="$OLD_AGENT"

sandbox_destroy
suite_end
exit $?
