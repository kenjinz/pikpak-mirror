# PikPak Sync

A Windows app that keeps folders on your PC in two-way sync with [PikPak](https://mypikpak.com). A file you add,
change or delete on one side reaches the other by itself. Some folders can be **encrypted**: PikPak then holds only
scrambled files that nobody can read without your key. It lives in the tray and only notifies you when something
needs your attention. It is built on [rclone](https://rclone.org).

## Download and run

1. Open the [latest release](../../releases/latest) and download `PikPak-Sync-v<version>-windows-x64.exe`.
2. Double-click it. That is the whole install: the file is the app.

Windows SmartScreen will say "Windows protected your PC" because the file is not code-signed. Click
**More info**, then **Run anyway**. You can check the download against the `.sha256` file on the release page.

Needs Windows 10 or 11 (with the WebView2 runtime, already there on current versions) and, for the first run,
internet. Early release: so far it has been used on one Windows 11 PC.

## Updating

- Use **Settings**, **App updates**, or the banner on Home. The app looks on GitHub once a day and installs only after you click and confirm.
- It waits for a running sync, and never starts or stops one. It checks the download against the SHA-256 GitHub publishes.
- The app keeps its file name and place, so shortcuts and start-with-Windows keep working.
- **Tip:** rename the downloaded file to `PikPak-Sync.exe` before you first run it. Updates keep the file's name, so a version number in it goes out of date. Check the download first: the command on the release page looks for the original name. If you already use the app: **Quit** in the tray menu, rename the file, and open it again. If start-with-Windows is on, switch it off and on again in **Settings**. Recreate any shortcuts and taskbar pins.
- The previous version stays next to the app as `<name>.old.exe`. The app deletes it by itself once the new version has started and its sync engine answers.
- The download is `<name>.download`, removed afterwards. PikPak Sync uses both names in that folder, so don't use them for your own files.
- The app only offers the newest version. If the new version doesn't start properly, `<name>.old.exe` is still there: quit, delete the app's `.exe` and open it. It still uses the sync scripts of the newest version you have run. After that, older versions are on the [releases page](../../releases).
- By hand still works: **Quit** in the tray menu, then run the new `.exe`. To keep your file name, shortcuts and start-with-Windows, first put the new file in the old one's place, under the same name.

## Your folder list is backed up

The app saves your list of synced folders and your settings to PikPak by itself, every time you change them. On a
new PC, or after reinstalling Windows, sign in during setup and your folders come back by themselves: there is no
list to confirm. Only the recovery key may be asked, for the encrypted folders (their names stay unreadable in the
backup). Folders on a drive that is not connected wait on Home until it is. Your passwords and your
key are never saved in the backup (rclone on this PC keeps them, so the PC can sync). See
[Recovery](docs/RECOVERY.md).

## Learn more

- [User guide](docs/README.md): folders, encryption, schedule, getting deleted files back, recovery.
- [Recovery](docs/RECOVERY.md): restoring your folders and encrypted files on a new PC.
- [Open requirements](docs/OPEN-REQUIREMENTS.md): what is not built yet.

Built with Tauri (Rust) around a PowerShell engine; GitHub Actions builds the release from a version tag.
