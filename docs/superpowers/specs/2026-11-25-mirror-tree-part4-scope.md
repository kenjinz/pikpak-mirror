# Mirror tree, Part 4 (the app): scope and order

Date: 2026-11-25. The owner asked to build all of Part 4 with subagents and left the order and the split to the
controller. The binding design is `2026-11-22-mirror-tree-design.md` (sections *Adding, stopping, re-adding*,
*Showing the tree*, *Config*); the leftovers are in `docs/superpowers/notes/2026-11-22-mirror-tree-part1-carryover.md`,
`...-part2-carryover.md` and `2026-11-25-mirror-tree-part3-carryover.md` (sections "Carry to Part 4"). Calls marked
*(controller)* were made by the controller, not the owner.

State at start: `main` = 48264bb. The live PikPak account is migrated (`Layout = 'tree'`). The live scheduled sync
runs the scripts of the `mirror-tree` worktree; Part 4 is built on branch `part4` in `.worktrees/part4` and must
never be started against the live config before the owner agrees (a dev app started from a worktree re-points the
scheduled task to that worktree's scripts).

## Order *(controller)*

1. **4a: fix what broke after migration.** Small, and the owner meets it today.
2. **4b: add a parent folder; Stop sync / Start sync.** The reason for the whole redesign.
3. **4c: tree view on Home.** Needs 4b's stopped entries to show.
4. **4d: changing a folder's kind on the new places, and the remaining leftovers.**

Each part gets its own plan (`docs/superpowers/plans/2026-11-2x-mirror-tree-4x-*.md`), built with one implementer
and one reviewer per task and a final review per part.

## 4a: fix what broke after migration

- **Encrypted folders in PikPak** (Settings > Encryption > **Show**, `private.remoteList`, and its **Reconnect...**,
  download and delete actions): list encrypted folders at their tree places in `PC-Mirror` (including
  `PC-Mirror/_unconnected`), not in `PC-Private`. Find them by their encrypted top marker (`.pikpak-encrypted.json`
  under its encrypted name; the same trick as Part 1 R11 / Part 2's ID search). Show the decrypted name and its
  readable PikPak path. Never put a decrypted name in a log.
- **Setup without a backup** (`setup.scan` / `Find-RemoteSyncedFolders`) also finds encrypted folders at tree places.
- **Setup without a restore on an account that still holds old-layout folders** warns before writing the tree
  layout (handoff "known limit").
- **Get back a deleted file:** no `private:_holding` any more. Files of encrypted folders deleted on the PC are in
  PikPak's trash; the app says so instead of searching a place that no longer exists.
- **Texts and places** that still say `PC-Private` for an encrypted folder (`Convert.ps1` ~138, `private.pikpakNames`
  'PC-Private/' + name, any UI string): show the tree place.

## 4b: add a parent folder; Stop sync / Start sync

From the design (*Adding, stopping, re-adding*, *Config*):
- Remove today's overlap refusals in the add boxes. Allowed anywhere except a drive root (encrypted: refused, Part 1
  R5), holding, or the app's own folders. The add box shows the set-up folders already under the chosen folder with
  the kind each keeps, and any subfolder whose ID file says it was set up as the other kind is recorded as a set-up
  folder of that kind (a kind never flips as a side effect).
- **Stop sync** marks the entry `Stopped` (config field exists since Part 1) instead of removing it; stopping a
  parent stops every set-up folder under it; PikPak data stays. A stopped nested folder is excluded from its
  parent's region on both sides (engine already does this for `Stopped`; verify).
- **Start sync** on a stopped row; **Start sync for all subfolders** on a parent starts it and every stopped folder
  under it with their recorded kinds. First sync of each is a merge that deletes nothing.
- Stopped entries are visible on Home (owner's requirement). *(controller)* A stopped **top-level** folder also
  offers **Remove from list** (forget the entry; nothing deleted anywhere); a stopped nested folder does not
  (forgetting it would let the parent sync it in the parent's kind).
- Resolves the parked "removed nested folder silently stops syncing" item (Part 2 carry-over).
- Add box: warn when a synced folder's path is longer than the bisync listing-name limit (Part 1 R10; compute the
  real listing-name length, not a guess).

## 4c: tree view on Home

From the design (*Showing the tree*): Home shows set-up folders as today, each expandable into its subtree, one level
at a time, loaded on expand from the PC tree plus the ID index (no PikPak request to expand). Each row: folder name,
plain/encrypted badge, whether the kind is set on that folder or inherited, and its state (syncing, paused,
stopped). Rows carry **Start sync** / **Stop sync**; a parent carries **Start sync for all subfolders**. Follow the
current dark compact style. The owner checks the look manually afterwards.

## 4d: changing a folder's kind on the new places, and leftovers

- **Make encrypted / Remove encryption** on the new places: restore real deletion of the old copy (Part 1 R6) using
  `Split-RemoteSpec` for encrypted places; set-up folders of unchanged kind under a converted parent are moved
  server-side, not re-uploaded; reconcile all regions, not only `-OnlyFolders`; the one-run gap of an encrypted root
  still holding `.pikpak-sync.json` after conversion (Part 2 carry-over).
- The other "Carry to Part 4" items of the three notes, triaged by the 4d planner: fix the ones a person can meet,
  record the rest as accepted with a reason.

## Out of scope

Several PCs on one tree; per-folder keys; PikPak holding for encrypted folders (owner: evaluate later); pushing or
releasing (owner decides).
