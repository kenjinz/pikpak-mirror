# Mirror Tree, Part 4c: Tree View on Home — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Home lists the top-level set-up folders, each expandable one level at a time into its PC subtree, every row
showing its name, a plain/encrypted badge, whether that kind is set on the folder or inherited, and its state
(syncing, paused, stopped), with **Stop sync** / **Start sync** / **Start sync for all subfolders** on the rows,
including **Stop sync** on a subfolder that is not set up yet.

**Architecture:** A new read action `folders.tree` lists one level under a folder from the PC only (directories, their
ID files and the ID index in `<StateDir>\id-index.json`; no rclone, no PikPak request), capped and time-boxed. The UI
keeps the status rows (`status`) as the source of each set-up folder's state and derives an inherited row's kind and
state from its nearest set-up ancestor's row, in a pure module `gui/ui/tree.js` with Node tests. A new write action
`folders.stopInside` records a not-set-up subfolder as a stopped entry of its inherited kind (4b's record builder
`Add-GuiRecordEntries`), so it is excluded from its parent's region on both sides; its first Start is 4b's
`folders.start` merge.

**Tech Stack:** Windows PowerShell 5.1, Pester 5.7.1, plain-JS UI in `gui/ui` (Node `node:test`), Tauri bridge
(`gui/src-tauri/src/bridge.rs`, `cargo test`).

**Spec:** `docs/superpowers/specs/2026-11-25-mirror-tree-part4-scope.md` (section *4c*), binding design
`docs/superpowers/specs/2026-11-22-mirror-tree-design.md` (*Showing the tree*, *Adding, stopping, re-adding*,
*Config*, *Region syncs and what each skips*, *ID files in every directory*). Background:
`docs/superpowers/notes/2026-11-25-mirror-tree-part4b-carryover.md` ("Carry to 4c / 4d", D1-D13, R1-R4) and the 4b
plan `docs/superpowers/plans/2026-11-25-mirror-tree-4b-add-stop-start.md`.

## How it works today (read before any task)

- **Home rows.** `Get-GuiStatus` (`scripts/lib/Gui.ps1` ~39) gives one row per set-up folder, pairs first, then
  encrypted folders: `{ Name, Local, Private, Pill, PillTone, Issue, IssueKind, Paused, Missing, Id, Stopped,
  StoppedBy, TopLevel, StoppedInside, InsidePair }`. `Paused` and `Stopped` are effective (own flag or an enclosing
  entry's). **Every set-up folder, nested ones included, is its own flat row** (4b D12). `app.js` `renderFolders`
  (~329) draws them, `rowButtons` (~303) puts Start sync / Resume / Locate on the row, `openFolderMenu` (~368) holds
  Open folder, Stop sync, Start sync (for all subfolders), Remove from list (stopped top-level only), Pause, kind
  change, Repair, Give a new ID. A row is matched by `name` + `private` in every action.
- **Stop / Start / Remove from list** (`GuiActions.ps1` ~433-607): `folders.stop` sets own `Stopped` on the entry and
  every entry under it (`Set-GuiRawStopped`), then writes a missing encrypted top marker
  (`Write-GuiEncryptedMarkerIfMissing`, failure logged by config Id and exception type only, 4b R1). `folders.start`
  (`all`) marks `ResyncPending` on started region roots under the sync lock before saving. `folders.forget` only for a
  stopped top-level entry. UI wrappers `stopFolder` / `startFolder` / `forgetFolder` in `folders.js` (~141-205,
  `locked`, `hooks.confirmBox`, `doneWithWarning`, `hooks.refresh`).
- **Records.** `Add-GuiRecordEntries -Raw -Records` (~675) turns `@{ Path; Kind; Id; Stopped }` into raw entries
  named uniquely against `-Raw` (pair: `New-MirrorPair`, which on `Layout = 'tree'` sets `Remote` to the derived
  place; encrypted: `@{ Path; Name = New-ConversionPrivateName (the leaf, made unique); Id }`), emitted unrolled and
  appended to `-Raw`. `Write-GuiRecordLog` (~747) names a PC path only for a pair outside every encrypted folder.
- **Engine.** `Get-TreeEntries` (Tree.ps1) gives `Kind, Entry, Local, Key, Parent, Stopped, Paused` (effective).
  `Get-TreeKindOf -Entries -Key` gives the kind a path inherits. `Get-SyncRegions` excludes every Stopped or Paused
  entry from its enclosing region on both sides, so a stopped nested entry of the same kind is left alone (pinned with
  real rclone by `tests/StopStartIntegration.Tests.ps1`, entry `Kept`).
- **PC scans.** `Find-SetUpFolders` (Marker.ps1 ~173) shows the pattern: `IO.DirectoryInfo`, never follow
  `ReparsePoint`, a `Stopwatch` budget, `Complete = $false` on give-up or unreadable. `Read-DirectoryId -Path`
  (IdFile.ps1) gives `@{ Id; Kind; Set }` or `$null` (missing, unreadable, invalid alike). `Get-IdIndex -Config`
  (Reconcile.ps1 ~42) gives an ordinal table `id -> @{ Path; Flags; Kind }`, never throws.
- **Logging hazard.** `Invoke-GuiRequest` (~366) logs an unexpected exception's message and position. .NET IO
  exceptions and `Write-FolderMarker` carry the folder's path in their message, so any IO call reachable from the new
  actions must catch its own exceptions.
- **Bridge.** `action_timeout` (`bridge.rs` ~93, default 120 s), `is_write_action` (~122) and the test arrays
  `action_timeout_table` (~466) / `write_action_table` (~493); `PUSH_AFTER` in `gui/ui/bridge.js` (~20).
- **JS tests.** `node --test tests/js/` from the repo root (Node 22.7+, no package.json); a module under test must not
  import `bridge.js` or touch the DOM at load (see `tests/js/restore.test.mjs`).

## Decisions (controller; the owner may revisit)

- D1. **Top level.** Home lists only rows with `TopLevel` (no enclosing set-up folder). A nested set-up folder appears
  only in its place, when its parent (and each folder between) is expanded. So a problem is not hidden: a row whose
  subtree holds rows needing attention says so while collapsed ("2 folders inside need attention."), and
  `StoppedInside` keeps **Start sync for all subfolders** on it (4b). Top-level order stays the status order.
- D2. **Expand** is `folders.tree { path }`, a read action: one level, from the PC listing, the listed children's ID
  files and the ID index. Allowed for a set-up folder or any folder under one; never a PikPak or rclone call.
- D3. **Safety on big trees.** Children sorted by name (ordinal, ignoring case); at most **200** children per level
  that are neither set-up folders nor hold one; set-up folders and folders on the way to one are always listed (never
  behind "N more"). The listing gives up after **10 s** (`complete = false`, what was found is shown). Bridge timeout
  for `folders.tree`: **45 s**.
- D4. **What is listed.** Directories only, so `.pikpak-id`, the top markers and every other file never show. Reparse
  points (junctions, symlinks) are listed as `link` rows and never entered (rclone does not follow them either). A
  child that cannot be read is listed `unreadable`. A configured folder under the expanded one whose directory is
  gone shows as a `missing` child (also every missing folder on the way to it). `LocalHolding`, `StateDir` and the
  app's own folder are never listed.
- D5. **Where state comes from.** A set-up child row is its status row (same pill, buttons, menu). A not-set-up child
  takes kind and state from its nearest set-up ancestor's status row (`ownerRow`), so the 10/60 s status poll keeps
  it current without touching the disk. Expanded levels are re-listed after any change made from Home and on
  re-expand, never by the poll.
- D6. **Stop sync on a not-set-up subfolder** (controller ruling) is `folders.stopInside { path }`: one save that
  appends an entry of the **inherited** kind with its own `Stopped = $true` (built by `Add-GuiRecordEntries` from one
  record `@{ Path; Kind; Id; Stopped = $true }`) and sets own `Stopped` on every configured entry under it (as
  `folders.stop`). The ID is the one in its ID file (a new one when it has none or an invalid one). After the save:
  its ID file is rewritten `set:true` with the same ID and kind, and an encrypted one gets its top marker
  (`Write-GuiEncryptedMarkerIfMissing`), both best effort. **No subtree scan and no `Get-AddTreePlan`**: stopping must
  never be held back by a copied folder deep inside, and the inherited kind changes no folder's kind, so the plan
  would record nothing. Refused inside a stopped or paused folder, on a set-up folder, a link, a folder whose ID file
  says it was set up as the other kind, and a folder whose ID another configured folder has. Once stopped it is a
  set-up folder (kind set on it): Start sync is 4b's `folders.start` (first sync a merge); it stays on the list after
  Start, and Remove from list is not offered (it is nested).
- D7. **The new entry's Name** (a label and state key): pair as `New-MirrorPair` names it, encrypted as
  `New-ConversionPrivateName` (its leaf, made unique), the same as every add and record today. The action's log line
  names the PC path only for a folder outside every encrypted folder; otherwise it names the new config Id. Its Name
  goes to the app only. (Pre-existing, carried to 4d: `Run.ps1` ~600 and ~685 log an encrypted entry's Name.)
- D8. **Badge and state.** Every row (top and child) shows a kind tag `Encrypted` or `Plain`; an inherited kind reads
  `Encrypted · inherited` / `Plain · inherited`. A set-up row keeps its status pill; a not-set-up row's pill is
  `Syncing` (ok tone), `Paused` or `Stopped` (wait tone). The `Encrypted` tag of a set-up encrypted row keeps the
  PikPak-name tooltip (`pikpakTip`).
- D9. **Not synced yet.** A not-set-up child whose ID is not in the ID index at its path, while its state is syncing,
  shows the line "Not synced yet." (from the PC only; nothing is asked of PikPak).
- D10. **Other-kind ID file.** A not-set-up child whose ID file says `set:true` with the other kind (a folder the
  engine holds back with `folder-identity-mismatch`) shows "Its ID file says it was set up as an encrypted (a synced)
  folder. Use Add a folder on it to keep that kind." and offers no Stop sync.

## Global Constraints

- Every script runs on **Windows PowerShell 5.1**: no `?:`, `??`, `?.`, `&&`/`||`, `-AsHashtable`, or pwsh-only
  cmdlets. `.ps1` sources stay ASCII (build non-ASCII test names with `[char]` codes).
- Pester **5.7.1**. Unit tests never touch the network, the user's rclone config or real rclone.
- ID file `.pikpak-id` (`{"id","kind":"pair|private","set"}`), top markers `.pikpak-sync.json` /
  `.pikpak-encrypted.json`; ID index `<StateDir>\id-index.json`.
- **Never put an encrypted folder's PC path or decrypted name in a log or notification** (`Write-GuiLog`,
  `Write-MirrorLog`, `Send-MirrorToast`). A folder inside an encrypted one counts as encrypted for this rule. Messages
  returned to the app may name paths.
- **A folder's kind never changes as a side effect.** Stopping never deletes data on the PC or in PikPak. The first
  sync after Start is a merge.
- Expanding a folder makes **no PikPak or rclone request**.
- Functions returning arrays emit unrolled; callers wrap with `@()`.
- Tests: `powershell -NoProfile -ExecutionPolicy Bypass -File tests\run.ps1 [-Filter X]`; UI files
  `node --check <file>`; JS tests `node --test tests/js/`; Rust `cargo test --manifest-path gui/src-tauri/Cargo.toml`.
- **Never start the app exe or a sync** (a dev app re-points the live scheduled task). UI is verified by
  `node --check`, Node tests and Pester only; the owner checks the look by hand afterwards.
- Public repo: no personal names or real folder names; placeholders (`D:\Parent`, `Docs`, `Sub`, `Lock`, `Photos`).
- Commit messages end with a blank line and `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.

## Review Focus

1. **A stopped set-up folder that would be hidden**: past the 200-child cap, under a folder that is gone, under an
   unreadable folder, or when the listing gives up. It must still be listed (it can only be started from its row).
   Pinned in Task 1.
2. **An IO error whose message holds an encrypted folder's path** (access denied while expanding, an ID-file or
   marker write failing after Stop): nothing reaches `Invoke-GuiRequest`'s internal-error log; the new code logs by
   Id only. Pinned in Tasks 2 and 3.
3. **Stop sync clicked twice, or on a subfolder while its parent is paused, stopped, or a sync runs**: the second
   call is refused ("set up already"), a paused/stopped parent is refused with its message, a running sync is
   `locked`; the config is unchanged in each refusal. Pinned in Task 3.
4. **A path whose spelling differs from the config** (case, trailing `\`, non-ASCII `'Nh' + [char]0x1EA1 + 'c'`):
   expand, owner lookup and Stop find the right folder. Pinned in Tasks 2, 3 and 4.
5. **A junction inside a synced folder that points back up** (a loop): listed as a link, not expandable, and
   `folders.tree` / `folders.stopInside` on it are refused. Pinned in Tasks 1, 2 and 3.

---

### Task 1: Engine — list one level of a folder (`Get-FolderTreeLevel`)

**Files:**
- Modify: `scripts/lib/Marker.ps1` (add after `Find-SetUpFolders`)
- Test: `tests/Marker.Tests.ps1`

**Interfaces:**
- Consumes: `Get-TreeEntries`, `ConvertTo-MirrorPath`, `ConvertTo-PrefixKey`, `Read-DirectoryId`, an ID index as
  `Get-IdIndex` returns it.
- Produces:
  - `$script:TreeLevelLimit = 200`, `$script:TreeLevelSeconds = 10` (Marker.ps1).
  - `Get-FolderTreeLevel -Config <hashtable> -Path <string> [-Index <hashtable>] [-Skip <string[]>]
    [-Limit <int> = $script:TreeLevelLimit] [-MaxSeconds <int> = $script:TreeLevelSeconds]` →
    `@{ Path [canonical]; Missing [bool]; Unreadable [bool]; Complete [bool]; More [int];
    Children = @(@{ Name; Path; Missing; Unreadable; Link; HasChildren; Synced; RecordedKind }) }`.
    - Lists the directories directly under `-Path` (`DirectoryInfo.EnumerateDirectories()`), never files. A child
      with `ReparsePoint` is `Link = $true`, `HasChildren = $false`, not entered. A child whose path equals one of
      `-Skip` (prefix-key compare) is left out.
    - "Forced" children: a child whose key equals or is a prefix of a configured entry's key. They are always in
      `Children`. For every configured entry strictly under `-Path` whose first segment below `-Path` was not listed
      (gone, `-Path` unreadable, or the listing gave up), a child is added for that segment (spelled as in the
      entry's `Local`), `Missing = -not [IO.Directory]::Exists(<its path>)`.
    - The other children: the first `-Limit` in name order (OrdinalIgnoreCase); `More` = how many more were listed.
    - Per child in `Children` (not `Missing`, not `Link`): `HasChildren` = it has at least one subdirectory (first
      `MoveNext` of its directory enumerator); `Unreadable = $true` and `HasChildren = $false` when that throws.
      `Read-DirectoryId`: `Synced` = the ID is in `-Index` and the index path has the child's prefix key;
      `RecordedKind` = the file's `Kind` when `Set` is `$true` and the child is not a configured entry, else `$null`.
    - `-Path` missing → `Missing = $true`; listing it throws → `Unreadable = $true`; in both cases only the forced
      children from the config. The `Stopwatch` is checked every 256 enumerated items and before each per-child read;
      past `-MaxSeconds` it stops listing (`Complete = $false`), skips the remaining per-child reads (their
      `HasChildren = $true`, `Synced = $false`), and still adds the forced children.
    - **Never throws on an IO error** and never logs.

- [ ] **Step 1: Write the failing tests** — new `Describe 'Marker: Get-FolderTreeLevel'` in `tests/Marker.Tests.ps1`
  (folders under `$TestDrive`; a config hashtable with `Pairs` / `PrivatePaths` written inline):

```powershell
It 'lists directories only, sorted, never the ID file, markers or other files' {
    # Parent has b\, A\, c\ and files .pikpak-id, .pikpak-sync.json, .pikpak-encrypted.json, x.txt
    @($r.Children | ForEach-Object { $_.Name }) | Should -Be @('A', 'b', 'c')
    $r.Complete | Should -BeTrue; $r.More | Should -Be 0
}
It 'caps plain children at -Limit and counts the rest in More; set-up folders and folders holding one are always listed' {
    # Parent has d000..d009; d009 is a configured pair (Stopped); d008\Deep is a configured encrypted folder
    $r = Get-FolderTreeLevel -Config $cfg -Path $parent -Limit 3
    @($r.Children | ForEach-Object { $_.Name }) | Should -Be @('d000', 'd001', 'd002', 'd008', 'd009')
    $r.More | Should -Be 5
}
It 'a configured folder whose directory is gone is listed Missing, also through a missing folder on the way' {
    # entries D:\...\Parent\Gone (pair) and Parent\Away\Lock (encrypted); neither Gone nor Away exists
    # -> children Away (Missing) and Gone (Missing)
}
It 'a junction is listed as a link and never entered'                 # Review Focus 5: junction to Parent itself
It 'an unreadable child is listed Unreadable; an unreadable Path gives Unreadable and the forced children only' {
    # deny ListDirectory for the current user with Set-Acl on the folder; restore the ACL in AfterEach
}
It 'Synced is true only when the index has the ID at this path; RecordedKind only for set:true of a folder not configured' {
    # A: .pikpak-id pair set:false, index has its id at A -> Synced $true, RecordedKind $null
    # B: .pikpak-id private set:true, index has its id at another path -> Synced $false, RecordedKind 'private'
    # C: configured pair with .pikpak-id pair set:true -> RecordedKind $null
}
It 'HasChildren tells a folder with subfolders from one without' 
It 'leaves out the -Skip folders'
It 'past MaxSeconds it reports Complete false and still lists the forced children'   # mock-free: -MaxSeconds 0
It 'keeps non-ASCII names intact'                                       # 'Nh' + [char]0x1EA1 + 'c'
```

- [ ] **Step 2: Run to verify they fail** — `... tests\run.ps1 -Filter "Get-FolderTreeLevel"` → FAIL (not defined).
- [ ] **Step 3: Implement `Get-FolderTreeLevel`** in `scripts/lib/Marker.ps1` as specified (`-MaxSeconds 0` must give
  `Complete = $false` with the forced children present).
- [ ] **Step 4: Run** — same filter → PASS; then the whole suite → PASS.
- [ ] **Step 5: Commit**

```bash
git add scripts/lib/Marker.ps1 tests/Marker.Tests.ps1
git commit -m "feat(engine): list one level of a folder for the tree view, capped and time-boxed" -m "Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

### Task 2: Action — `folders.tree`

**Files:**
- Modify: `scripts/lib/GuiActions.ps1` (dispatcher entry; new `Invoke-GuiActionFoldersTree` after
  `Invoke-GuiActionFoldersForget`)
- Modify: `gui/src-tauri/src/bridge.rs` (`action_timeout`: `"folders.tree" => Duration::from_secs(45)`; test arrays)
- Test: `tests/GuiAction.Tests.ps1`

**Interfaces:**
- Consumes: Task 1 `Get-FolderTreeLevel`; `Get-GuiPathArg`, `Get-TreeEntries`, `Get-IdIndex`, `Get-GuiPrefixKey`.
- Produces: `folders.tree { path }` (read action) →
  `@{ path; missing; unreadable; complete; more; children = @(@{ name; path; missing; unreadable; link; hasChildren;
  synced; recordedKind }) }` (the Task 1 result in lower camel case; `children` always an array).
  `-Skip`: `LocalHolding`, `StateDir`, `Ctx.RepoRoot` (non-empty ones).

Messages (exact, code `refused`):
- not a set-up folder nor under one: `{0} is not inside a folder you sync.`
- the path is a link: `{0} is a link. PikPak Sync does not follow links.`

- [ ] **Step 1: Write the failing tests** — new `Describe 'Invoke-GuiRequest: folders.tree'` (use `New-TestSetup -Tree`
  and the `Set-TestRaw` pattern of the 4b Describe `'Invoke-GuiRequest: stop, start, remove from list'`):

```powershell
It 'lists one level of a set-up folder and of a folder under it' {
    # Docs has Sub\ (configured, Stopped) and Plain\ (has Inner\) -> children Plain (hasChildren $true), Sub
    # folders.tree on Docs\Plain -> children Inner
}
It 'finds the folder whatever the spelling: case, trailing backslash, non-ASCII'   # Review Focus 4
It 'refuses a folder that is not inside a folder you sync, and a link'             # Review Focus 5
It 'makes no rclone call'      # Mock Invoke-GuiRclone / Invoke-RcloneOutput; Should -Invoke -Times 0
It 'synced comes from the ID index in the state folder'      # write <StateDir>\id-index.json with Save-IdIndex
It 'never lists LocalHolding or the state folder even when they sit inside'   # hand-edited config
It 'an unreadable folder inside gives no log line and no internal error'   # Review Focus 2: deny ACL on a child and on Path;
    # ok = $true; the setup's log file (read as the 4b R1 test in the stop Describe reads it) holds no line with
    # the folder's name or path
It 'is not a write action: preview changes nothing and no config save happens'
```

- [ ] **Step 2: Run to verify they fail** — `-Filter "folders.tree"` → FAIL.
- [ ] **Step 3: Implement `Invoke-GuiActionFoldersTree`**: `Get-GuiPathArg`; the owner is the nearest tree entry whose
  `Key` is a prefix of the path's key (itself included), else refused; a path that exists and has `ReparsePoint` →
  refused (attribute read in `try`; a failure there counts as not a link, the listing then reports it unreadable);
  `Get-IdIndex -Config $Ctx.Config`; `Get-FolderTreeLevel`; map to lower camel case.
- [ ] **Step 4: Bridge.** `action_timeout`: `"folders.tree" => Duration::from_secs(45)`;
  `action_timeout_table`: `assert_eq!(action_timeout("folders.tree", &none), Duration::from_secs(45));`
  `write_action_table`: add `"folders.tree"` to the not-write list.
- [ ] **Step 5: Run** — `... tests\run.ps1`, `cargo test --manifest-path gui/src-tauri/Cargo.toml` → PASS.
- [ ] **Step 6: Commit**

```bash
git add scripts/lib/GuiActions.ps1 tests/GuiAction.Tests.ps1 gui/src-tauri/src/bridge.rs
git commit -m "feat(app): folders.tree lists one level of a synced folder from the PC" -m "Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

### Task 3: Action — `folders.stopInside` (Stop sync on a subfolder that is not set up)

**Files:**
- Modify: `scripts/lib/GuiActions.ps1` (dispatcher; new `Invoke-GuiActionFoldersStopInside` after
  `Invoke-GuiActionFoldersStop`)
- Modify: `gui/src-tauri/src/bridge.rs` (`is_write_action` and `write_action_table`), `gui/ui/bridge.js` (`PUSH_AFTER`)
- Test: `tests/GuiAction.Tests.ps1`

**Interfaces:**
- Consumes: `Get-GuiPathArg`, `Get-TreeEntries`, `Get-TreeKindOf`, `Get-GuiAddRefusal`, `Add-GuiRecordEntries`,
  `Set-GuiRawStopped`, `Find-GuiFolderById`, `Assert-GuiNotSyncing`, `Save-GuiConfig`, `Save-GuiPrivateConfirmation`,
  `Write-GuiEncryptedMarkerIfMissing`, `Write-DirectoryId`, `ConvertFrom-DirectoryIdText`, `New-FolderId`.
- Produces: `folders.stopInside { path }` (write action) → `@{ saved = $true; name = <new entry Name>; private =
  [bool]; stopped = [string[]] (the new entry's Name, then the configured entries under it that were not stopped) }`;
  preview `@{ saved = $false; preview = [string[]] }`.

Order of checks (first match wins) and messages (exact; code `refused` unless noted):
1. not a directory: code `not-found`, `The folder {0} wasn't found.`
2. a link (`ReparsePoint`): `{0} is a link. PikPak Sync does not follow links, so it is not synced.`
3. no enclosing entry: `{0} is not inside a folder you sync. Add it with Add a folder instead.`
4. the same path as a configured entry: `{0} is set up already. Use Stop sync on its row.`
5. inside an effectively stopped entry ({1} = `Local` of the top-most enclosing entry with own `Stopped`):
   `{0} is inside {1}, which is stopped already.`
6. inside an effectively paused entry ({1} = `Local` of the top-most enclosing entry with own `Paused`):
   `{0} is inside {1}, which is paused. Resume {1} first, then stop this folder.`
7. `Get-GuiAddRefusal -Kind <inherited> -RepoRoot $Ctx.RepoRoot` non-null: that message.
8. its `.pikpak-id` exists but cannot be read: `The ID file of {0} couldn't be read. Try again.`
9. its ID file says `set:true` with the other kind ({1} = `an encrypted folder` / `a synced folder`):
   `The ID file of {0} says it was set up as {1}. Use Add a folder on it to keep that kind.`
10. its ID is a configured entry's Id: `{0} has the same ID as '{1}'. Use Add a folder on it to choose what to do.`
11. `Assert-GuiNotSyncing` (code `locked`).

Then: the ID = the file's ID (lower-case), else `New-FolderId`; `$raw = Get-RawMirrorConfig`;
`Add-GuiRecordEntries -Raw $raw -Records @(@{ Path = <p>; Kind = <inherited>; Id = <id>; Stopped = $true })`;
`Set-GuiRawStopped -Raw $raw -Trees <tree entries strictly under p without own Stopped> -Stopped $true`;
`Save-GuiConfig`. Preview line: `Would add {0} to your folders as {1}, stopped{2}. Nothing is deleted on this PC or in
PikPak.` ({1} = `a synced folder` / `an encrypted folder`; {2} = ` with the {n} set-up folder(s) inside it` when
n > 0). After a real save: `Save-GuiPrivateConfirmation` when the new entry is encrypted; `Write-DirectoryId -Path p
-Id id -Kind <inherited> -Set $true`; `Write-GuiEncryptedMarkerIfMissing` for the new entry and each encrypted entry
it stopped (as `folders.stop`). Each failure: `Write-GuiLog` `'Writing the ID file of the stopped folder with Id {0}
failed ({1})'` (Id, exception type name) and a warning `'{0} was stopped, but its ID file couldn''t be written; it
stays out of syncs.'` ({0} = new entry's Name) in `Ctx.Warning`. Log line on success: a pair outside every encrypted
entry → `'Stopped {0}: added to the list as a stopped synced folder.'` (its PC path); otherwise `'Stopped a folder
inside an encrypted folder: added to the list stopped (Id {0}).'`.

- [ ] **Step 1: Write the failing tests** — new `Describe 'Invoke-GuiRequest: folders.stopInside'` (reuse the 4b
  helpers `Set-TestRaw`, `Get-TestEntry`, `New-NestedSetup`):

```powershell
It 'records a plain subfolder of a synced folder as a stopped synced folder with the ID from its ID file' {
    # Docs\Plain has .pikpak-id {"id":$id,"kind":"pair","set":false}
    # -> Pairs has Name 'Plain', Local Docs\Plain, Remote (Get-PlainPlace), Id $id, Stopped $true; Docs unchanged
    # -> Docs\Plain\.pikpak-id is {"id":"$id","kind":"pair","set":true}
}
It 'records a subfolder of an encrypted folder as a stopped encrypted folder, with its marker, confirmation and no name in the log' {
    # Lock\Inner -> PrivatePaths has Name 'Inner', Stopped $true; .pikpak-encrypted.json written; the log holds 'Id <id>'
    # and neither 'Inner' nor the path; the private confirmation is saved
}
It 'the parent region leaves the stopped subfolder out on both sides' {
    # Get-SyncRegions on the saved config: Docs's region excludes Plain (PcRel 'Plain')
}
It 'stops the configured folders under it too, and names them in stopped'   # Docs\Plain\Sub configured, active
It 'names a second subfolder with the same leaf uniquely'                    # Docs\A\Photos then Docs\B\Photos -> 'Photos (2)'
It 'refuses: not found, a link, not inside a synced folder, set up already (a second click), inside a stopped folder, inside a paused folder' {
    # each: ok $false, the message above, the config file byte-identical   # Review Focus 3 and 5
}
It 'refuses an ID file of the other kind, an unreadable ID file, and an ID a configured folder has'
    # unreadable: a deny-Read ACE on the .pikpak-id file for the current user, removed in AfterEach
It 'is locked while a sync runs and changes nothing'                         # Review Focus 3
It 'preview changes neither the config nor the ID file'
It 'a failed ID-file write is logged by Id only and comes back as a warning'   # Review Focus 2: Mock Write-DirectoryId
    # -MockWith { throw ('cannot write ' + $Path) }; the log has no path; envelope.warning set; config saved
It 'finds the folder whatever the spelling (case, trailing backslash, non-ASCII leaf)'   # Review Focus 4
It 'folders.start starts it again with ResyncPending only when it syncs on its own'
    # same-kind (Docs\Plain): no state change needed; Start: Stopped gone, entry stays
```

- [ ] **Step 2: Run to verify they fail** — `-Filter "folders.stopInside"` → FAIL.
- [ ] **Step 3: Implement `Invoke-GuiActionFoldersStopInside`** as specified. The ID file is read with
  `[IO.File]::ReadAllText` in `try` (failure → message 8) and parsed by `ConvertFrom-DirectoryIdText`; every IO call
  is inside `try`/`catch` so no exception message reaches the request's internal-error log.
- [ ] **Step 4: Bridge tables.** `bridge.rs`: `"folders.stopInside"` in `is_write_action` and in
  `write_action_table`'s write list. `bridge.js` `PUSH_AFTER`: add `'folders.stopInside'`.
- [ ] **Step 5: Run** — `... tests\run.ps1`, `cargo test --manifest-path gui/src-tauri/Cargo.toml`,
  `node --check gui/ui/bridge.js` → PASS.
- [ ] **Step 6: Commit**

```bash
git add scripts/lib/GuiActions.ps1 tests/GuiAction.Tests.ps1 gui/src-tauri/src/bridge.rs gui/ui/bridge.js
git commit -m "feat(app): Stop sync on a subfolder records it stopped in its inherited kind" -m "Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

### Task 4: UI model — `gui/ui/tree.js` with Node tests

**Files:**
- Create: `gui/ui/tree.js` (pure: no imports, no DOM)
- Create: `tests/js/tree.test.mjs`

**Interfaces:**
- Consumes: status rows (`home.status.Folders`), `folders.tree` children (Task 2).
- Produces (all exported):
  - `normPath(p)` → lower-case, `/` → `\`, no trailing `\` (same as folders.js `normPath`; folders.js then imports it).
  - `isUnder(path, parent)` → strictly under.
  - `topRows(rows)` → rows with `TopLevel !== false`, in order.
  - `rowAt(path, rows)` → the row whose `Local` equals `path`, or `null`.
  - `ownerRow(path, rows)` → the row at `path` or the deepest row it is under, or `null`.
  - `attentionUnder(path, rows)` → number of rows strictly under `path` with `PillTone` `bad` or `warn` that are
    neither `Stopped` nor `Paused`.
  - `childView(child, rows)` → `{ row, owner, kind: 'encrypted'|'plain', inherited, state: 'syncing'|'paused'|'stopped',
    mismatch, stopOk, stopWhy, attention }`:
    - `row = rowAt(child.path)`: `kind` from `row.Private`, `inherited = false`, `state` from `row.Stopped` /
      `row.Paused`, `owner = null`, `stopOk = false`, `stopWhy = null`.
    - else `owner = ownerRow(child.path)`: `kind` from `owner.Private`, `inherited = true`, `state` from
      `owner.Stopped` / `owner.Paused`; `mismatch` = `child.recordedKind` set and not the kind (`private` ↔
      encrypted); `stopOk` = state syncing and not `missing` / `unreadable` / `link` / `mismatch`; `stopWhy` (exact,
      first match): missing `Not found on this PC.`; unreadable `This folder couldn't be read.`; link `A link: PikPak
      Sync does not follow it.`; mismatch `Its ID file says it was set up as an encrypted folder. Use Add a folder on
      it to keep that kind.` (or `a synced folder`); stopped `It is stopped with ` + owner.Name + `.`; paused
      `Resume ` + owner.Name + ` first.`; else `null`. No owner: `kind 'plain'`, `state 'syncing'`, `stopOk false`.
  - `levelLines(level)` → the footer texts of a loaded level, in order (exact): `level.unreadable` →
    `This folder couldn't be read, so its folders aren't shown.`; `level.missing` → `This folder is not on this PC.`;
    no children and neither → `No folders inside.`; `more > 0` → `1 more folder is not shown.` /
    `N more folders are not shown.`; `complete === false` → `Not every folder inside could be listed in time.`

- [ ] **Step 1: Check the module loads** — after creating an empty `tree.js` with one export:
  `node -e "import('./gui/ui/tree.js').then(m => console.log(typeof m.childView))"` → `function`.
- [ ] **Step 2: Write the failing tests** `tests/js/tree.test.mjs` (`node:test`, `node:assert/strict`):

```js
test('topRows keeps top-level rows only, in order; a row without TopLevel counts as top-level', ...)
test('ownerRow finds the deepest set-up folder whatever the spelling (case, slashes, trailing backslash, non-ASCII)', ...)
test('a set-up child is its status row: kind set on it, state from the row', ...)
test('a plain subfolder of an encrypted folder inherits encrypted and the parent state', ...)
test('stop is offered only on a syncing, readable, present, non-link subfolder with no other-kind ID file', ...)
test('stopWhy names the folder to resume or the folder it is stopped with', ...)
test('attentionUnder counts problems under a folder, not stopped or paused ones, not the folder itself', ...)
test('levelLines words more, gave-up, empty, unreadable and missing levels', ...)
```

- [ ] **Step 3: Run to verify they fail** — `node --test tests/js/` → FAIL.
- [ ] **Step 4: Implement `tree.js`**; in `folders.js` replace the local `normPath` with
  `import { normPath } from './tree.js';`.
- [ ] **Step 5: Run** — `node --test tests/js/` → PASS; `node --check gui/ui/tree.js gui/ui/folders.js` → exit 0.
- [ ] **Step 6: Commit**

```bash
git add gui/ui/tree.js gui/ui/folders.js tests/js/tree.test.mjs
git commit -m "feat(gui): tree view model with Node tests" -m "Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

### Task 5: UI — the tree on Home

**Files:**
- Modify: `gui/ui/app.js` (`renderFolders` split into `folderRow(f, depth)`, `subRow(child, view, depth)`,
  `levelRows(path, depth)`; `toggleLevel(path)`, `reloadOpenLevels()`; `openSubMenu(row, button, child, view)`; the
  `initFolderBoxes` hooks' `refresh` also calls `reloadOpenLevels()`)
- Modify: `gui/ui/folders.js` (new export `stopInsideFolder(child, view)`)
- Modify: `gui/ui/app.css` (append a `/* Home: the folder tree */` block)
- Test: `node --check gui/ui/app.js gui/ui/folders.js`, `node --test tests/js/`

**Interfaces:**
- Consumes: Task 4 exports; `folders.tree` (Task 2), `folders.stopInside` (Task 3); 4b `stopFolder`, `startFolder`,
  `forgetFolder`.
- Produces: `home.tree = { open: Set<normPath>, levels: Map<normPath, { loading: bool, error: string|null, data:
  <folders.tree answer>|null }> }`; `stopInsideFolder(child, view)` (same `locked` / `hooks` pattern as `stopFolder`).

Layout and copy (exact; each listed for the owner's look check):
- L1. Home renders `topRows(rows)` with `folderRow(f, 0)`; under each open row its level, depth + 1, recursively.
- L2. Expand toggle: a `button.btn.btn-quiet.twisty` first in the `.fname` line, text `\u25B8` closed / `\u25BE`
  open, `aria-expanded`, `aria-label` `'Show folders inside ' + name` / `'Hide folders inside ' + name`. On every
  top row that is not `Missing`, and on a child row when `hasChildren`. Click: closed → open, mark loading, call
  `folders.tree { path }`; open → close (the cached level is dropped, so re-opening lists again).
- L3. Indent: child rows get class `hrow tchild` and `style="--depth:N"`; CSS
  `.hrow.tchild { padding-left:calc(.9rem + var(--depth) * 1.25rem); }`.
- L4. Kind tag after the name: `span.kind` (`.kind.enc` for encrypted), text `Encrypted` / `Plain`, plus
  ` \u00B7 inherited` when inherited. CSS: `.kind { font-size:11px; font-weight:400; margin-left:.4rem; padding:0
  .45rem; border:1px solid var(--field-line); border-radius:999px; color:var(--muted); white-space:nowrap; }`,
  `.kind.enc { color:var(--teal); border-color:var(--teal-soft); }`. A set-up encrypted row wraps its tag in
  `pikpakTip(tag, f.Name)` as the pill is today (the old `Encrypted` pill goes).
- L5. A set-up child row is `folderRow(row, depth)`: today's row (pill, `rowButtons`, the `⋯` menu) unchanged.
- L6. A not-set-up child row: name, kind tag, pill `Syncing` (`pill`) / `Paused` / `Stopped` (`pill wait`), class
  `hrow tchild` plus `paused` when not syncing; lines (class `fissue warn`) for `view.stopWhy` when
  `missing` / `unreadable` / `link` / `mismatch`; a `small` line `Not synced yet.` when `child.synced === false`,
  state syncing, and not missing or link. `⋯` menu: **Open folder** (not when missing), **Stop sync** (`danger`,
  disabled with `title = view.stopWhy` when `!view.stopOk`, or the running title while a sync runs).
- L7. A collapsed row (top or child) with `attentionUnder > 0`: line `fissue warn`:
  `'1 folder inside needs attention.'` / `N + ' folders inside need attention.'`
- L8. Level footer: one `div.hrow.tchild.tnote` per `levelLines(level)` text (class `small`), at depth + 1; while
  loading `'Loading' + ELLIPSIS`; on error `messageOf(e, "The folders inside couldn't be listed. Try again.")` with a
  `btn btn-quiet` **Try again** that lists the level again.
- L9. Stop box for a not-set-up row (`stopInsideFolder`): title `'Stop syncing ' + child.name + '?'`; paragraphs
  `'Nothing is deleted: the folder stays on this PC, and its copy stays in PikPak.'`,
  `'It is added to your folders as ' + (encrypted ? 'an encrypted' : 'a synced') + ' folder, stopped, so ' +
  view.owner.Name + ' leaves it alone. Use Start sync on its row to sync it again.'`, and when status rows lie under
  it: `'The N set-up folder(s) inside it stop too.'` (same wording as `stopFolder`); ok `Stop sync`, `danger`.
  Done: `child.name + ' is stopped. Nothing was deleted.'` through `doneWithWarning`; then `hooks.refresh()`.
- L10. `renderFolders` keeps its "a menu is open: do not redraw" guard; a level answer that arrives for a path no
  longer open is dropped.

- [ ] **Step 1: Implement `stopInsideFolder` in folders.js**, then the app.js rendering and app.css block.
- [ ] **Step 2: Run** — `node --check gui/ui/app.js`, `node --check gui/ui/folders.js`, `node --test tests/js/` →
  exit 0 / PASS. Do not start the app.
- [ ] **Step 3: Commit**

```bash
git add gui/ui/app.js gui/ui/folders.js gui/ui/app.css
git commit -m "feat(gui): Home shows the folder tree, one level at a time, with Stop sync on subfolders" -m "Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```

---

### Task 6: Docs and carry-over

**Files:**
- Modify: `docs/README.md` (under *Status*: a `### Home: the folder tree` subsection — top-level folders, expanding,
  the tag and `· inherited`, the three states, Stop sync on a subfolder (it becomes a stopped set-up folder of the
  same kind; Start sync merges), "N more", links and unreadable folders, nothing is asked of PikPak to expand)
- Modify: `docs/OPEN-REQUIREMENTS.md` (next free V row: expand a synced folder with a small test subfolder, Stop sync
  on it, sync, check PikPak unchanged for it, Start sync, sync: merge; and the owner's look check of L1-L10)
- Create: `docs/superpowers/notes/2026-11-27-mirror-tree-part4c-carryover.md` (what was built; D1-D10 one line each;
  rulings made during the build; accepted limits; deferred minors; "Carry to 4d")

Accepted limits to record: a directory left out by the owner's global filters still shows in its parent's kind and
state; a folder recorded by Stop sync stays a set-up folder after Start (it cannot be removed from the list while
nested); levels are not re-listed by the status poll (a folder created in Explorer shows after re-expanding);
`Run.ps1` ~600 and ~685 log an encrypted entry's Name (carry to 4d with 4b's `Set-GuiFolderPaused` log item).

- [ ] **Step 1: Write the three files** (placeholders only, no real folder names).
- [ ] **Step 2: Run the whole suite, the Node tests and the Rust tests once more** → PASS.
- [ ] **Step 3: Commit**

```bash
git add docs/README.md docs/OPEN-REQUIREMENTS.md docs/superpowers/notes/2026-11-27-mirror-tree-part4c-carryover.md
git commit -m "docs: the folder tree on Home" -m "Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
```
