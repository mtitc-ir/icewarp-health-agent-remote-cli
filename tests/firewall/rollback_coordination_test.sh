#!/bin/bash
# ============================================================
# ROLLBACK COORDINATION: exactly one owner of the restore.
#
# Two restore paths exist - the independent watchdog and the interactive
# _fw_rollback - and they must never write the tables concurrently. Both take
# the same host-wide lock; whoever loses is not allowed to restore.
# ============================================================
set -u
. "$(dirname "${BASH_SOURCE[0]}")/../lib/harness.sh"
. "$TESTS_DIR/lib/sandbox.sh"

sandbox_init || { echo "sandbox_init failed" >&2; exit 1; }
load_bootstrap

suite_begin "firewall/rollback_coordination"

S="$SANDBOX/snap/coord"
mkdir -p "$S"
cp "$SANDBOX/a.rules" "$S/rules.v4"
printf 'TESTING = "1"\n' > "$S/csf.conf"
printf 'csf.conf\nrules.v4\n' > "$S/MANIFEST"

# ---- no watchdog armed: this process is the only restorer --------------
: > "$SANDBOX/calls"
FW_WATCH_DIR=""
_fw_rollback "$S" >/dev/null 2>&1
assert_ok "the interactive path restores when it is the only restorer" "$?"
assert_true "it is named as the restorer" \
    "$(printf '%s' "$FW_ROLLBACK_BY" | grep -c 'interactive')"
assert_eq "the restore really ran" "$(count_lines "$SANDBOX/calls")" "1"

# ---- the interactive path takes the SHARED lock ------------------------
: > "$SANDBOX/calls"
mkdir -p "$SANDBOX/agent/fw/watch"
FW_WATCH_DIR="$SANDBOX/agent/fw/watch/exec-x"
mkdir -p "$FW_WATCH_DIR"
FW_WATCH_TOKEN="tok"
_fw_rollback "$S" >/dev/null 2>&1
assert_ok "the interactive path acquires the lock and restores" "$?"

_probe=0
_fw_lock_acquire "$SANDBOX/agent/fw/watch/restore.lock" "probe-$$" 900 && _probe=1
_fw_lock_release "$SANDBOX/agent/fw/watch/restore.lock" "probe-$$"
assert_eq "the lock is free again afterwards" "$_probe" "1"

# ---- the watchdog owns the lock: the interactive path must STAND DOWN --
: > "$SANDBOX/calls"
HOLDER="$SANDBOX/holder.sh"
cat > "$HOLDER" <<'HOLD'
#!/bin/bash
# Hold the rollback lock the same way the watchdog does.
. "$HARNESS"
sandbox_init >/dev/null 2>&1
load_bootstrap
_fw_lock_acquire "$1" "holder-$$" 900
echo "held" > "$2"
# Long enough to outlive the assertions: if it exits first, the lock is
# correctly reported as ABANDONED rather than owned, and the test would be
# asserting the wrong thing.
sleep 30
HOLD

HARNESS="$TESTS_DIR/lib/harness.sh" bash "$HOLDER" \
    "$SANDBOX/agent/fw/watch/restore.lock" "$SANDBOX/held" >/dev/null 2>&1 &
hold=$!
_t=0
while [ ! -f "$SANDBOX/held" ] && [ "$_t" -lt 50 ]; do sleep 0.1; _t=$((_t + 1)); done

if [ -f "$SANDBOX/held" ]; then
    FW_WATCH_DIR="$SANDBOX/agent/fw/watch/exec-y"
    mkdir -p "$FW_WATCH_DIR"
    FW_WATCH_TOKEN="tok2"
    : > "$SANDBOX/calls"
    _fw_rollback "$S" >/dev/null 2>&1
    assert_eq "the interactive path stands down while the watchdog owns the lock" "$?" "3"
    assert_eq "the owner is reported as the watchdog" "$FW_ROLLBACK_BY" "watchdog"
    assert_eq "the interactive path applied nothing" "$(count_lines "$SANDBOX/calls")" "0"
else
    skip_test "the interactive path stands down while the watchdog owns the lock" \
        "the holder process could not take the lock in this environment"
    skip_test "the owner is reported as the watchdog" "same reason"
    skip_test "the interactive path applied nothing" "same reason"
fi
kill -TERM "$hold" 2>/dev/null || true
wait "$hold" 2>/dev/null || true
# The mkdir fallback has no kernel cleanup, so the test clears what it created.
# Directory-guarded on purpose: the test must never model deleting a flock file.
[ -d "$SANDBOX/agent/fw/watch/restore.lock" ] && rm -rf "$SANDBOX/agent/fw/watch/restore.lock" 2>/dev/null

# ---- confirmation with nothing armed is not an error -------------------
FW_WATCH_DIR=""
_fw_watch_confirm >/dev/null 2>&1
assert_ok "confirming with nothing armed is not an error" "$?"

# ---- a confirmation that cannot be written is a FAILURE ----------------
FW_WATCH_DIR="$SANDBOX/agent/fw/watch/exec-z"
mkdir -p "$FW_WATCH_DIR"
printf 'tokz\n' > "$FW_WATCH_DIR/watch.token"
: > "$FW_WATCH_DIR/watch.active"
if chmod 500 "$FW_WATCH_DIR" 2>/dev/null && [ ! -w "$FW_WATCH_DIR" ]; then
    _fw_watch_confirm >/dev/null 2>&1
    _rc=$?
    chmod 700 "$FW_WATCH_DIR"
    assert_fail "a confirmation that cannot be persisted is a failure" "$_rc"
else
    chmod 700 "$FW_WATCH_DIR" 2>/dev/null || true
    skip_test "a confirmation that cannot be persisted is a failure" \
        "this user or filesystem cannot make the directory read-only (running as root on a Windows mount)"
fi

# ---- after a restore, the marker records WHO restored ------------------
assert_true "the restore records its outcome for the other path to see" \
    "$([ -f "$SANDBOX/agent/fw/watch/exec-x/restored" ] && echo y)"

sandbox_destroy
suite_end
exit $?
