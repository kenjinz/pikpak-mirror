# Mirror tree, Part 4d (changing a folder's kind on the tree): decisions and carry-over

Part 4d was built on branch `part4` (worktree `.worktrees/part4`), commits 8a89f1e (plan) .. 49d13cd plus the docs
commit. 1594 Pester tests and 33 Node tests at the end of Task 7. Not merged, not pushed. Each task had its own review.
Nobody has changed a folder's kind on the tree against the live account: the integration test runs real rclone on
local folders only, and the owner's live checks (V30-V35 in `docs/OPEN-REQUIREMENTS.md`) are open.

## What was built

- **Task 1, engine plan.** `Get-FolderConversionPlan -Config -Path -To` (`scripts/lib/Convert.ps1`) works on the tree:
  a set-up folder or a subfolder that is not set up (it gets a virtual entry of its inherited kind). It returns the
  folder, its Id, the new config, the old and new region keys, the regions to sync before and after, the set-up folders
  inside to move (`Moves`), the old copy's place and a note. `Resolve-ConversionPlaces` gives the old and new raw places
  (encrypted names from one `cryptdecode` call). `Assert-ConversionPurgeTarget` is gone.
- **Task 2, pending old copies and the guarded purge.** `State.PendingOldCopies` (`Add-PendingOldCopy`,
  `Remove-PendingOldCopy`); `Test-RegionCopyComplete` (`rclone size --json` of the PC folder and of the PikPak place,
  both with the region's filter file, `--ignore-case` and the region's `--exclude-if-present` flags);
  `Invoke-PendingOldCopyDeletes` (run step 5b of `Invoke-MirrorRun`, also in a partial run) with the purge guards;
  `Find-ConfiguredInsideRawPlace` and `Get-ConfiguredRawPlaces` shared with 4a's delete; `New-PurgeArgs` / `New-PruneArgs`
  split with `Split-RemoteSpec` and refuse an override remote; `Send-MirrorToast -LogMessage`; `Get-PlaceSize -Extra`.
- **Task 3, the job in its new order.** `Invoke-MirrorFolderConversion`: plan, free space (upload plus 128 MB), last sync
  of the touched regions, lock, move the set-up folders inside (`Move-ConversionInsideFolders`, undone on any failure),
  save the config, write the new kind's marker and ID file, state (old session forgotten with `Get-FolderSessionName`,
  `ResyncPending` on the touched regions, the pending old copy), unlock, folder-list backup, first sync. Id-only log
  lines (`Change of kind: folder Id <id> ...`); `Invoke-ReconcileMoves -LogAsId`.
- **Task 4, integration test** (`tests/ConvertIntegration.Tests.ps1`, real rclone on local folders, throwaway rclone
  config): both directions, the set-up folders moved with their bytes and times kept, the measure tells complete from
  incomplete, the next run uploads nothing, the readable backup holds no encrypted name, a budget-cut change deletes the old
  copy a day later, a stopped and a never-synced inner folder.
- **Task 5, the app side.** `folders.convertReview` answers size (without the moved folders), free space, days, the moved
  folders, `spaceOk` and `canDeleteOldCopy`; `folders.convert` previews and starts the job; `gui/ui/convert.js` builds the
  box (OK off when space is short); status rows carry `OldCopyPending` and Home shows the pending line; subfolder rows
  offer Make encrypted / Remove encryption (`subKindChange`, `encryptRoute` in `tree.js`); Add an encrypted folder inside
  a synced folder goes through the change.
- **Task 6, engine leftovers.** `Get-FolderLogName` (no encrypted names in run logs); names with outer spaces in the
  encrypted-name batch; a parked `.pikpak-move-` place that is gone from PikPak is dropped (one `lsf` per parked tree),
  otherwise the region waits with a hint to RECOVERY.md; `Get-IdIndex` logs only the exception type; reconcile and run
  log lines name an encrypted folder by its Id.
- **Task 7, app leftovers.** Id-only ID-file log lines; **Repair** of a nested folder runs its region root; **Give a new
  ID** on the tree (a pair keeps its place, the new Id makes the next sync a merge; an encrypted folder only gets a new
  label); `private.restore` keeps a hidden pair with the same name under a new name.
- **Task 8, docs.** README, RECOVERY, OPEN-REQUIREMENTS, HANDOFF and this note.

## Decisions (D1-D14)

- D1. Tree layout only: on a config without `Layout = 'tree'` a change is refused; the `PC-Private` branch of the purge
  guard is gone.
- D2. Order: plan, free space, last sync of the touched regions, lock, move the set-up folders inside, save config,
  markers and ID file, state, unlock, first sync; the old copy is deleted by that run or a later one once verified,
  never before.
- D3. The old copy is the folder's raw place under the old config, purged as `<Remote>:<MirrorRoot>/<raw>` through the
  plain remote (as 4a's delete does), never through the crypt override.
- D4. Verified means a run that synced the region ended with exit 0 and `rclone size --json` of the region's PC folder and
  PikPak place give equal count and bytes, with the region's filters and exclude flags.
- D5. Pending old copies live in state (`PendingOldCopies`), so a budget-cut upload deletes the old copy days later; the
  guards run again before every purge.
- D6. Purge guards (all must hold): valid raw place of at least 2 segments; not (and holds no) place of any configured
  folder, stopped ones included; no marker of a configured folder below it; its own top marker carries the converted
  folder's Id; a folder with that Id is still configured and not stopped.
- D7. Free space: PikPak's free space must be at least the bytes uploaded plus 128 MB (`ConversionSpaceMarginBytes`);
  `rclone about` failing refuses too; the box shows the same numbers and the days at `DailyBudgetGB`.
- D8. Set-up folders inside (stopped, paused and never-synced ones too) are moved server side, top-most only; a failed or
  deferred move moves the ones made back and changes nothing; a source missing in PikPak is fine.
- D9. A folder never stops being set up by a change: removing encryption inside a synced folder keeps its entry nested
  in that folder (same Id, kind set on it).
- D10. Subfolders that are not set up can be changed; Add an encrypted folder inside a synced folder goes through the
  change; the new entry takes the Id in the folder's ID file.
- D11. "Reconcile all regions" means the touched regions: the last and first sync run `-OnlyFolders` over the region
  that synced the folder before, the one after, the region around it and every region of a set-up folder inside it.
- D12. Logs name the folder by its config Id only (`folder Id <id>`), never a PC path, Name or raw place; toasts name the
  folder for the owner and `Send-MirrorToast -LogMessage` gives the Id-only log copy.
- D13. Markers right after the switch: the job writes the new kind's top marker (deleting the other) and the `.pikpak-id`
  before the first sync; a failed write means the old copy is not deleted and the message names the file.
- D14. The job publishes the folder-list backup after the switch, so the readable backup never names a folder that is
  now encrypted.

## Rulings made during the build (what each costs if wrong)

- Ruling P0 (planner): D1 refuse on old layout; D5 old copy deleted later by a scheduled run once verified; D9 removing encryption inside a synced folder keeps its own entry; D10 not-set-up subfolders can be converted; D7 free space >= upload + 128 MB — design-consistent, owner may revisit — cost if wrong: rework in T1/T3/T5.
- Ruling R1: accept a red suite between Task 1 and Tasks 3/5 (branch unreleased, tasks sequential); Task 3 must turn the 26 job tests green, Task 5 the 11 GuiAction ones; the full suite must be green at Task 5's end — cost: a bisect across T1-T5 hits red commits.
- Ruling R2: Task 2 fix round = I1 + the two minors above — cost: none.
- Ruling R3: Id-only log mode (-LogAsId) for Invoke-ReconcileMoves, used by the conversion job only; normal run logging unchanged — global constraint — cost: less readable conversion move logs.
- Ruling R4: add a Focus-3 integration It (stopped + never-synced inner folder) — constraints say Focus 3 pinned in Task 4 — cost: ~1 min test time.
- Ruling R5: fix them now in Task 6's fix round (per-move encrypted test → Id-only text; listing failure → Get-FolderLogName + type) — binding global constraint, small — cost: none.
- Ruling R6: the final review's five findings (I1-I3, M4, M5) are fixed in one fix wave before the merge, nothing deferred; the run-issue toasts of encrypted folders now keep only '<encrypted folder (Id ..)>: <kind>' in the log (I3), which settles the earlier owner question for those toasts — cost: a less detailed log line for an encrypted folder's run issue (the toast and Home still give the full text).
- Ruling R7: the fix wave's re-review left two load-bearing findings (the job notification again said "delete it yourself"; the duplicate-ID message could log an encrypted path); they were fixed in a small residual round of the same wave (dcf00f5) instead of being parked — unsafe advice in a delete path and the binding log rule — cost: one round beyond "one fix wave"; that round was checked by the controller, not by a fresh reviewer.

Context for the rulings: R2's items were I1 (the measure now passes `--ignore-case`, as bisync does, otherwise a
`THUMBS.DB` or `X.TMP` counted on the PC side only kept the old copy waiting forever) and two minors (tests for a
stopped configured folder at or inside the old place; the filter file a region was really synced with is passed to the
check). R5's list was the pre-existing Reconcile.ps1 normal-run logs (:1068 listing failed, :1167 waits,
`Invoke-ReconcileMoves` :829/855/917/938 without `-LogAsId`). Task 3's concern that `Invoke-ReconcileMoves` logged PC
paths was the review's one failure (R3). Interpretations accepted without a ruling line: `-DeleteOldCopy` stays on the
job and on `Convert-Folder.ps1` (Task 3); the Not-enough-space `{need}` includes the 128 MB margin; `folders.convert`
with `deleteOldCopy` on a folder without an Id refuses (Task 5); a paused folder waits like a stopped one in the
old-copy check (Task 2).

## The leftover triage, outcomes

Fixed in 4d:

- `PlaceError` / `$null` `RemotePath` in the change: the change refuses with a plain message (Task 1).
- `Get-BisyncSessionName` wrong for encrypted sessions in `Clear-FolderSyncState`: `Get-FolderSessionName` (Task 3).
- `-Resync` and conversion of a non-region folder: regions by `Get-TreeRegionRoot` (Task 1), Repair runs the region root
  (Task 7).
- A folder name with a leading space in the encrypted-name batch (Task 6).
- Purge/prune split on a plain `:`; conversions refuse to purge an encrypted old copy (Tasks 2 and 3).
- Conversions: move unchanged-kind set-up folders, reconcile the touched regions, a real purge (Tasks 1-3).
- An encrypted root still holding `.pikpak-sync.json` listing nothing for one run: markers written right after the switch
  (Task 3).
- An orphaned `.pikpak-move-` place keeping its region `move-deferred` forever: dropped once gone from PikPak, RECOVERY.md
  says how to sort it out (Task 6).
- `private.restore` dropping a colliding hidden pair silently (Task 7).
- `Set-GuiFolderPaused` / ensure-ids logging `$f.Local` and the exception message (Task 7).
- "Give a new ID" on the tree picking a `' (2)'` place the validator refuses (Task 7).
- `Run.ps1` logging an encrypted entry's Name (Task 6).

Already done in earlier parts: a gated run recording `Result = 'ok'` and `EnsureIds` on the old layout (Part 3);
the long-path warning in the add box (4b); stopped entries and Start sync (4b); "PC-Private" wording in the app (4a).

Accepted, with the reason:

- No negative caching of a failed `cryptdecode` (local and fast; a cache would hide a fixed key until restart).
- On-disk spelling lookups can stall on an offline network drive (the folder's own `Test-Path` and bisync stall the same
  way).
- Validator bound on `Priority`, an unparseable path in both lists reported twice (hand-edited configs only).
- A budget pause hides the migration issue (old layout only).
- Target regions failing the ID / crypt / place check (or a paused nested same-kind folder) are not listed, so a move into
  them is not held back: needs a folder moved into such a folder in the same run; its PikPak copy goes to holding and it
  uploads again later; nothing is lost.
- `setup.finish` dedupe for pre-split backups; drive-root encrypted remap on relocation; index and searched-set
  pruning (all refused or harmless by earlier rulings).
- Part 3's migration minors (the one-time migration is done on the live account and never offered on the tree).
- 4a's code-and-test polish minors, the `pikpakNames` all-or-nothing tooltip, and the flaky cargo test
  `read_actions_run_side_by_side` (a timing test).
- Toasts about encrypted folders (run issues such as "Encrypted folder missing, skipped: <path>"): fixed in the final-review
  fix wave (I3, R6). The log copy names the folder by Id and the issue kind only; the toast text is unchanged.
- Owner decisions after the look check (V29): stay open in `docs/OPEN-REQUIREMENTS.md`.

## Accepted limits

- The old copy is deleted only by a run that syncs the folder's region: a stopped or paused folder keeps both copies
  until it syncs again.
- A change needs free space for the whole new upload plus 128 MB: there is no "delete first" mode.
- The integration test runs on local folders only (a local alias stands in for PikPak, and the move proof is on the local
  backend); nobody has changed a folder's kind on the tree against the live account (V30-V35).
- A configured folder whose place cannot be worked out (names missing) makes every old-copy check fail: the record waits,
  with a log line each run, until that is fixed (4a's delete behaves the same).
- `state.json` keeps a pending record's Name (an encrypted folder's decrypted name) for the toast; `Pairs` keys already hold
  `private:<Name>`; the file is not a log.
- The job's rclone log files name places (the purge log, the move log); they are rclone's own logs, not the app's log.
- I2: an encrypted folder added by hand in the same plain folder before the change's first sync completes gets no
  "delete any plain copy" toast (the job records that folder's full new exclude list) — cost: its plain copy stays in
  PikPak until the owner deletes it; privacy only, nothing is lost.
- M4: "Use this folder anyway" on a folder nested in one of the same kind sets the flag on the region root, so that
  repair skips the root's PikPak ID check once; the repair is a merge and deletes nothing.

## Open owner decision

**No delete-first mode.** A folder bigger than PikPak's free space minus 128 MB cannot be changed on the 6 GiB account:
the new copy is uploaded before the old copy is deleted (D2), so both have to fit. The review box and the job refuse
with the numbers; README says so in *Changing a folder between synced and encrypted*. Options if the owner wants one:
a "delete the old copy first" mode that leaves nothing in PikPak until the new upload is complete (the copy exists only
on the PC meanwhile), or doing the change in steps by hand. Not decided; nothing is built.

## Deferred minors (progress ledger, nothing lost)

- Task 1: minor (deferred): Get-ConversionLink treats GetAttributes failure as not-a-link; ID file read twice.
- Carry to 2: stale comment RcloneArgs.ps1 ~138 (Assert-ConversionPurgeTarget). Done in Task 2 (comment replaced).
- Carry to 3: scripts\Convert-Folder.ps1 still passes -DeleteOldCopy; Convert.ps1 ~571 calls removed Assert-ConversionPurgeTarget; add plan test for a set-up inner folder MISSING on the PC (still in Moves) — Review Focus 3. Done in Task 3 (the call went with the old job; the missing-inner plan test was added; `-DeleteOldCopy` stays on the job, see the interpretation above).
- Task 2: minor (deferred): configured places computed twice per record (2 rclone name lookups); whole-region measure per run while pending; count+bytes only (accepted by D4).
- Carry to 6: Get-IdIndex (Reconcile.ps1 ~75) logs the exception text and file of a corrupt id-index.json (could contain paths) — reached by the job and every run; log type only. Done in Task 6.
- Task 4: minor (deferred): a missing inner set-up folder makes the job's first-sync message say "reported a problem: not found on this PC" (reads like the conversion failed); move proof on local backend only (real PikPak move = owner live check).
- Task 5: minor (deferred): RUNNING_WHY duplicates RUNNING_TIP; no-owner child tooltip says "A sync is running"; rclone about uncached on every box open (up to ~60 s when PikPak slow).
- Carry to 8: add Task 5's 4 owner live checks to OPEN-REQUIREMENTS. Done (V32-V35).
- Task 6: minor (deferred): "stays at temp"/"stays parked" Id-only branches and InEncrypted-pair listing failure untested.
- For final review: Reconcile.ps1 ~51-52 move-failure/mismatch messages hold PC paths and flow into Run.ps1 $errors/issues → check whether they reach the log or a toast's log copy for encrypted folders.
- For final review: AcceptRemoteId under a nested same-kind entry's own state key — is it ever consulted by Run.ps1 (~594/664) when the entry has no region of its own?
- Task 7: minor (deferred): tree encrypted Give a new ID still does an unneeded PikPak name lookup for the label.

From the task reports (not in the ledger as minors):

- Task 3: `Format-ConversionSize` and the free-space text clamp a negative free value to 0 MB (used above total); fixed in the
  fix round.
- Task 5: the review calls `rclone about` on every open of the box (uncached, so the numbers are fresh): up to about 40 s
  when PikPak cannot be reached, and the box then warns that the space could not be checked.
- Task 6: `id-searched` unreadable log (Reconcile.ps1 ~143) still logs the file path and message; it holds Ids only.
- Task 4: the integration test needs a free drive letter (Z..U) or 8.3 names, otherwise it skips with the reason.
  Filtering a single `ConvertIntegration` or `StopStartIntegration` test by name fails in isolation (order-dependent
  tests); the whole files pass.

## Final review of 4d

Verdict: one fix wave needed before the merge (I1-I3 important, M4-M5 minor); all five fixed in it (Ruling R6), suite
green.

- I1 (RECOVERY.md "An old copy was not deleted" advised deleting an old copy that holds a synced folder): fixed. The
  section now splits safe-to-delete cases from the guard case ("Do not delete it: first check in PikPak which folder you
  sync is inside it, and move or stop that folder") and a nothing-to-do-yet case, checked against
  `Invoke-PendingOldCopyDeletes`; the guard toast no longer says "delete it yourself" and points to that section.
- I2 (the old "Filters changed ... delete any plain copy" toast after a change that encrypts a subfolder): fixed. The job
  writes each touched plain region's new exclude lines into its state `FilterExcludes`
  (`Set-ConversionFilterExcludes`), so the run sees nothing newly encrypted; a hand-added encrypted folder still toasts.
- I3 (run-issue toasts copied encrypted PC paths and names into the log): fixed. `Send-RunIssueToast -LogMessage` and
  `` log '<Get-FolderLogName>: <kind>' for an encrypted region, a folder inside one, or a reconcile skip that
  touches one (`Skips[..].Encrypted`), also on the "already shown today" path; the mapping-changed and filter toasts
  got a log copy too.
- M4 (stale / unread AcceptRemoteId): fixed. The job removes it from every region state it touches;
  `Set-GuiAcceptRemoteId` keys it by the folder's region root (`Get-GuiRegionStateKey`), and
  `Clear-GuiAcceptRemoteId` clears that key too.
- M5 (the job claimed "deleted" for a record a guard dropped): fixed. `Invoke-MirrorRun` returns `OldCopies` (the
  `Invoke-PendingOldCopyDeletes` result); the job claims a deletion only for its Id in `Deleted`, otherwise says the
  old copy was not deleted and points to RECOVERY.md before anything is deleted (re-review fix: no "delete it
  yourself").
- Re-review: the duplicate-ID and identity-mismatch texts of the reconcile pass (they name PC paths) are marked
  `Encrypted` when a folder they name is (inside) an encrypted folder, so their log copy is Id and kind only; RECOVERY.md
  says "move that folder's copy out of it, or remove that folder from the app" (stopping is not enough).

Part 4 is complete: nothing is carried further.
