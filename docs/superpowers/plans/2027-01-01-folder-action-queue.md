# Folder Action Queue Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking. In this repo the Orca feature workflow controls execution: one implementer owns all application code and docs, one test writer works at the same time from this plan only and owns all test files, a third worker runs the checks, and a reviewer compares the result with the 12 acceptance criteria. No commit steps: the coordinator commits when the owner asks.

**Goal:** Folder actions on Home can be clicked at any time. They join a list, run one after another, and quitting finishes the running one and drops the rest.

**Architecture:** A pure module (`gui/ui/action-queue.js`) holds the list, its rules and a small runner. `folders.js` splits each listed action into "ask and add" and "run"; `app.js` draws the list and feeds the runner from the status polling that already exists. On the Rust side a gate (`quit/mod.rs`) is asked just before any write action starts its child process, so Quit can refuse what hasn't begun and wait for what has.

**Tech Stack:** Plain ES modules in `gui/ui` (`node --test`), headless Edge checks (`tests/browser`), Tauri 2 / Rust (`cargo test`).

**Spec:** `docs/superpowers/specs/2027-01-01-folder-action-queue-design.md` (approved). Read it with this plan. It wins if the two differ.

## Global Constraints

- The PowerShell engine is not changed: nothing under `scripts/` is edited.
- Reuse the status polling (3 / 10 / 60 s). Add no faster or separate polling loop.
- Nothing waiting is saved to disk. No failed action is retried without a click.
- A delete runs only for a confirmed item whose folder still has the same name, kind and path, and never starts after Quit.
- No live sync, migration or deletion against the owner's PikPak account, and don't launch the real app: dev builds use the live config. Checks use fixtures, fake data or local test folders, files of 1 MB or less.
- Don't use `git stash`. Don't open the live config.
- User-facing text is used exactly as written here. `…` in JS source is the existing `ELLIPSIS` constant.

## Review Focus

1. **A wait for a sync that ends unseen**: a very short run between two polls, or a failed status read in the middle. The list carries on after the first and neither starts nor fails anything during the second. Tests: `a run that ended between two polls lets the list go on`, `a failed read during a sync holds the list and fails nothing` (Task 1).
2. **The owner changes their mind while an item is being checked** (x, the opposite action, or Quit, before the call is sent). The item isn't run. Test: `an item removed during its check is not run` (Task 1).
3. **Look-alike paths**: `D:\Photos` and `D:\Photos2`, different case, a trailing backslash. Only real parents and children count as related. Test: `related folders are found by whole path parts` (Task 1).
4. **Two boxes at once**: an Add check finishes while a Stop box is open. The open box isn't replaced or answered; the second follows it. Test: `boxes take turns` (Task 4).
5. **Quit, then open again at once**, with the page too slow to have emptied its list. The dropped items still don't run. Test: `a_call_from_before_the_quit_is_refused_after_the_quit_was_cancelled` (Task 3).

---

## How it works today

- `locked()` (`gui/ui/folders.js:46`) ignores a click while `home.configBusy` is on. Menus switch most items off while `isRunning()` (`gui/ui/app.js:769-817`).
- `folders.js` keeps two module globals, `MSG` and `fromSettings`. They are unsafe once an Add box and a running item overlap.
- `openBox` (`app.js:33`) **replaces** an open box, answering it as cancelled.
- `requestRun` (`app.js:357`) sets `home.pendingRun` before a launch. `resolvePendingRun` (`run-status.js`) clears it when the run shows in the status, or after 2 minutes. `sync.folder` doesn't use it today.
- `pollStatus` (`app.js:205`) also runs with the window hidden; closing only hides the window (`main.rs:160`).
- `folders.add`, `start`, `stop`, `pause`, `resume`, `stopInside` answer `locked` only before anything is saved. `folders.forget` can answer it afterwards. `folders.stop` sets the stop on the folder and on every set-up folder inside it; `folders.start` clears it on that folder, or with `all` also on the ones inside (`GuiActions.ps1:1192`, `:1514`).
- Every write action waits for `WRITE_LOCK` in `bridge.rs:163`, then starts one PowerShell child. Tray Quit is `app.exit(0)` (`tray.rs:87`).

## Decisions

**The four points the design left open**

- **D1. Updates.** `update.js` installs from two places: right after a download when idle, and in `onStatus` when a waiting job sees `idle` (`update.js:54-61`, `:100-115`). Both get the same extra reason, `folders`, from a new optional dependency `listBusy`.
- **D2. Hidden window.** The list needs timers only to notice that a sync ended; the step from one action to the next follows the call's answer. Chromium checks long-hidden pages' chained timers [once a minute](https://developer.chrome.com/blog/timer-throttling-in-chrome-88), which is today's slowest poll anyway. Nothing in wry 0.57.1 or tauri-runtime-wry 2.12.3 suspends the page (no `TrySuspend` call), and hiding the window hides only the window, not the WebView. So a hidden list carries on within about a minute of a sync ending. Tauri's `backgroundThrottling` setting is unsupported on Windows; don't use it. This is from documentation and source, not measured in the app: owner check V40 confirms it.
- **D3. A launched sync started and ended.** `home.pendingRun` stays on until the run shows or 2 minutes pass, and holds the list. After that, `SyncRunning` holds it. Each item also begins with a status read that starts after the launch was answered. That read sees our process if it is still alive, because `Test-SyncRunning` (`Runtime.ps1:300`) matches any process running `Invoke-Sync.ps1`. This covers a run that ended between polls (its `RunId` is new: `Run.ps1:537-558`) and a scheduled sync in between. `sync.folder` and a successful tray **Sync now** set `pendingRun` too.
- **D4. Quit.** Rust decides, the page follows. `Gate::enter` is called after a write gets `WRITE_LOCK` and before its child starts, so writes already waiting for the lock are refused too. Each Quit raises an `epoch`. List calls carry the page's epoch, and the page takes a new epoch only when it has emptied its list. So a slow page can't start a dropped item after a cancelled Quit. Rust tells the page through the event `quit-state` `{quitting, epoch}`.

**Small gaps settled here**

- **D5.** An Add, Start or Sync item leaves the list once its sync is launched; the pending run then holds back the next one.
- **D6.** After `locked` the list tries again at a normal poll, 10 s later, never in a loop.
- **D7.** The list also waits while an encryption change runs. `folders.convert` starts a separate process and answers before the status shows it, so the list waits until `ConversionStamp` changes or 2 minutes pass.
- **D8.** Boxes take turns. Only one Add can be at the asking stage; meanwhile **Add folder** is off with "Finish adding the folder you chose first."
- **D9.** The re-check of an Add compares the case, the configured match, the PikPak match, and the path and kind of each set-up folder inside. It ignores whether those are paused or stopped, because the owner's own earlier items change that. If PikPak could be checked for the box but not now, the item fails with "The folder couldn't be checked."
- **D10.** An explicit encrypted add also fails as changed if it would now lie inside a syncing plain folder (`encryptRoute` no longer says `add`). Otherwise a Start that ran before it could leave a readable copy behind.
- **D11.** "Not run" goes to waiting items for the same folder or folders inside or around the one that failed. It isn't passed on from those to others.
- **D12.** **Delete again** replaces the failed line with the new item. It shows only while the folder is listed and will still be stopped after the waiting items.
- **D13.** A subfolder that isn't set up, with Stop sync waiting, offers **Start sync**, which removes the waiting Stop. If that isn't allowed, or the Stop already runs, the item is off with "Waiting for your folder changes to finish."
- **D14.** A refused or unconfirmed `sync.startTargets` after a save is a warning, not a failure.
- **D15.** A new folder is revealed on Home only when nothing else is running or waiting.
- **D16.** Quit also clears failed and warning lines, so after a cancelled Quit only the running item is left (criterion 11).
- **D17.** Resume can't tell from the status whether a folder inside was paused on its own, so folders inside keep the paused state the status last gave.
- **D18.** Refusals during Quit are not logged and show no Windows message.

**Consequence to know:** if the owner adds `D:\A\B` and then `D:\A` before the first has run, the second fails with "This folder has changed since you chose this.", because its box didn't list B. That is the design's rule.

## File structure

| File | Owner | Purpose |
|---|---|---|
| `gui/ui/action-queue.js` (new) | implementer | List, rules, texts, hold reasons, runner. No page or Tauri code |
| `gui/ui/folders.js` | implementer | Ask and add; check and run one item |
| `gui/ui/run-status.js` | implementer | Pending conversion next to pending run |
| `gui/ui/app.js`, `index.html`, `app.css` | implementer | The list on Home, menus, wiring, box turns |
| `gui/ui/tree.js`, `bridge.js`, `sync-folder.js`, `update.js` | implementer | Reason for "off"; epoch; drop `scopeText`; hold updates |
| `gui/src-tauri/src/quit/mod.rs` (new) | implementer | The gate |
| `gui/src-tauri/src/bridge.rs`, `tray.rs`, `main.rs` | implementer | Use the gate (includes their inline tests, which only need to keep compiling) |
| `docs/README.md`, `docs/HANDOFF.md`, `docs/OPEN-REQUIREMENTS.md` | implementer | Docs, owner checks |
| `tests/js/action-queue.test.mjs`, `tests/js/folder-actions.test.mjs` (new) | test writer | Tasks 1 and 2 |
| `tests/js/folder-sync-start`, `encrypted-add`, `app-state`, `run-status`, `sync-folder`, `tree`, `tree-view`, `update` `.test.mjs` | test writer | Update to the new behaviour |
| `tests/browser/*.mjs`: `queue.mjs` (new), fake data in `preview.mjs`, `page.mjs`, `menus.mjs`, `run.mjs` and the other checks | test writer | Task 4 |
| `gui/src-tauri/src/quit/tests.rs` (new) | test writer | Task 3. `cargo test` can't compile until it exists |

The implementer doesn't create or edit a test file; the test writer doesn't edit the others. A mismatch goes to the coordinator.

---

### Task 1: The list and its rules

**Files:**
- Create: `gui/ui/action-queue.js` (implementer)
- Modify: `gui/ui/run-status.js` (implementer)
- Test: `tests/js/action-queue.test.mjs` (new), `tests/js/run-status.test.mjs` (test writer)

**Interfaces — Consumes:** `normPath`, `isUnder` from `tree.js`; `ELLIPSIS` from `util.js`.

**Interfaces — Produces:**

```js
// What a click adds.
// Request = { kind, name, private: boolean|null, path, setUp: boolean, deleteRemote?: boolean, add?: AddChoice }
//   kind: 'add'|'pause'|'resume'|'stop'|'stopInside'|'start'|'startAll'|'forget'|'sync'|'deleteRemote'
//   setUp: true when the folder had a row (then name, private and path are re-checked); false for 'add',
//          'stopInside' and a 'sync' of a subfolder that isn't set up. For 'add', name is the path.
// AddChoice = { args, explicit: boolean, identifyEncrypted: boolean, basis: Basis }   (Task 2)
// Item = Request + { id, state: 'waiting'|'running'|'failed'|'warning', text, detail, again: boolean }
// Outcome = { result: 'done', warning?, preview?: true, reveal?: path }
//         | { result: 'failed', text, detail?, again?: true } | { result: 'locked' } | { result: 'dropped' }

export const CHANGED = 'This folder has changed since you chose this.';
export const NOT_CHECKED = "The folder couldn't be checked.";
export const NOT_RUN = 'Not run: an earlier change failed.';
export const LIST_BUSY = 'Waiting for your folder changes to finish.';

export function createQueue(): {
  add(request): { result: 'added'|'cancelled'|'duplicate', item, text }, // text: why, for 'duplicate'; else ''
  alreadyText(kind, path): string|null,   // the duplicate text, without adding
  items(): Item[],                        // running, then waiting in order, then failed and warning
  next(): Item|null,                      // first waiting item; null while one runs
  begin(id): boolean,                     // false when the item is gone or isn't first any more
  finish(id, outcome): void,
  remove(id): boolean,                    // waiting, failed or warning; never running
  cancelWaiting(): void,
  quit(): void,                           // keeps only a running item; resets the count
  counts(): { running, waiting, failed, warning },
  busy(): boolean,                        // running or waiting
  expectedRows(rows): row[],              // status rows as they will be once running and waiting items ran
  waitingStopInside(path): Item|null,
  canCancelStopInside(path): boolean,     // the opposite rule allows it
  note(path): string|null,                // 'Stop waiting', from the folder's latest waiting item
  takeMade(): number|null                 // changes made, once, when nothing runs or waits any more; else null
}
export const sameFolder = (item, rows) => boolean;      // a row with the same name, private and path
export const related = (a, b) => boolean;               // paths: same, inside or around
export function labelOf(item): string;                  // 'Stop sync'
export function runningText(item): string;              // 'Stopping…'
export function doneText(item): string;                 // 'Stopped.'
export function headingText(counts): string;
export function madeText(n): string;
export function canDeleteAgain(item, expectedRows): boolean;
export function addBasis(identifyAnswer, kind): Basis;  // kind: 'synced'|'encrypted'; plain data, see D9
export function compareBasis(was, now): null | CHANGED | NOT_CHECKED;
// why the list can't start anything now
export function holdReason({ status, pendingRun, conversionPending, outside, quitting }):
  null | 'quitting' | 'outside' | 'sync' | 'conversion';
export function createRunner({ queue, hold, check, run, changed, locked }): { kick(): Promise<void> };
//   hold(): a holdReason; check(item): Promise<null | failure text>; run(item): Promise<Outcome>;
//   changed(item|null): after every change of state; locked(): after a 'locked' outcome

// run-status.js
export function startPendingConversion(status, now): { stamp, expires };   // now + 2 min, like startPendingRun
export function resolvePendingConversion(pending, status, now): 'observed' | 'starting' | 'timeout';
//   'observed': status.ConversionActive, or status.ConversionStamp differs from stamp
```

**Texts**

| kind | label | running | note | done |
|---|---|---|---|---|
| add | Add folder | Adding… | none | Added. |
| pause | Pause syncing | Pausing… | Pause waiting | Paused. |
| resume | Resume | Resuming… | Resume waiting | Resumed. |
| stop, stopInside | Stop sync | Stopping… | Stop waiting | Stopped. |
| stop with delete | Stop sync and delete from PikPak | Deleting the PikPak copy… | Stop waiting | Stopped. |
| start | Start sync | Starting… | Start waiting | Started. |
| startAll | Start sync for all subfolders | Starting… | Start waiting | Started. |
| forget | Remove from list | Removing… | Remove waiting | Removed from the list. |
| sync | Sync this folder | Starting the sync… | Sync waiting | Sync requested. |
| deleteRemote | Delete the PikPak copy | Deleting the PikPak copy… | Delete waiting | Deleted. |

- Heading: `Folder changes: 1 running, 3 waiting`, leaving out a zero part; `Folder changes` when both are zero.
- Made: `1 folder change made.` / `4 folder changes made.`
- Duplicate: `<label> is already waiting for <name>.` or `<label> is already running for <name>.` For an add: `<path> is already waiting to be added.` or `<path> is already being added.`

**Rules the design doesn't spell out as code**

- `add` tries the opposite rule first, then the duplicate rule (same kind and same path, waiting or running; the two kinds of stop count as one). Opposites: pause/resume; stop without delete or stopInside/start. The item removed must be the latest waiting item for that path, and no other waiting item may be strictly inside or around it.
- `expectedRows` returns copies and applies the running item, then the waiting ones. Stop: `OwnStopped` on the folder and all inside. Start: clears it on the folder. startAll: also inside. Pause: `Paused` on the folder and all inside. Resume: clears it on the folder; folders inside go back to the value in `rows`. Forget: the row stays with `Removing: true` and no longer counts as a parent. Then recompute `Stopped`, `StoppedBy` (the `Local` of the top-most folder around it with `OwnStopped`, else null), `StoppedInside` and `TopLevel`.
- `finish`: `done` removes the item and counts it, or turns it into a `warning` line (text = `warning`) that is also counted. With `preview` the line stays and isn't counted. `failed` marks waiting related items failed with `NOT_RUN`. `locked` makes the item waiting again, in front. `dropped` removes it silently.
- `compareBasis`: PikPak unchecked now but checked then gives `NOT_CHECKED`; otherwise different data gives `CHANGED`. PikPak is unchecked when the identify answer has a `warning`.
- `holdReason` checks in the order of its return type. `'sync'`: `pendingRun`, `status.SyncRunning` or `status.Situation === 'running'`, from the last status that could be read.
- Runner pass: take `next()`; stop if `hold()`; `check`; if the item is gone or no longer `next()`, start over; stop if `hold()`; failure text means `finish` as failed; else `begin`, `run`, `finish`. After `locked`, call `locked()` and end the pass. A `kick` during a pass returns the same promise and makes the pass look once more before it ends, except after `locked`. A throw from `check` counts as `NOT_CHECKED`, from `run` as `That change couldn't be done. Try again.`

- [ ] **Step 1 (test writer): write the failing tests** in `action-queue.test.mjs`, using a fake `check` and `run` with promises the test releases.

| Test | Asserts |
|---|---|
| `five confirmed stops run one after another` | one `kick()`; `run` order is the click order; never two open at once (criteria 1, 3) |
| `nothing starts during a sync, then the list carries on` | `hold` = 'sync': no `check`, no `run`; null and a `kick`: runs |
| `the second of two adds waits for the first one's sync` | `run` of the first sets a pending run; the second starts only after `hold()` is null again |
| `a run that ended between two polls lets the list go on` | with `startPendingRun`/`resolvePendingRun`: new `RunId`, `SyncRunning` false gives 'observed', then `holdReason` null |
| `a failed read during a sync holds the list and fails nothing` | last status has `SyncRunning: true`: 'sync'; item still waiting |
| `locked puts the item back in front` | order kept, state 'waiting', `failed` 0, `run` called once, `locked()` called once, also with a `kick` during the pass |
| `a failed stop keeps the waiting remove from running` | Stop A, Remove A, Pause inside A, Pause B: the two on A get `NOT_RUN`, B runs (criteria 5, 6) |
| `an item removed during its check is not run` | for `remove`, the opposite action, `cancelWaiting` and `quit` |
| `related folders are found by whole path parts` | `D:\Photos` with `d:\photos\` and `D:\Photos\2025` true; with `D:\Photos2` false |
| `the opposite cancels only the latest waiting item` | pause/resume and stop/start; not with delete; not with a waiting item inside or around; never for startAll; not for a running item |
| `the same action is not added twice` | waiting and running texts as above; items unchanged |
| `expected rows after stop, start, pause, resume and remove` | a parent with two children, one already stopped; the input rows are unchanged |
| `quit keeps only the running item` | waiting, failed and warning gone; `takeMade()` later counts only what ended after it |
| `made is told once, after the last item` | null while busy; number once; null again; preview not counted |
| `an add is compared by case, matches and folders inside` | a change in each gives `CHANGED`; a folder inside now paused gives null; `warning` only now gives `NOT_CHECKED`, in both null |
| `delete again goes away once the folder is started or removed` | also while that Start or Remove waits |
| `texts` | every row of the table, heading and made variants |

In `run-status.test.mjs`: `a started conversion is waited for` (active, changed stamp, unchanged, 2 minutes).

- [ ] **Step 2: run** `node --test tests/js/action-queue.test.mjs`. Expected before the code exists: FAIL, module not found.
- [ ] **Step 3 (implementer): write `action-queue.js`** and the two functions in `run-status.js`.
- [ ] **Step 4: run** `node --test tests/js/action-queue.test.mjs tests/js/run-status.test.mjs`. Expected: PASS.

---

### Task 2: Ask, check and run in `folders.js`

**Files:**
- Modify: `gui/ui/folders.js`, `gui/ui/sync-folder.js`, `gui/ui/bridge.js` (implementer)
- Test: `tests/js/folder-actions.test.mjs` (new), `folder-sync-start.test.mjs`, `encrypted-add.test.mjs`, `sync-folder.test.mjs` (test writer)

**Interfaces — Consumes:** Task 1.

**Interfaces — Produces:**

```js
// Hooks (initFolderBoxes). New: expectedRows, outsideWhy, alreadyAdding, enqueue, freshStatus, startFolderSync, epoch.
// confirmBox, chooseBox, rows(), isBusy(), setBusy(on), refresh(), reveal(path), refreshSoon(),
// startTargetedSync(keys)          as today
// expectedRows(): row[]
// outsideWhy(): string|null        why an outside change can't start now
// alreadyAdding(path): string|null the queue's alreadyText('add', path)
// enqueue(request): void
// freshStatus(): Promise<status|null>   a status read begun now; null when it couldn't be read
// startFolderSync(path): Promise<answer>   sync.folder, tracked as a pending run; rejects like call()
// epoch(): number|undefined

// Ask, then hooks.enqueue. None of these uses locked() or writes a progress line, except the Add check.
export function syncFolder({ name, private, path, setUp });
export function pauseFolder(row, pause);
export async function stopFolder(row);
export async function stopInsideFolder(child, view);
export function startFolder(row, all);
export async function forgetFolder(row);
export function deleteAgain(item);               // enqueues a 'deleteRemote' request for the same folder
export async function addFolder();
export async function addEncryptedFolder(path);  // the msgId parameter goes; messages go to #foldersMsg

export async function checkAction(item): Promise<null | string>;
export async function runAction(item): Promise<Outcome>;

// bridge.js: a third option on call() and callFull()
call(action, args, { preview, epoch });          // epoch is put in the gui_action arguments only when it is a number
```

Locate, Use this folder anyway, Choose, Give a new ID and Keep both keep `locked()` and their messages. `MSG` and `fromSettings` become explicit parameters. The boxes' wording doesn't change, except that the retry box after a failed delete is removed. `scopeText` and its tests are removed: nothing shows it any more, and Home's status names the folder being synced.

**Adding**

- After the folder is picked: if `alreadyAdding(path)` has a text, show it in `#foldersMsg` as a problem and stop.
- "Checking the folder…" stays in `#foldersMsg` until the box opens, then the line is cleared.
- Cases `new` and `reconnect`, and every explicit encrypted add that reaches `addNewEncrypted`, are enqueued with the `folders.add` arguments used today (`reviewed: true` included when explicit), the `encrypted` value of the last identify call, and `addBasis(thatAnswer, kindChosen)`.
- Cases `moved` and `copy` that lead to a Locate, Keep both or same-ID box are outside changes. If `outsideWhy()` is set, show one of these in `#foldersMsg` as a problem instead of the box; else run the box and its calls inside `locked()`:
  - `<path> looks like '<name>', which has moved. Add it again when nothing is waiting and no sync is running.`
  - `<path> has the same ID as '<name>'. Add it again when nothing is waiting and no sync is running.`

**Checking** (`checkAction`)

1. For an add: `folders.identify` again with the same `encrypted` value. A rejection gives `NOT_CHECKED`; else `compareBasis`.
2. `freshStatus()`: null, or `Situation === 'config-error'`, gives `NOT_CHECKED`.
3. `setUp` items: `sameFolder` or `CHANGED`. Explicit encrypted adds: `encryptRoute(path, rows) === 'add'` or `CHANGED`.

**Running** (`runAction`; every call passes `epoch`)

| kind | call | differs from the general rule |
|---|---|---|
| pause / resume | `folders.pause` / `folders.resume` `{name, private}` | |
| stop | `folders.stop` `{name, private}`, plus `deleteRemote: true` when chosen | `data.remote.error`: failed, `Stopped. The PikPak copy couldn't be deleted.`, detail = that error and any warning, `again`. Timed out with delete: `freshStatus()`; if the folder is stopped: failed, `Stopped. Deleting the PikPak copy couldn't be confirmed.`, `again` |
| stopInside | `folders.stopInside` `{path}` | |
| start / startAll | `folders.start` `{name, private, all}` | then launch |
| forget | `folders.forget` `{name, private}` | `locked`: `freshStatus()`; row gone: done with the engine's message as warning; status unreadable: failed `NOT_CHECKED`; row there: locked |
| sync | `startFolderSync(path)` | `queued` counts as done |
| add | `folders.add` with the stored arguments | then launch; `reveal: path` |
| deleteRemote | `folders.deleteRemote` `{name, private}` | every failure has `again`: `The PikPak copy couldn't be deleted.` with the message as detail; timed out: `Deleting the PikPak copy couldn't be confirmed.` |

General rule: code `locked` gives `locked`; `quitting` gives `dropped`; any other rejection gives failed with the engine's message, or today's fallback text. An envelope warning gives done with `doneText(item) + ' ' + warning`. An answer with `preview` lines gives done, `preview: true`, `Preview: <lines> Nothing was changed.`

Launch: `refresh()`, then `startTargetedSync(data.syncTargets)` as `syncAfter` does today. If it didn't start, or anything was deferred or dropped, the outcome is done with a warning: `doneText(item)` followed by the same messages `syncAfter` shows now. Share this with `syncAfter`, which Locate and Keep both still use.

- [ ] **Step 1 (test writer): write the failing tests.** In `folder-actions.test.mjs`, with a fake `window.__TAURI__` as in `folder-sync-start.test.mjs`:

| Test | Asserts |
|---|---|
| `a confirmed stop is added with its choices and calls nothing` | request has name, private, path, `setUp: true`, `deleteRemote: true`; no engine call; a cancelled box adds nothing |
| `pause, resume, start and sync are added without a box` | one request each, also while `isBusy()` is true |
| `a row that changed name, kind or path fails as changed` | `CHANGED` for each of the three; null when equal |
| `an unreadable status fails the check` | null and `config-error` give `NOT_CHECKED` |
| `an add is identified again with the same choice` | `encrypted` equal to the box's; a different case gives `CHANGED`; rejection gives `NOT_CHECKED` |
| `an encrypted add that now lies in a syncing plain folder fails as changed` | D10 |
| `a stop whose delete failed offers delete again` | text, detail, `again`; exactly one call; no box |
| `a stop with delete that timed out reads the status` | both branches |
| `remove that answers locked after the folder is gone is done` | warning is the engine's message; still listed gives `locked`; unreadable gives failed |
| `locked and quitting are not failures` | `locked`, `dropped`, for every kind except a forget whose row is gone |
| `a saved start whose sync is refused is done with a warning` | also for deferred items and a timeout |
| `moved and same-ID adds wait for the list` | texts above, no box, when `outsideWhy()` is set; today's box when null |
| `every call carries the page's epoch` | `epoch` in the `gui_action` arguments; absent for calls outside the list |

Update the two existing files to drive `addFolder` / `startFolder` followed by `runAction` on the captured request. Keep their Locate and Keep both cases as they are.

- [ ] **Step 2: run** `node --test tests/js/folder-actions.test.mjs`. Expected before the code exists: FAIL.
- [ ] **Step 3 (implementer): change the three files.**
- [ ] **Step 4: run** `node --test`. Expected: PASS apart from tests listed under Tasks 4 and 5 that are still open.

---

### Task 3: Finish, then exit

**Files:**
- Create: `gui/src-tauri/src/quit/mod.rs`, ending with `#[cfg(test)] mod tests;` (implementer)
- Modify: `gui/src-tauri/src/bridge.rs`, `tray.rs`, `main.rs` (implementer)
- Test: `gui/src-tauri/src/quit/tests.rs` (new, test writer)

**Interfaces — Produces:**

```rust
// quit/mod.rs
pub static GATE: Gate;                                  // Gate::new() is const
pub struct Gate { /* one mutex: quitting, exiting, folder action running, epoch */ }
#[derive(Debug, PartialEq, Eq)] pub enum Quit { Now, Finishing }
impl Gate {
    pub const fn new() -> Gate;
    pub fn on_exit(&self, f: impl Fn() + Send + Sync + 'static);  // what "exit" does; called at most once
    pub fn epoch(&self) -> u64;                         // starts at 0
    pub fn is_quitting(&self) -> bool;                  // from request() until cancel(), and while exiting
    pub fn enter(&self, action: &str, asked: u64) -> Option<Pass<'_>>;  // None: refused
    pub fn request(&self) -> Quit;
    pub fn cancel(&self) -> bool;                       // true when a Quit was cancelled
}
pub struct Pass<'a> { /* dropping it ends the action */ }
pub fn is_folder_action(action: &str) -> bool;
pub fn refusal() -> serde_json::Value;
// {"ok":false,"error":{"code":"quitting","message":"PikPak Sync is closing. Nothing was changed."}}

// bridge.rs
pub fn run_on(gate: &Gate, repo_root: Option<&Path>, action: &str, args: &Value, preview: bool) -> Result<Value, String>;
pub fn run(repo_root, action, args, preview) -> Result<Value, String>;      // unchanged signature: run_on(&GATE, ..)
pub async fn run_async(gate: &'static Gate, repo_root: Option<PathBuf>, action: String, args: Value, preview: bool,
                       epoch: Option<u64>) -> Result<Value, String>;
```

- Folder actions: `folders.add`, `pause`, `resume`, `stop`, `stopInside`, `start`, `forget`, `deleteRemote`, `sync.folder`, `sync.startTargets`.
- `enter` refuses every write while quitting or exiting. It also refuses a **folder action** whose `asked` isn't the current epoch. Other writes that waited through a cancelled Quit still run, as the folder watcher and Settings rely on them. Reads never ask the gate.
- `bridge` takes `asked` (the page's epoch, else `gate.epoch()`) **before** waiting for `WRITE_LOCK` and calls `enter` after getting it. A refusal is `Ok(refusal())`. It isn't logged. The `Pass` lives until the child has ended, whether it worked, failed or timed out.
- `request()` raises the epoch, except on a second Quit. With no folder action running it runs the exit function and returns `Now`; else `Finishing`, and dropping the `Pass` runs it. The exit function runs outside the mutex. After that, `cancel()` returns false and everything is refused.

**Wiring**

- `gui_action` gets `epoch: Option<u64>`. `AppInfo` gets `quit_epoch: u64`. `setup` calls `GATE.on_exit` with `handle.exit(0)`, which may be called from any thread.
- Tray Quit: `GATE.request()`. On `Finishing`: hide the window, set the tooltip to `Finishing a folder change, then closing`, emit `quit-state` `{ "quitting": true, "epoch": <new> }`.
- `show_main_window` first calls `GATE.cancel()`; when true it emits `quit-state` `{ "quitting": false, "epoch": <current> }`. All ways of opening the window already go through it. A `--minimized` second start doesn't, so it doesn't cancel.
- `set_tray_status` does nothing while quitting and returns `Ok(())`. `report` returns early for code `quitting`.

- [ ] **Step 1 (test writer): write the failing tests.** Fixture: a temp folder whose `scripts\Invoke-GuiAction.ps1` reads stdin, writes `begun-<action>` next to itself, waits until a file `go` exists (at most 30 s), then prints `{"ok":true,"data":{}}`. Give each test its own leaked `Gate` and a counter in `on_exit`. Allow 60 s for waits, since `WRITE_LOCK` is shared with other tests.

| Test | Asserts |
|---|---|
| `quit_with_nothing_running_exits_at_once` | `Quit::Now`, exits 1; a later `enter` is refused (criterion 9) |
| `quit_waits_for_the_running_folder_action_then_exits_once` | start `folders.pause` through `run_async`; after `begun-folders.pause`: `Finishing`, exits 0; create `go`: answer `ok: true`, exits 1 (criterion 10) |
| `a_write_waiting_for_the_lock_is_refused` | `folders.stop` queued behind the above before Quit: answer equals `refusal()`, no `begun-folders.stop` |
| `no_other_write_starts_while_quitting` | `config.save` through `run_on` refused; a read (`status`) still runs |
| `a_failed_or_timed_out_action_still_lets_the_app_exit` | drop a `Pass` in a panicking thread; exits 1 |
| `opening_the_app_cancels_the_quit` | `cancel()` true; action ends: exits 0; a new call with the new epoch runs (criterion 11) |
| `a_call_from_before_the_quit_is_refused_after_the_quit_was_cancelled` | `folders.stop` with the old epoch refused; `config.save` with the old epoch passes |
| `a_second_quit_changes_nothing` | epoch the same, `Finishing`, one exit in the end |
| `another_write_does_not_hold_the_quit` | a `Pass` for `setup.signin` alone: `Now` |
| `folder_actions_are_write_actions` | the ten above, each also `bridge::is_write_action`; `config.save` isn't one |

- [ ] **Step 2: run** `cargo test --manifest-path gui/src-tauri/Cargo.toml quit::`. Expected before the code exists: it doesn't compile.
- [ ] **Step 3 (implementer): write the gate and the wiring.** Update the two `run_async` calls in `bridge.rs`'s inline tests to the new signature.
- [ ] **Step 4: run** `cargo test --manifest-path gui/src-tauri/Cargo.toml`. Expected: PASS, no new warnings, and the 84 tests that passed before still pass.

---

### Task 4: The list on Home

**Files:**
- Modify: `gui/ui/app.js`, `index.html`, `app.css`, `tree.js` (implementer)
- Test: `tests/browser/queue.mjs` (new), `preview.mjs`, `page.mjs`, `menus.mjs`, `run.mjs`, `press.mjs`, `reveal.mjs`, `keyboard.mjs`, `browsing.mjs`; `tests/js/app-state.test.mjs`, `tree.test.mjs`, `tree-view.test.mjs` (test writer)

**Interfaces — Consumes:** Tasks 1 to 3.

**Interfaces — Produces (the page as the tests see it):**

```html
<!-- directly above the "Synced folders" heading -->
<section id="queue" aria-labelledby="queueTitle" hidden>
  <div class="qhead">
    <h4 class="section" id="queueTitle" tabindex="-1"></h4>
    <button class="btn btn-quiet" id="queueCancel" type="button">Cancel waiting</button>   <!-- hidden when none wait -->
  </div>
  <p class="small" id="queueNote" hidden>They start when the sync has finished.</p>
  <div class="folders" id="queueList"></div>
</section>
<p class="msg" id="queueMsg" aria-live="polite" hidden></p>
<p class="visually-hidden" id="queueLive" aria-live="polite"></p>
```

- One `.qrow` per item in `#queueList`, in `items()` order, with `data-folder-key="q|<id>"` and `data-state`. Inside: `.qmark` (`●` running, `○` waiting, `!` failed and warning, `aria-hidden`), `.qname` (name; path in `title`), `.qtext` (`runningText`, `labelOf`, or the item's text), `.qdetail` when there is a detail, then the buttons.
- Buttons: `Delete again` (`data-focus-key="again"`) when `canDeleteAgain`; `×` (`data-focus-key="remove"`) on all but a running item, with `aria-label` `Cancel <label> for <name>` when waiting and `Dismiss the message about <name>` otherwise.
- `#queueNote` shows when something waits and the hold reason is `sync`.
- `#queueMsg` shows `madeText(n)` as a done line. `#queueLive` gets `<name>: <label>, waiting`, `<name>: <running text>` or `<name>: <text>` at each change.
- Redraw with `replaceKeepingFocus` (fallback `#queueTitle`; `#statusTitle` when the list goes away). Hold it during a press with `heldByPress()`.
- A row with waiting items has `.hnote-wait` with `queue.note(path)`, also for a subfolder that isn't set up.

**Menus**

- `openFolderMenu`, `goButton` and `openSubMenu` use `expectedRows(statusRows())` (`childView` with those rows). Names, state pills and issues keep showing the present state. `Removing`: only **Open folder**.
- Listed actions are never off because a sync runs. **Sync this folder** is off only when paused, as today; `CanQueue` is no longer used here.
- Repair, Make encrypted, Remove encryption, Locate…, Use this folder anyway, Choose…, Reorganise… and Sync now are off with `LIST_BUSY` while `queue.busy()`, else with the running text during a sync as today. `subKindChange(view, running, listBusy = false)`: `view.stopWhy` first, then `LIST_BUSY`, then the running text.
- Subfolder with Stop sync waiting: D13.

**Wiring**

- `outsideWhy()`: `LIST_BUSY` when the list is busy; `RUNNING_TIP` for a sync or a pending run; `Another change is running. Try again when it has finished.` while `home.configBusy`; else null. `changeKind` (also from Settings) and `repairFolder` show it in their message line instead of starting. `repairFolder` now also sets `configBusy` from its box to the end of its call.
- `addEncrypted`: if `encryptRoute` says `change` for the present or the expected rows and `outsideWhy()` is set, say `Encrypting <path> changes a folder that is already synced. Add it again when nothing is waiting and no sync is running.` in `#foldersMsg`.
- `hold()` = `holdReason` with `outside: home.configBusy || mig.open`. Kick the runner: after `enqueue`; at the end of `pollStatus`, once `home.inflight` is cleared; when `configBusy` goes off; when the migration box closes; after a cancelled Quit.
- The runner's `run` calls `runAction`, then awaits `refreshAfterChange()` for every kind but add and start, which refresh before their launch, and not after `locked` or `dropped`. `reveal` only when `!queue.busy()` after the finish.
- `freshStatus()`: wait for a poll in flight, then `pollStatus()`; null when `home.error`.
- `pollSoon(ms = 3000)`; `locked` calls `pollSoon(10000)`.
- `startFolderSync(path)`: sets `home.pendingRun` from the present status, calls `sync.folder`, keeps it on `started` and on a timeout, clears it on `queued`, a preview or any other rejection.
- `requestRun` clears `homeMsg` only for `sync.start` and passes the epoch.
- A successful tray `sync.start` sets `home.pendingRun` when there is none. A started conversion sets `home.pendingConversion`, cleared in `pollStatus` once it is no longer `starting`.
- `quit-state`: when quitting, `queue.quit()` first, then take the epoch; when not, `updateTray()` and kick. The epoch is the last event's, else `app.info?.quit_epoch`. `enqueue` does nothing while quitting.
- `enqueue` shows a duplicate's text in `#foldersMsg` as a problem.
- `openBox` called while a box is open waits until that box has closed, in order. Update its comment.
- **Add folder** is off while one Add is at the asking stage (`home.adding`), with the title from D8, and gets its focus back if it was lost.

**Existing tests limit the code:** every new `home.x` goes into the `home` literal. Between `function renderBackupNote()` and `function pillClass(` only the names `app-state.test.mjs` supplies may be used, so the epoch there comes from `home` and `app`, and Sync now is switched off where its button is made. `start()` stays as it is. Keep `setTimeout(pollStatus, …)` with that function's name.

- [ ] **Step 1 (test writer): extend the fake.** `preview.mjs`: `event.listen` keeps handlers and `fake.emit(name, payload)` calls them; `app_info` has `quit_epoch: 0`; the status has `RunId`, `RunKind`, `RunStamp`, `ConversionActive`, `ConversionStamp`; the listed actions change the fake status as the engine would. `menus.mjs`: `+` stays only on the outside items, `~` goes, and a mode `list busy` expects `LIST_BUSY` on those.
- [ ] **Step 2 (test writer): write `queue.mjs`** and add it to `run.mjs`:

| Check | Asserts |
|---|---|
| `five stops, five boxes, one after another` | five `folders.stop` calls in order, each after the last was answered; `#queue` hidden; `5 folder changes made.` |
| `clicks during a sync wait, also hidden` | `SyncRunning` true: Add, Pause, Resume, Stop, Start, Remove all add rows, no call, `#queueNote` shown; `document.hidden` true, sync over, `poll()`: all run |
| `two adds, each with its own sync` | the second `folders.add` only after the first run started and ended in the status |
| `the menu follows what is waiting` | after Stop: Start sync and Remove from list, `Stop waiting` on the row; Start takes it back; after Remove: only Open folder |
| `outside controls are off while the list is busy` | each of them, with `LIST_BUSY` as title (criterion 12) |
| `a failed delete offers Delete again` | line text and detail; no dialog; a click sends `folders.deleteRemote` once; gone after Start |
| `boxes take turns` | the Add box opens only after the open Stop box closed; the Stop answer is kept |
| `queue items leave the other messages alone` | `#homeMsg` and `#foldersMsg` unchanged through a run with a failure |
| `focus stays` | on `×` of another row through a redraw; to `#queueTitle` when its row goes |
| `a quit empties the list` | `fake.emit('quit-state', {quitting: true, epoch: 1})` with one call held: only the running row is left; after `quitting: false` nothing dropped is sent and the next call has `epoch: 1` |
| `no sideways scroll at 860 and 430` | with a long name and a long reason |

- [ ] **Step 3: run** `node tests/browser/run.mjs`. Expected before the code exists: FAIL in `queue` and `menus`.
- [ ] **Step 4 (implementer): build it.** Styling stays within the present tokens and the `.folders` look. Add `.visually-hidden`.
- [ ] **Step 5: run** `node --test` and `node tests/browser/run.mjs`. Expected: PASS, except `update.test.mjs` if Task 5 isn't done.

---

### Task 5: Updates wait for the list

**Files:**
- Modify: `gui/ui/update.js`, `gui/ui/app.js` (implementer)
- Test: `tests/js/update.test.mjs` (test writer)

**Interfaces — Produces:** `createUpdates({ invoke, say, confirmBox, now, listBusy = () => false })`. When the status is idle and `listBusy()` is true, the reason is `folders` and the text is `Update to <version> will start when your folder changes are finished.` `app.js` passes `() => queue.busy() || !!home.pendingRun`. `idleFrom` and `update_install` don't change.

- [ ] **Step 1 (test writer): write the failing tests.** `a downloaded update waits for the folder changes` (idle status, `listBusy` true: no `update_install`, banner text as above). `it installs at the first idle status after the list is empty` (one `update_install`). Keep the existing calls without `listBusy`.
- [ ] **Step 2 (implementer): apply the reason in `onStatus` and after the download.**
- [ ] **Step 3: run** `node --test`. Expected: PASS.

---

### Task 6: Docs and the whole check

**Files:** `docs/README.md`, `docs/HANDOFF.md`, `docs/OPEN-REQUIREMENTS.md` (implementer)

- [ ] **Step 1: README.** Near line 108: what Quit does now. **Sync this folder** (134): during a sync it waits on Home and is lost on Quit. **Stop sync, Start sync** and **Remove from list** (276-298): they can be clicked during a sync; drop "offered when no sync is running" and the refusal on Start. Add a short **Folder changes** section: order, cancelling, failures, Delete again, what is off meanwhile.
- [ ] **Step 2: HANDOFF.** Replace "offers one immediate retry of the deletion" (lines 110-111). Add where the list, the gate and the epoch live, and D2's hidden-window note.
- [ ] **Step 3: OPEN-REQUIREMENTS.** Add two owner checks. Both use local test folders of 1 MB or less, and need the owner's permission because they run the real app and its PikPak account:
  - **V40, list and hidden window.** During a sync add five changes, close the window for at least ten minutes including the end of the sync, then open it. All ran in order, the first within about a minute of the sync's end.
  - **V41, Quit.** Quit with only waiting items: closes at once, empty list at the next start. Quit during Stop sync: the tooltip, then it closes. The same, opening the app before it ends: it stays open, the others don't come back.
- [ ] **Step 4 (check runner): run everything.**

| Command | Expected |
|---|---|
| `node --test` | 0 failures (174 passed before this work) |
| `node tests/browser/run.mjs` | 0 failed, every session finished (485 checks before) |
| `cargo test --manifest-path gui/src-tauri/Cargo.toml` | 0 failures (84 passed, 2 ignored before) |
| `git status --short -- scripts` | no output |

---

## Acceptance criteria: where each is built and proved

| # | Tasks | Proof |
|---|---|---|
| 1 | 1, 2, 4 | `five confirmed stops run one after another`; browser `five stops, five boxes…` |
| 2 | 1, 4 | `nothing starts during a sync…`; browser `clicks during a sync wait, also hidden`; V40 |
| 3 | 1, 4 | `five confirmed stops…`, `the same action is not added twice`; browser `boxes take turns`, `menus` |
| 4 | 1, 2, 4 | `the second of two adds waits…`; browser `two adds, each with its own sync` |
| 5 | 1 | `a failed stop keeps the waiting remove from running` |
| 6 | 1 | the same test, folder B |
| 7 | 1, 2 | `a row that changed name, kind or path…`, `an add is compared by…`, `an add is identified again…`, `an encrypted add that now lies…` |
| 8 | 1, 2 | `locked puts the item back in front`, `locked and quitting are not failures`, `remove that answers locked…` |
| 9 | 3, 4 | `quit_with_nothing_running_exits_at_once`; nothing is saved, so the next start is empty; V41 |
| 10 | 3 | `quit_waits_for…`, `a_write_waiting_for_the_lock_is_refused`, `no_other_write_starts_while_quitting`; V41 |
| 11 | 1, 3, 4 | `opening_the_app_cancels_the_quit`, `a_call_from_before_the_quit…`; browser `a quit empties the list`; V41 |
| 12 | 4 | browser `outside controls are off while the list is busy`, `menus` mode `list busy` |
