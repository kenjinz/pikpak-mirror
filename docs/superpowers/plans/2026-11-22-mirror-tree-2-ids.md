# Mirror Tree, Part 2: IDs and Reconcile — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Every directory of a synced region carries an ID file, and before syncing, the run moves PikPak
folders (server-side) so a folder moved, re-parented or re-added on the PC is never uploaded twice.

**Architecture:** A new `scripts/lib/IdFile.ps1` reads and writes the per-directory `.pikpak-id` file. A new
`scripts/lib/Reconcile.ps1` lists each region's PC directories through rclone (respecting the region's
filters), ensures IDs, compares them with a PC-side index (`<StateDir>\id-index.json`: ID → PC path + which
segments were encrypted), plans moves top-down, and executes them with `rclone moveto` on the plain remote.
The index is updated after each successful region sync. PikPak is searched only for IDs the index has never
seen.

**Tech Stack:** Windows PowerShell 5.1, Pester 5.7.1, rclone v1.75.2.

**Spec:** `docs/superpowers/specs/2026-11-22-mirror-tree-design.md` (sections *ID files in every directory*,
*Reconcile step*). Part 1 decisions and carry-over: `docs/superpowers/notes/2026-11-22-mirror-tree-part1-carryover.md`.

## Global Constraints

- Windows PowerShell 5.1 compatible: no `??`, `?:`, `&&`, `-AsHashtable`. Paths compared through
  `ConvertTo-PrefixKey` with ordinal comparison; encrypted names through ordinal (case-sensitive) tables.
- Tests: Pester 5.7.1 via `powershell -NoProfile -ExecutionPolicy Bypass -File tests\run.ps1 [-Filter <name>]`
  (filter matches Describe/It full names); all suites green at every commit.
- rclone v1.75.2; never `--checksum`; never `--crypt-strict-names`; the key never on a command line
  (encrypted places use `private,remote='<remote>:<path>':<leaf>`).
- ID file: name `.pikpak-id`, body exactly `{"id":"<GUID>","kind":"pair|private","set":true|false}` (UTF-8
  without BOM, no paths), Hidden attribute on the PC. A set-up folder's ID equals its config `Id`.
- The existing top markers (`.pikpak-sync.json`, `.pikpak-encrypted.json`) are untouched by this plan.
- Never move onto a PikPak place that exists. A move failure skips the affected regions with an issue; nothing
  is deleted by reconcile.
- Reconcile never handles a kind change (plain ↔ encrypted): no move, no delete.
- No new PikPak requests in a normal run (fast path). Moves cost 3 requests each (check source, check target,
  moveto); a full PikPak search happens only for IDs the index has never seen.
- Real-rclone tests isolate `RCLONE_CONFIG` in `$TestDrive` (as `tests/TreeIntegration.Tests.ps1` does) and
  never touch the user's config; live PikPak tests use files ≤ 1 MB.

## Review Focus

1. **A folder copied on the PC** (two directories with the same ID) — the copy at the indexed place keeps the
   ID, the other copy and its subdirectories get new IDs; never two PC directories mapped to one PikPak place
   (Task 4).
2. **A move whose target already exists in PikPak** (a different folder created there meanwhile) — no move, issue
   `folder-identity-mismatch`, affected regions skipped (Task 7).
3. **Case-only rename on the PC** (`photos` → `Photos`) — moved via a temporary name, ends with the new spelling
   (Task 7).
4. **Index pointing at a place that no longer exists in PikPak** (deleted by hand) — the move is dropped, the
   index entry removed, the region uploads normally (Task 7).
5. **A directory the region's filters exclude** (global `- node_modules/**`, nested region, stopped folder) —
   gets no ID file and no index entry (Task 2).

---

## File Structure

- Create `scripts/lib/IdFile.ps1` — `.pikpak-id` read/write on the PC.
- Create `scripts/lib/Reconcile.ps1` — region directory listing, ID assignment, index store, planning, PikPak
  search, move execution.
- Modify `scripts/lib/_load.ps1` — load both after `Tree.ps1`.
- Modify `scripts/lib/Run.ps1` — reconcile pre-pass, forced resync of affected regions, index update after
  success, run summary.
- Modify `scripts/lib/Backup.ps1`, `scripts/lib/GuiActions.ps1` — privacy gates from Part 1.
- Tests: create `tests/IdFile.Tests.ps1`, `tests/Reconcile.Tests.ps1`, `tests/ReconcileIntegration.Tests.ps1`;
  modify `tests/Run.Tests.ps1`, `tests/Backup.Tests.ps1`, `tests/GuiAction.Tests.ps1`.

---

### Task 1: ID file

**Files:** Create `scripts/lib/IdFile.ps1`; Modify `scripts/lib/_load.ps1`; Test `tests/IdFile.Tests.ps1`

**Interfaces — Produces:**
- `Get-DirectoryIdFileName` → `'.pikpak-id'`.
- `Read-DirectoryId -Path <dir>` → `@{ Id; Kind; Set }`, or `$null` when the file is missing, unreadable, not
  JSON, or `id` is not a GUID (`Test-FolderId`).
- `Write-DirectoryId -Path <dir> -Id <guid> -Kind 'pair'|'private' -Set <bool>` → `$true` when written,
  `$false` when the file already held exactly that body (only Hidden re-set). Write via `<file>.tmp` then
  replace (same pattern as `Write-FolderMarker`, scripts/lib/Marker.ps1:83). Overwrites a different body.

- [ ] **Step 1: Write failing tests:**

```powershell
It 'writes the exact body, hidden' {
    $d = New-Item -ItemType Directory (Join-Path $TestDrive 'a') ; $id = [guid]::NewGuid().ToString('D')
    Write-DirectoryId -Path $d.FullName -Id $id -Kind 'private' -Set $true | Should -BeTrue
    $f = Join-Path $d.FullName '.pikpak-id'
    [IO.File]::ReadAllText($f) | Should -BeExactly ('{"id":"' + $id + '","kind":"private","set":true}')
    ([IO.File]::GetAttributes($f) -band [IO.FileAttributes]::Hidden) | Should -Be ([IO.FileAttributes]::Hidden)
}
It 'returns $false and keeps the file when the body is unchanged' { <# write twice; second returns $false #> }
It 'reads back Id, Kind, Set' { <# Read-DirectoryId returns the three values #> }
It 'returns $null for a missing, garbage or non-GUID file' { <# three cases #> }
```

- [ ] **Step 2:** Run `-Filter IdFile`; expected FAIL. **Step 3:** Implement; add `'IdFile.ps1'` then
  `'Reconcile.ps1'` after `'Tree.ps1'` in `_load.ps1` (Reconcile.ps1 may not exist yet; `_load` skips missing
  files). **Step 4:** Run `-Filter IdFile`; PASS. Full suite; PASS.
- [ ] **Step 5:** Commit `feat(ids): per-directory .pikpak-id file`.

### Task 2: Region directory listing

**Files:** Create `scripts/lib/Reconcile.ps1`; Test `tests/Reconcile.Tests.ps1`

**Interfaces — Consumes:** `Update-FolderFilterFile -Config -Folder` (Run.ps1) → `@{ Path; ... }`; region
items from `Get-SyncRegions` (keys `Kind`, `Local`, `StateKey`, `Excludes`). **Produces:**
`Get-RegionDirectories -Region <region> -FilterFile <path>` → relative directory paths (`'\'`-joined, `''`
for the region root first, then the rest sorted parent-before-child, OrdinalIgnoreCase). Runs
`Invoke-RcloneOutput -Arguments @('lsf', '-R', '--dirs-only', '--filter-from', <FilterFile>, <Local>)`, plus
`'--exclude-if-present', '.pikpak-encrypted.json'` for a pair region; output lines end in `/`. Throws
`dir-list-failed: <detail>` on a non-zero exit.

- [ ] **Step 1: Write failing tests** with real local folders and real rclone (local paths need no remote
  config; still set `$env:RCLONE_CONFIG` to an empty file in `$TestDrive` for the Describe and restore it):
  region root with `a\b`, `node_modules\x`, nested excluded `E`; filter file `- /E/**` and `- node_modules/**`.
  Assert the result is exactly `@('', 'a', 'a\b')`. A pair region whose child `S` holds `.pikpak-encrypted.json`
  does not list `S`.
- [ ] **Step 2:** Run `-Filter Reconcile`; FAIL. **Step 3:** Implement. **Step 4:** PASS; full suite PASS.
- [ ] **Step 5:** Commit `feat(ids): list a region's directories through its filters`.

### Task 3: ID index and places

**Files:** Modify `scripts/lib/Reconcile.ps1`; Test `tests/Reconcile.Tests.ps1`

**Interfaces — Consumes:** `Get-PlaceSegments -Config -Path` (Tree.ps1: `@{ Name; Encrypted }` per segment,
drive first, never encrypted), `ConvertTo-EncryptedNames`, `Join-RemotePath`. **Produces:**
- `Get-IdIndex -Config` → ordinal hashtable ID → `@{ Path = <PC path>; Flags = <string of '0'/'1', one per
  segment after the drive>; Kind = 'pair'|'private' }`, read from `<StateDir>\id-index.json`; empty table
  when the file is missing or unreadable (logged with `Write-MirrorLog`).
- `Save-IdIndex -Config -Index` (write `.tmp` then replace).
- `Get-PlaceFlags -Config -Path` → flags string from `Get-PlaceSegments`.
- `ConvertTo-RawPlace -Config -Path -Flags` → `'<Remote>:<MirrorRoot>/<drive>/<seg>/...'` with each segment
  whose flag is `'1'` replaced by its encrypted name (one `ConvertTo-EncryptedNames` call for all of them;
  its `crypt-names-failed` throw propagates). Segments are spelled from `Path` as given.

- [ ] **Step 1: Write failing tests:** round-trip `Save-IdIndex`/`Get-IdIndex`; corrupt file → empty table, no
  throw; `Get-PlaceFlags` for `D:\Parent\E\B` with `E` private, `P`/`B` pairs → `'010'`;
  `ConvertTo-RawPlace` with mocked cryptdecode (`"E `t enc-E"`) → `'pikpak:PC-Mirror/D/Parent/enc-E/B'`; flags
  of all `0` make no rclone call.
- [ ] **Step 2:** FAIL. **Step 3:** Implement. **Step 4:** PASS; full suite PASS.
- [ ] **Step 5:** Commit `feat(ids): PC-side ID index and raw PikPak places`.

### Task 4: Ensure IDs, duplicates

**Files:** Modify `scripts/lib/Reconcile.ps1`; Test `tests/Reconcile.Tests.ps1`

**Interfaces — Consumes:** Tasks 1–3; `New-FolderId`. **Produces:**
`Update-RegionDirectoryIds -Config -Region -Directories <string[]> -Index <hashtable>` →
`@{ Dirs = @(@{ Rel; Path; Id; Kind; Set; Flags; New = <bool> }); Problems = @(@{ Path; Id; Message }) }`.
- `Kind` = the region's kind; `Set` = `$true` only for the region root. The root's ID is the config entry's
  `Id` when present (an existing different ID file is rewritten to it); other directories keep the ID in
  their file, or get `New-FolderId` (written, `New = $true`).
- **Duplicates within the PC listing of all regions of the run** (an ID seen at two PC paths; the caller passes
  the run-wide seen-table through `-Seen`, an ordinal hashtable ID → path, updated by the function): the
  directory whose `Path` equals `Index[Id].Path` (OrdinalIgnoreCase) keeps the ID; every other directory with
  that ID gets a new ID (rewritten), and so do the directories under it in the same call. When neither path
  matches the index (or the ID is not indexed), the first directory in listing order keeps it and later ones
  get new IDs, **except** when both carry the ID from before this run and the index has it at a third path: then
  add one Problem for the top-most duplicated directory (`Message = 'Two folders carry the same ID: <a> and <b>.
  Open PikPak Sync to choose.'`) and leave both untouched.

- [ ] **Step 1: Write failing tests** (real folders, no rclone): new directories get IDs and `New`; the root
  takes the config `Id`; a copied folder `a2` (same IDs as `a`, index has `a`) → `a` keeps its IDs, `a2` and its
  children get new ones; both copies unindexed → first keeps, second renewed; index at a third path → one
  Problem for the top-most directory, files untouched.
- [ ] **Step 2:** FAIL. **Step 3:** Implement `-Seen` as a mandatory ordinal hashtable parameter. **Step 4:**
  PASS; full suite PASS.
- [ ] **Step 5:** Commit `feat(ids): ensure directory IDs, settle copied folders`.

### Task 5: Reconcile plan

**Files:** Modify `scripts/lib/Reconcile.ps1`; Test `tests/Reconcile.Tests.ps1`

**Interfaces — Produces:** `Get-ReconcilePlan -Dirs <Update-RegionDirectoryIds .Dirs, all regions> -Index`
→ `@{ Moves = @(@{ Id; FromPath; FromFlags; ToPath; ToFlags; CaseOnly = <bool> }); Unknown = @(<Id>) }`. Pure.
- For each directory in parent-before-child order whose ID is indexed: skip when `Index.Path` equals `Path`
  (ordinal, case-sensitive) and flags are equal; skip when the index entry's `Kind` differs (kind change);
  skip when an ancestor already moved and the move explains this directory (its index path is under the
  moved ancestor's `FromPath` with the same relative tail); else a move. `CaseOnly` when the paths are equal
  OrdinalIgnoreCase.
- `Unknown`: IDs of directories that are not `New` and not indexed.

- [ ] **Step 1: Write failing tests:** unchanged tree → no moves; `D:\P\a` moved to `D:\P\x\a` → one move;
  parent and child moved together → only the parent move; kind changed → no move; case-only → `CaseOnly`;
  pre-existing unindexed ID → in `Unknown`; new directories → neither.
- [ ] **Step 2:** FAIL. **Step 3:** Implement. **Step 4:** PASS; full suite PASS.
- [ ] **Step 5:** Commit `feat(ids): plan PikPak moves from the PC tree`.

### Task 6: Search PikPak for unknown IDs

**Files:** Modify `scripts/lib/Reconcile.ps1`; Test `tests/Reconcile.Tests.ps1`

**Interfaces — Produces:** `Find-RemoteDirectoryIds -Config -Ids <string[]> -LogFile` → ordinal hashtable
ID → `@{ Path; Flags; Kind }` (the same shape as index entries) for the IDs found.
- One `Invoke-RcloneOutput -Arguments @('lsf', '-R', '--files-only', '--include', '**/.pikpak-id',
  '--include', '**/<enc(.pikpak-id)>', '<Remote>:<MirrorRoot>')` (the encrypted include only when an encrypted
  name is available via `ConvertTo-EncryptedNames`; a failure there leaves it out and is logged).
- For each found file: raw segments → decrypt the segments that are not readable with one `rclone cryptdecode
  private: <segments...>` call (a segment that fails to decrypt is plain); rebuild the PC path from the drive
  segment (`D/...` → `D:\...`) and the flags; read the body with `rclone cat` on the plain remote for a plain
  ID file, or on `private,remote='<Remote>:<raw parent>':.pikpak-id` for an encrypted one; keep only bodies
  whose `id` is in `-Ids`. Stop reading once every requested ID is found.
- Throws `id-search-failed: <detail>` when the listing fails.

- [ ] **Step 1: Write failing tests** with mocked `Invoke-RcloneOutput` (listing, cryptdecode, cat answers):
  a plain ID file and an encrypted one are both found with correct Path/Flags/Kind; unrequested IDs are not
  read after all requested ones were found; listing failure throws `id-search-failed`.
- [ ] **Step 2:** FAIL. **Step 3:** Implement. **Step 4:** PASS; full suite PASS.
- [ ] **Step 5:** Commit `feat(ids): find unknown IDs in PikPak`.

### Task 7: Move executor

**Files:** Modify `scripts/lib/Reconcile.ps1`; Test `tests/Reconcile.Tests.ps1`

**Interfaces — Produces:** `Invoke-ReconcileMoves -Config -Plan -Index -LogFile` →
`@{ Moved = @(<move>); Failed = @(@{ Move; Kind; Message }); Dropped = @(<move>) }`; updates `-Index` in place.
- For each move: `From = ConvertTo-RawPlace From*`, `To = ConvertTo-RawPlace To*`.
  1. `rclone lsf <From> --max-depth 1` fails with "not found" (exit 3) → **Dropped**: remove the index entry
     (and entries under it); no issue.
  2. `rclone lsf <To> --max-depth 1` exit 0 → **Failed** with Kind `folder-identity-mismatch`, Message
     `PikPak already has a folder at <ToPath>; it was not replaced. Open PikPak Sync to sort it out.`
  3. Else `rclone moveto <From> <To>` (for `CaseOnly`: first to `<To>.pikpak-move-<8 hex>`, then to `<To>`).
     Non-zero → **Failed**, Kind `move-failed`, Message with the log path.
  4. On success, rewrite every index entry whose Path is `FromPath` or under it to the new path and flags.
- Raw places never use the crypt remote (encrypted segments are moved by their encrypted names).

- [ ] **Step 1: Write failing tests** with mocked `Invoke-RcloneOutput`/`Invoke-Rclone`: success rewrites the
  index subtree; target exists → `folder-identity-mismatch`, no moveto; source missing → Dropped, entry gone;
  case-only uses two moveto calls via the temp name; moveto failure → `move-failed`.
- [ ] **Step 2:** FAIL. **Step 3:** Implement. **Step 4:** PASS; full suite PASS.
- [ ] **Step 5:** Commit `feat(ids): move PikPak folders server-side`.

### Task 8: Run integration

**Files:** Modify `scripts/lib/Run.ps1:400-640`; Test `tests/Run.Tests.ps1`

**Produces:** inside `Invoke-MirrorRun`, after the layout gate and `Set-RegionEncryptedMarker`, before the
bisync loop:
1. Load the index (`Get-IdIndex`). For each region that is not Paused and has no `CryptError`/`PlaceError`
   (in loop order): `Update-FolderFilterFile`, `Get-RegionDirectories`, `Update-RegionDirectoryIds` with one
   run-wide `-Seen`. A `dir-list-failed`/`crypt-names-failed` throw skips that region (issue with that kind,
   no bisync this run).
2. `Get-ReconcilePlan` over all collected dirs. When `Unknown` is not empty: `Find-RemoteDirectoryIds` for
   them, merge results into the index, plan again. An `id-search-failed` throw: log it, carry on without
   those IDs (they upload as new; issue kind `id-search-failed` once).
3. `Invoke-ReconcileMoves`. Regions containing a Failed move's `ToPath` or `FromPath` are skipped this run
   (issue with the failure's Kind and Message). Regions containing a Moved/Dropped move's `ToPath` or
   `FromPath` get a forced resync this run (added to the `$forced` decision like `-ForceResync`).
   Problems from Task 4 skip their regions with issue kind `folder-duplicate-id`.
4. After a region's bisync exits 0: set index entries for every dir of that region
   (`Id → @{ Path; Flags; Kind }`); `Save-IdIndex` once at the end of the run (in the existing `finally`).
5. When anything moved, log and add to the run result `Moved = <count>`; the toast/summary text
   `Moved <n> folder(s) in PikPak to match your PC.` (follow how the run reports other summary lines).
- `-OnlyFolders` runs reconcile only for the listed regions.

- [ ] **Step 1: Write failing tests** (mocks as in existing Run tests): unchanged tree → no `moveto`, no
  PikPak `lsf`; a moved subdirectory → one `moveto` before any bisync, that region resyncs; failed move →
  region skipped with issue, others sync; duplicate problem → `folder-duplicate-id`; index saved with the
  region's dirs after a successful bisync and not after a failed one.
- [ ] **Step 2:** FAIL. **Step 3:** Implement. **Step 4:** PASS; full suite PASS.
- [ ] **Step 5:** Commit `feat(ids): reconcile before syncing; index after success`.

### Task 9: Privacy gates from Part 1

**Files:** Modify `scripts/lib/Backup.ps1:124-182`, `scripts/lib/GuiActions.ps1:1237-1244`; Test
`tests/Backup.Tests.ps1`, `tests/GuiAction.Tests.ps1`

**Produces:**
- `ConvertTo-BackupDocuments`: a pair whose `Local` is inside a `PrivatePaths` entry (prefix key, ordinal) is
  left out of the readable document and stored in the encrypted document under `Pairs` (same entry shape).
  `New-RestoreConfig` / `ConvertFrom-BackupText` merge those pairs back into `Pairs` on restore.
- `Write-GuiEntryMarker` passes `InEncrypted` computed from the config (`Get-PlaceSegments` of the folder's
  parent has an encrypted segment), so `Get-MarkerLastPath` leaves `lastPath` out.

- [ ] **Step 1: Write failing tests:** readable backup of a config with pair `D:\P\E\B` inside private
  `D:\P\E` contains no `B` and no string `\E\`; encrypted document holds it; restore of both documents gives
  the pair back; GUI marker for that pair has no `lastPath`.
- [ ] **Step 2:** FAIL. **Step 3:** Implement. **Step 4:** PASS; full suite PASS.
- [ ] **Step 5:** Commit `fix(privacy): no encrypted-folder names in readable backup or markers`.

### Task 10: Real-rclone integration test

**Files:** Create `tests/ReconcileIntegration.Tests.ps1`

Same isolation as `tests/TreeIntegration.Tests.ps1` (throwaway `RCLONE_CONFIG`, alias `pikpak` over
`$TestDrive\cloud`, crypt `private`, 8.3 short root with the same skip rule, toasts mocked).

- [ ] **Step 1: Write the test:** Parent (pair) with `a\f1.txt`, `a\sub\f2.txt`; E (private) with `x\e.txt`.
  Run 1 syncs. Then on the PC move `Parent\a` → `Parent\n\a` and `E\x` → `E\y\x`. Run 2. Assert in the cloud:
  old places gone, new places hold the files; the cloud file `f1.txt` keeps its run-1 modification time (it
  was moved, not uploaded again); run 2 transferred bytes are only the ID/marker files (≤ 4 KiB). Then copy
  `Parent\n\a` to `Parent\a2` on the PC, run 3: `a2` has IDs different from `a`, both exist in the cloud.
  Then case-rename `Parent\n` → `Parent\N`, run 4: the cloud shows `N` and no `n`.
- [ ] **Step 2:** Run `-Filter ReconcileIntegration`; PASS (fix the engine, not the test). Full suite PASS.
- [ ] **Step 3:** Commit `test(ids): moves, copies and case renames end to end`.
