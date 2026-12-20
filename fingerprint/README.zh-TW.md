[English](README.md) | [繁體中文](README.zh-TW.md)

# 指紋辨識配置 (ChromeOS Match-on-Chip `crfpmoc`)

本模組提供針對 **HP Pro c640 Chromebook** (Google `dratini` / `hatch`) 上
**FPC1025 Match-on-Chip (MoC)** 指紋感測器的完整說明、驅動源碼參考、跨發行版原生打包模板
以及自動化安裝管理工具。

---

## 🔍 工作原理

HP Pro c640 上的指紋感測器透過專屬 SPI 連接至 ChromeOS 指紋微控制器（FPMCU），
並經由 Linux 核心的 `/dev/cros_fp` 字元裝置介面暴露給使用者空間。

### 標準 Linux 環境下的技術難題

1. **缺失 ACPI GPIO 中斷**：在一般通用 Linux 發行版中，FPMCU 的 ACPI 中斷線未綁定至
   `cros_ec_chardev` 事件等待佇列。因此，使用標準 `epoll` 或 `GPollableInputStream`
   監聽手指觸控時永遠不會觸發事件。
2. **金鑰加密與 Seed 管理**：Match-on-Chip 感測器需要啟動中的加密 Seed 與使用者 Context
   才能解密存放在 MCU RAM 中的指紋特徵模板。
3. **特徵模板序列化**：主機驅動必須以 Little-Endian `FP_TEMPLATE_COMMIT` 旗標對指紋模板進行分塊傳輸。

### `crfpmoc` 的加固解決方案

* **50ms 延遲狀態機輪詢迴圈 (SSM Polling)**：在 GLib 狀態機中採用非阻塞單次
  `poll(&pfd, 1, 0)` + `read(fd)` 輪詢，徹底解決無中斷環境下的 epoll 卡死問題。
* **弱指標狀態機保護 (Weak-pointer Guard)**：在取消註冊或逾時期間防止 Use-After-Free (UAF)
  記憶體崩潰。
* **持久化金鑰衍生**：於 `/var/lib/fprint/crfpmoc.key` 生成並維持 32 位元組獨立隨機金鑰（權限 `0600`）。
* **零繞過身分驗證**：確保驗證與比對作業在遇到非預期硬體回應或錯誤時絕不誤報成功。

---

## 🛠️ 安裝與管理

### 自動化安裝（混合 A+C 架構）

內建的安裝腳本會自動偵測您的 Linux 發行版（Ubuntu/Debian、Fedora、Arch Linux、openSUSE），
優先從 GitHub Releases 取得快速的**預編譯安裝包（Plan C）**，且僅在沒有可用候選套件、
套件經證明不存在、並且未嘗試任何候選/相依交易時（例如離線且套件經證明不存在），才
fallback 至**本地源碼編譯（Plan A）**。若套件已存在（健康/髒污/未知）但無可用候選，
或候選/相依交易已嘗試且失敗，腳本會停止並顯示復原指引，不會 fallback 至源碼編譯，
也不會設定 PAM（PAM 只會在通過驗證後才設定）：

```bash
chmod +x install-fingerprint.sh
# 預設混合模式（優先檢查預編譯包，失敗自動 fallback 至源碼編譯；見上方 fallback 條件）：
./install-fingerprint.sh

# 強制從源碼編譯（Plan A：拉取鎖定 Commit + 覆蓋加固驅動）：
./install-fingerprint.sh --source
```

只有從遠端下載套件時才需要暫存下載目錄。若無法建立該目錄，安裝程式會在下載、
安裝套件、改用原始碼編譯或設定 PAM 前停止。此時可能已記錄加密種子的擁有權，
也可能已設定 udev 規則與休眠 hook、建立 `plugdev` 群組或將使用者加入該群組。
請檢查 `$TMPDIR`（通常是 `/tmp`）的可用空間
與寫入權限後重試。若決定放棄安裝，請在此目錄執行 `./install-fingerprint.sh --uninstall`
以還原已追蹤的變更。

在 Debian 上，安裝套件失敗後執行清理時，僅在查無套件紀錄，或狀態為
`deinstall ok config-files`（仍保留設定檔）、`purge ok not-installed` 時，
才會確認套件的執行檔已移除。嘗試移除套件前後都會進行這項檢查。其他
`config-files` 或 `not-installed` 狀態即使與初次查詢時相同，仍需手動確認。

**若看到「Fingerprint activation unverified」**，表示驅動程式安裝與 PAM
設定已完成，但服務重啟或裝置檢查失敗。這兩項檢查失敗本身不會改變安裝程式的結束碼。
註冊指紋前，請查看 `journalctl -u fprintd.service -b` 並確認 `/dev/cros_fp` 存在，
再執行 `sudo systemctl restart fprintd.service` 和 `fprintd-list "$USER"`。

**支援的 CLI 參數**：

* `./install-fingerprint.sh --install`（或 `-i`）：預設混合安裝模式。
* `./install-fingerprint.sh --source`（或 `--build`）：強制從原始碼編譯安裝（Plan A）。
* `./install-fingerprint.sh --clean-local-libfprint`：適用於實際執行源碼安裝的情況——
  使用 `--source` 時，或混合安裝 fallback 至源碼編譯時（直接執行安裝腳本，或透過
  `setup.sh --fingerprint`/`--all`）；用於清理既有的 `/usr/local` libfprint 檔案。
  除了 GIR 檔案和標頭檔，也會檢查 `/usr/local/lib`、`/usr/local/lib64`
  和 `/usr/local/lib/<multiarch>` 下的 `libfprint-2.so*`、
  `pkgconfig/libfprint-2.pc` 與 `girepository-1.0/FPrint-2.0.typelib`。
  未給此旗標時，安裝程式會拒絕刪除衝突檔案。給予時，則先備份再移除，然後安裝。
  安裝程式會逐一檢查路徑，再合併指向同一目錄項目的符號連結別名。若綁定掛載
  （bind mount）讓同一目錄項目具有不同的正規路徑，或有無效或無法還原的衝突檔案，
  安裝程式就會拒絕刪除任何檔案。建置期間才出現的
  衝突，會在建立任何安裝計畫紀錄前被拒絕（晚期拒絕不會留下計畫紀錄）。此旗標僅適用於
  CLI（環境變數 `CLEAN_LOCAL_LIBFPRINT` 會被忽略），直接執行安裝腳本時若搭配
  `--check`、`--uninstall` 或 `--prebuilt`，腳本會警告並忽略此旗標。
* `./install-fingerprint.sh --prebuilt`（或 `--pkg`）：強制僅使用預編譯安裝包（Plan C）
  （預編譯交易失敗或已嘗試均不會自動 fallback 至源碼編譯；詳見上方說明）。
* `./install-fingerprint.sh --release-tag <TAG>`：指定下載預編譯包的 GitHub Release 版本標籤。
* `./install-fingerprint.sh --check`（或 `-c`）：檢查指紋硬體節點、驅動與已註冊指紋狀態。
* `./install-fingerprint.sh --dry-run`（或 `-n`）：預覽安裝流程，不改動系統檔案。
* `./install-fingerprint.sh --uninstall`（或 `-u`）：還原 udev 規則與受追蹤檔案，
  並還原備份的系統檔案。`libfprint-crfpmoc` package 僅在本專案記錄擁有它
  （`packages[]`）時才會被移除；否則原地保留並給出手動移除警告——見
  [UNINSTALL.md](../docs/UNINSTALL.md)。

---

## 📦 發行版原生套件打包

休眠喚醒後的重試修補包含在 `1.94.10-3`（Fedora 42 為 `1.94.10-3.fc42`）。
安裝器優先選擇專案內版本最高的有效套件，其次才檢查目前工作目錄。本機沒有符合
檔名的套件時，才會依序尋找 `-3`、`-2`、`-1` 的發行資產。舊版未包含這項修補。
若只找到舊版，可在尚未安裝套件的系統上使用 `--source`。

對於偏好使用發行版套件管理器（APT / DNF / Pacman）的使用者：

* **Debian / Ubuntu**：執行 [`packaging/build-deb.sh`](packaging/build-deb.sh) 構建
  `.deb` 安裝包（使用 `dpkg -i` 安裝）。
* **Arch Linux / EndeavourOS**：使用提供的 [`packaging/PKGBUILD`](packaging/PKGBUILD)
  搭配 `makepkg -si`。
* **Fedora / openSUSE**：使用 [`packaging/libfprint-crfpmoc.spec`](packaging/libfprint-crfpmoc.spec)
  搭配 `rpmbuild`。
* **獨立完整原始碼包**：執行 [`packaging/create-source-tarball.sh`](packaging/create-source-tarball.sh)
  生成已內建加固驅動的完整源碼壓縮檔。

---

## 🧪 使用與驗證

### 1. 註冊指紋

```bash
# 註冊預設手指（右手食指）
fprintd-enroll "$USER"

# 或指定特定手指：
fprintd-enroll -f right-thumb "$USER"
fprintd-enroll -f left-index-finger "$USER"
```

### 2. 驗證已註冊指紋

```bash
fprintd-verify "$USER"
```

### 3. 列出已註冊指紋

```bash
fprintd-list "$USER"
```

### 4. 刪除已註冊指紋

```bash
fprintd-delete "$USER"
```

### 5. 系統身分驗證測試

* **Sudo 授權**：清除時間戳快取進行測試：

  ```bash
  sudo -k && sudo whoami
  ```

  *（`-k` 參數會重置 sudo 快取，確保必定彈出指紋辨識提示）。*
* **螢幕鎖定解鎖**：按下 `Super + L` 鎖定，輕觸指紋感測器即可瞬間解鎖。

> [!NOTE]
> **PAM 配置策略（單一堆疊無競爭）**：安裝程式刻意將 `pam_fprintd` **移出 `common-auth`**，
> 僅在 **`/etc/pam.d/sudo`** 中啟用。GDM 登入與鎖定畫面則由專屬的 `gdm-fingerprint`
> PAM 服務處理。若在 `common-auth` 中也啟用指紋，解鎖時 `gdm-password` 與
> `gdm-fingerprint` 會同時搶佔設備（Claim Race），導致指紋提示消失（詳見
> [TROUBLESHOOTING.md §13](../docs/TROUBLESHOOTING.md) 與 GNOME/gdm#1071）。

> [!NOTE]
> **休眠喚醒處理**：安裝程式安裝 `systemd/fprintd-sleep.sh`，休眠前停止
> fprintd，並將停止結果與喚醒事件記錄到 system journal。目前的驅動原始碼僅在開啟裝置時
> 查詢 `FP_INFO` 收到 `INVALID_COMMAND` 才會針對此錯誤重試開啟裝置。這與其他可重試的
> open 錯誤共用 8 次重試上限，每次間隔 500 毫秒；包含初次嘗試，整個 open 流程
> 最多執行 9 次。若裝置不支援 `FP_INFO`，可能多等
> 4 秒，另加 I/O 時間。取消即停止重試。此規則不適用於設定事件遮罩或身分驗證。
> `FP_CONTEXT` 在後續驗證或註冊時才執行。S3 後首次解鎖仍可能沒有指紋提示，詳見
> [issue #83](https://github.com/samson1357924/hp-pro-c640-chromebook-linux/issues/83)。
> 必要時使用密碼。預編譯套件可能含較舊驅動。請確認版本，或使用 `--source`
> 編譯目前原始碼。安裝的 hook 與驅動版本可能不同。

> [!NOTE]
> **冷開機登入 vs 鎖定畫面（GNOME Keyring 機制）**：
> 在 Linux 桌面環境（如 GNOME/GDM）中，冷開機首次登入需要輸入使用者密碼以解密
> GNOME Keyring（儲存 Wi-Fi 與瀏覽器密碼之金鑰環）。登入後的螢幕鎖定解鎖（`Super + L`）、
> PAM 授權與 `sudo` 均可直接透過指紋快速驗證。

---

## ❓ 常見問題與疑難排解

### 1. `/dev/cros_fp: Permission denied`

請確認 udev 規則已載入且使用者已加入 `plugdev` 群組：

```bash
sudo cp 60-cros-fp.rules /etc/udev/rules.d/
sudo udevadm control --reload-rules && sudo udevadm trigger --subsystem-match=misc
sudo usermod -aG plugdev "$USER"
```

### 2. 加密金鑰權限 (`crfpmoc.key`)

持久化加密 Seed 必須屬於 `root:root` 且具備嚴格權限：

```bash
sudo chmod 0600 /var/lib/fprint/crfpmoc.key
```

### 3. `fprintd` 服務偵錯

檢視即時驅動日誌與狀態轉換：

```bash
sudo journalctl -u fprintd -f
```

---

## 📁 驅動源碼與單元測試

* [`driver/crfpmoc.c`](driver/crfpmoc.c)：核心驅動狀態機、50ms 輪詢迴圈與弱指標記憶體防護。
* [`driver/crfpmoc.h`](driver/crfpmoc.h)：ChromeOS EC Host Command 結構、MKBP 位元遮罩與封包定義。
* [`driver/crfpmoc-ec-transfer.c`](driver/crfpmoc-ec-transfer.c)：透過 `/dev/cros_fp` 執行的非同步 `ioctl` 傳輸。
* [`driver/crfpmoc-ec-transfer.h`](driver/crfpmoc-ec-transfer.h)：傳輸生命週期與回呼標頭檔。
* [`tests/test-crfpmoc-unit.c`](tests/test-crfpmoc-unit.c)：獨立的純 C 語言單元測試套件。

---

## 🙏 致謝 (Credits)

* **Abhinav Baid**、**Felix Niederer**、**Michael Evans**、
  **[Marco Trevisan (Treviño)](https://github.com/3v1n0)** 及 **libfprint 團隊**。
* **[ChromiumOS EC 團隊](https://chromium.googlesource.com/chromiumos/platform/ec/)** 與
  **[Chrultrabook 專案社群](https://chrultrabook.com/)**。
