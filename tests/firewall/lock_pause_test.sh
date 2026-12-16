#!/bin/bash
# ============================================================
# PAUSE / RESUME, and the guard that must not be reclaimed by a timer.
#
# The defect these cases exist to prevent: an owner that is merely SUSPENDED
# looks exactly like an owner that is dead, so any "it has been N seconds, take
# it" rule hands the lock to a second process - and the first one resumes and
# carries on. A timeout is not evidence of death.
#
# Every case runs twice: once against the MAIN implementation and once against
# the lock functions extracted from the GENERATED watchdog, so the two cannot
# drift apart.
# ============================================================
set -u
. "$(dirname "${BASH_SOURCE[0]}")/../lib/harness.sh"
. "$TESTS_DIR/lib/sandbox.sh"

sandbox_init || { echo "sandbox_init failed" >&2; exit 1; }
load_bootstrap

suite_begin "firewall/lock_pause"

ROOT="$SANDBOX/agent/fw/watch"
mkdir -p "$ROOT"

# ---- the generated watchdog's own lock functions ------------------------
_fw_watch_arm "$SANDBOX/snap" 30 "pause-lib" >/dev/null 2>&1
SRC="$(_fw_watch_dir)/restore-watchdog.sh"
_fw_watch_disarm >/dev/null 2>&1
LIB="$SANDBOX/wd-lib.sh"
awk '/^# This directory belongs to ONE execution/{exit} {print}' "$SRC" > "$LIB"
assert_true "the generated watchdog's lock prefix was extracted" \
    "$([ -s "$LIB" ] && echo y)"

# hold_<impl>.sh <lock> <token> <ready> <seconds> - acquire, report, then wait.
cat > "$SANDBOX/hold_main.sh" <<'HOLD'
set -u
. "$HARNESS"
sandbox_init >/dev/null 2>&1
load_bootstrap
_fw_lock_acquire "$1" "$2" 900
echo "$?" > "$3"
# Wait for the release flag rather than a fixed sleep: the parent has to be
# able to SUSPEND this process, observe, and only then let it finish.
_i=0
while [ ! -f "$4" ] && [ "$_i" -lt 3000 ]; do sleep 0.2; _i=$((_i + 1)); done
_fw_lock_release "$1" "$2"
HOLD

cat > "$SANDBOX/hold_wd.sh" <<'HOLD'
set -u
set +u
. "$LIB" "$SNAP" "$MYSELF" "$TOKEN" 900 >/dev/null 2>&1
lock_acquire
echo "$?" > "$READY"
_i=0
while [ ! -f "$FLAG" ] && [ "$_i" -lt 3000 ]; do sleep 0.2; _i=$((_i + 1)); done
lock_release
HOLD

# try_<impl>.sh <lock> <token> <out> - one acquisition attempt.
cat > "$SANDBOX/try_main.sh" <<'TRY'
set -u
. "$HARNESS"
sandbox_init >/dev/null 2>&1
load_bootstrap
_fw_lock_acquire "$1" "$2" 900
echo "$?" > "$3"
TRY

cat > "$SANDBOX/try_wd.sh" <<'TRY'
set -u
set +u
. "$LIB" "$SNAP" "$MYSELF" "$TOKEN" 900 >/dev/null 2>&1
lock_acquire
echo "$?" > "$3"
TRY

# start_holder <impl> <lock> <token> <ready> <secs>
# Sets HOLDER_PID as well as echoing the pid: the caller that needs to WAIT
# must invoke it without a command substitution, or the holder would be a
# child of the subshell and "wait" would return at once (the holder then
# races the assertions that follow).
HOLDER_PID=""
start_holder() {
    local impl="$1" lock="$2" tok="$3" ready="$4" flag="$5" st=""
    st="$(dirname "$lock")/st"
    if [ "$impl" = "main" ]; then
        HARNESS="$TESTS_DIR/lib/harness.sh" \
        bash "$SANDBOX/hold_main.sh" "$lock" "$tok" "$ready" "$flag" >/dev/null 2>&1 &
    else
        LIB="$LIB" SNAP="$SANDBOX/snap" MYSELF="$st" TOKEN="$tok" \
        READY="$ready" FLAG="$flag" \
        bash "$SANDBOX/hold_wd.sh" >/dev/null 2>&1 &
    fi
    HOLDER_PID=$!
    echo $!
}

# try_once <impl> <lock> <token> -> rc
try_once() {
    local impl="$1" lock="$2" tok="$3" out="$SANDBOX/try.out" st=""
    st="$(dirname "$lock")/st"
    rm -f "$out"
    if [ "$impl" = "main" ]; then
        HARNESS="$TESTS_DIR/lib/harness.sh" \
        bash "$SANDBOX/try_main.sh" "$lock" "$tok" "$out" >/dev/null 2>&1
    else
        LIB="$LIB" SNAP="$SANDBOX/snap" MYSELF="$st" TOKEN="$tok" \
        bash "$SANDBOX/try_wd.sh" "$lock" "$tok" "$out" >/dev/null 2>&1
    fi
    cat "$out" 2>/dev/null
}

wait_ready() {
    local f="$1" t=0
    while [ ! -f "$f" ] && [ "$t" -lt 100 ]; do sleep 0.1; t=$((t + 1)); done
    cat "$f" 2>/dev/null
}

# run_pause_case <impl>
run_pause_case() {
    local impl="$1"
    local base="$SANDBOX/$impl"
    local lock="$base/restore.lock"
    local ready="$base/ready"
    rm -rf "$base"; mkdir -p "$base"
    : > "$ready.tmp"; rm -f "$ready"

    local pid
    # NOT in a command substitution: the holder must stay a child of THIS
    # shell so that "wait" below really waits for its release.
    start_holder "$impl" "$lock" "tok-owner" "$ready" "$base/flag" >/dev/null
    pid="$HOLDER_PID"
    assert_eq "[$impl] the holder acquired the lock" "$(wait_ready "$ready")" "0"
    # -e, not -d: on a host WITH flock the same lock is a regular FILE. The
    # case is about exclusion and ownership, not about the primitive.
    assert_true "[$impl] the lock exists while the holder runs" "$([ -e "$lock" ] && echo y)"
    # Pin the primitive NOW, while the lock is held: after a release the
    # directory is gone, so its absence cannot tell the two apart.
    local prim="file"
    [ -d "$lock" ] && prim="dir"

    # SUSPEND the owner: alive, not running. This is the dangerous state.
    kill -STOP "$pid" 2>/dev/null
    sleep 0.3

    assert_eq "[$impl] a contender cannot acquire a SUSPENDED owner's lock" \
        "$(try_once "$impl" "$lock" "tok-intruder")" "1"
    assert_true "[$impl] the suspended owner's lock is NOT removed" \
        "$([ -e "$lock" ] && echo y)"

    # Longer than the 5 s timeout the previous implementation used.
    sleep 7

    assert_eq "[$impl] still refused after 7s - longer than any timeout" \
        "$(try_once "$impl" "$lock" "tok-intruder2")" "1"
    assert_true "[$impl] the lock is STILL there" "$([ -e "$lock" ] && echo y)"
    assert_eq "[$impl] the owner record is untouched" \
        "$(head -n 1 "$lock/owner" | cut -d' ' -f1)" "tok-owner"

    # Resume: the owner finishes and releases, and only then may another take it.
    kill -CONT "$pid" 2>/dev/null
    : > "$base/flag"
    # A real wait now that the holder is our child: it returns when the
    # release has completed, with no timing assumption.
    wait "$pid" 2>/dev/null
    # Primitive-aware: the fallback DIRECTORY disappears on release, while the
    # flock FILE must SURVIVE - unlinking it is what breaks exclusion.
    if [ "$prim" = "dir" ]; then
        assert_true "[$impl] the owner released (directory gone)" "$([ ! -e "$lock" ] && echo y)"
    else
        assert_true "[$impl] the owner released (flock file kept, lock free)" \
            "$([ -f "$lock" ] && echo y)"
    fi
    assert_eq "[$impl] the lock is free again, so a contender may take it" \
        "$(try_once "$impl" "$lock" "tok-after")" "0"
    # Only a DIRECTORY lock is ever removed. On the flock path the file is the
    # kernel's target and deleting it here would both hide a defect and teach
    # the wrong recovery.
    [ -d "$lock" ] && rm -rf "$lock"
}

run_pause_case main
run_pause_case wd

# ---- an ownerless lock is never "recovered" ----------------------------
run_ownerless_case() {
    local impl="$1" lock="$SANDBOX/$1-ownerless/restore.lock"
    mkdir -p "$(dirname "$lock")"
    [ -d "$lock" ] && rm -rf "$lock"; mkdir -p "$lock"
    assert_eq "[$impl] a lock with NO owner record is not taken over" \
        "$(try_once "$impl" "$lock" "tok-x")" "1"
    assert_true "[$impl] the ownerless lock is preserved" "$([ -d "$lock" ] && echo y)"
    [ -d "$lock" ] && rm -rf "$lock"
}
run_ownerless_case main
run_ownerless_case wd

# ---- a partially written owner record is not taken over ----------------
run_partial_case() {
    local impl="$1" lock="$SANDBOX/$1-partial/restore.lock"
    mkdir -p "$(dirname "$lock")"
    [ -d "$lock" ] && rm -rf "$lock"; mkdir -p "$lock"
    printf 'half-a-token\n' > "$lock/owner"
    assert_eq "[$impl] a partial owner record is not taken over" \
        "$(try_once "$impl" "$lock" "tok-x")" "1"
    assert_true "[$impl] the partially owned lock is preserved" "$([ -d "$lock" ] && echo y)"
    [ -d "$lock" ] && rm -rf "$lock"
}
run_partial_case main
run_partial_case wd

# ---- three concurrent contenders on a FREE lock ------------------------
run_free_race() {
    local impl="$1" base="$SANDBOX/$1-race" lock="$SANDBOX/$1-race/restore.lock"
    rm -rf "$base"; mkdir -p "$base"
    local i pid
    for i in 1 2 3; do
        start_holder "$impl" "$lock" "tok-$i" "$base/ready.$i" "$base/flag.$i" > "$base/pid.$i"
    done
    # Wait until every contender has ACTUALLY attempted. A fixed sleep is not
    # enough: each holder has to start a shell and source bootstrap.sh, and a
    # short sleep released them one after another - which looks like three
    # winners to a naive count.
    local t=0
    while [ "$t" -lt 400 ]; do
        local have=0
        for i in 1 2 3; do [ -f "$base/ready.$i" ] && have=$((have + 1)); done
        [ "$have" -eq 3 ] && break
        sleep 0.1; t=$((t + 1))
    done
    for i in 1 2 3; do [ -f "$base/ready.$i" ] || echo "  [warn] contender $i never attempted"; done
    for i in 1 2 3; do : > "$base/flag.$i"; done
    for i in 1 2 3; do wait "$(cat "$base/pid.$i" 2>/dev/null)" 2>/dev/null; done
    local wins=0
    for i in 1 2 3; do
        [ "$(cat "$base/ready.$i" 2>/dev/null)" = "0" ] && wins=$((wins + 1))
    done
    assert_eq "[$impl] exactly ONE of three concurrent contenders wins" "$wins" "1"
    [ -d "$lock" ] && rm -rf "$lock"
}
run_free_race main
run_free_race wd

sandbox_destroy
suite_end
exit $?
