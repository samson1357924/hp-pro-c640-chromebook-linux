[English](README.md) | [繁體中文](README.zh-TW.md)

# HP Pro c640 Chromebook (Google Dratini) Linux: The Complete Pitfall-Avoidance Guide and Hardware Enablement Plan

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Platform: ChromeOS / Linux](https://img.shields.io/badge/Platform-Chromebook%20Linux-green.svg)](docs/COMPATIBILITY.md)
[![Hardware: Google Dratini / Hatch](https://img.shields.io/badge/Hardware-Google%20Dratini%20(Comet%20Lake)-orange.svg)](docs/COMPATIBILITY.md)
[![Docs: GitHub Pages](https://github.com/samson1357924/hp-pro-c640-chromebook-linux/actions/workflows/pages.yml/badge.svg)](https://samson1357924.github.io/hp-pro-c640-chromebook-linux/)

This project provides a complete Linux hardware enablement plan for the **HP
Pro c640 Chromebook** (Google Board: **`dratini`** / Baseboard: **`hatch`** /
Intel 10th Gen Comet Lake-U), including driver patches, cross-distribution
automated installation scripts, and a comprehensive guide to avoiding pitfalls.

---

## 💻 Device Specifications

* **Model**: [HP Pro c640 Chromebook](https://support.hp.com/hk-zh/product/product-specs/hp-pro-c640-chromebook/33298399)
* **Board Codename**: Google `dratini` (Baseboard: `hatch`)
* **Processor**: Intel 10th Gen Core i3/i5/i7 (Comet Lake-U: i3-10110U, i5-10210U, i5-10310U, i7-10610U)
* **Fingerprint Reader**: Fingerprint Cards FPC1025 (ChromeOS Match-on-Chip via `/dev/cros_fp`)
* **Audio System**: Intel Comet Lake cAVS SOF DSP (`snd_sof_pci_intel_cnl`) + Realtek RT5682 + Maxim MAX98357A
* **Firmware**: MrChromebox UEFI Full ROM / Coreboot

---

## 📊 Hardware Status

| Hardware Component | Status | Driver / Solution | Notes & Support Level |
| :--- | :---: | :--- | :--- |
| **Fingerprint** | 🟢 **Working** | `crfpmoc` (custom `libfprint` MoC driver) | Lock-screen unlock and `sudo` PAM authorization verified on this device. **GDM cold-boot login still requires the user password** (GNOME keyring decrypts on first login); see [VERIFICATION.md](docs/verification.md). |
| **Stereo Speakers & Microphone (Audio)** | 🟢 **Speakers & mic working** | Intel SOF DSP + ALSA UCM2 / PipeWire | Speakers (PCM 5), headphones (PCM 0), dual-microphone split working. **Headphone auto-switch on plug/unplug not captured in evidence** — see [VERIFICATION.md](docs/verification.md). |
| **Wi-Fi 6 & Bluetooth 5.0** | ⚠️ **Driver bound** | Intel AX201 (`iwlwifi` / `btusb`) | Drivers bind out of the box; **WPA3/throughput not yet measured** on this device (see [VERIFICATION.md](docs/verification.md)). |
| **Touchscreen & Touchpad** | ⚠️ **Driver bound** | `i2c_hid` / `elan_i2c` | Modules present; **gesture/palm-rejection functional test not captured** (see [VERIFICATION.md](docs/verification.md)). |
| **Intel UHD Display & Hardware Decoding** | ⚠️ **Driver bound** | `i915` (Wayland / X11) | Display works out of the box; **VA-API 4K 60fps hardware decode not yet measured** (see [VERIFICATION.md](docs/verification.md)). |
| **Keyboard Backlight & Top-Row Function Keys** | 🟢 **Top-row + dual-role + backlight verified** | `cros_ec` + `udev hwdb` / `keyd` + `c640-kbd-backlight-sync` daemon (user service + system-sleep) | Top-row media keys via hwdb (AT scancodes `0x3b`-`0x44` inferred from post-hwdb `EVIOCGKEY` against the standard AT table; kernel map confirmed via `EVIOCGKEYCODE`, raw `MSC_SCAN` not captured — confirming it requires `--scan` after stopping keyd) and Super+TopRow F1-F10 via keyd. 2026-10-31: virtual uinput test PASS (tap=CapsLock, lone hold=bare Super with no `LEFTCTRL` guard, all ten F1-F10 with the `[meta:M]` layer's `LEFTCTRL` chord guard expected, all ten media keys) plus passive capture of real key presses (GNOME overview opened; brightness/volume/mute changed); backlight 0↔restore on `ScreenSaver.ActiveChanged` and `--test-blank`, sysfs `0660 root:plugdev` (no sudo), sleep hook publishes S3 handoff files only for a single active local graphical session (uid from `Session.User` / `User=<uid>` from `loginctl show-session`, never a session `UID=`; alphanumeric session IDs accepted), with the fd-pinned inline-`python3` handoff publisher (dir-fd `os.rename`, no `cp` fallback) and per-cycle token/inode binding; the thawed user daemon performs the restore. The full S3 freeze/thaw observed 2026-11-22 (`rtcwake` + `systemctl suspend`) is **historical evidence from the old hook** — the current HEAD's selector/root boundary **and the nineteenth-re-review fixes** (per-group PAM model, payload binding, argsfp/recovery, cycle-aware login1 cleanup) are **pending on the target machine / not hardware-verified**. On this host the installed daemon matches `a03e4a0`, which predates all four nineteenth-re-review fixes (observed at the time of the read-only audit), and the backlight staying on when the screen blacks out is a known **Tier 2** limitation, not a regression; manual lid-close remains a supplementary to-test. See [VERIFICATION.md](docs/verification.md). |
| **EC Battery Protection & Fan Control** | 🟢 **Working** | ChromeOS EC LPC (`c640-ec-control` + `c640-battery-limit`) | 90% limit daemon with 0 mA AC bypass, S3 sleep resume hook, fan silent mode. |
| **Sleep/Resume** | 🟢 **S3 lid cycle verified** | ACPI S3 `deep` (default) + `s2idle` | Real lid-close S3 suspend/resume cycle verified 2026-08-18 (zero errors). **Key/fingerprint wake untested**; known issue: panel stays dark on lid open until a keypress (see [VERIFICATION.md](docs/verification.md)). |
| **Dual Type-C Output & Fast Charging** | ⚠️ **Charging works** | USB-PD + DP 1.2 Alt Mode | PD charging nodes present; **external display via Type-C not yet verified** (see [VERIFICATION.md](docs/verification.md)). |

---

## 🚀 Quick Start

### 1. One-Click Fully Automated Installation (Unified Master CLI)

```bash
git clone https://github.com/samson1357924/hp-pro-c640-chromebook-linux.git ~/projects/hp-pro-c640-chromebook-linux
cd ~/projects/hp-pro-c640-chromebook-linux
chmod +x setup.sh
./setup.sh --all
```

### 2. Common CLI Commands

| Requirement | Command |
| :--- | :--- |
| **Install keyboard, audio, fingerprint and power, then run the hardware check** | `./setup.sh --all` |
| **Install EC utilities separately** | `./setup.sh --ec` |
| **Install audio UCM configuration only** | `./setup.sh --audio` (or `./audio/install-audio.sh`) |
| **Install fingerprint driver and PAM (Hybrid A+C)** | `./setup.sh --fingerprint` (or `./fingerprint/install-fingerprint.sh`) |
| **Force compile fingerprint driver from source (Plan A)** | `./setup.sh --source` (or `./fingerprint/install-fingerprint.sh --source`) |
| **Clean pre-existing /usr/local libfprint artifacts on source install (explicit opt-in)** — by default a source install refuses (deletes nothing) when /usr/local libfprint conflicts exist; with `--clean-local-libfprint` they are backed up first (rollback-restorable), then removed | `./setup.sh --source --clean-local-libfprint` (or `./fingerprint/install-fingerprint.sh --source --clean-local-libfprint`) |
| **Install top-row keyboard mapping + backlight sync** | `./setup.sh --keyboard` (or `./keyboard/install-keyboard.sh`, add `--with-keyd` for Search dual-role) |
| **Run system hardware comprehensive diagnostics** | `./setup.sh --check` (or `./scripts/detect-hardware.sh`) |
| **Generate redacted diagnostic bundle** | `./scripts/sysreport.sh` — writes `c640-diagnostic-*.tar.gz` (default repo root; `C640_SYSREPORT_OUTPUT_DIR` overrides destination); fail-closed (non-zero exit and no archive on redaction, listing, or definite publish failure; unverifiable post-rename outcome is reported as unverified and may leave an archive at the destination); best-effort pattern redaction, not guaranteed anonymization (review before sharing) |
| **Check S0ix Modern Standby / run suspend diagnostic** | `./scripts/check-s0ix.sh` (info mode: never suspends; uses sudo for PMC reads and may auto-mount debugfs) or `./scripts/check-s0ix.sh --test-suspend` (additionally runs `rtcwake` freeze suspend; requires sudo and debugfs; threshold is 70% of configured suspend duration; exit codes: `0` pass/assessable, `1` fail, `2` partial, `3` unavailable, `64` usage/config error) |
| **Preview mode (managed files unchanged, run log still written)** | `./setup.sh --all --dry-run` |
| **One-click uninstall and system restore** | `./setup.sh --uninstall` |

---

## 📚 Documentation Suite

* ✅ **[VERIFICATION.md (Tested vs Untested)](docs/verification.md)**: What was
  **actually tested** on a real HP Pro c640 (with exact versions) vs config-only
  items — read before trusting any "100% working" claim.
* 🚀 **[QUICKSTART.md (Getting Started)](docs/QUICKSTART.md)**: quick enablement flow and commands.
* 📊 **[COMPATIBILITY.md (Hardware Compatibility)](docs/COMPATIBILITY.md)**: Detailed chip specifications and kernel requirements.
* 🔧 **[FIRMWARE.md (Firmware Flashing & Recovery)](docs/FIRMWARE.md)**:
  MrChromebox UEFI flashing, **disconnecting the battery cable to remove the
  Cr50 hardware write-protect (HW WP)**, and steps to restore ChromeOS.
* 🛠️ **[TROUBLESHOOTING.md (Troubleshooting & Pitfall FAQ)](docs/TROUBLESHOOTING.md)**:
  Reference table for the sixteen most common faults and how to avoid them (Dummy
  Output, Intel ME enablement requirements, S0ix power tuning, keyboard backlight sync, etc.).
* 🔄 **[UNINSTALL.md (System Recovery & Uninstall)](docs/UNINSTALL.md)**: Backup/restore mechanism and native package restoration.
* **Current contract (19th re-review):** the sleep hook and daemon must be deployed from
  the same package — the root marker is `<token> <dev:ino> <value>` (3 columns; legacy
  2-column markers fail closed) and the resume flag is
  `<token> <epoch> <action> <committed_value>` (4 columns; legacy 3-column flags stay
  readable). `python3` is a runtime dependency. New fail-closed messages and the
  per-group PAM / `argsfp` refusals are documented in
  [COMPATIBILITY.md](docs/COMPATIBILITY.md) and
  [TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md).

### 🔬 Deep Dive

* 🖐️ **[ChromeOS Match-on-Chip Fingerprint Driver Architecture](docs/deep-dive/cros-fp-moc-driver.md)**:
  EC communication protocol, 50ms state-machine polling, and TPM key security.
* 🔊 **[Intel SOF DSP and ALSA UCM2 Audio Topology](docs/deep-dive/intel-sof-ucm-audio.md)**:
  PCM mapping, Phantom Jack analysis, and PipeWire routing.
* 🔋 **[S0ix Sleep Mode and Power Management](docs/deep-dive/power-and-suspend.md)**:
  ASPM power saving and Wi-Fi WoWLAN power consumption optimization.

### 🐧 Distro Guides

* [Ubuntu & Debian Configuration Guide](docs/distros/ubuntu-debian.md)
* [Fedora & Silverblue Configuration Guide](docs/distros/fedora.md)
* [Arch Linux & EndeavourOS Configuration Guide (including PKGBUILD)](docs/distros/arch-linux.md)
* [openSUSE Tumbleweed Configuration Guide](docs/distros/opensuse.md)
* [NixOS Declarative Configuration Guide](docs/distros/nixos.md)

---

## 🧩 Core Feature Modules

### 🖐️ Fingerprint Module (`fingerprint/`)

The HP Pro c640 is equipped with an FPC1025 Match-on-Chip sensor that
communicates through the ChromeOS EC controller (`/dev/cros_fp`). This project
integrates the deeply audited and fixed **`crfpmoc`** driver with a **Hybrid A+C Architecture**:

* **Hybrid Fast Installation**: Automatically installs prebuilt native
  packages (`.deb`, `.rpm`, `.pkg.tar.zst`) from GitHub Releases; falls
  back to source compilation (Plan A) when offline, only when the package
  is proven absent and no candidate/dependency transaction was attempted.
* Uses 50ms-delay state-machine polling to fully resolve the epoll starvation
  issue caused by the missing interrupt in the Linux kernel.
* Weak-pointer memory guarding to eliminate Use-After-Free hazards.
* `/var/lib/fprint/crfpmoc.key` independent random encryption seed (permissions `0600`).
* Provides Debian `.deb`, Arch PKGBUILD, RPM Spec, and standalone source packaging.

### 🔊 Audio Subsystem (`audio/`)

Comet Lake SOF DSP audio is fully enabled through the ALSA UCM2 topology:

* Built-in stereo speakers: PCM 5 (`max98357a`).
* 3.5mm headphone jack: PCM 0 (`rt5682`), with automatic plug/unplug switching.
* Digital microphone array: PCM 1 (DMIC Split split into two channels).
* Provides the PipeWire ACP Phantom Jack fix patch ([patches/acp-phantom-jack.patch](audio/patches/acp-phantom-jack.patch)).

### ⌨️ Top-Row Keyboard Mapping (`keyboard/`)

* **Option A (recommended by default)**: `systemd-hwdb` kernel-level mapping,
  zero resource consumption, supports TTY, X11 and Wayland.
* **Option B (advanced dual-mode)**: Installs and verifies a `keyd` configuration
  ([keyboard/keyd/cros.conf](keyboard/keyd/cros.conf)) supporting the Search
  key "short-press CapsLock, long-press Super", and holding Super converts the
  top row into standard F1-F10. By default Search+Backspace emits forward
  Delete (`--backspace-delete=search`); `--backspace-delete=alt` moves that
  chord to **LeftAlt**+Backspace (RightAlt/AltGr unchanged; replaces the
  conventional LeftAlt+Backspace word-delete — see
  [keyboard/README.md](keyboard/README.md)). Backspace-delete live-verified
  2026-12-10 on keyd 2.5.0-5 (see [docs/verification.md](docs/verification.md));
  the 2026-10-31 verification that follows covers the dual-role mapping.
  Installed and verified 2026-10-31: the virtual
  uinput test passes (`keyboard/tests/keyd-dualrole-uinput.py`), and a passive
  capture of real key presses (`capture-keyd-output.py`) confirmed the
  GNOME overview opens on a lone hold and that brightness/volume/mute respond.

### 🔋 ChromeOS EC Control & Battery Protection (`ec/`)

Direct hardware interface with the ChromeOS Embedded Controller via `/dev/cros_ec`:

* **90% Battery Protection Daemon**: Continuous fail-safe protection using hardware AC bypass
  (`idle` mode, 0 mA draw).
* **Zero-Window Sleep Protection**: Dedicated `systemd-sleep` resume hook guarantees zero-window
  protection across S3 deep sleep.
* **EC Dashboard & Thermal Control**: Real-time monitoring of battery health, fan RPM, 3 motherboard
  thermistors, and zero-RPM fan silent mode.

---

## 🙏 Acknowledgements & Credits

Special thanks to the following open-source projects, contributors and
communities that laid the foundation for cross-platform ChromeOS and Linux
hardware support:

* **Abhinav Baid**: Original author of the
  `crfpmoc` (ChromeOS Match-on-Chip) libfprint driver.
* **Felix Niederer**: Early maintenance and
  architecture contributions to the `crfpmoc` driver.
* **Michael Evans**: Protocol extension and multi-version fix contributions.
* **[Marco Trevisan (Treviño)](https://github.com/3v1n0)** and the
  **[libfprint / freedesktop.org](https://gitlab.freedesktop.org/libfprint/libfprint)**
  team: A powerful and robust Linux biometric driver framework.
* **[MrChromebox](https://mrchromebox.tech/)** and the
  **[Chrultrabook Project](https://chrultrabook.com/)** community: Outstanding
  Coreboot / UEFI Full ROM firmware and Chromebook Linux community support.
* **[WeirdTreeThing](https://github.com/WeirdTreeThing)**: Maintainer of Chromebook Linux Audio UCM configurations.
* **[ChromiumOS Embedded Controller (EC) Team](https://chromium.googlesource.com/chromiumos/platform/ec/)**:
  The open-source ChromeOS EC Host Commands and FPMCU protocol specification.

---

## 📜 License & Compliance

This project follows [REUSE Specification 3.3](https://reuse.software/) and the
[SPDX standard](https://spdx.dev/) to implement rigorous mixed-license
management:

| Component Module | Applicable Path | License (SPDX) | Full License Text |
| :--- | :--- | :--- | :--- |
| **Master scripts and tools** | `setup.sh`, `scripts/`, `lib/`, `power/`, `ec/` | **MIT License** | [`LICENSES/MIT.txt`](LICENSES/MIT.txt) |
| **Fingerprint driver and tests** | `fingerprint/driver/`, `fingerprint/tests/` | **LGPL-2.1-or-later** | [`LICENSES/LGPL-2.1-or-later.txt`](LICENSES/LGPL-2.1-or-later.txt) / [`COPYING.LGPL`](COPYING.LGPL) |
| **Audio UCM topology configuration** | `audio/ucm/` | **BSD-3-Clause** | [`LICENSES/BSD-3-Clause.txt`](LICENSES/BSD-3-Clause.txt) |
| **Hardware key database and documentation** | `keyboard/90-*.hwdb`, `docs/` | **CC0-1.0 / MIT** | [`LICENSES/CC0-1.0.txt`](LICENSES/CC0-1.0.txt) |

> [!NOTE]
> Please refer to [**`CREDITS.md`**](CREDITS.md) for the copyright statements
> of the upstream authors (Abhinav Baid, WeirdTreeThing, Marco Trevisan, ALSA
> Project, ChromiumOS Authors), the acknowledgement list, and the records of
> derivative modifications.
