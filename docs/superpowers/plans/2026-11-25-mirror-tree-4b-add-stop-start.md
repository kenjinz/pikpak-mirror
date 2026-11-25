# Mirror Tree, Part 4b: Add a Parent Folder, Stop Sync, Start Sync — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A folder can be added anywhere in the tree (around, inside or between set-up folders of either kind), keeping
every subfolder's recorded kind; **Stop sync** marks a folder and everything set up under it `Stopped` instead of
removing it; **Start sync** / **Start sync for all subfolders** start them again with a first sync that merges and
deletes nothing; stopped folders stay visible on Home.

**Architecture:** The engine already excludes `Stopped` entries from every region (Part 1); this part pins that with
real rclone and adds the app side. Stop/Start/Remove from list are three new bridge actions that only flip config flags
(and, for Start, mark the started regions `ResyncPending` in state first, under the sync lock). Adding a folder scans the
PC subtree once for set-up folders (`.pikpak-id` with `set:true`, else a top marker), and a pure planner decides which
of them must be recorded as entries so no kind flips; the add saves the folder and those records in one config save.
Home keeps flat rows (4c builds the tree view on the same row fields).

**Tech Stack:** Windows PowerShell 5.1, Pester 5.7.1, rclone v1.75.2, plain-JS UI in `gui/ui` (Node `node:test` for one
module), Tauri bridge (`gui/src-tauri/src/bridge.rs`).

**Spec:** `docs/superpowers/specs/2026-11-25-mirror-tree-part4-scope.md` (section *4b*), binding design
`docs/superpowers/specs/2026-11-22-mirror-tree-design.md` (*Adding, stopping, re-adding*, *Config*, *Region syncs and
what each skips*). Background: `docs/superpowers/notes/2026-11-22-mirror-tree-part1-carryover.md` (R5, R10),
`...-part2-carryover.md` (Parked: "removed nested folder silently stops syncing"; R13, R16),
`2026-11-25-mirror-tree-part3-carryover.md`, and the Part 4a plan `2026-11-25-mirror-tree-4a-after-migration.md`.

## How it works today (read before any task)

- **Config and engine.** `Pairs` / `PrivatePaths` entries may carry `Stopped` and `Paused` ([bool], validated in
  `Test-MirrorConfig`). `Test-MirrorConfig` already allows every nesting (only the same folder twice, a pair at a private
  path, an encrypted drive root and holding overlaps are errors). `Get-TreeEntries` (Tree.ps1) gives each entry its
  `Parent` and *effective* `Stopped` / `Paused` (own flag or any ancestor's). `Test-TreeRegionRoot`: not Stopped and the
  parent has the other kind (or none). `Get-SyncRegions` excludes from each region every entry under it that is an
  other-kind region root **or is Stopped or Paused** (`PcRel` both sides; `EncLeaf` for an encrypted folder in a plain
  region). `Invoke-MirrorRun` (Run.ps1 ~443-620) loops over `Get-SyncRegions` only (stopped entries never sync; test
  "iterates Get-SyncRegions ... a stopped folder is not synced"), skips paused ones, and resyncs (bisync `--resync`, a
  merge that deletes nothing) when the region is not seeded, its filter hash changed, its identity changed, or its state
  has `ResyncPending` (cleared after a successful bisync). Nobody verified a stopped folder end-to-end with real rclone.
- **Update-DirectoryIds** (Reconcile.ps1 ~202) never overwrites a `.pikpak-id` that says `set:true` with the other kind
  (unless it is the configured entry's own or the index has it at that path): it raises `folder-identity-mismatch` and
  holds that subtree back. So a parent added over an unconfigured set-up subfolder of the other kind would be blocked.
- **Add.** `folders.add` (GuiActions.ps1 ~613) refuses through `Get-GuiPairOverlapMessage` (~592: same / inside /
  contains a pair, same as / inside an encrypted folder, `LocalHolding`); its encrypted branch and `private.add` (~1072)
  through `Get-GuiPrivateOverlapMessage` (~1052: inside / contains an encrypted folder, same as / contains a pair,
  holding). Both are also used by `Assert-GuiLocatePath` (~1621) and `private.restore` (GuiBackup.ps1 ~454). Plain drive
  roots are not refused by add (locate refuses them). The encrypted branch refuses a folder inside a synced one unless
  `reviewed` (Settings' box showed the readable copy). `Resolve-GuiAddIdentity` refuses when the folder's own top marker
  has the other kind (kind never flips). `folders.identify` returns `nested` from `Find-NestedMarkers` (Marker.ps1 ~142,
  top markers only). `Get-GuiEarlierCopy` (~1442) returns "none" for a plain folder whose place is the same as, inside
  or around a pair's place (`Get-GuiPairRemoteUser`), and looks for encrypted copies in `PC-Private` (empty on the tree).
- **Remove.** `folders.remove` (~678) deletes a pair entry; `private.remove` (~1119) deletes an encrypted entry and, when a
  pair holds it, deletes its encrypted marker so the parent syncs it **plain** (a kind flip). Home's menu (app.js ~372)
  offers **Stop syncing** (remove) except for an encrypted folder inside a synced one; folders.js `stopEntry` (~290) uses
  both for the same-ID box. Removing a plain folder nested in an encrypted one leaves its `.pikpak-sync.json`, so the
  encrypted parent leaves it out silently (Part 2 "Parked").
- **Pause.** `Set-GuiFolderPaused` (~695) sets/removes `Paused` by name + private, under `Assert-GuiNotSyncing`, and
  writes a missing encrypted marker (`Write-GuiEncryptedMarkerIfMissing`) when pausing an encrypted folder.
- **Home.** `Get-MirrorStatus` (Status.ps1) gives one row per `Get-SyncFolders` item with `Seeded` from its own state key
  (a nested same-kind entry has none, so it shows "Part-way" forever). `Get-GuiStatus` (Gui.ps1 ~39) builds rows
  `{Name, Local, Private, Pill, PillTone, Issue, IssueKind, Paused, Missing, Id, InsidePair}`; paused rows' issues are
  ignored; "All folders are paused" when every row is paused. app.js `renderFolders` / `rowButtons` / `openFolderMenu`.
- **Settings > Encryption > Show** (4a): `Get-GuiRemoteEncryptedRows` matches each found folder to a configured one via
  `Get-GuiConfiguredRawPlaces` / `Find-GuiFolderById`, which include stopped entries; settings.js `renderRemote` hides
  every connected row, and `private.deleteRemote` refuses a connected one ("Stop syncing it first").
  `Assert-GuiNothingSyncedInside` refuses a purge when any configured folder (stopped too) is inside.
- **Listing names.** `Get-BisyncSessionName` (Convert.ps1 ~18) is rclone's session name for a plain folder (checked
  against a real workdir). Part 1 R10: rclone names encrypted sessions `<local>..private_<leaf>`; a plain session over
  255 characters plus suffix fails every run. The workdir is `<StateDir>\bisync`.
- **restore.js** `restoreArg()` reads the module-private `rs`; it has no JS test and the repo has no JS test runner.
- Bridge tables: `is_write_action` + its test arrays in `bridge.rs` (~121, ~495); `PUSH_AFTER` in `bridge.js` (~20).

## Decisions (controller; the owner may revisit)

- D1. **Stop** sets the entry's own `Stopped = $true` and the same on every entry strictly under it (both lists), so
  **Start sync** on a parent starts only the parent and **Start sync for all subfolders** clears them all. A folder whose
  ancestor is stopped cannot be started alone: refused, naming the top-most stopped ancestor.
- D2. **Start** marks `ResyncPending` in the state of every started entry that will sync on its own (a region root in the
  new config) **before** the config is saved, both under the sync lock. A started same-kind nested entry needs nothing:
  its parent's filter hash changes, so the parent resyncs. Every first sync after Start is a merge.
- D3. **Remove from list** (`folders.forget`) only for an entry that is stopped and top-level (no enclosing entry). It
  deletes that entry only (entries inside it stay, now top-level) and leaves every marker and ID file, so a later add
  around it records it with its kind again. Nothing is deleted on the PC or in PikPak.
- D4. `folders.remove` and `private.remove` are retired (dispatcher, functions, bridge tables, UI, tests). **Stop sync**
  is offered on every row, encrypted-inside-synced included (the old remove flipped that folder to plain).
- D5. On a stopped folder: Pause, Make encrypted / Remove encryption and Repair are refused ("Start ... first"); Resume
  is allowed (a stopped folder may also be paused).
- D6. **Add refusals** (one function for add, locate and private.restore): a drive root (both kinds); `LocalHolding`,
  `StateDir` or the app's own folder (`Ctx.RepoRoot`) the same as, inside or around the folder; the same path as a
  configured folder (a stopped one gets its own message); inside a stopped folder. Every other nesting is allowed. The
  encrypted-inside-synced `reviewed` rule stays (it is about the readable copy, not overlap).
- D7. **Set-up subfolders** under a chosen folder: a directory's `.pikpak-id` decides when it is readable and has a kind
  (`set:true` = set up as that kind; `set:false` = not set up, even with a top marker); without one, a valid top marker
  decides. Each found folder whose kind differs from the kind it would get from the config plus the chosen folder (plus
  folders recorded above it) is **recorded** as an active entry of its own kind with the ID from its file (`Stopped` when
  it lies inside a stopped entry). Same-kind found folders are not recorded. A found ID that a configured folder elsewhere
  uses, or two found folders with one ID, refuse the add (nothing saved).
- D8. The scan gives up after 20 s; the box then says not every folder could be checked and the add goes on (a missed
  other-kind folder is held back by the engine's `folder-identity-mismatch`, nothing is lost).
- D9. **Long paths:** the add box warns (does not refuse) for the chosen folder and each recorded one whose longest
  bisync listing file name would pass 255 characters: session name (plain: `Get-BisyncSessionName` on its PikPak
  place; encrypted: `<local>..<PrivateRemote>_<leaf>`, pinned by real rclone) plus the longest suffix,
  `.path1.lst-new` (14).
- D10. **Earlier copy on the tree layout:** a plain place without a `.pikpak-sync.json` is not an earlier copy (the first
  sync merges it), only the same place counts as "used by a pair", and the encrypted rule that lists `PC-Private` is
  skipped (reconcile moves encrypted folders by their IDs).
- D11. **Settings > Encryption > Show** (4a carry-over): a folder connected to a **stopped** entry is listed with
  `stopped: true`, its PC path, **Download a copy** and **Delete from PikPak**, no **Reconnect** (Start sync on Home does
  that). Deleting it is allowed, also when stopped set-up folders sit inside it; a syncing one is still refused. Reconnect
  and every other place lookup keep counting stopped entries as connected (they still own their places).
- D12. **Home** stays flat: a `Stopped` pill, **Start sync** / **Start sync for all subfolders** on the row, **Remove from
  list** in the menu of a stopped top-level row, headline "No folder is syncing" when no row is active. A nested
  same-kind entry takes `Seeded` from the region that syncs it.
- D13. `restoreArg` gets a Node test (`node --test`, built-in runner, no package.json): its body moves into an exported
  pure `buildRestoreArg(state)`. Needs Node 22.7 or newer (ES module syntax detection for `.js`); this PC has Node 26.
- Accepted limits (written into the carry-over note by Task 9): plain folders removed before 4b from inside an encrypted
  folder stay invisible (their marker keeps them out); "Give a new ID" for a plain folder on the tree still picks a
  `' (2)'` place that the validator refuses (4d); `Clear-FolderSyncState` still misses encrypted sessions (4d can use
  `Get-FolderSessionName`); stopped folders' entries in the ID index are not pruned (no pruning exists).

## Global Constraints

- Every script runs on **Windows PowerShell 5.1**: no `?:`, `??`, `?.`, `&&`/`||`, `-AsHashtable`, or pwsh-only cmdlets.
  `.ps1` sources stay ASCII (build non-ASCII test names with `[char]` codes).
- rclone pinned to **v1.75.2**, Pester to **5.7.1**. Never `--checksum`, never `--crypt-strict-names`; the key never on a
  command line (encrypted places use `private,remote='<remote>:<path>':<rest>`).
- Remote names `pikpak`, `private`; roots `PC-Mirror`, `PC-Holding`, `PC-Private` (the key's home). Top markers
  `.pikpak-sync.json` / `.pikpak-encrypted.json`; ID file `.pikpak-id` (`{"id","kind":"pair|private","set"}`).
- **No decrypted encrypted-folder name in a log or a notification** (`Write-MirrorLog`, `Write-GuiLog`,
  `Send-MirrorToast`). New log lines name PC paths of plain folders, or raw places, only.
- **A folder's kind never changes as a side effect.** **Stopping never deletes data** (PC or PikPak). **The first sync
  after Start is a merge** (resync).
- Functions returning arrays emit unrolled (R13); callers wrap with `@()`. Files rclone reads are UTF-8 without BOM.
- Tests: `powershell -NoProfile -ExecutionPolicy Bypass -File tests\run.ps1 [-Filter X]`. Unit tests never touch the
  network, the user's rclone config or real rclone (mock `Invoke-RcloneOutput` / `Invoke-GuiRclone` / `Invoke-Rclone`).
  Real-rclone tests isolate `RCLONE_CONFIG` in `$TestDrive` exactly like `tests/TreeIntegration.Tests.ps1`. UI files:
  `node --check <file>`. JS tests: `node --test tests/js/`. Rust tables: `cargo test --manifest-path gui/src-tauri/Cargo.toml`.
- Public repo: no personal names or real user folder names; placeholders (`Top`, `Kept`, `Lock`, `Safe`, `Open`,
  `D:\Parent`, `Photos`).
- Never start the app or a sync against the live config (a dev app re-points the scheduled task).
- Commit messages end with a blank line and `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.

## Review Focus

1. **A file deleted on the PC while its folder was stopped** must come back from PikPak at Start (merge), and nothing in
   PikPak may be deleted while stopped. Pinned in Task 1's integration test.
2. **Start while a sync holds the lock, or when the state cannot be saved**: the folder stays stopped, config unchanged
   (else the first run after Start would be a normal bisync on stale listings and could delete). Pinned in Task 3.
3. **Stopping an encrypted folder inside a synced one on a PC where its encrypted ID file is missing**: the parent must
   never pick it up readable. Pinned by Task 1 (exclusion with real rclone) and Task 3 (marker written on stop).
4. **A parent added over a copied set-up folder** (same ID as a configured folder elsewhere, or two found folders with one
   ID): refused, nothing saved. Pinned in Tasks 4 and 5.
5. **Non-ASCII folder names** (`'Nh' + [char]0x1EA1 + 'c'`) in the subtree scan, recorded entries and the listing-name
   length (UTF-16 length, as Windows counts). Pinned in Tasks 1 and 4.

---

### Task 1: Engine — stopped folders are left alone on both sides; listing-name length

**Files:**
- Create: `tests/StopStartIntegration.Tests.ps1`
- Modify: `scripts/lib/Convert.ps1` (add after `Get-BisyncSessionName`)
- Test: `tests/Convert.Tests.ps1`
- Modify only if the integration test fails: `scripts/lib/Tree.ps1` (`Get-SyncRegions`), `scripts/lib/RcloneArgs.ps1`

**Interfaces:**
- Consumes: `Get-BisyncSessionName -Local -RemotePath`, `Get-SyncFolders`, `Invoke-MirrorRun -Config -Now`,
  `Get-MirrorState` / `Save-MirrorState`.
- Produces:
  - `$script:BisyncListingSuffix = '.path1.lst-new'` and `$script:ListingNameLimit = 255` (Convert.ps1).
  - `Get-FolderSessionName -Config <hashtable> -Folder <hashtable>` → `[string]` rclone's session name for a
    `Get-SyncFolders` item, or `$null` when its `RemotePath` is `$null`. Plain: `Get-BisyncSessionName -Local
    $Folder.Local -RemotePath $Folder.RemotePath`. Encrypted: `Get-BisyncSessionName -Local $Folder.Local -RemotePath
    (<Config.PrivateRemote> + ':' + <leaf>)`, the leaf being the text after the last `':'` of `RemotePath`.
  - `Get-FolderListingNameLength -Config <hashtable> -Folder <hashtable>` → `[int]` (session length +
    `$script:BisyncListingSuffix.Length`) or `$null`.

- [ ] **Step 1: Write the failing unit tests** in `tests/Convert.Tests.ps1`, new `Describe 'Convert: listing names'`:

```powershell
It 'a plain folder uses the plain session name' {
    $f = @{ Kind = 'pair'; Local = 'H:\Data\Photos\Album'; RemotePath = 'Pikpak remote:PC-Mirror/H/Data/Photos/Album' }
    Get-FolderSessionName -Config @{ PrivateRemote = 'private' } -Folder $f |
        Should -BeExactly 'H__Data_Photos_Album..Pikpak_remote_PC-Mirror_H_Data_Photos_Album'
}
It 'an encrypted folder is <local>..private_<leaf>' {
    $f = @{ Kind = 'private'; Local = 'D:\Parent\Locked'; RemotePath = "private,remote='pikpak:PC-Mirror/D/Parent':Locked" }
    Get-FolderSessionName -Config @{ PrivateRemote = 'private' } -Folder $f | Should -BeExactly 'D__Parent_Locked..private_Locked'
}
It 'the listing length is the session plus 14, counted in UTF-16 units, and $null without a place' {
    $n = 'Nh' + [char]0x1EA1 + 'c'
    $f = @{ Kind = 'pair'; Local = ('D:\' + $n); RemotePath = ('pikpak:PC-Mirror/D/' + $n) }
    Get-FolderListingNameLength -Config @{} -Folder $f | Should -Be ((Get-FolderSessionName -Config @{} -Folder $f).Length + 14)
    Get-FolderListingNameLength -Config @{} -Folder @{ Kind = 'pair'; Local = 'D:\X'; RemotePath = $null } | Should -BeNullOrEmpty
}
```

- [ ] **Step 2: Run to verify they fail** — `... tests\run.ps1 -Filter "listing names"` → FAIL (not defined).
- [ ] **Step 3: Implement the two functions and the two script variables in `scripts/lib/Convert.ps1`.**
- [ ] **Step 4: Run** — same filter → PASS.
- [ ] **Step 5: Write the real-rclone test `tests/StopStartIntegration.Tests.ps1`.** Copy the whole isolation and
  set-up block of `tests/TreeIntegration.Tests.ps1` (saved/cleared `RCLONE_CONFIG*`, `Assert-ThrowawayConfig`,
  `Invoke-TestRclone`, `Get-EncName`, toast mocks, `-Skip:$script:NoRclone`, the 8.3 short root and its skip reason,
  alias `pikpak` → `<root>\cloud`, crypt `private` over `pikpak:PC-Private`). The tree under `<root>\pc`:
  `Top` (pair `Top`, Priority 1) > `Kept` (pair `Kept`, same kind, nested) and `Top` > `Lock` (encrypted `Lock`);
  `Safe` (encrypted `Safe`) > `Open` (pair `Open`). Files: `Top\t.txt`, `Kept\k-old.txt`, `Lock\l.txt`, `Safe\s.txt`,
  `Open\o-old.txt`. `Layout = 'tree'`, `MaxDeletePercent = 50`, `Save-PrivateConfirmation` as TreeIntegration does.
  Three runs inside one `It` per phase, in order (`BeforeAll` builds; each `It` continues the previous state):

```powershell
It 'run 1 syncs everything' { ... $r = Invoke-MirrorRun -Config $script:Cfg -Now $script:Now; ... k-old.txt and o-old.txt are in the cloud }
It 'run 2: stopped folders are neither uploaded, downloaded nor deleted on either side; the parent still syncs' {
    # Stop as folders.stop does (D1): own flags on Kept, Lock and Open.
    # PC: add Kept\k-new.txt, Lock\l-new.txt, Open\o-new.txt, Top\t2.txt; delete Kept\k-old.txt, Open\o-old.txt.
    # Cloud: add k-cloud.txt in Kept's place and o-cloud.txt in Open's place (readable, under <enc Safe>).
    # After the run:
    #   cloud: Top\t2.txt present; Kept place has k-old.txt, no k-new.txt; Open place has o-old.txt, no o-new.txt;
    #          Lock's encrypted place holds the same file names as after run 1.
    #   PC:    no k-cloud.txt, no o-cloud.txt; k-new.txt, l-new.txt, o-new.txt still there.
}
It 'run 3 after Start: the first sync merges and deletes nothing' {
    # Start as folders.start does (D2): remove the three flags; ResyncPending = $true in the state of 'private:Lock'
    # and 'Open' (region roots); Kept needs none (Top's filter hash changes).
    # After the run: cloud has k-new.txt and k-old.txt (Kept), o-new.txt and o-old.txt (Open), <enc l-new.txt> (Lock);
    # PC has k-old.txt and k-cloud.txt back in Kept, o-old.txt and o-cloud.txt in Open.
}
It 'the encrypted sessions are named as Get-FolderSessionName says, and no listing file suffix is longer than 14' {
    $wd = Join-Path $script:Cfg.StateDir 'bisync'
    $names = @(Get-ChildItem -LiteralPath $wd -File -Force | ForEach-Object { $_.Name })
    foreach ($n in 'Lock', 'Safe') {
        $f = @(Get-SyncFolders -Config $script:Cfg | Where-Object { $_.Kind -eq 'private' -and $_.Name -eq $n })[0]
        $names | Should -Contain ((Get-FolderSessionName -Config $script:Cfg -Folder $f) + '.path1.lst')
    }
    foreach ($n in $names) {
        $m = [regex]::Match($n, '\.(path[12]\.lst(-[a-z]+)*|lck|[a-z0-9]+\.que)$')
        $m.Success | Should -BeTrue -Because $n
        $m.Value.Length | Should -BeLessOrEqual 14 -Because $n
    }
}
```

  (Plain sessions are not compared here: through the alias, rclone resolves path2 to the local cloud folder, not
  `pikpak:...`; the plain formula is the one checked against a real PikPak workdir.)
- [ ] **Step 6: Run** — `... tests\run.ps1 -Filter "StopStartIntegration"` → PASS. If an encrypted session name differs
  (for example a `{xxxxx}` after `private`), change `Get-FolderSessionName` to match what rclone wrote and its unit test
  with it. If a stopped folder is touched in run 2, fix `Get-SyncRegions` (Tree.ps1) so the integration test passes and
  add a unit test in `tests/Tree.Tests.ps1` naming the case.
- [ ] **Step 7: Run the whole suite** — `... tests\run.ps1` → PASS.
- [ ] **Step 8: Commit**

```bash
git add scripts/lib/Convert.ps1 tests/Convert.Tests.ps1 tests/StopStartIntegration.Tests.ps1
git commit -m "test(engine): stopped folders stay untouched on both sides and Start merges; listing-name length" -m "Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

### Task 2: Home model — stopped rows, seeded nested rows, headline

**Files:**
- Modify: `scripts/lib/Tree.ps1` (add `Get-TreeRegionRoot` after `Test-TreeRegionRoot`)
- Modify: `scripts/lib/Status.ps1` (`Get-MirrorStatus` rows)
- Modify: `scripts/lib/Gui.ps1` (`Get-GuiStatus` rows and situations)
- Modify: `scripts/lib/GuiBackup.ps1` (`Get-GuiRestoreEntries`: drop a non-bool `Stopped` like `Paused`)
- Test: `tests/Tree.Tests.ps1`, `tests/Status.Tests.ps1`, `tests/Gui.Tests.ps1`, `tests/GuiAction.Tests.ps1`

**Interfaces:**
- Consumes: `Get-TreeEntries`, `Test-TreeRegionRoot`, `Get-SyncFolderItems` (Run.ps1; its items carry `Tree` and `Folder`).
- Produces:
  - `Get-TreeRegionRoot -TreeEntry <hashtable>` → the tree entry whose region syncs `-TreeEntry` (itself when it is a
    region root, else the nearest ancestor that is one), or `$null` when `-TreeEntry.Stopped`.
  - `Get-MirrorStatus` rows gain `Stopped` [bool, effective]; a row whose entry is not a region root and not stopped
    takes `Seeded` from its region root's state key (`<Name>` for a pair, `private:<Name>` for an encrypted folder).
  - `Get-GuiStatus` folder rows gain `Stopped` [bool, effective], `StoppedBy` [string: `Local` of the top-most strictly
    enclosing entry whose own `Stopped` is `$true`, else `$null`], `TopLevel` [bool: no enclosing entry],
    `StoppedInside` [int: entries strictly under it whose own `Stopped` is `$true`]. A stopped row: `Pill = 'Stopped'`,
    `PillTone = 'wait'`, `Paused` unchanged, no `Issue`. New situation `'all-stopped'`.

- [ ] **Step 1: Write the failing tests.**

```powershell
# Tree.Tests.ps1, Describe 'Tree: region of an entry'
It 'a nested same-kind entry belongs to its parent region; an other-kind one is its own; a stopped one has none' {
    $cfg = @{ Pairs = @(@{ Name='P'; Local='D:\Parent'; Remote='D/Parent'; Priority=1 }, @{ Name='Q'; Local='D:\Parent\Q'; Remote='D/Parent/Q'; Priority=1 },
                        @{ Name='S'; Local='D:\Parent\S'; Remote='D/Parent/S'; Priority=1; Stopped=$true })
              PrivatePaths = @(@{ Name='L'; Path='D:\Parent\L' }) }
    $t = @(Get-TreeEntries -Config $cfg); $by = { param($n) @($t | Where-Object { $_.Entry.Name -eq $n })[0] }
    (Get-TreeRegionRoot -TreeEntry (& $by 'Q')).Entry.Name | Should -Be 'P'
    (Get-TreeRegionRoot -TreeEntry (& $by 'L')).Entry.Name | Should -Be 'L'
    Get-TreeRegionRoot -TreeEntry (& $by 'S') | Should -BeNullOrEmpty
}
# Status.Tests.ps1
It 'a nested same-kind row is seeded when its parent region is; Stopped is effective'
# Gui.Tests.ps1, Describe 'Get-GuiStatus: stopped folders'
It 'a stopped row shows Stopped (wait), no issue, and the fields StoppedBy / TopLevel / StoppedInside' {
    # Alpha (top, own Stopped) > Alpha\Inner (pair, own Stopped); Beta active, with an issue recorded for Inner
    # Alpha: Pill 'Stopped', TopLevel $true, StoppedBy $null, StoppedInside 1
    # Inner: Pill 'Stopped', TopLevel $false, StoppedBy = Alpha's Local, StoppedInside 0, Issue $null
}
It 'issues of stopped rows do not make the headline'          # like the paused-issue test
It 'all-stopped when no row is active and one is stopped' {
    # Title 'No folder is syncing'; Detail 'Nothing is synced until you start or resume a folder.'; Tone 'warn'
}
It 'all-paused stays when every row is paused and none is stopped'
# GuiAction.Tests.ps1 (private.restore context)
It 'a restored entry keeps Stopped = $true and drops a Stopped that is not a bool'
```

- [ ] **Step 2: Run to verify they fail** — `-Filter "region of an entry"`, `-Filter "stopped folders"`, `-Filter "Get-MirrorStatus"` → FAIL.
- [ ] **Step 3: Implement.** `Get-MirrorStatus` iterates `(Get-SyncFolderItems -Config $Config).Items` (same order as
  `Get-SyncFolders`) to reach each row's tree entry. `Get-GuiStatus` builds a lookup `<[bool]private>|<Name>` → tree
  entry from `Get-TreeEntries` for the new fields; the `all-stopped` check comes right before today's `all-paused`
  check: no row with `-not Stopped -and -not Paused` and at least one `Stopped` row. `anyUnseeded` ignores stopped rows.
- [ ] **Step 4: Run the filters and the whole suite** → PASS (existing Home tests unchanged).
- [ ] **Step 5: Commit**

```bash
git add scripts/lib/Tree.ps1 scripts/lib/Status.ps1 scripts/lib/Gui.ps1 scripts/lib/GuiBackup.ps1 tests/Tree.Tests.ps1 tests/Status.Tests.ps1 tests/Gui.Tests.ps1 tests/GuiAction.Tests.ps1
git commit -m "feat(home): stopped folders keep their rows; nested folders take their region's progress" -m "Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

### Task 3: Actions — folders.stop, folders.start, folders.forget

**Files:**
- Modify: `scripts/lib/GuiActions.ps1` (dispatcher; new functions after `Invoke-GuiActionFoldersResume`; delete
  `Invoke-GuiActionFoldersRemove` and `Invoke-GuiActionPrivateRemove`; `Set-GuiFolderPaused`, `Get-GuiConvertPlan`,
  `Invoke-GuiActionSyncRepair` refusals)
- Modify: `gui/src-tauri/src/bridge.rs` (`is_write_action` and `write_action_table`), `gui/ui/bridge.js` (`PUSH_AFTER`)
- Test: `tests/GuiAction.Tests.ps1` (delete the `folders.remove`, `private.remove` and `C1: private.remove inside a
  synced folder` tests)

**Interfaces:**
- Consumes: `Get-GuiFolderSelection` (`@{ Name; Key; Folder }`), `Get-TreeEntries`, `Test-TreeRegionRoot`,
  `Write-GuiEncryptedMarkerIfMissing`, `Enter-MirrorLock` / `Exit-MirrorLock`, `Get-MirrorState` / `Save-MirrorState`,
  `Save-GuiConfig`, `Save-GuiPrivateConfirmation`, `Clear-GuiAcceptRemoteId`.
- Produces (args everywhere: `name` [string], `private` [bool]):
  - `Get-GuiTreeOf -Config <hashtable> -Sel <hashtable>` → `@{ Tree = <tree entry>; Under = <tree entries strictly
    under it>; StoppedAncestor = <top-most strict ancestor with own Stopped, or $null> }`.
  - `Set-GuiRawStopped -Raw <hashtable> -Trees <object[]> -Stopped <bool>` sets (`$true`) or removes the `Stopped` key of
    the raw entries of `-Trees` (list by `Kind`, entry by `Name -ieq`).
  - `folders.stop` → `@{ saved = $true; stopped = [string[]] names }`; preview `@{ saved = $false; preview = [string[]] }`.
  - `folders.start` (+ `all` [bool]) → `@{ saved = $true; started = [string[]] names }`; preview likewise.
  - `folders.forget` → `@{ saved = $true }`; preview likewise.

Messages (exact):
- stop, already stopped (effective): `'{0}' is stopped already.`
- start, inside a stopped folder: `'{0}' is inside {1}, which is stopped. Start {1} first.` ({1} = that ancestor's `Local`)
- start, nothing to start: `'{0}' is not stopped.` (without `all`) / `Nothing in '{0}' is stopped.` (with `all`)
- forget, not stopped: `Stop '{0}' first. Remove from list is for stopped folders.`
- forget, nested: `'{0}' is inside {1}, so it stays on the list; otherwise {1} would sync it again.`
- pause on a stopped folder: `'{0}' is stopped. Start sync first.`; convert: `Start {0} first, then change it.`;
  repair: `'{0}' is stopped. Start sync first.`
- previews: `Would stop syncing '{0}'{1}. Nothing is deleted on this PC or in PikPak.` ({1} = ` and the {n} set-up
  folder(s) inside it` when n > 0); `Would start '{0}'. Its first sync merges both sides and deletes nothing.` (one line
  per started folder); `Would remove '{0}' from the list. Nothing is deleted on this PC or in PikPak.`

- [ ] **Step 1: Write the failing tests** — new `Describe 'Invoke-GuiRequest: stop, start, remove from list'` using
  `New-TestSetup -Tree` plus nested entries written into the config:

```powershell
It 'folders.stop marks the folder and every set-up folder under it, keeps them in the config and deletes nothing'
It 'folders.stop of an encrypted folder inside a synced one writes its missing encrypted ID file'   # Review Focus 3
It 'folders.stop refuses a folder that is stopped already, and refuses while a sync runs (locked)'
It 'folders.start clears only the folder; with all, every folder under it' {
    # Docs (pair, Stopped) > Docs\Sub (pair, Stopped): start Docs -> Sub keeps Stopped; start all -> none has it
}
It 'folders.start sets ResyncPending on the started region roots only, before the config is saved' {
    # Docs > Docs\Lock (encrypted) both stopped, state has entries 'Docs' and 'private:Lock' (Seeded)
    # start all -> state 'Docs'.ResyncPending and 'private:Lock'.ResyncPending are $true; a same-kind nested entry gets none
}
It 'folders.start refuses a folder inside a stopped one, naming the folder to start'
It 'folders.start under a held sync lock is locked and changes neither the state nor the config'   # Review Focus 2
It 'folders.start keeps Paused: a stopped and paused folder is paused after Start'
It 'folders.forget removes a stopped top-level entry only, re-confirms encrypted folders, keeps markers'
It 'folders.forget refuses a folder that is not stopped, and a nested stopped one'
It 'preview of stop, start and forget changes neither the config nor the state'
It 'folders.pause, folders.convertReview and sync.repair refuse a stopped folder; folders.resume does not'
It 'folders.remove and private.remove are unknown actions now (bad-request)'
```

- [ ] **Step 2: Run to verify they fail** — `-Filter "stop, start, remove from list"` → FAIL.
- [ ] **Step 3: Implement** the helpers and the three actions. `folders.stop`: `Assert-GuiNotSyncing`; set the flags;
  one `Save-GuiConfig`; then `Write-GuiEncryptedMarkerIfMissing` for every stopped encrypted folder (best effort, logged
  by PC path as `Set-GuiFolderPaused` does). `folders.start`: refusals first; build the new expanded config (clone of
  `$Ctx.Config` with the flags changed) to find which started entries are region roots (`Test-TreeRegionRoot` on its
  `Get-TreeEntries`); `Enter-MirrorLock` (`$null` → `locked`, message as `Set-GuiAcceptRemoteId`); load state, set
  `ResyncPending = $true` on each such root's existing state entry, `Save-MirrorState`, then `Save-GuiConfig`; release
  the lock in `finally`. `folders.forget`: remove the raw entry; `Save-GuiConfig`; `Save-GuiPrivateConfirmation` when it
  was encrypted; `Clear-GuiAcceptRemoteId` for its state key.
- [ ] **Step 4: Update the bridge tables.** `bridge.rs`: add `folders.stop`, `folders.start`, `folders.forget` to
  `is_write_action` and to `write_action_table`'s write list; remove `folders.remove` and `private.remove` from both.
  `bridge.js` `PUSH_AFTER`: the same change.
- [ ] **Step 5: Run** — `... tests\run.ps1`, `cargo test --manifest-path gui/src-tauri/Cargo.toml`, `node --check gui/ui/bridge.js` → PASS.
- [ ] **Step 6: Commit**

```bash
git add scripts/lib/GuiActions.ps1 tests/GuiAction.Tests.ps1 gui/src-tauri/src/bridge.rs gui/ui/bridge.js
git commit -m "feat(app): Stop sync, Start sync and Remove from list instead of removing folders" -m "Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

### Task 4: Engine — find set-up subfolders and plan what an add records

**Files:**
- Modify: `scripts/lib/Marker.ps1` (add `Find-SetUpFolders` after `Find-NestedMarkers`)
- Modify: `scripts/lib/Tree.ps1` (add `Get-AddTreePlan`)
- Test: `tests/Marker.Tests.ps1`, `tests/Tree.Tests.ps1`

**Interfaces:**
- Consumes: `Read-DirectoryId` (IdFile.ps1), `Read-FolderMarker`, `Get-TreeEntries`, `Get-TreeKindOf`, `ConvertTo-MirrorPath`,
  `ConvertTo-PrefixKey`.
- Produces:
  - `Find-SetUpFolders -Path <string> [-MaxSeconds <int> = 20]` → `@{ Items = @(@{ Path [string, full]; Kind
    'pair'|'private'; Id [string lower-case or $null]; Name [string: the top marker's name, or $null] }); Complete [bool] }`.
    Every directory strictly below `-Path`, never following reparse points (as `Find-NestedMarkers`). Per directory
    (D7): `Read-DirectoryId` non-null with a non-null `Kind` → an item when `Set`, never otherwise; else a valid top
    marker (no `Invalid`) → an item (`synced` → `pair`, `encrypted` → `private`, kind as `Get-GuiMarkerKind` reads it).
    `Complete` is `$false` when it gave up or a directory could not be read.
  - `Get-AddTreePlan -Config <hashtable> -Path <string> -Kind <'pair'|'private'> [-Found <object[]>]` (`-Found` =
    `Find-SetUpFolders` items) → `@{ Inside = @(@{ Path; Kind; Name; State; Configured [bool] }); Record =
    @(@{ Path; Kind; Id; Stopped [bool] }); Problem = [string] or $null }`. `Inside`: every configured entry strictly
    under `-Path` (State `'stopped'` / `'paused'` / `'syncing'` from the effective flags, stopped first; Name = its config
    Name) plus every recorded one (State `'added'`, or `'added-stopped'` when `Stopped`; Name `$null`), sorted by Path
    (OrdinalIgnoreCase). `Record`: per D7, found items processed parent-first (segment count, then OrdinalIgnoreCase),
    against the tree of the config plus `@{ <Path>; Kind }` for the chosen folder plus the records so far; an item at a
    configured entry's path is skipped. `Problem` (and `Record` empty) when a found Id is a configured entry's Id at
    another path: `{0} has the same ID as '{1}'. Add {0} on its own first to choose what to do.`; or two found items share
    an Id: `{0} and {1} have the same ID. Add each on its own first to choose what to do.`

- [ ] **Step 1: Write the failing tests.**

```powershell
# Marker.Tests.ps1, Describe 'Marker: Find-SetUpFolders'
It 'an ID file with set true decides the kind, one with set false is not set up even with a top marker' {
    # Top\A: .pikpak-id private set:true; Top\B: .pikpak-id pair set:false + .pikpak-sync.json; Top\C: only .pikpak-encrypted.json
    # -> A (private, its id), C (private, the marker's id); never B; never Top itself
}
It 'finds non-ASCII folder names intact'            # 'Nh' + [char]0x1EA1 + 'c'
It 'does not follow a junction and reports Complete false after MaxSeconds'
# Tree.Tests.ps1, Describe 'Tree: Get-AddTreePlan'
It 'records a set-up subfolder of the other kind, not one of the same kind' {
    $found = @(@{ Path = 'D:\Parent\Lock'; Kind = 'private'; Id = $idL; Name = $null },
               @{ Path = 'D:\Parent\Same'; Kind = 'pair'; Id = $idS; Name = $null })
    $p = Get-AddTreePlan -Config @{ Pairs = @(); PrivatePaths = @() } -Path 'D:\Parent' -Kind 'pair' -Found $found
    @($p.Record).Count | Should -Be 1; $p.Record[0].Path | Should -Be 'D:\Parent\Lock'; $p.Record[0].Kind | Should -Be 'private'
    $p.Record[0].Id | Should -Be $idL; $p.Record[0].Stopped | Should -BeFalse
    @($p.Inside | ForEach-Object { $_.State }) | Should -Be @('added')
}
It 'a plain folder set up inside a recorded encrypted one is recorded too (parent first)'   # Lock\Open pair under Lock
It 'lists configured entries under the folder with their state, and skips found items that are configured'
It 'a folder recorded inside a stopped entry is recorded stopped (added-stopped)'
It 'a found ID used by a configured folder elsewhere, or two found with one ID, gives a Problem and no records'   # Review Focus 4
It 'adding an encrypted folder records a plain set-up subfolder'
```

- [ ] **Step 2: Run to verify they fail** — `-Filter "Find-SetUpFolders"`, `-Filter "Get-AddTreePlan"` → FAIL.
- [ ] **Step 3: Implement both functions.** `Get-AddTreePlan` makes no rclone call and reads no disk.
- [ ] **Step 4: Run the filters and the whole suite** → PASS.
- [ ] **Step 5: Commit**

```bash
git add scripts/lib/Marker.ps1 scripts/lib/Tree.ps1 tests/Marker.Tests.ps1 tests/Tree.Tests.ps1
git commit -m "feat(engine): find set-up subfolders and plan which an added parent must record" -m "Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

### Task 5: Actions — add anywhere: refusals, identify, add with records

**Files:**
- Modify: `scripts/lib/GuiActions.ps1` (replace `Get-GuiPairOverlapMessage` and `Get-GuiPrivateOverlapMessage` with
  `Get-GuiAddRefusal`; `Invoke-GuiActionFoldersAdd`, `Invoke-GuiActionPrivateAdd`, `Invoke-GuiActionFoldersIdentify`,
  `Assert-GuiLocatePath`, `Get-GuiEarlierCopy`, `Get-GuiPairRemoteUser`, `ConvertTo-GuiConfiguredInfo`)
- Modify: `scripts/lib/GuiBackup.ps1` (`Invoke-GuiActionPrivateRestore` ~454 calls `Get-GuiAddRefusal`)
- Test: `tests/GuiAction.Tests.ps1` (update the tests that assert the old overlap refusals: ~330, ~344, ~487-511, ~588,
  ~1833; they now expect the add to work or the new message)

**Interfaces:**
- Consumes: Task 4 (`Find-SetUpFolders`, `Get-AddTreePlan`), Task 1 (`Get-FolderListingNameLength`,
  `$script:ListingNameLimit`), `New-SyncFolder -Config -Pair|-Private`, `New-MirrorPair`, `New-ConversionPrivateName`,
  `Assert-GuiPrivateRemote`, `Save-GuiPrivateConfirmation`.
- Produces:
  - `Get-GuiAddRefusal -Config <hashtable> -Path <string> -Kind <'pair'|'private'> [-RepoRoot <string>] [-SamePrivateOk]`
    → `[string]` message or `$null` (D6), first match wins:
    1. drive root: `{0} is a whole drive. Choose a folder on it.`
    2. `LocalHolding` same/inside/contains: `{0} overlaps {1}, where PikPak Sync keeps deleted files. Choose another folder.`
    3. `StateDir` or `-RepoRoot` same/inside/contains: `{0} overlaps {1}, where PikPak Sync keeps its own files. Choose another folder.`
    4. same as a stopped entry (any kind): `{0} is set up already (as '{1}') and stopped. Use Start sync on its row on Home.`
    5. same as a pair: Kind pair `{0} is already synced (as '{1}').`; Kind private `{0} is synced now. Use Make encrypted on its row on Home, so it is synced one last time first.`
    6. same as an encrypted folder: Kind pair `{0} is an encrypted folder; it is synced locked with your recovery key, so it cannot also be synced unencrypted.`; Kind private `{0} is already an encrypted folder.` unless `-SamePrivateOk` (then `$null`).
    7. inside an effectively stopped entry: `{0} is inside {1}, which is stopped. Use Start sync on {1} first.`
  - `folders.identify` answer gains `insideByKind = @{ synced = <rows>; encrypted = <rows> }` (rows: `@{ path; kind
    ('synced'|'encrypted'); name (config Name, else the leaf); state }` from `Get-AddTreePlan` with Kind pair / private),
    `insideComplete` [bool], `insideProblem = @{ synced = <string|null>; encrypted = <string|null> }`, and
    `longPaths = @{ synced = @(@{ path; length }); encrypted = @(...) }` (D9: the chosen folder and each recorded one,
    through `New-SyncFolder` on the config plus those entries; a folder whose place cannot be had is left out).
    `configured` (`ConvertTo-GuiConfiguredInfo`) gains `stopped` [bool]. `nested` stays (Locate uses it).
  - `folders.add` / `private.add` save the records with the folder in one save; `Invoke-GuiActionPrivateAdd` gains
    `[object[]]$Records` (raw entries to append). Preview line per record: `Would also set up {0} as {1}: its ID file says
    it was set up that way.` ({1} = `an encrypted folder` / `a synced folder`).

- [ ] **Step 1: Write the failing tests** (new Context `'add anywhere'` in the identify/add Describe):

```powershell
It 'folders.add takes a folder around, inside and between synced and encrypted folders'   # 4 cases, each saved
It 'folders.add refuses a drive root, holding, the state folder and the app folder, around or inside'
It 'folders.add refuses a folder inside a stopped one and names it; the same path as a stopped one says Start sync'
It 'folders.add of a parent records an encrypted subfolder its ID file says was set up encrypted, in one save' {
    # Parent\Lock has .pikpak-id {"kind":"private","set":true} with $idL, no entry; add Parent as synced
    # -> Pairs has Parent; PrivatePaths has Lock (Id $idL, Name 'Lock'); private confirmation saved; Lock's ID file unchanged
}
It 'folders.add of a parent with an encrypted subfolder to record and no recovery key is refused, nothing saved'
It 'folders.add refuses when a subfolder has the ID of a configured folder elsewhere, nothing saved'   # Review Focus 4
It 'folders.add in preview lists the records and saves nothing'
It 'folders.identify returns insideByKind, insideComplete, insideProblem and longPaths for both kinds' {
    # a folder whose plain session + 14 > 255 is listed in longPaths.synced with its length
}
It 'folders.identify: a plain place without .pikpak-sync.json on the tree is case new, not reconnect'   # D10
It 'folders.identify: the encrypted earlier-copy check makes no PC-Private listing on the tree'          # D10
It 'locate and private.restore allow nesting now and still refuse a drive root'
```

- [ ] **Step 2: Run to verify they fail** — `-Filter "add anywhere"` → FAIL.
- [ ] **Step 3: Implement `Get-GuiAddRefusal`** and switch its four callers (`folders.add` both branches,
  `private.add` with `-SamePrivateOk`, `Assert-GuiLocatePath` on its probe config, `private.restore` with
  `-SamePrivateOk`); delete the two old functions. Pass `-RepoRoot $Ctx.RepoRoot` where a `Ctx` is at hand.
- [ ] **Step 4: Implement the records in `folders.add`.** After the refusals and identity, before the save:
  `Find-SetUpFolders -Path $p`, `Get-AddTreePlan -Config $Ctx.Config -Path $p -Kind <pair|private> -Found <items>`;
  `Problem` → `refused`. Each record becomes a raw entry: pair → `New-MirrorPair -Path <path> -Config $raw` (with the
  records added so far, for unique names) plus `Id` (and `Stopped = $true` when set); private → `@{ Path; Name =
  New-ConversionPrivateName -Config $raw -Path <path>; Id }` (plus `Stopped`). A private record under a plain chosen folder
  → `Assert-GuiPrivateRemote` first and `Save-GuiPrivateConfirmation` after the save. The encrypted branch hands the
  records to `Invoke-GuiActionPrivateAdd -Records`. Log: `Write-GuiLog` one line per record naming its PC path only when
  it is a pair outside any encrypted folder; otherwise `Recorded an encrypted folder found inside the added folder.`
- [ ] **Step 5: Implement `folders.identify`'s new fields** (scan once, plan twice) **and D10** in
  `Get-GuiEarlierCopy` / `Get-GuiPairRemoteUser` (on `Layout = 'tree'`: only the same place counts as used; rule 3 for a
  plain folder answers none when `cat <place>/.pikpak-sync.json` finds no marker; the encrypted rule 3 answers none
  without listing).
- [ ] **Step 6: Run** — `... tests\run.ps1` → PASS.
- [ ] **Step 7: Commit**

```bash
git add scripts/lib/GuiActions.ps1 scripts/lib/GuiBackup.ps1 tests/GuiAction.Tests.ps1
git commit -m "feat(app): add a folder anywhere in the tree; set-up subfolders keep their kind" -m "Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

### Task 6: Settings > Encryption > Show — stopped encrypted folders

**Files:**
- Modify: `scripts/lib/GuiActions.ps1` (`Invoke-GuiActionPrivateRemoteList`, `Invoke-GuiActionPrivateDeleteRemote`,
  `Assert-GuiNothingSyncedInside`, `Get-GuiConfiguredRawPlaces`)
- Modify: `gui/ui/settings.js` (`renderRemote`, `deleteRemote`)
- Test: `tests/GuiAction.Tests.ps1` (Context `private.remoteList, private.download and private.deleteRemote`)

**Interfaces:**
- Consumes: Task 3's `Stopped` flags (effective `Stopped` on `Get-SyncFolders` items).
- Produces:
  - `private.remoteList` rows gain `stopped` [bool]: connected and that folder is (effectively) stopped.
  - `Get-GuiConfiguredRawPlaces` gains `[switch]$SkipStopped`; `Assert-GuiNothingSyncedInside` gains `[switch]$AllowStopped`
    (stopped configured folders neither match a place nor an Id); only `private.deleteRemote` passes it.
  - `private.deleteRemote` refuses a connected folder only when it is not stopped: `'{0}' is synced from {1}. Use Stop
    sync on its row on Home first.`

- [ ] **Step 1: Write the failing tests.**

```powershell
It 'private.remoteList marks a folder connected to a stopped entry as stopped, with its PC path'
It 'private.deleteRemote deletes a stopped folder, also with a stopped set-up folder inside it'
It 'private.deleteRemote still refuses a syncing connected folder, and one holding a syncing folder'
It 'private.reconnect still refuses a folder connected to a stopped entry'
```

- [ ] **Step 2: Run to verify they fail** — `-Filter "private.deleteRemote"` → FAIL.
- [ ] **Step 3: Implement the server side; then `settings.js`:** list `!f.connectedTo || f.stopped`; a stopped row shows
  `'Stopped on this PC: ' + f.connectedTo` under the place, and no **Reconnect** button; the delete box adds the
  paragraph `"It is stopped on this PC. If you start it again, it is uploaded again."` for a stopped row.
- [ ] **Step 4: Run** — `... tests\run.ps1`, `node --check gui/ui/settings.js` → PASS.
- [ ] **Step 5: Commit**

```bash
git add scripts/lib/GuiActions.ps1 gui/ui/settings.js tests/GuiAction.Tests.ps1
git commit -m "fix(settings): stopped encrypted folders are listed and can be deleted from PikPak" -m "Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

### Task 7: UI — Home rows, Stop / Start / Remove from list, the add box

**Files:**
- Modify: `gui/ui/app.js` (`rowButtons`, `renderFolders`, `openFolderMenu`; delete `removeFolder`, `removeEncrypted`)
- Modify: `gui/ui/folders.js` (new exports `stopFolder`, `startFolder`, `forgetFolder`; `stopEntry` → `folders.stop`;
  drop the `blockedA` / `blockedB` limits of the same-ID box; `nestedList` → `insideList` for the add boxes;
  `addByCase` stopped case; `addNew` re-renders the list when the tick changes)
- Test: `node --check gui/ui/app.js gui/ui/folders.js`

**Interfaces:**
- Consumes: Task 2 row fields (`Stopped`, `StoppedBy`, `TopLevel`, `StoppedInside`), Task 3 actions, Task 5 identify fields.
- Produces: `stopFolder(f)`, `startFolder(f, all)`, `forgetFolder(f)` in folders.js (same `locked` / `hooks` pattern as
  `pauseFolder`).

Behaviour and copy (exact):
- Stopped row: class `hrow paused`; row buttons **Start sync** (`startFolder(f, false)`) and, when `StoppedInside > 0`,
  **Start sync for all subfolders** (`startFolder(f, true)`), both only when `StoppedBy` is null; otherwise the line
  `Inside ' + StoppedBy + ', which is stopped.` (class `fissue warn`). Menu: **Open folder**, the same Start items,
  **Remove from list** (`TopLevel` only). Nothing else.
- Active row menu: today's items minus the two Stop syncing items, plus **Start sync for all subfolders** when
  `StoppedInside > 0`, then **Stop sync** (`danger`) for every row.
- Stop box: title `Stop syncing ' + f.Name + '?'`; paragraphs `Nothing is deleted: the folder stays on this PC, and its
  copy stays in PikPak.`, `New and changed files in it are no longer synced. It stays on Home, marked Stopped, so you
  can start it again.`, and when rows lie under it: `The ' + n + ' set-up folder(s) inside it stop too.`; ok `Stop sync`.
  Done: `f.Name + ' is stopped. Nothing was deleted.'`
- Start: no box. Done: `f.Name + ' is started. The first sync merges both sides and deletes nothing.'` (with all:
  `f.Name + ' and the folders inside it are started. ...'` same tail).
- Remove from list box: title `Remove ' + f.Name + ' from the list?'`; paragraph `Nothing is deleted: the folder stays on
  this PC and its copy stays in PikPak. If you add it again, it keeps its kind.`; ok `Remove from list`.
- Add box list (`insideList(rows, complete, problem)`), one line per row: `Inside it: <name> (<synced|encrypted>) — `
  + `set up on its own` (syncing) | `paused` | `stopped; it stays stopped` (stopped) | `its ID file says it was set up
  <kind>; it is added <kind> too` (added) | `added <kind>, and stopped like the folder it is in` (added-stopped);
  `Not every folder inside could be checked.` when not complete; the problem text as `msg problem`. Long paths, one
  `msg problem` line each: `The path ' + path + ' is too long to sync: its sync list name would be ' + length + '
  characters, and Windows allows 255. Choose a folder with a shorter path, or shorten the names above it.`
- `addByCase` `copy` at the same path with `c.stopped`: `id.path + ' is set up already and stopped. Use Start sync on its row.'`

- [ ] **Step 1: Implement folders.js, then app.js.**
- [ ] **Step 2: Run** — `node --check gui/ui/app.js` and `node --check gui/ui/folders.js` → no output, exit 0.
- [ ] **Step 3: Commit**

```bash
git add gui/ui/app.js gui/ui/folders.js
git commit -m "feat(gui): Stop sync, Start sync and Remove from list on Home; the add box lists the folders inside" -m "Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

### Task 8: restore.js — a Node test for `restoreArg`

**Files:**
- Modify: `gui/ui/restore.js` (export `buildRestoreArg(s)`; `restoreArg()` returns `buildRestoreArg(rs)`)
- Create: `tests/js/restore.test.mjs`

**Interfaces:**
- Produces: `buildRestoreArg(s)` where `s` has `{ discover, rows, encrypted, keySkipped, fromScan, scanLayout }` (ticked =
  `s.rows.filter(r => r.on)`); same result as today's `restoreArg()`.

- [ ] **Step 1: Check Node can load the module** — `node -e "import('./gui/ui/restore.js').then(m => console.log(typeof m.restoreArg))"`
  → prints `function`. (If it fails on module type, stop and report: the test would need a package.json.)
- [ ] **Step 2: Write the failing test** `tests/js/restore.test.mjs` (`node:test`, `node:assert/strict`, import
  `../../gui/ui/restore.js`):

```js
test('a backup restore: pairs lose Resolved, encrypted entries keep FromPath, settings and saved come along', ...)
test('an encrypted row without a backup entry gets Path, Name and Id', ...)
test('unticked rows and rows without a path are left out', ...)
test('a skipped key sends no encryptedPairs', ...)
test('a scan restore on the tree sends settings {Layout: "tree"}, an old-layout scan sends none, and neither sends saved or filters', ...)
```

- [ ] **Step 3: Run to verify it fails** — `node --test tests/js/` → FAIL (`buildRestoreArg` is not exported).
- [ ] **Step 4: Move the body into `buildRestoreArg`.**
- [ ] **Step 5: Run** — `node --test tests/js/` → PASS; `node --check gui/ui/restore.js` → exit 0.
- [ ] **Step 6: Commit**

```bash
git add gui/ui/restore.js tests/js/restore.test.mjs
git commit -m "test(gui): restoreArg is a pure function with a Node test" -m "Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

### Task 9: Docs and carry-over

**Files:**
- Modify: `docs/README.md` (*Adding a folder*: drop "What the app allows today", say a folder can be added anywhere and
  what the box lists; replace **Stop syncing a folder** with **Stop sync**, **Start sync**, **Start sync for all
  subfolders**, **Remove from list**; *Adding an encrypted folder*: the row's Stop sync paragraph)
- Modify: `docs/HANDOFF.md` (folder-tree section: 4b done, what to try)
- Create: `docs/superpowers/notes/2026-11-25-mirror-tree-part4b-carryover.md` (decisions D1–D13 in one line each, the
  accepted limits, "Carry to 4c/4d")

- [ ] **Step 1: Write the three files** (placeholders only, no real folder names).
- [ ] **Step 2: Run the whole suite, the Node test and the Rust tests once more** → PASS.
- [ ] **Step 3: Commit**

```bash
git add docs/README.md docs/HANDOFF.md docs/superpowers/notes/2026-11-25-mirror-tree-part4b-carryover.md
git commit -m "docs: add anywhere, Stop sync and Start sync" -m "Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

## What 4c builds on

- Home rows carry `Stopped`, `StoppedBy`, `TopLevel`, `StoppedInside`, `Paused`, `Private` per set-up folder (Task 2);
  the tree view nests them by `Local` and adds the not-set-up subfolders on expand.
- `Get-TreeRegionRoot` and `Get-TreeEntries` tell, per folder, whether its kind is set on it or inherited.
- `folders.stop` / `folders.start` (`all`) / `folders.forget` take `name` + `private` and work on any set-up folder, so
  tree rows reuse them; Stop/Start of a not-set-up subfolder (a new entry first) is 4c's to decide.
- `Find-SetUpFolders` is the PC-side scan 4c can reuse for a subtree; the ID index (Reconcile.ps1) gives encrypted names.
