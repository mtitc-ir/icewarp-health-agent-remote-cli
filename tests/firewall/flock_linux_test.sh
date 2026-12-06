#!/bin/bash
# ============================================================
# REAL util-linux flock, kernel-level exclusion.
#
# This suite is the only place kernel exclusion is actually proven. The shim
# in lock_lifecycle_test.sh exercises the FILE HANDLING around flock
# (append-vs-truncate open, the re-entry registry, owner metadata) but it does
# not, and cannot, prove that two processes are excluded.
#
# It SKIPS as a whole where flock is unavailable, and the skip is reported
# with its reason so a shim-only run is never mistaken for kernel proof.
# Run it on Rocky Linux 9 (util-linux provides flock) before deployment.
# ============================================================
set -u
. "$(dirname "${BASH_SOURCE[0]}")/../lib/harness.sh"
. "$TESTS_DIR/lib/sandbox.sh"

sandbox_init || { echo "sandbox_init failed" >&2; exit 1; }
load_bootstrap

suite_begin "firewall/flock_linux"

if ! command -v flock >/dev/null 2>&1; then
    for _t in \
        "real flock: a regular-file lock can be taken" \
        "real flock: a second PROCESS cannot take it" \
        "real flock: the refused attempt leaves owner metadata intact" \
        "real flock: after release the second process can take it" \
        "real flock: the lock INODE is unchanged across release and reacquire" \
        "real flock: killing the owner releases the kernel lock" \
        "real flock: re-entry opens no second descriptor and keeps the owner"
    do
        skip_test "$_t" "util-linux flock is not installed here (Windows/Git bash ships none); run this suite on Rocky Linux 9"
    done
    sandbox_destroy
    suite_end
    exit $?
fi

LK="$SANDBOX/agent/fw/watch/active.lock"
mkdir -p "$(dirname "$LK")"

# hold.sh - take the lock in a SEPARATE process and hold it.
cat > "$SANDBOX/hold.sh" <<'HOLD'
set -u
. "$HARNESS"
sandbox_init >/dev/null 2>&1
load_bootstrap
_fw_lock_acquire "$1" "$2" 900
echo "rc=$?" > "$3"
sleep "$4"
HOLD

# try.sh - one acquisition attempt in a separate process.
cat > "$SANDBOX/try.sh" <<'TRY'
set -u
. "$HARNESS"
sandbox_init >/dev/null 2>&1
load_bootstrap
_fw_lock_acquire "$1" "$2" 900
echo "rc=$?" > "$3"
TRY

# ---------------------------------------------------------------- 1. acquire
_fw_lock_acquire "$LK" "kernel-A" 900
assert_ok "real flock: a regular-file lock can be taken" "$?"
assert_true "real flock: the owner line names this execution" \
    "$(_fw_lock_owner "$LK" | grep -c 'kernel-A')"
INO1="$(stat -c %i "$LK" 2>/dev/null)"

# ------------------------------------------ 2/3. another PROCESS is refused
HARNESS="$TESTS_DIR/lib/harness.sh" bash "$SANDBOX/try.sh" "$LK" "kernel-B" "$SANDBOX/b.rc" \
    >/dev/null 2>&1
assert_eq "real flock: a second PROCESS cannot take it" \
    "$(cat "$SANDBOX/b.rc" 2>/dev/null)" "rc=1"
assert_eq "real flock: the refused attempt leaves owner metadata intact" \
    "$(_fw_lock_owner "$LK" | cut -d' ' -f1)" "kernel-A"

# ------------------------------------------------------------- 4. release
_fw_lock_release "$LK" "kernel-A"
assert_ok "real flock: the owner releases" "$?"
HARNESS="$TESTS_DIR/lib/harness.sh" bash "$SANDBOX/try.sh" "$LK" "kernel-B" "$SANDBOX/b2.rc" \
    >/dev/null 2>&1
assert_eq "real flock: after release the second process can take it" \
    "$(cat "$SANDBOX/b2.rc" 2>/dev/null)" "rc=0"

# --------------------------------------------------------------- 5. inode
INO2="$(stat -c %i "$LK" 2>/dev/null)"
assert_eq "real flock: the lock INODE is unchanged across release and reacquire" \
    "$INO2" "$INO1"
assert_true "real flock: the lock FILE was never unlinked" "$([ -f "$LK" ] && echo y)"

# ------------------------------------------- 6. killing the owner releases
rm -f "$SANDBOX/hold.rc"
HARNESS="$TESTS_DIR/lib/harness.sh" bash "$SANDBOX/hold.sh" "$LK" "kernel-C" "$SANDBOX/hold.rc" 30 \
    >/dev/null 2>&1 &
_holder=$!
_t=0
while [ ! -f "$SANDBOX/hold.rc" ] && [ "$_t" -lt 100 ]; do sleep 0.1; _t=$((_t + 1)); done
assert_eq "real flock: the holder process acquired" \
    "$(cat "$SANDBOX/hold.rc" 2>/dev/null)" "rc=0"

HARNESS="$TESTS_DIR/lib/harness.sh" bash "$SANDBOX/try.sh" "$LK" "kernel-D" "$SANDBOX/d.rc" \
    >/dev/null 2>&1
assert_eq "real flock: while the holder lives, nobody else gets in" \
    "$(cat "$SANDBOX/d.rc" 2>/dev/null)" "rc=1"

kill -9 "$_holder" 2>/dev/null
wait "$_holder" 2>/dev/null
sleep 0.5
HARNESS="$TESTS_DIR/lib/harness.sh" bash "$SANDBOX/try.sh" "$LK" "kernel-E" "$SANDBOX/e.rc" \
    >/dev/null 2>&1
assert_eq "real flock: killing the owner releases the kernel lock" \
    "$(cat "$SANDBOX/e.rc" 2>/dev/null)" "rc=0"

# ------------------------------------------------------------- 7. re-entry
rm -f "$LK"
_fw_lock_acquire "$LK" "kernel-F" 900
assert_ok "real flock: first acquisition" "$?"
INO3="$(stat -c %i "$LK" 2>/dev/null)"
_OWN1="$(_fw_lock_owner "$LK")"
_fw_lock_acquire "$LK" "kernel-F" 900
assert_eq "real flock: re-entry by the SAME execution reports already-held" "$?" "2"
assert_eq "real flock: re-entry keeps the owner line" "$(_fw_lock_owner "$LK")" "$_OWN1"
assert_eq "real flock: re-entry keeps the same inode" \
    "$(stat -c %i "$LK" 2>/dev/null)" "$INO3"
assert_eq "real flock: exactly one descriptor is registered for the path" \
    "$(printf '%s' "${FW_LOCK_FDS[$LK]:-}" | grep -c .)" "1"
_fw_lock_release "$LK" "kernel-F"

sandbox_destroy
suite_end
exit $?
