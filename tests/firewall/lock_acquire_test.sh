#!/bin/bash
# ============================================================
# ACQUISITION AND RELEASE OWNERSHIP.
#
# The defect these cases exist to prevent: a TOKEN on disk was treated as
# proof of ownership, in both directions.
#
#   * acquisition: if the owner record spelled our token, _fw_lock_acquire
#     returned 2 ("already held by this execution") WITHOUT the kernel or
#     mkdir having granted anything, and _fw_watch_claim treats 0 and 2 as
#     "the slot is mine". A stale line from an earlier release, or a reused
#     pid, was therefore enough to run a second configure attempt beside the
#     one that really holds the lock.
#   * release: a directory whose owner record named our token was removed
#     even when this process had no record of taking it - deleting a lock
#     somebody else holds.
#
# The rule now: ownership is proved IN PROCESS (FW_LOCK_TOKENS / LOCK_HELD) or
# not at all. The owner record is a NAME, not a fact.
# ============================================================
set -u
. "$(dirname "${BASH_SOURCE[0]}")/../lib/harness.sh"
. "$TESTS_DIR/lib/sandbox.sh"

sandbox_init || { echo "sandbox_init failed" >&2; exit 1; }
load_bootstrap

suite_begin "firewall/lock_acquire"

# A pid that has been REAPED cannot name a process, so a record carrying it
# is provably DEAD. The old constant 4194303 was only a guess: it is the
# highest pid Linux can allocate (pid_max = 4194304), so a long-lived host
# really can have it. Spawn and reap one instead, and assert the fixtures
# below - a wrong DEADPID would silently turn "a reaped pid" into "a live
# process", and a wrong LIVE does the opposite.
dead_pid() {
    local _p
    ( : ) & _p=$!
    wait "$_p" 2>/dev/null
    printf '%s' "$_p"
}
DEADPID="$(dead_pid)"
LIVE=$$                                    # this shell: certainly a live pid

assert_true "[fixture] DEADPID ($DEADPID) names no live process" \
    "$(kill -0 "$DEADPID" 2>/dev/null && echo n || echo y)"
assert_true "[fixture] LIVE ($LIVE) is this live shell" \
    "$(kill -0 "$LIVE" 2>/dev/null && echo y)"
ROOT="$SANDBOX/agent/fw/watch"
mkdir -p "$ROOT"

# mk_lock <path> <record> - a mkdir-fallback lock directory holding <record>.
#   NONE = no owner file at all.
mk_lock() {
    local d="$1" rec="$2"
    rm -rf "$d"; mkdir -p "$d" || return 1
    case "$rec" in NONE) : ;; *) printf '%s\n' "$rec" > "$d/owner" ;; esac
}

# fallback <cmd...> - run with flock reported as ABSENT, so the mkdir branch
# is exercised even on a host that has util-linux flock. "command" is a
# regular builtin and a shell function takes precedence over it, which is the
# whole trick; it is removed again before returning.
fallback() {
    command() {
        if [ "$1" = "-v" ] && [ "$2" = "flock" ]; then return 1; fi
        builtin command "$@"
    }
    "$@"; local _rc=$?
    unset -f command
    return $_rc
}

# ---------------------------------------------------------------- 1. re-entry
# A free lock, taken twice by the same process: the second call must answer
# "already mine" - and it must be the REGISTRY that says so.
L="$ROOT/reentry.lock"
fallback _fw_lock_acquire "$L" "arm-$$" 900
assert_eq "[1] a free fallback lock is acquired" "$?" "0"
assert_true "[1] the registry records the hold" "$(_fw_lock_held_by_me "$L" && echo y)"
fallback _fw_lock_acquire "$L" "arm-$$" 900
assert_eq "[1] the SAME process re-enters (rc 2)" "$?" "2"

# --------------------------------------------------- 2-7. matching-token traps
# Every record below carries OUR token, so the old shortcut would have said
# "mine". Each one must fail closed and leave the directory untouched.
match_case() {
    local n="$1" rec="$2" why="$3" rc=0
    local d="$ROOT/match-$n"
    mk_lock "$d" "$rec"
    fallback _fw_lock_acquire "$d" "arm-$$" 900; rc=$?
    assert_eq "[$n] matching token + $why fails closed" "$rc" "1"
    assert_true "[$n] the foreign directory is preserved" "$([ -d "$d" ] && echo y)"
    assert_false "[$n] this process does not claim it" "$(_fw_lock_held_by_me "$d" && echo y)"
}

match_case missing-pid   "arm-$$"                       "a missing pid"
match_case no-ts         "arm-$$ $DEADPID"             "a missing timestamp"
match_case bad-ts        "arm-$$ $DEADPID soon"        "a malformed timestamp"
match_case extra        "arm-$$ $DEADPID 1700000000 x" "an extra field"
match_case live-pid     "arm-$$ $LIVE 1700000000"      "another LIVE process"
match_case dead-pid     "arm-$$ $DEADPID 1700000000"   "a reaped pid"

# -------------------------------------------------- 8-9. different token
d="$ROOT/other-live"; mk_lock "$d" "ghost $LIVE 1700000000"
fallback _fw_lock_acquire "$d" "arm-$$" 900
assert_eq "[8] a different token against a LIVE owner fails" "$?" "1"
assert_true "[8] the lock is preserved" "$([ -d "$d" ] && echo y)"

d="$ROOT/other-bad"; mk_lock "$d" "ghost 1700000000"
fallback _fw_lock_acquire "$d" "arm-$$" 900
assert_eq "[9] a different token against a MALFORMED owner fails" "$?" "1"
assert_true "[9] the malformed lock is preserved" "$([ -d "$d" ] && echo y)"

# ------------------------------- 10. release without registered ownership
# The process never acquired this lock; its record names our token anyway.
d="$ROOT/stale-release"; mk_lock "$d" "arm-$$ $LIVE 1700000000"
_fw_lock_release "$d" "arm-$$"
assert_eq "[10] a release with no registered ownership refuses" "$?" "1"
assert_true "[10] the foreign directory still exists" "$([ -d "$d" ] && echo y)"
assert_eq "[10] and its record is untouched" "$(cat "$d/owner")" "arm-$$ $LIVE 1700000000"

# ---------------------------------------- 11. normal release after acquisition
d="$ROOT/normal-release"
fallback _fw_lock_acquire "$d" "arm-$$" 900
assert_eq "[11] acquire for the release case" "$?" "0"
_fw_lock_release "$d" "arm-$$"
assert_eq "[11] release succeeds for the acquirer" "$?" "0"
assert_true "[11] the fallback DIRECTORY is gone" "$([ ! -e "$d" ] && echo y)"
assert_false "[11] and the registry no longer holds it" "$(_fw_lock_held_by_me "$d" && echo y)"

# A second release is not an error and touches nothing.
_fw_lock_release "$d" "arm-$$"
assert_eq "[11] a second release is a no-op" "$?" "0"

# ---------------------------------- flock targets: never unlinked, never trusted
# A REGULAR FILE whose stale line names our token. The kernel is asked and
# refuses, so it is NOT ours - and the file must survive byte-identical.
L="$ROOT/flock.lock"
printf 'arm-$$ $DEADPID 1700000000\n' > "$L"
_BEFORE="$(cat "$L")"
sandbox_flock_shim always-deny
_fw_lock_acquire "$L" "arm-$$" 900
_DENY=$?
sandbox_flock_unshim
assert_eq "[f1] a refused flock with a matching token fails closed" "$_DENY" "1"
assert_true "[f1] the flock target still exists" "$([ -f "$L" ] && echo y)"
assert_eq "[f1] and is byte-identical" "$(cat "$L")" "$_BEFORE"

# The same file with a GRANTING kernel: the lock really is free, so the stale
# token must NOT block a legitimate acquisition.
sandbox_flock_shim always-ok
_fw_lock_acquire "$L" "arm-$$" 900
_GRANT=$?
sandbox_flock_unshim
assert_eq "[f2] a granted flock succeeds despite a stale matching token" "$_GRANT" "0"
_fw_lock_release "$L" "arm-$$"
assert_true "[f2] the flock target is kept after release" "$([ -f "$L" ] && echo y)"

# ------------------------------------------------- generated watchdog parity
_fw_watch_arm "$SANDBOX/snap" 30 "acq-lib" >/dev/null 2>&1
SRC="$(_fw_watch_dir)/restore-watchdog.sh"
LIB="$SANDBOX/wd-lib.sh"
awk '/^# This directory belongs to ONE execution/{exit} {print}' "$SRC" > "$LIB" 2>/dev/null
_fw_watch_disarm >/dev/null 2>&1
assert_true "the watchdog's lock prefix was extracted" "$([ -s "$LIB" ] && echo y)"

# wd <dir> <token> - run the watchdog's lock_acquire against <dir>/restore.lock.
# lock_acquire's own log is discarded so the output is EXACTLY "rc=<n>",
# which lets a case assert on it instead of merely grepping for it.
wd() {
    ( set +u
      . "$LIB" "$SANDBOX/snap" "$1/state" "$2" 900 >/dev/null 2>&1
      lock_acquire >/dev/null 2>&1; echo "rc=$?" )
}

for spec in "missing-ts:wd-$$ $DEADPID" "live:wd-$$ $LIVE 1700000000" \
            "dead:wd-$$ $DEADPID 1700000000" "extra:wd-$$ $DEADPID 1700000000 x"; do
    n="${spec%%:*}"; rec="${spec#*:}"; d="$ROOT/wd-$n"
    # The watchdog's lock is "${state%/*}/restore.lock" and wd() passes
    # <d>/state, so the fixture MUST live at <d>/restore.lock. It used to be
    # written to <d>/owner, which the watchdog never reads: the lock it then
    # took was a fresh FREE one and the case proved nothing about ownership.
    mk_lock "$d/restore.lock" "$rec"
    out="$(wd "$d" "wd-$$")"
    # Exact comparison, so this can FAIL. The old form asserted on
    # "$(grep -c ...)": grep -c always prints a number and "0" is a non-empty
    # string, so assert_true passed even when the watchdog ACCEPTED the lock.
    assert_eq "[w-$n] the watchdog refuses a matching token" "$out" "rc=1"
    assert_true "[w-$n] the directory is preserved" "$([ -d "$d/restore.lock" ] && echo y)"
done

# The watchdog's release must not delete on a token alone either: nothing was
# acquired in this process, so the directory stays.
d="$ROOT/wd-release"; mk_lock "$d/restore.lock" "wd-$$ $LIVE 1700000000"
( set +u
  . "$LIB" "$SANDBOX/snap" "$d/state" "wd-$$" 900 >/dev/null 2>&1
  lock_release; echo "rc=$?" ) > "$SANDBOX/wd-rel.out" 2>&1
assert_eq "[w-release] releasing without acquiring reports not-ours" \
    "$(tail -n 1 "$SANDBOX/wd-rel.out")" "rc=1"
assert_true "[w-release] the lock directory is not removed" "$([ -d "$d/restore.lock" ] && echo y)"
assert_eq "[w-release] its record is untouched" "$(head -n 1 "$d/restore.lock/owner")" "wd-$$ $LIVE 1700000000"

# A real watchdog acquisition on a FREE lock, acquired and released in the
# SAME process - the only way LOCK_HELD can be true at release time.
d="$ROOT/wd-normal"; rm -rf "$d"; mkdir -p "$d"
( set +u
  . "$LIB" "$SANDBOX/snap" "$d/state" "wd-ok" 900 >/dev/null 2>&1
  lock_acquire; echo "acq=$?"
  lock_release; echo "rel=$?" ) > "$SANDBOX/wd-normal.out" 2>&1
assert_eq "[w-normal] a free lock is acquired" "$(grep -c '^acq=0$' "$SANDBOX/wd-normal.out")" "1"
assert_eq "[w-normal] release after acquisition succeeds" \
    "$(grep -c '^rel=0$' "$SANDBOX/wd-normal.out")" "1"
assert_true "[w-normal] and the directory is gone" "$([ ! -e "$d/restore.lock" ] && echo y)"

# ------------------------------------- 12. _fw_watch_claim cannot be fooled
# A fresh agent root, so the claim has a clean slot. The lock record spells the
# exact token _fw_watch_claim uses - and is malformed - which is precisely the
# state that used to produce rc 2 and a silent "slot is mine".
OLD_AGENT="$AGENT_DIR"
AGENT_DIR="$SANDBOX/claimbase"; mkdir -p "$AGENT_DIR"
CR="$(_fw_watch_root)"; mkdir -p "$CR"
mk_lock "$CR/active.lock" "arm-$$ $DEADPID"
printf 'dead-exec\n' > "$CR/active.id"
_fw_watch_claim "fresh-exec" >/dev/null 2>&1
assert_eq "[12] a matching-token malformed lock is NOT claimed" "$?" "1"
assert_eq "[12] active.id is left to its real owner" "$(cat "$CR/active.id")" "dead-exec"
assert_true "[12] the foreign lock directory is preserved" "$([ -d "$CR/active.lock" ] && echo y)"

# Positive control: on a FREE slot the claim succeeds, and a second claim by
# the same process is accepted because the REGISTRY holds it.
rm -rf "$CR/active.lock" "$CR/active.id"
_fw_watch_claim "fresh-exec" >/dev/null 2>&1
assert_eq "[12] a free slot is claimed" "$?" "0"
assert_eq "[12] the pointer names the new execution" "$(cat "$CR/active.id" 2>/dev/null)" "fresh-exec"
_fw_watch_claim "same-exec" >/dev/null 2>&1
assert_eq "[12] a second claim by the same process is accepted" "$?" "0"
assert_true "[12] and the registry still holds the slot" "$(_fw_lock_held_by_me "$CR/active.lock" && echo y)"
_fw_lock_release "$CR/active.lock" "arm-$$"
AGENT_DIR="$OLD_AGENT"

# ------------------------- 13. the registry proves a PAST acquisition only
# The registry says this process took <path> ONCE. It does not say the
# directory at <path> now is still the one it created: if it was removed and
# re-created by somebody else, deleting it would hand that other process's
# lock away. The generated watchdog already refuses this; the main
# implementation must too.
# The private name is fixed from here on so the parked location can be asserted.
PRIV=""
_fw_release_name() { printf '%s' "${PRIV}"; }
d="$ROOT/replaced-lock"
fallback _fw_lock_acquire "$d" "mine-$$" 900
assert_eq "[13] the lock is acquired first" "$?" "0"
rm -rf "$d"
mkdir -p "$d"
printf 'foreign %s 1700000000\n' "$DEADPID" > "$d/owner"
PRIV="$ROOT/replaced-private"
_fw_lock_release "$d" "mine-$$"
assert_eq "[13] a release refuses a directory it no longer owns" "$?" "1"
assert_true "[13] the foreign lock is left exactly where it is" "$([ -d "$d" ] && echo y)"
assert_eq "[13] with its record untouched" "$(cat "$d/owner")" "foreign $DEADPID 1700000000"
assert_true "[13] and nothing was moved to the private path" "$([ ! -e "$PRIV" ] && echo y)"

# ------------- 14. the ownership check and the delete are not atomic together
# The release reads the owner record and THEN deletes the directory. If the
# directory is replaced in that window, a token-only check deletes a lock it
# does not own. The interleaving is FORCED, never timed: _fw_lock_owner is
# wrapped so that, after answering with the record it read, it performs the
# replacement before returning.
d="$ROOT/race-lock"
fallback _fw_lock_acquire "$d" "race-$$" 900
assert_eq "[race] the lock is acquired first" "$?" "0"
PRIV="$ROOT/race-private"

_orig_lock_owner() {
    local _f="$1"
    [[ -f "${_f}" ]] && { head -n 1 "${_f}" 2>/dev/null; return 0; }
    [[ -f "${_f}/owner" ]] && { head -n 1 "${_f}/owner" 2>/dev/null; return 0; }
    return 0
}
_fw_lock_owner() {
    local _out=""
    _out="$(_orig_lock_owner "$1")"
    # Only the SHARED path is replaced, and only once: the release reads its
    # private name too, and a second replacement would corrupt the case.
    if [[ -n "${RACE_TARGET:-}" && "$1" == "$d" ]]; then
        RACE_TARGET=""
        rm -rf "$d"; mkdir -p "$d"
        printf 'foreign %s 1700000000\n' "${DEADPID}" > "$d/owner"
    fi
    printf '%s' "${_out}"
}
RACE_TARGET="$d"
_fw_lock_release "$d" "race-$$"
RACE_RC=$?
RACE_TARGET=""
assert_eq "[race] the release refuses after the replacement" "$RACE_RC" "1"
assert_eq "[race] the displaced record is put back" \
    "$(head -n 1 "$d/owner")" "foreign $DEADPID 1700000000"
assert_true "[race] and the path is not left free" "$([ -d "$d" ] && echo y)"
# ---------- 15. the private release path is RESERVED, never replaced ----------
# mkdir on the private name is exclusive. If something already lives there,
# the release must delete nothing at all - not the lock, not the private path.
d="$ROOT/reserve-lock"
fallback _fw_lock_acquire "$d" "res-$$" 900
assert_eq "[reserve] the lock is acquired" "$?" "0"
PRIV="$ROOT/reserve-private"; mkdir -p "$PRIV"; printf 'keep\n' > "$PRIV/keep"
_fw_lock_release "$d" "res-$$"
assert_eq "[reserve] a taken private path makes the release refuse" "$?" "1"
assert_true "[reserve] the lock is preserved" "$([ -d "$d" ] && echo y)"
assert_eq "[reserve] the private path is untouched" "$(cat "$PRIV/keep")" "keep"

# ------ 16. a rename-back can never replace a lock acquired meanwhile ------
# Process A moves its directory away, finds it foreign and (in the old code)
# renames it back. Process B acquires the path in exactly that window: the
# SECOND mv is wrapped so B mkdirs the path just before it runs. rename(2)
# REPLACES an existing EMPTY directory, so the rename-back would destroy
# B's fresh lock. A must never attempt it: B's directory stays empty and
# A's foreign directory stays parked under the private name.
d="$ROOT/restore-race"
fallback _fw_lock_acquire "$d" "rr-$$" 900
assert_eq "[restore-race] the lock is acquired" "$?" "0"
PRIV="$ROOT/restore-private"; rm -rf "$PRIV"
LOG_BUFFER=()
MV_CALLS=0
mv() {
    MV_CALLS=$((MV_CALLS + 1))
    # B completes its acquisition in the window between A's pre-check and
    # the rename itself: the path looks free, so B's mkdir succeeds.
    if [[ "${MV_CALLS}" -eq 1 && -n "${B_PATH:-}" ]]; then
        rm -rf "${B_PATH}"; mkdir -p "${B_PATH}"
        printf 'b-owner %s 1700000000\n' "${LIVE}" > "${B_PATH}/owner"
        B_PATH=""
    fi
    command mv "$@"
}
B_PATH="$d"
_fw_lock_release "$d" "rr-$$"
RR_RC=$?
unset -f mv
assert_eq "[restore-race] the release refuses" "$RR_RC" "1"
assert_eq "[restore-race] the displaced record is put back" \
    "$(head -n 1 "$d/owner")" "b-owner $LIVE 1700000000"
assert_true "[restore-race] and the path is not left free" "$([ -d "$d" ] && echo y)"
assert_eq "[restore-race] the condition is reported" \
    "$(printf '%s\n' "${LOG_BUFFER[@]:-}" | grep -c 'did not name this process')" "1"

# ---------- 17. the watchdog release has the same guarantees ----------
# Every case FORCES the mkdir fallback (a command() override hides flock),
# so it behaves identically on a host that has util-linux flock.

# [w-race] a replacement at the lock path during the release is preserved
d="$ROOT/wd-race"; rm -rf "$d"; mkdir -p "$d"
( set +u
  . "$LIB" "$SANDBOX/snap" "$d/state" "wd-race" 900 >/dev/null 2>&1
  command() { if [ "$1" = "-v" ] && [ "$2" = "flock" ]; then return 1; fi; builtin command "$@"; }
  lock_acquire >/dev/null 2>&1; echo "acq=$?"
  unset -f command
  eval "$(declare -f lock_owner | sed 's/^lock_owner/_wd_orig_owner/')"
  lock_owner() {
      local _out="" _t=""
      _out="$(_wd_orig_owner "$@")"
      if [ -n "${RACE_TARGET:-}" ] && [ "${1:-${lock}}" = "${lock}" ]; then
          RACE_TARGET=""
          rm -rf "${lock}"; mkdir -p "${lock}"
          printf 'foreign %s 1700000000\n' "$DEADPID" > "${lock}/owner"
      fi
      printf '%s' "${_out}"
  }
  RACE_TARGET="${lock}"
  lock_release; echo "rc=$?"
) > "$SANDBOX/wd-race.out" 2>&1
assert_eq "[w-race] the watchdog release refuses after the replacement" \
    "$(grep -c '^rc=1$' "$SANDBOX/wd-race.out")" "1"
assert_eq "[w-race] the displaced record is put back" \
    "$(head -n 1 "$d/restore.lock/owner")" "foreign $DEADPID 1700000000"
assert_true "[w-race] and the path is not left free" "$([ -d "$d/restore.lock" ] && echo y)"

# [w-collide] a taken private path makes the watchdog release refuse
d="$ROOT/wd-collide"; rm -rf "$d"; mkdir -p "$d"
( set +u
  . "$LIB" "$SANDBOX/snap" "$d/state" "wd-collide" 900 >/dev/null 2>&1
  command() { if [ "$1" = "-v" ] && [ "$2" = "flock" ]; then return 1; fi; builtin command "$@"; }
  lock_acquire >/dev/null 2>&1; echo "acq=$?"
  unset -f command
  mkdir -p "$d/private"; printf 'keep\n' > "$d/private/keep"
  release_name() { printf '%s' "$d/private"; }
  lock_release; echo "rc=$?"
) > "$SANDBOX/wd-collide.out" 2>&1
assert_eq "[w-collide] the release refuses a taken private path" \
    "$(grep -c '^rc=1$' "$SANDBOX/wd-collide.out")" "1"
assert_true "[w-collide] the lock is preserved" "$([ -d "$d/restore.lock" ] && echo y)"
assert_eq "[w-collide] the private path is untouched" "$(cat "$d/private/keep")" "keep"

# [w-foreign] a record that is no longer ours is never deleted
d="$ROOT/wd-foreign"; rm -rf "$d"; mkdir -p "$d"
( set +u
  . "$LIB" "$SANDBOX/snap" "$d/state" "wd-foreign" 900 >/dev/null 2>&1
  command() { if [ "$1" = "-v" ] && [ "$2" = "flock" ]; then return 1; fi; builtin command "$@"; }
  lock_acquire >/dev/null 2>&1; echo "acq=$?"
  unset -f command
  printf 'foreign %s 1700000000\n' "$DEADPID" > "${lock}/owner"
  lock_release; echo "rc=$?"
) > "$SANDBOX/wd-foreign.out" 2>&1
assert_eq "[w-foreign] the release refuses a foreign record" \
    "$(grep -c '^rc=1$' "$SANDBOX/wd-foreign.out")" "1"
assert_true "[w-foreign] the foreign lock is left exactly where it is" "$([ -d "$d/restore.lock" ] && echo y)"
assert_eq "[w-foreign] with its record untouched" \
    "$(head -n 1 "$d/restore.lock/owner")" "foreign $DEADPID 1700000000"
PARKED="$(ls -d "$d"/restore.lock.releasing.* 2>/dev/null | head -n 1)"
assert_true "[w-foreign] and nothing was moved to a private path" "$([ -z "${PARKED}" ] && echo y)"

# [w-restore-race] the watchdog never renames a foreign lock back over a
# lock acquired meanwhile (the second mv would be that rename-back).
d="$ROOT/wd-rr"; rm -rf "$d"; mkdir -p "$d"
( set +u
  . "$LIB" "$SANDBOX/snap" "$d/state" "wd-rr" 900 >/dev/null 2>&1
  command() { if [ "$1" = "-v" ] && [ "$2" = "flock" ]; then return 1; fi; builtin command "$@"; }
  lock_acquire >/dev/null 2>&1; echo "acq=$?"
  unset -f command
  mv_calls=0
  mv() {
      mv_calls=$((mv_calls + 1))
      if [ "${mv_calls}" -eq 1 ] && [ -n "${B_PATH:-}" ]; then
          rm -rf "${B_PATH}"; mkdir -p "${B_PATH}"
          printf 'foreign %s 1700000000\n' "$DEADPID" > "${B_PATH}/owner"
          B_PATH=""
      fi
      command mv "$@"
  }
  B_PATH="${lock}"
  lock_release; echo "rc=$?"
  unset -f mv
) > "$SANDBOX/wd-rr.out" 2>&1
assert_eq "[w-restore-race] the release refuses" "$(grep -c '^rc=1$' "$SANDBOX/wd-rr.out")" "1"
assert_eq "[w-restore-race] the displaced record is put back" \
    "$(head -n 1 "$d/restore.lock/owner")" "foreign $DEADPID 1700000000"
assert_true "[w-restore-race] and the path is not left free" "$([ -d "$d/restore.lock" ] && echo y)"
PARKED="$(ls -d "$d"/restore.lock.releasing.* 2>/dev/null | head -n 1)"
assert_true "[w-restore-race] with no private leftover" "$([ -z "${PARKED}" ] && echo y)"

_fw_lock_owner() { _orig_lock_owner "$@"; }
unset -f _orig_lock_owner
unset -f _fw_release_name

sandbox_destroy
suite_end
exit $?
