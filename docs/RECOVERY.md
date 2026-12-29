# Recovery: getting everything back on a new or reinstalled PC

Read this when the PC died or Windows was reinstalled. Nothing here deletes anything in PikPak.

## What you need

| Item | Needed for | Where it should be |
|---|---|---|
| PikPak **email + password** | everything | your password manager |
| Crypt **password** (`password`) and **salt** (`password2`), both 32 characters | the **encrypted folders** only | your password manager **and** on paper, saved when `Install.ps1` showed them with "SAVE THESE NOW" |
| This project folder (`pikpak-mirror`) | the easy way below | a copy off this PC (USB stick, private Git repository, ...). It contains no secrets. |

**Setups made by the app use a single recovery key** instead of a password and a salt. In **Settings**,
**Show recovery key** shows it, and you can save it as a file, print it or copy it. Keep it in your password
manager **and** on paper, like the pair.

| Your setup | What you saved |
|---|---|
| Made by the app (a fresh PC) | One **recovery key** |
| This PC's existing encrypted storage (made with `Install.ps1`) | The **password and salt** pair. **Settings, Show recovery key** shows both. |

**Without the crypt password and salt (or the recovery key) the encrypted folders cannot be opened by anyone,
ever.** Keep it somewhere other than this PC. The synced folders (readable in `PC-Mirror`, and `PC-Holding`) only
need the PikPak login.

If the old Windows disk is still readable, its `C:\Users\<you>\AppData\Roaming\rclone\rclone.conf` also holds
both keys, in obscured form: `rclone config show private` on a PC using that file, and `rclone reveal <value>`
turns an obscured value back into the original. Treat that file as a secret.

## 1. Install and sign in on the new PC

1. Copy the project folder to the new PC (for example `G:\pikpak-mirror`). Open `config\mirror.config.psd1` and
   check it. A folder's place in PikPak follows its path, drive letter first (`D:\Music` is `PC-Mirror/D/Music`),
   so give the drives the same letters as before if you can (Windows **Disk Management**, *Change Drive Letter
   and Paths*). Otherwise `E:\Music` is a new, empty place in PikPak: restore those folders with the command way
   in step 2 first. If a drive letter changed, also fix `LocalHolding` and `StateDir`.
2. In PowerShell, in the project folder:
   `powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Install.ps1`
   - enter the PikPak email and password;
   - for the encrypted remote choose **a)** and enter the **saved password and salt**, each twice.
     With a single recovery key from the app: type the key as the password, then press **Enter twice** for the
     salt (it stays empty). If PikPak already holds encrypted data and nothing decrypts with what you typed, the
     installer says so, removes the remote, and you can try again.

   The sync task is registered **switched off**, so nothing can touch your cloud copy while you restore.
   (The app does the same in its setup: start it, sign in, and enter the recovery key when it asks. See the
   easy way in step 2: the app also restores your folder list by itself.)
3. Check the key: `rclone lsf private:` should list `.pikpak-sync-encrypted.json` (the encrypted backup of your
   folder list; `PikPak/PC-Private` holds nothing else). With a wrong key it lists nothing (rclone only prints a
   NOTICE that it skipped an undecryptable name). Your encrypted folders themselves are in `PikPak/PC-Mirror`,
   see step 2.

## 2. Bring the folders back

**The easy way: restore from the folder list backup.** The app saves your folder list to PikPak by itself, every
time you change it. A new install reads it back by itself: sign in, enter the key if it asks, and your folders
come back. There is no list to confirm.

1. Start the app and sign in with your PikPak email and password.
2. If PikPak holds encrypted folders and this PC's rclone has no key that opens them, the app asks for your
   **recovery key**. Type the 30-character key, with or without spaces. If your encrypted storage came from
   `Install.ps1`, click **My key is a password and a salt** and type the saved password and salt instead. The app
   checks the key against your encrypted data in PikPak: a wrong key is refused, and nothing is changed. **I don't have
   my key** skips this step (see below).
   If this PC already has a `private` remote that opens your encrypted folders, setup uses it without asking.
   If this PC's rclone already has a different key that doesn't open your data, setup refuses and says to remove
   it with `rclone config` first. Setup never deletes an existing `private` remote.
3. When PikPak holds the backup with folders, the app restores it straight away: every folder at its old place,
   plus the settings and filters. A folder that is missing on a connected drive is created empty, so its first
   sync brings it down from PikPak. The first sync of each folder is a **merge**: it only adds what is missing on
   either side and deletes nothing. Downloads count against the PikPak limits
   ([user guide](README.md#limits-and-notifications)); a big folder takes several days and continues by itself.
   A holding or state folder on a drive this PC doesn't have goes back to its default place.
   If a folder can't be restored by itself (the backup has no place for it on this PC, or another folder has the
   same name), the app first shows the list *Found your folders in PikPak* with a tick for each folder: choose a
   place for it or untick the other one, then press **Restore**. Nothing is left out without your choice.
4. The last setup screen says "Restored N folders from your backup of <date>." with a line for each of these,
   when it applies:
   - **Waiting for a drive**: the folder's drive is not connected on this PC. The folder is restored at its old
     path and waits on Home ("Drive not connected"). Connect the drive and it carries on.
   - **Paused until you enter your recovery key**: see below.
   - Problems, if any step failed.

   A path written as `C:\Users\<old>\...` moves to the new profile by itself when that old profile folder doesn't
   exist on this PC. Paths written with `%USERPROFILE%` stay as they are and simply work.

While the app looks for the backup and restores it, **Set up from scratch instead** skips the restore and goes to
the normal *Choose folders* screen, where you pick your folders yourself. The old list in PikPak is replaced at
the first save. Your folders in PikPak stay.

If you set up from scratch and your PikPak still holds folders from an older version of PikPak Sync (synced
folders kept under their old places, or encrypted folders in `PC-Private`), *Choose folders* asks before it goes
on: **PikPak holds folders from an older version**. A new setup doesn't use those folders. The folders you choose
upload again as new copies next to them and take up your PikPak space twice. To keep using the old folders, press
**Go back**, return to *Sign in* and restore your folders instead. **Set up anyway** carries on with a new setup.
If PikPak can't be checked (no connection), the same question appears in other words.

What the backup holds, and what it does not:

- It holds the folder list and the settings (schedule, budgets, filters). It never holds your password or your
  recovery key.
- It does not hold the **names or paths of encrypted folders** in readable form. They are saved in a second file
  that PikPak stores encrypted, so only your key opens it.
- It does not hold sync history, logs or the holding folders.
- No backup in PikPak (for example, it was never uploaded)? The app finds your synced folders from the ID files in
  your PikPak folders and shows them as a list with ticks, as before. Untick what you don't want, use
  **Choose place...** for a folder whose drive is missing, and click **Restore**. Your settings are then the
  defaults. When every folder found is already where the folder tree puts it (and `PC-Private` holds no folder),
  the restore keeps that layout; otherwise Home offers **Reorganise...** afterwards.
  Encrypted folders are found the same way once you enter your recovery key: the app finds each one from its ID
  file (`.pikpak-encrypted.json`) at its place in the tree and lists it with the others. Encrypted folders that the
  reorganisation kept in `PC-Mirror/_unconnected` are not listed: after setup, bring each one back with
  **Settings**, **Encryption**, **Show**, **Reconnect**.

**If you skipped the recovery key.** When the folder list backup was found, a synced folder that holds an
encrypted folder (for example `D:\Documents` with `D:\Documents\Private` inside) is restored **paused**, so it
cannot upload the private files readable. This happens whenever none of its encrypted folders came back inside
it: the key was skipped or the encrypted folder could not be restored. The last setup screen lists it under
"Paused until you enter your recovery key". Afterwards, **Settings** shows
"Some folders are paused until their encrypted folders are back" with **Check again**.

Without the backup (folders found from their ID files), the app cannot know which synced folders hold encrypted
ones, so they are restored **unpaused**. An encrypted folder that comes back with its ID file
(`.pikpak-encrypted.json`) is still left out of its synced folder, but check any folders copied from an old disk
before the first sync.

To resume a paused folder:

1. Go to **Settings**, **Encryption**, and click **Enter recovery key...**. The box takes the same two
   forms of the key.
2. Restore the encrypted folders it offers. If there is no list, add each encrypted folder again at its old
   path with **Add an encrypted folder** on Home (its place in PikPak follows its path, so it finds its copy).
3. Click **Check again**. The paused folders resume once their encrypted folders are back.

**The fallback: add the folders again, then repair.** Use this when the restore is not available (for
example, you set up with the command-line install), or when you want a different layout. It works for both kinds
of folder.

1. Add each folder again **at the place you want it** on the new PC. In the app: **Add a folder** on Home for a
   synced folder, **Add an encrypted folder** on Home for an encrypted one. The manual
   way: add the lines to `Pairs` and `PrivatePaths` in the config (see [README.md](README.md)), and for the
   encrypted ones run `powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Confirm-PrivatePaths.ps1` and type `YES`.
   - Add each folder **at the same path as before**. Its place in PikPak follows its path: `D:\Music` is
     `PC-Mirror/D/Music`, `C:\Users\<you>\Pictures` is `PC-Mirror/C/Users/<you>/Pictures`, and the encrypted
     `D:\Personal` is `PC-Mirror/D/<scrambled Personal>`. In the config, a synced folder's `Remote` is that path
     with the drive letter first and `/` between folders (`D/Music`); any other value is refused. The config
     also needs the line `Layout = 'tree'`.
   - An encrypted folder's `Name` is only its label; the PC folder's own name must be the same as before (the
     scrambled name in PikPak is made from it).
   - Want a folder at another path? Add it at its old path first and let it sync. Then move it in Explorer and
     use **Locate...** on Home: it is moved inside PikPak, not uploaded again.
   - The app recognises a folder you add again by its ID file (`.pikpak-sync.json` or `.pikpak-encrypted.json`),
     so a folder restored with its files keeps its identity.
   - A folder you add by hand in the config (no `Id` line) gets its ID when the app starts: the ID in its ID file
     on the PC; without one, the ID in the ID file of its folder in PikPak (so it matches its PikPak copy and the
     first sync is not stopped); without either, a new one. If PikPak can't be reached at that moment, that folder
     gets no ID yet and the app tries again the next time it starts. **Reconnect** in the add box also takes the
     ID of the ID file in PikPak.
2. Switch syncing on (`powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Install.ps1 -EnableSchedule`, or **Settings** in the
   app) or run one sync by hand: `powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Invoke-Sync.ps1`.
   The first sync of a folder is a **merge** of both sides. It only adds what is missing on either side and
   deletes nothing.
3. If a folder stops with a message that the PC folder is empty, press **Repair** on it in the app (Home), or type
   `powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Invoke-Sync.ps1 -Resync "<Name>"` (for an encrypted folder:
   `-Resync "private:<Name>"`). Repair merges both sides, so everything in PikPak is downloaded to the empty PC
   folder. Nothing is deleted.
4. Downloads count against the PikPak limits ([user guide](README.md#limits-and-notifications)). A big folder
   takes several days. It continues at every sync by itself.

**The command way: copy with rclone.** Useful for one folder, or when you want the files now.

For a synced folder: `PikPak/PC-Mirror` holds the same tree as the PC, the drive letter first (`D:\Music` is
`PC-Mirror/D/Music`, `C:\Users\<you>\Pictures` is `PC-Mirror/C/Users/<you>/Pictures`):

```
rclone copy "pikpak:PC-Mirror/D/Music" "D:\Music" --progress
rclone copy "pikpak:PC-Mirror/C/Users/<you>/Pictures" "C:\Users\<you>\Pictures" --progress
```

If a synced folder holds an encrypted folder, its place holds that encrypted folder too, as a folder with a
scrambled name. A plain `copy` would download it as scrambled files: leave it out with `--exclude`. The
scrambled name of a folder name comes from `rclone cryptdecode --reverse private: <name>` (it prints the name, a
tab, then the scrambled name; nothing is read from PikPak). For example, for `D:\Music\Personal`:

```
rclone cryptdecode --reverse private: Personal
rclone copy "pikpak:PC-Mirror/D/Music" "D:\Music" --exclude "/<scrambled name>/**" --progress
```

For an encrypted folder deeper down, write its path inside the folder: `--exclude "/Live/<scrambled name>/**"`
for `D:\Music\Live\Personal`. Use one `--exclude` per encrypted folder.

For an encrypted folder, use the `private` remote with its starting point moved to the place of the folder
**above** it, then the encrypted folder's own (readable) name. rclone scrambles that name itself, and the key
stays in rclone's config:

```
rclone copy "private,remote='pikpak:PC-Mirror/D':Personal" "D:\Personal" --progress
rclone copy "private,remote='pikpak:PC-Mirror/C/Users/<you>/My Files':Personal" "C:\Users\<you>\My Files\Personal" --progress
```

Keep the single quotes inside the double quotes exactly as shown.

- Everything inside an encrypted folder comes back readable, except a **synced folder inside it**: its name is
  readable in PikPak, so this command skips it (rclone prints "Skipping undecryptable dir name"). Copy it
  separately with `pikpak:`, writing the encrypted folder's part of the path with its scrambled name:
  `rclone copy "pikpak:PC-Mirror/D/<scrambled Personal>/Shared" "D:\Personal\Shared" --progress` (get
  `<scrambled Personal>` with `cryptdecode --reverse` as above). An encrypted folder inside that synced folder is
  left out with `--exclude` as above, and copied with the `private` form, that place as its starting point: `rclone copy "private,remote='pikpak:PC-Mirror/D/<scrambled Personal>/Shared':Locked" "D:\Personal\Shared\Locked" --progress`.
- Encrypted folders that were in PikPak but on no PC when it was reorganised are in `PC-Mirror/_unconnected`, if
  you chose to keep them. List them with `rclone lsf "private,remote='pikpak:PC-Mirror/_unconnected':"` and copy
  one with `rclone copy "private,remote='pikpak:PC-Mirror/_unconnected':<name>" "D:\Restore\<name>" --progress`.
- `copy` never deletes anything. You can stop with Ctrl+C and run the same command again; it skips what is
  already there.
- Downloads count against PikPak's monthly app quota (about 1 TB/month on Premium). For very large restores add
  `--max-transfer 200G` and continue the next day, or copy the most important folders first.
- Small files named `RCLONE_TEST` and `.pikpak-id` (and `.pikpak-sync.json` / `.pikpak-encrypted.json`) come
  along. They are part of the sync; leave them.
- After a `copy`, add the folder in the app (or the config) as in the normal way above. The first sync merges.
  Files you restored with `rclone copy` keep their dates, so they are not uploaded again.

## 3. Recently deleted or overwritten files

Files that the sync deleted or replaced in the last 30 days are kept by date. In the app: **Get back a deleted
file**. By hand:

```
rclone lsf pikpak:PC-Holding                       # list the dates
rclone copy "pikpak:PC-Holding/2026-10-20/Music" "D:\Restore\Music 2026-10-20" --progress
```

- `pikpak:PC-Holding` holds files of synced folders that were deleted or replaced **on the PC**
  (`PC-Holding/<date>/<folder Name>/...`).
- Files of encrypted folders deleted **on the PC** have no dated folder: they went to PikPak's trash, under
  their scrambled names. Restore them from the trash in the PikPak app, back into their scrambled folder, while
  PikPak still keeps them; the next sync brings them back to the PC.
- Files deleted or replaced **in PikPak** are kept on the old PC, in `LocalHolding` (`D:\.pikpak-holding\<date>\...`,
  for encrypted folders `D:\.pikpak-holding\<date>\_private\<Name>\...`). **They are lost with the disk.** If the
  old disk is still readable, copy from it with Explorer.

## 4. Check, then switch the schedule on

1. Run `powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Get-Status.ps1`. Every folder should show `LastExit 0`.
2. `powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Install.ps1 -EnableSchedule` to switch the hourly sync on (if you have not yet).

## A folder waits for a move

When you move or rename a folder on the PC (or change a folder's kind with folders set up inside it), the sync moves
its copy inside PikPak to match, before anything is uploaded. While it does, a folder can sit for a while under a
temporary name: its own name followed by `.pikpak-move-` and eight letters or digits (for an encrypted folder the whole
name is scrambled, so you will not read this ending). It happens when two folders swap places or when a target place
is not free yet. The app puts the folder at its place as soon as that place is free.

What you see: a folder on Home that does not sync, with "Some folders could not be moved in PikPak yet; ... will sync
after they are." Nothing is lost and nothing is deleted while a folder waits; the sync leaves that region alone so it
does not delete the folder at the temporary name.

What to do:

1. Run a sync again (or wait for the next one). Most waits end by themselves.
2. If the folder keeps waiting, look in PikPak at the folder's place (its PC path under `PC-Mirror`, drive letter
   first). Look for a folder with a `.pikpak-move-` ending next to where the folder should be, and for something that
   already sits at the place it should go to (that is what blocks the move).
3. Sort it out by hand in PikPak: **delete** the temporary folder if you do not need it, or **move** (rename) it to
   its real place if that place is free. Do not delete the blocking folder at the real place unless you know what it
   is.
4. Run a sync. The app looks the temporary place up in PikPak: if it is gone, the waiting entry is dropped and the
   folder syncs again; the next sync after that continues as normal.

## An old copy was not deleted

After a change between synced and encrypted (README, *Changing a folder between synced and encrypted*) the old copy of
the folder in PikPak is deleted only when the new copy is complete and checked. Where the old copy is, the
notification and the change box said: for a synced folder `PikPak/PC-Mirror/<its place>`, for an encrypted folder the
same place with a scrambled name. What to do depends on why it was not deleted.

**Safe to delete by hand** (once the new copy is synced, see below), when the notification or the change box says:

- you unticked **Delete the old copy from PikPak**, or the folder had no ID yet (the box could not offer it);
- its marker or ID file could not be written: fix that file first (the notification names it) and let the new copy
  sync, then delete the old copy;
- the old sync state could not be cleared: the new copy is uploaded from the next sync on; wait for it;
- the folder is no longer set up (you removed it before its old copy went): delete the old copy if you don't need it.

**Do not delete it** when the notification says *a folder you sync is inside it or uses its place, or it holds another
folder's ID file*. The app found, inside the old copy or at its place, the PikPak copy of a folder you still have set up
(a stopped folder counts too), or the ID file at the top of the old copy belongs to another folder. Deleting it by hand
would delete that folder's copy as well. Do not delete it: first check in PikPak which folder you sync is inside it, and
move that folder's copy out of it, or remove that folder from the app. Stopping that folder is not enough: its copy stays
inside. Delete the old copy only once nothing you have set up (stopped folders included) is inside it or uses its place;
when the ID file at its top is another folder's, leave it alone. The app does not try this old copy again.

The change's own notification can also end with *was not deleted (a safety check refused it, or it is gone already)*:
the first sync after the change dropped the old copy without deleting it. Either a safety check refused it (then the
notification above, *a folder you sync is inside it...*, came with it: follow that paragraph) or the old copy was no
longer in PikPak (nothing to do). Look in PikPak before you delete anything.

**Nothing to do yet** when there was no notification about the old copy: the new copy is not finished (a big folder
uploads over several days within the daily limit, and a stopped or paused folder keeps both copies until it syncs
again), or PikPak could not be checked. The old copy is deleted by a later sync once the new copy is complete. An old
copy that is already gone from PikPak is simply forgotten, without a notification.

Delete it by hand only once the new copy is on Home as synced and **Up to date** (for a big folder, after the last
day's upload). Then delete the old copy in the PikPak app or web page; it goes to PikPak's trash, and emptying the
trash frees the space. Check first that the folder you delete is the old copy and not a place of another folder you
sync. If you are not sure, leave it: an old copy that stays costs only space in PikPak.

## If an app update was interrupted

`X.exe` below is your app file. Settings and synced folders are never touched by an update.

- `X.exe` is missing: open `X.old.exe` next to it (it renames itself back), or rename it to `X.exe` yourself.
- The new version doesn't work: quit it first (tray icon, **Quit**, or end PikPak Sync in Task Manager), then open
  `X.old.exe`. To stay on it, quit, delete `X.exe`, and open `X.old.exe` again.
- The previous version stays next to the app as `X.old.exe`. Delete it whenever you like once the new version works;
  the next update replaces it. An older version can also be saved again from **Settings**, **App updates**.
- If you switched on start-with-Windows in `X.old.exe`, switch it off and on again in `X.exe`.

## If the project folder is lost too

rclone alone is enough. Install it (download the Windows zip for 1.75.2 from https://downloads.rclone.org/v1.75.2/ and put `rclone.exe` in a folder on your PATH; winget only has up to 1.75.1), then create the
two remotes by hand in PowerShell. `--obscure` is required.

Replace each value between the single quotes with your real value, and keep the quotes. If a value itself
contains a single quote `'`, type it twice: `it's` becomes `'it''s'`.

```
rclone config create pikpak pikpak user 'you@example.com' pass 'your PikPak password' --obscure
rclone config create private crypt remote pikpak:PC-Private filename_encryption standard directory_name_encryption true password 'crypt password' password2 'crypt salt' --obscure
```

The `private` remote is based on `pikpak:PC-Private` on purpose, even though your encrypted folders are in
`PC-Mirror`: it carries the key, and the commands in step 2 move its starting point per folder.

If a password or salt contains a double quote `"` or ends with a backslash `\`, Windows PowerShell cannot pass it
to rclone correctly. In that case run `rclone config` instead and answer its questions: `n` for a new remote,
then name, type and the values exactly as in the commands above. It asks for passwords itself.

Then use the `rclone copy` commands in step 2 (and 3). Typing a password on the command line leaves it in the
PowerShell history: afterwards run `Clear-History` and delete `(Get-PSReadLineOption).HistorySavePath`.
