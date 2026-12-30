# CLAUDE.md — IceWarp Health Agent (Linux)

## 0. Post-Compaction Protocol (READ FIRST — NON-NEGOTIABLE)

**If the context is compacted, the AI MUST immediately read `CLAUDE.md`, `README.md`, and `handoff.md` before taking any action.** This ensures that the strict rules, architecture, and current state of the project are restored before continuing.

Do not trust a summary or a previous claim about the repository state. Verify on disk
(`bash -n bootstrap.sh`, `git status`, `git log -3`) before changing anything.

## 1. Project Overview

**IceWarp Health Agent** is a dependency-free, Bash-based health-check and reporting tool for IceWarp mail servers. It runs directly on the mail server, collects data from `tool.sh`, OS commands, and DNS queries, evaluates results against the IceWarp Checklist (v1.14), and produces structured outputs for monitoring and executive reporting.

**As of v0.8.1, the agent is fully stateless, self-contained, and independent of git.** It has no auto-update mechanism, no persistent state, and no run locks. It runs its collectors, generates outputs in the `output/` folder, and exits cleanly.

### Key Characteristics
- **Platform:** Linux (RHEL/Rocky/AlmaLinux, Debian/Ubuntu)
- **Version:** 0.8.1
- **Runtime:** Bash 4+, GNU coreutils only — no package manager, database, or web server
- **Schema:** 411-key flat dotted namespace in `output/health.json`
- **Outputs:**
  - `output/health.json` — type-aware JSON for monitoring systems
  - `output/report.pdf` — full technical report (native PDF generation)
  - `output/management_report.pdf` — non-technical executive summary

### Collector Coverage
- **81 collector scripts** across 14 categories
- Collectors run alphabetically by path; order matters for dependencies
- All values stored in `DATA[]` associative array with flat dotted keys

---

## 2. CODE STYLE & TDD

- **Write the failing test FIRST**, show it fails, then implement the minimum
  that makes it pass. Test names describe behaviour, not implementation.
- Bash tests live in `tests/` and run with `./tests/run.sh` (see 5.4).

---

## 4. Architecture Flow

```
┌─────────────────────────────────────────────────────────────────────────────┐
│ agent.sh (Entry Point)                                                      │
│  ├─ 1. Source config/agent.conf, config/icewarp.conf                        │
│  ├─ 2. Source libraries: common.sh, health.sh, pdf.sh, json.sh,             │
│  │                 management_report.sh, transport.sh, configurator.sh      │
│  ├─ 3. Discover collectors/**.sh (alphabetical) → source + collector_run()  │
│  │     └─ Collectors write: collector_set "<dotted.key>" "<value>" → DATA[] │
│  ├─ 4. evaluate_health() → HEALTH[] + health.<item>.result/.message         │
│  ├─ 5. build_json() → output/health.json (sorted, type-coerced)            │
│  │     build_json_v2() → output/health.v2.json (envelope, schema v2.0)      │
│  ├─ 6. send_json() → POST to $MONITOR_URL (if SEND_DATA=1)                 │
│  ├─ 7. build_pdf() → output/report.pdf                                      │
│  └─ 8. build_management_pdf() → output/management_report.pdf                │
└─────────────────────────────────────────────────────────────────────────────┘
```

### Data Flow
1. **Collection Phase:** 81 collectors gather data into `DATA[]` (flat dotted keys: `os.cpu.load1`, `icewarp.backup.auto_enabled`, `disk.*`, etc.)
2. **Health Evaluation:** `lib/health.sh` reads `DATA[]`, applies rules, writes `HEALTH[]` and `health.*` keys
3. **JSON Export:** `lib/json.sh` type-coerces and sorts all keys → `output/health.json`
4. **PDF Generation:** Native PDF writers (no external tools) produce technical and management reports

### Key Design Principles
- **Stateless execution:** No persistent state, no run locks, no auto-update
- **Collector isolation:** Failures recorded but don't abort the run
- **Health independence:** `health.sh` reads `DATA[]` only; never calls `tool.sh`
- **Type-aware JSON:** Empty → `null`, numeric → unquoted, `true`/`false` → unquoted booleans

### Packaging & Bootstrap Mechanism (v0.8.1+)
- **`package.sh`**: Creates `linux-agent.tar.gz` containing all runtime files (`agent.sh`, `VERSION`, `config/`, `lib/`, `collectors/`, `maintenance/`). Excludes `.git`, `output/`, `docs/`, `tests/`, `*.md`, `windows/`, `graphify-out/`, and the packaging scripts themselves.
- **`bootstrap.sh`**: The `curl | bash` entry point. Downloads the tarball from `BASE_URL`, extracts to a secure temporary directory (`mktemp -d`), runs `./agent.sh --report`, copies `output/` back to the caller's `$PWD`, and uses `trap cleanup EXIT INT TERM` to guarantee 100% cleanup of temporary files on success, failure, or signal.
- **Hosted URL**: `https://parsavan.com/support/iceautochecker/linux-agent/`
- **End-user command**: `curl -sSL https://parsavan.com/support/iceautochecker/linux-agent/bootstrap.sh | bash`

---

## 5. Strict Rules (ABSOLUTE — NEVER BREAK)

### 5.1 Line Endings
- **ALL `.sh` files MUST have LF (Unix) line endings.** Never save with CRLF.

### 5.2 IceWarp Update Protocol (STRICT)

IceWarp is upgraded **within a major branch only**. The branch is the first two
components of the version (`14.2.0.16` → branch `14.2`).

- **Rule 1 — Major version jumps are STRICTLY FORBIDDEN.** You cannot update
  `14.2` directly to `14.3`. Any attempt is refused by the installer menu and by
  a custom-URL check.
- **Rule 2 — Always find and install the highest build of the SAME branch.**
  For an installed `14.2`, the correct target is the newest `14.2.x.y` package
  (e.g. `14.2.0.16`), never a newer branch.
- **Rule 3 — The TUI blinking warning compares the installed version against the
  target version OF THE SAME BRANCH.** `14.2.0.5` vs target `14.2.0.16` blinks;
  `14.2.0.16` (already the branch maximum) does not blink, even when a `14.3`
  package exists. Nothing blinks when IceWarp is not installed.
- **Rule 4 — If IceWarp is not installed, default to the absolute latest version
  across all branches.**

Implementation: `branch_of()` derives the branch, `enumerate_official_versions()`
lists the published packages, `highest_in_branch()` selects the branch maximum,
and `recompute_stale()` decides the header warning. The Pars Avan mirror is gated
by the same rule: a package outside the installed branch is shown as
`Different major branch - not installable` instead of being offered.

### 5.3 Persistent Agent Data (NEVER delete)

`cleanup()` runs on every exit and wipes the working tree. It MUST NOT touch
operator data. The contract for `${AGENT_DIR}` (default `/root/agent`) is:

**Persistent — always preserved**

| Path | Contents |
|------|----------|
| `${AGENT_DIR}/ssl/` | Generated certificates (Let's Encrypt and self-signed) |
| `${AGENT_DIR}/config/` | Agent settings — `console_sni.conf` (console DNS name), `admin_ips.conf` (trusted admin networks) |
| `${AGENT_DIR}/backups/` | IceWarp configuration/data backups |
| `${AGENT_DIR}/fw/` | Firewall snapshots taken before every CSF change (`csf.conf`, `rules.v4`, `rules.v6`) — the only way back if a reload drops the session |
| `${AGENT_DIR}/*.tar.gz` | Cached installers, reused to avoid re-downloading |
| `${AGENT_DIR}/*.log` | Agent logs |

**Disposable — safe to delete**

| Path | Why |
|------|-----|
| `${AGENT_DIR}/tmp/` | FIFOs, scratch files, extracted VERSION |
| `${AGENT_DIR}/<extracted>/` | Any unpacked installer tree (e.g. `IceWarpServer-14.3/`) |
| `${AGENT_DIR}/*.tmp` | Interrupted atomic downloads |

Rules for future changes:

- The directory sweep is
  `find "${AGENT_DIR}" -mindepth 1 -maxdepth 1 -type d ! -name 'ssl' ! -name 'backups' ! -name 'config' ! -name 'fw' -exec rm -rf {} +`.
  **Any new feature that persists data under `${AGENT_DIR}` MUST add its
  directory to that exclusion list in the same commit.**
- The file sweep keeps `*.log` and `*.tar.gz`; a new persistent file type needs
  its pattern added there too.
- Never replace the guarded `find` with a blanket `rm -rf "${AGENT_DIR}"/*`
  or an unguarded `-type d -exec rm -rf`.
- Certificate output paths are derived from `ssl_store()`, which resolves to
  `${AGENT_DIR}/ssl` — never hardcode a different location.

### 5.4 Repository Minimalism (NEW — v0.8.1+)
- **This repository must remain minimal.** Do not add tool documentation, Docker files, test fixtures, or development scripts. Only the core agent (`agent.sh`), `VERSION`, `config/`, `lib/`, and `collectors/` are allowed in the repository.
- **Pure Bash only** — Never use Python, Node.js, PowerShell, or any other interpreter in any script.
- The following are explicitly FORBIDDEN:
  - `maintenance/` directory (dev testing only)
  - `patches/` directory (patches belong in git history)
  - `health/` directory
  - `docs/tool-search/` (tool.sh output exports)
  - Any `.py`, `.ps1`, `.js`, `.ts`, `.md` files beyond `README.md`, `CLAUDE.md`, `CHANGELOG.md`, `handoff.md`, and `docs/PROJECT_OVERVIEW.md`
  - `docker-compose.yml`, `tool.*` help files, `tool-search.tar.gz`, `.env.example`
- **`tests/` is the ONE allowed exception, and only in this form.** A test
  suite that lives in `/tmp` is not reproducible: a fresh clone cannot run it
  and nobody else can verify a claim about it. `tests/` therefore holds Bash
  tests plus the shared harness only - no fixtures, no data files, no
  dependencies. `package.sh` never includes it, so it cannot reach a server.
  Run everything with `./tests/run.sh`; it fails if any suite fails.
- The tarball `linux-agent.tar.gz` must contain ONLY: `agent.sh`, `VERSION`, `config/`, `lib/`, `collectors/`

### 5.5 Minimal Packages — NEVER install a desktop stack (ABSOLUTE)

These servers are production mail relays, often on slow or filtered mirrors.
A single over-broad `dnf` transaction has already cost a live server 201
packages (101 MB), including `doxygen`, `graphviz`, `flatpak`, `pipewire`,
`xdg-desktop-portal-gtk`, `tracker-miners` and dozens of X/URW fonts, with
`curl (28) Timeout` failures on most of them.

**HARD RULES**

- **NEVER** install `doxygen`, `graphviz`, `flatpak`, `pipewire`, GTK/desktop
  libraries, `xdg-desktop-portal*`, `tracker*`, X11 packages, or any font
  package (`*-fonts`, `abattis-*`, `dejavu-*`, `urw-base35-*`, `xorg-x11-fonts-*`).
  Nothing on this server renders a document or a window.
- **NEVER** use `dnf groupinstall`, `dnf group install`, `@development`,
  `@"Development Tools"`, or any `@`-prefixed group. Groups are the single
  fastest way to pull an entire desktop environment.
- **ALWAYS** pass `--setopt=install_weak_deps=False` to every `dnf install`.
  Without it, dnf follows `Recommends` and drags in documentation and GUI
  libraries that were never requested.
- **ALWAYS** install from the explicit array `SEC_BUILD_PKGS` in `bootstrap.sh`.
  Do not add a package to a `dnf` command line; add it to that array so both
  build steps stay identical.
- The only allowed build packages are these 15:
  `gcc gcc-c++ make cmake flex bison pcre2-devel libxml2-devel yajl-devel
  curl-devel openssl-devel zlib-devel libtool autoconf automake`
  `git` is deliberately NOT in the list: ModSecurity's autotools step only calls
  `git describe` to learn a version string and falls back harmlessly when git is
  missing. A tiny PATH shim inside the build tree answers that query, so the
  build stays clean without adding a package to the server.
- **The install is verified, never assumed.** `_pkg_install_build_tools` runs the
  transaction, keeps its output in `${AGENT_DIR}/tmp/dnf-build-tools.log`, honours
  the exit status, and then checks every tool in `SEC_BUILD_TOOLS`
  (`gcc g++ make libtoolize autoconf automake`) with `command -v`. A missing tool
  aborts the menu item *before* the build, with the dnf log tail and the manual
  command to fix it. Never call `stream_cmd dnf install …` directly for build
  packages: its status is easy to ignore and its output is wiped by the next
  quiet `stream_cmd --keep 0`.
- **The dnf transaction cannot prompt and cannot hang.** It always runs as
  `dnf install -y --setopt=assumeyes=1 --setopt=install_weak_deps=False … </dev/null`
  wrapped in `timeout ${DNF_TIMEOUT:-300}`. `-y` alone is not enough on a minimal
  Rocky install: a GPG key import still asks, and a prompt on a TUI child either
  hangs the menu or dies as **exit 130 (SIGINT)**. Exit `124` is reported as a
  timeout (slow mirror), `130` as an interruption, and both print the log tail.
- **Repository keys are imported before the transaction** (`_dnf_repo_keys_import`,
  `rpm --import /etc/pki/rpm-gpg/RPM-GPG-KEY-*`). This is the actual cure for the
  fresh-server **exit 130**: the key prompt reads EOF from `</dev/null` and dnf
  aborts the transaction. Importing is idempotent and needs no transaction, so no
  prompt can appear at all.
- **GPG verification stays on by default, and the decision comes from the
  keyring, never from the log.** dnf is Python: when a prompt kills it mid-run
  the log is empty or truncated, so a log-driven `--nogpgcheck` retry never
  fires. The function settles trust up front instead — keys imported or already
  present means a fully verified transaction; no usable key means `--nogpgcheck`
  is set before the first attempt and announced as a downgrade with the
  `rpm --import` fix. A failed verified transaction still retries once with
  `--nogpgcheck` (unconditional), and `--allowerasing` is added when the log
  hints at a conflict. Set `DNF_NOGPGCHECK=1` to skip verification from the
  first attempt.
- **Never write `cmd | while read …; do add_output_line …; done`.** The pipeline
  puts the loop in a subshell, so every `add_output_line` is discarded. Use
  `while …; do …; done < <(cmd)`.
- Any new required tool must be justified in the commit message and added to
  `SEC_BUILD_PKGS`, never to an ad-hoc command.
- When a disabled/missing package is suspected, prefer `dnf install --downloadonly`
  or `dnf repoquery --requires` to inspect the transaction **before** running it.

If a `dnf` summary shows more than ~30 packages for a build step, stop and
inspect the list — that is the signature of a group, weak deps, or a docs
package sneaking in.

### 5.6 Security Stack — mandatory order and wiring

The menu numbers below are the **current** layout and the steps depend on each
other; running them out of order leaves a half-configured proxy.

| # | Item | Why the order matters |
|---|------|-----------------------|
| 9 | Proxy-First Mode | **Run AFTER menus 10, 11, and 12.** Preflight refuses to move IceWarp off 80/443 unless `nginx` is installed. Then frees port 80 from Nginx's wildcard listener, stops Nginx, clears the global bind, moves `Control_Port/SSLPort` to 8080/8443 through `tool.sh`, restarts IceWarp if the ports changed, **iptables-drops 8080/8443 from non-loopback** (`! -i lo`), calls `configure_nginx`, starts Nginx and verifies the listener set. |
| 10 | Install ModSecurity | Builds `libmodsecurity.so` into `/usr/local/lib` and installs the connector at `/usr/src/ModSecurity-nginx`. |
| 11 | Configure ModSecurity | Writes `modsec.conf` + CRS before the vhost references them. |
| 12 | Install Nginx | Compiles Nginx **with** `--add-dynamic-module=/usr/src/ModSecurity-nginx`, so the connector must already exist. |
| 13 | Configure Nginx | Writes the vhost, loads the module, fixes the linker path, verifies 80 + 443. |
| 14 | Install CSF | Firewall last: opening the mail ports before the proxy exists causes no harm, but doing it after avoids a lockout during the build. |
| 15 | Configure CSF | Snapshot → write `TCP_IN`/`UDP_IN`/`IPV6` → `csf -r` → verify → roll back on failure. Public: SSH (discovered), 80/443 (the console shares 443), the mail ports, SIP and IceWarp Control. **Never 8080/8443.** |
| 16 | RPC Access | `action_configure_rpc` — edits the console SNI and the trusted admin list, then reapplies Nginx. |
| 17 | Disable Anti-Spam Live / Cyren | Separate maintenance step (`antispam_cyren` → `action_disable_antispam_live`), independent of the install order above. |
| 18 | Manage IceWarp Administrator Account | Root-only account maintenance (`admin_account` → `action_manage_admin_account`): status, password change/reset for an existing system administrator, or creation of a system administrator (additional system administrators allowed with explicit confirmation). Resource Overview is now 19; Quit stays 0. |

**Disable Anti-Spam Live / Remove Cyren (menu 17) is its own fail-closed transaction.** It
runs only for an existing `<IW_ROOT>/cyren` directory and asks for explicit
confirmation first; a decline returns 2 and changes nothing, an absent directory
returns 0 as "already absent". Only `C_AS_Live_Enable` is changed (legacy alias
`C_AS_CommTouch` only if the primary key is not exposed), and only when it reads
enabled; the write is verified by read-back. Other Anti-Spam properties,
`/opt/icewarp/spam` and Sophos Antivirus (`savdid`, `icewarp-sophos.service`)
are never touched. It never calls `icewarpd.sh --stop` (no Cyren service name is
documented there, and stopping the server would interrupt mail); it stops only
`ctasd`/`ctipd` processes (TERM, then KILL, plus a respawn check) and disables
only systemd units whose own name contains a Cyren token. Any unknown property
value, failed write, failed unit or process stop, live directory dependency
(exe/cwd/maps), or mount point aborts with the directory intact. Post-removal
checks verify the property, units, processes and absence of the directory.

Live-validated on K-IceWarp (Rocky Linux 9.9, IceWarp 14.3.0.16, commit
`14203f7`): the real Cyren processes are `ctasd.bin` (two parent/child pairs,
`ctasd.conf` and `ctasd-out.conf`) and `ctipd.bin`, all with executables under
`/opt/icewarp/cyren/` and cgroup `icewarp-control.service`; there are no
Cyren-specific systemd units. The process matcher therefore identifies them by
their executable path (their `comm` is `ctasd.bin`/`ctipd.bin`, not `ctasd`).
After menu 17 set `C_AS_Live_Enable=0` and removed the directory, a reboot and
`icewarpd.sh --restart control` left the property at `0`, the directory absent,
no `ctasd`/`ctipd` process running and Sophos (`savdid`, `icewarp-sophos.service`)
active. Do not add a Cyren unit assumption or relax the path-based match.

**Manage IceWarp Administrator Account (menu 18) is a fail-closed, root-only account-maintenance step.** The menu entry opens a one-shot submenu (1 check status, 2 change/reset an existing system administrator password, 3 create a system administrator, 4 return to the main menu). Menu 18 sits immediately after the unchanged Anti-Spam Live item 17; Resource Overview moves to 19 and Quit remains 0. Items 4, 5 and 17 keep their labels, numbers and dispatch.

- **Account model checks `u_admin`, `u_domainadmin`, `u_webadmin`, `u_accountdisabled`, and `adminperm.dat` (never `a_admintype`).** The installed manual (14.3.0.16) defines `u_admin` as "Administrator permissions", `u_domainadmin` as "Domain administrator permissions", `u_webadmin` as "Web admin permission", and documents that `<u_fullmailboxpath>/adminperm.dat` can restrict **even a `u_admin=1` server administrator**. `a_admintype` returns empty for every account on this build and is never used. On K-IceWarp, `admin@designhost.ir` has `u_admin=1`, `u_domainadmin=0`, `u_webadmin=0`, `u_accountdisabled=0`, and no `adminperm.dat`. `_admin_kind_from_flags` classifies `server`, `server_restricted`, `server_unknown`, `server_web`, `both`, `domain`, `web`, `user`, and `unknown`. `_admin_has_adminperm` returns 0 present or symlink (including dangling symlinks, conservatively restricted), 1 confirmed absent inside an existing readable/searchable absolute mailbox directory without traversal, and 2 unknown (path unavailable, malformed, missing, unreadable, or ambiguous).
- **Writes use the documented IceWarp tool mechanism, password via stdin only.** Manual example: `tool create account iwadmin@... u_name ... u_password ...`, then `tool set account iwadmin@... u_password ... u_admin 1` (validated on 14.3: `tool file batch` reads commands from stdin; `create account <email> u_name "..." u_password "..." u_admin 1` created a test account and `set` is the documented password write). The action uses `_admin_batch_write`: one command line is piped to `tool.sh file batch` via stdin. The password is never placed on argv, in an environment variable, in a temporary file, in the pane, in `LOG_BUFFER`, in the log or in the debug trace. `_admin_redact` removes the literal secret from any tool output before a failure is shown. Any output/rc indicating `save problem`, `not found`, `Error`, `Failed` or `already exists` is a failure.
- **Fail closed on characters batch mode cannot carry.** `_admin_password_safe` refuses a double quote, backslash, control character or non-printable character because no escaping rule for them has been verified for the batch language. This is a deliberate limitation, not a claim that IceWarp's own policy forbids them.
- **Policy is live and mandatory.** `_admin_read_policy` reads `c_accounts_policies_pass_enable`, `_minlength`, `_digits`, `_nonalphanum`, `_useralias`, `_alpha`, `_upperalpha` through `tool get system`. Missing/unreadable/non-numeric values abort with no write. `_admin_password_validate` enforces length, numeric, non-alphanumeric, letter and uppercase minimums and, when `useralias=1`, refuses a password containing the email's username; disabled policy still requires a non-empty password. The alias list is not read, so the username check covers the local part only — an alias that differs from the username is not checked (documented limitation).
- **Status is read-only.** `_admin_list_admins` reads `u_admin u_domainadmin u_accountdisabled` for `*@*` and lists only accounts with either admin flag. One, multiple, none, domain-only and disabled administrators are reported explicitly; a multiple-admin listing says no account was modified and never auto-creates. An empty read means "no administrator", not a failure; an unreadable/error output fails closed.
- **Change/reset is restricted to system administrators and reports password verification honestly.** Domain administrators (`domain`), web-only administrators (`web`), mixed-flag accounts (`both`, `server_web`), and **permission-state unknown accounts (`server_unknown`, `_admin_has_adminperm` rc 2)** are shown as excluded and **cannot be selected** for system-admin password reset (fail closed). Confirmed restricted (`server_restricted`) and confirmed unrestricted (`server`) accounts remain eligible. When more than one eligible system administrator exists the operator must select by number or email. Explicit confirmation is required. Only `set account <email> u_password "<pw>"` is sent — privilege flags are never rewritten. Before and after the write, `u_admin|u_domainadmin|u_webadmin|u_accountdisabled` are read back and must match exactly. Because `tool.sh` has no safe authentication-verification command (only `check ... passpolicy`; `AuthenticateUser` is API-only), success states precisely that `tool.sh` accepted the password update and administrator flags remained unchanged, and that authentication with the new password was **not independently verified**. Decline, mismatch, unsafe characters and policy violation return 2 and write nothing; tool/flag-verification failure returns 1.
- **Multiple system administrators are supported; each additional creation requires explicit confirmation.** Option 3 lists all existing administrators and their permission classifications (including `adminperm.dat` state). When one or more system administrators already exist, it warns that multiple system administrators will exist after creation and requires explicit confirmation. It validates the email shape, refuses an email that already exists (including any non-admin account; never overwrites or modifies existing accounts), reads policy, validates the hidden password/confirmation, and sends one `create account <email> u_name "<localpart>" u_password "<pw>" u_admin 1` through batch stdin. Verification requires the account to be readable, `u_admin=1`, `u_domainadmin=0`, `u_webadmin=0`, `u_accountdisabled=0`, and `adminperm.dat` absent (`_admin_has_adminperm` rc 1); otherwise verification fails. It also notes that authentication with the new password was not independently verified. It never silently creates an ordinary email account.
- **Root is required without an environment bypass.** `_admin_is_root` checks `EUID` (falling back to `id -u`) for uid 0 at the top of the action; it is a function seam only so tests can override it. There is no environment switch that relaxes production.
- **Hidden input.** `prompt_secret <varname> [prompt]` reads one plain key at a time from `/dev/tty` with `read -rsn1`, echoes nothing, clears the local buffer, returns 1 on Esc/Ctrl-C/timeout/tty loss, and never adds the value to the pane or log. Enter with an empty value returns 0 and is rejected by validation.
- **Tests and live status.** `tests/legacy/admin_account_test.sh` (187 passed, 1 Windows dangling-symlink skip) uses a throwaway `IW_ROOT` and mock `tool.sh`, overriding `_admin_is_root`, `prompt_secret`, `prompt_input`, `read_one_key`, `tui_confirm` and `show_pane`; no real IceWarp file or account is touched. It runs under `./tests/run.sh`. On Rocky Linux 9 (K-IceWarp), `prompt_secret()` was verified via a safe PTY test with a non-secret sentinel followed by Esc (`ECHO_CONTAINS_SENTINEL=no`, `PS_RC=1`, `RES_EMPTY=yes`, `LOG_CONTAINS_SENTINEL=no`). The full interactive TUI flow against live `tool.sh` has not been executed. During earlier syntax evidence a temporary probe account `auditprobe4@designhost.ir` (dummy password) was created with `u_admin=1` and deleted immediately (re-checked absent: rc 3); no real administrator password, administrator account, database, service or setting was changed, and no deployment was performed.

**Configure CSF must never be able to lock the operator out.** Menu 15 stops
being a config write plus `csf -r`; it is a snapshot / apply / verify / rollback
transaction. The rules below are invariants, not preferences.

- **A port in `TCP_IN` is necessary but it is NOT proof the session survives.**
  **Confirmed:** `csf.conf` held `22` in `TCP_IN`, and SSH still dropped during
  `csf -r`. **Plausible, not evidenced:** that `csf -r` rebuilt the tables from
  `csf.conf` and discarded an `ESTABLISHED` accept installed by
  `iptables-services`. The rules were never captured before the incident, so
  that remains a hypothesis - do not restate it as the root cause. Never
  report SSH protection because `22` appears in a config string.
- **The SSH ports are DISCOVERED, never assumed.** `_ssh_ports` reads
  `ss -lntp` / `netstat -lntp` and selects the listeners owned by `sshd`, so a
  non-standard `Port` is covered. `22` is only the fallback when process names
  are hidden, and that fallback is announced.
- **The management source is discovered, and "unknown" is not an error.**
  `_ssh_peer_ip` tries `SSH_CONNECTION`, then the peer of an established
  session on an SSH port. An empty answer is expected after `sudo su` and on a
  local console; it must never be read as "no protection needed". The operator
  is asked once, and a blank answer keeps the port-only behaviour and says so.
- **A snapshot is taken before anything is written, and its absence aborts the
  action.** `_fw_snapshot` stores `csf.conf`, `rules.v4` and `rules.v6` under
  `${AGENT_DIR}/fw/<tag>/`, which §5.3 makes persistent. Without it a failed
  reload cannot be undone, so the function refuses to continue.
- **Apply, then VERIFY, then roll back.** `csf -r` returns 0 even when
  individual rules were rejected, so its exit status alone decides nothing.
  `_fw_verify_access` re-reads the live INPUT chains for every SSH port on both
  address families and checks the management source; any miss triggers
  `_fw_restore`, and the restore is verified too.
- **A listening sshd is not evidence.** The socket outlives the drop, so
  verification must read the packet filter, never the listener.
- **`iptables-restore` replaces each table wholesale**, which is why rollback
  uses it: a half-applied state cannot survive. If restore fails, the exact
  manual command is printed — that is the last resort, not a silent success.
- **The firewall backend is reported, never "fixed".** `_fw_backend_of` asks
  the binary (`iptables --version` prints `(nf_tables)` or `(legacy)`) and only
  then falls back to the symlink target. When `iptables-legacy` holds rules,
  `_fw_backend_report` says so and leaves them alone: flushing the other
  backend would delete rules something else still depends on.
- **IPv4 and IPv6 are managed together.** `IPV6`, `TCP6_IN` and `TCP6_OUT` are
  set explicitly from whether the v6 stack really exists, instead of leaving
  the v6 table on a distro default that disagrees with the v4 rules.
- **8080 and 8443 are never in `CSF_PORTS`.** They are IceWarp's internal Web
  ports after Proxy-First (menu 9), reached only from loopback by Nginx.
  Listing them would publish exactly what menu 9's `! -i lo` rule closes.
  Loopback is never filtered, so the host still reaches them itself.
- **A raw iptables rule is never the lockout protection.** `-I INPUT -s <ip>`
  is wiped by the reload it is meant to protect against. The guard is instead
  the SSH ports in `TCP_IN` plus the verification that they really landed.
  `csf.allow` re-applies on every rebuild, so it survives - but it grants that
  address **every** port, which is wider than needed, so it is opt-in with
  the consequence stated (see the `csf.allow` bullet below).
- **`LFDSTART` is set to `1` and lfd is PROVEN running.** `systemctl enabled`
  is not proof: the installer enables the unit while `LFDSTART=0` keeps the
  daemon from ever starting, which is the exact icemail3 state — enabled,
  inactive, no journal entries. `_csf_lfd_state` uses `is-active`;
  `_csf_lfd_enable` enables, starts, then re-checks, and reports failure when
  the daemon dies anyway.
- **Never claim protection because a rule exists.** Every claim in the pane
  comes from reading state back (`grep` the live chain, `is-active` the unit).
- **The rollback watchdog is INDEPENDENT of the session it protects.**
  `_fw_watch_arm` starts a standalone process via `systemd-run` (transient
  unit: own cgroup, reparented to PID 1) **before** the firewall is touched.
  The fallback is `setsid`+`nohup`, which is weaker - same cgroup, no journal
  entry - and `watch.mode` records which was used, so nobody mistakes one for
  the other. A background subshell is **not** acceptable: it shares the
  session, so the SIGHUP that ends the SSH session ends it too. Restore
  happens only when no confirmation arrives within `CSF_ROLLBACK_TIMEOUT`
  (default 120 s); confirmation is a **token file**, not a variable, because
  the watcher is a separate process. The token is regenerated per run, so a
  stale confirmation cannot cancel a new run, and `restored` makes a second
  invocation a no-op. A failed arm **aborts the action** - a rollback that
  depends on this session is not a rollback.
- **Verification reads the INPUT chain, never the whole table.** `iptables -S`
  dumps every chain, so `--dport 22` in OUTPUT once satisfied an INPUT check.
  **Proves:** the INPUT chain admits a NEW TCP packet to the SSH port.
  **Cannot prove:** that an existing session survives (conntrack), or that a
  new connection really completes - only a probe from the management host can
  show that, and the server cannot make it to itself.
- **Snapshot completeness is a contract, not a claim.** Each backend is
  saved through its own save binary; an existing backend that cannot be saved
  fails the snapshot; an EMPTY dump is skipped (restoring it would wipe a
  backend that was fine); every file is checked readable and non-empty; a
  `MANIFEST` records what was captured; and a partial snapshot directory is
  removed so a later restore cannot treat it as complete.
- **Restore uses the binary of each file's OWN backend.** `rules.legacy.v4`
  goes through `iptables-legacy-restore`, never `iptables-restore` - writing
  nft syntax into a legacy table silently does nothing. A partial restore is
  reported with the exact files that failed, never as success.
- **Config writes are atomic and read back.** `_fw_atomic_write` writes a
  sibling temp, re-reads the value, renames, re-reads again; any failure
  restores the original `csf.conf` and aborts **before** `csf -r`.
- **`csf.allow` is opt-in** (an explicit `y` only): it opens EVERY port to
  that address. The SSH ports in `TCP_IN` are the default guard.
- **Peer detection refuses to guess.** Bracketed IPv6 is unwrapped; with more
  than one established SSH session the function returns nothing and the
  operator is asked. Every candidate passes `_is_ip_addr` first.
- **The watchdog restores from MANIFEST.** A hardcoded list silently omitted
  `rules.legacy.v6`; unknown entries are rejected and every listed file is
  verified before anything is applied, each through its own backend's binary.
- **An SSH check requires TCP and the ORDER matters.** A UDP `ACCEPT` on 22
  once passed, and so did an `ACCEPT` sitting behind an earlier `DROP`.
- **A supplied peer must be verified, not warned about**, and WITH the port.
- **`csf.conf` rollback uses ONE authoritative snapshot**, atomic and
  byte-compared. `.agent-bak` is never a fallback: it can hold a partial write.
- **A confirmation that cannot be persisted is a FAILURE**, not a warning: an
  unconfirmed watchdog restores, so reporting success would be a lie.
- **`systemd-run` startup is proven by `ActiveState=active` AND a non-zero
  `MainPID`.** `list-units` lists exited units too. No provable mode means no
  reload: `configure_csf` aborts before `csf -r`.
- **Backend coverage is bounded and stated.** Captured/restored: `rules.v4`,
  `rules.v6`, `rules.legacy.v4`, `rules.legacy.v6`, `csf.conf`. Outside:
  native nftables rulesets, other tools' tables, conntrack. Never claim
  complete firewall rollback.
- **Every watchdog execution owns its state.** `${AGENT_DIR}/fw/watch/<id>/`
  holds that run's snapshot reference, token, confirmation, lock, markers, log,
  unit name and pid. A shared directory made every marker ambiguous: a
  `restored` from run N disabled run N+1, an old `confirmed` cancelled a new
  run, and a new run overwrote the token of a watcher nobody could stop. A new
  execution must never overwrite a live one, and cleanup happens only after the
  watcher is conclusively gone - a failed startup or partial rollback KEEPS its
  directory as evidence.
- **The rollback lock is `flock(1)`, not a hand-rolled claim.** The previous
  existence-check/read/remove/write sequence was not atomic, so two processes
  could both pass it and both restore. `flock` is enforced by the kernel on a
  persistent lock file and is released when the holder dies, which also removes
  stale-lock recovery. `mkdir` remains as an atomic fallback, and the lock
  records token, pid and start time. Only the owner may release it.
- **A lock is re-entrant only through the in-process registry.** `configure_csf`
  takes the slot and then arms the watchdog on the same `active.lock`; `>` used
  to truncate the owner line of a lock the run already held. Re-entry is
  answered from a registry BEFORE any file is opened, the identity is written
  only after the kernel grant, and an EMPTY line means "held, unknown" - never
  "free". **A token ON DISK is a NAME, not a fact**: rc 2 ("already mine") comes
  only from that registry, acquisition never trusts a matching record, and a
  release removes only what this process proved it took.
- **Two lock kinds, and only one of them is ever removed.**
  | primitive | `active.lock` / `restore.lock` is | released by | ever unlinked? |
  |---|---|---|---|
  | `flock` (Rocky 9 default) | a regular FILE | closing the descriptor | **never** |
  | `mkdir` fallback | a DIRECTORY | the owner removing its own directory | only by its owner |

  Unlinking a flock target lets another process lock a fresh inode, so a
  regular-file lock is **never** removed - not by cleanup, not when empty, not
  to resolve contention. Both release paths remove a DIRECTORY only, only for
  their own token, and report failure rather than success otherwise.
- **A lock is NEVER taken over automatically in the mkdir fallback.** Age and
  timeouts are not evidence of death. Ownership is ALIVE / DEAD / UNKNOWN, all
  failing closed; UNKNOWN - empty, malformed, or a host without /proc - is never
  "abandoned". The COMPLETE canonical `<token> <pid> <epoch>` is validated before
  any liveness claim, and only then does a PROVEN-DEAD owner get a recovery
  command: ALIVE and UNKNOWN print none, and the one printed is `[ -d ]`-guarded
  and removes the fallback DIRECTORY only - a flock target is a regular FILE and
  is never deleted. The watchdog matches it, and the proc path is an ARGUMENT
  (test seam), never an environment variable.
- **Pointers are never deleted.** `active.id` is written when the slot is
  claimed and replaced by the next claim; a FAILING claim does not touch it.
  `latest` is overwritten on every arm. Both are operator pointers and carry no
  decision weight. Reaping never removes a live watchdog's state directory or a
  snapshot an unfinished execution still references.
- **Verification walks the chain.** `_fw_input_verdict` evaluates one packet -
  proto=tcp, dport, source, state=NEW - in rule order, following user chains and
  the chain policy, so an earlier `DROP`, a `REJECT`, or a jump into a dropping
  chain fails the check even when a later `ACCEPT` names the port. A rule with
  no protocol, `-m set`, `-m recent`, an unknown interface or a missing chain is
  **UNVERIFIABLE**, which counts as failure. Both `iptables -S` and
  `iptables-save` formats are read.
- **The peer is verified with the port.** A source-only `ACCEPT` for unrelated
  traffic is not SSH access; the source is one dimension of the same packet.
- **Both restore paths share one contract.** The interactive `_fw_restore`
  validates the MANIFEST, refuses an incomplete snapshot before applying
  anything, uses each backend's own binary, restores `csf.conf` byte-verified,
  and has NO fallback list. After applying it re-reads each backend through its
  own save binary and compares; a difference is reported, never assumed.
- **One owner of the rollback.** The interactive path takes the same lock as
  the watchdog and stands down (`rc 3`) if it cannot, reporting that the
  watchdog owns the rollback. Two restorers must never write the tables.
- **`csf.conf` is REQUIRED in a snapshot.** Missing, empty, unreadable or
  non-CSF content fails the snapshot; the copy is compared with the original
  and the MANIFEST is written atomically.
- **`nft flush ruleset` is never issued.** CSF's rules ARE nft tables under
  `iptables-nft`, so flushing the ruleset would destroy them along with
  everyone else's. On Rocky 9 the xtables binaries are alternatives-managed and
  `iptables-legacy` owns a SEPARATE set of tables, which is why both are
  captured and restored unchanged.

**Reverse proxy — plain and minimal, but over TLS.** Nginx terminates TLS for
the client and proxies to IceWarp's **TLS** port on loopback, so IceWarp sees a
secure request and stops redirecting to its own HTTPS origin:

```nginx
upstream icewarp_backend { server 127.0.0.1:8443; keepalive 32; }

location / {
    proxy_pass https://icewarp_backend;
    proxy_ssl_verify off;                          # IceWarp cert is self-signed
    proxy_ssl_session_reuse on;
    proxy_http_version 1.1;

    proxy_hide_header Strict-Transport-Security;    # never let HSTS be cached

    proxy_set_header Host              $host;          # no port - see the :8443 note
    proxy_set_header X-Real-IP         $remote_addr;
    proxy_set_header X-Forwarded-For   $remote_addr;      # never $proxy_add_*; see M1
    proxy_set_header X-Forwarded-Proto $scheme;
    proxy_set_header X-Forwarded-Host  $host;             # no port
    proxy_set_header X-Forwarded-Port  443;

    proxy_set_header Upgrade    $http_upgrade;
    proxy_set_header Connection "upgrade";

    proxy_read_timeout 300s;
    proxy_send_timeout 300s;
}
```

`IW_HTTPS_PORT` is the upstream — `8443` after menu 9, so IceWarp's Web service can
listen on every address without competing with Nginx for 443.
If nothing listens there, the generator warns and falls back to
`http://127.0.0.1:${IW_HTTP_PORT}` rather than emitting a config that answers 502
everywhere, and flips the "Require SSL" advice to match.

**No `sub_filter`, no `proxy_redirect`, no `Access-Control-*`, no `if`.** These
were tried and removed: they rewrite IceWarp's own responses, duplicate the CORS
handling IceWarp performs itself, and break the single-page app. Do not re-add
them. The original 301/CORS storm came from IceWarp's **SmartDiscover** URLs
pinned to `https://old-host:8443/...`; fixing those in the console is the real
remedy.

**The certificate must match the webmail hostname.** The vhost serves the webmail
name, not the console name. `webmail_domain_get` resolves it as
`WEBMAIL_DOMAIN` → `${AGENT_DIR}/config/webmail_domain.conf` → a non-console
domain certificate already in the store, and the selection then tries
`ssl/self-signed-<host>/` → `ssl/<host>/` → any non-console domain cert → IP cert
→ temporary. **The console certificate is never served here**; using it produces
a name-mismatch error on every visit. When no certificate exists for the webmail
name the run prints `[FAIL] No certificate for the webmail host '<host>'` plus
the `Manage SSL -> 3) Self-Signed (Custom Domain)` instruction. The chosen
certificate's SAN is verified with `ssl_cert_covers` (`openssl x509 -text`)
before the vhost is written: a directory named after the host is not proof that
the certificate inside it names it.

**A domain certificate always outranks an IP certificate, and cloud hosts must
not certify a private address.** On AWS/Azure/GCP `hostname -I` returns the VPC
interface (`172.31.x.x`), which no external browser can reach — the historical
bug where the vhost served `CN=172.31.9.94` while the user typed
`icemail3.designhost.ir`. Rules:

- `ssl_self_signed` asks the kernel for the default-route source address first
  and only then falls back to `hostname -I`.
- A private address (`ip_is_private`: 10/8, 172.16-31, 192.168/16, 100.64/10,
  127/8, 169.254/16) triggers the prominent `[WARN] ... Private IP` block that
  points at option 3, then `public_ip_get` tries the route and a few echo
  services (4 s each) so the certificate can name the **public** address while
  keeping the private one as a second SAN.
- IP certificates carry `subjectAltName=IP:...`: browsers ignore the CN when a
  SAN is present and reject a certificate that has none.
- `configure_nginx` scans for a certificate that actually covers the webmail
  name before accepting any other domain certificate, and only then falls back
  to an IP certificate (public preferred over private) with an explicit warning.
- `_ssl_apply_to_nginx` refuses to leave an IP certificate in front of a hostname
  that has its own certificate: it installs the hostname's certificate and says
  so.


**Proxy-first: IceWarp on `0.0.0.0:8080` and `0.0.0.0:8443`, Nginx on the public 80/443,
8080/8443 closed by the firewall.** *Menu 9* runs the transition in the only
order that works:

1. every **wildcard port-80 listener** is removed from Nginx's configuration
   (`_nginx_sanitize_port80`), so the vhost's listener is address-qualified;
2. Nginx is **stopped**, releasing the primary address on 80/443;
3. IceWarp's Web ports are moved to **8080/8443** on every address
   (`_icewarp_move_web_ports`), and the **global bind is cleared** — empty is
   the state that keeps mail on `0.0.0.0`;
4. IceWarp is restarted only if the ports actually changed;
5. **iptables drops 8080 and 8443** from outside
   (`_fw_close_internal_web`, `! -i lo`), while loopback stays open for Nginx;
6. the vhost and the stream block are written and Nginx is started, proxying
   to `https://127.0.0.1:${IW_HTTPS_PORT}`;
7. the layout is verified strictly, with `ss -lntp` printed on failure, and
   `_url_port_check` reports whether IceWarp still writes `:8443` into its URLs.

- **Why this arrangement and not loopback.** Three approaches were tried on
  live servers. `webserver.dat` `<IP>` (with and without `<IPNOT>`) was
  ignored. The global `C_System_Services_BindIPAddress=127.0.0.1` *was*
  honoured — and took mail with it, because it applies to every service;
  `servicebind.dat` did not override mail, with lowercase or capitalised
  service names. IceWarp offers no per-service bind for the Web service. So the
  binding is not fought at all: IceWarp keeps every address at 8080/8443, and
  the **firewall** is what keeps those ports private.
- **The `:8443` URL problem is solved at the source, with a console fallback.**
  Sending `Host $host` (no port) stops IceWarp writing a port at all. If one
  still appears — because SmartDiscover public URLs override the header —
  `_url_port_check` prints `[WARN]` with the exact console path. It never fails
  the run, and only the operator can change that setting.
- **`servicebind.dat` is not written any more.** The overlay and its mail guard
  were removed: with the global bind empty there is nothing to override
  (`_icewarp_servicebind_*`, `bind_icewarp_web_to_loopback`).
- **The global bind must stay EMPTY.** Anything specific drags SMTP/IMAP/POP3
  to that address — that is exactly how 25/143/993 once ended up on loopback.
  The step clears it (empty, `0.0.0.0` fallback when the build refuses an empty
  value), verifies the read-back, and refuses to continue otherwise.
- **The firewall is iptables, installed by the script.** firewalld is not
  installed on these servers and must never be a dependency; neither is
  iptables on a minimal Rocky 9, which is the state that left 8080/8443 open on
  `icemail3`.
- **`iptables-services` alone is not enough, and that cost a live run.** On
  RHEL/Rocky 9 it ships only the unit files; the binary comes from
  `iptables-nft` (which `Provides: iptables`). The first version installed the
  service, got a clean transaction, and then failed `iptables: command not
  found` — because the check was for the RPM, not the tool. `SEC_FIREWALL_PKGS`
  is now `(iptables-nft iptables-services)`, with `(iptables iptables-services)`
  as an automatic retry for builds that name it differently.
- **Never resolve iptables with `command -v` alone.** The binaries live in
  `/usr/sbin`, which is not always on `PATH` for a script started from a
  minimal or non-login shell. `_iptables_bin` / `_iptables_save_bin` try `PATH`
  first and then `/usr/sbin`, `/sbin`, `/usr/bin`, and every call site uses the
  returned absolute path.
- **CSF is deliberately not considered in menu 9.** It is installed later from
  menu 14, and CSF builds its ruleset from the live iptables configuration, so
  these rules are picked up then rather than fought with now. The only
  CSF-shaped behaviour left is passive: an INPUT policy that is already
  DROP/REJECT means the ports are closed and nothing is added.
- **Changing a Web port must not restart mail.** `_icewarp_restart_web` runs
  `icewarpd.sh --restart control` and nothing else, then **proves** it: the new
  ports must come back and the SMTP/POP3 PIDs must be unchanged
  (`[OK] Web service restarted on its own - SMTP and POP3 kept running.`). If
  the build ignores the targeted form, the run says so and falls back to
  `--stop`/`--start`, so the log never claims a control-only restart that did
  not happen. A full suite restart drops SMTP/IMAP/POP3 for about a minute.
- **Persistence is half the job, and the order matters.** `iptables-save` to
  `/etc/sysconfig/iptables` (or `/etc/iptables/rules.v4`), with a `.agent-bak`
  copy of the previous file taken first. **`systemctl enable --now iptables`
  runs only after a successful save**, because `--now` performs an
  `iptables-restore`: doing it after a failed save would reload an older file
  and silently wipe the rules that were just added.
- **The check is the command the operator would type.**
  `iptables -L INPUT -v -n | grep -E 'dpt:(8080|8443)'` must list both ports;
  otherwise `[FAIL] Rules missing.` plus `[FAIL] Firewall rules failed to apply.
  IceWarp is exposed.` and rc 1, so menu 9 stops **before** configuring Nginx.
- **The `:8443` URL problem is fixed at the source, not by rewriting responses.**
  IceWarp builds absolute URLs from the Host header it receives. The vhost now
  sends `proxy_set_header Host $host;` — the bare hostname, no port — so
  IceWarp never learns a port and never writes one. That is why there is still
  **no `sub_filter`, no `proxy_redirect` and no `Accept-Encoding ""`**: response
  rewriting is a workaround for a header we control.
- **The verifier measures the browser's question, not loopback's.** Curling
  IceWarp directly on `127.0.0.1:8443` sends `Host: 127.0.0.1:8443` and IceWarp
  echoes that host back, which produced a scary (and false) `:8443` warning on
  a working server. `_url_port_check` now calls through Nginx with
  `--resolve <webmail>:443:<bind-ip>`, and only falls back to the direct hop with
  an explicit "this may be an artefact of the probe" caveat.
- **Cancelling is not success.** `_icewarp_move_web_ports` returns **2** when
  the prompt is declined (or times out after 120 s) and menu 9 restarts Nginx
  with its previous vhost. It never continues into `configure_nginx`.
- **Menu 9 re-checks the listeners before configuring Nginx.** Even after a
  successful move it confirms `0.0.0.0:8080` and `0.0.0.0:8443` are listening,
  and aborts printing where the Web service actually listens.
- **Never tell the operator to run menu 9 from inside menu 9.**
  `configure_nginx` branches on `PROXY_FIRST_ACTIVE` (set by the caller) and
  describes the failure instead.
- **The verification is strict and address-exact.** Nginx must own
  `<ip>:80` and `<ip>:443`; IceWarp must own `0.0.0.0:8080` and `0.0.0.0:8443`
  (owner checked with `port_owner_name`, so "something listens" is not enough);
  mail must be wildcard-bound on 25/143/993 (`_port_v4_wildcard_bound`, IPv4
  only). Any mismatch prints `[FAIL]` per listener plus the full `ss -lntp`.
- Brief downtime (1-2 minutes) is expected during the restart.
- `nginx_bind_ip()` returns the **private** address (default-route source),
  which is what the provider delivers traffic to. The stream block and the
  port-80 server bind it; the console hop and the webmail upstream go to
  `127.0.0.1:${IW_HTTPS_PORT}`.
- Ports are persisted to `config/icewarp_web_port.conf` (8080, then 8443) and
  feed `IW_HTTP_PORT` / `IW_HTTPS_PORT` on later runs. `configure_nginx` reads
  the live values from `tool.sh` first and treats the file as a fallback.
- **On a host where `hostname -I` is the private VPC address**, only that
  address is bindable; the public IPv4 is 1:1 NAT. The firewall is the only
  thing between the internet and 8080/8443.

**HSTS must be stripped, and cleared in the browser.** With self-signed
certificates a cached HSTS policy makes the warning impossible to click through,
so `proxy_hide_header Strict-Transport-Security` removes the header and the TUI
prints the `chrome://net-internals/#hsts` → *Delete domain security policies*
steps. Clearing the browser state is a manual step the agent cannot perform.

**WebSocket headers are mandatory.** IceWarp's admin and webmail clients keep a
socket open; without `proxy_http_version 1.1` plus `Upgrade`/`Connection` they
degrade or fail to load at all.

**Port 80 uses `return 308`, never `301`.** A 301 lets the browser turn a POST
into a bodiless GET, which breaks API calls that reach port 80 over `http://`.

**Two IceWarp console settings are prerequisites, and the agent cannot set
them.** `configure_nginx` prints both at the end of a run:

| Where | Setting | Value |
|-------|---------|-------|
| WebAdmin → Web Service → General | Require SSL | **CHECKED** in proxy-first mode (the proxy speaks TLS to `127.0.0.1:8443`). **UNCHECKED** only on the plain-HTTP fallback, where it causes the 301 storm. `configure_nginx` prints the one matching the backend it chose — do not hardcode either. |
| System → Advanced → General | Use X-Forwarded-For IP address | **CHECKED** — otherwise IceWarp logs and bans the loopback address |
| Domains & Accounts → `<domain>` → SmartDiscover | Public URL fields | `https://<webmail-host>/webmail/` etc. — no internal port, no wrong host |

Never write `add_header Strict-Transport-Security` into the vhost. HSTS is
deliberately absent: it cannot be undone quickly and bricks access if the
certificate later fails.

**Dynamic module.** `ngx_http_modsecurity_module.so` is built into
`<build>/objs`, copied to `${NGINX_PREFIX}/modules/`, and loaded by an absolute
`load_module` on **line 1** of `nginx.conf`. The module links against
`libmodsecurity.so.3`, which lives in `/usr/local/lib`; that path must be
registered in `/etc/ld.so.conf.d/modsecurity.conf` and refreshed with `ldconfig`
before `nginx -t`, or nginx dies at `dlopen()`.

**Manage SSL is two-stage**: certificate type, then install target —
`1) For IceWarp` (files only, manual install) or `2) For Nginx` (rewrite the
vhost, `nginx -t`, reload; the previous vhost is restored automatically if the
test fails).

**RPC handling.** `icewarp-exclusions.conf` contains
```nginx
SecRule REQUEST_URI "@beginsWith /RPC/" "id:1000002,phase:1,pass,nolog,chain"
    SecRule REMOTE_ADDR "@ipMatch <admin_ips>"
        "ctl:ruleEngine=DetectionOnly"
```

The engine is **never** switched off for the path, and the relaxation applies
only to trusted console sources. `<admin_ips>` is generated from
`${AGENT_DIR}/config/admin_ips.conf` (plus `127.0.0.1`) when the file is
written — see §5.7. The old form was `ctl:ruleEngine=Off` for **any** `/RPC/`
request, which an unauthenticated client could trigger just by asking.

**Remote Console — SNI routing on 443 (no extra port).** The console speaks raw
TCP, the HTTP core cannot proxy it, and a dedicated port would widen the exposed
surface. Instead Nginx is built with
`--with-stream --with-stream_ssl_module --with-stream_ssl_preread_module` and
`configure_nginx` writes a managed `stream { }` block into `nginx.conf` (main
context, between `# BEGIN IceWarp RPC stream` / `# END IceWarp RPC stream`,
replaced in place on every run):

```
443/TCP ──▶ stream (ssl_preread)
              ├─ admin IP + console SNI ──▶ 127.0.0.1:10444 ──▶ IceWarp 127.0.0.1:8443 (raw TCP)
              └─ everything else ─────────▶ 127.0.0.1:10443 (HTTPS + ModSecurity)
```

```nginx
geo $admin_ip { default 0; 127.0.0.1 1; 192.168.75.0/24 1; }
map "$admin_ip:$ssl_preread_server_name" $icewarp_route {
    "1:<console-sni>" 127.0.0.1:10444;
    default           127.0.0.1:10443;
}
server {                       # public: standard TLS in, plain ClientHello
    listen 443;
    ssl_preread on;
    proxy_protocol on;         # SEND to backend only - never asked of clients
    proxy_connect_timeout 10s;
    proxy_pass $icewarp_route;
}
server {                       # console hop: consumes the header, sends raw TCP
    listen 127.0.0.1:10444 proxy_protocol;
    proxy_timeout 15m;
    proxy_pass 127.0.0.1:8443;  # never `proxy_protocol on` here
}
```

**PROXY protocol — the rule that must never be broken.** Per
`ngx_stream_proxy_module`, `proxy_protocol on` in a `stream`/`server` block
"enables the PROXY protocol **for connections to a proxied server**": it is a
*sender* setting. It does **not** make the public listener wait for a header, so
a browser sending a normal TLS ClientHello is unaffected. The matrix is:

| Role | Directive | Meaning |
|------|-----------|---------|
| 443 (stream server) | `proxy_protocol on;` | sends the client IP to the backend |
| 443 (stream server) | `listen 443;` — **no** `proxy_protocol` | accepts plain TLS from clients |
| 10443 (http server) | `listen … ssl proxy_protocol;` + `real_ip_header proxy_protocol;` | accepts it, restores the IP for ModSecurity |
| 10444 (console hop) | `listen … proxy_protocol;` | accepts it, and does **not** re-send it to IceWarp |

Deleting the sender while the receivers still expect the header breaks every
webmail connection; re-sending it to the console breaks IceWarp. **Both sides
are generated from the single switch `STREAM_USE_PROXY_PROTOCOL` (default `1`)**
so they cannot drift, `_nginx_stream_matrix_ok` rejects any inconsistent
combination before `nginx -t`, and `_nginx_stream_write_routing` backs up
`nginx.conf` first so `_nginx_stream_rollback` can restore a working file if the
block is rejected — a broken block left on disk would keep nginx running until
the next restart and then take everything offline.

**Remote Config is HTTPS end to end.** The console client opens TLS on 443 with
the console SNI; the stream hop forwards the **still-encrypted** byte stream to
IceWarp's own TLS listener on `127.0.0.1:8443` (proxy-first). Nginx never decrypts it and
nothing downgrades it to HTTP — which is why that hop carries no `ssl_*` or
HTTP-level directive (they would be meaningless on raw TLS bytes). The loopback
hop is TCP only; the TLS session is between the browser and IceWarp.

- The webmail vhost no longer listens on public 443. It is
  `listen 127.0.0.1:10443 ssl proxy_protocol;` with
  `set_real_ip_from 127.0.0.1; real_ip_header proxy_protocol;`, so ModSecurity
  sees the genuine client IP and **keeps inspecting all webmail traffic**.
- The console branch requires **both** a trusted source IP (geo) **and** the
  dedicated console SNI. A port scan, or a browser hitting the webmail name,
  falls through to 10443. IceWarp's own authentication is the third factor.
- ModSecurity still cannot inspect the console hop: it is a Layer-7 WAF and the
  stream module forwards bytes without parsing HTTP. That is inherent to
  proxying a raw protocol; the IP + SNI gate is what compensates.
- The console DNS name lives in `${AGENT_DIR}/config/console_sni.conf`
  (default `console.example.com`; the agent warns while it is still the
  placeholder). Trusted networks live in
  `${AGENT_DIR}/config/admin_ips.conf`, one CIDR per line, defaulting to
  `127.0.0.1` and `192.168.75.0/24`.
- **Both are edited from the TUI, never by hand**: menu item
  **16) RPC Access (Domain & IPs)** (`action_configure_rpc`) prompts for
  the console name and a comma-separated address list, validates them
  (hostname shape; every token must look like an IP or CIDR), writes both files
  and then calls `configure_nginx`. Empty input keeps the current value;
  Esc cancels without writing. No configuration in this feature is hardcoded or
  file-only.
- The public surface is the SSH ports, **80/443**, the mail ports, SIP and IceWarp Control (see the `CSF_PORTS` note in the Configure CSF section). **8080 and 8443 are never public.**
- `_nginx_has_stream` requires BOTH `--with-stream` and
  `--with-stream_ssl_preread_module`; otherwise the agent warns and skips rather
  than emitting an invalid config.

### 5.7 Security hardening (do not regress)

These came from an external audit and are invariants, not preferences.

- **No credentials in the repository, ever.** `AGENT_DL_USER`, `AGENT_DL_PASS`,
  `AGENT_BUNDLE_PASS` come from the environment, the local cache, or one prompt.
  `AUTH_USER` / `AUTH_PASS` hold them in memory only.
- **Credential prompts read `/dev/tty`, never stdin.** Under `curl | bash`,
  stdin is the script; `read` would consume the following lines of code. Any
  new interactive prompt must do the same.
- **Credentials are cached locally, not encrypted.** `${AGENT_DIR}/.sys_profile`,
  mode 600, `root:root`, created under `umask 077` so there is no window in which
  it is world-readable. Encryption was considered and rejected: a key in a public
  repository is obfuscation, and the file mode on the host is the real control.
  The file is **parsed line by line, never sourced**, so a tampered cache cannot
  execute anything.
- **The TUI debug trace is off by default.** `${AGENT_DIR}/tui_debug.log` is
  written only when `AGENT_TUI_DEBUG=1`, and `cleanup()` deletes it either way,
  so it never accumulates on a production server.
- **Every download is verified.** `sec_fetch` enforces TLS (no
  `--no-check-certificate`), rejects HTML/XML bodies, checks the archive magic
  number against the extension, and compares `SEC_SHA256` when a pin exists.
  A new artifact needs a pin added in the same commit. `AGENT_INSECURE_TLS=1`
  is the only way to relax TLS, and it announces itself.
- **A 401 page is a valid 802-byte file.** Never treat "non-empty" as
  "downloaded"; that is precisely how a login page became a build input.
- **WAF exclusions are scoped, never global.** No `ctl:ruleEngine=Off`. The
  upload rule requires the upload URI *and* multipart; the `/RPC/` rule is
  chained with `@ipMatch` against `admin_ips.conf` and relaxes only to
  `DetectionOnly`.
- **`/RPC/` must never be IP-restricted to RFC1918.** `REMOTE_ADDR` is the real
  client after PROXY protocol + `real_ip`; admins normally connect from public
  addresses, so the list comes from `admin_ips.conf`.
- **Forwarded headers are not forgeable.** `Host` and `X-Forwarded-Host` send
  `$host` (no port); `X-Forwarded-For` sends `$remote_addr`, never
  `$proxy_add_x_forwarded_for`.
- **iptables persistence is save-then-enable.** `iptables-save` to
  `/etc/sysconfig/iptables`, then `systemctl enable --now iptables` — the
  other order reloads a stale file and wipes the new rules.
- **A port change must not restart mail.** `_icewarp_restart_web` uses
  `icewarpd.sh --restart control` and asserts SMTP/POP3 PIDs are unchanged,
  falling back to a full restart only when the build ignores the targeted form.

### 3.2 PDF Renderer Sync
- Thresholds live **only** in `lib/health.sh`. `lib/pdf.sh` and `lib/management_report.sh` read the result through
  `health_row_for_label` (see 3.11); changing a rule in `health.sh` updates both PDFs automatically.
- Never add a threshold or a comparison against a number to a PDF renderer. If a checklist row needs a new rule,
  add the check to `health.sh` and the label to `HEALTH_LABEL_MAP`.

### 3.3 Health Status Discipline
- **NO arbitrary INFO statuses:** Missing/invalid settings → `WARN` or `CRITICAL`, never `INFO`
- **NO placeholders:** Never add fake values (e.g., `admin@example.com`) to silence health checks
- If a setting requires human input (Admin Email), health **MUST** remain `CRITICAL` until explicitly set

### 3.4 Health vs. Configurator Sync
- Whenever you change a threshold in `lib/health.sh`, **MUST** update `config/recommended.conf`
- Examples: Intrusion 50/360, Admin Email, IMAP/POP3 settings
- Configurator and Health Engine **MUST** be in perfect sync

### 3.5 Strict Threshold Rules (Hardcoded in health.sh)

| Check | Condition | Result | Message |
|-------|-----------|--------|---------|
| **Intrusion Prevention** | `security.intrusion.block_connections_per_minute.value` ≠ 50 | `warn` | Expected 50 |
| **Intrusion Prevention** | `security.intrusion.block_duration_minutes` ≠ 360 | `warn` | Expected 360 minutes |
| **Intrusion Prevention** | Missing connections setting | `critical` | Setting not found |
| **Intrusion Prevention** | Missing duration setting | `critical` | Setting not found |
| **Admin Email** | `monitor.alert_email` empty/null/N/A | `critical` | Admin email is not set |
| **Admin Email** | Invalid email format | `warn` | Invalid format |
| **DIGEST-MD5** | `security.digest_md5.enabled` = `true` | `critical` | DIGEST-MD5 is ENABLED (weak, legacy) |
| **DIGEST-MD5** | `security.digest_md5.enabled` = `false` | `pass` | DIGEST-MD5 is disabled |
| **DIGEST-MD5** | Missing value | `critical` | Cannot verify status |
| **IMAP Service** | `service.imap.active` = `1` or `true` | `pass` | IMAP is running |
| **IMAP Service** | Disabled | `warn` | IMAP is disabled |
| **POP3 Service** | `service.pop3.active` = `1` or `true` | `pass` | POP3 is running |
| **POP3 Service** | Disabled | `warn` | POP3 is disabled |
| **Database Type** | `database.type` = `mysql` | `pass` | MySQL is active |
| **Database Type** | `database.type` = `sqlite` | `warn` | SQLite in use; MySQL recommended |
| **Database Type** | Unknown/empty | `warn` | Type could not be determined |
| **Intrusion (5 count rules)** | Unknown user / relay denied / RSET / failed logins ≠ 5, spam score ≠ 9.00 | `warn` | Expected value; missing = `critical` |
| **Watchdog (per service)** | SMTP / POP3-IMAP / IM-VoIP / GroupWare disabled | `critical` | Feeds `monitoring` |
| **Directory Cache** | Schedule empty / not scheduled | `critical` | Feeds `database` |
| **TLS certificate** | < 90 days warn, < 30 days or expired fail | `warn` / `fail` | Feeds `tls` |
| **2FA** | Bypass enabled | `warn` | Feeds `access` |

### 3.6 License Fallback (Evaluation Licenses)
If `C_License_TrialExpire` is empty:
1. **ALWAYS** fallback to parsing `license.xml`
2. Try multiple XML tags in order:
   - `TrialExpire`, `TrialExpiration`, `Expire`, `ExpirationDate`, `LicenseExpiration`
   - `TrialDaysRemaining`, `DaysRemaining` (calculate expiration from days remaining)
3. **NEVER** assume missing value means 'perpetual'

### 3.7 Docker Config Paths
- **Container path:** `/opt/icewarp-data/config/` (mounted from host `/opt/icewarp/config`)
- **Bare metal:** `/opt/icewarp/`
- Collectors **MUST** check `/opt/icewarp-data/config/` first when running in Docker
- Example: `license.xml` at `/opt/icewarp-data/config/license.xml` in Docker

### 3.8 JSON Coercion Rules (lib/json.sh)
- **Empty string or literal `null`** → `null`
- **Numeric pattern** (`^-?(0|[1-9][0-9]{0,14})(\.[0-9]{1,6})?$` — no leading zeros) → unquoted number
- **Keys ending `version`, `.ip`, `.domain`, `.hostname`, `.host`** → always string
- **Boolean** (`true` or `false`) → unquoted boolean
- **Everything else** → escaped string
- Keys sorted alphabetically in output

### 3.11 health.v2.json and the check registry
- `build_json_v2` is read-only over `DATA[]`/`HEALTH[]`; `health.json` (v1) may gain `health.<id>.*` keys but must not lose or rename any.
- **One registry** (`HEALTH_REGISTRY_LINES` in `lib/health.sh`, `id|pillar|title|flags`) is the single source for pillar
  membership. Flags: `d` = detail only (not rolled up), `opt` = optional feature, `p` = the check is the pillar itself.
  Pillar roll-ups (`_pillar_rollup`), v2 `checks[]` and `rolled_up` all read it. A new check = one registry line +
  one `_health_set <id> <result> <msg> <expected> <actual> <display>` call. No hand-written pillar lists.
- Every check passes `expected`/`actual` where a threshold exists; `display` is the PDF "Value" column.
- **PDF renderers hold no thresholds.** `lib/pdf.sh` and `lib/management_report.sh` call
  `health_row_for_label "$LABEL" "$NOTE"` (map: `HEALTH_LABEL_MAP`) and render `HR_KIND/HR_VALUE/HR_NOTE`.
  To show a new checklist row from health, add the label to `HEALTH_LABEL_MAP`; never re-implement the rule in a renderer.
- Validate with `docs/schema/health.v2.schema.json` after any change to the envelope.

### 3.10 Dates and Secrets
- **Never pass an IceWarp date string to `date -d`.** Use `norm_date` / `_days_ago` from `lib/common.sh`
  (the only copy; do not redefine). `_days_ago` prints nothing for an unparseable date: callers must
  treat empty as unknown (`warn`), never as `0` or `999`.
- Date keys in `DATA[]` are ISO `YYYY-MM-DD`; keep the original string in a sibling `*_raw` key.
- **Never put a DSN password into `DATA[]`.** Wrap every DSN value in `redact_dsn` at collection time.
  `lib/json.sh` re-applies it to `*dsn*|*connection_string*` keys as a safety net.

### 3.9 Nine Executive Pillars (SUMMARY_KEYS)
The health summary roll-up uses exactly these 9 keys:
```bash
backup, mail_flow, tls, access, threat, resources, os_update, monitoring, database
```
- `health.summary.total_checks` — count of non-skip pillars
- `health.summary.failed` — fail/critical count
- `health.summary.warnings` — warn count
- `health.summary.overall` — `pass`/`warn`/`fail`

---

## 4. Agent Protocol (OMP ↔ OpenCode)

### Roles
- **OMP (Supervisor):** Task assignment, scope definition, approval gates, final verification
- **OpenCode (Worker):** Implementation, testing, documentation updates

### Workflow
1. **Task Receipt:** OMP provides clear scope with acceptance criteria
2. **Research Phase:** OpenCode reads relevant files, identifies affected code paths
3. **Implementation:** OpenCode makes changes following repository conventions
4. **Verification:** OpenCode runs smoke tests, validates outputs
5. **Documentation:** OpenCode updates CLAUDE.md, CHANGELOG.md, docs/ as needed
6. **Completion:** OpenCode reports evidence of success or blockers

### Communication Protocol
- Use `agents_bridge.md` patterns for multi-agent coordination (when applicable)
- Cross-file changes: update all callers, tests, docs in single commit
- Breaking changes (key renames): require explicit OMP approval

### Change Checklist (for OpenCode)
For **configurator key** additions:
1. Confirm key exists in `tool.help` and is writable (not `r/o`)
2. Add to `config/recommended.conf` as `key|value|description`
3. Run `./agent.sh --config` on lab server; verify no `key not found` lines

For **collector** changes:
1. Add/modify `collectors/<area>/<name>.sh` with `collector_run()`
2. Use `collector_set` and namespaced keys; timeout external calls
3. Run `maintenance/collector_tester.sh <name>` on lab server
4. Update `lib/health.sh` if item is evaluated
5. Update `docs/checklist-map.md` / `docs/checklist-coverage.md`
6. Run full agent; inspect `output/health.json` and both PDFs
7. Verify JSON validity and key name stability

For **health rule** changes:
1. Update `lib/health.sh` with new threshold/logic
2. **IMMEDIATELY** sync `lib/pdf.sh` and `lib/management_report.sh`
3. Update `config/recommended.conf` if threshold changed
4. Update this CLAUDE.md §3.5 Strict Threshold Rules
5. Run full agent; verify all three outputs

---

## 5. Code Graph (optional)

`graphify-out/` is gitignored. Regenerate with `graphify extract . --code-only`
if you want it; collectors are `source`d dynamically, so cross-file call edges
are not resolved and the graph is a symbol inventory, not a call graph.

---
## 6. Repository Structure

```
agent.sh            entry point (stateless)
bootstrap.sh        curl|bash TUI; installs and configures everything
package.sh          builds linux-agent.tar.gz
VERSION             agent + checklist version
config/             agent.conf, icewarp.conf, recommended.conf, checklist
lib/                common, health, json, json_v2, pdf, management_report,
                    transport, configurator
collectors/         81 collectors in 14 categories
tests/              ./tests/run.sh (see 5.4 - the ONLY dev directory allowed)
docs/               schema + checklist maps
output/, logs/      runtime artifacts, gitignored
```

---
## 7. Commands Reference

### Normal Operation
```bash
./agent.sh                                  # Full run: collect + evaluate + JSON + PDFs
./agent.sh --report                         # Above + console summary
./agent.sh --list                           # List all 81 collectors
./agent.sh --only=dns,backup                # Filter by path substring (comma-separated)
./agent.sh --technician="Name" --company="Company"
```

### Configurator
```bash
./agent.sh --config                         # Dry-run: show recommended vs. current
./agent.sh --config --apply                 # Apply changes via tool.sh set system
```

### Development/Diagnostics
```bash
bash -n bootstrap.sh agent.sh lib/*.sh              # Syntax check
./tests/run.sh                                      # The whole test suite
```

---

## 8. Health Evaluation Summary

### Result Vocabulary
- `pass` — Check passed
- `warn` — Warning (needs attention but not critical)
- `fail` — Failure (requires immediate action)
- `critical` — Critical failure (production-impacting)
- `skip` — Check skipped (missing prerequisites)
- `info` — Informational (explicitly allowed only for optional features)

### Key Thresholds (from lib/health.sh)

| Area | Threshold | Result |
|------|-----------|--------|
| **Memory** | Used > 90% | `critical` |
| **Memory** | Used > 40% | `warn` |
| **Disk** | Free MB < `monitor.disk.alert_below_mb` | `fail` |
| **CPU** | 1-min load > cores × threshold% | `warn` |
| **Password** | Policy inactive | `fail` |
| **Password** | Min length < 8 | `warn` |
| **Login Blocking** | Threshold > 10 | `warn` |
| **Backup** | Auto disabled | `critical` |
| **Backup** | DB (Accounts) disabled | `critical` |
| **Backup** | Last run ≥ 2 days | `warn` |
| **Backup** | Last run ≥ 7 days | `critical` |
| **Watchdog** | Master/service disabled | `critical` |
| **OS Update** | > 30 days | `critical` |
| **OS Update** | 8–30 days | `warn` |
| **Directory Cache** | Schedule missing | `critical` |

---

## 9. Configuration Files

### config/agent.conf
```
AGENT_VERSION=0.8.1
CHECKLIST_VERSION=1.14
MONITOR_URL=<webhook_url>
SEND_DATA=0|1
OUTPUT_JSON=output/health.json
OUTPUT_JSON_V2=output/health.v2.json
TOOL_TIMEOUT=5
STARTTLS_TIMEOUT=15
COMPANY_NAME=
```

### config/icewarp.conf
```
IW_ROOT=/opt/icewarp
IW_TOOL=${IW_ROOT}/tool.sh
IW_CONFIG_DIR=${IW_ROOT}/config
IW_SSL_CERT=
IW_DNS_RESOLVER=
MAIL_HOSTNAME=
MAIL_PUBLIC_IP=
```

### config/recommended.conf
```
# Format: key|value|description
# Used ONLY by configurator (--config), NOT sourced by agent.sh
Security.IntrusionPrevention.BlockConnectionsPerMinute|50|Block IP after 50 connections in 1 minute
Security.IntrusionPrevention.BlockDuration|360|Block IP for 360 minutes (6 hours)
Monitor.AlertEmail|admin@example.com|Alert email for notifications
```

---

## 10. Known Issues / Documentation Drift

- **README.md** says "12 categories" — actual: **14 collector directories**, **81 collector scripts**
- **README thresholds** for disk (80/95) and CPU (15-min load, 50/95) are stale — see §3.5 above
- **docs/checklist-map.md** and **docs/checklist-coverage.md** may reference removed collectors — code is source of truth
- **LICENSE** file not present in repository

---

## 11. Change Ledger

For every intentional change, update:
1. `docs/update-log.md` — detailed change description
2. `CHANGELOG.md` — user-facing summary
3. This `CLAUDE.md` — if rules, thresholds, or architecture changed
4. Affected guides (`README.md`, checklist docs)

After committing, replace the `pending` commit hash in the activity log.

---

**Last Updated:** 2026-11-22  
**Agent Version:** 0.8.1  
**Checklist Version:** 1.14
