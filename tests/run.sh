#!/bin/bash
# ============================================================
# The complete test suite. One command, one exit status.
#
#   ./tests/run.sh
#
# Returns 0 only when every suite passed. It prints a line per suite, a total,
# and every skipped test WITH its reason, so a skip is never mistaken for a
# pass.
#
# Nothing here touches a live firewall: the xtables binaries are stubs in a
# throwaway sandbox and no test runs csf -r.
# ============================================================
set -u

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$TESTS_DIR/.." && pwd)"
export TESTS_DIR REPO_ROOT

BOOTPATH="$REPO_ROOT/bootstrap.sh"
export BOOTPATH

if [ ! -f "$BOOTPATH" ]; then
    printf 'ERROR: bootstrap.sh not found at %s\n' "$BOOTPATH" >&2
    exit 2
fi

printf 'Repository: %s\n' "$REPO_ROOT"
printf 'Bootstrap : %s\n' "$BOOTPATH"

printf '\n--- syntax: bootstrap.sh ---\n'
SYNTAX_OK=0
if bash -n "$BOOTPATH" 2>/tmp/.suite-syntax.$$; then
    printf '  PASS  bootstrap.sh parses\n'
    SYNTAX_OK=1
else
    printf '  FAIL  bootstrap.sh does not parse\n'
    sed 's/^/        /' /tmp/.suite-syntax.$$ 2>/dev/null
fi
rm -f /tmp/.suite-syntax.$$

TOTAL_PASS=0
TOTAL_FAIL=0
TOTAL_SKIP=0
SUITES_OK=0
SUITES_BAD=0
BAD_LIST=""
SKIP_FILE="$(mktemp "${TMPDIR:-/tmp}/skips.XXXXXX")"
: > "$SKIP_FILE"

run_suite() {
    local f="$1" out="" rc=0 p="" fl="" sk="" rel=""
    rel="${f#"$TESTS_DIR/"}"
    out="$(cd "$REPO_ROOT" && bash "$f" 2>&1)"
    rc=$?

    # Normalise the two output styles into one, so a migrated suite is COUNTED
    # exactly like a new one instead of showing "(no output)".
    #   new suites:   "  PASS  name"
    #   migrated:     "PASS name" / "PASS: name"
    out="$(printf '%s\n' "$out" | sed -E 's/^PASS:? +(.*)$/  PASS  \1/; s/^FAIL:? +(.*)$/  FAIL  \1/')"

    printf '\n--- %s ---\n' "$rel"
    printf '%s\n' "$out" | grep -E '^  (PASS|FAIL|SKIP) ' || printf '  (no output)\n'
    printf '%s\n' "$out" | grep -E '^        ' || true

    p="$(printf '%s\n' "$out" | grep -c '^  PASS ')"
    fl="$(printf '%s\n' "$out" | grep -c '^  FAIL ')"
    sk="$(printf '%s\n' "$out" | grep -c '^  SKIP ')"
    case "$p" in ''|*[!0-9]*) p=0 ;; esac
    case "$fl" in ''|*[!0-9]*) fl=0 ;; esac
    case "$sk" in ''|*[!0-9]*) sk=0 ;; esac

    TOTAL_PASS=$(( TOTAL_PASS + p ))
    TOTAL_FAIL=$(( TOTAL_FAIL + fl ))
    TOTAL_SKIP=$(( TOTAL_SKIP + sk ))

    printf '%s\n' "$out" | grep -A1 '^  SKIP ' | grep '^        reason:' \
        | sed 's|^        reason: ||' \
        | sed "s|^|$rel: |" >> "$SKIP_FILE" 2>/dev/null || true

    if [ "$rc" -eq 0 ] && [ "$fl" -eq 0 ]; then
        SUITES_OK=$(( SUITES_OK + 1 ))
    else
        SUITES_BAD=$(( SUITES_BAD + 1 ))
        BAD_LIST="$BAD_LIST $rel (rc=$rc)"
    fi
}

for f in \
    "$TESTS_DIR"/firewall/verify_test.sh \
    "$TESTS_DIR"/firewall/watch_lifecycle_test.sh \
    "$TESTS_DIR"/firewall/lock_test.sh \
    "$TESTS_DIR"/firewall/lock_lifecycle_test.sh \
    "$TESTS_DIR"/firewall/lock_acquire_test.sh \
    "$TESTS_DIR"/firewall/lock_ownership_test.sh \
    "$TESTS_DIR"/firewall/lock_pause_test.sh \
    "$TESTS_DIR"/firewall/watchdog_script_test.sh \
    "$TESTS_DIR"/firewall/flock_linux_test.sh \
    "$TESTS_DIR"/firewall/snapshot_test.sh \
    "$TESTS_DIR"/firewall/rollback_coordination_test.sh \
    "$TESTS_DIR"/legacy/*_test.sh
do
    [ -f "$f" ] || continue
    run_suite "$f"
done

printf '\n============================================================\n'
printf 'SUITES   %s passed, %s failed\n' "$SUITES_OK" "$SUITES_BAD"
if [ "$SUITES_BAD" -gt 0 ]; then
    printf 'FAILED  %s\n' "$BAD_LIST"
fi
printf 'TESTS    %s passed, %s failed, %s skipped\n' \
    "$TOTAL_PASS" "$TOTAL_FAIL" "$TOTAL_SKIP"

if [ -s "$SKIP_FILE" ]; then
    printf '\nSkipped, with reasons:\n'
    sed 's/^/  - /' "$SKIP_FILE"
fi
rm -f "$SKIP_FILE"

printf '============================================================\n'

if [ "$SYNTAX_OK" -ne 1 ] || [ "$TOTAL_FAIL" -ne 0 ] || [ "$SUITES_BAD" -ne 0 ]; then
    printf 'RESULT: FAIL\n'
    exit 1
fi
printf 'RESULT: PASS\n'
exit 0
