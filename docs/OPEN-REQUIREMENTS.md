# PikPak Sync: open requirements

As of 2026-11-16. The app is live on the free account; the branch `feat/sync-focus` (folder sync only, two-way
encrypted folders, hourly sync) is built and tested but **not merged yet**. See [HANDOFF.md](HANDOFF.md).

This list holds what is not built yet (R) and what is built but not yet confirmed on the live install (V).
When live checks or tests run, keep the files tiny (1 MB at most each), because the free account's quota is small.
Numbers are kept from earlier versions of this list; R4 and V5 no longer exist (they belonged to features that were removed).

## Not implemented

| # | Requirement | Why | Priority |
|---|---|---|---|
| R1 | **Full go-live on Premium.** Switch the commented-out pairs back on in `config\mirror.config.psd1` and set `DailyBudgetGB = 8` and `MonthlyBudgetGB = 230`. | Blocked: needs PikPak Premium (about 870 GB of data, 6 GiB free storage). | High, when Premium is available |
| R2 | **Storage-space check.** Before uploading, read free space (`rclone about`). Notify at about 90% full, and stop uploads before PikPak is full. | The app tracks the *transfer* limits but not *storage*. On 6 GiB, a full account makes every upload fail with a generic error. | High while on the free account |
| R3 | **Space held by trash and stubs.** Find out why "Used" stayed at 5.2 GiB after the 3.4 GiB test folder was deleted, then make the 30-day holding cleanup actually free space. | `--pikpak-use-trash=false` did not keep deleted files out of PikPak's trash listing. Hidden unfinished uploads may also hold space. Otherwise the holding cleanup frees nothing. | High while on the free account |
| R5 | **PikPak MCP** (optional), so Claude can look into PikPak directly. | Needs the MCP address from PikPak *Settings → Access & Integrations → MCP*. | Low |
| R6 | **Small deferred code issues.** These are listed in [dev-ledger.md](superpowers/notes/dev-ledger.md) as "minor (deferred)" and "parked". | None blocks use. All fail safe. | Low |

### Desktop app (not built)

| # | Requirement | Why | Priority |
|---|---|---|---|
| R7 | **"I deleted them on purpose" button** for the delete safety stop. | Repair (the "bring them back" part) is in the app. Deleting on purpose still means raising `MaxDeletePercent` for one sync (Settings, Advanced) and setting it back. | Medium |
| R12 | **Apply deletes once.** For a folder stopped by the delete safety stop (more than 10% would be deleted), a way to let that one sync carry out the deletes. Not built; waiting for the owner's decision. | The owner may delete many encrypted files in a second app. Today the only ways are Repair, which brings the files back, or raising the percentage in Settings, Advanced for one sync and setting it back. | Medium, waiting for the owner's decision |
| R8 | **Restoring encrypted files from the app.** | **Covered.** An encrypted folder is brought back with **Repair**, and files deleted from it are in **Get back a deleted file**. Still to confirm live: V12 to V14. | Done, pending live check |
| R9 | **Change account / sign out**, and **remove the app** from Settings. | Needs a safe way to change the rclone remotes and tasks. Use `rclone config` and README "Remove everything". | Low |
| R10 | **Setting up a second PC from the downloaded `.exe`.** | The single-file release (GitHub Actions builds `PikPak-Sync-v<version>-windows-x64.exe`; scripts are built into it and unpack to `%LOCALAPPDATA%\PikPakSync`) is built and checked on this PC only. A real first run on another PC is untested and needs a spare account or a VM. | Low |
| R11 | **Linux and macOS.** | The engine is Windows PowerShell 5.1 only. | Low |

(R2, the storage-full check, also belongs here: the app cannot warn about a full account either.)

## Built, not yet confirmed live

"Built" means the automated tests cover it. "Confirmed" means it was seen working on this PC with the real PikPak
account. The checks V10 to V23 need the branch merged to `main` and the app built there first (HANDOFF.md, "After
you merge to main").

| # | Check | How to confirm |
|---|---|---|
| V1 | The scheduled sync runs by itself | Look at `Get-Status.ps1` a day later: `LastSuccess` is recent. (V10 replaces the old nightly wording.) |
| V2 | Log off and on again: a sync starts about 15 min later | Log off and on, then check `Get-Status.ps1` after 20 min |
| V3 | Each notification fires once per change; a lasting problem notifies once a day at most | Wait until a problem happens; the automated tests cover the logic. See also V12. |
| V4 | On the live install: PikPak-side delete, edit, rename, conflict | 1 KB files in `Documents`. All passed on the Part 3 test setup |
| V6 | Upload from the PikPak phone app arrives on the PC | Upload a small photo into `PC-Mirror/C-Users/Documents` from the app, then sync |
| V7 | Restoring on a new PC with the saved password and salt | Follow [RECOVERY.md](RECOVERY.md) on a second PC or a VM |
| V8 | Daily limit stop on the live config (1 GB a day) | See V11 |
| V9 | The desktop app on the live install (after the merge) | Run the checklist "After you merge to main" in [HANDOFF.md](HANDOFF.md) |
| V10 | **Hourly schedule.** After the merge, the task `PikPakMirror-Sync` is registered with the hourly trigger and runs by itself. | `(Get-ScheduledTask PikPakMirror-Sync).Triggers | Format-List *` shows a trigger with `Repetition` and an `Interval` of `PT1H` (every 1 hour); after a full hour `Get-Status.ps1` shows a newer `LastRun`, with nobody pressing Sync now |
| V11 | **Daily limit stop.** When today's limit (1 GB) is used up, the next syncs of the day pause quietly and continue the next day. | Use a test folder with more than the limit (or set `DailyBudgetGB` low for a moment). Home says "Today's transfer limit is reached", no notification appears, the log says "today's transfer budget is used up", and the next day it carries on |
| V12 | **Notify once.** The same unsolved problem notifies once, not at every sync. | Make a problem (for example a folder whose path is missing), run two syncs: one notification, the second sync only writes "Notify (already shown today)" to the log |
| V13 | **Encrypted folder, two-way, on the live install**, including a delete made directly in PikPak by another app. | New small encrypted folder: PikPak shows only scrambled names; delete a scrambled file in `PikPak/PC-Private/` (the way a second app would); after the next sync it is gone from the PC and listed in **Get back a deleted file**; restore it, and the next sync uploads it |
| V14 | **Repair of an emptied encrypted folder.** | Empty the encrypted test folder on the PC, run a sync (it stops with "the PC folder is empty"), press **Repair**: the files come back and nothing is deleted in PikPak |
| V15 | **The one-time cleanup on this PC.** The old drives are stopped, the task `PikPakMirror-Mount` and the right-click menu entry are gone, the sync task has the new schedule. | Start the app once (or run `Install.ps1`). `Get-ScheduledTask PikPakMirror-Mount` finds nothing, `P:` and `Q:` are gone from Explorer, no right-click **Offload** entry, and today's log lists what the cleanup did |
| V16 | **The old autostart entry moves.** An old "PikPak Backup" start-with-Windows entry becomes "PikPak Sync". | After the first start of the new app, **Settings** shows "Start PikPak Sync when I sign in to Windows" switched on (if it was on before); the log says "autostart migration: moved the old PikPak Backup entry to PikPak Sync" |
| V17 | **First two-way run of the existing encrypted folder** (`PrivateMock`, which until now was uploaded one-way). | The first run after the merge is a merge of both sides: nothing changes on either side, and the folder shows **Up to date** |
| V18 | **A synced folder, two-way, on the live install** with a file deleted on the PC. | The deleted file is in **Get back a deleted file** and restores |
| V19 | **Pause and resume a folder.** | Pause a test folder (under 1 MB) on Home: it turns grey with **Resume**; add a file on the PC and run a sync: the file is not uploaded and nothing is reported. **Resume**, sync: the file goes up, and it was a normal sync, not a merge |
| V20 | **Move an encrypted folder and Locate it.** | Move a small encrypted test folder (under 1 MB) to another place in Explorer: Home shows **Folder not found** and **Locate...**. Pick the new place and confirm: the first sync is a merge and the transferred bytes in the log are about zero (nothing re-uploaded) |
| V21 | **A copied folder (same-ID box).** | Copy a small test folder (under 1 MB) in Explorer and add the copy: the same-ID box appears. **Give a new ID** adds it as its own folder; the original is unchanged |
| V22 | **Stop syncing an encrypted folder, then reconnect it.** | Use a small encrypted test folder (under 1 MB): **Stop sync**, then **Remove from list** on its row. **Settings**, **Encrypted folders in PikPak**, **Show**: it says **Not connected**. **Reconnect...** to an empty folder: the files download and the folder is back on Home with its old name |
| V23 | **Delete a not-connected folder from PikPak.** | **Stop sync** and **Remove from list** on a small encrypted test folder (under 1 MB), then **Delete from PikPak** in the same list and confirm: it is gone from the list and in PikPak's trash; the other encrypted folders and `_holding` are untouched |
| V24 | **Remove encryption from a folder inside a synced folder.** | Use a small encrypted test folder (under 1 MB) inside a synced folder: **Remove encryption** on its row. After the job, its `.pikpak-encrypted.json` is gone on the PC and, after the next sync of the synced folder, the files appear readable in PikPak under that synced folder |
| V25 | **Restore on a fresh install (folder list backup).** | On a spare Windows user or after clearing `%LOCALAPPDATA%\PikPakSync`, run setup and sign in: there is no list to confirm, your folders are restored at once and the last screen says "Restored N folders from your backup"; missing folders on a connected drive are created empty, and one on a drive that is not connected waits on Home ("Drive not connected"); with **I don't have my key**, a synced folder holding an encrypted folder is paused; with the key (password + salt), the encrypted folders come back and the first syncs are merges that download, never delete |
| V26 | **Enter the recovery key later.** | After a restore with the key skipped: **Settings**, **Encrypted folders**, **Enter recovery key...**, then **Restore**: the encrypted folders are added and the synced folders paused for the key resume |
| V27 | **Stop sync and Start sync.** | Use a small synced test folder (under 1 MB) with a file in it: **Stop sync** on its row and confirm: it stays on Home, greyed, **Stopped**. Delete the file on the PC and add another one, then run a sync: nothing changes in PikPak (the old file is still there, the new one is not). **Start sync**, sync: the deleted file comes back from PikPak and the new one goes up (a merge, nothing deleted). Try the same with a folder inside it set up on its own: **Start sync** starts only the outer one, **Start sync for all subfolders** starts both |
| V28 | **The folder tree on Home.** | Use a small synced test folder (under 1 MB) with a subfolder that is not set up on its own, holding one tiny file. On Home, click the folder: the subfolder is listed with no tag and **Included in** the folder's name. **Stop sync** on the subfolder and confirm: it gets its own row, **Stopped**. Run a sync: PikPak is unchanged for it (change the file on the PC, add another one: neither goes up), and the outer folder still syncs. **Start sync**, sync: a merge (the old state is kept, nothing deleted). The look is checked in V29 |
| V29 | **The look of the folder list (owner).** | L1 one level at a time, no triangles; L2 the path bar: names go back, arrows list the folders at that level, the open folder's tag; L3 one-line rows, a triangle to resume or start a folder, and a second line only for a problem; L4 the tag on top-level folders and where the kind changes, the PikPak name on hover; L5 a set-up subfolder keeps its menu and buttons; L6 plain text for normal states, pills for the others, details on hover and with Tab; L7 "N problems inside", its popup and **Show**; L8 the lines under a level ("No folders inside.", "N more folders are not shown.", the gave-up and unreadable lines, **Try again**); L9 the Stop sync box wording and the done line; L10 the filter, and a menu, popup or dropdown open during a refresh: nothing jumps |
| V30 | **Make encrypted, the new order (Part 4d).** | Use a small synced test folder (under 1 MB) with a set-up folder inside it (also under 1 MB, with a file in each). **Make encrypted** on its row and confirm. After the notification: PikPak shows the new encrypted copy (scrambled names), the inner folder is kept (moved, not uploaded again: its transferred bytes in the log are about zero), the old copy is in PikPak's trash, and the folder shows **Up to date** on Home. The log names the folder only by its ID |
| V31 | **Remove encryption on a subfolder of an encrypted folder.** | Use a small encrypted test folder (under 1 MB) with a subfolder (not set up) holding a tiny file. Open the folder on Home, **...** on the subfolder, **Remove encryption**, confirm. After the notification: the subfolder has its own row, **Plain**, and its file is readable in PikPak under the encrypted folder's place; the rest of the encrypted folder is unchanged; the old encrypted copy of the subfolder is in PikPak's trash |
| V32 | **The box with too little free space (a check only, change nothing).** | With PikPak almost full (or a folder bigger than PikPak's free space minus 128 MB), open **Make encrypted** on a synced folder: the box says how much is free and how much the change needs, and its button stays off. Close the box: nothing was changed. (This also covers a full account.) |
| V33 | **The days line for a big folder.** | With a small test folder (under 1 MB) and `DailyBudgetGB` set very low for a moment (as in V11), open **Make encrypted** (and cancel): the box says "about N days at your limit", and N matches the size divided by `DailyBudgetGB`, rounded up. The size says "more than" when the folder was too big to measure in 20 seconds (only a large folder shows that; do not make one for this check) |
| V34 | **Make encrypted on a subfolder row.** | Use a small synced test folder (under 1 MB) with a plain subfolder that is not set up on its own: **...** on the subfolder, **Make encrypted**, confirm. The subfolder gets its own row, **Encrypted**, its files are encrypted in PikPak, and the plain copy is in PikPak's trash. **Make encrypted** is off on a subfolder inside a stopped folder, with the reason on hover |
| V35 | **The pending line after a budget-cut change.** | With a small test folder (under 1 MB) and `DailyBudgetGB` set very low for a moment (as in V11), make the folder encrypted: until the upload is complete, hovering its state says "Its old copy in PikPak is deleted once the new copy is complete and checked." The old copy stays in PikPak until the upload is complete; when it is, the old copy goes to PikPak's trash, a notification says so, and the text disappears |
| V36 | **Sync Activity during a 100 to 200 GB comparison and transfer.** | Open the panel during an authorized large sync. Check that comparison remains indeterminate, active files show measured progress, and the Uploaded tab agrees with completed PikPak uploads. |
| V39 | **In-app update (owner).** Use a virtual machine or another PC, and a spare PikPak account. Never the live PC or your own PikPak account, not even with a second Windows account: the scheduled tasks and the folder list backup in PikPak are shared. Sync only a test PikPak folder under 1 MB. Two releases that have the updater (0.4.0 has none) are enough. On 2026-12-30 the owner updated 0.5.0 to 0.5.1 on the live PC and it worked. | Update while a sync runs (it waits); see whether SmartScreen asks about the new exe. Check that the old process is gone and the app opens again by itself. From 0.5.2 on, `.old.exe` and `.download` are both gone shortly after the new version opens. |
| V40 | **Folder change list and the hidden window (owner).** Runs the real app and its PikPak account, so it needs the owner's permission. Use local test folders of 1 MB or less. During a sync, add five changes on Home, close the window to the tray for at least ten minutes including the end of the sync, then open it. | **Done, 2027-01-02.** Passed in the real app, a dev build of this branch, with the installed 0.6.1 engine, on test folders under 1 MB: five changes waited during a sync and ran in order with the window hidden for 11 minutes; the first started 53 seconds after the first sync ended, after two short automatic syncs in between. Not covered: the Windows folder picker (paths were supplied directly) and a run with the newer engine. |
| V41 | **Quit with folder changes (owner).** Runs the real app and its PikPak account, so it needs the owner's permission. Use local test folders of 1 MB or less. Quit from the tray with only waiting changes: it closes at once and the next start has an empty list. Quit during **Stop sync**: the tray tooltip says "Finishing a folder change, then closing", then it closes. Repeat and open the app before the running change ends: it stays open and the dropped waiting changes don't come back. | **Done, 2027-01-02.** Passed in the real app, a dev build of this branch, with the installed 0.6.1 engine, on test folders under 1 MB: with only waiting changes the app closed in about 0.5 s and the next start had an empty list; during **Stop sync** with delete the tooltip showed, the delete finished and the app closed; opening the app before the change ended kept it open, and the dropped change didn't come back. Not covered: the Windows folder picker (paths were supplied directly) and a run with the newer engine. |

### Targeted first sync owner checks

Both checks are **not run**. Automated local fixtures cover the scoped engine path.

- **V37 Local desktop check.** Use disposable fixtures under 1 MB with an active same-kind parent and an untouched
  sibling. Save **Add folder** on one child and **Start sync** on another child stopped by its own flag. For each,
  check that Sync Activity names only the child region and that the expected test files reach both sides. Check the
  parent's comparison listings and the sibling before and after each immediate run. On the next **Sync now**, check
  that the parent rebuilds its listings for the Add with both children excluded.
- **V38 Live desktop check.** With explicit owner approval, repeat V37 in a disposable PikPak test tree under 1 MB.
  Include one same-name, different-size file on both sides of the stopped child and verify that Start keeps both
  versions. Check the sibling's files and the parent listing files after each immediate run.

Open follow-ups for this feature are guarding other kinds of resync, a bounded PikPak lookup for unresolved IDs,
computing places and excludes only for immediate targets, and deciding whether Resume should launch an immediate
first merge for eligible pending regions. See [the implementation plan](superpowers/plans/2026-12-02-targeted-add-start-sync.md#92-necessary-work-vs-follow-up).

## Known limits (accepted, not planned)

- **Targeted sync owner checks.** Measure local inventory coverage under the installed, non-elevated account. Verify that manually selecting the region of a known PikPak-only edit brings it down, while an unrelated cloud edit waits for a full check.
- **Performance gates.** NTFS journal support requires the read-only feasibility probe on every synced volume under the installed account. A shorter reconcile walk requires owner measurements of `listMs` against `runMs` and verification of move safety. The watcher uses the metadata inventory and the sync engine still reconciles every region.

- PikPak reports no file times. When a file was changed on both sides, the PC's version keeps the name and the other one is saved as `.conflict1`.
- An edit made in PikPak that keeps the exact same file size is not detected.
- A new file is safe in PikPak only after the sync that uploaded it (usually 5 to 20 minutes with the watch task, up to the sync interval otherwise). Home shows folders with **Changes waiting**; it counts folders, not files.
- An upload killed by a power cut can leave a hidden stub that blocks that one file name in PikPak, and PikPak does not clear it by itself. The fix is to rename the file on the PC (README "Stuck uploads").
- Files deleted in PikPak are kept 30 days on this PC only; they are lost with its disk. For encrypted folders those PC-side copies are readable, not encrypted.
- `D:\PrivateMock` is mock data. Replace it with real files you want encrypted, then confirm again (the app does this when you add the folder).

## Follow-ups from the folder list backup review (small, not planned)

- After a skipped key, ticking a new encrypted folder on *Choose folders* stops setup at the Recovery key step (safe, but a dead end); hide the encrypted option or reuse the key there.
- The restore screen's "Contains encrypted folders" note can under-warn compared with the engine's pause rule; the Done screen can say "about 0 B" while sizes are still loading; the backup date is shown in UTC.
- **Check again** in Settings also re-confirms the encrypted folder paths after a hand edit of the config.
- Errors other than rclone failures in the backup upload are logged with their full text (local log only).
- Missing tests: a key password containing a double quote, an existing remote whose listing fails, a failed ID-file read, a mixed `private.restore` batch, a `%USERPROFILE%` path through the whole restore.
- Without a backup file (folders rebuilt from ID files), synced folders are restored unpaused; an encrypted folder copied back without its `.pikpak-encrypted.json` would upload readable. Documented in `docs/RECOVERY.md`.
