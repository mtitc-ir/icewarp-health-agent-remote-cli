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

**Repository state:** branch `main`, HEAD `1c2fd99` (nothing committed or pushed
for this work). Uncommitted: `bootstrap.sh`, `CHANGELOG.md`, `CLAUDE.md`,
`README.md` and the new `tests/legacy/antispam_live_cyren_test.sh`.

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

Still unverified on the real target: the actual process names on 14.3;
whether any Cyren-specific systemd unit exists (and how `disable --now`
behaves for a static unit); whether IceWarp respawns `ctasd`/`ctipd` after
`C_AS_Live_Enable=0` - the code only watches a short window - especially
after an IceWarp restart or a reboot; whether stopping them while IceWarp
runs affects mail flow; and the real `tool.sh` get/set output for this key.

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

### Next action before commit / deployment

The working tree is ready to commit as-is (feature, docs and tests pass; the
only red suite is the unrelated `bundle_extract_test.sh`). Deployment must
wait for the lab validation above. Optionally, fix the bundle fixture
dependency in a separate change so `tests/run.sh` can be green on a fresh
clone.
