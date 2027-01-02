# Folder action queue on Home: design

Status: approved by the owner on 2027-01-01.

## Why

The owner has to wait for each folder action to finish before using the next one. Clicks made meanwhile are ignored
without a word (`locked()` in `gui/ui/folders.js`), and most actions are switched off for as long as a sync runs.
Adding, stopping, removing or resuming several folders should be: click, click, click, done.

## Goals

- A folder action can be clicked at any time, including while another action or a sync runs. It joins a list and runs in turn.
- Home shows what is running, what is waiting and what failed.
- Quitting drops whatever is waiting: no warning, no error, nothing restored at the next start.
- An action that has begun is allowed to finish when the owner quits.

## Non-goals

- Batching syncs. The owner chose the simple way: each action keeps the sync it starts today.
- Saving the list to disk, or running waiting actions after a restart.
- Automatic retries of failed actions.
- Selecting several folders at once. It can come later and use this queue.
- Interrupting a running sync, or applying changes in the middle of one.
- Changing what an action does in the engine.

**This would be a failure if** a delete ran that the owner had not confirmed, or ran after they quit without it having begun.

## Approaches

1. **List in the Home page (chosen by the owner).** Smallest change. The engine keeps all its checks. Waiting actions are
   lost on quit, which the owner accepts.
2. List in the Rust app, saved to disk. Survives a restart, but needs rules for old deletes. Not wanted.
3. List in the sync engine. Works with the app closed, but changes the sync engine and allows unattended deletes. Not wanted.

## Which actions join the list

| Action | Engine call |
|---|---|
| Add folder, standard or encrypted | `folders.add`, then `sync.startTargets` |
| Pause syncing, Resume | `folders.pause`, `folders.resume` |
| Stop sync, with or without deleting the PikPak copy | `folders.stop` |
| Stop sync on a subfolder that is not set up | `folders.stopInside` |
| Start sync, Start sync for all subfolders | `folders.start`, then `sync.startTargets` |
| Remove from list | `folders.forget` |
| Sync this folder | `sync.folder` |

Everything else stays outside: Make encrypted / Remove encryption, Locate, Use this folder anyway, Choose,
Repair, Reorganise and Sync now. Most of them show a review of the current state first, and that review would be out of
date by the time a queued action ran. While the list has running or waiting items, these Home controls are off and say
"Waiting for your folder changes to finish." While one of them has a box open or a call running, the list starts nothing new.

Add folder can also find that the chosen folder needs one of those outside changes: it is already inside a synced folder and
would be changed to encrypted, it looks like a configured folder that moved, or it has the same ID as one. While the list is
busy or a sync runs, the page then says so and asks the owner to add it again afterwards. It doesn't queue that change.

The tray menu and Settings stay available, as today. The Rust side already runs changes one at a time. A sync started from the
tray goes first and the list waits for it. A folder changed in Settings is caught by the check before each item. Encryption
changes in Settings use the same code as Home and follow the same rule as there.

## How the list works

**Confirm at the click.** Add folder, Stop sync and Remove from list show their box at once, also during a sync. Only a confirmed
action joins the list. It keeps the folder's name, kind (plain or encrypted), path, and the choices made in the box,
including whether to delete the PikPak copy. An open box doesn't hold up the list.

**Check again at the start.** Just before an item runs, the page reads a fresh status. The folder must still be listed with
the same name, kind and path. Otherwise the item fails with "This folder has changed since you chose this." The engine's own
checks still apply, including the ones before a delete. For a subfolder that is not set up, the engine's path check is enough.
For Add folder there is no row yet, so the page runs `folders.identify` again with the same choice. If its case, its match in
PikPak or the set-up folders found inside differ from what the box was based on, the item fails with the same message.
If the status or the folder can't be read, the item fails with "The folder couldn't be checked." Nothing runs on an old status.

**One at a time.** The page sends the next item only when the previous call has answered.

**Waiting for a sync.** Nothing that changes a folder starts while a sync runs. When the sync ends, the list carries on by
itself, also with the window hidden in the tray. If a sync slips in first and the engine answers `locked`, the action never
began: the item goes back to the front of the list. This isn't a retry of a failure. One exception: for an encrypted folder,
`folders.forget` can answer `locked` after it has removed the folder, when a sync starts before the last step. So after a
`locked` answer to Remove from list, the page reads the status. If the folder is gone, the item succeeded, and the engine's
message is shown as its warning.

**Order.** Strictly the order of the clicks. Add folder, Start sync and Sync this folder each start their own sync, as
today. The next item waits until that sync has ended: until the status shows that the run started and ended, or until the
existing two-minute start limit passes without a run. Without this, a second launch could arrive before the first one holds
the sync lock. So after adding a large folder, later items can wait a long time, but the owner can keep clicking.

"Sync this folder" clicked during a sync waits in this list like everything else. Today the engine saves that request itself,
but the list couldn't then keep it ahead of a later Pause or Stop. If a sync slips in and the engine answers `queued`, the
item counts as done.

Resume keeps today's meaning: the folder syncs again from the next sync on. It doesn't start one.

**Clicking again.** A row's menu follows what the folder will be once its waiting items have run. After Stop sync is clicked,
the menu offers Start sync and Remove from list. The row shows a short note such as "Stop waiting".

- The opposite of an item that is still waiting removes that item instead of adding a second one. This applies to Pause and
  Resume, and to Start sync and Stop sync without delete, when it is the latest waiting item for that folder and no other
  waiting item concerns a folder inside or around it. "Start sync for all subfolders" is a separate action: it never cancels
  another item and is never cancelled by one, so a confirmed Stop can't be lost.
- The same action can't be added twice for one folder.
- A folder waiting to be removed from the list offers only Open folder.
- A folder waiting to be added has no row yet; the list shows it. Choosing the same folder again says it is already waiting.

**Failures.** A failed item stays in the list with its reason until dismissed. Waiting items for the same folder, or for
folders inside or around it, are not run and say "Not run: an earlier change failed." Unrelated items continue.

If Stop sync worked but the PikPak copy couldn't be deleted, today's retry box would interrupt the owner. The failed line gets
a **Delete again** button instead. It adds `folders.deleteRemote` as a new item. Nothing is retried without a click.
This counts as a failure for later items on that folder: a waiting Remove or Start is not run, because either one would make
deleting the copy impossible. **Delete again** goes away once the folder is started again or removed from the list.

If Stop sync with delete reaches its time limit, the page reads the status. If the folder is stopped, the line says "Stopped.
Deleting the PikPak copy couldn't be confirmed." with **Delete again**. Otherwise it's an ordinary failure.

If Add folder or Start sync is saved but its first sync is refused or put off (syncing paused, transfer limit reached), the
action itself succeeded. Later items still run. Its line stays with a warning; the folder syncs with a later run.

## What Home shows

The list sits above "Synced folders" and is hidden when empty.

```
Folder changes: 1 running, 3 waiting                      [Cancel waiting]
  ●  Photos      Deleting the PikPak copy…
  ○  Music       Stop sync                                [x]
  ○  Videos      Resume                                   [x]
  ○  Projects    Start sync                               [x]
  ○  D:\Scans    Add folder                               [x]
  !  Old docs    Stopped. The PikPak copy couldn't be deleted.   [Delete again] [x]
```

- During a sync, the heading adds "They start when the sync has finished."
- [x] removes a waiting item or dismisses a failed one. A running item has no [x].
- A successful item leaves the list. When the last one ends, one line says how many changes were made.
- A success with a warning stays, with its warning, until dismissed.
- Queue items don't write to `homeMsg` or `foldersMsg` while they run, so they can't overwrite each other.
- Changes of state are announced politely to screen readers, and redrawing keeps keyboard focus.

## Quitting

Closing the window hides it to the tray, as today. The list continues.

**Quit from the tray**

1. The app marks itself as quitting. The page empties its waiting list, and the Rust side refuses every new write action, so
   nothing waiting can slip in.
2. If no folder action is running, the app exits at once.
3. If one is running, the window hides and the tray tooltip says "Finishing a folder change, then closing". The app exits
   when the action ends, whether it worked or not. The action's existing time limit still applies: 2 minutes, or 5 minutes
   when it deletes the PikPak copy.
4. Opening the app during that time cancels the quit and shows the window. The dropped items don't come back.

"Folder action" here means the engine calls in the table above plus `folders.deleteRemote`. Other calls behave at Quit as they
do today, so an unfinished sign-in can't keep the app open.

A sync that has started runs as its own process and isn't tied to the app, as today. If the owner quits after Add folder or
Start sync is saved but before its first sync is launched, the folder stays set up and the next scheduled sync does the merge.

**App updates.** An update isn't installed while the list has running or waiting items. It waits, as it does for a sync.

**Restarting or shutting down Windows.** Waiting actions are lost, as on Quit. A running action can't be guaranteed: Windows
ends programs that take too long. If that interrupts Stop sync with delete, the folder can be left stopped with its PikPak
copy still there, because the engine saves the stop first. Files on this PC are not touched.

"Allowed to finish" means the app doesn't cut the action off. It can still fail for other reasons, such as no connection.

## Where the work goes

- `gui/ui/action-queue.js` (new): the list and its rules (order, opposites, dependent failures, expected state), with no page
  or Tauri code, so that it can be tested with `node --test`.
- `gui/ui/folders.js`: the listed actions split into "ask and add" and "run". `locked()` remains for the others.
- `gui/ui/app.js`, `index.html`, `app.css`: the list on Home, menus by expected state, waiting for a sync to end.
- `gui/ui/update.js`: hold an install while the list is busy.
- `gui/src-tauri/src/tray.rs`, `bridge.rs`, `main.rs`: finish, then exit.
- The PowerShell engine is not changed.

## Acceptance criteria

1. Five Stop sync clicks on five folders, each confirmed, run one after another without further input.
2. During a sync, Add, Pause, Resume, Stop, Start and Remove can be used. They run after the sync ends, with the window hidden too.
3. No two listed calls overlap, and no click on a listed action is ignored without a visible reason.
4. Two folders added in a row: the second is added only after the first one's sync has ended, and then starts its own sync.
5. Stop, then Remove from list, on one folder runs in that order. If Stop fails, Remove isn't run.
6. A failed item doesn't stop unrelated items.
7. A delete runs only for a confirmed item whose folder still has the same name, kind and path. An Add
   whose folder gives a different answer than the box showed isn't run.
8. `locked` puts an item back at the front and isn't shown as a failure.
9. Quit with only waiting items exits at once, shows nothing, and the next start has an empty list.
10. Quit during a running action: that action completes, no other write action starts, and then the app exits.
11. Opening the app while it finishes cancels the quit, and the list is empty apart from the running action.
12. The Home controls outside the list are off, with the reason, while the list is busy.

## Checks

- `node --test` for the list rules (criteria 1 to 8 and 12).
- `node tests/browser/run.mjs` with fake data for the list, menus, focus and hidden-window case.
- `cargo test` for refusing new writes and for exiting only after a running action ends (9 to 11), using a harmless child process.
- A manual check in the app with a local test folder. Anything against the owner's PikPak account needs their permission first.

## Left to the builder

Names, styling within the current look, how the page tracks that a launched sync has ended, and how the page learns of a quit.

## Calls made in this design, for the owner to check

- Repair, encryption changes and Sync now stay outside the list.
- After a failure, later actions on the same or related folders are not run.
- **Delete again** is a button on the failed line; it replaces today's box and never runs by itself.
- Opening the app while it finishes cancels the quit.
- Updates wait for the list to empty.
- "Sync this folder" clicked during a sync is now lost on quit, like the other waiting actions. Today it survives.
- If the PikPak copy can't be deleted, a waiting Remove or Start for that folder is not run.
