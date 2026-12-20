[English](README.md) | [繁體中文](README.zh-TW.md)

# HP Pro c640 Chromebook (Google Dratini) Linux 避坑全指南與硬體啟用方案

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Platform: ChromeOS / Linux](https://img.shields.io/badge/Platform-Chromebook%20Linux-green.svg)](docs/zh-TW/COMPATIBILITY.md)
[![Hardware: Google Dratini / Hatch](https://img.shields.io/badge/Hardware-Google%20Dratini%20(Comet%20Lake)-orange.svg)](docs/zh-TW/COMPATIBILITY.md)
[![Docs: GitHub Pages](https://github.com/samson1357924/hp-pro-c640-chromebook-linux/actions/workflows/pages.yml/badge.svg)](https://samson1357924.github.io/hp-pro-c640-chromebook-linux/zh-TW/)

本專案為 **HP Pro c640 Chromebook** (Google Board: **`dratini`** / Baseboard:
**`hatch`** / Intel 10th Gen Comet Lake-U) 提供完整的 Linux 硬體啟用方案，包含
驅動補丁、跨發行版自動化安裝腳本與全方位避坑指南。

---

## 💻 設備硬體規格

* **裝置型號**：[HP Pro c640 Chromebook](https://support.hp.com/hk-zh/product/product-specs/hp-pro-c640-chromebook/33298399)
* **主機板代號**：Google `dratini`（Baseboard: `hatch`）
* **處理器**：Intel 10th Gen Core i3/i5/i7 (Comet Lake-U: i3-10110U, i5-10210U, i5-10310U, i7-10610U)
* **指紋識別器**：Fingerprint Cards FPC1025 (ChromeOS Match-on-Chip via `/dev/cros_fp`)
* **音訊系統**：Intel Comet Lake cAVS SOF DSP (`snd_sof_pci_intel_cnl`) + Realtek RT5682 + Maxim MAX98357A
* **韌體**：MrChromebox UEFI Full ROM / Coreboot

---

## 📊 硬體運作狀態矩陣

| 硬體組件 | 運作狀態 | 驅動 / 解決方案 | 說明與支援度 |
| :--- | :---: | :--- | :--- |
| **指紋辨識** | 🟢 **正常** | `crfpmoc` (特製 `libfprint` MoC 驅動) | 鎖定螢幕解鎖與 `sudo` PAM 授權已在本機驗證。**GDM 冷開機登入仍需輸入使用者密碼**（GNOME keyring 於首次登入解鎖）；見 [VERIFICATION.md](docs/zh-TW/verification.md)。 |
| **立體聲喇叭 & 麥克風** | 🟢 **喇叭與麥克風正常** | Intel SOF DSP + ALSA UCM2 / PipeWire | 喇叭 (PCM 5)、耳機 (PCM 0)、雙麥克風分流正常。**耳機插拔自動切換未納入證據** — 見 [VERIFICATION.md](docs/zh-TW/verification.md)。 |
| **Wi-Fi 6 & 藍牙 5.0** | ⚠️ **驅動已綁定** | Intel AX201 (`iwlwifi` / `btusb`) | 驅動開箱即綁定；**WPA3/吞吐量尚未量測**（見 [VERIFICATION.md](docs/zh-TW/verification.md)）。 |
| **觸控螢幕 & 觸控板** | ⚠️ **驅動已綁定** | `i2c_hid` / `elan_i2c` | 模組存在；**手勢/防掌觸功能測試未納入證據**（見 [VERIFICATION.md](docs/zh-TW/verification.md)）。 |
| **Intel UHD 顯示與硬解** | ⚠️ **驅動已綁定** | `i915` (Wayland / X11) | 顯示開箱即用；**VA-API 4K 60fps 硬解尚未量測**（見 [VERIFICATION.md](docs/zh-TW/verification.md)）。 |
| **鍵盤背光 & 頂排功能鍵** | 🟢 **頂排＋雙重角色＋背光皆已驗證** | `cros_ec` + `udev hwdb` / `keyd` + `c640-kbd-backlight-sync` daemon（user service + system-sleep） | 頂排媒體鍵由 hwdb 提供（AT 掃描碼 `0x3b`-`0x44` 是由 hwdb 轉換後 `EVIOCGKEY` 對照標準 AT 表推論，`EVIOCGKEYCODE` 只確認核心映射表，原始 `MSC_SCAN` 未捕獲 — 確認需停掉 keyd 後用 `--scan`），Super+頂排 F1–F10 由 keyd 提供。2026-10-31：虛擬 uinput 測試 PASS（輕點=CapsLock、單獨長按=乾淨 Super 且無 `LEFTCTRL` 防護、10 組 F1–F10 的 `LEFTCTRL` 組合鍵防護屬預期、10 個媒體鍵），另外以實體按鍵被動擷取確認（GNOME 總覽會開、亮度/音量/靜音有反應）；背光於 `ScreenSaver.ActiveChanged` 與 `--test-blank` 皆能 0↔恢復，sysfs 為 `0660 root:plugdev`（無需 sudo），sleep hook 只對單一 active local graphical session 發布 S3 handoff 檔（uid 來自 `Session.User`／`loginctl show-session` 的 `User=<uid>`，不是 session 的 `UID=`；session ID 可為英數），並由 fd 釘住的 inline `python3` writer 發布（directory-fd `os.rename`、無 `cp` 降級）且綁定每輪 token／inode；還原由解凍後的使用者 daemon 執行。2026-11-22 觀察到的完整 S3 freeze/thaw（`rtcwake` + `systemctl suspend`）是**舊 hook 的歷史證據**——現行 HEAD 的 selector／root 邊界**與第十九次四項修正**（per-group PAM 模型、payload binding、argsfp/recovery、login1 cycle-aware 清理）**待目標機執行／未經實機驗證**。本機安裝的 daemon 對應 `a03e4a0`，該 commit 早於第十九次 re-review 四項 fix（唯讀稽核時點的觀察）；螢幕黑掉時背光仍亮是已知 **Tier 2** 限制、非本輪 regression；手動盒蓋循環亦為補充待測。見 [VERIFICATION.md](docs/zh-TW/verification.md)。 |
| **EC 電池保護與風扇控制** | 🟢 **正常** | ChromeOS EC LPC (`c640-ec-control` + `c640-battery-limit`) | 90% 上限守護服務、0 mA AC 旁路、S3 休眠喚醒鉤子、風扇靜音模式。 |
| **待機休眠** | 🟢 **S3 盒蓋週期已驗證** | ACPI S3 `deep`（預設）+ `s2idle` | 2026-08-18 實測真實盒蓋 S3 休眠/喚醒週期（零錯誤）。**按鍵/指紋喚醒未測試**；已知問題：開蓋後螢幕需按鍵才亮（見 [VERIFICATION.md](docs/zh-TW/verification.md)）。 |
| **雙 Type-C 輸出與快充** | ⚠️ **充電正常** | USB-PD + DP 1.2 Alt Mode | PD 充電節點存在；**Type-C 外接螢幕尚未驗證**（見 [VERIFICATION.md](docs/zh-TW/verification.md)）。 |

---

## 🚀 快速開始

### 1. 一鍵全自動安裝（統一主控 CLI）

```bash
git clone https://github.com/samson1357924/hp-pro-c640-chromebook-linux.git ~/projects/hp-pro-c640-chromebook-linux
cd ~/projects/hp-pro-c640-chromebook-linux
chmod +x setup.sh
./setup.sh --all
```

### 2. CLI 常用指令

| 需求 | 指令 |
| :--- | :--- |
| **安裝鍵盤、音效、指紋與電源，並執行硬體檢查** | `./setup.sh --all` |
| **另行安裝 EC 工具** | `./setup.sh --ec` |
| **僅安裝音訊 UCM 設定檔** | `./setup.sh --audio` (或 `./audio/install-audio.sh`) |
| **僅安裝指紋驅動與 PAM（混合 A+C 模式）** | `./setup.sh --fingerprint` (或 `./fingerprint/install-fingerprint.sh`) |
| **強制從源碼編譯安裝指紋驅動（Plan A）** | `./setup.sh --source` (或 `./fingerprint/install-fingerprint.sh --source`) |
| **源碼安裝時清理既有的 /usr/local libfprint 檔案（明確選擇加入）** — 預設源碼安裝在存在 /usr/local libfprint 衝突時會拒絕（不刪除任何檔案）；加上 `--clean-local-libfprint` 時，衝突會先備份（可 rollback 還原）再移除 | `./setup.sh --source --clean-local-libfprint`（或 `./fingerprint/install-fingerprint.sh --source --clean-local-libfprint`） |
| **僅安裝頂排鍵盤映射＋背光同步** | `./setup.sh --keyboard` (或 `./keyboard/install-keyboard.sh`，加 `--with-keyd` 啟用雙重角色) |
| **執行系統硬體綜合診斷** | `./setup.sh --check` (或 `./scripts/detect-hardware.sh`) |
| **產生去敏診斷包** | `./scripts/sysreport.sh` — 產生 `c640-diagnostic-*.tar.gz`（預設輸出至 repo 根目錄；可用 `C640_SYSREPORT_OUTPUT_DIR` 覆寫）；fail-closed（去敏、列出檔案或確定發佈失敗時以非零結束且不產生封存檔；重新命名後無法驗證時會回報未驗證，目的地可能保留封存檔）；僅為盡力而為的樣式去敏，不保證完全匿名化（分享前請先檢視） |
| **檢查 S0ix Modern Standby／執行休眠診斷** | `./scripts/check-s0ix.sh`（info 模式：不會休眠；透過 sudo 讀取 PMC，可能自動掛載 debugfs）或 `./scripts/check-s0ix.sh --test-suspend`（另外執行 `rtcwake` freeze 休眠；需要 sudo 與 debugfs；門檻為所設定休眠時間的 70%；退出碼：`0` 通過／可評估、`1` 失敗、`2` 部分、`3` 無法使用、`64` 用法／設定錯誤） |
| **預覽模式（不更動受管理的檔案，仍會寫入執行記錄）** | `./setup.sh --all --dry-run` |
| **一鍵解除安裝與復原系統** | `./setup.sh --uninstall` |

---

## 📚 完整文件目錄索引

* ✅ **[實測驗證矩陣 (VERIFICATION.md)](docs/zh-TW/verification.md)**：哪些項目**已在
  真實 HP Pro c640 上實測**（含精確版本）、哪些僅提供設定檔 — 在相信任何
  「100% 正常」宣稱前請先閱讀。
* 🚀 **[新手指南 (QUICKSTART.md)](docs/zh-TW/QUICKSTART.md)**：快速啟用流程與指令。
* 📊 **[硬體相容性清單 (COMPATIBILITY.md)](docs/zh-TW/COMPATIBILITY.md)**：詳細晶片規格、內核需求。
* 🔧 **[韌體刷機與還原指南 (FIRMWARE.md)](docs/zh-TW/FIRMWARE.md)**：
  MrChromebox UEFI 刷機、**拔除電池排線解除 Cr50 防寫** 與還原 ChromeOS 步驟。
* 🛠️ **[疑難排解與避坑 FAQ (TROUBLESHOOTING.md)](docs/zh-TW/TROUBLESHOOTING.md)**：
  十六大常見故障與避坑對照表（Dummy Output、Intel ME 開啟需求、S0ix 耗電調校、鍵盤背光同步等）。
* 🔄 **[系統復原與解除安裝 (UNINSTALL.md)](docs/zh-TW/UNINSTALL.md)**：
  備份還原機制與原生套件復原。
* **現行合約（第十九次 re-review）：**sleep hook 與 daemon 必須從同一套件部署——
  root marker 為 `<token> <dev:ino> <value>`（三欄；legacy 兩欄 marker 直接 fail
  closed），resume flag 為 `<token> <epoch> <action> <committed_value>`（四欄；legacy
  三欄 flag 仍可讀）。`python3` 是執行期依賴。新的 fail-closed 訊息與 per-group PAM／
  `argsfp` 拒絕請見 [COMPATIBILITY.md](docs/zh-TW/COMPATIBILITY.md) 與
  [TROUBLESHOOTING.md](docs/zh-TW/TROUBLESHOOTING.md)。

### 🔬 深度技術解析

* 🖐️ **[ChromeOS Match-on-Chip 指紋驅動架構](docs/zh-TW/deep-dive/cros-fp-moc-driver.md)**：
  EC 通訊協議、50ms 狀態機輪詢與 TPM 金鑰安全。
* 🔊 **[Intel SOF DSP 與 ALSA UCM2 音訊拓撲](docs/zh-TW/deep-dive/intel-sof-ucm-audio.md)**：
  PCM 映射、Phantom Jack 剖析與 PipeWire 路由。
* 🔋 **[S0ix 睡眠模式與電源管理](docs/zh-TW/deep-dive/power-and-suspend.md)**：
  ASPM 節能、Wi-Fi WoWLAN 耗電優化。

### 🐧 各發行版專屬指南

* [Ubuntu & Debian 配置手冊](docs/zh-TW/distros/ubuntu-debian.md)
* [Fedora & Silverblue 配置手冊](docs/zh-TW/distros/fedora.md)
* [Arch Linux & EndeavourOS 配置手冊（含 PKGBUILD）](docs/zh-TW/distros/arch-linux.md)
* [openSUSE Tumbleweed 配置手冊](docs/zh-TW/distros/opensuse.md)
* [NixOS 宣告式配置手冊](docs/zh-TW/distros/nixos.md)

---

## 🧩 核心功能模組介紹

### 🖐️ 指紋辨識模組 (`fingerprint/`)

HP Pro c640 搭載 FPC1025 Match-on-Chip 感應器，透過 ChromeOS EC 控制器
(`/dev/cros_fp`) 溝通。本專案整合了經過深度審計與修復的 **`crfpmoc`** 驅動，並支援 **混合 A+C 架構**：

* **混合快速安裝**：自動自 GitHub Releases 下載對應發行版預編譯包（`.deb`、`.rpm`、`.pkg.tar.zst`），秒級安裝；離線或無套件時自動切換為本地源碼編譯（Plan A），
  僅在套件經證明不存在且未嘗試候選/相依交易時才如此。
* 採用 50ms 延遲狀態機輪詢，徹底解決 Linux 核心缺少中斷導致的 epoll 飢餓問題。
* 弱指標記憶體守護，杜絕 Use-After-Free 隱患。
* `/var/lib/fprint/crfpmoc.key` 獨立隨機加密種子（權限 `0600`）。
* 提供 Debian `.deb`、Arch PKGBUILD、RPM Spec 與獨立源碼包。

### 🔊 音效子系統 (`audio/`)

Comet Lake SOF DSP 音效透過 ALSA UCM2 拓撲完美啟用：

* 內建立體聲喇叭：PCM 5 (`max98357a`)。
* 3.5mm 耳機孔：PCM 0 (`rt5682`)，支援自動插拔切換。
* 數位麥克風陣列：PCM 1（DMIC Split 分流為雙聲道）。
* 提供 PipeWire ACP Phantom Jack 修復補丁 ([patches/acp-phantom-jack.patch](audio/patches/acp-phantom-jack.patch))。

### ⌨️ 鍵盤頂排映射 (`keyboard/`)

* **方案 A（預設推薦）**：`systemd-hwdb` 核心層映射，零資源消耗，支援 TTY、X11 與 Wayland。
* **方案 B（進階雙模）**：安裝並驗證 `keyd` 設定檔
  ([keyboard/keyd/cros.conf](keyboard/keyd/cros.conf))，支援 Search 鍵「短按
  CapsLock、長按 Super」，按住 Super 轉換頂排為標準 F1-F10。預設
  Search+Backspace 會送出前進刪除（`--backspace-delete=search`）；
  `--backspace-delete=alt` 則將該組合鍵改到 **LeftAlt**+Backspace
  （RightAlt/AltGr 不變；會取代傳統的 LeftAlt+Backspace「刪除前一字」行為——見
  [keyboard/README.md](keyboard/README.md)）。Backspace-delete 已於 2026-12-10
  在 keyd 2.5.0-5 實機驗證（見 [docs/verification.md](docs/verification.md)）；
  以下 2026-10-31 的驗證涵蓋的是雙重角色映射。已於 2026-10-31
  安裝並驗證：虛擬 uinput 測試通過（`keyboard/tests/keyd-dualrole-uinput.py`），
  且實體按鍵被動擷取（`capture-keyd-output.py`）確認單獨長按可開啟 GNOME
  總覽、亮度/音量/靜音正常反應。

### 🔋 ChromeOS EC 控制與電池保護 (`ec/`)

透過 `/dev/cros_ec` 與 ChromeOS Embedded Controller 進行硬體級通訊：

* **90% 電池壽命保護守護服務**：透過硬體 AC 旁路供電（`idle` 模式，0 mA 電流），徹底杜絕長時間插電過充與微循環老化。
* **休眠 0 空窗防護**：專屬 `systemd-sleep` 喚醒鉤子，確保在 S3 深度睡眠喚醒時立即套用保護，不發生延遲充電。
* **EC 健康儀表板與溫控**：即時讀取電池健康度、風扇轉速、主機板 3 處熱敏電阻溫度，並支援 0-RPM 靜音打字模式。

---

## 🙏 致謝與鳴謝

特別感謝以下開源專案、貢獻者與社群為 ChromeOS 與 Linux 跨平台硬體支援所奠定的基礎：

* **Abhinav Baid**：原創 `crfpmoc` (ChromeOS Match-on-Chip) libfprint 驅動程式作者。
* **Felix Niederer**：`crfpmoc` 驅動程式早期維護與架構貢獻。
* **Michael Evans**：協議擴展與多版本修復貢獻。
* **[Marco Trevisan (Treviño)](https://github.com/3v1n0)** 及
  **[libfprint / freedesktop.org](https://gitlab.freedesktop.org/libfprint/libfprint)**
  團隊：強大且健全的 Linux 生物識別驅動框架。
* **[MrChromebox](https://mrchromebox.tech/)** 與
  **[Chrultrabook Project](https://chrultrabook.com/)** 社群：提供卓越的
  Coreboot / UEFI Full ROM 韌體與 Chromebook Linux 社群支援。
* **[WeirdTreeThing](https://github.com/WeirdTreeThing)**：維護 Chromebook Linux Audio UCM 配置。
* **[ChromiumOS Embedded Controller (EC) Team](https://chromium.googlesource.com/chromiumos/platform/ec/)**：
  開源的 ChromeOS EC Host Commands 與 FPMCU 協議規範。

---

## 📜 開源協議與合規宣告

本專案遵循 [REUSE Specification 3.3](https://reuse.software/) 與 [SPDX 標準](https://spdx.dev/) 實施嚴謹的混合授權管理：

| 組件模組 | 適用路徑 | 授權條款 (SPDX) | 授權全文檔案 |
| :--- | :--- | :--- | :--- |
| **主控腳本與工具** | `setup.sh`, `scripts/`, `lib/`, `power/`, `ec/` | **MIT License** | [`LICENSES/MIT.txt`](LICENSES/MIT.txt) |
| **指紋辨識驅動與測試** | `fingerprint/driver/`, `fingerprint/tests/` | **LGPL-2.1-or-later** | [`LICENSES/LGPL-2.1-or-later.txt`](LICENSES/LGPL-2.1-or-later.txt) / [`COPYING.LGPL`](COPYING.LGPL) |
| **音訊 UCM 拓撲設定** | `audio/ucm/` | **BSD-3-Clause** | [`LICENSES/BSD-3-Clause.txt`](LICENSES/BSD-3-Clause.txt) |
| **硬體按鍵資料庫與說明** | `keyboard/90-*.hwdb`, `docs/` | **CC0-1.0 / MIT** | [`LICENSES/CC0-1.0.txt`](LICENSES/CC0-1.0.txt) |

> [!NOTE]
> 各上游著作權人聲明（Abhinav Baid, WeirdTreeThing, Marco Trevisan, ALSA Project,
> ChromiumOS Authors）、致謝清單與衍生修改記錄請詳閱 [**`CREDITS.md`**](CREDITS.md)。
