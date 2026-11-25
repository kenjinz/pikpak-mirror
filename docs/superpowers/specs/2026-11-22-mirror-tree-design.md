# Mirror tree: one PikPak tree that matches the PC, plain and encrypted mixed

Date: 2026-11-22. Status: draft for the owner's approval. Calls marked *(my call)* are mine; everything else
the owner decided in the conversation of 2026-11-22.

## Intent

Today every synced folder is its own island. Plain folders go to `PC-Mirror/<Remote>`, encrypted folders go to
a separate root, `PC-Private/<encrypted name>`, and the config refuses any overlap (a plain folder inside a
plain one, anything inside an encrypted one, an encrypted folder containing another). The only nesting allowed
is an encrypted folder inside a plain one, which the plain sync skips.

The owner wants to add a **parent folder and get its whole tree**, with each part plain or encrypted, and see
**the same tree in PikPak as on the PC**: `Parent/A` and `Parent/B` in PikPak when they are `Parent\A` and
`Parent\B` on the PC, whatever is encrypted. And **no file is ever stored twice**, however folders are added,
stopped, re-added or moved.

## Goals

1. **Add a tree.** Adding a folder covers everything under it. Its loose files take its kind (plain or
   encrypted). A subfolder that is already set up keeps its own kind; any other subfolder takes the parent's.
2. **One root.** `PC-Mirror` is the only sync root in PikPak. `PC-Private` is emptied once its contents are
   moved into `PC-Mirror` (see *Migration*), but it stays as the key's home. (Owner decision 2026-11-25: PC-Private is kept as the key's home; it holds only the encrypted folder-list backup; the key checks and setup keep using it.)
3. **PikPak tree = PC tree.** A folder's place in PikPak follows its PC path. Plain folders keep readable names.
   An encrypted folder's own name is encrypted too, and so is everything inside it (owner's choice; plain
   folders inside an encrypted one keep readable names).
4. **Every directory has an ID.** Each directory in a synced tree carries an ID file. Before syncing, the app
   compares the PC tree with the PikPak tree; where they differ it looks the IDs up, and a directory found
   elsewhere in PikPak is **moved inside PikPak to the place that matches the PC** (owner's choice), then
   synced. Not found: it is created at its PC path.
5. **Never duplicate.** Moves (on the PC, or stop then re-add, at the same or another place) are moves inside
   PikPak, not uploads.
6. **See the tree.** The app shows the directory tree with each folder marked plain or encrypted (inherited or
   set on its own).
7. **Stop a parent = stop its tree.** Stopping a folder stops every folder under it, including ones set up on
   their own (owner's decision; may be revisited). The PikPak data stays, as "Stop syncing" does today.

## Non-goals

- Several PCs syncing the same tree. One PC, one account, one key (unchanged).
- Hiding plain folder names that sit inside an encrypted folder.
- Changing a folder's kind without uploading again. Plain to encrypted (or back) changes the bytes, so it is a
  new upload, as "Make encrypted" is today; the old copy goes to holding and is pruned after `HoldingDays`.
- A separate per-folder key. One key for every encrypted folder.
- Asking before stopping the nested folders of a stopped parent (the owner will revisit "later, where needed").
- Changing any folder's kind as a side effect of another action.

## Anti-goals

- A file stored twice in PikPak because a folder moved, was re-added, or was re-parented (beyond the holding
  copy that any delete already leaves).
- Encrypted data uploaded readable, or encrypted gibberish downloaded onto the PC as files.
- Two syncs writing the same files.
- `PC-Private` emptied while anything in it is not yet safely in `PC-Mirror`, or anything but the encrypted
  folder-list backup left in it after migration. (Owner decision 2026-11-25: PC-Private is kept as the key's home; it holds only the encrypted folder-list backup; the key checks and setup keep using it.)
- A directory moved in PikPak onto a place that already holds a different directory.

## Approaches

- **A. Keep rclone bisync; add a reconcile step before it (chosen by the owner).** Before each sync the app
  compares the trees, matches IDs and moves directories inside PikPak (`rclone moveto`, server-side). Then
  bisync runs once per *region* (below), each region skipping the regions nested in it. Keeps the tested
  machinery: holding folder, budgets, filters, safety stops, merge-first-sync. Cost: many kind switches in one
  tree mean many bisync sessions, and every move inside PikPak makes the affected region's next sync a merge.
- **B. Own sync engine driven by the IDs.** The app diffs every directory itself and calls rclone per file.
  Full control, no merge after moves, but a much bigger job that gives up bisync's conflict handling,
  interruption recovery and max-delete stop. Rejected: a sync bug on a 6 GiB free account costs data.
- **C. One sync for a whole mixed tree.** Not possible: an rclone crypt remote cannot switch encryption on and
  off partway down one sync.

## Design

### Words

- **Set-up folder:** a folder the owner added (a config entry). Has a kind: plain or encrypted.
- **Kind of any directory:** the kind of its nearest set-up ancestor (itself included).
- **Region:** a set-up folder plus everything under it, minus set-up folders of the *other* kind nested in it.
  A set-up folder nested in a set-up folder **of the same kind** is not a separate region: it is part of the
  outer one *(my call: same kind means same bytes in the same place, so a second sync would only duplicate
  work; it stays a config entry so it keeps its kind if the parent's kind is later changed)*.
- **Plain anchor of a directory:** its nearest ancestor (or itself) whose kind is plain, or the mirror root.

### Where things live in PikPak

- A directory at PC path `X:\p\q\r` lives at `PC-Mirror/X/p/q/r` with each segment transformed: a segment is
  written readable when the directory at that level is plain (or not inside any set-up folder), and encrypted
  (rclone crypt standard name encryption) when that directory is encrypted. File names follow the same rule.
  *(My call: drive letter as the first segment, matching today's `PC-Mirror/D/abc/xyz` shape and the
  folder-identity spec. Existing `Remote` values that differ are moved — see Migration.)*
- An encrypted region is synced through a crypt remote **rooted at its plain anchor** with
  `filename_encryption standard` and `directory_name_encryption true`, password and salt = the existing key
  (on-the-fly remote string or one named crypt remote per anchor; builder's choice). Because rclone encrypts
  each segment on its own and deterministically, an encrypted name is the same under any root: this is what
  makes moves free.
- `PC-Holding` stays the deleted-files root **for plain regions only**. **Encrypted regions get no PikPak
  holding** (owner's decision 2026-11-22, to be evaluated later): their bisync runs without `--backup-dir2`, so
  a file deleted on the PC goes to PikPak's own trash. Reason: checked 2026-11-22 with rclone v1.75.2, bisync
  refuses a `--backup-dir2` that is not on the same remote as path2 ("has to be on the same remote as
  destination"), and an encrypted region's remote is a crypt rooted at its parent folder, so the only possible
  holding place would be a hidden folder inside the owner's tree. `--backup-dir1` (`LocalHolding` on the PC)
  stays for every region. `private:_holding` is not migrated: its contents are left to expire (see Migration).
- **The crypt remote for a region** is the existing named remote `private` with its base overridden per call:
  `private,remote='<plain remote>:<PikPak path of the region's parent>':<encrypted leaf>`. Checked 2026-11-22:
  the key stays in the rclone config (never on a command line), and names encrypt the same as before. Code
  that splits a remote path at its first `:` must handle the quoted override.
- The rclone remote `private` (crypt over `PC-Private`) stays after migration; the key (password + salt) is the
  same key. (Owner decision 2026-11-25: PC-Private is kept as the key's home; it holds only the encrypted folder-list backup; the key checks and setup keep using it.)

### Region syncs and what each skips

One bisync session per region, through the plain remote (plain region) or the anchor's crypt remote
(encrypted region). Each region's filter excludes every nested region **on both sides**:

- **Plain region containing an encrypted region `A`:** exclude `A/**` (PC side) **and** `<enc(A)>/**` (PikPak
  side, computed with the key: rclone v1.75.2 has no `cryptencode`; use `rclone cryptdecode --reverse
  <crypt>: <name>`). Without the second rule bisync would download the
  gibberish folder onto the PC. The existing `--exclude-if-present .pikpak-encrypted.json` stays as the guard
  for encrypted folders whose configured path is stale.
- **Encrypted region containing a plain region `B`:** exclude `B/**`. On the PikPak side the crypt remote sees
  the readable name `B` as undecryptable and skips it ("Skipping undecryptable dir name", NOTICE). **Checked
  2026-11-22 with rclone v1.75.2 on local folders:** with `- B/**`, `--resync` and a normal run both leave `B`
  alone on both sides while the rest of the region syncs. **Without** the exclude, bisync uploads the PC's `B`
  a second time as an encrypted `<enc(B)>` folder next to the plain one, so the exclude is mandatory (a test
  pins it). Never use `--crypt-strict-names` for these sessions.
- Filter changes (a nested region added, removed or moved) already trigger a resync through the filter hash in
  state (`scripts/lib/Run.ps1`, sentinel/identity check). That path becomes routine, not rare.

Run order, budget, max-delete and notifications per session are unchanged; state keys stay as today (see
*Config*).

### ID files in every directory

- Every directory in a synced tree carries an ID file, hidden on the PC (re-set when missing), synced like any
  file and never excluded by global filters (test pins this). Encrypted directories have it encrypted like
  their other files.
- *(My call, revised 2026-11-22 while planning Part 2)* **One fixed file name, `.pikpak-id`, with the ID in
  its body** (`{"id":"<GUID>","kind":"pair|private","set":true|false}`, no paths). The first idea (ID in the
  file name) fails for encrypted directories: crypt encrypts the whole name, so `.pikpak-id.<GUID>` cannot be
  found by pattern without knowing the GUID. A fixed name has one constant encrypted spelling, so a single
  recursive listing can find every ID file, plain or encrypted (the same trick R11 uses for
  `.pikpak-encrypted.json`).
- **The index lives on the PC, not in PikPak listings.** After each successful region sync the app records,
  per directory ID, the PC path and which of its path segments were encrypted. A normal run compares the PC
  tree with this index and touches PikPak only for real moves, so it costs no extra PikPak requests. PikPak is
  searched (one recursive listing of ID files, then reading only the unknown ones) only when the PC holds an
  ID the index has never seen, such as after a reinstall or a restore on a new PC.
- The existing top markers (`.pikpak-sync.json`, `.pikpak-encrypted.json`) stay on set-up folders: they carry
  the kind and keep the folder-identity and backup/restore features working. A set-up folder therefore has
  both; the GUID in its ID file equals its config `Id`.
- IDs are created by the sync the first time it sees a directory without one.
- **The ID file records the directory's kind** (plain/encrypted, and whether set on it or inherited). When a
  tree is re-added, a directory whose ID file says it was set up as the other kind is restored as a set-up
  folder of that kind, never silently flipped (same rule as the folder-identity spec: the recorded kind wins).
  The add box lists these.
- **Duplicate IDs in ordinary subfolders (a copied folder)** *(my call)*: the copy that sits where the ID's
  PikPak place matches keeps the ID; the other copy and every directory under it get new IDs silently (a copy
  on the PC really is a second set of files, so it uploads as new). Only when neither copy matches its PikPak
  place does the owner get the same-ID box, **once for the top-most duplicated directory**, not one per
  subfolder. Set-up folders keep the existing same-ID box.
- Directories a region does not upload (excluded by its filters, nested regions, stopped folders) get no ID
  file from that region.

### Reconcile step (before the region syncs)

1. **List the PC tree** of each region (directories only, through rclone with the region's filter file, so
   global filters and nested regions are respected) and make sure each directory has its ID file.
2. **Fast path:** every PC directory's ID is in the index at its current path with the same encrypted
   segments → nothing to do, no PikPak request.
3. **For each PC directory whose expected PikPak place does not hold its ID:**
   - **ID found elsewhere in PikPak:** move that PikPak directory to the expected place (`rclone moveto`,
     server-side; with encrypted segments this is still a plain server-side move of the encrypted names).
     Parents are created as needed. Then mark every region whose contents changed for a merge sync.
   - **ID not found:** nothing to move; the region sync creates it and uploads.
   - **Expected place already holds a different ID:** never overwrite. Skip that directory's region this run,
     issue `folder-identity-mismatch` (existing kind), owner decides.
4. **Kind changed** (directory is now encrypted, its PikPak copy plain, or the reverse): not a move. The region
   sync uploads in the new kind. Kinds change only when the owner converts a folder on purpose, so the old
   copy is handled by the conversion (Part 4), not by reconcile, which leaves it alone.
   *(Clarified 2026-11-22.)*
5. **Case-only rename** (`photos` → `Photos`): moved through a temporary name, since PikPak may treat a
   case-only rename as a no-op.
6. **PikPak directory whose ID no PC directory carries:** left alone (it is either a deleted folder, handled
   by bisync's normal delete-to-holding, or data of a stopped folder that waits for a re-add).
7. Moves happen before any region sync of the run; a move failure skips the affected regions this run with an
   issue, nothing is deleted.

Moves made in a run are logged and shown in the run summary ("Moved 2 folders in PikPak to match your PC").

### Adding, stopping, re-adding

- **Add a folder:** allowed anywhere except a drive root, holding, or the app's own folders. All of today's
  overlap refusals go, replaced by the region rule. The add box shows the tree under it (from the marker scan)
  with each subfolder's resulting kind.
- **Stop a folder:** stops it and every folder under it (owner's decision). PikPak data stays where it is.
- **Stop means stop, also inside a parent that keeps syncing** (owner's decision). A stopped subfolder is kept
  as a config entry marked stopped; its parent's region excludes it on both sides (its PC path and its PikPak
  name), so it is neither uploaded in the parent's kind nor downloaded. Its PikPak copy stays in place.
- **A folder's kind never changes unless the owner changes it on purpose** (owner's decision). Stopping,
  starting, re-adding, moving or changing a parent's kind never flips a subfolder's kind: subfolders whose kind
  would otherwise change are recorded as set-up folders with their current kind first.
- **Start again:** a stopped folder has **Start sync** on its row; a parent has **Start sync for all
  subfolders**, which starts it and every stopped folder under it with their recorded kinds. The first sync of
  each is a merge that deletes nothing.
- **Re-add a stopped folder or subfolder, same place or another:** the reconcile step finds its directory IDs
  in PikPak and moves the copy into place. First sync is a merge that deletes nothing.

### Showing the tree

Home shows set-up folders as today, each expandable into its subtree: folder name, a plain/encrypted badge,
whether the kind is set on that folder or inherited, and its state: **syncing**, **paused** or **stopped**
(owner's requirement: stopped folders must be visible so they can be started again). Rows carry **Start
sync** / **Stop sync**, and a parent carries **Start sync for all subfolders**. *(My call: one level at a time, loaded on expand,
from the PC tree plus the ID index; PikPak names are shown decrypted.)* The exact layout is left to the builder,
following the current dark compact style.

### Config

*(My call, revised 2026-11-22 and told to the owner)* The config keeps its two lists: `Pairs` holds plain
set-up folders, `PrivatePaths` encrypted ones (one list would touch ~230 places for no visible gain). Each entry
gains `Stopped` ([bool]). A pair's `Remote` must equal the place derived from its `Local` (the validator
enforces it after migration; migration rewrites it). An encrypted entry's `Name` stays as its label and state
key, no longer a PikPak path. State keys stay as today (pair `Name`, `private:<Name>`).

- **Pause** *(my call)*: pausing a folder pauses its whole tree (as stop does). Pausing a nested folder keeps
  it excluded from its parent's region while paused, so the parent's sync never sees it as deleted.
- **Priority** applies to top-level set-up folders only; nested regions run right after their parent's region.
- **Backup** *(my call)*: keeps today's split. The readable backup file lists plain folders only; encrypted
  entries go in the encrypted backup file. Restore reads both lists back, now with the `Stopped` field.

### Migration (one time, on first start of the new version)

1. Check the key opens `PC-Private`. Without the key, encrypted migration waits and Home says so.
2. For each set-up folder: compute its new PikPak place; move its current PikPak directory there server-side
   (plain: `PC-Mirror/<Remote>` → derived path when different; encrypted: `PC-Private/<enc(Name)>` →
   `PC-Mirror/<plain anchor>/<enc(leaf)>`). Encrypted file names inside are unchanged, so no re-upload.
3. `private:_holding` (old encrypted holding) is not moved; it is deleted (that folder only) after the owner
   confirms in the migration box ("Deleted encrypted files kept until <newest date> will be removed").
4. Verify by listing every moved directory through its new remote and comparing counts and sizes with the
   pre-move listing.
5. Only when every check passes: `PC-Private` is kept, never deleted. Of files (at any depth) it must hold only
   the encrypted folder-list backup (`.pikpak-sync-encrypted.json`, under its encrypted name), which is never moved
   or deleted; empty folders left in it are removed (`rclone rmdirs --leave-root`). Any other file left (see
   *Unconnected encrypted folders*) stops the migration until the owner answers. (Owner decision 2026-11-25: PC-Private is kept as the key's home; it holds only the encrypted folder-list backup; the key checks and setup keep using it.)
6. Every migrated region's first sync is a merge.

Migration is resumable: each step records progress in state, and a run interrupted halfway continues from
the last confirmed move.

## Unconnected encrypted folders at migration

On 2026-11-22 the live `PC-Private` held three folders (`PrivateMock`, `FolderA`, `FolderB`), all connected to
PC folders, so migration moves everything. If a folder with no PC connection is found at migration time, the
app lists it by its real name and asks the owner: keep it (moved to `PC-Mirror/_unconnected/`, still
encrypted) or delete it. The migration finishes only after every such folder is answered; `PC-Private` itself
stays (see *Migration* step 5).

## Decisions added during the build (2026-11-22 to 2026-11-24)

The full lists with reasons are in `docs/superpowers/notes/2026-11-22-mirror-tree-part1-carryover.md` (R1–R13) and
`docs/superpowers/notes/2026-11-22-mirror-tree-part2-carryover.md` (R1–R17). The ones an owner would notice:

- **A folder moved into a folder whose sync will not run this time** (paused, skipped, or not selected) waits: the
  move inside PikPak is held back and the sync it came from is skipped (`move-deferred`) until both can sync. A
  folder moved into a paused folder therefore waits until resume instead of being re-uploaded. *(Controller's
  default; the owner may revisit.)*
- **Paused folders get their ID files on the PC** (nothing is uploaded), so moves into them are noticed.
- **Copied folders:** the copy at the recorded place keeps its IDs, the other gets new ones; when the app cannot
  tell, every folder tied to that copy waits and the owner gets one question per copied folder. When neither copy was
  ever synced, the first in sync order keeps the IDs.
- **A failed PikPak search, failed move or unsettled copy never leads to an upload as new:** those folders wait.
- **A set-up folder's recorded kind is never relabelled**; a plain set-up folder moved into an encrypted one is
  skipped with a warning.
- **IDs created on this PC are never searched for in PikPak**, and an ID searched once without result is not searched
  again, so normal runs make no extra PikPak requests.
- **A move marks the touched syncs for a careful first sync** (merge, deletes nothing) until one succeeds.
- **Removing (today's "Stop syncing") a plain folder nested in an encrypted one** leaves its marker, so the
  encrypted parent no longer syncs it — consistent with "stop means stop"; Part 4 makes it visible as a stopped
  entry with Start sync.
- **Folders whose PC path is longer than about 108 characters** fail to sync (rclone's listing file name hits the
  255-character limit); loud, no data loss. Part 4 adds a warning in the add box.
- **Merge gate (owner, 2026-11-24):** the branch is merged to `main` only after Part 3 is built and the live
  migration has succeeded.

## Left to the builder

- Exact ID file name and body; on-the-fly vs named crypt remotes; how the index is stored in state.
- Tree view layout and lazy loading.
- Splitting the work into stages (likely: config + regions; ID files + reconcile; migration; tree UI).
- Test layout, following the existing Pester suites; live tests with ≤1 MB files only.
