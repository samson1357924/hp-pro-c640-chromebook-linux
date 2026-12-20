[English](README.md) | [繁體中文](README.zh-TW.md)

# Fingerprint Setup (ChromeOS Match-on-Chip `crfpmoc`)

This module provides complete instructions, driver source reference,
cross-distribution packaging templates, and automated installation scripts for
the **FPC1025 Match-on-Chip (MoC)** fingerprint reader on the HP Pro c640
Chromebook (Google `dratini` / `hatch`).

---

## 🔍 How It Works

The fingerprint sensor on HP Pro c640 is connected via SPI to the ChromeOS
Fingerprint MCU (FPMCU) and exposed to Linux through the `/dev/cros_fp`
character device interface.

### Technical Problem in Standard Linux

1. **Missing ACPI GPIO Interrupts**: In generic Linux distributions, the FPMCU
   ACPI interrupt line is not connected to `cros_ec_chardev` event wait queues.
   As a result, standard `epoll` / `GPollableInputStream` calls never fire when
   a finger touches the sensor.
2. **Key Encryption & Seed Management**: Match-on-Chip sensors require an
   active encryption seed and user context to decrypt templates in MCU RAM.
3. **Template Serialization**: Host drivers must chunk and stream templates
   with Little-Endian `FP_TEMPLATE_COMMIT` flags.

### Solutions in `crfpmoc`

* **50ms SSM Delayed Polling Loop**: Direct non-blocking single-shot
  `poll(&pfd, 1, 0)` + `read(fd)` inside GLib state machine jumps, completely
  eliminating epoll deadlocks.
* **Weak Pointer State Machine Guards**: Prevents Use-After-Free hazards during
  sensor cancellation or timeouts.
* **Persistent Key Derivation**: Persists a 32-byte secret seed under
  `/var/lib/fprint/crfpmoc.key` with `0600` permissions.
* **Zero-bypass Authentication**: Ensures verify/identify operations never
  report success upon unexpected hardware responses or errors.

---

## 🛠️ Installation & Management

### Automated Installation (Hybrid A+C Architecture)

The included installation script automatically detects your distribution
(Ubuntu/Debian, Fedora, Arch, openSUSE), checks for fast prebuilt packages from
GitHub Releases, and falls back to building from source (Plan A) only when no
candidate is available **and** the package is proven absent **and** no
candidate/dependency transaction was attempted (e.g. offline or unsupported
with a proven-absent package). If a prebuilt package already exists
(healthy/dirty/unknown) with no candidate available, or a candidate/dependency
transaction was attempted and failed, installation stops with recovery
guidance — no source overlay, no PAM. PAM is only configured after a verified
install:

```bash
chmod +x install-fingerprint.sh
# Default Hybrid mode (checks prebuilt package first, falls back to source build — see fallback conditions above):
./install-fingerprint.sh

# Force building from source (Plan A: pinned commit + audited driver overlay):
./install-fingerprint.sh --source
```

Only remote packages need a temporary download directory. If its creation
fails, the installer stops before downloading, installing packages, falling
back to source or configuring PAM. The seed ownership record, udev rules and
sleep hook may already be in place. The installer may also have created the
`plugdev` group or added the user to it. Check free space and write access in
`$TMPDIR` (normally `/tmp`) and retry. To abandon installation and roll back
tracked changes, run `./install-fingerprint.sh --uninstall` from this directory.

On Debian, cleanup after a failed package installation accepts only a missing
package record, `deinstall ok config-files` (configuration files remain) or
`purge ok not-installed` as evidence that the binaries are gone. This check
applies both before and after attempted removal. Other `config-files` or
`not-installed` states require manual review even if unchanged since the
initial package query.

**If you see “Fingerprint activation unverified”**, the driver and PAM steps
finished, but the service restart or device check failed. These checks alone
do not change the installer's exit status. Before enrolling, inspect
`journalctl -u fprintd.service -b`, check that `/dev/cros_fp` exists, then run
`sudo systemctl restart fprintd.service` and `fprintd-list "$USER"`.

**Supported Options**:

* `./install-fingerprint.sh --install` (or `-i`): Default hybrid installation.
* `./install-fingerprint.sh --source` (or `--build`): Force building from source.
* `./install-fingerprint.sh --clean-local-libfprint`: Applies when a source
  install runs — with `--source`, or when the hybrid install falls back to
  source (directly, or via `setup.sh --fingerprint`/`--all`): clean
  pre-existing `/usr/local` libfprint artifacts. The check covers
  `libfprint-2.so*`, `pkgconfig/libfprint-2.pc` and
  `girepository-1.0/FPrint-2.0.typelib` under `/usr/local/lib`,
  `/usr/local/lib64` and `/usr/local/lib/<multiarch>`, plus the GIR file and
  headers. Without this flag the installer refuses to delete conflicts. With
  it, the installer backs up and removes each conflict before installation.
  It checks every path before merging symlink aliases. If a bind mount exposes
  the same directory entry under different canonical paths, or any conflict
  is invalid or unrestorable, the installer refuses to delete anything. A conflict
  appearing during the build is refused before any install-plan records are
  created (late refusal leaves no plan records). The flag is CLI-only (a
  `CLEAN_LOCAL_LIBFPRINT` environment variable is ignored), and the direct
  installer warns and ignores it with `--check`, `--uninstall`, or
  `--prebuilt`.
* `./install-fingerprint.sh --prebuilt` (or `--pkg`): Force prebuilt package only
  (failed or attempted prebuilt transactions do not auto-fallback to source; see above).
* `./install-fingerprint.sh --release-tag <TAG>`: Specify release tag to fetch from.
* `./install-fingerprint.sh --check` (or `-c`): Inspect fingerprint device status and list registered prints.
* `./install-fingerprint.sh --dry-run` (or `-n`): Preview installation steps without making system changes.
* `./install-fingerprint.sh --uninstall` (or `-u`): Revert udev rules and tracked
  files and restore backed-up system files. The `libfprint-crfpmoc` package is
  removed only when this project recorded owning it (`packages[]`); otherwise it
  is left in place with a manual-removal warning — see
  [UNINSTALL.md](../docs/UNINSTALL.md).

---

## 📦 Native Distribution Packaging

The resume fix requires package revision `1.94.10-3` (Fedora 42 uses
`1.94.10-3.fc42`). The installer checks the newest valid project package
first, then the working directory. With no local matches it checks release
assets in order `-3`, `-2`, `-1`. Older releases lack the fix. If only older
packages are available, use `--source` on a clean system.

For users who prefer native package management over direct source installation:

* **Debian / Ubuntu**: Run [`packaging/build-deb.sh`](packaging/build-deb.sh) to build
  `.deb` package (`dpkg -i`).
* **Arch Linux / EndeavourOS**: Use the provided [`packaging/PKGBUILD`](packaging/PKGBUILD)
  with `makepkg -si`.
* **Fedora / openSUSE**: Use [`packaging/libfprint-crfpmoc.spec`](packaging/libfprint-crfpmoc.spec)
  with `rpmbuild`.
* **Standalone Source Tarball**: Generate a self-contained source archive with
  [`packaging/create-source-tarball.sh`](packaging/create-source-tarball.sh).

---

## 🧪 Usage & Testing

### 1. Enroll Fingerprint

```bash
# Enroll default finger (right index)
fprintd-enroll "$USER"

# Or enroll a specific finger:
fprintd-enroll -f right-thumb "$USER"
fprintd-enroll -f left-index-finger "$USER"
```

### 2. Verify Enrolled Fingerprint

```bash
fprintd-verify "$USER"
```

### 3. List Enrolled Fingerprints

```bash
fprintd-list "$USER"
```

### 4. Delete Enrolled Fingerprint

```bash
fprintd-delete "$USER"
```

### 5. System Authentication

* **Sudo**: Test with cleared timestamp cache:

  ```bash
  sudo -k && sudo whoami
  ```

  *(The `-k` flag clears existing sudo cache to guarantee a fingerprint verification prompt).*
* **Lock Screen**: Press `Super + L`, touch the sensor to unlock instantly.

> [!NOTE]
> **PAM strategy (single-stack, race-free)**: the installer deliberately
> keeps `pam_fprintd` **out of `common-auth`** and enables it **only in
> `/etc/pam.d/sudo`**. GDM login/lock-screen fingerprint runs through the
> dedicated `gdm-fingerprint` PAM service. If fingerprint is enabled in
> `common-auth` too (e.g. via `pam-auth-update --enable fprintd`), the
> `gdm-password` worker and the `gdm-fingerprint` worker race to Claim the
> device on unlock — the loser gets "Device was already claimed" and the
> lock screen shows no fingerprint prompt (see
> [TROUBLESHOOTING.md §13](../docs/TROUBLESHOOTING.md) and
> GNOME/gdm#1071).

> [!NOTE]
> **Suspend/resume handling**: the installer installs `systemd/fprintd-sleep.sh`
> to stop fprintd before sleep and log the stop result and post-resume event
> to the system journal. The current driver source retries a device open on
> `INVALID_COMMAND` only when querying `FP_INFO`. This shares the limit of eight
> retries at 500 ms intervals with other eligible open errors: up to nine whole
> open attempts including the initial attempt. If the device
> lacks `FP_INFO` support, retries can add 4 seconds plus I/O time. Cancellation
> stops retries. This rule does not apply to event-mask setup or authentication.
> `FP_CONTEXT` runs later during verification or enrollment. The first fingerprint
> prompt after S3 can still be missing, as described in
> [issue #83](https://github.com/samson1357924/hp-pro-c640-chromebook-linux/issues/83). Use the password when needed.
> Prebuilt packages may contain an older driver. Check the version or use `--source` to build
> the current source. The installed hook and driver may therefore differ in age.

> [!NOTE]
> **Initial Login vs Lock Screen (GNOME Keyring)**:
> In Linux desktop environments (such as GNOME/GDM), unlocking your login
> keyring (which decrypts stored Wi-Fi passwords and browser secrets) requires
> your user password upon cold boot. Lock screen unlocking (`Super + L`), PAM
> authorization, and `sudo` authenticate seamlessly via fingerprint.

---

## ❓ Troubleshooting & FAQs

### 1. `/dev/cros_fp: Permission denied`

Ensure udev rules are loaded and your user belongs to `plugdev`:

```bash
sudo cp 60-cros-fp.rules /etc/udev/rules.d/
sudo udevadm control --reload-rules && sudo udevadm trigger --subsystem-match=misc
sudo usermod -aG plugdev "$USER"
```

### 2. Encryption Key Permissions (`crfpmoc.key`)

The persistent encryption seed must be owned by `root:root` with strict
permissions:

```bash
sudo chmod 0600 /var/lib/fprint/crfpmoc.key
```

### 3. Debugging `fprintd` Service

To inspect live driver logs and state transitions:

```bash
sudo journalctl -u fprintd -f
```

---

## 📁 Driver Source Code & Tests

* [`driver/crfpmoc.c`](driver/crfpmoc.c): Main driver state machines, 50ms polling loop, and memory guards.
* [`driver/crfpmoc.h`](driver/crfpmoc.h): ChromeOS EC Host Command structures, MKBP bitmasks, and packet definitions.
* [`driver/crfpmoc-ec-transfer.c`](driver/crfpmoc-ec-transfer.c): Async `ioctl` transfer execution over `/dev/cros_fp`.
* [`driver/crfpmoc-ec-transfer.h`](driver/crfpmoc-ec-transfer.h): Transfer lifecycle and callback headers.
* [`tests/test-crfpmoc-unit.c`](tests/test-crfpmoc-unit.c): Standalone pure-C unit test suite.

---

## 🙏 致謝 (Credits)

* **Abhinav Baid**,
  **Felix Niederer**,
  **Michael Evans**,
  **[Marco Trevisan (Treviño)](https://github.com/3v1n0)** & **libfprint team**.
* **[ChromiumOS EC Team](https://chromium.googlesource.com/chromiumos/platform/ec/)**
  & **[Chrultrabook Project](https://chrultrabook.com/)**.
