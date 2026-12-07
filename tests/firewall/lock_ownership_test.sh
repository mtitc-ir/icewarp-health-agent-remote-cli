#!/bin/bash
# ============================================================
# OWNERSHIP CLASSIFICATION and OPERATOR GUIDANCE.
#
# Three defects these cases exist to prevent:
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
#   3. Printing a removal command from a NON-EMPTY owner record without first
#      proving the recorded process is DEAD. "partial-token" and
#      "token not-a-pid 1700000000" name no process, and /proc/<garbage> is
#      absent for exactly the same reason a typo is absent - so testing the
#      path directly turned a malformed record into the one instruction that
#      may only ever follow PROOF of death.
#
# Every guidance case runs against BOTH implementations (the main one directly,
# the generated watchdog through its own extracted lock functions) and their
# output must be IDENTICAL once the line prefix is stripped. Only the DEAD
# fallback case may contain a removal command.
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

# A live owner (this shell) and a SUSPENDED one: alive, not running - the
# dangerous state that must never be mistaken for death.
LIVE=$$
sleep 120 & SUSP=$!
# Send SIGSTOP until the kernel reports it. A single kill fired immediately
# after "&" can arrive before the child has a /proc entry and is then lost, and
# asserting on that race made this case fail under a loaded suite. Repeating
# SIGSTOP on an already-stopped process is a no-op.
_STOPPED=0
for _i in $(seq 1 50); do
    kill -STOP "$SUSP" 2>/dev/null
    if grep -q '^State:[[:space:]]*T' "/proc/${SUSP}/status" 2>/dev/null; then
        _STOPPED=1; break
    fi
    sleep 0.1
done
if [ "${_STOPPED}" = "1" ]; then
    assert_eq "the suspended owner really is in state T" "${_STOPPED}" "1"
elif [ -r "/proc/${SUSP}/status" ] && grep -q '^State:' "/proc/${SUSP}/status" 2>/dev/null; then
    skip_test "the suspended owner really is in state T" \
        "this host did not report state T after SIGSTOP; the ALIVE case below still applies"
fi

# NOT a function returning via $( ): the state is a GLOBAL, so it must be read
# in the caller's shell, not in a subshell that throws it away.
classify() {
    _fw_lock_owner_state "$1"
    CLASS_RC=$?
}

# ------------------------------------------------------------------ ALIVE
L="$SANDBOX/alive/active.lock"; mkdir -p "$(dirname "$L")"
mkdir -p "$L"; printf 'tok %s %s\n' "$LIVE" "$(date +%s)" > "$L/owner"
classify "$L"
assert_eq "a live owner classifies as ALIVE" "$CLASS_RC" "0"
assert_eq "and the state string says so" "$FW_LOCK_OWNER_STATE" "ALIVE"

# --------------------------------------------------------------- SUSPENDED
L="$SANDBOX/susp/active.lock"; mkdir -p "$(dirname "$L")"
mkdir -p "$L"; printf 'tok %s 1700000000\n' "$SUSP" > "$L/owner"
classify "$L"
assert_eq "a SIGSTOPped owner is ALIVE, not DEAD" "$CLASS_RC" "0"
assert_eq "and the state string says so" "$FW_LOCK_OWNER_STATE" "ALIVE"

# ------------------------------------------------------------------- DEAD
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

# ------------------------------------------- UNKNOWN: a pid that is not a pid
L="$SANDBOX/nonnum/active.lock"; mkdir -p "$(dirname "$L")"
printf 'token not-a-pid 1700000000\n' > "$L"
classify "$L"
assert_eq "a non-numeric pid is UNKNOWN - /proc/<garbage> is absent for the wrong reason" \
    "$CLASS_RC" "2"
assert_eq "and it is not DEAD" "$FW_LOCK_OWNER_STATE" "UNKNOWN"

L="$SANDBOX/pidzero/active.lock"; mkdir -p "$(dirname "$L")"
printf 'token 0 1700000000\n' > "$L"
classify "$L"
assert_eq "pid 0 is UNKNOWN" "$CLASS_RC" "2"

L="$SANDBOX/pidone/active.lock"; mkdir -p "$(dirname "$L")"
printf 'token 1 1700000000\n' > "$L"
classify "$L"
assert_eq "pid 1 is UNKNOWN" "$CLASS_RC" "2"

L="$SANDBOX/pidoctal/active.lock"; mkdir -p "$(dirname "$L")"
printf 'token 004194303 1700000000\n' > "$L"
classify "$L"
assert_eq "a zero-padded pid is UNKNOWN, never a provable death" "$CLASS_RC" "2"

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

# -------------------------------------------------------------------------
# The generated watchdog's own lock functions, extracted from the script that
# bootstrap.sh really writes. Used by every guidance case below.
# -------------------------------------------------------------------------
_fw_watch_arm "$SANDBOX/snap" 30 "own-lib" >/dev/null 2>&1
SRC="$(_fw_watch_dir)/restore-watchdog.sh"
LIB="$SANDBOX/wd-lib.sh"
awk '/^# This directory belongs to ONE execution/{exit} {print}' "$SRC" > "$LIB" 2>/dev/null
_fw_watch_disarm >/dev/null 2>&1
HAVE_WD=0
[ -s "$LIB" ] && HAVE_WD=1
assert_eq "the generated watchdog's lock prefix was extracted" "$HAVE_WD" "1"

# wd_hint <dir> [proc-dir] - the watchdog's own lock_hint for <dir>/restore.lock,
# with the log prefix removed so it can be compared with the main one. The
# optional proc-dir is the classifiers' TEST-ONLY argument seam (never an
# environment variable); production passes one argument.
wd_hint() {
    local d="$1" pr="${2:-/proc}"
    mkdir -p "$d/state"
    (
        set +u
        . "$LIB" "$SANDBOX/snap" "$d/state" "wd-token" 900 >/dev/null 2>&1
        lock_hint "$pr"
    ) | sed 's/^\[fw-watchdog\] //'
}

# main_hint <lock> [proc-dir] - the main implementation, prefix removed the same
# way and with the same optional seam.
main_hint() {
    LOG_BUFFER=()
    _fw_lock_recovery_hint "$1" "${2:-/proc}"
    printf '%s\n' "${LOG_BUFFER[@]}" | sed 's/^\[INFO\] //'
}

# make_lock <case-dir> <record> - a mkdir-fallback lock holding <record>.
#   NONE   = no owner file at all       OWNDIR = "owner" exists as a directory
make_lock() {
    local d="$1/restore.lock" rec="$2"
    rm -rf "$1"; mkdir -p "$d" || return 1
    case "$rec" in
        NONE)   : ;;
        OWNDIR) mkdir -p "$d/owner" ;;
        *)      printf '%s\n' "$rec" > "$d/owner" ;;
    esac
}

# guidance_case <name> <record> <marker> <expected removal lines>
#
# <marker> is the ONE classification sentence that must appear; <expected
# removal lines> is 0 everywhere except a PROVEN DEAD owner.
guidance_case() {
    local name="$1" rec="$2" marker="$3" want_rm="$4" d="$SANDBOX/m/$1" mg="" wg=""
    make_lock "$d" "$rec"
    mg="$(main_hint "$d/restore.lock")"
    wg="$(wd_hint "$d")"

    assert_eq "[$name] main classifies it: $marker" \
        "$(printf '%s' "$mg" | grep -c "$marker")" "1"
    assert_eq "[$name] main prints $want_rm removal command(s)" \
        "$(printf '%s' "$mg" | grep -c 'rm -rf')" "$want_rm"
    assert_eq "[$name] every removal command is [ -d ]-guarded" \
        "$(printf '%s' "$mg" | grep 'rm -rf' | grep -c '\[ -d ')" "$want_rm"
    assert_eq "[$name] no rmdir is suggested either" \
        "$(printf '%s' "$mg" | grep -c 'rmdir')" "0"
    # Control characters in the ECHOED record are not a decision: the main
    # implementation sanitises them for the TUI, the watchdog logs them raw to
    # its journal. The classification and the commands must match exactly.
    assert_eq "[$name] the generated watchdog gives IDENTICAL guidance" \
        "$(printf '%s' "$mg" | tr -d '\r')" "$(printf '%s' "$wg" | tr -d '\r')"
}

# ------------------------------------------------- main + watchdog guidance
LIVE_REC="tok $LIVE 1700000000"
SUSP_REC="tok $SUSP 1700000000"
DEAD_REC="tok $DEADPID 1700000000"

guidance_case alive            "$LIVE_REC"                "is ALIVE"             "0"
guidance_case susp             "$SUSP_REC"                "is ALIVE"             "0"
guidance_case dead             "$DEAD_REC"                "is DEAD"              "1"
guidance_case empty_record     ""                         "Ownership is UNKNOWN" "0"
guidance_case no_record        "NONE"                     "Ownership is UNKNOWN" "0"
guidance_case token_only       "partial-token"            "Ownership is UNKNOWN" "0"
guidance_case nonnumeric       "token not-a-pid 1700000000" "Ownership is UNKNOWN" "0"
guidance_case pid_zero         "token 0 1700000000"       "Ownership is UNKNOWN" "0"
guidance_case pid_one          "token 1 1700000000"       "Ownership is UNKNOWN" "0"
guidance_case pid_leading_zero "token 004194303 1700000000" "Ownership is UNKNOWN" "0"
guidance_case owner_not_a_file "OWNDIR"                   "Ownership is UNKNOWN" "0"

# ---- the COMPLETE record: the token, the pid and the start time are all
# evidence, and a DEAD pid does not make an incomplete record trustworthy.
# Every one of these carries the same reaped pid 4194303, so ANY leak in the
# validation would surface as a removal command in the DEAD branch.
guidance_case missing_token     "4194303 1700000000"          "Ownership is UNKNOWN" "0"
guidance_case missing_pid       "token 1700000000"            "Ownership is UNKNOWN" "0"
guidance_case missing_timestamp "token 4194303"               "Ownership is UNKNOWN" "0"
guidance_case ts_nonnumeric     "token 4194303 soon"          "Ownership is UNKNOWN" "0"
guidance_case ts_zero           "token 4194303 0"             "Ownership is UNKNOWN" "0"
guidance_case ts_negative       "token 4194303 -1700000000"   "Ownership is UNKNOWN" "0"
guidance_case ts_leading_zero   "token 4194303 01700000000"   "Ownership is UNKNOWN" "0"
guidance_case ts_too_old        "token 4194303 999999999"     "Ownership is UNKNOWN" "0"
guidance_case ts_absurd         "token 4194303 999999999999999" "Ownership is UNKNOWN" "0"
guidance_case extra_field       "token 4194303 1700000000 junk" "Ownership is UNKNOWN" "0"
guidance_case token_glob        "to* 4194303 1700000000"      "Ownership is UNKNOWN" "0"
guidance_case token_slash       "to/ken 4194303 1700000000"   "Ownership is UNKNOWN" "0"
guidance_case token_quote       "to'ken 4194303 1700000000"   "Ownership is UNKNOWN" "0"
# A control character INSIDE the record (not at end of line): msys "head"
# translates a trailing CRLF, so only a mid-record one is portable, and the
# token charset check rejects it on every host.
guidance_case record_ctrl       "$(printf 'to\rken %s 1700000000' "$DEADPID")" \
                                "Ownership is UNKNOWN" "0"

# The classification, not only the wording: a record that does not name a
# process AND a start time is UNKNOWN even when its pid is provably reaped.
for _spec in "no-timestamp:token $DEADPID" "extra:token $DEADPID 1700000000 x" \
             "zero-ts:token $DEADPID 0" "no-pid:token 1700000000"; do
    _n="${_spec%%:*}"; _r="${_spec#*:}"
    L="$SANDBOX/cls-$_n/active.lock"; mkdir -p "$(dirname "$L")"
    mkdir -p "$L"; printf '%s\n' "$_r" > "$L/owner"
    classify "$L"
    assert_eq "classification: an incomplete record is UNKNOWN ($_n)" "$CLASS_RC" "2"
done

# ------------------------- no lock at all: the path does not exist ---------
LOG_BUFFER=()
_fw_lock_recovery_hint "$SANDBOX/absent/restore.lock"
_G="$(printf '%s\n' "${LOG_BUFFER[@]}")"
assert_true "an absent lock is reported as absent" \
    "$(printf '%s' "$_G" | grep -c 'No lock file or directory is present')"
assert_eq "and no removal command is printed for it" \
    "$(printf '%s' "$_G" | grep -c 'rm -rf')" "0"

# ------------------------- /proc unavailable: DEATH CANNOT BE PROVEN ------
# The same record in the same directory, once against the real /proc and once
# against a path that does not exist. Liveness then rests on kill -0 alone, so
# the reaped pid must become UNKNOWN instead of DEAD.
#
# The second argument is the classifiers' TEST-ONLY seam, and it is an
# ARGUMENT: no environment variable is consulted anywhere on this path.
FAKE="$SANDBOX/no-such-proc"
d="$SANDBOX/noproc"; make_lock "$d" "$DEAD_REC"
LOG_BUFFER=(); _fw_lock_recovery_hint "$d/restore.lock" "$FAKE"
_NP="$(printf '%s\n' "${LOG_BUFFER[@]}" | sed 's/^\[INFO\] //')"
assert_eq "without /proc a reaped pid is UNKNOWN, not DEAD" \
    "$(printf '%s' "$_NP" | grep -c 'Ownership is UNKNOWN')" "1"
assert_eq "without /proc no removal command is printed" \
    "$(printf '%s' "$_NP" | grep -c 'rm -rf')" "0"
assert_eq "and the watchdog agrees without /proc" "$_NP" "$(wd_hint "$d" "$FAKE")"

d="$SANDBOX/noproc-live"; make_lock "$d" "$LIVE_REC"
LOG_BUFFER=(); _fw_lock_recovery_hint "$d/restore.lock" "$FAKE"
_NP="$(printf '%s\n' "${LOG_BUFFER[@]}" | sed 's/^\[INFO\] //')"
assert_eq "without /proc a live pid is still ALIVE (kill -0 answers)" \
    "$(printf '%s' "$_NP" | grep -c 'is ALIVE')" "1"
assert_eq "and still no removal command" "$(printf '%s' "$_NP" | grep -c 'rm -rf')" "0"
assert_eq "and the watchdog agrees a live pid is still ALIVE" "$_NP" \
    "$(wd_hint "$d" "$FAKE")"

# --------------- the seam is NOT reachable from the environment -----------
# The previous revision read FW_PROC_ROOT from the environment. That let an
# inherited or exported variable point a liveness test away from the real
# /proc - at a missing tree a reaped owner becomes "unknowable" (an operator
# is denied a recovery they are entitled to), and at a populated tree an
# unknown owner could look dead (a removal nobody proved). Both children below
# EXPORT that variable and must still classify the reaped pid as DEAD.
d="$SANDBOX/env-main"; make_lock "$d" "$DEAD_REC"
cat > "$SANDBOX/procenv_main.sh" <<'PE'
set -u
. "$BOOTPATH"
_fw_lock_owner_state "$1"; _rc=$?
echo "rc=$_rc state=$FW_LOCK_OWNER_STATE"
PE
OUT="$(FW_PROC_ROOT="$FAKE" bash "$SANDBOX/procenv_main.sh" "$d/restore.lock" 2>/dev/null | tail -n 1)"
assert_eq "an exported FW_PROC_ROOT cannot redirect the MAIN classifier" "$OUT" "rc=1 state=DEAD"

cat > "$SANDBOX/procenv_wd.sh" <<'PE'
set -u
. "$LIB" "$SNAP" "$SELF/state" wd-token 900 >/dev/null 2>&1
lock_owner_state; _rc=$?
echo "rc=$_rc state=$OWNER_STATE"
PE
OUT="$(FW_PROC_ROOT="$FAKE" LIB="$LIB" SNAP="$SANDBOX/snap" SELF="$d" \
       bash "$SANDBOX/procenv_wd.sh" 2>/dev/null | tail -n 1)"
assert_eq "an exported FW_PROC_ROOT cannot redirect the WATCHDOG classifier" "$OUT" "rc=1 state=DEAD"

# And the same variable must not SUPPRESS a removal the operator IS entitled
# to: with the exported override in place the DEAD guidance still prints its
# one guarded command, so the environment cannot turn DEAD into UNKNOWN either.
cat > "$SANDBOX/procenv_hint.sh" <<'PE'
set -u
. "$BOOTPATH"
LOG_BUFFER=()
_fw_lock_recovery_hint "$1"
printf '%s\n' "${LOG_BUFFER[@]}"
PE
OUT="$(FW_PROC_ROOT="$FAKE" bash "$SANDBOX/procenv_hint.sh" "$d/restore.lock" 2>/dev/null)"
assert_eq "the exported override does not downgrade the DEAD guidance" \
    "$(printf '%s' "$OUT" | grep -c 'rm -rf')" "1"
assert_eq "and that command is still [ -d ]-guarded" \
    "$(printf '%s' "$OUT" | grep 'rm -rf' | grep -c '\[ -d ')" "1"

# ------------------------------------------------------ operator guidance
L="$SANDBOX/flock/restore.lock"; printf 'holder 12345 1700000000\n' > "$L"
_G="$(main_hint "$L")"
assert_true "flock guidance says the file must never be deleted" \
    "$(printf '%s' "$_G" | grep -c 'NEVER delete it')"
assert_eq "flock guidance prints NO rm command" \
    "$(printf '%s' "$_G" | grep -c 'rm -rf')" "0"
assert_eq "flock guidance prints no rmdir either" \
    "$(printf '%s' "$_G" | grep -c 'rmdir')" "0"
assert_true "flock guidance names the primitive" \
    "$(printf '%s' "$_G" | grep -c 'REGULAR FILE')"
assert_eq "and the watchdog gives IDENTICAL file guidance" "$_G" \
    "$(wd_hint "$SANDBOX/flock")"

# --------------------------------- the DEAD instruction is the WHOLE procedure
d="$SANDBOX/procedure"; make_lock "$d" "$DEAD_REC"
_G="$(main_hint "$d/restore.lock")"
assert_true "the DEAD branch shows the pid is absent as the evidence" \
    "$(printf '%s' "$_G" | grep -c "DEAD: /proc/$DEADPID is absent")"
assert_true "the DEAD branch still asks for a ps confirmation" \
    "$(printf '%s' "$_G" | grep -c 'ps -o pid,stat,cmd')"
assert_true "the removal command names THIS directory" \
    "$(printf '%s' "$_G" | grep 'rm -rf' | grep -c "$d/restore.lock")"

# ------------------------------- structural: only ONE removal, inside DEAD -----
awk '/^_fw_lock_recovery_hint\(\) \{/,/^\}/' "$BOOTPATH" > "$SANDBOX/hint.txt"
assert_eq "the main hint contains exactly one removal command" \
    "$(grep -c 'rm -rf' "$SANDBOX/hint.txt")" "1"
assert_eq "and it is the [ -d ]-guarded directory removal" \
    "$(grep 'rm -rf' "$SANDBOX/hint.txt" | grep -c "\[ -d '")" "1"
assert_eq "it is placed AFTER the DEAD branch opens" \
    "$(awk '/^ +1\)/{f=1} f && /rm -rf/{print "y"; exit}' "$SANDBOX/hint.txt")" "y"

awk '/^lock_hint\(\) \{/,/^\}/' "$SRC" > "$SANDBOX/wdhint.txt"
assert_eq "the watchdog hint contains exactly one removal command" \
    "$(grep -c 'rm -rf' "$SANDBOX/wdhint.txt")" "1"
assert_eq "and it is the [ -d ]-guarded directory removal" \
    "$(grep 'rm -rf' "$SANDBOX/wdhint.txt" | grep -c "\[ -d '")" "1"

# Inspect lock_release ITSELF: the only removal it may perform is a DIRECTORY
# that still names its own token.
awk '/^lock_release\(\) \{/,/^\}/' "$SRC" > "$SANDBOX/rel.txt"
assert_eq "watchdog release guards on a directory" \
    "$(grep -c '\[ -d "${lock}" \] || return 1' "$SANDBOX/rel.txt")" "1"
assert_eq "watchdog release has exactly one removal" \
    "$(grep -c 'rm -rf' "$SANDBOX/rel.txt")" "1"

# ------------------------------ the generated acquire never trusts /proc alone
awk '/^lock_acquire\(\) \{/,/^\}/' "$SRC" > "$SANDBOX/acq.txt"
assert_eq "watchdog acquire classifies via lock_owner_state" \
    "$(grep -c 'lock_owner_state; lst=' "$SANDBOX/acq.txt")" "1"
assert_eq "watchdog acquire never tests /proc/<pid> itself" \
    "$(grep -c '\[ -d "/proc/' "$SANDBOX/acq.txt")" "0"

# ------------------------------ nothing in this file deleted the flock target
assert_true "the flock target survived the whole suite" \
    "$([ -f "$SANDBOX/flock/active.lock" ] && echo y)"
assert_eq "and is still byte-identical" "$(cat "$SANDBOX/flock/active.lock")" \
    "holder $DEADPID 1700000000"

kill -CONT "$SUSP" 2>/dev/null
kill "$SUSP" 2>/dev/null
sandbox_destroy
suite_end
exit $?
