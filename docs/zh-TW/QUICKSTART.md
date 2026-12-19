[English](https://github.com/samson1357924/hp-pro-c640-chromebook-linux/blob/main/README.md) | [繁體中文](https://github.com/samson1357924/hp-pro-c640-chromebook-linux/blob/main/README.zh-TW.md)

# 🚀 快速上手指南 (Quick Start Guide)

本指南將在幾分鐘內引導您（指紋驅動編譯時間較長）在 **HP Pro c640 Chromebook** (Google `dratini` / `hatch`) 上完成所有硬體驅動配置。

---

## ⚡ 一鍵全自動安裝 (One-Liner Setup)

複製並執行以下指令，全自動安裝頂排鍵盤映射、ALSA UCM2 音效配置與 `crfpmoc` 指紋驅動：

```bash
git clone https://github.com/samson1357924/hp-pro-c640-chromebook-linux.git ~/projects/hp-pro-c640-chromebook-linux
cd ~/projects/hp-pro-c640-chromebook-linux
chmod +x setup.sh
./setup.sh --all
```

---

## 🧭 常用指令一覽

| 目的 | 指令 |
| :--- | :--- |
| **一鍵全功能安裝** | `./setup.sh --all` |
| **僅安裝音訊 UCM 配置** | `./setup.sh --audio` 或 `./audio/install-audio.sh` |
| **僅安裝指紋驅動與 PAM** | `./setup.sh --fingerprint` 或 `./fingerprint/install-fingerprint.sh` |
| **僅安裝鍵盤頂排映射＋背光同步** | `./setup.sh --keyboard` 或 `./keyboard/install-keyboard.sh`（加 `--with-keyd` 啟用 Search 輕點=CapsLock 長按=Super） |
| **僅安裝電源管理調校** | `./power/install-power.sh` |
| **啟用 90% 電池保護服務** | `./ec/install-ec.sh --enable-battery-limit` |
| **系統硬體綜合診斷** | `./setup.sh --check` 或 `./scripts/detect-hardware.sh` |
| **預覽所有變更 (Dry-Run)** | `./setup.sh --all --dry-run` |
| **一鍵解除安裝與還原** | `./setup.sh --uninstall` |

---

## 🖐️ 指紋快速登錄

安裝完成後，使用標準 `fprintd` 工具登錄指紋：

```bash
# 1. 登錄預設手指 (右手食指)
fprintd-enroll "$USER"

# 2. 驗證指紋
fprintd-verify "$USER"

# 3. 測試 sudo 認證 (使用 -k 清除現有 sudo 快取)
sudo -k && sudo whoami
```

---

## 🔊 音效即時測試

```bash
# 測試立體聲喇叭輸出 (speaker-test/aplay 來自 alsa-utils；wpctl 隨 wireplumber 提供)
speaker-test -c 2 -t wav

# 查看當前音效設備狀態
wpctl status
```

---

## 🔋 EC 與電池保護測試

```bash
# 查看完整 EC 健康度儀表板（電池、風扇、全板溫度）
c640-ec-control status

# 設定 90% 充電上限保護（具備自動 AC 旁路）
c640-ec-control battery-limit 90

# 打字靜音模式（風扇 0 RPM）
c640-ec-control fan-silent
```

> **`c640-ec-control` 寫入指令的結果合約**（`battery-*`、`fan-*`、
> `kblight`）：結束碼 `0` 為 DONE、`1` 為 failed、`2` 為 unsupported；
> 回 `1`／`2` 時 stderr 會印出 `RESULT: failed ...`／
> `RESULT: unsupported ...` detail 行。sysfs `charge_behaviour`
> 適用時，電池 DONE 必須經最終 read-back 與請求相符——狀態唯有在該
> 最終 read-back 才算 **verified**。僅有 `ectool` 的 DONE（以及任何
> 風扇 DONE，因其無 EC read-back）僅代表 `ectool` **accepted** 該
> 指令、硬體狀態未經驗證，成功措辭亦會明示。若決策所需的感測讀數
> （AC online，或交流電下的 capacity）未知或無法讀取，指令會完全
> 拒絕寫入並回 `2`，不猜測。有兩個長／短生命週期例外：`battery-daemon` 的 polls
> 為 quiet（不印 per-poll `RESULT:` 行——僅有 transition 的 degraded／recovery 行），
> 其 SIGTERM／SIGINT exit trap 在還原失敗時以 error／degraded log 回報，但刻意以 `0`
> 結束；system-sleep hook wrapper（`c640-ec-sleep.sh post`）亦永遠以 `0` 結束，僅在 resume 的
> `battery-eval` 失敗或 control binary 缺失／不可執行時記錄 degraded 行，成功時則保持沉默，
> 使 resume 不會失敗。post hook 使用 Python subprocess session 將 `battery-eval 90` 限制在
> 2 秒內，逾時時會終止整個 process group，接著將 degraded 日誌限制在 1 秒內；若沒有
> Python 3，則略過 evaluation 並記錄 degraded 結果。若
> 逾時或讀回失敗，先前的寫入可能已生效，充電模式仍待確認。hook 不會重試，
> 執行中的 daemon 會在下次輪詢時重試。one-shot
> `battery-limit 90` 指令只評估一次後結束：它不會安裝或啟動 daemon，也不保證持續執行
> 保護。若要啟用開機／喚醒服務與 daemon 持續執行，請使用
> `./ec/install-ec.sh --enable-battery-limit`。另行說明：若 checkout 的 unit 或
> sleep-hook 來源缺失或不可讀，`./ec/install-ec.sh --enable-battery-limit` 的 enable 步驟會在
> 該步驟內的任何寫入之前以 rc 1 拒絕——但合併呼叫會先安裝 EC tools（binary、runtime
> libraries、udev rule），故 enable 步驟隨後拒絕時，這些寫入仍會保留。

---

## 📖 下一步閱讀

* 遇到任何疑難雜症？請參閱 [疑難排解與避坑 FAQ (TROUBLESHOOTING.md)](TROUBLESHOOTING.md)。
* 想了解 MrChromebox 刷機與硬體寫入保護解除？請參閱 [韌體刷機與還原指南 (FIRMWARE.md)](FIRMWARE.md)。
* 特定發行版 (Fedora/Arch/NixOS)？請參閱 [發行版專屬指南 (distros/)](distros/ubuntu-debian.md)。
