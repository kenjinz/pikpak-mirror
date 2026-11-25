# Mirror tree redesign — handoff (2026-11-24)

## Where things are

- Branch `mirror-tree`, worktree `G:\pikpak-mirror\.worktrees\mirror-tree`, 52 commits ahead of `main`
  (last: this note). Not merged, not pushed. The owner chose to keep it on the branch until Part 3 is built and the
  live PikPak data is migrated.
- `main` (b4c5119) and the installed app are unchanged and keep syncing as before.
- Tests: 1241 passing (`powershell -NoProfile -ExecutionPolicy Bypass -File tests\run.ps1` from the worktree).
- Why not merge yet: Parts 1–2 make the run refuse to sync until the config has `Layout = 'tree'`, which only the
  Part 3 migration sets. Merging now would stop syncing for any dev build or release made from `main`.

## The redesign (approved 2026-11-22)

Spec: `docs/superpowers/specs/2026-11-22-mirror-tree-design.md`. One PikPak tree under `PC-Mirror` matching the PC;
nested plain and encrypted folders; an encrypted folder's own name is encrypted; an ID file in every directory so
moved/re-added folders are moved inside PikPak instead of uploaded twice; stop a parent = stop its tree; stop means
stop; a folder's kind never changes as a side effect; `PC-Private` is NOT deleted after migration: it is kept as the
key's home and holds only the encrypted folder-list backup (Owner decision 2026-11-25: PC-Private is kept as the key's home; it holds only the encrypted folder-list backup; the key checks and setup keep using it.); no PikPak holding for
encrypted folders (owner: evaluate later).

## Done

| Part | What | Plan | Decisions and leftovers |
|---|---|---|---|
| 1 Tree engine | places, regions, both-side excludes, crypt base override, config rules, layout gate | `plans/2026-11-22-mirror-tree-1-engine.md` | `notes/2026-11-22-mirror-tree-part1-carryover.md` |
| 2 IDs and reconcile | `.pikpak-id` in every directory, PC-side index, run-wide ID settling, move planning and safe server-side moves, PikPak search for never-seen IDs, privacy fixes, GUI restore of nested pairs | `plans/2026-11-22-mirror-tree-2-ids.md` | `notes/2026-11-22-mirror-tree-part2-carryover.md` |

Both parts were built step by step with a separate reviewer per step and a final whole-branch review; all review
findings were fixed or ruled on (rulings listed in the two carry-over notes).

## Left to do

1. **Part 3 — Migration: BUILT and reviewed (2026-11-25)**, commits d11bee6..4db8e19, 1361 tests. Decisions and
   leftovers: `notes/2026-11-25-mirror-tree-part3-carryover.md` (includes the owner decision to keep PC-Private).
2. **Live migration: DONE 2026-11-25 20:02-20:04** (through the app bridge from this worktree; preview showed exactly
   the 4 planned moves; every place verified by count+bytes: FolderA 34/22 558 928, FolderB 9/3 879 534, PrivateMock
   7/1 573 379, Documents 1030/1 070 198 428; PC-Private holds only the encrypted backup file; config `Layout = 'tree'`).
   First sync on the new engine: 3 encrypted folders ok, 1 771 bytes transferred (ID files only). Backup of the
   pre-migration config/state: `%LOCALAPPDATA%\PikPakMirror.before-migration-20261125`. The scheduled task
   `PikPakMirror-Sync` now runs THIS worktree's scripts (dev app started from here) — keep the worktree in place until
   main is merged and a release is installed; the installed v0.2.x engine must not run on the migrated config.
   Leftover: empty old folder `PC-Mirror/C-Users/OneDrive` (owner may delete).
3. **Merge `mirror-tree` into `main`** once the live migration has succeeded (owner decides; also whether to push
   and release).
4. **Part 4 — App (not planned yet).** Tree view with plain/encrypted and syncing/paused/stopped; Stop sync /
   Start sync / Start sync for all subfolders (Stopped entries instead of removing — also fixes the parked
   "removed nested folder silently stops syncing" item); remove today's overlap refusals in the add box;
   conversions on the new places (including restoring real purge of old encrypted copies, Part 1 R6); the other
   Part 4 items in both carry-over notes; an add-box warning for long paths (bisync listing-name limit, ~108
   characters, Part 1 R10).

5. **Update the owner-facing docs for the new layout** (with Part 3, before merging): `docs/RECOVERY.md`,
   `docs/README.md`, `docs/HANDOFF.md` and `README.md` still describe `PC-Private`, `private:<Name>`,
   `private:_holding` and per-folder `Remote` values (18 places). After migration their restore steps would be wrong:
   encrypted folders live at `PC-Mirror/<path>/<encrypted name>` and are read through
   `private,remote='pikpak:PC-Mirror/<parent>':<leaf>`; encrypted folders have no PikPak holding; IDs live in
   `.pikpak-id` files and `<StateDir>\id-index.json`.

## Where every decision is written down

- Owner decisions and the design: the spec, including its section *Decisions added during the build*.
- Every controller ruling with reasons and costs: the two carry-over notes (Part 1 R1–R13, Part 2 R1–R17).
- Merge gate and next steps: this note.

## Owner decisions recorded during the build

- Stopping a parent stops every folder under it; stopping a nested folder keeps it as a stopped entry (start again
  from the app).
- No PikPak holding for encrypted folders (deleted encrypted files go to PikPak's trash) — to be evaluated later.
- Keep the redesign on the branch until migration (2026-11-24).
- Defaults the controller chose and the owner can revisit: a folder moved into a paused folder holds back the source
  sync until resume (no re-upload); paused folders get local ID files.

## Process notes for the next session

- Work in the worktree; the main checkout stays on `main`.
- Never run rclone against the live config from tests; integration tests isolate `RCLONE_CONFIG` in `$TestDrive`.
- Live PikPak tests use files ≤ 1 MB (free account).
- An API spend limit stopped a subagent once; resuming the same agent with SendMessage continued the work.
