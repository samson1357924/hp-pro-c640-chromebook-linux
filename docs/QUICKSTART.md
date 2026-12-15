# 🚀 Quick Start Guide

This guide walks you through all the hardware driver configuration on your
**HP Pro c640 Chromebook** (Google `dratini` / `hatch`) in a few minutes (fingerprint build takes longer).

---

## ⚡ One-Liner Setup

Copy and run the following commands to automatically install the top-row
keyboard mapping, ALSA UCM2 audio configuration and the `crfpmoc` fingerprint
driver:

```bash
git clone https://github.com/samson1357924/hp-pro-c640-chromebook-linux.git ~/projects/hp-pro-c640-chromebook-linux
cd ~/projects/hp-pro-c640-chromebook-linux
chmod +x setup.sh
./setup.sh --all
```

---

## 🧭 Common Commands Overview

| Purpose | Command |
| :--- | :--- |
| **Full one-click installation** | `./setup.sh --all` |
| **Install only the audio UCM configuration** | `./setup.sh --audio` or `./audio/install-audio.sh` |
| **Install only the fingerprint driver and PAM** | `./setup.sh --fingerprint` or `./fingerprint/install-fingerprint.sh` |
| **Install only the keyboard top-row mapping + backlight sync** | `./setup.sh --keyboard` or `./keyboard/install-keyboard.sh` (add `--with-keyd` for Search tap=CapsLock hold=Super) |
| **Install only the power management tweaks** | `./power/install-power.sh` |
| **Enable the 90% battery protection service** | `./ec/install-ec.sh --enable-battery-limit` |
| **Comprehensive hardware diagnostics** | `./setup.sh --check` or `./scripts/detect-hardware.sh` |
| **Preview all changes (dry-run)** | `./setup.sh --all --dry-run` |
| **One-click uninstall and rollback** | `./setup.sh --uninstall` |

---

## 🖐️ Fingerprint Enrollment

After installation, enroll your fingerprint with the standard `fprintd` tool:

```bash
# 1. Enroll the default finger (right index finger)
fprintd-enroll "$USER"

# 2. Verify the fingerprint
fprintd-verify "$USER"

# 3. Test sudo authentication (use -k to clear the existing sudo cache)
sudo -k && sudo whoami
```

---

## 🔊 Test Audio Immediately

```bash
# Test stereo speaker output (speaker-test/aplay come from alsa-utils; wpctl ships with wireplumber)
speaker-test -c 2 -t wav

# Check the current audio device status
wpctl status
```

---

## 🔋 Check EC & Battery Protection

```bash
# Inspect complete EC health dashboard
c640-ec-control status

# Set battery limit to 90% (with automatic AC bypass)
c640-ec-control battery-limit 90

# Quiet typing fan silent mode
c640-ec-control fan-silent
```

> **Result contract for the `c640-ec-control` write commands**
> (`battery-*`, `fan-*`, `kblight`): exit `0` is DONE, `1` is failed
> and `2` is unsupported; a `RESULT: failed ...` /
> `RESULT: unsupported ...` detail line is printed to stderr on
> `1`/`2`. When sysfs `charge_behaviour` applies, battery DONE
> requires the final read-back to match the request — the state is
> **verified** only on that final read-back. An ectool-only DONE
> (and any fan DONE, which has no EC read-back) means ectool
> **accepted** the command with the hardware state unverified, and
> the success wording says so. If a sensor reading needed for the
> decision (AC online, or capacity while on AC) is unknown or
> unreadable, the command refuses to write at all and returns `2`
> instead of guessing. Two long-/short-lived exceptions: the
> `battery-daemon` polls are quiet (no per-poll `RESULT:` line — only
> transition degraded/recovery lines), and its SIGTERM/SIGINT exit trap
> reports a failed restore via error/degraded logs but deliberately
> exits `0`; the system-sleep hook wrapper (`c640-ec-sleep.sh post`)
> always exits `0`, logging a degraded line only when the resume
> `battery-eval` fails or the control binary is missing/not executable
> and staying silent on success, so resume never fails. The post hook
> uses a Python subprocess session to bound `battery-eval 90` to 2 seconds
> and kill its process group on timeout, then bounds degraded logging to 1 second;
> if Python 3 is unavailable, it skips the evaluation and logs a
> degraded outcome. A timeout or failed read-back can occur after a
> write. The charge mode remains unverified until the next successful
> check. The hook does not retry. A running daemon retries on its next poll. The
> one-shot `battery-limit 90` command evaluates once and exits: it does
> not install or start the daemon, and does not promise ongoing
> enforcement. Use `./ec/install-ec.sh --enable-battery-limit` for the
> boot/resume service and ongoing daemon enforcement. Separately, the enable step
> of `./ec/install-ec.sh --enable-battery-limit` refuses rc 1 before
> any write *within that step* if the checkout's unit or sleep-hook
> source is missing or unreadable — but a combined invocation installs
> the EC tools (binary, runtime libraries, udev rule) first, so those
> writes stand when the enable step then refuses.

---

## 📖 What's Next

* Running into any problems? See the [Troubleshooting & Pitfall FAQ (TROUBLESHOOTING.md)](TROUBLESHOOTING.md).
* Want to learn about MrChromebox flashing and hardware write-protection
  removal? See the [Firmware Flashing & Recovery Guide (FIRMWARE.md)](FIRMWARE.md).
* Using a specific distro (Fedora/Arch/NixOS)? See the [distro-specific guides (distros/)](distros/ubuntu-debian.md).
