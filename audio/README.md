# Audio Setup (sofrt5682: rt5682 Headphone + max98357a Speakers / Dratini)

Audio on the HP Pro c640 Chromebook is **fully working** once the ALSA UCM
profiles are installed (vendored in [audio/ucm/](ucm/README.md)): the `HiFi`
profile becomes available, internal stereo Speakers is the default sink, and
the microphone array works. Headphone routing (PCM 0) is wired with JD1
auto-detection, but **plug/unplug auto-switching is not captured in the
verification evidence** (see [VERIFICATION.md](../docs/verification.md)).

---

## 🎧 Hardware Overview & Routing Topology

* **Audio DSP**: Intel Comet Lake PCH-LP Sound Open Firmware (`snd_sof_pci_intel_cnl`, `snd_sof`)
* **Sound Card**: `sofrt5682` — Realtek `rt5682` headset codec + Maxim
  `max98357a` speaker amplifier + dual-channel DMIC array
* **Firmware**: Intel SOF DSP v2.x+ (`sof-cml.ri` in `/lib/firmware/intel/sof/` and topology `sof-cml-rt5682-max98357a.tplg`)

### ALSA PCM Mapping

| PCM Index | Device Role | Hardware Codec | ALSA Device | Status / Routing |
| :---: | :--- | :--- | :--- | :--- |
| **PCM 0** | Port1 Headphone & Headset Mic | Realtek `rt5682` | `hw:0,0` | ⚠️ device present (JD1 wired); auto-switch on plug/unplug **not captured in evidence** |
| **PCM 1** | Internal Stereo DMIC (Split) | Intel cAVS DMIC | `hw:0,1` | 🟢 Split into `Mic1` & `Mic2` stereo streams |
| **PCM 2** | HDMI / DisplayPort 1 | Intel HDA HDMI | `hw:0,2` | ⚠️ listed in aplay; external display output **not verified** |
| **PCM 3** | HDMI / DisplayPort 2 | Intel HDA HDMI | `hw:0,3` | ⚠️ listed in aplay; external display output **not verified** |
| **PCM 4** | HDMI / DisplayPort 3 | Intel HDA HDMI | `hw:0,4` | ⚠️ listed in aplay; external display output **not verified** |
| **PCM 5** | Internal Stereo Speakers | Maxim `max98357a` | `hw:0,5` | 🟢 Default sink with hardware volume control |
| **PCM 8** | DMIC 16kHz | Intel cAVS DMIC | `hw:0,8` | 🟢 Low-power speech processing |

---

## 🛠️ Cross-Distribution Installation

### Step 1: Install System Prerequisites

* **Ubuntu / Debian**:

  ```bash
  sudo apt install -y firmware-sof-signed pipewire wireplumber alsa-ucm-conf alsa-utils
  ```

* **Fedora**:

  ```bash
  sudo dnf install -y alsa-sof-firmware pipewire wireplumber alsa-ucm alsa-utils
  ```

* **Arch Linux / EndeavourOS**:

  ```bash
  sudo pacman -S --needed sof-firmware pipewire pipewire-pulse wireplumber alsa-ucm-conf alsa-utils
  ```

* **openSUSE (Tumbleweed / Leap)**:

  ```bash
  sudo zypper install -y sof-firmware pipewire wireplumber alsa-ucm-conf alsa-utils
  ```

---

### Step 2: Install UCM2 Audio Profiles

Most standard distribution packages for `alsa-ucm-conf` do **not** ship
downstream Chromebook `sof-rt5682` profiles out of the box, causing the
"Dummy Output" issue.

#### Option A: Automated CLI Script (Recommended)

```bash
chmod +x audio/install-audio.sh
./audio/install-audio.sh
```

**Supported Flags**:

* `./audio/install-audio.sh --check` : Inspect current card and PipeWire sink status.
  Its exit status reflects UCM file presence only. Probe failures and
  missing tools are reported separately.
* `./audio/install-audio.sh --dry-run` : Preview file operations without modifying the filesystem.
* `./audio/install-audio.sh --uninstall` : Remove installed UCM profiles and revert changes.

#### Installer outcomes and exit codes

Verification checks enumeration of the default `sofrt5682`-associated
Speaker sink (and the `sofrt5682` ALSA card), not audible playback.

Installation requires GNU `timeout` (coreutils). ALSA initialization, UID lookup,
manager probes, restarts and routing checks share a 120-second budget.
Each external probe or restart has a 15-second limit, with one extra second
for forced termination. Each poll inspects up to 16 sinks, starting with the default.
The installer requires a resolved UID before attempting a restart. A
systemctl timeout leaves the job outcome unknown. A failed
status query invalidates evidence from earlier polls.

* **Restarted + routing verified → exit 0**: success banner
  (`Audio UCM configuration completed successfully! … routing verified.`;
  caller-fallback variant: `… installed and WirePlumber restarted
  (caller session); routing verified.`). Verification requires a positive
  `wpctl inspect` identity for the selected Speaker sink
  (`alsa.card_name` equal to `sof-rt5682`). UCM profile and node endpoint
  properties identify the Speaker even after renaming. If neither gives
  endpoint information, the installer requires `Speaker` in the display
  name.
* **Restarted but target Speaker identity-verified and present while not the
  current default → exit 0 (qualified)**: warning that the `sof-rt5682`
  Speaker sink is present/verified but not the default (current routing
  unchanged); routing is not forced.
* **Deferred (confirmed absence of a user manager)
  → exit 0**: qualified success banner (`… completed successfully
  (deferred activation): profiles installed; PipeWire/WirePlumber will
  activate on next login or reboot.`); routing/verification misses are
  warn-only in this state, except that a timed-out probe fails installation.
  A missing `alsactl` binary alone is warn-only. A present-but-failing
  `alsactl init` and an `alsactl` sudo probe failure both exit 1 (FAIL).
* **Restart failed, or manager probe indeterminate → exit 1**: FAIL
  banner (`Audio UCM configuration FAILED; profiles may be installed but
  audio is NOT fully active …`); profiles installed but audio not active,
  remediation in the log (session-user path: `Log out/reboot, or re-run:
  systemctl --user restart pipewire wireplumber`; caller fallback:
  `… re-run: systemctl --user restart wireplumber`, omitted when
  `systemctl` itself is missing); no restart is attempted when the probe
  is indeterminate.
* **Restarted but verification fails → exit 1**: FAIL banner; the sink/card
  is absent, unassociated with `sofrt5682`, identity cannot be confirmed
  by inspect, or a verification tool is missing/failed (`aplay` comes from
  `alsa-utils`; `wpctl` ships with `wireplumber`).
* **Present-but-failing `alsactl init` → exit 1** (always): a real
  `alsactl init` failure is not treated as deferred/warn-only even if no
  user session was restarted; install fails with a clear error.
  A missing `alsactl` binary alone → warn-only (`alsactl not found;
  skipping ALSA control initialization …`), UCM profiles still deployed.
* **`--dry-run` → exit 0**: no changes, dry-run lines only (unless a
  source UCM file is missing, which fails rc 1 even in dry-run).

#### Option B: Manual Steps (Declarative)

```bash
sudo cp -r audio/ucm/ucm2/* /usr/share/alsa/ucm2/
sudo alsactl init    # requires alsa-utils; automated path warns and skips if absent
systemctl --user restart pipewire wireplumber
wpctl status         # verify: default Speaker sink
aplay -l             # verify: sofrt5682 card
```

---

## 🧪 Verification & Diagnostics

1. **Verify ALSA Sound Cards**:

   ```bash
   aplay -l
   # Should output: card 0: sofrt5682 [sof-rt5682], device 0 (Port1), device 5 (Speakers), etc.
   ```

2. **Verify PipeWire Sinks & Sources**:

   ```bash
   wpctl status
   # Output should list:
   # Sinks: <Speaker> (* default) — display name varies by WirePlumber version
   # (e.g. "400 Series Chipset Family On-Package HD Audio Speaker" on WP 1.6.x,
   # "Comet Lake PCH-LP cAVS Speaker" on older releases), Headphones, HDMI 1-3
   # Sources: Comet Lake PCH-LP cAVS 1 (Mic1 Split), Headset Microphone
   ```

3. **Speaker Test**:

   ```bash
   speaker-test -c 2 -t wav
   ```

4. **Run Comprehensive Audio Diagnostic Tool**:

   ```bash
   ./audio/diagnose-audio.sh
   ```

---

## ❓ Troubleshooting & Known Pitfalls

### 1. "Dummy Output" shown in System Audio Settings

* **Cause**: Missing `sof-rt5682` UCM configuration in `/usr/share/alsa/ucm2/`.
  PipeWire fallback probe fails on ASoC hardware because `max98357a` lacks an
  ALSA phantom jack kcontrol.
* **Fix**: Run `./audio/install-audio.sh`.
* **Deep Dive**: See [audio/docs/root-cause.md](docs/root-cause.md).

### 2. `cl_dsp_init: timeout with rom_status_reg` in dmesg

* **Cause**: **Intel Management Engine (ME) is disabled** in UEFI/Coreboot
  settings. The SOF DSP hardware depends on Intel ME communication during
  initialization.
* **Fix**: **Keep Intel ME enabled** in MrChromebox UEFI firmware settings.

### 3. Headphone auto-switching not triggering

* **Fix**: Restart user session WirePlumber:

  ```bash
  systemctl --user restart wireplumber
  ```

---

## 📁 Upstream References & Patches

* [patches/acp-phantom-jack.patch](patches/acp-phantom-jack.patch) — PipeWire ACP patch submitted in MR #5428
* [docs/root-cause.md](docs/root-cause.md) — Root cause analysis of ASoC phantom jack probing
* [docs/diagnostics.md](docs/diagnostics.md) — Diagnostic toolchain SOP & test matrix
* [docs/upstream.md](docs/upstream.md) — Upstream contribution status (ALSA PR #832, PipeWire MR #5428)

---

## 🙏 Credits

* **[WeirdTreeThing](https://github.com/WeirdTreeThing)** — Maintainer of
  [alsa-ucm-conf-cros](https://github.com/WeirdTreeThing/alsa-ucm-conf-cros)
  whose `sof-rt5682` profiles are vendored here (BSD-3-Clause).
* **[ALSA project](https://www.alsa-project.org/)** — Upstream UCM2 framework.
* **[PipeWire project](https://pipewire.org/)** — Modern Linux audio and video server.
