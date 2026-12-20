[English](https://github.com/samson1357924/hp-pro-c640-chromebook-linux/blob/main/README.md) | [繁體中文](https://github.com/samson1357924/hp-pro-c640-chromebook-linux/blob/main/README.zh-TW.md)

# 🔄 系統復原與解除安裝指南 (Uninstallation & Rollback)

本專案具備完整的**無損撤銷（Idempotent & Reversible）**機制。所有透過
`setup.sh` 或各子模組安裝的檔案均受到 `/var/lib/cros-enablement/install-manifest.json`
與 `/var/backups/cros-enablement/` 的保護。惟有一項限定：鍵盤背光
user service 的「無損」涵蓋安裝器變更的**全域（global）**啟用狀態
（`--global enable`／`--global disable`）；先前已存在的 per-user
**本機**啟用從未被擷取，解除安裝不會更動它（見下方 Rollback
安全保證的鍵盤背光項目）。另外，若安裝時 power（`thermald`/`tlp`）、
背光全域或 `keyd` 啟用失敗，該次安裝現在會以 rc 1 失敗，且不對該
啟用宣稱成功，已擷取的原始狀態紀錄會保留供解除安裝/重試。

---

## ⚡ 一鍵全自動解除安裝

在專案目錄下執行：

```bash
./setup.sh --uninstall
```

該指令會全自動執行：

1. 移除 `/usr/share/alsa/ucm2/` 中的 `sof-rt5682` 自訂 UCM 設定檔。
2. 移除鍵盤 hwdb 與背光同步（5 項 + runtime state 清理）：
   `/etc/udev/hwdb.d/90-chromebook-keyboard.hwdb`（+ `systemd-hwdb update`）、
   `/etc/udev/rules.d/61-chromeos-kbd-backlight.rules`（+ `udevadm trigger`）、
   `/usr/local/bin/c640-kbd-backlight-sync`、
   `/etc/systemd/user/c640-kbd-backlight-sync.service`（`--user stop` +
   `--global disable`；per-user 本機啟用不會被更動——僅停用安裝器變更的
   全域啟用，且僅在有其自身 scope 的 manifest service 紀錄時才進行）、
   `/usr/lib/systemd/system-sleep/c640-kbd-backlight-sleep.sh`，且僅當
   daemon／service 檔案／user-service 的歸屬紀錄證明背光同步為本專案所有時，
   才在有效時以讀回驗證的方式還原至 daemon 所存亮度（無效時維持不變並提示手動設定），
   並清除 runtime state（不屬上述 5 項）：`/run/c640-kbd-backlight/state`、
   綁定使用者的 `/run/user/<uid>/c640-kbd-backlight.state`、
   `/run/user/<uid>/c640-kbd-backlight.lock` 與
   `/run/user/<uid>/c640-kbd-backlight.state.lock`、
   `${TMPDIR:-/tmp}/c640-kbd-<uid>` tmpdir（綁定使用者與目前使用者）
   與 `/tmp/c640-kbd-0` root fallback，並 best-effort 移除清空後的
   `/run/c640-kbd-backlight` 目錄。
3. 移除 `/etc/udev/rules.d/60-cros-fp.rules`。
4. 移除電源管理調校（logind 設定與休眠輔助）。
5. 移除 EC 工具、90% 電池保護服務與休眠喚醒鉤子。
6. 從**本專案首次安裝前的最早備份**還原每個檔案（重裝會保留第一次備份，
   因此 rollback 永遠還原到專案介入前的狀態）。
7. 還原安裝器曾修改的 systemd 服務啟用/運作狀態（`thermald`、`tlp`、
   `c640-battery-limit.service`、`c640-kbd-backlight-sync.service` 的 `scope: user`
   經 `--global` 啟用還原 + per-user `daemon-reload`／`--user`
   start/stop——還原的是安裝器變更的**全域**啟用；先前已存在的
   per-user 本機啟用未被擷取也未被還原，因為解除安裝根本不會更動它，
   等），並移除**安裝器新增的 plugdev 群組成員**。
   歸屬由所有元件的原始狀態紀錄共同判定，故安裝前已存在或其他 udev 規則引用的
   成員資格會被保留，且各模組的解除安裝順序不影響結果。
8. 依安裝時的歸屬紀錄處理指紋加密種子 `/var/lib/fprint/crfpmoc.key`
   （見 Rollback 安全保證的種子項目）：只刪除本專案建立的種子、從安裝時備份
   還原既有種子、保留 legacy／未追蹤種子，並提示發行版重裝原生
   `libfprint` 套件的指令。

### Rollback 安全保證

rollback 只有在某筆紀錄的整個動作都確認成功後才會消耗它。若下列保證無法達成，紀錄會
**保留**在 `/var/lib/cros-enablement/install-manifest.json`，附上警告並回 rc 1（找不到
原始備份時也一樣），供日後再次執行 `./setup.sh --uninstall` 重試——絕不會被當成已完成
而悄悄略過。其他可處理的項目仍會正常 rollback，但最終結束碼非 0，且不會印出
`finished!`——最上層的 uninstaller 會改為記錄
`Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above).`：

* **原始狀態未知絕不當成 false。** 安全欄位 `was_existing`、`was_enabled`、`was_active`、
  `was_member` 為必填。若快照缺失或不是布林，rollback 拒絕自動還原該筆紀錄：檔案、
  服務狀態與群組 membership 都保持原樣，記錄警告（`RECORD_STATE_UNKNOWN` /
  `SERVICE_STATE_UNKNOWN`）並回 rc 1。同樣地，沒有有效的布林服務快照時，安裝器也不會
  停用/停止 `keyd`。
* **目標被移走時仍會還原。** 對安裝前就存在的檔案，rollback 一律從**第一份（最早）
  備份**還原——即使期間安裝的檔案/symlink 已被移除——先暫存到目標旁，再以單次原子
  `os.replace()` 取代，並保留 owner、mode 與 symlink 目標。普通檔案與 symlink **不會先
  unlink**，因此取代失敗時已安裝的目標仍保持原樣；任何涉及目錄的交換（含 dir→dir）
  都會短暫把舊項目移到一旁並在失敗時移回。找不到備份時會保留紀錄、警告（`[WARN NO BACKUP]`）、記錄
  `RECORD_BACKUP_MISSING` / `ROLLBACK_INCOMPLETE` 並回 rc 1，不會憑空建立檔案。
* **服務還原失敗就保留紀錄。** 每一次 `systemctl` enable/disable/start/stop 都會檢查
  回傳碼（含 timeout、stderr 與 spawn error）。還原失敗時會記錄
  `SERVICE_RESTORE_FAILED` / `ROLLBACK_INCOMPLETE`、保留服務紀錄供重試，並回傳非 0，
  而不是謊稱成功。唯一的逐次例外是目標已達成的情況：當記錄的原始狀態為
  disabled+inactive（`was_enabled=false`、`was_active=false`），且某次呼叫因 unit
  已不存在而回傳 rc 1（systemctl 訊息中的 `/<unit> does not exist`、
  `Unit <unit> does not exist`（目前的短形式）或 `Unit <unit> not found`——裸名稱
  紀錄如 `keyd` 會在該處被正規化為 `keyd.service`，記錄為 `[UNIT ABSENT]`）時，
  該次呼叫已達成目標狀態，因此不會發出
  `SERVICE_RESTORE_FAILED`、不會保留紀錄、也不會讓 rollback 失敗——另一動詞仍會各自
  嘗試，其他任何失敗仍會保留紀錄。
* **電源服務 baseline 於安裝任何套件之前擷取，且對從未被 mutation 的紀錄，
  其每次 mutation 都會先寫入 attempt journal**（已 mutated／legacy 的紀錄已具
  proven ownership，故不為其寫入 journal）。電源安裝器會在 `install_packages`
  執行可能啟用／啟動
  任一 unit 的套件 `postinst` **之前**，先記錄 `thermald` 與 `tlp` 的
  system-scope baseline，因此套件安裝後才擷取的快照不可能冒充安裝前
  狀態。這些紀錄帶有 `was_present` 與 `project_mutated` provenance：經確認
  不存在的 unit 會以 `was_present=false`、`was_enabled`／`was_active=false`、
  `project_mutated=false`（且 `attempt_pending=false`）mint，存在中的 unit 則以其
  擷取到的 enabled／active 狀態 mint，兩者皆為未 promote 且 `attempt_pending=false`。
  在套件步驟之前、以及每次 `enable --now` 之前，安裝器都會先把該次 attempt 寫入
  journal：對從未被 mutation 的紀錄，它會重新 probe 即時狀態、把 `was_*` baseline
  刷新為該 probe，並在同一次原子寫入中寫入 `attempt_pending=true` 與
  `pending_pre_state=<該 probe>`。操作完成後只以該 journal 的 pre-state 判定結果：
  即時狀態與 `pending_pre_state` 相同即清除 journal、紀錄維持未 promote（該次
  attempt 已證明無 mutation）；狀態不同即 promote（`project_mutated=true`、同次原子
  寫入清除 journal，`was_*` 維持在該次 attempt 的 pre-state）。由於已證明無變更而
  結束的紀錄帶有 `attempt_pending=false`，後續 retry 會在任何新 mutation 之前以
  新 probe 重新建立 baseline——因此管理員在兩次 attempt 之間自行安裝／啟用的 service
  **不會**被歸因給本專案。Uninstall 時，已 promote 的紀錄會還原原始 enabled／active
  狀態；原先不存在的 unit 則還原至 absent-goal 的 `disable`／`stop`（僅屬局部還原：
  `thermald`／`tlp` 套件本身**不會**被移除）；已解決、從未被 mutation 的紀錄
  （`project_mutated=false` 且明確帶 `attempt_pending=false`、無
  `pending_pre_state`，且 baseline 一致——`was_present=false` 僅在
  `was_enabled=false` 且 `was_active=false` 時方為一致）
  則以**零** `systemctl` 動詞消耗，外部設定的狀態原樣保留；不一致的紀錄則予以保留。
  **未解決的 attempt**——操作已執行但結果從未被證明（probe 失敗、promotion／clear
  寫入失敗、或在 journal 寫入與其 resolution 之間被中斷），或 pending-without-operation
  紀錄（begin 成功後、派送操作前遭中斷，或稍後 begin 失敗後無法確認清理結果）——
  會讓紀錄維持 pending（`attempt_pending=true` 並帶其 `pending_pre_state`）。套件階段會先替
  `thermald`、`tlp` 寫入 journal，再呼叫 `install_packages`；若後續 begin 失敗，安裝器會
  嘗試清除本次執行已寫入的所有 journal，因為尚未派送套件操作。
  個別服務在 `systemctl enable` 前寫入失敗時也適用同一規則，先前未解決的紀錄會保留。
  清理成功就不會留下新的
  pending 紀錄；若遭中斷或清理失敗，保留的 journal 不會被當成「確定沒有變更」的證明，
  因為 pre-state probe 之後可能發生外部變更。此時 install 會以 rc 1 拒絕
  進一步 mutation（無法自動解決的 retry 在套件／enable 之前停止；操作後的 resolution
  失敗會在設定檔部署／後續 enable 之前停止），uninstall 則**保留**該紀錄、對該 unit 執行
  **零** `systemctl` 動詞，並以 `SERVICE_STATE_UNKNOWN` 回 rc 1——絕不會謊報未執行
  verb-less consume 為成功。Retry 只在已證明 net-zero（即時狀態與 journal 的
  `pending_pre_state` 完全相同）時自動清除 pending attempt；狀態不同絕不會以與原始
  baseline 的 diff 直接 promote，因為差異可能來自管理員在兩次 attempt 之間的獨立變更。
  若差異無法自動解決，由操作者判定歸屬（見 TROUBLESHOOTING.md「Power uninstall
  retained：SERVICE_STATE_UNKNOWN／attempt_pending」）：確認為本專案造成 →
  `manifest_mark_service_mutated <unit> power system`；確認為外部／管理員造成 →
  `manifest_clear_service_attempt_pending <unit> power system` 後再 retry（retry
  會以新 probe 重新建立
  baseline）。上一版所 mint 的紀錄（`project_mutated=false` 且無 journal 欄位）亦同樣
  視為未解決：其隱含 pre-state 為所記錄的 `was_*` baseline，uninstall 會保留它，
  install retry 僅在即時狀態仍與該 baseline 相同時自動清除——否則適用相同的操作者補救。
  安裝與 uninstall 之間請勿降版至上一版：其讀取者不理解 journal 欄位。完全沒有
  `project_mutated` 的紀錄（其他元件的 legacy 紀錄）維持不變：欄位缺席的
  `was_present` 讀為 present，欄位缺席的 `project_mutated` 讀為 proven，
  故其先前的還原行為不變；電源設定檔紀錄／rollback 亦維持既有
  backup-and-restore 行為。電源安裝器也會在任何 baseline 擷取、probe、
  套件呼叫或 manifest 寫入**之前**驗證發行版系列：僅 `debian`、`fedora`、
  `arch` 與 `suse`（imperative package installation）可繼續。未知系列與
  NixOS 現在會在任何變更**之前**以 rc 1 拒絕——先前安裝器會發出警告後
  繼續執行、且不執行套件步驟；NixOS 需要宣告式的 `configuration.nix`，
  而此 imperative 安裝器不會 mutation 它。
* **先記錄群組 membership 再變更。** 安裝器先把原始 `plugdev` 成員資格寫入 manifest，
  之後才明確檢查 `usermod` 的 rc。若變更失敗，就移除剛寫入的紀錄（除非已有較早的
  紀錄），以免日後 uninstall 移除使用者自行取得的成員資格。
* **plugdev 歸屬由所有元件共同判定，過期紀錄會更新。** 完整安裝可能對同一組
  `(group,user)` 寫入兩筆紀錄（例如 keyboard 記錄 `was_member=false`，fingerprint 之後
  記錄 `was_member=true`）。共用的歸屬探測回 rc 0 代表至少一筆明確為
  `was_member=false`（是我們加入的），rc 1 代表該組**完全沒有紀錄**，rc 3 代表
  **全部紀錄皆為 `was_member=true`**（原本就存在），rc 2 代表欄位缺失或型別錯誤
  （fail closed、不更動）。first-wins 不變：任一 `false` 即授權 `gpasswd -d`，而仍引用
  該 group 的 udev rule 會保留成員資格。`gpasswd -d` 成功後，該組的所有紀錄（含他元件的
  `true`）一併消耗，因此先解除安裝 fingerprint 或先解除安裝 keyboard 結果相同。**rc 3
  時完全不呼叫 gpasswd**（all-true 代表從未加過 membership）：若仍有 udev rule 引用該
  group，則保留 first-wins 快照；一旦沒有 rule 引用它——代表所有使用該 group 的元件
  皆已卸載——就以**零次 gpasswd** 消耗全部過期紀錄，讓下次安裝重新擷取真實、可能包括
  管理員變更後的成員資格。消耗失敗會 fail closed 並保留紀錄供重試。`gpasswd -d` 失敗
  會記錄 error 並回 rc 1（三個 uninstaller 會把它折進結束碼），不再謊報移除成功，
  紀錄留待日後重試。
* **每次安裝重新授予的成員資格會被逐次記錄。** group record 可選填布林 `added_by_project`
  （缺席＝legacy `false`，代表「沒有額外證據」；出現但型別錯誤是 `MANIFEST_INVALID` 並
  fail closed）。`was_member` 仍是 first-wins，重裝絕不覆寫。若原始快照為 `true` 但使用者
  現在**不是**成員——表示管理員在元件仍安裝時移除了成員資格——本次安裝即將重新加入，
  writer 便在未變動的 `true` 快照旁設 `added_by_project=true`。歸屬探測因此把該 flag 當作
  明確的 `was_member=false`（rc 0），uninstall 便執行 `gpasswd -d`，移除本次所授予的成員資格。
  若 `usermod -aG` 失敗，`manifest_clear_group_added` 只清除 **該 flag**（first-wins 紀錄保留）；
  consume-all 則連整列（含 flag）一起移除。沒有 flag 時，全 `true` 快照仍是 rc 3（「我們從未
  加入」：零次 gpasswd，只有沒有 udev rule 需要該 group 時才消耗過期紀錄）——flag 不會因為
  原始快照為 `true` 就被丟棄。
* **symlinked `common-*` 中有生效 fprintd 時安裝 fail closed。** Debian/Ubuntu 安裝器在任何
  first-wins snapshot、manifest 備份、`sed`、`pam-auth-update` 呼叫或 sudo 變更之前，都會
  透過 `sudo` 探測每個 `common-*` 目標，並掃描**生效中**（非註解）的 `pam_fprintd.so` 模組行。
  symlinked `common-*` 若有該行，`sed -i` 不解引用就無法移除模組，因此安裝以非 0 結束，
  且**PAM 檔與 debconf selection 完全不變**（也不發布 snapshot）。無法讀取或 grep 錯誤
  也 fail closed；不存在或 dangling 目標視為沒有生效模組。安裝成功後的 postcondition 會
  驗證**實際的** `common-*` 位元組沒有生效 fprintd——debconf selection 中留有已停用記錄
  **不算**通過。請手動修正 symlink／真實目標後重跑安裝。
* **只有 module-path 欄位算數；自訂 stack 採 fail closed。** scan、strip 與 postcondition
  共用同一個 PAM 規則解析器。行尾 `#` 註解（或 argument）提及 `pam_fprintd.so` **不是**生效
  模組——例如 `auth required pam_unix.so nullok # fallback when pam_fprintd.so unavailable`
  的非指紋規則會以位元組完整保留。bracketed control、`\` 續行與 `@include`/`@substack`
  都當作 stack entry 解析。不確定語法、module path 格式錯誤，或移除 fp 規則會改變
  numeric jump／自訂落點時，安裝在任何編輯**之前 fail closed**
  （`Uncertain PAM rule syntax ... refusing to modify PAM configuration`、
  `numeric jump target identity changes after removing fingerprint module`），原始位元組不變。
  postcondition 會重新驗證非 fp 規則順序與 jump 落點。「目前沒有生效 fp 模組」與「收斂已
  驗證」是**不同的事實**：收斂失敗會如實記錄（`convergence NOT verified yet`），也不能單獨
  證明 jump 落點保持穩定。
* **依 management group 個別建模、argument 指紋與強制復原（第十九次 re-review）。** awk
  解析器現在只輸出原始 rule facts；`lib/pam_stack_model.py` 為每個 management group
  建立獨立 handler stack、展開 `@include`、把 substack 視為不透明 frame，並在未建模 substack
  可能影響 numeric jump 或 transformation、或拓撲無法解析／不支援時於任何編輯**之前 fail closed**
  （`Uncertain PAM rule syntax ... refusing to modify PAM configuration`、
  `Unsupported PAM stack topology in common-* files; refusing to modify PAM configuration`、
  `Removing the fingerprint rule ... would change a per-management-group stack or its
  numeric jump target ...`）。每個保留規則都帶 `argsfp`——完整 argument vector 的單射
  hex 指紋；non-fp postcondition 是**零新增** gate（allowlist 預設為空），因此外部工具
  新增或改寫規則會 fail closed
  （`a non-fprintd PAM rule or a numeric jump endpoint changed during convergence ...`）。
  若 mutation 後 T3 或 sudo 驗證失敗，安裝器會先從保留的 snapshot **強制還原**
  `common-*`／sudo 再回 rc 1
  （`PAM transaction failed after mutation; force-restoring common-*/sudo from the
  first-wins snapshot ...`）；該路徑保留、不消耗 snapshot，強制還原失敗則回
  `manual recovery required`。
* **PAM 檔案位元組由 rollback 還原；debconf selection 則快照、收斂後還原。**
  `disable_pam_fingerprint()` **不對 `/etc/pam.d/sudo`（或任何發行版 PAM 檔）執行 sed
  或直接修改**。所有位元組都由 `rollback_component("fingerprint")` 從第一份備份還原，
  因此安裝前就已存在的精確 `pam_fprintd` 行會被保留。Debian/Ubuntu 上安裝器現在會：
  (1) 把 debconf `libpam-runtime/profiles` selection 與 `/var/lib/pam` 下每個已儲存的模組檔
  快照到 manifest 旁的 sidecar（`pam-selection` 檔案 `0644`、`pam-selection.saved` 為 root
  擁有的 `0700` 目錄）——first-wins、原子，所有讀取/複製都經由 `sudo`，讓非 root uninstall
  也能還原、root-only 的 `/var/lib/pam` 也能擷取；並發布**第三個 half**——root 擁有 `0700` 的
  `pam-selection.common`，記錄每個 `common-*`／sudo 目標的位元組、mode、lstat owner、type、
  symlink target 與 absence，以及 live savedir 目錄的 presence/mode/owner。對 **symlink**
  目標，記錄的是**連結本身的 lstat owner**，還原時先在同目錄暫存連結，再以
  **`chown -h` + `mv -T -f --`** 取代，絕不解引用該連結。三個 half 都是 first-wins。
  savedir entry set 會記錄成具 checksum 的 以 NUL 分隔並排序的 `name<TAB>type` manifest，並區分
  `absent`／`empty`／`nonempty` 三態，於最終驗證與 live 目錄比對；任何**非 regular
  entry**（symlink、目錄、FIFO／裝置）皆 fail closed，不會被悄悄略過。沒有 entries 行的
  legacy `.common` 降級為 WARN-only 的 best-effort 檢查
  （`Legacy PAM snapshot has no savedir entry-set manifest ...`）。(2) 備份**所有**現有的 `common-*` 檔，不只含 fp 者，因為
  `--package` 可能改寫任一個；(3) 只以解析器認定的精確實體行範圍移除 fp
  模組行（單行規則用 `sed -i -e "<start>d"`，多行規則用 `sed -i -e
  "<start>,<end>d"`）——絕不以 `pam_fprintd.so` 字樣比對，因此非 fp 行的
  註解或 argument 提及會 byte-for-byte 保留——立即消除 GDM 競賽；
  (4) 自己先跑一次 `pam-auth-update --package`，讓 debconf 與
  `/var/lib/pam` 收斂到穩定的「無 fprintd」狀態，日後套件觸發的執行即為 no-op。它**絕不**
  呼叫 `pam-auth-update --remove`（該動作會直接刪除 debconf selection）。uninstall 時的順序
  是：所有外部工具呼叫先結束，再從 `.common` 重新套用原始 `common-*`／sudo 狀態，接著做
  **最終驗證**——檢查 bytes/mode/owner/type/link/absence（含還原後 symlink 的 lstat owner）、
  savedir 目錄**與完整 entry set**、以及 selection/seen；
  全部通過才一次消耗 selection、`.saved` 與 `.common` 三個 half。「manifest record 已消耗 +
  selection 相等」**不算**成功。還原失敗保留三個 half 並回 rc 1；manifest 損毀或有紀錄殘留
  則完全不寫 debconf，保留快照供重試。若最後一個 `.common` half 在其他兩半已消耗後刪除失敗，
   sidecar 會重建但狀態**無法自動重試**——日誌會出現 `manual recovery is REQUIRED`，
   保留的檔案必須手動清理。非 root 安裝器搭配
  passwordless `sudo` 全程皆支援。**取捨**：快照具有最終權威，因此管理員在安裝期間刻意變更
  selection，會在 uninstall 時被覆寫；安裝期間手動重新啟用 fprintd profile（例如
  `pam-auth-update --enable fprintd`）會把 fp 行寫回 `common-auth`，直至 uninstall 前都恢復
  GDM 競賽。沒有 `.common` 的 legacy sidecar 會明確發出 `Legacy PAM snapshot has no ... (best effort only)` WARN，且
  **不**宣稱任何位元組／中繼資料保證（僅 best effort）；`.saved` 缺失但 live savedir 非空時
  fail closed 並需要手動復原；對 `common-*` 的語意變更（新增／移除／調換 MODULE 行，記錄為
  `External content change detected`）會回 rc 1 並保留三個 half。唯讀的 rollback 後檢查會在
  manifest 仍記錄 `/etc/pam.d/sudo` 時警告（可能需要手動清理），或在 manifest 損毀時警告——
  兩者都不修改檔案。Fedora 與 openSUSE 以相同方式追蹤：configure 第一次修改 distro 工具前，
  先把 first-wins baseline sidecar captured 到 manifest 旁（`pam-fedora-baseline` 記錄
  authselect profile 與完整啟用 feature 清單，依真實 `authselect current` 輸出解析；
  `pam-suse-baseline` 記錄 `pam-config -q --fprintd` 是否回報 fprintd 已啟用，
以及確切的 fprintd module options（停用時為空）；升級前的 v1 baseline 若沒有
`options=` 行，會以空 options 的裸 enabled／disabled replay，並記錄警告說明
無法從中還原升級前的 debug option）。uninstall
  時僅當該檔案存在且 rollback 完成才還原 baseline——authselect 以 diff-replay feature
  清單並重新讀取驗證——且只有成功才消耗；沒有 baseline 時絕不呼叫 distro 工具。還原會
  replay 已擷取的 profile 與 feature 集合，因此管理員在安裝與 uninstall 間所做的
  authselect/pam 變更會被 revert 回安裝前 baseline（與 Debian selection 快照相同的取捨）。
  擷取失敗
  （例如 `authselect current` 沒有選定任何 profile）會在任何異動前 fail closed 讓
  configure 失敗。pending 的 PAM 快照若種類與目前發行版系列不符（cross-family），會
  fail closed 並給出手動復原指引；openSUSE 設定若帶有不可 replay 的 fprintd 選項
  （`--fprintd-debug` 以外）也會在任何異動前 fail closed 拒絕 configure。
* **Uninstall 只會觸碰本專案安裝的元件。** 每個元件的 uninstaller 都先 probe manifest
  （`lib/backup.sh` 的 `manifest_component_state`）：manifest 缺失、或有效 manifest 中
  在 `records`、`services`、`groups`、`packages[]` 或 `actions[]` 沒有該元件的任何項目時，
  是**回傳 0 的 no-op**——不 disable 任何 service、不觸碰檔案或 seed、不移除 package。
  鍵盤的 probe 在 fail-closed 的 manifest-load gate 與 legacy keyd-link component
  backfill（`_normalize_keyd_link_manifest_component`）之後才執行；該 backfill 可能
  改寫那一筆 manifest 紀錄——僅屬 manifest 內部的寫入——之後才由 probe 判定；
  probe 之前不會有 service、群組或檔案副作用。（EC binary 與鍵盤背光 service 亦同，
  只會對已追蹤元件執行或 disable——EC 的 gate 以個別目標為準，見下方 EC 項目；
  鍵盤背光的 disable 亦為 scope 精確，見下方鍵盤項目。）指紋的 probe 同樣在
其 operation-entry recovery gate 之後才執行；該 gate 可能先 commit 或清除
pending 的 meson install-plan journal（僅屬 manifest／journal 寫入）之後才由
probe 判定；無法還原的 journal 會讓整個操作以 rc 1 fail closed，journal 與
備份保留。**損毀的** manifest 則以
  rc 1 fail closed 且零副作用。一個例外：若 manifest 紀錄已
  排空但 PAM restore 快照仍 pending，指紋 uninstaller 會繼續執行，讓 pending 的還原完成。
  當指紋 rollback（或 seed 紀錄）失敗時，group/package/udev/ldconfig 清理仍會被 gate
  （紀錄保留供 retry），但 PAM restore 仍會被嘗試：`lib/pam.sh` 會以自身 gate 判斷，
  當仍有 PAM manifest 紀錄存活時拒絕執行，因此非 PAM 的 rollback 失敗不會讓 PAM
  sidecar/baseline 被 strand。
  `libfprint-crfpmoc` package 僅在屬本專案所有時才移除：manifest 的 `packages[]`
  區段必須有紀錄，而該紀錄僅在安裝前已證明 absent-clean、或本來即屬本專案所有時
  才會建立（prebuilt 安裝在通過 postcondition 後記錄；source 安裝絕不記錄）。既有
  package——包含本專案後來覆蓋安裝或升級過者——不會取得可移除的歸屬紀錄，會原地保留；
  **所有權追蹤啟用前**（或紀錄寫入失敗時）已安裝的 package 亦同，日誌警告會告知可透過
  package manager（例如 `apt`）手動移除。移除亦需身分連續性證明：僅在紀錄有
  完整 evra＋arch、且 package-manager 即時查詢成功並與紀錄相符時才授權移除——查詢
  失敗、紀錄不可讀、legacy／部分身分（缺 evra 或 arch）、或身分不符（遭外部替換）
  都不移除任何套件，紀錄保留。legacy／部分紀錄的復原方式為手動移除：請透過 package
  manager 移除該 package，再重跑 uninstall，讓嚴格 absence 查詢消耗過期紀錄。這僅證明
  目前安裝的是相同 evra／arch：package 資料庫無法區分身分相同的外部重裝。對已擁有
  package 的重裝，僅當舊完整身分同時與初始及 pre-candidate 即時身分相符時才更新紀錄
  身分。連續性無法證明時，過期紀錄會在 candidate 交易執行**之前**撤銷——事先 durable
  移除，如此 candidate 即使重裝回紀錄的身分，也絕不會悄悄重新授權自動移除——package
  保持安裝且無自動移除權。若該撤銷無法 persist，candidate 安裝會直接被拒（rc 3，
  `revoke-failed` 指引）：candidate 交易絕不會被嘗試，package 維持在 pre-candidate
  快照的狀態。Arch 以外，移除前先模擬交易作為 advisory pre-check，其計畫必須恰為
  `libfprint-crfpmoc`（不得有其他移除或安裝；apt summary 接受**任何** `not upgraded`
  數字，無害的 `apt autoremove` advisory 區塊——token 驗證後捨棄、絕不執行——不會
  使計畫被拒；zypper parser 接受 `will be REMOVED` 與 `is/are going to be REMOVED`
  兩種 header）；計畫不明或較大時不移除任何套件，紀錄保留，並指引檢查 reverse
  dependencies（例如原廠 `fprintd` 的使用端）後再透過 package manager 手動移除。模擬
  不能證明實際執行的交易：apt／dnf／zypper 的真實移除會以互動方式執行（stdin 保持
  繼承，且**明確停用 manager auto-confirm**：`apt-get -o
  APT::Get::Assume-Yes=false -o APT::Get::Assume-No=false`；`dnf
  --setopt=assumeyes=False --setopt=defaultyes=False
  --setopt=assumeno=False`；zypper 沒有 auto-confirm 的設定機制，且絕不傳入
  `--non-interactive`），因此本機的 manager 設定無法繞過 prompt：實際執行的那次呼叫
  會以自身 prompt 顯示實際計畫並要求確認。非 TTY 執行會拒絕自動移除，保留紀錄，並印出確切的手動移除指令。
  Arch 不需模擬或 TTY：`pacman -R --noconfirm` 是單一自動交易，且未加 `-s`／`-u` 時
  會拒絕破壞相依而非連鎖移除。只有移除與 package-manager absence 檢查都成功後才消耗
  該紀錄。在**未知發行版系列**下，
  若仍有歸屬狀態 pending（本專案擁有 `libfprint-crfpmoc` 的 package 紀錄，或 manifest 旁仍有
  PAM restore 快照，如 `pam-selection*`／`pam-fedora-baseline`／`pam-suse-baseline`），
  uninstall 改為 fail closed 回 rc 1，記錄手動復原指引（以 package manager 移除該 package／
  手動還原 PAM 快照，日誌會列出確切路徑），並保留 ownership／PAM 紀錄供重試——不會在它們被
  strand 時謊報成功；手動移除後，在可識別的發行版系列下重試即可消耗該紀錄。若無任何歸屬
  pending，未知系列仍只發出警告並不觸碰 package（回 rc 0）。同樣地，若缺
  `component` 的舊版 `/etc/keyd/default.conf` manifest 紀錄的 `component=keyboard`
  回填失敗，鍵盤 uninstall 會在任何副作用之前 fail closed 回 rc 1，紀錄保留供重試——請排除
  回填失敗、手動回填 `component=keyboard`，或移除該紀錄（見日誌）。
* **指紋種子的歸屬在安裝開始時僅記錄 intent，完成部署後才完成。** 第一次使用
  driver 前，安裝器會記錄 `/var/lib/fprint/crfpmoc.key` 是否原本就存在（既有種子會
  被備份、絕不覆寫）。種子不存在時，該第一筆紀錄僅為 intent（`was_existing=false`
  且無 `added_by_project` flag）——安裝開始時不存在並不能證明後續種子必由本次生命
  週期建立。它只有在部署完成**且同一執行中已驗證 fprintd 啟動**後（`fprintd` restart
  與 `fprintd-list` probe 皆成功，且 PAM／service configure 前種子仍不存在）才成為
  可消耗的 created 歸屬。啟動未驗證本身**不會**讓安裝失敗，但 intent 會保留，種子
  在 uninstall 時也會被保留。因此未完成的安裝在 uninstall 時會保留種子：
  intent 紀錄被剝除、種子保留，日誌並給出手動清除指引（`sudo rm
  /var/lib/fprint/crfpmoc.key`，如需再重新註冊）。Uninstall 同樣只對完成安裝的
  created 紀錄刪除種子、從安裝時備份還原既有種子，並**保留** legacy／未追蹤種子。
  本 PR 較早（pre-fix）commits 所寫、`was_existing=false`＋`added_by_project=true`
  的紀錄會被 grandfather 為 created；對那些 commits 的早期失敗安裝，請在 uninstall
  前先檢查種子（若可能為外部建立，請先備份）。直接呼叫 `rollback_component` 時亦
  會保留 intent／legacy 種子紀錄並保留種子。種子處理失敗會保留紀錄供重試。
* **EC 硬體重置分階段、經信任把關，且僅在有重置證據時執行。** 標準安裝從未改變
  充電或風扇狀態，因此其 uninstall **不會**執行 `battery-full` 或 `fan-auto`。
  安裝程式在 daemon-reload 成功後、執行 `enable --now` 前寫入
  `battery-full-pending`，啟用成功後記錄 `battery-full`，最後部署喚醒掛鉤。
  任一授權都代表充電模式可能已變更。若首次安裝的服務原本停用且未執行，
  能確認尚未派送啟用命令，也沒有先前的授權或掛鉤可能改變充電模式，
  解除安裝就只回復檔案，不重置充電模式或停止服務。寫入 `uninstall-quiesced` 前，
  程式會再次確認服務未執行，且已停用或確認不存在。若服務已啟動、已啟用或無法
  確認狀態，程式會保留檔案和紀錄。預演也會顯示相同的拒絕原因。
  再次執行 `--enable-battery-limit` 時，程式會保留內容相符且可執行的專案掛鉤。
  若要升級已記錄的舊版掛鉤，請先完成 EC 解除安裝，再用 `--enable-battery-limit` 重新安裝。
  若需重置且舊版喚醒掛鉤無法鎖定原始 inode，解除安裝會停用掛鉤並將開機 ID
  寫入其擴充屬性 `user.c640_ec_disabled_boot`。請重新開機後再執行解除安裝，
  以確保先前派送的掛鉤已結束。若檔案系統不支援擴充屬性，請確認專案掛鉤
  `/usr/lib/systemd/system-sleep/c640-ec-sleep.sh` 已移除所有執行權限，
  重新開機後將停用的檔案移出掛鉤目錄，再重試解除安裝。請保留清單和備份。
  舊版安裝若中途停止，可能只留下 EC 喚醒掛鉤的紀錄，沒有服務紀錄或重置授權。
  掛鉤可能已在喚醒時執行，因此解除安裝時會提示充電狀態未知，並跳過重置。
  請在解除安裝後檢查充電模式。若希望恢復完整充電，可在可信任的專案目錄內
  執行 `scripts/c640-ec-control.sh battery-full`。
  Service 紀錄帶有**明確 scope**：`manifest_add_service` 要求呼叫者明示 `system`／
  `user`，絕不由另一 scope 的同名 unit 推論而來（dedup key 為 name＋component＋scope，
  rollback deferral 亦為 scope-specific，例如
  `c640-battery-limit.service@system`）。Service 狀態擷取現在要求已證明的
  `is-enabled`／`is-active` 輸出——無法證明安裝前狀態時（例如無 systemd
  的 container），安裝會拒絕 mint baseline 紀錄（EC enable 亦會停止）；
  修正查詢後再重試。僅 runtime 啟用（`enabled-runtime`）同樣會被拒絕，
  因為沒有任何還原路徑能忠實重現它——uninstall 時的持久 `enable` 會活過
  該 reboot-scoped baseline；請將啟用改為持久化（`systemctl enable <unit>`）
  或完全停用該 unit 後再重試。在 EC 的 enable 與 uninstall 入口，單一
  legacy 誤 scope 的 battery 紀錄會遷移為 system scope 並標記
  `scope_migrated_unverified`：其 `was_*` 值是從錯誤的 manager 擷取，因此原樣保留但
  **不**被信任為安裝前的 system-scope 原始狀態。Enable 與 uninstall 遂拒絕執行（保留
  標記紀錄供重試），直到操作者確認 `was_enabled`／`was_active` 為經核實的安裝前
  **system**-scope 值（必要時更正），並自 manifest 紀錄中移除
  `scope_migrated_unverified`，再重試。manifest 若同時帶有**兩個 scope**（或重複紀錄），
  會拒絕並給出復原指引（手動移除過期的 user-scope 紀錄、保留 system 紀錄，再重試），
  且 manifest 維持 byte-identical。分階段 uninstall 的最後斷言亦適用同樣的
  **先移除、再 retry** 順序：若 rollback 後仍殘留過期的 user-scope battery 紀錄，請在
  retry 之前先手動移除它——retry 會先把單一 user-scope 紀錄遷移為 system scope 並標記
  `scope_migrated_unverified`，在該 unverified gate 拒絕，不會回到最後斷言。已知限制：先前（pre-fix）build 已遷移為 system scope
  的紀錄未帶 marker，與正確擷取的 system-scope 紀錄無從區分；若懷疑曾發生此類 legacy
  遷移，請在 uninstall 前手動核對其 `was_*` 值是否與安裝前的 system unit 相符。
  同理，pre-fix build 由 `enabled-runtime` baseline mint 的紀錄
  （`was_enabled=true`）與 canonical 的持久 enabled 紀錄無從區分；若懷疑曾
  使用此類 baseline，請在 uninstall 前手動核對其 `was_*` 值是否與安裝前的
  unit 相符。
  EC uninstall 成功時**不會**留下任何 scope 的 EC service 紀錄，也不會留下 EC
  `actions[]` marker：只要 user-scope battery 紀錄尚存，success 即不可達。
  舊版只有服務紀錄、缺少啟用證據時仍會執行重置命令，因為
  daemon 可能已改變充電狀態，且已 inactive 的 service 不能假設其 `ExecStop` 已執行。
  EC uninstall 仍 pending（保留任一 uninstall stage marker）時，安裝或啟用 EC 工具
  會被拒——請先完成 uninstall，因為在 uninstall 進行中重新部署，會在過期的 stage
  marker 下復活 daemon／檔案；安裝期的 `battery-full`／`battery-full-pending` 授權
  本身**不會**觸發此 gate，故 crashed-install 的重試仍可進行。
  Uninstall 分階段執行——quiesce（disable）→執行重置命令→artifact rollback（battery
  service 遞延）→daemon-reload→在 rollback 後的 unit 上還原原 enabled／active
  狀態——部分失敗時保留 stage markers，重試只執行尚未完成的階段，包括 binary／unit
  已經消耗之後（若仍有重置完成紀錄，就跳過該命令，原 active service 僅在 rollback 與 reload
  完成後於還原的 unit 上重啟）。重試時也會驗證**即時** quiescence（`systemctl
  is-active`），因為保留下來的 stage marker 只證明 daemon 在寫入當下已被 quiesce，
  不證明它現在仍是：在 files-done 階段若 daemon 已重新 active，會以停用 service 的
  指引拒絕（markers／紀錄保留——受信任的 binary／unit 已 rollback，本次執行既無法
  重新 disable 也無法重新 reset）。Stage 7 會以 `systemctl is-enabled` 和
  `systemctl is-active` 核對安裝前的兩個狀態，兩者相符才會移除服務紀錄。
  即使命令成功，若查詢結果不符或不明，仍會保留原始目標供重試。
  若確認 unit 不存在，只有原始目標為停用且未執行、並且查詢明確回報
  `inactive` 時才算還原完成。
  Stage 8 最後才移除 `uninstall-service-restored`。服務紀錄移除後若清理失敗，
  重試時須有原始 unit 的證據、沒有殘留的重置授權，且確認 EC 執行檔紀錄
  已移除，才能讓已還原的服務繼續執行。原始 unit 可能與專案版本內容相同，
  因此還原檔案時會一併記錄裝置編號、inode、狀態變更時間、SHA-256 摘要及兩個服務目標。
  清理完成前，還原完成標記會保留這些證據。即使換成內容相同的另一份檔案，驗證也會失敗。
  若原本是符號連結，連結和它指向的一般檔案都必須符合紀錄。
  啟用充電限制時，安裝程式會拒絕覆寫指向 `/dev/null` 的遮罩。
  若現有服務的啟用狀態無法以 `enabled` 或 `disabled` 還原，例如 `static`
  或 `alias`，也會拒絕覆寫。確認服務不存在時可全新安裝。
  若只有發行版提供的 unit，且 `/etc/systemd/system` 下沒有本機覆寫檔，
  即使服務已停用，安裝程式也會在部署前拒絕啟用充電限制。
  從舊備份還原遮罩時，原始目標必須是停用且未執行，並須確認 systemd
  回報 `masked` 和 `inactive`，才會清除紀錄。
  舊紀錄若依賴檔案內容不同來判斷，兩者都必須是可讀的一般檔案，且
  `cmp` 必須回傳 1。比對出錯時不能推定內容不同。
  缺少該證據時，**沒有 service 紀錄**的 retry（`svc_owned=0`——有
  reset 授權或保留的 quiesce／reset stage marker，但沒有紀錄擁有該 daemon）會要求 daemon
  在任何 reset 之前先經驗證為 inactive：daemon active 或 probe 不明時皆以 rc 1 拒絕，
  所有 marker／紀錄保留並給出手動停止的復原指引（`sudo systemctl stop
  c640-battery-limit.service`，然後 retry），因為本 uninstall 無法 disable 它不擁有的
  daemon。Stage 2 在這類 unowned 路徑上，會在寫入 `uninstall-quiesced` marker 之前立即
  重新 probe `is-active`——因此 trust compute 期間重新啟動的 daemon 會在此被拒，絕不會
  被 staged 為已 quiesced。全新的 tools-only uninstall（無 service 紀錄、無 reset 授權、
  無保留 marker）同樣受 Stage 2 quiesce probe 約束：同名 daemon 若 active 或 unknown，
  會在寫入任何 marker 之前被拒（手動停止後再 retry）；daemon 已停止的外部同名 service
  會讓 tools uninstall 繼續，但 **不會**被 uninstaller 重啟（沒有 service 紀錄擁有它——
  如需恢復請手動重啟），其 enabled 狀態亦不更動。在 files 階段之前，daemon 若重新 active，僅在
  完整的 trust preflight 通過**之後**才會重新 disable 並重新 reset，若檢查失敗，
  保留下來的 reset 證據會完整保留（請手動停止 service，之後重試會依重置完成紀錄
  跳過該命令）。probe 結果不明時同樣拒絕，所有證據保留。只要後續階段仍會執行已安裝 binary 或其 unit 的
  `ExecStop`，信任即在 pre-disable 之前證明：已安裝 `c640-ec-control` 必須有其 ec
  紀錄且與 uninstall 所用 checkout 位元組一致（binary 與 runtime libs 都比對），且已安裝的
  binary 與釘住的 runtime libraries 必須是**普通非 symlink 檔案**——指向位元組相同副本的
  symlink 會讓執行中的 binary 從釘住 lib 目錄之外解析 sibling libraries，繞過位元組比對；
  此項或任何其他 trust 檢查被拒都會保留全部狀態供 retry。已
  安裝的副本僅能從釘住的 `/usr/local/lib/c640-ec` 解析 runtime libs（絕不使用
  `/usr/local/lib` 的同名檔案）；service 為本專案所有時，另以 `systemctl show` 驗證
  effective unit（`FragmentPath`、`DropInPaths`、`ExecStart`、`ExecStop`），且保留
  磁碟上 unit 的 byte-compare。Drop-in override 會拒絕並給出復原指引（移除 drop-ins、
  還原／重新部署相符的 artifact 後再重試）。記錄重置結果前任何重置或信任失敗都會保留
  binary 與紀錄供重試；要完成 uninstall 仍須部署相符的 binary，讓 retry 時的檢查能
  通過——尚無任何 stage marker 保留時可經該 checkout 的 EC 安裝步驟重新部署；
  EC uninstall 已 pending 時則須手動還原相符的 binary／unit 檔案（上方安裝的
  pending gate 會拒絕 `install-ec.sh`，直到該 uninstall 完成）。從相符的 checkout 手動執行
  `scripts/c640-ec-control.sh battery-full` 只會重置充電狀態；它本身不會部署 binary，
  因此在完成部署前，retry 仍會被同一個信任 gate 擋下。未經證明的重置絕不回報為已完成。
  此保留涵蓋重置指令的兩種失敗碼：`battery-full` rc 1（failed）與 rc 2
  （unsupported／unavailable——無 sysfs `charge_behaviour` 且無 `ectool`）
  皆會保留 binary、stage marker 與紀錄供重試，兩者皆不回報為已完成。
  Sensor-unknown rc 2 是另一條路徑，不是 `battery-full` 的情況：AC online
  讀數未知，或 AC 存在時 capacity 讀數未知，會使 `battery-limit`／
  `battery-eval`（經 `eval_battery_limit`）拒絕寫入並回 rc 2——
  `battery-full` 根本不讀取 AC 與 capacity，故不存在 sensor-unknown rc 2。
  重置回傳非 0 時，uninstall 會在 `battery-full failed (rc=...)` 錯誤旁，
  將重置指令 stderr 的前 300 bytes 以一條有界、flattened 的日誌記錄
  （`c640-ec-control battery-full output: ...`，所有非印刷字元——NUL／CR／LF／TAB／
  ESC 與其他控制字元——及每個 backslash 皆 flatten 為 `_`；取自其完整擷取的 stderr，而非抽取
  `RESULT:` 行）；該擷取 prefix 僅在**前置輸出於 300-byte 界限內放得下時**，才會帶有
  位於同一 stderr 其前 INFO 行之後的 `RESULT:` detail 行。Stage 2 的 pre-disable 失敗亦同，
  會以相同有界方式記錄在 `Failed to disable c640-battery-limit.service (rc=...)`
  錯誤旁（`c640-battery-limit.service disable error output: ...`，先取前 300 bytes 再以相同
  方式 flatten；若暫存擷取檔無法建立，則記錄一般的 output-unavailable 行）。成功重置的措辭同樣重要：sysfs
  `charge_behaviour` 適用時，充電狀態只有在 `ectool` 呼叫之後的最終
  唯讀 read-back（final read-back）才算已驗證（sysfs 絕不在 `ectool`
  之後重寫，故 `ectool`／韌體的 clobber 會在此被抓到）。僅有 `ectool`
  的 rc 0 代表 **EC 已接受命令，硬體狀態未驗證**。此結果允許繼續解除安裝。
  `uninstall-reset-done` 會記錄結果，重試時可跳過命令，並保留原本的驗證程度。
  未記錄結果的舊 marker 無法證明曾經讀回驗證。
  安裝端方面，EC tools 的 udev 設定亦有資格措辭、而非默默宣稱成功，
  結果取決於是否嘗試變更成員資格：若 `groupadd plugdev` 失敗、該 group 仍缺席，且所解析的
  使用者存在（非 root）而需嘗試將其加入 `plugdev`，該成員資格設定會失敗，安裝隨即回 rc 1——
  不會抵達任何成功 banner（qualified 或一般成功訊息皆然）。僅當不嘗試成員資格變更時——解析出的
  使用者不存在（發出警告並跳過），或沒有非 root 的解析使用者——`groupadd` 失敗／group 缺席才會
  讓 tools 已部署的安裝仍回 rc 0，並以 qualification banner（`udev rules may apply on next
  boot`）取代一般成功訊息。另行而言，`udevadm control --reload-rules`／`udevadm trigger`
  失敗，以及 `chmod 0660 /dev/cros_ec` 失敗，同樣使 rc 維持 0 並以該 qualification banner
  結尾。dry run 結尾只留 dry-qualified 的「Would install c640-ec-control (dry run; nothing was
  installed)」行，不印成功 banner 或執行提示。
* **通用 backup-restore 入口絕不直接 rollback EC 或鍵盤。**
  `scripts/backup-restore.sh --rollback ec`——以及預設／`all` rollback——會**先**把 EC
  路由到分階段 EC uninstall 子行程，**接著**把鍵盤路由到分階段鍵盤 uninstall；任一
  失敗時該入口以非成功結束，**且不會執行任何 generic rollback**，其他元件保持不變，
  也不會宣稱 `all` 已還原／`finished!`（缺少 `ec/install-ec.sh` 或
  `keyboard/install-keyboard.sh` 時同樣 fail closed）。只有兩個分階段 uninstall 皆成功後
  generic rollback 才會執行，且其 `all` pass **排除 `ec,keyboard`**（相關紀錄原文保留）；
  明確指定 `--rollback ec` 或 `--rollback keyboard` 時，成功後直接結束，不執行 generic
  rollback。該入口只接受 `--rollback [COMP] [--dry-run|-n]`，COMP 僅限 `audio`、`ec`、
  `fingerprint`、`keyboard`、`power`、`all`（預設 `all`）；未知元件或多餘／未知引數會在
  任何分階段或 generic rollback 之前被拒絕，`--dry-run`（等同 `DRY_RUN=1`）只預覽、不作任何變更。
  直接呼叫 `rollback_component keyboard`／`all` 時，若遞延還原證據仍 pending
  亦會拒絕——請改走鍵盤 uninstall 完成。
* **鍵盤背光清理 scope 精確、需歸屬證據且受 quiescence 把關。** user／global
  （`--user stop` 後再 `--global disable`）與 system（`disable --now`）的
  `c640-kbd-backlight-sync.service` quiesce 各自需要其自身 scope 的
  manifest service 紀錄；任何 scope 的外部同名 unit 都不會被碰觸。卸載分階段進行：pending 的清理會先
  綁定到擷取它的使用者 uid——由不同使用者重試、或 sidecar 為 invalid／legacy 時，
  會在**任何 disable 之前**拒絕且零副作用（證據保留）；只有「有 marker 但無 sidecar」
  的情況會以警告方式綁定到目前使用者。延遲的原始 service 還原在整個卸載過程中攜帶
  **自身的綁定身分**（來源優先序：service 紀錄所記錄的 owner
  `owner_uid`／`owner_user`（安裝擷取時寫入）、pending-restore sidecar、
  cleanup sidecar uid）。完整的 daemon／service 檔案紀錄**不是**歸屬證據，
  絕不會把紀錄綁定到目前使用者。所有存在的來源必須一致，且目前使用者必須
  符合綁定 owner；任何不一致、owner 損壞／僅部分存在、restore sidecar
  無效，或**完全沒有證據**（含檔案紀錄仍完整的 legacy 紀錄）都會以
  ambiguous 拒絕且零 service 異動——還原絕不會改綁到執行重試的人。背光
  生命週期為單一使用者：安裝、重新安裝與卸載皆須以紀錄 owner 身分執行，
  跨 owner 的（重新）安裝會在任何部署前被拒（見下方安裝規則）。舊版復原
  （無環境變數覆寫）：先確認安裝鍵盤背光 service 的原始使用者，再將
  user scope 的 `c640-kbd-backlight-sync.service` manifest 紀錄標註
  `"owner_uid":<int>,"owner_user":"<name>"`（root 建立的紀錄標註
  `0`／`"root"`）並以該使用者重跑，或（僅在確實不欠還原時）移除過期的
  `kbd-backlight-service-restore` marker 與
  `kbd-backlight-restore-pending` sidecar 後重跑。接著先對有紀錄的
  scope 執行 quiesce（user scope：有 bus 時 `--user stop` 再加
  `--global disable`，並驗證 inactive；system scope：`disable --now`
  並驗證 inactive——gate-1 未通過時，不會持久化新的 marker、不會消耗
  或 rollback 任何紀錄，既有的 marker 亦保留）。user scope 的 quiesce
  刻意使用 `--user stop`，絕不用 per-user disable：安裝器只變更過
  **全域**啟用（`--global enable`），先前已存在的 per-user 本機啟用
  從未被擷取，解除安裝亦不會更動它。向前相容性復原註記：已被修復前
  版本解除安裝的安裝確實遺失了該 per-user 本機啟用（舊版 gate-1 會
  per-user disable）；請手動以
  `systemctl --user enable c640-kbd-backlight-sync.service` 還原。
  接著再持久化
  `kbd-backlight-cleanup` marker 與綁定該 uid 的 daemon 所存亮度
  （manifest 旁的 `saved=<token> uid=<uid>`，first-wins），因此背光檔案紀錄已被部分
  rollback 消耗、但無關紀錄失敗時，清理不會被 strand：重試仍會憑 marker 執行。檔案
  rollback 之後，hwdb/udev 刷新仍以 best-effort 執行且**絕不 gate 清理**
  ——即使檔案 rollback（或該刷新）失敗，亮度/state 清理仍會執行；而下方延遲的 service
  還原**會**受 rollback／group 結果的 gate。systemd **daemon-reload 不同**：對每個
  service 紀錄仍在的 scope，gate-2 與任何原始 service 還原之前都必須有已驗證的 reload
  成功（system scope 使用 `sudo env LC_ALL=C systemctl daemon-reload`；user scope 使用
  `sudo -u <綁定使用者> … systemctl --user daemon-reload`；無綁定使用者 manager 的 user
  scope 僅在原始 service 為 active 時視為 reload 失敗）。任一必要 reload 失敗都會跳過
  gate-2、亮度清理、service 還原**與**證據消耗，一切保留待重試——還原後的 unit 定義必須
  可證明已載入，才可啟動／停止或消耗其紀錄。只要有延遲還原欠繳（存在 user／system 背光
  service 紀錄），即在同一 rollback 前時點另外 mint `kbd-backlight-service-restore`
  marker 與 `scopes=<system|user|user,system> uid=<none|uint> user=<none|name>` sidecar
  （first-wins，位於 manifest 旁；即使不欠亮度清理也 mint），順序為 cleanup sidecar →
  cleanup marker → restore sidecar → restore marker。gate-2 接著對每個已 quiesce 的 scope
  再次驗證 quiescence（一次 stop 嘗試再驗證；只有精確的 `active` probe 會觸發 stop，
  過渡中／`failed`／未知的 is-active 輸出皆 fail closed）才進行亮度/state 清理；scope 仍
  active 或 probe 不明時，清理跳過，兩個 marker 與 sidecar 保留供重試。亮度僅能從
  sidecar token 還原（絕不用 half-max heuristic），並在寫入後讀回 sysfs 節點驗證；
  無有效存檔值時亮度維持不變並提示手動設定方式。亮度還原與 state 清理都驗證成功後，會在
  **原始 service 重啟之前**以 `kbd-backlight-cleanup-done` marker 持久記錄完成（此記錄失敗時
  一切保留、原始 service 從未啟動，重試仍可安全重放清理）；看到此 marker 的重試會完全跳過
  quiesce 與亮度/state 清理，只驗證／完成尚未完成的原始 service 還原並排空保留證據——絕不會
  對已由還原後的原始 service 擁有的狀態重放亮度/state 清理。背光 service 紀錄會以 scope-qualified
  方式遞延於 rollback 之外，原始 service 的 enabled/active 狀態隨後還原
  （user scope 還原的啟用狀態是安裝時擷取的**全域**啟用——`--global
  enable`／`--global disable`——active 狀態則以 per-user 的 `--user
  start`／`--user stop` 還原；per-user 本機啟用不會被更動）——僅在檔案 rollback
  與 group 移除成功、必要 reload 成功、且清理（如有）已驗證之後——之後才消耗延遲的 service
  紀錄。**所有 pending 證據最後才消耗**，順序為 cleanup action → cleanup sidecar →
  cleanup-done action → restore sidecar → restore action，每步驗證消失，第一次失敗即停並
  保留其餘（cleanup-done marker 僅在 cleanup action 與 sidecar 都消失後才移除）；任何寫入／
  讀回、刪除或消耗失敗都會回報為未完成（絕不宣稱「已還原」）並保留供重試，mint 之後的任何
  中斷都可冪等地重試（已消耗的 scope 跳過；僅剩 marker 的尾段由最後消耗階段排空）。清理
  **或還原**尚未完成（cleanup、cleanup-done 或 restore marker、任一 sidecar，含損壞的
  marker probe）時安裝會被拒絕——請先完成卸載。
  以既有 user-scope 背光 service 紀錄所記錄 owner 以外的身分安裝（或重新安裝）亦會在
  部署前被拒；legacy 無 owner 紀錄須先標註（見上）才可安裝，`DRY_RUN` 亦會預覽兩者拒絕。
* **並行的安裝/解除安裝不會遺失追蹤紀錄，也不會留下未追蹤的部署。** 每個元件安裝器
  透過 `lib/backup.sh` 的 `run_manifest_operation()`，在**整個元件操作交易**——備份/紀錄 →
  部署檔案與服務 → 完成或回滾——只取得一把操作級鎖。巢狀 helper（備份 gate、群組 helper、
  keyd-link 正規化與 `rollback_component()`）透過 `MANIFEST_LOCK_DEPTH` 重入同一把鎖，因此
  並行的 uninstall 不會在目標檔仍缺席時消耗剛寫入的 `was_existing=false` 紀錄——那會讓已
  部署的檔案留在磁碟上卻沒有 manifest 紀錄，日後也無法移除。鎖在 fail-closed 驗證 gate
  之前取得，並持續持有到最終原子取代完成；每一次 manifest read-modify-write 都在鎖內
  重新讀取文件，因此某程序 first-wins 的備份/服務/群組紀錄不會被另一程序覆寫。每個
  writer 使用 manifest 目錄中唯一的 `.install-manifest.*.tmp` 暫存檔（fsync + `chmod 0644`
  與 `os.replace`），避免平行 writer 互相覆寫暫存檔。`DRY_RUN` 不取鎖，也不建立鎖檔。
* **鎖檔為 root-only，並能防範惡意路徑。** `$MANIFEST_DIR/.install-manifest.lock` 是
  root 擁有的 `0600` 普通檔（舊版 `0644` 鎖會在首次使用時升級），因此非特權的 peer 帳號
  連開啟都做不到，更無法握住 exclusive `flock` 在整個等待期間阻塞所有安裝器——非 root
  shell 仍能執行安裝器，因為取得鎖的工作交給了透過 passwordless `sudo` 啟動的短暫 root
  helper。該 helper 以 `coproc sudo bash -c` 啟動：它持有 fd 9、執行有界的 `flock -x -w`
  等待（`CROS_ENABLEMENT_MANIFEST_LOCK_TIMEOUT`，預設 10 秒）、印出 `READY`，然後阻塞讀取
  stdin。關閉父行程的 write fd 會讓 helper 看到 EOF、結束並讓核心釋放 flock，因此崩潰或
  `kill -9` 不會留下 stale lock（刻意不安裝 EXIT/INT/TERM trap）。symlink 與非普通檔的鎖
  會被拒絕。`CROS_ENABLEMENT_MANIFEST_DIR` 必須是**絕對路徑**（否則記錄
  `must be an absolute path`），且**任何字面 symlink component 一律拒絕**——即使是
  root 擁有、其他方面安全的 symlink 也一樣，會記錄 `contains a symlink` 與
  `untrusted symlink`。這是刻意採取的 fail-closed 取捨：symlink 可能把真正的目標隱藏在
  使用者可寫的樹中，其擁有者能重新命名鎖。gate 會以 `realpath -e` 正規化最深的存在前綴
  並補回缺少的層（仍支援首次建立），再對**真實**路徑執行 root 控管檢查——非 root 控管的
  canonical 祖先會記錄 `untrusted realpath ancestor`。直接父目錄**必須由 root 擁有**
  ——呼叫者擁有的父目錄可在鎖仍生效時將 lock inode 重新命名，因此目前 EUID/UID 擁有
  不再合格，擁有者錯誤會記錄 `must be root-owned`——且不可群組/其他可寫
  （`mode & 022 == 0`，因此 `/var/lib/cros-enablement` 請維持 `0755`）。每一層祖先目錄
  也都會檢查：非 root 擁有，或群組/其他可寫但**沒有 sticky bit** 的層會 fail closed
  並記錄 `not root-controlled`（root 擁有且具 sticky 的世界可寫層，例如 `/tmp` `1777`，
  可通過）。因此自訂於使用者可寫目錄下的 lock parent 會被拒絕。root helper 並在
  **實際持有 fd 9 的行程內**比對 `/proc/$$/fd/9` 的 `(dev,ino)` 與鎖路徑，檢查 fd
  owner 為 `0`、mode 為 `600`、型別為普通檔，因此 init 期間或等待 `flock` 期間的 inode
  替換都會 fail closed。同一行程並重新導出 `realpath -e "$dir"`，要求它等於傳入的目錄，
  否則印出 `FAILED:canonical`；每一層真實祖先都必須 uid `0`，且不為群組/其他可寫，
  或為 root 擁有且具 sticky bit，否則印出 `FAILED:ancestor`。同一 holder 並以 **fd 8**
  釘住直接父目錄，重新檢查 uid `0`、`mode & 022 == 0`、目錄型別，以及路徑的 `(dev,ino)`
  是否一致；任一不符即印出 `FAILED:parentdir` 並在取鎖前中止，防止重新命名讓第二個
  程序對新 inode 取第二把鎖。缺少 `flock`、逾時或上述任何檢查失敗都會保持 manifest
  位元組不變並回 rc 1。
* **長時間操作可能需要調高鎖等待上限。** `fingerprint/install-fingerprint.sh --source`
  會在 `git clone`/建置/編譯期間持續持有操作鎖，因此平行的安裝/解除安裝可能撞上預設
  10 秒等待而 fail closed。在該時段啟動平行操作前，請調高
  `CROS_ENABLEMENT_MANIFEST_LOCK_TIMEOUT`（例如設為 `300`）。

---

## 🛠️ 單一模組獨立解除安裝

* **僅移除音訊 UCM 配置**：

  ```bash
  ./audio/install-audio.sh --uninstall
  ```

* **僅移除指紋 udev 規則、PAM 設定與 system-sleep hook**：

  ```bash
  ./fingerprint/install-fingerprint.sh --uninstall
  ```

  *（會透過 manifest rollback 還原備份的 `libfprint` 函式庫、`60-cros-fp.rules`
  與 sudo/`common-*` PAM 位元組——uninstall 絕不對 `/etc/pam.d/sudo` 執行 sed，
  安裝前已存在的 `pam_fprintd` 行會被保留。rollback 確認完成後，也會以
  `debconf-set-selections` + `pam-auth-update --package` 還原快照的 debconf profile
  selection 與 `/var/lib/pam` 檔案。並移除 `fprintd-sleep.sh` system-sleep hook，
  依安裝時紀錄處理 `/var/lib/fprint/crfpmoc.key`（完成安裝的 created 種子刪除、既有種子
  從備份還原、legacy／未追蹤及未完成安裝 intent 種子保留；如需清除請手動移除並重新註冊）、
  移除安裝器新增的 plugdev 成員資格（歸屬由所有
  元件共同判定，含逐次安裝的 `added_by_project` 證據），並還原服務狀態。僅本專案
  所有的 `libfprint-crfpmoc` package 才會被移除（見上文 package 段落）。）*

* **僅移除鍵盤頂排映射與背光同步**（上述 5 項）：

  ```bash
  ./keyboard/install-keyboard.sh --uninstall
  ```

  > 此操作會移除全部 5 項鍵盤相關檔案，僅在各自 scope 的 manifest service
  > 紀錄存在時才全域停用背光 user service 與 system unit（外部同名 unit 不碰觸），
  > 且僅在有 daemon＋service 檔案＋user-service 歸屬證據時，才在有效時以讀回驗證的
  > 方式還原至 daemon 所存亮度（無效時維持亮度不變並提示手動設定）、清除
  > `/run/c640-kbd-backlight/state` 與
  > `/run/user/$UID/c640-kbd-backlight.state`；gate-1 quiesce 之後、rollback
  > 之前持久化的 uid-bound 清理 marker／sidecar 會讓這些清理在 rollback 失敗時仍可
  > 重試——不同使用者重試時會在任何 quiesce 前被拒絕，gate-2 會在清理前再次驗證
  > quiescence，清理 pending 時安裝亦會被拒（見上方鍵盤項目）。
  > 並移除安裝器新增的 `plugdev`
  > 成員（歸屬由所有元件共同判定、保留原本已存在的成員；`gpasswd -d`
  > 失敗會回 rc 1）。
  >
  > 若當初使用 `--with-keyd` 安裝，也會移除 `/etc/keyd/cros.conf` 與
  > 舊版指向 `cros.conf` 的 `/etc/keyd/default.conf` symlink（有安裝前備份時會
  > 還原），並停用 `keyd` 服務。
  >
  > **升級窗：**root commitment marker 為 `<token> <dev:ino> <value>`（三欄；legacy
  > 兩欄 marker 直接 fail closed），resume flag 為
  > `<token> <epoch> <action> <committed_value>`（四欄；legacy 三欄 flag 仍被 daemon
  > 接受，第四欄存在時為權威）。hook 與 daemon **必須同包升級**：新 hook 配舊 daemon
  > 可能發布舊 parser 讀不了的 flag。`python3` 在 `pre`／`post` 的發布與單一 fd
  > byte-exact 驗證兩階段都是執行期依賴。
  >
  > **真機觀察（唯讀，2026-11-26）：**本機是 HP c640 類裝置（DMI `Google`／`Dratini`／
  > `HP` board、coreboot `MrChromebox-2606.1`、hostname `ubuntu-c640`、kernel
  > `7.0.0-44`；LED 節點存在、`max=100`／目前 `30`），但
  > `/usr/local/bin/c640-kbd-backlight-sync` 仍對應 `a03e4a0`（早於第十九次 re-review 四項 fix（唯讀稽核時點的觀察））。
  > 當時螢幕黑掉時背光仍亮是當時 daemon 的已知限制，非本輪 regression；涵蓋該觀察的
  > idle-dim following 現已實作（issue #69 階段 1–3），自階段 5b 起預設啟用
  > （以 drop-in `Environment=C640_KBD_ENABLE_IDLE_DIM=0` 停用）；已於 2026-12-12
  > 在本機以 opt-in 驗證（階段 5a，見 [verification.md](verification.md)）。
  > 當時現行 HEAD 的真實 S3／lock-unlock 仍 pending。

* **僅移除電源管理調校**（logind 設定、休眠輔助、TLP 設定、thermald 服務啟用）：

  ```bash
  ./power/install-power.sh --uninstall
  ```

  > [!WARNING]
  > 移除電源模組後請**重新開機**（或登出再登入）——**不要**執行
  > `systemctl restart systemd-logind`。在有登入 session 的桌面環境中重啟
  > `systemd-logind` 會登出所有人（session leader 在 deserialization 時遺失），
  > 外觀上與系統當機完全相同（HP Pro c640 實測，2026-08-18）。

* **僅移除 EC 工具與服務**（含 90% 電池保護 `c640-battery-limit.service` 與 `c640-ec-sleep.sh`）：

  ```bash
  ./ec/install-ec.sh --uninstall
  ```

---

## 🔋 附註：90% 電池保護服務

`./ec/install-ec.sh --enable-battery-limit` 會安裝並啟動 `c640-battery-limit.service`，
將電池充電上限維持在 90% 以延長壽命。執行 `./ec/install-ec.sh --uninstall` 或
`./setup.sh --uninstall` 時會一併移除。
若 checkout 的 battery-limit unit 或 sleep-hook 來源缺失或不可讀，enable 步驟會在該步驟內的
任何寫入之前以 rc 1 拒絕（不進行 legacy-scope migration、unit／sleep-hook 部署、service 紀錄或
reset-intent 寫入、daemon-reload 或 enable）——請還原 checkout 來源後再 retry。
合併的 `./ec/install-ec.sh --enable-battery-limit` 呼叫會先執行 EC tools 安裝，故在此之前已寫入的
binary、runtime libraries 與 udev rule 會保留，enable 步驟的此檢查隨後才拒絕。

> [!NOTE]
> **解除安裝後之狀態還原**：標準安裝從未改變充電或風扇狀態，因此其 uninstall
> **不會**恢復為標準 100% 完整充電（`battery-full`）或自動風扇溫控（`fan-auto`）。
> 只有已記錄的啟用嘗試（或舊版的服務紀錄）才會在 uninstall 時
> 經已驗證的專案 binary 於分階段 uninstall 中重置充電（見 Rollback 安全保證的 EC
> 項目）；legacy svc_owned-only 選用也會執行相同的重置命令，不再依賴 `ExecStop`。
> `plugdev`
> 群組本身不會被移除（其他元件或系統套件可能仍依賴它），只會移除安裝器
> 新增的成員資格。`/dev/cros_ec` 會維持 `0660` 權限直到裝置重新插拔或重開機。

## 📦 發行版原生套件還原

若您曾編譯並安裝過 `crfpmoc` 的 `libfprint`，可透過系統套件管理員重新安裝發行版
原生版本：

* **Ubuntu / Debian**:

  ```bash
  sudo apt install --reinstall -y libfprint-2-2
  ```

* **Fedora**:

  ```bash
  sudo dnf reinstall -y libfprint
  ```

* **Arch Linux**:

  ```bash
  sudo pacman -S --overwrite='*' libfprint
  ```

* **openSUSE**:

  ```bash
  sudo zypper install --force libfprint-2-2
  ```
