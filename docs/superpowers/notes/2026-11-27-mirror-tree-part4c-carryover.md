# Mirror tree, Part 4c (the tree view on Home): decisions and carry-over

Part 4c was built on branch `part4` (worktree `.worktrees/part4`), commits 996bfaf (plan) .. d202b2b plus the docs
commit. 1555 Pester tests, 45 Rust tests and 25 Node tests at the end of Task 5. Not merged, not pushed. Each task had
its own review. The owner's look check (V29 in `docs/OPEN-REQUIREMENTS.md`) is still open: the app cannot be started
in the build environment, so the CSS and layout were never seen.

## What was built

- **Task 1, engine.** `Get-FolderTreeLevel` (`scripts/lib/Marker.ps1`): one level of a folder from the PC, directories
  only, capped and time-boxed, with link / unreadable / missing children, the ID-index "synced" flag and the recorded
  kind of a child's ID file.
- **Task 2, action `folders.tree { path }`** (`GuiActions.ps1`, bridge timeout 45 s, a read action). Allowed for a
  set-up folder or any folder under one; refuses a path outside every set-up folder and a path on or under a link; any
  failure answers one fixed message with no path. Never calls PikPak or rclone.
- **Task 3, action `folders.stopInside { path }`** (a write action). Stop sync on a subfolder that is not set up:
  appends a stopped entry of the inherited kind (D6). Nothing is deleted.
- **Task 4, `gui/ui/tree.js`** (pure, Node-tested): top rows, which row owns a path, the attention count, the view of a
  child (kind, inherited, state, mismatch, why Stop sync is off) and the footer lines of a level.
- **Task 5, UI.** Home shows top-level rows with an expand toggle; open levels draw set-up children through the old row
  (`folderRow`) and other children through `subRow`; a kind tag on every row; the Stop sync box for a subfolder;
  open levels are re-listed after any change from Home. Also `tests/js/tree-view.test.mjs` and
  `tests/js/app-state.test.mjs` (reads `app.js` as text, because `app.js` cannot load in Node).
- **Task 6, docs.** README "Home: the folder tree", V28 and V29, this note.

## Decisions (D1-D10)

- D1. Home lists only top-level rows (`TopLevel`); a nested set-up folder appears in its place when its parents are open;
  a closed folder says when something inside needs attention.
- D2. Expanding is `folders.tree { path }`: one level, from the PC listing, the child ID files and the ID index; never
  PikPak or rclone.
- D3. At most 200 plain children per level (sorted by name, ordinal, ignoring case); set-up folders and folders on the way
  to one are never behind "N more"; the listing gives up after 10 s; bridge timeout 45 s.
- D4. Directories only; links are listed `link` and never entered; an unreadable child is `unreadable`; a configured
  folder that is gone shows as `missing`; `LocalHolding`, `StateDir` and the app's own folder are never listed.
- D5. A set-up child is its status row; a not-set-up child takes kind and state from its nearest set-up ancestor's
  row, so the status poll keeps it current without touching the disk; levels are re-listed after a change from Home and
  on re-expand, never by the poll.
- D6. Stop sync on a not-set-up subfolder records a stopped entry of the inherited kind in one save (no subtree scan, no
  `Get-AddTreePlan`); refused inside a stopped or paused folder, on a set-up folder, a link, a folder whose ID file says
  the other kind, and a folder whose ID another folder has. Start sync is 4b's `folders.start` (first sync a merge).
- D7. The new entry's Name is made as every add and record makes it; the log names the PC path only for a folder outside
  every encrypted folder, otherwise the config Id.
- D8. Every row shows an `Encrypted` / `Plain` tag, `· inherited` when the kind comes from the folder above; a not-set-up
  row shows `Syncing`, `Paused` or `Stopped`; the PikPak-name tooltip moved to the encrypted tag.
- D9. "Not synced yet." for a not-set-up child whose ID is not in the index while it is syncing (PC data only).
- D10. A not-set-up child whose ID file says it was set up as the other kind shows the explanation and offers no Stop sync.

## Rulings made during the build (what each costs if wrong)

- Ruling P1 (planning): JS tests run as `node --test` from the repo root, not `node --test tests/js/` (fails on Node 26),
  known from 4b Task 8. Cost: none.
- Ruling P0 (planning, controller): Stop sync on a not-set-up subfolder creates a Stopped entry of the inherited kind
  (D6), from the spec "Rows carry Start/Stop sync" and the 4b carry "4c's to decide". Cost if wrong: Task 3 rework or
  removal.
- Ruling R1 (Task 2): refuse a `folders.tree` path under a link, checking each segment from the owner folder down. It
  enforces the "inside a set-up folder" boundary and is cheap. Cost: none.
- Ruling R2 (Task 2): a bad `LocalHolding` / `StateDir` skip entry is skipped, not fatal (and an index that can't be read
  means nothing shows as synced). Cost: none.
- Ruling R3 (Task 3): a failed `Save-GuiPrivateConfirmation` after the save becomes a warning, never `locked` after a
  saved config (an honest result). Cost: none.
- Ruling R4 (Task 5): the spec (stopped folders must be reachable) and the review focus override plan point L2: a row
  gets an expand toggle when any status row lies under it, even if the folder is missing or unreadable (`canOpen` in
  `tree.js`: `hasChildren`, or a status row strictly under the path). Cost: a toggle that may list only forced children.

## Accepted limits

- A directory left out by the owner's global filters still shows in its parent's kind and state.
- A folder recorded by Stop sync stays a set-up folder after Start sync: it cannot be removed from the list while it is
  nested.
- Levels are not re-listed by the status poll: a folder created in Explorer shows after re-expanding (or after any change
  made from Home).
- A set-up folder that is itself a junction cannot be expanded (the link walk starts at the owner's own directory); rare.
- If the encrypted-folder confirmation fails after Stop sync saved (a sync has to start in the same instant), syncs wait
  at `private-unconfirmed` until `Confirm-PrivatePaths.ps1` runs; the app has no confirm button.
- Nobody has run Stop sync on a subfolder against the live account; the engine behaviour is pinned with real rclone on
  local folders only (`StopStartIntegration.Tests.ps1`, entry `Kept`). Manual check: V28.
- The look is unverified (V29).

## Deferred minors (progress ledger, nothing lost)

- Task 1: a throw in the middle of enumeration drops the plain children listed so far; the timeout test only uses
  `-MaxSeconds 0`; the reparse check is done three times; the time budget does not bound one hung per-child read.
- Task 2: the 260-character path test is weak (a mock covers the catch); `Get-TestLogText` has no positive control; a
  set-up folder that is itself a junction cannot be expanded; the refusal message names the path (to the app only).
- Task 3: if the private confirmation fails after the save, syncs wait at `private-unconfirmed` until
  `Confirm-PrivatePaths.ps1` (deferred and accepted; see above).
- Task 4: an unknown `recordedKind` counts as plain; `normPath` is recomputed in the `ownerRow` loop.
- Task 5: `reloadOpenLevels` may list nested levels twice; a refresh during a running poll lists levels against the
  previous status for a few seconds; the app-state test is source-text based (`app.js` can't load in Node). Also:
  `reloadOpenLevels` lists every open level in parallel (each bounded by 10 s, bridge 45 s), and `changeKind` / Repair
  refresh through the poll, not `hooks.refresh`, so open levels are not re-listed after those.

## Carry to 4d

- `Run.ps1` ~600 and ~685 log an encrypted entry's Name (D7; pre-existing). Do it together with 4b's
  `Set-GuiFolderPaused` / ensure-ids log item (`GuiActions.ps1`, log `$f.Local` plus the exception message on an ID-file
  write failure).
- The 4b accepted limits that name 4d (the `' (2)'` place for "Give a new ID" on the tree, `Clear-FolderSyncState` and
  encrypted sessions).
- Owner decisions after the look check (V29): the indent, tag size and footer alignment were never seen.

## Final review of 4c

Verdict: approved after one fix wave (five items, all fixed; no change to a decision D1-D10).

- Item 1, `folders.stopInside`: everything from the kind lookup through the save runs under one catch. A coded error
  (refused, locked, not-found) goes through unchanged; any other failure answers `internal` "That folder couldn't be
  stopped." and the log gets the exception type only, so a path inside an encrypted folder never reaches
  `Invoke-GuiRequest`'s internal-error log. Pester: a throwing `Add-GuiRecordEntries` with a secret path.
- Item 2, the Stop box count: `stopInsideCount` in `tree.js` (Node-tested) counts the set-up folders under the path that
  do not have their own Stopped, the entries the backend really changes. Status rows gained `OwnStopped` (the entry's own
  flag; `Stopped` alone is effective and also true for a folder stopped only by one around it). A row without
  `OwnStopped` falls back to `Stopped`.
- Item 3, long paths: before the save, the new entry goes through the same `Get-GuiLongPaths` check as
  `folders.identify`. A hit never refuses: the folder is stopped and the answer carries a warning in the add box's
  wording (also in a preview).
- Item 4, `app.js`: `refreshAfterChange` waits for a poll in flight, polls again, then re-lists the open levels, so the
  levels are never listed against a status that predates the change. This retires the deferred 4c Task 5 minor "a refresh
  during a running poll lists levels against the previous status".
- Item 5, README "Home: the folder tree": Stop sync on a subfolder is not offered inside a stopped or a paused folder
  (the tooltip says why), and the long-path warning.
- Ruling R5: the count is the entries without their own Stopped (not effective Stopped). Cost if wrong: the box number
  is off by the folders stopped only by an ancestor (rare: Stop and Add record the flag on every entry).
- Ruling R6: a long path is a warning, never a refusal (as in the add box, D9 of 4b). Cost if wrong: none; the folder
  is then listed as failing every sync, as for any long path.
- Environment note: the tests that check an exact warning mock `Get-GuiLongPaths`, because the temp folder of a machine
  with a long user name can itself pass the limit.
