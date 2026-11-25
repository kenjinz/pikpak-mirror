# Mirror Tree, Part 3: Migration — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A one-time, resumable, owner-started migration moves the live PikPak data from the old layout
(`PC-Mirror/<Remote>` for plain folders, `PC-Private/<encrypted Name>` for encrypted ones) into the tree layout
with server-side moves only, verifies every move, keeps `PC-Private` (only the encrypted backup file may remain), and sets
`Layout = 'tree'` so the Part 1/2 engine starts syncing.

**Architecture:** A new `scripts/lib/Migration.ps1` holds a planner (old place → new place per configured
folder, plus encrypted folders in `PC-Private` that no PC folder is connected to), a size snapshot helper, and an
executor that runs under the sync lock, records progress in state so an interrupted run resumes, and only then
rewrites the config. The app gets two actions (`migration.preview`, `migration.run`) and a Home banner that
appears while the config has no `Layout`.

**Tech Stack:** Windows PowerShell 5.1, Pester 5.7.1, rclone v1.75.2, the Tauri app's plain-JS UI (`gui/ui`).

**Spec:** `docs/superpowers/specs/2026-11-22-mirror-tree-design.md` (*Migration*, *Unconnected encrypted folders
at migration*). Carry-over: `docs/superpowers/notes/2026-11-22-mirror-tree-part1-carryover.md`,
`docs/superpowers/notes/2026-11-22-mirror-tree-part2-carryover.md`.

## Facts about the live account (read-only check, 2026-11-24)

- Plain: `Documents`, Local `C:\Users\User\OneDrive\Documents`, Remote `C-Users/OneDrive/Documents` (≈1 GiB,
  paused) → new place `PC-Mirror/C/Users/User/OneDrive/Documents`.
- Encrypted (rclone `private` = crypt over `pikpak:PC-Private`, standard names, directory names encrypted):
  `PrivateMock` (`D:\PrivateMock`) → `PC-Mirror/D/<enc PrivateMock>`; `FolderA` and `FolderB`
  (`H:\NewFolder\New folder\Pictures\…`) → `PC-Mirror/H/NewFolder/New folder/Pictures/<enc leaf>` (that parent
  exists in PikPak and is empty). `PC-Private` holds exactly these three; no `_holding`.
- Unconfigured leftovers (`PC-Mirror/C-Users/Documents`, top-level `Archive` etc.) are not touched.

## Global Constraints

- Windows PowerShell 5.1 compatible; Pester 5.7.1 via
  `powershell -NoProfile -ExecutionPolicy Bypass -File tests\run.ps1 [-Filter <name>]`; all suites green.
- Server-side moves only (`rclone moveto` on the plain remote `<Remote>:`). Nothing is uploaded or downloaded by
  the migration. The key never appears on a command line.
- Never move onto a place that exists. A move whose target exists and whose source also exists stops the
  migration with a message; nothing is merged or overwritten.
- Each move is verified: file count and total bytes of the old place before the move equal those of the new place
  after it (`rclone size --json`; encrypted places measured through the crypt remote).
- `PC-Private` is never deleted. The migration finishes only when every configured encrypted folder has been moved
  and verified, every unconnected folder has an owner decision carried out, and `PC-Private` then holds no
  file (at any depth) but the encrypted folder-list backup; empty folders in it are removed with `rmdirs --leave-root`. (Owner decision 2026-11-25: PC-Private is kept as the key's home; it holds only the encrypted folder-list backup; the key checks and setup keep using it.)
- An encrypted folder's directory name changes from `enc(<config Name>)` to `enc(<PC leaf>)` when the two differ
  (moveto renames); file names inside are unchanged.
- Config is rewritten only at the end, through `Save-MirrorConfig` (validated; `.bak` kept as today): every pair's
  `Remote = Get-PlainPlace <Local>`, then `Layout = 'tree'`.
- Resumable: progress lives in state (`Migration`); a re-run skips moves already done (target exists, source gone)
  and never repeats a destructive step.
- Real-rclone tests isolate `RCLONE_CONFIG` in `$TestDrive` exactly like `tests/TreeIntegration.Tests.ps1`;
  no test may read the user's rclone config. The live migration is run only after the owner approves, from the app.

## Amendments (owner approved 2026-11-25)

A. Old encrypted holding `private:_holding` is purged with an explicit owner confirmation (Tasks 1, 3, 4, 5).
B. Before migration: no PikPak reads from `folders.ensureIds`, and the gated run is not recorded as a success (Task 4).
C. Part 2 carry-over: validate the ID-file kind; sturdier exclude sort in `Tree.ps1` (Task 1).
D. The end-to-end test checks the first sync writes config Ids with `set:true` into `.pikpak-id` (Task 6).

## Review Focus

1. **Interrupted migration** (app closed or PC off after some moves) — the next run continues; already-moved folders
   are not moved again; the config is not switched until all are done (Task 3).
2. **A target place that already holds data** (e.g. a folder created by hand at the new place) — no move, migration
   stops before switching anything, the message names the place (Task 3).
3. **Verification mismatch** (count/bytes differ after a move) — migration stops, nothing further moved, `PC-Private`
   kept, config not switched (Task 3).
4. **The key does not open `PC-Private`** (wrong or missing key) — migration refuses to start and says so (Task 3).
5. **A sync starting during migration** — impossible: migration holds the sync lock; the app's Sync now is refused
   while it runs (Task 3, Task 4).

---

## File Structure

- Create `scripts/lib/Migration.ps1` — planner, snapshot, executor.
- Modify `scripts/lib/_load.ps1` — load `Migration.ps1` after `Reconcile.ps1`.
- Modify `scripts/lib/GuiActions.ps1` — actions `migration.preview`, `migration.run`; status flag.
- Modify `scripts/lib/Status.ps1` — `LayoutMigrationNeeded` in `Get-MirrorStatus`.
- Modify `gui/ui/app.js`, `gui/ui/index.html`, `gui/ui/app.css` — Home banner and migration box.
- Tests: create `tests/Migration.Tests.ps1`, `tests/MigrationIntegration.Tests.ps1`; modify
  `tests/GuiAction.Tests.ps1`, `tests/Status.Tests.ps1`.

---

### Task 1: Migration planner

**Files:** Create `scripts/lib/Migration.ps1`; Modify `scripts/lib/_load.ps1`; Test `tests/Migration.Tests.ps1`

**Interfaces — Consumes:** `Get-PlainPlace`, `Get-SyncFolders` (Run.ps1/Tree.ps1), `ConvertTo-EncryptedNames`,
`Join-RemotePath`, `Invoke-RcloneOutput`. **Produces:**
`Get-MigrationPlan -Config -LogFile` →
`@{ Moves = @(@{ StateKey; Name; Kind = 'pair'|'private'; From = '<raw place>'; To = '<raw place>';
   FromMeasure = '<place to measure the old copy>'; ToMeasure = '<place to measure the new copy>' });
   Rewrites = @(@{ Name; Old; New });
   Unconnected = @(@{ RawName = '<encrypted dir name in PC-Private>'; Name = '<decrypted>' });
   Holding = $null | @{ RawName = '<enc(_holding)>'; Newest = <DateTime of the newest file in private:_holding> } }`.
- Pair: `From = <Remote>:<MirrorRoot>/<old Remote>`; `To` = the raw place of the folder under the tree layout
  (compute with a copy of the config that has `Layout = 'tree'` and derived Remotes, through the Part 1 place code;
  a pair has no encrypted segments unless it sits under an encrypted entry — then use `ConvertTo-RawPlace`).
  `FromMeasure = From`, `ToMeasure = To`. Skip when `From -ceq To`. `Rewrites` lists every pair whose stored Remote
  differs from `Get-PlainPlace Local`.
- Encrypted: `From = <Remote>:PC-Private/<enc(config Name)>`; `To = <Remote>:<MirrorRoot>/<raw parent>/<enc(leaf)>`
  (raw parent through `ConvertTo-RawPlace` of the parent path with its flags); `FromMeasure = <PrivateRemote>:<Name>`
  (the old crypt base); `ToMeasure` = the folder's new `RemotePath` (the `private,remote='…':<leaf>` override).
  The `PC-Private` base is read from rclone (`rclone config show <PrivateRemote>` → `remote = <x>`); refuse with
  `migration-key-unreadable: ...` if it can't be read.
- `Unconnected`: `rclone lsf --dirs-only <PrivateRemote>:` (decrypted names) minus configured Names minus
  `_holding`; `RawName` via `ConvertTo-EncryptedNames`.
- `Holding` (amendment A, spec *Migration* step 3): when `private:_holding` exists, its raw name and the newest
  file's modtime (`rclone lsjson -R --files-only private:_holding`); else `$null`.
- Throws `migration-crypt-failed: <detail>` when encrypted names cannot be computed.
- Amendment C (Part 2 carry-over), done first in this task with its own tests:
  `ConvertFrom-DirectoryIdText` returns `Kind = $null` unless the body's kind is exactly `pair` or `private`
  (callers already treat a `$null` kind as unknown); the region exclude sort in `Tree.ps1` (~line 378, `[Array]::Sort`
  of `$keys`/`$arr`) sorts an index array by the keys with `[StringComparer]::OrdinalIgnoreCase` and rebuilds the
  item list from it, so it no longer depends on the item array's element type (test: 0, 1 and 3 items, mixed case).

- [ ] **Step 1: Write failing tests** (mock `Invoke-RcloneOutput` by argument shape; fake crypt `"<n> `t enc-<n>"`):
  live-like config (pair `Documents` at `C:\Users\Someone\OneDrive\Documents` Remote `C-Users/OneDrive/Documents`;
  private `PrivateMock` at `D:\PrivateMock`; private `Normal` at `H:\NewFolder\New folder\Pictures\Normal`) →
  Moves exactly: Documents `pikpak:PC-Mirror/C-Users/OneDrive/Documents` → `pikpak:PC-Mirror/C/Users/K/OneDrive/Documents`;
  PrivateMock `pikpak:PC-Private/enc-PrivateMock` → `pikpak:PC-Mirror/D/enc-PrivateMock`;
  Normal `pikpak:PC-Private/enc-Normal` → `pikpak:PC-Mirror/H/NewFolder/New folder/Pictures/enc-Normal`;
  Rewrites holds Documents; a private entry whose Name `Album (2)` differs from its leaf `Album` gets
  `To` ending `/enc-Album`; `lsf` of `private:` returning `PrivateMock/ Normal/ Old/ _holding/` → Unconnected = `Old`
  only; a pair already at its derived place → no move, no rewrite.
- [ ] **Step 2:** `-Filter Migration`; FAIL. **Step 3:** Implement; add `'Migration.ps1'` after `'Reconcile.ps1'`
  in `_load.ps1`. **Step 4:** PASS; full suite PASS.
  Plus: `_holding` present → `Holding.RawName = 'enc-_holding'` and `Newest` = the newest modtime; absent → `$null`.
- [ ] **Step 5:** Commit `feat(migration): plan old places to tree places` (amendment C may be its own commit
  `fix(ids): validate ID-file kind; sturdier exclude sort`).

### Task 2: Size snapshot

**Files:** Modify `scripts/lib/Migration.ps1`; Test `tests/Migration.Tests.ps1`

**Produces:** `Get-PlaceSize -Place -LogFile` → `@{ Count = <long>; Bytes = <long> }` from
`rclone size --json <Place>` (`{"count":N,"bytes":M}`); exit 3 (not found) → `$null`; any other failure throws
`migration-measure-failed: <place>`.

- [ ] **Step 1:** Tests with mocked output: parses count/bytes; exit 3 → `$null`; exit 1 → throws.
- [ ] **Step 2–4:** FAIL → implement → PASS (full suite).
- [ ] **Step 5:** Commit `feat(migration): measure a place`.

### Task 3: Executor

**Files:** Modify `scripts/lib/Migration.ps1`; Test `tests/Migration.Tests.ps1`

**Interfaces — Consumes:** Tasks 1–2; `Enter-MirrorLock`/`Exit-MirrorLock`, `Get-MirrorState`/`Save-MirrorState`,
`Get-RawMirrorConfig`, `Save-MirrorConfig`, `Get-FolderIdentity`, `Get-SyncFolders`. **Produces:**
`Invoke-MirrorMigration -ConfigPath -Decisions <hashtable RawName → 'keep'|'delete'> -Now -LogFile [-Preview]` →
`@{ Ok = <bool>; Done = @(<StateKey>); Message = <string>; Plan = <Get-MigrationPlan result> }`.

Steps, in order (each failure returns `Ok = $false` with a plain message and changes nothing further):
1. Config already has `Layout = 'tree'` → `Ok = $true`, `Message = 'Already done.'`.
2. Take the sync lock (`Enter-MirrorLock`); none → `Message = 'A sync is running. Try again when it has finished.'`.
3. Key check: `rclone lsf --dirs-only <PrivateRemote>:` must succeed when the config has PrivatePaths; else
   `Message = 'Your recovery key does not open your encrypted folders in PikPak, so nothing was moved.'`.
4. Plan (Task 1). Every `Unconnected` entry needs a decision in `-Decisions`; else `Ok = $false`,
   `Message = 'Choose what to do with the encrypted folders that are not connected to this PC.'` (the plan is
   returned so the app can ask).
5. `-Preview`: return the plan, `Ok = $true`, nothing else.
6. For each move not yet in `State.Migration.Done`:
   - source present (`lsf <From> --max-depth 1` exit 0) and target present → stop:
     `'PikPak already has a folder at <To>; nothing was replaced. Remove or rename it in PikPak, then try again.'`;
   - source absent and target present → count as done (resume case);
   - source absent and target absent → stop: `'<Name> is missing in PikPak (<From>).'`;
   - else: `before = Get-PlaceSize FromMeasure`; `rclone moveto <From> <To>`; `after = Get-PlaceSize ToMeasure`;
     mismatch (count or bytes) → stop: `'<Name> was moved but its size does not match (before: … after: …). Nothing
     else was changed; see <log>.'`;
   - add StateKey to `State.Migration.Done` and save state after each move.
7. Unconnected: `keep` → moveto `<Remote>:PC-Private/<RawName>` → `<Remote>:<MirrorRoot>/_unconnected/<RawName>`
   (verified the same way, measured through `private,remote='<Remote>:<MirrorRoot>/_unconnected':<Name>`);
   `delete` → `rclone purge <Remote>:PC-Private/<RawName>`.
7b. Holding (amendment A): when `Plan.Holding` is set, `-Decisions['_holding']` must be `'delete'`; otherwise step 4
   already returned `Ok = $false` with `Message = 'Confirm that the deleted encrypted files kept until <Newest,
   yyyy-MM-dd> may be removed.'` (step 4 checks this together with the unconnected decisions). Then
   `rclone purge <Remote>:PC-Private/<Holding.RawName>`.
8. `PC-Private` is kept (no purge). `lsf -R --files-only <Remote>:PC-Private` may list only the backup file's
   encrypted name at the top (`ConvertTo-EncryptedNames` of `.pikpak-sync-encrypted.json`); any other file, at any
   depth → stop: `'PC-Private (<place>) still holds <n> file(s), so it was
   kept. Nothing else was changed; see <log>.'`. A missing or empty `PC-Private` passes. When directories remain (all empty then),
   `rclone rmdirs <Remote>:PC-Private --leave-root` removes them (logged; a failure stops). The backup file is never
   moved or deleted. (Owner decision 2026-11-25: PC-Private is kept as the key's home; it holds only the encrypted folder-list backup; the key checks and setup keep using it.)
9. Config: load raw config, apply `Rewrites`, set `Layout = 'tree'`, `Save-MirrorConfig` (errors → stop with them).
10. State: for every migrated StateKey set `ResyncPending = $true` and `Identity` = the new `Get-FolderIdentity`
    (no "mapping changed" toast); remove `State.Migration`; save; release the lock (always, in `finally`).
- Log every rclone call (`--log-file`, `--log-level INFO`).

- [ ] **Step 1: Write failing tests** (temp ConfigPath + StateDir, mocked rclone keeping a fake remote tree):
  happy path → 3 moves, PC-Private kept with its backup file (no purge of it), config has `Layout = 'tree'` and Documents' derived Remote, state has
  `ResyncPending` and new identities, no `Migration` left; resume (first move already done: source gone, target
  present) → 2 moveto calls; target exists with source present → stops, no moveto, config unchanged; size mismatch →
  stops after that move, PC-Private kept, config unchanged; key check fails → nothing moved; lock held → refused;
  unconnected without decision → `Ok = $false` with plan; `keep` → moved to `_unconnected`; `delete` → purge of that
  one folder only; `-Preview` → no rclone writes; holding present without `_holding = 'delete'` → `Ok = $false`,
  nothing moved; with it → holding purged before the `PC-Private` check; a stray file (at any depth) in
  `PC-Private` stops the run; an empty leftover directory is removed by `rmdirs --leave-root`.
- [ ] **Step 2–4:** FAIL → implement → PASS (full suite).
- [ ] **Step 5:** Commit `feat(migration): resumable, verified migration`.

### Task 4: App actions and status

**Files:** Modify `scripts/lib/GuiActions.ps1` (dispatch table near line 417; new `Invoke-GuiActionMigrationPreview`,
`Invoke-GuiActionMigrationRun`), `scripts/lib/Status.ps1`; Test `tests/GuiAction.Tests.ps1`, `tests/Status.Tests.ps1`

**Produces:**
- `Get-MirrorStatus` result gains `LayoutMigrationNeeded = <bool>` (config has no `Layout`).
- `migration.preview` → calls `Invoke-MirrorMigration -Preview`; returns `{ moves: [{name, kind, from, to}],
  unconnected: [{rawName, name}], message }` (from/to shown as readable PikPak paths: plain segments as is, encrypted
  segments as `<encrypted: Name>`).
- `migration.run` with args `{ decisions: { <rawName>: 'keep'|'delete' } }` → `Invoke-MirrorMigration`; returns
  `{ ok, message, done }`. `delete` decisions require `confirmDelete: true` in the args, else refused.
- `sync.start` refused while a migration holds the lock (existing lock handling already covers this; add a test).
- Preview also returns `holding: null | { newest: 'yyyy-MM-dd' }`; `migration.run` accepts `decisions._holding =
  'delete'`, which also requires `confirmDelete: true`.
- Amendment B (Part 1 carry-over), the app and run before migration:
  - `folders.ensureIds` on a config without `Layout = 'tree'` makes no PikPak read (no `rclone cat` at a tree place
    that does not exist yet): entries with a valid PC ID file use it, the rest stay `later`; no encrypted ID files
    are written either. Test: old-layout config → zero rclone calls.
  - The layout-gated run (Run.ps1, `layout-migration-needed`) must not count as a successful sync: it records no
    last-success time and no `Result = 'ok'` (record `Result = 'migration-needed'`), so the stale-success warning
    keeps working and Home does not show a fresh "synced". Check how `Result`/last-success are consumed
    (Status.ps1, app.js) and keep every consumer working. Test: gated run leaves the last-success time unchanged.

- [ ] **Step 1:** Tests: status flag true/false; preview shape and readable paths; run passes decisions; delete
  without `confirmDelete` refused; sync.start during a held lock refused.
- [ ] **Step 2–4:** FAIL → implement → PASS (full suite).
- [ ] **Step 5:** Commit `feat(migration): app actions and status`.

### Task 5: Home banner and migration box

**Files:** Modify `gui/ui/app.js`, `gui/ui/index.html`, `gui/ui/app.css`

**Produces:** when status `LayoutMigrationNeeded` is true, Home shows a banner above the folder list:
**"PikPak needs to be reorganised for the new folder tree. Nothing syncs until it is."** with a **Reorganise…**
button. The button opens a box that calls `migration.preview` and lists each move as `<name>: <from> → <to>`, then
each unconnected folder with two choices (**Keep it** default / **Delete it**; choosing Delete shows "This deletes
<name> from PikPak for good." and ticks `confirmDelete` only when the owner confirms), then **Reorganise now**
(disabled while unanswered; when the preview has `holding`, a tick box "Deleted encrypted files kept until
<newest> will be removed" must be ticked, and sends `_holding = 'delete'` + `confirmDelete`) → `migration.run`; shows the result message; on success the banner disappears and a
sync starts (`sync.start`). Follow the existing dark compact style and box patterns in `app.js`.

- [ ] **Step 1:** Implement; run `node --check gui/ui/app.js`.
- [ ] **Step 2:** Manual check through the dev build is done by the controller with the owner (not by the
  implementer); the implementer reports the exact UI strings and element ids.
- [ ] **Step 3:** Commit `feat(migration): Home banner and migration box`.

### Task 6: Real-rclone integration test

**Files:** Create `tests/MigrationIntegration.Tests.ps1`

Same isolation as `tests/TreeIntegration.Tests.ps1`. Build the old layout in the throwaway cloud: a plain folder at
`PC-Mirror/C-Users/Docs` (PC folder `...\pc\C\Users\Someone\Docs`, Remote `C-Users/Docs`, files + one cloud-only file);
encrypted folders `Enc1` and `Enc2` written through the old crypt remote (`private:` over `pikpak:PC-Private`), one
nested under a plain parent; an unconnected encrypted folder `Old` in `PC-Private`.

- [ ] **Step 1: Write the test:** run `Invoke-MirrorMigration` with `Old = 'keep'`; assert every folder at its tree
  place (encrypted ones readable through the new override remote with the same files), `_unconnected/<enc Old>`
  present, `PC-Private` kept with no directories and only the backup file (readable through `private:`), config `Layout = 'tree'` and derived Remote; then `Invoke-MirrorRun` once: no
  re-upload (cloud-only file still present; transferred bytes only ID/marker files), regions resynced,
  `ResyncPending` cleared, and (amendment D) every set-up folder's `.pikpak-id` on the PC holds its config Id
  (lower-cased) with `set:true`. Second test: interrupt after the first move (mock a failure on the second moveto), re-run,
  completes without moving the first again.
- [ ] **Step 2:** Run `-Filter MigrationIntegration`; PASS (fix the engine, not the test). Full suite PASS.
- [ ] **Step 3:** Commit `test(migration): end to end with real rclone`.

### After the plan (not a task): live migration

The controller stops and asks the owner before migrating the live account. With approval: run the dev build on the
live config, open the box, read the preview (expected: the 4 moves listed under *Facts*), run it, then check
`rclone lsd pikpak:PC-Mirror/D`, the Pictures folder and the Documents place, and that the next sync uploads only ID
files.
