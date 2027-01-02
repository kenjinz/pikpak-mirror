# PikPak Sync: where the project stands and what's next

Last updated 2026-12-02. Read this first when you pick the project up again.

## Sync Activity

The desktop panel shows the current folder's phase and measured progress for its active files. The comparison
phase has no reliable total. Synced, Failed, and All show recent transfers, confirmed removals, and folder
encryption changes. The type selector filters the latest view, and Repair on Home links to the affected
folder when available. An empty sync leaves the most recent file activity visible.

The engine keeps ten runs of local snapshots and file events under `StateDir\activity`. Each run keeps
up to 2,000 successful file events and 1,000 observed error events. A separate snapshot holds up to
1,000 unresolved failures. A matching successful copy clears its unresolved failure. The panel reports
history truncation and additional errors it could not track. Encrypted folders' readable filenames in
the panel come from this local history. The latest view also includes recent conversion jobs, with up to
20 shown from separate local snapshots under `activity\convert`. These show the job's actual phase,
whether the folder settings switched, and the known status of old-copy cleanup.

Explicit PikPak folder removal shows an indeterminate folder-level job and its confirmed outcome.
The latest such job appears with the file history and remains visible after an empty sync.

## First sync after Add or Start

Saving **Add folder** or **Start sync** requests an immediate first merge for the eligible regions the action adds
or starts. A region is a folder and the descendants covered by its sync session. The launch uses the saved region
keys and checks eligibility again under the sync lock. Home reports this run as **First sync**.

**Sync this folder** uses the selected path's active region for an ordinary comparison and may bring in another
region when a move needs both sides. The change watcher queues local inventory changes for ordinary comparisons.
First sync leaves that queue, its inventory baselines, and any outstanding full check for the ordinary sync paths.
**Sync now** and the scheduled task still check the full mirror.

- **Add folder** targets the new folder and any eligible independent regions created by that Add. **Keep both**
  targets the newly added folder. Adding under an active parent of the same kind gives the child its own region.
  The former owner rebuilds its comparison history with the child excluded on the next full run. Previously
  independent descendants stay independent and are omitted from the immediate launch. Formerly inherited
  descendants are included in the new folder's subtree.
- **Start sync** clears the selected folder's stop. A same-kind child started under an active parent gets its own
  region while the parent's existing exclusion stays in place. Start also includes any owned or other-kind regions
  that become eligible when the selected stop is lifted. Descendants with their own stop stay excluded.
  **Start sync for all subfolders** also clears descendant stops. A same-kind descendant started under a parent being
  started in the same action normally inherits that parent's session. Existing independent regions stay separate.
- A stopped ancestor blocks Add or Start underneath it. A pause covers the subtree and a saved Add or Start under
  that pause waits for Resume, with the first merge still guarded. Each session excludes nested independent,
  stopped, and paused subtrees on both sides. A plain region excludes an encrypted child under both its PC name and
  its encrypted remote name.
- Preview and cancellation launch nothing. Missing or stale targets, pauses, a busy sync, budget limits, or more
  than 100 distinct target keys can leave saved work for a later run. The first run lists and syncs only its eligible
  targets. If it cannot resolve a folder ID or move safely within the scope, it defers that region to the next
  eligible full run. The immediate path never starts a full run on its own.
- Affected regions keep their pending merge and collision guard until a successful sync, including after an
  interruption. The guard also runs when **Sync now** or the schedule picks up the pending merge. It renames the
  PikPak version of a conflicting file when the merge would overwrite it, so both versions can be kept. Ambiguous
  comparisons, failed or unverified renames, and excessive conflicts defer the merge for attention.

An older build ignores `OwnRegion` and `GuardedResync`. After a downgrade, a same-kind owned child can rejoin the
parent's filter and leave its own comparison history unused. The parent rebuilds its listings in an unguarded merge
where the PC version can overwrite a same-name PikPak version. The newer build carries ownership in folder-list
backups.

The small owner checks for this worktree are recorded in [Open requirements](OPEN-REQUIREMENTS.md#targeted-first-sync-owner-checks).

## The folder tree (branch `mirror-tree`, not merged yet)

Design: [the spec](superpowers/specs/2026-11-22-mirror-tree-design.md); decisions in the part 1-3 carry-over notes
under `superpowers/notes/`. The live account was reorganised on 2026-11-25.

- **One tree.** Every folder's place is its PC path under `PC-Mirror`, drive letter first (`Get-PlainPlace`,
  `scripts/lib/Tree.ps1`). A synced folder's `Remote` must equal that place; the validator refuses anything else
  once the config has `Layout = 'tree'`. Without that line the sync is gated (`layout-migration-needed`) and Home
  shows **Reorganise...** (the one-time migration, `scripts/lib/Migration.ps1`).
- **Nesting** of both kinds is allowed in the config; each region syncs on its own and the outer one excludes the
  inner one on both sides. Since 4b the app's add boxes take a folder anywhere (see Part 4b below).
- **ID files:** every synced directory has a hidden `.pikpak-id` (`{"id","kind","set"}`); the PC keeps
  `<StateDir>\id-index.json`. Before the syncs, reconcile (`scripts/lib/Reconcile.ps1`) moves folders that moved
  on the PC inside PikPak. The top markers `.pikpak-sync.json` / `.pikpak-encrypted.json` stay.
- **PC-Private stays** as the key's home: it holds only the encrypted folder-list backup
  (`private:.pikpak-sync-encrypted.json`). The `private` remote is still crypt over `pikpak:PC-Private` and is used
  for that backup, the key checks and as the base of the per-folder overrides.
- **Pausing** a folder pauses everything below it.
- **Long paths:** a synced folder whose PC path is longer than about 108 characters fails every run (rclone's
  listing file name passes 255 characters). Loud, no data loss.
- **Part 4a (done on branch `part4`):** Settings > Encryption > **Show**, download, delete and **Reconnect** find
  encrypted folders at their tree places (`Find-RemoteEncryptedFolders`), including those in
  `PC-Mirror/_unconnected`; setup without a backup lists the encrypted folders at tree places (not those in
  `_unconnected`: Reconnect brings them back) and then any still directly in `PC-Private`; `Convert.ps1` names the
  tree place of an encrypted copy; **Get back a deleted file** says encrypted files deleted on the PC are in
  PikPak's trash. No decrypted folder name is written to a log.
- **Accepted limits (4a):** an account whose `PC-Private` has lost the encrypted backup file is not asked for the
  key in setup (discover counts `PC-Private` entries); plain folders set up inside an encrypted folder are not part
  of a downloaded copy (crypt skips readable names); `Get-GuiFreePrivateName` still lists `PC-Private` (harmless:
  names are labels; 4d). The setup layout check (below) cannot see an old-layout synced folder without a readable
  `.pikpak-sync.json`; and on an account that was never reorganised, any directory left in `PC-Private` counts as
  old encrypted folders (the safe direction: a warning, and **Set up anyway** still works).
- **Part 4b (done on branch `part4`, not merged):** a folder can be added anywhere in the tree (inside or around a
  set-up folder); **Stop sync**, **Start sync**, **Start sync for all subfolders** and **Remove from list** replace
  the old "Stop syncing" (`folders.remove` and `private.remove` and the `private.add` bridge route are retired;
  `folders.stop` / `folders.start` / `folders.forget` take `name` + `private`). A stopped folder keeps its row on Home
  (`Stopped` pill; `StoppedBy`, `StoppedInside`, `TopLevel` per row) and is excluded from its region on both sides;
  Start marks `ResyncPending` first, so the first sync is a merge. The add box lists the set-up folders inside the
  chosen one (`Find-SetUpFolders`, `Get-AddTreePlan`; a folder of the other kind is recorded with its kind, a copied ID
  refuses the add) and warns about long listing names. Settings > Encryption > Show lists a stopped encrypted folder
  (download, delete, no Reconnect). `restoreArg` is a pure function with a Node test (`node --test` from the repo
  root, Node 22.7 or newer). Decisions D1-D13, rulings, accepted limits and "Carry to 4c/4d":
  [the 4b carry-over note](superpowers/notes/2026-11-25-mirror-tree-part4b-carryover.md) (it also holds 4a's rulings and
  deferred minors).
- Home's **Add folder** offers standard and encrypted sync. The folder menu keeps the sync controls and the encrypted
  name tooltip remains on the row. **Stop sync** can also delete the PikPak copy on the tree layout. The engine saves
  the stop first, checks other configured folders' places and markers, then purges the remote path. If deletion fails
  after saving, Home shows a failed line saying the PikPak copy couldn't be deleted, with a **Delete again** button
  instead of a retry box; it never retries by itself, goes away once the folder is started again or removed from the
  list, and counts as a failure for later items on that folder.
- **Folder action queue (2027-01-01):** Home's folder actions join a list and run one at a time. The list, its rules,
  texts, hold reasons and runner live in `gui/ui/action-queue.js` (no page or Tauri code; `node --test`); asking and
  checking/running one item live in `gui/ui/folders.js`; the list UI and wiring are in `gui/ui/app.js`/`index.html`/
  `app.css`; pending-conversion tracking is in `gui/ui/run-status.js`; updates wait for the list in `gui/ui/update.js`.
  The Rust quit gate is `gui/src-tauri/src/quit/mod.rs` (`GATE`, `Pass`, `Quit`, `refusal()`), called by `bridge.rs`
  `run_on`/`run_async` after `WRITE_LOCK` and before the child starts; `tray.rs` requests Quit, hides the window,
  sets the tooltip and emits `quit-state {quitting, epoch}`, and opening the window cancels it; `main.rs` wires
  `AppInfo.quit_epoch`, `gui_action`'s optional `epoch` and the exit function. Folder-action calls carry the page's
  epoch (`bridge.js` `call`/`callFull` option `{ epoch }`, added to `gui_action` arguments only when a number); Quit
  raises the epoch and the page takes it only after emptying its list. Hidden-window note (D2): the list needs timers
  only to notice a sync ended; Chromium throttles chained timers of long-hidden pages to once a minute (today's
  slowest poll), hiding the window does not suspend the WebView (wry/tauri-runtime-wry have no `TrySuspend` call),
  and Tauri's `backgroundThrottling` is unsupported on Windows. This is from documentation/source, not measured in
  the app; owner check V40 confirms it.
- **To try on the dev build (small test folders under 1 MB, never the live data):** stop a folder, delete a file on the
  PC, sync, then **Start sync** and see the file come back; stop a parent holding a set-up folder and use **Start sync
  for all subfolders**; add a parent over a folder you set up as the other kind and read the add box's list; try
  **Remove from list** and add the folder again (it keeps its kind). Nobody has run a stopped folder against the
  live account yet; the integration test (`tests/StopStartIntegration.Tests.ps1`) runs real rclone against local folders only.
- **Part 4c (done on branch `part4`, not merged):** Home lists top-level folders only and opens one level at a time
  (`folders.tree`, `gui/ui/tree.js`), shown in place under a path bar since the breadcrumb view (it replaced the triangle
  tree and the "Needs attention" box); **Stop sync** on a subfolder that is not set up (`folders.stopInside`). Decisions
  and carry-over: [the 4c note](superpowers/notes/2026-11-27-mirror-tree-part4c-carryover.md).
- **Part 4d (done on branch `part4`, not merged):** changing a folder between synced and encrypted on the tree
  (`scripts/lib/Convert.ps1`, `Get-FolderConversionPlan`, `Invoke-MirrorFolderConversion`). New order: plan, PikPak's
  free space (the upload plus 128 MB), the last sync of the touched regions, the set-up folders inside moved server
  side (not uploaded again), the switch with its markers and ID file, the folder-list backup, the first sync. The old
  copy is recorded in state (`PendingOldCopies`) and deleted by a later run, only after `rclone size` of the PC folder
  and of the PikPak place agree and the purge guards hold (`Invoke-PendingOldCopyDeletes`, step 5b of
  `Invoke-MirrorRun`). Subfolders that are not set up can be changed from their **...** menu; removing encryption
  inside a synced folder keeps the folder's own entry. Also: Id-only log lines for encrypted folders, Repair of a nested
  folder, **Give a new ID** on the tree, restore keeps hidden pairs with the same name. Decisions D1-D14, rulings,
  accepted limits, the open owner decision (no "delete first" mode: a folder bigger than free space minus 128 MB cannot
  be changed on the 6 GiB account) and deferred minors:
  [the 4d carry-over note](superpowers/notes/2026-11-27-mirror-tree-part4d-carryover.md).
- **Part 4 is complete (4a-4d on branch `part4`, not merged, not pushed).** Open owner checks: V27-V35 in
  [OPEN-REQUIREMENTS.md](OPEN-REQUIREMENTS.md) (V27-V29 stop/start and the tree, V30-V35 changing a folder's kind).
  Nobody has changed a folder's kind on the tree against the live account. Merging the branch into the line that the
  live sync runs from is the owner's step (scrub personal names from the branch first).
- **New installs start on the tree.** Setup without a restore writes `Layout = 'tree'` (`New-GuiSetupConfig`) and
  derives each folder's `Remote`. The sample config (copied by `Install.ps1`) has `Layout = 'tree'` and `Remote`
  values that are the places of its fixed `D:` example paths (`Remote` is still required: nothing derives it on
  load). A restore keeps the backup's own layout: a backup from an old install stays old, so its **Reorganise...**
  moves the data instead of uploading duplicates; a tree backup restores as tree (`New-GuiRestoreSetupConfig`
  drops the new-install default). A restore from the ID-file scan (no backup) is written as tree when `setup.scan`
  says `layout = 'tree'` (every found folder at its tree place and no folder in `PC-Private`), else it stays old
  layout (safe: gated, **Reorganise...** offered). Setup *without* a restore warns before Choose folders goes on
  when PikPak already holds old-layout folders (`setup.layoutCheck`, `Get-GuiOldLayoutInfo`): those would upload
  again to their tree places (duplicates) unless the owner goes back and restores.

## What changed on the branch `feat/sync-focus` (not merged yet)

The app used to be a general PikPak client: drive letters `P:` and `Q:`, an Archive with right-click "Offload", a
viewer role for a second PC, and warnings about new folders. It is now **PikPak Sync**, which does one thing: keep
folders the same on the PC and in PikPak, in both directions, by itself. Design:
[the spec](superpowers/specs/2026-11-15-sync-focus-design.md). Build log: [the ledger](superpowers/notes/2026-11-15-sync-focus-ledger.md).

- **Two kinds of folder, one tree** (layout since the branch `mirror-tree`, see below). Synced and encrypted
  folders both live in `PikPak/PC-Mirror`, at their PC path (drive letter first: `D:\Music` →
  `PC-Mirror/D/Music`). An encrypted folder's own name and everything inside it are scrambled; it is synced
  through the `private` crypt remote with its base overridden to the parent's place
  (`private,remote='pikpak:PC-Mirror/<parent place>':<folder name>`). Changes another app makes there, with the
  same key, reach the PC.
- **Every hour by default** (`SyncIntervalMinutes`, Settings: **How often to sync**), plus 15 minutes after logon.
- **Limit per day** (`DailyBudgetGB`) and per month (`MonthlyBudgetGB`). An old `RunBudgetGB` is still read as the
  daily limit. When today's limit is reached, syncing pauses quietly until tomorrow. 0 means no limit, for either one.
- **A lasting problem notifies once a day at most.** Home always shows the current problems.
- **Deleted files kept 30 days**, for both kinds of folder, restored in the app (**Get back a deleted file**).
  Synced folders: deleted on the PC, kept in `PC-Holding/<date>/<Name>`. Encrypted folders (since `mirror-tree`):
  deleted on the PC, sent to PikPak's trash (no PikPak holding, no `--backup-dir2`); deleted in PikPak, kept
  readable in `<LocalHolding>\<date>\_private\<Name>` on the PC. The old `private:_holding` is no longer used.
- **Repair** (Home, or `scripts\Invoke-Sync.ps1 -Resync "<Name>"` / `-Resync "private:<Name>"`) merges both sides
  and also brings back a lost or emptied folder. The 10% delete safety stop covers both kinds. An encrypted
  entry's `Name` is only a label and state key; its PikPak name comes from the PC folder's own name.
- **Removed:** the drives `P:` and `Q:` (and WinFsp as a need), Offload and the Archive feature, the viewer role
  (`Install.ps1 -Role`), the "new folders not synced" warnings, the config keys `ArchiveRoot`, `CacheDir`,
  `WatchRoots`, `IgnoredFolders` (still accepted in an old config, ignored).
- **One-time cleanup**, run by `Install.ps1` and by the app at every start: stops the old drive programs,
  removes the task `PikPakMirror-Mount` and the right-click entry, gives `PikPakMirror-Sync` the new schedule.
  It writes to the log. The app also moves an old "PikPak Backup" start-with-Windows entry to the new name.
- **Names:** the window, tray, notifications and the Start-menu shortcut say **PikPak Sync**. Unchanged on
  purpose: the exe `gui\src-tauri\target\release\pikpak-backup.exe`, the environment variable
  `PIKPAK_BACKUP_REPO`, the task name `PikPakMirror-Sync`, the state folder `%LOCALAPPDATA%\PikPakMirror`.

**Test status:** `tests\run.ps1` passes except `J3` ("shipped config keeps a 20 GB margin"), which fails on purpose
while the config uses the free account's small budget. `cargo test` and `cargo tauri build` pass. Exact counts: the
ledger, "Task 9".

**The live checks on the real install have not been done.** They wait until the branch is merged (below).

## After you merge to main: checklist

These checks could not be done from the branch without touching the live sync. Do them once, after the merge.

1. **Merge when no sync is running** (Home does not say "Syncing"). The branch lives in the worktree
   `G:\pikpak-mirror\.worktrees\sync-focus`.
2. **Build the app** in `G:\pikpak-mirror\gui`:
   ```
   $env:PATH = "$env:USERPROFILE\.cargo\bin;$env:PATH"
   cargo tauri build
   ```
   Never run an exe or installer built in the worktree: it would use the worktree's scripts and config.
3. **Run the cleanup.** Start `G:\pikpak-mirror\gui\src-tauri\target\release\pikpak-backup.exe` once (the cleanup
   runs by itself), **or** run
   `powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Install.ps1` in `G:\pikpak-mirror` (every step
   that is already done prints `[skip]`). If you use the installer of the app, set
   `PIKPAK_BACKUP_REPO=G:\pikpak-mirror` first (README, "The app").
4. **The live checks** (details and how to confirm each one: [OPEN-REQUIREMENTS.md](OPEN-REQUIREMENTS.md), V10 to V18):
   - the hourly schedule is registered and runs by itself (V10);
   - the daily limit stop (V11);
   - notify-once (V12);
   - an encrypted folder two-way on the live install, including a delete made directly in PikPak (V13);
   - Repair of an emptied encrypted folder (V14);
   - the one-time cleanup on this PC (V15);
   - the old autostart entry migration (V16);
   - the first two-way run of the existing encrypted test folder (V17);
   - a synced folder two-way, with a deleted file restored (V18).

   Use files of a few KB in new check folders, and remove the check folders from the app afterwards. List what
   is left in PikPak for the owner to delete.
5. **Hand cleanup** if you want it (README, "Cleaning up after the old version"): uninstall WinFsp, delete
   `D:\.pikpak-cache`, uninstall an old installed "PikPak Backup" copy. `PikPak/Archive/` is yours to keep or delete.
6. **Tidy the branch:** `git worktree remove G:\pikpak-mirror\.worktrees\sync-focus`, then
   `git branch -d feat/sync-focus`.

## App updates

The app checks GitHub once a day and downloads only after a click (`gui/src-tauri/src/updater`, `gui/ui/update.js`).
It offers only the newest release: older versions and prereleases are never listed or downloaded.
It installs when no sync, conversion, purge or app write runs, holding `sync.lock` through the swap and restart.
The previous version stays in the app's folder as `<name>.old.exe` until the new version has started and the engine
answers (`update_started`). It is then deleted together with a leftover `<name>.download`; a locked file is tried again
at the next start.

## Free and Premium accounts

On a **free account** (6 GiB storage) keep the limits low: `DailyBudgetGB = 1` and `MonthlyBudgetGB = 30` (the
sample config uses them), and keep encrypted test folders small.

With **Premium**, set `DailyBudgetGB = 8` and `MonthlyBudgetGB = 230` in `config\mirror.config.psd1`. The first
upload of a large library then takes months, so list the most important folders first (`Priority`).

**What's left:** see [OPEN-REQUIREMENTS.md](OPEN-REQUIREMENTS.md). It lists what is not built yet and what is not yet confirmed live.

## Things worth knowing (found in testing)

- **Conflicts:** PikPak doesn't report file times to rclone. When a file was changed on both sides, the **PC's version keeps the name** and the other one is kept as `name.conflict1`.
- **Same-size edits:** an edit made in PikPak that keeps the exact same file size is not noticed (rare for photos, music and video).
- **Power loss during an upload** can leave one file name blocked in PikPak. You get a notification naming the file. Rename it on the PC and it uploads at the next sync. A normal Windows shutdown doesn't cause this.
- **Limit overshoot:** a run can go a little over its limit, because files already uploading may finish. The monthly margin (20 GB on Premium) covers that.
- **After a limit stop**, a folder does a full compare at the next sync. A file you deleted during that time can come back once; delete it again.
- **A folder that keeps failing:** Repair in the app, or `powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Invoke-Sync.ps1 -Resync "<Name>"` (`private:<Name>` for an encrypted folder) merges both sides without deleting anything.
- **A folder with very many small files** (for example 230,679 files) needs about 64 hours of upload for the first copy. PikPak takes about 1 second per small file. It's last in line, so it never holds up other folders.
- **PikPak MCP** (optional): lets Claude look into your PikPak directly. Copy the address from PikPak *Settings → Access & Integrations → MCP* and give it to Claude, which runs `claude mcp add --transport http --scope project pikpak <address>`. Nothing depends on it.
- **Live facts that shaped the code:**
  - rclone reads a bare `--max-transfer` number as KiB, so it must be `<bytes>B`.
  - In bisync a budget cutoff is exit 7 + "must resync", never 8.
  - PikPak reports no modtimes and no MD5.
  - winget has no rclone 1.75.2.
  - bisync works on the crypt remote with the same flags as a plain folder (checked live in Task 0 of the ledger).

## Where everything is

| File | What |
|---|---|
| `docs/README.md` | User guide: the app, the two kinds of folder, daily use, deleted files, limits, cleanup, removal |
| `docs/OPEN-REQUIREMENTS.md` | What is not built yet, and what is not yet confirmed live |
| `docs/RECOVERY.md` | Getting everything back on a new PC (needs the saved recovery key, or the password and salt) |
| `docs/superpowers/specs/2026-11-15-sync-focus-design.md` | The design of this branch |
| `docs/superpowers/notes/2026-11-15-sync-focus-ledger.md` | Build log of this branch: baseline, live check, test and build results |
| `docs/superpowers/` (older specs, plans, ledgers) | History of earlier versions. They still describe drives and Offload; do not follow them for the current app |
| `gui/` | The desktop app code (Tauri). `scripts\Invoke-GuiAction.ps1` is the helper it uses |
| `config/mirror.config.sample.psd1` | Template for your config. The app (or `Install.ps1`) copies it to `config/mirror.config.psd1`, which is yours and is not in the repository |
| `scripts/` | The scripts. `tests/` holds the automated tests: `powershell -NoProfile -ExecutionPolicy Bypass -File tests\run.ps1` |
| `scripts/lib/Targeted.ps1` and `scripts/lib/Inventory.ps1` | The per-profile queue at `<StateDir>\changes\queue.json` and hashed region baselines at `<StateDir>\changes\inv\`. The watcher commits pending work before replacing a baseline. A successful comparison can confirm only the generation it covered. |
| `scripts/Invoke-Watch.ps1` and `scripts/lib/Watch.ps1` | `PikPakMirror-Watch` runs under the same limited interactive user as `PikPakMirror-Sync`. It prioritizes a pending full check, then runs due regions through the existing sync lock and budget gates. |

## For a developer continuing the code

- **GitHub:** https://github.com/kenjinz/pikpak-mirror. Commits use GitHub's anonymous noreply address, so no personal email is published.
- **Desktop app:** tests: `cargo test --manifest-path gui/src-tauri/Cargo.toml`, with `%USERPROFILE%\.cargo\bin` on PATH. The app talks to the engine only through `scripts\Invoke-GuiAction.ps1` (JSON on stdin and stdout).
- **Branches:** the engine and the first desktop app are on `main`. This work is on `feat/sync-focus`, not merged.
- **Deferred items:** small known issues are listed in `docs/superpowers/notes/dev-ledger.md` (lines marked "minor (deferred)" and "parked"). None blocks use.
