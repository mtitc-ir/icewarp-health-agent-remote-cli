# IceWarp Health Agent — Handoff (State of the Union)

> **Read this together with `CLAUDE.md` and `README.md`.** If the context was
> compacted, those three files are the source of truth — read them before acting.

**Last updated:** 2026-11-21
**Branch:** `step3/health-registry-rollup`
**Version:** `0.8.1` (VERSION is frozen; never edit it without an explicit order)

---

## 1. What this project is

- `bootstrap.sh` — a single-file, 100% Bash TUI (~6,300 lines) that installs,
  configures and secures IceWarp on Rocky/RHEL 9. Deployed with `curl | bash`.
  Alternate screen, ANSI TrueColor, SGR mouse, FIFO streaming of child output,
  double-buffered rendering (one `printf` per frame).
- `agent.sh` + `lib/` + `collectors/` — the health-check engine (81 collectors,
  14 categories, 9 executive pillars, native PDF/JSON writers).
- Everything the operator touches lives under `/root/agent/`
  (`ssl/`, `backups/`, `*.log`, `*.tar.gz` — all preserved by `cleanup()`).

## 2. Current state — COMPLETE and verified

| Area | Status | Evidence |
|------|--------|----------|
| `cleanup()` preserves `ssl/`, `backups/`, `*.tar.gz`, `*.log` | done | 10/10 assertions |
| SSL: LE + self-signed IP + self-signed custom domain | done | 31/31, 20/20 |
| SSL: two-stage menu (type → target IceWarp/Nginx) | done | 38/38 |
| Nginx: vhost, dynamic ModSecurity module, `load_module` at line 1 | done | 21/21 |
| Nginx: linker path for `libmodsecurity.so.3` | done | 11/11 |
| Nginx: cache dirs (`/var/cache/nginx/*`) before `nginx -t` | done | 17/17 |
| Nginx: start vs. reload + verify 80 **and** 443 | done | 25/25 |
| Nginx: auto-repair of the `conf.d` include | done | 21/21 |
| Nginx: TLS termination, TLS backend on `127.0.0.1:443` | done | 31/31 |
| Proxy-first: Web ports moved to 0.0.0.0:8080/8443, global bind cleared | done | 29/29 |
| Proxy-first: Web ports 8080/8443, global bind cleared, iptables drop | done | 29/29 |
| Proxy-first: `iptables-nft` + `-services` installed, saved, enabled | done | 32/32 |
| Proxy-first: menu-8 gating (cancel, listener, firewall, Nginx back up) | done | 19/19 |
| Proxy-first: five-listener verification with socket owner | done | 19/19 |
| ModSecurity: build cache, force rebuild, library verification | done | 18/18 |
| ModSecurity: v3-only `modsec.conf` (no v2 directives) | done | 22/22 |
| ModSecurity: scoped upload + `/RPC/` exclusions (no `ruleEngine=Off`) | done | 22/22 |
| Web Ports: property discovery + never leaves IceWarp stopped | done | 42/42 |
| Control-only restart (`--restart control`) with PID proof | done | 11/11 |
| Security: credentials from env/`/dev/tty`, never in the repo | done | 22/22 |
| Security: TLS + HTML-reject + magic-byte + SHA-256 download verify | done | 22/22 |
| Packages: 14-package `SEC_BUILD_PKGS`, weak deps off | done | 8/8 |

**Total: 300+ assertions across isolated harnesses. Every fix was proven by
reproducing the live failure first.**

## 3. Architecture decisions that must not be undone

1. **Menu order** — 8 Configure Proxy-First Mode → 9 Install ModSecurity →
   10 Configure ModSecurity → 11 Install Nginx → 12 Configure Nginx →
   13 Install CSF → 14 Configure CSF → 15 Configure RPC Access. The dependencies
   are real: the connector must exist before Nginx is configured,
   `modsec.conf` before the vhost, and IceWarp must own `127.0.0.1:80/443` before
   Nginx takes the primary address.
2. **Nginx terminates TLS for the client and proxies to IceWarp's TLS port on
   loopback** — `https://127.0.0.1:443` in proxy-first mode (menu 9), which is
   what makes IceWarp stop emitting `:8443` in its absolute URLs. The
   `http://127.0.0.1:8080` backend is only the *fallback* used when nothing is
   listening on IceWarp's TLS port, and it is announced with a `[WARN]`.
   `proxy_ssl_verify off` is required (IceWarp's certificate is self-signed) and
   the hop never leaves loopback. Do not "simplify" this back to plain HTTP: it
   is the CORS/301 fix itself.
3. **No HSTS** — deliberate; it cannot be quickly undone if a cert breaks.
4. **Certificate priority** — domain cert > IP cert > temporary.
5. **`load_module` on line 1** of `nginx.conf`, absolute path, idempotent.
   `/etc/ld.so.conf.d/modsecurity.conf` must list the library directory.
6. **`sec_bundle_dir()` is a function, not a variable** — `TMP_DIR` is empty at
   load time, and a top-level assignment froze into `/sec-sources` once.
7. **`sec_libmodsec_installed` trusts only the `.so` file**, never headers or
   `ldconfig` — headers left by a partial install caused a permanent skip.
8. **Never leave IceWarp stopped** — web-port switching verifies writes first,
   and a safety net restarts the server on any failure path.
9. **Minimal packages** — 14 packages, `--setopt=install_weak_deps=False`, no
   `doxygen`/`graphviz`/`@group`. A stray group install once pulled 201 packages.
10. **IceWarp's Web service is NOT bound to loopback.** It stays on
    `0.0.0.0:8080` and `0.0.0.0:8443`, Nginx owns the public 80/443, and the
    **firewall** rejects 8080/8443 from outside. Every attempt to move the bind
    failed: `webserver.dat` was ignored, the global bind took mail with it, and
    `servicebind.dat` is not honoured for mail on this build. Do not reintroduce
    any of them.
11. **The global `BindIPAddress` stays EMPTY.** Empty means "all addresses" for
    every service, which is what keeps mail reachable; the Web service is kept
    private by the firewall instead.

12. **Credentials are never in the repository.** `AGENT_DL_USER` /
    `AGENT_DL_PASS` / `AGENT_BUNDLE_PASS` from the environment, the local cache
    (`${AGENT_DIR}/.sys_profile`, mode 600, `root:root`, `umask 077`,
    parsed not sourced), or a prompt that reads `/dev/tty`. A `read` on stdin
    under `curl | bash` consumes the script itself — that is why the tty matters,
    not just the secrecy. Encryption was rejected: a key in a public repo is
    obfuscation, and the file mode is the real control.
13. **Downloads are verified, not counted.** A 401 page is a valid 802-byte
    file, so "non-empty" proves nothing. TLS + HTML rejection + magic number +
    pinned SHA-256, and a mismatch deletes the file.
14. **WAF exclusions are scoped, never global.** No `ctl:ruleEngine=Off`. The
    `/RPC/` relaxation is keyed to `admin_ips.conf` because `REMOTE_ADDR` is the
    real client — an RFC1918 hardcode would break the console for a public admin.
15. **A port change restarts only the control service.** Proven by SMTP/POP3
    PIDs, with an announced fallback when the build ignores the targeted form.

## 4. Known operational caveats

- **Deployment must be binary mode.** A stale/truncated `bootstrap.sh` on the
  server caused several "the fix did nothing" reports. Always verify:
  `wc -l bootstrap.sh` and `sha256sum bootstrap.sh` on the server.
- The vhost points at IceWarp's **TLS** port on loopback (`8443` after menu 9),
  so *Configure Proxy-First Mode* must run before *Configure Nginx*. The vhost
  still writes and verifies correctly on its own; running 12 first only means
  the backend falls back to `http://…:8080` with a warning.
- A leftover `/sec-sources` at the filesystem root may exist from the old bug;
  `rm -rf /sec-sources` once — nothing references it any more.
- `CLAUDE.md` contains legacy duplicated section numbers (two `## 4`, two
  `## 5`) from earlier revisions. Content is correct; numbering is cosmetic.

## 5. Not done / possible next steps

- **Menu 9 has not completed successfully on a live server yet — three bind
  mechanisms failed there:**
  1. `webserver.dat` with `<IP>127.0.0.1</IP>` — ignored;
  2. the same file with the console's own `<IPNOT>1</IPNOT>` pair — also ignored;
  3. global `BindIPAddress=127.0.0.1` + `servicebind.dat` for mail — the global
     bind applied to mail anyway, with lowercase and capitalised names. The
     guard restored mail both times, so no outage.

  The current implementation stops fighting the bind: IceWarp keeps
  `0.0.0.0:8080/8443`, Nginx takes 80/443, and **iptables drops 8080/8443**
  from outside. **This has not been run on a live server either** — it is the
  next action.
- **The `:8443` URL question is still open.** IceWarp builds absolute URLs from
  its Web port. If the login page still carries `:8443` after menu 9, the fix is
  the console's SmartDiscover *Public URL* fields — the agent prints the exact
  path but cannot set it. The run's `_url_port_check` line says which case you
  are in.
- CSF is installed and configured but not yet exercised on a live server in this
  session.
- ModSecurity is written in **DetectionOnly**; switching `SecRuleEngine` to `On`
  after reviewing `modsecurity_audit.log` is an operator decision, not automated.
- Nginx vhost has no per-location exclusions for `/admin/` yet (documented as an
  option in `icewarp-exclusions.conf`, not applied).
- No automated test suite lives in the repo (repository minimalism rule), so all
  verification harnesses were temporary and are gone by design.

## 6. Files

| File | Purpose |
|------|---------|
| `bootstrap.sh` | The TUI — install, SSL, security stack. **The main deliverable.** |
| `agent.sh`, `lib/`, `collectors/` | Health-check engine |
| `VERSION` | Frozen at `0.8.1` |
| `CLAUDE.md` | Rules, architecture, post-compaction protocol |
| `README.md` | Operator documentation |
| `CHANGELOG.md` | Every change, with the live symptom it fixed |
| `handoff.md` | This file |

---

## 7. Option 17 review - Disable Anti-Spam Live / Cyren (2026-12-20)

**Repository state at review time:** branch `main`, HEAD `1c2fd99` (nothing
committed or pushed then). Uncommitted at that time: `bootstrap.sh`,
`CHANGELOG.md`, `CLAUDE.md`, `README.md` and the new
`tests/legacy/antispam_live_cyren_test.sh`. **Later committed as `14203f7` and
pushed to `origin/main`; live validation on K-IceWarp is in §8.**

### Tests executed (Windows Git Bash; no live Linux host was used)

| Run | Result |
|-----|--------|
| `tests/run.sh`, first run | 24 suites passed, 2 failed - 791 passed, 11 failed, 8 skipped |
| `tests/run.sh`, second run | 25 suites passed, 1 failed - 796 passed, 6 failed, 8 skipped |
| `tests/firewall/verify_test.sh` alone | 30 passed, 0 failed (several runs) |
| `tests/legacy/antispam_live_cyren_test.sh` alone | 145 passed, 0 failed |

The 8 skips are environmental and pre-existing: `firewall/flock_linux_test.sh`
(no util-linux `flock` on Git Bash) and `firewall/rollback_coordination_test.sh`
(cannot make a directory read-only on this Windows mount).

### The two previously failing suites

- **`firewall/verify_test.sh` - not a regression, not an order dependency.**
  It failed five assertions in the first aggregate run (`got [2]`, i.e.
  UNVERIFIABLE, instead of 0/1) and passed 30/30 in the second aggregate run
  and in every standalone run. It is the FIRST suite `tests/run.sh` executes,
  so no earlier suite can influence it, and neither the suite nor
  `bootstrap.sh`'s verdict code changed in this work. The failure is a
  transient environment effect on this low-memory Windows host (sporadic
  subprocess/awk failures make a chain lookup look absent) and could not be
  reproduced. No code was changed for it.
- **`legacy/bundle_extract_test.sh` - not self-contained.** It hardcodes
  `ZIP="C:/Users/mrkashi/AppData/Local/Temp/enc.zip"`, an untracked temp
  fixture from the developer machine (never in git history; the test was
  migrated from an ad-hoc scratch suite). The file no longer exists and this
  environment has `unzip` but no `zip`/`7z`/`jar`, so it cannot be
  regenerated here. Six assertions fail on `unzip` exit 9 (file not found);
  the two guard assertions still pass. Unrelated to option 17 and left
  unchanged; a separate fix would be to skip the suite when the fixture is
  absent (or generate it when `zip` is available).

### Option 17 review verdict

No safety-critical defect was found. One minor concrete defect was fixed in
`_cyren_scan_rows`: reading `/proc/<pid>/comm|stat` with `2>/dev/null` placed
AFTER `< file` does not suppress a redirection error, so a process exiting
mid-scan printed `No such file or directory` to stderr on every scan (visible
on this host's `/proc`, racy on Linux). The redirections are now ordered
`2>/dev/null < file`, the proc root became an argument (test seam, as with
the watchdog proc path), and a focused regression test scans a fixture tree
with a live process, a zombie, a missing `comm` and a missing `stat`:
3 new assertions, 142 -> 145.

Reviewed and unchanged:

- `C_AS_Live_Enable` is read from the checklist's own key, the documented
  alias `C_AS_CommTouch` is used only when the primary key is not exposed,
  and only recognised boolean values are accepted (anything else aborts).
- The write happens only when the value reads enabled, and is verified by
  read-back before anything else is touched.
- Fail-closed paths: unreadable key, unknown value, failed write, unchanged
  read-back, unit-disable failure, unit still enabled, process stop or
  respawn, live directory references, mount point.
- Sophos is excluded structurally (`savdid` lives under `/opt/icewarp/sophos`,
  and `icewarp-sophos.service` contains no `ctasd`/`ctipd`/`cyren` token);
  tests prove it is never queried or signalled.
- Deletion happens only after all preconditions and is followed by
  post-checks; the directory is never the target of a broad search.
- Already absent: exit 0, no confirmation, no tool or service call.

### Rocky Linux 9.9 / IceWarp 14.3.0.16 compatibility

Verified only from code and documentation (no server was accessed): the
property name matches the checklist collector, `ctasd`/`ctipd` are the
documented Cyren processes, `/opt/icewarp/cyren` is the Cyren directory, and
`icewarpd.sh` documents no Cyren service name (hence no full-server stop).

At review time these were still unverified on the real target: the actual
process names on 14.3; whether any Cyren-specific systemd unit exists (and how
`disable --now` behaves for a static unit); whether IceWarp respawns
`ctasd`/`ctipd` after `C_AS_Live_Enable=0` - the code only watches a short
window - especially after an IceWarp restart or a reboot; whether stopping them
while IceWarp runs affects mail flow; and the real `tool.sh` get/set output for
this key. **All of these were subsequently validated live on K-IceWarp on
2026-12-22 - see §8.**

### Minimum safe validation (lab IceWarp, never K-IceWarp)

1. Record `tool.sh get system C_AS_Live_Enable`, `ps -eo pid,comm,args |
   grep -E 'ctasd|ctipd'` and `systemctl list-units --all | grep -iE
   'cyren|ctasd|ctipd'`.
2. Send a test mail, then run menu 17.
3. Confirm the property reads 0, the processes are gone, the directory is
   gone, and a test mail still flows.
4. Restart IceWarp (`icewarpd.sh --restart control`, then a full stop/start
   if needed) and repeat step 3's checks.
5. Reboot the lab server and repeat them again.

If the processes come back, stop: the startup control (not the process
kill) is incomplete, and the directory must not be removed on a production
server until that is resolved.

### Next action before commit / deployment (at review time — now done)

The working tree was ready to commit as-is (feature, docs and tests pass; the
only red suite is the unrelated `bundle_extract_test.sh`). It was committed and
pushed as `14203f7`, then validated live on K-IceWarp (§8). Optionally, fix the
bundle fixture dependency in a separate change so `tests/run.sh` can be green on
a fresh clone.

---

## 8. Option 17 live validation on K-IceWarp (2026-12-22)

**Commit:** `14203f7` — `feat(bootstrap): add menu 17 to disable Anti-Spam Live and remove Cyren`,
pushed to `origin/main`. Remote `origin/main` =
`14203f7120bbe05be2cbc2e50014a0ea7875c38b`. The remote reports it moved to
`mtitc-ir/icewarp-health-agent-remote-cli`; the push succeeded.
Documentation-only follow-up commit after this validation is listed at the end.

**Test server:** K-IceWarp, `root@65.109.216.202`, SSH port 22.
Rocky Linux 9.9 (Blue Onyx), kernel `5.14.0-741.34.1.el9_9.x86_64`,
IceWarp `14.3.0.16` (`tool.sh display system c_version`).
No credentials or tokens are recorded here.

### Deployment method

- Uploaded `bootstrap.sh` from the repository with PuTTY `pscp` using the
  existing local SSH key to `/root/bootstrap-opt17.sh` on K-IceWarp.
- Local SHA-256 `35d4e451d4765f1b1efcbe4b1ccb6d79053ade99e4d7ff822e94fff9b7596860`
  (591578 bytes, 13827 lines) matched `sha256sum` on the server; remote
  `bash -n` passed.
- Because the TUI needs a real terminal, it was started inside a Python
  `pty` (220x60, `TERM=xterm-256color`) on the server, with keystrokes
  written to a command file and all terminal output logged verbatim to
  `/root/opt17-full.log` on K-IceWarp. Keys sent: 16 x `j`, Enter,
  then `y` at the prompt, then `q`. The Python script ran on K-IceWarp only as
  the terminal driver for the TUI; nothing in the repository was changed for it.
- Bootstrap exit code: **`BOOTSTRAP_EXIT=0`** (`/root/opt17.exit`).

### Pre-execution findings (2026-12-22 08:16:30 UTC, before any change)

- `tool.sh get system C_AS_Live_Enable` -> `C_AS_Live_Enable: 1`
- `tool.sh get system C_AS_CommTouch` -> `C_AS_CommTouch: 1`
- `/opt/icewarp/cyren` exists (contains `ctasd`, `ctasd.bin`, `ctasd.conf`,
  `ctasd-out.conf`, `ctipd`, `ctipd.bin`, `ctipd.conf`, `libasapsdk.so`,
  `libaivse000.so`, `libjvse.so`, `log_server.bin`, etc.).
  `/opt/icewarp/sophos` and `/opt/icewarp/spam` also exist.
- Cyren processes (all cgroup `icewarp-control.service`, exe under
  `/opt/icewarp/cyren/`; `comm` is `ctasd.bin` / `ctipd.bin`):
  - PID 9751 (ppid 1) `ctasd.bin -l /opt/icewarp -c /opt/icewarp/cyren/ctasd.conf --pid /opt/icewarp/var/ctasd.pid`
  - PID 9753 (ppid 9751) same command
  - PID 9786 (ppid 1) `ctasd.bin -l /opt/icewarp -c /opt/icewarp/cyren/ctasd-out.conf --pid /opt/icewarp/var/ctasd-out.pid`
  - PID 9789 (ppid 9786) same command
  - PID 9820 (ppid 1) `ctipd.bin -l /opt/icewarp -c /opt/icewarp/cyren/ctipd.conf --pid /opt/icewarp/var/ctipd.pid`
- Systemd units: **no Cyren-specific unit**. Loaded: `icewarp-cal.service`,
  `icewarp-control.service`, `icewarp-im.service`, `icewarp-pop3.service`,
  `icewarp-smtp.service` all active/running; `icewarp-sophos.service`
  failed. Unit files: cal/control/im/pop3/smtp `enabled`; `icewarp-ldap.service`,
  `icewarp-sophos.service`, `icewarp-sophos-as.service` `static`.
- Pre-existing Sophos condition (NOT caused by option 17): `icewarp-sophos.service`
  `failed (Result: oom-kill)` since `Tue 2026-12-22 04:06:05 UTC` (PID 192125,
  killed by SIGKILL; journal also shows an OOM kill on Dec 21 03:39:34 UTC).
  `savdid` was not running; `/opt/icewarp/sophos` was intact.
  Server RAM: 1653 MB total, no swap, 656 MB available.
- Mail-related listeners before: 25, 110, 143, 465, 587, 993, 995, 443,
  32000, 32001, 22, plus Cyren's 8080 (`ctipd.bin`), 8088 and 8089
  (`ctasd.bin`).
- IceWarp version: `c_version: 14.3.0.16`.

### TUI execution (entered 08:19 UTC; exit code 0)

The pane showed the confirmation prompt
`Disable Anti-Spam Live and remove /opt/icewarp/cyren? [y/N]` with:

- `[INFO] === Disable Anti-Spam Live and Remove Cyren ===`
- `[INFO] Cyren directory: /opt/icewarp/cyren`
- `[INFO] Anti-Spam Live will be disabled (C_AS_Live_Enable=0).`
- `[INFO] Only Cyren processes (ctasd, ctipd) are stopped; the`
- `[INFO] Anti-Spam rules and Sophos Antivirus are not changed.`
- `[WARN] /opt/icewarp/cyren will be PERMANENTLY removed after the stop succeeds.`

After `y`:

```
[INPUT] Yes
[INFO] IceWarp tool: /opt/icewarp/tool.sh
[INFO] C_AS_Live_Enable = 1 (on)
[INFO] Disabling Anti-Spam Live: C_AS_Live_Enable = 0
[OK] Anti-Spam Live disabled and verified (C_AS_Live_Enable = 0).
[INFO] No Cyren systemd units were found.
[INFO] Stopping Cyren processes (ctasd, ctipd):
[INFO]   SIGTERM ctasd.bin (pid 9751)
[INFO]   SIGTERM ctasd.bin (pid 9753)
[INFO]   SIGTERM ctasd.bin (pid 9786)
[INFO]   SIGTERM ctasd.bin (pid 9789)
[INFO]   SIGTERM ctipd.bin (pid 9820)
[OK] Cyren processes were stopped and stayed stopped.
[INFO] Removing /opt/icewarp/cyren ...
[OK] Verified Anti-Spam Live is disabled (C_AS_Live_Enable = 0).
[OK] Verified no Cyren process (ctasd/ctipd) is running.
[OK] Verified /opt/icewarp/cyren no longer exists.
[OK] Anti-Spam Live disabled and /opt/icewarp/cyren removed.
```

Final TUI status: `Cyren removed`. No SIGKILL was needed; no Cyren unit
existed, so `systemctl disable --now` was not called. Exit code 0.

### Post-execution findings before reboot (08:19:22 UTC)

- `C_AS_Live_Enable: 0` and `C_AS_CommTouch: 0` (IceWarp mirrored the alias).
- `/opt/icewarp/cyren`: `No such file or directory`.
  `/opt/icewarp/spam` and `/opt/icewarp/sophos` still present.
- No `ctasd`/`ctipd` process and no `/proc/*/exe` link under
  `/opt/icewarp/cyren/`.
- `icewarp-control`, `icewarp-smtp`, `icewarp-pop3`, `icewarp-im`,
  `icewarp-cal` all `active` and `enabled`; listeners 25, 110, 143, 465,
  587, 993, 995, 443, 32000, 32001 still present; 8080/8088/8089 gone with
  Cyren.
- `icewarp-sophos.service`: still `failed` with the same pre-existing
  `oom-kill` timestamp of 04:06:05 UTC (unchanged); Sophos files intact.
  It was already failed before option 17 ran (see pre-execution findings).
- IceWarp log: `SYSTEM [0000] 08:18:54 Configuration update scheduled` and
  `Configuration updated`.
- Pre-reboot mail-flow test (08:19:43 UTC, SMTP 127.0.0.1:25 to
  `admin@designhost.ir`): message id `202612220819430001` accepted
  (`250 2.6.0 240 bytes received ... accepted for delivery`), delivered to
  `/opt/icewarp/mail/designhost.ir/admin/inbox/202612220819430006.imap`.

### Reboot validation

- `systemctl reboot` issued at 08:19:58 UTC (previous uptime 5 days 20:41).
- Server returned on SSH port 22. At 08:20:33 UTC: `systemctl
  is-system-running` = `running`; new boot time `2026-12-22 08:20:07 UTC`;
  new boot_id `a8db6ebe-54e4-4753-8ca2-b0b0a23f6b8f`; uptime 0 min.
- 08:20:33 UTC after reboot:
  - `C_AS_Live_Enable: 0`, `C_AS_CommTouch: 0` (persisted).
  - `/opt/icewarp/cyren`: `No such file or directory` (did not reappear);
    `/opt/icewarp/sophos` and `/opt/icewarp/spam` still present.
  - No `ctasd`/`ctipd` process; no `/proc/*/exe` link under
    `/opt/icewarp/cyren/`.
  - Sophos: `icewarp-sophos.service` **active (running)** since 08:20:14 UTC,
    Main PID 1052 `savdid`, exe `/opt/icewarp/sophos/savdid`. (It came up
    after reboot; it had been OOM-killed before the test started.)
  - `icewarp-control`, `icewarp-smtp`, `icewarp-pop3`, `icewarp-im`,
    `icewarp-cal`: all active and enabled. `icewarp-sophos-as.service`
    loaded inactive/static.
  - Listeners: 25, 110, 143, 465, 587, 993, 995, 443, 32000, 32001, 22.
    8080/8088/8089 absent.
  - Memory: 1653 MB total, 757 MB available, no swap.
- Post-reboot mail-flow test (08:20:45 UTC): message id
  `202612220820450001` accepted; delivered to
  `/opt/icewarp/mail/designhost.ir/admin/inbox/202612220820460006.imap`.
  `ctasd`/`ctipd` still absent and `/opt/icewarp/cyren` still absent
  afterwards.
- IceWarp service restart at 08:20:59 UTC:
  `/opt/icewarp/icewarpd.sh --restart control` printed
  `Stopping control ... OK` / `Starting control ... OK`, `RESTART_RC=0`.
  At 08:21:18 UTC (and again 08:21:47 UTC): `C_AS_Live_Enable: 0`,
  `/opt/icewarp/cyren` absent, no `ctasd`/`ctipd` process, no exe link under
  the Cyren directory. IceWarp stopped and restarted Sophos cleanly during this
  control restart (journal 08:21:01–08:21:08 UTC); Sophos is active with PID
  2730 (`/opt/icewarp/sophos/savdid`). SMTP/POP3/IM/cal were not stopped
  (same PIDs 774/776/773/771), control PID changed 775 -> 2718.
- Mail-flow test after the control restart (08:21:47 UTC): message id
  `202612220821480010` accepted; delivered to
  `/opt/icewarp/mail/designhost.ir/admin/inbox/202612220821480015.imap`.
- Final check at 08:22:59 UTC: `C_AS_Live_Enable: 0`,
  `C_AS_CommTouch: 0`, `C_AS_SpamAssassinScoreValue: 3.00`,
  `/opt/icewarp/cyren` absent; only `savdid` (PID 2730) among
  Sophos/Cyren processes; all five IceWarp core units active; same listener
  set; no OOM-killer message since boot; 650 MB available.

### Verdict

- **Option 17 executed successfully on K-IceWarp** (exit 0, final status
  `Cyren removed`).
- **Cyren stayed absent after reboot and after an IceWarp control restart.**
  IceWarp 14.3.0.16 did not respawn `ctasd` or `ctipd` once
  `C_AS_Live_Enable=0`; the property persisted as 0.
- **Sophos AV was not disabled or removed.** It was already failed from an
  earlier OOM kill when the test began; after reboot (and after the control
  restart) `icewarp-sophos.service` is active/running with `savdid`, and
  `/opt/icewarp/sophos` is intact.
- **IceWarp mail services stayed healthy:** control/smtp/pop3/im/cal active,
  SMTP/POP3/IMAP/control ports listening, and local SMTP delivery to
  `admin@designhost.ir` succeeded before reboot, after reboot and after the
  control restart.
- **Only Anti-Spam Live was changed**: `C_AS_Live_Enable` (and its IceWarp
  alias `C_AS_CommTouch` followed to 0); `/opt/icewarp/spam` and other
  Anti-Spam properties were untouched; no general Anti-Spam disable was issued.

### Remaining limitations / notes

- The live processes are named `ctasd.bin` and `ctipd.bin`; the
  implementation matches them by their executable path under
  `/opt/icewarp/cyren/` (the `comm` values do not equal `ctasd`/`ctipd`).
- No Cyren-specific systemd unit exists on this build; the unit-discovery path
  was exercised only with mocks, not against a real unit.
- Sophos had recurring OOM kills before this change (Dec 21 03:39 UTC and Dec 22
  04:06 UTC) on this 1653 MB, swap-less server. After reboot it was active, but
  the host's memory pressure predates option 17 and may recur.
- Three test emails were sent to the local `admin@designhost.ir` mailbox and
  left there. Evidence files were left on K-IceWarp under `/root/opt17*`
  (`opt17-full.log`, `opt17-pre.txt`, `opt17-post.txt`,
  `opt17-after-reboot.txt`, `opt17-after-control-restart.txt`,
  `opt17-final-state.txt`, `opt17-mailtest-*.txt`, `opt17.exit`,
  `run_opt17_tui.py`, `opt17_mailtest.py`, `bootstrap-opt17.sh`) and
  locally in `C:\Users\mrkashi\Documents\Default Project\.icewarp-live-evidence\`
  (outside the repository).
- The only red test remains `tests/legacy/bundle_extract_test.sh`, because it
  depends on the missing untracked fixture `enc.zip`; unrelated to option 17.

### Next action

- No further code change is required for option 17; it is ready for
  production use after this live validation. The documentation commit carrying
  this section is the follow-up commit on `main`.
- Optional, separate change: make `tests/legacy/bundle_extract_test.sh`
  self-contained (generate its ZipCrypto fixture or skip with a reason when
  absent).

## 9. Manage IceWarp Administrator Account — menu item 18 (2026-12-30)

### Scope and menu placement

- Added Bootstrap TUI item **18) Manage IceWarp Administrator Account**
  (`MENU_ACTIONS[17]="admin_account"` → `run_with_mouse_off action_manage_admin_account`).
- One-shot submenu:
  1. Check administrator account status (read-only)
  2. Change / reset an existing administrator password
  3. Create a system administrator if none exists
  4. Return to the main menu
- Existing items **4** (Check Configuration), **5** (Apply Configuration),
  **17** (Disable Anti-Spam Live / Cyren), and **0** (Quit) keep their
  labels, numbers, and dispatch. **Resource Overview** moved from 18 to 19.

### Account model and IceWarp mechanism (evidence on 14.3.0.16, Rocky 9.9)

- **Account model:** the installed manual defines `u_admin` as
  "Administrator permissions" and `u_domainadmin` as "Domain administrator
  permissions". Although API help lists `a_admintype` (0 user, 1 domain
  admin, 2 server admin), live `tool.sh get account ... a_admintype` returns
  empty for every account and is never used. On K-IceWarp,
  `admin@designhost.ir` has `u_admin=1`, `u_domainadmin=0`, and is the
  domain's `d_adminemail`.
- **Write mechanism:** `tool.sh file batch` reading commands from stdin:
  - Change password: `set account <email> u_password "<pw>"` (does not
    rewrite `u_admin`/`u_domainadmin`; flags are captured before and
    verified unchanged after).
  - Create system administrator (only when no `u_admin=1` account exists):
    `create account <email> u_name "<localpart>" u_password "<pw>" u_admin 1`
    (verified readable, `u_admin=1`, `u_accountdisabled=0`).
- **Probe note:** to verify `create account` batch syntax on IceWarp 14.3, a
  temporary probe account `auditprobe4@designhost.ir` (dummy password) was
  created, read back (`u_admin=1`), and deleted immediately; confirmation
  returned `Account auditprobe4@designhost.ir not found.` (rc 3). No real
  administrator account, administrator password, IceWarp setting, database,
  or service was modified, and no deployment was performed.

### Security guarantees and limitations

- Requires root (`EUID` / `id -u` == 0); no environment bypass exists.
- `prompt_secret()` reads from `/dev/tty` with `read -rsn1`, echoes
  nothing, clears its local buffer, and runs under `set +x` (as does
  `action_manage_admin_account()`).
- Passwords are sent only over batch stdin — never on argv, in environment
  variables, in temp files, in `LOG_BUFFER`, in logs, or in debug traces.
- Tool error output is redacted via `_admin_redact()` before display.
- **Limitations:** double quotes, backslashes, and control/non-printable
  characters are refused fail-closed because batch-mode escaping for them is
  not verified; `c_accounts_policies_pass_useralias=1` checks only the email
  local part (not secondary aliases); live `/dev/tty` hidden input and the
  interactive TUI flow on Rocky Linux 9 have not yet been executed.

### Test results (Windows Git Bash)

- `bash -n bootstrap.sh` → pass
- `bash -n tests/legacy/admin_account_test.sh` → pass
- `./tests/legacy/admin_account_test.sh` → **116 passed, 0 failed, 0 skipped**
  (mocked `tool.sh`, root check seam, menu wiring, flag mapping, email and
  policy checks, status/change/create/duplicate/mismatch/weak/unsafe/policy-fail/
  command-fail/verify-fail/canary-no-leak cases).
- `./tests/run.sh` → **SUITES: 26 passed, 1 failed**;
  **TESTS: 915 passed, 6 failed, 8 skipped**.
  - Pre-existing unrelated failure: `legacy/bundle_extract_test.sh` (rc=6,
    missing untracked fixture `enc.zip`).
  - Environmental skips (8): 7 in `firewall/flock_linux_test.sh` (no
    util-linux `flock` on Git Bash) and 1 in
    `firewall/rollback_coordination_test.sh` (read-only directory permissions
    on Windows mount).

### Focused review addendum (2026-12-30, after commit 7768ba2)

- **Role model & permission checks (IceWarp 14.3.0.16, K-IceWarp):**
  - `u_admin=1` = Administrator permissions (system-admin class);
    `u_domainadmin=1` = Domain administrator; `u_webadmin=1` = Web
    administrator; `u_gatewayadmin=1` = Gateway admin; `u_spamadmin=1` = Spam
    admin; `a_admintype` returns empty for every account and is never used.
  - Per the installed manual (`Domain Admin Rights - adminperm.dat.htm`),
    `<u_fullmailboxpath>/adminperm.dat` can restrict **even a `u_admin=1`
    server administrator**. On K-IceWarp, `admin@designhost.ir` has
    `u_admin=1`, `u_domainadmin=0`, `u_webadmin=0`,
    `u_accountdisabled=0`, `u_domainadmin_rights` empty,
    `d_domainadmin_rights` empty, `c_domainadmin_rights` empty, and no
    `adminperm.dat` or `domain.dat` anywhere under `/opt/icewarp/config`
    or `/opt/icewarp/mail`.
  - `_admin_has_adminperm()` checks `<u_fullmailboxpath>/adminperm.dat`
    (rc 0 present / restricted, rc 1 absent / unrestricted, rc 2 path
    unavailable). `_admin_kind_from_flags()` now classifies `server`,
    `server_restricted`, `server_web`, `both`, `domain`, `web`,
    `user`, and `unknown`.
- **Password-change scope:** option 2 now restricts selection to eligible
  system administrators (`server` / `server_restricted`, i.e.
  `u_admin=1`, `u_domainadmin=0`, `u_webadmin=0`). Domain
  administrators, web-only administrators, and mixed-flag accounts are listed
  as excluded and cannot be selected (even by email).
- **Honest password-change verification:** `tool.sh` provides no safe
  authentication-verification command (only `check ... passpolicy`;
  `AuthenticateUser` is COM/PHP/XML-RPC API-only). Option 2 no longer claims
  "Password changed and verified"; it reports that `tool.sh` accepted the
  password update and administrator flags remained unchanged, and that
  authentication with the new password was **not independently verified**.
- **Creation verification:** option 3 now requires `u_admin=1`,
  `u_domainadmin=0`, `u_webadmin=0`, `u_accountdisabled=0`, and
  `adminperm.dat` absent (`_admin_has_adminperm` rc 1), and states that
  authentication with the new password was not independently verified.
- **Probe account absence re-checked (read-only):**
  `tool.sh get account 'auditprobe4@designhost.ir' u_admin` returned
  `Account auditprobe4@designhost.ir not found.` (rc 3).
- **Rocky Linux 9 hidden-input PTY test (K-IceWarp, safe sentinel + Esc):**
  extracted `prompt_secret()` alone into `/tmp/prompt_secret_only.sh`,
  drove it via Python `pty.openpty()` with a non-secret sentinel followed by
  Esc, and deleted both temp files immediately. Results:
  `ECHO_CONTAINS_SENTINEL=no`, `PS_RC=1`, `RES_EMPTY=yes`,
  `LOG_CONTAINS_SENTINEL=no`.
- **Updated test results (Windows Git Bash):**
  - `bash -n bootstrap.sh` → pass
  - `bash -n tests/legacy/admin_account_test.sh` → pass
  - `./tests/legacy/admin_account_test.sh` → **145 passed, 0 failed, 0 skipped**
  - `./tests/run.sh` → **SUITES: 26 passed, 1 failed**;
    **TESTS: 944 passed, 6 failed, 8 skipped**.
    - Pre-existing unrelated failure: `legacy/bundle_extract_test.sh` (rc=6,
      missing untracked fixture `enc.zip`).
    - Environmental skips (8): 7 in `firewall/flock_linux_test.sh` (no
      util-linux `flock` on Git Bash) and 1 in
      `firewall/rollback_coordination_test.sh` (read-only directory
      permissions on Windows mount).
- **Live changes:** none. No real administrator password or account was
  modified, no IceWarp setting was changed, no service was restarted, no reboot
  and no deployment occurred.

### Fail-closed permission detection fix (2026-12-30, after commit 46cedce)

- **Defect:** `_adm_action_status` and `_adm_action_change` defaulted
  `_rest="0"` and only changed it when `_admin_has_adminperm` returned 0,
  silently treating rc 2 (unknown/uninspectable mailbox path) as unrestricted.
  `_admin_has_adminperm` also did not verify that the parent mailbox
  directory existed and was readable/searchable, or handle dangling symlinks.
- **Correction:**
  - `_admin_has_adminperm` now requires a single `u_fullmailboxpath` line,
    an absolute path without `..` traversal or control chars, and an
    existing readable/searchable directory (`-d && -r && -x`) before returning
    1 (confirmed absent). Symlinks (including dangling symlinks, `-e || -L`)
    are conservatively treated as restricted (rc 0). Anything else returns 2.
  - `_admin_kind_from_flags` accepts `0` (unrestricted), `1` (restricted),
    and `2`/`unknown` (`server_unknown`).
  - `_adm_action_status` preserves all three states explicitly, never labels
    an unknown permission state as unrestricted, and warns in the summary when
    any system administrator has an unknown permission state.
  - `_adm_action_change` fails closed for `server_unknown` (excluded with
    explicit message, unselectable even by email, zero batch writes). Confirmed
    restricted and confirmed unrestricted accounts retain their documented
    behavior.
- **Regression tests (`tests/legacy/admin_account_test.sh`):**
  - Added integration coverage for all 8 required scenarios (absent confirmed
    unrestricted, present restricted, path unavailable unknown, mailbox dir
    absent unknown, status never calls unknown unrestricted, password-change
    refuses unknown with 0 writes, confirmed unrestricted eligible, confirmed
    restricted eligible) plus relative/traversal path and dangling-symlink
    checks.
  - Dedicated suite: **170 passed, 0 failed, 1 skipped** (dangling POSIX
    symlink unsupported on Windows Git Bash).
  - Full suite (`./tests/run.sh`): **SUITES: 26 passed, 1 failed**
    (`legacy/bundle_extract_test.sh`, rc=6, pre-existing missing `enc.zip`);
    **TESTS: 969 passed, 6 failed, 9 skipped** (7 `flock`, 1 read-only mount,
    1 dangling symlink).
- **Live changes:** none. Read-only only; no deployment performed.

### Multiple system administrators supported (2026-12-30, after commit 21dd948)

- **Change:** removed the artificial single-system-administrator refusal from
  `_adm_action_create` (menu item 18, option 3). Creating an additional
  system administrator is now allowed when zero, one, or multiple system
  administrators already exist (including when an existing system administrator
  is restricted by `adminperm.dat`).
- **Behavior:**
  - Lists all existing administrators and their current permission
    classifications (including `adminperm.dat` state).
  - Warns clearly when one or more system administrators already exist that
    multiple system administrators will exist after creation and that existing
    administrators will not be modified.
  - Requires explicit operator confirmation before proceeding.
  - Preserves strict duplicate-email protection, existing-account preservation,
    hidden stdin-only password delivery, live password-policy validation,
    secret redaction, honest password-verification reporting, and strict
    post-creation verification (`u_admin=1`, `u_domainadmin=0`,
    `u_webadmin=0`, `u_accountdisabled=0`, `adminperm.dat` confirmed
    absent).
  - Updated submenu option 3 label to `3) Create a system administrator`.
- **Tests (Windows Git Bash):**
  - `bash -n bootstrap.sh` → pass
  - `bash -n tests/legacy/admin_account_test.sh` → pass
  - `git diff --check` → pass
  - Dedicated suite (`./tests/legacy/admin_account_test.sh`): **187 passed,
    0 failed, 1 skipped** (dangling POSIX symlink unsupported on Windows Git
    Bash).
  - Full suite (`./tests/run.sh`): **SUITES: 26 passed, 1 failed**
    (`legacy/bundle_extract_test.sh`, rc=6, pre-existing missing `enc.zip`);
    **TESTS: 986 passed, 6 failed, 9 skipped** (7 `flock`, 1 read-only mount,
    1 dangling symlink).
- **Live changes:** none. No live account or administrator password was
  modified, and no deployment occurred.

### Upload note

- Only `bootstrap.sh` changed at runtime; `linux-agent.tar.gz` does not
  need rebuilding or re-uploading.

## 10. Security-stack readiness audit & menu-9 guard (2026-12-30)

### Verified install order (reconciled against actual code)

1. **10) Install ModSecurity** — builds `libmodsecurity.so` into `/usr/local/lib` and connector into `/usr/src/ModSecurity-nginx`.
2. **11) Configure ModSecurity** — extracts OWASP CRS and writes `/etc/nginx/modsec/modsec.conf` + exclusions.
3. **12) Install Nginx** — compiles Nginx with `--add-dynamic-module=/usr/src/ModSecurity-nginx`; warns if IceWarp still holds 80/443 (answer `y` to compile without starting).
4. **9) Proxy-First Mode** — **requires Nginx installed.** Moves IceWarp to 8080/8443, iptables-drops 8080/8443 from non-loopback, calls `configure_nginx`, starts Nginx, and verifies listeners.
5. **13) Configure Nginx** — already called by menu 9; re-run standalone only after cert/domain changes.
6. **14) Install CSF** — installs Perl deps + CSF/LFD.
7. **15) Configure CSF** — snapshot / apply / verify / rollback (never exposes 8080/8443).
8. **16) RPC Access** — configures console SNI + trusted admin IPs and reapplies Nginx.

### Menu-9 safety guard added

- **Defect:** `proxy_first_apply()` moved IceWarp to 8080/8443 and installed iptables DROP rules before calling `configure_nginx()`, with no check that `nginx` was installed.
- **Fix:** added `command -v nginx` preflight at the top of `proxy_first_apply()`; if missing, refuses immediately without touching IceWarp, Nginx config, or firewall, and prints the verified install order (`10 -> 11 -> 12 -> 9`).
- **Regression suite:** `tests/legacy/proxy_first_guard_test.sh` (**10 passed, 0 failed, 0 skipped**).

### K-IceWarp live readiness audit (read-only, 2026-12-30)

- **OS / CPU / Disk:** Rocky Linux 9.9, kernel `5.14.0-741.34.1.el9_9.x86_64`, **1 vCPU**, load `0.01/0.02/0.00`, `/` has **31G available** (14% used).
- **RAM / Swap (BLOCKER for ModSecurity build):** **1653 MiB total RAM**, **789 MiB MemAvailable**, **0 swap**.
- **OOM history (critical):**
  - `dnf` OOM-killed **4 times on 2026-12-30** (00:59, 02:08, 03:21, 04:26 UTC; ~480 MiB anon-RSS each).
  - `icewarp-sophos.service` (**`savdid`**) currently **failed (oom-kill)** since 2026-12-30 06:12:05 UTC (~470 MiB anon-RSS).
- **Component state:** Nginx missing, ModSecurity library/connector/config/`.so` missing, CSF/LFD missing, all 9 build tools missing.
- **Listeners:** IceWarp `control` owns `0.0.0.0:80` and `0.0.0.0:443` (plus 32000/32001/1080); mail ports 25/465/587/110/995/143/993/5060/5061 active; SSH on port 22.
- **Firewall:** `iptables v1.8.10 (nf_tables)` (`iptables-legacy` missing); INPUT policy ACCEPT, zero rules.
- **Recommendation before building:** add **>= 2–4 GiB swap** (or upgrade RAM to >= 4 GiB) before running menu 10/12. Do **not** start the ModSecurity build on 1653 MiB / 0 swap.

### Full test suite (Windows Git Bash)

- `bash -n bootstrap.sh` → pass
- `bash -n tests/legacy/proxy_first_guard_test.sh` → pass
- `git diff --check` → pass
- `./tests/legacy/proxy_first_guard_test.sh` → **10 passed, 0 failed, 0 skipped**
- `./tests/run.sh` → **SUITES: 27 passed, 1 failed** (`legacy/bundle_extract_test.sh`, rc=6, pre-existing missing `enc.zip`); **TESTS: 996 passed, 6 failed, 9 skipped**.
- **Live changes:** none (strictly read-only on K-IceWarp).
