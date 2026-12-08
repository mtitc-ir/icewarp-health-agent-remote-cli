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

# --------------------------------------------------- the shipped lock contract
# No stale-takeover machinery of ANY kind may ship: not the original rename,
# not the guard that replaced it. The fallback fails closed, so the generated
# script must contain the fail-closed vocabulary and nothing that removes
# another execution's lock.
assert_eq "no rename-based takeover survives in the generated script" \
    "$(grep -c '\.stale\.' "$SRC" 2>/dev/null)" "0"
assert_eq "no takeover GUARD directory survives" \
    "$(grep -c '\.takeover' "$SRC" 2>/dev/null)" "0"
assert_true "the fail-closed policy is stated" \
    "$(grep -c 'NO AUTOMATIC TAKEOVER' "$SRC" 2>/dev/null)"
assert_true "ownership is reported as UNKNOWN when it cannot be established" \
    "$(grep -c 'ownership UNKNOWN' "$SRC" 2>/dev/null)"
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

# wd_release <state-dir> <token> [acquire] - call the GENERATED lock_release
# and print its rc. With "acquire" the SAME process takes the lock first,
# which is the only thing that authorises a release now.
wd_release() {
    (
        set +u
        . "$LIB" "$SANDBOX/snap" "$1" "$2" 900 >/dev/null 2>&1
        [ "${3:-}" = "acquire" ] && lock_acquire >/dev/null 2>&1
        lock_release
        echo "$?"
    )
}

# ---- owner release: acquire, then release, in the SAME process -----------
ST="$SANDBOX/st/owner"; mkdir -p "$ST"
LOCK="$SANDBOX/st/restore.lock"; rm -rf "$LOCK"
assert_eq "the acquirer releases its own directory lock" \
    "$(wd_release "$ST" "mine" acquire)" "0"
assert_true "the released directory is gone" "$([ ! -e "$LOCK" ] && echo y)"

# ---- a hand-planted record is NOT ownership, even with the same token ----
rm -rf "$LOCK"; mkdir -p "$LOCK"
printf 'mine %s %s\n' "$$" "$(date +%s)" > "$LOCK/owner"
assert_eq "a matching token WITHOUT acquisition reports failure" \
    "$(wd_release "$ST" "mine")" "1"
assert_true "and that directory is left untouched" "$([ -d "$LOCK" ] && echo y)"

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

# A stale lock is NOT taken over by anyone: three contenders must all refuse,
# so there are zero restores and the lock survives untouched.
assert_eq "a stale lock is taken over by NOBODY" \
    "$(count_lines "$SANDBOX/calls")" "0"
assert_true "the stale lock is preserved for the operator" \
    "$([ -d "$RACE_LOCK" ] && echo y)"
assert_eq "its owner record is untouched" \
    "$(head -n 1 "$RACE_LOCK/owner")" "dead 999999 1700000000"
assert_eq "all three contenders refused and classified the owner DEAD" \
    "$(grep -li 'DEAD - not taking it over' "$SANDBOX"/race-*.log 2>/dev/null | wc -l | tr -d ' ')" "3"

# The lock must still be the stale one, byte for byte: nobody may "recover" it.
assert_true "the preserved lock is still the same directory" \
    "$([ -f "$RACE_LOCK/owner" ] && echo y)"

sandbox_destroy
suite_end
exit $?
