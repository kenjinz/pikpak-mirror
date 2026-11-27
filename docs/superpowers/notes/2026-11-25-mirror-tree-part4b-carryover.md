# Mirror tree, Part 4b (add anywhere, Stop sync / Start sync): decisions and carry-over

Part 4b was built on branch `part4` (worktree `.worktrees/part4`), commits d63539b..bc512f2 plus the docs commit.
Baseline 1432 Pester tests; 1510 passed at the end of Task 6; later tasks added only UI and a Node test. Not merged,
not pushed. Each task had its own review. Part 4a (commits 97e846d..99dff7e) never got its own note: its rulings and
deferred minors are in the last section.

## What was built

- A folder can be added anywhere in the tree. The add box lists the set-up folders inside the chosen one, records
  the ones of the other kind, and warns about listing names that are too long.
- **Stop sync**, **Start sync**, **Start sync for all subfolders** and **Remove from list** on Home replace
  "Stop syncing". A stopped folder keeps its row, is left alone on both sides, and its first sync after Start is a merge.
- Settings > Encryption > Show lists a stopped encrypted folder (download, delete, no Reconnect).
- `restoreArg` is a pure function with a Node test.
- Engine pieces: `Find-SetUpFolders` (Marker.ps1), `Get-AddTreePlan` (Tree.ps1) and the listing-name length helpers (Convert.ps1),
  `Invoke-GuiActionFoldersStop` / `Start` / `Forget` and the add refusals (GuiActions.ps1), Home row fields `Stopped`,
  `StoppedBy`, `TopLevel`, `StoppedInside`, `Paused`, `Private` (Gui.ps1, Status.ps1).

## Decisions (D1-D13)

- D1. Stop sets `Stopped` on the entry and on every entry strictly under it; Start starts only the entry, Start for all
  subfolders clears them all; a folder under a stopped ancestor cannot be started alone (refused, naming the top one).
- D2. Start marks `ResyncPending` in the state of every started entry that syncs on its own, before the config is
  saved, both under the sync lock; a started same-kind nested entry needs nothing (its parent's filter hash changes).
- D3. Remove from list: only a stopped top-level entry; deletes that entry only, leaves every marker and ID file,
  deletes nothing on the PC or in PikPak.
- D4. `folders.remove` and `private.remove` are retired; Stop sync is offered on every row, encrypted-inside-synced too.
- D5. On a stopped folder, Pause, Make encrypted / Remove encryption and Repair are refused; Resume is allowed.
- D6. Add refusals (one function for add, locate and `private.restore`): a drive root; the holding folder, `StateDir`
  or the app's own folder same as / inside / around; the same path as a configured folder; inside a stopped folder.
  Every other nesting is allowed; the encrypted-inside-synced `reviewed` rule stays.
- D7. Set-up subfolders: a directory's `.pikpak-id` decides (`set:true` = set up as that kind; `set:false` = not set
  up), else a valid top marker; a found folder whose kind differs from the kind it would get is recorded as an active
  entry of its own kind with its ID (`Stopped` inside a stopped entry); a found ID used elsewhere, or twice, refuses the add.
- D8. The scan gives up after 20 s; the box says not every folder could be checked and the add goes on.
- D9. Long paths: the add box warns (does not refuse) when the longest bisync listing file name would pass 255
  characters (session name plus `.path1.lst-new`, 14).
- D10. Earlier copy on the tree layout: a plain place without `.pikpak-sync.json` is not an earlier copy; only the
  same place counts as "used by a pair"; the `PC-Private` encrypted rule is skipped.
- D11. Show: a folder connected to a stopped entry is listed `stopped: true` with Download and Delete, no Reconnect;
  deleting is allowed also with stopped folders inside, a syncing one is still refused.
- D12. Home stays flat: a `Stopped` pill, Start sync buttons on the row, Remove from list in the menu of a stopped
  top-level row, headline "No folder is syncing" when no row is active; a nested same-kind entry takes `Seeded` from
  the region that syncs it.
- D13. `restoreArg` gets a Node test (`node --test` from the repo root, built-in runner, no package.json): body moved
  into an exported pure `buildRestoreArg(state)`. Needs Node 22.7 or newer (this PC has Node 26).

## Controller rulings in 4b (what each costs if wrong)

- R1 (Task 3, concern 3): a failed encrypted ID-file write on stop logs the folder's config Id, not its PC path (no
  encrypted folder's name in logs). Cost: a less readable log line.
- R2 (Task 3): `folders.forget` also removes the entry's state record (and its bisync listings through
  `Remove-BisyncListings` when no other folder shares the session name), so a re-add starts with a seed resync, never a
  normal bisync on stale listings. Cost: none.
- R3 (Task 4): an unreadable (not merely invalid) `.pikpak-id` marks the scan incomplete and skips that directory
  instead of falling back to the marker, because a fallback could flip a kind. Cost: one more incomplete-scan case.
- R4 (Task 5): `private.add` is retired as a bridge route (no UI caller; it skipped the subfolder scan), consistent
  with D4. Cost: none.

## Accepted limits

- Plain folders removed before 4b from inside an encrypted folder stay invisible (their `.pikpak-sync.json` keeps them
  out of the encrypted parent).
- "Give a new ID" for a plain folder on the tree still picks a `' (2)'` place that the validator refuses (4d).
- `Clear-FolderSyncState` still misses encrypted sessions (4d can use `Get-FolderSessionName`).
- Stopped folders' entries in the ID index are not pruned (no pruning exists).
- `Resolve-GuiAddRemote` on the tree: `Test-MirrorConfig` requires `Remote` to equal the derived place, so a nested
  remote is refused by the validator (accepted, Task 5 review).
- Nested same-kind Start relies on the parent's filter hash changing to trigger the resync (spec/Part 1 behaviour).
- Nobody has run a stopped folder against the live account; `StopStartIntegration.Tests.ps1` uses real rclone against
  local folders only. Manual check: V27 in `docs/OPEN-REQUIREMENTS.md`.

## Deferred minors (4b ledger, nothing lost)

- Task 1: vacuous `Ran` assertion; Lock stop tested in one direction only; nested-encrypted session name unpinned
  (not a region, moot).
- Task 2: long comment line `GuiBackup.ps1:203`; row shape split (`Add-Member`); no test for a non-canonical `Local`
  spelling against `StoppedBy` (it uses the raw config spelling: compare with the row's `Local`).
- Task 3: `Remove-BisyncListings` throws on odd session names (fails closed); duplicate tree lookup in
  `Set-GuiFolderPaused`; order of `Clear-GuiAcceptRemoteId` in forget.
- Task 4: O(n^2) tree rebuild; duplicated stack walk; found `Kind` not validated.
- Task 5: identify scans twice (up to 40 s); records without an ID get a fresh one (untested); dead no-`UseId` branch
  in `Invoke-GuiActionPrivateAdd`; long comment line.
- Task 6: `Find-GuiFolderById` takes the first match with duplicate Ids (needs a hand-edited config); mixed-case test
  asserts the code only; empty-state text.
- Task 7: the preview drops the warning; duplicated kindNote/warning lines; empty `Local` prefix `\`; stale
  `rowButtons` comment; a stopped and paused row has no Resume (Start sync, then Resume).
- Open checks from the Task 7 ledger entry "for final review": the same-ID box's "Switch to B" on a stopped copy runs
  `folders.locate` on a stopped entry, and `Invoke-GuiActionFoldersLocate` has no stopped check (the add-refusal
  function says "Start sync" for a stopped folder at the same path); confirm what the backend does. Also check that
  `pollStatus` does not clear the warning line.

## Carry to 4c / 4d

Carry to 4d:
- `Set-GuiFolderPaused` (`GuiActions.ps1`, ~712) and ensure-ids (~1008) still log `$f.Local` plus the exception
  message on an ID-file write failure: encrypted folders' PC paths in logs (pre-existing).
- The accepted limits above that name 4d (`' (2)'` place, `Clear-FolderSyncState` and encrypted sessions).

Carry to 4c (the tree view builds on):
- Home rows carry `Stopped`, `StoppedBy`, `TopLevel`, `StoppedInside`, `Paused`, `Private` per set-up folder; the tree
  view nests them by `Local` and adds the not-set-up subfolders on expand.
- `Get-TreeRegionRoot` and `Get-TreeEntries` tell, per folder, whether its kind is set on it or inherited.
- `folders.stop` / `folders.start` (`all`) / `folders.forget` take `name` + `private` and work on any set-up folder, so
  tree rows reuse them; Stop/Start of a not-set-up subfolder (a new entry first) is 4c's to decide.
- `Find-SetUpFolders` is the PC-side scan 4c can reuse for a subtree; the ID index (Reconcile.ps1) gives encrypted names.
- A same-kind nested entry has no state of its own; Home takes `Seeded` from its region (D12).

Handled during 4b (carried from the 4a and 4b ledgers): StoppedBy spelling (Task 2, "carry to 7"); refuse a found
subfolder whose ID equals the added folder's own ID, never log `Get-AddTreePlan`'s refusal message, pass
`Complete=false` to the box (Task 4, "carry to 5"); 4a's "Get-SyncFolders includes Stopped entries" (D11) and the
`restoreArg` Node test (D13).

## Part 4a: rulings and deferred minors (commits 97e846d..99dff7e, 1432 tests)

What 4a built is in `docs/HANDOFF.md` (Part 4a) and the README. Rulings (what each costs if wrong):

- R1 (Task 2): the delete must refuse when a configured folder's marker sits inside the target. Before the purge, list
  `.pikpak-sync.json` and the encrypted marker (by its encrypted name) recursively under the target (below its top);
  refuse if any belongs to a configured folder (Id through `Find-GuiFolderById`, or its place matches a configured
  folder's raw place ignoring case) or if the listing fails. A purge must never hit live data. Cost: one extra listing
  per delete.
- R2 (Task 3): Reconnect runs `Assert-GuiNothingSyncedInside` on the source before moving (same rule as delete: never
  move live data of a configured folder). Cost: one listing.
- R3 (Task 6): the scoped re-review of its fix round was folded into the final whole-part review (the final reviewer
  verdicted the three fix-round findings explicitly): one seat instead of two. Cost: none if the final reviewer checks
  them (a fix wave of four minors followed and was re-reviewed clean).

Deferred minors (4a):
- Task 1: an undecodable outer candidate shadows a nested one (plan order); dead `IsNullOrEmpty` in
  `ConvertFrom-EncryptedNames` (add `[AllowEmptyString()]`); case-insensitive parent compare; trivial log assertion in
  the integration test. Carried into Tasks 2/3 (done): compare `Get-RawTreePath` output with the search's `RawPath`
  case-insensitively; never log `Get-RawTreePath`'s throw message (it holds a readable name).
- Task 2: duplicate bad-request check; `''` refused by binding; flaky cargo timing test
  `read_actions_run_side_by_side`; an invalid or raced nested marker does not refuse (the place rule covers configured
  places). Note: `cryptdecode --reverse` puts readable names on rclone's command line (offline, never logged), an
  established Part 1 mechanism.
- Task 3: case-only same-place spelling (plan decision); comment on `Test-GuiSameRawPath` reuse.
- Task 4: `pikpakNames` fails all when one configured name cannot resolve; `$isPriv` verbosity; empty base text.
- Task 5: alignment noise in `setup.js:138`; double Continue while the confirm box is open (modal).
- Task 6: `restoreArg` had no JS test (done in 4b, D13); weak log assertion. Confirmed live 2026-11-25: moved encrypted
  folders carry `.pikpak-id`.
- Final review: "Get-SyncFolders includes Stopped entries, so Show treats a stopped folder as connected" was carried to
  4b (now D11). The 4a limits for the docs (old folders without ID files are invisible to the check; a leftover
  directory in `PC-Private` on an unmigrated account counts as encrypted) are in `docs/HANDOFF.md`.


## Final review of 4b (2026-11-26) — fixed (fix wave 2026-11-27)

Range d63539b..954c229. No critical findings; every data-safety requirement holds and is pinned by tests. Stopped
by the owner after the review; the fix wave then fixed every item (outcomes below).

- **Important — Locate on a stopped folder.** The same-ID box's "Switch to B" on a stopped copy calls
  `folders.locate`, which keeps the entry stopped while the box and done line say it syncs and merges; active
  set-up folders inside B then become stopped silently. No data risk (Start's first sync is a merge). Fix:
  `Invoke-GuiActionFoldersLocate` refuses a stopped folder ("'{0}' is stopped. Start sync first."), and
  `addByCase` (folders.js) says "...is set up already and stopped. Use Start sync on its row." instead of opening
  the same-ID box; one test that the config is unchanged.
  **Fixed:** Locate refuses a stopped folder before any change; `addByCase` says "'{name}' is set up already and
  stopped. Use Start sync on its row." for a stopped copy at another path; Pester test (config byte-identical).
- Minor — `folders.adopt` on a stopped folder sets AcceptRemoteId and writes the ID file before Repair's stopped
  refusal (bridge only); check stopped at the top.
  **Fixed:** `folders.adopt` refuses a stopped folder first, with a Pester test (config and marker unchanged).
- Minor — a stopped copy with the same Id holds back the active one (duplicate-Id check counts stopped folders);
  needs a hand-edited config.
  **Fixed:** the run's duplicate-Id check (`$all` in Run.ps1) leaves out stopped entries; two entries that can sync
  and share an Id are still both refused (existing test); new test for the stopped case.
- Minor — this note said the listing-name helpers are in Tree.ps1; they are in `scripts/lib/Convert.ps1`.
  **Fixed:** the engine-pieces line above now says Convert.ps1.
- Open checks answered: (a) above; (b) `pollStatus` does not clear the Home warning line (`foldersMsg` is outside
  `#homeFolders`), so a warning stays until the next message.
