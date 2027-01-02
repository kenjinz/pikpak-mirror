# PikPak Sync

Keeps chosen folders on this PC in two-way sync with PikPak. A file you add, change or delete on one side
reaches the other side by itself, every hour. Some folders can be **encrypted**: PikPak then holds only
scrambled files that nobody can read without your key. You only see a Windows notification when something needs
your attention.

All commands below are typed in **PowerShell**, started in the project folder (`G:\pikpak-mirror`). In Explorer:
open the folder, type `powershell` in the address bar, press Enter. If Windows refuses to run a script, put
`powershell -NoProfile -ExecutionPolicy Bypass -File` in front of it, for example
`powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Get-Status.ps1`.

## The two kinds of folder

| Kind | What happens | Where it is in PikPak |
|---|---|---|
| **Synced folder** | Two-way sync. You can open and use the files in PikPak (web, phone). | `PikPak/PC-Mirror/...`, at the same path as on the PC |
| **Encrypted folder** | Two-way sync too, but every file is locked on this PC before it is uploaded. PikPak shows only scrambled names. | `PikPak/PC-Mirror/...` too, at the same path, with a scrambled name |

**One tree.** `PikPak/PC-Mirror` holds the same tree as your PC: the drive letter, then each folder. `D:\Music`
is `PC-Mirror/D/Music`, and `C:\Users\<you>\Pictures` is `PC-Mirror/C/Users/<you>/Pictures`. An encrypted folder
sits in the same tree, inside its parent's place, but its own name is scrambled, and so is every file and folder
name inside it. A synced folder inside an encrypted one keeps its readable name (only the encrypted folder's part
of its path is scrambled). For example `D:\Personal` (encrypted) is `PC-Mirror/D/<scrambled name>`.

- Both kinds copy changes **in both directions**. If you delete a file on the PC, it is deleted in PikPak (and the
  other way round). A copy is kept for 30 days: see *Getting deleted or overwritten files back*.
- Both kinds skip the same junk files (`config\filters.txt`: temporary files, `Thumbs.db` and so on).
- An encrypted folder needs the **recovery key**. Keep it outside this PC. Without it the encrypted files can
  never be opened, by anyone.

### Another app that uses the encrypted files

Another app can read, add and delete the encrypted files only if **all three** are true:
1. it uses rclone's *crypt* format;
2. it has the **same password and salt** as this PC (the recovery key);
3. it opens each encrypted folder from the folder above it: its crypt remote is based on the parent's place in
   `PikPak/PC-Mirror` (for `D:\Personal`: `PikPak/PC-Mirror/D`) and it opens the folder by its readable name
   (`Personal`). See [RECOVERY.md](RECOVERY.md) for the rclone form.

Then a change it makes there (for example a deleted picture) reaches this PC at the next sync. Setting that up
is your job: this app does not manage the other app.

Leave the file `RCLONE_TEST` alone. It appears in every synced and encrypted folder, and
the sync uses it to check that the right folder is on both sides. If it is deleted on the PikPak side, that folder
stops syncing until you press **Repair**. Only the one at the top of the folder counts. One left in a subfolder
that you used to sync on its own is ignored: it is not copied or deleted.

## The app (PikPak Sync)

PikPak Sync is a Windows app that does most of this guide with buttons: it shows whether your folders are in
sync, sets up a new PC, adds and removes folders, pauses syncing, sets how often to sync, repairs a folder, and
brings back deleted files. It uses the same scripts and the same config file as the rest of this guide, so you
can use the app, the commands, or both. Every manual way below still works.

### Download and run (most people)

Download `PikPak-Sync-v<version>-windows-x64.exe` from the **Releases** page of the repository and double-click
it. It is one file: the scripts are inside it, so there is nothing to install and no folder to keep next to it.

- Windows SmartScreen warns about the file because it is not code-signed. Click **More info**, then **Run anyway**.
- It needs the Microsoft WebView2 runtime (Windows 11 and current Windows 10 have it) and, on the first run, internet
  (setup downloads rclone).
- The first time it runs, it unpacks its scripts to `%LOCALAPPDATA%\PikPakSync`. Your settings live in
  `%LOCALAPPDATA%\PikPakSync\config\mirror.config.psd1`; sync state and logs stay in `%LOCALAPPDATA%\PikPakMirror`.
  The scheduled task runs the scripts from `%LOCALAPPDATA%\PikPakSync`, so syncing does not need the downloaded
  `.exe` afterwards. The tray app does: if you switch on **Start PikPak Sync when I sign in to Windows**, Windows
  starts that exact file, so keep it in a permanent place (not Downloads). If you move it later, switch that
  setting off and on again.
- **Update:** use **Settings**, **App updates**, or the banner on Home. The app keeps its file name and place, waits
  for a running sync, and keeps the previous version next to it as `<name>.old.exe` until
  the new version has started and works, then deletes it (see [Updating](../README.md#updating)). By hand: quit PikPak Sync from the tray icon (**Quit**), then run the new
  `.exe`; if start-with-Windows is on, switch it off and on again from the new `.exe` so Windows starts the new file.
  Either way your settings stay (including an edited `config\filters.txt`). An older `.exe` never replaces the
  scripts of a newer one.
- **Check the download:** compare `(Get-FileHash .\PikPak-Sync-*.exe -Algorithm SHA256).Hash` with the `.sha256`
  file on the Releases page.
- Which scripts an `.exe` uses, in this order: the folder in `PIKPAK_BACKUP_REPO` if it is set; else the project
  folder above the `.exe` (a build made in the project); else the scripts inside the `.exe`.

### Build it yourself (developers)

**Build it** (once, or after the code changes). Open PowerShell in the project's `gui` folder
(`G:\pikpak-mirror\gui`) and run:

```
$env:PATH = "$env:USERPROFILE\.cargo\bin;$env:PATH"
cargo tauri build
```

This produces:
- the app: `gui\src-tauri\target\release\pikpak-backup.exe`. **This is the file to run.** The name still says
  "backup" on purpose; the window and the tray say PikPak Sync;
- an installer under `gui\src-tauri\target\release\bundle\nsis\`. It adds a **Start-menu shortcut** called
  **PikPak Sync**. The installed copy lives outside the project folder, so it uses the scripts built into it (and
  its own settings in `%LOCALAPPDATA%\PikPakSync`), **unless** the user environment variable `PIKPAK_BACKUP_REPO` is
  set. To make the installed copy use this project folder (your live setup), set it before you start the installed
  app: `[Environment]::SetEnvironmentVariable('PIKPAK_BACKUP_REPO', 'G:\pikpak-mirror', 'User')`

**Start it** from the Start-menu shortcut, or by running `pikpak-backup.exe` from the folder above.

- The `.exe` in `gui\src-tauri\target\release\` finds the scripts by looking upward from where it is. Any other
  copy of the `.exe` (the installed one, or one you moved) uses its built-in scripts, unless `PIKPAK_BACKUP_REPO`
  is set to `G:\pikpak-mirror`, as above.
- **Try the setup without changing anything:** `pikpak-backup.exe --preview-setup`. It walks through every setup
  screen and changes nothing on this PC or in PikPak.
- Close the window and the app keeps running in the tray (next to the clock). Right-click the tray icon for
  **Open**, **Sync now**, **Pause syncing** (or **Resume syncing**) and **Quit**. **Quit** drops any folder change
  that is still waiting, without a warning, and nothing is restored at the next start. A folder change that has
  already begun is allowed to finish: the window hides, the tray tooltip says "Finishing a folder change, then
  closing", and the app exits when it ends. Opening the app meanwhile cancels that quit and keeps it open; the
  dropped changes don't come back.
- Every time the app starts, it runs a **one-time cleanup** of what older versions left on this PC (see
  *Cleaning up after the old version*). It writes what it did to the log.

Home shows manual and scheduled syncs. After **Sync now**, it shows when the run is checking folders, which folder
is syncing, and which ones completed or are waiting. The result shows what synced and why work stopped or was
skipped. Hover a folder's state, or move to it with Tab, to see its last successful sync when that time is recorded. A
row with problem folders inside says so ("2 problems inside"): press that, then **Show** beside a folder to go to its
row.

What the app changes in your files:

| What | Where |
|---|---|
| Config changes from the app | `config\mirror.config.psd1` (your own file; it is not in the repository, and the app or `Install.ps1` creates it from `config\mirror.config.sample.psd1`). Before each change the app saves the old file as `mirror.config.psd1.bak`. |
| Your hand-made config | The first time, the app also saves your original file once as `mirror.config.original.psd1`. It keeps your comments and the commented-out Premium pairs. |
| How often to sync | Config keys `SyncIntervalMinutes`, `SyncTime` and `SyncAtLogon`. The app changes them under **Settings**, and the scheduled task follows. You can edit them by hand too. |
| Status of the latest run | `run-status.json` records live progress and the latest result. `state.json` records the last successful sync for each folder that syncs on its own. |

Not in the app yet: a button for the delete safety stop that says "I deleted them on purpose" (see
*A folder keeps failing*), a storage-full check, changing the PikPak account, removing the app from Settings,
and an installer for other PCs. Use the commands in this guide for those. Details:
[OPEN-REQUIREMENTS.md](OPEN-REQUIREMENTS.md).

For developers: the app talks to the scripts through `scripts\Invoke-GuiAction.ps1` (JSON in on stdin, JSON out on stdout).

## Sync this folder

On Home, open a folder's **…** menu and choose **Sync this folder**. PikPak Sync checks both the PC and
PikPak for that folder's sync region. If you pick a subfolder that syncs with a larger folder, Home names
the larger folder. A move may need both regions, and Home shows when a move has to wait. While a sync is
running, **Sync this folder** waits on Home in the list of folder changes (see *Folder changes*). If you
quit before it runs, it is dropped with the other waiting changes and is not restored at the next start.
If a run is already active, the Windows watch task can pick up the queued request afterwards.

## Folder changes

Folder actions on Home join a list of folder changes, shown above **Synced folders** while anything is running,
waiting or failed. **Add folder**, **Pause syncing** / **Resume**, **Stop sync** (also on a subfolder that is not
set up), **Start sync**, **Start sync for all subfolders**, **Remove from list** and **Sync this folder** all go
through it. They keep the order you clicked them in and run one at a time; confirmation boxes still show at the
click. A folder waiting to be added has no row yet; its line names the path.

- While a sync runs you can still click these actions. They wait and start when the sync ends, also with the
  window hidden in the tray; the list says "They start when the sync has finished." Nothing is changed in the
  middle of a sync.
- **Cancel waiting** and the **×** on a line remove a waiting change or dismiss a failed line. Clicking the
  opposite action on the same folder (**Pause syncing** and **Resume**, or **Start sync** and **Stop sync** without
  deleting) takes the waiting one back. The same action is not added twice for one folder. Menus and row buttons
  follow what the folder will be once its waiting changes have run; the row shows a short note such as
  "Stop waiting".
- Just before a change runs, Home reads the folder list again. If the folder changed (a different name, kind or
  path) or the status can't be read, the line fails with "This folder has changed since you chose this." or
  "The folder couldn't be checked." An **Add folder** is recognized again with the same choice, so a box that
  no longer matches what would be added is not run.
- A failed line stays with its reason until dismissed. Waiting changes for that folder or for folders inside or
  around it are not run and say "Not run: an earlier change failed."; unrelated changes carry on. If **Stop
  sync** worked but its PikPak copy couldn't be deleted, the line has a **Delete again** button instead of a retry
  box; it adds one more delete and never runs by itself. **Delete again** goes away once the folder is started
  again or removed from the list. Nothing is retried without your click.
- When the last change ends, a line says how many changes were made. A success with a warning stays until
  dismissed.
- While the list is busy, the Home controls that stay outside it are off with "Waiting for your folder changes to
  finish.": **Repair**, **Make encrypted**, **Remove encryption**, **Locate...**, **Use this folder anyway**,
  **Choose...**, **Reorganise...** and **Sync now**. App updates also wait for the list to be empty.
- The list is not saved to disk. **Quit** drops what is waiting (see *Start it* above), and a restart starts
  with an empty list.

While syncing is enabled, the watch task checks this PC every five minutes, even with the app closed.
It aims to scan each eligible region about every 15 minutes and prioritizes folders that changed.
Large or unreadable folders can take longer or fall back to full checks, as shown on Home. PikPak-only
edits are found by a scheduled full check, **Sync now**, or **Sync this folder** for the relevant region.
A PC edit that preserves both size and modification time can escape the inventory and the two-way comparison.

## What runs when

| What | When | What it does |
|---|---|---|
| `PikPakMirror-Sync` (scheduled task) | **Every hour** by default, all day. Also 15 minutes after you log on. If the PC was off at the planned time it runs as soon as possible afterwards. Never two at once. | 1. Moves folders inside PikPak that you moved or renamed on the PC (nothing is uploaded again). 2. Two-way syncs each folder with its place in `PikPak/PC-Mirror/...` (folders already synced first, then new ones; encrypted folders first, then synced folders in priority order; a folder inside another right after it). 3. Once a day, deletes holding copies older than 30 days. 4. Warns you about the monthly limit and about failures. |
| `PikPakMirror-Watch` (scheduled task) | Every five minutes, with an optional check five minutes after logon. | Reads local folder metadata, queues differences, and runs a two-way check of the affected regions when the sync engine is available. |

The sync task is installed **switched off** by `Install.ps1`, so that testing never runs against your real
folders by accident. You switch it on when you are ready (step 4 of *First-time setup*).

**How often to sync.** In the app: **Settings**, **How often to sync**: every 15 minutes, every 30 minutes, every
hour, every 3 hours, every 6 hours, or once a day (then you also pick the time). The manual way: in
`config\mirror.config.psd1` set `SyncIntervalMinutes` to `15`, `30`, `60`, `180` or `360`. `0` means once a day
at `SyncTime` (for example `'20:00'`). `SyncAtLogon = $true` adds the run 15 minutes after logon. Then run
`powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Install.ps1` so the scheduled task follows (the app does this itself).

Things you may notice:
- A new file is safe in PikPak **only after the sync that uploaded it**. While PikPak Sync runs (also in the
  tray), Windows tells it when a file in a synced folder changes: the folder shows **Changes waiting** at once,
  and it syncs once nothing has changed in it for 30 seconds (at most once every 2 minutes per folder). Nothing
  is polled for this. Folders on removable, USB or network drives are not watched this way (a watch would stop
  Windows from safely removing the drive). Changes made while a sync runs wait for it to finish. Otherwise, with
  the watch task on, it is usually within 5 to 20 minutes of saving; a folder that is too big or slow to scan waits for the scheduled sync (an hour
  by default). Nothing uploads while the PC sleeps: a file saved just before you close the lid goes up a few
  minutes after the PC wakes. Home tells you where things stand: a folder with changes not in PikPak yet shows
  **Changes waiting** with the time they were found and when they upload, and the line under the status says
  "Changes in N folders on this PC are not in PikPak yet" or "Every change found on this PC is in PikPak".
- Files you add on the phone or in the PikPak web app reach the PC **only if they are saved under
  `PC-Mirror/...`**, inside a synced folder's place (for an encrypted folder: only if the other app opens it as
  described above).
  Everything else in PikPak stays in the cloud.
- When both sides changed the same file, the PC's version keeps the name and the other version is kept next to it
  with `.conflict` and a number added (for example `photo.jpg.conflict2`).
- PikPak does not report file times to rclone, so a change made in PikPak (phone/web) is noticed when the file's
  **size** changes. An edit that keeps the exact same size is not copied to the PC (rare for photos, music and
  video).
- If one run would delete more than 10% of a folder (for example because a disk was missing), that folder is
  not synced and you get a notification. Nothing is deleted. This safety stop works for **both** kinds of
  folder. See *A folder keeps failing*.
- During the first upload (and after a run that used up its limit) a folder continues with a full compare at the
  next sync. If you deleted a file during that time on one side, it can come back from the other side once; delete
  it again.
  The same holds for an **edit** made on the PikPak side during that time: the PC's copy wins, and the replaced
  copy is kept in the deleted-files folder for 30 days.

## First-time setup (this PC)

You need your PikPak **email and password** (the account must use email + password, not Google/Apple sign-in).

**In the app:** start it. It walks you through: **Get started**, sign in to PikPak, choose the folders (tick
**Encrypted** for the ones to lock), save the **recovery key** (only when you chose an encrypted folder), then
**Start my first sync**. `pikpak-backup.exe --preview-setup` shows all of it without changing anything.

**The manual way.** Run every command in a PowerShell window opened in `G:\pikpak-mirror`.

1. **Dry run.** `powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Install.ps1 -WhatIf` lists what it would do and changes nothing.
2. **Install.** `powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Install.ps1`. It:
   - installs rclone 1.75.2 (downloaded from rclone.org, the download's checksum is verified) into
     `%LOCALAPPDATA%\Programs\rclone`;
   - asks for your PikPak email and password and checks that they work. The password is not shown or saved by
     these scripts. rclone keeps it, obscured, in `%APPDATA%\rclone\rclone.conf`;
   - sets up the encrypted remote. On a first install choose **b**: it generates a password and a salt and shows
     them **once**. Save **both** in your password manager **and** on paper, then type `SAVED`. Without them the
     encrypted folders can never be read again (see [RECOVERY.md](RECOVERY.md));
   - registers the scheduled tasks `PikPakMirror-Sync` and `PikPakMirror-Watch` (switched off);
   - runs the one-time cleanup of the old version (step 5 of the installer, see *Cleaning up after the old
     version*);
   - creates the folder for deleted files (`LocalHolding` in the config, `D:\.pikpak-holding` on this PC) and
     `%LOCALAPPDATA%\PikPakMirror`.

   You can run `Install.ps1` again at any time. Steps that are already done print `[skip]`.
3. **Name your encrypted folders.** (The app does this for you: **Add an encrypted folder** on Home. The
   manual way:) Open `config\mirror.config.psd1` in Notepad and fill in `PrivatePaths`, e.g.
   `PrivatePaths = @( @{ Path = 'D:\Personal'; Name = 'Personal' } )`.
   - If that exact folder is also listed in `Pairs`, **delete that folder's line from `Pairs`**. A folder cannot
     be both. **Never** solve this by removing the `PrivatePaths` entry: the folder would then be uploaded
     unencrypted.
   - An encrypted folder *inside* a synced folder (e.g. `D:\Music\Personal` while `D:\Music` is in `Pairs`) is
     fine; keep both lines. The synced folder leaves the encrypted one out. The other way round (a synced folder
     inside an encrypted one) is fine in the config too: each syncs on its own and the outer one leaves the inner
     one out.

   Then run `powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Confirm-PrivatePaths.ps1`, check the list, and type `YES`. The sync refuses to run until you
   confirm.
4. **Switch the schedule on** when you are happy: `powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Install.ps1 -EnableSchedule`. You can also run one sync
   by hand at any time with `powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Invoke-Sync.ps1`.

The first upload of everything (about 870 GB) takes roughly 4 months on Premium because of the limits below.
That is deliberate.

## Adding a folder

**Synced folder.** In the app: on **Home** press **Add a folder**, pick the folder in the picker. A box shows the
folder and its size, with the tick box **Encrypt this folder** (off by default). Press **Add folder**. Nothing is
uploaded before that. With the tick box off, the folder is synced from the next sync on (press **Sync now** to
start at once). With it on, the folder is added as an encrypted folder: see *Adding an encrypted folder*. The
manual way:

1. Open `config\mirror.config.psd1` and add a line to `Pairs`:
   `@{ Name = 'Ebooks'; Local = 'D:\Ebooks'; Remote = 'D/Ebooks'; Priority = 3 }`
   - `Name` must be unique. `_private` is reserved.
   - `Remote` is the folder's place under `PikPak/PC-Mirror`: the folder's path with the drive letter first and
     `/` between folders. `D:\Ebooks` is `D/Ebooks`; `C:\Users\<you>\Pictures` is `C/Users/<you>/Pictures`. Any
     other value is refused.
   - `Priority`: 1 runs first, 5 last.
   - The config must also have the line `Layout = 'tree'`. A new install has it from the start; the app writes it
     when it reorganises an older install's PikPak (see *Upgrading from an older version*). Without it nothing
     syncs.
2. If the new folder contains an encrypted folder, the encrypted folder is left out of the plain sync
   automatically as long as it is listed in `PrivatePaths`.
3. The next sync uploads the new folder (within the limits).

If you edit the config and it has a mistake, the sync stops and a notification tells you what is wrong.

**A folder can be added anywhere**, also inside or around a folder that is already on Home (a parent of a folder
you have set up, or a folder inside one). What the app refuses: a whole drive (choose a folder on it), the same
folder twice, a folder inside a stopped folder (**Start sync** that one first), and the folders where PikPak Sync keeps
its own files (the 30-day folder, the state folder and the app's own folder). When the folder you pick has folders
inside it that were set up before (their `.pikpak-id` file says so), the add box lists them, one line each:
a folder set up as the same kind simply stays part of the new one; one set up as the other kind (a synced folder
inside an encrypted parent, or the reverse) is added to Home as a folder of its own with its kind kept, and is
marked stopped when it lies inside a stopped folder. A folder is never switched between synced and encrypted by
adding a parent. If a folder inside has the same ID as a folder that is already on Home somewhere else (a copy), or
two folders inside share one ID, the add is refused and nothing is saved; **Give a new ID** on the copy first. If
scanning takes longer than 20 seconds the box says not every folder inside could be checked, and the add goes on
(a folder that was missed is held back by the sync's ID check until you sort it out, nothing is lost). The box also
warns, without refusing, when a path is so long that rclone's record file name would pass 255 characters (see
*Known limits*).

**Stop sync, Start sync.** On Home, the **...** button on a folder's row has **Stop sync**. A box asks you to confirm.
Nothing is deleted on the PC or in PikPak. It can be clicked at any time, also while a sync runs; it joins the
list of folder changes and runs when the sync has finished. The folder
stays on Home, greyed, with a **Stopped** label and a **Start sync** icon (a triangle), and the sync leaves it alone on both
sides (new and changed files are not copied either way, and a file deleted on the PC while it is stopped is not
deleted in PikPak). Stopping a folder stops the set-up folders inside it too. It is offered for every folder,
also an encrypted folder inside a synced one (that one stays locked while stopped: it is never uploaded readable).
While a folder is stopped, **Pause syncing**, **Make encrypted** / **Remove encryption** and **Repair** are not
offered on it (start it first).

**Start sync** (the row's icon or menu) starts only that folder; the folders inside it stay stopped.
**Start sync for all subfolders** (in the menu) starts it and every stopped folder inside it. A folder inside a stopped folder has
no icon of its own (its row says which folder it is inside); start the outer folder, or the one above it.
Nothing needs a confirmation: the first sync after **Start sync** is a merge of both sides, so only what is missing
on either side is copied, and a file that was deleted on the PC while the folder was stopped comes back from PikPak.
It can be clicked during a sync and waits its turn in the list of folder changes; if the app cannot save its
records, the folder stays stopped and the line says why.

**Remove from list.** In the menu of a stopped folder that is not inside another folder on Home. It can be
clicked during a sync and waits its turn in the list of folder changes. It takes the
folder off Home; nothing is deleted on the PC or in PikPak, and the ID files and the markers stay where they are,
so adding the folder again later keeps its kind (and its sync starts as a merge). Folders that were inside it stay
on Home, still stopped, as folders of their own. (The manual way of stopping: set `Stopped = $true` on its line in
`Pairs` or `PrivatePaths`, and on the lines of folders inside it; deleting the line also works.)

## Adding an encrypted folder

In the app: on **Home** press **Add a folder**, pick the folder and tick **Encrypt this folder**, then press
**Add folder**. Or press **Add an encrypted folder** on Home (this also takes a folder inside a synced folder) and pick the folder: a box titled
**Make this folder encrypted?** shows the folder, its size and any plain copy found in PikPak. Press **Make
encrypted**: that is also your confirmation. Both need the recovery key (the first time, the app asks you to save
it). If the folder is already a synced folder, or lies inside one, this is the change described in *Changing a
folder between synced and encrypted*: its plain copy in PikPak is deleted after the new copy is checked. The manual way:

1. Add it to `PrivatePaths` in the config: `@{ Path = 'D:\Personal'; Name = 'Personal' }`. `Name` is only a
   label (Home, notifications, Repair). It must be unique, and `_holding` is reserved. The folder's place in
   PikPak comes from its path and its own folder name (scrambled), not from `Name`. A drive root (`D:\`) can't be
   an encrypted folder.
2. If that exact folder is also listed in `Pairs`, **delete that folder's line from `Pairs`**. Keep the
   `PrivatePaths` entry: if the config check says the folder "is itself a private path", the fix is always to
   delete the `Pairs` line, **never** the `PrivatePaths` line. Removing the `PrivatePaths` line would upload the
   folder unencrypted.
3. Run `powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Confirm-PrivatePaths.ps1` and type `YES`. **Until you do, the sync does not run at all.**
4. If that folder was synced *plain* before, its plain copy is still in `PikPak/PC-Mirror/...` under its readable
   name (the encrypted copy sits next to it with a scrambled name). Delete that plain copy in the PikPak app or
   web page.

**Stop encrypting a folder.** In the app: on Home, the **...** button on the folder's row, **Remove encryption**
(see *Changing a folder between synced and encrypted*).

In the app, an encrypted folder shows an **Encrypted** label next to its name on Home. On Home, the **...** button on
the row of an encrypted folder has **Stop sync**, like a synced folder: nothing is deleted on the PC or in PikPak, the
encrypted copy stays in PikPak, and new and changed files in the folder are no longer synced. It stays on Home as
**Stopped** until you press **Start sync** or **Remove from list**. A stopped encrypted folder inside a synced folder
stays locked: the app writes its encrypted ID file first (if that cannot be written, you get a warning and the folder
stays out of syncs), so the synced folder around it never uploads it readable. In **Settings**, **Encrypted folders
in PikPak**, **Show**, a stopped folder is listed as stopped, with **Download a copy** and **Delete from PikPak**
(allowed also when stopped folders sit inside it; refused while a folder inside it is syncing) but no **Reconnect**:
**Start sync** on Home does that.

## Changing a folder between synced and encrypted

Added a folder the wrong way? On **Home**, press the **...** button on the folder's row: a synced folder offers
**Make encrypted**, an encrypted folder offers **Remove encryption**. This works for a folder you set up and for a
subfolder inside one that is not set up on its own (open the folder it is in and use the **...** menu of the
subfolder; see *Home: the folder list*). (On Home, **Add an encrypted folder** on a folder that is synced, or inside a
synced folder, does the same as **Make encrypted**.) It is not offered on a stopped or a paused folder (start or resume
it first) or while a sync is running. A box asks you to confirm. It says whether PikPak can read the files afterwards,
how big the folder is, how many days the upload takes at your daily limit, which folders you set up inside it are
moved (see below), how much free space PikPak has and how much the change needs, and where the old copy in PikPak is.

What happens, in the background (you can close the window; you get one notification at the end):

1. **Free space.** PikPak must have free space for the whole new upload plus 128 MB, because the old copy is not
   deleted until the new one is there. If it has not, **nothing is changed** and the notification says how much is
   free and how much is needed. The box shows the same numbers and keeps its button off when the space is too small.
2. **The last sync.** The folder is synced one last time the old way, together with the folders around it and inside
   it that the change touches. If that fails (a sync is already running, the daily transfer limit is reached, any
   error), **nothing is changed** and the notification says why.
3. **Folders you set up inside it** (synced or encrypted, also stopped or paused ones) are not uploaded again: they
   are moved inside PikPak, server side, to their new place, with their contents and their kind. If one cannot be
   moved, the ones already moved are put back and nothing is changed. A folder inside that was never synced simply
   has nothing to move.
4. **The switch.** The folder is switched to its new kind and writes its new marker and ID file at once. It stays where
   it is on the PC, with the same name. A folder you set up inside another one stays set up when you remove its
   encryption: it keeps its own entry and its ID, and is then synced as part of the folder around it.
5. **The new upload.** The folder is uploaded again in its new form, in the first sync after the switch. That
   counts toward your **daily transfer limit**, so a big folder can take several days; it carries on at the next
   syncs, including the scheduled ones.
6. **The old copy is deleted last.** If the box **Delete the old copy from PikPak** is ticked (it is, by default), the
   old copy is deleted only after a sync has finished the new copy and the app has checked that the new copy in
   PikPak holds the same number of files and the same bytes as the folder on the PC. That may be a later sync, days
   later for a big folder; the folder's row on Home says "Its old copy in PikPak is deleted once the new copy is
   complete and checked." until then, and you get a notification when it is deleted. It goes to **PikPak's trash**:
   empty the trash in PikPak to remove it for good. If you untick the box, the old copy stays and the notification
   says where it is.

The old copy is deleted only by a sync that includes the folder: a folder that is stopped or paused keeps both copies
until it syncs again. Before every delete the app checks again that no folder you sync is inside the old copy or uses
its place; if one does, nothing is deleted and the notification says so.

**Not enough free space.** The change needs PikPak's free space to be at least the size of the new upload plus
128 MB. There is no "delete the old copy first" mode: a folder bigger than PikPak's free space (on the 6 GiB free
account, a folder over about 5.8 GiB if nothing else is stored) cannot be changed here. Free up space in PikPak
first (for example by deleting other things and emptying the trash), or leave the folder as it is. (This is an open
decision, see the Part 4d carry-over note.)

While the change runs, **Sync now**, **Repair** and another change are not offered. Files deleted earlier are
kept 30 days as usual (see *Getting deleted or overwritten files back*). If the old copy cannot be deleted safely
(for example the folder has no ID yet), the box shows the tick box off and says so: the change still works, and the
old copy stays. The job's log lines name the folder only by its ID, never by its path or name. If something is left
over in PikPak, see [RECOVERY.md](RECOVERY.md), *A folder waits for a move* and *An old copy was not deleted*.

## Getting deleted or overwritten files back (30 days)

A file deleted or overwritten by the sync is not gone. It is kept for **30 days** (`HoldingDays`) in a folder
named after the date.

**In the app:** **Get back a deleted file** (Home, Shortcuts). Search by file name, pick the file, and it is put
back where it was. It never overwrites a file that exists now: if the name is taken, the restored file gets a free name. This works for both kinds of folder,
except a file of an encrypted folder that was deleted on the PC (see the table). The next sync uploads the
restored file again. If you have an encrypted folder, the screen also says where the encrypted files deleted on
the PC are: in PikPak's trash, under scrambled names.

**By hand**, where the copies are:

| What happened | Where the copy is |
|---|---|
| Synced folder: deleted on the PC, so the sync removed it from PikPak | `PikPak/PC-Holding/<date>/<folder name>/...` (in PikPak) |
| Synced folder: deleted in PikPak or on the phone, so the sync removed it from the PC | `D:\.pikpak-holding\<date>\<folder name>\...` (on this PC) |
| Encrypted folder: deleted on the PC | **PikPak's trash** (PikPak keeps it there for a limited time), under its scrambled name. There is no dated folder for it, and the app can't restore it: restore it from the trash in the PikPak app, back into its scrambled folder. |
| Encrypted folder: deleted in PikPak (by another app) | `D:\.pikpak-holding\<date>\_private\<Name>\...` on this PC. **Readable, not encrypted**, for 30 days. |

`D:\.pikpak-holding` is the `LocalHolding` setting (Settings, Advanced, **Folder for deleted files on this PC**).
Keep that folder on a disk only you can use: the copies of encrypted files in it are readable. Folders older than
30 days are removed automatically. Copies kept on this PC are lost with this PC's disk.

## A folder keeps failing

The notification, or Home, says the PikPak folder (or the PC folder) is empty, that a folder needs a repair run,
or that more than 10% of a folder would be deleted. **Nothing was deleted**: the sync of that folder stopped on
purpose. Home shows the folder as **Needs attention**.

- If PikPak's copy was deleted by mistake: restore it from the PikPak app's **Trash** if you can, then wait for the
  next sync.
- Otherwise **repair** the folder. It merges both sides. **Nothing is deleted**; whatever is missing on one side is
  copied from the other. If a file differs on the two sides, the replaced copy is kept for 30 days. This is also
  how you bring back a folder that was lost or emptied (on the PC or in PikPak), for both kinds of folder.
  - In the app: on Home press **Repair <folder name>**, or the **...** button on the folder's row, **Repair**, then
    **Repair** in the box.
  - The manual way:
    `powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Invoke-Sync.ps1 -Resync "<Name>"`
    (the `Name` as written in `Pairs`, for example `"Holiday Photos"`). For an encrypted folder write
    `private:` before the name: `-Resync "private:Personal"`.
  - What is missing is uploaded or downloaded. That counts against the limits, so a big folder can take several
    runs.
- **The 10% stop and deleting on purpose.** If you really deleted that many files, Repair would bring them back,
  so do not use it. Instead raise **Stop and ask me if a sync would delete more than (% of a folder)** (Settings,
  Advanced; config `MaxDeletePercent`) for one sync, then set it back.
- If you really meant to delete the folder from PikPak, delete it on the PC instead (or stop syncing it). If that
  deletes more than 10% of a folder, the 10% stop applies: see *The 10% stop and deleting on purpose* above.
- If the PC was switched off during a sync, the next sync simply continues. You don't need to do anything.

## Stuck uploads

If the PC lost power or was forced off while a file was uploading, PikPak can keep a hidden half-finished copy
that blocks that one file name. You get a notification naming the file(s). Everything else keeps syncing; only
that file keeps failing.

**Fix:** rename the file on the PC (for example add ` (2)` to the name). It uploads under the new name at the next
sync. A normal Windows shutdown does not cause this.

## Status

In the app, **Home** shows it. The manual way:
`powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Get-Status.ps1` shows:
- the last successful sync (`LastSuccess`);
- this month's transfer use against the monthly limit;
- whether the encrypted folders are confirmed (`PrivateConfirmed`);
- each folder's last result, synced and encrypted (`Private = True`) together (`LastExit 0` = OK).

`powershell -NoProfile -ExecutionPolicy Bypass -File scripts\Get-Status.ps1 -Json` gives the same as JSON.

### Home: the folder list

Home lists one level of folders at a time. It starts with your **top-level** folders: the ones that are not inside another
folder you sync. A folder with an arrow opens when you click it, and its subfolders take the place of the list. Only
folders are shown, never files, and nothing is asked of PikPak to open a level: the list comes from this PC. A top-level
folder that is on this PC has the arrow, even when it turns out to have no folders inside.

- **The path.** The bar above the list says where you are, starting with **Home**. Click a name to go back to that level.
  The arrow after a name lists the folders at that level, so you can go straight to another one.
- **The filter.** A level with more than 4 folders has a **Filter** box. It looks at the names in that level only.
- **The tag.** **Encrypted** or **Plain** is shown on your top-level folders, on the open folder in the path, and on a
  subfolder only when it is not the same as the folder it lies in. Hover the **Encrypted** tag of a folder you added to see
  its PikPak name; without a tag, the name is in the hover text of its state.
- **The state.** Plain text means all is normal, such as **Up to date** or **Included in Photos**. A coloured or grey pill
  means something is stopped, paused, missing, not synced yet or needs you. Hover the state, or move to it with Tab, for
  the last sync and more detail. A paused or stopped folder has a triangle beside its state: **Resume** or
  **Start sync**. A second line shows only when something is wrong, with a button such as **Locate...** if one helps.
- **Problems inside.** A row says "1 problem inside" when a folder you set up inside it needs attention. Press it to see
  which folder, where it is and what is wrong. **Show** goes to it.
- **Opening a level** lists it again, so a folder you created in Explorer shows the next time you open its parent. The
  status that refreshes by itself (every 10 to 60 seconds) updates the state of the rows, but does not list the folders
  again. If the open folder is gone, Home shows the nearest level that is still there.
- **Stop sync on a subfolder.** Press **...** on a subfolder that is not set up and choose **Stop sync**. Nothing is
  deleted. The subfolder is added to your folders, stopped, as a folder of the same kind as the one around it, so the
  sync leaves it alone on both sides. Folders you had set up inside it stop too. It now has its own row with
  **Start sync**; the first sync after that is a merge of both sides, as for any stopped folder. It stays on the list
  after **Start sync**, and **Remove from list** is not offered for it (it lies inside another folder). **Stop sync**
  is not offered on a subfolder inside a stopped or a paused folder: hover it to read why ("It is stopped with ..." or
  "Resume ... first."), then start or resume that folder first. If the path of the subfolder is so long that its
  sync list name would pass 255 characters, it is still stopped, and a warning says so.
- **Make encrypted / Remove encryption on a subfolder.** The **...** menu of a subfolder that is not set up also has
  **Make encrypted** (for a plain subfolder) or **Remove encryption** (for an encrypted one). It is the change in
  *Changing a folder between synced and encrypted*: the subfolder becomes a folder of its own. It is off, with the
  reason on hover, inside a stopped folder and while a sync is running.
- **Long lists.** A level shows at most 200 folders that are not set up, sorted by name; the line "N more folders are not
  shown." tells you the rest. Folders you set up on their own, and the folders on the way to one, are always shown.
  A very slow folder stops being listed after 10 seconds and the line "Not every folder inside could be listed in time."
  says so.
- **Links and folders that can't be read.** A link (junction or symbolic link) is listed as a link and never opened,
  because the sync does not follow links either. A folder that can't be read says so, and a folder you set up that is
  gone from the PC is listed as missing, so you can still start it again or locate it.

## Logs

All in `%LOCALAPPDATA%\PikPakMirror\logs` (paste that into the Explorer address bar):
- `YYYY-MM-DD.log`: a short summary of each day (runs, cleanup, problems);
- `YYYY-MM-DD\HHmmss-<job>-<n>.log`: the detailed rclone log of each step. The notifications name the file to
  open.

Logs older than 60 days are deleted automatically.

## The Vault rule: copy, never move

PikPak's **Vault** can only be filled by hand from the phone app. When you put something from `PC-Mirror` into
the Vault, always **copy** it. **Never move it.** A move looks like a deletion to the sync, so the file would be
removed from the PC (kept for 30 days and then gone for good).

## Limits and notifications

PikPak gives apps like rclone only a quarter of the account's monthly transfer allowance. Going over it slows
everything to about 100 KB/s for weeks. So there are two limits. Uploads and downloads both count:
- **Per day** (`DailyBudgetGB`): all syncs of one day together stay within it. On Premium use 8 GB. **This PC uses
  1 GB a day** (free account). When today's limit is reached, syncing pauses **quietly** until tomorrow: no
  notification, and Home says "Today's transfer limit is reached". Once the daily limit has stopped a run, syncing
  waits until the next day, and **Repair** and **Sync now** are refused until then. An older config that still has `RunBudgetGB`
  keeps working: its number is read as the daily limit.
- **Per month** (`MonthlyBudgetGB`): on Premium use 230 GB (PikPak allows about 250 GB; the rest is a margin,
  because files already uploading may finish past the limit). **This PC uses 30 GB.** At **90%** of the month you
  get a warning. When the month is used up, syncing pauses (one notification) and resumes automatically on the 1st;
  Repair and Sync now are refused until then too.
- **No limit:** set either one to **0**, or leave it blank in Settings. Syncing that this limit had paused can go on
  at once. PikPak's own limit still applies, so with no monthly limit a big upload can get the account slowed down.
- If nothing has synced successfully for **3 days**, you get a notification.
- **A lasting problem notifies once a day at most.** If the same problem is still there at the next sync, you
  are not told again until the next day. It notifies again if it comes back after being solved. **Home always
  shows the current problems.**

The numbers live in `config\mirror.config.psd1`; the app shows them under **Settings**, **Advanced** (**Transfer
limit per day (GB)**, **Transfer limit per month (GB)**, ...).

## Moving a folder (Locate)

PikPak follows your PC. If you move or rename a folder **inside** a synced or encrypted folder, the next sync
moves it inside PikPak to the matching place (nothing is uploaded again). It knows the folder by its `.pikpak-id`
file (see below).

A folder you added yourself (one that is on Home) has its path in the config. Each one has a small ID file at its
top, `.pikpak-sync.json` or `.pikpak-encrypted.json` (see below). If you move or rename such a folder in Explorer,
the app can't find it any more. Home shows **Folder not found** and a **Locate...**
button. (When its drive is simply unplugged, Home shows **Drive not connected**: the folder just waits, with no
button, and carries on once the drive is back.) Press **Locate...** and pick the folder at its new place:

- If the folder has the same ID, a box says "This is '<Name>' (was at <old path>). Use it from now on?". Confirm
  and the app uses the new path.
- If it has no ID file, the app can't tell it is the same folder. A box asks whether to use it anyway. The first
  sync merges both sides and deletes nothing.
- If it has another folder's ID, it is refused.

For a synced folder the box also has a tick box, ticked: **Also move it in PikPak** to the new place. That is a
move inside PikPak, nothing is uploaded again. An encrypted folder is moved too: its place in PikPak follows its
new path, and the first sync moves it there inside PikPak (still encrypted, nothing uploaded again).
Confirming Locate saves the new path and requests an immediate sync of the located folder and any encrypted folders
relinked with it. The first sync merges both sides, keeps both versions of conflicting files, and deletes nothing.
If the sync cannot start right away, the merge waits for the next eligible run.

## Pause syncing

To let one folder rest, press **...** on its row on Home and choose **Pause syncing**. The folder stays on Home,
greyed, with a **Resume** icon (a triangle). While it is paused the sync skips it and does not complain about it, and its
files in PikPak are left as they are. **Resume** continues with a normal sync that only sends what changed.
Pausing a folder pauses everything below it too, including folders inside it that are on Home on their own.
An encrypted folder stays locked while it is paused: it is still never uploaded readable. The difference with
**Stop sync**: that leaves the folder on Home as **Stopped**; the sync does not touch it at all. (**Settings**, **Pause syncing** pauses everything.)

## The ID files (don't delete them)

There are two kinds of small hidden ID file. Neither holds a secret.

**`.pikpak-id`, in every folder.** Every folder that is synced (or encrypted) has one, also the folders inside
it. It holds only an ID and the folder's kind (`{"id","kind","set"}`), no path. This PC keeps a list of them in
`id-index.json` in the state folder (`StateDir`, `%LOCALAPPDATA%\PikPakMirror` by default). That is how a folder
you move or rename on the PC is moved inside PikPak instead of being uploaded again. In an encrypted folder it is
encrypted like every other file. Don't delete it. A folder that loses its ID file and is moved at the same time
may be uploaded again instead of moved.

**`.pikpak-sync.json` / `.pikpak-encrypted.json`, at the top of a folder you added.** Every synced folder on
Home has a hidden file `.pikpak-sync.json` at its top, and every encrypted folder has `.pikpak-encrypted.json`
(so these folders have both kinds of ID file, with the same ID). It holds the folder's ID, name and last place
(no place when the folder is inside an encrypted folder), and no secrets. The app uses it to
recognise the folder after you move it, to notice a copy of a folder (two folders with the same ID: a box asks
what to do, and **Give a new ID** is one of the choices), and to reconnect an encrypted folder from PikPak.
Don't delete it. The app needs it to recognise the folder after a move. If you copy a folder, the copy comes
with its file, which is how copies are noticed.

When the folder next syncs, the app can restore a missing ID file of either kind from a verified copy on
the PC or in PikPak, keeping the same ID. If both copies of `.pikpak-id` are gone, an inherited folder gets a
fresh ID and a folder with an ID in the settings keeps that ID. If both copies of the top marker for a
folder that has already synced on its own are gone, its sync stops until its identity is sorted out.

Recovery can wait if the remaining copy is unavailable or can't be verified. If the app crashes after
syncing the files or the PikPak folder is deleted during recovery, you may need the usual repair steps.
A missing ID in a paused folder or one left out of the current sync can also mean a later move needs a reupload.

## Pause or stop

In the app: **Settings** has **Pause syncing** and **How often to sync**. The tray icon has **Pause syncing** / **Resume syncing** too. The manual way:

- Pause syncing: `Disable-ScheduledTask -TaskName PikPakMirror-Sync`.
  Resume: `Enable-ScheduledTask -TaskName PikPakMirror-Sync`. You can also do this in the Task Scheduler app.

A sync that is interrupted (PC shut down, network gone) simply continues at the next run.

## Upgrading from an older version (the new folder tree)

Older versions kept each synced folder in PikPak under a name of its own (for example `PC-Mirror/C-Users/Pictures`)
and the encrypted folders apart, in `PikPak/PC-Private`. This version keeps one tree that matches your PC (see
*The two kinds of folder*), so PikPak has to be reorganised once.

1. The first time this version starts, Home shows "PikPak needs to be reorganised for the new folder tree. Nothing
   syncs until it is." with **Reorganise...**. Until you do it, no folder syncs (a sync run only says so).
2. Press **Reorganise...**. The box **Reorganise PikPak** lists what will move (each folder, from where to where).
   The moves happen inside PikPak: nothing is uploaded or downloaded.
3. If PikPak holds encrypted folders that aren't on this PC, the box lists them under "Encrypted folders in
   PikPak that aren't on this PC". For each one choose **Keep it** (it is moved to `PC-Mirror/_unconnected/`,
   still encrypted) or **Delete it** (then tick "Yes, delete ... for good" as well).
4. If the old encrypted holding still has deleted files, tick "Deleted encrypted files kept until <date> will
   be removed". Encrypted folders have no holding in PikPak any more (see *Getting deleted or overwritten files
   back*).
5. Press **Reorganise now** and keep PikPak Sync open; it can take several minutes. Each move is checked (number
   of files and bytes before and after). If it is interrupted, press **Reorganise...** again: it carries on where
   it stopped. When it is done, a sync starts. The first sync of each folder is a merge that deletes nothing.

Afterwards `PikPak/PC-Private` still exists: the app checks your recovery key there, and it holds only the
encrypted backup of your folder list (`.pikpak-sync-encrypted.json`). Leave it. Empty folders left behind in
`PC-Mirror` (for example `PC-Mirror/C-Users`) can be deleted in PikPak.

## Cleaning up after the old version

Older versions had two drive letters (`P:` and `Q:`), a right-click **Offload** menu and an extra Archive in the
cloud. They are gone. The one-time cleanup, run by `Install.ps1` and by the app every time it starts, does
this, and skips each part that is already done:
- stops the old drive programs (rclone programs for `P:` and `Q:`);
- removes the scheduled task `PikPakMirror-Mount`;
- removes the right-click **Offload** entry;
- gives the sync task the new schedule (it stays switched on or off, as it was).

It writes what it did to the daily log. If a sync is running at that moment it waits for the next time.

Only if you had **your own** rclone drive on `P:` or `Q:`, the cleanup stops it once. Start it again if you want it.

**Left for you, by hand, if you want it:**
- Uninstall **WinFsp** (the old drive driver): Windows **Settings**, **Apps**, WinFsp, Uninstall. PikPak Sync no
  longer needs it.
- Delete the old cache folder `D:\.pikpak-cache`.
- If you installed an older **PikPak Backup** with its installer, uninstall that copy too (Windows **Settings**,
  **Apps**, PikPak Backup). The new Start-menu shortcut is called **PikPak Sync**. The app moves an old "start
  with Windows" entry to the new name by itself.
- `PikPak/Archive/` in the cloud is yours: keep it or delete it in PikPak. PikPak Sync no longer uses it and
  never touches it. Files you saved in it are not synced to the PC.

## Remove everything

```
Unregister-ScheduledTask -TaskName PikPakMirror-Sync -Confirm:$false
Unregister-ScheduledTask -TaskName PikPakMirror-Watch -Confirm:$false
```

If the app starts with Windows, turn that off first: **Settings**, **Start PikPak Sync when I sign in to
Windows**. Your files in PikPak and on the PC are not touched. (If the cleanup of the old version has not run
yet on this PC, the task `PikPakMirror-Mount` and the registry keys `HKCU:\Software\Classes\*\shell\PikPakOffload`
and `HKCU:\Software\Classes\Directory\shell\PikPakOffload` may still exist: the cleanup, or deleting them by
hand, removes them.)

## Known limits

- PikPak reports no file times. A change made in PikPak is noticed by the file's size. An edit there that keeps
  the exact same size is not copied to the PC.
- A new file is safe in PikPak only after the sync that uploaded it.
- Encrypted folders: the readable copies of files deleted in PikPak sit on this PC for 30 days.
- Files kept in the PC-side 30-day folder are lost if the disk is lost ([RECOVERY.md](RECOVERY.md)).
- A synced folder whose PC path is longer than about 108 characters fails to sync, every time, with an error
  (rclone's own record file for it gets a name that is too long for Windows). Nothing is lost. Use a shorter path.
- Encrypted folders: a file deleted on the PC goes to PikPak's trash, not to a 30-day folder.
