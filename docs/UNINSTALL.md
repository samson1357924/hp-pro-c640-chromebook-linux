# 🔄 Uninstallation & Rollback Guide

This project has a complete **lossless, idempotent & reversible** mechanism.
All files installed via `setup.sh` or the individual sub-modules are protected
by `/var/lib/cros-enablement/install-manifest.json` and
`/var/backups/cros-enablement/`. One qualification: for the keyboard
backlight user service, "lossless" covers the **global** enablement the
installer changed (`--global enable`/`--global disable`); a pre-existing
per-user **local** enablement is never captured and is left untouched by
uninstall (see the keyboard backlight bullet under Rollback safety
guarantees). Relatedly, if a power (`thermald`/`tlp`), backlight
global, or `keyd` enable fails during install, that install now
fails with rc 1 and no success claim for that enablement, with the
captured original-state records retained for uninstall/retry.

---

## ⚡ One-Click Full Uninstallation

Run this inside the project directory:

```bash
./setup.sh --uninstall
```

This command automatically:

1. Removes the custom `sof-rt5682` UCM configuration files from `/usr/share/alsa/ucm2/`.
2. Removes keyboard hwdb & backlight sync (5 artifacts + runtime state
   cleanup):
   `/etc/udev/hwdb.d/90-chromebook-keyboard.hwdb` (+ `systemd-hwdb update`),
   `/etc/udev/rules.d/61-chromeos-kbd-backlight.rules` (+ `udevadm trigger`),
   `/usr/local/bin/c640-kbd-backlight-sync`,
   `/etc/systemd/user/c640-kbd-backlight-sync.service` (`--user stop` +
   `--global disable`; per-user local enablement untouched — only the
   global enablement the installer changed is disabled, and only with
   its own scoped manifest service record),
   `/usr/lib/systemd/system-sleep/c640-kbd-backlight-sleep.sh`, and — only
   when daemon/service-file/user-service ownership records prove the
   backlight sync is project-owned — restores brightness to the
   daemon-saved value when valid (verified by read-back; otherwise
   leaves it unchanged with manual guidance) and cleans the runtime
   state (not part of the 5 artifacts): `/run/c640-kbd-backlight/state`,
   the bound user's `/run/user/<uid>/c640-kbd-backlight.state`,
   `/run/user/<uid>/c640-kbd-backlight.lock` and
   `/run/user/<uid>/c640-kbd-backlight.state.lock`, the
   `${TMPDIR:-/tmp}/c640-kbd-<uid>` tmpdirs (bound user's and current
   user's) and the `/tmp/c640-kbd-0` root fallback, best-effort removing
   the now-empty `/run/c640-kbd-backlight` directory.
3. Removes `/etc/udev/rules.d/60-cros-fp.rules`.
4. Removes the power management tweaks (logind config and suspend helpers).
5. Removes the EC tools, the 90% battery protection service, and the sleep hook.
6. Restores every file from the **first backup taken before this project ever
   touched it** (re-installs keep the original backup, so rollback always
   restores the pre-project state).
7. Restores the enabled/active state of systemd services the installer
   modified (`thermald`, `tlp`, `c640-battery-limit.service`,
   `c640-kbd-backlight-sync.service` with `scope: user` via `--global`
   enablement restore + per-user `daemon-reload`/`--user` start/stop —
   the restored enablement is the **global** one the installer changed;
   a pre-existing per-user local enablement is neither captured nor
   restored because uninstall never touches it, …) and removes
   **plugdev group memberships that the installer added**. Ownership is
   decided from every component's original-state record,
   so memberships that existed before installation, or still required by other
   udev rules, are kept, and the uninstall order of the modules does not matter.
8. Handles the fingerprint encryption seed `/var/lib/fprint/crfpmoc.key` by
   its install-time ownership record (see the seed bullet under Rollback
   safety guarantees): deletes only a project-created seed, restores a
   pre-existing seed from its install-time backup, and keeps a
   legacy/untracked seed in place — and shows the commands to reinstall
   the distro's native `libfprint` package.

### Rollback safety guarantees

Rollback consumes a manifest record only after that record's whole action has been
confirmed. If a guarantee below cannot be met, the record is **kept** in
`/var/lib/cros-enablement/install-manifest.json` with a warning and rc 1 — including
when no original backup exists — so a later `./setup.sh --uninstall` run can retry; it
is never silently treated as done. Other processable items still roll back normally,
but the final exit code is non-zero and `finished!` is not printed — the top-level
uninstallers log `Uninstall incomplete; retained state will be retried (see FAIL/WARN lines
above).` instead:

* **Unknown original state is never assumed false.** The safety fields
  `was_existing`, `was_enabled`, `was_active` and `was_member` are required. Rollback
  refuses to auto-restore an entry whose snapshot is missing or not a boolean: it leaves
  the file, service state and group membership untouched, warns
  (`RECORD_STATE_UNKNOWN` / `SERVICE_STATE_UNKNOWN`) and returns rc 1. Likewise, without
  a valid bool service snapshot the installer will not disable/stop `keyd`.
* **A target that was moved away is still restored.** For files that existed before
  installation, rollback always restores the **first (oldest) backup** — even if the
  installed file/symlink was removed in the meantime — staging it next to the target and
  swapping it in with a single atomic `os.replace()` (owner, mode and symlink target
  preserved). Regular files and symlinks are **never unlinked first**, so a failed swap
  leaves the installed target untouched; any swap involving a directory (including dir→dir)
  briefly moves the old entry aside and back if it fails. With no backup available it keeps the
  record, warns (`[WARN NO BACKUP]`), logs `RECORD_BACKUP_MISSING` /
  `ROLLBACK_INCOMPLETE` and returns rc 1 rather than creating a fake file.
* **A failed service restore keeps its record.** Every `systemctl` enable/disable/start/
  stop return code is checked (timeouts, stderr and spawn errors included). A failed
  restore logs `SERVICE_RESTORE_FAILED` / `ROLLBACK_INCOMPLETE`, keeps the service record
  for a retry and returns non-zero instead of silently claiming success. The one
  per-call exception is the goal-achieved case: when the recorded original state is
  disabled+inactive (`was_enabled=false`, `was_active=false`) and a call returns rc 1
  because the unit no longer exists (`/<unit> does not exist`,
  `Unit <unit> does not exist` (the current short form) or
  `Unit <unit> not found` in systemctl's message — a bare record name such as `keyd`
  is normalized there to `keyd.service` — logged as `[UNIT ABSENT]`), that call has
  already achieved the target state, so it does not emit `SERVICE_RESTORE_FAILED`,
  keep the record or fail the rollback — the sibling verb is still attempted on its
  own, and any other failure still keeps the record.
* **Power service baselines are captured before any package is installed, and
  every mutation of a never-mutated record is attempt-journaled** (mutated and
  legacy records already have proven ownership, so no journal is written for
  them). The power installer records the
  `thermald` and `tlp` system-scope baselines **before** `install_packages`
  can run a package `postinst` that might enable/start either unit, so a
  snapshot taken after packaging cannot masquerade as the pre-install state.
  Those records carry `was_present` and `project_mutated` provenance — a
  confirmed-absent unit is minted as `was_present=false` with
  `was_enabled`/`was_active=false` and `project_mutated=false` (and
  `attempt_pending=false`), and a present unit mints its captured
  enabled/active state, also unpromoted and `attempt_pending=false`.
  Before the package step and before each `enable --now`, the installer
  journals the attempt: for a never-mutated record it probes the live state
  afresh, refreshes the `was_*` baseline to that probe and atomically writes
  `attempt_pending=true` plus `pending_pre_state=<that probe>` in one write.
  After the operation it resolves **only** against that journaled pre-state:
  live state equal to `pending_pre_state` clears the journal and leaves the
  record unpromoted (proven no-mutation for that attempt); a difference
  promotes it (`project_mutated=true`, journal cleared atomically, `was_*`
  staying at the attempt pre-state). Because a record that resolved as
  proven no-change carries `attempt_pending=false`, a later retry
  re-baselines it from a fresh probe before any new mutation — so a service
  an administrator independently installed/enabled between attempts is
  **not** attributed to this project. At uninstall a promoted record
  restores the original enabled/active state — or, for an originally absent
  unit, the absent-goal of `disable`/`stop` (only partial restoration: the
  `thermald`/`tlp` package itself is **not** removed), and a resolved
  never-mutated record (`project_mutated=false` with explicit
  `attempt_pending=false`, no `pending_pre_state`, and a consistent
  baseline — `was_present=false` only when `was_enabled=false` and
  `was_active=false`) is consumed with **no** `systemctl` verbs at all,
  leaving externally-set state exactly as it is; an inconsistent record
  is retained instead. An **unresolved attempt** — the operation ran but
  its outcome was never proven (probe failure, promotion/clear write
  failure, or interruption between the journal write and its resolution),
  or a pending-without-operation record (journaled by a successful begin,
  then interrupted before dispatch, or left behind when cleanup after a
  later begin failure cannot be confirmed) — leaves the record pending
  (`attempt_pending=true` with its `pending_pre_state`). The package phase
  journals `thermald` and `tlp` before calling `install_packages`; if a later
  begin fails, it tries to clear every journal begun by that invocation
  because no package operation was dispatched. The same rule applies to a
  failed journal write before an individual `systemctl enable`. Cleanup
  leaves earlier unresolved attempts alone. If cleanup succeeds, no new pending
  record remains; if interrupted or cleanup fails, the retained journal is
  intentionally not treated as proof of no change, because an external change
  may have occurred since the pre-state probe. Install
  then refuses further mutations with rc 1 (a retry that cannot auto-resolve
  stops before packages/enables; a failed post-operation resolution stops
  before configs/further enables), and uninstall **retains** the record,
  runs zero `systemctl` verbs for it and fails rc 1 with
  `SERVICE_STATE_UNKNOWN` — never a false verb-less success. A retry
  auto-clears a pending attempt **only** on proven net-zero (live state
  exactly equal to the journaled `pending_pre_state`); a difference is never
  promoted by diffing against the original baseline, because it may be an
  independent administrator change between attempts. If the difference
  cannot be auto-resolved, the operator decides ownership (see
  TROUBLESHOOTING.md, "Power uninstall retained"): confirmed
  project-caused → `manifest_mark_service_mutated <unit> power system`;
  confirmed external/admin →
  `manifest_clear_service_attempt_pending <unit> power system` and retry (the
  retry re-baselines from a fresh probe). Records minted by the previous
  release (`project_mutated=false` with no journal fields) are treated the
  same way as unresolved: their implied pre-state is the recorded `was_*`
  baseline, uninstall retains them, and an install retry auto-clears only
  if the live state still equals that baseline — otherwise the same
  operator remedy applies. Do not downgrade to a previous release between
  install and uninstall: its readers do not understand the journal fields.
  Records with no `project_mutated` at all (other components' legacy
  records) are unchanged: an absent `was_present` reads as present and an
  absent `project_mutated` reads as proven, so their previous restore
  behaviour is kept; power config-file records/rollback likewise keep their
  existing backup-and-restore behaviour. The power installer also validates
  the distro family **before** any baseline capture, probe, package call or
  manifest write: only `debian`, `fedora`, `arch` and `suse` (imperative
  package installation) proceed. An unknown family and NixOS now **refuse**
  with rc 1 before any change — previously the installer proceeded with a
  warning and no package step; NixOS needs declarative `configuration.nix`
  configuration instead, which this imperative installer does not mutate.
* **Group membership is recorded before it is changed.** The installer snapshots the
  original `plugdev` membership first and only then checks `usermod` rc explicitly. If
  the change fails it removes the record it just wrote (unless an older one existed), so
  uninstall will not later drop a membership the user obtained on their own.
* **plugdev ownership is decided across all components, and stale records are refreshed.**
  A full install can write two records for the same `(group,user)` (for example keyboard
  records `was_member=false` and fingerprint later records `was_member=true`). The shared
  ownership probe returns rc 0 when at least one record is explicitly `was_member=false`
  (we added the membership), rc 1 when there is **no** record for the pair, rc 3 when
  **every** record is `was_member=true` (pre-existing), and rc 2 for a missing/wrong-type
  field (fail closed, change nothing). first-wins is unchanged: any `false` authorizes
  `gpasswd -d`, and a udev rule that still references the group keeps the membership.
  After a successful `gpasswd -d` all records for that pair are consumed together
  (including a sibling's `true`), so uninstalling fingerprint before keyboard — or the
  reverse — gives the same result. On **rc 3** no `gpasswd` runs at all (all-true means we
  never added the user): if a udev rule still references the group the snapshot is kept;
  once no rule references it — the signal that every component using the group is gone —
  all stale records are consumed **with zero `gpasswd` calls**, so the next install takes
  a fresh snapshot of the real, possibly admin-changed membership. A consume failure
  fails closed and keeps the records for retry. `gpasswd -d` failure logs an error and
  returns rc 1 (the three uninstallers fold it into their exit code); no "removed" success
  is reported, and the records stay for a later retry.
* **A re-granted membership is tracked per install generation.** A group record may carry
  an optional boolean `added_by_project` (absent = legacy `false`, i.e. "no extra evidence";
  a present field of the wrong type is `MANIFEST_INVALID` and fails closed). `was_member`
  stays first-wins and is never rewritten by a reinstall. If the original snapshot was
  `true` but the user is **not** a member now — an administrator removed the membership
  while the component remained installed — this install is about to re-add it, so the
  writer sets `added_by_project=true` next to the untouched `true` snapshot. The ownership
  probe then treats that flag like an explicit `was_member=false` (rc 0), so uninstall runs
  `gpasswd -d` and removes exactly the membership this generation granted. If `usermod -aG`
  fails, `manifest_clear_group_added` clears **only** the flag (the first-wins record stays);
  consume-all removes the whole row, flag included. With no flag, an all-true snapshot still
  returns rc 3 ("never added by us": zero `gpasswd`, stale records consumed only when no udev
  rule needs the group) — the flag is never discarded just because the original was `true`.
* **An active fprintd inside a symlinked `common-*` fails the install closed.** Before any
  first-wins snapshot, manifest backup, `sed`, `pam-auth-update` call or sudo change, the
  Debian/Ubuntu installer probes every `common-*` target through `sudo` and scans for an
  **active** (non-commented) `pam_fprintd.so` module line. A symlinked `common-*` with such
  a line cannot be stripped by `sed -i` without replacing the link, so install exits
  non-zero and leaves **PAM files and the debconf selection completely untouched** (no
  snapshot is published). Unreadable targets and grep errors also fail closed; absent or
  dangling targets carry no active module. After a successful install the postcondition
  verifies the **actual** `common-*` bytes contain no active fprintd — a disabled record
  retained in the debconf selection is **not** sufficient. Fix the symlink/real target by
  hand and re-run the installer.
* **Only the module-path field counts; custom stacks fail closed.** The scan, strip and
  postcondition share one PAM rule parser. A trailing `#` comment (or an argument) that
  merely mentions `pam_fprintd.so` is **not** an active module — a non-fingerprint rule such
  as `auth required pam_unix.so nullok # fallback when pam_fprintd.so unavailable` is kept
  byte-for-byte. Bracketed controls, `\` continuations and `@include`/`@substack` are parsed
  as stack entries. Uncertain syntax, a malformed module path, or a numeric-jump/custom
  landing changed by removing an fp rule makes install **fail closed before any edit**
  (`Uncertain PAM rule syntax ... refusing to modify PAM configuration`,
  `numeric jump target identity changes after removing fingerprint module`) and leaves the
  original bytes untouched. The postcondition re-proves non-fp rule order and jump
  endpoints. "No active fp module now" and "convergence verified" are **separate facts**:
  a convergence failure is logged honestly (`convergence NOT verified yet`) and does not by
  itself prove the jump endpoints stayed stable.
* **Per-management-group stacks, argument fingerprints and force recovery (19th
  re-review).** The awk parser emits raw rule facts only; `lib/pam_stack_model.py` builds a
  separate handler stack per management group, expands `@include`, treats substack as an
  opaque frame, and fails closed when an unmodelled substack can affect a numeric jump or
  the transformation, or when topology is unresolvable/unsupported.
  (`Uncertain PAM rule syntax ... refusing to modify PAM configuration`,
  `Unsupported PAM stack topology in common-* files; refusing to modify PAM configuration`,
  `Removing the fingerprint rule ... would change a per-management-group stack or its
  numeric jump target ...`) — always **before any edit**. Every retained rule carries
  `argsfp`, an injective hex fingerprint of the complete argument vector; the non-fp
  postcondition is a **zero-addition** gate (allowlist empty by default), so an external
  tool adding or rewriting a rule fails closed
  (`a non-fprintd PAM rule or a numeric jump endpoint changed during convergence ...`).
  If T3 or the sudo verification fails after mutation, the installer **force-restores**
  `common-*` / sudo from the retained snapshot before returning rc 1
  (`PAM transaction failed after mutation; force-restoring common-*/sudo from the
  first-wins snapshot ...`); the snapshot is retained, not consumed on that path, and a
  failed forced restore returns `manual recovery required`.
* **PAM file bytes come from rollback; the debconf selection is snapshotted, converged and
  restored.** `disable_pam_fingerprint()` performs **no sed and no direct edit** of
  `/etc/pam.d/sudo` (or any distro PAM file). All bytes come from the first backup via
  `rollback_component("fingerprint")`, so an exact `pam_fprintd` line that was already present
  before installation is preserved. On Debian/Ubuntu the installer now: (1) snapshots the
  debconf `libpam-runtime/profiles` selection and every saved module file under `/var/lib/pam`
  into a sidecar next to the manifest (`pam-selection` mode `0644`, `pam-selection.saved` a
  root-owned `0700` directory) — first-wins and atomic, with every read/copy through `sudo`
  so a non-root uninstall can restore it and a root-only `/var/lib/pam` is captured; it also
  publishes a **third half**, root-owned `0700` `pam-selection.common`, recording every
  `common-*` / sudo target's bytes, mode, lstat owner, type, symlink target and absence plus
  the live savedir directory's presence/mode/owner. For a **symlink** target the recorded
  owner is the **lstat owner of the link itself**, and restore stages a same-directory
  link and uses **`chown -h` + `mv -T -f --`** so the link is never dereferenced.
  All three halves are first-wins. The savedir entry set is recorded as a checksummed,
  NUL-separated, sorted `name<TAB>type` manifest with a three-state class — `absent`, `empty` or
  `nonempty` — and compared against the live directory in the final verification; any
  **non-regular entry** (symlink, directory, FIFO/device) fails closed rather than being
  silently skipped. A legacy `.common` with no entries line degrades to a WARN-only
  best-effort check (`Legacy PAM snapshot has no savedir entry-set manifest ...`).
  (2) backs up **all** existing `common-*` files, not just
  fp-containing ones, because `--package` can rewrite any of them; (3) removes only the fp
  module lines the parser identified, by their exact parsed physical line
  ranges (`sed -i -e "<start>d"` for a single-line rule, `sed -i -e
  "<start>,<end>d"` for a multi-line rule) — never by matching the
  `pam_fprintd.so` pattern, so a comment-or-argument mention on a non-fp
  line is kept byte-for-byte — immediately closing the GDM race;
  (4) runs `pam-auth-update --package` itself so debconf and `/var/lib/pam` converge to a
  stable "no fprintd" state and a later package-triggered run is a no-op. It **never** calls
  `pam-auth-update --remove`, which deletes the debconf selection outright. On uninstall the
  order is: all external tool calls finish, then the original `common-*` / sudo state is
  re-applied from `.common`, then the **final verification** checks bytes/mode/owner/type/
  link/absence (including the lstat owner of restored symlinks), the savedir directory
  **and its full entry set**, and the selection/seen values; only when all pass are
  the selection, `.saved` and `.common` halves consumed together. A consumed manifest record
  plus an equal selection is **not** sufficient for success. A failed restore keeps all three
  halves and returns rc 1; a corrupt manifest or a surviving record skips all debconf writes
  and keeps the snapshots for retry. If removal of the last `.common` half fails after the
  other two are gone, the sidecar is rebuilt but the state is **not retryable** — the log says
  `manual recovery is REQUIRED` and the retained files must be cleaned up by hand. Non-root installers with passwordless
  `sudo` are supported throughout. Trade-off: the snapshot is authoritative, so an
  administrator who deliberately changes the selection during installation has it overwritten
  on uninstall; manually re-enabling the fprintd profile during install (e.g.
  `pam-auth-update --enable fprintd`) writes the fp line back into `common-auth` and restores
  the GDM race until uninstall. A legacy sidecar with no `.common` emits an explicit
  `Legacy PAM snapshot has no ... (best effort only)` WARN and claims **no** byte/metadata guarantee;
  a missing `.saved` while the live savedir is non-empty fails closed and needs manual
  recovery; a semantic edit to a `common-*` file (added/removed/reordered MODULE line, logged
  as `External content change detected`) returns rc 1 and retains all three halves. A
  read-only post-rollback check warns if a manifest record still covers `/etc/pam.d/sudo`
  (manual cleanup may be needed) or if the manifest is corrupt — it never modifies a file.
  Fedora and openSUSE are tracked the same way: before first mutating the distro tool,
  configure captures a first-wins baseline sidecar next to the manifest
  (`pam-fedora-baseline` records the authselect profile plus its full
  enabled-feature list, parsed from the real `authselect current` output;
  `pam-suse-baseline` records whether `pam-config -q --fprintd` reported fprintd
  enabled, plus the exact fprintd module options (empty when disabled); a
  pre-upgrade v1 baseline without an `options=` line replays as bare
  enabled/disabled with empty options and logs a warning that a pre-upgrade
  debug option cannot be recovered from it). On uninstall the baseline is restored only when that file exists and
  rollback is complete — for authselect by diff-replaying the feature list and
  verifying by re-reading the live state — and consumed only on success; with no
  baseline the distro tool is never called. Restoring replays the captured
  profile and feature set, so authselect/pam changes an administrator made
  between install and uninstall are reverted to the pre-install baseline (the
  same trade-off as the Debian selection snapshot). A failed capture (for example
  `authselect current` with no profile selected) fails configure closed before
  any mutation. A pending PAM snapshot whose kind does not match the current
  distro family (cross-family) fails closed with manual-recovery guidance,
  and an openSUSE config carrying non-replayable fprintd options (anything
  beyond `--fprintd-debug`) refuses configure fail-closed before any mutation.
* **Uninstall only touches components this project installed.** Every component
  uninstaller probes the manifest first (`manifest_component_state` in
  `lib/backup.sh`): a missing manifest, or a valid manifest with no entries for
  that component in `records`, `services`, `groups`, `packages[]` or
  `actions[]`, is a
  **no-op returning 0** — no service is disabled, no file or seed is touched, no
  package is removed. For keyboard this probe runs after the fail-closed
  manifest-load gate and the legacy keyd-link component backfill
  (`_normalize_keyd_link_manifest_component`), which may rewrite that one
  manifest record — a manifest-only write — before the probe decides; no
  service, group or file side effect precedes the probe. For fingerprint
  this probe likewise runs after its operation-entry recovery gate, which
  may commit or clear a pending meson install-plan journal (a
  manifest/journal-only write) before the probe decides; a journal that
  cannot be recovered fails the whole operation closed rc 1 with the
  journal and backups retained. (This includes the EC binary and the
  keyboard backlight service, which are only ever executed or disabled for a
  tracked component — for EC that gate is per-target; see the EC reset
  bullet below. Keyboard backlight disables are likewise scope-exact; see
  the keyboard bullet below.) A **corrupt**
  manifest fails closed with rc 1 and zero side
  effects. One exception: if the manifest records are already drained but a PAM
  restore snapshot is still pending, the fingerprint uninstaller proceeds so that
  pending restore can complete. When fingerprint rollback (or the seed record)
  fails, the group/package/udev/ldconfig cleanup remains gated (records retained
  for retry), but the PAM restore is still attempted: `lib/pam.sh` self-gates it
  and refuses to run while PAM manifest records survive, so a non-PAM rollback
  failure does not strand the PAM sidecar/baseline. The `libfprint-crfpmoc`
  package is removed **only** when it is project-owned: a `packages[]`
  record exists, recorded only when the package was proven absent-clean
  before installation or was already project-owned (prebuilt installs
  record it after a postcondition check; source installs never do). A
  pre-existing package — including one this project later installed over
  or upgraded — gets no removable ownership record and is left in place,
  as is a package installed **before ownership tracking** (or whose record
  write failed); the log warning tells you to remove it manually via your
  package manager (for example `apt`) if desired. Removal also needs
  proven identity continuity: only a complete recorded evra+arch identity
  plus a successful live package-manager query matching it authorizes
  removal — a query failure, an unreadable record, a legacy/partial
  identity (missing evra or arch), or a mismatched identity (externally
  replaced) removes nothing and retains the record. For a legacy/partial
  record the recovery is manual: remove the package via your package
  manager, then re-run uninstall so the strictly-absent query consumes
  the stale record. This proves only that the same evra/arch is installed:
  an external reinstall of the identical evra/arch is indistinguishable
  via the package databases. On a reinstall over an already-owned
  package, the recorded identity is refreshed only when the old full
  identity matches both the initial and the pre-candidate live
  identities. When continuity cannot be proven, the stale record is
  revoked **before** the candidate transaction runs — durably removed
  up front, so a candidate reinstalling the recorded identity can
  never silently re-authorize automatic removal — and the package
  stays installed with no automatic-removal right. If that revocation
  cannot be persisted, the candidate install is refused outright
  (rc 3, `revoke-failed` guidance): the candidate transaction is never
  attempted and the package is left exactly at its pre-candidate
  snapshot. Except on Arch, the
  transaction is first simulated as an advisory pre-check whose plan
  must be exactly `libfprint-crfpmoc` (no other removals or installs;
  the apt summary accepts **any** `not upgraded` count, and a harmless
  `apt autoremove` advisory block — token-validated, then discarded,
  never executed — does not reject the plan; the zypper parser accepts
  both `will be REMOVED` and `is/are going to be REMOVED` headers);
  an unknown or larger plan removes nothing, retains the record, and
  directs you to inspect reverse dependencies (for example stock
  `fprintd` consumers) and remove manually via your package manager if
  desired. The simulate does not prove the executing transaction: the
  real apt/dnf/zypper removal runs interactively with stdin inherited
  **and manager auto-confirm explicitly disabled** (`apt-get -o
  APT::Get::Assume-Yes=false -o APT::Get::Assume-No=false`; `dnf
  --setopt=assumeyes=False --setopt=defaultyes=False
  --setopt=assumeno=False`; zypper has no auto-confirm config
  mechanism, and `--non-interactive` is never passed), so local manager
  configuration cannot bypass the prompt: the executing manager's own
  prompt shows the executing plan and requires confirmation. A non-TTY
  run refuses automated removal, retains the record, and prints the
  exact manual removal command. Arch needs neither simulation nor a
  TTY: `pacman -R --noconfirm` is a single automatic transaction and,
  without `-s`/`-u`, refuses to break dependencies rather than cascade.
  The record is consumed only after the removal and a package-manager
  absence check succeed.
  On an **unknown distro family** the uninstall instead fails closed with
  rc 1 while owned state is pending — an owned `libfprint-crfpmoc` package
  record, or a PAM restore snapshot (`pam-selection*` / `pam-fedora-baseline` /
  `pam-suse-baseline`) next to the manifest — logging manual-recovery
  guidance (remove the package via your package manager / restore the PAM
  snapshot manually; see the log for the exact paths) and retaining the
  ownership/PAM records for retry, rather than reporting success while they
  are stranded; after manual removal, a retry under a recognized family
  consumes the record. With nothing owned pending, an unknown family still
  just warns and leaves the package untouched (rc 0). Likewise, if
  backfilling `component=keyboard` on a legacy component-less
  `/etc/keyd/default.conf` manifest record fails, the
  keyboard uninstall fails closed with rc 1 before any side effect, with
  the record retained for retry — fix the backfill failure, backfill
  `component=keyboard` manually, or remove the record (see the log).
* **The fingerprint seed's ownership is intent-recorded at install start
  and completed only at a finished deployment.** Before first driver use
  the installer records whether `/var/lib/fprint/crfpmoc.key` already
  existed (a pre-existing seed is backed up, never overwritten). For an
  absent seed that first record is only an intent (`was_existing=false`
  with no `added_by_project` flag) — absence at install start is not
  proof this lifecycle created a later seed. It becomes consumable
  created-ownership only after the deployment completes **and fprintd
  activation is verified in that same run** (the `fprintd` restart and
  the `fprintd-list` probe both succeed, with the seed still absent
  just before PAM/service configure). Unverified activation alone does
  **not** fail the install, but the intent is retained and the seed
  will be kept on uninstall. An
  incomplete install therefore keeps its seed on uninstall: the intent
  record is stripped, the seed stays, and the log gives manual-removal
  guidance (`sudo rm /var/lib/fprint/crfpmoc.key`, then re-enroll if
  desired). Uninstall likewise deletes the seed only for a
  completed-install created record, restores a pre-existing seed from
  its install-time backup, and **keeps** a legacy/untracked seed.
  Records minted by this PR's earlier (pre-fix) commits with
  `was_existing=false` + `added_by_project=true` are grandfathered as
  created; for an early-failed install from those commits, check the
  seed (back it up if it may have been created externally) before
  uninstalling. A direct `rollback_component` call likewise retains an
  intent/legacy seed record and keeps the seed. Seed failures retain
  the records for retry.
* **EC hardware resets are staged, trust-gated, and run only with
  reset evidence.** A standard install never changed charging or fan
  state, so its uninstall does **not** run `battery-full` or `fan-auto`.
  After a successful daemon reload, the installer records
  `battery-full-pending` immediately before `enable --now`. It records
  `battery-full` after activation succeeds and installs the resume hook
  last. Either authorization covers a possible charging change.
  If a fresh, disabled and inactive installation never reached activation
  and no earlier authorization or hook could have changed charging,
  uninstall rolls back the files without resetting charging or stopping
  the service. Before writing `uninstall-quiesced`, the uninstaller checks
  again that the service is inactive and either disabled or confirmed
  absent. If the service has started, become enabled or cannot be checked,
  it leaves the files and records in place. Dry runs preview the same refusal.
  Repeating `--enable-battery-limit` keeps a matching executable project
  hook in place. To upgrade an older recorded hook, complete EC uninstall
  before reinstalling with `--enable-battery-limit`.
  If a reset is required and the installed resume hook cannot lock its original inode,
  uninstall disables the hook and saves the boot ID in its
  `user.c640_ec_disabled_boot` extended attribute. Reboot and rerun
  uninstall so previously dispatched hooks cannot undo the reset.
  If extended attributes are unavailable, verify that the project hook
  at `/usr/lib/systemd/system-sleep/c640-ec-sleep.sh` has no execute bits,
  reboot, then move that disabled file outside the hook directory and
  retry uninstall. Keep the manifest and backups intact.
  An interrupted older install may have recorded the EC resume hook
  without a service record or reset authorization. That hook could have
  run on resume, so uninstall reports an unknown charging state and skips
  the reset. Check the charge mode after uninstall. If you want full
  charging, run `scripts/c640-ec-control.sh battery-full` from a trusted
  checkout.
  Service records carry an **explicit scope**: `manifest_add_service` requires
  the caller to state `system`/`user` and never infers scope from a
  same-name unit in the other scope (the dedup key is
  name+component+scope, and rollback deferral is scope-specific, e.g.
  `c640-battery-limit.service@system`). Service-state capture now
  requires proven `is-enabled`/`is-active` outputs — installs refuse
  to mint a baseline record (and EC enable stops) when the pre-install
  state cannot be proven, e.g. in a systemd-less container; fix the
  query and retry. Runtime-only enablement (`enabled-runtime`) is
  likewise refused, because no restore path can reproduce it
  faithfully — a persistent `enable` on uninstall would outlive the
  reboot-scoped baseline; make the enablement persistent
  (`systemctl enable <unit>`) or fully disable the unit, then retry.
  At the EC enable and uninstall
  entries, a lone legacy wrong-scope battery record is migrated to
  system scope and flagged `scope_migrated_unverified`: its `was_*`
  values were captured from the wrong manager, so they are preserved
  verbatim but **not** trusted as the pre-install system-scope state.
  Enable and uninstall therefore refuse (leaving the flagged record
  for retry) until an operator verifies that `was_enabled`/`was_active`
  are the verified pre-install **system**-scope values, corrects them
  if needed, and removes `scope_migrated_unverified` from the record
  in the manifest, then retries. A manifest carrying **both** scopes
  (or duplicates) refuses with recovery guidance (manually remove the
  stale user-scope record, keep the system record, then retry) and is
  left byte-identical. The same **remove-before-retry** order applies to
  the final assertion in a staged uninstall: if a stale user-scope battery
  record remains after the rollback, remove it manually **before**
  retrying — a retry first migrates a lone user-scope record to system
  scope flagged `scope_migrated_unverified` and refuses at that unverified
  gate instead of reaching the final assertion again. Known limitation: a record already migrated to
  system scope by an earlier (pre-fix) build carries no marker and is
  indistinguishable from a record captured correctly in system scope;
  if such a legacy migration is suspected, audit its `was_*` values
  manually against the pre-install system unit before uninstalling.
  Similarly, a record minted by a pre-fix build from an
  `enabled-runtime` baseline (`was_enabled=true`) is indistinguishable
  from a canonical persistently-enabled record; if such a baseline is
  suspected, audit its `was_*` values manually against the pre-install
  unit before uninstalling. A successful EC
  uninstall leaves **no** EC service records in any scope and no EC
  `actions[]` markers: success is unreachable while a user-scope
  battery record survives. A legacy service record without
  activation evidence still requires an explicit reset. The daemon may
  have changed charging state, and an already-inactive service's
  `ExecStop` cannot be relied on to have run. Installing or enabling
  EC utilities is refused while an EC uninstall is still pending (any
  retained uninstall stage marker; the install-time
  `battery-full`/`battery-full-pending` authorizations alone do **not**
  gate, so a crashed-install retry stays possible) — finish the
  uninstall first, since redeploying mid-uninstall would resurrect the
  daemon/files under stale stage markers. Uninstall is staged —
  quiesce (disable) → reset command → artifact rollback (with the
  battery service deferred) → daemon-reload → original enabled/active
  state restored on the rolled-back unit — and a partial failure
  retains the stage markers so a retry runs only the remaining
  stages, including after the binary/unit have already been consumed
  (a retained reset milestone skips the command, and the original
  active service is restarted only after the rollback and reload, on
  the restored unit). Retries also verify **live** quiescence
  (`systemctl is-active`), because retained stage markers prove the
  daemon was quiesced when written, not that it still is: at the
  files-done stage an active daemon refuses with stop-the-service
  guidance (markers/records retained — the trusted binary/unit are
  already rolled back, so this run can neither re-disable nor
  re-reset). Stage 7 checks both `systemctl is-enabled` and
  `systemctl is-active` against the original values before consuming the
  service record. A successful command alone cannot establish either
  value. A confirmed absent unit satisfies only a disabled, inactive
  goal with a strictly inactive probe. A mismatch or unknown state
  retains the goal for retry.
  Stage 8 removes `uninstall-service-restored` last. If cleanup fails
  after the service record is consumed, a retry can leave the restored
  service running only with evidence of the original unit, no remaining
  reset authorization and a confirmed absent EC binary record. An original
  unit can have the same contents as the project copy. In that case the
  file rollback records the restored unit’s device, inode, change time
  and SHA-256 digest together with both service goals. The terminal
  marker carries this evidence through cleanup. Replacing the restored
  file, even with another identical copy, invalidates the evidence.
  For a symbolic link, both the link and its regular-file target must
  match the recorded identity. Battery-limit setup refuses to overwrite
  an existing `/dev/null` mask or a unit whose enablement cannot be
  restored as `enabled` or `disabled` (for example, `static` or `alias`).
  A confirmed absent unit permits a fresh install. If a vendor unit is
  present without a local override in `/etc/systemd/system`, setup refuses
  the opt-in before deployment, even if the vendor unit is disabled.
  When restoring a mask from an older backup,
  the uninstaller requires a disabled, inactive goal and verifies that
  systemd reports `masked` and `inactive` before clearing the record.
  For older records relying on different
  contents, both files must be readable regular files and
  `cmp` must return 1. A comparison error proves nothing.
  Without that evidence, a retry with **no service record**
  (`svc_owned=0` — reset authorization or retained quiesce/reset stage
  markers, but no record owning the daemon) requires the daemon to be
  verified inactive before any reset: an active or unprobeable daemon
  refuses rc 1 with all markers/records retained and stop-the-service
  recovery (`sudo systemctl stop c640-battery-limit.service`, then retry),
  because this uninstall cannot disable a daemon it does not own. Stage 2
  re-probes `is-active` immediately before writing the
  `uninstall-quiesced` marker on these unowned paths — so a daemon
  restarted during the trust compute refuses there too instead of being
  staged as quiesced. A fresh tools-only uninstall (no service record, no
  reset authorization, no retained markers) is held to the same Stage 2
  quiesce probe: a same-name daemon that is active or unknown refuses
  before any marker is written (stop it manually, then retry); a stopped
  foreign daemon lets the tools uninstall proceed but is **not** restarted
  by the uninstaller (no service record owns it — restart it manually if
  wanted), and its enabled state is untouched. Before the files stage, a reactivated daemon is
  re-disabled and re-reset **only after** the full trust preflight
  passes, and if that check fails the retained reset evidence is kept
  intact (stop the service manually, then the retry drains via the
  recorded reset milestone). An inconclusive probe likewise refuses with
  all evidence retained. Whenever a later stage would still execute the
  installed binary or its unit's `ExecStop`, trust is proven first,
  before the pre-disable: the installed `c640-ec-control` must be
  under its ec record and byte-identical (binary and runtime libs) to
  the uninstalling checkout, and the installed binary and pinned runtime
  libraries must be **regular non-symlink files** — a symlink to a
  byte-identical copy would make the executed binary resolve its sibling
  libraries from outside the pinned lib dir, bypassing the byte compares;
  a trust refusal on this or any other trust check retains everything for
  retry. An installed copy resolves its runtime
  libs only from the pinned `/usr/local/lib/c640-ec` (never same-named
  files in `/usr/local/lib`), and — when the service is owned — the
  effective systemd unit verified via `systemctl show`
  (`FragmentPath`, `DropInPaths`, `ExecStart`, `ExecStop`) must match,
  with the on-disk unit byte-compare retained. Drop-in overrides
  refuse with recovery guidance (remove the drop-ins and
  restore/redeploy the matching artifacts, then retry). Any reset or
  trust failure before reset completion is recorded
  retains the binary and its records for retry; finishing the
  uninstall then still requires redeploying the matching binary
  so the checks pass on retry — via this checkout's EC install step
  when no stage marker is retained yet, or by manually restoring the
  matching binary/unit files when an EC uninstall is already pending
  (the install pending-gate above refuses `install-ec.sh` until it
  finishes). Running `scripts/c640-ec-control.sh battery-full` manually
  from a matching checkout resets charging state only; by itself it
  does not redeploy the binary, so the retry still fails the same
  trust gate until the redeploy happens. A reset never claimed
  successful without its proven result is never reported as done.
  That retention covers both failure codes of the reset command:
  `battery-full` rc 1 (failed) and rc 2 (unsupported/unavailable — no
  sysfs `charge_behaviour` and no `ectool`) alike keep the binary, stage
  markers and records for a retry; neither is reported as done.
  Sensor-unknown rc 2 is a separate path, not a `battery-full` case: an
  unknown AC-online reading, or an unknown capacity reading while on
  AC, makes `battery-limit`/`battery-eval` (via `eval_battery_limit`)
  refuse to write and return rc 2 — `battery-full` does not consult AC
  or capacity at all, so it has no sensor-unknown rc 2. On a non-zero
  reset the uninstaller logs the first 300 bytes of the reset command's
  stderr (all of its captured stderr, not a `RESULT:` extraction),
  flattened as one bounded line (`c640-ec-control battery-full
  output: ...`, every non-printable byte — NUL/CR/LF/TAB/ESC and other
  controls — and every backslash flattened to `_`) next
  to the `battery-full failed (rc=...)` error; that captured prefix
  carries the `RESULT:` detail line following the preceding INFO
  line in the same stderr **only when the preceding output fits within
  the 300-byte bound**. Stage 2's pre-disable failure is logged the same
  bounded way next to its `Failed to disable
  c640-battery-limit.service (rc=...)` error (`c640-battery-limit.service
  disable error output: ...`, first 300 bytes then flattened identically;
  a generic "output unavailable" line if the temporary capture file could
  not be created). Wording matters for a successful reset too:
  when sysfs `charge_behaviour` is applicable, the charging state is
  verified only by the final read-only read-back after any `ectool`
  call (sysfs is never rewritten after `ectool`, so an `ectool`/
  firmware clobber is caught there). An ectool-only rc 0 is therefore
  **accepted (hardware state unverified)**. This is sufficient to
  continue teardown. The `uninstall-reset-done` marker records the
  outcome so a retry can skip the command without claiming hardware
  verification. Older markers without an explicit outcome provide no
  evidence of read-back.
  On the install side, EC-tools udev setup is likewise qualified rather
  than silently successful, with the outcome depending on whether a
  membership change is attempted. If `groupadd plugdev` fails, the group
  is still absent, and the resolved user exists (non-root) so adding
  them to `plugdev` is attempted, that membership setup fails and the
  install returns rc 1 immediately — no success banner (qualified or
  plain) is reached. Only when no membership is attempted — the resolved
  user does not exist (warned and skipped), or there is no non-root
  resolved user — does a failed/absent `groupadd` still let the install
  exit rc 0 with the tools deployed, ending with the qualified banner
  (`udev rules may apply on next boot`) instead of plain success.
  Separately, `udevadm control --reload-rules` / `udevadm trigger`
  failures and a failed `chmod 0660 /dev/cros_ec` likewise leave rc 0
  with that qualified banner. A dry run ends with only its dry-qualified
  "Would install c640-ec-control (dry run; nothing was installed)" line,
  with no success banner or run hints.
* **The generic backup-restore entry point never rolls back EC or
  keyboard directly.** `scripts/backup-restore.sh --rollback ec` — and
  the default/`all` rollback — route EC through the staged EC uninstall
  subprocess **first**, then keyboard through the staged keyboard
  uninstall; on either failure the entry point exits non-success
  **before any generic rollback runs**, so other components stay
  untouched and no `all`-restored/`finished!` claim is made (a missing
  `ec/install-ec.sh` or `keyboard/install-keyboard.sh` fails closed the
  same way). Only after both staged uninstalls succeed does the generic
  rollback run, and its `all` pass **excludes `ec,keyboard`** (their
  records are retained verbatim); an explicit `--rollback ec` or
  `--rollback keyboard` then exits without running the generic rollback
  at all. The entry point accepts only `--rollback [COMP] [--dry-run|-n]`
  with COMP one of `audio`, `ec`, `fingerprint`, `keyboard`, `power`,
  `all` (default `all`); unknown components or extra/unknown arguments
  are refused before any staged or generic rollback, and `--dry-run`
  (equivalent to `DRY_RUN=1`) previews without making changes. A direct
  `rollback_component keyboard`/`all` call likewise
  refuses while deferred-restore evidence is pending — finish via the
  keyboard uninstall instead.
* **Keyboard backlight cleanup is scope-exact, ownership-gated and
  quiescence-gated.** The
  user/global (`--global disable` after a `--user stop`) and system
  (`disable --now`) `c640-kbd-backlight-sync.service` quiesces each
  require their own scoped manifest service record; a foreign same-name
  unit in any scope is left untouched. The uninstall is staged: a
  pending cleanup is first bound to its capturing user's uid — a retry
  under a different user, or with an invalid/legacy sidecar, is refused
  **before any disable** with zero side effects (evidence retained);
  only a marker with no sidecar binds to the current user (with a
  warning). The deferred original-service restore carries its **own**
  bound identity for the whole uninstall (sources, in priority order:
  the service record's recorded owner (`owner_uid`/`owner_user`,
  written at install capture), the pending-restore sidecar, then the
  cleanup sidecar uid). Intact daemon/service file records are NOT
  ownership evidence and never bind a record to the current user. All
  present sources must agree and the current user must match the bound
  owner; any disagreement, a corrupt/partial owner, an invalid restore
  sidecar, or **no evidence at all** is refused as ambiguous with zero
  service mutations — the restore is never rebound to whoever happens
  to retry it, and the same holds for a legacy record whose file
  records are still intact. The backlight lifecycle is single-user:
  install, reinstall and uninstall all run as the record owner, and a
  cross-owner (re)install is refused before any deployment (see the
  install rule below). Legacy recovery (no environment override):
  verify the original user who installed the backlight service, then
  annotate the user-scope `c640-kbd-backlight-sync.service` manifest
  record with `"owner_uid":<int>,"owner_user":"<name>"` (a
  root-created record annotates `0`/`"root"`) and rerun as that user,
  or remove the stale `kbd-backlight-service-restore` marker and
  `kbd-backlight-restore-pending` sidecar (only if no deferred restore
  is genuinely owed) and rerun. It then quiesces each recorded scope
  (user scope: `--user stop` where the bus exists plus `--global
  disable`, verified inactive; system scope: `disable --now`, verified
  inactive — gate-1 failure aborts before any new marker is persisted,
  before any record is consumed or rolled back, retaining any
  pre-existing marker). The user-scope quiesce deliberately uses
  `--user stop`, never a per-user disable: the installer only ever
  changed **global** enablement (`--global enable`), so a pre-existing
  per-user local enablement was never captured and uninstall leaves it
  untouched. Forward-only recovery note: installs already uninstalled
  by pre-fix builds DID lose that per-user local enablement (the old
  gate-1 disabled per-user); restore it manually with
  `systemctl --user enable c640-kbd-backlight-sync.service`. It then
  persists a durable
  `kbd-backlight-cleanup` marker plus the daemon-saved brightness bound
  to that uid (`saved=<token> uid=<uid>` beside the
  manifest, first-wins), so a partial rollback that consumes the backlight
  file records while an unrelated record fails cannot strand the cleanup: the
  retry still runs it from the marker. Whenever a deferred service
  restore is owed (a user/system backlight service record), a distinct
  `kbd-backlight-service-restore` marker plus a
  `scopes=<system|user|user,system> uid=<none|uint> user=<none|name>`
  sidecar (first-wins, beside the manifest) are minted at the same
  pre-rollback point — even when no brightness cleanup is owed — in the
  order cleanup sidecar → cleanup marker → restore sidecar → restore
  marker. After the file rollback, the hwdb/udev refresh still runs
  best-effort and **never gates the cleanup** — the brightness/state
  cleanup still runs even when the file rollback (or that refresh)
  failed, while the deferred service restore below **is** gated on the
  rollback/group outcome. The systemd **daemon-reload is different**:
  for each scope whose service record remains, a verified reload is
  required before gate-2 and before any original-service restore
  (`sudo env LC_ALL=C systemctl daemon-reload` for the system scope;
  `sudo -u <bound user> … systemctl --user daemon-reload` for the user
  scope; a user scope with no bound-user manager fails only when the
  original service was active). Any required reload failure skips
  gate-2, the brightness cleanup, the service restore **and** the
  evidence consume with everything retained for retry — the restored
  unit definition must be provably loaded before it is started/stopped
  or its record consumed. Gate-2 then re-verifies quiescence for each
  quiesced scope (one stop attempt plus re-verify; only an exact
  `active` probe triggers the stop, and transitional/`failed`/unknown
  is-active output fails closed) before any brightness/state cleanup;
  if a scope is still active or the probe is inconclusive, cleanup is
  skipped with both markers and sidecars retained for retry. Brightness
  is restored only from the sidecar token (never a half-max heuristic),
  verified by reading the sysfs node back after the write; with no valid
  saved value the brightness is left unchanged with manual-setting
  guidance. As soon as the brightness restore and the state cleanup
  have both verified, completion is recorded durably in a
  `kbd-backlight-cleanup-done` marker **before the original service is
  restarted** (if that record cannot be written, everything is
  retained with the original never started, so replaying the cleanup
  on retry remains safe); a retry that sees this marker skips the
  quiesce and the brightness/state cleanup entirely and only
  verifies/finishes any outstanding original-service restore before
  draining the evidence — it never replays brightness/state cleanup
  against state the restored original service now owns. The backlight service records are deferred through the
  rollback (scope-qualified) and their original enabled/active state is
  restored (for the user scope, the restored enablement is the
  **global** enablement captured at install — `--global
  enable`/`--global disable` — while the active state is restored
  per-user with `--user start`/`--user stop`; per-user local
  enablement is untouched) — only after the file rollback and group removal succeeded,
  the required reload succeeded, and the cleanup (if owed) verified —
  and only then is each deferred service record consumed. **All pending
  evidence is consumed last**, after that restore: cleanup action →
  cleanup sidecar → cleanup-done action → restore sidecar → restore
  action, each verified gone, stopping at the first failure with the
  remainder retained (the cleanup-done marker is removed only after
  the cleanup action and sidecar are gone). Any
  write/read-back, deletion or consume failure is reported as
  incomplete (never as "restored") and retained for retry, and a crash
  anywhere after mint retries idempotently (consumed scopes skip; a
  marker-only tail drains through the final consume). Installing while
  a cleanup **or restore** is still pending (the cleanup,
  cleanup-done or restore marker, either sidecar, corrupt marker
  probes included) is refused — finish the
  uninstall first. Installing (or reinstalling) as anyone other than
  the recorded owner of an existing user-scope backlight service
  record is likewise refused before any deployment, as is every
  install over a legacy record with no recorded owner until it is
  annotated (see above) — `DRY_RUN` previews both refusals.
* **Concurrent install/uninstall runs cannot lose tracking records or leave untracked
  deployments.** Each component installer takes ONE operation-level lock around its whole
  transaction — backup/record → deploy files and services → finish or rollback — through
  `run_manifest_operation()` in `lib/backup.sh`. Nested helpers (the backup gate, group
  helpers, the keyd-link normalizer and `rollback_component()`) re-enter the same lock via
  `MANIFEST_LOCK_DEPTH`, so a concurrent uninstall cannot consume a just-written
  `was_existing=false` record while the target file is still absent — which would leave a
  deployed file on disk with no manifest record and no way to remove it later. The lock is
  acquired before the fail-closed validation gate and held through the final atomic replace,
  and every manifest read-modify-write re-reads the document inside it, so one process's
  first-wins backup/service/group records cannot be overwritten by another. Each writer uses
  a unique `.install-manifest.*.tmp` file in the manifest directory (fsync + `chmod 0644` +
  `os.replace`) so parallel writers cannot clobber each other's temporary file. `DRY_RUN`
  takes no lock and creates no lock file.
* **The lock file is root-only and safe against hostile paths.**
  `$MANIFEST_DIR/.install-manifest.lock` is a root-owned `0600` regular file (an older `0644`
  lock is upgraded on first use), so an unprivileged peer account cannot even open it, let
  alone hold an exclusive `flock` and starve every installer for the whole wait window — a
  non-root shell can still run an installer because acquisition is delegated to a short-lived
  root helper started via passwordless `sudo`. That helper is launched with `coproc sudo bash
  -c`: it owns fd 9, takes the bounded `flock -x -w` wait (`CROS_ENABLEMENT_MANIFEST_LOCK_TIMEOUT`,
  default 10s), prints `READY`, then blocks reading its stdin. Closing the parent's write fd
  makes the helper see EOF, exit and let the kernel release the flock, so a crash or `kill -9`
  cannot leave a stale lock (there is deliberately no EXIT/INT/TERM trap). Symlinks and
  non-regular lock files are refused. `CROS_ENABLEMENT_MANIFEST_DIR` must be an **absolute
  path** (otherwise `must be an absolute path`), and **any literal symlink component is
  rejected** — even a root-owned, otherwise safe one — logging `contains a symlink` and
  `untrusted symlink`. This is a deliberate fail-closed choice: a symlink can hide a real
  target in a user-writable tree whose owner could rename the lock. The gate canonicalizes
  the deepest existing prefix with `realpath -e` and re-appends the missing layers
  (first-time creation is still supported), then runs the root-controlled check on the
  **real** path — a non-root-controlled canonical ancestor logs `untrusted realpath
  ancestor`. The direct parent must be **root-owned** — a caller-owned parent can rename a
  live lock inode, so ownership by the current EUID/UID no longer qualifies and a wrong
  owner logs `must be root-owned` — and must not be group/other-writable (`mode & 022 == 0`,
  so keep `/var/lib/cros-enablement` at `0755`). Every ancestor is also checked: a
  non-root-owned or group/other-writable layer without a sticky bit fails closed with
  `not root-controlled` (a root-owned sticky world-writable layer such as `/tmp` `1777` is
  allowed). A custom lock parent under a user-writable tree is therefore refused. The root helper
  compares the `(dev,ino)` of fd 9 (via `/proc/$$/fd/9`) with the lock path and
  checks fd owner `0`, mode `600` and regular-file type — all inside the process that actually
  holds fd 9 — so an inode swap during init or while waiting for `flock` fails closed.
  Inside that same process the holder also re-derives `realpath -e "$dir"` and requires it
  to equal the handed-in directory, otherwise it prints `FAILED:canonical`; every real
  ancestor must be uid `0` and either not group/other-writable or root-owned with a sticky
  bit, otherwise `FAILED:ancestor`. The holder also pins the direct parent with **fd 8**,
  re-checking uid `0`, `mode & 022 == 0`, directory type and the parent's `(dev,ino)` against
  the pathname; any mismatch prints `FAILED:parentdir` and aborts before the lock is taken,
  defeating a rename that would let a second process lock a fresh inode while the first
  holder is live. Missing `flock`, a timeout or any failed check leaves the manifest bytes
  intact and returns rc 1.
* **Long-running operations may need a larger lock timeout.**
  `fingerprint/install-fingerprint.sh --source` holds the operation lock across the
  `git clone`/build/compile steps, so a parallel install/uninstall can hit the default 10s
  wait and fail closed. Raise `CROS_ENABLEMENT_MANIFEST_LOCK_TIMEOUT` (for example to `300`)
  before starting a parallel operation in that window.

---

## 🛠️ Per-Module Uninstallation

* **Remove only the audio UCM configuration**:

  ```bash
  ./audio/install-audio.sh --uninstall
  ```

* **Remove only the fingerprint udev rules, PAM config and system-sleep
  hook**:

  ```bash
  ./fingerprint/install-fingerprint.sh --uninstall
  ```

  *(This restores the backed-up `libfprint` libraries, `60-cros-fp.rules` and
  sudo/`common-*` PAM bytes via manifest rollback — uninstall never sed-edits
  `/etc/pam.d/sudo`, and a `pam_fprintd` line already present is kept. It also
  restores the snapshotted debconf profile selection and `/var/lib/pam` files with
  `debconf-set-selections` + `pam-auth-update --package` once rollback is confirmed.
  It removes the `fprintd-sleep.sh` system-sleep hook and handles
  `/var/lib/fprint/crfpmoc.key` by its install-time record (completed-install
  created seeds are deleted, pre-existing seeds restored from backup, and
  legacy/untracked and incomplete-install intent seeds kept; remove such
  a seed manually and re-enroll if desired),
  drops the installer-added plugdev membership (ownership decided across all
  components, including per-install `added_by_project` evidence), and rolls the
  service states back. Only project-owned `libfprint-crfpmoc` packages are
  removed (see the package paragraph above).)*

* **Remove only the keyboard top-row mapping & backlight sync** (5 artifacts above):

  ```bash
  ./keyboard/install-keyboard.sh --uninstall
  ```

  > This removes all 5 keyboard artifacts, disables the backlight user
  > service globally and the system unit only with their own scoped manifest
  > service records (foreign same-name units untouched), and — only with
  > daemon + service-file + user-service ownership evidence — restores
  > brightness to the daemon-saved value when valid (verified by
  > read-back; otherwise leaves brightness unchanged with manual
  > guidance) and cleans
  > `/run/c640-kbd-backlight/state`
  > and `/run/user/$UID/c640-kbd-backlight.state`; these cleanups are
  > retained for retry via the uid-bound cleanup marker/sidecar persisted
  > after the gate-1 quiesce and before rollback — a retry under
  > a different user is refused before any quiesce, gate-2 re-verifies
  > quiescence before cleanup, and installing while the cleanup is
  > pending is refused (see the keyboard bullet above).
  > It also drops installer-added
  > `plugdev` membership (ownership decided across all components;
  > pre-existing memberships kept; a `gpasswd -d` failure returns rc 1).
  >
  > If you installed with `--with-keyd`, it also removes `/etc/keyd/cros.conf`
  > and any legacy `/etc/keyd/default.conf` symlink that pointed to `cros.conf`
  > (restoring the pre-install backup when one exists) and disables the `keyd`
  > service.
  >
  > **Upgrade window:** the root commitment marker is `<token> <dev:ino> <value>`
  > (3 columns; a legacy 2-column marker fails closed) and the resume flag is
  > `<token> <epoch> <action> <committed_value>` (4 columns; a legacy 3-column flag is
  > still accepted by the daemon, with the committed value authoritative when present).
  > Upgrade the hook and daemon **as one package** — a new hook with an old daemon can
  > publish a flag the old parser cannot read. `python3` is a runtime dependency of
  > `pre`/`post` for both publication and the single-fd byte-exact verification.
  >
  > **Real-machine observation (read-only, 2026-11-26):** the local host is an HP c640
  > class device (DMI `Google` / `Dratini` / `HP` board, coreboot `MrChromebox-2606.1`,
  > hostname `ubuntu-c640`, kernel `7.0.0-44`; LED node present, `max=100` / current `30`),
  > but `/usr/local/bin/c640-kbd-backlight-sync` still matches `a03e4a0`, which predates
  > all four nineteenth-re-review fixes (observed at the time of the read-only audit).
  > At that time the backlight staying on when the screen blacks out was a known
  > limitation of the then-current daemon (not a regression); idle-dim following
  > covering that observation is now implemented (issue #69 stages 1–3) and
  > enabled by default since stage 5b (opt-out via drop-in
  > `Environment=C640_KBD_ENABLE_IDLE_DIM=0`); verified opt-in on this machine
  > on 2026-12-12 (stage 5a — see [verification.md](verification.md)). Real S3 /
  > lock-unlock on that HEAD was pending at that time.

* **Remove only the power management tweaks** (logind config, suspend
  helpers, TLP config, thermald service enablement):

  ```bash
  ./power/install-power.sh --uninstall
  ```

  > [!WARNING]
  > After uninstalling the power module, **reboot** (or log out and back in)
  > — do **not** run `systemctl restart systemd-logind`. With an active
  > desktop session, restarting `systemd-logind` logs everyone out (the
  > session leader is lost on deserialization), which looks exactly like a
  > system crash (verified on an HP Pro c640, 2026-08-18).

* **Remove only the EC tools and services** (including the 90% battery
  protection `c640-battery-limit.service` and `c640-ec-sleep.sh`):

  ```bash
  ./ec/install-ec.sh --uninstall
  ```

---

## 🔋 Note: 90% Battery Protection Service

`./ec/install-ec.sh --enable-battery-limit` installs and starts
`c640-battery-limit.service`, which keeps the battery at 90% charge to
prolong its lifespan. It is removed automatically by
`./ec/install-ec.sh --uninstall` and by `./setup.sh --uninstall`.
If the checkout's battery-limit unit or sleep-hook source is missing or
unreadable, the enable step refuses rc 1 before any write *within that
step* (no legacy-scope migration, unit/sleep-hook deploy, service-record
or reset-intent write, daemon-reload or enable) — restore the checkout
sources and retry. A combined `./ec/install-ec.sh --enable-battery-limit`
invocation runs EC-tool installation first, so the binary, runtime
libraries and udev rule it already wrote remain in place when that
enable-step check then refuses.

> [!NOTE]
> **State left behind after uninstall**: a standard install changed no
> charging or fan state, so its uninstall does **not** restore 100% full
> charging (`battery-full`) or automatic fan control (`fan-auto`). Only a
> recorded activation attempt (or a legacy battery service record) resets
> charging on uninstall, via the verified project binary in the staged
> uninstall (see the EC bullet under Rollback safety guarantees);
> legacy svc_owned-only opt-ins get the same explicit reset command
> rather than relying on `ExecStop`. The `plugdev` group itself is not
> removed (other
> components or system packages may rely on it), only installer-created
> memberships are dropped. `/dev/cros_ec` keeps mode `0660` until the device
> is re-plugged or the machine reboots.

## 📦 Restore Distro Native Packages

If you compiled and installed the `crfpmoc` `libfprint`, you can reinstall the
distro's native version through your package manager:

* **Ubuntu / Debian**:

  ```bash
  sudo apt install --reinstall -y libfprint-2-2
  ```

* **Fedora**:

  ```bash
  sudo dnf reinstall -y libfprint
  ```

* **Arch Linux**:

  ```bash
  sudo pacman -S --overwrite='*' libfprint
  ```

* **openSUSE**:

  ```bash
  sudo zypper install --force libfprint-2-2
  ```
