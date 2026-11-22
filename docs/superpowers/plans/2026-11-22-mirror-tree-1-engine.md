# Mirror Tree, Part 1: Tree Engine — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** The sync engine syncs nested plain/encrypted folders as one PikPak tree under `PC-Mirror` that
matches the PC, one bisync session per region, without duplicating files.

**Architecture:** A new `scripts/lib/Tree.ps1` derives, from the two config lists, each folder's kind, its
PikPak place (segments encrypted where the directory is encrypted) and the regions. `Get-SyncFolders` keeps
returning one item per config entry (the GUI depends on that) but with the new places; a new
`Get-SyncRegions` gives the run only region roots, each with the nested folders it must exclude. Encrypted
regions use the existing `private` crypt remote with its base overridden per call. The run refuses to sync
until the config says `Layout = 'tree'` (set by Part 3's migration), so this engine never touches the old
PikPak layout.

**Tech Stack:** Windows PowerShell 5.1, Pester 5.7.1, rclone v1.75.2.

**Spec:** `docs/superpowers/specs/2026-11-22-mirror-tree-design.md`

## The whole project (four plans, one branch)

All four plans run on one branch, `mirror-tree` (worktree `.worktrees/mirror-tree`), merged to `main` only
after Part 3, because Part 1 alone would sync into a layout the live PikPak data is not in yet.

1. **Tree engine** (this plan): places, regions, filters, crypt override, config rules, layout gate.
2. **IDs and reconcile:** an ID file in every directory, the ID index, the before-sync reconcile with
   server-side moves, duplicate-ID handling, kind recorded in ID files.
3. **Migration:** move live data from `PC-Private` and old `Remote` places into the tree, verify, delete
   `PC-Private`, set `Layout = 'tree'`.
4. **App:** tree view with plain/encrypted and syncing/paused/stopped, Start sync / Stop sync / Start sync for
   all subfolders, add box without overlap refusals, conversions (`Convert.ps1`) on the new places, backup
   carrying `Stopped`.

Part 1's GUI stays as it is: its overlap refusals (`Get-GuiPairOverlapMessage`,
`Get-GuiPrivateOverlapMessage`) keep refusing nesting until Part 4.

## Global Constraints

- Windows PowerShell 5.1 compatible: no `??`, `?:`, `&&`, `-AsHashtable`.
- Tests: Pester 5.7.1 via `powershell -NoProfile -File tests\run.ps1 [-Filter <name>]`; all suites green at
  every commit.
- rclone v1.75.2. Comparison stays `size,modtime`; never `--checksum`; never `--crypt-strict-names`.
- The encryption key never appears on a command line: encrypted regions use
  `private,remote='<remote>:<path>':<leaf>` (named remote `private`, base overridden).
- rclone has no `cryptencode`; encrypted names come from `rclone cryptdecode --reverse private: <name>...`.
- A plain region containing an encrypted folder excludes it on **both** sides: `- /<rel>/**` and
  `- /<rel parent>/<encrypted leaf>/**`. An encrypted region excludes nested folders with `- /<rel>/**` only.
- Encrypted regions: no `--backup-dir2`. `--backup-dir1` (LocalHolding) stays for every region.
- Plain regions keep `--exclude-if-present .pikpak-encrypted.json`.
- Live PikPak tests use files ≤ 1 MB (free account).

## Review Focus

1. **Folder names with `'`, `[`, `*`, `{`, spaces or diacritics** — the override string doubles `'`, filter
   rules escape glob characters, splitting a remote path ignores `:` inside quotes (Tasks 1, 4).
2. **The encrypted-names call fails** (no `private` remote, rclone error) — the region whose filters need an
   encrypted name is skipped with issue `crypt-names-failed`; it is never synced without its PikPak-side
   exclude (which would download gibberish onto the PC) (Tasks 3, 7).
3. **Encrypted folder directly under a drive root** (`D:\Private`) — base `pikpak:PC-Mirror/D` (Task 4).
4. **Paths differing only in case or trailing `\`** (`D:\NF` vs `d:\nf\A\`) — nesting is found through
   `ConvertTo-PrefixKey` (Tasks 2, 6).
5. **A stopped or paused folder nested in a running region of the same kind** — excluded from the parent's
   region, so the parent never sees its files as deleted (Tasks 2, 4).

---

## File Structure

- Create `scripts/lib/Tree.ps1` — tree model: entries, kinds, effective stopped/paused, plain places,
  encrypted names, PikPak places, regions and their excludes.
- Modify `scripts/lib/_load.ps1` — load `Tree.ps1` after `RcloneArgs.ps1`.
- Modify `scripts/lib/RcloneArgs.ps1` — quote-aware remote paths; bisync args per region kind.
- Modify `scripts/lib/Filters.ps1` — `New-RegionFilterRules` replaces `New-PairFilterRules`.
- Modify `scripts/lib/Run.ps1` — `New-SyncFolder`/`Get-SyncFolders` on Tree, `Get-SyncRegions`, filter file,
  identity, layout gate, prune targets.
- Modify `scripts/lib/Config.ps1` — `Layout`, `Stopped`, relaxed overlap rules, derived `Remote`.
- Tests: create `tests/Tree.Tests.ps1`, `tests/TreeIntegration.Tests.ps1`; modify `tests/RcloneArgs.Tests.ps1`,
  `tests/Filters.Tests.ps1`, `tests/Config.Tests.ps1`, `tests/Run.Tests.ps1`.

---

### Task 0: Branch

- [ ] **Step 1:** Create worktree `.worktrees/mirror-tree` on new branch `mirror-tree` from `main`
  (superpowers:using-git-worktrees). Run `powershell -NoProfile -File tests\run.ps1`; expected: all pass.

### Task 1: Quote-aware remote paths

**Files:** Modify `scripts/lib/RcloneArgs.ps1`; Test `tests/RcloneArgs.Tests.ps1`

**Interfaces — Produces:**
- `Split-RemoteSpec -Path <string>` → `@{ Remote = <string>; Path = <string> }`, split at the first `:` not
  inside single quotes. Throws `not a remote path: <p>` when there is none or `Remote` is empty.
- `ConvertTo-RcloneQuoted -Value <string>` → `'<value with every ' doubled>'`.
- `Join-RemoteChild` keeps its signature, now built on `Split-RemoteSpec`.

- [ ] **Step 1: Write the failing tests** in `Describe 'Split-RemoteSpec'` and `Describe 'Join-RemoteChild'`:

```powershell
It 'splits a plain remote path' {
    $r = Split-RemoteSpec -Path 'pikpak:PC-Mirror/D/x'
    $r.Remote | Should -Be 'pikpak'; $r.Path | Should -Be 'PC-Mirror/D/x'
}
It 'ignores colons inside a quoted override' {
    $r = Split-RemoteSpec -Path "private,remote='pikpak:PC-Mirror/D':Private"
    $r.Remote | Should -Be "private,remote='pikpak:PC-Mirror/D'"; $r.Path | Should -Be 'Private'
}
It 'handles a doubled quote inside the override' {
    $r = Split-RemoteSpec -Path "private,remote='pikpak:PC-Mirror/D/Bob''s':A"
    $r.Path | Should -Be 'A'
}
It 'throws on a local path' { { Split-RemoteSpec -Path 'D' } | Should -Throw '*not a remote path*' }
It 'quotes and doubles single quotes' { ConvertTo-RcloneQuoted -Value "D/Bob's" | Should -Be "'D/Bob''s'" }
It 'Join-RemoteChild appends under an override' {
    Join-RemoteChild -Base "private,remote='pikpak:PC-Mirror/D':Private" -Parts @('RCLONE_TEST') |
        Should -Be "private,remote='pikpak:PC-Mirror/D':Private/RCLONE_TEST"
}
```

- [ ] **Step 2:** Run `tests\run.ps1 -Filter RemoteSpec`; expected FAIL (function not defined).
- [ ] **Step 3:** Implement both functions; rewrite `Join-RemoteChild` as
  `Join-RemotePath $s.Remote (@($s.Path) + @($Parts))` with `$s = Split-RemoteSpec $Base`.
- [ ] **Step 4:** Run `tests\run.ps1 -Filter RcloneArgs`; expected PASS (old tests included).
- [ ] **Step 5:** Commit `feat(tree): quote-aware remote paths`.

### Task 2: Tree model

**Files:** Create `scripts/lib/Tree.ps1`; Modify `scripts/lib/_load.ps1`; Test `tests/Tree.Tests.ps1`

**Interfaces — Produces** (every path compared through `ConvertTo-PrefixKey`):
- `Get-TreeEntries -Config` → one hashtable per config entry, both lists:
  `@{ Kind = 'pair'|'private'; Entry = <config hashtable>; Local = <path>; Key = <prefix key>;
     Parent = <nearest strictly-enclosing tree entry or $null>; Stopped = <bool, own or any ancestor's>;
     Paused = <bool, own or any ancestor's> }`. Emitted unrolled.
- `Get-DirectoryKind -Config -Path` → `'pair'|'private'`: the kind of the nearest entry whose `Key` is a prefix
  of the path's key (itself included); `'pair'` when none.
- `Get-PlainPlace -Path` → plain-text relative place: drive letter, then the path's segments, `/`-joined
  (`H:\NewFolder\New folder` → `H/NewFolder/New folder`). This is the value a pair's `Remote` must equal.
- `Get-PlaceSegments -Config -Path` → one `@{ Name; Encrypted = <bool> }` per segment after `PC-Mirror`
  (drive letter first, never encrypted); a segment is encrypted when `Get-DirectoryKind` of the directory
  ending at that segment is `'private'`.

- [ ] **Step 1: Write failing tests** with this config (in `BeforeAll`):
  `Pairs = @(@{Name='P';Local='D:\Parent';Remote='D/Parent';Priority=1}, @{Name='B';Local='D:\Parent\E\B';Remote='D/Parent/E/B';Priority=1})`,
  `PrivatePaths = @(@{Name='E';Path='D:\Parent\E'}, @{Name='S';Path='d:\parent\e\b\s\';Stopped=$true})`.

```powershell
It 'finds the nearest enclosing entry' {
    $b = @(Get-TreeEntries -Config $cfg | Where-Object { $_.Entry.Name -eq 'B' })[0]
    $b.Parent.Entry.Name | Should -Be 'E'
}
It 'inherits Stopped from an ancestor' {
    $c = $cfg.Clone(); $c.Pairs = @(@{Name='P';Local='D:\Parent';Remote='D/Parent';Priority=1;Stopped=$true}) + @($cfg.Pairs[1])
    @(Get-TreeEntries -Config $c | Where-Object { $_.Entry.Name -eq 'B' })[0].Stopped | Should -BeTrue
}
It 'kind of a plain dir inside an encrypted folder inside a plain folder' {
    Get-DirectoryKind -Config $cfg -Path 'D:\Parent\E\x' | Should -Be 'private'
    Get-DirectoryKind -Config $cfg -Path 'D:\Parent\E\B\y' | Should -Be 'pair'
    Get-DirectoryKind -Config $cfg -Path 'C:\Elsewhere' | Should -Be 'pair'
}
It 'plain place' { Get-PlainPlace -Path 'H:\NewFolder\New folder\' | Should -Be 'H/NewFolder/New folder' }
It 'segments are encrypted exactly where the directory is encrypted' {
    $s = @(Get-PlaceSegments -Config $cfg -Path 'D:\Parent\E\B')
    ($s | ForEach-Object { '{0}:{1}' -f $_.Name, $_.Encrypted }) -join ' ' |
        Should -Be 'D:False Parent:False E:True B:False'
}
```

- [ ] **Step 2:** Run `tests\run.ps1 -Filter Tree`; expected FAIL.
- [ ] **Step 3:** Implement in `Tree.ps1`; add `'Tree.ps1'` after `'RcloneArgs.ps1'` in `_load.ps1`.
- [ ] **Step 4:** Run `tests\run.ps1 -Filter Tree`; expected PASS.
- [ ] **Step 5:** Commit `feat(tree): folder kinds, nesting and plain places`.

### Task 3: Encrypted names

**Files:** Modify `scripts/lib/Tree.ps1`; Test `tests/Tree.Tests.ps1`

**Interfaces — Produces:**
- `ConvertTo-EncryptedNames -Config -Names <string[]>` → hashtable name → encrypted name. One
  `Invoke-RcloneOutput -Arguments @('cryptdecode', '--reverse', '<PrivateRemote>:', <names...>)` for the names
  not cached; output lines are `<name> \t <encrypted>` (split on tab, trim both). Cache: `$script:TreeCryptCache`
  (process lifetime). Throws `crypt-names-failed: <detail>` on a non-zero exit or a missing name in the output.

- [ ] **Step 1: Write failing tests** (mock `Invoke-RcloneOutput`):

```powershell
It 'parses rclone cryptdecode --reverse output and caches it' {
    Mock Invoke-RcloneOutput { [pscustomobject]@{ ExitCode = 0; Output = @("E `t gfrb4ecf4n937h7jpge2o9evhk") } }
    $script:TreeCryptCache = @{}
    (ConvertTo-EncryptedNames -Config @{ PrivateRemote = 'private' } -Names @('E'))['E'] | Should -Be 'gfrb4ecf4n937h7jpge2o9evhk'
    $null = ConvertTo-EncryptedNames -Config @{ PrivateRemote = 'private' } -Names @('E')
    Should -Invoke Invoke-RcloneOutput -Times 1 -Exactly -ParameterFilter { $Arguments[0] -eq 'cryptdecode' -and $Arguments[1] -eq '--reverse' -and $Arguments[2] -eq 'private:' }
}
It 'throws crypt-names-failed on an rclone error' {
    Mock Invoke-RcloneOutput { [pscustomobject]@{ ExitCode = 1; Output = @() } }
    $script:TreeCryptCache = @{}
    { ConvertTo-EncryptedNames -Config @{ PrivateRemote = 'private' } -Names @('X') } | Should -Throw 'crypt-names-failed*'
}
```

- [ ] **Step 2:** Run `-Filter Tree`; expected FAIL. **Step 3:** Implement. **Step 4:** Run; expected PASS.
- [ ] **Step 5:** Commit `feat(tree): encrypted names via cryptdecode --reverse`.

### Task 4: Places and regions

**Files:** Modify `scripts/lib/Tree.ps1`, `scripts/lib/Run.ps1:28-77`; Test `tests/Tree.Tests.ps1`,
`tests/Run.Tests.ps1`

**Interfaces — Consumes:** Tasks 1–3. **Produces:**
- `Get-RemotePlace -Config -TreeEntry` → the entry's bisync path:
  - pair: `Join-RemotePath $Config.Remote (@($Config.MirrorRoot) + <segments, each Encrypted one replaced by its encrypted name>)`;
  - private: `'{0},remote={1}:{2}' -f $Config.PrivateRemote, (ConvertTo-RcloneQuoted "<Remote>:<MirrorRoot>/<PikPak segments of the parent directory>"), <leaf name>`
    when its parent directory is plain; when the parent is encrypted (a same-kind nested entry), the enclosing
    region root's place joined with the relative path (`Join-RemoteChild`).
  - Encrypted names are fetched only when a segment needs one.
- `New-SyncFolder` keeps its keys; `RemotePath` = `Get-RemotePlace`; pair `Remote` = `Get-PlainPlace`;
  private `HoldRemote` = `$null`; new keys `Stopped`, `Paused` (effective, from `Get-TreeEntries`), `Depth`
  (number of enclosing entries), `TopPriority` (priority of the top-most enclosing entry; private top-level = 0).
- `Get-SyncFolders -Config` → one item per config entry (stopped ones included), order unchanged in spirit:
  by `TopPriority`, then top-level name, then `Depth`.
- `Get-SyncRegions -Config` → the `Get-SyncFolders` items that are region roots (not `Stopped`, and the
  nearest enclosing entry has the other kind or there is none), each with `Excludes` = one
  `@{ PcRel = <relative path, '\'-joined>; EncLeaf = <encrypted leaf or $null> }` per entry strictly inside it
  that is (a) a region root of the other kind, or (b) effectively `Stopped` or `Paused` — skipping any entry
  already inside an excluded one. `EncLeaf` is set only when the region is a pair and the excluded entry is
  private. A region whose excludes or place could not get encrypted names gets `CryptError = <message>`
  instead of throwing.

- [ ] **Step 1: Write failing tests** (mock `Invoke-RcloneOutput` to return `"<n> `t enc-<n>"` per requested
  name). Config: Pairs `P` = `D:\Parent`, `B` = `D:\Parent\E\B`, `Q` = `D:\Parent\Q` (`Stopped`);
  PrivatePaths `E` = `D:\Parent\E`, `T` = `D:\Top` .

```powershell
It 'places a plain folder inside an encrypted one' {
    (@(Get-SyncFolders -Config $cfg) | Where-Object Name -eq 'B').RemotePath | Should -Be 'pikpak:PC-Mirror/D/Parent/enc-E/B'
}
It 'places an encrypted folder through the overridden crypt remote' {
    (@(Get-SyncFolders -Config $cfg) | Where-Object Name -eq 'E').RemotePath | Should -Be "private,remote='pikpak:PC-Mirror/D/Parent':E"
}
It 'places an encrypted folder at a drive root' {
    (@(Get-SyncFolders -Config $cfg) | Where-Object Name -eq 'T').RemotePath | Should -Be "private,remote='pikpak:PC-Mirror/D':Top"
}
It 'regions: P excludes E on both sides and the stopped Q; E excludes B' {
    $r = @(Get-SyncRegions -Config $cfg)
    # T: top-level private (TopPriority 0). P, E, B share top-level P (Priority 1): then depth 0, 1, 2.
    ($r | ForEach-Object Name) -join ',' | Should -Be 'T,P,E,B'
    $p = $r | Where-Object Name -eq 'P'
    ($p.Excludes | ForEach-Object { '{0}|{1}' -f $_.PcRel, $_.EncLeaf }) -join ';' | Should -Be 'E|enc-E;Q|'
    (($r | Where-Object Name -eq 'E').Excludes | ForEach-Object PcRel) -join ';' | Should -Be 'B'
}
It 'a same-kind nested folder is not its own region' {
    $c = $cfg.Clone(); $c.Pairs = @($cfg.Pairs) + @(@{ Name = 'N'; Local = 'D:\Parent\N'; Remote = 'D/Parent/N'; Priority = 1 })
    @(Get-SyncRegions -Config $c | Where-Object Name -eq 'N').Count | Should -Be 0
}
It 'quotes an apostrophe in the base' {
    $c = @{ Remote='pikpak'; PrivateRemote='private'; MirrorRoot='PC-Mirror'; Pairs=@(); PrivatePaths=@(@{Name='A';Path="D:\Bob's\A"}) }
    (@(Get-SyncFolders -Config $c))[0].RemotePath | Should -Be "private,remote='pikpak:PC-Mirror/D/Bob''s':A"
}
It 'marks a region CryptError when names cannot be fetched' {
    Mock Invoke-RcloneOutput { [pscustomobject]@{ ExitCode = 1; Output = @() } }
    $script:TreeCryptCache = @{}
    (@(Get-SyncRegions -Config $cfg) | Where-Object Name -eq 'P').CryptError | Should -BeLike 'crypt-names-failed*'
}
```

- [ ] **Step 2:** Run `-Filter Tree`; expected FAIL.
- [ ] **Step 3:** Implement `Get-RemotePlace`, `Get-SyncRegions`; rewrite `New-SyncFolder`/`Get-SyncFolders`
  to take tree entries. In `Get-SyncFolders`, a `CryptError` while computing a place sets the item's
  `RemotePath` to `$null` and `CryptError` (never throws: the GUI lists folders with it).
- [ ] **Step 4:** Run `tests\run.ps1`; fix every existing test that pinned old `RemotePath` values
  (`private:<Name>`, `pikpak:PC-Mirror/<Remote>` with a non-derived `Remote`) by changing the test config to
  derived `Remote` values — never by changing the rule. Expected: all PASS.
- [ ] **Step 5:** Commit `feat(tree): PikPak places and regions`.

### Task 5: Region filters

**Files:** Modify `scripts/lib/Filters.ps1:13-37`, `scripts/lib/Run.ps1:88-108`; Test `tests/Filters.Tests.ps1`

**Interfaces — Consumes:** `Get-SyncRegions` items. **Produces:**
`New-RegionFilterRules -Region <hashtable> -GlobalRulesPath <string>` → for each exclude, `- <ConvertTo-RcloneFilterPath PcRel>/**`, then (when `EncLeaf`) `- <filter path of PcRel's parent>/<EncLeaf>/**`;
all excludes before the global rules. `New-PairFilterRules` is removed; `Update-FolderFilterFile -Config -Folder` uses
`New-RegionFilterRules` for both kinds (an encrypted region now has excludes too).

- [ ] **Step 1: Write failing tests:**

```powershell
It 'plain region excludes an encrypted child on both sides, before global rules' {
    $region = @{ Kind = 'pair'; Excludes = @(@{ PcRel = 'x\[E]'; EncLeaf = 'enc-E' }) }
    @(New-RegionFilterRules -Region $region -GlobalRulesPath $globalFile) |
        Should -Be @('- /x/\[E\]/**', '- /x/enc-E/**', '- *.tmp', '- Thumbs.db')
}
It 'encrypted region excludes a plain child by its PC path only' {
    $region = @{ Kind = 'private'; Excludes = @(@{ PcRel = 'B'; EncLeaf = $null }) }
    @(New-RegionFilterRules -Region $region -GlobalRulesPath $globalFile)[0..1] | Should -Be @('- /B/**', '- *.tmp')
}
```

- [ ] **Step 2:** Run `-Filter Filters`; expected FAIL. **Step 3:** Implement; replace the old
  `New-PairFilterRules` tests with region equivalents. **Step 4:** Run `tests\run.ps1`; expected PASS.
- [ ] **Step 5:** Commit `feat(tree): region filters exclude nested folders on both sides`.

### Task 6: Bisync arguments and identity

**Files:** Modify `scripts/lib/RcloneArgs.ps1:20-70`, `scripts/lib/Run.ps1:110-121`; Test
`tests/RcloneArgs.Tests.ps1`, `tests/Run.Tests.ps1`

- [ ] **Step 1: Write failing tests:**
  - `New-BisyncArgs` for a private region has no `--backup-dir2` and still has `--backup-dir1`; path2 is the
    region's `RemotePath` verbatim (override string).
  - For a pair region `--backup-dir2` is `pikpak:PC-Holding/<yyyy-MM-dd>/<Name>` and
    `--exclude-if-present .pikpak-encrypted.json` is present.
  - `Get-FolderIdentity` of a pair and a private folder both hash `<local lower>|<RemotePath lower>`; two pairs
    whose `RemotePath` differs only by an encrypted segment get different identities.
- [ ] **Step 2:** Run `-Filter RcloneArgs`; expected FAIL. **Step 3:** Implement (skip `--backup-dir2` when
  `HoldRemote` is `$null`). **Step 4:** Run `tests\run.ps1`; expected PASS.
- [ ] **Step 5:** Commit `feat(tree): encrypted regions without PikPak holding; identity from place`.

### Task 7: Config rules

**Files:** Modify `scripts/lib/Config.ps1:106-299`; Test `tests/Config.Tests.ps1`

**Produces:** `Test-MirrorConfig` changes:
- **Removed:** pair locals nested (`same or nested folder`), pair remotes nested, nested private paths, pair
  inside a private path.
- **Kept:** same path twice in one list; the same path in both lists (`is itself a private path`); LocalHolding
  outside every folder; remote roots distinct; names unique per list.
- **Added:** `Stopped` must be `[bool]` when present (`<label> Stopped must be $true or $false.`); `Layout`
  when present must be `'tree'` (`Layout must be 'tree'.`); when `Layout -eq 'tree'`, each pair's `Remote`
  must equal `Get-PlainPlace $Local` compared with `ConvertTo-RemoteKey`
  (`Pair '<Name>' remote '<Remote>' must be '<derived>' (the folder's place in PikPak follows its path).`).

- [ ] **Step 1: Write failing tests:** nested pairs pass; nested private paths pass; a pair inside a private
  path passes; `Stopped = 'yes'` fails with the message above; `Layout='tree'` with `Remote='X/Y'` for
  `D:\Music` fails with `must be 'D/Music'`; without `Layout` the same config passes. Replace the old tests at
  `tests/Config.Tests.ps1` lines 150, 325, 344, 364 (they assert the removed refusals) with these.
- [ ] **Step 2:** Run `-Filter Config`; expected FAIL. **Step 3:** Implement. **Step 4:** Run
  `tests\run.ps1`; expected PASS (GuiAction tests still pass: the GUI keeps its own refusals until Part 4).
- [ ] **Step 5:** Commit `feat(tree): config allows nesting; Stopped, Layout, derived Remote`.

### Task 8: Run on regions, layout gate

**Files:** Modify `scripts/lib/Run.ps1:212-560`; Test `tests/Run.Tests.ps1`

**Produces:**
- Before step 5 (the bisync loop), when `$Config['Layout'] -ne 'tree'`: no bisync at all; issue kind
  `layout-migration-needed`, message `PikPak needs to be reorganised for the new folder tree. Open PikPak Sync to start it.`;
  notified once like other issues; the run result is not a failure.
- The loop iterates `Get-SyncRegions` (not `Get-SyncFolders`); `Test-FolderIdBeforeSync -AllFolders` gets
  `Get-SyncFolders`. A region with `CryptError`: skipped, issue kind `crypt-names-failed` with the message,
  nothing synced. A region whose `Paused` is true: skipped silently (as today).
- Prune targets: `pikpak:PC-Holding` and `LocalHolding` only (`private:_holding` is dropped).

- [ ] **Step 1: Write failing tests** (existing `New-TestConfig` + `Mock Invoke-Rclone`):
  - config without `Layout`: `Invoke-Rclone` never called with `bisync`; result issues contain
    `layout-migration-needed`.
  - `Layout='tree'`, plain parent with encrypted child: two bisync calls; the parent's filters file contains
    `- /E/**` and `- /enc-E/**`.
  - `crypt-names-failed`: cryptdecode mock exits 1 → the parent region is not bisynced; issue present; a
    separate unrelated pair still syncs.
  - prune: no target starting with `private:`.
- [ ] **Step 2:** Run `-Filter Run`; expected FAIL. **Step 3:** Implement; update existing Run tests'
  `New-TestConfig` to add `Layout = 'tree'` and derived `Remote` values. **Step 4:** Run `tests\run.ps1`;
  expected PASS.
- [ ] **Step 5:** Commit `feat(tree): run syncs regions; refuses the old layout`.

### Task 9: Real-rclone integration test

**Files:** Create `tests/TreeIntegration.Tests.ps1`

Uses a throwaway rclone config in `$TestDrive` (`$env:RCLONE_CONFIG`, restored in `AfterAll`): `pikpak` =
`alias` of `$TestDrive\cloud`; `private` = crypt over `pikpak:PC-Private` with password/salt `testpw`/`testsalt`
(`--obscure`). Tree on disk under `$TestDrive\pc\D\...` is not possible (drive letter), so the test builds a
config whose folders are under `$TestDrive` and asserts places relative to the alias root. Skip the suite with
`-Skip:(-not (Get-Command rclone -ErrorAction SilentlyContinue))`.

- [ ] **Step 1: Write the test:** Parent (plain) with `s1.txt`, `E` (encrypted) with `e.txt`, `E\B` (plain)
  with `b.txt`. `Invoke-MirrorRun` twice (second after adding `s2.txt`). Assert under the alias root:
  `<place of Parent>/s1.txt` and `s2.txt` readable; one directory named the encrypted name of `E` containing
  an encrypted file name and a readable `B/b.txt`; **no** directory named `E` readable and no second copy of
  `B` under an encrypted name; the PC tree has no new directory with an encrypted name.
- [ ] **Step 2:** Run `tests\run.ps1 -Filter TreeIntegration`; expected PASS (it exercises Tasks 1–8; if it
  fails, fix the engine, not the test).
- [ ] **Step 3:** Run the whole suite; expected PASS. Commit `test(tree): end-to-end tree sync with real rclone`.
