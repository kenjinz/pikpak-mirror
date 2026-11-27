# Mirror Tree, Part 4d: Changing a Folder's Kind on the Tree, and the Leftovers — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** **Make encrypted** / **Remove encryption** work on the PikPak folder tree: the folder (set up or a subfolder
inside one) is uploaded in its new kind, every set-up folder inside it is moved inside PikPak instead of uploaded
again, and the old copy is deleted only after the new copy is verified (counts and bytes) and only at the folder's
own old place; plus the Part 1-4c leftovers a person can meet.

**Architecture:** The detached job (`scripts/Convert-Folder.ps1` → `Invoke-MirrorFolderConversion`) is reordered:
plan (no PikPak request) → free-space check → last sync of every region the change touches → under the sync lock:
server-side moves of the set-up folders inside (Part 2's `Invoke-ReconcileMoves`), config switch, markers and ID file,
state, a *pending old copy* record → first sync of the touched regions. Deleting the old copy is a new step of every
run (`Invoke-PendingOldCopyDeletes`): after a successful sync of the region that holds the converted folder, the PC
side and the PikPak side of that region are measured through the same filters, and only when they match is the old
copy's raw place purged through the plain remote, after the same "nothing set up lives inside" check as 4a's delete.
A budget-cut upload simply leaves the record for a later run.

**Tech Stack:** Windows PowerShell 5.1, Pester 5.7.1, rclone v1.75.2 (real rclone only in the integration test, against
local folders), plain-JS UI in `gui/ui` (Node `node:test`), Tauri bridge (`gui/src-tauri/src/bridge.rs`).

**Spec:** `docs/superpowers/specs/2026-11-25-mirror-tree-part4-scope.md` (section *4d*), binding design
`docs/superpowers/specs/2026-11-22-mirror-tree-design.md` (*Where things live in PikPak*, *Region syncs and what each
skips*, *ID files in every directory*, *Reconcile step* (step 4: kind changes are the conversion's), *Adding, stopping,
re-adding*, *Decisions added during the build*). Leftovers: the "Carry to Part 4" / "Carry to 4d" sections of
`docs/superpowers/notes/2026-11-22-mirror-tree-part1-carryover.md`, `...-part2-carryover.md`,
`2026-11-25-mirror-tree-part3-carryover.md`, `2026-11-25-mirror-tree-part4b-carryover.md` (with its Part 4a section) and
`2026-11-27-mirror-tree-part4c-carryover.md`.

## How it works today (read before any task)

- **The job** (`scripts/lib/Convert.ps1` `Invoke-MirrorFolderConversion` ~321, started detached by
  `Invoke-GuiActionFoldersConvert`, `GuiActions.ps1` ~1717): (1) `Invoke-MirrorRun -OnlyFolders @(<old StateKey>)`,
  anything but a clean run stops with nothing changed; (2) under the sync lock, `Save-MirrorConfig` of the plan's new
  config, removes `.pikpak-encrypted.json` only when the folder "becomes part of its synced folder again"
  (`NewIsExisting`); (3) `Clear-FolderSyncState`; (4) **purges the old copy before anything is uploaded**; (5)
  `Invoke-MirrorRun -OnlyFolders @(<new StateKey>)`. One toast at the end (`Send-MirrorToast`, which also writes
  `Notify: <message>` to the log, `Runtime.ps1` ~122). Log lines name `$Path` and the folder's Name, also for
  encrypted folders.
- **The plan** (`Get-FolderConversionPlan` ~187) works on set-up folders only and refuses every nesting with an
  encrypted folder ("contains the encrypted folder", "is inside the encrypted folder"). Removing encryption from a
  folder inside a synced folder **deletes its entry** (`NewIsExisting`), so its `.pikpak-id` (`private`, `set:true`)
  no longer matches anything. Stopped / paused are refused in `Get-GuiConvertPlan` (~1684).
- **Purge guard** `Assert-ConversionPurgeTarget` (~109) allows only `<Remote>:<MirrorRoot>/<pair Remote>` or
  `<PrivateRemote>:<Name>` (the old `PC-Private` layout). On the tree an encrypted folder's `RemotePath` is the override
  `private,remote='<plain place>':<leaf>`, so the guard refuses it (Part 1 R6). `New-PurgeArgs` / `New-PruneArgs`
  (`RcloneArgs.ps1` ~112-160) split at the first plain `:` (Part 1 R3); `Split-RemoteSpec` (~12) knows quotes.
- **Sessions.** `Clear-FolderSyncState` (~275) names the bisync session with `Get-BisyncSessionName` on the raw
  `RemotePath`, which is wrong for encrypted folders; `Get-FolderSessionName` (~40) is right (4b used it in forget).
- **Markers.** `Write-FolderMarker` (`Marker.ps1` ~83) writes the kind's top marker and deletes the other kind's.
  The job never calls it: the next run does, *after* the reconcile listing, so an encrypted root that still holds
  `.pikpak-sync.json` lists nothing below it for one run (encrypted regions use `--exclude-if-present
  .pikpak-sync.json`, Part 2 carry-over). `Write-DirectoryId -Path -Id -Kind -Set` (`IdFile.ps1`).
- **Reconcile** (`Reconcile.ps1`): `Get-ReconcilePlan` skips a directory whose index `Kind` changed and everything
  under it (Part 2 R5: "the conversion handles that subtree"), so a set-up folder inside a converted folder is never
  moved by a run: without the job moving it, its region would upload it again. `Invoke-ReconcileMoves -Config -Plan
  @{ Moves = @(@{ Id; FromPath; FromFlags; ToPath; ToFlags; CaseOnly }) } -Index -LogFile -Entries` moves raw places
  on the plain remote (From spelled as given, To in the tree spelling of `-Entries`), parks/chains, and rewrites the
  index entries under a moved place (`Move-ReconcileIndexPlaces`); returns `@{ Moved; Failed; Dropped; Deferred }`.
  `Get-PlaceFlags -Config -Path [-Entries]` gives the `0/1` flags of a path. `Get-IdIndex` / `Save-IdIndex`.
- **Places.** `Get-RawTreePath -Config -Path [-Entries] [-Names]` (`Tree.ps1` ~280) gives a folder's place below
  `MirrorRoot` as PikPak spells it. `Get-TreeEntries`, `Get-TreeRegionRoot` (~413), `Get-SyncRegions` (~535, each
  region with `Excludes`), `Get-SyncFolders` (`Run.ps1` ~150).
- **4a's delete** of an encrypted folder (`Invoke-GuiActionPrivateDeleteRemote`, `GuiActions.ps1` ~2803) purges the raw
  place `<Remote>:<MirrorRoot>/<raw>` through the plain remote after `Assert-GuiNothingSyncedInside` (~2698: one
  recursive listing of both top-marker names below the place, every marker read, refused when one belongs to a
  configured folder; a failed listing refuses) and `Get-GuiConfiguredRawPlaces` (~2565).
- **Measuring.** `Get-PlaceSize -Place [-LogFile]` (`Migration.ps1` ~237): `rclone size --json` → `@{ Count; Bytes }`,
  `$null` on exit 3, throws `migration-measure-failed`. bisync reads its filters with `--filters-file`; every other
  rclone command takes the same file with `--filter-from`. `New-BisyncArgs` (~42) adds `--exclude-if-present
  .pikpak-encrypted.json` (+ the encrypted marker name) for a pair and `--exclude-if-present .pikpak-sync.json` for an
  encrypted folder.
- **Space.** No check today. `Get-GuiAccountBytes` (`GuiActions.ps1` ~292) runs `rclone about --json <remote>:` →
  `@{ TotalBytes; UsedBytes; Error; Detail }`. The review measures the PC folder with `Measure-GuiFolder -Path
  -MaxSeconds` (~551).
- **UI.** `changeKind(path, to, msgId)` (`gui/ui/app.js` ~620) calls `folders.convertReview`, builds the box inline and
  calls `folders.convert`. `openFolderMenu` (~522) offers the change on set-up rows; `openSubMenu` (~551) has only Open
  folder / Stop sync. `addEncrypted` (~595) changes a folder only when it is exactly a synced row.
- **Runs.** `Invoke-MirrorRun` (`Run.ps1` ~320): reconcile result `$rec` (`Filters[<key>].Path` = the region's filter
  file), successful keys in `$ran`, state saved in `finally`. Step numbers in its comments (5 = folders, 6 = prune).
- **Log hazards (pre-existing):** `GuiActions.ps1` ~868 (`Set-GuiFolderPaused`) and ~1408/~1411 (ensure-ids) log
  `$f.Local` and the exception message; `Run.ps1` ~600 and ~685 log `$name` (an encrypted folder's decrypted Name).

## Decisions (controller; the owner may revisit)

- D1. **Tree layout only.** On a config without `Layout = 'tree'` a change is refused (runs are gated there anyway).
  The `PC-Private` branch of the purge guard goes.
- D2. **Order.** Plan → free space → last sync of the touched regions → lock → move the set-up folders inside → save
  config → markers and ID file → state (+ pending old copy) → unlock → first sync of the touched regions → the old copy
  is deleted by that run or a later one once verified. Nothing is deleted before the new copy is verified.
- D3. **What is "the old copy".** The raw place of the folder under the old config (`Get-RawTreePath`), purged as
  `<Remote>:<MirrorRoot>/<raw>` through the plain remote, as 4a's delete does. Never the crypt override.
  `New-PurgeArgs` / `New-PruneArgs` split with `Split-RemoteSpec` and refuse an override remote (Part 1 R3).
- D4. **Verified** = in a run where the region that now syncs the folder finished with exit 0, `rclone size --json`
  of that region's PC folder and of its PikPak place, both with `--filter-from <the region's filter file>` and the
  region's `--exclude-if-present` flags, give equal `count` and `bytes`. Not equal (a file changed meanwhile, the upload
  not done) → wait for a later run.
- D5. **Pending old copies** live in state (`PendingOldCopies`), so a budget-cut upload deletes the old copy days
  later, in the scheduled run that completes it. Before every purge the guards (D6) run again.
- D6. **Purge guards** (all must hold, else nothing is deleted): the raw place passes `Test-RemoteRawPath` and has at
  least 2 segments; it is not, and does not hold, the place of any configured folder (stopped ones included); a
  recursive marker listing below it finds no marker of a configured folder (stopped ones included); its own top marker,
  if any, carries the converted folder's Id; a folder with that Id is still configured and not stopped.
- D7. **Free space.** The job refuses unless PikPak's free space (`TotalBytes - UsedBytes`) ≥ the bytes it uploads +
  `$script:ConversionSpaceMarginBytes = 128MB`. Bytes uploaded = the PC folder minus the set-up folders inside it
  (those are moved), counted through the global filters. `rclone about` failing refuses too. The review shows the same
  numbers and the days the upload takes at `DailyBudgetGB`.
- D8. **Set-up folders inside** (every configured entry strictly under the folder whose nearest enclosing entry is the
  folder or a not-set-up directory of it; stopped, paused and never-synced ones included) are moved server-side, top-most
  only (their insides move with them). A move that fails or is deferred: the moves made are moved back, nothing is
  changed. A source missing in PikPak (never synced) is fine.
- D9. **A folder never stops being set up by a change.** Removing encryption from a folder inside a synced folder keeps
  it as a pair entry nested in that folder (same Id, kind set on it), instead of deleting the entry. Its region is the
  enclosing one.
- D10. **Subfolders that are not set up can be changed** (tree rows offer Make encrypted / Remove encryption; Add an
  encrypted folder on a folder inside a synced folder goes through the change, so its plain copy is deleted after
  verification instead of the R13 "delete any plain copy" toast). The new entry takes the ID in the folder's ID file.
- D11. **"Reconcile all regions" = the touched regions.** The last sync and the first sync run `-OnlyFolders` over every
  region the change touches: the region that synced the folder before, the one that syncs it after, the region around
  it, and every region of a set-up folder inside it (paused/stopped ones left out). Their filter, place or content
  changes, so each gets its merge now instead of at the next scheduled run. Cost if wrong: an unrelated folder moved on
  the PC in the same minute waits one run (`move-deferred`), as in any partial run.
- D12. **Logs.** The job and the old-copy step log the folder by its config Id only (`folder Id <id>`), never a PC
  path, Name or raw place. Toasts name the folder for the owner; `Send-MirrorToast` gains `-LogMessage` so the log copy
  is the Id-only text.
- D13. **Markers right after the switch.** The job writes the new kind's top marker (deleting the other) and the
  `.pikpak-id` (`set:true`, new kind) before the first sync, closing the one-run gap. A failed write: the old copy is not
  deleted (the new region would leave the folder out) and the message says which file to fix.
- D14. **Backup.** The job publishes the folder-list backup after the switch (`Publish-ConfigBackup`), so the readable
  backup never keeps the path of a folder that is now encrypted (or of a plain folder now inside one).

## Global Constraints

- Every script runs on **Windows PowerShell 5.1**: no `?:`, `??`, `?.`, `&&`/`||`, `-AsHashtable`, or pwsh-only
  cmdlets. `.ps1` sources stay ASCII (build non-ASCII test names with `[char]` codes).
- rclone **v1.75.2**, Pester **5.7.1**. Comparison is size+modtime; never `--checksum`.
- Unit tests never touch the network, the user's rclone config or real rclone (mock `Invoke-Rclone`,
  `Invoke-RcloneOutput`, `Invoke-GuiRclone`); the integration test uses real rclone against local folders under
  `$TestDrive` with a throwaway `RCLONE_CONFIG`, as `tests/StopStartIntegration.Tests.ps1`.
- **Never put an encrypted folder's PC path or decrypted name in a log** (`Write-GuiLog`, `Write-MirrorLog`, the log
  copy of a toast). A folder inside an encrypted folder counts as encrypted. Messages returned to the app and toast text
  may name folders.
- **A folder's kind changes only by the owner's explicit change**, never as a side effect. **Nothing is deleted in
  PikPak before the new copy is verified**, and never outside the converted folder's own old place.
- Free PikPak account: **6 GiB**; live tests use files ≤ 1 MB.
- Functions returning arrays emit unrolled; callers wrap with `@()`.
- Tests: `powershell -NoProfile -ExecutionPolicy Bypass -File tests\run.ps1 [-Filter X]`; UI `node --check <file>`;
  JS `node --test` **from the repo root** (not `node --test tests/js/`); Rust
  `cargo test --manifest-path gui/src-tauri/Cargo.toml`.
- **Never start the app exe or a sync against the live config.** Live checks go to `docs/OPEN-REQUIREMENTS.md` as owner
  checks.
- Public repo: placeholders only (`D:\Parent`, `Docs`, `Sub`, `Lock`, `Kept`, `Plain`, `Photos`).
- Commit messages end with a blank line and `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.

## Review Focus

1. **The new upload is cut short** (daily budget, a later failure, a file changed between the sync and the measure):
   the old copy stays, and a later run deletes it only after a full verified sync. Pinned in Tasks 2 and 4.
2. **Changing the folder back before its old copy is deleted**: the pending old place is the new live place; it must
   never be purged (record dropped by the job, and guard D6 refuses it anyway). Pinned in Tasks 2 and 3.
3. **A set-up folder inside that is stopped, paused, missing on the PC or never synced**: moved (or skipped when not in
   PikPak), never uploaded again, never inside the purged place. Pinned in Tasks 1, 3 and 4.
4. **Not enough free space, or `rclone about` failing**: nothing changes (no sync, no move, no save) and the message
   gives the numbers. Pinned in Tasks 3 and 5.
5. **A conversion inside an encrypted folder** (a plain subfolder of `Lock` made encrypted, `Lock\Sub` made plain): no
   log line of the job or the old-copy step holds `Lock`, `Sub` or their paths. Pinned in Tasks 2 and 3.

## Leftover triage

| Item | Source note | Outcome |
|---|---|---|
| GUI/Convert handle `PlaceError` / `$null` `RemotePath` | Part 1 | Fix in Task 1 (the change refuses with a plain message; Home already shows `place-invalid` as an issue) |
| `Get-BisyncSessionName` wrong for encrypted sessions, so `Clear-FolderSyncState` misses their listings (also 4b/4c "Carry to 4d") | Part 1, 4b, 4c | Fix in Task 3 (`Get-FolderSessionName`) |
| `-Resync` / conversion of a non-region folder (stopped, nested same-kind) does nothing or refuses vaguely | Part 1 | Fix in Task 1 (regions by `Get-TreeRegionRoot`) and Task 7 (Repair runs the region root) |
| No negative caching of a failed `cryptdecode` | Part 1 | Accepted: `cryptdecode` is local and fast, no PikPak request; a cache would hide a fixed key until restart |
| On-disk spelling lookups can stall on an offline network drive | Part 1 | Accepted: the folder's own `Test-Path` and bisync stall the same way; bounded by Windows' network timeout; no data effect |
| Validator bound on `Priority` (≤ 0) | Part 1 | Accepted: the app never writes a `Priority` ≤ 0; only a hand-edited config can |
| An unparseable path in both lists is reported twice | Part 1 | Accepted: hand-edited config only; cosmetic |
| A budget pause hides the migration issue | Part 1 | Accepted: old layout only; the live account is migrated and new installs start on the tree |
| A gated run (old layout) records `Result = 'ok'` | Part 1 | Done in Part 3 (`migration-needed`, `Run.ps1` ~423) |
| `EnsureIds` reads PikPak markers on the old layout | Part 1 | Done in Part 3 (`GuiActions.ps1` ~1330 gate) |
| A folder name with a leading space fails the encrypted-name batch | Part 1 | Fix in Task 6 |
| R10 long-path warning in the add box | Part 1 | Done in 4b (D9) |
| R3 purge/prune split on a plain `:`; R6 conversions refuse to purge an encrypted old copy | Part 1 | Fix in Tasks 2 and 3 |
| Stopped entries + Start sync (and the parked "removed nested folder") | Part 2 | Done in 4b |
| Conversions: move unchanged-kind set-up folders, reconcile all regions, real purge | Part 2 | Fix in Tasks 1-3 (D8, D11, D3-D6) |
| Encrypted root still holding `.pikpak-sync.json` lists nothing for one run | Part 2 | Fix in Task 3 (D13) |
| Target regions failing the ID / crypt / place check (or a paused nested same-kind folder) are not listed, so a move into them is not held back | Part 2 | Accepted: needs a folder moved into such a folder in the same run; its PikPak copy goes to holding (30 days) and it uploads again later; nothing is lost |
| Orphaned `.pikpak-move-` place keeps its region `move-deferred` forever | Part 2 | Fix in Task 6 (dropped once gone from PikPak; RECOVERY.md says how) |
| `private.restore` drops a colliding hidden pair silently | Part 2 | Fix in Task 7 (same name only → unique name; same Id or path → skipped and reported) |
| `setup.finish` has no dedupe for pre-split backups | Part 2 | Accepted: every backup written since Part 2 is split, and the live backup was rewritten at migration (Part 3 R12) |
| Drive-root encrypted remap on relocation | Part 2 | Accepted: an encrypted folder at a drive root is refused everywhere (Part 1 R5); the validator says so |
| Index and searched-set pruning | Part 2 | Accepted: one small line per folder; stopped folders' entries must stay |
| App says "PC-Private" for encrypted folders (`Convert.ps1:138`, `GuiActions.ps1` ~2016-2036) | Part 3 | Done in 4a |
| Part 3 deferred minors (case-only move after an interruption, To-vs-To overlap, unlogged cryptdecode, `Done` empty, preview lock probe, `migration.run` try/catch, readable fallback, holding date year, empty `rawName`, plain name in PC-Private, test minors) | Part 3 | Accepted: all in the one-time migration, which is done on the live account and never offered on the tree |
| `Set-GuiFolderPaused` / ensure-ids log `$f.Local` + exception message | 4b | Fix in Task 7 |
| "Give a new ID" on the tree picks a `' (2)'` place the validator refuses | 4b | Fix in Task 7 |
| 4a minors: undecodable outer candidate shadows a nested one | 4b (4a) | Accepted: needs a folder encrypted with another key above one of yours in `PC-Mirror`; the outer one is listed |
| 4a minors: dead `IsNullOrEmpty`, case-insensitive parent compare, duplicate bad-request check, `''` refused by binding, raced nested marker, case-only same-place spelling, `$isPriv` verbosity, empty base text, `setup.js` alignment, double Continue (modal), weak/trivial log assertions | 4b (4a) | Accepted: code and test polish, nothing a person meets |
| 4a minor: `pikpakNames` fails all names when one cannot resolve | 4b (4a) | Accepted: tooltip only; the next poll retries |
| 4a minor: flaky cargo test `read_actions_run_side_by_side` | 4b (4a) | Accepted: a timing test; rerun passes; no product code |
| `Run.ps1` ~600 and ~685 log an encrypted entry's Name | 4c | Fix in Task 6 |
| Owner decisions after the look check (V29) | 4c | Owner: stays open in `docs/OPEN-REQUIREMENTS.md` (V29) |

Not in any carry list but found while planning, accepted: toasts about encrypted folders (run issues such as
"Encrypted folder missing, skipped: <path>") are copied into the log by `Send-MirrorToast`. Changing every issue text is
outside 4d; `-LogMessage` (Task 2) is the tool for it. **Owner decision** whether to do it later.

---

### Task 1: Engine — the conversion plan on the tree

**Files:**
- Modify: `scripts/lib/Convert.ps1` (`Get-FolderConversionPlan` rewritten; new `Resolve-ConversionPlaces`;
  `Assert-ConversionPurgeTarget` removed; `Get-ConversionCopyPlace` kept)
- Test: `tests/Convert.Tests.ps1` (Describe `'Get-FolderConversionPlan'` rewritten; old-layout and nesting-refusal
  cases removed)

**Interfaces:**
- Consumes: `Get-TreeEntries`, `Get-TreeRegionRoot`, `Get-SyncFolders`, `New-SyncFolder`, `Get-PlaceFlags`,
  `Get-RawTreePath`, `ConvertTo-EncryptedNames`, `New-MirrorPair`, `New-ConversionPrivateName`, `Read-DirectoryId`,
  `New-FolderId`, `Get-ConversionPathKey`.
- Produces:
  - `Get-FolderConversionPlan -Config <raw hashtable> -Path <string> -To 'encrypted'|'plain'` →
    `@{ From; FromSetUp [bool]; Id [string, lower-case]; NewConfig; NewKind 'pair'|'private'; NewName; NewEntry;
    OldRegionKey; NewRegionKey; LastSyncKeys [string[]]; NewSyncKeys [string[]];
    Moves = @(@{ Id; Path; Kind; Name; FromFlags; ToFlags }); OldCopyPlace; Note }`. Throws a plain message when the
    change is not allowed. No PikPak request (`cryptdecode` is allowed: `Get-SyncFolders` needs it).
    - `From`: the `Get-SyncFolders` item of the folder in the old config; for a subfolder that is not set up, of a
      virtual entry of its inherited kind added to a copy of the config (`FromSetUp = $false`).
    - `Id`: the entry's Id; for a not-set-up folder the ID in its `.pikpak-id` (`Read-DirectoryId`), else
      `New-FolderId`.
    - `NewEntry`: to encrypted `@{ Path; Name = New-ConversionPrivateName; Id }`; to plain `New-MirrorPair -Path
      -Config` plus `Id`. The old entry (when set up) is removed; nothing else in the config changes (D9: no entry is
      ever deleted for nesting).
    - `OldRegionKey` / `NewRegionKey`: StateKey of `Get-TreeRegionRoot` of the folder's tree entry in the old / new
      config.
    - `LastSyncKeys` / `NewSyncKeys` (D11): distinct StateKeys of the region roots (old / new config) of the folder, of
      its nearest enclosing entry, and of every entry strictly under it; entries that are effectively stopped or paused
      give none.
    - `Moves` (D8): the top-most configured entries strictly under the folder, ordered by path (ordinal, ignoring
      case); `FromFlags` = `Get-PlaceFlags` against the old config's entries, `ToFlags` against the new config's.
    - `Note`: `"{0} is then synced as part of '{1}'."` ({0} the folder's Name, {1} the Name of the new region root)
      when `NewRegionKey` is not the folder's own StateKey, else `$null`.
  - `Resolve-ConversionPlaces -Config <loaded config> -Plan <plan>` → `@{ OldRaw; NewRaw }` (`Get-RawTreePath`
    against the old and the new tree entries, all encrypted names in one `ConvertTo-EncryptedNames` call). Throws
    `crypt-names-failed: ...` (propagated).

Refusals (exact; first match wins; {0} = the path as given, unless noted):
1. `Layout` is not `'tree'`: `Changing a folder's kind needs the folder tree in PikPak. Open PikPak Sync to reorganise PikPak first.`
2. Not a configured folder nor a directory inside one: `{0} is not a folder you sync.`
3. Not-set-up path: not a directory → `The folder {0} wasn't found.`; a reparse point → `{0} is a link. PikPak Sync does not follow links.`
4. Already of the target kind — set up: `{0} is already an encrypted folder.` / `{0} is already a synced folder.`;
   not set up ({1} = Name of the enclosing entry): `{0} is inside the encrypted folder '{1}', so it is encrypted already.` /
   `{0} is inside the synced folder '{1}', so it is readable in PikPak already.`
5. Effectively stopped ({0} = Name of the top-most entry with own `Stopped`): `Start {0} first, then change it.`;
   paused (same, own `Paused`): `Resume {0} first, then change it.`
6. `From.PlaceError` or `From.CryptError`: `{0} can't be changed now: its place in PikPak couldn't be worked out. Try again later.`
7. Not-set-up path whose ID file cannot be read / says `set:true` with the other kind / holds a configured entry's Id:
   the three messages of `folders.stopInside` (4c plan, Task 3, items 8-10).
8. An entry in `Moves` without an Id: `A folder set up inside {0} has no ID yet. Let it sync once, then try again.`

- [ ] **Step 1: Write the failing tests** — rewrite `Describe 'Get-FolderConversionPlan'` (keep `New-RawConfig`; mock
  `Invoke-RcloneOutput` for `cryptdecode --reverse` with a deterministic fake name, e.g. `'enc-' + name`):

```powershell
It 'plain top-level folder to encrypted: entry moves list, keeps its Id, own region before and after' {
    # Docs (pair, Id a) -> PrivatePaths has Docs (Id a); Pairs has no Docs; OldRegionKey 'Docs'; NewRegionKey 'private:Docs'
    # LastSyncKeys @('Docs'); NewSyncKeys @('private:Docs'); Moves empty; Note $null
}
It 'moves every set-up folder inside, whatever its state, top-most only, with old and new flags' {
    # Docs (pair) > Lock (private, region) ; Docs > Kept (pair, same kind, Stopped) ; Docs > Kept > Deep (pair) ; Docs > x\Sub (pair, Paused)
    # To encrypted -> Moves Paths: Docs\Kept, Docs\Lock, Docs\x\Sub (Deep not listed)
    # Lock: FromFlags '..01' -> ToFlags '..11' (the Docs segment flips, Lock stays encrypted)
    # Kept: FromFlags '..00' -> ToFlags '..10'
}
It 'keeps a folder that becomes nested in a folder of the same kind as an entry of its own (D9)' {
    # Docs (pair) > Lock (private) ; Lock to plain -> Pairs has Docs and Lock (Id kept); NewRegionKey 'Docs'
    # Note "Lock is then synced as part of 'Docs'."
}
It 'changes a subfolder that is not set up, taking the ID in its ID file (D10)' {
    # Docs\Plain with .pikpak-id {"id":"<id>","kind":"pair","set":false} -> FromSetUp $false; NewEntry private Plain, Id <id>
    # OldRegionKey 'Docs'; LastSyncKeys @('Docs'); NewSyncKeys contains 'Docs' and 'private:Plain'
}
It 'touched regions include the region around the folder and every region inside it, never paused or stopped ones'
It 'refuses: old layout, not synced, missing, link, already that kind (set up and inherited), stopped, paused, place error, ID-file cases, inner folder without an Id' {
    # each: Should -Throw -ExpectedMessage <exact message above>   # Review Focus 3
}
It 'a drive-root folder made encrypted is refused by the new settings check'   # Test-ConversionConfig on NewConfig is not empty
It 'Resolve-ConversionPlaces gives the old and new raw places with one cryptdecode call' {
    # Docs to encrypted: OldRaw '<D>/Parent/Docs', NewRaw '<D>/Parent/enc-Docs'; Should -Invoke Invoke-RcloneOutput -Times 1
}
It 'finds the folder whatever the spelling (case, trailing backslash, non-ASCII leaf)'   # 'Nh' + [char]0x1EA1 + 'c'
```

- [ ] **Step 2: Run to verify they fail** — `... tests\run.ps1 -Filter "Get-FolderConversionPlan"` → FAIL.
- [ ] **Step 3: Implement** `Get-FolderConversionPlan` and `Resolve-ConversionPlaces`; delete `Assert-ConversionPurgeTarget`
  and its tests (Task 2 replaces it). Leave `Invoke-MirrorFolderConversion` compiling: it is rewritten in Task 3, and
  its old tests may fail until then (say so in the commit body).
- [ ] **Step 4: Run** — same filter → PASS.
- [ ] **Step 5: Commit**

```bash
git add scripts/lib/Convert.ps1 tests/Convert.Tests.ps1
git commit -m "feat(engine): plan a change of kind on the folder tree, with the set-up folders inside to move" -m "The job still uses the old order until the next commit; its tests are rewritten there." -m "Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

### Task 2: Engine — pending old copies, verification and the guarded purge

**Files:**
- Modify: `scripts/lib/State.ps1` (new field `PendingOldCopies`, default `@{}`, loaded and saved)
- Modify: `scripts/lib/Convert.ps1` (new functions below), `scripts/lib/Migration.ps1` (`Get-PlaceSize -Extra`)
- Modify: `scripts/lib/RcloneArgs.ps1` (`New-PurgeArgs`, `New-PruneArgs` with `Split-RemoteSpec`;
  `Get-RegionExcludeIfPresentArgs` factored out of `New-BisyncArgs`)
- Modify: `scripts/lib/GuiActions.ps1` (`Assert-GuiNothingSyncedInside` and `Get-GuiConfiguredRawPlaces` become thin
  wrappers of the engine functions; messages and logs unchanged)
- Modify: `scripts/lib/Run.ps1` (step 5b in `Invoke-MirrorRun`), `scripts/lib/Runtime.ps1` (`Send-MirrorToast
  -LogMessage`)
- Test: `tests/Convert.Tests.ps1`, `tests/RcloneArgs.Tests.ps1`, `tests/State.Tests.ps1`, `tests/Run.Tests.ps1`,
  `tests/Runtime.Tests.ps1`;
  the existing 4a delete / reconnect tests in `tests/GuiAction.Tests.ps1` must pass unchanged.

**Interfaces:**
- Consumes: `Get-PlaceSize`, `Get-SyncRegions`, `Get-TreeEntries`, `Get-TreeRegionRoot`, `Get-RawTreePath`,
  `ConvertTo-EncryptedNames`, `Get-FolderMarkerName`, `ConvertTo-RemoteMarkerResult`, `Test-RemoteRawPath`,
  `New-RunLogFile`, `Invoke-Rclone`.
- Produces:
  - `Send-MirrorToast -Title -Message [-Config] [-LogMessage]` (log line `Notify: <LogMessage or Message>`).
  - State `PendingOldCopies`: hashtable, key = raw place lower-cased → `@{ Raw; Id; Name; Kind ('pair'|'private', the
    old kind); Since (ISO) }`.
  - `Add-PendingOldCopy -State -Raw -Id -Name -Kind -Now`, `Remove-PendingOldCopy -State -Raw` (case-insensitive key).
  - `Get-PlaceSize -Place [-LogFile] [-Extra <string[]>]` (extra rclone args appended; default none).
  - `Get-RegionExcludeIfPresentArgs -Folder` → the `--exclude-if-present` pairs `New-BisyncArgs` adds today (used by
    both).
  - `Test-RegionCopyComplete -Region <Get-SyncRegions item> -FilterFile <path> [-LogFile]` →
    `@{ Ok [bool]; Pc; PikPak; Why }`: `Get-PlaceSize` of `Region.Local` and of `Region.RemotePath`, each with
    `-Extra @('--filter-from', $FilterFile) + (Get-RegionExcludeIfPresentArgs)`; `Ok` when both are not `$null` and
    `Count` and `Bytes` are equal; a throw is `Ok = $false`, `Why` = the exception type name.
  - `Get-ConfiguredRawPlaces -Config [-LogFile] [-SkipStopped]` → `@(@{ Folder; Raw })` (body of
    `Get-GuiConfiguredRawPlaces`, throws `crypt-names-failed: ...`).
  - `Find-ConfiguredInsideRawPlace -Config -RawPath [-LogFile] [-AllowStopped] [-IgnoreTop]` →
    `@{ Inside [bool]; TopId [string|$null] }` (body of `Assert-GuiNothingSyncedInside`); a failed listing or read throws
    `remote-check-failed: <what>` (no path, no name). `-IgnoreTop`: the top markers at `RawPath` itself are read only to
    fill `TopId`, never counted as inside.
  - `Invoke-PendingOldCopyDeletes -Config -State -Ran <string[]> -Regions <Get-SyncRegions items> -FilterFiles
    <hashtable StateKey -> path> -Context -Now` → `@{ Deleted = [string[]] (Ids); Waiting; Dropped }`. Changes
    `-State` in memory.
  - `New-PurgeArgs` / `New-PruneArgs`: target split with `Split-RemoteSpec`; a remote part containing `,` or `'` throws
    `refusing to purge through a remote override: <target>` (prune likewise).

Per record of `Invoke-PendingOldCopyDeletes` (exact toast texts; their `-LogMessage` names `folder Id {id}` only):
1. No configured entry has the record's Id → record removed; toast `The old copy of {Name} in PikPak was not deleted:
   the folder is no longer set up. Delete it in PikPak yourself if you don't need it.`
2. The entry is effectively stopped, or the StateKey of its `Get-TreeRegionRoot` is not in `-Ran` → kept, nothing
   logged.
3. `Test-RegionCopyComplete` not `Ok` → kept; log `old copy of folder Id {id} waits: the new copy is not complete yet
   (PC {n} files, {b} bytes; PikPak {n} files, {b} bytes)` (or `({Why})`).
4. Guards (D6) with `Get-ConfiguredRawPlaces -Config` (all) and `Find-ConfiguredInsideRawPlace -IgnoreTop`: the raw
   place is a configured folder's place or holds one, `Inside`, or `TopId` not `$null` and not the record's Id →
   record removed; toast `The old copy of {Name} in PikPak was not deleted: a folder you sync is inside it or uses its
   place. Check it in PikPak and delete it yourself if you don't need it.` A throw → kept, logged
   `old copy of folder Id {id}: the check failed ({type}); tried again at the next sync`.
5. `Invoke-Rclone (New-PurgeArgs -Target (Join-RemotePath Remote @(MirrorRoot, Raw)) -LogFile <purge-old-copy log>)`:
   exit 0 → removed, toast `The old copy of {Name} was deleted from PikPak after its new copy was checked. It is in
   PikPak's trash.`; exit 3 → removed, no toast; else kept, logged `deleting the old copy of folder Id {id} failed
   (exit {n}, see {log})`.

Run hook: in `Invoke-MirrorRun`, after the folder loop and the budget bookkeeping, before step 6 (also in a partial
run), when `$state.PendingOldCopies.Count -gt 0`: `Invoke-PendingOldCopyDeletes ... -Ran $ran.ToArray() -Regions
$regions -FilterFiles <$rec.Filters mapped to .Path>`; a throw is logged by type name and never fails the run.

- [ ] **Step 1: Write the failing tests:**

```powershell
# State.Tests.ps1
It 'PendingOldCopies round-trips and defaults to an empty table'
# RcloneArgs.Tests.ps1
It 'purge and prune refuse an override remote and keep refusing roots'   # "private,remote='pikpak:PC-Mirror/D':X" -> throws
It 'New-BisyncArgs still adds the same --exclude-if-present flags'      # pins the refactor
# Convert.Tests.ps1, Describe 'Old copies'
It 'Test-RegionCopyComplete is Ok only when both sides match in count and bytes, measured with --filter-from and the exclude-if-present flags'
It 'deletes the old copy only after its region synced this run and both sides match'   # Review Focus 1
It 'keeps the record when the region did not run, was cut by the budget, or the sizes differ'   # Review Focus 1
It 'never purges a place that is a configured folder''s place again (changed back before the delete)'   # Review Focus 2
It 'never purges when a configured folder''s marker is inside, or the top marker carries another Id; drops the record and says so'
It 'keeps the record when the marker listing fails and tries again later'
It 'drops the record without deleting when the folder is no longer set up'
It 'purges through the plain remote at <Remote>:<MirrorRoot>/<raw>, never a crypt override'
It 'logs only folder Ids: no raw place, PC path or Name in the log'   # Review Focus 5: encrypted Name 'Lock'
# Run.Tests.ps1
It 'a partial run deletes a verified pending old copy; a failure in that step never fails the run'
# Runtime.Tests.ps1
It 'Send-MirrorToast logs -LogMessage instead of -Message when given'
```

- [ ] **Step 2: Run to verify they fail** — `-Filter "Old copies"` and the State/RcloneArgs/Run filters → FAIL.
- [ ] **Step 3: Implement** the functions, the state field and the run hook; make `Assert-GuiNothingSyncedInside`
  and `Get-GuiConfiguredRawPlaces` wrap the engine functions (same refusals, same `Write-GuiLog` texts).
- [ ] **Step 4: Run** — the whole suite → PASS except the `Invoke-MirrorFolderConversion` tests Task 3 rewrites.
- [ ] **Step 5: Commit**

```bash
git add scripts/lib/State.ps1 scripts/lib/Convert.ps1 scripts/lib/Migration.ps1 scripts/lib/RcloneArgs.ps1 scripts/lib/GuiActions.ps1 scripts/lib/Run.ps1 scripts/lib/Runtime.ps1 tests/Convert.Tests.ps1 tests/RcloneArgs.Tests.ps1 tests/State.Tests.ps1 tests/Run.Tests.ps1 tests/Runtime.Tests.ps1
git commit -m "feat(engine): delete a changed folder's old copy only after its new copy is verified" -m "Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

### Task 3: Engine — the job in its new order

**Files:**
- Modify: `scripts/lib/Convert.ps1` (`Invoke-MirrorFolderConversion` rewritten; `Clear-FolderSyncState` with
  `Get-FolderSessionName`; new `Get-ConversionUploadBytes`, `Get-RemoteFreeBytes`, `Move-ConversionInsideFolders`)
- Modify: `scripts/Convert-Folder.ps1` (its catch logs `Change of kind stopped ({type})`, toasts with `-LogMessage`)
- Test: `tests/Convert.Tests.ps1` (Describes `'Invoke-MirrorFolderConversion'` and `'Convert-Folder.ps1'` rewritten)

**Interfaces:**
- Consumes: Task 1 plan and places; Task 2 `Add-PendingOldCopy`, `Remove-PendingOldCopy`, run hook;
  `Invoke-ReconcileMoves`, `Get-IdIndex`, `Save-IdIndex`, `Write-FolderMarker`, `Write-DirectoryId`,
  `Get-FolderIdentity`, `Publish-ConfigBackup`, `Test-ConversionConfig`, `Get-ConversionRunProblem`, `Enter-MirrorLock`,
  `Send-MirrorToast -LogMessage` (Task 2).
- Produces:
  - `Format-ConversionSize -Bytes <long>` → `'{0:0.0} GB'` (invariant culture) from 1 GB up, else `'{0} MB'` (whole MB,
    at least 1).
  - `Get-ConversionUploadBytes -Config -Path -Exclude <string[] PC paths>` → `[long]`: `rclone size --json <Path>
    --filter-from <GlobalFiltersFile>` plus `--exclude /<rel>/**` per excluded path; throws `size-failed`.
  - `Get-RemoteFreeBytes -Config` → `[long]` (`rclone about --json <Remote>:`, `total - used`); throws
    `about-failed: exit <n>`.
  - `Move-ConversionInsideFolders -Config -Plan -LogFile` → `@{ Ok [bool]; Moved [int]; Message }`: `Invoke-ReconcileMoves`
    with the plan's `Moves` (`FromPath = ToPath = Path`, `CaseOnly = $false`, `-Entries` of `NewConfig`) on
    `Get-IdIndex`; on any `Failed` or `Deferred`, the `Moved` ones are moved back in reverse order (flags swapped,
    `-Entries` of the old config); `Save-IdIndex` in every case.
  - `Invoke-MirrorFolderConversion` (same parameters) → `[pscustomobject]@{ Changed; OldCopyDeleted; OldCopyPending;
    Message }`.

Steps of the job (D2; "not changed" returns `Changed = $false` with `'{0} was not changed: {1}'`, {0} = the folder's
Name):
1. Plan (Task 1; its message → not changed), `Test-ConversionConfig`, `Resolve-ConversionPlaces`.
2. Space (D7): `need = Get-ConversionUploadBytes -Exclude <Moves' Paths>`; `free = Get-RemoteFreeBytes`. Not enough →
   `there is not enough free space in PikPak ({free} free, {need} needed: the new copy is uploaded before the old one
   is deleted). Free up space in PikPak first.` (sizes through `Format-ConversionSize`); `about`
   or size failing → `PikPak's free space couldn't be checked. Try again.`
3. `Invoke-MirrorRun -OnlyFolders LastSyncKeys`; any key with a `Get-ConversionRunProblem` → not changed (today's text).
4. Lock (30 s wait, today's text), file unchanged check.
5. `Move-ConversionInsideFolders` when `Moves` is not empty; not `Ok` → `the folders set up inside it couldn't be moved
   in PikPak ({Message}). Nothing was changed.`
6. `Save-MirrorConfig` of `NewConfig`; errors → moves undone as in 5, not changed (today's text).
7. Markers (D13): `Write-FolderMarker -Folder <new item> -Now`, `Write-DirectoryId -Path -Id -Kind NewKind -Set $true`;
   a failure sets `$markerProblem` (toast text names the file, log the type).
8. State: `PrivateConfirmedHash`; `Clear-FolderSyncState` of the old item when it was its own region, and of leftover
   state under the new key when the new item is its own region; for every key in `NewSyncKeys`: `ResyncPending = $true`
   and `Identity = Get-FolderIdentity <its new item>` (no "mapping changed" toast); `Remove-PendingOldCopy -Raw NewRaw`
   (Review Focus 2); with `-DeleteOldCopy`, no `$markerProblem` and `OldRaw -ine NewRaw`: `Add-PendingOldCopy -Raw OldRaw
   -Id -Name NewName -Kind <old kind>`. Save. Unlock.
9. `Publish-ConfigBackup` (D14; failure logged by type).
10. `Invoke-MirrorRun -OnlyFolders NewSyncKeys` (its step 5b deletes the old copy when verified). Reload state:
    `OldCopyDeleted` = record gone and asked; `OldCopyPending` = record there.

Message (joined with spaces): today's kind text; when `Moved > 0`: `{n} folder(s) set up inside it kept their kind and
were moved in PikPak, not uploaded again.`; old copy: deleted → `The old copy {place} was deleted after the new copy
was checked; it is in PikPak's trash.`, pending → `The old copy {place} is deleted once the new copy is complete and
checked; the upload continues at the next syncs.`, not asked → `The old copy is still {place}.`, marker problem →
`The old copy {place} was not deleted because {file} couldn't be written ({type}); fix that file, then delete the old
copy in PikPak yourself.`; then today's sync text. Every `Write-MirrorLog` line of the job: `Change of kind: folder Id
{id} <what>`; the toast's `-LogMessage`: `Change of kind of folder Id {id}: changed|not changed`.

- [ ] **Step 1: Write the failing tests** — rewrite `Describe 'Invoke-MirrorFolderConversion'` (mock `Invoke-MirrorRun`,
  `Invoke-Rclone`, `Invoke-RcloneOutput`, `Send-MirrorToast`, `Publish-ConfigBackup`):

```powershell
It 'runs in order: space, last sync of LastSyncKeys, moves, save, markers, state, backup, first sync of NewSyncKeys; nothing purged by the job itself'
It 'not enough free space: nothing synced, moved or saved; the message gives both sizes'   # Review Focus 4
It 'rclone about failing: nothing changed'                                                 # Review Focus 4
It 'a failed move of a set-up folder inside: the moves made are moved back and the config is unchanged'   # Review Focus 3
It 'a missing source in PikPak (never synced) is no failure'                              # Dropped
It 'writes the new marker and the ID file before the first sync (no .pikpak-sync.json left in an encrypted root)'
It 'a failed marker write: changed, but no pending old copy, and the message names the file'
It 'records the pending old copy with the old raw place, and drops one at the new place (changed back)'   # Review Focus 2
It 'marks ResyncPending and the new Identity for every touched region (no mapping toast)'
It 'forgets an encrypted folder''s bisync listings under rclone''s own session name'       # Get-FolderSessionName
It 'reports deleted, pending, or kept old copy from the state after the first sync'
It 'logs only folder Ids, also for a subfolder of an encrypted folder; the toast still names the folder'   # Review Focus 5
```

- [ ] **Step 2: Run to verify they fail** — `-Filter "Invoke-MirrorFolderConversion"` → FAIL.
- [ ] **Step 3: Implement** as specified.
- [ ] **Step 4: Run** — the whole suite → PASS.
- [ ] **Step 5: Commit**

```bash
git add scripts/lib/Convert.ps1 scripts/lib/Runtime.ps1 scripts/Convert-Folder.ps1 tests/Convert.Tests.ps1 tests/Runtime.Tests.ps1
git commit -m "feat(engine): change a folder's kind on the tree: check space, move the set-up folders inside, delete the old copy after verification" -m "Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

### Task 4: Integration — a change of kind with real rclone on local folders

**Files:**
- Create: `tests/ConvertIntegration.Tests.ps1` (helpers copied from `tests/StopStartIntegration.Tests.ps1`: throwaway
  `RCLONE_CONFIG` with `pikpak` = alias of `<root>\cloud` and `private` = crypt over `pikpak:PC-Private`,
  `Assert-ThrowawayConfig`, 8.3 short root, `Mock Send-MirrorToast`, `-Skip` without rclone)

**Interfaces:**
- Consumes: `Invoke-MirrorRun`, `Invoke-MirrorFolderConversion` (Task 3); real `rclone about` on the alias (local
  disk free space).

Tree under `<root>\pc`: `Top` (pair) with `Top\Lock` (encrypted), `Top\Kept` (pair, same kind), `Top\Plain` (not set
up); one file of a few bytes in each. Before converting, set the cloud file of `Kept` and `Lock` to
`CreationTimeUtc = 2001-01-01` and keep `Lock`'s encrypted bytes: a moved file keeps both, an upload does not.

- [ ] **Step 1: Write the tests:**

```powershell
It 'run 1 syncs everything'
It 'Top to encrypted: Lock and Kept are moved (same bytes, creation time kept), Plain is uploaded encrypted, the old Top place is gone' {
    # cloud\PC-Mirror\<drive>\...\<enc Top>\<enc Lock>\<enc file> : bytes and CreationTimeUtc unchanged
    # cloud\...\<enc Top>\Kept\file.txt : CreationTimeUtc unchanged
    # cloud\...\Top does not exist; the PC folders are unchanged; Top holds .pikpak-encrypted.json, no .pikpak-sync.json
}
It 'the next run uploads nothing and deletes nothing'          # bisync logs: no copy, no delete
It 'Top back to plain: the same moves the other way, the encrypted Top place is gone'
It 'a budget-cut first sync keeps the old copy; the next full run deletes it after verification'   # Review Focus 1
    # set the state's TransferredBytes for today to DailyBudgetGB*1GB - 10 before the conversion
It 'the folder-list backup no longer names a folder that is now encrypted'   # D14, the readable backup file in cloud
```

- [ ] **Step 2: Run** — `-Filter "ConvertIntegration"` → PASS (0 skipped on a PC with rclone). Fix the engine (not the
  test) when a real-rclone fact differs from Tasks 1-3, and say so in the commit.
- [ ] **Step 3: Commit**

```bash
git add tests/ConvertIntegration.Tests.ps1
git commit -m "test: change of kind with real rclone on local folders" -m "Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

### Task 5: App — the review, the box, subfolders and the pending line

**Files:**
- Modify: `scripts/lib/GuiActions.ps1` (`Get-GuiConvertPlan`, `Invoke-GuiActionFoldersConvertReview`,
  `Invoke-GuiActionFoldersConvert` preview lines)
- Modify: `scripts/lib/Gui.ps1` (status rows gain `OldCopyPending`)
- Create: `gui/ui/convert.js` (pure), `tests/js/convert.test.mjs`
- Modify: `gui/ui/app.js` (`changeKind` uses `convertBox`; `openSubMenu` offers the change; `addEncrypted` routes a
  folder inside a synced folder to the change; the pending line on a row)
- Test: `tests/GuiAction.Tests.ps1`, `tests/Gui.Tests.ps1`, `node --test`

**Interfaces:**
- Consumes: Task 1 plan (it now holds the stopped/paused refusals; `Get-GuiConvertPlan` only maps the throw to
  `refused`); `Get-GuiAccountBytes`, `Measure-GuiFolder`; `tree.js` `ownerRow`, `childView`.
- Produces:
  - `folders.convertReview { path, to }` → `@{ name; path; setUp; sizeGB (bytes uploaded, GB); sizeComplete; freeGB
    (null when unknown); needGB; spaceOk (true|false|null); days (null when DailyBudgetGB is 0); moved = @(@{ name; path;
    encrypted }); oldCopyPlace; note; canDeleteOldCopy; purgeRefusal }`. Sizes: `Measure-GuiFolder` of the folder minus
    each moved folder's, sharing one 20 s budget; `need = sizeGB + 128 MB`; `days = ceil(sizeGB / DailyBudgetGB)`.
    `canDeleteOldCopy = $false` with `purgeRefusal` `the folder has no ID yet` only for a set-up folder without an Id.
  - Status row field `OldCopyPending` [bool]: a `PendingOldCopies` record carries the row's Id.
  - `convert.js`: `export function convertBox(review, to)` → `{ title, paragraphs: string[], okText, okDisabled,
    deleteChecked, deleteDisabled, deleteNote }`.

Copy (exact):
- title / okText / the first paragraph: as today's `changeKind`.
- `'The folder is uploaded again' + sizeText + '. That counts toward your daily transfer limit' + (days > 1 ? ': about ' +
  days + ' days at your limit.' : '.')`
- moved (n ≥ 1): `'Set up inside it, kept as they are and moved in PikPak (not uploaded again): ' + names.join(', ') + '.'`
- `spaceOk === false`: `'PikPak has ' + free + ' free, and this change needs ' + need + ': the new copy is uploaded
  before the old one is deleted. Free up space in PikPak first.'` and `okDisabled = true`; `spaceOk === null`:
  `"PikPak's free space couldn't be checked. The change checks it again before it starts."`
- note (when set), then `'The old copy is ' + oldCopyPlace + '.'`
- `deleteNote`: can delete → `"It is deleted only after the new copy is complete and checked, then it goes to PikPak's
  trash. Empty the trash there to remove it for good."`; else `"It can't be deleted safely, so it stays in PikPak."`
  (+ `' (' + purgeRefusal + ')'`).
- Row line (class `small`) when `OldCopyPending`: `'Its old copy in PikPak is deleted once the new copy is complete and
  checked.'`
- Sub-row menu: **Make encrypted** (plain inherited) / **Remove encryption** (encrypted inherited), disabled with
  `view.stopWhy` when `!view.stopOk`, or while a sync runs.
- `addEncrypted`: a path under a plain, not stopped, not paused `ownerRow` → `changeKind(path, 'encrypted')`.
- Preview of `folders.convert`: `"Would change '{0}' ({1}) to {2}. Would check PikPak's free space and sync it one last
  time first; if either fails, nothing changes."`, the conhost line, and `"The old copy {0} would be deleted once the new
  copy is complete and checked (it goes to PikPak's trash)."` / `'The old copy {0} would stay.'`

- [ ] **Step 1: Write the failing tests:**

```powershell
# GuiAction.Tests.ps1, Describe 'Invoke-GuiRequest: change of kind'
It 'review gives upload size without the set-up folders inside, free space, days and the moved folders'
It 'review of a subfolder that is not set up works and says setUp false'
It 'review with too little space says spaceOk false; with about failing spaceOk null'   # Mock Get-GuiAccountBytes
It 'review refuses with the plan''s messages (stopped, paused, old layout)'
It 'convert preview words the new order and starts nothing'
# Gui.Tests.ps1
It 'a row whose Id has a pending old copy has OldCopyPending'
```

```js
// tests/js/convert.test.mjs
test('words the upload, the days and the moved folders', ...)
test('too little space disables OK and says how much is free and needed', ...)
test('unknown space only warns', ...)
test('a folder whose old copy cannot be deleted gets the box off with the reason', ...)
```

- [ ] **Step 2: Run to verify they fail** — `-Filter "change of kind"`, `node --test` → FAIL.
- [ ] **Step 3: Implement** the actions, the row field, `convert.js` and the `app.js` changes.
- [ ] **Step 4: Run** — whole Pester suite, `node --test`, `node --check gui/ui/app.js gui/ui/convert.js` → PASS. Do
  not start the app.
- [ ] **Step 5: Commit**

```bash
git add scripts/lib/GuiActions.ps1 scripts/lib/Gui.ps1 gui/ui/convert.js gui/ui/app.js tests/GuiAction.Tests.ps1 tests/Gui.Tests.ps1 tests/js/convert.test.mjs
git commit -m "feat(gui): the change-of-kind box shows space, days and the folders moved; subfolders can be changed" -m "Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

### Task 6: Engine leftovers — run log names, leading spaces, parked places

**Files:**
- Modify: `scripts/lib/Run.ps1` (~600, ~685), `scripts/lib/Tree.ps1` (`ConvertTo-EncryptedNames` output parsing),
  `scripts/lib/Reconcile.ps1` (`Invoke-RunReconcile` step 5)
- Test: `tests/Run.Tests.ps1`, `tests/Tree.Tests.ps1`, `tests/Reconcile.Tests.ps1`

**Interfaces:**
- Produces:
  - `Get-FolderLogName -Folder` (`Run.ps1`) → the Name of a pair; `encrypted folder (Id {id})` for an encrypted folder
    (`encrypted folder` when it has no Id). Used by the two log lines.
  - `ConvertTo-EncryptedNames` parses `'<name> <TAB> <encrypted>'` as `ConvertFrom-EncryptedNames` does (exactly one
    space each side of the tab), so a name with a leading or trailing space survives.
  - Reconcile step 5: for an index entry at a `.pikpak-move-` place whose ID no listed directory carries this run,
    `rclone lsf <its raw place> --max-depth 1` (log to the reconcile log): exit 3 → the index entry is removed (log
    `a parked folder (Id {id}) is gone from PikPak; its entry was dropped`) and its region is not skipped; exit 0 or any
    other → skipped as today, the message now `Some folders could not be moved in PikPak yet; {0} will sync after they
    are. See RECOVERY.md "A folder waits for a move".`

- [ ] **Step 1: Write the failing tests:**

```powershell
It 'the "Use this folder anyway" and budget log lines name an encrypted folder by its Id'   # Name 'Lock' absent
It 'ConvertTo-EncryptedNames keeps a leading and a trailing space'                         # ' Lead', 'Trail '
It 'a parked place that is gone from PikPak is dropped from the index and its region syncs'
It 'a parked place still in PikPak keeps the region waiting, with the RECOVERY hint'
It 'a parked folder whose ID a PC folder carries is moved back as before (no lsf)'
```

- [ ] **Step 2: Run to verify they fail**, **Step 3: Implement**, **Step 4: Run** the whole suite → PASS.
- [ ] **Step 5: Commit**

```bash
git add scripts/lib/Run.ps1 scripts/lib/Tree.ps1 scripts/lib/Reconcile.ps1 tests/Run.Tests.ps1 tests/Tree.Tests.ps1 tests/Reconcile.Tests.ps1
git commit -m "fix(engine): no encrypted names in run logs, names with outer spaces, parked folders gone from PikPak" -m "Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

### Task 7: App leftovers — log lines, Repair, Give a new ID, restore names

**Files:**
- Modify: `scripts/lib/GuiActions.ps1` (`Set-GuiFolderPaused` ~868, ensure-ids ~1408/~1411, `Invoke-GuiActionSyncRepair`,
  `Invoke-GuiActionFoldersNewId`), `scripts/lib/GuiBackup.ps1` (`private.restore` ~475)
- Test: `tests/GuiAction.Tests.ps1`

**Interfaces:**
- Produces:
  - ID-file failures log `Writing the ID file of the encrypted folder with Id {0} failed ({1})` (Id, exception type),
    as 4b R1; `Writing the encrypted ID files failed ({type})`.
  - `sync.repair` resyncs `Get-TreeRegionRoot` of the selected folder (a nested same-kind folder repairs its region);
    preview `Would repair '{0}' (synced as part of '{1}'): ...` when they differ.
  - `folders.newId` on the tree: a pair keeps `Remote = Get-PlainPlace(Local)` (no `' (2)'`), an encrypted folder gets a
    free Name as today; both then `Set-GuiAcceptRemoteId` on the new StateKey (the next resync is a merge whose PC ID
    file wins at the folder's own place). Preview: `"Would give '{0}' a new ID. Its copy in PikPak stays at its place and
    takes the new ID at the next sync (a merge: nothing is deleted)."`
  - `private.restore`: a hidden pair is skipped only for the same Id or the same path (and named in the answer's
    `skipped`); the same Name alone gets a unique Name (`New-MirrorPair` rule).

- [ ] **Step 1: Write the failing tests:**

```powershell
It 'pause and ensure-ids: a failed ID-file write logs the Id and the exception type, never the path'   # throw ('x ' + $Path)
It 'Repair of a folder nested in one of the same kind resyncs that one'
It 'Give a new ID on the tree keeps the path place and accepts the PC ID at the next sync'   # config valid after save
It 'restore of encrypted folders adds a hidden pair whose name is taken under a new name, and reports a same-path one'
```

- [ ] **Step 2: Run to verify they fail**, **Step 3: Implement**, **Step 4: Run** the whole suite → PASS.
- [ ] **Step 5: Commit**

```bash
git add scripts/lib/GuiActions.ps1 scripts/lib/GuiBackup.ps1 tests/GuiAction.Tests.ps1
git commit -m "fix(app): Id-only ID-file logs, Repair and Give a new ID on the tree, restored names kept" -m "Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

### Task 8: Docs, carry-over, and Part 4 complete

**Files:**
- Modify: `docs/README.md` (*Changing a folder between synced and encrypted*: the new order (free space, last sync,
  set-up folders inside moved not uploaded, new upload, old copy deleted only after the new copy is complete and
  checked, possibly days later), subfolders and Add an encrypted folder inside a synced folder, "Its old copy in PikPak
  is deleted once..." line, not enough space)
- Modify: `docs/RECOVERY.md` (*A folder waits for a move*: what a `.pikpak-move-` folder is, check it in PikPak, delete
  or move it, the next sync continues; *An old copy was not deleted*: where it is and that deleting it by hand is safe
  once the new copy is on Home as synced)
- Modify: `docs/OPEN-REQUIREMENTS.md` (V30 Make encrypted on a small test folder (≤ 1 MB) with a set-up folder inside:
  PikPak shows the new encrypted copy, the inner folder kept, the old copy in PikPak's trash; V31 Remove encryption on a
  subfolder of an encrypted folder; V32 the box with too little free space (a check only, change nothing))
- Modify: `docs/HANDOFF.md` (Part 4 complete: 4a-4d on branch `part4`, not merged, not pushed; open owner checks V27-V32)
- Create: `docs/superpowers/notes/2026-11-27-mirror-tree-part4d-carryover.md` (what was built; D1-D14 one line each;
  rulings made during the build; the triage table's outcomes; accepted limits; deferred minors; a closing line "Part 4
  is complete: nothing is carried further.")

Accepted limits to record: the old copy is deleted only by a run that syncs the folder's region (a stopped or paused
folder keeps both copies until it syncs again); a change needs free space for the whole new upload (no "delete first"
mode); toasts about encrypted folders are still copied into the log (owner decision); the integration test runs on local
folders only, nobody has changed a folder's kind on the tree against the live account (V30-V31).

- [ ] **Step 1: Write the files** (placeholders only).
- [ ] **Step 2: Run** the whole Pester suite, `node --test`, `cargo test --manifest-path gui/src-tauri/Cargo.toml` → PASS.
- [ ] **Step 3: Commit**

```bash
git add docs/README.md docs/RECOVERY.md docs/OPEN-REQUIREMENTS.md docs/HANDOFF.md docs/superpowers/notes/2026-11-27-mirror-tree-part4d-carryover.md
git commit -m "docs: changing a folder's kind on the tree; Part 4 complete" -m "Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```
