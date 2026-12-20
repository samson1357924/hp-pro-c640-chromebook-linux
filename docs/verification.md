[English](https://github.com/samson1357924/hp-pro-c640-chromebook-linux/blob/main/README.md) | [繁體中文](https://github.com/samson1357924/hp-pro-c640-chromebook-linux/blob/main/README.zh-TW.md)

# ✅ Verification Matrix

> **Honest status**: this document clearly separates what has been **actually
> tested on a real HP Pro c640** (with exact software versions) from what is
> **config-only / not yet verified**. Claims in the README and
> [COMPATIBILITY.md](COMPATIBILITY.md) that are not backed by the evidence
> below should be treated as untested.

---

## 🖥️ Test Environment

| Item | Value |
| :--- | :--- |
| **Device** | HP Pro c640 Chromebook (board: `dratini` / baseboard: `hatch`) |
| **BIOS / Firmware** | MrChromebox UEFI Full ROM, version `2606.1` |
| **OS** | Ubuntu 26.04 LTS (Resolute Raccoon), x86_64 |
| **Kernel** | `7.0.0-38-generic` for the 2026-10-31 keyboard/backlight session; the 2026-08 evidence bundle was collected on `7.0.0-29-generic`; the read-only 2026-11-26 local-host observation below reports `7.0.0-44` |
| **Desktop** | GNOME (gnome-shell + GDM), Wayland |
| **Audio stack** | PipeWire `1.6.2`, WirePlumber `0.5.13`, alsa-ucm-conf `1.2.15.3` |
| **Fingerprint stack** | fprintd `1.94.5`, libfprint-2 `1.95.1` (custom build with `crfpmoc`) |
| **Evidence bundle** | `c640-diagnostic-20260815_152248.tar.gz` (collected 2026-08-15) |

---

## ✅ Verified on This Device

Legend: 🟢 = verified working on the machine above; 📄 = evidence file in the
diagnostic bundle.

### 1. Fingerprint (`crfpmoc`)

| Check | Result | Evidence |
| :--- | :---: | :--- |
| Driver compiled into libfprint | 🟢 | `libfprint-2.so.2.0.0` contains `FpiDeviceCrfpMoc` / `crfpmoc_enroll` symbols |
| Enrolled fingerprints | 🟢 | `fprintd-list`: 2 prints (`right-thumb`, `right-index-finger`) registered on `samson1357924` |
| `/dev/cros_fp` + `/dev/cros_ec` present | 🟢 | 📄 `fingerprint_ec/dev_nodes.txt`; since 2026-08-18 `/dev/cros_fp` = `crw-rw----+ root plugdev` + uaccess ACL (repo rule applied) |
| Driver source matches this repo | 🟢 | `diff -r fingerprint/driver <build-tree>/drivers/crfpmoc` → no differences |
| udev rules (installed) | 🟢 | 2026-08-18: repo rule installed (`GROUP="plugdev", MODE="0660", TAG+="uaccess"`), verified via `getfacl` after reboot — old `0666` version backed up |
| Unit tests | 🟢 | `test-crfpmoc-unit` binary (in `/usr/libexec/installed-tests/libfprint-2/`) passes 4/4: `fp_info_v3`, `fp_info_v1`, `enc_status_bitmask`, `payload_bounds` |
| Lock-screen fingerprint after suspend/resume | 🟢 | **Fully verified 2026-08-19**: (1) PAM claim race fixed 2026-08-18 (fprintd out of `common-auth`, kept in `gdm-fingerprint` + `sudo` only — was "Device was already claimed", GNOME/gdm#1071); (2) FPMCU open failure right after wake fixed by driver-level open retry (`CRFPMOC_OPEN_MAX_RETRIES` × 500 ms in crfpmoc.c) + system-sleep hook (`fprintd-sleep.sh` stops fprintd pre-sleep). User lid-cycle test: **first unlock has fingerprint prompt, zero resume delay, no retry lines in logs**. See [TROUBLESHOOTING.md §14](TROUBLESHOOTING.md) |
| `sudo` PAM authorization | 🟢 | `fprintd` lives in `/etc/pam.d/sudo` only (claim-race fix 2026-08-18 — not in `common-auth`); after `sudo -k`, `sudo whoami` prompts for and accepts the fingerprint (test method in [fingerprint README](https://github.com/samson1357924/hp-pro-c640-chromebook-linux/blob/main/fingerprint/README.md#2-verify-enrolled-fingerprint)). PAM stack verified in same session as lock-screen fix above |

### 2. Audio (Intel SOF DSP + ALSA UCM2 + PipeWire)

| Check | Result | Evidence |
| :--- | :---: | :--- |
| Sound card present | 🟢 | `sof-audio-pci-intel-cnl` bound to `00:1f.3` (📄 `hardware/lspci.txt`) |
| UCM profiles identical to repo | 🟢 | `diff` of `/usr/share/alsa/ucm2/conf.d/sof-rt5682/` vs `audio/ucm/ucm2/` → **no differences** |
| Speakers (PCM 5) | 🟢 | 📄 `audio/aplay.txt`: `device 5: Speakers`; wpctl default sink = `Speaker` |
| Headphones (PCM 0) | ⚠️ | 📄 `audio/aplay.txt`: `device 0: Port1`; wpctl lists `Headphones` sink — **auto-switch on plug/unplug not captured in evidence** |
| HDMI/DP outputs (PCM 2/3/4) | ⚠️ | 📄 `audio/aplay.txt`: HDMI1/2/3 listed; wpctl lists 3 HDMI sinks — **external display output not verified** (no HDMI/DP display was connected during testing) |
| Dual-microphone split (Mic 1/Mic 2) | 🟢 | 📄 `audio/wpctl.txt`: `Mic1__source.split` + `Mic2__source.split` filters active |
| Headset microphone | 🟢 | 📄 `audio/wpctl.txt`: `Headset Microphone` source present |
| Kernel warnings | 🟢 | 📄 `system/dmesg_warnings.txt` — **empty** (0 lines) |
| Actual playback | 🟢 | 📄 `audio/wpctl.txt`: Chromium stream routed `Speaker:playback_FL/FR [active]` |

### 3. Keyboard Top-Row (systemd-hwdb) & Backlight Sync

| Check | Result | Evidence |
| :--- | :---: | :--- |
| hwdb installed | 🟢 | `/etc/udev/hwdb.d/90-chromebook-keyboard.hwdb` present; `diff` against the repo file is empty |
| hwdb scancode map (real hardware) | 🟢 | `keyboard/tests/check-top-row-hwdb.py` (2026-10-31 19:45:29, `EVIOCGKEYCODE` on the real keyboard): all 11 entries `OK` - `0x3b`→`KEY_BACK`, `0x40`→`KEY_BRIGHTNESSDOWN`, `0x42`→`KEY_MUTE`, `0xdb`→`KEY_LEFTMETA`. This proves the kernel map, not what a key press emits. The `0x3b`-`0x44` values are inferred from post-hwdb `EVIOCGKEY` key state against the standard AT table; no raw `MSC_SCAN` capture is present in the evidence, so confirming it still requires `--scan` after stopping keyd. The real-key passive capture (`18:14:47-18:15:18`, see the keyd row) confirms presses reach the desktop as post-hwdb `EV_KEY`, not `MSC_SCAN`. |
| keyd option B | 🟢 | **Installed 2026-10-31** (keyd 2.5.0-5 as `/usr/bin/keyd.rvaiya`) with `overloadt2(meta, capslock, 200)`. Virtual uinput test (19:45:37, `keyboard/tests/keyd-dualrole-uinput.py`) PASS: tap Search→`CAPSLOCK` only (no `META`, no guard), all ten Search+top-row chords→`F1`-`F10` (the current test now expects the `[meta:M]` layer's `LEFTCTRL` chord guard), all ten top-row keys alone→their media keycode, hold Search alone→bare `LEFTMETA` release with **no `LEFTCTRL` guard**. Syntax is checked in CI with keyd 2.6.0 (`keyd check`) only; behaviour is verified on this device with 2.5.0-5 only — other versions unverified (upstream 2.6.x has known `overloadt2` differences). Real-key passive capture (`18:14:47-18:15:18`): lone hold released as bare `LEFTMETA` (GNOME overview opened on screen), tap sent `CAPSLOCK` only, single brightness/mute/volume presses changed brightness and volume, Search+Back sent `F1`. Journal shows `match 0001:0001 (AT Translated Set 2 keyboard)` and `ignoring 0000:0006 (Video Bus)` |
| keyd backspace-delete (2026-12-10) | 🟢 local live (keyd 2.5.0-5); CI green at 0829326 (relevant jobs) | Default search: [meta:M] backspace = delete in cros.conf (Search+Backspace); opt-in alt: [alt:A] in cros-alt-backspace-delete.conf ([alt:A]=leftalt, i.e. LeftAlt+Backspace). Live uinput PASS both variants 2026-12-10 on keyd 2.5.0-5 (positive chords); machine restored to search (byte-identical /etc/keyd/cros.conf, keyd active); drift guard 22 + dualrole uinput self-test 88 PASS (updated by the PR #54 review fix). Syntax is checked in CI with keyd 2.6.0 (`keyd check`) only; behaviour is verified on this device with 2.5.0-5 only. The live uinput test asserts mutual exclusion (added in the PR #54 review fix). The "CI green at 0829326" result is time-anchored: the CI of follow-up fix commits is authoritative (this document's convention). |
| hwdb DMI match (real modalias) | 🟢 | `udevadm test /sys/class/input/event2` applies `KEYBOARD_KEY_*` via the `evdev:atkbd:` lookup even with the firmware's extra `br0.0:efr0.0` fields; non-`atkbd` lookups printing `No entry found from hwdb` is expected |
| kbd backlight udev rule | 🟢 | `61-chromeos-kbd-backlight.rules` installed 2026-10-31; `TAG+="uaccess"` + `RUN+=chgrp plugdev` / `RUN+=chmod 0660` → `ls -l .../brightness` = `-rw-rw---- root plugdev`, user write succeeds without sudo after `udevadm trigger --subsystem-match=leds` |
| kbd backlight daemon | 🟢 | Installed to `/usr/local/bin/`; 2026-10-31: `--test-blank` 2→0, `--test-unblank` 0→2, state file `0600` and removed; `gdbus emit ... ScreenSaver.ActiveChanged true/false` → 2→0→2 with **zero sudo calls** in the user journal. Write chain verified by unit tests: one gsd-power `Properties.Set`, UPower fallback with `[WARN]`, forced-legacy sysfs path, 0 saved, non-zero current overwritten, ScreenSaver-active deferral, and log lines visible on stderr. Phase 6 adds back-end re-probe (`RECOVERED`), write+verify `set_brightness()` rc, live-over-cache `save_state`, consume-after-verify staging, tristate defer and resume handoff — local pre-push runs on the final twentieth-round stage HEAD report 1027 daemon cases passed / 0 failed (**historical at that point**; current totals are in the Issue #69 stage5-final addendum at the end of this document); the 2026-11-22 real S3 result is historical (old hook); the twentieth-round nonblocking bounded verifier and pointer/per-cycle generation-owned cleanup passed real HP c640 suspend/resume, locked defer and unlocked restore on 2026-12-04 (see Real S3 acceptance below) |
| kbd backlight user service | 🟢 | `/etc/systemd/user/`, globally enabled and **active for uid 1000** (`systemctl --global is-enabled`, `systemctl --user is-active` both OK); `StandardError=journal` makes daemon log lines visible in `journalctl --user -u c640-kbd-backlight-sync.service` |
| kbd backlight sleep hook | 🟢 | `/usr/lib/systemd/system-sleep/`; 2026-10-31 direct call: `pre suspend` saved 6, simulated 0 → `post suspend` restored 6, state removed. Now a **pure handoff writer** (no D-Bus/LED/state deletion; `0600` + chown + fd-pinned inline-`python3` `os.rename` publication with per-cycle token/inode binding, a three-column root commitment marker and a single-fd byte-exact payload check; `C640_KBD_HANDOFF_DIR`); local pre-push runs on the final twentieth-round stage HEAD report 450 hook cases passed / 0 failed (**historical at that point**; current totals are in the Issue #69 stage5-final addendum at the end of this document; the pushed SHA's CI is authoritative). The hook now hands off only for a single active local graphical session (0 or multiple candidates fail closed in the root journal) and never creates/chmods/chowns the runtime dir. The root `/run/c640-kbd-backlight/state` is a **single-shot diagnostic snapshot of the first suspend in a boot** — first-wins, not consumed and never used for restore. The 2026-11-22 freeze/thaw result is historical (old hook); the twentieth-round nonblocking bounded verifier and pointer/generation-owned cleanup have now passed real suspend/resume, locked defer and unlocked restore on 2026-12-04 (see Real S3 acceptance above). |

#### Real S3 acceptance — 2026-11-22 record historical; final acceptance DONE 2026-12-04 (merge blocker cleared on this machine)

> [!IMPORTANT]
> Real S3 has now been re-run on the HP Pro c640 with the final product
> (installed `c840c01`, md5-identical binaries; daemon suite 1240/0).
> Two full `rtcwake -m no -s 25` + `systemctl suspend` freeze/thaw cycles:
> (1) an earlier cycle that exposed a stale pre-upgrade daemon (fixed by
> restarting to the installed binary — see installer note below), and
> (2) the final clean cycle below, plus the 12/03 locked-defer/unlocked-restore
> runs reported in PR #7373113914. The table keeps the fifth-round
> (2026-11-22) hardware evidence from the **old hook** as history only.
>
> Manual lid-close remains a supplementary to-test item (same freeze/thaw
> path as `rtcwake`, not separately run).

> The `loginctl` `Session.User` schema/selector (`User=<uid>`, alphanumeric
> session IDs) is covered on the local systemd host via
> `keyboard/tests/loginctl-contract-check.sh` → `CONTRACT OK` (a non-systemd
> host prints `SKIP` — that is **not** a pass either). The fifth-round
> (2026-11-22) column below is hardware evidence from the **old hook** and is
> kept as history only. The twentieth-round nonblocking bounded root verifier
> and pointer/per-cycle generation-owned cleanup have now been exercised by the
> 2026-12-04 final cycle in the "Result (final product)" column.

| Check | Result (final product, 2026-12-04) | Historical evidence (2026-11-22, old hook) |
| :--- | :---: | :--- |
| **Branch A — resume while still locked** | 🟢 Freeze 00:04:04 → thaw 00:04:29 (25 s, matches `rtcwake` alarm). Thaw adopted the non-zero handoff (`adopted suspend handoff brightness 30`, consumed); `state=30` kept; token resume flag retained. 5 s loop: `resume: ScreenSaver=active … resume deferred: ScreenSaver still active (saved=30)` — clean DEFER, no FAIL, no write. | Suspend entry `04:34:19` → exit `04:34:39` (first run) and `04:48:37` → `04:48:58` (second run, after `faa458e`); ScreenSaver still `true`, brightness `2`, `state=30` preserved, `handoff.suspend` consumed, `handoff.resume` retained; journal `ignoring blank-side suspend handoff 0; keeping saved user brightness 30`, `resume deferred: ScreenSaver still active (saved=30)`. |
| **Branch B — restore after unlock** | 🟢 `loginctl unlock-session 2` → `unblank: resume flag present; routing through handle_resume`, `resume: ScreenSaver=inactive (saved=30)`, `restoring brightness 30`, `resume: restore complete; resume flag consumed`. gsd/UPower/sysfs `30/30/30`; state + token flag consumed; retry loop quiet (no journal after restore). | `loginctl unlock-session 2` → `ScreenSaver inactive -> restoring kbd backlight`, `restoring brightness 30`; brightness/gsd/UPower all `30`; state and both handoff files consumed. |
| **Final machine state** | 🟢 Daemon + keyd active, 30/30/30 in sync post-restore; full evidence in PR #7373113914 (earlier cycle incl. stale-daemon lesson) and the final-cycle log. | Locked again, brightness/gsd/UPower in sync, service enabled + active globally and per user, `state=30`. |

**Merge-blocker status:** the real-S3 rows above are 🟢 for the final product
(installed `c840c01`, this machine): the nonblocking bounded root verifier and
the generation-owned cleanup passed real HP c640 suspend/resume, locked defer
and unlocked restore on 2026-12-04. The 2026-11-22 column is historical
evidence from an older hook. An earlier 12/04 cycle on a stale pre-upgrade
daemon (kept running across reinstall) looped `adoption failed (rc=1)`; it was
fixed by restarting to the installed binary, and the installer now restarts
the user daemon on reinstall (see keyboard installer notes). The checklist
below remains the required hardware gate before merge (not before push).

**Target-machine checklist (must be executed on the HP Pro c640 with this HEAD):**

1. `bash keyboard/tests/loginctl-contract-check.sh` → `CONTRACT OK` on a systemd host
   (`SKIP` on non-systemd); confirm `User=<numeric uid>` and alphanumeric session IDs
   such as `c1`.
2. `rtcwake -m no -s 20` + `systemctl suspend` (real systemd `PrepareForSleep`
   freeze/thaw — **not** a direct hook invocation); also schedule a separate manual
   lid-close cycle (still a supplementary to-test).
3. Root journal: `selected session <id> on seat <seat> for uid <uid>` derived from
   `Session.User`, with no `session selection fail-closed:`, `unsafe destination entry`
   or `cannot publish ...` warnings.
4. Both handoff files present in the session user's `$XDG_RUNTIME_DIR` (`0600`,
   correct owner), with the root-only uid pin and no `/tmp` fallback.
5. Resume while still locked: `resume deferred: ScreenSaver still active` —
   brightness **not** restored, saved value retained.
6. Unlock: `restoring brightness N` then `resume: restore complete; resume flag
   consumed`; LED, gsd-power and UPower agree and both handoff files are consumed.
7. Consume/final state: state/resume flag/handoff files gone, service enabled + active globally and for the selected uid.

Historical environment of the table below: systemd `259`, gnome-settings-daemon `50`,
`rtcwake -m no -s 20` plus `systemctl suspend` (the complete systemd sleep
freeze/thaw flow, not a direct hook invocation). Before suspend: state = `30`,
brightness = `0` (screen already blank), ScreenSaver = `true`.

> [!NOTE]
> Those historical runs used `rtcwake` + `systemctl suspend`, which exercises the same systemd
> `PrepareForSleep` freeze/thaw and system-sleep hook path as a lid close. A separate
> **manual lid-close cycle** was not part of this run and remains a supplementary
> to-test item.

#### Current status and unit-test totals (main `146b3e9`, 2026-12-19)

These CI results cover main commit `146b3e9`. Hardware checks and later revisions have separate records.

| Suite | Passed | Failed | CI run |
| :--- | ---: | ---: | :--- |
| Rollback sandbox | 10238 | 0 | [50477238410](https://github.com/samson1357924/hp-pro-c640-chromebook-linux/actions/runs/50477238410) |
| EC control | 485 | 0 | [50477238410](https://github.com/samson1357924/hp-pro-c640-chromebook-linux/actions/runs/50477238410) |
| Fingerprint installer | 1698 | 0 | [50477238360](https://github.com/samson1357924/hp-pro-c640-chromebook-linux/actions/runs/50477238360) |
| Keyboard daemon / sleep hook | 1240 / 579 | 0 / 0 | [50477238347](https://github.com/samson1357924/hp-pro-c640-chromebook-linux/actions/runs/50477238347) |
| Sysreport / S0ix | 926 / 887 | 0 / 0 | [50477238347](https://github.com/samson1357924/hp-pro-c640-chromebook-linux/actions/runs/50477238347) |
| Audio installer / setup aggregation | 271 / 44 | 0 / 0 | [50477238347](https://github.com/samson1357924/hp-pro-c640-chromebook-linux/actions/runs/50477238347) |
| Bot tests | 315 | 0 | [50477238347](https://github.com/samson1357924/hp-pro-c640-chromebook-linux/actions/runs/50477238347) |

#### Historical unit-test totals (2026-12-16, revisions listed below)

> **Historical measurements** apply only to the revisions listed below. The separate
> rollback run for PR #74 at `d7cfe3e` (run `50285625497`) recorded 10,084 passes
> and zero failures. Consult the CI run for each subsequent revision.

> **Measured-at note:** the totals below for rollback/fingerprint/ec-control
> are measured at HEAD `acdc616` on 2026-12-16; this supersedes the
> `7f2c80d` measurements (9066/1698/305), which are now historical. The
> daemon/hook numbers are unchanged and were re-verified live at HEAD
> `acdc616` on 2026-12-16.

| Suite | Result | Scope |
| :--- | :--- | :--- |
| `keyboard/tests/kbd-backlight-daemon-test.sh` | **1240 passed, 0 failed** | stub run (`bash`, per CI); measured 2026-12-15 at HEAD `123cd23` on this machine (1240 = 1189 + 51 post-CI cases: 48 R27-T + 3 R29 trailing/NUL-only guard-kept pointer-only sampler / NUL / max / pipeline-fault cases); re-verified live at HEAD `acdc616` (2026-12-16) |
| `keyboard/tests/kbd-backlight-sleep-hook-test.sh` | **579 passed, 0 failed** | stub run (`bash`, per CI); measured 2026-12-15 at HEAD `123cd23` on this machine; re-verified live at HEAD `acdc616` (2026-12-16) |
| `tests/rollback-test.sh` | **9760 passed, 0 failed** | root; measured in CI at HEAD `acdc616` (Backup/Rollback Sandbox Tests job, run `49658884777`, 36m40s, clean container): `rollback tests: 9760 passed, 0 failed`. Caveat: earlier base-era host measurements under the `0750` home showed 3× PAM-164 environment fails (uid 65534 cannot traverse the `0750` home to source `lib/pam.sh`); a host run under a `0750` home may still see those env-only fails — no current host count is claimed; the CI container run has 0 fails |
| `tests/fingerprint-install-test.sh` | **1698 passed, 0 failed** | root (`sudo -n`); CI at HEAD `acdc616` (run `49658884889`): `fingerprint-install-test: 1698 passed, 0 failed`; sandboxed (stubbed privileged tools, redirected host paths) |
| `tests/ec-control-test.sh` | **473 passed, 0 failed** | stub run (`bash tests/ec-control-test.sh`); **473/0 at HEAD `acdc616`**; CI and local identical (`ec-control-test: PASS=473 FAIL=0`, EC smoke job run `49658884777`) |

**CI measurement at HEAD `acdc616` (2026-12-16):** CI runs
`49658884777`/`49658884889` completed green. The Backup/Rollback Sandbox
Tests job (run `49658884777`, 36m40s, clean container) reports
`rollback tests: 9760 passed, 0 failed`; the fingerprint job (run
`49658884889`) reports `fingerprint-install-test: 1698 passed, 0 failed`;
and `tests/ec-control-test.sh` reports **473 passed, 0 failed**,
identical in CI and locally
(`ec-control-test: PASS=473 FAIL=0`, EC smoke job run `49658884777`).
The other workflows at HEAD `acdc616` also completed successfully:
lint-and-validate run `49658885009`, distro-matrix run `49658884810`
(4 distros), pages run `49658884941` (build-only on this PR, deploy
skipped by design), fingerprint-ci run `49658884846`, audio-ci run
`49658884871`, and reuse-lint run `49658884928`. The PAM-164 caveat is
re-scoped accordingly: earlier base-era host measurements under the
`0750` home showed 3× PAM-164 environment fails
(uid 65534 cannot traverse the `0750` home to source `lib/pam.sh`), while
the CI container run has 0 fails; a host run under a `0750` home may
still see those env-only fails, and no current host count is claimed.

**Provenance:** CI is **7/7 SUCCESS** at `c840c01` (daemon **1189/0**, hook **579/0**,
rollback **3271/0**, keyd 38-case self-test PASS — the pushed SHA's own CI, re-run on
that HEAD; historical at that point). The **+51 daemon cases (1240 total: 48 R27-T + 3 R29 precision)**
are post-CI local additions on this machine; the daemon/hook totals were
re-verified live at HEAD `acdc616` on 2026-12-16. For the December 16 snapshot, CI at
HEAD `acdc616` (runs `49658884777`/`49658884889`, completed green) measured
rollback **9760/0** (clean container, 36m40s), fingerprint **1698/0** and
ec-control **PASS=473 FAIL=0**. The `7f2c80d` measurements (9066/1698/305)
are superseded and historical, as is the **3271/0** historical `c840c01` CI
run above. Real-S3 evidence below is real-machine runs on this HP Pro c640,
distinct from all stub suites.

**Provenance:** the five numbers above are scoped per suite in the table
(daemon/hook local at `123cd23`, re-verified live at HEAD `acdc616`;
rollback/fingerprint/ec-control CI at `acdc616`) and are **not real-S3
evidence**. The rollback CI run in the clean container has 0 fails.
Earlier base-era host measurements under the non-traversable `0750` home
showed only the 3× PAM-164 same-uid sudo-backed helper probes
(state/selection/byte copies) failing, because uid 65534 cannot traverse
the `0750` home to source `lib/pam.sh`; that is an environment-only
caveat — a host run under a `0750` home may still see those env-only
fails, and no current host count is claimed. The plain host run
(`sudo -n`, logged-in session with `/run/user/1000`
present, real `/etc/systemd/user/c640-kbd-backlight-sync.service` present)
instead aborts in `test_kbd_backlight_sync_install`
(`kbd sync install records user service (expected: '1', got: '0')`): the real
user unit skips the `--global cat` probe, `SUDO_USER` resolves uid 1000 and
`/run/user/1000` exists, so the is-active probe runs as
`sudo -u <user> XDG_RUNTIME_DIR=... LC_ALL=C systemctl --user is-active ...`,
which that test's sudo stub (`shift 2; exec "$@"`) cannot execute (rc 127 on
the `VAR=val` argv) — no service record is minted, and the following
`services[0]` read aborts the suite under `set -e` before any summary (the
`test_keyd_service_manifest_failure_*` pair is not reached in that run).
Those are the documented host-interference failures (Stage-4-proven on clean
HEAD); in the env-cleared run both tests run and pass. Historically, in the
`c840c01`-era runs recorded here, **3271/0** was obtained only
from a byte-identical traversable copy, and a non-traversable `0750` run at that time
instead reported **SEVEN** local-environment failures — **3× PAM-164 uid-65534 probes +
4× PAM-167 restore-seam fault injection**; the real PAM helper + libpam oracle CI job
passed at the review baseline, and a real libpam self-test passed at the ownership stage. CI
has since run on the pushed HEAD `acdc616` (runs
`49658884777`/`49658884889`, completed green; the rollback job took
36m40s in a clean container):
**only a pushed SHA's own CI, re-run on that HEAD, is acceptance
evidence**, so the CI counts above replace the earlier local-only
rollback total for this stack and supersede the historical `7f2c80d`
measurements (9066/1698/305). This counts-only docs pass does not
change code. Round-2 supersedes two previously disclosed residuals: the
keyboard brightness strand-on-reboot is fixed by the durable cleanup marker plus the
saved-value sidecar, and the EC ExecStop unit-byte-compare-only check is superseded by
the effective-unit verification (the seed `scope_key` grouping is unchanged, so
duplicate/alias seed records still fail closed). Round-3 further supersedes the
keyboard quiescence/uid and EC scope/generic-entrypoint/lifecycle residuals
disclosed at that review: the keyboard uninstall now verifies quiescence at
gate-1 and gate-2, binds retry evidence to the capturing uid, defers the
backlight service restore until after the verified cleanup, and refuses
install while cleanup is incomplete; EC service records now carry explicit scope
(with lone legacy user-scope migration flagged unverified and both-scope
refusal), the generic `backup-restore` entry point routes EC through the
staged uninstall, and EC install/enable plus retry-entry live-quiescence are
gated as documented in UNINSTALL.md (all fixed at the static/unit level and
covered by the suites above and by CI at `acdc616`). Round-4 further
supersedes residuals from that review: the CI dnf-singular grep and SUSE sudo
PAM fixture are fixed, `systemctl cat` query errors are classified apart from
confirmed-absent units, the migrated EC scope record stays flagged
`scope_migrated_unverified` and refuses until the operator confirms its
`was_*` system-scope values, EC gains a durable post-restore stage, user-scope
service records capture their owner uid/user at creation, the keyboard
deferred restore is bound to that original user and consumes evidence last
after a verified reload, and the dispatcher routes keyboard through its
staged uninstall with the generic `all` pass excluding `ec,keyboard` (all
fixed at the static/unit level and covered by the suites above and by CI at
`acdc616`). Round-5 further supersedes residuals from that review:
service-state capture at mint now requires proven `is-enabled`/`is-active`
outputs — a query that cannot prove the state (e.g. in a systemd-less
container) refuses to mint a baseline instead of recording a guessed state,
so EC enable cannot proceed either; keyboard install refuses before any
deployment when the existing backlight service record belongs to another
user (ownership is never inferred from intact file records); and the
`kbd-backlight-cleanup-done` marker records cleanup completion before the
original service is restarted, so a retry never replays brightness/state
cleanup against the restored service (all fixed at the static/unit level
and covered by the suites above and by CI at `acdc616`). The one
Round-3 item that remains a **CI-probe item** is the dnf auto-confirm
disable on executing removes:
Fedora CI must prove `--setopt=assumeyes=False`/`defaultyes=False`/
`assumeno=False` holds on the pushed SHA, with manual-only removal as the
documented fallback if it does not. Other disclosed residuals (e.g. a
writer already inside `WRITE_LOCK`, the few-syscall PAM sampling window) remain open
as noted in their sections below. The dated 2026-11-27 snapshot below is **historical
at that point** and is intentionally not
updated; earlier totals — 1027/450/2897 (twentieth re-review), 1084/520/3138
(twenty-third re-review at 2026-11-30, `7592c1a`), 976/398/2508 (nineteenth re-review) —
are **historical at that point**, not current.

#### Historical snapshot (as of 2026-11-27 — twentieth re-review; not current; see block above)

| Suite | Result | Scope |
| :--- | :--- | :--- |
| `keyboard/tests/kbd-backlight-daemon-test.sh` | **1027 passed, 0 failed** | stub-based unit suite; local pre-push run on the final twentieth-round stage HEAD (below) |
| `keyboard/tests/kbd-backlight-sleep-hook-test.sh` | **450 passed, 0 failed** | stub-based unit suite; local pre-push run on the final twentieth-round stage HEAD (below); review-time CI was 369/3 (H6) at `8ba9ddb` — see the nineteenth section |
| `tests/rollback-test.sh` | **2905 passed, 0 failed** | root required; CI on the final pushed SHA `b02b781` (job `141270007891`); the local pre-push stage HEAD run was 2897 |
| `keyboard/tests/loginctl-contract-check.sh` | **CONTRACT OK** (local systemd host) | new read-only schema check: `Session.User` = `User=<numeric uid>`, `UID=` only on the User object, alphanumeric session IDs; prints `SKIP` on a non-systemd host — **not** a real-S3 test |
| `keyboard/tests/keyd-dualrole-uinput.py` | **22 PASS** | 2026-10-31 historical live run (22 PASS), real virtual uinput / not a stub — **not a current-HEAD live run**; after `acbc3b9` the chord-guard expectation changed and only the self-test was re-run on HEAD |

**Provenance of the totals above (twentieth re-review):** the 1027 / 450 / 2897
numbers are **local runs on the final stage HEAD `9ef485b` before push** —
daemon **1027 passed / 0 failed**, hook **450 passed / 0 failed**, rollback
**2897 passed / 0 failed** (this docs commit and the push come afterwards). They
are local stub/root runs, **not** CI results. The CI runs of the **pushed SHA**
are the only acceptance evidence. On the final pushed SHA `b02b781` all CI
checks passed, including Backup / Rollback Sandbox job `141270007891` with
**2905 passed / 0 failed**, Validate hwdb, udev & keyd job `141270007302`, and
the real pam-auth-update helper job `141270007883` (links in the CI provenance
section below).

Provenance: stub suites were re-run locally; the Python/diagnostic self-tests are synthetic
checks; the 22 PASS is a 2026-10-31 historical live run, not re-run on HEAD.
`loginctl-contract-check.sh` was run on this local systemd host and printed
`CONTRACT OK` (a non-systemd host must print `SKIP`, which is **not** a pass);
it checks the `Session.User` schema only and performs no S3 cycle or handoff
write. CI was all green (7 workflows) at the pre-push commit `2588eb5`; the
Phase A–E push (`b572f35`..`a4a3fcc`) had its workflows re-run later.

**CI at the nineteenth re-review (HEAD `8ba9ddb`, stated honestly):** 6 of 7 workflows
succeeded; the `Validate hwdb, udev & keyd` job (#139585840279) failed with daemon
**875 passed, 0 failed** and sleep hook **369 passed, 3 failed** (all H6 assertions),
exit code 1. The Backup/Rollback job (#139585839927) passed **2395/0**; the remaining
workflows, including Shell scripts & workflows lint and the real Ubuntu PAM helper E2E,
succeeded. The author's local hook 372/0 is a **stub result, not a CI result**. The four
fixes below changed those totals locally to **976/398/2508**; only the CI run on the
**newly pushed HEAD** is authoritative for them — no old green result or local stub pass
is carried over. This document deliberately names no "new HEAD SHA", which a later commit
would invalidate.

**CI provenance at the twentieth re-review (review-time facts only; baseline HEAD
`a1b4d17`):** at review time **7 of 7 workflows succeeded**. The
[Validate hwdb, udev & keyd job `140259640352` / run `45923563013`](https://github.com/samson1357924/hp-pro-c640-chromebook-linux/actions/runs/45923563013/job/140259640352)
reported daemon **976 passed / 0 failed** and sleep hook **398 passed / 0
failed**; the
[Backup / Rollback Sandbox job `140259640120` / run `45923562881`](https://github.com/samson1357924/hp-pro-c640-chromebook-linux/actions/runs/45923562881/job/140259640120)
reported **2541 passed / 0 failed**; the
[Real PAM helper + libpam oracle job `140259640042`](https://github.com/samson1357924/hp-pro-c640-chromebook-linux/actions/runs/45923562881/job/140259640042)
saw `seen=true/false` round-trip OK, PAM-77 rejecting a custom jump stack with
rc 1 and original bytes unchanged (no sidecar), baseline round-trip OK, the
libpam self-test reducing unsafe mixed-group decisions from 7 to 0. The separate
[Shell Scripts & Workflows Lint job `140259640083` / run `45923563013`](https://github.com/samson1357924/hp-pro-c640-chromebook-linux/actions/runs/45923563013/job/140259640083)
also succeeded. These are **review-time facts about `a1b4d17`**, not evidence for
any of the six fixes that followed. Only the CI runs of the **final pushed SHA**
are acceptance evidence for this round; this document will be synced to those
numbers if they differ.

At the seventeenth re-review the Backup/Rollback job was still running; the
**same SHA `9bba61d`** later completed all 7 workflows green
(Backup/Rollback `2026-11-25T12:08:02Z`, 2248/688/234). Those four seventeenth-re-review
fixes are historical (commits `3adb0b8`..`68e7a21`, plus the final-review fixups); the
CI run on the pushed HEAD was authoritative for them — no old result was carried over.

Python/diagnostic self-tests: `check-top-row-hwdb.py` reports `SELF-TEST=PASS`,
`keyd-dualrole-uinput.py` covers 34 cases, and `detect-hardware.sh` runs 28 assertions.

The keyd chord cases now explicitly treat the `[meta:M]` layer's `LEFTCTRL` chord guard as
**expected**; the lone hold and tap paths still require **no** `LEFTCTRL` guard (that is what
lets Mutter open the overview). The top-row `0x3b`-`0x44` scancodes remain **inferred** from
post-hwdb `EVIOCGKEY` state against the standard AT table; `EVIOCGKEYCODE` only confirms the
kernel map and there is still **no raw `MSC_SCAN` capture** — confirming the raw scancodes
requires `--scan` (or plain `evtest` without `--grab`) after stopping keyd.

**Real S3 re-run 2026-12-04 (final product, this machine).** The 2026-11-22
(fifth-round) acceptance table above is now history; the sixth through twentieth
re-reviews changed code and were validated with stub/unit tests and CI only —
until the final 2026-12-04 `rtcwake` + `systemctl suspend` cycle above, which
exercised the session selector (`User=<uid>`), root handoff write boundary,
the seventeenth/nineteenth-round fixes, the twentieth-round nonblocking bounded
root verifier and pointer/per-cycle generation-owned cleanup, plus the
twenty-first and later rounds' product code, on the real HP Pro c640
(Branch A locked defer + Branch B unlocked restore, both 🟢). The R27-T stub
regressions added here do not change product code, so no further S3 cycle is
owed by them. Manual lid-close remains supplementary (same freeze/thaw path).

#### Fourteenth re-review — hardening summary (2026-11-24)

This fork adds six commits on top of the thirteenth re-review:

* `9f41739` — CI: the PAM E2E job now really executes and emits verifiable evidence instead
  of a green no-op.
* `3c1fcf4` — PAM: parse the debconf `seen` flag correctly and restore it reversibly.
* `21fc6d3` — PAM: make the profile snapshot/restore transactional and fail-closed.
* `ac8da5c` — uninstaller: report success only when rollback actually succeeded (honest
  state; no `finished!` when state is retained).
* `1f1fc4f` — backlight: correct the gsd empty-value handling, resume deadline and guard
  behaviour.
* `acbc3b9` — keyboard: correct the chord-guard test and unify the scancode evidence wording.

Historical totals **at the fourteenth re-review only** (superseded by later sections):
rollback suite **1981**, daemon **460**, sleep hook **84**, all 0 failures. Still
**no new real S3 run** — the 2026-11-22 record is unchanged; the keyd
chord test now acknowledges the `LEFTCTRL` guard as expected; `MSC_SCAN` is still inferred
and needs `--scan` to confirm.

#### Fifteenth re-review — hardening summary (2026-11-25)

This fork adds five commits on top of the fourteenth re-review:

* `2cbf5d1` — review follow-up: tighten the chord-guard self-test (34 cases) and remove two
  unused handoff variables; the 22-PASS keyd live result stays a historical 2026-10-31 run.
* `17a873b` — CI: restore the ShellCheck and shfmt gates to green; two independent reviewers
  confirmed the gates green, and the 22 CI checks are expected to pass (Pages skipped).
* `2f48bdc` — PAM: add a third, root-only `0700` `pam-selection.common` half recording every
  `common-*` / sudo target's bytes, mode, lstat owner, type, symlink target and absence plus
  savedir directory metadata; restore it only after every external tool call, then verify
  bytes/mode/owner/type/link/absence, savedir and selection/seen before consuming all three
  halves together. A consumed manifest record plus an equal selection is **not** success.
  A legacy sidecar without `.common` logs an explicit `Legacy PAM snapshot has no ... (best effort only)` WARN and claims
  no byte/metadata guarantee; a missing `.saved` with a populated live savedir fails closed
  with `manual recovery`; a semantic edit to `common-*` returns rc 1 and retains all three
  halves; if removal of the last `.common` half itself fails after the others are gone, the
  sidecar is rebuilt but the state is **not retryable** (`manual recovery is REQUIRED`).
* `530fc65` — backlight: serialize every write under one `WRITE_LOCK` (fd 209), bump the
  restore generation atomically inside it, and re-check the generation after sleep and just
  before writing; a superseded guard does zero writes. The unblank guard uses an explicit
  decision table: a stamped user choice wins, a gsd-positive mismatch confirms a lost restore,
  otherwise **ambiguous / fail-closed (no write)**. **Tier 2 is not implemented.**
* `4620243` — sleep hook: select one active local graphical session from loginctl properties
  plus `show-seat ActiveSession` (0 or multiple candidates fail closed in the root journal),
  pin the uid in a root-only `0600` file at `pre` and reuse it at `post`, require an existing
  `0700` owner-matching `/run/user/<uid>`, and drop the daemon's cross-uid scan; the daemon now
  warns only for an explicit `C640_KBD_HANDOFF_DIR` override mismatch.

Historical totals **at the fifteenth re-review only** (superseded by the sixteenth section
below): daemon **539 passed, 0 failed**, sleep hook **161 passed, 0 failed**, rollback
**2137 passed, 0 failed**; keyd self-test **34 cases**, `check-top-row-hwdb.py` `SELF-TEST=PASS`,
`detect-hardware.sh` **28 assertions**. Still **no new real S3 run** — the 2026-11-22
fifth-round table above is unchanged; the **22 PASS** keyd virtual-uinput result is a
2026-10-31 historical live run (only the self-test was re-run after `acbc3b9`); Tier 2 is not
implemented. Handoff targets only the single active local graphical session (see
[COMPATIBILITY.md](COMPATIBILITY.md)).

#### Sixteenth re-review — hardening summary (2026-11-25)

This fork adds five commits on top of the fifteenth re-review:

* `b572f35` — **sleep hook / Session User contract:** read the numeric uid from
  `loginctl show-session`'s `Session.User` (`User=<uid>`), never the User-object
  `UID=` key; accept alphanumeric session IDs (e.g. `c1`, not decimal-only) and
  add `User` to the missing-property rejection list. Adds the read-only
  `keyboard/tests/loginctl-contract-check.sh` (`CONTRACT OK` on this local
  systemd host, explicit `SKIP` on a non-systemd host — **not** a real-S3 test).
* `a0a8f00` — **PAM symlink fprintd fail-closed:** before any snapshot, backup,
  `sed`, tool call or sudo change, every `common-*` target is probed through
  `sudo`; a symlinked `common-*` containing an **active** `pam_fprintd.so`
  module makes install fail closed (non-zero, **no PAM or selection change**,
  no first-wins snapshot published). Unreadable/grep errors also fail closed;
  absent/dangling targets carry no active module. The installed-state
  postcondition checks the **actual** `common-*` bytes for no active fprintd
  (the debconf selection may still retain a disabled record).
* `fca53c2` — **backlight generation/epoch/TTL:** generation publishing is
  fail-closed (same-dir `mktemp` → write → `chmod` → `mv -T` → readback; a
  mismatching destination is removed; the in-memory generation advances only
  after a verified publish **and** marker cleanup); the retry/guard epoch is
  rotated on both success and failure so a failed publish still revokes old
  retries/guards; guard evidence older than `C640_KBD_GUARD_EVIDENCE_TTL`
  (default 6s) is re-probed. **Tier 2 brightness signal is NOT implemented.**
* `4ac9b8f` — **PAM `.common` symlink owner + savedir entries:** the `.common`
  half records the **lstat owner** of every symlink target and restores it with
  `chown -h` + `mv -T -f --` without dereferencing the link. The savedir
  entry-set (`absent` / `empty` / `nonempty`, with a checksummed NUL-separated, sorted
  name+type manifest) is part of the final verification; any non-regular entry
  fails closed. A legacy `.common` with no entries line degrades to a WARN-only
  best-effort check (`Legacy PAM snapshot has no savedir entry-set manifest ...`).
* `a4a3fcc` — **root handoff write boundary (historical sixteenth-re-review
  contract; the handoff files are now fd-pinned `python3` publishes described
  below):** handoff/root-state publishing
  uses `mv -T -f --` with a destination-entry guard before and after staging
  (final component must be absent or a regular file; symlink/directory/special
  entry fails closed as `unsafe destination entry` / `cannot publish ...`) and
  a parent-directory inode identity recheck; there is **no `cp` and no plain
  `mv` fallback**. `C640_KBD_HANDOFF_DIR` is trusted by design (only `-d` is
  checked for an explicit caller override), but the final component is still
  protected.

Historical totals **at the sixteenth re-review only** (superseded by the
seventeenth section below): daemon **688 passed, 0 failed**, sleep hook
**234 passed, 0 failed**, rollback **2248 passed, 0 failed**; keyd self-test
**34 cases**,
`check-top-row-hwdb.py` `SELF-TEST=PASS`, `detect-hardware.sh` **28 assertions**,
contract check `CONTRACT OK` locally. CI was green (7 workflows) at the pre-push
commit `2588eb5`; the workflows must be re-run after this push. **Real S3 on the
latest HEAD is pending on the target machine** (see the checklist above); the
**22 PASS** keyd virtual-uinput result is a historical 2026-10-31 live run and
only the self-test was re-run on HEAD; Tier 2 is not implemented.

#### Seventeenth re-review — hardening summary (2026-11-26)

This fork adds four commits on top of the sixteenth re-review, one for each finding of the
seventeenth independent re-review:

* `3adb0b8` — **PAM-aware rule parser (P1 blocker):** scan, strip and postcondition now share
  one parser that reads the **module-path field** (absolute path or basename
  `pam_fprintd.so`, bracketed control, `\` continuation, `@include`/`@substack`). A trailing
  `#` comment (or an argument) that merely mentions `pam_fprintd.so` is **not** an active
  module: the non-fingerprint rule is preserved byte-for-byte. Uncertain syntax, a malformed
  module path, or a numeric-jump/custom-control landing that changes when an fp rule is
  removed makes install **fail closed before any edit** (`Uncertain PAM rule syntax ...
  refusing to modify PAM configuration`, `numeric jump target identity changes ...`).
  Non-fp rule order and jump endpoints are re-proved after convergence, and "no active fp
  module now" is logged as **distinct from** "convergence verified"
  (`Immediate state check: ... convergence NOT verified yet` versus
  `PAM profile convergence verified (rc 0)`).
* `d9f3acc` — **fd-pinned handoff publication:** an inline `python3` writer opens the
  handoff directory with `O_DIRECTORY|O_NOFOLLOW`, pins its directory fd, verifies the
  resolved owner and `0700` mode, creates a fresh `0600` temp with `O_EXCL|O_NOFOLLOW`,
  writes/`fchmod`s/`fchown`s it, re-checks the directory identity and renames with
  `src_dir_fd`/`dst_dir_fd`, then verifies the published inode. Any failure — missing
  `python3`, unresolved gid, owner/mode/temp-identity/rename mismatch — is **fail closed**:
  no handoff is published and no unexpected entry is touched. `python3` is a **new runtime
  dependency** of `pre`/`post` on the target machine.
* `01cc2fa` — **per-cycle handoff identity:** `pre` mints a fresh
  `<epoch>-<pid>-<random_hex>` token, invalidates the previous cycle's artifacts first,
  publishes a root-only `0600` cycle marker and embeds the token in the suspend handoff;
  `post` and the daemon cross-check suspend/resume tokens, the cycle-begin epoch and the
  handoff inode before adopting. A stale handoff, token/epoch mismatch, out-of-range epoch
  or failed `pre` leaves daemon state **unchanged** (`suspend/resume handoff token mismatch
  ...`, `cycle-begin file ... not adopted`, `suspend handoff token epoch ... stale`).
  Same-cycle DEFER retries keep the token. Disclosed residual (P3): the handoff `value` field
  and the `C640_KBD_CYCLE_BEGIN_SKEW` override carry no digit bound (unlike the 1–10-digit
  token/cycle-begin epochs); LED writes clamp to `[0, max]` and restore rejects malformed values.
* `68e7a21` — **common-mode cancellation and TTL:** `INVALID` is a value, never a number
  (`INVALID == INVALID` is never "current"). When generation and epoch publishes fail
  together the epoch is revoked **in place** (`: >` / `rm -f`, verified by observation); if
  that also fails, a persistent `COORDINATION_UNHEALTHY` marker makes **every subsequent gate**
  fail closed. Recovery from `INVALID` uses a nonce that cannot equal an earlier
  captured token. On **restart** the marker forces a fresh nonce rotation *before*
  the marker is retired, so a worker forked by the earlier process under the old
  numeric epoch stays revoked (G3-37). Guard TTL uses the **earliest witness** and
  a monotonic `/proc/uptime` clock, re-checked just before writing; a missing/backwards clock marks evidence expired.
  This is an explicit **degradation boundary**: with an unwritable coordination channel the
  daemon refuses writes at every gate rather than trusting stale witnesses. Scope: the
  marker blocks subsequent gates only. A writer already inside the `WRITE_LOCK` critical
  section cannot be recalled and may still complete one write; if the state directory is
  completely unwritable the persistent marker cannot be created, so workers forked before
  revocation only see the in-process flag. These are non-blocking residuals — no retroactive
  cancellation is claimed.

Historical totals **at the seventeenth re-review only** (superseded by the nineteenth
section below): daemon **875 passed, 0 failed**, sleep hook **372 passed, 0 failed**,
rollback **2395 passed, 0 failed**; keyd self-test **34 cases**,
`check-top-row-hwdb.py` `SELF-TEST=PASS`, `detect-hardware.sh` **28 assertions**,
contract check `CONTRACT OK` locally. CI at that review: 6 of 7 workflows were complete and
the Backup/Rollback job was **still running**; the **same SHA `9bba61d`** subsequently
finished all 7 workflows green (Backup/Rollback at `2026-11-25T12:08:02Z`, with 2248 rollback /
688 daemon / 234 hook assertions). Those four fixes are in this branch's history
(`3adb0b8`..`68e7a21`, plus the final-review fixups): they were judged only by the CI run
on the **pushed HEAD**. **Real S3 on the target HP c640 remained pending**; the 2026-11-22
freeze/thaw is historical evidence from the old hook and none of these four fixes was
exercised on real hardware.

#### Nineteenth re-review — hardening summary (2026-11-26)

This fork adds four fix commits after the seventeenth re-review, plus this documentation
sync commit (five commits in total in this branch's history). The four findings were
P1/P1/P2/P2; none of the earlier closed items is reopened.

* `14c5c53` — **PAM per-management-group model (P1 blocker).** The AWK rule parser now
  emits raw rule facts only; `lib/pam_stack_model.py` builds a separate handler stack per
  management group (auth/account/password/session), expands `@include`, treats substack as an
  opaque frame, and fails closed **before any mutation** when an unmodelled substack can
  affect a numeric jump or the transformation, or when topology is unresolvable/unsupported.
  Descriptor identity is
  group/instance-id/control/args/numeric-jump-target, never a file-global module index;
  sudo strip+insert share one transformation preflight and the canonical line must appear
  exactly once. An independent libpam oracle (`ctypes` `pam_start_confdir` in an isolated
  service directory with a fake module tracing argv) black-box compares pre/post auth
  decision rc and trace; a missing symbol/compiler fails the CI gate instead of silently
  skipping. Uncertain syntax or a changed jump landing fails closed before any edit
  (`Uncertain PAM rule syntax ... refusing to modify PAM configuration`,
  `Removing the fingerprint rule ... would change a per-management-group stack or its
  numeric jump target ...`).
* `602acd6` — **handoff payload binding (P1, CI H6).** The root cycle marker is now
  `<token> <dev:ino> <value>` (three columns; a legacy two-column marker is refused — fail
  closed). `post` verifies the suspend bytes through **one** pinned directory fd with
  `O_NOFOLLOW` (fstat plus a byte-exact read from that same fd of
  `<token> <value> published\n`) and refuses to publish a resume flag on any
  TOKEN/VALUE/INODE/STRUCT/IO mismatch. The resume flag gains a fourth column
  `<token> <epoch> <action> <committed_value>`; the daemon accepts legacy three-column
  flags, treats a present fourth column as authoritative, warns but still restores the
  committed value when the suspend copy disagrees, and bounds every numeric field to
  1–10 digits. H6 now uses a deterministic fixture (replace the entry while the original
  inode still exists, assert a different `(dev,ino)`) plus same-inode value-rewrite cases.
  The `OK dev:ino` stdout contract is unchanged (two records from `pre`, one from `post`;
  the verifier prints none).
* `ce08384` — **PAM arguments fingerprint and forced recovery (P2).** Every retained rule
  carries `argsfp`, an injective hex encoding of the complete libpam-tokenised argument
  vector: continuation whitespace only is collapsed in the argument fingerprint;
  `=`-whitespace and leading-zero normalisation applies only to bracketed CONTROL actions,
  never to module arguments; unsupported escapes fail closed. The non-fp baseline key includes
  group/instance/control/path/argsfp/landing and is a **zero-addition** gate: the addition
  allowlist is empty by default, so any newly appearing rule fails closed unless its exact
  model descriptor is explicitly enumerated. If T3 or the sudo verification fails after
  mutation, `_pam_recover_failed_pam_transaction()` force-restores `common-*` / sudo from
  the retained snapshot before returning rc 1 (snapshot retained, not consumed on that path).
* `45bd76c` — **cycle-aware login1 cleanup and local fallback (P2).**
  `PrepareForSleep(true)` no longer unconditionally deletes both handoffs: causal commit
  proof (a resume flag whose token matches the live suspend handoff and whose committed
  value agrees) wins over a wall-clock fence, and only a handoff that cannot be parsed or
  is provably older than `cycle-begin - skew` is dropped. A kept cycle is re-anchored to
  the token epoch (never wall-clock time) and logs `keeping committed cycle handoff`.
  `PrepareForSleep(false)` with no flag now calls `restore_from_local_state()` — it
  restores the daemon's own saved brightness without adopting a handoff, touching the
  handoff files or writing an adopted-cycle marker. Deterministic interleavings D11–D17
  cover delayed true after pre/post commit, the false fallback, token mismatch not being
  a delete reason, genuine stale cleanup and no-fresh-handoff recovery. D15–D17 add the
  future begin/commit proof, the legacy three-column sidecar upgrade and the date fallback.

**Local totals at the time (nineteenth re-review; historical at that point, not current —
see current block at top of section):** daemon **976 passed, 0 failed**, sleep hook
**398 passed, 0 failed**, rollback **2508 passed, 0 failed**; keyd self-test **34 cases**,
`check-top-row-hwdb.py` `SELF-TEST=PASS`, `detect-hardware.sh` **28 assertions**,
contract check `CONTRACT OK` locally.

**CI honesty:** at review time (HEAD `8ba9ddb`) the `Validate hwdb, udev & keyd` job
(#139585840279) failed with daemon **875/0** and hook **369/3** (all H6); Backup/Rollback
(#139585839927) passed **2395/0** and the other workflows succeeded. The author's local
hook 372/0 is a **stub result, not a CI result**. At the time, after the fixes, the local
suites were 976/398/2508 (**historical at that point**); only the CI run on the
**newly pushed HEAD** is authoritative — no old green or stub pass is carried over.
No "new HEAD SHA" is named here, because a later commit would invalidate it.

##### Real-machine observation (read-only, 2026-11-26)

The earlier "no HP c640 hardware available" wording is **superseded**: read-only checks on
the local host show DMI `sys_vendor=Google`, `product_name=Dratini`, `board_vendor=HP`,
coreboot `MrChromebox-2606.1`, hostname `ubuntu-c640`, kernel `7.0.0-44`;
`/sys/class/leds/chromeos::kbd_backlight` exists (`max=100`, current `30`) and the user
daemon is running. The installed `/usr/local/bin/c640-kbd-backlight-sync` matches the old
commit `a03e4a0` — **predates all four nineteenth-re-review fixes (observed at the time of
the read-only audit)** — so the CI wording that the installed binary is byte-identical to the
repo does **not** hold on this host. The user
reported at the time that the keyboard backlight stayed at `30` when the screen went black.
The working hypothesis then was that the daemon treated only `ScreenSaver.ActiveChanged`
as a blank trigger, while Wayland with `idle-dim=true` / `idle-brightness=30` can blank
the screen with ScreenSaver still inactive — not a regression from that round. A real S3
cycle / lock-unlock on that HEAD was **still pending at that time** (authorised, scheduled
after that push). At the time, the then-current round was also untested on hardware and
real S3 was a merge blocker; the 2026-11-22 record remains historical evidence from the
old hook.
**Current status:** that dim path is now implemented (issue #69 stages 1–3) as idle-dim
following, enabled by default since stage 5b (opt-out via a drop-in
`Environment=C640_KBD_ENABLE_IDLE_DIM=0`); it was verified opt-in on this machine on
2026-12-12 (stage 5a — see the stage 5a round at the end of this document).

#### Twentieth re-review — hardening summary (2026-11-27)

This fork adds six fix commits after the nineteenth re-review (staged 2026-11-27
through 2026-11-29), plus this documentation sync commit. The review baseline was
`a1b4d17`, which already carried the previous round's eight commits
(`14c5c53`, `602acd6`, `ce083849`, `45bd76c`, `4d31b78`, `2d00e0b`, `ce9e832`,
`a1b4d17`); their fixes (per-group PAM jump model, H6 payload binding,
argsfp/zero-addition and delayed-true handling) stay closed and are not reopened.
The twentieth re-review raised **six new findings (4 × P1 + 2 × P2)** and returned
REQUEST CHANGES even though CI was 7/7 green at `a1b4d17`: **a green CI alone
does not justify merge**.

* `6826932` — **unambiguous V-record schema with strict cross-layer validation
  (#1, P1 blocker).** The tab-enveloped model manifest now carries a mandatory
  `# pam-model-schema v2` header and `V2` records: module arguments are
  hex-encoded, so no variable field can contain a literal TAB and field
  boundaries are unique. The shell emitter and the Python consumer share the
  strict schema — field count, booleans, integers, hex tokens and the arguments
  fingerprint are validated and the fingerprint is cross-checked against a
  re-tokenisation of the decoded arguments; a malformed record fails closed
  with zero descriptors. The fixed-position shell planned filter moved into a
  shared Python `plan` mode, and P descriptor reads gained NF/regex checks. The
  `argsfp` algorithm and the `ce9e832` `try_first_pass` allowlist stay
  byte-identical. PAM-108 through PAM-113 cover literal TAB, bracket-internal
  TAB, the planned filter, malformed records, an external TAB argv rewrite
  through T3, and allowlist continuity; reverting to the v1 emitter, the old
  `len(fields) < 10` consumer or the old fixed filter kills them.
* `0de957e` — **reverse-caller dependency closure, fail-closed on unresolvable
  topology (#2, P1 blocker).** The model now enumerates every PAM service into
  a dependency graph with reverse callers and derives the affected closure from
  the managed roots. One batched proof over the whole affected closure (common,
  sudo and all affected services) runs **before any mutation**, and the sudo
  plan consumes that pre-mutation manifest instead of already-changed live
  files. An independent fp-presence invariant scoped to the forward closure of
  the managed roots replaces `--nonfp` as the "no fingerprint" evidence; a
  fingerprint reachable only through a custom included file therefore fails
  closed instead of being reported as sudo-only. Unresolvable, escaping,
  unreadable or unenumerable topology fails closed before any write, and
  substack semantics were refined against real libpam (one opaque handler, only
  changed/crossing jumps matter). PAM-114 through PAM-126 plus refined PAM-95
  and PAM-102 cover parent jumps, include-only groups, nested custom fp,
  multi-file joint mutation, proof ordering and symlink/hidden-call controls;
  mutations M1–M5 are all killed.
* `271d34d` — **nonblocking bounded root handoff verifier (#3, P1 blocker).**
  The root hook opens the handoff through `dir_fd` with
  `O_RDONLY|O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC` and validates `S_ISREG` by `fstat`
  **before** any read, so a precheck-to-open FIFO swap returns immediately and
  fails closed instead of blocking the root hook. The shell `-f`/`-L` precheck
  is advisory only; the fd verifier is the sole verdict source. Reads are
  capped at expected length plus one with an oversize rejection, the expected
  length is guarded, every I/O exception maps to a single-line `FAIL IO`, and
  test-mode-only failpoints (preopen FIFO/symlink/directory swap, infinite
  reader, CLOEXEC check) are inert without `C640_KBD_TEST_MODE`. H5/H6/H6b–H6e/H7
  and the stdout contract are unchanged; L1–L7 scratch regressions are killed
  by six mutations. Hook suite 398 → 428 passed / 0 failed here.
* `a428922` — **per-operation PAM transaction with three-state drift and full
  debconf plus saved-profile restoration (#4, P1).** The immutable uninstall
  first-wins snapshot is untouched; each invocation takes its own txn directory
  before any mutation, recording and read-back-verifying the debconf value and
  `seen` flag, savedir metadata, every saved profile's bytes, and all `common-*`
  and sudo bytes/metadata/planned state. A single rollback handler serves every
  post-mutation failure with a three-state drift test: live equal to the txn
  snapshot is skipped, live equal to our planned/post-tool state is restored,
  and anything else is an external edit — conflict, no overwrite, keep live and
  both snapshots and require manual recovery. Restore reasserts the debconf
  value and `seen` and the saved profile bytes after the external tool call,
  then verifies the final bytes. PAM-127 through PAM-138 fault-inject the
  reinstall-after-admin-edit, second-file strip failure, saved-byte drift and
  non-Debian cases; eight mutations are killed.
* `dd64f9c` — **one-shot atomic sudo publication with a commit-before version
  gate (#5, P2).** `_pam_publish_version` plus
  `_pam_atomic_publish_proven_bytes` re-read and re-stat the live file before
  commit and compare bytes SHA-256, `dev:ino`, mode, owner and link target;
  symlinks fail closed. A same-directory temp file is the only mutation point,
  ACL/label handling is best effort, and `mv -T -f` is the single atomic commit
  followed by a readback check. Both live `sed -i` edits are gone, restore uses
  the same publisher with txn snapshot bytes, and Debian, Fedora, SUSE and Arch
  all route through the checked wrapper. PAM-139 through PAM-145 cover commit
  failure, temp write failure, a two-state concurrent reader (never a
  strip-only stack), commit-before drift with zero writes, four-distro recovery
  and metadata fallback; three mutations are killed. Historical two-sed mocks
  now assert publication counts, preserving the original safety property.
* `9ef485b` — **pointer plus per-cycle generation ownership for sleep cleanup
  (#6, P2).** Each cycle gets unique handoff paths derived from its token; the
  root hook publishes a user-readable pointer **last** as the publication
  barrier, so a pair is invisible to the consumer until the pointer flips.
  Invalidation reads the old token from the pointer and removes only that
  token's files, never the pointer. The daemon resolves paths lazily from the
  pointer and, for `kept=0`, publishes a cleanup barrier snapshot and
  revalidates pointer identity, unique suspend bytes, resume presence, token
  and committed field, agreement class, adopted-cycle state and nonce before
  deleting only the old token's files; any mismatch aborts with no `rm` and no
  fence. No blocking lock can wait for the user daemon while `user.slice` is
  frozen, and a legacy handoff without a pointer is never deleted by the
  daemon. Hook proof, adopt and cleanup share one validity contract: a present
  committed value is authoritative, a disagreement only warns, token agreement
  is required and no-flag remains legal. D18–D23 and H10–H12 plus a tightened
  D21a fence assertion are killed by fixed-path `rm`, removed revalidation and
  early-pointer mutations; D11–D17 and H5–H7 are byte-identical. Daemon suite
  976 → 1027 and hook suite 428 → 450 passed / 0 failed here.

Every stage went through implementer → **two independent reviewers** → fixer
loops → commit, with review rounds that found and closed further gaps. Each
finding has falsifiable negative tests and mutations: reverting the fix must
kill them; no existing assertion was merely relaxed to make CI green. The local
pre-push totals are daemon **1027**, hook **450**, rollback **2897**, all 0
failures (**historical at that point**, twentieth re-review; not current), and the
review-time CI facts are recorded above — but **a green CI is
not sufficient grounds to merge**. Real HP c640 suspend/resume, locked defer and
unlocked restore for the nonblocking verifier and generation-owned cleanup are
**still pending**: real S3 is a merge blocker, not a push blocker.

#### Twenty-third re-review — hardening summary (2026-11-29 to 2026-11-30)

The independent re-review baseline was `81be5ff` and returned **REQUEST CHANGES with
4 × P1 + 3 × P2** (R23-01 through R23-06 product findings plus the R23-07 CI finding).
Six fix stages followed (`f261687`, `2f45740`, `f02ec30`, `e44b0ad`, `d2613d4`,
`fa9dc97`), each through implementer → two independent reviewers → fixer loop → commit.
A final hardening commit `7592c1a` then closed three final-review gaps: the converged-target
read-failure fail-closed path (PAM-167) and two weakened hook mutation detectors
(9ab-publish for publisher O_NOFOLLOW, and P8 for the python3 precheck).
Earlier closed items stay closed, and **a green CI alone does not justify merge**:
`6f6c9a2` was 7/7 yet four P1 blockers still stood, and real HP c640 S3 acceptance is
outstanding. Only the final pushed SHA's own CI is acceptance evidence for this round.

* **R23-01 [P1] — `f261687`, alias identity and unresolved-end rejection.** The PAM graph
  now records symlink aliases to managed roots in a separate `$work/aliases` identity map
  (normalised `readlink -m` realpaths). Alias edges stay out of the include-edge graph and
  out of expansion; aliases join the affected roots, their planned records are recomputed
  while the alias filetag is preserved, and fp-presence treats them as managed; verify
  revalidates frozen aliases against live state. Non-unique realpaths, resolution failures
  or ELOOP, escapes from the PAM dir, hard links, alias bytes differing from the managed
  root, alias-to-sudo and record mismatches all fail closed before mutation. The model
  also checks unresolved `include:` boundaries before the END early return: a fully
  resolved END stays legal and `substack:` remains one opaque handler. PAM-146–PAM-150
  and an independent libpam oracle (decision 7 → 0, UNSAFE) cover this.
* **R23-02 [P1] — `2f45740`, bounded nonblocking pointer reader.** `_read_pointer_token`
  is now three-state (`POINTER_STATUS` = ABSENT/OK/FAIL): a pinned directory fd with
  `O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC`, an entry fd with
  `O_RDONLY|O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC`, `fstat`/`S_ISREG` before any read, a fixed
  64-byte cap, a single trailing newline and a bounded bytes regex. Python3 failure or any
  present-invalid input returns FAIL and never downgrades to the fixed legacy name; all
  three root pre/post call sites abort before mutation on FAIL. Test-only failpoints use
  the distinct `C640_KBD_POINTER_READ_TEST_*` prefix and are inert outside test mode;
  P0–P8 cover oversize, FIFO, directory, precheck→open swap, an infinite-read counter and
  Python3 failure. Hook suite 450 → 520, daemon unchanged at 1027.
* **R23-03 [P1] — `f02ec30`, compare-and-create restore for a missing original.** A new
  expected-absent version sentinel plus `_pam_atomic_create_absent_proven_bytes` stage the
  snapshot bytes in the same directory, re-read final absence, then publish with
  `sudo ln -T` **without** `-f`, so `link(2)` fails EEXIST for any pre-existing target
  (including a symlink to a directory) and a competitor is never overwritten. Metadata is
  read back and the stage file is removed on every path. Recreate is allowed only when the
  snapshot type is `file`, convergence recorded `present=0` and the classifier said
  `restore`; `force` cannot bypass drift checks, and an absent snapshot still uses
  `rm -f` with converged-absent verification. ACL/SELinux labels cannot be restored for an
  absent target. PAM-151–PAM-154 cover exact bytes/metadata, two staged competitor races
  and the symlink-to-directory competitor. Rollback 2905 → 2943 → 2971 → 2983.
* **R23-04 [P1] — `e44b0ad`, version-record ownership and a product-owned witness.** The
  publisher does a second version re-read after staging, chmod/chown and just before the
  rename, with zero writes on mismatch; `mv -T` is still not claimed as a linearizable
  CAS, only a last-re-read plus fail-closed gate. Ownership comes from successful writes
  only: `published.version` after read-back and `observed.version` bound by
  `_pam_txn_observe_between` to caller-owned expected bytes, while failure paths use
  `_pam_txn_note_failed_write`. Convergence output is accepted only with a product-owned
  witness sampled immediately after our own successful tool call, stored as a full
  8-column version with `dev:ino` and `author=proven`; an in-place edit or inode
  replacement after that sample is a conflict. The classifier order is snapshot →
  published → observed(successful) → converged(proven), and rollback uses the version
  captured at classification time; `force` cannot bypass version drift. Sudo-backed txn
  readers fail closed, and the corrupted-sed fallback accepts only a pure deletion
  subsequence. PAM-155–PAM-163 include a green case needing no tool cooperation; the
  few-syscall window between tool return and sampling is disclosed. Rollback
  2983 → 3018 → 3051.
* **R23-05 [P2] — `d2613d4`, root-only transaction snapshots.** The txn root and every
  subdirectory are `0700` and every record and byte copy is `0600`, including state,
  selection, `debconf.mode`, devino, saved, files, planned, observed, published and
  converged. Non-root installers work through sudo-backed `_pam_txn_read`,
  `_pam_txn_read_content`, `_pam_snapshot_read` and `_pam_txn_copy_record`, materialising
  caller-owned buffers byte-exactly. A fixer-found P1 where the post-tool removal-only
  path opened a root-owned `0600` txn saved copy directly was closed, and the live savedir
  read was converted to sudo as well; a retained conflict txn stays private. PAM-164–
  PAM-166 cover private permissions, a non-root observer and non-root saved removal-only
  reclassification; PAM-19/PAM-55 and Stages 1–4 are unchanged. Rollback
  3051 → 3116 → 3138 in a byte-identical traverseable copy.
* **R23-06 [P2] — `fa9dc97`, generation-bound cycle-begin fence.** `CYCLE_BEGIN_FILE` is
  `<epoch> <owner_token>` (a bare epoch remains legacy); the freshness skew gate applies
  only when the owner is empty or equals the handoff token, so a foreign owner is skipped.
  Every fence write first rechecks `_generation_still_current` and is abandoned when the
  generation advanced; a second post-clock guard covers the legacy transition, and no
  blocking lock can wait for a frozen user daemon. Pre/post/fence/late/anchor gates make
  the window after final barrier validation deterministic; D24–D24e cover pointer and
  legacy generations, same-owner and foreign-owner fences and a kept=1 anchor, with the
  few-syscall residual inside the atomic publish helper disclosed. Daemon 1027 → 1084,
  hook 520 unchanged.
* **R23-07 [P2 / CI] — `6f6c9a2`, Markdown lint.** The MD013 failure at
  `docs/verification.md:152` (length 181 against 120) was fixed by wrapping the long CI
  provenance lines; the lint gate was not lowered and no product code changed. CI at
  `6f6c9a2` is 7/7, see the provenance below.

Every stage went through implementer → two independent reviewers → fixer loops → commit.
Each finding has falsifiable negative tests and mutations (reverting the fix kills them);
no existing assertion was relaxed to make CI green. The local pre-push totals are
daemon **1084 passed / 0 failed**, hook **520 passed / 0 failed** and rollback
**3138 passed / 0 failed** (all local runs on stage HEADs before this docs commit
and push; **historical at that point**, twenty-third re-review; not current).

**CI provenance (honest):** at baseline `81be5ff` only **6 of 7 workflows succeeded**. The
Markdown Lint & Link Integrity job `141273082993` failed at 2026-11-29 07:47:19Z with
`docs/verification.md:152:121 MD013/line-length [Expected: 120; Actual: 181]` and exit 1.
The same SHA's Validate hwdb, udev & keyd job `141273082734` reported daemon 1027/0 and
hook 450/0; Backup / Rollback `141273083200` reported 2905/0; the Real PAM helper +
libpam oracle job `141273083010` saw `seen=true/false` round-trip OK, PAM-77 rejecting a
custom stack with rc 1, identical bytes and no sidecar, baseline round-trip OK and the
libpam self-test reproducing the original mixed-group decision 7 → 0; the distro matrix
was green. After the line-wrap fix in `6f6c9a2` and rerunning the jobs that had failed
only because `archive.ubuntu.com` timed out, `6f6c9a2` reached **7/7**. Those are facts
about the review baseline and about `6f6c9a2`, which predates all six product stages:
**only the final pushed SHA's own CI is acceptance evidence**; no old green result or
local stub/root pass is carried over.

**Local test timeline for this round (not CI):** rollback 2905 → 2943 (alias/END) →
2971 and 2983 (absent-restore, intermediate and final) → 3018 and 3051 (ownership,
intermediate and final) → 3116 (root-only txn) → 3126 (fence stage) → 3138
(final hardening stage with PAM-167); daemon 1027 → 1084 (pointer and fence stages);
hook 450 → 514 (pointer stage) → 520 (final hardening stage). The real PAM helper CI job passed at the baseline and a
real libpam self-test passed at the ownership stage; CI numbers for the final pushed SHA
of this round are not yet available.

**Hardware status:** real HP c640 S3, locked resume defer and unlocked restore remain
**pending for the current HEAD** and are a **merge blocker, not a push blocker**. The
2026-11-22 result above is historical evidence from an older hook and cannot be promoted
to this HEAD. Still unverified on hardware: the bounded nonblocking generation pointer
reader, the generation-bound cycle-begin fence, the product-owned convergence witness,
the root-only transaction snapshots, and the symlink alias identity proof with
unresolved-end rejection. Scratch harnesses, fault injection and deterministic
interleavings are local evidence only; no real suspend hang or real PAM authentication
decision change was reproduced on the target machine.

#### Sixth re-review fixes (2026-11-23, unit-tested)

Commits: `2905a55`, `f7b1c1b`, `1c447bc`.

* **Only an applied restore consumes the flag.** Adoption, restore and the new
  `verify_restore_applied()` share result codes `0=RC_DONE`, `1=RC_FAIL`, `2=RC_DEFER`.
  Lock failures, a surviving `STATE`/`restore-pending`, or a brightness readback that
  differs from the saved value return DEFER/FAIL instead of 0. Only DONE removes the
  state and both handoff files; DEFER keeps them for the 5s sampler to retry and
  `handle_unblank()` logs `unblank: restore deferred` rather than a false WARN.
  `log_warn_once` now uses a state-dir marker so warnings stay once-per-key across
  subshells.
* **Corrupt manifest fails closed.** `lib/backup.sh` uses one validator for all readers
  and writers: a missing manifest creates an empty skeleton, but an existing corrupt one
  logs `MANIFEST_INVALID ... original bytes left untouched`, leaves the original bytes
  untouched and makes `manifest_has_target` (tristate 0/1/2) and all three writers fail.
  Backup is refused before any target is touched.
* **Persist before blanking.** `compute_save_brightness()` is factored out;
  `save_state [value]` returns `0` (saved) / `1` (lock wait failed) / `2` (write failed)
  under `flock -w "$C640_KBD_SAVE_LOCK_WAIT"` (default 2s). `handle_blank()` samples,
  saves (two retries with the captured value) and **only then** writes 0; on total
  failure it logs `blank: brightness NOT saved`, keeps the LED on and re-seeds the
  last-user cache. `--test-blank` exits 1 when saving fails.

#### Seventh re-review fixes (2026-11-23, unit-tested)

Commits: `a03e4a0`, `461e18e`, `ff78712`.

* **Persist the pre-blank snapshot; self-heal invalid state.** `handle_blank()` samples
  brightness once before switching the LED off and the first `save_state "$captured"`
  uses that captured value directly — a second sample could see a blank-side hardware
  `0` and fall back to a stale last-user cache (saving `8` instead of the real `30`).
  `save_state()` is atomic and first-wins **only for a valid copy**; an empty,
  non-numeric, multi-line or binary state file is validated under `STATE_LOCK` and
  atomically replaced with the captured value
  (`replacing invalid saved brightness with N`). Only a real write failure returns rc
  `2` and leaves the LED on; rc `0`/`1`/`2` and the result-code/retry contract are
  unchanged.
* **Validate manifest fields and gate rollback before mutation.** The shared manifest
  validator now checks field types (validate, never repair): record `target` must be an
  absolute path string without NUL, `component`/`installed_at`/`version`/`scope` must be
  strings when present, and `was_existing`/`was_enabled`/`was_active`/`was_member` must be
  booleans (`"false"` and `1` are rejected, not coerced); service `name`/`component` and
  group `group`/`user`/`component` are required, optional fields may be absent (legacy
  v1), unknown keys ignored. A wrong type is a new `MANIFEST_INVALID` reason (not only
  corrupt JSON) and leaves the original bytes untouched. `rollback_component()`,
  `uninstall_keyboard()` and `remove_group_membership()` fail closed before any
  service/file side effect, and rollback consumes the validated document via stdin (no
  TOCTOU). A mid-run script failure logs
  `rollback of <component> failed; service/file state may be partial` and returns rc 1
  instead of claiming success.
* **Skip pseudo-targets.** Non-absolute manifest targets such as the fingerprint
  `package:libfprint-crfpmoc` are skipped, logging
  `skipping manifest entry with non-absolute target` (Meson plan destinations must be
  absolute too), so the installer never writes a record its own validator would reject.
  Superseded (#55): `manifest_add_entry` now refuses non-absolute targets loudly
  with rc 1 (`refusing manifest entry with non-absolute target: …`) and writes
  nothing; package ownership moved to real `packages[]` entries via
  `manifest_add_package`. The skip-and-log behaviour above is the historical record.

#### Eighth re-review fixes (2026-11-23, unit-tested)

Commits: `354ad39`, `0113279`, `98291ec`.

* **Safety fields are required; unknown state fails closed.** The validator now requires
  `records[*].was_existing`, `services[*].was_enabled` / `was_active` and
  `groups[*].was_member` to be booleans — every real writer (v1.0 and v2.0) has always
  emitted them, confirmed against git history. The only genuine legacy tolerance is
  absent top-level arrays, a keyd record missing `component` (backfilled) or `scope`.
  Rollback adds an `UNKNOWN` sentinel: a missing/non-bool field deletes no file, stops
  no service and drops no group membership, keeps the record, warns and returns rc 1 —
  unknown is never treated as false. `_keyd_managed_by_us()` likewise requires a valid
  bool snapshot before it will disable/stop keyd.
* **An absent target is still restored from the first backup.** Rollback no longer
  branches on `lexists`: for `was_existing` records it always finds the oldest matching
  backup and rebuilds the original file/symlink (stage + `os.replace`, first-wins
  `matches[0]`, owner/symlink/mode restored), even if the installed file was removed by
  the user or another tool. A record is consumed only after its whole action succeeds;
  with no backup it keeps the record and warns (`[WARN NO BACKUP]`) instead of inventing
  a file.
* **Every restore command checks its result.** Each `systemctl` enable/disable/start/stop
  checks `.returncode` (timeouts, stderr and spawn errors included). A failed service
  keeps its record, logs `SERVICE_RESTORE_FAILED` / `ROLLBACK_INCOMPLETE` and returns
  non-zero so a later run can retry; successful ones log `[RESTORED SERVICE]`.
* **Group membership is recorded before it is changed.** For `plugdev` (and the other
  managed groups) the installer first persists the original membership, then checks
  `sudo usermod -aG` rc explicitly (no `|| true`); on failure it removes the just-written
  record when no earlier record existed. The shared `manifest_has_group` /
  `manifest_remove_group` / `ensure_group_membership` helpers are used by the keyboard,
  fingerprint and EC callers.

All install callers now save the rollback rc, finish their remaining cleanup and return
that rc last, so `set -e` cannot abort cleanup on a failed rollback.

#### Ninth re-review fixes (2026-11-23, unit-tested)

Commits: `cf18f6b`, `ac65507`.

* **A failed restore swap keeps the installed target.** `restore_original()` now stages
  next to the target and uses a single atomic `os.replace()` for regular files/symlinks
  without unlinking first, so a failed swap never makes the original configuration
  disappear. Any swap involving a directory (including dir→dir) moves the old entry aside
  (and back on failure), then cleans it up with `remove_path()` after success. All eight target×backup
  combinations are covered by the rollback suite.
* **A missing backup is a real failure.** For `was_existing` records with no first backup,
  rollback adds `problem("RECORD_BACKUP_MISSING", ...)`, keeps the record, creates no fake
  file and lets the other items keep rolling back, but prints
  `ROLLBACK_INCOMPLETE: N item(s) retained` and returns rc 1 instead of `finished!`.
* **Concurrent manifest writers are serialized.** Every manifest read-modify-write writer
  (the backup helpers in `lib/backup.sh` plus the keyboard keyd-link normalizer) shares a
  root-controlled `flock -x -w` lock on `$MANIFEST_DIR/.install-manifest.lock` (fd 9,
  re-entrant depth, fail closed if `flock` is missing or the wait times out); the gate →
  re-read → decision → write critical section keeps first-wins records from being lost,
  and every writer uses a unique
  `.install-manifest.*.tmp` (mkstemp + fsync + `chmod 0644` + `os.replace`) so parallel
  writers cannot clobber each other's temp file. The lock file is created with noclobber
  so no writer replaces its inode.

#### Tenth re-review fixes (2026-11-23, unit-tested)

Commits: `afdfe19`, `df7e621`.

* **The lock is hardened against symlink swaps and unprivileged DoS.** The manifest lock
  (`$MANIFEST_DIR/.install-manifest.lock`, fd 9) is now a root-owned `0600` file (an old
  `0644` lock is upgraded), so a peer account cannot open it and hold an exclusive flock to
  starve every installer. Acquisition is delegated to a short-lived `coproc sudo bash -c`
  root holder that owns fd 9, checks the fd/path `(dev,ino)`, owner `0`, mode `600` and
  regular-file type via `/proc/$$/fd/9` INSIDE the holder process (real `sudo` closes
  inherited fds, so a separate `sudo python3 fstat(9)` is both wrong on a real system and
  stub-green in tests), takes the bounded `flock -x -w` wait
  (`CROS_ENABLEMENT_MANIFEST_LOCK_TIMEOUT`, default 10s), prints `READY` and blocks on stdin.
  Closing the pipe on release/crash gives EOF, so the kernel drops the flock with no stale
  lock and no EXIT trap. Symlinks, non-regular files, inode swaps and an untrusted parent
  directory (not root/current-user owned, or group/other-writable `mode & 022 != 0` — keep the
  directory at `0755`) all fail closed before any privileged chmod/chown/open; lock creation
  uses `umask 077` + `set -C`, never `install`.
* **A whole component operation is one lock transaction.** `run_manifest_operation()` wraps
  backup/record → deploy → finish/rollback for keyboard (including the keyd step), audio,
  fingerprint (including PAM), EC/battery and power installers, with `MANIFEST_LOCK_DEPTH`
  making nested helpers re-entrant and no lock at all in `DRY_RUN`. The body is called bare so
  `set -e` stays active (no fail-open deployment) and no EXIT trap is installed (the
  fingerprint installer keeps its own trap). This closes the race where process A wrote a
  `was_existing=false` record, unlocked, process B's uninstall consumed it while the target
  was absent, and A then deployed a file with no tracking record. The `fingerprint --source`
  build holds the lock for the whole clone/compile, so raise the timeout for a parallel
  operation.

#### Eleventh re-review fixes (2026-11-23, unit-tested)

Commits: `751c609`, `6774033`, `69712a4`, `dab9436`.

* **plugdev ownership is decided across all components.** `remove_group_membership()`
  aggregates the `(group,user)` records of every component: any explicit `was_member=false`
  proves we added the membership, all `true` (or no record) means **keep it** (unless no udev
  rule needs the group, in which case stale all-true records are consumed with rc 3 and zero
  `gpasswd` calls), and a wrong safety-field type fails closed. After a successful `gpasswd -d` all
  records for the pair are consumed together, so a full install/uninstall no longer depends on whether
  keyboard or fingerprint was installed first. `gpasswd -d` failure is now an error with
  rc 1 (R1-R10, including original non-member/already-member, both orders, single-module,
  gpasswd failure, udev gating, DRY_RUN and wrong-type cases); the keyboard, fingerprint
  and EC uninstallers fold it into their exit code.
* **PAM original configuration is protected.** Uninstall no longer sed-edits sudo PAM:
  `disable_pam_fingerprint()` performs no direct edit, and `rollback_component("fingerprint")`
  restores the original bytes, so a pre-existing exact `pam_fprintd` line survives. Install
  uses `grep -qFx --` for an exact match and honours the `CROS_ENABLEMENT_PAM_SUDO_PATH` /
  `CROS_ENABLEMENT_PAM_DIR` test seams. On Debian Tier 2 all `common-*` files are backed
  up; only fp module lines are removed with a direct `sed -i '/pam_fprintd\.so/d'` (never
  `pam-auth-update --remove`). The debconf selection and `/var/lib/pam` files are snapshotted
  first-wins, the installer converges them with `pam-auth-update --package`, and uninstall
  restores them only after rollback is confirmed complete.
  A read-only post-rollback check warns on a stale manifest record
  or a corrupt manifest but never mutates a file; Fedora `authselect` and openSUSE
  `pam-config` states are captured first-wins at configure and restored on
  uninstall only when the baseline exists and rollback is complete (#55,
  superseding the earlier warning-only limitation). PAM-1..8 verify
  byte-identical sudo PAM after install + uninstall when the original already had the line.
* **The lock's parent directory is a root-controlled trust boundary.** Only a root-owned
  parent is accepted (no EUID/UID branch), every ancestor is checked (non-root-owned or
  g/o-writable without sticky fails closed; a root-owned sticky world-writable layer such as
  `/tmp` `1777` is allowed; symlinks only when their container is root-owned and not g/o-writable),
  and the root holder pins the direct parent with fd 8 (uid/mode/type/dev+ino recheck,
  `FAILED:parentdir`) to defeat a rename that would let a second process lock a fresh inode.
  S10/S10b/S10c/S10d/T13 cover the user-owned-`1777` ancestor rejection, the root-`1777`
  pass, the rename/double-holder defence and a non-root caller on the default root-owned path.
  A custom writable lock parent is no longer accepted.
* **CI failure fix — PAM fault injection is per-call.** After the push, the
  Backup/Rollback CI job reported 1383 passed / 4 failed (1387 total): PAM-4's
  `STUB_FAIL_ROLLBACK_PY=1` leaked from the parent shell into PAM-8. `dab9436`
  passes the fault flag as an explicit argument to `run_pam_install()` /
  `run_pam_uninstall()` and exports it only inside the sandbox snippet, so a later
  uninstall cannot inherit it. New **PAM-9** regression injects fail=1 first, then
  deliberately poisons the parent environment with fail=0 and verifies a clean
  rollback with byte-identical PAM files (+5 assertions, bringing the total to
  **1392** at that point; the rollback suite was **2508** cases at that point
  (historical at that point; current totals are in the current block above; the
  current rollback suite is **8663** cases)).

#### Twelfth re-review fixes (2026-11-24, unit-tested)

Commits: `6b56b0e`, `883d9c7`, `783a035`.

* **The lock's trust boundary is the canonical, symlink-free path (P2 SECURITY; custom
  manifest path BLOCKER).** `CROS_ENABLEMENT_MANIFEST_DIR` must be absolute (`must be an
  absolute path`), and every literal component is checked with `-L`: any symlink component
  is refused (`contains a symlink` / `untrusted symlink`) even when root-owned and otherwise
  safe — a deliberate fail-closed trade-off because a symlink can hide a user-writable real
  target that can rename the lock. The gate resolves the deepest **existing** prefix with
  `realpath -e`, re-appends the missing layers (so first-time creation still works), runs
  the root-controlled ancestor gate on the **real** path (`untrusted realpath ancestor`), and
  uses that canonical path for the lock. Inside the process that actually holds fd 9 the
  root helper re-derives `realpath -e "$dir"` and requires equality (`FAILED:canonical`),
  then checks every real ancestor for uid `0` and `mode & 022 == 0` or a root-owned sticky
  bit (`FAILED:ancestor`); the fd 8 parent pin and `FAILED:parentdir` are unchanged. R1
  (relative CWD), R2 (trusted symlink → user target), R2e2e (canonical ancestor end-to-end),
  R3 (holder rejects a symlink-derived path) and R4 (control) cover the regression.
* **Stale all-true group records are refreshed (P2 PERMISSION LIFECYCLE).**
  `_GROUP_OWNERSHIP_PY` now returns rc 3 when **every** `(group,user)` record says
  `was_member=true` (pre-existing) — rc 0 (some `false`) and rc 1 (no record) are unchanged,
  rc 2 still fails closed. With rc 3 and a udev rule still referencing the group, the
  first-wins snapshot is kept; with **no** rule (all consumers uninstalled), all stale records
  are consumed with **zero `gpasswd` calls** — all-true means membership was never added by
  us, so consuming metadata cannot change permissions and the next install re-snapshots the
  real, possibly admin-changed state. Consume failure fails closed and keeps the records.
  R3 was extended and R11 (admin group change → re-install rollback timing), R12/R13/R14
  and R9b cover the lifecycle.
* **The Debian PAM profile selection is preserved (P2 STATE RESTORATION).** Install never
  calls `pam-auth-update --remove fprintd`: that action also deletes debconf's
  `libpam-runtime/profiles` selection, which manifest rollback cannot restore. Tier 2 backs
  up all `common-*` files and uses a direct `sed -i '/pam_fprintd\.so/d'` to remove only the
  fp module lines — the same `common-auth`-has-no-fp result that closes the GDM unlock claim
  race. Because a later `pam-auth-update --package` derives the profile list from the current
  `common-*` content, the installer also takes a first-wins snapshot of the selection and
  `/var/lib/pam` files, converges them itself with `--package`, and restores them on uninstall
  after rollback completes. Fedora `authselect` / openSUSE `pam-config` states are
  likewise captured first-wins and restored on uninstall (#55, superseding the
  earlier warning-only text).

#### Thirteenth re-review fixes (2026-11-24, unit-tested)

Commits: `7ff2623`, `9799e74`, `20d94c4`.

E2E scenarios: see .github/workflows/install-smoke.yml (baseline / sensitivity / round-trip / non-root).

* **PAM profile selection survives package updates (P1, cross-package reversibility).** Install
  now snapshots debconf `libpam-runtime/profiles` and every `/var/lib/pam/*` saved module file
  into a first-wins sidecar (`pam-selection` mode `0644`, `pam-selection.saved` a root-owned
  `0700` directory) before touching any file — atomic, with every read/copy mediated by `sudo`
  so a non-root caller with passwordless `sudo` can restore them. **All** existing `common-*`
  files are rollback-tracked (not only fp-containing ones, because `--package` rewrites any
  of them). Direct `sed -i '/pam_fprintd\.so/d'` still
  closes the GDM race immediately; then the installer itself runs `pam-auth-update --package`
  so debconf and `/var/lib/pam` converge to a stable "no fprintd" state and a later
  package-triggered run is a no-op. `--remove` is still never used. On uninstall, after a
  read-only probe confirms the sudo record and every `common-*` record are consumed (a corrupt
  manifest or a surviving record keeps the snapshot), the saved bytes are copied back, the
  original multiselect is written with `debconf-set-selections`, `--package` runs again and
  the live selection is verified (exact or whitespace/order-insensitive set) before the sidecar
  is consumed; a mismatch keeps it and returns rc 1. The fingerprint installer folds
  `disable_pam_fingerprint`'s rc into rollback_rc.
* **Group membership keeps per-install generation evidence (P2).** Group records may carry an
  optional boolean `added_by_project` (absent = legacy `false`; wrong type is `MANIFEST_INVALID`
  and fails closed). `was_member` stays first-wins. On reinstall where the original snapshot
  was `true` but the user is currently not a member (admin removed it while still installed),
  the writer sets the flag; the ownership probe treats it like `was_member=false` (rc 0), so
  uninstall removes the membership granted this generation. A failed `usermod` clears **only**
  the flag via `manifest_clear_group_added`; consume-all removes the whole row, flag included.
  R15–R20 cover the lifecycle.

### 4. Wi-Fi / Bluetooth / Webcam / Storage

| Check | Result | Evidence |
| :--- | :---: | :--- |
| Wi-Fi 6 AX201 | ⚠️ | 📄 `hardware/lspci.txt`: `iwlwifi` on `00:14.3` — **device present, connectivity/throughput not measured** |
| Bluetooth AX201 | ⚠️ | 📄 `hardware/lsusb.txt`: `btusb` — Intel `8087:0026` — **device present, pairing/audio not measured** |
| Webcam | ⚠️ | 📄 `hardware/lsusb.txt`: `uvcvideo` — Foxlink `05c8:03e1` — **device present, capture not tested** |
| SD / SATA | ⚠️ | 📄 `hardware/lspci.txt`: `sdhci-pci` x2, `ahci` — **device present, I/O not tested** |
| WPA3 / Wi-Fi throughput | ❌ | **Not measured** (no network-level tests in evidence) |

### 5. Power & Suspend

| Check | Result | Evidence |
| :--- | :---: | :--- |
| Sleep modes advertised | 🟢 | 📄 `system/mem_sleep.txt`: `s2idle [deep]` — **both** supported |
| **Current default** | ⚠️ | **`deep` (S3) is the current default**, not s2idle (README now says "S3 deep default, s2idle available") |
| Actual suspend/resume cycle | 🟢 | **Tested 2026-08-18**: lid close → `PM: suspend entry (deep)` → `ACPI: PM: Preparing to enter system sleep state S3` → open lid → `Waking up from system sleep state S3` → `PM: suspend exit`, zero errors (journalctl -k). Also confirms the lid-close rule from `power/systemd/logind.conf.d/` is live. |
| S0ix residency / ASPM tuning | ❌ | **Not measured** (no PMC `slp_s0_residency` evidence) |
| Battery charge control | 🟢 | `c640-ec-control` & `c640-battery-limit.service`: `CHARGE_BEHAVIOUR=inhibit-charge` @ 90% (0 mA hardware AC bypass; dual-track sysfs + `ectool` LPC control verified; 0-window sleep hook tested across S3 suspend) |

### 6. Display / Graphics

| Check | Result | Evidence |
| :--- | :---: | :--- |
| i915 driver bound | 🟢 | 📄 `hardware/lspci.txt`: `i915` on `00:02.0` (CometLake-U GT2) |
| VA-API 4K 60fps hardware decode | ❌ | **Not measured** (`vainfo` not available in evidence bundle) |
| Dual Type-C video output | ❌ | **Not verified** — no external display was connected during testing; only `CROS_USBPD_CHARGER0/1` power-supply nodes exist (📄 bundle has no DP-alt-mode evidence) |

---

## ⚠️ Other Components (Status Per Row)

These files are installed, available-but-not-enabled, or deliberately not
installed on the device above, exactly as the status column says. 🟢 rows have
the evidence noted inline; ⚠️/❌ rows are **not** verified and should be treated
as "provided for your distro, verify on your own hardware":

| Module | Files | Status |
| :--- | :--- | :---: |
| **Power tuning — modprobe quirks** | `power/modprobe.d/99-hp-c640-power.conf` | 🟢 installed + rebooted 2026-08-19 (d0i3 stripped, initramfs rebuilt); **dark-panel-after-resume persists** (screen still dark until keypress — user accepted; see [TROUBLESHOOTING.md §15](TROUBLESHOOTING.md)) |
| **Power tuning — wireplumber / logind** | `power/wireplumber/50-disable-suspend.conf`, `power/systemd/logind.conf.d/99-hp-c640-lid.conf` | 🟢 installed 2026-08-18 (logind lid rule verified via a real S3 lid cycle) |
| **Power tuning — TLP** | `power/tlp/99-hp-c640.conf` | ❌ not installed — **conflicts with the active `power-profiles-daemon`** (see ⚠️ below) |
| **EC control & battery protection** | `ec/install-ec.sh`, `scripts/c640-ec-control.sh`, `ec/systemd/c640-battery-limit.service`, `ec/systemd/c640-ec-sleep.sh` | 🟢 installed + hardware-verified 2026-08-23 (standalone `ectool` LPC handshake, status dashboard, 90% battery daemon, 0 mA idle bypass, and S3 resume hook verified) |
| **Fingerprint system-sleep hook** | `fingerprint/systemd/fprintd-sleep.sh` | 🟢 installed + verified 2026-08-19 (lid-cycle test: first unlock has fingerprint prompt, zero resume delay, no retry lines) |
| **Fingerprint udev rule** | `fingerprint/60-cros-fp.rules` (plugdev/0660/uaccess) | 🟢 installed 2026-08-18, verified via `getfacl` after reboot |
| **keyd keyboard config** | `keyboard/keyd/cros.conf` | 🟢 installed 2026-10-31; `overloadt2` verified with the virtual uinput test (tap→CapsLock, hold→bare Meta, Search+top row→F1-F10) and with real-key passive capture on the same day |
| **PipeWire phantom-jack patch** | `audio/patches/acp-phantom-jack.patch` | ❌ current PipeWire 1.6.2 already handles jack state (patch is for older versions) |
| **Touchscreen / touchpad** | stock kernel drivers (`elan_i2c`) | ⚠️ modules present (`i2c-ELAN0000/0001`), but **no functional gesture test in evidence** |
| **Keyboard backlight sync (ScreenBlank)** | `keyboard/c640-kbd-backlight-sync`, `61-chromeos-kbd-backlight.rules`, `c640-kbd-backlight-sync.service`, `c640-kbd-backlight-sleep.sh` | 🟢 installed + hardware-verified 2026-10-31 (event-driven `gdbus`/`ScreenSaver` 2→0→2, `--test-blank`/`--test-unblank` PASS, sysfs `0660 root:plugdev`, sleep hook save/restore 6→0→6 — a pre-refactor direct invocation; the current hook is a pure handoff writer — see §3). CI asserts deployed daemon/unit/hook are byte-identical to the repo and runs shell unit tests (local pre-push runs on the final twentieth-round stage HEAD: 1027 daemon + 450 hook + 2897 rollback, the last as root; the pushed SHA's CI numbers will be synced if they differ); on the local host the installed daemon at the time of that read-only audit matched `a03e4a0`, which predated all four nineteenth-re-review fixes (historical record of that round's old base; observed at the time of the audit), so that byte-identical claim was then a CI assertion, not a local fact (see the nineteenth real-machine observation). The **2026-11-22** full real S3 freeze/thaw (locked defer + unlocked restore) is historical evidence from an older hook; at the time of that audit the twentieth-round nonblocking verifier and generation-owned cleanup had **not yet** had real HP c640 suspend/resume acceptance — real S3 was then a merge blocker, not a push blocker (see §3). Current status: the final product installed as `c840c01` (md5-identical) passed real suspend/resume, locked defer and unlocked restore on 2026-12-04 — see Real S3 acceptance and Current status and unit-test totals above |
| **Sleep-wake via key/fingerprint** | stock ACPI | ⚠️ lid-open S3 resume verified (journal `PM: suspend exit`); key/fingerprint wake untested |
| **Known issue — dark panel after lid open** | i915 PSR/FBC/GuC quirks (see §15) | 🟡 quirk installed but **did not fix it**: screen stays dark until a keypress after lid-open S3 resume — user accepted, remedies still open |
| **Arch / Fedora / openSUSE / NixOS packaging** | `fingerprint/packaging/PKGBUILD`, `*.spec`, distro docs | ❌ only **Ubuntu 26.04** hardware-tested; CI runs the installer's source build in Arch/Fedora/Ubuntu containers, but the `PKGBUILD`/`.spec` packaging definitions themselves are **not exercised by CI** |

> [!NOTE]
> **`power/modprobe.d/99-hp-c640-power.conf` on kernel ≥ 7.0**: the
> `iwlwifi d0i3_disable=0` parameter was **removed** in kernel 7.0, so the
> installer (`power/install-power.sh`) and this device both strip that token
> automatically (otherwise modprobe would fail and **Wi-Fi would not load**).
> `enable_guc=2` means HuC-load-only on 7.0, and the i915 `enable_psr=0` /
> `enable_fbc=1` tweaks are applied here specifically for the
> dark-panel-after-resume issue. **TLP is not installed** on this device:
> it conflicts with the active `power-profiles-daemon` on Ubuntu 26.04.

---

## 📋 How to Reproduce the Evidence

```bash
# Full hardware + audio + fingerprint + power status in one archive:
./scripts/sysreport.sh
# S0ix Modern Standby info mode (never suspends or invokes rtcwake; uses sudo
# to read the PMC counter and may auto-mount debugfs for the default PMC path):
./scripts/check-s0ix.sh
# S0ix suspend test (requires sudo and debugfs; intentionally suspends for
# ~10s by default via rtcwake -m freeze; threshold is 70% of the configured
# suspend window):
./scripts/check-s0ix.sh --test-suspend
# Fingerprint enrollment/verification:
fprintd-list "$USER"
fprintd-verify "$USER"
# Audio devices:
aplay -l
wpctl status
# Sleep mode:
cat /sys/power/mem_sleep
```

`sysreport.sh` behavior:

* **Fail-closed**: any redaction, file-listing, or archive publish failure exits
  non-zero; definite failures publish no archive, while an unverifiable
  post-rename outcome is reported honestly as unverified (an archive may exist
  at the destination and is preserved). A redaction or file-listing failure
  never publishes unredacted diagnostic data.
* **Permissions/location**: the archive is mode `0600`; by default it is written
  to the repo root, and `C640_SYSREPORT_OUTPUT_DIR` overrides the destination.
* **SGID output directories (pre-coreutils-9.5)**: if the output directory is
  setgid, the inherited setgid bit on the private temp dir is cleared through
  an `O_NOFOLLOW` descriptor via `python3` or `perl` (perl-base ships in base
  Debian/Ubuntu), so systems with coreutils older than 9.5 (e.g. Ubuntu 24.04,
  Debian 12) still work; normal output directories need neither.
* **Collector warnings are warn-only**: missing optional tools, absent sources,
  or empty/partial collector output produce per-section warnings plus a final
  warnings summary, but do not abort an otherwise fully redacted bundle.
* **Redaction honesty**: the success message states that best-effort
  pattern-based redaction rules were applied (successful rule execution, **not
  comprehensive anonymization**). Hostname redaction covers the discovered
  hostname case-insensitively and, when safely derivable, its ordinary
  short/FQDN counterpart; very short derived names (< 6 chars) are skipped to
  avoid over-redaction, and other host aliases may remain. The bundle may still
  contain sensitive data; review before sharing.

`check-s0ix.sh` exits `0` when info mode can assess S0ix (s2idle advertised and
the PMC counter readable) or the suspend test passes; `1` fail, `2` partial,
`3` unavailable, and `64` usage/config error. In `--test-suspend` mode the
SLP_S0 delta is bracketed by samples taken immediately before suspend and
immediately after resume, so the pre-/post-sleep waits are excluded from the
measurement (a small sudo handoff gap remains). Both modes use `sudo` to probe and
read the PMC counter (and may auto-mount debugfs for the default PMC path);
`--test-suspend` additionally requires `rtcwake` (checked in the privileged
sudo environment) and actually suspends the machine via `rtcwake` — see
[power-and-suspend.md](deep-dive/power-and-suspend.md)
for the full exit-code, threshold, environment seam, and privilege model.

> [!NOTE]
> The diagnostic bundle (`c640-diagnostic-*.tar.gz`) is git-ignored to avoid
> leaking serials/PII. Commit **sanitized** evidence here if you want
> verifiable proof in the repository itself.

---

## 🔄 Last Verified

* **Date**: 2026-08-15 (evidence bundle), 2026-08-17 (unit tests re-run),
  2026-08-18 (batch-1 installs + lid-close S3 suspend/resume test +
  fingerprint claim-race fix), 2026-08-19 (system-sleep hook + i915 PSR
  quirk installed & rebooted; lid-cycle fingerprint re-test passed — first
  unlock works, zero resume delay, no retry lines; dark-panel issue
  unresolved, user accepted), 2026-08-23 (EC 90% battery daemon + `c640-ec-sleep.sh`
  zero-window resume hook + standalone `ectool` LPC handshake verified; packaging
  iteration 2 `1.94.10-2` metadata prepared, driver source unchanged),
  2026-08-29 (keyboard backlight sync installed — config-only and CI-smoke only at
  the time; fully verified from 2026-10-31 below),
  2026-10-31 (keyboard top-row mapping revised from post-hwdb `EVIOCGKEY`
  evidence against the standard AT table: hwdb now maps `0x3b`-`0x44`, kernel
  map confirmed via `EVIOCGKEYCODE`, raw `MSC_SCAN` not captured; keyd
  `overloadt2` dual-role Search verified with the uinput
  test and with real-key passive capture; backlight sync installed and
  exercised end-to-end with `--test-blank`, `ScreenSaver.ActiveChanged` and the
  sleep hook),
  2026-11-22 (Phase 6 real S3 acceptance of the keyboard-backlight handoff:
  `rtcwake -m no -s 20` + `systemctl suspend` on systemd 259 / gnome-settings-daemon
  50; locked resume defers and keeps `state=30`, then `loginctl unlock-session 2`
  restores brightness/gsd/UPower to 30 and consumes both handoff files),
  2026-11-23 (sixth through eleventh re-review unit-test re-runs: result-code and fail-closed
  manifest semantics, save-before-blank, single-sample/invalid-state self-heal, manifest field
  validation, pre-mutation rollback gate and rollback safety semantics — required/unknown fail
  closed, absent-target first-backup restore, checked systemctl restores, record-before-change
  group membership, atomic restore without unlink and rc 1 for a missing backup, a cross-process
  manifest lock with unique writer temps, the 0600 root-only holder lock with whole-operation
  serialization, cross-component plugdev ownership, rollback-only PAM restoration, a
  root-controlled lock parent with fd 8 pin and per-call PAM fault injection — current totals
  are in "Current status and unit-test totals" above — no new real-S3 run),
  2026-11-24 (twelfth re-review unit-test re-run: canonical symlink-free manifest-lock trust
  boundary with holder-side `FAILED:canonical` / `FAILED:ancestor` rechecks, stale all-true
  group-record consumption with zero gpasswd, and Debian PAM profile-selection preservation via
  direct line removal — current totals above — no new real-S3 run),
  2026-11-24 (thirteenth re-review unit-test re-run: first-wins PAM
  selection/saved-profile sidecar with `--package` convergence and verified uninstall
  restoration, plus optional per-install `added_by_project` group evidence, including a
  real-tool Ubuntu 24.04 container E2E — current totals above — no new real-S3 run),
  2026-11-24 (fourteenth re-review — this fork: six commits summarized above; rollback suite
  1981 / daemon 460 / hook 84, 0 failures; still no new real-S3 run since 2026-11-22; keyd chord
  `LEFTCTRL` guard now expected, `MSC_SCAN` still inferred),
  2026-11-25 (fifteenth re-review — this fork: five commits summarized above; historical
  totals at that point: rollback suite 2137 / daemon 539 / hook 161, 0 failures; still no new
  real-S3 run since 2026-11-22; 22 PASS keyd live run remains historical, `MSC_SCAN` still
  inferred, Tier 2 not implemented),
  2026-11-25 (sixteenth re-review — this fork: five commits `b572f35`, `a0a8f00`, `fca53c2`,
  `4ac9b8f`, `a4a3fcc` summarized above; historical totals at that point: rollback 2248 /
  daemon 688 / hook 234, 0 failures; local contract check `CONTRACT OK`; 7 workflows green
  at pre-push `2588eb5`, re-run pending after this push; **new selector/root boundary not
  verified by real S3 on the target machine**; 22 PASS keyd live run remains historical,
  Tier 2 not implemented),
  2026-11-26 (seventeenth re-review — this fork: four commits `3adb0b8`, `d9f3acc`,
  `01cc2fa`, `68e7a21` summarized above; **historical totals at that point** rollback 2395 /
  daemon 875 / hook 372, 0 failures; PAM-aware module-path parser with non-fp byte preservation and an
  immediate-vs-converged distinction, fd-pinned 0600 handoff publisher with a new python3
  runtime dependency, per-cycle handoff identity that rejects stale handoffs, and
  common-mode cancellation with a monotonic TTL plus an explicit degraded boundary;
  review-time CI had Backup/Rollback still running, same-SHA 9bba61d later 7/7 green
  (2248/688/234); the pushed HEAD's CI run was authoritative for the four fixes
   (`3adb0b8`..`68e7a21` plus the final-review fixups); **none of the four fixes verified on
  real S3 — pending on the target HP c640**; 22 PASS keyd live run remains historical,
  Tier 2 not implemented),
  2026-11-26 (nineteenth re-review — this fork: four fix commits `14c5c53`, `602acd6`,
  `ce08384`, `45bd76c` plus this documentation sync commit; local totals at that time rollback
  2508 / daemon 976 / hook 398, 0 failures (historical at that point); per-management-group PAM handler stacks with an
  independent libpam oracle and fail-closed unsupported topology, three-column root commit
  marker plus a single-fd byte-exact suspend payload check with a four-column resume flag,
  argsfp/zero-addition preservation with force recovery, and cycle-aware login1 cleanup with
  a no-flag local-state fallback; **review-time CI at `8ba9ddb` was 6 success / 1 failure —
  daemon 875/0, hook 369/3 (H6) in `Validate hwdb, udev & keyd`, Backup/Rollback 2395/0;
  local 372/0 was a stub result, not CI**; only the newly pushed HEAD's CI is authoritative;
  read-only real-machine observation: DMI `Google`/`Dratini`/`HP` board, coreboot
  `MrChromebox-2606.1`, hostname `ubuntu-c640`, kernel `7.0.0-44`, LED node present with
  `max=100`/current `30`, daemon running, installed daemon still at `a03e4a0` (predates all
  four nineteenth-re-review fixes, observed at the time of the read-only audit) and the
  backlight staying on at 30 when the screen blacks out — a known Tier 2
  limitation, not a regression; real S3 / lock-unlock on this HEAD still pending;
  22 PASS keyd live run remains historical, Tier 2 not implemented),
  2026-11-27 (twentieth re-review — this fork: six fix commits `6826932`,
  `0de957e`, `271d34d`, `a428922`, `dd64f9c`, `9ef485b` plus this documentation
  sync commit; six new findings 4 × P1 + 2 × P2, all closed with two independent
  reviewers per stage, falsifiable negative tests and mutations and no relaxed
  assertions; local pre-push totals at the final stage HEAD were rollback 2897 /
  daemon 1027 / hook 450, 0 failures (**historical at that point**, twentieth
  re-review; not current), while the review-time CI at `a1b4d17` was
  7/7 success with daemon 976/0, hook 398/0 and rollback 2541/0 — the pushed
  SHA's own CI is the only acceptance evidence; V2 PAM records with strict
  validation, reverse-caller closure with fail-closed topology, a per-operation
  transaction with three-state drift and full debconf/saved-profile restore,
  one-shot atomic sudo publication with a commit-before version gate, a
  nonblocking bounded root verifier, and pointer/per-cycle generation-owned
  cleanup; **no real S3, locked defer or unlocked restore on this round — merge
  blocker, not push blocker**; 2026-11-22 remains historical for an older hook),
  2026-11-29/30 (twenty-third re-review — this fork: baseline `81be5ff` returned
  REQUEST CHANGES with 4 P1 + 3 P2; six fix commits `f261687`, `2f45740`, `f02ec30`,
  `e44b0ad`, `d2613d4`, `fa9dc97` plus this documentation sync commit; local pre-push
  totals daemon 1084/0, hook 520/0, rollback 3138/0 (**historical at that point**,
  twenty-third re-review; not current) — the rollback total from the
  root-only txn stage, alongside the real PAM helper CI pass at the baseline — while
  CI at `81be5ff` was 6/7 (MD013 job `141273082993`, `docs/verification.md:152`,
  181 > 120) and `6f6c9a2` was 7/7 after the line wrap and network-timeout job
  reruns; **only the final pushed SHA's own CI is acceptance evidence**; alias
  identity with unresolved-end rejection, a bounded nonblocking pointer reader,
  compare-and-create restore for a missing original, a product-owned convergence
  witness with version-record ownership, root-only txn snapshots and a
  generation-bound cycle-begin fence; **no real S3, locked defer or unlocked
  restore on this HEAD — merge blocker, not push blocker**; 2026-11-22 remains
  historical for an older hook),
  2026-12-12 (issue #69 keyboard backlight idle-dim following — branch
  `fix/kbd-backlight-tier2-dim-69`: four stage commits `c5a5f97` fix(keyboard):
  verify backlight writes against physical sysfs value (#69), `bb78c65`
  feat(keyboard): track idle-dim as sampler observer (#69), `c8c897c`
  feat(keyboard): correct idle-dim brightness when gsd desyncs (#69), `ac2c703`
  feat(keyboard): converge suspend handoff and bound dim freeze (#69), plus this
  documentation sync (including the daemon `--check` `ttl_ticks=` display field);
  daemon 1708 passed / sleep-hook 579 passed, 0 failed — local
  stub suites, not real-hardware evidence; idle-dim following is implemented but
  opt-in `C640_KBD_ENABLE_IDLE_DIM=1`, default remains `0` pending stage-5
  real-machine verification — no claim of default enablement or on-device
  verification)
* **OS / kernel**: Ubuntu 26.04 LTS; `7.0.0-38-generic` for the 2026-10-31
  keyboard/backlight session, `7.0.0-29-generic` for the 2026-08 evidence bundle
* **Firmware**: MrChromebox `2606.1`
* **Hardware**: HP Pro c640 Chromebook (`dratini`/`hatch`)

### Issue #69 stage 5a real-machine verification — 2026-12-12 (retry2, HEAD `283fb00`)

This round follows the stage-4 entry in "Last Verified" above and supersedes its
"pending stage-5" todo for opt-in verification only. The stage-4 entry is unchanged.
The default remains `0`; flipping the default is stage 5b and was not done here.

* **Environment:** this machine (HP Pro c640 `Dratini`, as recorded above), GNOME
  on Wayland, `idle-dim=true`, `idle-delay=300`, `idle-brightness=30`.
  The daemon ran with the drop-in `C640_KBD_ENABLE_IDLE_DIM=1` (opt-in verification,
  not the default).
* **Iteration history (honest record):** attempt 1 hit a gsettings schema error
  (fixed by `46f516e`); attempt 2 hit the dim-entry race (fixed by `283fb00`);
  this round is attempt 3 (`stage5-retry2`, HEAD `283fb00`).
* **Method and limits:** `ResetIdletime` is unavailable (`MUTTER_DEBUG_RESET_IDLETIME`
  must be set), so activity was injected with evdev uinput `REL_X`/`REL_Y` mouse
  events; a lone Shift keypress does not reset idletime. The wake protocol injects
  mouse activity first (idletime 315440→3 ms, ScreenSaver still `true`), then calls
  `SetActive(false)`. This is equivalent to a real password unlock only at the
  IdleMonitor-reset and ScreenSaver-inactive signal level; the authentication /
  login-screen flow was not covered.
* **Cycle 1 (dim → blank → wake):** the effective clean start is about
  02:44:05–06 (±1 s). Before that, from 02:37:56 to 02:44:06, idletime fell below
  5000 ms 36 times, all with `prev < 10000 ms`; none met the formal RESET criterion
  (`prev≥10000 ms` falling to `<5000 ms`), so the formal RESET count is 0. The
  evdev evidence directly covers only the 02:43:22–43 sub-window (physical BT
  mouse / keyd activity); the rest is inferred from the CSV pattern. At 02:46:36
  the journal logged `entered: threshold=150s idletime=150093ms pre_dim=50` plus the
  entry-fix line (`captured dimmed value 30, using last-user pre_dim 50`); the CSV
  dim file was `50 dim`, keyboard sysfs was 30 (gsd wrote first; the daemon did not
  corrective-write), and last-user stayed 50. At 02:49:16 ScreenSaver was `true`,
  keyboard sysfs was 0, and the journal logged `saved brightness 50`. After wake
  the journal logged `restoring brightness 50`; in the following 40 s window the
  8 samples at 5 s intervals (first-to-last span 35 s) and the window-end snapshot
  were all 50. This is sampled evidence, not continuous monitoring. After `50 exit`,
  the dim file was first seen `ABSENT` in the 02:49:34 row; the disappearance time
  can only be bounded to the interval between the neighbouring samples. The journal
  also contains one `[WARN] discarding invalid saved brightness ''` line at 02:49:24
  and duplicate ScreenSaver-handler trigger lines; the outcome was benign, the
  lines are disclosed here, and the handler race was not investigated further.
* **Cycle 2 (dim → mouse undim):** dim recorded `50 dim` (at 02:52:43 the CSV row
  in the same second still showed `dim=ABSENT`; the journal entry lines show
  brightness already at 30 (`captured dimmed value 30`, `entered … pre_dim=50`);
  `50 dim` appears at the next tick, so the ordering resolution is insufficient).
  After the mouse undim every sample point
  was 50; the dim file was first seen `ABSENT` in the 02:52:58 row, with the
  disappearance bounded to the interval between the neighbouring samples, as in
  cycle 1.
* **Restore path (kept separate):** cycle 1 daemon `restoring brightness 50` is
  proven by the journal; which of gsd/daemon wrote first is not verified. Cycle 2
  gsd-first is inferred from the code path and the absence of a corrective log, not
  from direct gsd log evidence.
* **Not verified:** daemon dim corrective and exit-restore corrective (not triggered
  on this machine; covered by unit tests), real-machine suspend (not done), the full
  real password-unlock path, and other `pre_dim` values/scenarios (one cycle each
  on this single machine).
* **Journal excerpt limit:** the journal evidence is a 15-line extract; the full
  and filtered extracts are identical and the capture window was not recorded, so
  "no corrective" rests on that extract plus the `phys == target` logic.

### Issue #69 stage 5b — idle-dim enabled by default — 2026-12-12 (this commit)

* **Change:** this commit flips the `C640_KBD_ENABLE_IDLE_DIM` default from
  `0` to `1` (the daemon's source-time default, its `print_help` text, and
  the service unit's drop-in comment, which now documents the opt-out). No
  other behaviour changes: the evaluator, the corrective paths and the
  unknown-TTL freeze are untouched, and `C640_KBD_ENABLE_IDLEMONITOR` still
  defaults to `0`. To opt out, add a drop-in
  `Environment=C640_KBD_ENABLE_IDLE_DIM=0` under
  `/etc/systemd/user/c640-kbd-backlight-sync.service.d/override.conf` and
  restart the user service.
* **Basis and supersession:** the opt-in real-machine verification of
  2026-12-12 (stage 5a round above). That round's "the default remains `0`"
  wording was accurate when written and is superseded by this flip only;
  the stage-4 entry and the rest of the stage-5a round are unchanged.
* **Tests:** daemon suite 1723 passed / sleep-hook suite 579 passed,
  0 failed (local stub suites; the daemon count includes the new stage-5b
  default case, which runs `--check` in a child process with
  `C640_KBD_ENABLE_IDLE_DIM` unset and asserts `Idle dim enabled: 1`).
  Installation and real-machine re-verification of the new default were not
  done in this round; they follow review.

### Issue #69 stage5-final real-machine re-verification — 2026-12-12 (HEAD at time of writing: `f1c94f2` enforcer + this commit)

* **Supersession (narrow):** this addendum supersedes only the stage-5b
  round's closing point that installation and real-machine re-verification
  of the new default were not done, and the stage-5a round's opt-in-only
  evidence point (the default-enabled install is now the verified state).
  The stage-4, stage-5a and stage-5b texts above are unchanged.
* **Changes since stage 5b:** `f1c94f2` adds the blank enforcer (on every
  sampler tick, an explicit ScreenSaver `active` plus a sysfs-first
  physical brightness that is non-zero arms `guard_blank`, which
  revalidates at +0.25s/+1.0s before forcing 0) and makes the guard's
  physical read sysfs-first. This commit makes the dim-entry capture
  sysfs-first the same way (`_dim_physical_brightness`, falling back to
  the `get_brightness` chain only when sysfs yields no numeric value), so
  a stale UPower cache of 0 can no longer poison `pre_dim` when the
  physical LED is lit; the entry correction rule itself is unchanged
  (capture == idle target and a differing valid last-user then wins).
  New IDIM-R8(i)/(ii) cases pin both directions, and the IDIM-3/5c/5f/6/7/8
  entry fixtures now also set the fake sysfs value to the live value their
  assertions already assumed (assertion values unchanged).
* **Historical installed default-enabled state (checked at `4843a4b`):**
  the daemon at that revision (including its entry sysfs-first fix; md5 `ff79af42139d74d3de2bbbb6aea30610`)
  was installed to
  `/usr/local/bin/c640-kbd-backlight-sync` matching the repo file at `4843a4b`, not the later integrated changes (at
  the `f1c94f2` verification HEAD the installed md5 was
  `3385bde924e61034039ff1b0dada7fbf`); the test drop-in was removed
  (service `Environment=` empty, no `override.conf`),
  `systemctl --global is-enabled` and `--user is-enabled` both report
  `enabled`, `--check` with no env override reports
  `Idle dim enabled: 1`, and the user service is `active` with journal
  `IdleDim=1`.
* **Main cycle (t0 03:56:55 +0800):** mouse injection took idletime
  9798→658 ms; the formal RESET count before blank was 0 (formal criterion:
  `prev>=10000 ms` falling to `<5000 ms`; the wait segment is monotonic,
  and the only sub-5000 rows are the t0 row and the first post-wake row).
  At 03:59:29 the journal logged `idle-dim entry: captured dimmed value
  30, using last-user pre_dim 50` and `idle-dim entered:
  threshold=150s idletime=153934ms pre_dim=50`; the CSV first showed
  `50 dim` at epoch 1797019170.8. The blank row at epoch 1797019325.8 had
  `ss=true`, keyboard sysfs 0, and the journal logged `saved brightness 50`.
* **External write-back:** at epoch 1797019335.851 (blank +10.09s) the
  current user (uid 1000, `plugdev`, no sudo) ran
  `printf '50\n' > /sys/class/leds/chromeos::kbd_backlight/brightness`
  (pre 0 → post 50, rc=0). The only CSV row with keyboard 50 while
  `ss=true` is epoch 1797019336.0 (gsd 0 / UPower 50 on that row).
* **Forced back off (two clocks, stated separately):** journal
  second-resolution: 04:02:17 `blank enforcer` arming plus the guard's
  `+0.25s forcing 0` (and its UPower forcing line), about 1.15–2.15s
  after the write-back. CSV sampling clock: the +0.10s row still read
  50 and the first row back at 0 is epoch 1797019340.952 (write-back
  +5.10s at summary precision), so the return to 0 is ≤ about 5.1s as a
  sampling upper bound and the ≤12s assertion holds on both clocks. The
  four 0 rows after that span 15.002s from first to last — sampling
  evidence, not continuous monitoring.
* **Wake (one ordering deviation, recorded as such):** after the mouse
  injection idletime was 349ms but ScreenSaver was already `false` (the
  mouse activity itself unblanked, unlike the baseline/retry2 order in
  this run's baseline and in stage 5a), so that narrow "still active"
  assertion is a deviation, not a PASS; the subsequent
  `SetActive(false)` returned rc=0. The journal then logged
  `restoring brightness 50` at 04:02:42 with `idle-dim exiting` /
  `idle-dim exited`; all 8 post-wake CSV rows were 50 with `last=50`;
  the dim file was first seen `ABSENT` at epoch 1797019368.7, so its
  disappearance is bounded to the interval after the previous row
  (epoch 1797019363.7, still `50 exit`) and up to that first ABSENT row.
* **Contamination disclosure (retained):** another suite (top-level
  PID 267389, `.r70p7-full.sh`) was still running after a 3-minute
  pre-check poll (03:53:10–03:56:16) and continued; its log mtime
  04:02:17.231 falls in the same second as the enforcer journal lines
  and its tail records `FULLSUITE2_EXIT=1`. This round's write-back has
  independent epoch/CSV/journal evidence, but because it shares that
  second with the other suite's end, no clean-environment or
  sub-second causal-order claim is made.
* **Not verified / disclosed transients:** dim corrective and exit-restore
  corrective (not triggered this round), real-machine suspend, the full
  real password-unlock path, and other `pre_dim` values/scenarios remain
  unverified; a baseline-period enforcer transient at 03:56:44–46
  (the whole journal contains 2 `blank enforcer` lines: that one and
  the 1 in the main window) and two `discarding invalid saved
  brightness ''` WARN lines are disclosed here with benign outcomes.
* **Tests (rerun this round, after this commit's fix):** daemon suite
  1764 passed / sleep-hook suite 579 passed, 0 failed (local stub
  suites). The stage-5b round's 1723 remains the `59c7a82`-era count
  and is not retroactively changed.
