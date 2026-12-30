# Changelog - IceWarp Health Agent

All notable changes to this project are documented here.
Format based on [Keep a Changelog](https://keepachangelog.com/).

## [Unreleased]

### Fixed

- **Menu 9 (`proxy_first_apply`) preflight guard for missing Nginx.**
  Previously, running menu 9 before Nginx was installed would move IceWarp
  to ports 8080/8443, close those ports with iptables, and only then fail in
  `configure_nginx`, leaving Webmail/WebAdmin offline. `proxy_first_apply`
  now checks `command -v nginx` before modifying anything and fails cleanly
  with the verified install order (`10 -> 11 -> 12 -> 9`). Added regression
  suite `tests/legacy/proxy_first_guard_test.sh` (10 assertions) and
  reconciled the install order in `CLAUDE.md`, `README.md`, and
  `handoff.md`.

### Changed

- **Allow multiple IceWarp system administrators (menu item 18, option 3).**
  Removed the artificial single-system-administrator restriction from
  `_adm_action_create`. Creating an additional system administrator is now
  allowed when zero, one, or multiple system administrators already exist
  (including when an existing system administrator is restricted by
  `adminperm.dat`). Existing administrators and their permission
  classifications are displayed first, the operator is warned that multiple
  system administrators will exist after creation, and explicit confirmation is
  required. Strict duplicate-email protection, existing-account preservation,
  hidden stdin-only password delivery, live policy validation, and strict
  post-creation verification (`u_admin=1`, `u_domainadmin=0`,
  `u_webadmin=0`, `u_accountdisabled=0`, `adminperm.dat` confirmed absent)
  are preserved. Updated submenu label to `3) Create a system administrator`
  and expanded `tests/legacy/admin_account_test.sh` to **187 passed, 0 failed,
  1 skipped**.

### Fixed

- **Fail-closed administrator permission detection (menu item 18).**
  Previously, `_adm_action_status` and `_adm_action_change` defaulted
  `_rest="0"` and only changed it when `_admin_has_adminperm` returned 0,
  which silently treated rc 2 (unknown/uninspectable mailbox path) as
  unrestricted. `_admin_has_adminperm` now validates that `u_fullmailboxpath`
  is a single, absolute, traversal-free path to an existing readable/searchable
  directory before returning 1 (confirmed absent), and treats symlinks
  (including dangling symlinks) conservatively as restricted (rc 0).
  `_admin_kind_from_flags` adds the distinct `server_unknown` state,
  `_adm_action_status` reports unknown explicitly without calling it
  unrestricted, and `_adm_action_change` fails closed by excluding
  `server_unknown` accounts with zero batch writes. Confirmed restricted and
  confirmed unrestricted administrators retain their documented behavior.
  Expanded `tests/legacy/admin_account_test.sh` to 170 passed, 0 failed,
  1 skipped (dangling symlink creation unsupported on Windows Git Bash).

### Added

- **Focused review fixes for menu item 18 (Manage IceWarp Administrator Account).**
  Added `u_webadmin` and `<u_fullmailboxpath>/adminperm.dat` checks so
  restricted system administrators are distinguished from unrestricted ones
  (`adminperm.dat` can restrict even `u_admin=1` per the IceWarp manual).
  Restricted option 2 (change/reset password) to eligible system administrators
  (`u_admin=1`, `u_domainadmin=0`, `u_webadmin=0`); domain and web
  administrators are listed as excluded and cannot be selected. Replaced the
  misleading "Password changed and verified" message with honest reporting:
  `tool.sh` accepted the update and flags remained unchanged, but login with
  the new password is not independently verified (`tool.sh` has no safe
  auth-check command). Tightened creation verification to require
  `u_admin=1`, `u_domainadmin=0`, `u_webadmin=0`, `u_accountdisabled=0`,
  and `adminperm.dat` absent. Expanded `tests/legacy/admin_account_test.sh`
  to 145 assertions and confirmed `prompt_secret()` on Rocky Linux 9 via a
  safe PTY sentinel+ESC test (no echo, cancelled rc 1, cleared buffer, not in
  `LOG_BUFFER`).

- **Manage IceWarp Administrator Account (Bootstrap menu item 18).** A
  root-only TUI submenu (check status / change or reset an existing
  administrator password / create a system administrator only if none exists /
  return to the main menu). The account model comes from the installed IceWarp
  manual and API help on 14.3.0.16: `u_admin=1` is Administrator permissions
  (system administrator), `u_domainadmin=1` is a domain administrator, and
  `a_admintype` returns empty on this build so it is never used as a decision.
  The write mechanism is the documented `tool create account ... u_name ...
  u_password ... u_admin 1` and `tool set account <email> u_password ...`
  through `tool.sh file batch` stdin; passwords never enter argv, the
  environment, a file, the pane, logs or the debug trace. Passwords with a
  double quote, backslash or control character are refused fail-closed. The
  password policy is read live (`c_accounts_policies_pass_enable`,
  `minlength`, `digits`, `nonalphanum`, `useralias`, `alpha`,
  `upperalpha`) and an unreadable/unrecognised policy aborts before any write;
  length, digit, letter, uppercase, required non-alphanumeric and
  username-in-password rules are enforced. Change/reset lists administrators and
  requires selection when multiple accounts exist, asks explicit confirmation,
  writes only `u_password`, and verifies the account's flags are unchanged.
  Creation refuses whenever any `u_admin=1` account or the same email already
  exists, confirms explicitly, creates with `u_admin 1`, and verifies
  `u_admin=1` and not disabled. No account is ever deleted, disabled, demoted
  or otherwise modified; another administrator is never touched. Menu item 18
  is inserted after item 17: item 17 (Anti-Spam Live / Cyren), items 4 and 5,
  and Quit (0) are unchanged; Resource Overview moves to 19. Tests:
  `tests/legacy/admin_account_test.sh` (116 assertions) covers menu wiring,
  flag classification, email validation, every policy rule, root refusal,
  status with one/multiple/no/disabled administrators, unreadable account DB,
  selection and confirmation, change success/decline/mismatch/weak/unsafe/
  unreadable policy, command failure, verification failure, creation success,
  refusal when an administrator exists, duplicate, invalid email, weak
  password, decline, command failure and verification failure, return-to-menu,
  missing tool.sh, and that the canary password never appears in argv or output.
  Mocks only on Git Bash; no live administrator password or administrator
  account was changed. Live `/dev/tty` hidden input and real `tool.sh`
  batch mode remain pending validation on Rocky Linux 9.

- **Disable Anti-Spam Live / Remove Cyren (Bootstrap menu item 17).** A
  confirmation-based TUI step that acts only when the Cyren directory
  (`<IW_ROOT>/cyren`; `/opt/icewarp/cyren` in production) exists. An absent
  directory is reported as already absent and the step exits 0. The step reads
  IceWarp's `C_AS_Live_Enable` property (the checklist source key, verified in
  tool.help) and falls back to its documented legacy alias `C_AS_CommTouch`
  only when the primary key is not exposed. Only recognised off/on values are
  accepted; the property is set to 0 only when it is enabled, and the write is
  verified by reading it back. The step then disables and stops any systemd
  units named specifically for Cyren (token matcher: `ctasd`, `ctipd` or
  `cyren` — never `icewarp.service`, `icewarpd.service` or
  `icewarp-sophos.service`), stops the actual `ctasd`/`ctipd` processes
  (SIGTERM, then SIGKILL if needed, plus a respawn check), and refuses deletion
  if any live process still references the directory or it is a mount point.
  Only after all of that succeeds is the directory removed, followed by
  post-operation checks of the property, units, processes and the directory.
  Safety boundaries: only Anti-Spam Live is disabled — other Anti-Spam rules
  and settings are untouched; Sophos Antivirus (`savdid`,
  `icewarp-sophos.service`) and `/opt/icewarp/spam` are never matched,
  stopped or removed. Any failure or unknown value stops the step with the
  directory intact; declining confirmation returns 2 and changes nothing.
  Tests: `tests/legacy/antispam_live_cyren_test.sh` (145 cases) covers
  absence, decline, non-directory targets, already-disabled, enabled with a
  verified write, tool write/read-back failure, unreadable or unknown
  property, the legacy alias, process-stop failure, unit-disable failure, a
  unit staying enabled, live directory dependencies, mount point, respawn,
  missing tool.sh, unsafe root, an idempotent second run, the real /proc
  scanner (a vanished process is skipped silently) and the Sophos/other
  unit exclusions. All external interactions are mocked on Git Bash; live
  `/proc`, `systemctl`, `kill` and real `tool.sh` behaviour remain
  pending validation on Rocky Linux 9.

### Fixed (release re-checks ownership in the mkdir fallback)

- **Release deleted a mkdir lock that had been re-created by another
  process.** `_fw_lock_release` trusted the in-process registry alone: that
  proves this process acquired the path ONCE, not that the directory there
  now is still the one it created. If the directory was removed and
  re-created by somebody else, the release deleted the FOREIGN lock, after
  which a third process could take it while the second still believed it
  held it. The registry entry is now only the first condition: the on-disk
  owner record must still name this process's token, exactly as the
  generated watchdog already required of its own lock. A mismatch forgets
  the stale hold and reports not-ours instead of success.
  Tests: `tests/firewall/lock_acquire_test.sh` [13] removes the directory,
  recreates it with a foreign record, and asserts the release refuses,
  preserves the directory and leaves the record untouched.
- **The ownership check and the delete were not atomic together.**
  `_fw_lock_release` read the owner record and then ran `rm -rf`, so a
  directory replaced in that window was still deleted. The release now
  renames the directory to a private name FIRST (rename(2) is atomic),
  verifies the owner there, and deletes only that private name; a directory
  that turns out to be somebody else's is renamed back, never deleted.
  Tests: the [race] case forces the interleaving by wrapping
  `_fw_lock_owner` (no sleeps) and fails against the previous
  implementation.
- **The generated watchdog had the same non-atomic release.** Its
  `lock_release` read `restore.lock`'s owner record and then ran `rm -rf`.
  It now uses the same rename-first sequence with an exclusively reserved
  private name, and `lock_owner` takes the path as an argument instead of
  always reading the shared lock. Tests: `tests/firewall/lock_acquire_test.sh`
  [w-race], [w-collide] and [w-foreign].
- **A rename-back could still replace a lock acquired meanwhile.** The
  availability check and the rename were separate steps, and rename(2)
  replaces an existing EMPTY directory, so a process that acquired the path
  in between lost its fresh lock. A foreign lock is no longer renamed back.
  The release also reads the record BEFORE moving anything and refuses in
  place when it does not name this process, so a foreign lock is normally
  not even displaced. A replacement during the rename itself is re-occupied
  with mkdir (atomic, no-replace) and its record is put back; only when the
  path is already held again is it parked under the private name and
  reported. This is best effort, not a guarantee: no POSIX path operation
  can compare and remove atomically. Tests: `[13]`, `[w-foreign]`, `[race]`,
  `[w-race]`, `[restore-race]` and `[w-restore-race]`.

### Fixed (a token on disk is not ownership)

- **Acquisition accepted a matching token as proof of ownership.** In both the
  flock and mkdir paths, `_fw_lock_acquire` read the owner record, compared its
  token and returned 2 - "already held by this execution" - WITHOUT the kernel
  or mkdir having granted anything. `_fw_watch_claim` treats 0 and 2 as "the
  slot is mine", so a stale line left by an earlier release, or a pid reused
  by another process, was enough to start a second configure attempt beside the
  one that really holds the lock. rc 2 is now emitted from exactly one place:
  the in-process registry, consulted before any file is opened. A refused
  flock and an existing mkdir DIRECTORY both fail closed with rc 1, whatever
  the record says.
- **Release deleted a lock directory on a matching token.** `_fw_lock_release`
  removed a mkdir lock whose owner record named its token even when it had no
  registry entry - i.e. when it had never acquired it. It now removes only what
  this process proved it took; anything else reports "not ours" and touches
  nothing. A regular-file flock target is still never unlinked.
- **The watchdog tracks its own ownership.** `LOCK_HELD` is set by a successful
  acquisition and cleared by the release; `lock_release` removes its directory
  only when `LOCK_HELD` is set AND the record still names its token, and rc 2
  ("already mine") also comes only from that in-process fact. `finish` only
  reports a release it could have performed.
- **`_fw_watch_claim` and `_fw_watch_arm` re-prove rc 2** against the registry
  before accepting the slot, so even a future disk-token shortcut cannot turn
  "a line in the file spells our name" into a claimed lock.
- Test fixtures that used a release to delete a directory they never acquired
  now tidy up themselves, and the watchdog suite acquires before releasing.

### Fixed (owner record validation and the proc-path seam)

- **The liveness seam was an ENVIRONMENT VARIABLE.** `FW_PROC_ROOT` was read as
  `"${FW_PROC_ROOT:-/proc}"` in both implementations, so anything that exported
  it could point PID classification at another tree: a missing tree turns every
  dead owner into "unknowable" (an operator is denied a recovery they are
  entitled to), and a populated tree can turn an unknown owner into "dead" (a
  removal nobody proved). The directory is now an optional ARGUMENT - the
  literal `/proc` at every production call site - which no environment can
  supply. Regression cases run BOTH implementations with `FW_PROC_ROOT`
  exported and must still classify a reaped pid as DEAD.
- **Only the COMPLETE owner record is trusted.** Both classifiers accepted any
  record with a token and a canonical pid, so `<token> <pid>` with no start
  time, an extra fourth field, or a non-numeric timestamp could still be
  reported as DEAD and receive a removal command. The record all four writers
  emit is exactly `<token> <pid> <epoch>`; every field is now validated (token
  shape, canonical pid above 1, canonical epoch at or above a fixed 2001 floor)
  and anything else is UNKNOWN. Main and watchdog apply identical rules.
- Test fixtures now write the canonical record, and the ownership suite covers
  twelve malformed shapes, every one of which must print no removal command.

### Fixed (recovery guidance requires PROVEN death)

- **A non-empty owner record was treated as proof of death.** The gap between
  "there is something in `active.lock/owner`" and "the process it names is
  gone" is where the unsafe removal command came from: a partial record
  (`partial-token`) or a non-numeric pid (`token not-a-pid 1700000000`) printed
  the fallback removal instruction even though neither names a process. The
  guidance now calls the same tri-state classifier the rest of the code uses,
  and prints a removal command ONLY for a DEAD owner - ALIVE (including
  SIGSTOPped) and UNKNOWN print none.
- **The generated watchdog had the same hole, and a worse one.** Its
  `lock_acquire` decided DEAD by testing `/proc/<pid>` directly, so a malformed
  record landed in the DEAD branch for the same reason a typo is absent from
  `/proc`. It now classifies through its own `pid_state` / `lock_owner_state`
  copies of the main rules, and its `lock_hint` gives the same three answers as
  the main implementation, word for word.
- **A pid that is not a plain positive decimal is UNKNOWN, not DEAD.** Pids 0
  and 1, a zero-padded pid, and a host without `/proc` are all undecidable; a
  pid is only DEAD when the kernel has reaped it.
- **Test cleanup no longer deletes a flock target.** `lock_pause_test.sh` now
  removes only a DIRECTORY lock (`[ -d ]`-guarded) and asserts with `-e`
  instead of `-d`, so the suite is correct on a host where `flock` is present.

### Fixed (operator guidance and ownership classification)

- **The lock failure message told operators to delete `active.lock`.** That is
  right for the mkdir fallback and wrong for a flock target: unlinking the file
  lets the next process lock a fresh inode while the current holder still holds
  the old one, so both believe they own it. Diagnostics are now primitive-aware
  - a regular file is named as the flock target and must never be deleted, while
  the fallback directory is only ever removed with a `[ -d ]`-guarded command,
  and only after its recorded pid is shown to be GONE. A suspended process
  still exists, so the guidance says a quiet ps is not proof.
- **Ownership is tri-state.** `_fw_lock_owner_state` reports ALIVE, DEAD or
  UNKNOWN, all failing closed. UNKNOWN covers an empty owner line (which exists
  for an instant between taking a flock and writing its metadata), a malformed
  or unreadable record, a missing lock, and a host without `/proc`. It is never
  reported as abandoned: an operator told "abandoned" deletes a lock that may
  be live.
- **The interactive rollback reports UNKNOWN as unknown.** It previously called
  every unverifiable owner "abandoned"; it now distinguishes a live holder
  (stand down, rc 3), a provably dead one, and an undeterminable one.
- Obsolete descriptions of the removed takeover guard and rename logic are
  corrected in the source comments, the generated watchdog, the tests and this
  changelog.

### Added

- `tests/firewall/lock_acquire_test.sh` - 59 cases: registry-backed
  re-entry; a matching token with a missing pid, a missing or malformed
  timestamp, an extra field, a foreign LIVE pid and a reaped pid, all of which
  must fail closed and leave the directory alone; a release with a matching
  disk token but no registered ownership; normal release; a refused flock with
  a matching token whose persistent FILE must stay byte-identical; a granted
  flock that must still succeed; the watchdog's own acquisition, release and
  the `_fw_watch_claim` path that must not accept an unproven rc 2.
- `tests/firewall/lock_ownership_test.sh` - 186 cases, run against BOTH the
  main implementation and the generated watchdog (their guidance must be
  identical after the line prefix is stripped). The guidance matrix covers a
  live owner, a SIGSTOPped owner, a reaped owner, an empty record, a missing
  record, a token with no pid, a non-numeric pid, pids 0 and 1, a zero-padded
  pid, an `owner` that is not a file, and twelve malformed-record shapes
  (missing token, pid or timestamp, non-numeric/zero/negative/zero-padded/
  too-old timestamps, an extra field and a control character). Every one of
  them must print NO removal command except the single DEAD case, whose one
  command must be `[ -d ]`-guarded. Also: ALIVE/DEAD/UNKNOWN classification, an
  exported `FW_PROC_ROOT` that must move NEITHER classifier, a dead fallback
  owner preserved rather than removed, a flock target surviving every error,
  guidance and release path byte-identical to the end of the suite, and an
  isolated no-`/proc` case that must degrade to UNKNOWN rather than death.
### Fixed (takeover guard removed - a timeout is not proof of death)

- **The takeover guard could be reclaimed from a live owner.** It recovered a
  guard that outlived a five-second wait, on the assumption that a surviving
  guard must be abandoned. A process suspended inside its critical section
  (SIGSTOP, scheduling delay, freeze) is **alive**, resumes, and would then
  run the takeover beside the process that had claimed its guard - the same
  class of concurrent takeover the guard was added to remove.
- **The guard is gone, and the fallback now fails closed.** Removing it
  safely needs an atomic "remove only if it is still the same owner", which
  the shell cannot express; every look-then-remove leaks a window, and a
  guard only moves that window one level up. A lock is therefore left exactly
  where it is: the caller is told which lock and which pid are in the way, and
  an operator decides. On the supported platform `flock` is used instead,
  where the kernel releases a dead holder with no recovery logic at all.
- **Liveness is decided without guessing.** `_fw_pid_state` reports alive for
  any pid whose `/proc` entry exists - a failed `kill -0` there means EPERM,
  i.e. the process very much exists - dead only when the kernel has reaped it,
  and undecidable when `/proc` is unavailable.
- **An abandoned rollback lock is no longer reported as "the watchdog owns
  it".** The interactive path distinguishes a live holder (stand down, rc 3)
  from a lock nobody can restore from (rc 1, with the pid and the manual
  command), so a dead watcher cannot be mistaken for a working one.

### Added

- `tests/firewall/lock_pause_test.sh` - 29 cases run against BOTH the main
  implementation and the lock functions extracted from the generated
  watchdog: an owner suspended with SIGSTOP is not displaced, is still not
  displaced after 7 s (longer than the old timeout), resumes and releases
  safely; an ownerless or partially written lock is never taken over; three
  concurrent contenders produce exactly one owner.
### Fixed (follow-up review - watchdog lock release and stale takeover)

- **The generated watchdog still carried a literal `.stale.# Changelog - IceWarp Health Agent

All notable changes to this project are documented here.
Format based on [Keep a Changelog](https://keepachangelog.com/).

.** The first fix
  corrected the TUI lock but missed the copy inside the heredoc, because a
  replacement string in the editing tool collapsed `$` to `# Changelog - IceWarp Health Agent

All notable changes to this project are documented here.
Format based on [Keep a Changelog](https://keepachangelog.com/).

. Both remaining
  occurrences are corrected, and a new suite now asserts against the
  **generated** script rather than the source it came from.
- **The watchdog reported a foreign lock as released.** Its `lock_release`
  returned 0 when the lock directory belonged to another token, so a caller
  could not tell "released" from "not mine". It now returns non-zero, never
  touches another execution's lock, and still returns 0 when nothing is held.
  `finish()` reports a failed release in the log but never propagates it, so a
  rollback outcome cannot be turned into a failure by a lock detail.
- **A stale-lock takeover could displace a live lock.** Renaming the lock
  directory aside is not safe: a process that had already judged the old owner
  dead would rename away the lock a winner had just recreated, and TWO
  restorers followed. Reproduced with three concurrent processes. Removal is
  now serialised through a short-lived `<lock>.takeover` guard directory, and
  nothing is renamed, so a live lock cannot be displaced. Age no longer
  authorises a takeover at all: only a dead or unparseable owner is stale.

### Added

- `tests/firewall/watchdog_script_test.sh` - 22 cases against the **generated**
  watchdog: PID-expansion regressions, the extracted lock helpers, owner and
  non-owner release, missing lock, regular-file flock target, and a three-
  process concurrent stale takeover.
- `tests/firewall/flock_linux_test.sh` - 7 cases that prove kernel-level flock
  exclusion (acquire, refuse, metadata intact, release, inode stability,
  kill-releases, re-entry). It SKIPS with a stated reason where util-linux
  flock is absent, so a shim-only run is never mistaken for kernel proof.
### Fixed (lock lifecycle - re-entrant acquisition and persistent lock inodes)

- **A healthy run could reject itself as "Another Configure CSF run is still
  active".** `configure_csf` takes the single-configure slot and then arms the
  watchdog, both on `active.lock`. The second acquisition re-opened the lock
  file in TRUNCATE mode, wiping the owner line of a lock that same execution
  already held; the failed `flock` then reported the lock as somebody else's
  and aborted watchdog startup. The lock file is now opened in APPEND mode,
  the holder identity is written only after the kernel grant, and re-entry is
  recognised from an in-process registry consulted BEFORE any file is opened,
  so the second call cannot touch the lock at all.
- **Owner metadata is never truncated by a failed acquisition.** A refused
  `flock` now leaves the current holder's identity readable instead of
  blanking it, and an EMPTY owner line is treated as "held, identity unknown",
  never as "free".
- **The lock files are persistent.** `_fw_lock_release` removed the lock path
  whenever it looked owned, which for a regular file meant unlinking a flock
  target - the documented way to hand one lock to two processes. It now only
  removes a mkdir DIRECTORY, only for its own token, and never a regular file.
  `active.lock` and `restore.lock` are never unlinked by any path, including
  cleanup.
- **Malformed lock tokens.** Several call sites carried `"arm-$"` instead of
  `"arm-$"`, and the stale-takeover rename used `".stale.$"` instead of
  `".stale.$"`, so two processes could collide on the same takeover path.
  All six sites are corrected.
- **Snapshots a live watchdog still needs are no longer reaped.**
  `_fw_snapshot_reap` trimmed the oldest directories without checking whether
  an unfinished execution still pointed at one, which could leave a watchdog
  armed with nothing to restore from.
- **A stale `active.id` is replaced, not the lock.** Claiming the slot now
  overwrites a pointer left by an execution that no longer holds it, while the
  lock inode survives.

### Added

- `tests/firewall/lock_lifecycle_test.sh` - 28 cases covering first
  acquisition, re-entry after claim, rejection of another execution,
  non-truncation on a refused acquisition, empty-file ownership, owner-only
  release, cleanup preserving both lock files, preservation of a live
  watchdog's state and snapshot, reaping of finished state, and stale
  `active.id` recovery. The flock branch is exercised through a shim where
  util-linux flock is absent.
### Fixed (fifth corrective pass - watchdog lifecycle, atomic lock, semantics)

- **Every watchdog execution now owns its state.** One shared state directory
  made every marker ambiguous: a `restored` left by run N made run N+1 exit
  without restoring, a `confirmed` from an earlier run could cancel a new one,
  and a new run overwrote the token of a watcher nobody could then stop. Each
  execution gets `fw/watch/<id>/` with its own snapshot reference, token,
  confirmation, lock, markers, log, unit name and pid. A stale directory can
  no longer disable a later run, and a new run cannot overwrite a live one.
  A completed execution is reaped only after it is CONCLUSIVELY finished; a
  failed startup or partial rollback keeps its directory as evidence.
- **The rollback lock is real mutual exclusion.** The previous claim did an
  existence check, read, remove and write, so two processes could pass the
  check together and both restore. It is now `flock(1)` on a persistent lock
  file - atomic in the kernel, released automatically when the holder dies, so
  a crashed restorer cannot block recovery - with an atomic `mkdir` fallback
  for environments without util-linux. The lock records token, pid and start
  time, and is released only by its owner.
- **Verification evaluates the chain, not a line.** `_fw_rule_matches` was a
  listing test: it could not see an earlier DROP, a jump into a dropping chain,
  or that an ACCEPT sits behind one. `_fw_input_verdict` now walks INPUT in
  rule order for one concrete packet - proto=tcp, dport, source, state=NEW -
  following user chains (CSF `LOGDROPIN`, `ALLOWIN`, `DENYIN`) and the chain
  policy. A protocol-unrestricted rule is UNVERIFIABLE rather than a pass, and
  so is anything using `-m set`, `-m recent`, an unknown interface or a missing
  chain. Both dump formats are read (`iptables -S` and `iptables-save`).
- **Peer verification proves the peer can reach SSH.** Source was checked
  independently of the port, so a source-only ACCEPT for unrelated traffic
  counted as access. The source is now one dimension of the packet, evaluated
  with the port.
- **Both restore paths obey one contract.** The interactive `_fw_restore` now
  validates the MANIFEST (rejecting unknown entries and a manifest without
  `csf.conf`), refuses the whole restore unless every listed file is present
  and non-empty and every backend has its restore binary, uses each backend's
  own binary, restores `csf.conf` byte-verified, and never uses a fallback list
  when a manifest exists but is invalid. After applying, each backend is
  re-read through its own save binary and compared with the snapshot; a
  difference or an unreadable table is reported, never assumed.
- **One owner of the rollback.** The interactive path takes the same lock as
  the watchdog; if it cannot, it stands down (`rc 3`) and reports that the
  watchdog owns the rollback instead of restoring beside it. The result names
  who restored and whether it completed.
- **`csf.conf` is required in the snapshot.** It was copied only if it existed,
  so a snapshot could silently omit the file the reload is built from. Missing,
  empty, unreadable or non-CSF content now fails the snapshot, the copy is
  compared with the original, and the MANIFEST is written atomically.

### Added

- **`tests/run.sh` - the complete suite, committed and reproducible.** One
  command runs every firewall suite and every migrated regression suite,
  returns non-zero if anything fails, and prints per-suite and total counts
  plus every skipped test with its reason. The xtables binaries are stubs in a
  throwaway sandbox, so no test can touch a live firewall and none runs
  `csf -r`.

- **Watchdog restore is manifest-driven.** `restore_rules()` used a hardcoded
  list that omitted `rules.legacy.v6`, so a legacy IPv6 table was never
  restored while success was reported. It now reads `MANIFEST`, rejects unknown
  entries, verifies every listed file before applying anything, and restores
  each file through the binary of its own backend.
- **Verification requires TCP.** A UDP `ACCEPT` on port 22 satisfied the SSH
  check because the protocol was never tested. `_fw_rule_matches` now tests the
  chain, verdict, protocol and port as separate tokens, so `--dport 22` cannot
  be satisfied by `2222` and a `DROP` is never an accept.
- **A supplied peer is a requirement.** `_fw_verify_access` printed a warning
  when the management source had no `INPUT ACCEPT`; it now fails, per address
  family, with token-exact matching so `10.0.0.1` cannot match `10.0.0.10`.
- **`csf.conf` rollback takes one authoritative snapshot.** The several-backup
  loop could overwrite the original with a later copy. One source is now
  required, restored atomically and verified byte-for-byte with `cmp`, with
  mode and owner preserved. The failure path no longer prefers `.agent-bak`,
  which may hold a partial write.
- **A failed confirmation is fatal.** Its result was ignored, so a failed
  confirm still printed success while the watchdog restored. The confirmation
  is now written atomically, read back and checked; the deadline runs on
  `SECONDS` with one final decision, and the rollback claim is token-scoped so
  a stale claim from a crashed run is taken over rather than deadlocking.
- **systemd startup is proven.** `list-units` lists units that already exited,
  so it proved nothing. The check requires `ActiveState=active` **and** a
  non-zero `MainPID`; if no mode can be proven the arm fails and
  `configure_csf` aborts **before** `csf -r`, keeping the snapshot.
- **Backend coverage is stated.** Captured and restored: `rules.v4`,
  `rules.v6`, `rules.legacy.v4`, `rules.legacy.v6`, `csf.conf`. **Not**
  covered: native nftables rulesets, tables owned by other tools, and conntrack
  state. No `nft flush ruleset` is issued and no complete rollback is claimed.
**Corrective pass on the CSF safety layer (`737e021`).** The first version
looked like a rollback and was not one in the case that matters.

- **The rollback was not independent of the session it protected.** Step 1-3
  (`csf -r`, verify, restore) ran in one interactive process: if the reload
  dropped SSH and the process died, the restore never ran. `_fw_watch_arm`
  now starts a **standalone watchdog** *before* the firewall is touched, from
  a snapshot that already exists. It is a transient unit via `systemd-run` -
  own unit, own cgroup, reparented to PID 1 - so it survives the session;
  `setsid`+`nohup` is the weaker fallback, and `watch.mode` records which was
  used. It restores only if no confirmation arrives within
  `CSF_ROLLBACK_TIMEOUT` (default 120 s); confirmation is a **token file**, so
  it crosses the process boundary, and a token from an earlier run cannot
  cancel a later one. `restored` makes it idempotent. A failed arm aborts the
  whole action - a rollback that depends on this session is not a rollback.
- **Verification searched the whole table, not INPUT.** `-S` dumps every
  chain, so a `--dport 22` in OUTPUT or FORWARD satisfied the check - the exact
  false positive that made it useless. `_fw_input_rules` asks for `-S INPUT`
  (falling back to filtering the chain marker), and
  `_fw_chain_allows_port` now requires the rule's own chain to be INPUT, the
  verdict to be ACCEPT, and the port to appear as a destination port. A DROP
  no longer counts as access. A missing tool or an unreadable chain is a
  **failure**, never a silent pass.
- **`rules.legacy.v4` was saved and never restored.** Restore now reads a
  `MANIFEST`, and restores each file through the binary of *its own* backend
  (`iptables-legacy-restore` for legacy, `iptables-restore` for nft) so no
  nft syntax is ever written into a legacy table. A partial restore is
  reported as partial with the file names, never as success.
- **Snapshot completeness is enforced.** A backend that exists but cannot be
  saved fails the snapshot; a backend with an empty dump is skipped rather
  than saved (restoring an empty file would wipe it); every saved file is
  checked for readable and non-empty; a partial snapshot directory is removed
  so a later restore cannot mistake it for a complete one.
- **Config writes are atomic and verified.** `_fw_atomic_write` writes a
  sibling temp file, re-reads the value from it, then renames into place and
  re-reads again. Any failure restores the original `csf.conf` and aborts
  **before** `csf -r` runs.
- **`csf.allow` is opt-in, not automatic.** It grants an address access to
  *every* port, which is wider than a lockout guard needs, so it is now 
  offered with that consequence spelled out and only on an explicit `y`.
- **Peer detection refuses to guess.** Bracketed IPv6 (`[2001:db8::9]:54321`)
  is unwrapped correctly; with two or more established SSH sessions the
  function returns nothing instead of picking one, and the operator is asked.
  Every candidate is validated with `_is_ip_addr` before it can reach a rule.
- **Root cause re-stated honestly.** "`iptables-services` installed the
  `ESTABLISHED` rule and CSF discarded it" is a **hypothesis**, not a finding:
  the rules were never captured before the incident. The confirmed fact is
  only that `TCP_IN` held 22 and the session still dropped.
- **Configure CSF can no longer lock the administrator out.** Menu 15 was a
  config write followed by `csf -r`. `TCP_IN` contained `22` and SSH still
  dropped, because `csf -r` builds the tables from `csf.conf` and **replaces**
  the live ruleset: everything not in that file, including the
  established-connection rules `iptables-services` had installed, is discarded.
  A port in a config string was never evidence that a session survives.

  It is now a snapshot / apply / verify / rollback transaction:

  - `_ssh_ports` discovers the listening ports from `ss -lntp` by process name,
    so a non-standard `Port` is covered and `22` is only an announced fallback.
  - `_ssh_peer_ip` finds the management source from `SSH_CONNECTION`, then from
    an established session on an SSH port. Empty is expected after `sudo su`
    and on a console; it is never read as "no protection needed" — the
    operator is asked once instead.
  - `_fw_snapshot` writes `csf.conf`, `rules.v4` and `rules.v6` under
    `${AGENT_DIR}/fw/<tag>/` **before** anything is written, and a failed
    snapshot aborts the action.
  - `_fw_verify_access` re-reads the live INPUT chains for every SSH port on
    both address families, plus the management source. `csf -r` exits 0 even
    when rules were rejected, so its status alone decides nothing.
  - Any miss calls `_fw_restore` (`iptables-restore`, which replaces each table
    wholesale) and verifies the restored rules too. A failed restore prints the
    exact manual command instead of claiming success.
  - The management source is whitelisted in `csf.allow`, not with a raw
    `iptables -I`, because a raw rule is wiped by the reload it protects
    against while CSF re-applies `csf.allow` on every rebuild.

- **The firewall backend is reported instead of guessed.** `_fw_backend_of`
  asks the binary first (`iptables --version` prints `(nf_tables)` or
  `(legacy)`), because on RHEL/Rocky 9 every flavour is a symlink into an
  xtables multi-call binary and a filesystem that copies rather than links
  hides the target. `_fw_backend_report` states both families, reports stale
  `iptables-legacy` rules, and never flushes them — the other backend may be
  in use by something else.

- **IPv6 is written explicitly.** `IPV6`, `TCP6_IN` and `TCP6_OUT` are set from
  whether the v6 stack really exists, instead of leaving the v6 table on a
  distro default that disagreed with the v4 rules.

- **LFD is started and proven.** `LFDSTART=0` kept lfd from ever running while
  the unit reported `enabled` — inactive, no journal entries. `LFDSTART` is now
  set to `1`, `_csf_lfd_state` uses `systemctl is-active`, and
  `_csf_lfd_enable` reports failure when the daemon dies anyway.

- **The public port set is stated, not implied.** `CSF_PORTS` is documented
  service by service, `UDP_OUT` covers DNS and NTP, and **8080/8443 are absent**
  — they are IceWarp's internal Web ports after Proxy-First, reached only from
  loopback by Nginx.

`${AGENT_DIR}/fw/` is added to the `cleanup()` exclusions in the same commit,
so a snapshot survives the exit that would otherwise delete it.

- **CSF installs its Perl runtime before the installer runs.** The install
  succeeded and left a binary that could not start:

  ```
  Can't locate lib.pm in @INC ... at /sbin/csf line 30.
  ```

  Line 30 is `use lib '/usr/local/csf/lib'` - a **core** Perl module - so a
  minimal Rocky 9 with no Perl loses every CSF command, including `csf -s` and
  `csf -f`. `_pkg_install_csf_deps` now runs before `install.sh` and installs
  the set the bundled `csf.pl` actually opens with: `perl-core`,
  `perl-Net-CIDR-Lite`, `perl-Crypt-CBC`, `perl-GDGraph`, `perl-libwww-perl`,
  `perl-LWP-Protocol-https`, `perl-IO-Socket-SSL`, `perl-Net-SSLeay` and
  `perl-MIME-Base64`. `epel-release` is added separately and **after** the base
  set, so a slow EPEL mirror cannot block what makes `csf -v` work.

  The check is a real `perl -e "use <module>;"` per module, not a package
  name, so a skipped package cannot pass. Failure names the missing modules and
  prints the exact `dnf` command.

  `install_csf` no longer trusts `command -v csf`: the file exists even when
  Perl is broken. It runs `csf -v`, treats a non-zero exit or a
  `Can't locate`/`BEGIN failed` line as failure, and stops with the package
  list instead of leaving a dead firewall on the server.
- **The security bundle password is resolved, not assumed.** `unzip` exited
  **82** on the CSF install - the code for a missing or wrong password - and
  the pane blamed "wrong password or corrupt download" when the real cause was
  that `SEC_BUNDLE_PASS` had never been set: it was read only from
  `AGENT_BUNDLE_PASS`, though the comment claimed a terminal prompt that did
  not exist.

  `_bundle_pass_ensure` now resolves the password the same way the download
  credentials are resolved - environment, then
  `AGENT_BUNDLE_PASS` in `/root/agent/.sys_profile`, then one silent prompt on
  `/dev/tty` - and caches it. `_bundle_pass_save` rewrites the profile instead
  of truncating it, because reusing `_dl_creds_save` would have deleted the
  ParsAvan credentials that share the file.

  The extractor checks the password **before** unzip runs, so exit 82 can no
  longer be reached through an unset value, and when unzip still fails, 82 is
  reported as *"The bundle password is wrong"* rather than as corruption. The
  cached ZIP is removed on a wrong password so it is not retried unchanged.
  unzip runs with `-P`, `-o` and `< /dev/null`, so it can never hang on a
  prompt the TUI cannot display.

### Changed

- **Option 1 is a static browser now: no prompt, no clipboard, no file.**
  Every package is printed as its own block with the full URL on a separate
  line, so it can be selected with the mouse in the Execution pane and copied
  like any other text:

  ```
  --- Official Mirror ---
  [1] 14.3.0.14
      URL: https://dl.icewarp.com/.../IceWarpServer-14.3.0.14_RHEL9_x64.tar.gz
  ```

  The numbering, the selection prompt, the OSC 52 write and the
  `last_url.txt` fallback are all gone. After the tables the pane says
  `[INFO] You can select and copy the URLs directly from the logs above.` and
  waits for Enter or `0` before returning to the menu.

### Fixed

- **Option 2 no longer trusts any local package URL.** A `VERSION` that
  names a `.tar.gz` is a stale artefact: the mirror renames every package
  when a build is re-uploaded, so a shipped filename can be wrong before the
  tarball carrying it is even unpacked. That is exactly what happened - an
  old `linux-agent.tar.gz` still said `IceWarpServer-14.3.0_RHEL9_x64.tar.gz`
  while the mirror held `14.3.0.14`, so every probe ended in
  `package not found (HTTP 404)`. The value is now normalised to its
  **directory** in `read_target_version`, the single place it is parsed, and
  `probe_pars_avan` fetches the remote manifest fresh and probes the newest
  build it lists. The patch level is never stripped.
- **The installer downloads the URL the probe resolved.** `update_agent`
  assigned `url="${ICEWARP_PARS_AVAN_URL}"` - the raw constant - so even a
  successful probe would have downloaded the stale name. It now uses
  `${IW_PA_URL}`, the file that actually answered 200.
- **The clipboard fallback is spelled out for terminals without OSC 52.**
  PuTTY cannot fill the clipboard, so the URL is written to
  `/root/agent/last_url.txt` with a trailing newline and the pane prints
  `[INFO] Terminal does not support clipboard. URL saved to …` plus the exact
  `cat` command to copy it.
- **Two digits, no Enter.** The row reader is `read -n 2 -s -r -t 1.5`: `6`
  selects immediately, `12` selects row twelve, and the digits stay visible
  briefly before the pane is redrawn.
- **A stale package URL in `VERSION` can no longer fail the mirror.** The
  shipped tarball was built on 2026-11-08 while `VERSION` was updated on
  2026-11-29, so the deployed copy still pointed at
  `IceWarpServer-14.3.0_RHEL9_x64.tar.gz` - a file the mirror renamed to
  `...14.3.0.14...`. `probe_pars_avan` took that URL verbatim and reported
  `package not found (HTTP 404)` even though the correct build was there.
  A VERSION that names a FILE is now treated as a hint: the file is probed
  first, and when it does not answer the manifest in the same directory
  decides, exactly as Option 1 does. The reason line quotes the status the
  shipped URL really returned, so a 401 is never described as a rename.
- **Option 1 proves it downloads the manifest.** The pane now prints the
  manifest URL, the HTTP status it answered and the raw versions it held
  (`[DEBUG] Remote VERSION file content: 14.3.0.14 14.3.0.13`) above the
  tables. Those lines are emitted AFTER `LOG_BUFFER` is cleared, because a
  line added before the reset never reached the screen.
- **Two digits, no Enter.** The row reader is `read -n 2 -s -r` with a short
  timeout, so `6` selects immediately and `12` selects row twelve. The typed
  digits are echoed for a moment before the pane is redrawn, instead of the
  blocking `read` that waited for a newline.
- **Option 2 told the truth about ParsAvan: the probe is now instrumented.**
  The report could only say "Reachable - Not Found", which is the same line for
  a missing file, a rejected password and a dead host - and it was wrong. A live
  check shows `.../source/VERSION` answers **401** unauthenticated and the
  directory **403**; it never answers 404. `probe_pars_avan` now records every
  request (`<label>|<url>|<status>`) and prints it as a `[DEBUG]` trace, so the
  exact URL and the exact HTTP status are on screen together with the reason:
  `no download credentials`, `mirror rejected the credentials (HTTP 401 on
  VERSION)`, `no HTTP reply (DNS, TLS or timeout)`. A 404 is reported only when
  the manifest really answered 404. `pars_avan_manifest_code` reads the status
  out of the trace file, because the list is built in a `$( )` subshell and its
  variables cannot reach the caller.
- **`probe_url` no longer depends on wget.** It returned `nobinary` the moment
  wget was missing, so on a curl-only host Option 2 declared the mirror
  unprobeable while Option 1 - which always used curl - listed the same
  package. wget is still tried first (it handles dl.icewarp.com's HTTP/0.9),
  and curl is the fallback for a missing wget *and* for a reply wget cannot
  classify. One code path, one answer.
- **Selecting a row no longer needs an Enter.** The reader put the terminal back
  into `icanon` and did a blocking `read`, so choosing "3" meant pressing
  "3" and then Enter. `read_menu_number` now returns on the first byte
  (`read -n 1 -s -r`) and collects a second digit only when the list is wider
  than nine, within a short window - a one-digit choice waits for nothing.
- **The download URL is printed on a line of its own.** PuTTY does not
  implement OSC 52, so for those operators the clipboard is never filled; a URL
  wrapped in prose cannot be double-clicked. OSC 52 is still sent for terminals
  that support it, and the fallback line is now exactly the URL.
- **Option 2 finds ParsAvan at last, because it now asks for credentials.**
  `update_agent` probed the mirror without calling `_dl_creds_ensure`, so every
  request went out unauthenticated, ParsAvan answered 401, and the report said
  "Reachable - Not Found" while Option 1 - which does ask - listed the same
  package. Credentials are now resolved before any probe, and an unavailable
  credential set is reported as such instead of as a missing file.
- **One ParsAvan resolver for both menu items.** Option 1 and Option 2 had
  separate ParsAvan code and drifted: the list worked in one and not the other.
  `pars_avan_list_packages` is now the single implementation - it reads the
  operator manifest, probes every candidate and prints only what really answers.
  Option 1 renders those rows; `probe_pars_avan` takes the first one, so the two
  cannot disagree again. A stale manifest entry is skipped rather than failing
  the mirror.

- **Option 2 finds ParsAvan again.** `probe_pars_avan` asked the manifest for one
  filename and trusted it, so a stale entry such as `14.3.0` (a file that no
  longer exists) produced `[FAIL] ... Reachable - Not Found`. The new
  `pars_avan_resolve_package` PROBES every candidate newest-first, with the
  newest official build as the last resort, and returns the first that answers
  200. A renamed file falls through instead of failing the whole mirror.
- **OSC 52 payload is never wrapped.** `base64` breaks at 76 columns by default;
  a 103-character URL became two lines with a newline inside the payload, which
  terminals silently discard — indistinguishable from "clipboard unsupported".
  The copy now uses `base64 -w 0`, and the URL is still printed in full.

### Changed

- **Every ParsAvan package name is dynamic now.** The patch-less
  `IceWarpServer-14.3.0_RHEL9_x64.tar.gz` was renamed upstream and no longer
  exists, so every hardcoded reference to it is gone: the probe list, the default
  `ICEWARP_PARS_AVAN_URL` (which now points at the directory), the `(Latest)`
  tag and the special-case sort key. `VERSION` carries the source directory;
  the operator's manifest says which files are in it.
- **Option 1 is a browser only.** Selecting a row copies the URL (OSC 52, best
  effort) and prints it, then returns to the menu with
  "[INFO] Go to Option 2 -> Custom URL to install it." It never calls the
  installer, so a package cannot be installed from a listing view that hides the
  branch check and the download prompt. The `IW_PRESET_PKG` shortcut and its
  guard in `update_agent` were removed with it.
- **The ParsAvan table comes only from the VERSION manifest.** Each listed
  version is probed as `IceWarpServer-<version>_RHEL9_x64.tar.gz`; 200 is listed
  with the version read from inside the archive, 404 is skipped. The fixed-name
  probe and the previous-patch guessing are gone. When the manifest is
  unreadable the table is empty and says why, instead of inventing names.
- **Option 2 resolves its ParsAvan package from the manifest too.**
  `probe_pars_avan` takes the newest manifest entry when
  `ICEWARP_PARS_AVAN_URL` is a directory, so the installer no longer depends on
  a filename that may have been renamed.

- **The ParsAvan build list comes from its VERSION file.**
  `.../source/VERSION` is the operator-maintained manifest; when it is readable
  (Basic Auth required, HTTP 401 otherwise) each version listed becomes an exact
  `IceWarpServer-<version>_RHEL9_x64.tar.gz` probe and appears in the ParsAvan
  table. The parser is deliberately tolerant: bare versions, `KEY="value"`
  lines, full filenames, comments, blank lines, CRLF, a UTF-8 BOM and a 401 HTML
  page are all handled, and only real dotted versions are emitted. A version that
  is listed but not uploaded (404) is skipped silently, so a stale line cannot
  break the table. When the manifest is absent or unreadable the previous
  behaviour (fixed name + the two previous patch levels) is used unchanged.

### Fixed

- **"Invalid selection" no longer rejects a valid row number.** The accepted
  maximum was carried in its own variable while the rows lived in an array, so
  the two could drift apart and a 6-row table could reject "6". The bound is now
  derived from the row array itself (`${#_ord[@]}`), both for the prompt text
  and for the range check, so they cannot disagree.

- **Installing straight from "Check available versions".** Selecting a row now
  hands the package URL to the installer directly instead of asking the operator
  to paste it from the terminal clipboard. OSC 52 is a request the terminal may
  ignore (tmux without set-clipboard, screen, Linux console, many SSH chains),
  so on those terminals the old flow dead-ended with an empty clipboard and no
  way to continue to Install / Update. The copy path is gone from this action:
  the URL never leaves the program.

### Changed

- **ParsAvan is probed by name, not by listing.** The mirror disables directory
  listing (403) while its packages answer 401 -> 200, so it can never be
  crawled. It always carries the fixed name
  IceWarpServer-14.3.0_RHEL9_x64.tar.gz, which is the newest 14.3 build, and may
  carry the previous one or two patches under their full name. The browser now
  probes those exact filenames: the fixed name always, then the previous two
  patch levels computed from the newest 14.3 build the official mirror listed.
  200 is listed, 404 is skipped silently.
  New helpers: previous_patch_versions() and pars_avan_candidates().
- **The browser shows two tables.** "--- Official Mirror ---" and
  "--- ParsAvan Mirror ---" are separate, with one continuous numbering across
  both so a selection is never ambiguous. The fixed ParsAvan package leads its
  table and is tagged "(Latest)".

- **Proxy-First (menu 9) now runs a pre-flight before touching anything.**
  Selecting it used to stop Nginx and restart IceWarp even when the layout was
  already correct. It now inspects the live listeners first: when Nginx owns
  80/443 and IceWarp owns 8080/8443 it prints
  "[OK] Standard Proxy-First layout is already active." with a port summary and
  returns to the menu without restarting anything. Otherwise it lists exactly
  which socket is wrong, then asks for [Enter] to apply or c to cancel.
  action_web_ports was split into proxy_first_preflight and proxy_first_apply so
  the post-update guard and the menu share one implementation.

- **Proxy-first is verified after every IceWarp install/update.**
  install.sh rewrites the service ports through IceWarp's own tooling and
  restarts the server, and a restart does not reload our iptables rules, so an
  upgrade could silently put IceWarp back on 80/443 (bypassing Nginx and
  ModSecurity) or flush the 8080/8443 DROP. Both regressions look healthy in the
  console. proxy_first_state() now checks what is ACTUALLY listening (ss) and
  what is ACTUALLY in the firewall (iptables -C) - never a marker file - and
  proxy_first_guard() runs as soon as install.sh exits 0. When the upgrade only
  flushed the firewall rules, the guard re-applies them and saves them again
  (save-then-enable, the same order menu 9 uses), so there is no downtime. When
  IceWarp has taken the public web port back, that cannot be fixed safely by the
  firewall alone and the guard says so loudly (rectangular [WARN] block naming
  menu item 9). A host that was never in proxy-first mode stays silent.

### Fixed

- **Row selection in the version browser no longer fails.** The TUI runs
  -icanon, so the prompt's `read` returned the line-discipline buffer instead of
  the digits, and a valid "1" became "[FAIL] Invalid selection" (the screenshot
  in the report). The prompt now switches echo off for the duration, erases its
  own echoed line, strips CR/LF as well as spaces, and validates with base 10 so
  "01" cannot be misread. OSC 52 is now best-effort: the URL is ALWAYS printed,
  so a terminal without clipboard support cannot turn the copy into an error.
- **ParsAvan appears in the version browser.** Its mirrors answer 401 for a
  package but 403 for a directory listing (autoindex is disabled), which is
  exactly why the installer found ParsAvan and the browser did not. The browser
  now probes the package URL named in VERSION directly and lists it when that
  probe returns 200/206, so the mirror is represented even with no index.
  A raw HTTP/0.9 listing fallback was added for paths that return one filename
  per line instead of an autoindex page.
- **Version browser rows are numbered.** The table printed rows while the prompt
  asked for "Enter row number (1-N)", so the operator had to count. Each row is
  now prefixed in place: `[1]  | Official | 14.3.0.14 | IceWarpServer-...tar.gz`.
- **Credential cache no longer contradicts itself.** _dl_creds_load() printed
  `[WARN] Credentials file ... not found` before testing the file and then
  `[INFO] Loaded download credentials` on success - the warning was not on any
  code path at all, it ran every time. The loader is now silent (the caller
  reports the outcome), and "not found" appears only when nothing exists at the
  absolute path `${DL_CRED_FILE}`; a file that exists but is incomplete gets
  its own, accurate message.
- **Stale menu numbers corrected across the documentation.** Proxy-First is
  menu item 9 (not 8), ModSecurity 10/11, Nginx 12/13, CSF 14/15 and RPC 16.
  README and CLAUDE.md also still described the removed `servicebind.dat`
  overlay and a global bind pinned to 127.0.0.1; both now match the code, which
  clears the global bind and keeps IceWarp on 8080/8443 behind iptables.

- **Exact versions are read from inside the archives, never from filenames.**
  A package named IceWarpServer-14.3.0_RHEL9_x64.tar.gz was displayed as
  14.3.0 although the build inside it is 14.3.0.13 (the official mirror's
  same generic name holds 14.3.0.11). archive_exact_version() fetches only
  the first 1 MB with an HTTP Range request, takes the version from the first
  tar directory (or an internal VERSION file), and prints nothing when it
  cannot be read. --max-filesize stops a server that ignores Range from
  shipping the full 600 MB. The table is now
  Source | Exact Internal Version | Filename.
- **ParsAvan is present again.** Its index is parsed from explicit href
  anchors as well as plain autoindex rows, both known ParsAvan directory URLs
  are tried with credentials from _dl_creds_ensure, and refused/empty pages
  are reported instead of silently dropping the mirror. .sha256 sidecars
  are no longer mistaken for packages.

- **Option 1 now really reads "Check available versions".** build_menu()
  rewrote MENU_LABELS[0] from the installation state, so on a server with
  IceWarp the version browser was labelled "Update IceWarp" regardless of the
  declared label. Labels are now fixed: option 1 stays "Check available
  versions", option 2 stays "Install / Update IceWarp". Section headers were
  shifted to match the current 18-item menu.
- **The version fetch authenticates to ParsAvan.** Its directory listing needs
  Basic Auth; without _dl_creds_ensure the "listing" was an HTML 401/403 page
  and the run ended with "[FAIL] No versions found on either mirror".
  Credentials are resolved from environment -> cache -> /dev/tty before the
  fetch and sent with curl -u / wget --user --password.
- **The official mirror is a real directory listing.** The marketing page
  www.icewarp.com/download/ was being scraped as if it were an autoindex.
  The fetch now uses ICEWARP_OFFICIAL_REPO from VERSION
  (https://dl.icewarp.com/server/RedHat/RedHat9/icewarp14/), falls back to
  https://dl.icewarp.com/, and sends --http0.9 for the server's HTTP/0.9
  reply. The live listing was verified to contain
  IceWarpServer-14.3.0.14_RHEL9_x64.tar.gz. download.icewarp.com/linux
  is a 404 and is deliberately not used.
- **Autoindex parsing handles plain and HTML rows.** The new
  _version_files_from_listing() extracts the tarball name from both plain
  "name 20-Nov-2026 15:15 645.37M" rows and HTML anchor rows, ignores
  dates/sizes, and builds each copied URL from the listing that supplied the
  file. The canonical VERSION base wins over a fallback listing.

### Security

- **Credentials are cached locally, so the prompt is asked once.** After the
  audit removed the hardcoded password, every authenticated download needed the
  environment to be set, and a plain `curl | bash` run failed at
  `curl: (22) The requested URL returned error: 401` with no hint that a
  credential was the missing piece. The script now remembers them in
  `${AGENT_DIR}/.sys_profile`: mode `600`, `root:root`, created under
  `umask 077` so there is never a window in which it is world-readable.

  Deliberately **not** encrypted. A key shipped in a public repository is
  obfuscation, and the file mode on the host is the control that actually
  matters. The file is **parsed line by line, never sourced**, so a tampered
  cache cannot execute anything.

- **`fetch_package` and the VERSION fetch now ask for credentials.** Only
  `sec_fetch` did, so the package download went out unauthenticated and got a
  401 while the security bundle would have prompted. The failure also blamed the
  mirror instead of the missing credential.

- **The `-k` flags are gone from curl too.** Two call sites still passed
  `--insecure` unconditionally, which silently defeated the TLS hardening. Both
  now use `_curl_tls_opt`, so `AGENT_INSECURE_TLS=1` is the only opt-out.

- **`tui_debug.log` is no longer written on production.** It recorded keystrokes
  and click coordinates for every run and survived `cleanup()` because the file
  sweep preserves `*.log`. It is now written only with `AGENT_TUI_DEBUG=1`, and
  `cleanup()` deletes it either way.

### Security

- **C1 — no hardcoded credentials.** `AUTH_USER` / `AUTH_PASS` and the security
  bundle password were literals in the script. They now come from
  `AGENT_DL_USER` / `AGENT_DL_PASS` / `AGENT_BUNDLE_PASS`, or are asked for once,
  reading **`/dev/tty`** — not stdin, because under `curl | bash` stdin is the
  script itself and a plain `read` would consume the following lines of code as
  if they were the answer. A `[WARN]` says never to commit credentials.
- **H1 — downloads are verified.** `sec_fetch` no longer uses
  `--no-check-certificate`; it rejects HTML/XML error pages (a 401 page is a
  perfectly valid 802-byte "download" that `-s` and `-f` cannot distinguish
  from a tarball), checks the archive magic number against the extension, and
  compares a pinned SHA-256, deleting the file on mismatch. The bundle that
  decides what is compiled and run as root is pinned in `SEC_SHA256`.
  `AGENT_INSECURE_TLS=1` is the only way to disable TLS verification; it is
  never the default and announces itself when used.
- **H3 — the multipart WAF bypass is scoped.** The old rule put the engine in
  DetectionOnly for *any* `multipart/form-data` request, which the client
  controls — a global bypass in one header. It is now a chain that requires the
  upload URI *and* multipart, and it never disables the engine.
- **H4 — `/RPC/` is no longer a global engine-off.** The rule is chained with
  `@ipMatch` against the trusted console sources and relaxes to DetectionOnly
  only for them. The list is generated from `admin_ips.conf` rather than
  hardcoded, because `REMOTE_ADDR` is the real client after the PROXY protocol —
  a hardcoded RFC1918 list would lock out an admin on a public address.
- **M1 — forwarded headers are no longer forgeable.** `X-Forwarded-Host` sends
  `$host` (no port) and `X-Forwarded-For` sends `$remote_addr` instead of
  `$proxy_add_x_forwarded_for`; appending to a client-supplied header lets
  anyone forge the address IceWarp logs and bans, and `real_ip` has already
  restored the true client.

- **`iptables-services` was installed and iptables still was not there.** The
  transaction succeeded (`Installed: iptables-services-1.8.10-11.el9.noarch`)
  and the script immediately failed `iptables is still missing after the
  install`, because on RHEL/Rocky 9 that package ships **only the unit files** —
  the binary comes from `iptables-nft` (which `Provides: iptables`). The check
  was for the RPM, not for the tool. Fixed by installing
  `(iptables-nft iptables-services)` from `SEC_FIREWALL_PKGS`, retrying once
  with `(iptables iptables-services)` for builds that name it differently, and
  verifying the binary itself afterwards.
- **`/usr/sbin` is not always on `PATH`.** `command -v iptables` can miss a
  binary that is present, which looks identical to a missing package.
  `_iptables_bin` / `_iptables_save_bin` try `PATH` first and then `/usr/sbin`,
  `/sbin` and `/usr/bin`, and every call site uses the absolute path they
  return.
- **Changing a Web port restarted the whole mail suite.** The step ran
  `icewarpd.sh --stop` + `--start`, which drops SMTP, IMAP and POP3 for about a
  minute to change two numbers that only affect the control service.
  `_icewarp_restart_web` now runs `icewarpd.sh --restart control` and nothing
  else, then **proves** it: the new ports must come back and the SMTP/POP3 PIDs
  must be unchanged, reported as
  `[OK] Web service restarted on its own - SMTP and POP3 kept running.` If the
  build ignores the targeted form, the run says so and falls back to a full
  restart, so the log never claims a control-only restart that did not happen.

- **The script assumed iptables exists. On Rocky 9 it does not.**
  `_fw_close_internal_web` returned a warning when the binary was missing, so
  menu 8 completed with IceWarp still listening on `0.0.0.0:8080` and
  `0.0.0.0:8443` — reachable from the network without Nginx or ModSecurity in
  front of them (live, `icemail3`, 2026-11-22). This is the same class of bug
  as the firewalld version before it: a hard requirement treated as a warning.

  The step now owns the whole dependency chain:

  ```text
  [INFO] iptables is not installed. Installing iptables-services...
  [OK] 8080/tcp dropped from outside (loopback still allowed).
  [OK] 8443/tcp dropped from outside (loopback still allowed).
  [OK] Firewall rules verified.
  [OK] iptables rules applied and saved.
  [OK] iptables.service enabled and started - rules persist.
  ```

  `iptables-services` is the one right package on RHEL/Rocky 9: it Requires
  `iptables` and owns the unit that reloads the saved file at boot. The install
  goes through the existing `_dnf_install_pkgs` transaction (weak deps off,
  stdin `/dev/null`, timeout, signature decided from the keyring) and the
  binary is then **verified** with `command -v` rather than trusting dnf.
- **`systemctl enable --now` only runs after a successful save.** `--now`
  performs an `iptables-restore`, so running it after a failed save would
  reload an older file and silently wipe the rules that were just added.
- **The firewall check is the command the operator would type.**
  `iptables -L INPUT -v -n | grep -E 'dpt:(8080|8443)'` must list both ports.
  Otherwise the run prints `[FAIL] Rules missing.` and
  `[FAIL] Firewall rules failed to apply. IceWarp is exposed.` and returns 1,
  so menu 8 stops **before** configuring Nginx.
- **CSF is no longer consulted by menu 8.** It is not installed on these
  servers yet; it arrives in menu 13 and builds its ruleset from the live
  iptables state, so these rules are picked up then rather than raced with. The
  only remaining CSF-shaped behaviour is passive: an INPUT policy that is
  already DROP/REJECT means the ports are closed and nothing is added.
- **`_dnf_install_pkgs` is now the one dnf transaction.** It was split out of
  `_dnf_install_build_pkgs` so the firewall install cannot quietly grow its own
  copy of the safety flags (`--setopt=install_weak_deps=False`, `</dev/null`,
  `timeout`), which is how the earlier firewalld path drifted.

- **The close-the-ports step depended on firewalld, which these servers do not
  have.** `_fw_reject_internal_web` called `firewall-cmd`; on `icemail3` that
  is `command not found`, so the step returned 10 (a warning) and menu 8
  carried on **with IceWarp still reachable on `0.0.0.0:8080/8443`** — a way
  around Nginx and ModSecurity. Replaced by `_fw_close_internal_web`, which
  uses iptables directly, the way CSF (menu 13/14) does:

  ```text
  iptables -A INPUT -p tcp --dport 8080 ! -i lo -j DROP
  iptables -A INPUT -p tcp --dport 8443 ! -i lo -j DROP
  ```

  `! -i lo` is what keeps the proxy working: Nginx connects over loopback and
  the rule never touches it. Three guards run before anything is appended — the
  chain must be readable, an INPUT policy of DROP/REJECT (CSF's own state)
  means the ports are already closed and nothing is added, and the syntax is
  dry-run on a throwaway chain first. `-C` is checked first, so re-running menu
  8 never stacks duplicates. Rules are persisted via `iptables-save` when a
  known path exists (with a `.agent-bak` copy taken first); with CSF installed
  nothing is written, because CSF rebuilds the chain at boot and 8080/8443 are
  not in `TCP_IN`.

- **The `:8443` URL warning was measuring the wrong thing, and is now fixed at
  the source.** Two separate problems:
  1. `_url_port_check` curled IceWarp *directly* on `127.0.0.1:8443`, so the
     request carried `Host: 127.0.0.1:8443` and IceWarp echoed that host back —
     a scary `[WARN] IceWarp still writes :8443` on a deployment that was
     working. It now calls through Nginx with
     `--resolve <webmail>:443:<bind-ip>`, i.e. the question a browser asks, and
     labels the direct-hop fallback as possibly being an artefact of the probe.
  2. The vhost sent `Host $http_host`, which carries a port whenever the client
     has one. It now sends `Host $host` — the bare hostname — so IceWarp never
     learns a port and never writes one.

  This deliberately does **not** add `sub_filter`, `proxy_redirect` or
  `Accept-Encoding ""`. Those rewrite IceWarp's own responses (documented
  earlier as breaking its SPA), and they would be fixing a symptom of a header
  the proxy controls.

- **Proxy-first no longer tries to bind IceWarp to loopback. It uses the
  firewall instead.** Three approaches had now been tried on live servers and
  two are dead: `webserver.dat` `<IP>` was ignored (with and without
  `<IPNOT>`), and the global `C_System_Services_BindIPAddress=127.0.0.1` was
  honoured but applies to *every* service, so mail went to loopback.
  `servicebind.dat` was meant to be the per-service override and this build
  ignores it for mail — with lowercase **and** with the console's capitalised
  names. IceWarp exposes no per-service bind for the Web service, so the
  binding is no longer fought at all:

  ```text
  IceWarp   ->  0.0.0.0:8080 and 0.0.0.0:8443   (Web, every address)
  Nginx     ->  <private>:80 and <private>:443  (public, TLS + ModSecurity)
  Firewall  ->  rejects 8080 and 8443 from outside; loopback untouched
  Mail      ->  0.0.0.0:25/143/993, because the global bind stays EMPTY
  ```

  `_icewarp_move_web_ports` replaces `bind_icewarp_web_to_loopback`: it clears
  the global bind (verified), sets the two ports, restarts **only when they
  changed**, writes the port file immediately, and confirms `0.0.0.0:8080` and
  `0.0.0.0:8443` are listening. `_icewarp_servicebind_content/_file/_write/
  _restore` and the whole mail-guard overlay are gone — with the global bind
  empty there is nothing to override.

- **`_fw_reject_internal_web` closes 8080/8443 without breaking the proxy.**
  Permanent rich rules (`rule family="ipv4" port port="8080" protocol="tcp"
  reject`, and 8443), then `--reload`, then a runtime `--query-rich-rule` per
  port. firewalld does not filter loopback, so Nginx keeps reaching IceWarp.
  No firewalld ⇒ `[WARN]` and continue (rc 10). A rule that cannot be applied ⇒
  rc 1 and menu 8 stops **before** configuring Nginx, because leaving IceWarp on
  8080/8443 unclosed would expose it.

- **The one real cost is reported, not hidden.** IceWarp builds absolute URLs
  from its Web port, so on 8443 it emits `https://host:8443/...` unless the
  console's **SmartDiscover public URLs** are set — and the browser then follows
  those cross-origin, which is the original CORS failure. `_url_port_check`
  fetches the login page once Nginx is up, prints `[WARN]` with the exact console
  path when it sees `:8443`, and never fails the run: the proxy is correct
  either way and only the operator can change that setting.

- **Cancelling menu 8 now restarts Nginx.** `_icewarp_move_web_ports` returns 2
  when the prompt is declined, and IceWarp — untouched — means the previous
  vhost can serve again. Previously a cancel left the site down.

- **Nginx backend port now follows IceWarp's real ports (menu 8 / 12).**
  `configure_nginx` reads the live Control HTTP/HTTPS ports through `tool.sh`
  before writing the upstream and the console hop; the saved
  `icewarp_web_port.conf` is only the fallback. Menu 8 writes that file as soon
  as the port writes are verified (`iw_tool_set_verified`), so a later failure
  (mail guard, wildcard 443) no longer leaves it saying 8080/8443 while IceWarp
  is on 80/443. A rejected port write fails up front and clears the global bind.
- **Menu 8 no longer leaves Nginx stopped** when the IceWarp prompt is cancelled
  or the bind fails before IceWarp moves to 80/443.
- **Mail guard:** mail ports are polled together with 80/443 (no false trip on
  a slow start), and only an IPv4 wildcard counts — `[::]:25` no longer hides
  IPv4 mail on loopback. Guard messages now state the real end state.
- **The one-time `nginx.conf`/vhost `.agent-bak` is kept.** Per-run rollback
  copies are now `.agent-prev`; before, the stream writer overwrote and then
  deleted the original pre-agent backup.
- **`servicebind.dat` service names are case-sensitive — the mail rows were
  being ignored.** The overlay was written with `smtp`, `pop3`, `imap`, … while
  the console's own rows are `Control` and `ControlSSL`. IceWarp silently
  matched nothing, ignored every mail row, and applied the global `127.0.0.1`
  bind to 25/143/993 — so mail went to loopback and the guard had to undo the
  whole step (live, `iceauto2`, 2026-11-21). The names are now the capitalised
  ones the console uses:

  ```text
  SMTP;0.0.0.0;25;;0;            SMTPS;0.0.0.0;465;;0;
  POP3;0.0.0.0;110;;0;           POP3S;0.0.0.0;995;;0;
  IMAP;0.0.0.0;143;;0;           IMAPS;0.0.0.0;993;;0;
  ```

  The flow, the guard and the verification were correct and are unchanged —
  the guard is what kept that run from becoming a mail outage.

- **The guard now prints the table IceWarp actually rejected.** It used to print
  the template it had hoped to write, which is identical to any wrong table and
  therefore proved nothing. It now snapshots the file **before** restoring the
  backup and prints those lines, with the path — so a case mismatch, a CR byte
  or a truncated copy is visible in the log instead of having to be guessed.

- **Menu 8 could fall through to Nginx without touching IceWarp.** If the
  `Move IceWarp Web to 127.0.0.1:443?` prompt was declined — or simply timed out
  after 120 s — `bind_icewarp_web_to_loopback` printed `Cancelled` and returned
  **0**, which `action_web_ports` read as success. The run then went on to
  `configure_nginx` with IceWarp still on `0.0.0.0:443`, so it failed on a
  wildcard listener and told the operator to **run 8) Proxy-First** while
  already running 8 (live, `iceauto2`, 2026-11-21). Cancelling now returns a
  distinct code, and menu 8 stops with `Nginx was NOT started; it stays as it
  was.` — never a failure and never a half-configured proxy.

- **Menu 8 verifies loopback itself before it configures Nginx.** Even when the
  bind reports success, `action_web_ports` re-checks `127.0.0.1:80` and
  `127.0.0.1:443` and aborts with the actual listener lines if either is
  missing. That is the second line of defence behind the bind's own check.

- **No more "Run '8) Proxy-First'" while menu 8 is running.** `configure_nginx`
  printed that hint from inside the very step it was recommending; it now
  detects the proxy-first caller (`PROXY_FIRST_ACTIVE`) and says what actually
  went wrong instead — `IceWarp is on 8443, not 443 - the bind did not take
  effect`, or `the bind reported success but the listener is still wildcard`.

- **The Web bind is now the global `C_System_Services_BindIPAddress`, and mail is
  protected by `servicebind.dat`.** `webserver.dat` was the wrong lever and is
  no longer touched. Two attempts failed on live servers: `<IP>127.0.0.1</IP>`
  alone, then the console's own `<IP>127.0.0.1</IP>` + `<IPNOT>1</IPNOT>` pair —
  both were written successfully and IceWarp still bound `0.0.0.0:80` and
  `0.0.0.0:443` (`iceauto2`, 2026-11-21).

  What the console's *All Services* dropdown actually changes is the global
  property, and that is honoured. The reason it was avoided before — it puts
  SMTP/IMAP/POP3 on loopback and takes mail down — was real, but the cause was
  the missing override, not the global bind itself. `servicebind.dat` supplies
  it: an explicit address per service that wins over the global value.

  The flow is now: **stop IceWarp first** (it rewrites its own config files as
  it shuts down, so `servicebind.dat` must be written while the server is
  already down), write the overlay, set the ports and the global bind through
  `tool.sh`, start again, then verify. If `tool.sh` refuses to write without a
  running server, the run starts IceWarp once, retries the same three writes
  and restarts — rather than reporting a failure the operator would have to
  chase.

  ```text
  Control;0.0.0.0;32000;;0;      ControlSSL;0.0.0.0;32001;;0;
  SMTP;0.0.0.0;25;;0;            SMTPS;0.0.0.0;465;;0;
  POP3;0.0.0.0;110;;0;           POP3S;0.0.0.0;995;;0;
  IMAP;0.0.0.0;143;;0;           IMAPS;0.0.0.0;993;;0;
  ```

  The previous table is kept once as `servicebind.dat.agent-bak`.

- **A mail guard runs before any Web success is claimed.** If 25/143/993 are not
  wildcard-bound after the restart, the overlay was ignored: the backup table is
  restored, the global bind is cleared, IceWarp is restarted again, mail is
  re-checked, and the run fails with the expected table printed. An unfinished
  proxy is recoverable in a minute; a silent mail outage is not.

- **Removed the whole `webserver.dat` path**: `_icewarp_webserver_dat`,
  `_icewarp_webserver_bind`, `_icewarp_webserver_ok` and
  `_icewarp_set_webserver_bind` are gone, along with the `<IP>`/`<IPNOT>`
  rewriting, its two awk passes and its backup file. That file is never opened.

- **Documentation drift after the proxy-first rewrite — corrected.** `handoff.md`
  (the post-compaction source of truth) still said *"Nginx terminates TLS,
  proxying to `http://127.0.0.1:8080`. Never reintroduce `proxy_pass
  https://…:8443`"* — the exact instruction that would have reverted the CORS
  fix. It now describes the real design: Nginx proxies over **TLS to
  `127.0.0.1:443`**, with plain HTTP as the announced fallback only.

  The same pass fixed `README.md`:
  - menu 8 was still called *Switch Web Ports* and described as moving IceWarp
    to 8080/8443 — it is **Configure Proxy-First Mode** and binds 80/443 to
    loopback;
  - the traffic diagram and the `upstream` snippet pointed at 8443;
  - the **SmartDiscover pre-flight section documented a feature that no longer
    exists** (`check_icewarp_smartdiscover` → 0 hits, `SMARTDISCOVER_CHECK` →
    0 hits). It is replaced by a note explaining why the check was removed;
  - the console-SNI diagram and the Remote-Config paragraph pointed at 8443.

- **"Require SSL" advice is now derived from the backend, not hardcoded.**
  `configure_nginx` printed `UNCHECK 'Require SSL'` unconditionally, which in
  proxy-first mode tells the operator to weaken a hop that really is TLS — and
  contradicted both `CLAUDE.md` and `README.md`. It now prints **CHECK** when
  proxying to `https://`, and **UNCHECK** only on the plain-HTTP fallback where
  the flag causes the original 301 storm.

- **`<IPNOT>1</IPNOT>` is required, not decorative.** With `<IP>127.0.0.1</IP>`
  alone IceWarp ignored the address and bound `0.0.0.0` on both 80 and 443
  (live, 2026-11-17), so Nginx could not start at all:

  ```
  nginx: [emerg] bind() to 172.31.9.94:80 failed (98: Address already in use)
  ```

  The console always writes the pair, so `_icewarp_set_webserver_bind` now has
  two passes: pass 1 rewrites every `<IP>` element (all the spellings listed
  above), pass 2 places `<IPNOT>1</IPNOT>` immediately after each one — reusing
  the next line when the tag is already there, correcting an
  `<IPNOT>0</IPNOT>`, and inserting it with the same indentation when it is
  missing. Comments are skipped in both passes and in the reader, so a
  commented example is never mistaken for the live address.
  `_icewarp_webserver_ok` verifies address *and* tag, so a file that already has
  the right `<IP>` but no `<IPNOT>` (exactly the state a retry meets) is still
  rewritten instead of being reported as "already set".

- **A failed rebind no longer tries to start Nginx.** If IceWarp comes back on
  `0.0.0.0`, the run prints `[FAIL] IceWarp did not bind to loopback.` and
  `[FAIL] Nginx will not be started to avoid conflict.` and stops, instead of
  producing a page of `bind() failed (98: Address already in use)`. IceWarp is
  serving 80/443 directly in that state, so webmail stays reachable while the
  cause is fixed.

- `configure_nginx` also refuses up front when port 80 is wildcard-bound by a
  process that is not Nginx, names the owner, and points at menu 8.

- **Nginx no longer owns port 80 on every address - the reason IceWarp's
  control process died.** A stock `nginx.conf` ships `listen 80 default_server;`
  (plus `listen [::]:80 default_server;`), and that socket answers `127.0.0.1:80`
  as well. IceWarp could not bind its Web service there, failed with "Address
  already in use", aborted control - and 443 went down with it. Live proof:
  `ss` showed Nginx on `0.0.0.0:80` and no `127.0.0.1:80` at all.

  `_nginx_sanitize_port80` re-points every wildcard port-80 listener at the
  primary address, comments out a second wildcard listener in the same server
  block and drops `default_server` (the IceWarp vhost owns it), keeping
  `<file>.agent-bak`. `<IP/>`, `<IP />`, `<IP></IP>`, `<IP>0.0.0.0</IP>`, an
  element with attributes and a multi-line value are all rewritten by
  `_icewarp_set_webserver_bind`. An address-qualified listener is left alone, a
  commented one is not a listener, and the note the rewriter leaves behind never
  repeats the original directive - so a check for an unqualified `listen 80`
  cannot find one inside a comment either. `nginx -T` is re-checked after the
  start and a leftover wildcard listener fails the run.

- **The order changed: Nginx releases port 80 BEFORE IceWarp restarts.** *Menu
  8* now sanitises the configuration, stops Nginx, clears the global bind, sets
  the ports, stops IceWarp, rewrites `<IP>`, starts IceWarp, then writes the
  vhost and starts Nginx. A reload cannot relabel an already-bound wildcard
  socket, so `configure_nginx` also stops a running Nginx while it still holds
  `0.0.0.0:80`.

- **The global `C_System_Services_BindIPAddress` is cleared, not just avoided.**
  A leftover `127.0.0.1` there put SMTP/IMAP/POP3 on loopback, so mail was
  unreachable from outside. The empty value is written and verified, with
  `0.0.0.0` as the fallback when the build refuses an empty one.

- **The final verification is the five-listener contract, checked exactly:**
  Nginx on `<primary>:80` and `:443`, IceWarp control on `127.0.0.1:80` and
  `127.0.0.1:443`, mail wildcard-bound on 25/143/993 - and the owning process is
  checked too (`_port_owner_on`), because "the address is listening" is not
  "the right process is listening". Any mismatch prints `[FAIL]` per listener
  plus the whole `ss -lntp`, never a warning.


- **The Web bind is written where the console writes it: `webserver.dat`.**
  IceWarp has no `tool.sh` property for the Web *address* — `Control_Port` and
  `Control_SSLPort` are ports only — and `servicebind.dat` carries just the
  extra console ports (32000/32001), never the primary 8080/8443 rows. The
  console itself edits `<root>/config/webserver.dat`, turning `<IP/>`
  ("All Available") into `<IP>127.0.0.1</IP>`, so the script now does exactly
  that.

  `bind_icewarp_web_to_loopback`, in this order:
  1. reads and logs `Control_Port`, `Control_SSLPort` and the global
     `C_System_Services_BindIPAddress` (read-only — it binds SMTP/IMAP/POP3 to
     loopback and already broke mail once);
  2. stops before any change when `webserver.dat` has no `<IP>` element;
  3. sets the ports to 80/443 **through `tool.sh`**;
  4. stops IceWarp, so nothing can rewrite the XML on the way down, rewrites the
     `<IP>` element while it is down, and starts IceWarp again;
  5. verifies `127.0.0.1:443`, the mail ports, and that nothing holds
     `0.0.0.0:443`.

  `_icewarp_set_webserver_bind` rewrites `<IP/>`, `<IP />`, `<IP></IP>`,
  `<IP>0.0.0.0</IP>`, an element with attributes, and a value that spans several
  lines; comments are skipped, so a commented example is never mistaken for the
  real element. The file is written through its inode (`cat > file`), so owner,
  mode and SELinux context survive, the output is LF-only, and the original is
  kept once as `webserver.dat.agent-bak`.

  Removed with this change: the per-service property hunt
  (`_icewarp_control_bind_prop` and `ICEWARP_CONTROL_BIND_PROP`), the
  `system.dat` fallback (`_icewarp_set_in_system_dat`) and
  `_iw_set_raw_verified`. No agent build ever appended rows to
  `servicebind.dat` — the old editor rewrote the address field of an existing
  row — so there is nothing to revert, and that file is neither read nor written.

- *(superseded by the entry above)* **The bind editor was port-driven and
  format-agnostic.** The previous
  patch assumed `servicebind.dat` used inline `IP=…;Port=…` fields and looked
  for the rows of 80/443 — both wrong on the live server, where the Control
  service runs on **8080/8443** and the file has its own layout.

  `bind_icewarp_web_to_loopback` now:
  1. reads the *current* ports from this build (`iw_tool_get` on the
     discovered Control properties, falling back to 8080/8443);
  2. rewrites **only the address field** of the rows that mention those
     ports — the row is found by its port token, and the first address-like
     token (IPv4, `<All Available>`, `All Available`, `ANY`, `*`, `0.0.0.0`)
     becomes `127.0.0.1`. Delimiters, column order and every other byte stay
     untouched, so a `|`- or tab- or space-separated table all work;
  3. then moves the ports to 80/443 and re-applies the edit to 80/443 rows
     when the tool has already created them;
  4. restarts and verifies.

  Rows already on `127.0.0.1` count as success. When a matching row has no
  address field, or no row mentions the current ports, **nothing is written**:
  the run prints those exact lines (`_icewarp_dump_port_lines`) and stops, so
  the layout can be handled without guessing.

- **The table is looked up by its real path first**
  (`config/default/servicebind.dat`, then `config/servicebind.dat`) before any
  grep, and our own `*.agent-bak` / `*.agent.*` copies are excluded.

- **The Web bind no longer uses the global property — it broke mail.**
  `C_System_Services_BindIPAddress` binds SMTP/IMAP/POP3 to loopback, so
  `bind_icewarp_web_to_loopback` stopped using it and now scopes the Control
  service with its own row in the Service IP Addresses table (the table the
  console shows with the 32000/32001 rows): `IP=127.0.0.1`, `Port=443`,
  `SSL=Yes`. The file is located with
  `grep -rl --exclude='*.agent-bak' -- '32000' /opt/icewarp/config` and a
  `*.agent-bak` copy is kept before writing.

  The row is rewritten only when the file uses inline `IP=…;Port=…;SSL=…`
  fields; anything else stops with
  `[FAIL] Cannot find IceWarp's per-service bind config` plus the grep command
  and touches nothing — system.dat is never edited blind. Ports (80, then 443)
  are written only after the row exists, so IceWarp cannot grab 80/443 on every
  address and collide with Nginx.

  *(The `servicebind.dat` row handling described in this entry was later
  replaced by the `webserver.dat` `<IP>` edit at the top of this section; the
  rule that the global property must never be written still stands.)*

- **Primary-IP detection is universal, with no cloud branches.**
  `nginx_bind_ip()` uses the default-route source
  (`ip -4 route get 1.1.1.1`, field 7) and nothing else — no ipify, no
  AWS/Azure/GCP special cases. The stream block and the port-80 server bind it,
  which keeps `127.0.0.1:80` and `127.0.0.1:443` free for IceWarp.

- **The three-layer contract is verified after the vhost is written:**
  `127.0.0.1:443` listening (IceWarp), `0.0.0.0:25` listening (mail), and
  **nothing** on `0.0.0.0:443`. A wildcard listener there fails the run with the
  `ss` command to check.

### Changed

- **Proxy-first, as verified on the live server — one action, fixed restart
  order.** *Menu 8* now writes `Control_Port=8080`, `Control_SSLPort=443` and
  `BindIPAddress=127.0.0.1`, restarts IceWarp, waits 3 s, stops Nginx, writes the
  vhost and stream block, and starts Nginx again. IceWarp answers on
  `127.0.0.1:443`, Nginx on the **private** address `:443` and proxies to
  `127.0.0.1:443`.

  Because 443 is the default HTTPS port, IceWarp stops appending `:8443` to its
  absolute URLs — that is the CORS fix, and it needs no response rewriting.
  Verified afterwards: `127.0.0.1:443` listening, the ports persisted to
  `config/icewarp_web_port.conf`, and ports 25/143/993 still listening (a
  missing mail port is reported as a `[WARN]`, never acted on).

  1–2 minutes of downtime are accepted by design. There is no rollback and no
  SmartDiscover pre-flight any more: `check_icewarp_smartdiscover` and its three
  helpers were deleted, and the old 8080/8443 port mover is gone.

- **Nginx binds the private address instead of the public one.**
  `nginx_bind_ip()` returns the default-route source (`ip route get 1.1.1.1`).
  A cloud public IPv4 is 1:1 NAT and unbindable (`EADDRNOTAVAIL`), and the
  private address is what the provider delivers traffic to. The stream block and
  the port-80 server bind it; `NGINX_LISTEN_IP` overrides.
### Added

- **Proxy-first mode: IceWarp's Web service on 127.0.0.1:443.** IceWarp derives
  its absolute URLs from the port its Web (Control) service is bound to, so on
  8443 every URL carries `:8443` and no header or rewrite can hide it — the
  origin of the CORS/301 storm. `configure_icewarp_ports` moves **only that
  service** to `127.0.0.1:443`, which makes IceWarp emit port-free URLs, and
  Nginx takes the public 443. The per-service bind is the same setting as the
  console's System → Services → Web → "listen on IP" dropdown; the GLOBAL
  `C_System_Services_BindIPAddress` is never used, because it moves
  SMTP/IMAP/POP3 to loopback and takes mail offline. Reached from
  `Switch Web Ports → 3) Proxy-first`.

  The property name is resolved at run time — `ICEWARP_WEB_BIND_PROP=<name>`
  overrides it, otherwise known candidates are tried and finally the build's own
  `display system` list is harvested for a control/web property mentioning
  bind/listen — and every candidate is confirmed by a read-back before use.
  The move is verified twice: after the write (read-back) and after the restart
  (`127.0.0.1:443` present, **no** `*:443`, and mail ports 25/143/993 still
  listening). Any failure rolls both properties back, restarts IceWarp, and
  reports what was restored. On success the port is persisted to
  `${AGENT_DIR}/config/icewarp_web_port.conf` so later runs do not fall back to
  8443.

- **`configure_nginx` knows where IceWarp listens and refuses impossible
  layouts.** `nginx_bind_ip()` picks the local address traffic actually arrives
  on (default-route source, `NGINX_LISTEN_IP` overrides) because a cloud public
  IPv4 is NAT and `listen <public-ip>:443` fails with EADDRNOTAVAIL. The stream
  block now binds that address instead of `*:443`, and the pre-flight refuses to
  write a vhost when something already holds `*:443` (Nginx could not bind) or
  when IceWarp is on 443 with no specific address to bind. `install_nginx`
  prints the mandatory "ensure IceWarp is bound to 127.0.0.1:443 and not *:443"
  warning.

- **SmartDiscover pre-flight — Configure Nginx refuses to write a vhost against
  URLs nobody can reach.** A transparent proxy forwards IceWarp's own absolute
  URLs, so those must already be the public origin; when SmartDiscover still
  says `http://` or `:8080`/`:8443`, the browser is sent somewhere the firewall
  blocks and the old 301/CORS storm returns. `check_icewarp_smartdiscover` runs
  first in `configure_nginx`, reads `<base href="...">` from the loopback
  listener (`https://127.0.0.1:8443/admin/` or `/webmail/`, then the HTTP port,
  only on ports that are actually listening), and decides:
  correct → `[OK]` and continue; `http://` or an internal port → `[FAIL]` with
  the console path and a y/N prompt; no `<base>` at all → `[WARN]` and the same
  prompt. The default answer is **No**, and the abort happens before `mkdir`, so
  nothing on disk changes. A single keypress is read through `read_one_key`
  (mouse reporting suspended, 120 s timeout), never a raw `read`. Base parsing
  tolerates single/double quotes, any attribute order, uppercase tags and
  newlines; a correct scheme on the wrong host is reported as a warning.
  `SMARTDISCOVER_CHECK=0` skips the probe.

- **15) Configure RPC Access (Domain & IPs) — the console settings are now
  editable in the TUI.** `action_configure_rpc` shows the current console DNS
  name and the current trusted networks, prompts for both (the address list is
  comma separated), validates them — a hostname must look like a hostname and
  every address must look like an IP or CIDR — writes
  `${AGENT_DIR}/config/console_sni.conf` and
  `${AGENT_DIR}/config/admin_ips.conf`, then calls `configure_nginx` and prints
  `[OK] RPC Access updated. Console Domain: <domain>, Allowed IPs: <ips>`.
  Empty input keeps the current value; Esc cancels without writing anything.
  No RPC setting has to be created or edited by hand any more.
  The menu grows to 17 items (System is 15, Quit is 16).

- **Comma-separated address lists are accepted everywhere.** `admin_ips_save`
  splits on commas and writes one CIDR per line, and `admin_ips_list` also
  splits on commas, so a hand-edited file keeps working.

- **Remote Console routed by SNI on port 443 — no extra public port.**
  The console speaks raw TCP, which the HTTP core cannot proxy. Instead of
  exposing a second port, `install_nginx` now builds with
  `--with-stream --with-stream_ssl_module --with-stream_ssl_preread_module` and
  `configure_nginx` writes a managed `stream { }` block into `nginx.conf`
  (between `# BEGIN/END IceWarp RPC stream` markers, replaced in place):

  ```nginx
  geo $admin_ip { default 0; 127.0.0.1 1; 192.168.75.0/24 1; }
  map "$admin_ip:$ssl_preread_server_name" $icewarp_route {
      "1:<console-sni>" 127.0.0.1:10444;
      default           127.0.0.1:10443;
  }
  server { listen 443; ssl_preread on; proxy_protocol on; proxy_pass $icewarp_route; }
  server { listen 127.0.0.1:10444 proxy_protocol; proxy_pass 127.0.0.1:8443; }
  ```

  The console branch requires **both** a trusted source IP (geo) and the
  dedicated console SNI; everything else goes to the webmail path. The console
  hop consumes the PROXY header and forwards raw TCP to IceWarp 8443.

- **Webmail keeps full ModSecurity coverage.** The vhost no longer listens on
  public 443; it is `listen 127.0.0.1:10443 ssl proxy_protocol;` with
  `set_real_ip_from 127.0.0.1; real_ip_header proxy_protocol;`. Every webmail
  request therefore still passes through the HTTP server and the CRS, with the
  genuine client IP restored from the PROXY protocol.

- **`${AGENT_DIR}/config/` is persistent.** It holds `console_sni.conf` (the
  console DNS name) and `admin_ips.conf` (trusted admin networks), so
  `cleanup()` was extended with `! -name 'config'`.

- **ModSecurity cannot inspect the console hop** (Layer-7 WAF vs Layer-4
  stream). Documented in the generated `stream` block, in `configure_nginx`, in
  `CLAUDE.md` §5.6 and in the README; the console is protected instead by the
  IP allow-list, the SNI match, the firewall and IceWarp's own authentication.

### Removed

- **The dedicated 4443 listener and its port setting.** The old
  `15) Set Custom Port for RemoteConfig`, `action_set_rpc_port`, the
  `rpc_port.conf` / `rpc_allow.conf` files and the CSF port injection are gone.
  Only 22/80/443 stay public. Menu slot 15 now hosts
  **Configure RPC Access (Domain & IPs)** instead.

### Fixed

- **On AWS/Azure/GCP the self-signed certificate named the private VPC address.**
  `ssl_self_signed` took `hostname -I | awk '{print $1}'`, which on a cloud
  instance is the VPC interface (`172.31.9.94`) rather than the address users
  reach. The vhost then served a certificate for an address nobody browses,
  so `https://icemail3.designhost.ir` failed with a name mismatch even after
  the certificate was trusted. It now asks the kernel for the default-route
  source address first, warns prominently when the address is private
  (`[WARN] You are generating an SSL certificate for a Private IP (...)`, with
  the pointer to `Manage SSL -> 3) Self-Signed Certificate (Custom Domain)`),
  and certifies the **public** address discovered by `public_ip_get` (route
  lookup, then ipify/ifconfig.me/icanhazip, 4 s each) while keeping the private
  one as a second SAN.

- **IP certificates carried no subjectAltName, so browsers rejected them**
  even when the address was right: current browsers ignore the CN as soon as a
  SAN extension exists and refuse a certificate that has none. The IP
  certificate now writes `subjectAltName=IP:<public>[,IP:<private>]`.

- **A hostname could end up with an IP certificate in front of it.** The vhost
  selection preferred domain certificates only in name, and
  `_ssl_apply_to_nginx` rewrote `ssl_certificate` to whatever had just been
  generated. Now: `configure_nginx` verifies each candidate with
  `ssl_cert_covers` (`openssl x509 -text`, SAN first, CN only when there is no
  SAN), prefers a domain certificate whose SAN actually covers the webmail
  host, prefers a **public** IP certificate over a private one, and prints the
  exact fix when only an IP certificate exists. `_ssl_apply_to_nginx` installs
  the hostname's own certificate when one exists, announces the substitution,
  and warns when the certificate being installed names a private address.

- **Fresh servers still died with `exit 130` (SIGINT) in the build-tool step.**
  Root cause: on a clean Rocky box the repository GPG key is not imported yet,
  so `dnf install` stops at `Importing GPG key 0x...: Is this ok [y/N]:`. stdin
  is bound to `</dev/null` (a prompt must never hang the TUI), the prompt reads
  EOF, and dnf aborts the whole transaction as **130** - nothing installed. The
  `--nogpgcheck` rescue never fired because it was gated on the log containing
  `GPG`, and dnf is a buffered Python process: killed mid-prompt it leaves an
  empty or truncated log. `_pkg_install_build_tools` now settles key trust
  **before** the transaction (`_dnf_repo_keys_import` runs `rpm --import` over
  `/etc/pki/rpm-gpg/RPM-GPG-KEY-*`; `_dnf_repo_keys_present` checks the keyring),
  so the prompt cannot appear at all. No trusted key at all means a verified
  transaction is impossible, so `--nogpgcheck` is applied up front and announced
  with the `rpm --import` remedy; a failed verified transaction still retries
  once, unconditionally, with `--nogpgcheck`, and `--allowerasing` is added when
  the log names a conflict. `DNF_NOGPGCHECK=1` remains the explicit opt-out, so
  signature verification stays ON by default and nothing is downgraded for the
  normal case.

- **dnf output was invisible while it mattered.** `tee` is block-buffered and
  dnf block-buffers too when its stdout is a pipe, so the pane and
  `dnf-build-tools.log` stayed empty until the transaction ended - and were lost
  entirely if the child was killed. The child now exports
  `PYTHONUNBUFFERED=1` and tees through `stdbuf -o0` (plain `tee` when `stdbuf`
  is absent), so the pane and the log are current line by line. A retry writes
  to `dnf-build-tools.log.retry`, so the first failure's evidence is never
  truncated.

- **The dnf transaction is now incapable of prompting or hanging.** On a fresh
  Rocky 9 install `-y` did not cover every question (GPG key import asks
  separately), and a prompt inside the TUI either blocked the menu or killed the
  child as **exit 130**. The build-tool install now always runs with
  `</dev/null` (a prompt gets EOF at once), `--setopt=assumeyes=1` alongside
  `-y`, and `timeout ${DNF_TIMEOUT:-300}`. Exit `124` is reported as a timeout
  (slow mirror), `130` as an interruption, each with the captured log tail.

- **GPG failures and package conflicts retry once, explicitly.** A log matching
  `GPG|public key|NOKEY|signature` retries with `--nogpgcheck` and warns that
  signatures will not be verified, naming the `rpm --import` remedy; a conflict
  retries with `--allowerasing` and warns that a package may be replaced.
  `DNF_NOGPGCHECK=1` opts out of signature checking from the first attempt.

- **Build tools were printed but never verified, so the build started without a
  compiler.** `install_modsecurity` / `install_nginx` ran an unchecked
  `stream_cmd dnf install …`; its output was then wiped by the next quiet
  `stream_cmd --keep 0`, and its exit status was ignored. On a fresh server the
  build proceeded with no `gcc`/`make`/`libtoolize` and died with
  `C++ compiler cannot create executables`, surfacing only later as
  `[FAIL] ModSecurity built, but libmodsecurity.so is MISSING!`.
  A shared `_pkg_install_build_tools` now: skips the transaction when every tool
  is already present; runs `dnf install -y --setopt=install_weak_deps=False`
  with `pipefail` so dnf's status (not `tee`'s) is returned; keeps the output in
  `/root/agent/tmp/dnf-build-tools.log`; **verifies `gcc g++ make libtoolize
  autoconf automake` with `command -v`**; and aborts the menu item with the log
  tail and the manual command when anything is still missing. A package conflict
  triggers one announced retry with `--allowerasing`.

- **`autoconf` was missing from `SEC_BUILD_PKGS`.** ModSecurity's `build.sh`
  needs `aclocal`/`autoreconf`; the list now has 15 packages.

- **Diagnostic listings were silently dropped** — `cmd | while read … do
  add_output_line …` runs the loop in a subshell, so every `add_output_line` was
  lost. All seven occurrences (bundle contents, `/usr/src/ModSecurity-nginx`
  listing, libmodsecurity listing, nginx build tree, `_nginx_log_tail`, and the
  new dnf log tail) now use process substitution `< <(cmd)` so the buffer is
  actually updated.

- **A build-tool install that fails now stops the menu item**, instead of
  producing a partially built tree that reports "libmodsecurity.so is MISSING".

- **`nginx -t` failure: `add_header` inside a server-level `if`.** nginx rejects
  `add_header` in a server-level `if` (`[emerg] "add_header" directive is not
  allowed here`), which broke the whole configuration and took the server down.
  The CORS headers and the `if ($request_method = OPTIONS)` preflight are now
  generated **inside `location /`**, where `add_header` in an `if` is legal; the
  preflight repeats the headers explicitly because `add_header` does not inherit
  into `if`. The port-80 server uses server-level `add_header` with a bare
  `return 308` (no `if`).

- **The vhost is now backed up and rolled back.** Before `icewarp.conf` is
  rewritten it is copied to `icewarp.conf.agent-bak`; if `nginx -t` rejects the
  result, the previous vhost is restored alongside `nginx.conf`, so a bad vhost
  can no longer leave nginx down across a restart. The backup is removed after a
  successful reload.

- **CORS error on `icewarpapi/`: the port-80 redirect was a 301 with no CORS
  headers.** The API call is issued as `http://<host>/icewarpapi/` even from an
  HTTPS page, so it lands on the port-80 server. Two defects compounded:
  `return 301` let the browser rewrite POST into GET, and the 3xx carried no CORS
  headers, so the browser refused to follow a cross-origin redirect and reported
  the failure as CORS. It is now `return 308` (method and body preserved) with
  `Access-Control-Allow-Origin $http_origin` and
  `Access-Control-Allow-Credentials true`.

- **CORS handling on the webmail vhost.** `OPTIONS` preflights are answered
  locally with `204` instead of being forwarded to IceWarp (which 404s them and
  fails the preflight), the preflight repeats every header because `add_header`
  inside `if` does not inherit, and the caller's `Origin` is echoed rather than
  `*` — a wildcard is rejected by browsers on credentialed requests, which would
  have broken the very requests this fixes. `Vary: Origin` is set. Disable with
  `WEBMAIL_CORS=0`.

- **`proxy_redirect` catch-all.** IceWarp's redirects are now reduced to the
  public origin for any scheme and any port:
  `proxy_redirect ~^https?://[^/]+(:\d+)?(/.*)$ $scheme://$host$2;` after the
  specific `:8080` / `:8443` rules.

- **The port-80 CORS headers follow `WEBMAIL_CORS`**, so disabling CORS leaves
  no stray headers behind.

- **CORS errors and asset 301s: the backend is now reached over TLS.**
  Proxying to IceWarp's plain `8080` port made every request look insecure, so
  IceWarp answered `/admin/apicss`, `/admin/framework.js` and `icewarpapi/` with
  **301s to its own `https://…:8443` origin**. Those cross-origin redirects are
  what the browser reported as a CORS failure, and no amount of response
  rewriting fixes a redirect the client follows to another origin. The upstream
  is now `https://127.0.0.1:8443` with `proxy_ssl_verify off` (self-signed cert,
  loopback-only hop) and `proxy_ssl_session_reuse on`. The `sub_filter` and
  `proxy_redirect` rules stay as a second line of defence.

- **Automatic fallback if 8443 is not listening.** Writing an HTTPS upstream
  against a dead port would answer 502 for every page, so `configure_nginx`
  probes the port first, warns, and falls back to `http://127.0.0.1:8080`
  (pointing at *Switch Web Ports*) instead of breaking the proxy.

- **`X-Forwarded-Ssl` and `X-Url-Scheme` removed.** They only existed to
  compensate for IceWarp believing the request was insecure; now that the hop
  speaks real TLS they are dead weight. `X-Forwarded-Proto` is kept, because it
  still tells IceWarp the *client's* scheme for URL generation.

- **IceWarp's ports are single-sourced.** `IW_HTTP_PORT` / `IW_HTTPS_PORT` drive
  the upstream, the console stream hop and the messages, so they cannot drift.

- **CORS failure on `icewarpapi/` and 301s on every asset through the proxy.**
  IceWarp emits absolute URLs containing its **internal ports**
  (`http://host:8080`, `https://host:8443`). The previous blind
  `sub_filter 'http://' 'https://'` turned `http://host:8080` into
  `https://host:8080` — TLS on a plain-HTTP port — and left `:8443` URLs intact.
  The browser treated both as a foreign origin, so the API call failed with a
  CORS error and assets bounced through 301s. `configure_nginx` now replaces the
  whole origin, port included, for the public host, `127.0.0.1`, `localhost` and
  the server's LAN address, and rewrites redirects with
  `proxy_redirect ~^https?://[^/]+:(8080|8443)(/.*)$ $scheme://$host$1`.

- **`Host` no longer carries a port.** It is `$host` instead of `$http_host`, so
  IceWarp stops echoing a port into the URLs it generates; `X-Forwarded-Host`
  follows the same rule.

- **White login page / mixed content: `http://` URLs behind a TLS terminator.**
  The page returned `<base href="http://host/-.._._.--.._1791471461/admin/">`,
  and the browser blocked the resulting assets and API calls. Covered by the same
  origin rewrite, plus `http://$host/` for scheme-only leftovers.

- **`X-Forwarded-Port` advertised the internal port.** It was `$server_port`,
  which is **10443** on the webmail listener after the SNI refactor, so IceWarp
  built absolute URLs containing `:10443`. It is now the literal `443`.

- **`sub_filter` needs `--with-http_sub_module`** (not built by default) and an
  uncompressed body. The flag is now in the `./configure` line,
  `_nginx_has_sub_module` probes for it (an older binary degrades to a comment
  instead of failing `nginx -t`), and `Accept-Encoding ""` is sent upstream -
  without it the rewrite silently does nothing. `sub_filter_types` is limited to
  text types rather than `*`, so binary payloads cannot be corrupted.
  `WEBMAIL_HTTP_REWRITE=0` disables the whole rewrite.

- **Remote Config documented as end-to-end HTTPS.** The console hop forwards the
  still-encrypted stream to IceWarp's TLS listener on 8443; nginx never decrypts
  and never downgrades it, so the console cannot fall back to HTTP. Comments in
  the generated stream block and in the docs now state this explicitly.

- **Nginx could be left with a configuration it refused to load.** The generated
  `stream` block was written straight into the live `nginx.conf` and only then
  tested. On failure the broken file stayed on disk: nginx kept serving from
  memory, but the next reload, restart or reboot failed to start - taking 443,
  every site and the console offline. `_nginx_write_stream_routing` now backs up
  `nginx.conf` first and `_nginx_stream_rollback` restores it when `nginx -t`
  rejects the new content, reporting whether the restored file is itself valid.

- **A PROXY-protocol mismatch is rejected before it reaches nginx.**
  `_nginx_stream_matrix_ok` verifies that 443's sender setting and the two
  receivers (10443 webmail, 10444 console) agree, and fails with the exact
  mismatch (`webmail listener expects a PROXY header that 443 never sends`)
  instead of writing a config that breaks every connection. Both sides are
  generated from the single `STREAM_USE_PROXY_PROTOCOL` switch (default `1`) so
  they cannot drift apart.

- **Port 443 held by IceWarp is reported clearly.** If another process still
  owns 443 (`Switch Web Ports` not run), nginx cannot bind and silently fails to
  start, which looks like `ERR_CONNECTION_TIMED_OUT` on everything.
  `configure_nginx` now names the holding process and points at menu 8.

- **`proxy_connect_timeout 10s` on the public 443 listener**, so a dead backend
  fails fast instead of waiting out the 60-second default.

### Changed

- **Webmail now proxies to IceWarp over TLS (`https://127.0.0.1:8443`).**
  Proxying to plain 8080 made IceWarp treat every request as insecure and answer
  with `301`s to its own HTTPS origin, which is what produced the redirect loops
  and the CORS failures. `proxy_ssl_verify off` accepts IceWarp's self-signed
  certificate; the hop never leaves loopback. If nothing listens on 8443 the
  generator warns and falls back to `http://127.0.0.1:8080`.

- **The webmail vhost now uses the certificate for the WEBMAIL hostname.**
  It was serving `self-signed-console.designhost.ir` while users browsed
  `icemail2.designhost.ir`, so every visit hit a name mismatch. A new
  `webmail_domain_get` resolves the name (`WEBMAIL_DOMAIN` →
  `${AGENT_DIR}/config/webmail_domain.conf` → a non-console domain certificate),
  and the selection tries `ssl/self-signed-<host>/` → `ssl/<host>/` → any
  other domain certificate → IP → temporary. **The console certificate is
  explicitly excluded** from every fallback, and a missing certificate now prints
  `[FAIL] No certificate for the webmail host '<host>'` with the
  `Manage SSL -> 3) Self-Signed (Custom Domain)` instruction.

- **`Strict-Transport-Security` is stripped from proxied responses**
  (`proxy_hide_header`). With self-signed certificates an HSTS pin makes the
  warning impossible to click through, and IceWarp may still send the header.

- **The TUI prints the HSTS-clearing procedure** after writing the vhost:
  `chrome://net-internals/#hsts` → *Delete domain security policies* → the
  webmail hostname. Browser state cannot be fixed from the server.

- **The real root cause was IceWarp's SmartDiscover URLs, not the proxy.** They
  were pinned to `https://designhost.ir:8443/...`; once corrected in the IceWarp
  console to `https://icemail2.designhost.ir/webmail/` (no internal port),
  IceWarp generates correct absolute URLs and every rewrite became unnecessary.

- **`Host` and `X-Forwarded-Host` now pass `$http_host`** (the exact value the
  client sent) instead of `$host`. With IceWarp building its own URLs this is
  purely informational, but it preserves what the browser actually requested.

- **Dropped the unused `proxy_cache_path`.** `icewarp_cache` was declared but no
  `proxy_cache` directive ever referenced it, so it cached nothing while forcing
  `/var/cache/nginx/icewarp` to exist before `nginx -t`.

- **The webmail vhost is a plain reverse proxy again.** All the symptom-fighting
  was removed: no `sub_filter`, no `proxy_redirect`, no `Access-Control-*`
  headers, no `if ($request_method = OPTIONS)` block, and no `--with-http_sub_module`
  in the build. They rewrote IceWarp's own responses, duplicated the CORS
  handling IceWarp performs itself, and broke its single-page app.
  `location /` now contains only `proxy_pass http://icewarp_backend;` (port
  **8080**, not 8443), the forwarded headers, and the WebSocket upgrade pair.

- **The 301 storm was IceWarp's "Require SSL" setting, not a proxy defect.**
  With it enabled on port 8080, IceWarp answers every proxied request with a
  redirect to its own `https://…:8443` origin; the browser follows that
  cross-origin and the login fails with CORS errors and bouncing assets. Proxying
  to 8443 and rewriting URLs were attempts to work around it. `configure_nginx`
  now prints the two mandatory console settings at the end of every run:
  **Web Service → General → Require SSL (8080) UNCHECKED** and
  **System → Advanced → General → Use X-Forwarded-For IP address CHECKED**.

- **Removed the `IW_UPSTREAM_SCHEME`, `WEBMAIL_CORS` and
  `WEBMAIL_HTTP_REWRITE` switches** with the code they controlled, plus
  `_nginx_has_sub_module` and the automatic 8443 port probe.

- **Port 80 keeps `return 308`** (method-preserving) and no longer injects CORS
  headers into the redirect.

- **Manage SSL is now a two-stage flow.** After choosing the certificate type,
  a second prompt asks **where to install it**:

  ```
  Where do you want to install this certificate?
  1) For IceWarp (Save to /root/agent/ssl/ for manual installation)
  2) For Nginx (Auto-install and configure Nginx)
  3) Cancel
  ```

  *For IceWarp* keeps the previous behaviour: files under
  `${AGENT_DIR}/ssl/<name>/`, then
  `[OK] Certificate saved to … You can manually install it in IceWarp.`
  *For Nginx* additionally repoints `/etc/nginx/conf.d/icewarp.conf` at the new
  certificate, runs `nginx -t`, and reloads — or starts Nginx if it is not
  running. The vhost is backed up first and restored if the test fails.

- **Nginx terminates TLS; the IceWarp hop is plain HTTP.** The upstream is now
  `127.0.0.1:8080` with `proxy_pass http://icewarp_backend;`, and
  `proxy_ssl_verify` is gone (there is no TLS on that hop any more). The
  `X-Forwarded-Port $server_port` header was added alongside the existing
  `Host`/`X-Real-IP`/`X-Forwarded-For`/`X-Forwarded-Proto`/`Upgrade`/
  `Connection "upgrade"` set, so Remote Console redirects and WebSocket
  upgrades stay on the public port.

- **Certificate selection prefers a domain certificate over an IP one.**
  Every directory in the store is classified: a name that is an IPv4 address is
  only a fallback, anything else (Let's Encrypt `<domain>/` or
  `self-signed-<domain>/`) wins. With no domain certificate it prints
  `[WARN] No Custom Domain certificate found. Using IP certificate.`

### Added

- **ModSecurity bypass for the RPC endpoint.** `icewarp-exclusions.conf` now
  contains
  `SecRule REQUEST_URI "@beginsWith /RPC/" "id:1000002,phase:1,pass,nolog,ctl:ruleEngine=Off"`,
  so Remote Console / webmail RPC traffic is not misread as an attack (and is
  not broken by the CRS). Every other URI stays protected.

### Fixed

- **`modsec.conf` no longer contains directives that ModSecurity v3 removed.**
  `nginx -t` aborted with
  `"modsecurity_rules_file" Directive Rules error. File: /etc/nginx/modsec/modsec.conf.
  Line: 7 ... As of ModSecurity version 3.0, SecRequestBodyInMemoryLimit is no long...`.
  `SecRequestBodyInMemoryLimit` and `SecRequestBodyNoFilesLimit` are v2-only and
  are gone from the generated file. The header now lists explicit v3 limits:
  `SecRequestBodyLimit` + `SecRequestBodyLimitAction` and
  `SecResponseBodyLimit` + `SecResponseBodyLimitAction`. As a safety net,
  **both** `configure_modsecurity` and `configure_nginx` strip any of those
  deprecated directives from an existing `modsec.conf` before running
  `nginx -t`, so a file left by an older build cannot block the action. The
  failure path of `configure_modsecurity` now also prints the nginx error-log
  tail.

- **The ModSecurity module's own dependency is now resolvable at `dlopen()`.**
  With the module in place, `nginx -t` failed with
  `dlopen() "/etc/nginx/modules/ngx_http_modsecurity_module.so" failed`
  `(libmodsecurity.so.3: cannot open shared object file: No such file or directory)`.
  The module links against a library that ModSecurity installs into
  `/usr/local/lib`, and that directory is not on the default loader path. A new
  `_nginx_ensure_modsec_ldpath()` writes
  `/etc/ld.so.conf.d/modsecurity.conf` listing the directories that actually
  hold `libmodsecurity.so*`, runs `ldconfig`, and verifies the result with
  `ldconfig -p | grep libmodsecurity`. It runs **before** `nginx -t` (the config
  test is what loads the module), is idempotent, and aborts the action with a
  clear message when the library still cannot be resolved — which also catches a
  genuinely missing library and points at *Install ModSecurity* (force rebuild).

### Added

- **Force rebuild prompts for ModSecurity and Nginx.** Lingering artefacts can
  make a cache look satisfied while the server is unusable. Both actions now
  offer `Do you want to force a complete clean rebuild? (y/N)` when the
  component is already installed. `y` removes the stale pieces:
  `install_modsecurity` deletes `/usr/local/lib{,64}/libmodsecurity.so*`,
  `/usr/local/include/modsecurity`, `/usr/src/ModSecurity-nginx` and the build
  tree; `install_nginx` deletes the compiled
  `/etc/nginx/modules/ngx_http_modsecurity_module.so` and the Nginx build tree.

### Fixed

- **A missing `libmodsecurity.so` can no longer be mistaken for a finished
  build.** The live run reported `lib exists? NO, connector exists? YES`: an
  earlier `make install` had left `/usr/local/include/modsecurity` behind, the
  cache check trusted the headers, and the build that would have produced the
  library was skipped forever. `sec_libmodsec_installed` now checks **only** for
  the shared library (`/usr/local/lib{,64}/libmodsecurity.so*`,
  `/usr/lib{,64}/libmodsecurity.so*`); headers and `ldconfig` are no longer
  accepted as proof.

- **`install_modsecurity` builds with an explicit prefix and verifies the
  result.** `./configure` is now called as
  `--prefix=/usr/local --with-yajl`, and after `make install && ldconfig` the
  action requires the library to exist, failing with
  `[FAIL] ModSecurity built, but libmodsecurity.so is MISSING!` plus the
  directory listings instead of reporting a false success.

- **ModSecurity detection uses hardcoded absolute paths and reports first.**
  The live run skipped the module while the connector was demonstrably present,
  and the promised `[DEBUG]` line never appeared — the check was buried behind
  earlier steps and depended on `${NGINX_SRC_DIR}` / `${NGINX_PREFIX}`. The
  detection now runs as the **first thing** in `install_nginx`, before the port
  check, and uses fixed paths only:
  `/usr/local/lib{,64}/libmodsecurity.so*` and
  `/usr/src/ModSecurity-nginx/config`. It always prints
  `[DEBUG] Check: lib exists? YES/NO, connector exists? YES/NO`, so the state is
  visible in the pane regardless of what happens later. When both exist the
  module flag is forced on with
  `--add-dynamic-module=/usr/src/ModSecurity-nginx`. When it cannot be enabled,
  the reason is printed together with `ls -la /usr/src/ModSecurity-nginx/` and
  `ls -la /usr/local/lib/ | grep modsecurity`, so the missing file is identified
  instead of guessed. Helper defaults (`${NGINX_SRC_DIR:-/usr/src}`,
  `${NGINX_PREFIX:-/etc/nginx}`) were also hardened so an unset variable can no
  longer redirect a path.

- **No more false "Ports 80/443 are in use by IceWarp".** `install_nginx` only
  checked whether the ports were open, so a re-run — where nginx itself owns
  them — produced a bogus warning and an unnecessary prompt. The listener is now
  identified from `ss -lntp` (`users:(("name",pid=…))`); nginx is ignored, and
  the warning names the real owner (`[WARN] Ports 80/443 are in use by: control`)
  only when a non-nginx process holds 80 or 443.

- **ModSecurity builds are cached.** Compiling libmodsecurity takes ~15 minutes.
  `install_modsecurity` now returns immediately with
  `[OK] ModSecurity and Connector are already built - skipping compilation.`
  when libmodsecurity is installed **and**
  `${NGINX_SRC_DIR}/ModSecurity-nginx/config` exists — before touching `dnf` or
  the compiler.

- **`install_nginx` no longer decides "Built without ModSecurity" when the
  module is available.** `sec_libmodsec_installed` only trusted
  `/usr/local/include` and `ldconfig -p`; ModSecurity installs its library into
  `/usr/local/lib`, which is not always indexed by ldconfig, so the check
  returned NO and the dynamic module was skipped. The helper now looks for
  `libmodsecurity.so*` in `/usr/local/lib{,64}` and `/usr/lib{,64}` first, then
  the headers, then `ldconfig -p`. `install_nginx` also logs
  `[DEBUG] Checking ModSecurity: connector exists? YES/NO, lib exists? YES/NO`
  and explains each branch, so a skip is never silent.

- **The compiled module is always preserved and verified.** When
  `--add-dynamic-module` is used, `ngx_http_modsecurity_module.so` is located in
  the build tree, copied to `${NGINX_PREFIX}/modules/`, verified with `-f`, and
  only then is the build tree removed. If it cannot be found, the install fails
  instead of reporting success.

- **Nginx cache directories are created before `nginx -t`.** The live run failed

- **Nginx cache directories are created before `nginx -t`.** The live run failed
  with
  `nginx: [emerg] mkdir() "/var/cache/nginx/icewarp" failed (2: No such file or directory)`.
  `proxy_cache_path` is validated at config-test time, and nginx only creates the
  final path component, so a missing parent aborts the test. A new
  `_nginx_ensure_cache_dirs()` creates `${NGINX_CACHE_BASE}` plus `icewarp`,
  `client_temp`, `proxy_temp`, `fastcgi_temp`, `uwsgi_temp` and `scgi_temp`,
  hands them to the worker account (`nginx`/`www-data`/`wwwrun`) and runs before
  `nginx -t`. The vhost's `proxy_cache_path` now uses the same
  `${NGINX_CACHE_BASE}` variable, so the two can never drift apart.

- **`install_nginx` verifies the dynamic module really was produced.** When the
  build was configured with `--add-dynamic-module`, the agent now requires
  `ngx_http_modsecurity_module.so` to appear and be copied to
  `${NGINX_PREFIX}/modules/` before the build tree is deleted; otherwise the
  install fails with `[FAIL] The ModSecurity module was requested but was not
  built.` instead of reporting success and leaving *Configure Nginx* to fail
  later with `unknown directive modsecurity`. A build that deliberately skips
  the module (no connector / no libmodsecurity) still succeeds and says so.

- **`modsecurity` is no longer an unknown directive.** After the conf.d include
  was repaired, `nginx -t` failed with
  `nginx: [emerg] unknown directive "modsecurity" in .../icewarp.conf:29`,
  because ModSecurity is built as a **dynamic** module and nothing loaded it.
  The old code looked for the `.so` only at `${NGINX_PREFIX}/modules/` and
  inserted a *relative* `load_module` with `sed`, silently skipping when the
  file was not there.
  - `_nginx_find_modsec_module()` searches the prefix, `/usr/lib64/nginx`,
    `/usr/lib/nginx`, `/usr/local/nginx`, `/etc/nginx/modules` and the build
    tree, then copies the module to `${NGINX_PREFIX}/modules/` so the path is
    stable.
  - `_nginx_ensure_load_module()` writes an **absolute**
    `load_module <path>;` as the **first line** of `nginx.conf` (the only valid
    context), rewrites an existing line that points elsewhere, and never adds a
    second copy.
  - `install_nginx` now copies `objs/ngx_http_modsecurity_module.so` to the
    stable path **before** deleting the build tree — previously the module was
    thrown away unless `make install` happened to place it.
  - If no module can be found, the vhost is written **without** any
    `modsecurity` directive (so nginx still starts) and a clear warning tells
    the operator to run *Install ModSecurity* then *Install Nginx* again. When
    the module exists but `modsec.conf` does not, only `modsecurity on;` is
    emitted and a warning asks for *Configure ModSecurity*.

- **Configure Nginx no longer reports success while nothing is listening.**
  Three defects from a live server:
  - The action ran `nginx -s reload` unconditionally. With nginx dead and a
    stale `/run/nginx.pid` this failed with `invalid PID number ""`, the exit
    code was ignored, and `[OK] Nginx is serving 80/443` was still printed. A
    new `nginx_running` helper checks the process (and validates the pid inside
    the file) and the action now **starts** a dead nginx, reloads a live one,
    and captures the exit code.
  - Nothing verified the listeners. The agent now polls `ss` for up to 8s and
    prints the success line **only** when both 80 and 443 are listening. If 443
    is missing it prints
    `[FAIL] Nginx started, but port 443 is not listening. Check the SSL config.`
    along with the certificate path in use, whether it is readable, its size,
    and the tail of `/var/log/nginx/error.log`.
  - The certificate was never validated. The action now refuses to touch nginx
    when the cert/key are missing, empty or unreadable, or when a path contains
    whitespace (the vhost writes them unquoted).
  - The vhost is also checked for being actually loaded: `nginx -T` must contain
    `icewarp_backend`. If it does not, the agent now **repairs `nginx.conf`
    automatically** — a source-built nginx ships a minimal config with no
    `conf.d` include, so the vhost would never load and nginx would serve its
    built-in default server on 80 with nothing on 443. The include is inserted
    directly after the `http {` line by awk (no sed escaping pitfalls), a
    timestamped backup of `nginx.conf` is kept, `nginx -t` is re-run, and the
    vhost is re-checked. The step is idempotent: an existing conf.d include
    means no second line is ever added, and a config without an `http {` block
    is left untouched with a clear error.

- **Connector now lands at `<dir>/config`, which is what nginx checks.** The
  Nginx build still failed with `./configure: error: no
  /usr/src/ModSecurity-nginx/config was found`. The tarball ships the connector
  one level down (`ModSecurity-nginx-1.0.4/config`), and moving that directory
  was not reliable. A new `sec_install_connector()` extracts into a scratch dir,
  locates the root by the `config` file itself, and **copies its contents** into
  `/usr/src/ModSecurity-nginx/` so `config` sits exactly where nginx looks. It
  verifies `<target>/config` before returning success and is idempotent.
  `install_nginx` calls the same helper, so a missing connector is repaired at
  build time rather than failing the build.

- **Nginx is never configured with `--add-dynamic-module` unless it can work.**
  The flag is now added only when `<dir>/config` exists **and**
  libmodsecurity is installed (`sec_libmodsec_installed`). Previously a missing
  library made the module fail to compile and lost the whole Nginx build;
  now the module is skipped with an explicit warning instead.

- **`git` is not installed; a build-tree shim answers the version query.**
  ModSecurity's autotools step calls `git describe` and falls back to a default
  when git is absent — git is not a build dependency, so adding it to the
  package list was wrong. The agent now writes a two-line `git` shim into the
  build directory, prepends it to `PATH` for the compile step only, and answers
  the version query with `v3.0.17`. No package is added to the server, the
  `git: command not found` noise is gone, and the shim disappears with the
  build tree. The package list is back to the strict 14.

- **Temporary build trees are removed on success and on failure.**
  `modsecurity-build`, `nginx-build` and `modsec-nginx-build` are deleted on
  every exit path, so a retry always starts from a clean tree.

- **Security menu reordered to the correct build sequence.** The menu now reads:
  `8) Switch Web Ports (Nginx Prep)`, `9) Install ModSecurity`,
  `10) Configure ModSecurity`, `11) Install Nginx`, `12) Configure Nginx`,
  `13) Install CSF`, `14) Configure CSF`. Labels, actions and the
  "run Switch Web Ports first" hint (now item 8) were updated together.

- **ModSecurity source root is detected, not assumed.** `install_modsecurity`
  failed on a live server with `Unexpected modsecurity-v3.0.17.tar.gz layout`.
  The folder inside a release tarball is not fixed (`ModSecurity-3.0.17/`,
  `modsecurity-3.0.17/`, or a flat archive with the files at the root), so a
  name pattern could not be relied on. `sec_find_srcdir()` locates the
  source root by looking for a marker file (`build.sh` for libmodsecurity,
  `config` for the connector), case-insensitively and at any depth, so every
  packaging variant works. On failure the agent prints the archive contents
  instead of a bare message.

- **Build packages reduced to a strict minimum.** The prerequisite step now
  installs exactly 14 packages from the `SEC_BUILD_PKGS` array —
  `gcc gcc-c++ make cmake flex bison pcre2-devel libxml2-devel yajl-devel
  curl-devel openssl-devel zlib-devel libtool automake` — with
  `--setopt=install_weak_deps=False`. `doxygen` is gone (documentation only,
  never needed to build the module), and `make`, `cmake`, `gcc` and `libtool`,
  which the build actually requires, are now explicit. Previously a single
  transaction pulled 201 packages / 101 MB including `graphviz`, `flatpak`,
  `pipewire`, `xdg-desktop-portal-gtk`, `tracker-miners` and dozens of fonts,
  most of which timed out on slow mirrors.

### Added

- **§5.5 Minimal Packages** in `CLAUDE.md` and a matching section in
  `README.md`: `doxygen`, `graphviz`, GUI/desktop libraries, fonts and any
  `dnf groupinstall` are forbidden; `--setopt=install_weak_deps=False` is
  mandatory; the 14-package list is the only allowed build set, and `git` is
  explicitly excluded.

- **Self-signed certificate for a custom domain.** `Manage SSL` now offers
  `3) Self-Signed Certificate (Custom Domain)` for servers whose domain cannot
  be validated for Let's Encrypt — no DNS access, no spare host to point at the
  server, no cPanel to add a temporary record. It prompts for a fully qualified
  name, rejects an empty or dot-less value, and writes a 3650-day RSA-2048
  certificate to `/root/agent/ssl/self-signed-<domain>/`. The domain is used as
  both CN and `subjectAltName` (`DNS:<domain>`), because current browsers and
  mail clients ignore CN when a SAN is present. The full paths to
  `fullchain.pem` and `privkey.pem` are printed when it finishes.

- **Dynamic SSL path resolution in Configure Nginx.** The Nginx vhost no longer
  hardcodes `/etc/letsencrypt/live/CHANGEME/`. Instead:
  - If a self-signed certificate exists in `/root/agent/ssl/self-signed-*/`,
    it is used automatically.
  - If none exists, a temporary self-signed certificate is generated in
    `/etc/nginx/ssl/` so that `nginx -t` passes and Nginx starts immediately.
    A `[WARN]` message reminds the operator to replace it with a real certificate.

### Changed

- The SSL sub-menu has four entries — Let's Encrypt (Domain), Self-Signed
  (Server IP), Self-Signed (Custom Domain), Cancel — so Cancel moved from `3`
  to `4`.

### Fixed

- **Switch Web Ports no longer strands the mail server.** Two defects reported
  from a live IceWarp 14.3.0.13 server:
  - `c_server_http_port` / `c_server_https_port` do not exist in 14.3, so both
    writes were rejected (`Property not found`, `Settings save problem`) and the
    switch silently did nothing. The property names are now discovered at
    runtime from the names the build publishes — the documented convention is
    `c_config_services_<service>_port` / `_sslport` — and each write is verified
    by reading the value back.
  - The services were cycled even when the writes failed, leaving the server on
    the old ports after an outage. IceWarp is now stopped only after both values
    are written **and** confirmed; on any failure nothing is stopped, any partial
    write is rolled back, and a `[FAIL]` line states that IceWarp is still
    running. After a successful write the agent stops IceWarp, waits, confirms
    80/443 are free, starts it again, waits for the listener, and reports
    `[OK] IceWarp is back online on ports 8080/8443.`
  - A last-resort guard starts IceWarp again if the restart leaves no listener,
    and a server already on the target ports is never restarted at all.

## [0.8.1] - 2026-11-08

### Added

- **Categorized TUI menu:** sections for Installation, Configuration and
  Reporting, numbered 1-10 with `0) Quit`. Section headers are not selectable.
- **New placeholder modules:** Check Firewall / Ports, Manage Services and
  Backup / Restore (menu wiring complete, logic to follow).
- **Interactive-install scrolling:** PageUp / PageDown scroll the output pane
  during an interactive install; answering a prompt snaps back to the newest
  line. An `[↓ Scroll down for more]` hint marks a pane scrolled away from the tail.
- **Exact remote version:** the real IceWarp build is read from the package
  header with a 2 MB ranged fetch instead of trusting the file name.
- **Single-line download progress bar** rendered in place by the TUI; the
  downloader itself is silent and logs to `bootstrap.log`.
- **Cached installer:** a previously downloaded `.tar.gz` is reused, so a
  repeat install does not fetch 650 MB again.
- **Persistent workdir:** all downloads, extractions and logs live in
  `/root/agent/`.

### Fixed

- **Arrow keys in the installer:** escape sequences are now forwarded whole, so
  `[B` can no longer be typed into the installer's stdin.
- **Mouse escape flooding:** mouse reporting is disabled for every action and
  restored afterwards; keystrokes are drained before and after a child runs.
- **Ctrl+C / Esc during a run** aborts the child and returns to the menu
  instead of killing the TUI.
- **Version false positive:** a mirror shipping `14.3.0` is no longer treated
  as older than the official `14.3.0.13` (branch-level comparison).
- **Truncated downloads:** `.tmp` + atomic rename, plus stale `.tmp` cleanup.
- **`tar: command not found`** on a restricted PATH (absolute `tar` resolution).

### Changed

- **Bumped version to 0.8.1:** Updated `VERSION`, `bootstrap.sh`, `CLAUDE.md`,
  `README.md`, and this changelog.

## [0.8.0] - 2026-11-02

### Changed

- **Removed all git and auto-update logic:** The agent is now fully stateless and
  self-contained. Deleted `lib/auto_update.sh` and `docs/auto-update.md`.
  Removed `--check-update`, `--no-auto-update`, `--auto-update`, `--no-update`
  flags and all `AUTO_UPDATE_*` configuration variables from `config/agent.conf`.
  Removed run lock mechanism (`acquire_lock`/`release_lock` in `lib/common.sh`).
- **Updated README for hosted deployment:** Added curl-based deployment examples
  showing how to run the agent directly from a web host without git.
- **Bumped version to 0.8.0:** Updated `VERSION`, `config/agent.conf`,
  `CLAUDE.md`, `README.md`, and this changelog.

### Removed

- Auto-update mechanism (git fast-forward, validation, re-exec)
- Run lock files (`.agent.lock`, `.agent.update.lock`)
- Auto-update log (`logs/auto_update.log`)
- Configuration: `AUTO_UPDATE_ENABLED`, `AUTO_UPDATE_REMOTE`, `AUTO_UPDATE_BRANCH`,
  `AUTO_UPDATE_TIMEOUT`, `AUTO_UPDATE_EXPECTED_ORIGIN`, `AUTO_UPDATE_REEXEC`,
  `AUTO_UPDATE_VALIDATE`, `AUTO_UPDATE_LOG`, `AUTO_UPDATE_LOG_MAX_BYTES`

## [0.7.3] - 2026-11-02

### Changed

- Release housekeeping for the fixes landed on the `step3/health-registry-rollup`
  branch: `VERSION`, `config/agent.conf` (`AGENT_VERSION=0.7.3`), `README.md`,
  `CLAUDE.md` and the changelog/version footer all moved to 0.7.3.

### Fixed

- Technical report (`lib/pdf.sh`): a stray ellipsis character in
  `_pdf_text_trunc` (`${TXT:0:$((MAXC…-1))}`) made the truncation arithmetic
  invalid, so `build_pdf` aborted with
  `syntax error: invalid arithmetic operator (error token is "…-1")` and
  `output/report.pdf` was never written. Restored to `${TXT:0:$((MAXCHARS-1))}`.

## [0.7.2] - 2026-11-02

### Added

- `tests/` directory with a Bash test harness (`tests/run_tests.sh`, `tests/lib.sh`)
  and four cases: `test_norm_date.sh`, `test_json_value.sh`,
  `test_health_rollup.sh` and a fake-SMTP `test_starttls.sh`. Fixtures live in
  `tests/fixtures/`; `tests/render_pdfs.sh` renders both PDFs from a sample
  `DATA[]` and extracts their text for inspection.
- `## 2. CODE STYLE` and `## 3. TDD & Testing Conventions` sections to
  `CLAUDE.md` (write the failing test first, then the minimal fix).

### Fixed

- **Health label map (lib/health.sh).** `HEALTH_LABEL_MAP` now maps
  `Password Policy Min Length` -> `password_policy`, `Use TLS/SSL (Secured
  Delivery)` and `Enable SSL/TLS` -> `tls_delivery`, and `RBL Valli Check (is
  our IP blacklisted)` -> `threat.rbl`. Four rolled-up checks had no checklist
  row, so a pillar could read red with no matching action card: `config/checklist.conf.pdf`
  now carries a `Health Evaluation` section with rows for `login_blocking`,
  `threat.antispam`, `threat.antivirus` and `dnsbl_zones`, so every rolled-up
  check appears in both PDFs.
- **Management report counters (lib/management_report.sh).** `build_management_pdf`
  now resets `_MR_TOTAL/_MR_PASS/_MR_WARN/_MR_CRIT/_MR_INFO/_MR_NA/_MR_SECTION_ORDER/
  _MR_ISSUES/MR_SEC*` at its start, so a second build no longer doubles the
  counts. The overall posture and the cover score agree with
  `health.summary.overall` (worst of the health summary and the row-derived
  result); skipped and INFO-only checks are excluded from the denominator and
  never inflate the score.
- **Text fitting (lib/pdf.sh, lib/management_report.sh).** The technical report's
  Value column is truncated at 46 chars instead of 34, so
  `Total(KB)=<n> / Available KB=<n>` and `Total(GB)=<n> / Used %=<n>` are never
  cut. Health-summary notes are no longer clipped at 100 chars: they wrap to
  two lines, the note baseline is raised and the row height is 28 pt so
  descenders are not hidden. `_mr_paragraph` appends `...` when `MAXLINES`
  truncates and never emits an empty first line for an over-long word; cover
  company/domain text is truncated; the rounding remainder of both status bars
  is left as the muted track background instead of being painted as the
  INFO/N-A colour.
- **STARTTLS (collectors/dns/starttls.sh).** The probe now targets the real mail
  host: `MAIL_HOSTNAME`, else the primary domain's MX target, never just the
  first mail domain. The loopback message is cleaned so `lib/health.sh` no
  longer duplicates `via host:port`; `smtp.starttls.target` carries the host
  only. `smtp.starttls.trust` is recorded as `not verified` (the probe never
  validates the chain), and the health message states it. A wall-clock budget
  (`STARTTLS_BUDGET`, default 45 s) caps the total probe time.
- **Health semantics (lib/health.sh).** `2FA`, `watchdog.interval` and
  `monitor.enabled` now report `skip`/`warn` (never an invented `pass` or a
  default threshold) when their data key is missing. Disk de-duplication is
  deterministic: mounts are iterated in sorted key order and every comparison
  is numeric-safe. `health.summary.total_checks` counts evaluated registry
  checks (not pillars); `health.summary.areas_assessed` is the pillar count, so
  the cover text "X checks run across Y areas" is truthful.
- **JSON (lib/json.sh).** `*.name`, `*.company`, `*.technician` and license
  identifier keys are forced to strings (a numeric company name can no longer
  become a number). `health.json` is now written atomically via temp file +
  `mv`, so a monitoring client reading mid-write never sees a truncated
  document.
- **Transport (lib/transport.sh).** `MONITOR_URL` and the payload file are
  validated before posting; curl now takes `--connect-timeout`/`--max-time`,
  `--retry`/`--retry-delay` and an optional `MONITOR_AUTH_HEADER`; the curl
  exit status is returned and logged by `agent.sh`. Documented decision: the
  posted payload is `health.json` (v1, the flat namespace) - `health.v2.json`
  is a separate artifact and is not posted.

## [0.7.1] - 2026-11-01

Findings from the first live run of 0.7.0.

### Fixed

- STARTTLS false-fail (`collectors/dns/starttls.sh`): the probe ran once, with the shared 5 s
  `TOOL_TIMEOUT`, and counted success only when openssl printed "Verify return code". A server that
  answers slowly (IceWarp does reverse-DNS/DNSBL lookups per connection) was killed before the TLS
  summary and reported as "STARTTLS failed". Reproduced with a fake SMTP server whose banner is
  delayed 7 s: old collector `false`, new collector `true`. Now: `STARTTLS_TIMEOUT` (15 s), one retry,
  loopback fallback, strict success criterion (a real TLS session) and recorded evidence
  (`smtp.starttls.via|protocol|attempts|error|target`). `mail.starttls` is `warn` when only loopback
  works and `fail` with the reason when nothing works.
- PDF rows `Check PTR/SPF/DKIM/DMARC/TLS and Start TLS/Test DNS Lookup` and `Set customers-stat`
  now read their health check, so they agree with the Mail Flow / Access pillars (the PTR row said
  PASS while the pillar said WARN). New detail-only check `access.stats_mailbox`.
- Management report: Key Signals show the four worst pillars (the fixed set hid the CRITICAL
  Database pillar); Priority/Recommended actions list Action before Review.
- Swap collector: the 7-day journal search matched dracut/initramfs file listings
  (`swap.target`, `swapoff`) and reported "swap usage detected" on every kernel update. It now only
  matches real swap events; swap in use is still CRITICAL by policy.
- `disk.overall` carries the lowest free MB as `actual`; certificate display is
  `40 days left (2026-12-11)` instead of a truncated openssl date; messages read "Antispam
  definitions: 5 days old"; `smtp.hide_server_version` is a number, not the string `"1"`.

## [0.7.0] - 2026-11-01

### Added

- Check registry in `lib/health.sh` (`HEALTH_REGISTRY_LINES`): one line per check
  (`id|pillar|title|flags`). Pillar roll-ups, `health.v2.json` `checks[]` and the PDF/management
  statuses all derive from it. Every check now carries `pillar`, `expected` and `actual`.
- New checks (new `health.<id>.result|message` keys; no existing key removed or renamed):
  `intrusion.unknown_user|relay_denied|rset|spam_score|failed_logins` (expected 5/5/5/9.00/5),
  `tls.certificate`, `access.2fa`, `mail.spf|dkim|dmarc|ptr|starttls|dns_lookup`,
  `threat.antispam|antivirus|rbl|cyren`, `smtp.threads`, `swap`, `database.platform`.
- `health_row_for_label` / `health_kind` / `health_meta` / `health_rolled_up` helpers.
  `_health_set` takes a 6th `display` argument (the PDF "Value" column).

### Changed

- **Roll-ups now include** intrusion 50/360 and the five other intrusion rules (threat),
  IMAP/POP3 running (mail_flow), per-service watchdogs SMTP/POP3-IMAP/IM-VoIP/GroupWare
  (monitoring), Directory Cache schedule and database platform (database), TLS certificate expiry
  (tls) and 2FA bypass (access). They affect the pillar status, overall score and both PDFs.
  `backup.db.accounts|as|gw`, `backup.db.cache`, `smtp.threads` and `swap` stay detail-only.
- The PDF renderers no longer hold thresholds. `lib/pdf.sh` and `lib/management_report.sh` read the
  health result for every mapped checklist row (`HEALTH_LABEL_MAP`); about 650 lines of duplicated
  threshold code were removed. Where they disagreed, `health.sh` now wins: backup age (warn 2-6,
  critical 7+ days; PDFs used 4), certificate (30 days is now warn), CPU (System Monitor
  threshold on 1-min load; PDFs used 15-min load 50/95%), disk (System Monitor free-space floor;
  PDFs used 80/95% used), the management report no longer ignores `critical` in grouped rows.
- Pillar `database` is now `database.platform` + `directory_cache`; the check formerly named
  `database` is `database.platform` (the pillar keeps the id `database`).
- Directory Cache: an empty schedule value is "not scheduled" (CRITICAL), confirmed on the lab server.
- `collectors/security/dnsbl_zones.sh` reads `rbl.dat` first (IceWarp's DNSBL server list).
- `config/checklist.conf.pdf` notes no longer quote thresholds.
- `VERSION` and `config/agent.conf` bumped to `0.7.0`.

### Added

- `lib/json_v2.sh` / `build_json_v2`: writes `output/health.v2.json`, a versioned envelope
  (`schema_version`, `agent`, `server` with a persistent `.server_id` UUID, `run`, `summary`
  with the nine pillars and a 0-100 score, `checks[]` with `expected`/`actual`, typed `metrics`,
  and the unchanged flat keys under `raw`). Schema: `docs/schema/health.v2.schema.json`.
  `health.json` (v1) keeps its key set. Status vocabulary in v2: `ok|warn|crit|unknown`.
- `_health_set` accepts optional `expected` and `actual` arguments (used by the intrusion and
  password-policy checks); they only feed v2 and never enter `DATA[]`.
- New keys: `security.dnsbl.zones.source`, `directory_cache.schedule_source`.

### Changed

- JSON coercion (`lib/json.sh`) is strict: `007`/`00123` and numbers over 15 digits are strings
  (they were emitted as invalid JSON numbers), the literal `null` becomes JSON `null`, control
  characters are stripped, and `*version`/`*.ip`/`*.domain`/`*.hostname`/`*.host` keys are always
  strings (`general.os.version` `9.8` -> `"9.8"`, `icewarp.antispam.update_version` is always a string).
- `health.backup.db.cache.result` is `pass` (optional feature) instead of `info`.

### Fixed

- DNSBL zones: the collector read guessed `C_*` properties that do not exist, so every server
  reported "No DNSBL zones configured". It now scans the IceWarp config files for known zones and
  records the source; `health.sh` says "could not be read" when no config file is readable.
- Directory Cache schedule was always empty (single-field `awk` parse of a multi-field Schedule
  value). It is now read whole via `display`, then `get`, then the config files.

### Security

- DSN passwords are redacted at collection time (`redact_dsn`): `database.connection_string_raw`,
  `directory_cache.connection_string` and all `backup.db.*.target_dsn` now show
  `db;user;***;host;type;flag`. `lib/json.sh` re-applies the redaction to any key matching
  `*dsn*|*connection_string*` as a safety net. Real MySQL installs previously exposed the
  password in `health.json`, both PDFs and the monitoring POST.

### Fixed

- Date parsing: IceWarp `D-M-YY` strings (e.g. `27-10-26`) were fed to `date -d`, which read
  them as year 2027 / 2005 / 0009, producing false passes (future date) or false failures
  (thousands of days old). New shared `norm_date` / `_days_ago` in `lib/common.sh` (ISO, `D-M-YY`
  and `M/D/YYYY`); the three duplicate `_days_ago` copies are removed. Unparseable dates now
  give `warn`, never `0`/`999`.
- `icewarp.antispam.last_update` and `icewarp.antivirus.last_update` are now ISO `YYYY-MM-DD`
  (empty when never updated); the original string is kept in `*.last_update_raw`.
- `database.type` was `unknown` for MySQL DSNs whose host carries a port
  (`127.0.0.1:3306`), which also raised a false `health.database` warning.

### Added

- `tool.v14.3.0.13.help`, the IceWarp 14.3.0.13 Linux `APIConst.pas` API
  reference. The supplied Linux file is byte-identical to the Linux 14.3.0.12
  reference; no Linux API keys changed.
- `docs/api-update-v14.3.0.12-to-14.3.0.13.md` with the Linux comparison,
  Windows hash check, and verification commands.

### Changed

- `docs/checklist-coverage.md` now records that the Linux 14.3.0.13 API
  reference is unchanged, so the existing 113-item mapping still applies.
- `docs/api-update-v14.3.0.12-to-14.3.0.13.md` and `windows/README.md` now
  point to the Windows-vs-Linux comparison.

### Added

- `tool.v14.3.0.13.windows.help`, the IceWarp 14.3.0.13 Windows
  `APIConst.pas`. Kept alongside the Linux reference; the two files are not
  byte-identical.
- `docs/api-windows-vs-linux-v14.3.0.13.md` with the Windows-vs-Linux key,
  ID, type, description, and read-only comparison.

### Notes

- The Windows 14.3.0.13 `APIConst.pas` has a different SHA-256 from the Linux
  file. A key-level comparison has since been completed: all Linux keys are
  present on Windows, Windows adds 4 keys, and 2 keys differ in
  capitalization. No collector or checklist changes are required.

## [windows-0.1.0] - 2026-10-26

### Added

- Independent Windows PowerShell 5.1 scaffold under `windows/` with its own
  `VERSION`, PSD1 configuration, logging, IceWarp `tool.exe` wrapper, flat JSON
  output, and collector runner.
- Windows JSON keeps native booleans and numbers and maps empty strings to
  `null`, matching the Linux JSON contract.
- `windows/collectors/General/Version.ps1` as the first sample collector.
- Pester smoke tests with a Pester 3.4/5-compatible runner.
- Windows setup, deployment, and troubleshooting documentation.

### Changed

- Added PowerShell line-ending rules and Windows runtime/config exclusions to
  `.gitattributes` and `.gitignore`.
- Added the Windows platform status and usage section to `README.md`.

### Notes

- The Linux agent and its auto-updater are unchanged. The Windows tree does not
  call `agent.sh` or source anything from the Linux `lib/` directory.
- Windows releases use independent `windows-v*` tags.
- The Windows scaffold is not feature parity: the full checklist, health rules,
  PDF reports, DNS collectors, and automatic updates are not ported yet.

## [0.6.0] - 2026-10-20

### Added

- Modern management report with a soft-cyberpunk dark cover, score arc,
  executive overview, control-area scorecards, stacked status bars, status
  key, management takeaway, and prioritized recommended actions.
- Management report evaluates all 113 checklist items while printing only
  management-level findings and display-friendly action labels.
- Nine-pillar technical Health Summary: Backup & Recovery, Mail Flow & DNS,
  Transport Security, Access & Authentication, Threat Protection, Server
  Resources, OS & Patching, Monitoring & Watchdog, and Database Platform.
- Grouped technical appendix tables. Raw keys are organized by subsystem,
  sorted, and rendered with repeating table headers on page breaks instead of
  a flat key dump.
- Running report name and page numbers on non-cover technical pages.
- `CHECKLIST_VERSION` setting in `config/agent.conf`; both PDFs reference
  IceWarp CheckList v1.14.
- Company fallback to the domain that carries mail when `--company` is omitted.
- Technician default `Parsavan` when `--technician` is omitted.

### Changed

- `VERSION` and `config/agent.conf` bumped to `0.6.0`.
- Technical report cover now shows Mail Domain and the v1.14 checklist label.
- Management distribution bar and legend include informational and N/A
  controls alongside healthy, review, and action; the score is labelled as a
  pass rate of scored controls.
- Technical section headers keep a minimum block of rows together to avoid
  orphan headers and near-empty pages; Collector Status no longer forces a new
  page.
- Appendix values use a darker, higher-contrast gray for small table text.
- README, CLAUDE.md, checklist coverage/map, roadmap, and update log updated
  for the report redesign and v1.14 label.

### Fixed

- Bash `local` initialization failures in management layout helpers under
  `set -u`.
- Management paragraph line-height arithmetic with decimal values.
- Malformed management score-arc stream output that produced literal `\n` and
  invalid path operators.
- Duplicate management cover footer.

### Notes

- v1.14 is an internal IceWarp checklist edition. The item set remains the
  existing v1.12-mapped 113-item set; only the displayed report version changed.
  No item-level v1.14 diff was available in the repository.

## [0.5.0] - 2026-10-19

### Added

- Automatic self-update before every agent invocation. The updater follows
  `origin/main` by default, fast-forwards only, and re-executes the agent so
  the current run uses the new code (`lib/auto_update.sh`).
- `--check-update` to report whether a newer revision is available without
  changing files.
- `--no-auto-update` to skip the update check for one run, and
  `--auto-update` to force a check when disabled in configuration.
- Append-only update audit log at `logs/auto_update.log`, with size-based
  rotation and credential redaction.
- Update lock (`.agent.update.lock`) to prevent concurrent Git operations.
- Normal runs hold `.agent.lock` across the update and re-exec; lock ownership
  is preserved by PID, so a second scheduled run cannot rewrite files under an
  active run.
- Pre-merge guards: checked-out branch, expected origin, clean tracked working
  tree, and fast-forward-only merge.
- Post-update `bash -n` validation of `agent.sh` and all shell scripts. A
  failed revision is automatically reverted to the previous commit.
- `docs/auto-update.md` and `docs/update-log.md` for operating and auditing
  automatic updates.

### Fixed

- Configurator property names now use canonical IceWarp v14.3 `tool.help`
  keys instead of guessed/legacy names. This removes the large number of
  `[SKIP] ... key not found` results during `./agent.sh --config`.
- Configurator key matching is case-insensitive and tolerates leading
  whitespace in `tool.sh display system` output.
- Configurator calls honor `TOOL_TIMEOUT` instead of a hardcoded 5 seconds.

### Changed

- `VERSION` and `config/agent.conf` bumped to `0.5.0`.
- `--no-update` remains a deprecated no-op; use `--no-auto-update` for agent
  updates.
- `maintenance/collectors_validity_checker.sh` disables auto-update during
  validation runs.

## [0.4.0] - 2026-09-23

### Major Overhaul

This release consolidates several months of development work. All main
checklist sections are now fully implemented and evaluated.

### Added

- Management report (`lib/management_report.sh`): non-technical PDF with
  visual status grid.
- License evaluation: uses `c_evalexpirationtime`, `c_licensestatus`, and
  `c_license_type`. Handles On-Premise Evaluation, Perpetual, and SaaS
  and Cloud correctly.
- Backup database checks: 4 separate items (Accounts, AntiSpam,
  GroupWare, Directory Cache).
- Archive Settings section: 5 dedicated items (Active, Directory, IMAP
  integration, Do Not Archive Spam, Backup Deleted Messages).
- Watchdog per-service: 4 individual services (SMTP, POP3/IMAP, IM/VoIP,
  GroupWare) plus main control and interval.
- Swap monitoring: checks swap usage in the last 7 days.
- OS Update time-based thresholds: under 7 days PASS, 7 to 30 days WARN,
  over 30 days CRITICAL.
- Intrusion Prevention validation: numeric values compared against
  expected defaults (10, 5, 5, 5, 9.00, 5, 30).
- File section indexing: all core files now have English section banners
  for easier maintenance.

### Fixed

- Logging (KIND changed from B to L): non-zero log level means PASS, zero
  means CRITICAL. Previously all logging items were false-CRITICAL.
- Backup key confusion: `icewarp.backup.auto_enabled` (main) versus
  `icewarp.database_backup.enabled` (database) resolved. Uses correct
  `c_system_tools_autobackup_*` keys.
- VRFY key: now uses `c_mail_security_protocols_denyvrfy`.
- DIGEST-MD5: now checks presence in `c_auth_schemes`.
- Cloud Features polarity: disabled means PASS, enabled means WARN. Was
  incorrectly CRITICAL before.
- Archive settings: uses `c_system_tools_autoarchive_*` keys.
- Health Summary filtering: only 8 key categories appear in the cover
  summary.

### Changed

- Memory, Disk, and CPU evaluation: percentage-based instead of
  absolute thresholds.
- Backup Last Time: separate item with PASS, WARN, or CRITICAL based on
  age (under 2 days, 2 to 7 days, over 7 days).
- Directory Cache Schedule: reports CRITICAL if not configured.
- `bc` dependency removed: all comparisons use `awk`.
- All Persian comments removed from code. English only.

### Removed

- Redundant "Process Incoming Messages in MDA Queue" merged with MDA
  Internal Delivery.

## [0.3.0] - 2026-07-11

### Added

- Initial Health Rules engine (`lib/health.sh`).
- PDF report writer (`lib/pdf.sh`).
- 60+ collectors across 12 categories.
- JSON exporter.
- First audit of checklist versus collectors.

### Known Issues at Release

- License not fully tested.
- Backup keys partially confusing.
- No management report yet.

## [0.2.0] - 2026-06-28

### Added

- Storage architecture refactor.
- Initial collectors for IceWarp core (version, license, database,
  services).
- Config fallback logic (`iw_get`).

## [0.1.0] - 2026-06-15

### Added

- Initial framework (`agent.sh`).
- Dynamic collector discovery.
- Locking mechanism.
- Base utility functions (`lib/common.sh`).
