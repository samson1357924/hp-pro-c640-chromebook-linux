[English](https://github.com/samson1357924/hp-pro-c640-chromebook-linux/blob/main/README.md) | [繁體中文](https://github.com/samson1357924/hp-pro-c640-chromebook-linux/blob/main/README.zh-TW.md)

# ✅ 實測驗證矩陣 (Verification Matrix)

> **誠實狀態聲明**：本文件清楚區分**已在真實 HP Pro c640 上實測**的項目
> （附上精確軟體版本），以及**僅提供設定檔、尚未驗證**的項目。README 與
> [COMPATIBILITY.md](COMPATIBILITY.md) 中若宣稱了下方證據無法背書的內容，
> 應視為未實測。

---

## 🖥️ 實測環境 (Test Environment)

| 項目 | 數值 |
| :--- | :--- |
| **裝置** | HP Pro c640 Chromebook (board: `dratini` / baseboard: `hatch`) |
| **BIOS / 韌體** | MrChromebox UEFI Full ROM，版本 `2606.1` |
| **作業系統** | Ubuntu 26.04 LTS (Resolute Raccoon)，x86_64 |
| **核心** | 2026-10-31 鍵盤/背光 session 為 `7.0.0-38-generic`；2026-08 證據包是在 `7.0.0-29-generic` 收集；下方 2026-11-26 本機唯讀觀察為 `7.0.0-44` |
| **桌面環境** | GNOME (gnome-shell + GDM)，Wayland |
| **音訊堆疊** | PipeWire `1.6.2`、WirePlumber `0.5.13`、alsa-ucm-conf `1.2.15.3` |
| **指紋堆疊** | fprintd `1.94.5`、libfprint-2 `1.95.1`（內建 `crfpmoc` 的自訂建置） |
| **證據包** | `c640-diagnostic-20260815_152248.tar.gz`（2026-08-15 收集） |

---

## ✅ 本機已實測並驗證

圖例：🟢 = 在上述機器上驗證可用；📄 = 證據存在於診斷包內。

### 1. 指紋 (`crfpmoc`)

| 檢查項目 | 結果 | 證據 |
| :--- | :---: | :--- |
| 驅動已編譯進 libfprint | 🟢 | `libfprint-2.so.2.0.0` 內含 `FpiDeviceCrfpMoc` / `crfpmoc_enroll` 符號 |
| 已註冊指紋 | 🟢 | `fprintd-list`：`samson1357924` 註冊 2 枚（`right-thumb`、`right-index-finger`） |
| `/dev/cros_fp` + `/dev/cros_ec` 存在 | 🟢 | 📄 `fingerprint_ec/dev_nodes.txt`；2026-08-18 起 `/dev/cros_fp` = `crw-rw----+ root plugdev` + uaccess ACL（repo 規則已套用） |
| 驅動原始碼與本 repo 一致 | 🟢 | `diff -r fingerprint/driver <build-tree>/drivers/crfpmoc` → 無差異 |
| udev rules（已安裝版） | 🟢 | 2026-08-18 已安裝 repo 版（`GROUP="plugdev", MODE="0660", TAG+="uaccess"`），重開機後以 `getfacl` 驗證；舊 `0666` 版已備份 |
| 單元測試 | 🟢 | `test-crfpmoc-unit`（`/usr/libexec/installed-tests/libfprint-2/`）4/4 全過：`fp_info_v3`、`fp_info_v1`、`enc_status_bitmask`、`payload_bounds` |
| 休眠喚醒後鎖定畫面指紋 | 🟢 | **2026-08-19 完整驗證**：(1) PAM Claim 競賽 2026-08-18 修復（fprintd 移出 `common-auth`，僅保留 `gdm-fingerprint` + `sudo`——先前為 "Device was already claimed"，GNOME/gdm#1071）；(2) 喚醒後 FPMCU open 立即失敗由驅動層 open 重試修復（crfpmoc.c 的 `CRFPMOC_OPEN_MAX_RETRIES` × 500ms）+ system-sleep hook（`fprintd-sleep.sh` 睡前停 fprintd）。使用者盒蓋測試：**第一次解鎖即有指紋提示、喚醒零延遲、日誌無 retry 行**。見 [TROUBLESHOOTING.md §14](TROUBLESHOOTING.md) |
| `sudo` PAM 授權 | 🟢 | `fprintd` 僅存在於 `/etc/pam.d/sudo`（2026-08-18 Claim 競賽修復——不在 `common-auth`）；`sudo -k` 後執行 `sudo whoami` 會跳出指紋提示並接受驗證（測試方法見 [fingerprint README](https://github.com/samson1357924/hp-pro-c640-chromebook-linux/blob/main/fingerprint/README.md#2-verify-enrolled-fingerprint)）。PAM 堆疊與上述鎖定畫面修復同一 session 驗證 |

### 2. 音訊 (Intel SOF DSP + ALSA UCM2 + PipeWire)

| 檢查項目 | 結果 | 證據 |
| :--- | :---: | :--- |
| 音效卡存在 | 🟢 | `sof-audio-pci-intel-cnl` 綁定 `00:1f.3`（📄 `hardware/lspci.txt`） |
| UCM 設定與 repo 完全一致 | 🟢 | `/usr/share/alsa/ucm2/conf.d/sof-rt5682/` 與 `audio/ucm/ucm2/` diff → **無差異** |
| 喇叭 (PCM 5) | 🟢 | 📄 `audio/aplay.txt`：`device 5: Speakers`；wpctl 預設 sink = `Speaker` |
| 耳機 (PCM 0) | ⚠️ | 📄 `audio/aplay.txt`：`device 0: Port1`；wpctl 列出 `Headphones` sink — **插拔自動切換未納入證據** |
| HDMI/DP 輸出 (PCM 2/3/4) | ⚠️ | 📄 `audio/aplay.txt`：HDMI1/2/3；wpctl 列出 3 個 HDMI sink — **外接顯示器輸出未驗證**（測試期間未連接 HDMI/DP 螢幕） |
| 雙麥克風 split (Mic 1/Mic 2) | 🟢 | 📄 `audio/wpctl.txt`：`Mic1__source.split` + `Mic2__source.split` filter 運作中 |
| 耳機麥克風 | 🟢 | 📄 `audio/wpctl.txt`：`Headset Microphone` source 存在 |
| 核心警告 | 🟢 | 📄 `system/dmesg_warnings.txt` — **空檔**（0 行） |
| 實際播放 | 🟢 | 📄 `audio/wpctl.txt`：Chromium 串流路由至 `Speaker:playback_FL/FR [active]` |

### 3. 鍵盤頂排 (systemd-hwdb) 與背光同步

| 檢查項目 | 結果 | 證據 |
| :--- | :---: | :--- |
| hwdb 已安裝 | 🟢 | `/etc/udev/hwdb.d/90-chromebook-keyboard.hwdb` 存在；與 repo 檔 `diff` 為空 |
| hwdb 掃描碼映射（實機） | 🟢 | `keyboard/tests/check-top-row-hwdb.py`（2026-10-31 19:45:29，對實體鍵盤做 `EVIOCGKEYCODE`）：11 條全部 `OK` — `0x3b`→`KEY_BACK`、`0x40`→`KEY_BRIGHTNESSDOWN`、`0x42`→`KEY_MUTE`、`0xdb`→`KEY_LEFTMETA`。這證明的是核心映射，不是按鍵實際送出的掃描碼。`0x3b`-`0x44` 是由 hwdb 轉換後 `EVIOCGKEY` 按鍵狀態對照標準 AT 表推論；證據中沒有原始 `MSC_SCAN` 捕獲，確認仍需停掉 keyd 後用 `--scan`。`18:14:47-18:15:18` 的實體按鍵被動擷取只證明按鍵以 hwdb 轉換後的 `EV_KEY` 送達桌面，不是 `MSC_SCAN`。 |
| keyd 選項 B | 🟢 | **2026-10-31 已安裝**（keyd 2.5.0-5，執行檔 `/usr/bin/keyd.rvaiya`），使用 `overloadt2(meta, capslock, 200)`。虛擬 uinput 測試（19:45:37，`keyboard/tests/keyd-dualrole-uinput.py`）PASS：輕點 Search→只有 `CAPSLOCK`（不送 `META`、無防護）、10 組 Search+頂排→`F1`-`F10`（現行測試現已預期 `[meta:M]` 圖層的 `LEFTCTRL` 組合鍵防護）、10 個頂排單按→各自媒體鍵、純長按 Search→乾淨的 `LEFTMETA` 放開且**沒有 `LEFTCTRL` 防護**。語法僅在 CI 以 keyd 2.6.0 驗證（`keyd check`）；行為只在本機以 2.5.0-5 驗證，其它版本未驗證（上游 2.6.x 對 `overloadt2` 有已知差異）。實體按鍵被動擷取（`18:14:47-18:15:18`）：單獨長按放開為乾淨 `LEFTMETA`（畫面確認 GNOME 總覽開啟）、輕點只送 `CAPSLOCK`、單按亮度/靜音/音量確實改變亮度與音量、Search+Back 送出 `F1`。journal 顯示 `match 0001:0001 (AT Translated Set 2 keyboard)` 與 `ignoring 0000:0006 (Video Bus)` |
| hwdb DMI 命中（真實 modalias） | 🟢 | `udevadm test /sys/class/input/event2` 透過 `evdev:atkbd:` 查詢套用 `KEYBOARD_KEY_*`，即使韌體多了 `br0.0:efr0.0` 欄位仍命中；非 `atkbd` 查詢印 `No entry found from hwdb` 屬正常 |
| 鍵盤背光 udev rule | 🟢 | `61-chromeos-kbd-backlight.rules` 於 2026-10-31 安裝；`TAG+="uaccess"` + `RUN+=chgrp plugdev` / `RUN+=chmod 0660` → `ls -l .../brightness` 為 `-rw-rw---- root plugdev`，`udevadm trigger --subsystem-match=leds` 後一般使用者可直接寫入，無需 sudo |
| 鍵盤背光 daemon | 🟢 | 已安裝至 `/usr/local/bin/`；2026-10-31：`--test-blank` 2→0、`--test-unblank` 0→2，state 檔 `0600` 且會清除；`gdbus emit ... ScreenSaver.ActiveChanged true/false` → 2→0→2，使用者 journal **零 sudo 呼叫**。寫入鏈由單元測試驗證：單次 gsd-power `Properties.Set`、UPower 降級附 `[WARN]`、強制 legacy sysfs 路徑、存 0、覆寫非 0 現值、ScreenSaver active 延後還原、日誌出現在 stderr。Phase 6 新增後端重新探測（`RECOVERED`）、寫入+驗證 `set_brightness()` rc、即時讀數優先的 `save_state`、驗證後才消耗的暫存機制、三態延後與喚醒 handoff——第二十輪最後 stage HEAD 的 push 前本機執行為 1027 個 daemon 案例全過、0 失敗（**當時的歷史紀錄**；現行總數見文末 Issue #69 stage5-final addendum）；2026-11-22 為舊 hook 歷史；第二十輪 nonblocking bounded verifier 與 pointer/per-cycle generation-owned cleanup 已於 2026-12-04 通過真實 suspend/resume、locked defer 與 unlocked restore（見真實 S3 驗收） |
| 鍵盤背光 user service | 🟢 | `/etc/systemd/user/`，全域啟用且 **uid 1000 的服務為 active**（`systemctl --global is-enabled`、`systemctl --user is-active` 皆正常）；`StandardError=journal` 讓 daemon 日誌可由 `journalctl --user -u c640-kbd-backlight-sync.service` 查看 |
| 鍵盤背光 sleep hook | 🟢 | `/usr/lib/systemd/system-sleep/`；2026-10-31 直接呼叫：`pre suspend` 存下 6、模擬 0 → `post suspend` 還原 6、state 清除。現已改為**純 handoff 寫入者**（不查 D-Bus／不寫 LED／不刪 state；`0600` + chown + fd 釘住的 inline `python3` `os.rename` 發布與每輪 token／inode 綁定、三欄 root commit marker 與單一 fd byte-exact payload 檢查；`C640_KBD_HANDOFF_DIR`）；第二十輪最後 stage HEAD 的 push 前本機執行為 450 個 hook 案例全過、0 失敗（**當時的歷史紀錄**；現行總數見文末 Issue #69 stage5-final addendum；以 push 出去的 SHA 的 CI 為準）。hook 現在只對單一 active local graphical session 寫 handoff（0 或多個候選在 root journal fail closed），且絕不建立／chmod／chown runtime dir。root 的 `/run/c640-kbd-backlight/state` 只是**本次開機第一次 suspend 的單次診斷快照**——first-wins、不被消耗、也從不用於還原。2026-11-22 的 freeze/thaw 結果為舊 hook 的歷史證據；第二十輪的 nonblocking bounded verifier 與 pointer／per-cycle generation-owned cleanup 已於 2026-12-04 通過真實 suspend/resume、locked defer 與 unlocked restore（見真實 S3 驗收）。 |

#### 真實 S3 驗收 — 2026-11-22 為歷史紀錄；2026-12-04 最終驗收已完成（本機 merge blocker 已清除）

> [!IMPORTANT]
> 真實 S3 已在本台 HP Pro c640 以最終產品重跑（安裝 `c840c01`，二進位
> md5 一致；daemon 套件 1240/0）。共兩輪完整 `rtcwake -m no -s 25` +
> `systemctl suspend` freeze/thaw：(1) 較早一輪抓到跨重裝殘留的舊 daemon
>（修法：重裝會重啟 user daemon——見 installer 註記），(2) 下方最終乾淨
>循環，另有 12/03 locked-defer／unlocked-restore 實機報告（PR #7373113914）。
> 下表保留第五輪（2026-11-22）**舊 hook** 硬體證據，僅作歷史。
>
> 手動 lid-close 仍為補充待測（與 `rtcwake` 同一 freeze/thaw 路徑，未單獨跑）。

> [!IMPORTANT]
> loginctl `Session.User` schema/selector（`User=<uid>`、session ID 可為英數）在本機
> systemd host 上的行為由 `keyboard/tests/loginctl-contract-check.sh` →
> `CONTRACT OK` 覆蓋（非 systemd host 印 `SKIP`，**不是**通過）。第五輪
> （2026-11-22）欄是**舊 hook** 的硬體證據，僅留作歷史。第二十輪 nonblocking
> bounded root verifier 與 pointer／per-cycle generation-owned cleanup，已由下方
> 2026-12-04 最終循環實際驗證。

| 檢查項目 | 結果（最終產品，2026-12-04） | 歷史證據（2026-11-22，舊 hook） |
| :--- | :---: | :--- |
| **分支 A — 喚醒後仍鎖定** | 🟢 凍結 00:04:04 → 解凍 00:04:29（25 秒，與 `rtcwake` alarm 一致）。解凍時採納非 0 handoff（`adopted suspend handoff brightness 30`，已消耗）；`state=30` 保留；token resume flag 留存。5 秒迴圈：`resume: ScreenSaver=active … resume deferred: ScreenSaver still active (saved=30)`——乾淨 DEFER，無 FAIL、無寫入。 | suspend entry `04:34:19` → exit `04:34:39`（第一次）與 `04:48:37` → `04:48:58`（第二次，`faa458e` 修復後）；ScreenSaver 仍 `true`、亮度 `2`、`state=30` 保留、`handoff.suspend` 已消耗、`handoff.resume` 保留；journal `ignoring blank-side suspend handoff 0; keeping saved user brightness 30`、`resume deferred: ScreenSaver still active (saved=30)`。 |
| **分支 B — 解鎖後還原** | 🟢 `loginctl unlock-session 2` → `unblank: resume flag present; routing through handle_resume`、`resume: ScreenSaver=inactive (saved=30)`、`restoring brightness 30`、`resume: restore complete; resume flag consumed`。gsd/UPower/sysfs `30/30/30`；state 與 token flag 雙雙消耗；重試迴圈安靜（還原後無 journal）。 | `loginctl unlock-session 2` → `ScreenSaver inactive -> restoring kbd backlight`、`restoring brightness 30`；亮度、gsd-power 與 UPower 三者皆 `30`；state 與兩個 handoff 檔全消耗。 |
| **本機最後狀態** | 🟢 daemon＋keyd active，還原後 30/30/30 同步；完整證據見 PR #7373113914（較早循環，含 stale-daemon 教訓）與最終循環 log。 | 已重新鎖定、亮度/gsd/UPower 同步、service 全域與使用者層皆 enabled + active，`state=30`。 |

**Merge blocker 狀態：**上述真實 S3 列對最終產品為 🟢（安裝 `c840c01`，本機）：
nonblocking bounded root verifier 與 generation-owned cleanup 已於 2026-12-04 在
HP c640 通過真實 suspend/resume、locked defer 與 unlocked restore。2026-11-22
那欄是較舊 hook 的歷史證據。較早的 12/04 循環曾因跨重裝殘留舊 daemon 而每 5 秒
`adoption failed (rc=1)`；重啟為安裝版二進位後解決，installer 現已在重裝時重啟
user daemon。下方 checklist 的項目均已在上方最終循環執行通過，保留作為合併前硬體關卡紀錄。

**目標機待執行 checklist（必須在 HP Pro c640 以現行 HEAD 執行）：**

1. `bash keyboard/tests/loginctl-contract-check.sh` → systemd host 應為 `CONTRACT OK`
   （非 systemd 為 `SKIP`）；確認 `Session.User` 是 `User=<數字 uid>`、session ID 可為英數
   （如 `c1`）。
2. `rtcwake -m no -s 20` + `systemctl suspend`（真正的 systemd `PrepareForSleep`
   freeze/thaw，**不是**直接呼叫 hook）；另外，手動盒蓋循環仍列為補充待測。
3. root journal 出現 `selected session <id> on seat <seat> for uid <uid>`（來自
   `Session.User`），且沒有 `session selection fail-closed:`、`unsafe destination entry`、
   `cannot publish ...` 警告。
4. 兩個 handoff 檔都存在於 session user 的 `$XDG_RUNTIME_DIR`（`0600`、owner 正確），
   uid pin 為 root-only，且沒有 `/tmp` 降級。
5. 仍鎖定時喚醒：`resume deferred: ScreenSaver still active`——亮度**不**還原、已存值保留。
6. 解鎖：`restoring brightness N` 接著 `resume: restore complete; resume flag
   consumed`；LED、gsd-power 與 UPower 一致，兩個 handoff 檔皆消耗。
7. consume／最終狀態：state、resume flag 與 handoff 檔皆消失，service 全域與該 uid 皆
   enabled + active。

歷史環境（下方表格的來源）：systemd `259`、gnome-settings-daemon `50`、
`rtcwake -m no -s 20` 搭配 `systemctl suspend`（完整的 systemd sleep freeze/thaw 流程，
不是直接呼叫 hook）。休眠前：state=`30`、亮度=`0`（螢幕已熄滅）、ScreenSaver=`true`。

> [!NOTE]
> 這兩次使用 `rtcwake` + `systemctl suspend`，走的是與蓋蓋相同的 systemd
> `PrepareForSleep` freeze/thaw 與 system-sleep hook 路徑。**手動蓋蓋**循環不在
> 本次範圍內，仍列為補充待測項目。

#### 現況與測試總數（main `146b3e9`，2026-12-19）

下表記錄 main 提交 `146b3e9` 的 CI 結果。硬體驗證與後續版本另有紀錄。

| 測試套件 | 通過 | 失敗 | CI run |
| :--- | ---: | ---: | :--- |
| Rollback sandbox | 10238 | 0 | [50477238410](https://github.com/samson1357924/hp-pro-c640-chromebook-linux/actions/runs/50477238410) |
| EC control | 485 | 0 | [50477238410](https://github.com/samson1357924/hp-pro-c640-chromebook-linux/actions/runs/50477238410) |
| 指紋安裝器 | 1698 | 0 | [50477238360](https://github.com/samson1357924/hp-pro-c640-chromebook-linux/actions/runs/50477238360) |
| 鍵盤 daemon／sleep hook | 1240 / 579 | 0 / 0 | [50477238347](https://github.com/samson1357924/hp-pro-c640-chromebook-linux/actions/runs/50477238347) |
| Sysreport／S0ix | 926 / 887 | 0 / 0 | [50477238347](https://github.com/samson1357924/hp-pro-c640-chromebook-linux/actions/runs/50477238347) |
| 音效安裝器／setup 聚合 | 271 / 44 | 0 / 0 | [50477238347](https://github.com/samson1357924/hp-pro-c640-chromebook-linux/actions/runs/50477238347) |
| Bot 測試 | 315 | 0 | [50477238347](https://github.com/samson1357924/hp-pro-c640-chromebook-linux/actions/runs/50477238347) |

#### 歷史測試總數（2026-12-16，版本見各列）

> **歷史量測紀錄**　下表僅適用於各列標示的版本。PR #74 在
> `d7cfe3e` 的回復測試（run `50285625497`）另有 10,084 項通過、0 項失敗。
> 後續修訂須查閱各自的 CI 結果。

> **量測時點註記：**下方 rollback／fingerprint／ec-control 的總數為於 HEAD
> `acdc616` 在 2026-12-16 量測的結果，已取代 `7f2c80d` 的量測
> （9066/1698/305），後者現屬歷史紀錄。daemon／hook 數字未變更，並已於
> 2026-12-16 於 HEAD `acdc616` 即時重新驗證。

| 測試套件 | 結果 | 範圍 |
| :--- | :--- | :--- |
| `keyboard/tests/kbd-backlight-daemon-test.sh` | **1240 通過、0 失敗** | stub 執行（`bash`，依 CI）；2026-12-15 於 HEAD `123cd23` 在本機實測（1240 = 1189 + 51 個 post-CI 案例：48 R27-T + 3 R29 trailing／NUL-only guard-kept pointer-only sampler／NUL／max／pipeline-fault 案例）；於 HEAD `acdc616` 即時重新驗證（2026-12-16） |
| `keyboard/tests/kbd-backlight-sleep-hook-test.sh` | **579 通過、0 失敗** | stub 執行（`bash`，依 CI）；2026-12-15 於 HEAD `123cd23` 在本機實測；於 HEAD `acdc616` 即時重新驗證（2026-12-16） |
| `tests/rollback-test.sh` | **9760 通過、0 失敗** | root；於 HEAD `acdc616` 在 CI 量測（Backup/Rollback Sandbox Tests job，run `49658884777`，36m40s，clean container）：`rollback tests: 9760 passed, 0 failed`。註記：先前的 base-era host 量測（`0750` 家目錄）顯示 3× PAM-164 環境失敗（uid 65534 無法 traversal `0750` 家目錄以 source `lib/pam.sh`）；`0750` 家目錄下的 host 執行仍可能出現這些 env-only 失敗——不宣稱目前的 host 計數；CI container 執行為 0 失敗 |
| `tests/fingerprint-install-test.sh` | **1698 通過、0 失敗** | root（`sudo -n`）；HEAD `acdc616` 的 CI（run `49658884889`）：`fingerprint-install-test: 1698 passed, 0 failed`；sandboxed（特權工具 stub、host 路徑重導） |
| `tests/ec-control-test.sh` | **473 通過、0 失敗** | stub 執行（`bash tests/ec-control-test.sh`）；**HEAD `acdc616` 為 473/0**；CI 與本機一致（`ec-control-test: PASS=473 FAIL=0`，EC smoke job run `49658884777`） |

**HEAD `acdc616` 的 CI 量測（2026-12-16）：**CI run
`49658884777`／`49658884889` 已完成且全綠。Backup/Rollback Sandbox
Tests job（run `49658884777`，36m40s，clean container）回報
`rollback tests: 9760 passed, 0 failed`；fingerprint job（run
`49658884889`）回報 `fingerprint-install-test: 1698 passed, 0 failed`；
`tests/ec-control-test.sh` 回報 **473 通過、0 失敗**，CI 與本機一致
（`ec-control-test: PASS=473 FAIL=0`，EC smoke job run `49658884777`）。
HEAD `acdc616` 的其他 workflows 亦已全數成功：lint-and-validate run
`49658885009`、distro-matrix run `49658884810`（4 個 distros）、pages run
`49658884941`（於此 PR 僅 build、deploy 依設計跳過）、fingerprint-ci run
`49658884846`、audio-ci run `49658884871`、reuse-lint run `49658884928`。
PAM-164 註記據此重新界定：先前的 base-era host 量測（`0750` 家目錄）
顯示 3× PAM-164 環境失敗（uid 65534 無法 traversal `0750` 家目錄以
source `lib/pam.sh`），而 CI container 執行為 0 失敗；`0750` 家目錄下的
host 執行仍可能出現這些 env-only 失敗，不宣稱目前的 host 計數。

**出處：**CI 在 `c840c01` 為 **7/7 SUCCESS**（daemon **1189/0**、hook **579/0**、
rollback **3271/0**、keyd 38-case self-test PASS——是該 push SHA 自己的 CI，在該
HEAD 上重跑；屬當時的歷史紀錄）。**＋51 daemon 案例（共 1240：48 R27-T＋3 R29 精度）**
是 CI 之後在本機新增的；daemon／hook 總數已於 2026-12-16 於 HEAD `acdc616`
即時重新驗證。就 12 月 16 日的版本而言，HEAD `acdc616` 的 CI（run
`49658884777`／`49658884889`，已完成且全綠）量測 rollback 為 **9760/0**
（clean container，36m40s）、fingerprint 為 **1698/0**、ec-control 為
**PASS=473 FAIL=0**。`7f2c80d` 的量測（9066/1698/305）已屬取代後的歷史紀錄，
上方 **3271/0** 是歷史上 `c840c01` 的 CI 結果。下方真實 S3 是本台
HP Pro c640 的實機執行，與所有 stub 測試不同，不可混為一談。

**出處：**上述五個數字依表格逐 suite 界定（daemon／hook 於 `123cd23` 本機實測，並於
HEAD `acdc616` 重新驗證；rollback／fingerprint／ec-control 於 `acdc616` 的 CI），
且**不是真實 S3 證據**。rollback 的 CI container 執行為 0 失敗。先前的 base-era host
量測（不可 traversal 的 `0750` 家目錄）只有 3× PAM-164 同 uid sudo-backed helper 探測
（state／selection／byte copies）失敗，因為 uid 65534 無法 traversal `0750` 家目錄以
source `lib/pam.sh`；這是環境限定的註記——`0750` 家目錄下的 host 執行仍可能出現這些
env-only 失敗，不宣稱目前的 host 計數。plain host 執行（`sudo -n`、已登入 session 且
`/run/user/1000`
存在、host 上有真實 `/etc/systemd/user/c640-kbd-backlight-sync.service`）則會
改為於 `test_kbd_backlight_sync_install` abort（`kbd sync install records user
service (expected: '1', got: '0')`）：真實 user unit 跳過 `--global cat` 探測，
`SUDO_USER` 解析為 uid 1000 且 `/run/user/1000` 存在，因此 is-active 探測以
`sudo -u <user> XDG_RUNTIME_DIR=... LC_ALL=C systemctl --user is-active ...`
執行，而該測試的 sudo stub（`shift 2; exec "$@"`）無法執行（對 `VAR=val` argv
回 rc 127）——service 紀錄未建立，後續 `services[0]` 讀取在 `set -e` 下 abort
整個 suite、不印出 summary（該次執行未達 `test_keyd_service_manifest_failure_*`
配對）。這些是文件已註記的 host 干擾失敗（Stage 4 於 clean HEAD 已證明）；在
env-cleared 執行中兩者皆執行且通過。歷史上，在此處記錄的
`c840c01` 時代執行中，**3271/0 只在 byte-identical、可 traversal 的副本上取得**，且當時
不可 traversal 的 `0750` 執行改為回報**七次**本機環境失敗——**3× PAM-164 uid-65534 探測 +
4× PAM-167 restore-seam fault injection**；真實 PAM helper + libpam oracle 的 CI job 在 review 基準通過，ownership stage 也有真實
libpam self-test 通過。CI 其後已於 pushed HEAD `acdc616` 執行（run
`49658884777`／`49658884889`，已完成且全綠；rollback job 於 clean container 耗時 36m40s）：
**只有最終 push 出去的 SHA 自己的 CI、在該 HEAD 上重跑，是驗收依據**，故上方 CI 計數取代
本 stack 先前的本機 rollback 總數，並取代屬歷史紀錄的 `7f2c80d` 量測（9066/1698/305）。本次僅計數的 docs pass 不更動程式碼。第二輪
已取代兩項先前揭露的殘留：鍵盤亮度於重開機後 strand 的問題已由 durable cleanup marker
＋存檔值 sidecar 修復，EC 的 ExecStop 僅 unit byte-compare 檢查已由 effective-unit
驗證取代（種子 `scope_key` 分組未變，duplicate／alias 種子紀錄仍 fail closed）。第三輪
進一步取代了該次揭露的鍵盤 quiescence／uid 與 EC scope／通用入口／生命週期殘留：鍵盤
uninstall 現在於 gate-1 與 gate-2 驗證 quiescence、以擷取者 uid 綁定重試證據、將背光
service 還原遞延至已驗證清理之後，且清理未完成時拒絕安裝；EC service 紀錄現在帶有
明確 scope（單一 legacy user-scope 遷移須標記未驗證、雙 scope 拒絕），通用
`backup-restore` 入口會把 EC 路由經分階段 uninstall，EC 安裝／啟用與重試入口的
即時 quiescence 亦已 gate（見 UNINSTALL.md；皆屬 static／unit 層級修復，並由上方
本機 suite 覆蓋，並由 `acdc616` 的 CI 覆蓋）。第四輪進一步取代該次揭露的殘留：CI 的
dnf-singular grep 與 SUSE sudo PAM fixture 已修正，`systemctl cat` 查詢錯誤
已與確認不存在的 unit 分類，遷移後的 EC scope 紀錄保持
`scope_migrated_unverified` 標記並拒絕執行，直到操作者確認其 `was_*`
system-scope 值，EC 新增 durable post-restore 階段，user-scope service 紀錄
於建立時擷取 owner uid／user，鍵盤遞延還原綁定原始使用者並在已驗證 reload
之後最後消耗證據，dispatcher 將鍵盤路由經分階段 uninstall 且 generic `all`
pass 排除 `ec,keyboard`（皆屬 static／unit 層級修復，並由上方本機 suite 覆蓋，
並由 `acdc616` 的 CI 覆蓋）。第五輪進一步取代該次揭露的殘留：mint 時的 service 狀態擷取
現在要求已證明的 `is-enabled`／`is-active` 輸出——無法證明狀態的查詢（例如無
systemd 的 container）會拒絕 mint baseline，不記錄猜測的狀態，EC enable 也
無法繼續；既有背光 service 紀錄屬於其他使用者時，鍵盤安裝會在任何部署前被拒
（歸屬絕不由完整的檔案紀錄推論）；`kbd-backlight-cleanup-done` marker 會在原始
service 重啟前記錄清理完成，讓重試不會對已還原的 service 重放亮度／state
清理（皆屬 static／unit 層級修復，並由上方本機 suite 覆蓋，並由 `acdc616` 的 CI
覆蓋）。第三輪僅剩的一個 **CI-probe 項目**是 executing removes 的 dnf auto-confirm
停用：Fedora CI 必須在 pushed SHA 上證明
`--setopt=assumeyes=False`／`defaultyes=False`／`assumeno=False` 成立，若不成立則改為
僅手動移除的既定後備。其他
已揭露殘留（例如已在 `WRITE_LOCK` 內的 writer、PAM 取樣時的 few-syscall 窗口）仍如
下方各節所述保持未決。下方 2026-11-27 snapshot 屬**當時的歷史紀錄**，刻意不更新；
更早的總數——1027/450/2897
（第二十次 re-review）、1084/520/3138（第二十三次 re-review，2026-11-30，`7592c1a`）、
976/398/2508（第十九次 re-review）——皆**當時的歷史紀錄**，非現行。

#### 歷史 snapshot（截至 2026-11-27 — 第二十次 re-review；非現行；見上方區塊）

| 測試套件 | 結果 | 範圍 |
| :--- | :--- | :--- |
| `keyboard/tests/kbd-backlight-daemon-test.sh` | **1027 通過、0 失敗** | 以 stub 為基礎的單元測試；第二十輪最後 stage HEAD 的 push 前本機執行（見下） |
| `keyboard/tests/kbd-backlight-sleep-hook-test.sh` | **450 通過、0 失敗** | 以 stub 為基礎的單元測試；第二十輪最後 stage HEAD 的 push 前本機執行（見下）；review 時點 `8ba9ddb` 的 CI 為 369/3（H6），見第十九次段落 |
| `tests/rollback-test.sh` | **2905 通過、0 失敗** | 需 root；最終 push SHA `b02b781` 的 CI（job `141270007891`）；push 前 stage HEAD 的本機執行為 2897 |
| `keyboard/tests/loginctl-contract-check.sh` | **CONTRACT OK**（本機 systemd host） | 新的唯讀 schema 檢查：`Session.User` 為 `User=<數字 uid>`、`UID=` 只屬 User object、session ID 可為英數；非 systemd host 印出 `SKIP`——**不是**真實 S3 測試 |
| `keyboard/tests/keyd-dualrole-uinput.py` | **22 PASS** | 2026-10-31 歷史 live run（22 PASS），真實 virtual uinput／非 stub——**並非目前 HEAD 的 live run**；`acbc3b9` 後 chord guard 預期已變更，HEAD 上只重跑自我測試 |

**上述總數的出處（第二十次 re-review）：** 1027／450／2897 是**在第二十輪最後
stage HEAD `9ef485b` 上、push 之前的本機執行**——daemon **1027 通過／0 失敗**、
hook **450 通過／0 失敗**、rollback **2897 通過／0 失敗**（本文件同步 commit 與
push 在其後）。它們是本機 stub／root 執行，**不是 CI 結果**。只有**push 出去的
SHA** 的 CI run 是驗收依據。最終 push SHA `b02b781` 的 CI 全數通過，包括
Backup / Rollback Sandbox job `141270007891` 的 **2905 通過／0 失敗**、
Validate hwdb, udev & keyd job `141270007302`、
以及真實 pam-auth-update helper job `141270007883`（連結見下方 CI provenance
段落）。

出處：stub 測試套件為本機重跑；Python／診斷自我測試為 synthetic（合成）檢查；
22 PASS 是 2026-10-31 的歷史 live run，並未在 HEAD 重跑。
`loginctl-contract-check.sh` 已在本機 systemd host 執行並印出 `CONTRACT OK`
（非 systemd host 必須印 `SKIP`，這**不是**通過）；它只檢查 `Session.User` schema，
不執行 S3 週期、也不寫 handoff。CI 在 push 前的 `2588eb5` 全綠（7 個 workflows）；
本輪 Phase A–E push（`b572f35`..`a4a3fcc`）其後已重跑 workflows。

**第十九次 re-review 的 review 時點 CI（HEAD `8ba9ddb`，如實記載）**：7 個 workflows 中
6 個成功、1 個失敗。`Validate hwdb, udev & keyd` job（#139585840279）跑出 daemon
**875 通過、0 失敗**與 sleep hook **369 通過、3 失敗**（全部是 H6），exit code 1；
Backup/Rollback job（#139585839927）通過 **2395/0**，其餘 workflows（含 Shell lint 與真實
Ubuntu PAM helper E2E）成功。作者本機 hook 372/0 是 **stub 結果，不是 CI 結果**。四項修復
後本機總數為 **976/398/2508**；請以**新 push 出去的 HEAD** 的 CI run 為唯一依據，不可沿用
舊綠燈或本機 stub 通過。本文刻意不寫死「新 HEAD SHA」，因為後續 commit 會讓它立刻過期。

**第二十次 re-review 的 CI 出處（僅為 review 時點事實；基準 HEAD `a1b4d17`）：**
review 時點 **7／7 workflows 全成功**。[Validate hwdb, udev & keyd job
`140259640352`／run `45923563013`](https://github.com/samson1357924/hp-pro-c640-chromebook-linux/actions/runs/45923563013/job/140259640352)
回報 daemon **976 通過／0 失敗**、
sleep hook **398 通過／0 失敗**；[Backup / Rollback Sandbox job
`140259640120`／run `45923562881`](https://github.com/samson1357924/hp-pro-c640-chromebook-linux/actions/runs/45923562881/job/140259640120)
回報 **2541 通過／0 失敗**；[Real PAM helper + libpam oracle job
`140259640042`](https://github.com/samson1357924/hp-pro-c640-chromebook-linux/actions/runs/45923562881/job/140259640042)
確認 `seen=true/false` round-trip OK、PAM-77 拒絕自訂 jump stack（rc 1、原 bytes
不變、無 sidecar）、baseline round-trip OK、libpam self-test 把不安全混合群組
決策從 7 降到 0。另一個
[Shell Scripts & Workflows Lint job `140259640083`／run `45923563013`](https://github.com/samson1357924/hp-pro-c640-chromebook-linux/actions/runs/45923563013/job/140259640083)
亦成功。這些都是 **review 時點關於 `a1b4d17` 的事實**，
不是其後六項修復的證據。只有**最終 push 出去的 SHA** 的 CI run 才是本輪驗收
依據；若數字不同，本文件會同步更新。

第十七次 re-review 時 Backup/Rollback job 仍在跑；**同一 SHA `9bba61d`** 其後 7 個 workflows
全綠（Backup/Rollback `2026-11-25T12:08:02Z`，2248/688/234）。第十七次四項修復屬歷史
（commit `3adb0b8`..`68e7a21`，以及最終 review 的 fixup）；當時以 push 出去的 HEAD 的 CI
run 為準，不沿用舊結果。

Python／診斷自我測試：`check-top-row-hwdb.py` 回報 `SELF-TEST=PASS`、
`keyd-dualrole-uinput.py` 涵蓋 34 個案例、`detect-hardware.sh` 執行 28 個斷言。

keyd 組合鍵案例現在明確把 `[meta:M]` 圖層的 `LEFTCTRL` 組合鍵防護視為**預期**；
單獨長按與輕點仍**不得**有 `LEFTCTRL` 防護（這正是 Mutter 能開啟總覽的條件）。
頂排 `0x3b`-`0x44` 掃描碼仍是從 hwdb 轉換後 `EVIOCGKEY` 按鍵狀態對照標準 AT 表
**推論**而來；`EVIOCGKEYCODE` 只確認核心映射表，目前仍**沒有原始 `MSC_SCAN` 捕獲**——
要確認原始值，需停掉 keyd 後用 `--scan`（或不加 `--grab` 的 `evtest`）。

**2026-12-04 真實 S3 重跑（最終產品，本機）。** 2026-11-22（第五輪）驗收表已為歷史；
第六至第二十次 re-review 只改程式碼，並以 stub／單元測試與 CI 驗證——直到上方
2026-12-04 `rtcwake` + `systemctl suspend` 循環，在真實 HP Pro c640 上驗證了 session
selector（`User=<uid>`）、root handoff 寫入邊界、第十七／十九次修正、第二十輪 nonblocking
bounded root verifier 與 pointer／per-cycle generation-owned cleanup，以及第二十一輪之後的
產品碼（分支 A locked defer＋分支 B unlocked restore，皆 🟢）。本輪新增的 R27-T stub
regression 不改產品碼，無需再跑 S3。手動 lid-close 仍為補充待測（同一 freeze/thaw 路徑）。

#### 第十四次 re-review — 修復摘要（2026-11-24）

本次 fork 在第十三次之後新增六個 commit：

* `9f41739` — CI：PAM E2E job 現在確實執行並產出可驗證證據，不再是假綠的 no-op。
* `3c1fcf4` — PAM：正確解析 debconf `seen` 旗標，並以可逆方式還原。
* `21fc6d3` — PAM：讓 profile 快照／還原交易化且 fail closed。
* `ac8da5c` — uninstaller：只有 rollback 真正成功才回報成功（狀態誠實；保留狀態時不印
  `finished!`）。
* `1f1fc4f` — 背光：修正 gsd 空值處理、resume deadline 與 guard 行為。
* `acbc3b9` — 鍵盤：修正 chord guard 測試並統一掃描碼證據口徑。

**第十四次當時的歷史總數**（已被後續段落取代）：rollback suite **1981**、daemon **460**、
sleep hook **84**，全部 0 失敗。仍**沒有新的真實 S3 run**——2026-11-22 紀錄不變；keyd chord 測試現在承認
`LEFTCTRL` guard 為預期；`MSC_SCAN` 仍為推論，需 `--scan` 確認。

#### 第十五次 re-review — 修復摘要（2026-11-25）

本次 fork 在第十四次之後新增五個 commit：

* `2cbf5d1` — review 後續：收緊 chord guard 自我測試（34 個案例）並移除兩個未使用的
  handoff 變數；22 PASS 的 keyd live 結果仍是 2026-10-31 的歷史 run。
* `17a873b` — CI：讓 ShellCheck 與 shfmt gate 恢復綠燈；兩位獨立 reviewer 確認 gate 全 green，
  22 項 CI checks 預期全通過（Pages skipped）。
* `2f48bdc` — PAM：新增第三個 root 擁有 `0700` 的 `pam-selection.common` half，記錄每個
  `common-*`／sudo 目標的位元組、mode、lstat owner、type、symlink target 與 absence，外加
  savedir 目錄中繼資料；只在所有外部工具呼叫結束後還原，接著驗證
  bytes/mode/owner/type/link/absence、savedir 與 selection/seen，全部通過才一次消耗三個
  half。「manifest record 已消耗 + selection 相等」**不算**成功。沒有 `.common` 的 legacy
  sidecar 會明確記錄 `Legacy PAM snapshot has no ... (best effort only)` WARN，不宣稱位元組／中繼資料保證；`.saved`
  缺失但 live savedir 非空時 fail closed 並要求 `manual recovery`；對 `common-*` 的語意變更
  回 rc 1 並保留三個 half；若最後一個 `.common` half 在其他 half 已消耗後刪除失敗，
   sidecar 會重建但狀態**無法自動重試**（`manual recovery is REQUIRED`）。
* `530fc65` — 背光：把所有寫入序列化在單一 `WRITE_LOCK`（fd 209）下，於鎖內原子遞增
  restore generation，並在休眠後與寫入前重驗 generation；失效的 guard 完全不寫入。
  unblank guard 改用明確決策表：有戳記的使用者選擇優先、gsd 正向確認代表真的遺失還原，
  其餘**模糊即 fail closed（不寫入）**。**Tier 2 未實作。**
* `4620243` — sleep hook：以 loginctl 屬性加 `show-seat ActiveSession` 選出單一 active、
  local、graphical session（0 或多個候選在 root journal fail closed），`pre` 把 uid 釘在
  root-only `0600` 檔、`post` 沿用且不重選，要求 `/run/user/<uid>` 已存在且為相符的 `0700`，
  並移除 daemon 的跨 uid 掃描；daemon 現在只對 explicit `C640_KBD_HANDOFF_DIR` 覆寫不一致
  發出 WARN。

**第十五次當時的歷史總數**（已被下方第十六次取代）：daemon **539 通過、0 失敗**、
sleep hook **161 通過、0 失敗**、rollback **2137 通過、0 失敗**；keyd self-test **34 個案例**、
`check-top-row-hwdb.py` `SELF-TEST=PASS`、`detect-hardware.sh` **28 個斷言**。仍**沒有新的真實 S3 run**——上方 2026-11-22 第五輪表格
不變；**22 PASS** 的 keyd virtual-uinput 是 2026-10-31 的歷史 live run（`acbc3b9` 後只重跑
自我測試）；Tier 2 未實作。handoff 目標僅限單一 active local graphical session（見
[COMPATIBILITY.md](COMPATIBILITY.md)）。

#### 第十六次 re-review — 修復摘要（2026-11-25）

本次 fork 在第十五次之後新增五個 commit：

* `b572f35` — **sleep hook／Session User contract：** 從 `loginctl show-session` 的
  `Session.User`（`User=<uid>`）讀取數字 uid，不再使用 User object 的 `UID=` 鍵；
  session ID 接受英數（例如 `c1`，不限十進位），並把 `User` 加入缺漏屬性的排除清單。
  新增唯讀的 `keyboard/tests/loginctl-contract-check.sh`（本機 systemd host 為
  `CONTRACT OK`，非 systemd host 明確 `SKIP`——**不是**真實 S3 測試）。
* `a0a8f00` — **PAM symlink fprintd fail closed：** 在任何 snapshot、backup、`sed`、
  外部工具或 sudo 變更之前，都透過 `sudo` 探測每個 `common-*` 目標；若 symlinked
  `common-*` 含**生效中**的 `pam_fprintd.so` 模組，安裝即 fail closed（非 0、
  **不修改 PAM 或 selection**、不發布 first-wins snapshot）。無法讀取/grep 錯誤也
  fail closed；不存在或 dangling 目標視為沒有生效模組。安裝後狀態的 postcondition
  會檢查**實際的** `common-*` 位元組沒有生效的 fprintd（debconf selection 仍可能保留
  已停用的記錄）。
* `fca53c2` — **背光 generation／epoch／TTL：** generation 發布改為 fail closed
  （同目錄 `mktemp` → 寫入 → `chmod` → `mv -T` → readback；目的地不符即移除；只有在
  驗證過的發布**與** marker 清理都成功後，記憶體內的 generation 才前進）；retry/guard
  epoch 在成功與失敗路徑都輪替，因此即使發布失敗也會吊銷舊 retry/guard；guard 證據
  超過 `C640_KBD_GUARD_EVIDENCE_TTL`（預設 6 秒）即重新探測。**Tier 2 brightness signal
  未實作。**
* `4ac9b8f` — **PAM `.common` symlink owner ＋ savedir entries：** `.common` half 記錄每個
  symlink 目標的 **lstat owner**，並以 `chown -h` + `mv -T -f --` 還原，不解引用連結目標。
  savedir entry set（`absent`／`empty`／`nonempty`，附帶具 checksum 的 以 NUL 分隔並排序的 name+type
  manifest）納入最終驗證；任何非 regular entry 即 fail closed。沒有 entries 行的 legacy
  `.common` 降級為 WARN-only 的 best-effort 檢查
  （`Legacy PAM snapshot has no savedir entry-set manifest ...`）。
* `a4a3fcc` — **root handoff 寫入邊界（第十六次 re-review 的歷史合約；handoff 檔現在改用
  下述 fd 釘住的 `python3` 發布）：** handoff／root state 以 `mv -T -f --` 發布，
  在暫存內容前後都做 destination entry guard（最終 component 必須不存在或為普通檔；
  symlink／目錄／特殊檔即 fail closed 並記錄 `unsafe destination entry`／
  `cannot publish ...`），並重新檢查父目錄 inode identity；**沒有 `cp`、也沒有一般
  `mv` 降級**。`C640_KBD_HANDOFF_DIR` 依設計信任 caller（explicit override 只檢查 `-d`），
  但最終 component 仍受保護。

**第十六次當時的歷史總數**（已被下方第十七次取代）：daemon **688 通過、0 失敗**、
sleep hook **234 通過、0 失敗**、rollback **2248 通過、0 失敗**；keyd self-test **34 個案例**、
`check-top-row-hwdb.py` `SELF-TEST=PASS`、
`detect-hardware.sh` **28 個斷言**、本機 contract check `CONTRACT OK`。CI 在 push 前的
`2588eb5` 全綠（7 個 workflows），本輪 push 後必須重跑。**最新 HEAD 的真實 S3 待目標機
執行**（見上方 checklist）；**22 PASS** 的 keyd virtual-uinput 是 2026-10-31 的歷史 live
run，HEAD 上只重跑自我測試；Tier 2 未實作。

#### 第十七次 re-review — 修復摘要（2026-11-26）

本次 fork 在第十六次之後新增四個 commit，分別對應第十七次獨立 re-review 的四項 finding：

* `3adb0b8` — **PAM-aware 規則解析器（P1 blocker）：** scan、strip 與 postcondition 共用同一
  解析器，讀取 **module-path 欄位**（絕對路徑或 basename `pam_fprintd.so`、bracketed
  control、`\` 續行、`@include`/`@substack`）。行尾 `#` 註解（或 argument）提及
  `pam_fprintd.so` **不是**生效模組：非指紋規則以位元組完整保留。不確定語法、module path
  格式錯誤，或移除 fp 規則會改變 numeric jump／自訂控制流落點時，安裝在任何編輯**之前
  fail closed**（`Uncertain PAM rule syntax ... refusing to modify PAM configuration`、
  `numeric jump target identity changes ...`）。收斂後會重新驗證非 fp 規則順序與 jump
  落點，且「目前沒有生效 fp 模組」與「**收斂已驗證**」是**兩個不同的事實**
  （`Immediate state check: ... convergence NOT verified yet` 對比
  `PAM profile convergence verified (rc 0)`）。
* `d9f3acc` — **fd 釘住的 handoff 發布：** inline `python3` writer 以
  `O_DIRECTORY|O_NOFOLLOW` 開啟 handoff 目錄、釘住 directory fd、驗證解析後的 owner 與
  `0700` mode，以 `O_EXCL|O_NOFOLLOW` 建立全新的 `0600` 暫存檔，寫入／`fchmod`／`fchown`
  後重查目錄 identity，再以 `src_dir_fd`/`dst_dir_fd` 重新命名並驗證發布後的 inode。任何
  失敗——缺少 `python3`、gid 無法解析、owner/mode/暫存 identity/rename 不符——都是
  **fail closed**：不發布 handoff，也不更動預期外的項目。`python3` 是 `pre`/`post` 在目標機
  上的**新執行期依賴**。
* `01cc2fa` — **per-cycle handoff identity：** `pre` 每次鑄造新的
  `<epoch>-<pid>-<random_hex>` token，先作廢上一輪的所有產物，發布 root-only `0600` cycle
  marker 並把 token 寫進 suspend handoff；`post` 與 daemon 在 adopt 前交叉比對
  suspend/resume token、cycle-begin epoch 與 handoff inode。過期 handoff、token/epoch 不符、
  epoch 超出範圍或 `pre` 失敗，都會讓 daemon state **保持不變**
  （`suspend/resume handoff token mismatch ...`、`cycle-begin file ... not adopted`、
  `suspend handoff token epoch ... stale`）。同一 cycle 的 DEFER 重試保留原 token。揭露殘留（P3）：handoff 的 `value` 欄位與
  `C640_KBD_CYCLE_BEGIN_SKEW` override 沒有位數上界（不同於 token／cycle-begin epoch 的
  1–10 位數限制）；LED 寫入會 clamp 到 `[0, max]`，restore 拒絕 malformed 值。
* `68e7a21` — **共同故障撤銷與 TTL：** `INVALID` 是值、不是數字（`INVALID == INVALID`
  永不視為「current」）。當 generation 與 epoch 發布同時失敗，epoch 會**原地**撤銷
  （`: >`／`rm -f`，並驗證觀察結果）；若連這一步也失敗，持久的 `COORDINATION_UNHEALTHY`
  marker 會讓**每個後續 gate** fail closed。從 `INVALID` 復原使用不可能等於舊捕獲 token 的
  nonce。**重啟**時若有持久 marker，會先強制鑄造新 nonce 再清除 marker，讓先前進程在舊數字
  epoch 下 fork 的 worker 保持被吊銷（G3-37）。guard TTL 以**最早 witness** 與 monotonic
  `/proc/uptime` 時鐘計時，寫入前再查；
  時鐘不存在或回撥即視為證據過期。這是明確的**降級邊界**：協調通道不可寫時 daemon 在每個
  gate 拒絕寫入，而不信任過期 witness。範圍僅限後續 gate；已進入 `WRITE_LOCK` 的 writer
  無法回溯，可能仍完成一次寫入；state 目錄完全不可寫時持久 marker 無法建立，撤銷前已 fork
  的 worker 只看到 in-process flag。此為非阻塞殘留，不宣稱回溯撤銷。

**第十七次當時的歷史總數**（已被下方第十九次取代）：daemon **875 通過、0 失敗**、
sleep hook **372 通過、0 失敗**、rollback
**2395 通過、0 失敗**；keyd self-test **34 個案例**、`check-top-row-hwdb.py` `SELF-TEST=PASS`、
`detect-hardware.sh` **28 個斷言**、本機 contract check `CONTRACT OK`。當時 review 的 CI：7 個
workflows 中 6 個已完成，Backup/Rollback job **仍在跑**；**同一 SHA `9bba61d`** 其後 7 個
workflows 全綠（Backup/Rollback `2026-11-25T12:08:02Z`，2248/688/234）。四項修復在本分支歷史中
（`3adb0b8`..`68e7a21`，以及最終 review 的 fixup）：當時以 **push 出去的 HEAD** 的 CI run 為準，
不可沿用舊結果。**目標 HP
c640 的真實 S3 仍待執行**；2026-11-22 freeze/thaw 是舊 hook 的歷史證據，四項修復皆未經
實機驗證。

#### 第十九次 re-review — 修復摘要（2026-11-26）

本次 fork 在第十七次之後新增四個 fix commit，外加本文件同步 commit（本分支歷史共五個）。
四項 finding 為 P1/P1/P2/P2；先前已結案項目不重開。

* `14c5c53` — **PAM per-management-group 模型（P1 blocker）。** AWK 解析器現在只輸出原始
  rule facts；新的 `lib/pam_stack_model.py` 為每個 management group（auth/account/password/
  session）建立獨立 handler stack、展開 `@include`、把 substack 視為不透明 frame，並在任何
  mutation **之前**於未建模 substack 可能影響 numeric jump 或 transformation、或拓撲無法解析／
  不支援時 fail closed。descriptor identity 為
  group/instance-id/control/args/numeric-jump-target，絕不是整份檔案共用的 module index；
  sudo strip+insert 共用單一 transformation preflight，canonical 行必須恰好一條。獨立 libpam
  oracle（`ctypes` `pam_start_confdir` 指向隔離 service dir，配合記錄 argv 的 fake module）
  以黑盒比較 pre/post 的認證決策 rc 與 trace；缺少 symbol/compiler 時 CI gate 失敗，不靜默
  跳過。不確定語法或 jump 落點改變會在任何編輯前 fail closed
  （`Uncertain PAM rule syntax ... refusing to modify PAM configuration`、
  `Removing the fingerprint rule ... would change a per-management-group stack or its numeric
  jump target ...`）。
* `602acd6` — **handoff payload binding（P1，CI H6）。** root cycle marker 改為
  `<token> <dev:ino> <value>`（三欄；legacy 兩欄 marker 直接拒絕——fail closed）。`post`
  透過**單一**釘住的 directory fd + `O_NOFOLLOW` descriptor 驗證 suspend bytes（fstat 加上
  從同一 fd 對 `<token> <value> published\n` 做 byte-exact 比對），任何
  TOKEN/VALUE/INODE/STRUCT/IO 不符都不發布 resume flag。resume flag 增加第四欄
  `<token> <epoch> <action> <committed_value>`；daemon 向後相容三欄 legacy flag，有第四欄時
  以其為權威，suspend copy 與 committed 不符時警告但仍以 committed 值還原，所有數字欄位
  皆限制 1–10 位。H6 改用 deterministic fixture（原 entry 仍存在時進行 atomic replacement，
  assert `(dev,ino)` 不同）並加入同 inode 改值案例。`OK dev:ino` stdout contract 不變
  （`pre` 兩筆、`post` 一筆；verifier 不印任何紀錄）。
* `ce08384` — **PAM arguments fingerprint 與強制復原（P2）。** 每個保留規則都帶 `argsfp`，
  是完整 libpam-tokenised argument vector 的單射 hex 編碼：argument fingerprint 只折疊
  continuation 空白；`=` 空白與前導零正規化僅適用於 bracketed CONTROL action，絕不套用到
  模組 argument；不支援 escape 即 fail closed。non-fp baseline key 含
  group/instance/control/path/argsfp/landing，並改為**零新增** gate：allowlist 預設為空，
  任何新出現的規則除非明確列舉其精確 model descriptor，否則 fail closed。若 mutation 後 T3
  或 sudo 驗證失敗，`_pam_recover_failed_pam_transaction()` 先從保留的 snapshot 強制還原
  `common-*`／sudo，再回 rc 1（該路徑保留 snapshot、不消耗）。
* `45bd76c` — **cycle-aware login1 清理與本地 fallback（P2）。**
  `PrepareForSleep(true)` 不再無條件刪除兩個 handoff：因果 commit proof（resume flag 的
  token 與 live suspend handoff 相符且 committed value 一致）優先於 wall-clock fence，只有
  無法解析或可證明比 `cycle-begin - skew` 更舊的 handoff 才丟棄。保留的 cycle 以 token
  epoch 重新錨定（絕非 wall-clock 時間），並記錄 `keeping committed cycle handoff`。
  `PrepareForSleep(false)` 沒有 flag 時改呼叫 `restore_from_local_state()`——只還原 daemon
  自己的已存亮度，不 adopt handoff、不碰 handoff 檔、不寫 adopted-cycle marker。
  D11–D17 deterministic interleaving 涵蓋 pre/post commit 後延遲的 true、false fallback、
  token 不符不當作刪檔理由、真正過期清理與無新 handoff 復原；D15–D17 另涵蓋 future
  begin/commit proof、legacy 三欄 sidecar 升級與 date fallback。

**當時的本機總數（第十九次 re-review；當時的歷史紀錄，非現行——見本節上方現況區塊）：**
daemon **976 通過、0 失敗**、sleep hook **398 通過、0 失敗**、
rollback **2508 通過、0 失敗**；keyd self-test **34 個案例**、
`check-top-row-hwdb.py` `SELF-TEST=PASS`、`detect-hardware.sh` **28 個斷言**、
本機 contract check `CONTRACT OK`。

**CI 如實語：**review 時點（HEAD `8ba9ddb`）`Validate hwdb, udev & keyd` job
（#139585840279）失敗，daemon **875/0**、hook **369/3**（全為 H6）；Backup/Rollback
（#139585839927）通過 **2395/0**，其餘 workflows 成功。作者本機 372/0 是 **stub 結果，
不是 CI 結果**。當時修正後本機套件為 976/398/2508（**當時的歷史紀錄**）；請以**新 push 出去的 HEAD** 的 CI 為唯一
依據，不沿用舊綠燈或 stub 通過。此處不寫死「新 HEAD SHA」，因為後續 commit 會讓它過期。

##### 真機觀察（唯讀，2026-11-26）

先前「本環境無 HP c640 硬體」的說法**已更正**：本機唯讀檢查顯示 DMI
`sys_vendor=Google`、`product_name=Dratini`、`board_vendor=HP`，coreboot
`MrChromebox-2606.1`、hostname `ubuntu-c640`、kernel `7.0.0-44`；
`/sys/class/leds/chromeos::kbd_backlight` 存在（`max=100`、目前 `30`），且使用者 daemon
正在執行。安裝的 `/usr/local/bin/c640-kbd-backlight-sync` 對應舊 commit `a03e4a0`，
**早於第十九次 re-review 四項 fix（唯讀稽核時點的觀察）**——所以 CI 文件中「installed 與 repo byte-identical」的
說法在本機**不成立**。使用者當時回報螢幕變黑時鍵盤背光仍維持 `30`。當時的工作假說是
daemon 只把 `ScreenSaver.ActiveChanged` 當 blank 觸發，但 Wayland 在
`idle-dim=true`／`idle-brightness=30` 下可能讓螢幕黑掉而 ScreenSaver 仍 inactive——而非當輪
regression。當時現行 HEAD 的真實 S3／lock-unlock **仍 pending**（已授權，排在本輪 push 後）。
當時，本輪也尚未經硬體驗證，真實 S3 當時是 merge blocker（不是 push blocker）；
2026-11-22 紀錄仍是舊 hook 的歷史證據。**現況：**該 dim 路徑現已實作（issue #69 階段 1–3）為
idle-dim following，自階段 5b 起預設啟用（以 drop-in
`Environment=C640_KBD_ENABLE_IDLE_DIM=0` 停用）；已於 2026-12-12 在本機以 opt-in
完成實機驗證（階段 5a，見本文文末的階段 5a 輪次）。

#### 第二十次 re-review — 修復摘要（2026-11-27）

本次 fork 在第十九次之後新增六個 fix commit（2026-11-27 至 2026-11-29 分階段），
外加本文件同步 commit。review 基準為 `a1b4d17`，其上已有上一輪八個 commit
（`14c5c53`、`602acd6`、`ce083849`、`45bd76c`、`4d31b78`、`2d00e0b`、`ce9e832`、
`a1b4d17`）；它們的修復（per-group PAM jump model、H6 payload binding、
argsfp／zero-addition 與 delayed-true 處理）維持結案、不重開。第二十次 re-review
提出**六項新 finding（4 × P1 + 2 × P2）**並給出 REQUEST CHANGES——即使 `a1b4d17`
的 CI 是 7/7 全綠：**CI 全綠本身不足以作為合併依據**。

* `6826932` — **無歧義 V record schema 與跨層嚴格驗證（#1，P1 blocker）。**
  tab envelope 的 model manifest 現在附帶強制的 `# pam-model-schema v2` header 與
  `V2` record：模組 argument 以 hex 編碼，任何可變欄位都不可能含 literal TAB，
  欄位邊界因此唯一。shell emitter 與 Python consumer 共用嚴格 schema——驗證欄位數、
  boolean、整數、hex token 與 arguments fingerprint，並以解碼後 argument 的重新
  tokenise 交叉比對 fingerprint；malformed record 直接 fail closed、不產生任何
  descriptor。固定欄位位置的 shell planned filter 移入共用的 Python `plan` mode，
  P descriptor 讀取也加上 NF／regex 檢查。`argsfp` 演算法與 `ce9e832` 的
  `try_first_pass` allowlist 維持 byte-identical。PAM-108～PAM-113 涵蓋 literal
  TAB、括號內 TAB、planned filter、malformed record、外部 TAB argv 改寫通過 T3、
  以及 allowlist 連續性；退回 v1 emitter、舊 `len(fields) < 10` consumer 或舊固定
  欄位 filter 的 mutation 全數被殺死。
* `0de957e` — **reverse-caller dependency closure，無法解析拓撲即 fail closed
  （#2，P1 blocker）。** 模型現在枚舉所有 PAM service 建立含 reverse caller 的
  dependency graph，並從受管理 roots 計算 affected closure。一個涵蓋整個 affected
  closure（common、sudo 與所有受影響 service）的 batch proof 在**任何 mutation 之前**
  執行，sudo plan 使用該 mutation 前 manifest，而非已修改的 live 檔。獨立、
  僅限受管理 roots forward closure 的 fp-presence invariant 取代 `--nonfp` 作為
  「沒有 fp」證據：只經由自訂 include 可達的 fp 現在會 fail closed，不會被誤報為
  sudo-only。無法解析、逃出、不可讀或無法枚舉的拓撲在任何寫入前 fail closed；
  substack 語意也依真實 libpam 修正（視為一個不透明 handler，只有落點改變或跨越
  邊界的 jump 才需 fail closed）。PAM-114～PAM-126 加上調整過的 PAM-95／PAM-102
  涵蓋 parent jump、include-only group、nested custom fp、多檔 joint mutation、
  proof 順序與 symlink／hidden-call 控制；mutation M1–M5 全數被殺死。
* `271d34d` — **nonblocking bounded root handoff verifier（#3，P1 blocker）。**
  root hook 透過 `dir_fd` 以 `O_RDONLY|O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC` 開啟
  handoff，並在任何讀取**之前**用 `fstat` 驗證 `S_ISREG`；因此 precheck→open 之間
  換成 FIFO 會立即返回並 fail closed，而不會讓 root hook 無限等待。shell 的
  `-f`／`-L` precheck 降為 advisory，fd verifier 是唯一的判定來源。讀取上限為
  expected length + 1、oversize 直接拒絕、expected length 有守衛、所有 I/O 例外
  映射到單行 `FAIL IO`；test-mode-only failpoint（preopen FIFO／symlink／directory
  swap、infinite reader、CLOEXEC 檢查）在沒有 `C640_KBD_TEST_MODE` 時完全 inert。
  H5／H6／H6b–H6e／H7 與 stdout contract 不變；L1–L7 scratch regression 被六個
  mutation 殺死。hook suite 在此階段由 398 → 428 通過／0 失敗。
* `a428922` — **per-operation PAM transaction、三態 drift 與完整 debconf／
  saved-profile 還原（#4，P1）。** uninstall 的 immutable first-wins snapshot 完全
  不動；每次 invocation 在任何 mutation 前建立自己的 txn directory，記錄並讀回驗證
  debconf value 與 `seen` flag、savedir metadata、每個 saved profile 的 bytes，以及
  所有 `common-*`／sudo 的 bytes／metadata／planned state。單一 rollback handler
  處理所有 post-mutation 失敗並做三態 drift 判斷：live 等於 txn snapshot 就略過，
  等於我們的 planned／post-tool state 就還原，其它情況視為外部編輯——conflict、
  不覆寫、保留 live 與兩份 snapshot 並要求 manual recovery。還原會在外部工具呼叫後
  重新斷言 debconf value／`seen` 與 saved profile bytes，最後再驗證 bytes。
  PAM-127～PAM-138 對 reinstall-after-admin-edit、第二個檔案 strip 失敗、saved-byte
  drift 與非 Debian 情境做 fault injection；八個 mutation 被殺死。
* `dd64f9c` — **一次性 atomic sudo publication 與 commit 前版本 gate（#5，P2）。**
  `_pam_publish_version` 加 `_pam_atomic_publish_proven_bytes` 在 commit 前重新
  cat／stat live 檔，比對 bytes SHA-256、`dev:ino`、mode、owner 與 link target；
  symlink 直接 fail closed。同目錄 temp 檔是唯一的 mutation 點，ACL／label 採
  best-effort，`mv -T -f` 是唯一 atomic commit，之後讀回驗證。兩次 live `sed -i`
  已移除，還原走同一 publisher 搭配 txn snapshot bytes，Debian、Fedora、SUSE 與
  Arch 全部經由 checked wrapper。PAM-139～PAM-145 涵蓋 commit 失敗、temp 寫入失敗、
  two-state concurrent reader（永遠不會看到 strip-only 中間態）、commit 前 drift
  零寫入、四 distro 還原與 metadata fallback；三個 mutation 被殺死。既有
  two-sed mock 改為 publication count 斷言，保留原本的安全性質。
* `9ef485b` — **pointer 與 per-cycle generation ownership 的 sleep cleanup
  （#6，P2）。** 每一輪以 token 衍生唯一 handoff 路徑；root hook **最後**才發布
  user-readable pointer 作為 publication barrier，pointer 未翻轉前該 pair 對
  consumer 不存在。invalidation 從 pointer 讀舊 token，只刪該 token 的檔案、絕不
  碰 pointer。daemon 從 pointer lazy 解析路徑；`kept=0` 時先發布 cleanup barrier
  snapshot，再重新驗證 pointer identity、唯一 suspend bytes、resume 存在性、
  token 與 committed 欄位、agreement class、adopted-cycle state 與 nonce，全部相符
  才只刪舊 token 的檔案；任一不符即 abort、不 `rm`、不 publish fence。`user.slice`
  frozen 時沒有任何可能等待 user daemon 的 blocking lock；legacy 沒有 pointer 時
  daemon 永不刪除 handoff。hook proof、adopt 與 cleanup 共用一份 validity contract：
  有 committed 時以其為權威、不一致只警告、token 必須一致、無 flag 仍合法。
  D18–D23 與 H10–H12 加上收緊的 D21a fence 斷言，被固定路徑 `rm`、移除重新驗證
  與過早發布 pointer 的 mutation 殺死；D11–D17 與 H5–H7 維持不變。daemon suite
  976 → 1027、hook suite 428 → 450 通過／0 失敗。

每個 stage 都經過 implementer → **兩位獨立 reviewer** → fixer loop → commit，
review 過程中也發現並關閉了更多缺口。每項 finding 都有可證偽的負面測試與 mutation：
退回修復必須讓它們失敗；沒有任何既有斷言只為了讓 CI 變綠而被放寬。當時 push 前本機總數
為 daemon **1027**、hook **450**、rollback **2897**，全部 0 失敗（**當時的歷史紀錄**，
第二十次 re-review；非現行，見上方現況區塊），review 時點的 CI
事實見上——但 **CI 全綠不是合併的充分理由**。nonblocking verifier 與
generation-owned cleanup 的真實 HP c640 suspend/resume、locked defer 與 unlocked
restore **仍待執行**：真實 S3 是 merge blocker、不是 push blocker。

#### 第二十三次 re-review — 修復摘要（2026-11-29 至 2026-11-30）

獨立 re-review 的基準為 `81be5ff`，結論是 **REQUEST CHANGES，4 × P1 + 3 × P2**
（R23-01 至 R23-06 為產品 findings，R23-07 為 CI finding）。其後六個 fix stage
（`f261687`、`2f45740`、`f02ec30`、`e44b0ad`、`d2613d4`、`fa9dc97`）各自經過
implementer → 兩位獨立 reviewer → fixer loop → commit。最後的安全性提交 `7592c1a`
再修補三項 final-review 缺口：converged-target 讀取失敗的 fail-closed 路徑（PAM-167），
以及兩個被減弱的 hook mutation detector（publisher O_NOFOLLOW 的 9ab-publish、
python3 precheck 的 P8）。先前已結案項目維持結案，而
**CI 全綠本身不足以作為合併依據**：`6f6c9a2` 是 7/7，但四項 P1 blocker 仍成立，
真實 HP c640 S3 驗收也仍待完成。本輪只有最終 push SHA 自己的 CI 是驗收依據。

* **R23-01 [P1] — `f261687`，alias identity 與 unresolved-end 拒絕。** PAM graph 現在
  以獨立的 `$work/aliases` identity map 記錄指向受管理 roots 的 symlink alias
  （以 `readlink -m` 正規化 realpath）。alias 邊不進 include-edge graph、也不進
  expansion；alias 加入 affected roots，其 planned records 重新計算但保留 alias
  filetag，fp-presence 視其為 managed，verify 再對 live 狀態重新驗證 frozen aliases。
  realpath 不唯一、解析失敗或 ELOOP、逃出 PAM dir、hard link、alias bytes 與
  managed root 不同、alias→sudo 及 record 不符，全部在 mutation 前 fail closed。
  模型也在 END 早退之前檢查 unresolved `include:` 邊界：完全展開的 END 仍合法，
  `substack:` 仍視為一個不透明 handler。PAM-146～PAM-150 與獨立 libpam oracle
  （decision 7 → 0、UNSAFE）涵蓋此項。
* **R23-02 [P1] — `2f45740`，有界 nonblocking pointer reader。** `_read_pointer_token`
  改為三態（`POINTER_STATUS` = ABSENT/OK/FAIL）：目錄 fd 用
  `O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC`，entry fd 用
  `O_RDONLY|O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC`，任何讀取前先 `fstat`/`S_ISREG`，
  固定 64-byte 上限、單一尾換行 framed、bytes regex 有長度上限。python3 不可用或任何
  present-invalid 輸入都回 FAIL，絕不降級到固定 legacy 名稱；三個 root pre/post
  呼叫點在 FAIL 時於 mutation 前終止。test-only failpoint 使用前綴
  `C640_KBD_POINTER_READ_TEST_*`，非測試模式完全 inert；P0–P8 涵蓋 oversize、
  FIFO、directory、precheck→open swap、infinite-read counter 與 python3 失敗。
  hook suite 450 → 520，daemon 維持 1027。
* **R23-03 [P1] — `f02ec30`，原檔缺失時的 compare-and-create 還原。** 新增
  expected-absent version sentinel 與 `_pam_atomic_create_absent_proven_bytes`：
  在同目錄暫存 snapshot bytes、最後再讀一次 absence，然後用 **不加** `-f` 的
  `sudo ln -T` 發布，因此任何已存在的 target（包括指向目錄的 symlink）都會讓
  `link(2)` 以 EEXIST fail closed，競爭者永遠不會被覆寫。中繼資料會讀回驗證，
  暫存檔在所有路徑都會移除。只有 snapshot type 為 `file`、convergence 記錄
  `present=0` 且分類為 `restore` 時才允許重建；`force` 不能跳過 drift 檢查，
  absent snapshot 仍走 `rm -f` 並驗證 converged-absent。absent target 無法還原
  ACL／SELinux label。PAM-151～PAM-154 涵蓋精確 bytes／metadata、兩次暫存競爭者
  競賽與 symlink-to-directory 競爭者。rollback 2905 → 2943 → 2971 → 2983。
* **R23-04 [P1] — `e44b0ad`，version-record ownership 與產品自有 witness。**
  publisher 在 staging、chmod/chown 之後、rename 之前做第二次 version re-read，
  不符即零寫入；`mv -T` 仍不宣稱是 linearizable CAS，只是最後 re-read 加
  fail-closed gate。ownership 只來自成功的寫入：`published.version` 來自 read-back，
  `observed.version` 由 `_pam_txn_observe_between` 綁到 caller-owned expected bytes，
  失敗路徑改用 `_pam_txn_note_failed_write`。convergence 輸出只有在我們自己的
  tool 呼叫成功後立即取樣的產品自有 witness 才接受，存成含 `dev:ino` 與
  `author=proven` 的完整 8 欄 version；該取樣後的原地編輯或 inode 替換都是
  conflict。分類順序為 snapshot → published → observed(successful) →
  converged(proven)，rollback 使用分類時捕獲的 version，`force` 不能跳過 version
  drift。sudo-backed txn reader fail closed，損壞的 sed fallback 只接受純刪除
  子序列。PAM-155～PAM-163 含不需 tool 配合的 green case；tool 回傳到取樣之間
  少數 syscall 的窗口已如實揭露。rollback 2983 → 3018 → 3051。
* **R23-05 [P2] — `d2613d4`，root-only transaction snapshots。** txn root 與每個
  子目錄都是 `0700`，每份紀錄與 bytes 副本都是 `0600`，包含 state、selection、
  `debconf.mode`、devino、saved、files、planned、observed、published 與 converged。
  non-root installer 透過 sudo-backed `_pam_txn_read`、`_pam_txn_read_content`、
  `_pam_snapshot_read` 與 `_pam_txn_copy_record` 運作，byte-exact 地產生
  caller-owned buffer。fixer 找到的 P1（post-tool removal-only 路徑直接開啟
  root:0600 的 txn saved 副本）已關閉，live savedir 讀取也改走 sudo；保留供
  manual recovery 的 conflict txn 仍是私有的。PAM-164～PAM-166 涵蓋私有權限、
  non-root observer 與 non-root saved removal-only 重新分類；PAM-19／PAM-55 與
  Stage 1–4 不變。rollback 3051 → 3116 → 3138（byte-identical 可 traversal 副本）。
* **R23-06 [P2] — `fa9dc97`，generation-bound cycle-begin fence。**
  `CYCLE_BEGIN_FILE` 改為 `<epoch> <owner_token>`（裸 epoch 仍屬 legacy）；
  freshness skew gate 只在 owner 為空或等於 handoff token 時套用，foreign owner
  直接略過。每次寫 fence 前先 `_generation_still_current` 重驗，generation 已前進
  就放棄寫入；legacy 轉換另有第二道 post-clock guard，且沒有任何 blocking lock
  會等待 frozen 的 user daemon。pre/post/fence/late/anchor gate 讓最後 barrier
  validation 之後的窗口變得確定；D24–D24e 涵蓋 pointer 與 legacy generation、
  same-owner／foreign-owner fence 與 kept=1 anchor，atomic publish helper 內少數
  syscall 的殘餘窗口亦已揭露。daemon 1027 → 1084，hook 維持 520。
* **R23-07 [P2／CI] — `6f6c9a2`，Markdown lint。** `docs/verification.md:152`
  的 MD013 失敗（長度 181 對上限 120）已靠拆行修正；lint gate 未降低，
  也沒有更動產品程式碼。`6f6c9a2` 的 CI 為 7/7，詳見下方出處。

每個 stage 都經過 implementer → 兩位獨立 reviewer → fixer loop → commit。每項 finding
都有可證偽的負面測試與 mutation（退回修復必須讓它們失敗）；沒有任何既有斷言只為
CI 綠燈而被放寬。當時 push 前本機總數為 daemon **1084 通過／0 失敗**、hook
**520 通過／0 失敗**、rollback **3138 通過／0 失敗**，全部都是本文件同步 commit
與 push 之前在各 stage HEAD 上的本機執行（**當時的歷史紀錄**，第二十三次 re-review；非現行）。

**CI 出處（如實記載）：**基準 `81be5ff` 只有 **6／7 workflows 成功**。
Markdown Lint & Link Integrity job `141273082993` 在 2026-11-29 07:47:19Z 以
`docs/verification.md:152:121 MD013/line-length [Expected: 120; Actual: 181]`
失敗並回 exit 1。同一 SHA 的 Validate hwdb, udev & keyd job `141273082734` 回報
daemon 1027/0、hook 450/0；Backup / Rollback `141273083200` 回報 2905/0；
Real PAM helper + libpam oracle job `141273083010` 確認 `seen=true/false` round-trip
OK、PAM-77 以 rc 1、bytes 不變、無 sidecar 拒絕自訂 stack、baseline round-trip OK，
且 libpam self-test 重現原本混合群組決策 7 → 0；distro matrix 全綠。在 `6f6c9a2`
的拆行修正以及重跑僅因 `archive.ubuntu.com` timeout 而失敗的 jobs 之後，
`6f6c9a2` 達到 **7/7**。這些都是 review 基準與 `6f6c9a2` 的事實，而 `6f6c9a2`
早於六個產品 stage：**只有最終 push 出去的 SHA 自己的 CI 是驗收依據**；
不能沿用舊綠燈或本機 stub／root 通過。

**本輪本機測試時間軸（非 CI）：**rollback 2905 → 2943（alias/END）→ 2971 與
2983（absent-restore，中繼與最終）→ 3018 與 3051（ownership，中繼與最終）→
3116（root-only txn）→ 3126（fence stage）→ 3138（含 PAM-167 的 final
hardening stage）；daemon 1027 → 1084（pointer 與 fence stages）；
hook 450 → 514（pointer stage）→ 520（final hardening stage）。
真實 PAM helper CI job 在基準通過，ownership stage 也有真實 libpam self-test
通過；本輪最終 push SHA 的 CI 數字尚未產生。

**硬體狀態：**真實 HP c640 S3、鎖定時延後還原與解鎖後還原對現行 HEAD 仍
**待執行**，是 **merge blocker、不是 push blocker**。上方 2026-11-22 結果是較舊
hook 的歷史證據，不能升級為現行 HEAD 的驗收。仍未在硬體驗證的項目：有界
nonblocking generation pointer reader、generation-bound cycle-begin fence、
產品自有 convergence witness、root-only transaction snapshots，以及含
unresolved-end 拒絕的 symlink alias identity proof。scratch harness、故障注入與
確定性 interleaving 都只是本機證據；目標機上沒有重現真實 suspend hang 或真實
PAM 認證決策改變。

#### 第六次 re-review 修復（2026-11-23，僅單元測試）

Commits: `2905a55`, `f7b1c1b`, `1c447bc`.

* **只有實際套用的還原才消耗 flag。** adopt、還原與新的 `verify_restore_applied()`
  共用結果碼 `0=RC_DONE`、`1=RC_FAIL`、`2=RC_DEFER`。鎖取得失敗、`STATE`/
  `restore-pending` 仍存在、或亮度讀回與已存值不符，都回 DEFER/FAIL 而非 0。只有
  DONE 會移除 state 與兩個 handoff 檔；DEFER 保留它們讓 5 秒取樣器重試，且
  `handle_unblank()` 記錄 `unblank: restore deferred` 而非誤發 WARN。
  `log_warn_once` 改用以 state 目錄中的標記檔，讓警告在跨 subshell 時仍只出現一次。
* **損毀 manifest 採 fail-closed。** `lib/backup.sh` 對所有 reader/writer 使用單一
  驗證器：manifest 不存在時建立空骨架；已存在的損毀 manifest 會記錄
  `MANIFEST_INVALID ... original bytes left untouched`、原檔位元組不變，並讓
  `manifest_has_target`（三態 0/1/2）與三個 writer 全都失敗。備份在任何目標被碰到前
  即被拒絕。
* **熄滅前先保存。** 抽出 `compute_save_brightness()`；`save_state [value]` 在
  `flock -w "$C640_KBD_SAVE_LOCK_WAIT"`（預設 2 秒）下回傳 `0`（已保存）/
  `1`（鎖等待失敗）/ `2`（寫入失敗）。`handle_blank()` 先取樣、保存（以擷取值重試
  兩次），**之後才**寫入 0；全部失敗時記錄 `blank: brightness NOT saved`、保持 LED
  亮著並重新 seed last-user cache。`--test-blank` 在保存失敗時回傳 1。

#### 第七次 re-review 修復（2026-11-23，僅單元測試）

Commits: `a03e4a0`, `461e18e`, `ff78712`.

* **保存熄滅前的快照並自我修復無效 state。** `handle_blank()` 在關閉 LED 前只取樣一次，
  第一次 `save_state "$captured"` 就直接使用該擷取值——若取樣兩次，可能讀到 blank-side
  的硬體 `0` 而回退到過期的 last-user cache（把真實的 `30` 存成 `8`）。`save_state()`
  是原子且 first-wins **只保護有效副本**；空白、非數字、多列或二進位的 state 檔會在
  `STATE_LOCK` 內驗證後，被擷取值原子取代（`replacing invalid saved brightness with N`）。
  只有真正寫入失敗才回 rc `2` 並保持 LED 亮著；rc `0`/`1`/`2` 與結果碼/重試語意不變。
* **驗證 manifest 欄位並在更動前 gate rollback。** 共用驗證器現在會檢查欄位型別（只驗證、
  不修補）：record 的 `target` 必須是無 NUL 的絕對路徑字串，`component`/
  `installed_at`/`version`/`scope` 若存在必須是字串，
  `was_existing`/`was_enabled`/`was_active`/`was_member` 必須是布林（`"false"` 與 `1`
  會被拒絕，不轉換）；service 的 `name`/`component` 與 group 的 `group`/`user`/
  `component` 為必填，選用欄位可缺席（legacy v1），未知 key 忽略。型別錯誤是新的
  `MANIFEST_INVALID` 原因（不只是 JSON 損毀），原檔位元組不變。`rollback_component()`、
  `uninstall_keyboard()` 與 `remove_group_membership()` 在任何服務/檔案副作用前 fail
  closed，rollback 並透過 stdin 消耗驗證過的文件（無 TOCTOU）；腳本執行到一半失敗會記錄
  `rollback of <component> failed; service/file state may be partial` 並回 rc 1，
  而不是謊稱成功。
* **略過 pseudo-target。** 非絕對的 manifest target（例如指紋的
  `package:libfprint-crfpmoc`）會被略過並記錄
  `skipping manifest entry with non-absolute target`（Meson plan 的目的路徑也必須是
  絕對路徑），讓安裝器不會寫出自己驗證器日後會拒絕的紀錄。
  已被取代（#55）：`manifest_add_entry` 現在會以 rc 1 大聲拒絕非絕對 target
  （`refusing manifest entry with non-absolute target: …`）且不寫入任何內容；
  package ownership 已遷至 `manifest_add_package` 的真實 `packages[]` 項目。
  上述 skip-and-log 行為僅屬歷史紀錄。

#### 第八次 re-review 修復（2026-11-23，僅單元測試）

Commits: `354ad39`, `0113279`, `98291ec`.

* **安全欄位為必填，原始狀態未知即 fail closed。** 驗證器現在要求
  `records[*].was_existing`、`services[*].was_enabled` / `was_active`、
  `groups[*].was_member` 必須是布林——所有真實 writer（v1.0 與 v2.0）一直都會寫出
  這些欄位（已比對 git 歷史）。真正向後相容的只有頂層陣列缺席、keyd record 缺
  `component`（回填）或缺 `scope`。rollback 新增 `UNKNOWN` sentinel：欄位缺失或型別
  錯誤時不刪檔、不停服務、不移除群組成員，保留紀錄、警告並回 rc 1——絕不把 unknown
  當成 false。`_keyd_managed_by_us()` 同樣要求有效的布林快照才會停用/停止 keyd。
* **目標檔缺席時仍從第一份備份還原。** rollback 不再依 `lexists` 分支：`was_existing`
  紀錄一律找出最早且符合的備份，重建原始檔案/symlink（先暫存再 `os.replace`、
  first-wins `matches[0]`、還原 owner/symlink/mode），即使使用者或其他工具已移除安裝
  的檔案也一樣。只有整個動作成功才消耗紀錄；找不到備份時保留紀錄並警告
  (`[WARN NO BACKUP]`)，不會憑空建立檔案。
* **每個還原指令都檢查結果。** 每一次 `systemctl` enable/disable/start/stop 都會檢查
  `.returncode`（含 timeout、stderr 與 spawn error）。失敗的服務會保留紀錄、記錄
  `SERVICE_RESTORE_FAILED` / `ROLLBACK_INCOMPLETE` 並回傳非 0，供日後重試；成功的
  則記錄 `[RESTORED SERVICE]`。
* **先記錄群組 membership 再變更。** 對 `plugdev`（及其他受管理群組），安裝器先把原始
  成員資格寫入 manifest，再明確檢查 `sudo usermod -aG` 的 rc（移除 `|| true`）；失敗時
  若先前沒有紀錄，就移除剛寫入的紀錄。keyboard、fingerprint 與 EC caller 共用
  `manifest_has_group` / `manifest_remove_group` / `ensure_group_membership` helper。

所有安裝 caller 現在會先存 rollback rc、完成其餘收尾，最後才回傳該 rc，避免 `set -e`
在 rollback 失敗時提前中止收尾。

#### 第九次 re-review 修復（2026-11-23，僅單元測試）

Commits: `cf18f6b`, `ac65507`.

* **還原取代失敗時保留已安裝的目標。** `restore_original()` 現在先暫存到目標旁，對
  普通檔案/symlink 以單次原子 `os.replace()` 取代且**不先 unlink**，因此取代失敗
  絕不會讓原設定消失。任何涉及目錄的交換（含 dir→dir）都會把舊項目移到一旁（失敗時移回），
  成功後再以 `remove_path()` 清理。rollback 測試涵蓋全部 8 種 target×backup 組合。
* **找不到備份是真正的失敗。** 對沒有第一份備份的 `was_existing` 紀錄，rollback 會
  記錄 `problem("RECORD_BACKUP_MISSING", ...)`、保留紀錄、不建立假檔，其他項目仍
  正常 rollback，但會印出 `ROLLBACK_INCOMPLETE: N item(s) retained` 並回 rc 1，
  而不會印 `finished!`。
* **並行的 manifest writer 會序列化。** 每一個 manifest read-modify-write writer
  （`lib/backup.sh` 的備份 helper 加上 keyboard 的 keyd-link 正規化）共用 root 控管的
  `flock -x -w` 鎖（`$MANIFEST_DIR/.install-manifest.lock`、fd 9、可重入 depth、缺
  `flock` 或等待
  逾時即 fail closed）；gate → 重新讀取 → 決策 → 寫入的 critical section 避免
  first-wins 紀錄遺失，且每個 writer 使用唯一的 `.install-manifest.*.tmp`（mkstemp、
  fsync、`chmod 0644` 與 `os.replace`），避免平行 writer 覆寫彼此的暫存檔。鎖檔
  以 noclobber 建立，不會被任何 writer 換掉 inode。

#### 第十次 re-review 修復（2026-11-23，僅單元測試）

Commits: `afdfe19`, `df7e621`.

* **鎖已針對 symlink 替換與非特權 DoS 加固。** manifest 鎖
  （`$MANIFEST_DIR/.install-manifest.lock`、fd 9）現在是 root 擁有的 `0600` 檔案
  （舊的 `0644` 鎖會升級），因此 peer 帳號無法開啟它並以 exclusive flock 阻塞所有安裝器。
  取得鎖的工作交給短暫的 `coproc sudo bash -c` root helper：它持有 fd 9，並在**實際持有
  fd 9 的行程內**以 `/proc/$$/fd/9` 檢查 fd/路徑 `(dev,ino)`、owner `0`、mode `600` 與
  普通檔型別（真正的 `sudo` 會關閉繼承的 fd，所以用 `sudo python3 fstat(9)` 不只在真實系統
  上錯誤，還會讓測試 stub 假綠），再執行有界的 `flock -x -w` 等待
  （`CROS_ENABLEMENT_MANIFEST_LOCK_TIMEOUT`，預設 10 秒）、印出 `READY` 並阻塞讀取 stdin。
  釋放或崩潰時關閉 pipe 即產生 EOF，核心會釋放 flock，不會留下 stale lock，也不需要
  EXIT trap。symlink、非普通檔、inode 替換與不受信任的父目錄（非 root/目前使用者擁有，
  或群組/其他可寫 `mode & 022 != 0`——目錄請維持 `0755`）都會在任何特權
  chmod/chown/open 之前 fail closed；鎖檔以 `umask 077` + `set -C` 建立，絕不用 `install`。
* **整個元件操作是單一鎖交易。** `run_manifest_operation()` 為 keyboard（含 keyd 步驟）、
  audio、fingerprint（含 PAM）、EC/電池與 power 安裝器包住備份/紀錄 → 部署 → 完成/回滾，
  巢狀 helper 以 `MANIFEST_LOCK_DEPTH` 重入，`DRY_RUN` 完全不取鎖。body 以 bare call 呼叫，
  因此 `set -e` 仍生效（不會 fail-open 部署），且不安裝 EXIT trap（保留指紋安裝器既有的
  trap）。這消除了以下競態：程序 A 寫入 `was_existing=false` 紀錄後解鎖、程序 B 的 uninstall
  在目標檔缺席時消耗該紀錄，接著 A 才部署檔案，留下沒有追蹤紀錄的已部署檔案。
  `fingerprint --source` 會在整個 clone/compile 期間持鎖，平行操作請調高 timeout。

#### 第十一次 re-review 修復（2026-11-23，僅單元測試）

Commits: `751c609`, `6774033`, `69712a4`, `dab9436`.

* **plugdev 歸屬由所有元件共同判定。** `remove_group_membership()` 彙總所有元件的
  `(group,user)` 紀錄：任一明確的 `was_member=false` 即證明是我們加入的，全部為 `true`
  （或沒有紀錄）即保留（但若沒有 udev rule 需要該 group，則以 rc 3、零次 `gpasswd`
  消耗過期紀錄），安全欄位型別錯誤則 fail closed。`gpasswd -d` 成功後，該組的所有
  紀錄一併消耗，因此完整安裝/解除安裝不再取決於 keyboard 與 fingerprint 的安裝順序。
  `gpasswd -d` 失敗現在是 error 並回 rc 1（R1–R10 涵蓋原非成員/原已成員、兩種順序、
  單一模組、gpasswd 失敗、udev gating、DRY_RUN 與錯型案例）；keyboard、fingerprint 與
  EC uninstaller 會把它折進結束碼。
* **PAM 原始設定受到保護。** uninstall 不再對 sudo PAM 執行 sed：
  `disable_pam_fingerprint()` 不直接修改檔案，全由 `rollback_component("fingerprint")`
  還原原始位元組，因此原本就存在的精確 `pam_fprintd` 行會保留。安裝端改用
  `grep -qFx --` 精確比對，並支援 `CROS_ENABLEMENT_PAM_SUDO_PATH` /
  `CROS_ENABLEMENT_PAM_DIR` 測試 seam。Debian Tier 2 中，**所有** `common-*` 檔都會先
  備份，再以直接 `sed -i '/pam_fprintd\.so/d'` 只移除 fp 模組行（絕不使用
  `pam-auth-update --remove`）；debconf selection 與 `/var/lib/pam` 檔會先做 first-wins
  快照，安裝器自行以 `pam-auth-update --package` 收斂，uninstall 則在 rollback 確認
  完成後才還原。唯讀的 rollback 後檢查會在 manifest 仍有紀錄或損毀時警告，
  但絕不修改檔案；Fedora 的
  `authselect` 與 openSUSE 的 `pam-config` 狀態在 configure 時以 first-wins 擷取，
  並只在 baseline 存在且 rollback 完成時於 uninstall 還原（#55，取代先前的僅警告限制）。
  PAM-1..8 驗證原始 sudo PAM 已有該行時，安裝→解除安裝後位元組完全相同。
* **鎖的父目錄是 root 控管的信任邊界。** 只接受 root 擁有的父目錄（移除 EUID/UID 分支），
  每一層祖先目錄都檢查（非 root 擁有或群組/其他可寫但無 sticky 即 fail closed；root 擁有
  且具 sticky 的世界可寫層例如 `/tmp` `1777` 可通過；symlink 僅在其所在目錄由 root 擁有
  且不可群組/其他可寫時放行），且 root holder 以 fd 8 釘住直接父目錄（重新檢查
  uid/mode/type/dev+ino，失敗印 `FAILED:parentdir`），防止重新命名讓第二個程序對新 inode
  取鎖。S10/S10b/S10c/S10d/T13 涵蓋 user-owned 1777 祖先拒絕、root 1777 通過、
  rename 雙持鎖防護與非 root 呼叫者在預設 root-owned 路徑不誤傷。自訂可寫的 lock parent
  不再被接受。
* **CI 失敗修復——PAM 故障注入改為每次呼叫獨立。** push 後 Backup/Rollback CI job
  回報 1383 通過 / 4 失敗（合計 1387）：PAM-4 的 `STUB_FAIL_ROLLBACK_PY=1` 從父 shell
  洩漏到 PAM-8。`dab9436` 把故障旗標改為 `run_pam_install()` / `run_pam_uninstall()`
  的明確傳參，且只在 sandbox snippet 內 export，後續 uninstall 不會繼承。新增
  **PAM-9** 回歸先注入 fail=1，再故意把父環境污染為 fail=0，驗證 rollback 乾淨完成、
  PAM 檔案位元組完全相同（+5 assertions，當時總數來到 **1392**；rollback suite 當時為
  **2508** 個案例（當時的歷史紀錄；現行總數見上方現況區塊；現行 rollback suite 為 **8663**
  個案例））。

#### 第十二次 re-review 修復（2026-11-24，僅單元測試）

Commits: `6b56b0e`, `883d9c7`, `783a035`.

* **鎖的信任邊界是 canonical、無 symlink 的路徑（P2 SECURITY；自訂 manifest 路徑
  BLOCKER）。** `CROS_ENABLEMENT_MANIFEST_DIR` 必須是絕對路徑（否則
  `must be an absolute path`），且每一個字面 component 都以 `-L` 檢查：任何 symlink
  component 一律拒絕（`contains a symlink` / `untrusted symlink`），即使是 root 擁有且
  其他方面安全也一樣——這是刻意採取的 fail-closed 取捨，因為 symlink 可隱藏使用者可寫、
  能重新命名鎖的真正目標。gate 以 `realpath -e` 解析**最深的存在**前綴，補回缺少的層
  （仍支援首次建立），對**真實**路徑執行 root 控管檢查（`untrusted realpath ancestor`），
  並以該 canonical 路徑取鎖。實際持有 fd 9 的 root helper 會重新導出
  `realpath -e "$dir"` 並要求相等（`FAILED:canonical`），再檢查每一層真實祖先是否
  uid `0` 且 `mode & 022 == 0` 或為 root sticky（`FAILED:ancestor`）；fd 8 父目錄釘住與
  `FAILED:parentdir` 不變。R1（相對 CWD）、R2（信任 symlink → 使用者目標）、
  R2e2e（canonical 祖先 end-to-end）、R3（holder 拒絕 symlink 衍生路徑）與 R4（控制組）
  涵蓋回歸。
* **過期的 all-true 群組紀錄會更新（P2 PERMISSION LIFECYCLE）。**
  `_GROUP_OWNERSHIP_PY` 現在於**所有** `(group,user)` 紀錄皆為 `was_member=true`（原本就
  存在）時回 rc 3——rc 0（有 `false`）與 rc 1（無紀錄）不變，rc 2 仍 fail closed。
  rc 3 且仍有 udev rule 引用該 group 時保留 first-wins 快照；**沒有** rule（所有使用該
  group 的元件皆已卸載）時，以**零次 gpasswd** 消耗全部過期紀錄——all-true 代表我們從未
  加入 membership，消耗中繼資料不影響權限，並讓下次安裝重新擷取真實、可能包括管理員
  變更後的狀態。消耗失敗會 fail closed 並保留紀錄。R3 已調整，R11（管理員改群組後再
  安裝的可回滾時序）、R12/R13/R14 與 R9b 涵蓋生命週期。
* **Debian PAM profile selection 被完整保留（P2 STATE RESTORATION）。** 安裝時完全
  **不呼叫** `pam-auth-update --remove fprintd`：該動作也會刪除 debconf 的
  `libpam-runtime/profiles` selection，而 manifest rollback 無法還原。Tier 2 備份
  **所有** `common-*` 檔，再**直接**以 `sed -i '/pam_fprintd\.so/d'` 只移除 fp 模組行——
  同樣讓 `common-auth` 不含 fp 而消除 GDM 解鎖 Claim 競賽。由於日後
  `pam-auth-update --package` 會從當前的 `common-*` 內容推導 profile 清單，安裝器還會
  先做 selection 與 `/var/lib/pam` 的 first-wins 快照、自行以 `--package` 收斂，並在
  uninstall 時於 rollback 完成後還原。Fedora `authselect` / openSUSE `pam-config` 的
  狀態同樣以 first-wins 擷取並於 uninstall 還原（#55，取代先前的警告文字）。

#### 第十三次 re-review 修復（2026-11-24，僅單元測試）

Commits: `7ff2623`, `9799e74`, `20d94c4`.

E2E 情境：詳見 .github/workflows/install-smoke.yml（baseline / sensitivity / round-trip / non-root）。

* **PAM profile selection 跨套件更新可逆（P1）。** 安裝時先將 debconf
  `libpam-runtime/profiles` 與每個 `/var/lib/pam/*` 已儲存模組檔快照到 first-wins sidecar
  （`pam-selection` 檔為 `0644`、`pam-selection.saved` 為 root `0700` 目錄）——原子、
  所有讀取/複製經由 `sudo`，因此具備 passwordless `sudo` 的非 root 呼叫端也能還原。
  **所有**現有的 `common-*` 檔都會
  被 rollback 追蹤（不只含 fp 者，因為 `--package` 可能改寫任一檔）。直接
  `sed -i '/pam_fprintd\.so/d'` 仍立即消除 GDM 競賽；接著安裝器自行執行一次
  `pam-auth-update --package`，讓 debconf 與 `/var/lib/pam` 收斂到穩定的「無 fprintd」
  狀態，日後套件觸發的執行即為 no-op。仍然**絕不使用** `--remove`。uninstall 時，
  唯讀探測確認 sudo 與所有 `common-*` 紀錄皆已消耗後（manifest 損毀或紀錄殘留則保留快照），
  先複回儲存的位元組，以 `debconf-set-selections` 寫回原始 multiselect，再跑一次
  `--package`，並驗證線上 selection（精確或忽略空白／順序的集合比對）後才消耗 sidecar；
  比對失敗會保留它並回 rc 1。指紋安裝器會把 `disable_pam_fingerprint` 的 rc 折進 rollback_rc。
* **群組 membership 保留逐次安裝的證據（P2）。** group record 可選填布林
  `added_by_project`（缺席＝legacy `false`；型別錯誤是 `MANIFEST_INVALID` 並 fail closed）。
  `was_member` 仍是 first-wins。重裝時若原始快照為 `true` 但使用者目前不是成員（管理員在
  仍安裝時移除），writer 會設該 flag；歸屬探測把它當作 `was_member=false`（rc 0），
  uninstall 便移除本次授予的成員資格。`usermod` 失敗時以 `manifest_clear_group_added`
  只清除 **flag**；consume-all 則連整列（含 flag）一起移除。R15–R20 涵蓋此生命週期。

### 4. Wi-Fi / 藍牙 / 視訊鏡頭 / 儲存

| 檢查項目 | 結果 | 證據 |
| :--- | :---: | :--- |
| Wi-Fi 6 AX201 | ⚠️ | 📄 `hardware/lspci.txt`：`iwlwifi` 於 `00:14.3` — **裝置存在，連線/吞吐量未量測** |
| 藍牙 AX201 | ⚠️ | 📄 `hardware/lsusb.txt`：`btusb` — Intel `8087:0026` — **裝置存在，配對/音訊未量測** |
| 視訊鏡頭 | ⚠️ | 📄 `hardware/lsusb.txt`：`uvcvideo` — Foxlink `05c8:03e1` — **裝置存在，影像擷取未測試** |
| SD / SATA | ⚠️ | 📄 `hardware/lspci.txt`：`sdhci-pci` x2、`ahci` — **裝置存在，I/O 未測試** |
| WPA3 / Wi-Fi 吞吐量 | ❌ | **未量測**（證據包內無網路層測試） |

### 5. 電源與休眠

| 檢查項目 | 結果 | 證據 |
| :--- | :---: | :--- |
| 休眠模式可用 | 🟢 | 📄 `system/mem_sleep.txt`：`s2idle [deep]` — **兩者皆支援** |
| **目前預設值** | ⚠️ | **目前預設是 `deep` (S3)，不是 s2idle**（README 已改為「預設 S3 deep，s2idle 可用」） |
| 實際休眠/喚醒週期 | 🟢 | **2026-08-18 實測**：盒蓋 → `PM: suspend entry (deep)` → `ACPI: PM: Preparing to enter system sleep state S3` → 開蓋 → `Waking up from system sleep state S3` → `PM: suspend exit`，零錯誤（journalctl -k）。同時證明 `power/systemd/logind.conf.d/` 的盒蓋規則已生效。 |
| S0ix residency / ASPM 調校 | ❌ | **未量測**（無 PMC `slp_s0_residency` 證據） |
| 電池充電控制 | 🟢 | `c640-ec-control` 與 `c640-battery-limit.service`：`CHARGE_BEHAVIOUR=inhibit-charge` @ 90%（0 mA 硬體 AC 旁路；雙軌 sysfs + `ectool` LPC 控制已驗證；S3 休眠 0 空窗喚醒鉤子已實測） |

### 6. 顯示 / 圖形

| 檢查項目 | 結果 | 證據 |
| :--- | :---: | :--- |
| i915 驅動綁定 | 🟢 | 📄 `hardware/lspci.txt`：`i915` 於 `00:02.0`（CometLake-U GT2） |
| VA-API 4K 60fps 硬體解碼 | ❌ | **未量測**（證據包內無 `vainfo` 輸出） |
| 雙 Type-C 影像輸出 | ❌ | **未驗證** — 測試期間未接外接螢幕；僅有 `CROS_USBPD_CHARGER0/1` 電源節點（📄 包內無 DP alt-mode 證據） |

---

## ⚠️ 其他元件（逐列狀態）

下列檔案在上述裝置上分別是已安裝、存在但未啟用，或刻意不安裝——以狀態欄為準。
標 🟢 的列有列內註明的實測證據；標 ⚠️/❌ 的列**尚未**驗證，請視為
「提供給你的發行版參考，請自行驗證」：

| 模組 | 檔案 | 狀態 |
| :--- | :--- | :---: |
| **電源調校 — modprobe quirks** | `power/modprobe.d/99-hp-c640-power.conf` | 🟢 2026-08-19 已安裝並重開機（已過濾 d0i3、重建 initramfs）；**開蓋黑屏問題仍在**（仍須按鍵才亮——使用者已接受，見 [TROUBLESHOOTING.md §15](TROUBLESHOOTING.md)） |
| **電源調校 — wireplumber / logind** | `power/wireplumber/50-disable-suspend.conf`、`power/systemd/logind.conf.d/99-hp-c640-lid.conf` | 🟢 2026-08-18 已安裝（logind 盒蓋規則經真實 S3 週期驗證） |
| **電源調校 — TLP** | `power/tlp/99-hp-c640.conf` | ❌ 未安裝 — **與運作中的 `power-profiles-daemon` 衝突**（見下方） |
| **EC 控制與電池保護** | `ec/install-ec.sh`、`scripts/c640-ec-control.sh`、`ec/systemd/c640-battery-limit.service`、`ec/systemd/c640-ec-sleep.sh` | 🟢 2026-08-23 已安裝並實機驗證（standalone `ectool` LPC 通訊、健康度儀表板、90% 電池守護服務、0 mA 旁路斷充與 S3 喚醒鉤子皆通過實測） |
| **指紋 system-sleep hook** | `fingerprint/systemd/fprintd-sleep.sh` | 🟢 2026-08-19 已安裝並驗證（盒蓋測試：第一次解鎖即有指紋、喚醒零延遲、日誌無 retry 行） |
| **指紋 udev rule** | `fingerprint/60-cros-fp.rules` (plugdev/0660/uaccess) | 🟢 2026-08-18 已安裝，重開機後以 `getfacl` 驗證 |
| **keyd 鍵盤設定** | `keyboard/keyd/cros.conf` | 🟢 2026-10-31 已安裝；`overloadt2` 以虛擬 uinput 測試（輕點→CapsLock、長按→乾淨 Meta、Search+頂排→F1-F10）與同日實體按鍵被動擷取驗證 |
| **PipeWire phantom-jack 修補** | `audio/patches/acp-phantom-jack.patch` | ❌ 目前 PipeWire 1.6.2 已內建處理（patch 供舊版使用） |
| **觸控螢幕 / 觸控板** | 內建核心驅動（`elan_i2c`） | ⚠️ 模組存在（`i2c-ELAN0000/0001`），但**無手勢測試證據** |
| **鍵盤背光同步（ScreenBlank）** | `keyboard/c640-kbd-backlight-sync`、`61-chromeos-kbd-backlight.rules`、`c640-kbd-backlight-sync.service`、`c640-kbd-backlight-sleep.sh` | 🟢 2026-10-31 已安裝並實機驗證（事件驅動 `gdbus`/`ScreenSaver` 2→0→2、`--test-blank`/`--test-unblank` PASS、sysfs `0660 root:plugdev`、sleep hook 存還原 6→0→6——重構前的直接呼叫結果；現行 hook 為純 handoff 寫入者，見 §3）。CI 檢查部署的 daemon/unit/hook 與 repo 完全一致並執行 shell 單元測試（第二十輪最後 stage HEAD 的 push 前本機執行：1027 daemon + 450 hook + 2897 rollback，最後一項需 root；push 出去的 SHA 的 CI 數字若不同會同步更新）；但本機安裝的 daemon 對應 `a03e4a0`，**早於第十九次 re-review 四項 fix（唯讀稽核時點的觀察）**，所以「與 repo byte-identical」是 CI 的檢查結果、**不是本機事實**（見第十九次真機觀察）。**2026-11-22** 的完整真實 S3 freeze/thaw（鎖定延後 + 解鎖還原）是較舊 hook 的歷史證據；在該輪唯讀稽核時點，第二十輪的 nonblocking verifier 與 generation-owned cleanup **尚未**通過 HP c640 真實 suspend/resume 驗收——當時真實 S3 是 merge blocker、不是 push blocker（見 §3；該列描述的是當輪舊基底的歷史紀錄）。現況：最終產品安裝為 `c840c01`（md5 一致），已於 2026-12-04 通過真實 suspend/resume、locked defer 與 unlocked restore——見真實 S3 驗收與現況測試總數區塊 |
| **按鍵/指紋喚醒休眠** | 內建 ACPI | ⚠️ 開蓋 S3 喚醒已驗證（journal `PM: suspend exit`）；按鍵/指紋喚醒未測試 |
| **已知問題 — 開蓋後黑屏** | i915 PSR/FBC/GuC 調校（見 §15） | 🟡 調校已安裝但**未解決**：開蓋 S3 喚醒後螢幕仍黑到按鍵才亮——使用者已接受，對策仍未定案 |
| **Arch / Fedora / openSUSE / NixOS 打包** | `fingerprint/packaging/PKGBUILD`、`*.spec`、發行版文件 | ❌ 僅 **Ubuntu 26.04** 實測；CI 會在 Arch/Fedora/Ubuntu 容器執行安裝器的原始碼建置，但 **PKGBUILD/`.spec` 打包定義本身並未由 CI 驗證** |

> [!NOTE]
> **`power/modprobe.d/99-hp-c640-power.conf` 於 kernel ≥ 7.0**：`iwlwifi
> d0i3_disable=0` 參數在 kernel 7.0 已被移除，安裝器（`power/install-power.sh`）
> 與本機都會自動濾除該 token（否則 modprobe 失敗、**Wi-Fi 無法載入**）。
> 7.0 上 `enable_guc=2` 只代表 HuC 載入；`enable_psr=0`/`enable_fbc=1` 在此
> 專為開蓋黑屏問題套用。**本機不裝 TLP**：與 Ubuntu 26.04 正在運作的
> `power-profiles-daemon` 衝突。

---

## 📋 如何重現證據

```bash
# 一次收集硬體 + 音訊 + 指紋 + 電源完整狀態：
./scripts/sysreport.sh
# S0ix Modern Standby info 模式（不會休眠、也不會呼叫 rtcwake；透過 sudo 讀取
# PMC，對預設 PMC 路徑可能自動掛載 debugfs）：
./scripts/check-s0ix.sh
# S0ix 休眠測試（需要 sudo 與 debugfs；預設會透過 rtcwake -m freeze 實際休眠
# 約 10 秒；門檻為所設定休眠時間的 70%）：
./scripts/check-s0ix.sh --test-suspend
# 指紋註冊/驗證：
fprintd-list "$USER"
fprintd-verify "$USER"
# 音訊裝置：
aplay -l
wpctl status
# 休眠模式：
cat /sys/power/mem_sleep
```

`sysreport.sh` 行為：

* **Fail-closed**：去敏、列出檔案或發佈封存檔任一失敗都會以非零結束；確定失敗
  時不會發佈封存檔，重新命名後若無法驗證身分則會誠實回報為未驗證（目的地可能
  留有封存檔並會保留）。去敏或列出檔案失敗時，不會發佈未去敏的診斷資料。
* **權限/位置**：封存檔權限為 `0600`；預設輸出至 repo 根目錄，可用
  `C640_SYSREPORT_OUTPUT_DIR` 覆寫目的地。
* **SGID 輸出目錄（coreutils 9.5 之前）**：若輸出目錄帶 setgid，私用暫存
  目錄繼承的 setgid 位元會透過 `O_NOFOLLOW` 描述子以 `python3` 或 `perl`
  清除（perl-base 隨 Debian/Ubuntu base 系統附帶）；因此 coreutils 早於
  9.5 的系統（如 Ubuntu 24.04、Debian 12）仍可運作。一般輸出目錄則兩者
  皆不需要。
* **收集器警告僅為警告**：缺少選用工具、來源不存在，或收集器輸出為空／不完整時，
  只會產生各區段警告與最終警告摘要，不會中止已完成去敏的封存流程。
* **去敏誠實說明**：成功訊息會註明已套用盡力而為的樣式去敏規則（代表規則已執行，
  **不代表完整匿名化**）。主機名去敏涵蓋偵測到的主機名（不分大小寫），並在可安全推得時
  涵蓋其一般短名/FQDN 對應形式；為避免過度去敏，過短的衍生名稱（< 6 字元）會略過，
  其他主機別名仍可能殘留。診斷包仍可能含有敏感資料；分享前請先檢視。

`check-s0ix.sh` 在 info 模式可評估 S0ix（韌體支援 s2idle 且 PMC 計數器可讀）或
休眠測試通過時回傳 `0`；`1` 失敗、`2` 部分、`3` 無法使用、`64` 用法／設定錯誤。
在 `--test-suspend` 模式下，SLP_S0 delta 由休眠前立即取樣與喚醒後立即取樣
包覆，因此休眠前／後的等待不計入量測（仍有微小的 sudo 交接間隙）。
兩種模式皆需要 `sudo` 以探測／讀取 PMC 計數器（對預設 PMC 路徑可能自動掛載
debugfs）；`--test-suspend` 另外需要 `rtcwake`（於 sudo 特權環境中檢查可用性）
並會透過 `rtcwake` 真的讓機器休眠——完整退出碼、門檻、環境變數與權限模型請見
[power-and-suspend.md](deep-dive/power-and-suspend.md)。

> [!NOTE]
> 診斷包（`c640-diagnostic-*.tar.gz`）因可能含序號/PII 而被 .gitignore 排除。
> 若想在 repo 內留下可驗證的證據，請提交**去敏處理後**的輸出至此目錄。

---

## 🔄 最近驗證時間

* **日期**：2026-08-15（證據包）、2026-08-17（單元測試重跑）、2026-08-18
  （批次 1 安裝 + 盒蓋 S3 休眠/喚醒實測 + 指紋 Claim 競賽修復）、2026-08-19
  （system-sleep hook + i915 PSR 調校安裝並重開機；盒蓋指紋重測通過——第一次
  解鎖即成功、喚醒零延遲、日誌無 retry 行；黑屏問題未解決，使用者已接受）、2026-08-23
  （EC 90% 電池守護服務 + `c640-ec-sleep.sh` 零空窗喚醒鉤子 + standalone `ectool` LPC
  通訊已實機驗證；打包迭代 2 `1.94.10-2` 中繼資料已備妥，驅動原始碼未異動）、
  2026-08-29（鍵盤背光同步已安裝——當時僅設定、CI smoke 通過；2026-10-31 起完整驗證，見下），
  2026-10-31（依據 hwdb 轉換後 `EVIOCGKEY` 對照標準 AT 表修正鍵盤頂排映射：
  hwdb 改映射 `0x3b`-`0x44`，`EVIOCGKEYCODE` 只確認核心映射表，原始 `MSC_SCAN`
  未捕獲；keyd `overloadt2` 雙重角色 Search 以 uinput 測試與實體按鍵被動擷取驗證；
  背光同步以 `--test-blank`、`ScreenSaver.ActiveChanged`、sleep hook 端到端驗證），
  2026-11-22（Phase 6 鍵盤背光 handoff 真實 S3 驗收：systemd 259 /
  gnome-settings-daemon 50 上以 `rtcwake -m no -s 20` + `systemctl suspend`；
  鎖定喚醒時延後並保留 `state=30`，再以 `loginctl unlock-session 2` 解鎖後
  亮度/gsd/UPower 皆還原至 30 且兩個 handoff 檔皆消耗），
  2026-11-23（第六至第十一次 re-review 單元測試重跑：結果碼、manifest fail-closed、
  熄滅前保存、單次取樣/無效 state 自我修復、manifest 欄位驗證、副作用前 rollback gate
  與 rollback 安全語意——安全欄位必填/unknown 即 fail closed、目標缺席時從第一份備份
  還原、systemctl 還原檢查 rc、群組先記錄後變更、原子還原不先 unlink 且找不到備份
  回 rc 1，加上跨程序 manifest 鎖與唯一 writer 暫存檔、0600 root-only holder 鎖與
  整個操作序列化、跨元件 plugdev 歸屬、PAM 原始行只由 rollback 還原、root 控管
  lock parent + fd 8 釘住與每次呼叫獨立的 PAM 故障注入——現行總數見上方
  「現況與測試總數」；無新增真實 S3 實測），
  2026-11-24（第十二次 re-review 單元測試重跑：canonical 無 symlink 的 manifest 鎖
  信任邊界與 holder 端 `FAILED:canonical` / `FAILED:ancestor` 重驗、all-true 過期
  群組紀錄零 gpasswd 消耗、Debian PAM profile selection 以直接行移除完整保留——
  現行總數見上方；無新增真實 S3 實測），
  2026-11-24（第十三次 re-review 單元測試重跑：PAM selection/已儲存模組 first-wins
  sidecar 搭配 `--package` 收斂與 uninstall 驗證還原，以及選用的逐次安裝
  `added_by_project` 群組證據，並含真實工具的 Ubuntu 24.04 container E2E——
  現行總數見上方；無新增真實 S3 實測），
  2026-11-24（第十四次 re-review——本次 fork：上方摘要的六個 commit；rollback suite
  1981 / daemon 460 / hook 84，0 失敗；2026-11-22 後仍無新真實 S3 run；keyd chord
  的 `LEFTCTRL` guard 現在視為預期，`MSC_SCAN` 仍為推論），
  2026-11-25（第十五次 re-review——本次 fork：上方摘要的五個 commit；**當時的歷史總數**：
  rollback suite 2137 / daemon 539 / hook 161，0 失敗；2026-11-22 後仍無新真實 S3 run；
  22 PASS keyd live run 仍為歷史結果，`MSC_SCAN` 仍為推論，Tier 2 未實作），
  2026-11-25（第十六次 re-review——本次 fork：五個 commit `b572f35`、`a0a8f00`、`fca53c2`、
  `4ac9b8f`、`a4a3fcc`（見上方摘要）；當時的歷史總數 rollback 2248 / daemon 688 /
  hook 234，0 失敗；本機 contract check `CONTRACT OK`；push 前 `2588eb5` 的 7 個 workflows 全綠，
  本輪 push 後需重跑；**新 selector／root 邊界尚未在目標機以真實 S3 驗證**；22 PASS keyd
  live run 仍為歷史結果，Tier 2 未實作），
  2026-11-26（第十七次 re-review — 本次 fork：四個 commit `3adb0b8`、`d9f3acc`、`01cc2fa`、
  `68e7a21`（見上方摘要）；**當時的歷史總數** rollback 2395 / daemon 875 / hook 372，0 失敗；
  PAM module-path 規則解析器保留非 fp 位元組並區分「立即／收斂已驗證」，fd 釘住的 0600
  handoff 寫入器附帶新的 python3 執行期依賴，per-cycle identity 拒絕過期 handoff，共同故障
  撤銷搭配 monotonic TTL 與明確降級邊界；review 時 Backup/Rollback 仍在跑，同一 SHA 9bba61d
  其後 7/7 全綠（2248/688/234）；四項修復（`3adb0b8`..`68e7a21` 加上最終 review fixup）以 push
  出去的 HEAD 的 CI run 為準；**四項修復皆未經真實 S3
  驗證——待目標 HP c640 執行**；22 PASS keyd live run 仍為歷史結果，Tier 2 未實作），
  2026-11-26（第十九次 re-review — 本次 fork：四個 fix commit `14c5c53`、`602acd6`、`ce08384`、
  `45bd76c` 加上本文件同步 commit；當時本機總數 rollback 2508 / daemon 976 / hook 398，
  0 失敗（**當時的歷史紀錄**；非現行）；per-management-group PAM handler stack 搭配獨立 libpam oracle 與不支援拓撲 fail
  closed、三欄 root commit marker 搭配單一 fd byte-exact suspend payload 檢查與四欄 resume
  flag、argsfp／零新增 preservation 搭配強制復原、cycle-aware login1 清理搭配無 flag 本地
  state fallback；**review 時點 `8ba9ddb` 的 CI 為 6 成功／1 失敗——daemon 875/0、hook
  369/3（H6）見 `Validate hwdb, udev & keyd`，Backup/Rollback 2395/0；本機 372/0 是 stub
  結果、不是 CI**；僅以新 push 出去的 HEAD 的 CI 為準；唯讀真機觀察：DMI
  `Google`／`Dratini`／`HP` board、coreboot `MrChromebox-2606.1`、hostname `ubuntu-c640`、
  kernel `7.0.0-44`、LED 節點存在（`max=100`、目前 `30`）、daemon 執行中，安裝的 daemon
  仍在 `a03e4a0`（早於第十九次 re-review 四項 fix（唯讀稽核時點的觀察）），螢幕黑掉時背光仍維持 30——已知 Tier 2 限制、
  非本輪 regression；現行 HEAD 的真實 S3／lock-unlock 仍 pending；22 PASS keyd live run
  仍為歷史結果，Tier 2 未實作），
  2026-11-27（第二十次 re-review — 本次 fork：六個 fix commit `6826932`、`0de957e`、
  `271d34d`、`a428922`、`dd64f9c`、`9ef485b` 加上本文件同步 commit；六項新 finding
  為 4 × P1 + 2 × P2，每 stage 皆經兩位獨立 reviewer、可證偽的負面測試與 mutation，
  沒有任何斷言只為 CI 綠燈而放寬；最後 stage HEAD 的 push 前本機總數 rollback 2897／
  daemon 1027／hook 450，0 失敗（**當時的歷史紀錄**，第二十次 re-review；非現行），
  而 review 時點 `a1b4d17` 的 CI 為 7/7 成功，
  daemon 976/0、hook 398/0、rollback 2541/0——僅以 push 出去的 SHA 自己的 CI
  為驗收依據；V2 PAM record 與嚴格驗證、reverse-caller closure 與拓撲 fail closed、
  三態 drift 的 per-operation transaction 與完整 debconf／saved-profile 還原、
  commit 前版本 gate 的一次性 atomic sudo publication、nonblocking bounded root
  verifier，以及 pointer／per-cycle generation-owned cleanup；**本輪沒有真實 S3、
  locked defer 或 unlocked restore — merge blocker、不是 push blocker**；2026-11-22
  對較舊 hook 而言仍是歷史結果），
  2026-11-29/30（第二十三次 re-review — 本次 fork：基準 `81be5ff` 回覆 REQUEST
  CHANGES，4 P1 + 3 P2；六個 fix commit `f261687`、`2f45740`、`f02ec30`、
  `e44b0ad`、`d2613d4`、`fa9dc97` 加上本文件同步 commit；push 前本機總數
  daemon 1084/0、hook 520/0、rollback 3138/0（**當時的歷史紀錄**，第二十三次 re-review；非現行）
  — rollback 數字來自 root-only
  txn stage，另有基準的真實 PAM helper CI 通過 — 而 `81be5ff` 的 CI 為 6/7
  （MD013 job `141273082993`、`docs/verification.md:152`、181 > 120），`6f6c9a2`
  在拆行與 network-timeout job 重跑後為 7/7；**只有最終 push SHA 自己的 CI
  是驗收依據**；alias identity 與 unresolved-end 拒絕、有界 nonblocking pointer
  reader、原檔缺失的 compare-and-create 還原、產品自有 convergence witness
  與 version-record ownership、root-only txn snapshots 及 generation-bound
  cycle-begin fence；**現行 HEAD 沒有真實 S3、locked defer 或 unlocked
  restore — merge blocker、不是 push blocker**；2026-11-22 對較舊 hook 而言
  仍是歷史結果），
  2026-12-12（issue #69 鍵盤背光 idle-dim following——分支
  `fix/kbd-backlight-tier2-dim-69`：四個 stage commit `c5a5f97` fix(keyboard):
  verify backlight writes against physical sysfs value (#69)、`bb78c65`
  feat(keyboard): track idle-dim as sampler observer (#69)、`c8c897c`
  feat(keyboard): correct idle-dim brightness when gsd desyncs (#69)、`ac2c703`
  feat(keyboard): converge suspend handoff and bound dim freeze (#69)，外加本文件
  同步（含 daemon `--check` 的 `ttl_ticks=` 顯示欄位）；daemon 1708 通過／sleep-hook
  579 通過、0 失敗——本機 stub 套件，非真機證據；
  idle-dim following 已實作但 opt-in `C640_KBD_ENABLE_IDLE_DIM=1`，預設仍為 `0`，
  待階段 5 真機驗證後翻轉——不宣稱預設啟用或真機已驗證）
* **OS / 核心**：Ubuntu 26.04 LTS；2026-10-31 鍵盤/背光 session 為 `7.0.0-38-generic`，2026-08 證據包為 `7.0.0-29-generic`
* **韌體**：MrChromebox `2606.1`
* **硬體**：HP Pro c640 Chromebook（`dratini`/`hatch`）

### Issue #69 階段 5a 實機驗證 — 2026-12-12（retry2，HEAD `283fb00`）

本輪接在上方「最近驗證時間」的階段 4 輪次之後，僅就 opt-in 驗證而言取代其
「pending stage 5」待辦；階段 4 輪次原文不改。預設仍為 `0`，翻轉預設屬階段 5b，
本輪未做。

* **環境：**本機（HP Pro c640 `Dratini`，以本文既有記載為準）、GNOME Wayland、
  `idle-dim=true`、`idle-delay=300`、`idle-brightness=30`。daemon 以
  drop-in `C640_KBD_ENABLE_IDLE_DIM=1` 運行（opt-in 驗證，非預設）。
* **迭代史（誠實記錄）：**第一次嘗試抓到 gsettings schema 錯誤（`46f516e` 修正）；
  第二次抓到 dim-entry 競態（`283fb00` 修正）；此為第三次（`stage5-retry2`，
  HEAD `283fb00`）結果。
* **方法與限制：**`ResetIdletime` 不可用（須設 `MUTTER_DEBUG_RESET_IDLETIME`），
  故以 evdev uinput `REL_X`/`REL_Y` 滑鼠事件注入重置 idletime；Shift 單鍵不行。
  喚醒協議先注入 mouse（idletime 315440→3 ms、ScreenSaver 仍 `true`）後呼叫
  `SetActive(false)`；此僅在 IdleMonitor 重置與 ScreenSaver inactive 訊號層等價於
  真人打密碼解鎖，認證／登入畫面流程未涵蓋。
* **週期一（dim → blank → 喚醒）：**有效起點約 02:44:05–06（±1 s）。此前
  02:37:56–02:44:06 期間 idletime 跌回 `<5000 ms` 共 36 次，皆 `prev < 10000 ms`，
  無一符合正式 RESET 判準（`prev≥10000 ms` 跌回 `<5000 ms`），故正式 RESET 為 0 次。
  evdev 實證僅直接覆蓋 02:43:22–43 子窗的實體 BT Mouse／keyd 活動，其餘為
  CSV 型態推論。02:46:36 journal 記 `entered: threshold=150s idletime=150093ms
  pre_dim=50` 及 entry 修正 log（`captured dimmed value 30, using last-user
  pre_dim 50`）；CSV dim 檔為 `50 dim`、鍵盤 sysfs 為 30（gsd 先寫、daemon 未
  corrective）、last-user 維持 50。02:49:16 時 ScreenSaver 為 `true`、鍵盤 sysfs
  為 0，journal 記 `saved brightness 50`。喚醒後 journal 記
  `restoring brightness 50`；其後 40 秒窗內的 8 個 5 s 取樣點（首末跨度 35 s）
  及窗末快照皆為 50——此為取樣證據，非連續監測。dim 檔經 `50 exit` 後，`ABSENT`
  首見於 02:49:34 列，消失時刻僅能界定在前後取樣區間。journal 另有一條
  `[WARN] discarding invalid saved brightness ''`（02:49:24）與 ScreenSaver
  handler 重複觸發行；結果良性，但在此揭露，handler 競態未深究。
* **週期二（dim → mouse undim）：**dim 記 `50 dim`（02:52:43 同秒 CSV 列仍為
  `dim=ABSENT`；journal 條目行顯示亮度已 30（`captured dimmed value 30`、
  `entered … pre_dim=50`）；次 tick 才見 `50 dim`，次序解析度不足）。mouse undim
  後取樣點皆為 50；dim 檔 `ABSENT` 首見於 02:52:58 列，
  消失時刻同樣僅能界定在前後取樣區間，與週期一寫法相同。
* **還原路徑（分開寫）：**週期一的 daemon `restoring brightness 50` 已由 journal
  證明；gsd／daemon 誰先寫未驗證。週期二依 code 路徑與無 corrective log 推論
  gsd 先行，非直接 gsd log 證據。
* **明確未驗證：**daemon dim corrective、exit restore corrective（真機未觸發，
  單元測試覆蓋）、suspend 真機（未做）、真人密碼解鎖全路徑、其他 `pre_dim`
  數值與場景（單機各一輪）。
* **journal 摘錄範圍限制：**journal 證據為提取的 15 行，full 與 filtered 相同，
  且擷取窗未記錄，故「無 corrective」以該摘錄＋`phys == target` 邏輯為據。

### Issue #69 階段 5b — idle-dim 預設啟用 — 2026-12-12（本 commit）

* **變更：**本 commit 將 `C640_KBD_ENABLE_IDLE_DIM` 預設由 `0` 翻轉為 `1`
  （daemon source 時預設、`print_help` 文字，以及 service unit 的 drop-in
  註解——現改為記錄 opt-out 停用方式）。其餘行為不變：evaluator、corrective
  路徑與 unknown-TTL freeze 均未更動，`C640_KBD_ENABLE_IDLEMONITOR` 預設
  仍為 `0`。停用方式：在
  `/etc/systemd/user/c640-kbd-backlight-sync.service.d/override.conf` 加一支
  drop-in `Environment=C640_KBD_ENABLE_IDLE_DIM=0`，再重啟使用者 service。
* **依據與取代關係：**2026-12-12 在本機以 opt-in 完成實機驗證（上方階段 5a
  輪次）。該輪次「預設仍為 `0`」的寫法在當時正確，僅就此點由本次翻轉
  取代；階段 4 輪次與階段 5a 輪次其餘原文不改。
* **測試：**daemon 套件 1723 通過／sleep-hook 套件 579 通過、0 失敗
  （本機 stub 套件；daemon 數含新增的階段 5b 預設案例——子行程以未設
  `C640_KBD_ENABLE_IDLE_DIM` 執行 `--check`，斷言 `Idle dim enabled: 1`）。
  安裝與新預設的真機再驗證不在本輪，review 通過後執行。

### Issue #69 stage5-final 真機再驗證 — 2026-12-12（撰寫當下 HEAD：`f1c94f2` enforcer＋本 commit）

* **取代範圍（僅此兩點）：**本 addendum 僅取代階段 5b 輪次結尾「安裝與真機再驗證未做」一點，
  以及階段 5a 輪次的 opt-in 證據點（現行已驗證狀態為預設啟用安裝態）；
  階段 4、5a、5b 原文不改。
* **階段 5b 以來的變更：**`f1c94f2` 新增 blank enforcer（sampler 每 tick 在 ScreenSaver 明確
  `active` 且 sysfs-first 實體亮度非 0 時 arm `guard_blank`，後者在 +0.25s／+1.0s 重新驗證後才強制寫 0），
  且 guard 的實體讀取改為 sysfs-first。本 commit 將 dim entry 捕獲同樣改為 sysfs-first
  （`_dim_physical_brightness`，僅在 sysfs 無數值可讀時才 fallback 到 `get_brightness` 鏈），
  避免 stale UPower cache=0 在實體 LED 亮燈時毒化 `pre_dim`；entry 修正規則本身不變
  （捕獲值等於 idle 目標值、且 last-user 為不同的有效值時才改採 last-user）。
  新增 IDIM-R8(i)/(ii) 兩案鎖定兩個方向，IDIM-3/5c/5f/6/7/8 的 entry fixture 現亦同步將假 sysfs 設為
  其斷言原本假設的即時值（斷言數值不變）。
* **歷史預設啟用安裝態（於 `4843a4b` 核對）：**當時的 daemon（含該版的 entry sysfs-first 修正；
  md5 `ff79af42139d74d3de2bbbb6aea30610`）已安裝至 `/usr/local/bin/c640-kbd-backlight-sync` 並與 `4843a4b` 的 repo 檔一致，非後續整合版本
  （在驗證 HEAD `f1c94f2` 時已安裝 md5 為 `3385bde924e61034039ff1b0dada7fbf`）；測試用 drop-in 已移除
  （service `Environment=` 為空、無 `override.conf`），`systemctl --global is-enabled` 與 `--user is-enabled` 皆為 `enabled`，
  無 env 的 `--check` 顯示 `Idle dim enabled: 1`，使用者 service 為 `active` 且 journal 顯示 `IdleDim=1`。
* **主週期（t0 03:56:55 +0800）：**mouse 注入使 idletime 由 9798→658 ms；blank 前正式 RESET 次數為 0
  （正式判準：`prev>=10000 ms` 跌回 `<5000 ms`；等待段單調遞增，`<5000` 列僅 t0 列與喚醒後首列）。
  03:59:29 journal 記 `idle-dim entry: captured dimmed value 30, using last-user pre_dim 50` 與
  `idle-dim entered: threshold=150s idletime=153934ms pre_dim=50`；CSV 首見 `50 dim` 於 epoch 1797019170.8。
  blank 列 epoch 1797019325.8 為 `ss=true`、鍵盤 sysfs 0，journal 記 `saved brightness 50`。
* **外部寫回：**epoch 1797019335.851（距 blank +10.09s），目前使用者（uid 1000、`plugdev`、無 sudo）執行
  `printf '50\n' > /sys/class/leds/chromeos::kbd_backlight/brightness`（pre 0 → post 50，rc=0）。
  CSV 中唯一的鍵盤 50 且 `ss=true` 列為 epoch 1797019336.0（該列 gsd 0／UPower 50）。
* **關回（雙口徑並陳）：**journal 秒級口徑：04:02:17 `blank enforcer` arm 加上 guard 的 `+0.25s forcing 0`
  （含 UPower 強制行），距寫回約 1.15–2.15s。CSV 取樣口徑：寫後 +0.10s 列仍為 50，首個回 0 列為
  epoch 1797019340.952（summary 精度下距寫回 +5.10s）；故回到 0 為「≤ 約 5.1s（取樣上界）」，
  且「≤12s 斷言」在兩種口徑下皆成立。回 0 後的 4 列首末跨度 15.002s——此為取樣證據，非連續監測。
* **喚醒（一處順序偏差，據實記錄）：**mouse 注入後 idletime 為 349ms，但 ScreenSaver 已為 `false`
  （mouse 活動本身即解 blank，與本輪基線及 retry2 的順序不同），故該窄斷言「注入後 ss 仍 true」
  為偏差而非 PASS；其後的 `SetActive(false)` 回 rc=0。journal 隨後於 04:02:42 記
  `restoring brightness 50` 與 `idle-dim exiting`／`idle-dim exited`；喚醒後 8 列 CSV 全為 50、`last=50`；
  dim 檔首見 `ABSENT` 於 epoch 1797019368.7，故其消失時刻僅能界定在前一列（epoch 1797019363.7，仍為
  `50 exit`）之後、該首見 ABSENT 列之前。
* **污染披露（保留）：**另一套件（頂層 PID 267389，`.r70p7-full.sh`）在 3 分鐘前置輪詢（03:53:10–03:56:16）
  結束時仍在運行且繼續進行；其 log mtime 04:02:17.231 與 enforcer journal 行同秒，該 log 尾行記錄
  `FULLSUITE2_EXIT=1`。本流程寫回在 epoch／CSV／journal 三方面皆有獨立證據，但與該套件結束同秒，
  故不宣稱環境乾淨或子秒因果順序。
* **未驗證與揭露的暫態：**dim corrective、exit restore corrective（本輪未觸發）、suspend 真機、
  真人密碼解鎖全路徑、其他 `pre_dim` 值與場景仍未驗證；基線期 enforcer 暫態（03:56:44–46；
  全 journal `blank enforcer` 共 2 行：該次 1 行＋主窗 1 行）與兩處 `discarding invalid saved brightness ''`
  WARN，在此一併揭露，結果皆為良性。
* **測試（本輪重跑，本 commit 修正之後）：**daemon 套件 1764 通過／sleep-hook 套件 579 通過、0 失敗
  （本機 stub 套件）。階段 5b 輪次的 1723 為 `59c7a82` 時期數字，不回改。
