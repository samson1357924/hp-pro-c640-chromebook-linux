# 🔬 Deep Dive: S0ix Sleep, ASPM Power Saving, and Power Management

This article provides an in-depth analysis of the **HP Pro c640 Chromebook**
(Comet Lake-U / `dratini`) S0ix Modern Standby mechanism, suspend power tuning,
and wake event management under Linux.

---

## 1. s2idle (S0ix) vs S3 (Deep Sleep)

On this machine (Ubuntu, kernel 7.0) **both** suspend modes are advertised by
the firmware, and the default is **S3 deep sleep**:

```bash
cat /sys/power/mem_sleep
# Output on the Dratini with the current firmware: s2idle [deep]
```

The bracket marks the current default. A recent suspend cycle confirms deep
sleep is actually used and functional:

```text
PM: suspend entry (deep)
```

This contradicts the older assumption that Coreboot / MrChromebox UEFI
firmware only exposes s2idle: check `/sys/power/mem_sleep` on your own
installation instead of assuming, because the available modes depend on the
exact firmware build and kernel.

The two modes differ as follows:

* **S3 (`deep`)**: the platform performs a true system sleep (SPM
  transitions, memory kept in self-refresh). Low power, but resume takes a
  few seconds.
* **s2idle (S0ix Modern Standby)**: the kernel does not suspend to a
  firmware-defined state; the CPU cores halt and the SoC attempts to reach
  the Package C10 (SLP_S0#) ultra-low-power state, with millisecond-level
  instant wake-up.

To switch the default at runtime:

```bash
echo deep | sudo tee /sys/power/mem_sleep
# or, for S0ix Modern Standby:
echo s2idle | sudo tee /sys/power/mem_sleep
```

To make the choice persistent, add `mem_sleep_default=deep` (or `=s2idle`)
to `GRUB_CMDLINE_LINUX_DEFAULT` in `/etc/default/grub` and run
`sudo update-grub`.

---

## 2. Automated S0ix Diagnostics (`scripts/check-s0ix.sh`)

`scripts/check-s0ix.sh` checks whether the platform advertises S0ix
(`s2idle`), reads the Intel PMC `slp_s0_residency_usec` counter from debugfs,
and can optionally run a timed `rtcwake -m freeze` suspend to measure the
SLP_S0 residency delta.

### Usage

```bash
./scripts/check-s0ix.sh              # info mode (default): no suspend
./scripts/check-s0ix.sh --test-suspend  # or -t: timed suspend test
./scripts/check-s0ix.sh --help       # or -h: usage and exit codes
```

Info mode never suspends and does not modify power settings: it reports
supported sleep modes, the current SLP_S0 residency counter, and PCIe ASPM
status; it may auto-mount debugfs for the default PMC path, performs all PMC
probes/reads via sudo, and may write its diagnostic log. PMC substate
requirements are printed only in `--test-suspend` mode when the measured delta
is 0. `--test-suspend` (alias `-t`) checks the pre-suspend gates (s2idle
advertised and a valid early BEFORE counter as an availability gate only),
probes `rtcwake` availability in the same privileged `sudo` environment used
for execution, waits the pre-sleep delay, then re-reads the effective BEFORE
baseline immediately before suspend and runs
`sudo rtcwake -m freeze -s "$C640_S0IX_SUSPEND_SECONDS"`. It samples AFTER
immediately after resume (before the post-sleep delay), lets the post-sleep
delay elapse, and compares the effective BEFORE/AFTER counters.
`--help`/`-h` prints usage and exits `0`.

### Exit Codes

| Code | Meaning |
| :--- | :--- |
| `0` | Pass/assessable: info mode found s2idle advertised and a readable numeric PMC counter (no suspend run); test mode measured delta >= threshold |
| `1` | Fail: test mode delta == 0 (counter did not increase; no SLP_S0 residency was measured — reported honestly without claiming a specific blocking device), or `rtcwake` is missing in the privileged sudo environment/exits non-zero |
| `2` | Partial: test mode `0 < delta < threshold` |
| `3` | Unavailable: `mem_sleep` unreadable/empty, s2idle not advertised, PMC counter unavailable/invalid, privileged `rtcwake` availability probe failure (sudo/shell probe could not run), delta < 0 (counter reset/wrap = invalid, not-comparable measurement), or info mode cannot assess S0ix |
| `64` | Usage/config error: unknown option, extra positional argument, or invalid `C640_S0IX_*_SECONDS` value; no suspend/`rtcwake` runs |

Pass threshold = 70% of the configured suspend window:
`PASS_THRESHOLD_US = SUSPEND_SECONDS * 700000`. The requested suspend window
sets the threshold (the default 10s window gives `7,000,000 µs`), but the
delta itself is measured between the immediately-before-suspend and
immediately-after-resume samples: the pre-/post-sleep waits are excluded. A
small sudo handoff gap remains between each sample and the suspend/resume
(larger if sudo must prompt for credentials; use cached credentials for a
tighter interval), so interpret the delta as an interval bracketing the
suspend rather than a suspend-only counter. A delta of 0 is a failure (`1`) with honest wording; a
negative delta indicates a counter reset/wrap and is an invalid measurement
(`3`).

In `--test-suspend` mode, BEFORE/AFTER counter validation and the
`s2idle`/`mem_sleep` gate are strictly fail-closed: if `mem_sleep` is
unreadable/empty, does not advertise `s2idle`, or the BEFORE PMC counter is
unavailable/non-numeric/out-of-range, the script exits `3` **before** suspending
and never invokes `rtcwake`. Both BEFORE reads fail closed without suspending:
the early availability gate before the probe/pre-sleep wait, and the effective
baseline re-read immediately before suspend after the pre-sleep delay (if that
re-read fails, the script exits `3` and refuses to suspend). An AFTER sample
failure exits `3` immediately after resume, before the post-sleep wait.

### Privilege and Debugfs Model

* PMC probes (`sudo test -e`/`-f`) and counter reads (`sudo cat --`) run through
  `sudo` with the same privilege; no unprivileged path check is trusted.
* `rtcwake` availability is probed in the same privileged `sudo` environment
  used to execute it (`sudo sh -c 'command -v -- rtcwake'`), so user/sudo
  PATH divergence (for example sbin-only tools or sudo `secure_path`) cannot
  cause a false "not found". A missing `rtcwake` exits `1`; a failed
  privileged sudo/shell probe exits `3`.
* Debugfs is typically root-only (`0700`): the script never relaxes its
  permissions or changes ownership.
* For the default PMC path, the script checks `/proc/mounts` (override seam
  `C640_S0IX_MOUNTS_FILE`) for a `debugfs` mount at `/sys/kernel/debug` and only
  attempts `sudo mount -t debugfs none /sys/kernel/debug` when absent. A
  customized `C640_PMC_DIR` never triggers an automatic mount.

### Environment Seams

| Variable | Default | Valid range / notes |
| :--- | :--- | :--- |
| `C640_PMC_DIR` | `/sys/kernel/debug/pmc_core` | PMC debugfs directory; custom paths skip auto-mount |
| `C640_MEM_SLEEP_FILE` | `/sys/power/mem_sleep` | Sleep-mode advertisement file |
| `C640_S0IX_PRE_SLEEP_SECONDS` | `3` | ASCII decimal integer `0..86400`; the effective BEFORE baseline is re-sampled immediately after this wait |
| `C640_S0IX_SUSPEND_SECONDS` | `10` | ASCII decimal integer `1..86400`; pass threshold is 70% of this |
| `C640_S0IX_POST_SLEEP_SECONDS` | `2` | ASCII decimal integer `0..86400`; the AFTER sample is taken before this wait, which elapses after sampling |
| `C640_S0IX_MOUNTS_FILE` | `/proc/mounts` | Mount table used for debugfs detection |

Counter validation accepts ASCII decimal digits with optional surrounding
ASCII whitespace (trimmed). Duration environment values require ASCII decimal
digits only (no whitespace). All validation is ASCII-only regardless of
locale. Invalid duration values exit `64` without touching hardware.

> [!WARNING]
> `--test-suspend` performs a real suspend/resume cycle. Actual suspend
> behavior and SLP_S0 residency are hardware- and firmware-dependent; run the
> test intentionally and do not run it over remote sessions where a failed
> resume could leave the machine inaccessible.

---

## 3. Checklist to Avoid Excessive Suspend Power Drain

If overnight standby with the lid closed drains more than 5~8% of battery, check the following three items in order:

### (1) Disable Wi-Fi Background Network Wake (WoWLAN)

The Intel AX201 Wi-Fi may repeatedly wake the SoC when it receives multicast packets during sleep:

```bash
sudo iw phy phy0 wowlan disable
```

You can write this command to `/etc/rc.local` or a systemd sleep hook.

### (2) Force Enable PCIe ASPM (Active State Power Management)

Ensure the NVMe SSD and PCIe bus can enter the L1 power-saving state:
Edit `/etc/default/grub`:

```ini
GRUB_CMDLINE_LINUX_DEFAULT="quiet splash pcie_aspm=force"
```

Update the bootloader: `sudo update-grub`.

### (3) Inspect ACPI Wake Sources (`/proc/acpi/wakeup`)

The Dratini touchpad (`GPE0_DW0_21`) and fingerprint reader (`GPE0_DW0_23`)
are wake-capable. If pressure in a backpack causes unexpected wake-ups, inspect
and optionally disable wake sources with the following commands:

```bash
cat /proc/acpi/wakeup
# Disable wake for a specific device (e.g. TPAD):
# echo TPAD | sudo tee /proc/acpi/wakeup
```

---

## 4. ChromeOS EC v1 (Dratini) Power & Charge Control Architecture

The **HP Pro c640 Chromebook** (Comet Lake-U / `dratini`) features a Nuvoton NPCX796F Embedded
Controller (EC) running ChromeOS EC firmware (version `dratini_v2.0.2851`).

### EC API Generations & Hardware AC Bypass

* **EC v2/v3 (Newer Chromebooks & Framework)**: Supports firmware-level battery sustainer
  (`chargecontrol normal <lower> <upper>`), where the EC autonomously holds a percentage window in hardware.
* **EC v1 (HP Pro c640 Dratini)**: Implements standard 3-state charge control:
  * `normal` (0): Charges battery up to 100%.
  * `idle` (1): **Hardware AC Bypass Mode** (requests charging inhibited via
    `idle`/`inhibit-charge` so the motherboard is powered directly by AC; where
    sysfs `charge_behaviour` applies the inhibited state is verified by the final
    read-back, while an ectool-only accepted result leaves the hardware state
    unverified).
  * `discharge` (2): Forces discharge from battery while plugged in.

Because EC v1 rejects autonomous sustainer commands (`ERROR: Old EC doesn't support sustainer`),
the Linux operating system must manage the percentage threshold.

### Dual-Track Control: sysfs + ectool

This project implements a dual-track fail-safe mechanism:

1. **Linux Kernel sysfs (`cros_charge_control`)**: Writing `inhibit-charge` or `auto` to
   `/sys/class/power_supply/BAT0/charge_behaviour`.
2. **Direct EC Host Command (`ectool`)**: Issuing `ectool chargecontrol idle` or `normal`
   over the `/dev/cros_ec` LPC interface.

---

## 5. Zero-Window Gap Protection (Boot & Suspend)

A common issue with battery threshold scripts is overcharging during system boot and S3 sleep transitions:

1. **Cold Boot Window**: Standard systemd services running `After=multi-user.target` start ~18-20 seconds
   after kernel initialization, leaving a brief charging window on boot.
2. **S3 Sleep & Polling Freeze**: During S3 suspend, user-space polling processes (`sleep 30`) are frozen
   by the cgroup freezer. If AC is connected during sleep or state resets, overcharging can occur.

### Solution: sysinit Target + systemd-sleep Resume Hook

* **Early Boot Service**: `c640-battery-limit.service` is configured with `After=sysinit.target`,
  starting within ~1.5 seconds of boot.
* **Resume Hook**: `/usr/lib/systemd/system-sleep/c640-ec-sleep.sh` re-evaluates the battery limit
  during the S3/S0ix `post` hook. A Python subprocess session limits evaluation to 2 seconds and
  kills its process group on timeout; degraded logging is separately limited to 1 second. If Python
  3 is unavailable, the hook skips evaluation and logs a degraded outcome. If evaluation fails or
  times out, the hook also logs degradation and exits successfully so resume processing can continue;
  the active daemon retries on its next poll.
* **Hardware S3 Persistence**: Measured in hardware verification tests: an EC placed in `idle` (0 mA)
  maintains 0 mA AC bypass throughout S3 deep sleep without dropping state.

---

## 6. Standalone `ectool` Build & Usage Guide

To communicate directly with the ChromeOS EC on standard Linux (Ubuntu, Debian, Fedora, Arch):

### Build from Source (`DHowett/ectool`)

```bash
# Install dependencies
sudo apt install -y cmake build-essential pkg-config libftdi1-dev libusb-1.0-0-dev

# Clone and compile
git clone --depth=1 https://github.com/DHowett/ectool.git
cd ectool
mkdir build && cd build
cmake -DCMAKE_BUILD_TYPE=Release ..
make -j$(nproc)

# Install
sudo install -D -m 0755 src/ectool /usr/local/bin/ectool
```

### Quick Commands with `c640-ec-control`

```bash
# View complete EC status (Battery, Fan RPM, 3x Board Thermals, Keyboard Backlight)
c640-ec-control status

# Apply a one-shot 90% evaluation (ongoing enforcement requires the service)
c640-ec-control battery-limit 90

# Inhibit battery charging (charging inhibited; on AC only if AC is
# present — sysfs charge_behaviour verified, or ectool accepted with the
# hardware state unverified)
c640-ec-control battery-idle

# Restore 100% full charging
c640-ec-control battery-full

# Fan silent mode (0 RPM for quiet typing) / restore auto
c640-ec-control fan-silent
c640-ec-control fan-auto
```
