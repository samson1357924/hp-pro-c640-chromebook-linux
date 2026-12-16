[English](https://github.com/samson1357924/hp-pro-c640-chromebook-linux/blob/main/README.md) | [繁體中文](https://github.com/samson1357924/hp-pro-c640-chromebook-linux/blob/main/README.zh-TW.md)

# 🔬 深度技術解析：S0ix 睡眠模式、ASPM 節能與電源管理

本文深入分析 **HP Pro c640 Chromebook** (Comet Lake-U / `dratini`) 在 Linux 系統下的 S0ix Modern Standby 機制、休眠耗電調校與喚醒事件管理。

---

## 1. s2idle (S0ix) vs S3 (Deep Sleep)

在本機（Ubuntu、kernel 7.0）上，韌體**同時提供**兩種休眠模式，且預設為 **S3 deep sleep**：

```bash
cat /sys/power/mem_sleep
# 本機（Dratini + 現行韌體）實際輸出：s2idle [deep]
```

方括號標示目前的預設模式。最近一次休眠記錄確認 deep sleep 確實被使用且功能正常：

```text
PM: suspend entry (deep)
```

這推翻了「Coreboot / MrChromebox UEFI 韌體僅提供 s2idle」的舊假設：可用模式取決於確切的韌體版本與核心，請在自身安裝環境讀取 `/sys/power/mem_sleep` 實測確認，不要直接沿用假設。

兩種模式差異如下：

* **S3 (`deep`)**：平台執行真正的系統休眠（記憶體自刷新、SPM 轉換、整機低功耗），但喚醒需數秒。
* **s2idle (S0ix Modern Standby)**：核心不進入韌體定義的休眠狀態，而是停止 CPU 核心、讓 SoC 嘗試進入 Package C10 (SLP_S0#) 超低功耗狀態，具備毫秒級瞬間喚醒。

執行期切換預設模式：

```bash
echo deep | sudo tee /sys/power/mem_sleep
# 或改用 S0ix Modern Standby：
echo s2idle | sudo tee /sys/power/mem_sleep
```

若要永久生效，請在 `/etc/default/grub` 的 `GRUB_CMDLINE_LINUX_DEFAULT` 加入 `mem_sleep_default=deep`（或 `=s2idle`）並執行 `sudo update-grub`。

---

## 2. 自動化 S0ix 診斷（`scripts/check-s0ix.sh`）

`scripts/check-s0ix.sh` 會檢查平台是否支援 S0ix（`s2idle`）、讀取 debugfs 中的
Intel PMC `slp_s0_residency_usec` 計數器，並可選擇執行計時的
`rtcwake -m freeze` 休眠以量測 SLP_S0 residency 差值。

### 使用方式

```bash
./scripts/check-s0ix.sh              # info 模式（預設）：不休眠
./scripts/check-s0ix.sh --test-suspend  # 或 -t：計時休眠測試
./scripts/check-s0ix.sh --help       # 或 -h：顯示用法與退出碼
```

info 模式不會進入休眠，也不會修改電源設定：回報支援的休眠模式、目前 SLP_S0
residency 計數器與 PCIe ASPM 狀態；對預設 PMC 路徑可能自動掛載 debugfs，所有
PMC 探測／讀取皆透過 sudo 執行，並可能寫入自身的診斷日誌。PMC substate
requirements 僅在 `--test-suspend` 模式且量得 delta 為 0 時才會印出。
`--test-suspend`（別名 `-t`）會先檢查休眠前閘門（已宣告 s2idle 且早期 BEFORE
計數器有效——僅作可用性檢查），並在實際執行所用的同一個 `sudo` 特權環境中
探測 `rtcwake` 是否可用，等待休眠前延遲後，於休眠前立即重新讀取有效的
BEFORE 基準值，再執行 `sudo rtcwake -m freeze -s "$C640_S0IX_SUSPEND_SECONDS"`；
喚醒後立即（休眠後延遲之前）取樣 AFTER，待休眠後延遲走完再比較有效
BEFORE/AFTER 計數器。`--help`/`-h` 會印出用法並以 `0` 結束。

### 退出碼

| 代碼 | 意義 |
| :--- | :--- |
| `0` | 通過／可評估：info 模式確認支援 s2idle 且 PMC 計數器可讀、為數值（未執行休眠）；測試模式量得 delta >= 門檻 |
| `1` | 失敗：測試模式 delta == 0（計數器未增加，未量得 SLP_S0 residency——誠實回報，不宣稱特定裝置阻擋），或 `rtcwake` 在 sudo 特權環境中不存在／非零結束 |
| `2` | 部分：測試模式 `0 < delta < 門檻` |
| `3` | 無法使用：`mem_sleep` 不可讀／空白、未宣告 s2idle、PMC 計數器不可用／無效、sudo 特權 `rtcwake` 可用性探測失敗（sudo／shell 探測無法執行）、delta < 0（計數器重置／回繞＝無效且不可比較的量測），或 info 模式無法評估 S0ix |
| `64` | 用法／設定錯誤：未知選項、多餘位置參數，或 `C640_S0IX_*_SECONDS` 值無效；不會執行休眠／`rtcwake` |

通過門檻 = 所設定休眠時間的 70%：
`PASS_THRESHOLD_US = SUSPEND_SECONDS * 700000`。所要求的休眠時間窗決定門檻
（預設 10 秒窗即為 `7,000,000 µs`），但 delta 本身量測的是休眠前立即取樣與
喚醒後立即取樣之間的差值：休眠前／後的等待皆不計入。每個取樣與休眠／喚醒
之間仍有微小的 sudo 交接間隙（若 sudo 需提示輸入憑證則間隙會更大；建議使用
已快取的憑證以縮短區間），因此應將 delta 解讀為包覆休眠的區間，而非僅為休眠期間
的計數器。delta 為 0 視為失敗（`1`）並使用誠實措辭；delta 為負
代表計數器重置／回繞，屬於無效量測（`3`）。

`--test-suspend` 模式下，BEFORE/AFTER 計數器驗證與 `s2idle`/`mem_sleep` 閘門
嚴格 fail-closed：若 `mem_sleep` 不可讀／空白、未宣告 `s2idle`，或 BEFORE PMC
計數器不可用／非數值／超出範圍，腳本會在**休眠前**以 `3` 結束，絕不呼叫
`rtcwake`。兩次 BEFORE 讀取皆 fail-closed 且不會觸發休眠：探測／休眠前等待
之前的早期可用性檢查，以及休眠前等待之後、休眠前立即重新讀取的有效基準值
（若重新讀取失敗，腳本以 `3` 結束並拒絕休眠）。AFTER 取樣失敗時，腳本會在
喚醒後立即以 `3` 結束，跳過休眠後等待。

### 權限與 Debugfs 模型

* PMC 探測（`sudo test -e`/`-f`）與計數器讀取（`sudo cat --`）皆透過 `sudo`
  以相同權限執行；不信任未提權的路徑檢查。
* `rtcwake` 可用性會在實際執行所用的同一個 `sudo` 特權環境中探測
  （`sudo sh -c 'command -v -- rtcwake'`），因此使用者／sudo 的 PATH 差異
  （例如僅位於 sbin 的工具或 sudo `secure_path`）不會造成誤報「找不到」。
  缺少 `rtcwake` 會以 `1` 結束；sudo／shell 特權探測失敗則以 `3` 結束。
* Debugfs 通常僅 root 可存取（`0700`）：腳本從不放寬其權限或變更擁有者。
* 對預設 PMC 路徑，腳本會檢查 `/proc/mounts`（可由 `C640_S0IX_MOUNTS_FILE`
  覆寫）中 `/sys/kernel/debug` 是否已掛載 `debugfs`，僅在缺少時嘗試
  `sudo mount -t debugfs none /sys/kernel/debug`。自訂 `C640_PMC_DIR` 絕不觸發
  自動掛載。

### 環境變數接口

| 變數 | 預設值 | 有效範圍／備註 |
| :--- | :--- | :--- |
| `C640_PMC_DIR` | `/sys/kernel/debug/pmc_core` | PMC debugfs 目錄；自訂路徑會略過自動掛載 |
| `C640_MEM_SLEEP_FILE` | `/sys/power/mem_sleep` | 休眠模式宣告檔案 |
| `C640_S0IX_PRE_SLEEP_SECONDS` | `3` | ASCII 十進位整數 `0..86400`；有效 BEFORE 基準值會在此等待後立即重新取樣 |
| `C640_S0IX_SUSPEND_SECONDS` | `10` | ASCII 十進位整數 `1..86400`；通過門檻為此值的 70% |
| `C640_S0IX_POST_SLEEP_SECONDS` | `2` | ASCII 十進位整數 `0..86400`；AFTER 取樣在此等待之前進行，此等待在取樣後走完 |
| `C640_S0IX_MOUNTS_FILE` | `/proc/mounts` | 用於偵測 debugfs 掛載的掛載表 |

計數器驗證接受 ASCII 十進位數字，並容許前後 ASCII 空白（會去除）；時間長度
環境變數值僅接受 ASCII 十進位數字（不可含空白）。所有驗證皆僅接受 ASCII、不受
locale 影響。無效的時間長度值會以 `64` 結束，且不觸碰硬體。

> [!WARNING]
> `--test-suspend` 會執行真實的休眠／喚醒週期。實際休眠行為與 SLP_S0
> residency 取決於硬體與韌體；請在明確意圖下執行，勿在遠端連線中測試，以免
> 喚醒失敗導致機器無法連線。

---

## 3. 避免 Suspend 異常耗電調校清單

若蓋螢幕待機過夜耗電超過 5~8%，請依序檢查以下三項：

### (1) 停用 Wi-Fi 背景網路喚醒 (WoWLAN)

Intel AX201 Wi-Fi 在睡眠時若收到多播封包可能反覆喚醒 SoC：

```bash
sudo iw phy phy0 wowlan disable
```

可將此指令寫入 `/etc/rc.local` 或 systemd sleep hook。

### (2) 強制啟用 PCIe ASPM (Active State Power Management)

確保 NVMe SSD 與 PCIe 匯流排能進入 L1 節能狀態：
編輯 `/etc/default/grub`：

```ini
GRUB_CMDLINE_LINUX_DEFAULT="quiet splash pcie_aspm=force"
```

更新引導：`sudo update-grub`。

### (3) 檢視 ACPI 喚醒源 (`/proc/acpi/wakeup`)

Dratini 觸控板 (`GPE0_DW0_21`) 與指紋辨識器 (`GPE0_DW0_23`) 具備喚醒能力。若
放入背包受壓導致意外開機，可透過以下指令檢查並適度停用喚醒源：

```bash
cat /proc/acpi/wakeup
# 停用特定設備喚醒 (例如 TPAD):
# echo TPAD | sudo tee /proc/acpi/wakeup
```

---

## 4. ChromeOS EC v1 (Dratini) 電源與充電控制架構

**HP Pro c640 Chromebook** (Comet Lake-U / `dratini`) 搭載 Nuvoton NPCX796F Embedded Controller (EC)，
運行 ChromeOS EC 韌體（版本 `dratini_v2.0.2851`）。

### EC API 世代差異與硬體 AC 旁路

* **EC v2/v3 (較新款 Chromebook 與 Framework)**：支援韌體層級的電池維持器
  (`chargecontrol normal <lower> <upper>`)，由 EC 內部硬體自動維持電量區間。
* **EC v1 (HP Pro c640 Dratini)**：實作標準三狀態充電控制：
  * `normal` (0)：正常充電至 100%。
  * `idle` (1)：**硬體 AC 旁路模式 (AC Bypass)**（以 `idle`／`inhibit-charge` 要求停止對電池充電，
    使整機直接由變壓器供電；sysfs `charge_behaviour` 適用時，停止充電狀態由最終 read-back 驗證，
    僅 `ectool` accepted 的結果則硬體狀態未經驗證）。
  * `discharge` (2)：插電時強制由電池放電。

因為本機 EC 韌體屬於 v1 架構，不支援 Sustainer 區間指令（會回傳 `ERROR: Old EC doesn't support sustainer`），
因此充電門檻必須由作業系統層級主動判定與管理。

### 雙軌容錯控制：sysfs + ectool

本專案實作了核心與硬體雙軌相容機制：

1. **Linux 核心 sysfs (`cros_charge_control`)**：寫入 `inhibit-charge` 或 `auto` 至
   `/sys/class/power_supply/BAT0/charge_behaviour`。
2. **EC 原生 Host Command (`ectool`)**：透過 `/dev/cros_ec` LPC 介面發送
   `ectool chargecontrol idle` 或 `normal`。

---

## 5. 休眠與開機「0 空窗保護機制」 (Zero-Window Gap Protection)

傳統電池門檻輪詢腳本在「冷開機」與「S3 休眠」時容易出現過充空窗：

1. **開機啟動空窗**：傳統 systemd 服務在 `After=multi-user.target` 啟動時距離核心初始化約有 18~20 秒延遲，
   可能導致開機期間短暫全速充電。
2. **S3 休眠輪詢凍結**：進入 S3 休眠時，使用者空間的輪詢行程 (`sleep 30`) 會被 cgroup freezer 凍結；
   若休眠期間插上變壓器，可能造成未受控充電。

### 解決方案：sysinit Target + systemd-sleep 喚醒鉤子

* **開機提早啟動**：`c640-battery-limit.service` 設定為 `After=sysinit.target`，在開機 ~1.5 秒內即刻就緒。
* **喚醒鉤子**：`/usr/lib/systemd/system-sleep/c640-ec-sleep.sh` 在系統自 S3/S0ix 喚醒時
  （`post` 鉤子）重新評估電池上限。Python subprocess session 將 evaluation 限制在 2 秒內，
  逾時會終止整個 process group；degraded 日誌則另限 1 秒。若 evaluation 失敗、逾時或沒有 Python 3，
  hook 會記錄 degraded 結果並成功結束，讓 resume 繼續；
  正常運作的 daemon 會在下一次輪詢重試。
* **硬體 S3 保持特性**：經實機測試驗證，處於 `idle` (0 mA) 狀態的 EC 晶片在經歷 S3 deep sleep 休眠後，
  喚醒時仍持續精確維持 0 mA AC 旁路，不發生狀態丟失。

---

## 6. Standalone `ectool` 建置與使用指南

若要在標準 Linux (Ubuntu, Debian, Fedora, Arch) 上與 ChromeOS EC 直接通訊：

### 原始碼編譯 (`DHowett/ectool`)

```bash
# 安裝編譯依賴
sudo apt install -y cmake build-essential pkg-config libftdi1-dev libusb-1.0-0-dev

# 下載並編譯
git clone --depth=1 https://github.com/DHowett/ectool.git
cd ectool
mkdir build && cd build
cmake -DCMAKE_BUILD_TYPE=Release ..
make -j$(nproc)

# 安裝
sudo install -D -m 0755 src/ectool /usr/local/bin/ectool
```

### `c640-ec-control` 常用指令

```bash
# 查看完整 EC 儀表板（電池詳細數據、風扇轉速、主機板 3 處熱敏電阻溫度、鍵盤背光）
c640-ec-control status

# 單次評估並套用 90% 上限（持續執行需啟用 service）
c640-ec-control battery-limit 90

# 抑制電池充電（充電被抑制；僅在有 AC 時由 AC 供電——sysfs
# charge_behaviour 已驗證，或 ectool accepted 而硬體狀態未經驗證）
c640-ec-control battery-idle

# 恢復 100% 完整充電模式
c640-ec-control battery-full

# 風扇靜音模式（打字 0 RPM 靜音） / 恢復自動溫控
c640-ec-control fan-silent
c640-ec-control fan-auto
```
