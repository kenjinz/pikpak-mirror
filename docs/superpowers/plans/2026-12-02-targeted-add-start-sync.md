# Targeted first sync after Add folder and Start sync: design and staged plan

Status: **implemented in the feature worktree, final suite verification in progress** (2026-12-02).
Stage 0 evidence is recorded in §6. Worktree: `C:/Users/KenCr/orca/workspaces/pikpak-mirror/targeted-add-start-sync`, branch
`feat/targeted-add-start-sync`, base `main` @ 22f0b24. The reviewed, uncommitted auto-sync files in `G:\pikpak-mirror`
are carried into this branch from the whitelist in §9.1; `G:\pikpak-mirror` itself is never modified. Inputs: the Luna
research note (`targeted-subtree-sync-research.md`, coordinator scratch area), `docs/HANDOFF.md`, and the code paths cited
below. No live PikPak call is part of this plan.

Changes from the review draft are summarised in §10.

## 1. Goal and scope

The user narrowed the request. **Only** these two actions start a sync immediately, and that sync covers only what the
action changed:

- **Add folder**, every path: plain, encrypted, from Home or from Settings, reconnect, new ID, and both **Keep both**
  add branches.
- **Start sync** on a stopped folder, both "Start sync" (one) and "Start sync for all subfolders" (all).

Requirements carried over from the user:

1. The immediate run covers the action's folder and its *eligible* descendants. It respects independent stopped,
   paused and encrypted (other-kind) boundaries.
2. An *inherited child* (a configured folder nested inside an active folder of the same kind) that is started syncs
   **only its own subtree**: no siblings, no whole parent.
3. **Sync now** and the scheduled sync keep their current behaviour: full runs. The only change a full run sees is the
   collision guard on resyncs that this feature itself marked (§3.6), so that a deferred first sync can never turn into
   a silent overwrite later.
4. Performance matters as much as safety. The immediate run must not enumerate unrelated trees, locally or in PikPak.
5. When ownership or identity cannot be proven, the run **fails closed**: the target is deferred to the next full run.
   It never widens its scope, and it never falls back to a full run.

Out of scope, for later: manual sync of one or several selected folders; Resume (pause/resume); Locate; changing a
folder's kind; the collision guard for resyncs not caused by this feature (repair, other filter changes).

## 2. What exists today (facts the design depends on)

| Area | Fact | Where |
| --- | --- | --- |
| Regions | A region root is an unstopped entry with no parent or a parent of the other kind. A same-kind nested entry is synced by the enclosing root's bisync session, under the root's StateKey. | `scripts/lib/Tree.ps1:412-428` |
| StateKey | A folder's StateKey is its `Name` (`private:<Name>` for encrypted). It does not depend on nesting or ownership. | `scripts/lib/Run.ps1:103-111` |
| Excludes | A region excludes nested entries that are other-kind region roots, or (effectively) stopped or paused. The rule text is **the same whatever the reason**: `- <PcRel>/**`, plus `- <parent>/<EncLeaf>/**` for an encrypted folder inside a plain region. It fails closed when an encrypted name is missing. | `Tree.ps1:543-606`, `scripts/lib/Filters.ps1:13-46` |
| Stopped / Paused | `Get-TreeEntries` computes effective `Stopped` and `Paused` (own flag or any ancestor's). | `Tree.ps1:9-55` |
| Start | Clears `Stopped`. Region roots that were stopped get `ResyncPending` under the sync lock (state first, then config), but **only when a state entry already exists**. It refuses under a stopped ancestor. It does **not** check paused ancestors. A same-kind child started inside a syncing parent changes the parent's filter, so today the **parent** resyncs. | `scripts/lib/GuiActions.ps1:1338-1393` |
| Add | Every nesting is allowed except inside a stopped folder (`Get-GuiAddRefusal`, `:654-700`). It saves the Pair or PrivatePath plus set-up records of the other kind (`Get-AddTreePlan`). | `GuiActions.ps1:822-891, 1812-1867` |
| Partial run | `Invoke-MirrorRun -OnlyFolders <StateKeys>` bisyncs only the selected regions, but `Invoke-RunReconcile` still lists **every** region locally, reads every ID file, may search all of PikPak for unknown IDs (`Find-RemoteDirectoryIds`), and still deletes old copies for the regions that succeed. **An empty `-OnlyFolders` means every folder** (a full run). | `scripts/lib/Run.ps1:339-349, 493-555, 879-920`, `scripts/lib/Reconcile.ps1:990-1120` |
| Resync | `--resync` takes the union of both sides and deletes nothing. For a file present on both sides that differs, **Path1 (PC) wins**, and conflict-loser options do not apply. Plain regions pass `--backup-dir1/2`. Encrypted regions have **no** PikPak backup dir. | `scripts/lib/RcloneArgs.ps1:93-129`, rclone bisync manual |
| Pending | `ResyncPending` forces a resync and is cleared only after a successful bisync. A budget stop resets `Seeded`. | `Run.ps1:679-684, 760-796` |
| Launchers | `sync.start` starts the scheduled task (full). `sync.repair` runs `Invoke-Sync.ps1 -Resync <key>` detached through `conhost.exe --headless powershell.exe ... -File` (still a full run, Scope repair). Because it uses `-File`, a `[string[]]` parameter receives **one** string: several keys cannot be passed as a list. There is no run cancellation. | `GuiActions.ps1:2739-2747, 2790-2826`, `scripts/lib/Setup.ps1:5-9`, `scripts/Invoke-Sync.ps1` |
| Config | `Test-MirrorConfig` validates `Stopped`/`Paused` as bool. `ConvertTo-PsdLiteral` writes every key of an entry (fixed order for a few, the rest sorted), so a new key survives a save without a writer change. | `scripts/lib/Config.ps1:200-202, 257-258`, `scripts/lib/ConfigWriter.ps1:15-35` |
| Tools | rclone v1.75.2 is installed on this PC. The integration tests use a throwaway rclone config with `pikpak` as an alias of a `$TestDrive` folder. | `tests/StopStartIntegration.Tests.ps1:1-140` |

The uncommitted diff in `G:\pikpak-mirror` chains a **full** `sync.start` after Add and Start, and fixes the "Up to
date while ResyncPending" pill. This plan keeps its UI skeleton (`syncAfter`, pending status, the **Waiting to sync**
pill) and replaces the launch target. The full-run chaining never ships (D7).

## 3. Design

### 3.1 Durable independent ownership (`OwnRegion`)

Add an optional boolean `OwnRegion` to Pair and PrivatePath entries. It is absent or false for every existing entry,
so behaviour is unchanged after an upgrade. It never changes `Name`, `Id`, `Local`, the PikPak place, or the StateKey.

`Test-TreeRegionRoot` becomes:
`(-not Stopped) -and (Parent is null -or Parent.Kind -ne Kind -or Entry.OwnRegion)`.
Every caller (`Tree.ps1`, `Status.ps1:38`, `Gui.ps1:365`, `GuiActions.ps1:1368, 2618, 2811`, `Convert.ps1:161, 342,
1188`) then sees an owned child as its own region root. A parent excludes an owned child through the same
`Get-SyncRegions` rule that already excludes other-kind roots. Stage 1 audits each caller and records, per caller,
"correct as is" or the change made.

**Key property (proof P2):** a stopped child is already excluded from its parent, with the same rule text. When it is
started **and** marked owned, the parent's filter file is byte-identical, so its `FilterHash` and its rclone listings
stay valid. **The parent is not invalidated and does not resync.** The child gets its own StateKey, filter file and
bisync session, and its first run is a `--resync` of its subtree only.

The place does not change: in the tree layout a folder's PikPak place is a function of its PC path and the encrypted
flags of its segments, not of who owns it.

### 3.2 What each action sets, and what it targets

"Targets" are the StateKeys the action hands to the immediate run. All ownership and target computation happens in
the engine action, from the saved config. The UI never sends paths.

Every target and every region this feature marks pending gets, in one state write under the lock:
`ResyncPending = $true` and `GuardedResync = $true` (§3.6). **A state entry is created when missing**, because a stale
record with `Seeded = $true` from an earlier life of the folder must never allow a normal bisync on old listings
(proof P3). Both flags are cleared together, and only after a successful bisync of that region.

**Eligible** means: in the config after the action the entry is a region root, it is not effectively stopped, and it
is not effectively paused.

**Start sync (one) on X** (X stopped by its own flag):
- X's own `Stopped` is cleared; descendants keep their own `Stopped` flags.
- **Ownership:** if X's nearest enclosing entry is the **same kind** and is eligible after the action (the
  inherited-child case), set `X.OwnRegion = $true`. Top-level X, or X under the other kind, is a root already and needs
  no flag.
- **Targets: every region root that the action makes active**, i.e. was effectively stopped before and is eligible
  after. That is X's region plus, inside X, every other-kind descendant root and every already-owned (`OwnRegion`)
  same-kind descendant whose own flag is not `Stopped`. These descendants were effectively stopped under X, so their
  state may be stale: they are targets and get the pending marks above. This is the only case where a Start reaches
  "independently configured descendants": only because X's Start re-activates them.
- Same-kind, not-owned descendants are covered by X's session ("X's subtree"): no own target. Descendants with their own
  `Stopped` flag stay stopped and excluded.
- **Paused gate:** if X lies inside an effectively paused entry, the start is saved and nothing inside it is a target.
  The deferred region is marked pending and guarded before saving config. If its existing owner can sync during the
  pause, X gets its own region so the guard survives until X can sync. If the owner is also paused, X can inherit
  the owner's guarded merge. The result lists it in `syncDeferred` with "syncs when <paused folder> is resumed".

**Start sync for all subfolders on X:**
- X (if stopped) and every stopped descendant are started, as today.
- **Ownership (D3):** a started same-kind descendant D is owned **only** when its nearest same-kind ancestor was
  already eligible before the action. If that ancestor (X or an intermediate entry) is started in the same action, D is
  inherited into that ancestor's region: one session, one resync. If X was active and only descendants were stopped,
  each top-most started same-kind descendant becomes owned, and the active parent is left alone.
- **Targets:** the deduplicated set of region roots the action made active (same definition as for one). They are
  disjoint by construction: a root's region excludes deeper roots.
- Paused-covered descendants: the same rule as for one.

**Add folder P** (new entry):
- **P is top-level, or under the other kind:** P is a region root. Target: P, plus every set-up record of the other
  kind created by this add that is eligible.
- **Existing configured descendants of P** (saving Add over them, as opposed to Start re-activating them): they were
  already syncing (or stopped/paused) before the Add, so the Add must leave them alone.
  - A **same-kind** descendant that was already independent and would otherwise be absorbed by P gets
    `OwnRegion = $true` in the same save. P excludes it and leaves its session and state alone. Previously inherited
    descendants stay in P's subtree. A stopped same-kind descendant stays excluded and can become owned when started.
  - Other-kind descendants are roots already: unchanged, not targets.
  - Descendants that are pending or unseeded from an earlier action are **not** pulled into this Add's targets: the
    full run (or their own targeted launch) handles them. This keeps the immediate run limited to what the Add changed.
- **P is inside an eligible parent of the same kind (D2, decided):** give P `OwnRegion = $true` and target P's new
  region immediately. Under the mirror lock: write P's pending marks, and mark the former owning region
  `ResyncPending` + `GuardedResync` **only if its filter text changes** (it does when P's subtree was covered by it).
  The immediate run lists and syncs P's subtree only. The former owner rebuilds its comparison history with P excluded
  on the next full run (proof P5). P's eligible descendants follow the rules above.
- **P is inside a paused ancestor:** saved and listed in `syncDeferred`, with the appropriate region's pending guard
  recorded as for Start. A launch refusal also leaves the saved change for a later run. A stopped ancestor refuses Add.
- **Existing configured path:** refused, as today. Nothing runs.
- **Keep both:** the newly added folder (`newId`) is the target, under the same rules. In the `b` branch, folder `a`'s
  Locate is not a target; it syncs at the next full run.
- **Reconnect:** the target is P (merge). Unknown IDs inside it are handled by the defer rule (§3.4); a reconnect with a
  fresh `id-index.json` is therefore usually deferred to the full run. That is expected, not a failure.

**Preview** (`Test-GuiPreview`): no state, ownership or launch change. The preview lines add "Would sync <x> now (only
this folder)" or "Would wait for the next sync: <reason>".

### 3.3 Launch path

- The save actions return `syncTargets` (always a JSON array of StateKeys, possibly empty) and `syncDeferred` (always
  an array of `{ name, reason }`). PowerShell 5.1 unwraps one-element arrays in `ConvertTo-Json` pipelines: build them
  as `[object[]]`/`[string[]]` values inside the result hashtable and test the JSON shape for 0, 1 and 2 entries.
- New GUI action `sync.startTargets { keys }`:
  1. `keys` missing, not an array, empty, or containing a non-string: `bad-request`. Nothing starts. **It never calls
     `Start-GuiTask` and never starts a full run.**
  2. Keys are deduplicated case-insensitively and capped at **100**. Above the cap: nothing starts, all are reported in
     `syncDeferred` ("too many folders at once; they sync with the next run").
  3. Re-reads the config and validates every key: a current StateKey of an **eligible region root** whose state entry
     has `ResyncPending` or is unseeded. Invalid keys are dropped with a reason, never expanded to a parent or a full
     run. If no key is left: `@{ started = $false; dropped = [...] }`.
  4. Applies the gates of `sync.start`: scheduled task exists and is enabled (else "Syncing is paused..."),
     `Assert-GuiNotBudgetPaused`, `Assert-GuiLockFree`. A refusal keeps the save; the message says the folder syncs
     with the next run.
  5. Launches detached like `sync.repair`: `conhost.exe` + `Get-HeadlessPowerShellArgument` + ` -FirstSyncKeys ` +
     `ConvertTo-ProcessArgument <base64>`, where `<base64>` is Base64 of the UTF-8 JSON array of keys. This avoids the
     `-File` array-binding problem and every quoting issue in names (spaces, quotes, `&`, `%`, non-ASCII, a leading
     `-`).
- `Invoke-Sync.ps1` gets `[string]$FirstSyncKeys`. It decodes strictly; a decode error, a non-array, an empty list, a
  combination with `-Resync`, or any key reported by `Get-UnknownPairNames` exits 1 **without running anything**. Then
  it calls `Invoke-MirrorRun -OnlyFolders <keys> -Mode first`.
- `Invoke-MirrorRun -Mode first` throws when its `-OnlyFolders` list is empty after filtering (defence in depth, since
  empty means "everything" in the full mode).
- UI: a new `requestTargetedSync(keys)` calls `sync.startTargets` only when `Array.isArray(keys) && keys.length > 0`;
  otherwise it calls nothing and shows the `syncDeferred` reasons. `syncAfter` passes `r.data.syncTargets` to it.
  **Sync now keeps calling the existing `requestSync()` / `sync.start` path.** A response without `syncTargets` (an
  older engine) is treated as an empty list, never as "run everything".
- `sync.start`, the scheduled task and `sync.repair` are unchanged.

### 3.4 Targeted ("first") run mode: bounded work

`Invoke-MirrorRun -Mode first -OnlyFolders <keys>` shares the per-region bisync body with the full run through
`Invoke-RegionSync` (extracted in Stage 3).

1. **Unchanged global gates:** lock (held for the whole run), config validation, private-path confirmation hash,
   budget, layout gate. These read config and state only; they enumerate no trees. State is re-read **after** taking
   the lock.
2. **Regions:** `Get-SyncRegions` as today (O(config entries) in memory, plus one batched `cryptencode`). Not
   optimised in this feature (follow-up F3).
3. **Per target only:** re-check eligibility (a key that is no longer an eligible root is skipped with a reason, never
   widened), `Test-FolderIdReadOnly` (root marker, local plus the PikPak root ID file), `Update-FolderFilterFile`, then
   `Get-RegionDirectories` (a local `lsf -R --dirs-only` of the **target's subtree only**).
4. **Bounded ID settlement (`Resolve-TargetDirectoryIds`)** — **plan first, write later**. The resolver decides every
   directory of the target before it writes any ID file. If any decision is "defer", it writes **nothing** (no minted
   ID files, no index or Searched change) and defers the target. Decisions, using bounded oracles instead of other
   regions' listings:

   | ID found in target dir | Bounded check | Decision |
   | --- | --- | --- |
   | none | – | mint a new ID (added to `Searched`) |
   | config pin of another entry | config only | the target dir gets a new ID (copy) |
   | indexed at this same path | – | keep |
   | indexed inside the target at another path | – | intra-target move: allowed (`Invoke-ReconcileMoves` on those moves only; From and To both under the target's place) |
   | indexed **outside** the target | read **one** ID file at the indexed PC path | same ID there: a copy, so the target dir gets a new ID (keeper rule b). Missing or different: moved in across a boundary, so **defer the target**. Read error: **defer**. |
   | not indexed, not in `Searched` | none (no PikPak-wide search) | **defer the target** (D4) |
   | in `Searched` | – | treat as new (same as the full run) |
   | other-kind marker / identity mismatch / contested | as in `Update-DirectoryIds` | skip with its Problem |
   | index entry at a `.pikpak-move-` temp place **under the target** | `lsf` that one place | as in step 5 of the full run, otherwise **defer** |

   An ordinary new directory (no ID file) is always minted, never deferred, so a normal Add or Start of a folder with
   new subfolders syncs immediately. Cost: O(directories in the target) local reads, plus at most one local ID-file read
   per target directory whose ID is indexed elsewhere, plus `lsf --max-depth 1` only for intra-target moves and temp
   places. **No other region is listed, and PikPak is not searched.**
5. **Moves:** only moves whose From and To lie under the target. If any planned move touches outside the target, the
   whole target is deferred (`move-deferred`), with nothing moved.
6. **Collision guard** (§3.6), then **bisync** of the target (`--resync`). It uses the run's remaining budget.
7. **On success:** set `Seeded`, `FilterHash`, `Identity`; clear `ResyncPending` and `GuardedResync`; clear the target's
   `first-sync-deferred` issue; add the target's directories to the index. `Save-IdIndex` and `Save-IdSearched` run
   under the lock and only add or replace entries at paths under the target, never others.
8. **Skipped in first mode** and left to the next full run: the prune (step 6), `LastSuccess` and success bookkeeping
   (step 8), PendingOldCopies deletes (5b), every cross-boundary move, global index housekeeping, and the stale
   notification. `Publish-ConfigBackup` in `Invoke-Sync.ps1` still runs (one small upload; it makes the new folder list
   recoverable).
9. **RunStatus/Activity:** use the existing `Scope = 'some'` value, with `Order` equal to the targets.

**Deferred** means: the target is not bisynced, its `ResyncPending` + `GuardedResync` (or unseeded) state stays, a folder
issue of kind `move-deferred` or `first-sync-deferred` explains why, and the next scheduled or manual full run handles it
normally, with the collision guard. A deferral is never permanent: the full run settles IDs with its normal (searching)
reconcile and clears the issue on success. Stage 3 confirms (research item R1) that the index keeps entries for regions
that were stopped; if it does not, a long-stopped child's first Start is deferred once, and the full run settles it.

### 3.5 Ordering, the lock, and follow-up full runs

- The save and the ownership/pending marks are written under the mirror lock. As today, state is written first and the
  config second, so a run never sees an owned or started folder without its pending marks. A failed state write aborts
  before the config is written; a failed config write leaves only extra pending marks, which cost at most one resync.
- The first-mode run holds the same lock for its whole duration. A scheduled or manual full run that starts meanwhile
  finds the lock taken and skips, as today. Two runs never overlap. A save attempted during a run fails with `locked`,
  as today.
- **The follow-up full run** sees an owned child as a region with its own session. A started child leaves the former
  owner's filter unchanged (P2). Adding a child that was already covered changes the filter, so the former owner
  resyncs, guarded, with the child excluded before it can use a normal bisync (P5). If the targeted run failed, was
  deferred, was budget-cut or never launched, the full run resyncs the target, guarded.
- Interrupted run (a killed process): the bisync `*.lck` is cleared by the next run, which holds the only lock
  (`Run.ps1` step 1). The pending marks survive, and the next run resyncs, guarded. Nothing is deleted.
- **Cancellation:** there is no run cancellation; that stays. A dismissed Add, Keep both or confirm dialog saves nothing
  and launches nothing (existing JS tests stay green).
- **Schedule fallback:** whenever the immediate run is refused, deferred, fails or never starts, the scheduled full run
  finishes the first sync. If the schedule is paused, the message says the folder syncs when syncing is turned back on.

### 3.6 Collision policy (D1, decided: keep both)

Today's first resync overwrites the PikPak copy of a file that exists on both sides with a different size or modtime
(Path1 wins). Plain regions may keep the old copy in `--backup-dir2` (P1 checks it); encrypted regions lose it.

**Guard** (in `Invoke-RegionSync`, runs whenever a region is about to `--resync` **and** its state has
`GuardedResync = $true`, in first mode and in full runs alike):

1. List both sides of **that region only**, through its filter file: `rclone lsjson -R --files-only --filter-from
   <region filter>` on the local path and on the remote place (the crypt remote for encrypted regions, so names are
   plain). This works without hash support in PikPak. Use the comparison the resync itself uses (size and modtime with
   the run's modify-window; add checksum only if `RcloneArgs` passes a checksum compare). P1 records exactly which
   differences v1.75.2's resync overwrites, and the guard must match it.
2. **Ambiguous or unsafe means defer, nothing renamed, nothing synced** (issue `first-sync-collisions`, Needs attention):
   a file-vs-directory clash; more than **50** differing pairs, or more than **10 %** of the region's files; a listing
   error; a rename name that would exceed the name length limit.
3. Otherwise, for each differing pair, rename the **PikPak** copy server-side to
   `<name> (PikPak <yyyy-MM-dd HHmm>)<ext>` (`moveto` on the plain remote, or on the crypt remote for encrypted), adding
   ` 2`, ` 3`, ... if that name exists on either side. A rename failure stops the guard and defers the region; renames
   already done are safe (both versions are kept, and the next resync sees no collision for them).
4. The resync then downloads the renamed copy and uploads the PC copy, so both versions end up on both sides. The
   downloaded copies count against the budget.

Resyncs **without** `GuardedResync` (repair, filter changes from other edits, budget-reset `Seeded`) keep today's
behaviour; extending the guard to them is follow-up F1 (D5).

### 3.7 Upgrade, downgrade, backup

- Upgrade: the fields are absent, so behaviour is identical. No migration.
- Downgrade to an older build: `OwnRegion` is ignored, so the owned child is absorbed into its parent. The parent's
  filter changes and its FilterHash with it, so the parent resyncs (union, no deletes; unguarded in the old build).
  That costs a re-listing; data is safe except for the old Path1-wins rule. `GuardedResync` is ignored. The child's
  session files are left unused. This gets a line in the HANDOFF.
- `Test-MirrorConfig` validates `OwnRegion` as a bool (as for `Stopped`). `ConfigWriter` needs no change (it writes
  every key); a test proves the key round-trips. The folder-list backup and restore (`Backup.ps1`, `GuiBackup.ps1`)
  carry it: Stage 1 checks the restore path and adds a test.
- Forget of an owned child behaves as today: the subtree rejoins the parent, the parent's filter changes, and the
  parent resyncs (unguarded: not caused by Add/Start).
- State: `GuardedResync` is an optional bool in the pair state record; `Get-MirrorState`/`Save-MirrorState` must round
  trip it, and unknown readers ignore it.

## 4. Acceptance criteria

1. Start (one) of a stopped inherited child C under an active, seeded parent P: C becomes owned, and a first-mode run
   starts within a few seconds. That run lists and bisyncs only C, locally and in PikPak. P's filter file and hash are
   unchanged, P is not resynced, and no sibling is listed.
2. Start (one) of a stopped X whose subtree holds owned or other-kind descendants: exactly X's region plus those
   descendant roots are targets, each with fresh pending marks (state created if missing).
3. Start (all) and Add launch exactly the target set defined in §3.2: disjoint roots, with no stopped, paused-covered or
   unrelated region.
4. Add of P over existing same-kind configured descendants keeps their state and sessions (they become owned, are not
   targets, get no pending mark). Nothing about them is listed in the immediate run.
5. The immediate run makes no PikPak-wide search, no listing of another region, no cross-boundary move, no prune and no
   old-copy delete. The engine tests assert this through recorded rclone calls (§8).
6. Fail closed: every condition in §3.4 and §3.6 that cannot be proven defers the target, keeps its pending marks,
   writes no ID file, and shows a reason. The run never widens to more folders and never becomes a full run.
7. No accidental full run: an empty, missing, malformed or all-invalid key list starts nothing, at every layer (JS,
   `sync.startTargets`, `Invoke-Sync.ps1`, `Invoke-MirrorRun -Mode first`).
8. Keys with spaces, quotes, `&`, `%`, non-ASCII characters or a leading `-` reach `Invoke-MirrorRun` unchanged.
9. A paused schedule, a reached budget or a held lock refuses the launch. The save is kept, the message says why, and
   the next full run syncs the folder.
10. Sync now and the scheduled run behave exactly as before for regions without `GuardedResync` (existing tests stay
    green; `sync.start` is unchanged).
11. Same-name collisions in a guarded resync keep both versions on both sides, plain and encrypted, in first mode and in
    a full run after a deferral. Over the cap or ambiguous: nothing renamed, nothing synced, Needs attention.
12. The state after a failed, budget-cut, deferred or killed targeted run lets the next full run finish the first sync,
    guarded, with no deletion on either side. A new subfolder without an ID file never causes a deferral.
13. Previews change nothing and describe the targeted launch.
14. Adding a child C inside an active same-kind parent starts C immediately when eligible. Neither the parent nor C's
    siblings are listed or synced during the immediate run. The next full run rebuilds the former owner's comparison
    history with C excluded, guarded, and leaves C's state and data under its own region.

**Depends on proof** (Stage 0, run by Luna in parallel; results gate Stage 1):

| Proof | Conclusion that depends on it | If it fails |
| --- | --- | --- |
| P1 | Which differences resync overwrites (guard compare rule); whether plain backup-dir catches overwrites today | Guard still ships (keep both does not rely on backup-dir); adjust the compare rule to match |
| P2 | "Parent untouched" on Start of an inherited child (AC 1) | Stop. Fallback to decide: mark the parent `ResyncPending` + `GuardedResync` and defer it, like D2 |
| P3 | Creating a pending state entry is enough against stale listings | Stop. Also delete the key's old listing files when the state entry is created |
| P5 | D2: deferred parent resync respects the new exclusion; no stale deletes/transfers into C; recovery after a failed C run | Stop. Add inside an active same-kind parent becomes save-only (`syncDeferred`) until resolved |
| Pester 5.7.1 available | Engine acceptance can be shown at all | Blocker for every engine stage: report, do not merge unverified |

## 5. Decisions

| # | Decision | Status |
| --- | --- | --- |
| D1 | Collision policy on a guarded first resync | **Decided:** keep both (rename the PikPak copy), cap 50 or 10 %, defer when ambiguous or unsafe |
| D2 | Add of a same-kind folder inside an active same-kind folder | **Decided:** own region, sync immediately, defer the parent resync to the next full run |
| D3 | Start all: descendants under a parent started in the same action | Default: inherited into that parent; owned only when their parent was already active |
| D4 | Unknown, never-searched IDs inside a target | Default: defer to the full run (no PikPak-wide search in the immediate run) |
| D5 | Collision guard on full-run resyncs | Default: **only** resyncs marked `GuardedResync` by this feature (necessary). All other resyncs: follow-up F1 |
| D6 | Show ownership in the UI | Default: no; internal only, rows look the same |
| D7 | The uncommitted full-run auto-sync diff | Default: carry its whitelisted files into this branch; its full-run launch is replaced in Stage 6 and never ships |
| D8 | Many targets at once | Default: cap 100 keys per launch; above it nothing starts immediately, the full run handles them |

## 6. Stage 0: early local proofs (Luna, in parallel; gate before production edits)

Spike scripts under the scratchpad, using the alias harness of `StopStartIntegration.Tests.ps1`. Each gives a pass/fail.

- **P1 (resync overwrite):** both sides hold `a.txt` with different content (size differs; then same size, modtime
  differs). Run `bisync --resync` with the `RcloneArgs` flag set. Record which cases overwrite Path2, whether the old
  Path2 copy lands in backup-dir2, and the same over a crypt remote with no backup-dir2. Record the version and flags.
- **P2 (owned child leaves the parent valid):** seed P with stopped child C (C excluded). Change files in C on both
  sides. Mark C owned and started. Resync C alone. Then run a normal P bisync and assert: no `--resync` for P, equal
  filter hash, P's listing files unchanged for C paths, no deletes, no transfers in P. Repeat plain/plain,
  encrypted/encrypted, and encrypted C inside plain P (EncLeaf).
- **P3 (stale listings):** C was a top-level region with listings, then a nested stopped child, then owned and started.
  Assert the forced resync (pending state created) and no deletion of files removed since.
- **P5 (new child split from an active parent):** seed a parent with a child still in its listings and 10 sibling
  directories. Add the child and assert that the targeted run enumerates and syncs only the child, leaving the parent's
  listing files untouched. Then run a full sync and assert that the parent resync excludes the child, produces no child
  transfers or deletions, and clears its pending flag only on success. Plain and encrypted; repeat with a failed or
  interrupted child first run.
- **P2/P5 results:** With rclone 1.75.2 on disposable local alias and crypt remotes, P2 left existing parent listings
  byte-identical in plain/plain and crypt/crypt and the subsequent normal parent run ignored the child. P5 left the
  existing parent listings unchanged during child resync; after excluding the child, the parent resync transferred
  zero bytes in both plain/plain and encrypted-inside-plain fixtures. The latter used both the PC name and EncLeaf.
- **Pester availability:** Pester 5.7.1 was already installed. Prepending the directory containing its `Pester`
  module folder to the test process's `PSModulePath` made it importable by `tests/run.ps1`. No package restore was
  needed. The test process also needed local registry access to Pester's temporary HKCU key.

(P4, the enumeration bound, is asserted by the Stage 5 tests.)

## 7. Staged implementation (Sol)

One implementation owner: GPT-Sol, in this worktree only. Luna/Haiku run every command and report exact commands, exit
codes and the tested revision. Each stage ends with its tests green and a commit on `feat/targeted-add-start-sync`. Do
not start Stage 1 until the coordinator forwards the Stage 0 results.

**Stage A — carry forward (no behaviour change beyond the reviewed diff).** Apply the whitelist of §9.1 from
`G:\pikpak-mirror` (read-only there). Allowed files: exactly the §9.1 list. Check: `node --test`, `tests/run.ps1
-Filter Gui`, `git diff --check`. Commit "chore: carry forward reviewed auto-sync UI pieces".

**Stage 1 — ownership model.**
- Files: `scripts/lib/Tree.ps1` (predicate), `scripts/lib/Config.ps1` (bool validation), `scripts/lib/Backup.ps1` and
  `scripts/lib/GuiBackup.ps1` only if the restore path drops unknown keys, `scripts/lib/State.ps1` only if needed to
  round-trip `GuardedResync`, plus caller fixes found by the audit in `Status.ps1`, `Gui.ps1`, `GuiActions.ps1`,
  `Convert.ps1` (only where the audit shows a wrong result).
- Tests: `Tree.Tests.ps1` (owned child is a root; regions disjoint), `Filters.Tests.ps1` (rule text identical for a
  stopped and an owned child: plain, encrypted, EncLeaf), `Config.Tests.ps1`, `ConfigWriter.Tests.ps1` (round trip),
  `Backup.Tests.ps1`, `State.Tests.ps1`, `Status.Tests.ps1`, `Gui.Tests.ps1`.
- Acceptance: absent `OwnRegion` gives byte-identical regions and filters to 22f0b24 on the existing fixtures.

**Stage 2 — actions (`folders.start`, `folders.add` and its Keep both/reconnect branches, previews).**
- Files: `scripts/lib/GuiActions.ps1` (and a small helper in `Tree.ps1` for "roots made active" if useful).
- Behaviour: §3.2 exactly; pending marks with state creation; `syncTargets`/`syncDeferred` result shape; paused gate;
  former-owner mark only when its filter text changes.
- Tests: `GuiAction.Tests.ps1`, one fixture per §3.2 case: Start one (top-level, inherited, with owned and other-kind
  descendants, under paused), Start all (D3 cases), Add (top-level, under other kind, over same-kind descendants, inside
  active same-kind parent, under paused, Keep both a/b, reconnect, preview), JSON shape for 0/1/2 targets, state written
  before config and nothing written on a lock failure.

**Stage 3 — shared region sync and collision guard.**
- Files: `scripts/lib/Run.ps1` (extract `Invoke-RegionSync`, a pure refactor first, committed separately with the full
  suite green), a new `scripts/lib/Collisions.ps1` (or inside `Run.ps1`), `scripts/lib/_load.ps1` if a file is added,
  `scripts/lib/RcloneArgs.ps1` only for listing/moveto argument builders.
- Behaviour: §3.6; clears `GuardedResync` with `ResyncPending` on success only.
- Tests: `Run.Tests.ps1` (guard runs only when `GuardedResync`; unguarded resync unchanged), new
  `tests/CollisionGuardIntegration.Tests.ps1` (real rclone, alias + crypt: rename, both versions on both sides, cap,
  file-vs-dir, rename failure, name clash suffix).

**Stage 4 — bounded reconcile.**
- Files: `scripts/lib/Reconcile.ps1` (`Resolve-TargetDirectoryIds`, intra-target moves, plan-then-write).
- Research item R1 (Luna, before coding): does the index keep entries of stopped regions? Report with file references.
- Tests: `Reconcile.Tests.ps1` (every row of the §3.4 table, plus "deferral writes nothing"), a **differential test**
  showing that for generated fixtures the decisions for target directories equal the full `Invoke-RunReconcile`
  decisions or the target is deferred, `ReconcileIntegration.Tests.ps1`.

**Stage 5 — first-mode run and entry point.**
- Files: `scripts/lib/Run.ps1` (`-Mode first`, empty-list throw, the §3.4 step 8 skips, `Scope = 'some'`),
  `scripts/Invoke-Sync.ps1` (`-FirstSyncKeys`), `scripts/lib/RunStatus.ps1`/`Activity.ps1` only if the scope needs it.
- Tests: `Run.Tests.ps1` (mocked rclone call log: only target paths; `Find-RemoteDirectoryIds` never called; no prune,
  no 5b; empty list throws), a new `tests/TargetedSyncIntegration.Tests.ps1` (§8 matrix), `RunStatus.Tests.ps1`.

**Stage 6 — GUI launch.**
- Files: `scripts/lib/GuiActions.ps1` (`sync.startTargets` + dispatch entry), `scripts/Invoke-GuiAction.ps1` only if the
  action table lives there, `gui/ui/app.js`, `gui/ui/folders.js`, and `gui/src-tauri/src/bridge.rs`: add `sync.startTargets`
  wherever `sync.repair` is listed (`bridge.rs:136` and the action lists near `:510`/`:540`), and nothing else in Rust.
- Behaviour: §3.3; Sync now unchanged; wording for deferred, paused, budget and lock cases; keep the Waiting to sync
  pill.
- Tests: `GuiAction.Tests.ps1` (bad keys, cap, dropped keys, every gate, launch line with a hostile name decoded back
  exactly, never `Start-GuiTask`), JS `folder-sync-start`, `encrypted-add`, `app-state` (empty/missing `syncTargets`
  launches nothing; Sync now still calls `sync.start`).

**Stage 7 — scale, recovery and docs.**
- Files: tests from §8 not yet written, `docs/HANDOFF.md`, `docs/OPEN-REQUIREMENTS.md` (behaviour, downgrade note,
  follow-ups F1-F4, owner live check).

**Not allowed in any stage:** changes to `sync.start`, the scheduled task definition, `sync.repair` semantics, the
full-run reconcile decisions, the layout/migration code, release/version files; any edit in `G:\pikpak-mirror`; live
PikPak calls; real credentials in fixtures.

## 8. Tests and exact commands

New or extended Pester files: `Tree`, `Filters`, `Config`, `ConfigWriter`, `Backup`, `State`, `Status`, `Gui`,
`GuiAction`, `Reconcile`, `ReconcileIntegration`, `Run`, `RunStatus`, plus new `tests/CollisionGuardIntegration.Tests.ps1`
and `tests/TargetedSyncIntegration.Tests.ps1` (real rclone, `-Skip:$script:NoRclone`, same alias harness).

- **10 siblings:** a parent P with a stopped child and 10 same-kind siblings (each 3 dirs, 2 files ≤ 1 KB). Start the
  child. Only its local path and place appear in recorded `lsf`/`lsjson`/`bisync` calls; P's listing files are
  byte-identical before and after; no sibling's state changes.
- **100 top-level regions:** Add one new folder. One region listed, `Find-RemoteDirectoryIds` not called,
  `id-index.json` only gaining entries under the new folder, wall time below a measured bound (baseline full run on the
  same fixture recorded for comparison).
- **Real rclone local aliases:** plain, encrypted (crypt over the alias, test password in the throwaway config), and
  encrypted inside plain (EncLeaf excludes on both sides).
- **Collisions:** differing same-name files, plain and encrypted: both versions on both sides after the targeted run;
  the same after a deferred targeted run followed by a full run; cap and file-vs-dir defer with nothing renamed.
- **Interruption:** kill the runner during the bisync (a test hook that throws after N files), restart with a full run:
  guarded resync, no deletions, pending marks cleared only after success.
- **Budgets:** remaining budget below the target size: run cut, `Seeded` reset, next full run completes, nothing
  deleted. A day/month pause refuses the launch with the save kept.
- **Invalid IDs:** unknown → deferral with no ID file written; indexed elsewhere and still there → new ID; moved in from
  another region → deferral, nothing moved; corrupt ID file or `id-index.json` (`.bad` copy) → deferral or skip;
  config-pin conflicts; identity mismatch markers; new subfolders without ID files → minted, not deferred.
- **Keys:** empty/missing/malformed/all-stale lists start nothing (JS, action, script, run); hostile names round trip.
- **Restart:** `ResyncPending` with a stale `Seeded` record and old listing files → forced resync; a stale key (folder
  removed meanwhile) is dropped with a reason.
- **Unchanged full paths:** existing `sync.start`, scheduled run and `-OnlyFolders` tests (`Run.Tests.ps1:1700-1704,
  2570-2592`) stay green.

Commands, run from this worktree:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tests/run.ps1                      # full engine suite (Pester 5.7.1)
powershell -NoProfile -ExecutionPolicy Bypass -File tests/run.ps1 -Filter Tree
powershell -NoProfile -ExecutionPolicy Bypass -File tests/run.ps1 -Filter GuiAction
powershell -NoProfile -ExecutionPolicy Bypass -File tests/run.ps1 -Filter Reconcile
powershell -NoProfile -ExecutionPolicy Bypass -File tests/run.ps1 -Filter CollisionGuard
powershell -NoProfile -ExecutionPolicy Bypass -File tests/run.ps1 -Filter TargetedSync
node --test                                                                             # JS
cargo test --manifest-path gui/src-tauri/Cargo.toml                                     # Rust (bridge allow-list, Stage 6)
git diff --check
rclone version
```

No live PikPak run is part of this plan. A final owner check on the live account (≤ 1 MB test folders, one Add and one
Start of an inherited child) needs the owner's explicit permission.

## 9. Handoff details

### 9.1 Carry-forward whitelist (Stage A)

From `G:\pikpak-mirror` working tree (uncommitted, reviewed), into this worktree, without modifying or committing
anything in `G:\pikpak-mirror`:

- Tracked, modified: `gui/ui/app.js`, `gui/ui/folders.js`, `scripts/lib/Gui.ps1`, `tests/Gui.Tests.ps1`,
  `tests/js/app-state.test.mjs`, `tests/js/encrypted-add.test.mjs`.
- Untracked: `tests/js/folder-sync-start.test.mjs`.
- **Not** carried: `%SystemDrive%/`, `target/`, and the plan file (already copied here).

Method: `git -C G:/pikpak-mirror diff 22f0b24 -- <the six files>` applied with `git apply --3way` here, plus a plain
copy of the untracked test. Verify `git -C G:/pikpak-mirror rev-parse HEAD` is still 22f0b24 first; if it moved, stop
and report.

### 9.2 Necessary work vs follow-up

Necessary for this feature: Stages A, 1-7 above, including the `GuardedResync` collision guard in full runs (otherwise
a deferred first sync would end in a silent Path1-wins overwrite).

Follow-ups (not in this branch):
- **F1** collision guard for every resync (repair, filter changes, budget reset) — D5 extension.
- **F2** a bounded PikPak lookup for unknown IDs so reconnects can sync immediately instead of deferring.
- **F3** compute places and excludes only for targets (the remaining O(entries) cost).
- **F4** manual sync of selected folders and Resume, reusing `sync.startTargets`.

## 10. Changes from the review draft

- Start (one/all) now targets every region root it re-activates, including already-owned same-kind descendants, not
  only other-kind ones; Add over existing descendants owns them without targeting or pending marks.
- `GuardedResync` state flag; the guard runs in full runs for those regions only (D5 scoped), so a deferral cannot end
  in a silent overwrite and Sync now is otherwise unchanged.
- Guard compares with `lsjson` listings (no hash dependency) and defers on ambiguity, rename failure or long names.
- Plan-then-write ID settlement: a deferral writes no ID files; new subfolders are minted, never deferred.
- Keys passed as Base64 JSON (`-FirstSyncKeys`) because `-File` cannot bind string arrays; empty lists rejected at
  every layer; separate `requestTargetedSync`; cap of 100 keys.
- Stage order: guard before the first-mode run; Stage A carry-forward; allowed files per stage; proof-dependent
  conclusions and their fallbacks listed in §4.
