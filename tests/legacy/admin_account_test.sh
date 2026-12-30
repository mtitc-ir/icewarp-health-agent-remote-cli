#!/bin/bash
# ============================================================
# Bootstrap TUI item 18 - Manage IceWarp Administrator Account.
#
# Every case uses a throwaway IW_ROOT and a mock tool.sh: no real IceWarp
# directory, account or password is touched. The mock records argv in
# tool_argv and batch stdin in tool_stdin; the production code must send
# writes through batch stdin, never through argv.
# ============================================================
set -u
. "$(dirname "${BASH_SOURCE[0]}")/../lib/harness.sh"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/admin-suite.XXXXXX")" || { echo "mktemp failed" >&2; exit 1; }
export AGENT_DIR="$TMP/agent"
export HEALTH_AGENT_DIR="$TMP/agent"
mkdir -p "$AGENT_DIR" || exit 1
export HEALTH_AGENT_NO_MAIN=1
load_bootstrap
TMP_DIR="$TMP"
LOG_FILE=""

# ---- mock tool.sh ----------------------------------------------------------
# accounts.txt: email|u_admin|u_domainadmin|u_webadmin|u_accountdisabled
cat > "$TMP/mock-tool.sh" <<'TOOL'
#!/bin/bash
root="$(cd "$(dirname "$0")" && pwd)"
case_dir="$(dirname "$root")"
printf '%s\n' "$*" >> "$case_dir/tool_argv"

process_batch() {
    local line="$1" acct rest admin da wa
    case "$line" in
        "set account "*)
            rest="${line#set account }"
            acct="${rest%% *}"
            if [[ -f "$case_dir/write_fail" ]]; then
                printf 'Account %s save problem.\n' "$acct"
                return 3
            fi
            if ! grep -qF "$acct|" "$case_dir/accounts.txt" 2>/dev/null; then
                printf 'Account %s not found.\n' "$acct"
                return 3
            fi
            if [[ "$rest" != *' u_password "'* ]]; then
                printf 'Account %s save problem.\n' "$acct"
                return 3
            fi
            if [[ -f "$case_dir/verify_fail_write" ]]; then
                : > "$case_dir/get_fail"
            fi
            printf 'Account %s updated.\n' "$acct"
            return 0
            ;;
        "create account "*)
            rest="${line#create account }"
            acct="${rest%% *}"
            if [[ -f "$case_dir/write_fail" || -f "$case_dir/create_refuse" ]]; then
                printf 'Account %s save problem.\n' "$acct"
                return 3
            fi
            if grep -qF "$acct|" "$case_dir/accounts.txt" 2>/dev/null; then
                printf 'Account %s already exists.\n' "$acct"
                return 3
            fi
            if [[ "$rest" != *' u_password "'* || "$rest" != *' u_admin 1'* ]]; then
                printf 'Account %s save problem.\n' "$acct"
                return 3
            fi
            admin=1; da=0; wa=0
            [[ -f "$case_dir/create_plain" ]] && admin=0
            [[ -f "$case_dir/create_domainadmin" ]] && da=1
            [[ -f "$case_dir/create_webadmin" ]] && wa=1
            printf '%s|%s|%s|%s|0\n' "$acct" "$admin" "$da" "$wa" >> "$case_dir/accounts.txt"
            mkdir -p "$case_dir/mail/$acct"
            if [[ -f "$case_dir/create_with_adminperm" ]]; then
                : > "$case_dir/mail/$acct/adminperm.dat"
            fi
            if [[ -f "$case_dir/verify_fail_write" ]]; then
                : > "$case_dir/get_fail"
            fi
            printf 'Account %s created.\n' "$acct"
            return 0
            ;;
        *)
            printf 'Unsupported batch line.\n'
            return 2
            ;;
    esac
}

cmd="${1:-}"
if [[ "$cmd" == "get" ]]; then
    obj="${2:-}"
    if [[ "$obj" == "system" ]]; then
        shift 2
        if [[ -f "$case_dir/policy_fail" ]]; then
            printf 'Property c_accounts_policies_pass_enable not found\n'
            exit 0
        fi
        disabled=0
        [[ -f "$case_dir/policy_disabled" ]] && disabled=1
        for key in "$@"; do
            case "$key" in
                c_accounts_policies_pass_enable) val=1; [[ "$disabled" == "1" ]] && val=0 ;;
                c_accounts_policies_pass_minlength) val=10; [[ "$disabled" == "1" ]] && val=0 ;;
                c_accounts_policies_pass_digits) val=1; [[ "$disabled" == "1" ]] && val=0 ;;
                c_accounts_policies_pass_nonalphanum) val=0 ;;
                c_accounts_policies_pass_useralias) val=1; [[ "$disabled" == "1" ]] && val=0 ;;
                c_accounts_policies_pass_alpha) val=1; [[ "$disabled" == "1" ]] && val=0 ;;
                c_accounts_policies_pass_upperalpha) val=1; [[ "$disabled" == "1" ]] && val=0 ;;
                *) printf 'Property %s not found\n' "$key"; exit 0 ;;
            esac
            printf '%s: %s\n' "$key" "$val"
        done
        exit 0
    fi
    if [[ "$obj" == "account" ]]; then
        acct="${3:-}"
        shift 3
        if [[ -f "$case_dir/get_fail" ]]; then
            printf 'Error: account database is unavailable.\n'
            exit 1
        fi
        if [[ "$acct" == "*@*" ]]; then
            while IFS='|' read -r e ua da wa dis; do
                [[ -z "$e" ]] && continue
                printf '%s\n' "$e"
                printf 'u_admin: %s\n' "${ua:-0}"
                printf 'u_domainadmin: %s\n' "${da:-0}"
                printf 'u_webadmin: %s\n' "${wa:-0}"
                printf 'u_accountdisabled: %s\n' "${dis:-0}"
                printf '\n'
            done < "$case_dir/accounts.txt" 2>/dev/null
            exit 0
        fi
        found=""
        while IFS='|' read -r e ua da wa dis; do
            [[ "$e" == "$acct" ]] || continue
            found=1
            for key in "$@"; do
                case "$key" in
                    u_admin) printf 'u_admin: %s\n' "${ua:-0}" ;;
                    u_domainadmin) printf 'u_domainadmin: %s\n' "${da:-0}" ;;
                    u_webadmin) printf 'u_webadmin: %s\n' "${wa:-0}" ;;
                    u_accountdisabled) printf 'u_accountdisabled: %s\n' "${dis:-0}" ;;
                    u_fullmailboxpath)
                        if [[ -f "$case_dir/path_fail" ]]; then
                            printf 'Property u_fullmailboxpath not found\n'
                        elif [[ -f "$case_dir/path_override" ]]; then
                            printf 'u_fullmailboxpath: %s\n' "$(cat "$case_dir/path_override")"
                        else
                            printf 'u_fullmailboxpath: %s/mail/%s/\n' "$case_dir" "$e"
                        fi
                        ;;
                    *) printf 'Property %s not found\n' "$key" ;;
                esac
            done
        done < "$case_dir/accounts.txt" 2>/dev/null
        if [[ -z "$found" ]]; then
            printf 'Account %s not found.\n' "$acct"
            exit 3
        fi
        exit 0
    fi
    printf 'Unsupported get object.\n'
    exit 2
fi

if [[ "$cmd" == "file" && "${2:-}" == "batch" ]]; then
    rc=0
    seen=0
    while IFS= read -r line || [[ -n "$line" ]]; do
        seen=1
        printf '%s\n' "$line" >> "$case_dir/tool_stdin"
        process_batch "$line" || rc=$?
    done
    [[ "$seen" == "1" ]] || rc=2
    exit "$rc"
fi

printf 'Unsupported tool invocation: %s\n' "$cmd"
exit 2
TOOL
chmod +x "$TMP/mock-tool.sh" || exit 1

# ---- helpers ---------------------------------------------------------------
new_case() {
    CASE="$(mktemp -d "$TMP/case.XXXXXX")" || return 1
    ROOT="$CASE/icewarp"
    mkdir -p "$ROOT" "$CASE/mail" || return 1
    cp "$TMP/mock-tool.sh" "$ROOT/tool.sh" || return 1
    chmod +x "$ROOT/tool.sh" || return 1
    : > "$CASE/accounts.txt"
    : > "$CASE/tool_argv"
    : > "$CASE/tool_stdin"
    IW_ROOT="$ROOT"
    LOG_BUFFER=()
    SHOW_PANE_LAST=""
    CONFIRM_RC=0
    CONFIRM_CALLS=0
    CONFIRM_PROMPT=""
    KEY_ANSWER=""
    INPUT_ANSWER=""
    INPUT_CANCEL=""
    PW_QUEUE=()
    PW_INDEX=0
    _admin_is_root() { return 0; }
    show_pane() { SHOW_PANE_LAST="${1:-}"; }
    read_one_key() { printf '%s' "$KEY_ANSWER"; }
    prompt_input() {
        local __v="$2"
        printf -v "$__v" '%s' "$INPUT_ANSWER"
        [[ -n "$INPUT_CANCEL" ]] && return 1
        return 0
    }
    prompt_secret() {
        local __v="$1"
        if (( PW_INDEX >= ${#PW_QUEUE[@]} )); then
            printf -v "$__v" '%s' ""
            return 1
        fi
        printf -v "$__v" '%s' "${PW_QUEUE[PW_INDEX]}"
        PW_INDEX=$(( PW_INDEX + 1 ))
        return 0
    }
    tui_confirm() {
        CONFIRM_CALLS=$(( CONFIRM_CALLS + 1 ))
        CONFIRM_PROMPT="$1"
        return "$CONFIRM_RC"
    }
    return 0
}

add_acct() {
    local _e="$1" _ua="$2" _da="$3" _wa="$4" _dis="$5"
    printf '%s|%s|%s|%s|%s\n' "$_e" "$_ua" "$_da" "$_wa" "$_dis" >> "$CASE/accounts.txt"
    mkdir -p "$CASE/mail/$_e"
}

out_has() {
    local _l=""
    for _l in "${LOG_BUFFER[@]}"; do
        [[ "$_l" == *"$1"* ]] && return 0
    done
    return 1
}
out_all() { printf '%s\n' "${LOG_BUFFER[@]}"; }
line_count() { local _n; _n="$(grep -c . "$1" 2>/dev/null)"; printf '%s' "${_n:-0}"; }
stdin_has() { grep -qF -- "$1" "$CASE/tool_stdin" 2>/dev/null; }
argv_has() { grep -qF -- "$1" "$CASE/tool_argv" 2>/dev/null; }

suite_begin "legacy/admin_account"

# ---- 1. menu wiring and pure predicates ------------------------------------
_idx=-1
for (( _i=0; _i<${#MENU_ACTIONS[@]}; _i++ )); do
    if [[ "${MENU_ACTIONS[_i]}" == "admin_account" ]]; then _idx=$_i; break; fi
done
assert_eq "menu exposes a dedicated administrator-account step" "$_idx" "17"
assert_eq "menu label names the step exactly" "${MENU_LABELS[_idx]:-}" "Manage IceWarp Administrator Account"
assert_eq "menu labels and actions stay aligned" "${#MENU_LABELS[@]}" "${#MENU_ACTIONS[@]}"
assert_eq "menu 4 (Check Configuration) is unchanged" "${MENU_LABELS[3]}" "Check Configuration"
assert_eq "menu 5 (Apply Configuration) is unchanged" "${MENU_LABELS[4]}" "Apply Configuration"
assert_eq "menu 17 (Anti-Spam/Cyren) is unchanged" "${MENU_LABELS[16]}" "Disable Anti-Spam Live / Cyren"
assert_eq "Resource Overview follows the new item" "${MENU_LABELS[18]}" "Resource Overview"
assert_eq "Quit remains last" "${MENU_LABELS[${#MENU_LABELS[@]}-1]}" "Quit"
assert_eq "activate dispatches through the mouse-safe wrapper" \
    "$(grep -cF 'admin_account) run_with_mouse_off action_manage_admin_account ;;' bootstrap.sh)" "1"

assert_eq "u_admin=1 u_domainadmin=0 is a server administrator" "$(_admin_kind_from_flags 1 0)" "server"
assert_eq "u_admin=1 unrestricted is server" "$(_admin_kind_from_flags 1 0 0 0)" "server"
assert_eq "u_admin=1 with adminperm.dat is server_restricted" "$(_admin_kind_from_flags 1 0 0 1)" "server_restricted"
assert_eq "u_admin=1 with unknown adminperm.dat (2) is server_unknown" "$(_admin_kind_from_flags 1 0 0 2)" "server_unknown"
assert_eq "u_admin=1 with unknown adminperm.dat (unknown) is server_unknown" "$(_admin_kind_from_flags 1 0 0 unknown)" "server_unknown"
assert_eq "u_admin=1 with u_webadmin=1 is server_web" "$(_admin_kind_from_flags 1 0 1 0)" "server_web"
assert_eq "u_admin=0 u_domainadmin=1 is a domain administrator" "$(_admin_kind_from_flags 0 1)" "domain"
assert_eq "u_admin=0 u_domainadmin=0 u_webadmin=1 is a web administrator" "$(_admin_kind_from_flags 0 0 1 0)" "web"
assert_eq "both flags set is reported, not guessed" "$(_admin_kind_from_flags 1 1)" "both"
assert_eq "all flags clear is a plain user" "$(_admin_kind_from_flags 0 0 0 0)" "user"
assert_eq "unrecognised flag values are unknown" "$(_admin_kind_from_flags 2 0)" "unknown"
assert_eq "unrecognised webadmin flag is unknown" "$(_admin_kind_from_flags 1 0 2 0)" "unknown"

assert_eq "valid email is accepted" "$(_admin_account_valid 'admin@example.com' && echo yes)" "yes"
assert_eq "email without @ is refused" "$(_admin_account_valid 'notanemail' 2>/dev/null && echo yes)" ""
assert_eq "domain without a dot is refused" "$(_admin_account_valid 'a@localhost' 2>/dev/null && echo yes)" ""
assert_eq "empty email is refused" "$(_admin_account_valid '' 2>/dev/null && echo yes)" ""

# ---- 2. adminperm.dat check ------------------------------------------------
new_case
printf 'admin@designhost.ir|1|0|0|0\n' > "$CASE/accounts.txt"
# Mailbox directory absent -> MUST return 2 (unknown), never 1 (unrestricted)
_admin_has_adminperm "$ROOT/tool.sh" "admin@designhost.ir"; _rc=$?
assert_eq "adminperm.dat with absent mailbox dir returns 2 (unknown)" "$_rc" "2"
# Mailbox directory exists and no adminperm.dat -> confirmed unrestricted (1)
mkdir -p "$CASE/mail/admin@designhost.ir"
_admin_has_adminperm "$ROOT/tool.sh" "admin@designhost.ir"; _rc=$?
assert_eq "adminperm.dat confirmed absent in existing dir returns 1" "$_rc" "1"
# Dangling symlink at adminperm.dat -> conservative restricted (0)
if ln -s /no/such/target "$CASE/mail/admin@designhost.ir/adminperm.dat" 2>/dev/null && [[ -L "$CASE/mail/admin@designhost.ir/adminperm.dat" ]]; then
    _admin_has_adminperm "$ROOT/tool.sh" "admin@designhost.ir"; _rc=$?
    assert_eq "adminperm.dat dangling symlink returns 0 (conservative)" "$_rc" "0"
    rm -f "$CASE/mail/admin@designhost.ir/adminperm.dat"
else
    skip_test "adminperm.dat dangling symlink returns 0 (conservative)"         "this filesystem cannot create dangling POSIX symlinks (Windows/Git bash)"
fi
# Regular adminperm.dat file -> restricted (0)
: > "$CASE/mail/admin@designhost.ir/adminperm.dat"
_admin_has_adminperm "$ROOT/tool.sh" "admin@designhost.ir"; _rc=$?
assert_eq "adminperm.dat present returns 0" "$_rc" "0"
# Relative path -> unknown (2)
printf 'relative/mail/admin' > "$CASE/path_override"
_admin_has_adminperm "$ROOT/tool.sh" "admin@designhost.ir"; _rc=$?
assert_eq "adminperm.dat relative mailbox path returns 2" "$_rc" "2"
# Path traversal -> unknown (2)
printf '%s/mail/../mail/admin@designhost.ir' "$CASE" > "$CASE/path_override"
_admin_has_adminperm "$ROOT/tool.sh" "admin@designhost.ir"; _rc=$?
assert_eq "adminperm.dat traversal mailbox path returns 2" "$_rc" "2"
rm -f "$CASE/path_override"
# Missing property -> unknown (2)
touch "$CASE/path_fail"
_admin_has_adminperm "$ROOT/tool.sh" "admin@designhost.ir"; _rc=$?
assert_eq "adminperm.dat unreadable path returns 2" "$_rc" "2"

# ---- 3. password policy validation (pure function) --------------------------
DEFAULT_POLICY='1|10|1|0|1|1|1'
assert_eq "default policy accepts a strong password" \
    "$(_admin_password_validate 'Strong-Pass-2026' 'admin@example.com' "$DEFAULT_POLICY" && echo yes)" "yes"
assert_eq "short password is refused" \
    "$(_admin_password_validate 'Short1A' 'admin@example.com' "$DEFAULT_POLICY" && echo yes)" ""
_admin_password_validate 'Short1A' 'admin@example.com' "$DEFAULT_POLICY" >/dev/null 2>&1
assert_true "short password reason names the minimum" "$([[ "$ADMIN_PW_REASON" == *minimum* || "$ADMIN_PW_REASON" == *at\ least* ]] && echo y)"
assert_eq "password without a digit is refused" \
    "$(_admin_password_validate 'Abcdefghij' 'admin@example.com' "$DEFAULT_POLICY" && echo yes)" ""
assert_eq "password without an uppercase letter is refused" \
    "$(_admin_password_validate 'abcdefghij1' 'admin@example.com' "$DEFAULT_POLICY" && echo yes)" ""
assert_eq "password without a letter is refused" \
    "$(_admin_password_validate '1234567890' 'admin@example.com' '1|1|0|0|0|1|0' && echo yes)" ""
assert_eq "password without a required symbol is refused" \
    "$(_admin_password_validate 'abcdefghij' 'admin@example.com' '1|1|0|1|0|0|0' && echo yes)" ""
assert_eq "password with a required symbol is accepted" \
    "$(_admin_password_validate 'abcdefghi!' 'admin@example.com' '1|1|0|1|0|0|0' && echo yes)" "yes"
assert_eq "password containing the username is refused" \
    "$(_admin_password_validate 'xxADMINxx1' 'admin@example.com' '1|1|0|0|1|0|0' && echo yes)" ""
assert_eq "password unrelated to the username is accepted" \
    "$(_admin_password_validate 'unrelated1' 'admin@example.com' '1|1|0|0|1|0|0' && echo yes)" "yes"
assert_eq "disabled policy accepts any non-empty password" \
    "$(_admin_password_validate 'a' 'admin@example.com' '0|0|0|0|0|0|0' && echo yes)" "yes"
assert_eq "empty password is always refused" \
    "$(_admin_password_validate '' 'admin@example.com' '0|0|0|0|0|0|0' && echo yes)" ""

# ---- 4. root requirement and status ------------------------------------------
new_case
add_acct 'admin@designhost.ir' 1 0 0 0
_admin_is_root() { return 1; }
KEY_ANSWER="1"
action_manage_admin_account >/dev/null 2>&1; _rc=$?
assert_eq "non-root: action fails" "$_rc" "1"
assert_true "non-root: explained" "$(out_has 'root' && echo y)"
assert_eq "non-root: tool.sh never called" "$(line_count "$CASE/tool_argv")" "0"

new_case
add_acct 'admin@designhost.ir' 1 0 0 0
KEY_ANSWER="1"
action_manage_admin_account >/dev/null 2>&1; _rc=$?
assert_eq "status with one admin: completes" "$_rc" "0"
assert_true "status with one admin: names the account" "$(out_has 'admin@designhost.ir' && echo y)"
assert_true "status with one admin: names the unrestricted system role" "$(out_has 'System administrator (unrestricted)' && echo y)"
assert_true "status with one admin: reports adminperm.dat=absent" "$(out_has 'adminperm.dat=absent' && echo y)"
assert_eq "status: no batch writes" "$(line_count "$CASE/tool_stdin")" "0"

new_case
add_acct 'admin@designhost.ir' 1 0 0 0
mkdir -p "$CASE/mail/admin@designhost.ir"
: > "$CASE/mail/admin@designhost.ir/adminperm.dat"
KEY_ANSWER="1"
action_manage_admin_account >/dev/null 2>&1; _rc=$?
assert_eq "status with restricted admin: completes" "$_rc" "0"
assert_true "status with restricted admin: warns about adminperm.dat" "$(out_has 'restricted by adminperm.dat' && echo y)"

new_case
add_acct 'admin1@designhost.ir' 1 0 0 0; add_acct 'admin2@designhost.ir' 1 0 0 0; add_acct 'dom@designhost.ir' 0 1 0 0; add_acct 'web@designhost.ir' 0 0 1 0
KEY_ANSWER="1"
action_manage_admin_account >/dev/null 2>&1; _rc=$?
assert_eq "status with multiple admins: completes" "$_rc" "0"
assert_true "status with multiple admins: lists the first" "$(out_has 'admin1@designhost.ir' && echo y)"
assert_true "status with multiple admins: lists the second" "$(out_has 'admin2@designhost.ir' && echo y)"
assert_true "status with multiple admins: lists domain admin" "$(out_has 'dom@designhost.ir' && out_has 'Domain administrator' && echo y)"
assert_true "status with multiple admins: lists web admin" "$(out_has 'web@designhost.ir' && out_has 'Web administrator' && echo y)"
assert_true "status with multiple admins: says nothing was modified" "$(out_has 'No account was modified' && echo y)"

new_case
printf 'user@designhost.ir|0|0|0|0\n' > "$CASE/accounts.txt"
KEY_ANSWER="1"
action_manage_admin_account >/dev/null 2>&1; _rc=$?
assert_eq "status with no admin: completes" "$_rc" "0"
assert_true "status with no admin: reports clearly" "$(out_has 'No IceWarp system administrator' && echo y)"

new_case
touch "$CASE/get_fail"
KEY_ANSWER="1"
action_manage_admin_account >/dev/null 2>&1; _rc=$?
assert_eq "status with unreadable database: fails closed" "$_rc" "1"
assert_true "status with unreadable database: reports the failure" "$(out_has 'FAIL' && echo y)"

# ---- 5. change password: honest verification and domain/web exclusion --------
new_case
add_acct 'admin@designhost.ir' 1 0 0 0
KEY_ANSWER="2"; CONFIRM_RC=0; PW_QUEUE=('Strong-Pass-2026' 'Strong-Pass-2026')
action_manage_admin_account >/dev/null 2>&1; _rc=$?
assert_eq "change (single admin): completes" "$_rc" "0"
assert_eq "change: explicit confirmation is asked once" "$CONFIRM_CALLS" "1"
assert_true "change: confirmation names the account" "$([[ "$CONFIRM_PROMPT" == *"admin@designhost.ir"* ]] && echo y)"
assert_true "change: new password goes to batch stdin" "$(stdin_has 'set account admin@designhost.ir u_password "Strong-Pass-2026"' && echo y)"
assert_true "change: admin flag is not rewritten" "$([[ "$(cat "$CASE/tool_stdin")" != *u_admin* ]] && echo y)"
assert_true "change: reports tool accepted update" "$(out_has 'tool.sh accepted the password update' && echo y)"
assert_true "change: states auth not independently verified" "$(out_has 'not independently verified' && echo y)"
assert_true "change: never falsely claims password verified" "$(! out_has 'Password changed and verified' && echo y)"
assert_true "change: password never appears in argv" "$([[ "$(cat "$CASE/tool_argv")" != *'Strong-Pass-2026'* ]] && echo y)"
assert_true "change: password never appears in pane output" "$([[ "$(out_all)" != *'Strong-Pass-2026'* ]] && echo y)"
assert_eq "change: flags preserved" "$(cat "$CASE/accounts.txt")" "admin@designhost.ir|1|0|0|0"

new_case
printf 'dom@designhost.ir|0|1|0|0\n' > "$CASE/accounts.txt"
KEY_ANSWER="2"; CONFIRM_RC=0; PW_QUEUE=('Strong-Pass-2026' 'Strong-Pass-2026')
action_manage_admin_account >/dev/null 2>&1; _rc=$?
assert_eq "change (domain admin only): refuses" "$_rc" "1"
assert_true "change (domain admin only): explicitly excluded" "$(out_has 'Excluded (not a system administrator)' && echo y)"
assert_eq "change (domain admin only): zero batch writes" "$(line_count "$CASE/tool_stdin")" "0"

new_case
printf 'web@designhost.ir|0|0|1|0\n' > "$CASE/accounts.txt"
KEY_ANSWER="2"; CONFIRM_RC=0; PW_QUEUE=('Strong-Pass-2026' 'Strong-Pass-2026')
action_manage_admin_account >/dev/null 2>&1; _rc=$?
assert_eq "change (web admin only): refuses" "$_rc" "1"
assert_true "change (web admin only): explicitly excluded" "$(out_has 'Excluded (not a system administrator)' && echo y)"
assert_eq "change (web admin only): zero batch writes" "$(line_count "$CASE/tool_stdin")" "0"

new_case
add_acct 'admin1@designhost.ir' 1 0 0 0; add_acct 'admin2@designhost.ir' 1 0 0 0; add_acct 'dom@designhost.ir' 0 1 0 0
KEY_ANSWER="2"; INPUT_ANSWER="dom@designhost.ir"; CONFIRM_RC=0; PW_QUEUE=('Strong-Pass-2026' 'Strong-Pass-2026')
action_manage_admin_account >/dev/null 2>&1; _rc=$?
assert_eq "change (multiple): domain admin cannot be selected by email" "$_rc" "2"
assert_eq "change (multiple): zero batch writes" "$(line_count "$CASE/tool_stdin")" "0"

new_case
add_acct 'admin@designhost.ir' 1 0 0 0
KEY_ANSWER="2"; CONFIRM_RC=1; PW_QUEUE=('Strong-Pass-2026' 'Strong-Pass-2026')
action_manage_admin_account >/dev/null 2>&1; _rc=$?
assert_eq "declined confirmation: returns cancelled" "$_rc" "2"
assert_eq "declined confirmation: no write" "$(line_count "$CASE/tool_stdin")" "0"
assert_true "declined confirmation: says nothing was changed" "$(out_has 'nothing was changed' && echo y)"

new_case
add_acct 'admin1@designhost.ir' 1 0 0 0; add_acct 'admin2@designhost.ir' 1 0 0 0
KEY_ANSWER="2"; INPUT_ANSWER="admin2@designhost.ir"; CONFIRM_RC=0; PW_QUEUE=('Strong-Pass-2026' 'Strong-Pass-2026')
action_manage_admin_account >/dev/null 2>&1; _rc=$?
assert_eq "change (multiple admins): completes after selection" "$_rc" "0"
assert_true "change (multiple admins): writes only the selected account" "$(stdin_has 'set account admin2@designhost.ir u_password' && echo y)"
assert_true "change (multiple admins): leaves the other admin untouched" "$([[ "$(cat "$CASE/tool_stdin")" != *admin1@* ]] && echo y)"
assert_eq "change (multiple admins): flags preserved" "$(cat "$CASE/accounts.txt")" "admin1@designhost.ir|1|0|0|0
admin2@designhost.ir|1|0|0|0"

new_case
add_acct 'admin1@designhost.ir' 1 0 0 0; add_acct 'admin2@designhost.ir' 1 0 0 0
KEY_ANSWER="2"; INPUT_ANSWER="99"; CONFIRM_RC=0; PW_QUEUE=('Strong-Pass-2026' 'Strong-Pass-2026')
action_manage_admin_account >/dev/null 2>&1; _rc=$?
assert_eq "change (multiple admins): invalid selection is cancelled" "$_rc" "2"
assert_eq "change (multiple admins): invalid selection writes nothing" "$(line_count "$CASE/tool_stdin")" "0"

# ---- 5b. fail-closed permission state (unknown vs restricted vs unrestricted) -
# Case A: mailbox path unavailable -> status reports UNKNOWN, never unrestricted
new_case
add_acct 'admin@designhost.ir' 1 0 0 0
touch "$CASE/path_fail"
KEY_ANSWER="1"
action_manage_admin_account >/dev/null 2>&1; _rc=$?
assert_eq "status (path unavailable): completes" "$_rc" "0"
assert_true "status (path unavailable): reports permission state UNKNOWN" "$(out_has 'adminperm.dat=UNKNOWN' && out_has 'permission state unknown' && echo y)"
assert_true "status (path unavailable): NEVER labels unrestricted" "$(! out_has 'unrestricted' && echo y)"
assert_true "status (path unavailable): warns summary unknown" "$(out_has 'permission state is UNKNOWN' && echo y)"

# Case B: mailbox directory absent -> status reports UNKNOWN, never unrestricted
new_case
printf 'admin@designhost.ir|1|0|0|0\n' > "$CASE/accounts.txt"
KEY_ANSWER="1"
action_manage_admin_account >/dev/null 2>&1; _rc=$?
assert_eq "status (mailbox dir absent): completes" "$_rc" "0"
assert_true "status (mailbox dir absent): reports UNKNOWN" "$(out_has 'adminperm.dat=UNKNOWN' && out_has 'permission state unknown' && echo y)"
assert_true "status (mailbox dir absent): NEVER labels unrestricted" "$(! out_has 'unrestricted' && echo y)"

# Case C: password-change refuses sole admin when mailbox path unavailable (0 writes)
new_case
add_acct 'admin@designhost.ir' 1 0 0 0
touch "$CASE/path_fail"
KEY_ANSWER="2"; CONFIRM_RC=0; PW_QUEUE=('Strong-Pass-2026' 'Strong-Pass-2026')
action_manage_admin_account >/dev/null 2>&1; _rc=$?
assert_eq "change (path unavailable): fails closed" "$_rc" "1"
assert_true "change (path unavailable): explains exclusion" "$(out_has 'permission state unknown' && echo y)"
assert_eq "change (path unavailable): zero batch writes" "$(line_count "$CASE/tool_stdin")" "0"

# Case D: password-change refuses sole admin when mailbox dir absent (0 writes)
new_case
printf 'admin@designhost.ir|1|0|0|0\n' > "$CASE/accounts.txt"
KEY_ANSWER="2"; CONFIRM_RC=0; PW_QUEUE=('Strong-Pass-2026' 'Strong-Pass-2026')
action_manage_admin_account >/dev/null 2>&1; _rc=$?
assert_eq "change (mailbox dir absent): fails closed" "$_rc" "1"
assert_true "change (mailbox dir absent): explains exclusion" "$(out_has 'permission state unknown' && echo y)"
assert_eq "change (mailbox dir absent): zero batch writes" "$(line_count "$CASE/tool_stdin")" "0"

# Case E: unknown admin alongside confirmed unrestricted cannot be selected by email
new_case
add_acct 'okadmin@designhost.ir' 1 0 0 0
printf 'unkadmin@designhost.ir|1|0|0|0\n' >> "$CASE/accounts.txt"
KEY_ANSWER="2"; INPUT_ANSWER="unkadmin@designhost.ir"; CONFIRM_RC=0; PW_QUEUE=('Strong-Pass-2026' 'Strong-Pass-2026')
action_manage_admin_account >/dev/null 2>&1; _rc=$?
# Only okadmin is eligible (single eligible account), so verify unkadmin is NEVER written and was excluded!
assert_true "change (mixed): unknown admin is excluded" "$(out_has 'Excluded (permission state unknown' && out_has 'unkadmin@designhost.ir' && echo y)"
assert_true "change (mixed): unknown admin never written" "$(! stdin_has 'unkadmin@designhost.ir' && echo y)"

# Case F: confirmed restricted admin retains documented eligible behavior
new_case
add_acct 'radmin@designhost.ir' 1 0 0 0
: > "$CASE/mail/radmin@designhost.ir/adminperm.dat"
KEY_ANSWER="2"; CONFIRM_RC=0; PW_QUEUE=('Strong-Pass-2026' 'Strong-Pass-2026')
action_manage_admin_account >/dev/null 2>&1; _rc=$?
assert_eq "change (confirmed restricted): eligible and succeeds" "$_rc" "0"
assert_true "change (confirmed restricted): labelled restricted" "$(out_has 'restricted by adminperm.dat' && echo y)"
assert_true "change (confirmed restricted): confirmation names restricted role" "$([[ "$CONFIRM_PROMPT" == *"restricted by adminperm.dat"* ]] && echo y)"

# Case G: confirmed unrestricted admin remains eligible (status + change)
new_case
add_acct 'admin@designhost.ir' 1 0 0 0
KEY_ANSWER="1"
action_manage_admin_account >/dev/null 2>&1; _rc=$?
assert_eq "status (confirmed unrestricted): completes" "$_rc" "0"
assert_true "status (confirmed unrestricted): reports unrestricted" "$(out_has '1 unrestricted IceWarp system administrator' && echo y)"

# ---- 6. change password: validation and failures -----------------------------
new_case
add_acct 'admin@designhost.ir' 1 0 0 0
KEY_ANSWER="2"; CONFIRM_RC=0; PW_QUEUE=('short1A' 'short1A')
action_manage_admin_account >/dev/null 2>&1; _rc=$?
assert_eq "weak password: returns validation failure" "$_rc" "2"
assert_eq "weak password: tool.sh batch never called" "$(line_count "$CASE/tool_stdin")" "0"
assert_true "weak password: policy reason shown" "$(out_has 'password policy' && echo y)"

new_case
add_acct 'admin@designhost.ir' 1 0 0 0
KEY_ANSWER="2"; CONFIRM_RC=0; PW_QUEUE=('Strong-Pass-2026' 'Different-Pass-99')
action_manage_admin_account >/dev/null 2>&1; _rc=$?
assert_eq "mismatch: returns cancelled" "$_rc" "2"
assert_eq "mismatch: tool.sh batch never called" "$(line_count "$CASE/tool_stdin")" "0"
assert_true "mismatch: explained" "$(out_has 'do not match' && echo y)"

new_case
add_acct 'admin@designhost.ir' 1 0 0 0
KEY_ANSWER="2"; CONFIRM_RC=0; PW_QUEUE=('Strong"Pass-2026' 'Strong"Pass-2026')
action_manage_admin_account >/dev/null 2>&1; _rc=$?
assert_eq "unsafe character: refused before the write" "$_rc" "2"
assert_eq "unsafe character: tool.sh batch never called" "$(line_count "$CASE/tool_stdin")" "0"
assert_true "unsafe character: explained" "$(out_has 'cannot be passed safely' && echo y)"

new_case
add_acct 'admin@designhost.ir' 1 0 0 0
touch "$CASE/policy_fail"
KEY_ANSWER="2"; CONFIRM_RC=0; PW_QUEUE=('Strong-Pass-2026' 'Strong-Pass-2026')
action_manage_admin_account >/dev/null 2>&1; _rc=$?
assert_eq "unreadable policy: fails closed" "$_rc" "1"
assert_eq "unreadable policy: tool.sh batch never called" "$(line_count "$CASE/tool_stdin")" "0"
assert_true "unreadable policy: explained" "$(out_has 'policy' && echo y)"

new_case
add_acct 'admin@designhost.ir' 1 0 0 0
touch "$CASE/write_fail"
KEY_ANSWER="2"; CONFIRM_RC=0; PW_QUEUE=('Strong-Pass-2026' 'Strong-Pass-2026')
action_manage_admin_account >/dev/null 2>&1; _rc=$?
assert_eq "set command failure: returns failed" "$_rc" "1"
assert_true "set command failure: reported" "$(out_has 'FAIL' && echo y)"
assert_true "set command failure: says nothing was changed" "$(out_has 'not changed' && echo y)"

new_case
add_acct 'admin@designhost.ir' 1 0 0 0
touch "$CASE/verify_fail_write"
KEY_ANSWER="2"; CONFIRM_RC=0; PW_QUEUE=('Strong-Pass-2026' 'Strong-Pass-2026')
action_manage_admin_account >/dev/null 2>&1; _rc=$?
assert_eq "set verification failure: returns failed" "$_rc" "1"
assert_true "set verification failure: reported" "$(out_has 'Verification failed' && echo y)"

# ---- 7. create a system administrator ----------------------------------------
new_case
printf 'user@designhost.ir|0|0|0|0\n' > "$CASE/accounts.txt"
KEY_ANSWER="3"; INPUT_ANSWER="newadmin@designhost.ir"; CONFIRM_RC=0; PW_QUEUE=('Strong-Pass-2026' 'Strong-Pass-2026')
action_manage_admin_account >/dev/null 2>&1; _rc=$?
assert_eq "create (no admin): completes" "$_rc" "0"
assert_eq "create: explicit confirmation is asked" "$CONFIRM_CALLS" "1"
assert_true "create: confirmation names the identity" "$([[ "$CONFIRM_PROMPT" == *"newadmin@designhost.ir"* ]] && echo y)"
assert_true "create: issued through batch stdin" "$(stdin_has 'create account newadmin@designhost.ir u_name "newadmin" u_password "Strong-Pass-2026" u_admin 1' && echo y)"
assert_true "create: account now has unrestricted system-admin rights" "$(grep -qF 'newadmin@designhost.ir|1|0|0|0' "$CASE/accounts.txt" && echo y)"
assert_true "create: success verifies flags and no adminperm.dat" "$(out_has 'created and verified' && out_has 'no adminperm.dat' && echo y)"
assert_true "create: password never appears in argv" "$([[ "$(cat "$CASE/tool_argv")" != *'Strong-Pass-2026'* ]] && echo y)"
assert_true "create: password never appears in pane output" "$([[ "$(out_all)" != *'Strong-Pass-2026'* ]] && echo y)"

# 2. One unrestricted system admin already exists -> additional admin allowed
new_case
add_acct 'admin@designhost.ir' 1 0 0 0
KEY_ANSWER="3"; INPUT_ANSWER="another@designhost.ir"; CONFIRM_RC=0; PW_QUEUE=('Strong-Pass-2026' 'Strong-Pass-2026')
action_manage_admin_account >/dev/null 2>&1; _rc=$?
assert_eq "create (1 existing admin): succeeds" "$_rc" "0"
assert_true "create (1 existing admin): displays existing admin and role" "$(out_has 'Existing: admin@designhost.ir' && out_has 'System administrator (unrestricted)' && echo y)"
assert_true "create (1 existing admin): explains multiple admins will exist" "$(out_has 'Multiple system administrators will exist' && echo y)"
assert_eq "create (1 existing admin): asks explicit confirmation" "$CONFIRM_CALLS" "1"
assert_true "create (1 existing admin): confirmation warns multiple admins" "$([[ "$CONFIRM_PROMPT" == *"multiple system admins"* ]] && echo y)"
assert_true "create (1 existing admin): new account has exact flags" "$(grep -qF 'another@designhost.ir|1|0|0|0' "$CASE/accounts.txt" && echo y)"
assert_true "create (1 existing admin): existing admin flags untouched" "$(grep -qF 'admin@designhost.ir|1|0|0|0' "$CASE/accounts.txt" && echo y)"
assert_true "create (1 existing admin): password never in argv" "$([[ "$(cat "$CASE/tool_argv")" != *'Strong-Pass-2026'* ]] && echo y)"
assert_true "create (1 existing admin): password never in output" "$([[ "$(out_all)" != *'Strong-Pass-2026'* ]] && echo y)"

# 3. Multiple system admins already exist -> additional admin allowed
new_case
add_acct 'admin1@designhost.ir' 1 0 0 0; add_acct 'admin2@designhost.ir' 1 0 0 0
KEY_ANSWER="3"; INPUT_ANSWER="admin3@designhost.ir"; CONFIRM_RC=0; PW_QUEUE=('Strong-Pass-2026' 'Strong-Pass-2026')
action_manage_admin_account >/dev/null 2>&1; _rc=$?
assert_eq "create (multiple existing admins): succeeds" "$_rc" "0"
assert_true "create (multiple existing admins): lists both existing admins" "$(out_has 'Existing: admin1@designhost.ir' && out_has 'Existing: admin2@designhost.ir' && echo y)"
assert_true "create (multiple existing admins): warns 3 total after creation" "$(out_has '3 system administrators will exist' && echo y)"
assert_true "create (multiple existing admins): new account verified unrestricted" "$(grep -qF 'admin3@designhost.ir|1|0|0|0' "$CASE/accounts.txt" && out_has 'no adminperm.dat' && echo y)"
assert_true "create (multiple existing admins): existing admins untouched" "$(grep -qF 'admin1@designhost.ir|1|0|0|0' "$CASE/accounts.txt" && grep -qF 'admin2@designhost.ir|1|0|0|0' "$CASE/accounts.txt" && echo y)"

# 4. Existing system admin restricted by adminperm.dat -> new unrestricted allowed
new_case
add_acct 'radmin@designhost.ir' 1 0 0 0
: > "$CASE/mail/radmin@designhost.ir/adminperm.dat"
KEY_ANSWER="3"; INPUT_ANSWER="fulladmin@designhost.ir"; CONFIRM_RC=0; PW_QUEUE=('Strong-Pass-2026' 'Strong-Pass-2026')
action_manage_admin_account >/dev/null 2>&1; _rc=$?
assert_eq "create (existing restricted admin): succeeds" "$_rc" "0"
assert_true "create (existing restricted admin): displays restricted classification" "$(out_has 'Existing: radmin@designhost.ir' && out_has 'restricted by adminperm.dat' && echo y)"
assert_true "create (existing restricted admin): new account verified unrestricted" "$(grep -qF 'fulladmin@designhost.ir|1|0|0|0' "$CASE/accounts.txt" && out_has 'no adminperm.dat' && echo y)"
assert_true "create (existing restricted admin): restricted admin untouched" "$(grep -qF 'radmin@designhost.ir|1|0|0|0' "$CASE/accounts.txt" && [[ -f "$CASE/mail/radmin@designhost.ir/adminperm.dat" ]] && echo y)"

# 5. Declined confirmation when existing admin exists -> cancelled, 0 writes
new_case
add_acct 'admin@designhost.ir' 1 0 0 0
KEY_ANSWER="3"; INPUT_ANSWER="declined@designhost.ir"; CONFIRM_RC=1; PW_QUEUE=('Strong-Pass-2026' 'Strong-Pass-2026')
action_manage_admin_account >/dev/null 2>&1; _rc=$?
assert_eq "create (1 existing admin, declined): returns cancelled" "$_rc" "2"
assert_eq "create (1 existing admin, declined): zero batch writes" "$(line_count "$CASE/tool_stdin")" "0"
assert_true "create (1 existing admin, declined): existing admin untouched" "$(grep -qF 'admin@designhost.ir|1|0|0|0' "$CASE/accounts.txt" && echo y)"

# 6. Unknown new-account permission state (path unavailable) -> verification fails
new_case
printf 'user@designhost.ir|0|0|0|0
' > "$CASE/accounts.txt"
touch "$CASE/path_fail"
KEY_ANSWER="3"; INPUT_ANSWER="unknew@designhost.ir"; CONFIRM_RC=0; PW_QUEUE=('Strong-Pass-2026' 'Strong-Pass-2026')
action_manage_admin_account >/dev/null 2>&1; _rc=$?
assert_eq "create (unknown new-account permission state): verification fails" "$_rc" "1"
assert_true "create (unknown new-account permission state): explains failure" "$(out_has 'Verification failed' && out_has 'adminperm.dat check rc=2' && echo y)"

new_case
printf 'taken@designhost.ir|0|0|0|0\n' > "$CASE/accounts.txt"
KEY_ANSWER="3"; INPUT_ANSWER="taken@designhost.ir"; CONFIRM_RC=0; PW_QUEUE=('Strong-Pass-2026' 'Strong-Pass-2026')
action_manage_admin_account >/dev/null 2>&1; _rc=$?
assert_eq "duplicate identity: refused" "$_rc" "1"
assert_true "duplicate identity: never silently creates/overwrites" "$(out_has 'already exists' && echo y)"
assert_eq "duplicate identity: no batch write" "$(line_count "$CASE/tool_stdin")" "0"

new_case
printf 'user@designhost.ir|0|0|0|0\n' > "$CASE/accounts.txt"
KEY_ANSWER="3"; INPUT_ANSWER="not-an-email"; CONFIRM_RC=0; PW_QUEUE=('Strong-Pass-2026' 'Strong-Pass-2026')
action_manage_admin_account >/dev/null 2>&1; _rc=$?
assert_eq "create with invalid email: refused" "$_rc" "2"
assert_eq "create with invalid email: no batch write" "$(line_count "$CASE/tool_stdin")" "0"
assert_true "create with invalid email: explained" "$(out_has 'Invalid email' && echo y)"

new_case
printf 'user@designhost.ir|0|0|0|0\n' > "$CASE/accounts.txt"
KEY_ANSWER="3"; INPUT_ANSWER="newadmin@designhost.ir"; CONFIRM_RC=0; PW_QUEUE=('weak' 'weak')
action_manage_admin_account >/dev/null 2>&1; _rc=$?
assert_eq "create with weak password: refused" "$_rc" "2"
assert_eq "create with weak password: no batch write" "$(line_count "$CASE/tool_stdin")" "0"
assert_true "create with weak password: policy reason shown" "$(out_has 'password policy' && echo y)"

new_case
printf 'user@designhost.ir|0|0|0|0\n' > "$CASE/accounts.txt"
KEY_ANSWER="3"; INPUT_ANSWER="newadmin@designhost.ir"; CONFIRM_RC=1; PW_QUEUE=('Strong-Pass-2026' 'Strong-Pass-2026')
action_manage_admin_account >/dev/null 2>&1; _rc=$?
assert_eq "create declined: returns cancelled" "$_rc" "2"
assert_eq "create declined: no batch write" "$(line_count "$CASE/tool_stdin")" "0"

new_case
printf 'user@designhost.ir|0|0|0|0\n' > "$CASE/accounts.txt"
touch "$CASE/write_fail"
KEY_ANSWER="3"; INPUT_ANSWER="newadmin@designhost.ir"; CONFIRM_RC=0; PW_QUEUE=('Strong-Pass-2026' 'Strong-Pass-2026')
action_manage_admin_account >/dev/null 2>&1; _rc=$?
assert_eq "create command failure: returns failed" "$_rc" "1"
assert_true "create command failure: reported" "$(out_has 'FAIL' && echo y)"
assert_true "create command failure: says not created" "$(out_has 'was not created' && echo y)"

new_case
printf 'user@designhost.ir|0|0|0|0\n' > "$CASE/accounts.txt"
touch "$CASE/create_plain"
KEY_ANSWER="3"; INPUT_ANSWER="newadmin@designhost.ir"; CONFIRM_RC=0; PW_QUEUE=('Strong-Pass-2026' 'Strong-Pass-2026')
action_manage_admin_account >/dev/null 2>&1; _rc=$?
assert_eq "create without admin rights: verification fails" "$_rc" "1"
assert_true "create without admin rights: explained" "$(out_has 'Verification failed' && echo y)"

new_case
printf 'user@designhost.ir|0|0|0|0\n' > "$CASE/accounts.txt"
touch "$CASE/create_domainadmin"
KEY_ANSWER="3"; INPUT_ANSWER="newadmin@designhost.ir"; CONFIRM_RC=0; PW_QUEUE=('Strong-Pass-2026' 'Strong-Pass-2026')
action_manage_admin_account >/dev/null 2>&1; _rc=$?
assert_eq "create with domainadmin flag: verification fails" "$_rc" "1"
assert_true "create with domainadmin flag: explained" "$(out_has 'Verification failed' && echo y)"

new_case
printf 'user@designhost.ir|0|0|0|0\n' > "$CASE/accounts.txt"
touch "$CASE/create_webadmin"
KEY_ANSWER="3"; INPUT_ANSWER="newadmin@designhost.ir"; CONFIRM_RC=0; PW_QUEUE=('Strong-Pass-2026' 'Strong-Pass-2026')
action_manage_admin_account >/dev/null 2>&1; _rc=$?
assert_eq "create with webadmin flag: verification fails" "$_rc" "1"
assert_true "create with webadmin flag: explained" "$(out_has 'Verification failed' && echo y)"

new_case
printf 'user@designhost.ir|0|0|0|0\n' > "$CASE/accounts.txt"
touch "$CASE/create_with_adminperm"
KEY_ANSWER="3"; INPUT_ANSWER="newadmin@designhost.ir"; CONFIRM_RC=0; PW_QUEUE=('Strong-Pass-2026' 'Strong-Pass-2026')
action_manage_admin_account >/dev/null 2>&1; _rc=$?
assert_eq "create with adminperm.dat present: verification fails" "$_rc" "1"
assert_true "create with adminperm.dat present: explained" "$(out_has 'adminperm.dat' && echo y)"

new_case
printf 'user@designhost.ir|0|0|0|0\n' > "$CASE/accounts.txt"
touch "$CASE/verify_fail_write"
KEY_ANSWER="3"; INPUT_ANSWER="newadmin@designhost.ir"; CONFIRM_RC=0; PW_QUEUE=('Strong-Pass-2026' 'Strong-Pass-2026')
action_manage_admin_account >/dev/null 2>&1; _rc=$?
assert_eq "create verification failure: returns failed" "$_rc" "1"
assert_true "create verification failure: explained" "$(out_has 'Verification failed' && echo y)"

# ---- 8. submenu return and missing tool --------------------------------------
new_case
KEY_ANSWER="4"
action_manage_admin_account >/dev/null 2>&1; _rc=$?
assert_eq "submenu option 4 returns to the main menu" "$_rc" "0"
assert_eq "submenu option 4 calls no tool" "$(line_count "$CASE/tool_argv")" "0"

new_case
IW_ROOT="$CASE/no-icewarp"
KEY_ANSWER="1"
action_manage_admin_account >/dev/null 2>&1; _rc=$?
assert_eq "missing tool.sh: fails closed" "$_rc" "1"
assert_true "missing tool.sh: explained" "$(out_has 'tool.sh' && echo y)"

suite_end
_rc=$?
rm -rf "$TMP"
exit "$_rc"
