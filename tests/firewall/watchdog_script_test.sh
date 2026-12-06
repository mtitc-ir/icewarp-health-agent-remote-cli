#!/bin/bash
# ============================================================
# The GENERATED watchdog script, tested as the artifact it is.
#
# Everything here runs against the script _fw_watch_arm actually writes, not
# against a copy of the source: a heredoc is not parsed by "bash -n
# bootstrap.sh", so a malformed expansion inside it survives every static
# check and only appears when the script runs.
#
# This file exists because ".stale.$" (a literal dollar) shipped twice: once
# in the TUI lock and once inside the heredoc, where the first fix missed it.
# ============================================================
set -u
. "$(dirname "${BASH_SOURCE[0]}")/../lib/harness.sh"
. "$TESTS_DIR/lib/sandbox.sh"

sandbox_init || { echo "sandbox_init failed" >&2; exit 1; }
load_bootstrap

suite_begin "firewall/watchdog_script"

ROOT="$SANDBOX/agent/fw/watch"
mkdir -p "$ROOT"

# ---------------------------------------------------------------- generate
_fw_watch_arm "$SANDBOX/snap" 30 "gen-id" >/dev/null 2>&1
SRC="$(_fw_watch_dir)/restore-watchdog.sh"
_fw_watch_disarm >/dev/null 2>&1

assert_true "the watchdog script was generated" \
    "$([ -f "$SRC" ] && echo y)"
assert_ok "the generated script parses" "$(bash -n "$SRC" 2>/dev/null; echo $?)"

# --------------------------------------------------- PID expansion regressions
# A literal dollar here means every process renames onto the SAME takeover
# path, so two restorers can collide instead of one standing down.
# The takeover no longer renames anything: a rename could displace a lock a
# winner had just recreated. Assert the serialised guard is what shipped.
assert_eq "no rename-based takeover survives in the generated script" \
    "$(grep -c '\.stale\.' "$SRC" 2>/dev/null)" "0"
assert_true "the serialised takeover guard is present" \
    "$(grep -c 'takeover' "$SRC" 2>/dev/null)"
assert_eq "no literal 'arm-$' token survives" \
    "$(grep -c 'arm-\$[^$]' "$SRC" 2>/dev/null)" "0"
assert_eq "no literal '-\$' token in a release call" \
    "$(grep -cE '[a-z]+-\$"' "$SRC" 2>/dev/null)" "0"

# ------------------------------------------- the watchdog's own lock helpers
# The executable tail starts at the "This directory belongs to ONE execution"
# comment; everything above it is declarations, so sourcing the prefix gives
# the real functions without starting a restore.
LIB="$SANDBOX/wd-lib.sh"
awk '/^# This directory belongs to ONE execution/{exit} {print}' "$SRC" > "$LIB"
assert_true "the watchdog's function prefix was extracted" \
    "$([ -s "$LIB" ] && echo y)"
assert_ok "the extracted prefix parses" "$(bash -n "$LIB" 2>/dev/null; echo $?)"

# wd_release <state-dir> <token> - call the GENERATED lock_release, print rc.
wd_release() {
    (
        set +u
        . "$LIB" "$SANDBOX/snap" "$1" "$2" 900 >/dev/null 2>&1
        lock_release
        echo "$?"
    )
}

# ---- owner release (mkdir fallback) -------------------------------------
ST="$SANDBOX/st/owner"; mkdir -p "$ST"
LOCK="$SANDBOX/st/restore.lock"; rm -rf "$LOCK"; mkdir -p "$LOCK"
printf 'mine %s %s\n' "$$" "$(date +%s)" > "$LOCK/owner"
assert_eq "the owner releases its own directory lock" \
    "$(wd_release "$ST" "mine")" "0"
assert_true "the released directory is gone" "$([ ! -e "$LOCK" ] && echo y)"

# ---- NON-owner release ---------------------------------------------------
rm -rf "$LOCK"; mkdir -p "$LOCK"
printf 'somebody-else %s %s\n' "$$" "$(date +%s)" > "$LOCK/owner"
assert_eq "a NON-owner release reports failure" \
    "$(wd_release "$ST" "mine")" "1"
assert_true "another execution's lock is left untouched" \
    "$([ -d "$LOCK" ] && echo y)"
assert_eq "and its owner line is unchanged" \
    "$(head -n 1 "$LOCK/owner")" "somebody-else $$ $(head -n 1 "$LOCK/owner" | cut -d' ' -f3)"

# ---- missing lock --------------------------------------------------------
rm -rf "$LOCK"
assert_eq "releasing when nothing is held is not an error" \
    "$(wd_release "$ST" "mine")" "0"

# ---- a REGULAR FILE is a flock target, never removed ---------------------
printf 'flock-holder 12345 1700000000\n' > "$LOCK"
assert_eq "releasing a flock target we do not hold reports failure" \
    "$(wd_release "$ST" "mine")" "1"
assert_true "the flock target still exists" "$([ -f "$LOCK" ] && echo y)"
assert_eq "the flock target's content is untouched" \
    "$(cat "$LOCK")" "flock-holder 12345 1700000000"
rm -f "$LOCK"

# ------------------------------- CONCURRENT stale takeover, distinct processes
# The contenders all compute their lock as "<parent of state>/restore.lock",
# so the stale lock has to be planted THERE - not at the path used above.
RACE_LOCK="$ROOT/restore.lock"
rm -rf "$RACE_LOCK"
mkdir -p "$RACE_LOCK"
printf 'dead 999999 1700000000\n' > "$RACE_LOCK/owner"
assert_eq "the race starts from a stale lock owned by a dead pid" \
    "$(head -n 1 "$RACE_LOCK/owner" | cut -d' ' -f1)" "dead"
: > "$SANDBOX/calls"

for id in A B C; do
    d="$ROOT/race-$id"
    rm -rf "$d"; mkdir -p "$d"
    printf 'tok-%s\n' "$id" > "$d/watch.token"
    CSF_CONF_DST="$CSF_CONF" bash "$SRC" "$SANDBOX/snap" "$d" "tok-$id" 1 \
        > "$SANDBOX/race-$id.log" 2>&1 &
done
wait

assert_eq "exactly one process wins the concurrent stale takeover" \
    "$(count_lines "$SANDBOX/calls")" "1"

# The outcome alone could also be produced by three processes each creating a
# fresh lock, so assert the TAKEOVER PATH really ran.
assert_true "at least one contender took over the stale lock" \
    "$(grep -l 'taking over a stale rollback lock' "$SANDBOX"/race-*.log 2>/dev/null | head -n 1)"
assert_true "at least one contender stood down as not-the-owner" \
    "$(grep -l 'standing down' "$SANDBOX"/race-*.log 2>/dev/null | head -n 1)"

# The winner releases at finish, so the lock may legitimately be gone. What
# must NOT happen is the dead owner still holding it, or a second restore.
if [ -e "$RACE_LOCK" ]; then
    _win="$(head -n 1 "$RACE_LOCK/owner" 2>/dev/null | cut -d' ' -f1)"
    assert_eq "the stale dead owner no longer holds the lock" \
        "$([ "$_win" = "dead" ] && echo still-dead || echo taken)" "taken"
else
    assert_true "the winner released the lock when it finished" "y"
fi

sandbox_destroy
suite_end
exit $?
