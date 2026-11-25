# Mirror Tree, Part 4a: Fix What Broke After Migration — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Every app feature that still looks for encrypted folders directly in `PC-Private` (Settings > Encryption >
**Show** with Reconnect / Download a copy / Delete, setup without a backup, "Get back a deleted file", the PikPak-name
tooltip, the conversion text) works on the migrated tree, and setup warns before it writes the tree layout over an
account that still holds old-layout folders.

**Architecture:** One engine search, `Find-RemoteEncryptedFolders` (Backup.ps1), finds encrypted folders anywhere in
`PC-Mirror` by their top marker under its encrypted name (one `lsf -R`, the trick of Part 1 R11 and Part 2's ID
search), plus the folders directly in `PC-Mirror/_unconnected`; it reads each marker through a crypt remote rooted at
the folder itself and decodes the path segments in batches. Every GUI action identifies a folder by its **raw path**
(the path below `MirrorRoot` exactly as PikPak spells it, scrambled segments included) and re-checks it against a fresh
search before acting. Decrypted names go to the app only, never to a log or a notification.

**Tech Stack:** Windows PowerShell 5.1, Pester 5.7.1, rclone v1.75.2, plain-JS UI in `gui/ui`, Tauri bridge
(`gui/src-tauri/src/bridge.rs`).

**Spec:** `docs/superpowers/specs/2026-11-25-mirror-tree-part4-scope.md` (section *4a*), binding design
`docs/superpowers/specs/2026-11-22-mirror-tree-design.md`. Background: the three carry-over notes in
`docs/superpowers/notes/` (Part 1 R11, Part 2 R7/R15, Part 3 "Carry to Part 4") and `docs/HANDOFF.md` (known limit).

## How it works today (read before any task)

- `private.remoteList` / `private.download` / `private.deleteRemote` (`GuiActions.ps1` ~1955-2095) list
  `lsf private: --dirs-only`, i.e. folders directly in `PC-Private`. After migration that is empty (only the encrypted
  backup file), so **Show** lists nothing; download copies `private:<Name>`, delete purges `private:<Name>`. Both log the
  decrypted name. Rows are keyed by `name`.
- Reconnect (`settings.js` `reconnectRemote`) calls `folders.add {path, encrypted, name, id}`. The new entry's place
  follows its PC path; the PikPak copy is moved only if reconcile later finds its `.pikpak-id`, which folders kept in
  `PC-Mirror/_unconnected` by the migration do not have (they were never synced by the Part 2 engine).
- `Get-GuiEncryptedRestoreList` (`GuiBackup.ps1`, used by `setup.usekey` / `private.usekey`) falls back, without a
  usable encrypted backup, to the same `PC-Private` listing: setup without a backup finds no encrypted folder. Its rows
  give `restore.js` the size place `private:<name>`, wrong on the tree.
- `setup.scan` (`Find-RemoteSyncedFolders`, plain markers only) feeds a restore that `New-GuiRestoreSetupConfig` writes
  **without** `Layout` (old layout) because the scan sends no settings: on a tree account the migration box would then
  try to move encrypted folders out of `PC-Private` and stop.
- Setup without a restore writes `Layout = 'tree'` (`New-GuiSetupConfig`) with no look at PikPak.
- `holding.list` still lists `private:_holding`; `holding.restore` accepts `Source = 'private'`.
- `private.pikpakNames` answers `'PC-Private/' + enc(Name)`; `Get-ConversionCopyPlace` (`Convert.ps1:138`) says "under
  PC-Private".
- Engine pieces reused: `ConvertTo-EncryptedNames` (Tree.ps1, cached `cryptdecode --reverse`), `Get-TreeEntries` /
  `Get-TreePlaceSegments` / `Get-PlaceSegments`, the forward decode loop inside `Find-RemoteDirectoryIds`
  (Reconcile.ps1 ~688-708), `ConvertTo-RemoteMarkerResult` (Marker.ps1), `Test-MigrationPlace` /
  `Invoke-MigrationVerifiedMove` / `Get-MigrationLogArgs` (Migration.ps1), `New-PurgeArgs` (RcloneArgs.ps1).

## Decisions (controller; the owner may revisit)

- D1. A found folder's identity across calls is its **raw path** (`D/Projects/<scrambled>`, relative to `MirrorRoot`).
  Download, delete and reconnect accept only a raw path that a fresh search returns (a stale list fails `not-found`).
- D2. Only the **outermost** encrypted folder of a chain is listed; one found inside another is covered by the outer
  row. Encrypted folders without a top marker are found only when they sit directly in `PC-Mirror/_unconnected`.
- D3. Delete purges the scrambled directory through the plain remote (`pikpak:PC-Mirror/<raw path>`), so the purge
  target is checked by `New-PurgeArgs` like any plain path. Download reads through `private,remote='<plain place of the
  folder itself>':` so neither the command line nor the log holds the decrypted name.
- D4. A downloaded copy leaves out every `.pikpak-id` (a copy must not look like the same folder if it is added later).
- D5. On an old-layout config (no `Layout = 'tree'`) the Settings list, download, delete and reconnect are refused with
  "Reorganise first" (the Home box does that); the tooltip names nothing.
- D6. **Reconnect** becomes its own action, `private.reconnect`: when the folder's place for the chosen PC path differs
  from where it sits, it is moved server-side (verified like a migration move, never onto a place that exists) before
  the entry is saved. This is what makes `_unconnected` folders reconnectable without a second upload.
- D7. The setup restore lists (`setup.usekey` without a usable encrypted backup) show encrypted folders at tree places
  but **not** those in `_unconnected` (a restore does not move them; Settings > Show > Reconnect does).
- D8. A scan restore (no backup) on an account whose found folders are all at tree places, and whose `PC-Private` holds
  no folder, is written with `Layout = 'tree'`; otherwise it stays old layout as today.
- D9. The old-layout warning in setup is shown by the app before Choose folders goes on; `setup.finish` does not
  re-check (one PikPak scan, asked once).
- D10. "Get back a deleted file" says where encrypted files deleted on the PC are (PikPak's trash) through the envelope's
  quiet note (`warning`), shown only when the config has an encrypted folder.
- Accepted limits (written into `docs/HANDOFF.md` by Task 6): an account whose `PC-Private` has lost the encrypted
  backup file is not asked for the key in setup (discover counts `PC-Private` entries); plain folders set up inside an
  encrypted folder are not part of a downloaded copy (crypt skips readable names); `Get-GuiFreePrivateName` still lists
  `PC-Private` (harmless: names are labels; 4d).

## Global Constraints

- Every script runs on **Windows PowerShell 5.1**: no `?:`, `??`, `?.`, `&&`/`||`, `-AsHashtable`, or pwsh-only cmdlets.
  `.ps1` sources stay ASCII (build non-ASCII test names with `[char]` codes).
- rclone pinned to **v1.75.2**. Pester pinned to **5.7.1**. Never `--checksum`, never `--crypt-strict-names`; the key
  never on a command line (encrypted places use `private,remote='<remote>:<path>':<rest>`, quoted with
  `ConvertTo-RcloneQuoted`).
- Remote names: `pikpak` (type pikpak), `private` (type crypt over `pikpak:PC-Private`). Roots: `PC-Mirror`,
  `PC-Holding`, `PC-Private` (kept as the key's home; holds only the encrypted folder-list backup).
- Encrypted top marker: `.pikpak-encrypted.json` (`Get-FolderMarkerName -Kind 'private'`); ID file `.pikpak-id`.
- **Never put a decrypted encrypted-folder name in a log.** `Send-MirrorToast` logs its message (`Notify: ...`), so a
  notification must not hold one either. Logs name raw (scrambled) paths only.
- Functions returning arrays emit unrolled (R13); callers wrap with `@()`. Files rclone reads are UTF-8 without BOM (R12).
- Tests: `powershell -NoProfile -ExecutionPolicy Bypass -File tests\run.ps1 [-Filter X]`. Unit tests never touch the
  network or real rclone (mock `Invoke-RcloneOutput` / `Invoke-GuiRclone` / `Invoke-Rclone`). Real-rclone tests isolate
  `RCLONE_CONFIG` in `$TestDrive` exactly like `tests/TreeIntegration.Tests.ps1`. UI files: `node --check <file>`.
  Rust tables: `cargo test --manifest-path gui/src-tauri/Cargo.toml`.
- Public repo: no personal names or real user folder names in code, tests or docs; use placeholders (`Locked`, `Kept`,
  `Photos`, `D:\Parent`).
- Never start the app or a sync against the live config (a dev app re-points the scheduled task).
- Commit messages end with a blank line and `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.

## Review Focus

1. **A non-ASCII folder name** (e.g. `Nh` + `[char]0x1EA1` + `c`) must come back decrypted intact in the Settings row
   and the restore list. Pinned in Task 1's integration test.
2. **A decrypted name reaching the log or a notification** (search, download, delete, reconnect). Pinned by
   `Write-MirrorLog` / `Write-GuiLog` / `Send-MirrorToast` assertions in Tasks 1, 2 and 3.
3. **A stale Settings list** (the folder was deleted, moved or reconnected elsewhere since **Show**): download, delete
   and reconnect must fail `not-found` and change nothing. Pinned in Tasks 2 and 3.
4. **Reconnect onto a place PikPak already uses**, or a move that fails: nothing is saved, nothing overwritten. Pinned
   in Task 3.
5. **A tree account restored from the ID-file scan** must get a tree config (else the migration box tries to move the
   encrypted folders out of `PC-Private` and stops). Pinned in Task 6.

---

### Task 1: Engine — find encrypted folders at tree places

**Files:**
- Modify: `scripts/lib/Tree.ps1` (add `ConvertFrom-EncryptedNames`, `Get-RawTreePath` after `ConvertTo-EncryptedNames`)
- Modify: `scripts/lib/Reconcile.ps1` (`Find-RemoteDirectoryIds` decodes through `ConvertFrom-EncryptedNames`)
- Modify: `scripts/lib/Backup.ps1` (add `Find-RemoteEncryptedFolders` after `Find-RemoteSyncedFolders`)
- Test: `tests/Tree.Tests.ps1`, `tests/Backup.Tests.ps1`, Create `tests/EncryptedSearchIntegration.Tests.ps1`

**Interfaces:**
- Consumes: `ConvertTo-EncryptedNames -Config -Names [-LogFile]`, `Get-TreeEntries`, `Get-TreePlaceSegments`,
  `ConvertTo-RemoteMarkerResult`, `Join-RemotePath`, `ConvertTo-RcloneQuoted`, `Get-MigrationLogArgs -LogFile`.
- Produces:
  - `ConvertFrom-EncryptedNames -Config <hashtable> -Names <string[]>` → ordinal hashtable *encrypted name → plain
    name*, holding only names that decrypt. `rclone cryptdecode <PrivateRemote>: -- <names>` in calls of at most 100
    distinct names, no log file; an empty `-Names` makes no call. Exit ≠ 0 throws
    `'crypt-decode-failed: rclone cryptdecode exit code <n>'`. Not cached.
  - `Get-RawTreePath -Config <hashtable> -Path <string> [-Entries <object[]>] [-Names <hashtable>]` → `[string]` the
    folder's place below `MirrorRoot` as PikPak spells it, segments joined with `/` (`D/Parent/<enc Locked>`): the
    `Get-TreePlaceSegments` names with each encrypted one replaced by its encrypted name (from `-Names` when given, else
    `ConvertTo-EncryptedNames`). Throws `crypt-names-failed: ...` as `Get-RemotePlace` does.
  - `Find-RemoteEncryptedFolders -Config <hashtable> [-LogFile <string>]` (Config needs `Remote`, `MirrorRoot`,
    `PrivateRemote`; `StateDir` only for logging) → items, ordinal by `RawPath`:
    `@{ RawPath [string]; Parts [string[]] (drive or '_unconnected' first, then each segment decrypted where it
    decrypts); Flags [string] (one char per segment after the first, '1' = decrypted); Leaf [string]; Unconnected
    [bool]; Id [string] lower-case or $null; Label [string] marker name or $null; LastPath [string] or $null }`.
    Throws `'encrypted-search-failed: <detail>'` (detail never holds a decrypted name).

- [ ] **Step 1: Write the failing tests (Tree.Tests.ps1)** — new `Describe 'Tree: decoding and raw places'`, mocking
  `Invoke-RcloneOutput` by argument shape as `Reconcile.Tests.ps1` ~901 does (`enc-X` decodes to `X`, anything else
  answers `Failed to decrypt`; `--reverse` answers `X \t enc-X`); `$script:TreeCryptCache = $null` in `BeforeEach`.

```powershell
It 'ConvertFrom-EncryptedNames keeps only names that decrypt, in calls of at most 100' {
    $names = @('enc-A', 'plain') + @(1..150 | ForEach-Object { 'enc-s' + $_ })
    $t = ConvertFrom-EncryptedNames -Config @{ PrivateRemote = 'private' } -Names $names
    $t['enc-A'] | Should -BeExactly 'A'; $t.ContainsKey('plain') | Should -BeFalse
    @(Get-Calls 'decode').Count | Should -Be 2   # 152 names -> 100 + 52
}
It 'ConvertFrom-EncryptedNames throws crypt-decode-failed on a non-zero exit, and makes no call for no names'
It 'Get-RawTreePath spells encrypted segments with their encrypted names and plain ones as they are' {
    $cfg = @{ Remote = 'pikpak'; PrivateRemote = 'private'; MirrorRoot = 'PC-Mirror'
        Pairs = @(@{ Name = 'P'; Local = 'D:\Parent'; Remote = 'D/Parent' }, @{ Name = 'B'; Local = 'D:\Parent\Locked\B'; Remote = 'D/Parent/Locked/B' })
        PrivatePaths = @(@{ Name = 'L'; Path = 'D:\Parent\Locked' }) }
    Get-RawTreePath -Config $cfg -Path 'D:\Parent\Locked'   | Should -BeExactly 'D/Parent/enc-Locked'
    Get-RawTreePath -Config $cfg -Path 'D:\Parent\Locked\B' | Should -BeExactly 'D/Parent/enc-Locked/B'
    Get-RawTreePath -Config $cfg -Path 'D:\Parent'          | Should -BeExactly 'D/Parent'
}
It 'Get-RawTreePath makes no rclone call for a plain path, uses -Names when given, and throws crypt-names-failed when rclone fails'
```

- [ ] **Step 2: Write the failing tests (Backup.Tests.ps1)** — new `Describe 'Backup: Find-RemoteEncryptedFolders'`,
  same mock style: `lsf -R` answers `$script:Listing`, `lsf --dirs-only <...>/_unconnected` answers
  `$script:Unconnected` (exit `$script:UnconnectedExit`), `cat` answers `$script:Bodies[<target>]` (missing = exit 3),
  `cryptdecode --reverse` answers `.pikpak-encrypted.json \t enc-marker`; `Mock Write-MirrorLog { }`. Marker bodies via
  a helper writing `{"app":"pikpak-mirror","version":1,"id":..,"kind":"encrypted","name":..,"lastPath":..}`.

```powershell
It 'finds a folder by its encrypted marker and reads the marker through a crypt rooted at the folder' {
    $script:Listing = @('D/Parent/enc-Locked/enc-marker')
    $script:Bodies = @{ "private,remote='pikpak:PC-Mirror/D/Parent/enc-Locked':.pikpak-encrypted.json" = (MarkerBody $id 'Label1' 'D:\Parent\Locked') }
    $r = @(Find-RemoteEncryptedFolders -Config $cfg)
    $r.Count | Should -Be 1
    $r[0].RawPath | Should -BeExactly 'D/Parent/enc-Locked'; $r[0].Leaf | Should -BeExactly 'Locked'
    ($r[0].Parts -join '/') | Should -BeExactly 'D/Parent/Locked'; $r[0].Flags | Should -BeExactly '01'
    $r[0].Id | Should -BeExactly $id.ToLowerInvariant(); $r[0].Label | Should -Be 'Label1'; $r[0].LastPath | Should -Be 'D:\Parent\Locked'
    $r[0].Unconnected | Should -BeFalse
}
It 'lists once: lsf -R --files-only --include **/enc-marker pikpak:PC-Mirror'
It 'drops a folder found inside a found one, and never reads its marker'          # D/Parent/enc-Locked/enc-Inner/enc-marker
It 'lists a folder directly in _unconnected without a marker (Id null, Unconnected true) and one with a marker once'
It 'an invalid marker, or one whose kind is not encrypted, gives Id null and a log line naming the raw path only'
It 'skips a marker folder whose own name does not decrypt'
It 'returns nothing when PC-Mirror does not exist (lsf exit 3), and treats a missing _unconnected as empty'
It 'throws encrypted-search-failed when the marker name, the listing, a marker read or the decode fails'
It 'never logs a decrypted name' { ... Should -Invoke Write-MirrorLog -Times 0 -ParameterFilter { $Message -match 'Locked|Label1' } }
```

- [ ] **Step 3: Run to verify they fail**

Run: `powershell -NoProfile -ExecutionPolicy Bypass -File tests\run.ps1 -Filter "Tree: decoding"` and `-Filter "Find-RemoteEncryptedFolders"`
Expected: FAIL (functions not defined).

- [ ] **Step 4: Implement `ConvertFrom-EncryptedNames` and `Get-RawTreePath` in `scripts/lib/Tree.ps1`, and make
  `Find-RemoteDirectoryIds` use `ConvertFrom-EncryptedNames`** (catch `crypt-decode-failed: <x>` and rethrow
  `id-search-failed: <x>`, so its existing message `id-search-failed: rclone cryptdecode exit code <n>` is unchanged).

- [ ] **Step 5: Implement `Find-RemoteEncryptedFolders` in `scripts/lib/Backup.ps1`.** Order of work:
  1. The encrypted marker name: `ConvertTo-EncryptedNames -Names @('.pikpak-encrypted.json')`; failure → throw.
  2. `lsf -R --files-only --include ('**/' + <enc marker>) <Remote>:<MirrorRoot>` (+ `Get-MigrationLogArgs`); exit 3 →
     return nothing; other non-zero → throw. Each line ending in `/<enc marker>` names a folder (its parent path).
  3. `lsf --dirs-only <Remote>:<MirrorRoot>/_unconnected`; exit 3 = none; non-zero → throw. Each dir is a candidate
     `_unconnected/<dir>` (no marker unless step 2 also found one there).
  4. Sort candidates by segment count, then ordinal; drop a candidate under an already kept one
     (`StartsWith(kept + '/', OrdinalIgnoreCase)`).
  5. Decode every segment after the first of the kept candidates in one `ConvertFrom-EncryptedNames` call; a candidate
     whose last segment does not decode is skipped (logged with its raw path).
  6. For each kept candidate with a marker: `cat "<PrivateRemote>,remote=<quoted '<Remote>:<MirrorRoot>/<RawPath>'>:.pikpak-encrypted.json"`
     → `ConvertTo-RemoteMarkerResult`; `Failed` → throw; not found / `Invalid` / `Kind -cne 'encrypted'` → `Id`,
     `Label`, `LastPath` null (logged by raw path).
  Log lines: `Write-MirrorLog -Config $Config -Message ('Encrypted folder search: ' + ...)` inside `try { } catch { }`.

- [ ] **Step 6: Write the real-rclone test `tests/EncryptedSearchIntegration.Tests.ps1`** — copy the isolation block of
  `tests/TreeIntegration.Tests.ps1` (save/clear `RCLONE_CONFIG*`, `Assert-ThrowawayConfig`, `Invoke-TestRclone`,
  `-Skip:$script:NoRclone`, alias `pikpak` → `$TestDrive\cloud`, crypt `private` over `pikpak:PC-Private`, test password
  and salt). No bisync, so no 8.3 skip. Build with `rclone copy <local dir> "<crypt place>"`:
  - `private,remote='pikpak:PC-Mirror/D/Parent':Locked` holding a marker (kind encrypted, a fixed GUID), `a.txt`, and
    `Inner/.pikpak-encrypted.json` (nested: must be dropped);
  - `private,remote='pikpak:PC-Mirror/_unconnected':Kept` with one file and no marker;
  - `private,remote='pikpak:PC-Mirror/D/Parent':<'Nh' + [char]0x1EA1 + 'c'>` with a marker;
  - `pikpak:PC-Mirror/D/Plain/.pikpak-sync.json` (plain, must not be listed).

  `$script:Cfg = @{ Remote = 'pikpak'; PrivateRemote = 'private'; MirrorRoot = 'PC-Mirror'; StateDir = <TestDrive dir> }`
  (no `PrivatePaths`); `$script:Found = @(Find-RemoteEncryptedFolders -Config $script:Cfg)` runs once in `BeforeAll`.

```powershell
It 'finds the encrypted folders at tree places and in _unconnected, decrypted, with their IDs' {
    @($script:Found | ForEach-Object { $_.Leaf } | Sort-Object) | Should -Be (@('Kept', 'Locked', $script:Vn) | Sort-Object)
    $script:Found[-1].Leaf | Should -Be 'Kept'      # '_unconnected/...' sorts after 'D/...' (ordinal)
    ($script:Found | Where-Object Leaf -eq 'Locked').Id | Should -BeExactly $script:LockedId
    ($script:Found | Where-Object Leaf -eq 'Kept').Unconnected | Should -BeTrue
}
It 'Get-RawTreePath of the configured folder equals the raw path the search found' {
    $cfg = @{} + $script:Cfg; $cfg.Pairs = @(); $cfg.PrivatePaths = @(@{ Name = 'L'; Path = 'D:\Parent\Locked' })
    Get-RawTreePath -Config $cfg -Path 'D:\Parent\Locked' |
        Should -BeExactly (($script:Found | Where-Object Leaf -eq 'Locked').RawPath)
}
```

- [ ] **Step 7: Run the three suites and the whole suite**

Run: `powershell -NoProfile -ExecutionPolicy Bypass -File tests\run.ps1`
Expected: PASS, including the unchanged `Reconcile: Find-RemoteDirectoryIds` tests.

- [ ] **Step 8: Commit**

```bash
git add scripts/lib/Tree.ps1 scripts/lib/Reconcile.ps1 scripts/lib/Backup.ps1 tests/Tree.Tests.ps1 tests/Backup.Tests.ps1 tests/EncryptedSearchIntegration.Tests.ps1
git commit -m "feat(engine): find encrypted folders at their tree places" -m "Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

### Task 2: Settings > Encryption > Show — list, download and delete at tree places

**Files:**
- Modify: `scripts/lib/GuiActions.ps1` (~1955-2095: replace `Get-GuiRemotePrivateInfo`, `Assert-GuiRemotePrivateName`;
  rewrite `Invoke-GuiActionPrivateRemoteList`, `Invoke-GuiActionPrivateDownload`, `Invoke-GuiActionPrivateDeleteRemote`;
  keep `Get-GuiRemotePrivateNames`, Task 6 uses it)
- Modify: `scripts/lib/Marker.ps1` (`Invoke-EncryptedFolderCopy`; add `Test-RemoteRawPath`)
- Modify: `scripts/Copy-EncryptedFolder.ps1` (`-RawPath` replaces `-Name`)
- Modify: `gui/ui/settings.js` (`renderRemote`, `copyRemoteName`, `downloadRemote`, `deleteRemote`, `refreshRemote`)
- Modify: `gui/src-tauri/src/bridge.rs` (`private.download` timeout 300 s, and its table test)
- Test: `tests/GuiAction.Tests.ps1` (replace Context `'private.remoteList, private.download and private.deleteRemote'`
  and the download tests of Context `'I3: download target'`), `tests/Marker.Tests.ps1` (`Describe 'Invoke-EncryptedFolderCopy'`)

**Interfaces:**
- Consumes: `Find-RemoteEncryptedFolders`, `Get-RawTreePath`, `ConvertTo-EncryptedNames` (Task 1);
  `Get-GuiMigrationLogFile -Ctx -Label`, `New-PurgeArgs`, `Get-DownloadTargetProblem`.
- Produces:
  - `Test-RemoteRawPath -RawPath <string>` → `[bool]`: not empty; split on `/`, every segment non-empty, not `.`/`..`,
    no outer spaces, none of `\ : * ? " < > |`.
  - `Assert-GuiTreeLayout -Ctx` → throws `refused` "Your PikPak folders still have the old layout. Reorganise them
    first (the box on Home), then try again." unless `[string]$Ctx.Config['Layout'] -ceq 'tree'`.
  - `Get-GuiRemoteEncryptedRows -Ctx <hashtable>` → `@(@{ Found = <Find item>; Connected = <Get-SyncFolders item or
    $null> })` (unrolled). Connected: the configured encrypted folder whose `Get-RawTreePath` equals `RawPath`
    (OrdinalIgnoreCase), else the one whose `Id` equals the marker's (`Find-GuiFolderById`). All encrypted names are
    fetched in one `ConvertTo-EncryptedNames` call first. A failed search or name lookup → `remote-failed` "Your
    encrypted folders in PikPak couldn't be listed. Try again." (log line: the exception message, which holds no
    decrypted name). Log file: `Get-GuiMigrationLogFile -Ctx $Ctx -Label 'encrypted-search'`.
  - `Get-GuiRemoteEncryptedRow -Ctx <hashtable> -RawPath <string>` → the row whose `Found.RawPath -ceq RawPath`; throws
    `bad-request` "That isn't an encrypted folder in PikPak." for a bad raw path, `not-found` "That encrypted folder is
    no longer in PikPak. Press Show again." when absent.
  - `Format-GuiEncryptedPlace -MirrorRoot <string> -Parts <string[]> -Flags <string>` → `'PC-Mirror/D/Parent/<encrypted: Locked>'`
    (each decrypted segment written `<encrypted: X>`).
  - `private.remoteList` → `@{ folders = @(@{ name (Leaf); label (Label or Leaf); rawPath; place
    (Format-GuiEncryptedPlace); pikpak ('<MirrorRoot>/<RawPath>'); bytes (rclone size --json of
    '<Remote>:<MirrorRoot>/<RawPath>', $null when unknown); id; connectedTo (Local or $null); paused; unconnected }) }`.
  - `private.download` args `{ rawPath, path }`; `private.deleteRemote` args `{ rawPath }`.
  - `Invoke-EncryptedFolderCopy -Config -RawPath <string> -Target <string> -Now` → same result shape; source
    `"<PrivateRemote>,remote=<ConvertTo-RcloneQuoted '<Remote>:<MirrorRoot>/<RawPath>'>:"`; excludes
    `/.pikpak-encrypted.json`, `/RCLONE_TEST`, `.pikpak-id`; log label `download-encrypted`; messages name the target
    only ("The encrypted folder is downloaded to {0}.", "Downloading the encrypted folder has to wait: a sync is
    running. Try again when it has finished.", ...).

- [ ] **Step 1: Write the failing tests (GuiAction.Tests.ps1)** — config `New-TestSetup -Private -Tree`; `Mock
  Find-RemoteEncryptedFolders` returning items built from `Get-RawTreePath`-style raw paths; `Mock ConvertTo-EncryptedNames`
  returning an ordinal table `name → 'enc-' + name`; `Mock Invoke-GuiRclone` for `listremotes` and `size`; `Mock Write-GuiLog { }`.

```powershell
It 'remoteList lists encrypted folders at their tree places: name, place, PikPak path, size, connection' {
    # Photos (configured, found at its tree place without an ID) and Kept (in _unconnected, with an ID)
    $parentPlace = Get-PlainPlace -Path $s.Root
    $f = @($r.data.folders)
    $f[0].name | Should -Be 'Photos'; $f[0].connectedTo | Should -Be $s.Photos
    $f[0].place | Should -BeExactly ('PC-Mirror/' + $parentPlace + '/<encrypted: Photos>')
    $f[0].pikpak | Should -BeExactly ('PC-Mirror/' + $parentPlace + '/enc-Photos')
    $f[1].unconnected | Should -BeTrue; $f[1].connectedTo | Should -BeNullOrEmpty; $f[1].bytes | Should -Be 5
}
It 'remoteList connects a folder by its ID when it sits at another place'
It 'remoteList on the old layout is refused and searches nothing'
It 'remoteList: a failed search is remote-failed and no log line names a decrypted folder'
It 'download starts Copy-EncryptedFolder.ps1 detached with -RawPath and logs only the raw path'
It 'download refuses a bad raw path (bad-request), one no longer in PikPak (not-found), a non-empty target, and starts nothing' {
    foreach ($bad in @('', '../x', 'a\b', '/x', 'x//y', ' x')) { ... $r.error.code | Should -Be 'bad-request' }
}
It 'deleteRemote purges pikpak:PC-Mirror/<raw path> through New-PurgeArgs and logs only the raw path'
It 'deleteRemote refuses a connected folder and one no longer in PikPak, and purges nothing'
It 'download and deleteRemote in preview start and delete nothing'
```

- [ ] **Step 2: Write the failing tests (Marker.Tests.ps1)** — rewrite `Describe 'Invoke-EncryptedFolderCopy'` on `-RawPath`:

```powershell
It 'copies through a crypt rooted at the folder itself, without the marker, RCLONE_TEST or ID files' {
    $a = <the Invoke-Rclone arguments>
    $a[1] | Should -BeExactly "private,remote='pikpak:PC-Mirror/D/Parent/enc-Locked':"
    ($a -join ' ') | Should -Match '--exclude /\.pikpak-encrypted\.json --exclude /RCLONE_TEST --exclude \.pikpak-id'
}
It 'logs and notifies with the raw path and target only'   # Write-MirrorLog / Send-MirrorToast never -match 'Locked'
It 'refuses a raw path Test-RemoteRawPath rejects'
```
  Keep the existing lock / budget / partial / target-inside-a-synced-folder cases, moved to `-RawPath`.

- [ ] **Step 3: Run to verify they fail**

Run: `powershell -NoProfile -ExecutionPolicy Bypass -File tests\run.ps1 -Filter "private.remoteList"` and `-Filter "Invoke-EncryptedFolderCopy"`
Expected: FAIL.

- [ ] **Step 4: Implement the PowerShell side** (signatures above). Download keeps today's checks in today's order
  (file/non-empty target, `Get-DownloadTargetProblem`, `Assert-GuiPrivateRemote`), then `Assert-GuiTreeLayout` and
  `Get-GuiRemoteEncryptedRow`; the detached line ends `' -RawPath ' + (ConvertTo-ProcessArgument $raw) + ' -Target ' + ...`.
  Preview: `"Would download the encrypted folder at {pikpak} to {target}: conhost.exe {line}"`. Delete: refuses a
  connected row with `"'{label}' is connected to {Local}. Stop syncing it first."` (app only), purge target
  `Join-RemotePath <Remote> @(<MirrorRoot>, <RawPath>)`, run-log label `delete-encrypted`, log lines name the target.
  `Copy-EncryptedFolder.ps1`: parameter `[Parameter(Mandatory)][string]$RawPath`; its failure text "Downloading the
  encrypted folder stopped: {0}" names no folder.

- [ ] **Step 5: Implement the UI (`gui/ui/settings.js`)** — rows keyed by `rawPath`; first line the name, a small line
  `place` + size; the name's tooltip `'In PikPak: ' + f.pikpak` (plain `title`/`data-tip`, no `pikpakTip` lookup);
  **Copy PikPak path** copies `f.pikpak` with `copyText` ("Copied {pikpak}. That is '{name}' on the PikPak website.");
  download sends `{ rawPath: f.rawPath, path }`; delete `{ rawPath: f.rawPath }`; a `not-found` answer refreshes the list.
  Reconnect stays on `folders.add` with `name: f.label` until Task 3. Remove imports that become unused.

- [ ] **Step 6: `bridge.rs`** — add `"private.download"` to the 300 s arm of `action_timeout` and an assert to
  `action_timeout_table`.

- [ ] **Step 7: Verify**

Run: `powershell -NoProfile -ExecutionPolicy Bypass -File tests\run.ps1`; `node --check gui/ui/settings.js`;
`cargo test --manifest-path gui/src-tauri/Cargo.toml`
Expected: all PASS.

- [ ] **Step 8: Commit**

```bash
git add scripts/lib/GuiActions.ps1 scripts/lib/Marker.ps1 scripts/Copy-EncryptedFolder.ps1 gui/ui/settings.js gui/src-tauri/src/bridge.rs tests/GuiAction.Tests.ps1 tests/Marker.Tests.ps1
git commit -m "fix(gui): list, download and delete encrypted folders at their tree places" -m "Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

### Task 3: Reconnect moves the folder to its tree place (`private.reconnect`)

**Files:**
- Modify: `scripts/lib/GuiActions.ps1` (add `Invoke-GuiActionPrivateReconnect` next to the Task 2 actions; route
  `'private.reconnect'` in `Invoke-GuiRequest`)
- Modify: `gui/ui/settings.js` (`reconnectRemote`), `gui/ui/bridge.js` (`PUSH_AFTER` gets `private.reconnect`)
- Modify: `gui/src-tauri/src/bridge.rs` (`private.reconnect`: write action, 300 s; both table tests)
- Test: `tests/GuiAction.Tests.ps1` (new Context `'private.reconnect'`)

**Interfaces:**
- Consumes: `Assert-GuiTreeLayout`, `Get-GuiRemoteEncryptedRow`, `Test-RemoteRawPath` (Task 2); `Get-RawTreePath`
  (Task 1); `Invoke-GuiActionFoldersAdd`; `Test-MigrationPlace -Place -LogFile`; `Invoke-MigrationVerifiedMove`.
- Produces: action `private.reconnect` args `{ rawPath, path }` → the `folders.add` result plus `moved [bool]` and
  `pikpak` (the folder's PikPak path afterwards, `'<MirrorRoot>/<raw>'`).

- [ ] **Step 1: Write the failing tests** — `New-TestSetup -Private -Tree` plus a new empty PC folder `$target`; mocks as
  Task 2 plus `Mock Invoke-RcloneOutput` answering `lsf <place> --max-depth 1` (exit 3 = free), `size --json`
  (`{"count":2,"bytes":7}`) and `moveto` (exit 0).

```powershell
It 'moves a folder from _unconnected to the place of the chosen PC folder, then saves the entry' {
    $r = Invoke-Req (New-Req 'private.reconnect' @{ rawPath = '_unconnected/enc-Kept'; path = $target }) $s.Path
    $r.data.moved | Should -BeTrue
    Should -Invoke Invoke-RcloneOutput -Times 1 -Exactly -ParameterFilter {
        $Arguments[0] -eq 'moveto' -and $Arguments[1] -eq 'pikpak:PC-Mirror/_unconnected/enc-Kept' -and $Arguments[2] -eq ('pikpak:PC-Mirror/' + $newRaw) }
    $e = @((Get-RawMirrorConfig -Path $s.Path).PrivatePaths) | Where-Object { $_.Path -eq $target }
    $e.Id | Should -Be $keptId; $e.Name | Should -Be 'KeptLabel'
}
It 'does not move a folder that already sits at the place of the chosen PC folder'
It 'refuses when PikPak already has a folder at the new place: nothing moved, nothing saved'
It 'a failed or unverified move is remote-failed and saves nothing'
It 'a refusal of the add (path already set up, label taken) comes before any move'
It 'refuses a connected folder, a raw path no longer in PikPak, a bad raw path, and the old layout'
It 'in preview moves and saves nothing and says what it would move'
It 'no log line names the decrypted folder or its label'
```

- [ ] **Step 2: Run to verify they fail** — `tests\run.ps1 -Filter "private.reconnect"` → FAIL (unknown action).

- [ ] **Step 3: Implement `Invoke-GuiActionPrivateReconnect -Ctx`**, in this order:
  1. `Assert-GuiTreeLayout`; path = `Get-GuiPathArg $Ctx 'path'`; `Assert-GuiPrivateRemote`; unless preview
     `Assert-GuiNotSyncing`; `$row = Get-GuiRemoteEncryptedRow`; `$row.Connected` → `refused` "'{label}' is already
     connected to {Local}.".
  2. `$label` = `Found.Label` when not empty, else `Found.Leaf`. Add args: `@{ path; encrypted = $true; name = $label }`
     plus `id = Found.Id` when set.
  3. Dry run: `Invoke-GuiActionFoldersAdd` on a copy of `$Ctx` with `Preview = $true` and those args (its refusals
     throw here, before anything moves). Its refusals are today's, unchanged (an encrypted folder inside a synced
     folder is still refused without `reviewed`; 4b removes the overlap refusals).
  4. New raw place: `Get-RawTreePath` against the raw config plus `@{ Path; Name = $label; Id }`. Equal to `rawPath`
     (OrdinalIgnoreCase) → no move.
  5. Otherwise, from = `Join-RemotePath <Remote> @(<MirrorRoot>, rawPath)`, to = same for the new raw place:
     `Test-MigrationPlace $to` true → `refused` "PikPak already has a folder where this folder would go ({pikpak new}).
     Nothing was changed."; preview → add "Would move the encrypted folder in PikPak from {old} to {new} (server-side;
     nothing is uploaded)." and return the dry run's answer with `moved = $false`; else
     `Invoke-MigrationVerifiedMove -Name ('encrypted folder ' + <MirrorRoot>/<rawPath>) -Key 'reconnect' -From $from
     -To $to -FromMeasure $from -ToMeasure $to -Migration @{ Measured = @{} } -SaveState { } -LogFile <run log
     'reconnect-encrypted'>`; a non-null message → `remote-failed` "The folder couldn't be moved to its place in PikPak,
     so it wasn't reconnected: {message}" (the message holds raw paths only).
  6. The real `Invoke-GuiActionFoldersAdd` with the same args; return its answer plus `moved` and `pikpak`.

- [ ] **Step 4: UI and bridge** — `reconnectRemote` calls `private.reconnect { rawPath: f.rawPath, path }`; success:
  `moved` → "'{name}' is connected to {path}. It was moved in PikPak to the place for that folder; its files sync at the
  next sync." else today's text; `not-found` refreshes the list. `bridge.js` `PUSH_AFTER` += `'private.reconnect'`.
  `bridge.rs`: `"private.reconnect"` in the 300 s arm and in `is_write_action`, asserted in both table tests.

- [ ] **Step 5: Verify** — `tests\run.ps1` PASS; `node --check gui/ui/settings.js`; `node --check gui/ui/bridge.js`;
  `cargo test --manifest-path gui/src-tauri/Cargo.toml` PASS.

- [ ] **Step 6: Commit**

```bash
git add scripts/lib/GuiActions.ps1 gui/ui/settings.js gui/ui/bridge.js gui/src-tauri/src/bridge.rs tests/GuiAction.Tests.ps1
git commit -m "feat(gui): Reconnect moves an encrypted folder to its tree place" -m "Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

### Task 4: Texts and places — PikPak names, conversion text, deleted files

**Files:**
- Modify: `scripts/lib/GuiActions.ps1` (`Invoke-GuiActionPrivatePikpakNames` ~2015; `Invoke-GuiActionHoldingList`
  ~2154; `Invoke-GuiActionHoldingRestore` ~2219)
- Modify: `scripts/lib/Convert.ps1` (`Get-ConversionCopyPlace` ~134)
- Modify: `gui/ui/pikpak-name.js` (comments: the value is `PC-Mirror/.../<scrambled>`), `docs/README.md` (*Getting
  deleted or overwritten files back*: one sentence that the screen says where encrypted files deleted on the PC are)
- Test: `tests/GuiAction.Tests.ps1` (Contexts `'private.pikpakNames'`, `'holding and keys'`), `tests/Convert.Tests.ps1`

**Interfaces:**
- Consumes: `Get-RawTreePath` (Task 1), `Get-TreeEntries`, `ConvertTo-EncryptedNames`.
- Produces:
  - `private.pikpakNames` args `{ names }` (config entry `Name`s, matched `-ceq` against `PrivatePaths`) →
    `@{ folders = @(@{ name; pikpak = '<MirrorRoot>/' + (Get-RawTreePath of the entry's Path) }) }`; a name with no entry,
    or an entry without a place (drive root), is left out; old layout → `@{ folders = @() }`; `crypt-names-failed` →
    `remote-failed` "The PikPak names of your encrypted folders couldn't be worked out." with a log line naming no folder.
  - `Get-ConversionCopyPlace -Folder` for kind `private`: `'in PikPak under PikPak/<base path>, with a scrambled name
    (only PikPak Sync can read it)'`, where `<base path>` is the quoted base of `RemotePath`
    (`^[^,]+,remote='((?:[^']|'')*)':` with `''` → `'`, remote prefix `pikpak:` dropped); no or unreadable
    `RemotePath` → `'in PikPak, with a scrambled name (only PikPak Sync can read it)'`.
  - `$script:HoldingTrashNote = "Files deleted on this PC from an encrypted folder aren't listed here: they are in PikPak's trash, under scrambled names. Restore them from the trash in the PikPak app; the next sync brings them back to this PC."`

- [ ] **Step 1: Write the failing tests**

```powershell
# Convert.Tests.ps1
It 'names the tree place of an encrypted copy, never PC-Private' {
    Get-ConversionCopyPlace -Folder @{ Kind = 'private'; RemotePath = "private,remote='pikpak:PC-Mirror/D/Parent':Locked" } |
        Should -BeExactly 'in PikPak under PikPak/PC-Mirror/D/Parent, with a scrambled name (only PikPak Sync can read it)'
    Get-ConversionCopyPlace -Folder @{ Kind = 'private'; RemotePath = "private,remote='pikpak:PC-Mirror/D/It''s':X" } |
        Should -Match "PikPak/PC-Mirror/D/It's,"
    Get-ConversionCopyPlace -Folder @{ Kind = 'private'; RemotePath = $null } |
        Should -BeExactly 'in PikPak, with a scrambled name (only PikPak Sync can read it)'
}
# GuiAction.Tests.ps1, Context 'private.pikpakNames' (rewrite; mock Invoke-RcloneOutput cryptdecode --reverse; TreeCryptCache = $null)
It 'gives each configured encrypted folder its tree path in PikPak, from one local rclone call, and logs nothing' {
    @($r.data.folders.pikpak) | Should -Be @('PC-Mirror/' + (Get-PlainPlace -Path $s.Root) + '/encP')
}
It 'leaves out a name no encrypted folder has, and answers nothing on the old layout'
It 'a failed rclone call is remote-failed, and the log names no folder'
# Context 'holding and keys' (replace the private:_holding cases)
It 'holding.list never reads private:_holding and, with encrypted folders, adds the trash note' {
    $r.warning | Should -BeExactly "Files deleted on this PC from an encrypted folder aren't listed here: they are in PikPak's trash, under scrambled names. Restore them from the trash in the PikPak app; the next sync brings them back to this PC."
    Should -Invoke Invoke-GuiRclone -Times 0 -ParameterFilter { ($RcloneArgs -join ' ') -like '*_holding*' }
}
It 'holding.list without encrypted folders adds no note'
It 'a failed PikPak listing keeps its warning and the trash note follows it'
It 'holding.restore refuses source private'   # bad-request "That file can't be restored."
```

- [ ] **Step 2: Run to verify they fail** — `-Filter "pikpakNames"`, `-Filter "holding"`, `-Filter "Get-FolderConversionPlan"` → FAIL.

- [ ] **Step 3: Implement** (signatures above). `holding.list`: drop the `private:_holding` block; after the cloud
  listing, when `@($cfg.PrivatePaths | Where-Object { $_ }).Count -gt 0`, set
  `$Ctx.Warning = ((<existing warning> + ' ' + $script:HoldingTrashNote).Trim())`. `holding.restore`: accept only
  `pc` and `cloud`. `ConvertTo-HoldingItems` stays as it is.

- [ ] **Step 4: Verify** — `tests\run.ps1` PASS; `node --check gui/ui/pikpak-name.js`;
  `grep -rn "PC-Private" gui/ui scripts/lib/Convert.ps1` shows no user-facing text.

- [ ] **Step 5: Commit**

```bash
git add scripts/lib/GuiActions.ps1 scripts/lib/Convert.ps1 gui/ui/pikpak-name.js docs/README.md tests/GuiAction.Tests.ps1 tests/Convert.Tests.ps1
git commit -m "fix(gui): show tree places for encrypted folders and point deleted encrypted files to the trash" -m "Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

### Task 5: Setup warns before the tree layout meets old-layout folders (`setup.layoutCheck`)

**Files:**
- Modify: `scripts/lib/Backup.ps1` (add `Test-OldLayoutPlace` after `Find-RemoteSyncedFolders`)
- Modify: `scripts/lib/GuiBackup.ps1` (add `Get-GuiOldLayoutInfo`, `Invoke-GuiActionSetupLayoutCheck` in *Setup with a
  restore*), `scripts/lib/GuiActions.ps1` (route `'setup.layoutCheck'`, `$needsConfig = $false`)
- Modify: `gui/ui/setup.js` (`foldersNext`, `afterSignin` reset), `gui/src-tauri/src/bridge.rs` (300 s, read action)
- Modify: `docs/RECOVERY.md` (after the *Set up from scratch instead* paragraph ~87: the warning and what to do)
- Test: `tests/Backup.Tests.ps1`, `tests/GuiAction.Tests.ps1` (Context `'setup.scan and setup.sizes'` gets the new cases)

**Interfaces:**
- Consumes: `Find-RemoteSyncedFolders`, `Get-PlainPlace`, `Get-GuiKeyRemotes`, `Get-GuiMirrorRootName`.
- Produces:
  - `Test-OldLayoutPlace -Remote <string> [-LastPath <string>]` → `[bool]`: `$true` when the first `/` segment of
    `Remote` is not a single letter, or `LastPath` is set and (`Get-PlainPlace LastPath` throws or `-cne Remote`).
    `$false` otherwise (an unknown `LastPath` with a drive-letter place cannot be told apart from the tree).
  - `Get-GuiOldLayoutInfo -Ctx <hashtable> [-Found <object[]>]` → `@{ Old [bool]; Folders [string[]] (Names of old
    synced folders, ordinal); Encrypted [bool] }`. `-Found`: `Find-RemoteSyncedFolders` items already read, else it
    reads them. `Encrypted` = `Invoke-GuiRclone lsf <Base>:PC-Private --dirs-only` lists any directory (exit 3 = none). `Old` =
    any old folder or `Encrypted`. Throws on any failed read (callers map it).
  - Action `setup.layoutCheck` → `@{ oldLayout; folders; encrypted }`; preview → `@{ oldLayout = $false; folders = @();
    encrypted = $false; preview = @('Would look in PikPak for folders an older version of PikPak Sync left there.') }`;
    a failed read → `remote-failed` "PikPak couldn't be checked for folders of an older version. Check your internet
    connection and try again."

- [ ] **Step 1: Write the failing tests**

```powershell
# Backup.Tests.ps1
It 'Test-OldLayoutPlace tells old places from tree places' {
    Test-OldLayoutPlace -Remote 'C-Users/Documents' -LastPath 'C:\Users\someone\Documents' | Should -BeTrue
    Test-OldLayoutPlace -Remote 'Documents'                                                 | Should -BeTrue
    Test-OldLayoutPlace -Remote 'D/Music' -LastPath 'D:\Music'                              | Should -BeFalse
    Test-OldLayoutPlace -Remote 'D/Music' -LastPath 'D:\Other\Music'                        | Should -BeTrue
    Test-OldLayoutPlace -Remote 'D/Parent/enc-x/B'                                          | Should -BeFalse
    Test-OldLayoutPlace -Remote 'D/Music' -LastPath '\\server\share\Music'                  | Should -BeTrue
}
# GuiAction.Tests.ps1 (mock Invoke-RcloneOutput for lsf -R / cat as the existing scan test does, Invoke-GuiRclone for lsf PC-Private)
It 'setup.layoutCheck names the old synced folders and says when PC-Private holds folders'
It 'setup.layoutCheck on a tree account answers oldLayout false'
It 'setup.layoutCheck: a failed listing is remote-failed; in preview nothing is read'
```

- [ ] **Step 2: Run to verify they fail** — `-Filter "Test-OldLayoutPlace"`, `-Filter "setup.layoutCheck"` → FAIL.

- [ ] **Step 3: Implement the PowerShell side** (signatures above).

- [ ] **Step 4: Implement `setup.js`** — `setup.layout` (cached answer, `null`; reset in `afterSignin` / a new sign-in).
  `foldersNext`, when `!restore.active()`: if `setup.layout === null` call `setup.layoutCheck` (button busy meanwhile);
  on `oldLayout` show `setup.hooks.confirmBox({ title: 'PikPak holds folders from an older version', body: [p(text)],
  ok: 'Set up anyway', cancel: 'Go back' })` with text "PikPak already holds folders from an older version of PikPak
  Sync ({up to 5 names, then 'and N more'}{', and encrypted folders' when encrypted}). A new setup doesn't use them: the
  folders you choose upload again as new copies next to them and take up your PikPak space twice. To keep using them, go
  back to Sign in and restore your folders instead."; on a failed check the same box with "PikPak couldn't be checked for
  folders from an older version of PikPak Sync. If it holds any, the folders you choose upload again next to them. Set up
  anyway?". Cancel keeps the screen; OK goes on as today (`key` or `done`). Preview mode skips the check.

- [ ] **Step 5: `bridge.rs`** — `"setup.layoutCheck"` in the 300 s arm; assert it in `action_timeout_table` and in the
  not-write list of `write_action_table`.

- [ ] **Step 6: Verify** — `tests\run.ps1` PASS; `node --check gui/ui/setup.js`; `cargo test --manifest-path gui/src-tauri/Cargo.toml` PASS.

- [ ] **Step 7: Commit**

```bash
git add scripts/lib/Backup.ps1 scripts/lib/GuiBackup.ps1 scripts/lib/GuiActions.ps1 gui/ui/setup.js gui/src-tauri/src/bridge.rs docs/RECOVERY.md tests/Backup.Tests.ps1 tests/GuiAction.Tests.ps1
git commit -m "feat(setup): warn before a new setup meets old-layout folders in PikPak" -m "Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

### Task 6: Setup without a backup finds encrypted folders at tree places

**Files:**
- Modify: `scripts/lib/GuiBackup.ps1` (`Get-GuiEncryptedRestoreList` ~71; `Invoke-GuiActionSetupScan` ~506)
- Modify: `gui/ui/restore.js` (`encRow`, `runScan`, `restoreArg`)
- Modify: `docs/RECOVERY.md` (~98-101: encrypted folders are found from their ID files with the key, except those in
  `_unconnected`, which Settings > Show > Reconnect brings back), `docs/HANDOFF.md` (lines ~26-28 and ~35-37: the 4a
  items are done; add the *Accepted limits* bullet of *Decisions*)
- Test: `tests/GuiAction.Tests.ps1` (Contexts `'setup.usekey'`, `'setup.scan and setup.sizes'`, `'setup.finish with restore'`)

**Interfaces:**
- Consumes: `Find-RemoteEncryptedFolders` (Task 1), `Get-GuiOldLayoutInfo` (Task 5), `Get-GuiRemotePrivateNames`,
  `Get-GuiRestorePathInfo`, `New-GuiRestoreSetupConfig` (unchanged: it already takes `Layout` from `settings`).
- Produces:
  - `Get-GuiEncryptedRestoreList` rows gain `place` (a `setup.sizes` place):
    - source `idfiles` (no usable encrypted backup): one row per `Find-RemoteEncryptedFolders` item that is not
      `Unconnected` — `name` = `Label` or `Leaf`, `id`, `lastPath`, `paused = $false`, `entry = $null`, `resolved`,
      `place = '<Base>:<MirrorRoot>/<RawPath>'` — then, as today, one row per folder directly in `PC-Private`
      (`place = '<Private>:<name>'`). A failed search → `remote-failed` "Your encrypted folders in PikPak couldn't be
      listed. Try again."
    - source `backup`: `place` = the place of the found folder with the same `Id`, else `'<Private>:<Name>'`. The search
      is best effort here: a failure is logged (message only) and every row gets `'<Private>:<Name>'`.
  - `setup.scan` → `@{ pairs; layout = 'old' | 'tree' }` (`'old'` when `Get-GuiOldLayoutInfo -Found <scan items>` says
    `Old`); a failure of that check → `remote-failed` as the scan's own.
  - `restore.js`: `rs.scanLayout` from `setup.scan`; `restoreArg()` sends `settings: { Layout: 'tree' }` when
    `rs.fromScan && rs.scanLayout === 'tree'`; `encRow` takes `place` from the row (`null` when absent).

- [ ] **Step 1: Write the failing tests**

```powershell
# Context 'setup.usekey'
It 'without a usable encrypted backup it lists the encrypted folders at tree places, then those left in PC-Private, never _unconnected' {
    # Mock Find-RemoteEncryptedFolders: D/Parent/enc-Locked (Label 'L1', Id, LastPath) and _unconnected/enc-Kept
    $d.source | Should -Be 'idfiles'
    @($d.folders.name) | Should -Be @('L1', 'OldOne')
    $d.folders[0].place | Should -BeExactly 'pikpak:PC-Mirror/D/Parent/enc-Locked'
    $d.folders[1].place | Should -BeExactly 'private:OldOne'
}
It 'with an encrypted backup each row gets the tree place of the folder with its ID, else private:<Name>; a failed search only loses the places'
It 'a failed search without a backup is remote-failed'
# Context 'setup.scan and setup.sizes'
It 'scan says layout tree when every found folder is at its tree place and PC-Private holds no folder'
It 'scan says layout old for an old place or a folder in PC-Private'
# Context 'setup.finish with restore'
It 'a scan restore sent with settings Layout tree is saved as a tree config with derived Remotes and the encrypted entries' {
    (Get-RawMirrorConfig -Path $cfgPath).Layout | Should -BeExactly 'tree'
    $pair.Remote | Should -BeExactly (Get-PlainPlace -Path $pair.Local)
}
```

- [ ] **Step 2: Run to verify they fail** — `-Filter "setup.usekey"`, `-Filter "setup.scan"`, `-Filter "setup.finish with restore"` → FAIL.

- [ ] **Step 3: Implement** `Get-GuiEncryptedRestoreList` and `Invoke-GuiActionSetupScan` as above. The search config:
  `@{ Remote = <Base>; MirrorRoot = (Get-GuiMirrorRootName -Ctx $Ctx); PrivateRemote = <Private>; StateDir = <Ctx.Config.StateDir or $null> }`.
  No decrypted name in a log line.

- [ ] **Step 4: Implement `restore.js`** as in Interfaces.

- [ ] **Step 5: Docs** — `docs/RECOVERY.md` and `docs/HANDOFF.md` as in Files (placeholders only).

- [ ] **Step 6: Verify** — `tests\run.ps1` PASS (whole suite); `node --check gui/ui/restore.js`.

- [ ] **Step 7: Commit**

```bash
git add scripts/lib/GuiBackup.ps1 gui/ui/restore.js docs/RECOVERY.md docs/HANDOFF.md tests/GuiAction.Tests.ps1
git commit -m "fix(setup): restore finds encrypted folders at their tree places" -m "Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

## Self-review (done while writing)

- Spec coverage (scope *4a*): Show / Reconnect / download / delete at tree places incl. `_unconnected` → Tasks 1-3;
  decrypted name + readable path → Task 2 (`name`, `place`, `pikpak`); no decrypted name in logs → Global Constraints,
  Tasks 1-3 tests; setup without a backup → Task 6 (encrypted list) and Task 1; old-layout warning → Task 5; deleted
  encrypted files → Task 4; `Convert.ps1:138`, `private.pikpakNames`, UI strings → Task 4.
- Type consistency: `RawPath`/`rawPath`, `Find-RemoteEncryptedFolders` item fields, `Get-GuiRemoteEncryptedRow`,
  `Get-GuiOldLayoutInfo` (`Old`, `Folders`, `Encrypted`) are used with the same names in every consuming task.
- Review Focus lines each have a test in the owning task (1: Task 1 integration; 2: Tasks 1-3; 3: Tasks 2-3; 4: Task 3; 5: Task 6).
