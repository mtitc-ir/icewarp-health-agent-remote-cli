#!/bin/bash
# ============================================================
# The rollback LOCK: real mutual exclusion, real concurrency.
#
# Sequential mocks cannot show a race, so the concurrent cases below start
# genuinely separate processes and observe what they actually did.
#
# Primitive under test: flock(1) when present (Rocky 9 has it in util-linux),
# mkdir otherwise. BOTH must provide the same guarantees, and the cases that
# only apply to one are SKIPPED with the reason, never silently dropped.
# ============================================================
set -u
. "$(dirname "${BASH_SOURCE[0]}")/../lib/harness.sh"
. "$TESTS_DIR/lib/sandbox.sh"

sandbox_init || { echo "sandbox_init failed" >&2; exit 1; }
load_bootstrap

suite_begin "firewall/lock"

LK="$SANDBOX/agent/fw/watch/restore.lock"
mkdir -p "$SANDBOX/agent/fw/watch"

# ---- who holds it -------------------------------------------------------
_fw_lock_acquire "$LK" "first" 900
assert_ok "a free lock can be taken" "$?"
assert_true "the owner is recorded" "$(_fw_lock_owner "$LK" | grep -c first)"

_fw_lock_acquire "$LK" "second" 900
assert_eq "a live owner is not stolen" "$?" "1"

_fw_lock_acquire "$LK" "first" 900
assert_eq "the same token reports already-held" "$?" "2"

_fw_lock_release "$LK" "not-the-owner"
assert_true "a non-owner cannot release it" \
    "$([ -n "$(_fw_lock_owner "$LK")" ] && echo y)"

_fw_lock_release "$LK" "first"
_fw_lock_acquire "$LK" "probe" 900
assert_ok "the owner can release it" "$?"
_fw_lock_release "$LK" "probe"

# ---- a crashed holder must not block recovery --------------------------
if command -v flock >/dev/null 2>&1; then
    skip_test "a dead owner's lock is taken over" \
        "flock is released by the kernel when the holder dies, so this state cannot exist"
    skip_test "an expired lock is taken over" \
        "flock has no expiry to exceed"
else
    mkdir -p "$LK"
    printf 'ghost 999999 1\n' > "$LK/owner"
    _fw_lock_acquire "$LK" "mine" 600
    assert_ok "a dead owner's lock is taken over" "$?"
    _fw_lock_release "$LK" "mine"

    # Age alone must NOT authorise a takeover: the owner here is ALIVE, so
    # the lock is respected however old its metadata looks. Fail closed.
    mkdir -p "$LK"
    printf 'old %s 1\n' "$$" > "$LK/owner"
    _fw_lock_acquire "$LK" "mine" 60
    assert_eq "a LIVE owner is not displaced by old metadata" "$?" "1"
    assert_true "its lock directory is left in place" "$([ -d "$LK" ] && echo y)"
    _fw_lock_release "$LK" "old"
fi

# ---- REAL CONCURRENCY: two processes, one lock -------------------------
cat > "$SANDBOX/race.sh" <<'RACE'
set -u
. "$HARNESS"
sandbox_init >/dev/null 2>&1
load_bootstrap
_fw_lock_acquire "$SANDBOX/agent/fw/watch/restore.lock" "racer-$1" 900
echo "$1 rc=$?" >> "$SANDBOX/race.out"
sleep 1
RACE

: > "$SANDBOX/race.out"
HARNESS="$TESTS_DIR/lib/harness.sh" bash "$SANDBOX/race.sh" A &
ra=$!
HARNESS="$TESTS_DIR/lib/harness.sh" bash "$SANDBOX/race.sh" B &
rb=$!
wait "$ra"; wait "$rb"
won="$(grep -c 'rc=0' "$SANDBOX/race.out" 2>/dev/null)"
assert_eq "two concurrent acquirers: exactly one wins" "${won:-0}" "1"
_ok=0
_fw_lock_acquire "$LK" "late" 900 && _ok=1
_fw_lock_release "$LK" "late"
assert_eq "the lock is free once the racers exit" "$_ok" "1"

# ---- REAL CONCURRENCY: only one RESTORE may run ------------------------
# Both children call the real watchdog for the SAME execution, so if the lock
# failed they would both apply the snapshot to the tables.
D="$SANDBOX/agent/fw/watch/exec-race"
mkdir -p "$D"
printf 'tok\n' > "$D/watch.token"

printf '#!/bin/sh\nprintf "call\\n" >> "%s/calls"\nsleep 0.3\ncat >/dev/null\n' "$SANDBOX" \
    > "$SANDBOX/bin/iptables-restore"
chmod +x "$SANDBOX/bin/iptables-restore"

_fw_watch_arm "$SANDBOX/snap" 30 >/dev/null 2>&1
SRC="$(_fw_watch_dir)/restore-watchdog.sh"
_fw_watch_disarm >/dev/null 2>&1

if [ -f "$SRC" ]; then
    : > "$SANDBOX/calls"
    CSF_CONF_DST="$CSF_CONF" bash "$SRC" "$SANDBOX/snap" "$D" "tok" 1 >/dev/null 2>&1 &
    c1=$!
    CSF_CONF_DST="$CSF_CONF" bash "$SRC" "$SANDBOX/snap" "$D" "tok" 1 >/dev/null 2>&1 &
    c2=$!
    wait "$c1"; wait "$c2"
    assert_eq "a duplicate restore of one execution runs exactly once" \
        "$(count_lines "$SANDBOX/calls")" "1"
else
    skip_test "a duplicate restore runs exactly once" "the watchdog script could not be generated"
fi

sandbox_destroy
suite_end
exit $?
