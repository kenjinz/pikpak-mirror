# Targeted Sync Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking. In this repo the Orca feature workflow (`rules/orca-feature-workflow.md`) controls execution: one implementation owner, Sol writes tests, Luna/Haiku run commands, Opus (high) reviews.

**Goal:** A Home **Sync this folder** command that runs an ordinary two-way sync of the region that owns the chosen folder, then a background detector that queues the regions changed on the PC, so that a small edit in a large library compares only the changed regions with PikPak. The scheduled full sync and **Sync now** remain the way cloud-only changes are found.

**Architecture:** Targeted runs reuse `Invoke-MirrorRun -OnlyFolders` (normal `bisync`, no forced `--resync`, same filters, ID/move checks, budget and delete safety). A new module resolves a path to the `Get-SyncRegions` item that owns it, and a durable per-region queue records pending work. Milestones come in this order: measurements, then manual sync, then the queue, then a read-only local inventory detector run by a hidden scheduled task. After that come a gated NTFS change-journal probe, and only if the probe passes, a journal accelerator. A further gated milestone shrinks the full-tree reconcile walk. Reconcile cost is measured separately from region comparisons (bisync calls) and bytes.

**Tech Stack:** Windows PowerShell 5.1 + Pester 5.7.1 (`tests/run.ps1`), rclone 1.75.2 (bisync, lsf), plain-JS UI in `gui/ui` (`node --test`), Tauri bridge (`gui/src-tauri/src/bridge.rs`, `cargo test`), Task Scheduler (`New-MirrorTaskSpec` / `Install-MirrorTask`).

**Spec:** `docs/superpowers/specs/2026-12-03-targeted-sync-design.md`. Context: `docs/HANDOFF.md`, `docs/OPEN-REQUIREMENTS.md`, `rules/project-checks.md`.

## Global Constraints

- Targeted runs use the existing engine (`Invoke-MirrorRun`, `New-BisyncArgs`, `--compare size,modtime`). Do not replace the transfer engine. Do not pass per-run dynamic filters to bisync. The filter file stays exactly what `Update-FolderFilterFile` writes for the region.
- A manual **Sync this folder** never adds the region to `-ForceResync`. `--resync` happens only for the reasons that exist today: the region is unseeded, the filter hash changed, the identity changed, `ResyncPending` is set (a move), or the owner chose Repair.
- Keep region boundaries, excludes, folder-ID checks (`Test-FolderIdReadOnly`, `Test-FolderIdBeforeSync`, `Test-RemoteFolderIdBeforeSync`), move deferral, `--max-delete`, `--max-transfer` budget handling, stuck-upload and repair behavior unchanged.
- Paused regions are never synced. Stopped entries are never synced and are never the target of a request.
- Keep **Sync now** (`sync.start` → scheduled task `PikPakMirror-Sync`) and the scheduled full-run cadence (`SyncIntervalMinutes` ∈ {0,15,30,60,180,360}, `SyncTime`, `SyncAtLogon`). A background targeted run must not remove a scheduled full run (see D9).
- Change detection runs as the interactive user with `RunLevel Limited` (as `Install-MirrorTask` does today). It never needs elevation or the visible app. It never creates, resizes or deletes a USN journal, and it never writes inside a synced folder.
- If detection cannot vouch for a region, it must say so in status and fall back to the scheduled full checks. It must never quietly stop detecting changes.
- Logs and state file names never contain an encrypted folder's name or path. Use `Get-FolderLogName` and counts. Inventory and baseline files are named by a hash of the StateKey.
- Keep the existing same-size caveat in `docs/HANDOFF.md:194` ("an edit made in PikPak that keeps the exact same file size is not noticed") and in README lines 155 and 631, word for word. Targeted runs have the same limit.
- Development checks use fixtures under `$TestDrive` with a throwaway `RCLONE_CONFIG`, following the pattern of `tests/StopStartIntegration.Tests.ps1`. Any check against the live PikPak account, or the owner's real volumes and config, is a separate owner-authorized step and is marked **[owner]** below.

## Review Focus

1. **An edit made while a targeted or full run is in progress.** The region stays queued and syncs on the next pass. Test: `Complete-TargetWork keeps an item added after the run started` (Task 5).
2. **The config changes between enqueue and run** (the folder is stopped, a same-kind entry is added above it, or its kind is converted). The item moves to the new owning region or is dropped, and a stopped folder is never synced. Test: `Update-TargetQueueOwners remaps and drops` (Task 5).
3. **The queue or a baseline file is corrupt or unreadable.** The app requests a full run, the file is set aside, and status shows the problem. Test: `a corrupt queue requests a full run` (Task 5) and `a corrupt baseline makes the region untrusted and queues a recheck` (Task 7).
4. **The watcher's targeted run holds the lock when the scheduled full run starts.** The full run is not lost. Test: `a locked full run sets FullPendingSince and the watcher runs it` (Task 9).
5. **A region whose inventory fails or exceeds its time budget** (an unreadable subfolder, a huge tree). No baseline is committed, the region is shown as "checked at the full sync" with a reason, and full checks continue. Test: `an incomplete scan commits nothing and marks the region untrusted` (Task 7).

---

## How it works today (read before any task)

- **Regions.** `Get-SyncRegions -Config` (`scripts/lib/Tree.ps1:541`) returns the region roots, which are `Get-SyncFolders` items with `Excludes`. A same-kind nested entry has no region of its own: `Get-TreeRegionRoot -TreeEntry` (`Tree.ps1:419`) walks up to the root that syncs it and returns `$null` when the entry is effectively stopped. A paused or stopped nested entry is excluded from its enclosing region on both sides. `Get-TreeEntries` (`Tree.ps1:5`) returns `Kind, Entry, Local, Key, Parent, Stopped, Paused`. Here `Stopped` and `Paused` are effective values, inherited from ancestors. `Get-RegionForPath -Regions -Path` (`Reconcile.ps1:964`) returns the nearest region root by prefix, but it ignores excluded subtrees.
- **Run.** `Invoke-MirrorRun -Config -Now [-ForceResync] [-OnlyFolders <StateKey[]>] [-Scope repair|convert]` (`scripts/lib/Run.ps1:339`) runs these steps:
  1. Take the lock (`Enter-MirrorLock`, `<StateDir>\sync.lock`). If it is held, return `Skipped = 'locked'`.
  2. Check config and confirmation.
  3. Check the budget.
  4. Check the layout gate.
  5. Compute `$regions = Get-SyncRegions`. When OnlyFolders is given, `$folders` is filtered to it (`Run.ps1:504-507`).
  6. Reconcile: `Invoke-RunReconcile` (`Reconcile.ps1:990`) lists **every** region, as a local `rclone lsf -R --dirs-only` per region via `Get-RegionDirectories` (`Reconcile.ps1:4`), plus a PikPak ID search only for unknown IDs. It defers moves whose other end does not sync (`Reconcile.ps1` ~1130-1170) and returns `Skips, Forced, Dirs, Filters, Moved`. `Forced` sets `ResyncPending`.
  7. Loop over the regions: one bisync per region (`New-BisyncArgs`), with `$resync` set by the existing rules (`Run.ps1:675-683`).
  8. A partial run skips the prune and `LastSuccess` (`Run.ps1:341-345`). It returns `Ran, Skipped, Errors, Moved, OldCopies`.
- **Entry points.** `scripts/Invoke-Sync.ps1` handles both full runs and `-Resync <StateKey>` (repair). `sync.start` (`GuiActions.ps1:2739`) checks that the task is enabled, the budget is available (`Assert-GuiNotBudgetPaused`, `:2720`) and the lock is free (`Assert-GuiLockFree`, `:2750`), then starts the `PikPakMirror-Sync` task. `sync.repair` (`GuiActions.ps1:2784`) resolves a nested entry to its region root and starts `conhost.exe --headless powershell … Invoke-Sync.ps1 -Resync <key>` detached, through `Start-GuiDetached` and `Get-HeadlessPowerShellArgument` (`Setup.ps1:5`).
- **Scheduled task.** `New-MirrorTaskSpec -Kind Sync` (`Setup.ps1:11`) defines triggers (AtLogOn +15 min, plus Every N minutes or Daily) and `MultipleInstances IgnoreNew`. `Install-MirrorTask` (`InstallSteps.ps1:254-308`) registers it as `-LogonType Interactive -RunLevel Limited`. Three places call `Register-MirrorTasks` (`InstallSteps.ps1:313`): Install.ps1, `schedule.set` (`GuiActions.ps1:3260`), `setup.finish` (`:3564`), plus the per-app-start cleanup (`InstallSteps.ps1:498`). The cleanup call is how existing installs pick up a changed task.
- **State.** `state.json` (`State.ps1`) holds a `Pairs[<StateKey>]` entry per region, with `Seeded`, `FilterHash`, `Identity`, `ResyncPending`, `LastSuccess` and `LastOutcome`. `id-index.json` (`Reconcile.ps1:37-120`) maps **PikPak folder IDs** (`.pikpak-id`) to PC paths. It is not an NTFS file-reference map and is not reused for one.
- **Home.** `openFolderMenu` (`gui/ui/app.js:647`) is the set-up row menu, and `openSubMenu` (`app.js` ~679) is the menu for a not-set-up child. `repairFolder` (`app.js:804`) shows the confirm, call and say pattern. In the bridge, `is_write_action` (`bridge.rs:126`) and `action_timeout` (`:93`) are pinned by `write_action_table` (`:501`) and `action_timeout_table` (`:472`). JS tests live in `tests/js/*.test.mjs` and must not import `bridge.js`.
- **Run labels.** `RunStatus.ps1:70` accepts Scope ∈ {all, some, repair, convert}. `Gui.ps1:53` labels `some` as "Selected folders", and `Gui.ps1:475` treats some/repair/convert as partial.

## Decisions (settled; the owner may revisit)

- **D1. What is a target.** A request is a PC path. Resolve it with these rules:
  1. Find the nearest tree entry whose Key is a prefix of the path.
  2. If there is none, refuse with `not-found` ("This folder is not synced.").
  3. If that entry is effectively Stopped, refuse with `refused` and name the top-most stopped entry, as `sync.repair` does.
  4. If it is effectively Paused, refuse with `refused` ("'<name>' is paused. Resume it first.").
  5. Otherwise the target is `Get-TreeRegionRoot` of that entry, which is a `Get-SyncRegions` item.

  A same-kind nested entry and any not-set-up child therefore resolve to the enclosing region. An encrypted entry inside a plain region is its own region, and the reverse also holds. The answer always reports the actual scope as `{ name; private; partOf }`. `partOf` is the requested entry's or child's name when it differs from the region root.
- **D2. Manual run path.** The GUI action `sync.folder { path }` checks that sync is on (task enabled), the budget is available and the lock is free (M1). It then starts `Invoke-Sync.ps1 -Targets <StateKey>` detached, the same way repair does. `Invoke-Sync -Targets` calls `Invoke-MirrorRun -OnlyFolders $Targets -ExpandMoves` with no `-Scope` (the run derives the `some` label) and an empty `-ForceResync`. `-Targets` and `-Resync` together are refused.
- **D3. Both ends of a move.** `Invoke-RunReconcile -ExpandSelected` adds the partner region of any planned move that touches a selected region, provided the partner is listed, not paused, and not skipped. It repeats this until nothing changes, and returns `Added`. `Invoke-MirrorRun -ExpandMoves` appends those regions to `$folders`, `runStatus.Order` and the activity journal. A move whose partner cannot sync (paused, stopped, or failing its ID check) keeps today's `move-deferred` skip and message, and the GUI shows that reason from `LastRunInfo` as it does today. A move that is made still forces `ResyncPending` on both ends, which is the existing rule.
- **D4. Queue.** The queue lives in `<StateDir>\changes\queue.json` and is guarded by its own lock, `<StateDir>\changes\queue.lock`, not `sync.lock`. Taking the queue lock retries for up to 5 s in 100 ms steps. Writes are atomic: write a `.tmp` file, then `[IO.File]::Replace` it in (or `Move` it in when the target does not exist yet). The schema is:
  ```
  { Version: 1,
    Items: { <StateKey>: { StateKey, FirstAdded, LastAdded, Sources: [manual|pc-change|recheck], Attempts, NextTry } },
    FullPendingSince: <iso|null>,
    Detector: { Mode: inventory|journal|off, Reason, LastScan, LastError } }
  ```
  A run completes an item only when the region is in `Ran` (its bisync exited 0) and `LastAdded <= RunStarted`, where `RunStarted` is the `-Now` passed to the run. Full runs complete items too: "a successful full sync satisfies work it covered". A failed or budget-cut region keeps its item. The existing `Seeded = $false` rule already makes the next run resync after a budget cut. A crash or kill never reaches the completion step, so the item stays.
- **D5. Retry policy.** A watcher-run attempt that leaves an item in the queue sets `Attempts++` and `NextTry = now + min(5 min × 2^(Attempts-1), FullInterval)`. `FullInterval` is `SyncIntervalMinutes`, or 24 h for daily. A manual request sets `Attempts = 0` and `NextTry = now`. A full run ignores `NextTry`.
- **D6. Primary detector.** For each region, run `rclone lsf -R --csv --format pst --time-format unixnano --filter-from <filter> --ignore-case`, with the same marker exclusions as sync and the region's local path. Parse CSV so commas and quotes in filenames are preserved. Group by parent directory and hash a canonical, ordinally sorted serialization of the entry name, type, size, and file modification time. Preserve the precision supplied by rclone. Use directory names to detect directory additions and removals. Use filtered metadata without hashing file contents or following links. Store the result per region in `<StateDir>\changes\inv\<16-hex of SHA-256(StateKey lower)>.json`. [rclone lsf reference](https://rclone.org/commands/rclone_lsf/)
  ```
  { StateKey, Signature, Generation, Captured, Trusted, Dirs: { <rel>: <digest> }, Files, Ms }
  ```
  `Signature` = hash of `Local lower | Id | Kind | filter Hash`. Any differing, added or removed directory means the region changed. A move across regions changes both regions, so both are queued.
  The watcher writes the filter rules to `<StateDir>\changes\filters\<hash>.txt` through a new optional `-Path` parameter on `Update-FolderFilterFile`. It never rewrites the run's own filter file outside `sync.lock`.
- **D7. Baseline trust.**
  - A new baseline starts untrusted. This covers a region with no baseline, a changed Signature, or a corrupt file. The region is queued with source `recheck`.
  - A baseline becomes trusted when a successful run covered the same region signature and started after the capture completed. Confirm only the exact baseline generation that was present at run start. Recheck changes observed after that capture on the next pass.
  - A diff against a trusted baseline queues the changed regions first and saves the new snapshot (trusted) second. If the save fails, the old baseline stays, and the next diff sees the same changes again.
  - A scan that fails (rclone exits non-zero, a throw, or the time budget runs out mid-region) commits nothing and marks the region `Untrusted` with a reason.
- **D8. Normal sync side effects.** Downloads, conflict copies and new `.pikpak-id` files written by a sync show up in the next diff. They trigger at most one extra targeted run, which is a no-op compare, and the region then converges. This is accepted for v1 and measured (`EchoRuns`). The listing-derived baseline in G3 is an optional optimization.
- **D9. Watcher and cadence.** A new scheduled task `PikPakMirror-Watch` runs `scripts\Invoke-Watch.ps1` every 5 minutes, plus at logon after 5 minutes when `SyncAtLogon` is enabled. It uses the same principal (Interactive, Limited), `MultipleInstances IgnoreNew`, hidden conhost, and execution settings as Sync. Inventory subprocesses enforce their own time limits so a scheduled task deadline cannot interrupt a transfer. Watch is enabled exactly when `PikPakMirror-Sync` is enabled, and every caller of `Register-MirrorTasks` registers it, so existing installs get it at the next app start. Each tick does the following:
  1. If the Sync task is disabled, the layout is not `tree`, or the budget is paused, it scans nothing and exits.
  2. It scans regions whose last scan is at least 15 min old, oldest first. Stop starting new scans after 60 s in a tick. An in-progress scan can finish within a 300 s per-region cap. A region that exceeds that cap is marked `Untrusted: too-large`.
  3. It enqueues changes.
  4. If `FullPendingSince` is set, it runs a full run (`Invoke-MirrorRun` without OnlyFolders). Otherwise, if items are due (`NextTry <= now`), it runs `Invoke-MirrorRun -OnlyFolders <due keys> -ExpandMoves -Scope changes`.
  5. If the sync lock is held, it leaves everything queued.

  Keep the existing full-run triggers. When a full run gets `locked`, `Invoke-Sync.ps1` records a pending full request. Give that request priority before the next inventory scan or targeted run. Recover it on an eligible tick under the normal lock and budget rules. Clear only requests covered by the full run. Check latency depends on active runs, budgets, and whether the Windows task is running.
- **D10. Manual while busy.** In M1, `sync.folder` refuses with `locked`, as Sync now does. Once the queue and Watch task are active, a busy request adds the item as `manual` and answers `{ started = $false; queued = $true }`. The watcher picks it up on an eligible tick. Enable the folder menu action during a run once this queueing behavior is available.
- **D11. Run label.** Add Scope `changes` to the `Invoke-MirrorRun` ValidateSet and to the `RunStatus.ps1:70` list, label it "Changed folders" in `Gui.ps1:53`, and treat it as partial in `Gui.ps1:475`. Manual targeted runs keep `some` ("Selected folders").
- **D12. Metrics.** `Invoke-RunReconcile` returns `Metrics = @{ Listed; Dirs; ListMs; IdSearchIds; IdSearchMs; MovesPlanned; MovesMade; Expanded }`. `Invoke-MirrorRun`'s result gains `Metrics = @{ Scope; Regions; Selected; ReconcileListed; ReconcileDirs; ReconcileMs; IdSearchIds; Compared; ComparedKeys; Resynced; Bytes; RunMs }`. Here `Compared` is the number of bisync invocations, each of which lists PikPak for one region, and `Bytes` is the sum of `$r.Bytes`. The run logs one line made only of counts: `metrics: scope=… regions=… listed=… dirs=… reconcileMs=… idSearch=… compared=… resynced=… bytes=… runMs=…`. The watcher logs `watch: scanned=… files=… scanMs=… changed=… queued=… untrusted=… echo=…`.

## Technical gates (bounded unknowns)

- **G1 — inventory cost [owner].** After Task 7, run `Measure-RegionInventory` once over the owner's real config. This is a local, read-only walk with no PikPak calls. Record files, ms and region, using names for plain regions only, in `docs/superpowers/notes/2026-12-03-targeted-sync-measurements.md`.
  - **Pass:** the whole library scans in ≤ 15 min of rotating 60 s ticks, and no region exceeds 300 s.
  - **Otherwise:** keep the defaults. Over-budget regions show as `too-large`, which is visible and falls back to full checks. Raise the per-region cap only on the owner's decision.
- **G2 — journal feasibility (Milestone 4) [owner].** Under the installed identity (a non-elevated interactive token; `whoami /groups` shows `Mandatory Label\Medium Mandatory Level`), on each volume that holds a region, verify read-only:
  1. Open the volume or a directory handle and call `FSCTL_QUERY_USN_JOURNAL`, which returns a journal ID and the First and Next USN.
  2. Read records from a saved USN through `FSCTL_READ_USN_JOURNAL`. The probe can also report an experimental `FSCTL_READ_UNPRIVILEGED_USN_JOURNAL` result. Record that capability separately because its privilege and behavior contract is unpublished.
  3. Get `USN_REASON_RENAME_OLD_NAME`/`RENAME_NEW_NAME` pairs with `FileReferenceNumber` and `ParentFileReferenceNumber`.
  4. Map a parent reference to a path with `OpenFileById` and `GetFinalPathNameByHandleW`.

  References: Microsoft "Using the change journal identifier" (admin requirement notes) and `USN_RECORD_V2`.
  - **Pass:** every step works through the documented read API on every region volume without elevation. `CanAccelerate` reports this condition. An experimental read can show that a machine returned records while leaving the accelerator gate closed.
  - **Fail:** any step needs elevation, no journal is active (never create one), or the filesystem is FAT, exFAT or network. In that case Milestone 5 is not built, inventory stays the only detector, and the result is recorded in `OPEN-REQUIREMENTS.md`.
- **G3 — echo cost (optional).** After M3 has run for one week, read `EchoRuns` from the watch log.
  - **Over 20% of targeted runs:** derive the post-sync baseline from bisync's own path1 listing (`<StateDir>\bisync\<Get-FolderSessionName>.path1.lst`). First verify, in a real-rclone fixture, that rclone 1.75.2's listing has the size and modtime of every local file matching `IO.FileInfo` to the second.
  - **Otherwise:** keep D8.
- **G4 — reconcile walk (Milestone 6).** From Task 1 metrics, on the owner's machine:
  - **A targeted run's `ReconcileListMs` is > 30 s and > 50% of `RunMs`:** investigate Milestone 6. Ship a reduced walk only after proving move protection with an edit between inventory capture and reconciliation, excluded or unavailable regions, and an edit arriving during the run. A trusted baseline by itself gives historical coverage.
  - **Otherwise:** leave reconcile as a full local walk. The metrics still separate it from comparisons.

---

## File structure

| File | Responsibility |
|---|---|
| `scripts/lib/Targeted.ps1` (new) | Target resolution (`Resolve-TargetRegion`) and the durable queue (`Get-TargetQueue`, `Save-TargetQueue`, `Enter-QueueLock`, `Add-TargetWork`, `Complete-TargetWork`, `Update-TargetQueueOwners`, `Get-DueTargets`) |
| `scripts/lib/Inventory.ps1` (new) | Region inventory, digests, baselines and trust (`Get-RegionInventory`, `Compare-RegionInventory`, `Get-InventoryBaseline`, `Save-InventoryBaseline`, `Confirm-InventoryBaselines`, `Invoke-InventoryScan`, `Measure-RegionInventory`) |
| `scripts/Invoke-Watch.ps1` (new) | The watcher tick (D9) |
| `scripts/Test-ChangeJournal.ps1` (new, M4) | Read-only journal probe (G2) |
| `scripts/lib/_load.ps1` | Add `Targeted.ps1` and `Inventory.ps1` to the list after `Run.ps1` |
| `scripts/lib/Reconcile.ps1` | `Invoke-RunReconcile`: `Metrics`, `-ExpandSelected`/`Added`, and M6's `-ListOnly` |
| `scripts/lib/Run.ps1` | `Invoke-MirrorRun`: `Metrics`, `-ExpandMoves`, Scope `changes`. `Update-FolderFilterFile -Path` |
| `scripts/Invoke-Sync.ps1` | `-Targets`, queue completion, baseline confirmation, `FullPendingSince` on `locked` |
| `scripts/lib/RunStatus.ps1`, `scripts/lib/Gui.ps1` | Scope `changes`, the `ChangeDetection` status block |
| `scripts/lib/Setup.ps1`, `scripts/lib/InstallSteps.ps1` | `New-MirrorTaskSpec -Kind Watch`, and registration and enable/disable alongside Sync |
| `scripts/lib/GuiActions.ps1` | `sync.folder` (`Invoke-GuiActionSyncFolder`), dispatch, and Watch enable/disable wherever Sync is enabled or disabled |
| `gui/src-tauri/src/bridge.rs` | `sync.folder` is a write action |
| `gui/ui/sync-folder.js` (new, pure), `gui/ui/app.js`, `gui/ui/folders.js` | Menu items, the call and the scope text |
| `tests/Targeted.Tests.ps1`, `tests/Inventory.Tests.ps1`, `tests/Watch.Tests.ps1`, `tests/TargetedIntegration.Tests.ps1` (new); `tests/Run.Tests.ps1`, `tests/Reconcile.Tests.ps1`, `tests/Setup.Tests.ps1`, `tests/InstallSteps.Tests.ps1`, `tests/GuiAction.Tests.ps1`, `tests/RunStatus.Tests.ps1` (extend); `tests/js/sync-folder.test.mjs` (new) | Tests |
| `docs/README.md`, `docs/HANDOFF.md`, `docs/OPEN-REQUIREMENTS.md`, `docs/superpowers/notes/2026-12-03-targeted-sync-measurements.md` | User docs, handoff, gate results |

Verification commands, used in every task (run by Luna/Haiku):
- Engine, one area: `powershell -NoProfile -ExecutionPolicy Bypass -File tests/run.ps1 -Filter <Describe or It text>`
- Engine, full suite: `powershell -NoProfile -ExecutionPolicy Bypass -File tests/run.ps1` (exit 0)
- JS: `node --test tests/js/` (from the repo root)
- Rust: `cargo test --manifest-path gui/src-tauri/Cargo.toml`

---

## Milestone 0 — Measure first

### Task 1: Run and reconcile metrics

**Files:** Modify `scripts/lib/Reconcile.ps1` (`Invoke-RunReconcile`, ~990-1297) and `scripts/lib/Run.ps1` (`Invoke-MirrorRun` result, loop, finally). Test: `tests/Reconcile.Tests.ps1`, `tests/Run.Tests.ps1`.

**Interfaces:** Produces `$rec.Metrics` and `$result.Metrics` as in D12. Later tasks and the 100-region acceptance test read `Metrics.ReconcileListed`, `Metrics.Compared`, `Metrics.ComparedKeys`, `Metrics.Resynced` and `Metrics.Bytes`.

- [ ] **Step 1: Failing tests.**
  - In `Reconcile.Tests.ps1`, add `It 'reports listed regions, directories and listing time in Metrics'`. Use 3 regions with mocked `Get-RegionDirectories` returning 1, 2 and 3 dirs. Assert `Metrics.Listed -eq 3`, `Metrics.Dirs -eq 6` and `Metrics.ListMs -ge 0`. When `Find-RemoteDirectoryIds` is not called, assert `Metrics.IdSearchIds -eq 0`.
  - In `Run.Tests.ps1`, add `It 'separates reconcile cost from comparisons and bytes in Metrics'`. Use 4 seeded regions, `-OnlyFolders` one key, and an `Invoke-Rclone` mock returning `Bytes = 10` for bisync. Assert `Metrics.ReconcileListed -eq 4`, `Metrics.Compared -eq 1`, `Metrics.ComparedKeys -eq @(<key>)`, `Metrics.Resynced -eq 0`, `Metrics.Bytes -eq 10`, `Metrics.Scope -eq 'some'`. Also assert that `Write-MirrorLog` was called once with a message matching `^metrics: scope=some regions=4 listed=4 ` and containing no folder name.
- [ ] **Step 2:** Run `tests/run.ps1 -Filter Metrics`. Expected: FAIL.
- [ ] **Step 3:** Implement the metrics.
  - Time the step-1 listings and the ID search with `[Diagnostics.Stopwatch]`.
  - Count `Compared`, and `Resynced` (when `$resync`), at the point where the bisync `Invoke-Rclone` is called.
  - Write the metrics line in `finally`, before the state is saved. Wrap it in `try {} catch {}` so that metrics can never fail a run.
- [ ] **Step 4:** Run `tests/run.ps1 -Filter Metrics`, then the full suite. Expected: PASS, exit 0.
- [ ] **Step 5:** Commit with `git commit -m "feat: separate reconcile, comparison and byte metrics per run"`.

## Milestone 1 — Manual "Sync this folder"

### Task 2: Resolve a path to its owning region

**Files:** Create `scripts/lib/Targeted.ps1`. Modify `scripts/lib/_load.ps1`. Test: `tests/Targeted.Tests.ps1`.

**Interfaces:** Produces `Resolve-TargetRegion -Config <hashtable> -Path <string>`, which returns `@{ Region = <Get-SyncRegions item>; StateKey = <string>; Name; Private = <bool>; PartOf = <string|$null>; Refusal = $null }`. On a refusal it returns `@{ Refusal = @{ Code = 'not-found'|'refused'; Message } }` and never throws. Consumes `Get-TreeEntries`, `Get-TreeRegionRoot` and `Get-SyncRegions`.

- [ ] **Step 1: Failing tests.** Each test builds its fixture config with `Layout = 'tree'` and folders in `$TestDrive`, and mocks rclone crypt names the way `Tree.Tests.ps1` does.
  - `It 'a set-up region root resolves to itself'`
  - `It 'a same-kind nested entry resolves to the enclosing region with PartOf'`: Top (pair) > Kept (pair). Resolving `Top\Kept\sub` gives StateKey `Top` and PartOf `Kept`.
  - `It 'a not-set-up child resolves to its owner'`: `Top\plain\deep` gives `Top` with PartOf `deep`.
  - `It 'an encrypted entry inside a plain region is its own region'`: `Top\Lock\x` gives `private:Lock`, `Private = $true`.
  - `It 'a plain entry inside an encrypted region is its own region'`
  - `It 'a path inside a stopped nested entry is refused, naming the top-most stopped entry'`
  - `It 'a path inside a paused entry is refused with resume advice'`
  - `It 'a path outside every entry is not-found'`
  - `It 'case and a trailing backslash do not matter'`
- [ ] **Step 2:** Run `tests/run.ps1 -Filter Resolve-TargetRegion`. Expected: FAIL.
- [ ] **Step 3:** Implement D1. Match the StateKey of `Get-TreeRegionRoot`'s entry (via `Get-GuiTreeStateKey`'s rule: `private:` + Name) against `Get-SyncRegions` items with `-ieq`.
- [ ] **Step 4:** Run the same filter, then the full suite. Expected: PASS.
- [ ] **Step 5:** Commit with `git commit -m "feat: resolve a folder to the sync region that owns it"`.

### Task 3: Expand a targeted run to both ends of a move

**Files:** Modify `scripts/lib/Reconcile.ps1` (`Invoke-RunReconcile` step 4) and `scripts/lib/Run.ps1` (`-ExpandMoves`, `$folders`, order and activity after reconcile). Test: `tests/Reconcile.Tests.ps1`, `tests/Run.Tests.ps1`.

**Interfaces:** `Invoke-RunReconcile … [-ExpandSelected]` returns an extra `Added = [string[]]` of StateKeys. `Invoke-MirrorRun … [-ExpandMoves]` (meaningful only with `-OnlyFolders`) includes `Added` in its loop and in `Metrics.Selected`.

- [ ] **Step 1: Failing tests.**
  - In Reconcile: `It 'ExpandSelected adds the source region of a move into a selected region'`. Regions A and B, Selected `@('B')`, plan move `A\X -> B\X`. Assert `Added -eq @('A')` and that the move is made, not held.
  - In Reconcile: `It 'ExpandSelected adds the destination region of a move out of a selected region'`.
  - In Reconcile: `It 'ExpandSelected never adds a paused or unlisted partner; the move stays deferred'`. B is paused. Assert `Skips['A'].Kind -eq 'move-deferred'` and that `Added` is empty.
  - In Reconcile: `It 'without ExpandSelected the existing deferral is unchanged'`. This is a regression pin.
  - In Run: `It 'ExpandMoves syncs both regions of a move and marks both ResyncPending'`. Assert that bisync was called for A and B and that `Metrics.ComparedKeys` contains both.
  - In Run: `It 'a targeted run of a seeded region with unchanged filter and identity does not resync'`. Assert that the bisync args do not contain `--resync`.
- [ ] **Step 2:** Run `tests/run.ps1 -Filter ExpandSelected` and `-Filter ExpandMoves`. Expected: FAIL.
- [ ] **Step 3:** Implement D3.
  - Do the expansion before the hold-back `do … while` loop. Only a region in `-Regions`, not paused and not in `$skips`, may be added. Repeat until `Added` stops growing.
  - In `Invoke-MirrorRun`, after `Invoke-RunReconcile`, append each added region in `$regions` order. Register a token and an activity folder for it, then rewrite `runStatus.Order`.
- [ ] **Step 4:** Run the filters, then the full suite. Expected: PASS.
- [ ] **Step 5:** Commit with `git commit -m "feat: targeted runs include both ends of a folder move"`.

### Task 4: `Invoke-Sync -Targets`, the GUI action and the Home menu

**Files:** Modify `scripts/Invoke-Sync.ps1`, `scripts/lib/GuiActions.ps1` (new `Invoke-GuiActionSyncFolder` next to `Invoke-GuiActionSyncRepair`, plus a dispatch line near `:425`), `gui/src-tauri/src/bridge.rs` (`is_write_action` and `write_action_table`), and `gui/ui/app.js` (`openFolderMenu`, `openSubMenu`) and `gui/ui/folders.js` (`syncFolder`). Create `gui/ui/sync-folder.js`. Test: `tests/GuiAction.Tests.ps1`, `tests/js/sync-folder.test.mjs`, and the Rust table.

**Interfaces:**
- `Invoke-Sync.ps1 -Targets <string[]>`. These are StateKeys, validated with `Get-UnknownPairNames`. It is refused together with `-Resync`.
- GUI action `sync.folder { path }` returns `{ started: true, scope: { name, private, partOf } }`. In preview it returns `{ started: false, preview: [...] }`. Errors are `not-found`, `refused` (stopped, paused, Sync off, budget) and `locked`.
- `sync-folder.js` exports `scopeText(answer) -> string`:
  - with no `partOf`: `"Syncing <name>. It runs in the background."`
  - with `partOf`: `"Syncing <name>, which <partOf> is part of. It runs in the background."`
  - with `queued`: `"<name> is queued for sync."`

- [ ] **Step 1: Failing tests.**
  - `GuiAction.Tests.ps1`:
    - `It 'sync.folder starts Invoke-Sync -Targets with the region key, never -Resync'`. Mock `Start-GuiDetached`, assert that the argument line contains `-Targets "Top"` and does not contain `-Resync`.
    - `It 'sync.folder on a nested child answers the owning region and partOf'`
    - `It 'sync.folder refuses a paused folder, a stopped folder, Sync off and a used-up budget'`
    - `It 'sync.folder refuses with locked while the sync lock is held'`
    - `It 'sync.folder preview names the region and the command'`
  - `Invoke-Sync`, in `Run.Tests.ps1` or a new Describe that dot-sources the script with `Invoke-MirrorRun` mocked: `It 'Targets passes OnlyFolders and ExpandMoves, no Scope, and an empty ForceResync'`, and `It 'Targets together with Resync exits 1'`.
  - `tests/js/sync-folder.test.mjs`: the three `scopeText` strings above, exactly.
  - Rust `write_action_table`: add `"sync.folder"`.
- [ ] **Step 2:** Run `tests/run.ps1 -Filter sync.folder`, `node --test tests/js/` and `cargo test --manifest-path gui/src-tauri/Cargo.toml`. Expected: FAIL.
- [ ] **Step 3:** Implement the engine and bridge parts.
  - `Invoke-GuiActionSyncFolder`: `Get-GuiPathArg` → `Resolve-TargetRegion` → task enabled (as in `Invoke-GuiActionSyncStart`) → `Assert-GuiNotBudgetPaused -Then 'sync this folder'` → `Assert-GuiLockFree` → `Start-GuiDetached 'conhost.exe' (Get-HeadlessPowerShellArgument … + ' -Targets ' + ConvertTo-ProcessArgument $key)`.
  - Any IO exception raised while resolving is caught and rethrown as a fixed message. This is the 4c logging hazard: messages must not carry paths.
- [ ] **Step 4:** Implement the UI.
  - Menu item **Sync this folder** in `openFolderMenu` for non-stopped rows. On a paused row it is disabled with the tip "Paused. Resume it first.". It is also disabled while `running`.
  - The same item in `openSubMenu` for a not-set-up child, unless the child is `missing`.
  - `syncFolder(pathOrRow)` in `folders.js` calls `sync.folder`, says `scopeText(answer)` in `homeMsg`, and sets `fastUntil` the way `repairFolder` does.
- [ ] **Step 5:** Run all three verification commands. Expected: PASS.
- [ ] **Step 6:** Commit with `git commit -m "feat: Sync this folder on Home runs a two-way sync of the owning region"`.

### Task 4b: Milestone 1 integration with real rclone

**Files:** Create `tests/TargetedIntegration.Tests.ps1`, modelled on `StopStartIntegration.Tests.ps1`: a throwaway `RCLONE_CONFIG`, a `pikpak` alias of `<root>\cloud`, a `private` crypt, and `-Skip` when rclone is missing.

Fixture tree: `Alpha` (pair), `Beta` (pair) > `Kept` (pair), `Safe` (encrypted), `Lazy` (pair, paused), `Off` (pair, stopped). Run 1 is a full `Invoke-MirrorRun` that seeds everything.

- [ ] **Step 1: Write the tests.**
  - `It 'a PikPak-only change in the selected region reaches the PC at once'`. Change a file's size in `cloud\…\Alpha`, run `Invoke-MirrorRun -OnlyFolders Alpha -ExpandMoves`, and assert that the PC file has the new content and that `Metrics.Compared -eq 1`.
  - `It 'an unrelated PikPak-only change waits for the next full run'`. Change a cloud file under Beta in the same run as above and assert that the PC is unchanged. Then run a full run and assert that it has arrived.
  - `It 'a request for a nested child syncs its enclosing region'`. `Resolve-TargetRegion` on `Beta\Kept\sub` gives `Beta`. Run it and assert that Kept's PC edit is uploaded.
  - `It 'a PC move between regions is made server side for both ends'`. Move `Alpha\Movie` to `Beta\Movie` on the PC and run `-OnlyFolders Beta -ExpandMoves`. Assert: the cloud `Alpha\Movie` is gone, the cloud `Beta\Movie` has the file, `Metrics.ComparedKeys` contains Alpha and Beta, and the bisync logs show no upload of the moved file.
  - `It 'an encrypted region syncs through its crypt remote'`. Request `private:Safe` and assert that the edit arrives decrypted.
  - `It 'paused and stopped regions are never touched'`. Change files on both sides of Lazy and Off and run every targeted request. Assert that both sides are unchanged.
  - `It 'a manual targeted run never resyncs a seeded region'`. Read the bisync log for `--resync` / "Resync" and assert it is absent.
- [ ] **Step 2:** Run `tests/run.ps1 -Filter TargetedIntegration`. Expected: PASS. Fix the engine only if a test exposes a real defect, and report any such fix.
- [ ] **Step 3:** Commit with `git commit -m "test: targeted sync end to end with real rclone"`.

## Milestone 2 — Durable queue

### Task 5: Queue module and run completion

**Files:** Modify `scripts/lib/Targeted.ps1` and `scripts/Invoke-Sync.ps1`. Test: `tests/Targeted.Tests.ps1`.

**Interfaces:**
- `Enter-QueueLock -StateDir` returns a FileStream or `$null` after 5 s.
- `Get-TargetQueue -StateDir` returns a queue hashtable as in D4. When the file is corrupt, it copies the file to `queue.bad-<yyyyMMddHHmmss>.json` and returns a fresh queue with `FullPendingSince = now` and `Detector.LastError = 'queue-corrupt'`.
- `Save-TargetQueue -StateDir -Queue` writes atomically.
- `Add-TargetWork -Queue -StateKey -Source -Now [-Manual]`
- `Complete-TargetWork -Queue -Ran <string[]> -RunStarted <datetime> [-Full]`
- `Update-TargetQueueOwners -Queue -Config` remaps an item to its current `Get-TreeRegionRoot` StateKey. It drops items whose entry is gone or stopped and keeps paused ones.
- `Get-DueTargets -Queue -Now` returns StateKeys whose `NextTry <= Now`.
- `Register-TargetAttempt -Queue -Keys -Now -FullIntervalMinutes`
- Every mutation runs read-modify-write under `Enter-QueueLock`. `Invoke-QueueUpdate -StateDir -Action <scriptblock>` wraps that pattern.

- [ ] **Step 1: Failing tests.**
  - `It 'Complete-TargetWork removes items in Ran added before the run started'`
  - `It 'Complete-TargetWork keeps an item added after the run started'` (Review Focus 1)
  - `It 'a budget-cut or failed region keeps its item'`. The key is not in Ran.
  - `It 'a full run clears FullPendingSince set before it started, but not one set after'`
  - `It 'Update-TargetQueueOwners remaps and drops'` (Review Focus 2). Cover: a nested entry newly enclosed by a same-kind root is remapped, a stopped entry is dropped, a removed entry is dropped, and a paused entry is kept.
  - `It 'a corrupt queue requests a full run'` (Review Focus 3).
  - `It 'Add-TargetWork merges sources and a manual add resets backoff'`
  - `It 'Register-TargetAttempt backs off 5, 10, 20 minutes, capped at the full interval'`
  - `It 'a second writer waits for the queue lock and both adds survive'`. Hold the lock in a runspace for 300 ms.
  - Invoke-Sync: `It 'Targets adds a manual item before the run and completes it after'`. Invoke-Sync: `It 'a full run that returns locked sets FullPendingSince'`.
- [ ] **Step 2:** Run `tests/run.ps1 -Filter TargetQueue`. Expected: FAIL.
- [ ] **Step 3:** Implement D4 and D5.
  - `Invoke-Sync.ps1` does the following:
    1. Before the run, add `-Targets` as `manual`.
    2. After the run, call `Update-TargetQueueOwners` and then `Complete-TargetWork -Ran $result.Ran -RunStarted $now` (`-Full` when there is no `-Targets`/`-Resync`).
    3. On `Skipped -contains 'locked'` for a full run, set `FullPendingSince`.
  - Queue failures are logged by exception type only and never change the exit code.
   - Before starting the process, save the manual request. If the lock is busy and the Watch task is enabled, return `{ started = $false; queued = $true }` (D10). Update the menu when the Watch task is available so it can submit a request during a run. Add `It 'sync.folder queues instead of refusing when busy and Watch is on'` to `GuiAction.Tests.ps1`.
- [ ] **Step 4:** Run the filter, then the full suite. Expected: PASS.
- [ ] **Step 5:** Commit with `git commit -m "feat: durable targeted-sync queue with run completion"`.

## Milestone 3 — Background PC-change detection (inventory)

### Task 6: Filter file at a separate path

**Files:** Modify `scripts/lib/Run.ps1` (`Update-FolderFilterFile`). Test: `tests/Run.Tests.ps1`.

- [ ] **Step 1:** Add the failing test `It 'Update-FolderFilterFile -Path writes the same rules and hash elsewhere and leaves the run file alone'`.
- [ ] **Step 2:** Run it. Expected: FAIL.
- [ ] **Step 3:** Add an optional `[string]$Path` parameter. When it is given, write there instead of `Get-FolderFilterPath`.
- [ ] **Step 4:** Run the test. Expected: PASS.
- [ ] **Step 5:** Commit with `git commit -m "refactor: filter file can be written to another path"`.

### Task 7: Region inventory, baselines and trust

**Files:** Create `scripts/lib/Inventory.ps1`. Modify `scripts/lib/Runtime.ps1` for a time-bounded listing, `_load.ps1`, and `scripts/Invoke-Sync.ps1` (Step 5). Test `tests/Inventory.Tests.ps1` and `tests/Runtime.Tests.ps1`.

**Interfaces:**
- `Get-RegionInventory -Config -Region -FilterPath -TimeoutSeconds` returns `@{ Complete; Reason; Dirs = @{ rel -> digest }; Files; Ms }`. Use a time-bounded variant of `Invoke-RcloneOutput` with the D6 arguments. The process is stopped at the timeout and the result is `Complete = $false`, `Reason = 'too-large'`. A non-zero exit gives `Reason = 'list-failed'`. Preserve the behavior of current `Invoke-RcloneOutput` callers.
- `Compare-RegionInventory -Old -New` returns `@{ Changed = <bool>; Dirs = <int> }`.
- `Get-InventoryBaseline -StateDir -StateKey` returns the baseline or `$null`. A corrupt file is set aside and the function returns `@{ Corrupt = $true }`.
- `Save-InventoryBaseline -StateDir -Baseline` writes atomically.
- `Get-InventorySignature -Region -FilterHash`
- `Confirm-InventoryBaselines -StateDir -Ran -BaselineGenerations` sets `Trusted` for each successfully synced region whose current generation and signature match the snapshot taken before the run. Serialize promotion and replacement using the same state lock.
- `Invoke-InventoryScan -Config -Queue -Now -BudgetSeconds 60 -MinAgeMinutes 15 -RegionCapSeconds 300` returns `@{ Scanned; Files; Ms; Changed = [string[]]; Untrusted = @{ key -> reason }; Echo }`. Each scanned region carries `LastScan`, stored in the baseline file. The scan enqueues `pc-change` (changed and trusted) and `recheck` (new, untrusted, or signature changed) in the queue it is given.
- `Measure-RegionInventory -Config` (G1) returns per-region `@{ Name (plain only, else 'encrypted folder'); Files; Ms; Complete }` and writes nothing.

- [ ] **Step 1: Failing tests.** Real rclone where the test needs local `lsf`; skip when rclone is missing.
  - `It 'digests are stable across runs and ignore listing order'`
  - `It 'handles CSV delimiters and preserves subsecond local modification times'`
  - `It 'an edit that changes size or mtime marks only its region changed'`
  - `It 'a same-size same-mtime edit is not detected (documented limit)'`. This pins the limit.
  - `It 'a junction or symlink inside a region is not followed'`
  - `It 'excluded nested regions and the other kind's marker folders are not part of the digest'`
  - `It 'a move between regions changes both'`
  - `It '100 regions with edits in 3 queue exactly those 3'`. The regions are created in `$TestDrive` with trusted baselines. Assert that `Changed.Count -eq 3` and that the queue keys equal the 3.
  - `It 'a new or re-signed region gets an untrusted baseline and a recheck item'`
  - `It 'Confirm-InventoryBaselines trusts a baseline captured before a successful run, not one captured after'`
  - `It 'a concurrent baseline replacement for the same key remains untrusted'`
  - `It 'an incomplete scan commits nothing and marks the region untrusted'` (Review Focus 5). Mock a timeout and exit 1.
  - `It 'a corrupt baseline makes the region untrusted and queues a recheck'` (Review Focus 3)
  - `It 'queue is saved before the new baseline; a failed baseline save keeps the old one'`
  - `It 'the scan stops at its budget and resumes with the oldest-scanned region next tick'`
  - `It 'inventory files are named by hash and log lines never name an encrypted region'`
- [ ] **Step 2:** Run `tests/run.ps1 -Filter Inventory`. Expected: FAIL.
- [ ] **Step 3:** Implement D6 and D7. Test that the timed listing stops its process, reports a timeout, and discards partial output. Write `Untrusted` reasons into `Queue.Detector`.
- [ ] **Step 4:** Run the filter, then the full suite. Expected: PASS.
- [ ] **Step 5:** In `Invoke-Sync.ps1` and `Invoke-WatchTick`, snapshot eligible baseline generations before invoking the engine. After `Complete-TargetWork`, call `Confirm-InventoryBaselines -Ran $result.Ran -BaselineGenerations $baselineGenerations`. Add the test `It 'a successful run confirms baselines of the regions it ran'`.
- [ ] **Step 6:** Commit with `git commit -m "feat: read-only PC inventory detects changed regions"`.

### Task 8: The watch task

**Files:** Modify `scripts/lib/Setup.ps1` (`New-MirrorTaskSpec -Kind Watch`), `scripts/lib/InstallSteps.ps1` (`Register-MirrorTasks` registers Sync, then Watch; Watch enabled iff Sync enabled), and `scripts/lib/GuiActions.ps1` (each place that enables or disables `PikPakMirror-Sync`, found with `grep -n "Set-GuiTaskEnabled\|PikPakMirror-Sync"`, does the same to `PikPakMirror-Watch`). Test: `tests/Setup.Tests.ps1`, `tests/InstallSteps.Tests.ps1`, `tests/GuiAction.Tests.ps1`.

**Interfaces:** `New-MirrorTaskSpec -Kind Watch` returns TaskName `PikPakMirror-Watch`, Argument `Get-HeadlessPowerShellArgument -ScriptPath <root>\scripts\Invoke-Watch.ps1 -ConfigPath …`, Triggers `Every` 5 minutes plus `AtLogOn` with Delay `PT5M` if `SyncAtLogon` is enabled, and Settings as for Sync. The ValidateSet becomes `'Sync','Watch'`.

- [ ] **Step 1: Failing tests.**
  - `It 'Watch spec runs Invoke-Watch every 5 minutes and at logon + 5 min'`
  - `It 'Watch omits the logon trigger when SyncAtLogon is disabled and does not cap sync execution'`
  - `It 'Register-MirrorTasks registers Watch with the same principal and enabled state as Sync'`. Mock `Register-ScheduledTask` and assert `RunLevel Limited` and `LogonType Interactive`.
  - `It 'turning syncing off in Settings disables both tasks'`
  - `It 'the start-up cleanup registers Watch on an install that lacks it'`
- [ ] **Step 2:** Run `tests/run.ps1 -Filter Watch`. Expected: FAIL.
- [ ] **Step 3:** Implement the task spec, the registration and the paired enable/disable.
- [ ] **Step 4:** Run the filter, then the full suite. Expected: PASS.
- [ ] **Step 5:** Commit with `git commit -m "feat: register the change-watch task alongside the sync task"`.

### Task 9: `Invoke-Watch.ps1` tick

**Files:** Create `scripts/Invoke-Watch.ps1`. Modify `scripts/lib/Run.ps1` (Scope `changes`), `scripts/lib/RunStatus.ps1:70` and `scripts/lib/Gui.ps1:53,475`. Test: `tests/Watch.Tests.ps1` and `tests/RunStatus.Tests.ps1`.

**Interfaces:** `Invoke-Watch.ps1 -ConfigPath` performs the D9 tick. Its exit code is 0 unless the config cannot be loaded. `Invoke-WatchTick -Config -Now` holds the logic so that tests can call it without the script.

- [ ] **Step 1: Failing tests** (`Invoke-MirrorRun` and `Invoke-InventoryScan` are mocked).
  - `It 'does nothing when the Sync task is disabled, the layout is not tree, or the budget is paused'`
  - `It 'scans, then runs only due items with OnlyFolders, ExpandMoves and Scope changes'`
  - `It 'a locked full run sets FullPendingSince and the watcher runs it'` (Review Focus 4). The tick calls `Invoke-MirrorRun` without `-OnlyFolders`.
  - `It 'when the sync lock is held the queue is left as is'`
  - `It 'a failed targeted attempt backs off and never forces a resync'`
  - `It 'Home labels a changes run as Changed folders and treats it as partial'`
  - `It 'a crash inside the tick is logged by type and leaves the queue intact'`
- [ ] **Step 2:** Run `tests/run.ps1 -Filter Invoke-WatchTick`. Expected: FAIL.
- [ ] **Step 3:** Implement the tick in this order:
  1. Load the config.
  2. Check that the task is enabled (`Get-ScheduledTask PikPakMirror-Sync`), the layout is `tree`, and the budget is not paused.
  3. Give a pending full check priority. For the inventory path, read the queue, release its lock during rclone calls, then merge and save changes under the queue lock.
  4. Run `Invoke-MirrorRun`.
  5. Complete the queue, confirm baselines, and register the attempt.
  6. Log the watch metrics line.
  7. Count `Echo` as regions changed within 10 min after they were in `Ran`.
- [ ] **Step 4:** Run the filter, then the full suite. Expected: PASS.
- [ ] **Step 5:** Commit with `git commit -m "feat: background watcher runs targeted syncs for changed PC folders"`.

### Task 10: Status, Home line and docs

**Files:** Modify `scripts/lib/GuiActions.ps1` (`Invoke-GuiActionStatus`, ~524) and `scripts/lib/Gui.ps1` (a `ChangeDetection` block), `gui/ui/app.js` (one line on Home when needed), `gui/ui/sync-folder.js` (`detectionText`), `docs/README.md`, `docs/HANDOFF.md` and `docs/OPEN-REQUIREMENTS.md`. Test: `tests/Gui.Tests.ps1` and `tests/js/sync-folder.test.mjs`.

**Interfaces:** Status gains `ChangeDetection = @{ Mode; Pending = <int>; Untrusted = @( @{ Name; Private; Reason } ); LastScan; LastError }`. `detectionText(cd)` returns `null` when `Mode` is inventory or journal and both `Untrusted` and `LastError` are empty. Otherwise it returns one sentence:
- `"Changes on this PC in <n> folder(s) are found at the next full sync (<reason text>)."`
- `"Watching this PC for changes is off: <reason>. Changes are found at the next full sync."`

- [ ] **Step 1: Failing tests.** Cover the JS strings for too-large, list-failed and queue-corrupt. Also cover `It 'status reports pending count and untrusted regions without paths for encrypted ones'`.
- [ ] **Step 2:** Run `node --test tests/js/` and `tests/run.ps1 -Filter ChangeDetection`. Expected: FAIL.
- [ ] **Step 3:** Implement the status block, the Home line and `detectionText`.
- [ ] **Step 4:** Update the docs.
  - README: add a **Sync this folder** section. State the target detection cadence for healthy, eligible regions and explain that PikPak-only changes wait for a full sync or Sync this folder. A PC edit preserving both size and modification time can escape both inventory comparison and full sync. Keep the existing same-size PikPak lines unchanged.
  - HANDOFF: add the queue and inventory files and the Watch task. Keep line 194 unchanged.
  - OPEN-REQUIREMENTS: add the [owner] checks below.
- [ ] **Step 5:** Run all verification commands. Expected: PASS.
- [ ] **Step 6:** Commit with `git commit -m "feat: show change-detection coverage on Home; document targeted sync"`.

### Task 11 [owner]: G1 measurement

- [ ] **Step 1:** Run this as the owner, non-elevated, against the live config. It is a local read-only walk with no PikPak calls:
  ```
  powershell -NoProfile -ExecutionPolicy Bypass -Command ". .\scripts\lib\_load.ps1; Measure-RegionInventory -Config (Get-MirrorConfig -Path <live config>) | Format-Table"
  ```
- [ ] **Step 2:** Record the results and the G1 verdict in `docs/superpowers/notes/2026-12-03-targeted-sync-measurements.md`.
- [ ] **Step 3:** Commit with `git commit -m "docs: inventory cost measurement"`.

## Milestone 4 — Journal feasibility gate (G2)

### Task 12: Read-only journal probe

**Files:** Create `scripts/Test-ChangeJournal.ps1`. It uses `Add-Type` C# for `CreateFileW`, `DeviceIoControl`, `OpenFileById` and `GetFinalPathNameByHandleW`. Test: `tests/Watch.Tests.ps1`, Describe `Test-ChangeJournal`, with the native layer behind `Invoke-JournalNative`, which is mocked.

**Interfaces:** `Test-ChangeJournal.ps1 -Path <folder> [-FixtureRoot <folder>] [-ConfigPath <config>] [-OutFile <json>]` writes `{ Volume, FileSystem, Elevated, Integrity, Query = {Ok, Error, JournalId, FirstUsn, NextUsn}, Read = {Ok, Error, Records, Api}, Rename = {Ok}, MapParent = {Ok, Error} }`. Query and read are read-only. The rename check runs only in an explicitly supplied writable fixture directory on the same volume, outside all roots in the selected profile. Without a fixture it reports rename coverage as unverified.

- [ ] **Step 1: Failing tests.**
  - `It 'reports Query failure with the Win32 error and stops'`
  - `It 'never issues create or delete journal control codes'`. Assert the set of IOCTL codes passed to the mock.
  - `It 'a FAT/exFAT or network path reports unsupported without native calls'`
  - `It 'a writable same-volume fixture produces a matched old and new rename record'`. Mock the native calls and test that an absent or wrong-volume fixture causes no writes.
- [ ] **Step 2:** Run `tests/run.ps1 -Filter Test-ChangeJournal`. Expected: FAIL.
- [ ] **Step 3:** Implement the probe. The optional rename test creates, renames, and removes only its own uniquely named temporary folder under `-FixtureRoot`.
- [ ] **Step 4:** Run the filter. Expected: PASS.
- [ ] **Step 5:** Commit with `git commit -m "feat: read-only NTFS change journal probe"`.
- [ ] **Step 6 [owner]:** Run the probe under the same non-elevated user context as the Watch task. Confirm that `whoami /groups | findstr /i "Mandatory"` shows Medium. Run `powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Test-ChangeJournal.ps1 -Path <region volume path> -FixtureRoot <same-volume scratch outside sync roots> -ConfigPath <active profile> -OutFile <scratch>\journal-<X>.json`. Record which capabilities were verified on each volume.

## Milestone 5 — Journal accelerator (only if G2 passes on every region volume)

### Task 13: Journal-triggered scans

The journal never replaces the inventory. It only decides **which** regions to scan **now**, and the inventory still decides whether a region changed and owns the baselines.

**Files:** Create `scripts/lib/Journal.ps1`. Modify `Invoke-Watch.ps1` and `Inventory.ps1` (`-OnlyKeys`). Test: `tests/Journal.Tests.ps1`, with the native layer mocked.

**Interfaces:**
- `Read-JournalChanges -Volume -State @{ JournalId; NextUsn }` returns `@{ Continuous; NewState; Paths = [string[]] }`. `Paths` is the parent directory of each record, mapped once per parent reference with a cache per tick. Both sides of a rename are included: the old parent from `RENAME_OLD_NAME` and the new parent from `RENAME_NEW_NAME`.
- The journal state is stored in `<StateDir>\changes\journal.json` per volume serial.

Rules:
- A changed JournalId, `NextUsn < FirstUsn`, `ERROR_JOURNAL_NOT_ACTIVE`, `ERROR_JOURNAL_DELETE_IN_PROGRESS`, or a failed read each give `Continuous = $false`. Every region on that volume is then scanned by the inventory in the normal rotation, and the journal state is reset to the current Next USN.
- An unmappable parent makes every region on that volume due for scan.
- Persist the affected regions or volume-wide scan requests before advancing the journal cursor. A crash between those writes can replay work, and the existing queue deduplicates it.
- The journal never sets `Mode = off` while the inventory works.

- [ ] **Step 1: Failing tests.**
  - `It 'rename old and new parents queue scans of both regions'`
  - `It 'a journal reset or purge falls back to scanning every region on the volume'`
  - `It 'an unmappable parent scans every region on its volume'`
  - `It 'a failed write of due scans leaves the journal cursor unchanged'`
  - `It 'a region scanned because of the journal still needs an inventory diff to be queued'`
- [ ] **Step 2:** Run `tests/run.ps1 -Filter Journal`. Expected: FAIL.
- [ ] **Step 3:** Implement `Journal.ps1` and the watcher hook.
- [ ] **Step 4:** Run the filter, then the full suite. Expected: PASS.
- [ ] **Step 5:** Commit with `git commit -m "feat: change journal narrows which regions the watcher scans"`.

## Milestone 6 — Reduced reconcile walk (only if G4 passes)

### Task 14: List only changed regions in watcher runs

A previously unchanged region can receive a move after its inventory scan. Keep the full local directory walk unless G4 establishes a safe way to detect or defer those moves, including a move into an unlisted region that would otherwise look like a deletion at its source.

**Files:** Modify `scripts/lib/Reconcile.ps1` (`Invoke-RunReconcile -ListOnly <StateKey[]>`) and `scripts/lib/Run.ps1` (`-ListOnly` passthrough). `Invoke-WatchTick` passes `-ListOnly` only when `Detector.Untrusted` is empty and `Mode` is not off. Manual runs and full runs always list every region. Test: `tests/Reconcile.Tests.ps1` and `tests/Watch.Tests.ps1`.

- [ ] **Step 1: Failing tests.**
  - `It 'ListOnly lists only those regions and Metrics.Listed shows it'`
  - `It 'a move whose other end is outside ListOnly is deferred, never deleted and re-uploaded'`. This is the safety net in case the detector missed it.
  - `It 'the watcher uses ListOnly only when every region is trusted'`
  - `It 'manual and full runs never pass ListOnly'`
- [ ] **Step 2:** Run `tests/run.ps1 -Filter ListOnly`. Expected: FAIL.
- [ ] **Step 3:** Implement `-ListOnly` and the watcher condition.
- [ ] **Step 4:** Run the filter, then the full suite. Expected: PASS.
- [ ] **Step 5:** Commit with `git commit -m "perf: watcher runs reconcile only the changed regions"`.

---

## Acceptance matrix (spec → proof)

| Spec criterion | Proof |
|---|---|
| 100 regions, PC edits in 3, only those 3 (plus move partners) compared; reconcile measured separately | Task 7 `100 regions with edits in 3 queue exactly those 3`, plus Task 9 `scans, then runs only due items…`, which asserts that `OnlyFolders` has the 3 keys. Task 1 `Metrics`: `Compared = 3` and `ReconcileListed = 100` (or the `-ListOnly` count after M6) |
| Manual request for a PikPak-only change checks the region at once; an unrelated one waits for the full check | Task 4b, first two tests |
| Nested child resolves to the owning region; standard and encrypted keep their boundaries | Task 2 (all), Task 4b nested and encrypted tests |
| Rename and move cover old and new locations | Task 3, Task 4b move test, Task 7 `a move between regions changes both`, Task 13 rename test |
| Restart, interruption, journal discontinuity and transfer limit preserve work or force a conservative recheck | Task 5 (completion, budget-cut, corrupt queue, lock), Task 7 (incomplete scan, corrupt baseline), Task 9 (locked full run, crash), Task 13 (reset/purge) |
| Paused and stopped respected | Task 2 refusals, Task 4 GUI refusals, Task 4b untouched test, Task 5 queue drop/keep |
| Remote-only manual and scheduled detection | Task 4b; scheduled full cadence unchanged (Task 8 does not touch the Sync spec; Task 9 FullPendingSince) |
| No forced resync for a manual request | Task 3 and Task 4 tests, Task 4b log check |
| Detection without elevation or the GUI; not silently disabled | Task 8 principal test, Task 10 status line, G2 gate |
| Local fixtures only; live checks separate | All tests use `$TestDrive`. Tasks 11 and 12 Step 6 are [owner] |

## Owner checks (separate, need authorization)

1. G1 measurement (Task 11): read-only, local.
2. G2 probe (Task 12 Step 6): read-only journal operations with an optional rename in a designated same-volume scratch folder.
3. Live PikPak: one Sync this folder on a small test folder of ≤ 1 MB files, with a PikPak-side edit that changes the file size. Then one PC edit picked up by the watcher within 20 min. Confirm that the log line shows `compared=1`.
4. G3 and G4 decisions after a week of watch logs.

## Remaining feasibility limits (stated, not solved)

- **Unchanged size and mtime.** A PC edit that keeps both the size and the modified time, which some copy tools do, is invisible to the inventory and to bisync's own `size,modtime` compare. A PikPak edit that keeps the same size stays the existing documented caveat.
- **Links.** Changes behind a junction or symlink are not seen, because neither rclone nor the inventory follows them. This is consistent with what the sync covers.
- **Detection latency.** A 5-minute tick and a 15-minute eligibility interval are targets. Scan backlog, pause, and budget can extend the time before a region is checked.
- **Large regions.** A region whose metadata walk exceeds 300 s is not watched. It is shown on Home and covered by full checks.
- **Reconcile walk.** It stays a full local walk for manual and full runs. M6 reduces it only for watcher runs when every region is trusted.
- **Journal access.** Access under a Limited token is unverified until G2. If it fails, the journal is not used, and nothing requires elevation or creates a journal.
