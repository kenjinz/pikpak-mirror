# Mirror tree, Part 3 (migration): decisions and carry-over

Part 3 built on branch `mirror-tree`, commits d11bee6..4db8e19, 1361 tests passing (incl. real-rclone
`MigrationIntegration`, 0 skipped on the owner's PC). Not merged, not pushed. Each task had its own reviewer; a final
whole-branch review and one fix wave followed, then a scoped re-review (clean).

## Owner decisions (2026-11-25)

- Plan amendments A–D approved (old encrypted holding purged only with a confirmation; no PikPak reads / no "ok"
  record before migration; ID-file kind validation + sturdier exclude sort; first sync writes config Ids).
- **PC-Private is kept as the key's home.** It holds the encrypted folder-list backup (`private:.pikpak-sync-encrypted.json`),
  and the key checks (setup refuses a new key when PC-Private has data; "use my key" and restore decrypt PC-Private)
  keep using it. Migration moves the folders out and never deletes PC-Private; the `private` remote stays.

## Controller rulings (what each costs if wrong)

- R1: tasks touched the extra files the amendments named (Run.ps1, IdFile.ps1, Tree.ps1) — none.
- R2: key check runs when the config has encrypted folders OR PC-Private exists — one extra listing.
- R3: state marks (ResyncPending, new Identity) saved before the config switch; `State.Migration` removed after; a
  leftover is cleaned on the next start — none (the gated run ignores the marks).
- R4: commit trailers name the model that wrote them — none.
- R5: key check also requires the decrypted folder count to equal the plain count (a wrong key hides names) — one listing.
- R6: Preview returns the plan before the owner's decisions are checked — none.
- R7: a folder never synced and missing at both places counts as nothing to move (first sync uploads it) — if its state
  entry also vanished, a lost cloud copy would be re-uploaded instead of reported.
- R8: unconnected "keep" moves are verified on resume like other moves — none.
- R9: emptied old parent folders in PC-Mirror (e.g. `PC-Mirror/C-Users/OneDrive`) are left; the owner can delete them —
  empty folders in PikPak.
- R10: three review minors promoted (interrupted-move message, re-verify a case-only temp, refuse an empty crypt base) — none.
- R11: bridge: `migration.run` 60 min timeout and a write action; `migration.preview` 5 min — none.
- R12: `migration.run` refreshes the folder-list backup — one small upload.
- R13: a 2-line UI follow-up re-reviewed by the controller — none.
- R14: a move that left an empty source and a verified target counts as done — none.
- R15: empty folders left in PC-Private are removed with `rmdirs --leave-root` after a recursive file check — none.

## Live read-only check (2026-11-25)

PC-Private: the 3 encrypted folders (FolderA, PrivateMock, FolderB) + the encrypted backup file; no `_holding`. None
of the new places exist yet. Old Documents place: 1030 files, 1 070 198 428 bytes. State: the three encrypted folders
Seeded; Documents (paused) has no state entry — its old place exists, so it is moved normally.

## Carry to the live run

- Run from the dev build on the live config; keep the app open; afterwards check the four places, that PC-Private
  holds only the backup file, and that the next sync uploads only ID files.

## Carry to Part 4 (app) and the docs update

- The app still describes encrypted folders as "in PikPak under PC-Private" (`Convert.ps1:138`) and lists
  `PC-Private/<scrambled>` places (`GuiActions.ps1` ~2016-2036): wrong after migration.
- Deferred minors: case-only move on case-insensitive PikPak needs a manual folder removal after an interruption;
  To-vs-To overlap not pre-checked (moveto still refuses); unlogged cryptdecode for unprimed intermediate segments;
  `Done` empty on early stops; preview `sync.start` lock probe creates `sync.lock`; `migration.run` without try/catch;
  weaker readable-path fallback; holding date shown without a year; empty `rawName` key unguarded; plain-named folder in
  PC-Private gives the key message; integration test minors (length guard on Docs only, name-only file comparison).
