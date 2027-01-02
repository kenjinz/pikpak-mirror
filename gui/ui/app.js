// PikPak Sync page: a small router and one show/render function per screen.
// Home, Get back a deleted file and Free up space are built here; the first-time setup screens live in
// setup.js (and restore.js for an earlier install's folders); Settings lives in settings.js.
// No inline handlers (the CSP blocks them): every handler is attached with addEventListener.

import { call, callFull, invoke, openPath, openUrl, listen, pickFolder, setPreviewAll, watchPurgeRequests } from './bridge.js';
import { ELLIPSIS, GIB, $, $$, h, asList, say, messageOf, fmtSize, fmtDay, baseName } from './util.js';
import {
  initFolderBoxes, addFolder, addEncryptedFolder, pauseFolder, stopFolder, stopInsideFolder, startFolder, forgetFolder,
  deleteAgain, locateFolder, adoptFolder, chooseSameId, syncFolder, checkAction, runAction
} from './folders.js';
import {
  normPath, rowAt, canOpen, levelLines, kindText, problemText, subKindChange, encryptRoute, folderKey, rowKey,
  trail, kindAt, parentLevel, nearestLevel, levelChildren, rowView, filterShown, filterRows, jumpItems,
  newTree, requestLevel, settleLevel, dropLevels, childView
} from './tree.js';
import { startPendingRun, resolvePendingRun, startPendingConversion, resolvePendingConversion } from './run-status.js';
import {
  createQueue, createRunner, holdReason, headingText, madeText, labelOf, runningText, canDeleteAgain, LIST_BUSY
} from './action-queue.js';
import { detectionText, pendingText } from './sync-folder.js';
import { canStartSync, initSyncActivity } from './activity.js';
import { convertBox } from './convert.js';
import { setupScreens, wireSetup } from './setup.js';
import { restoreScreens, wireRestore } from './restore.js';
import { pikpakTip } from './pikpak-name.js';
import { settingsScreen, wireSettings, settingsTrayChanged } from './settings.js';
import { createUpdates } from './update.js';

// ===== confirm box ==================================================================================

let confirmResolve = null;
const boxQueue = [];

/**
 * Shows the in-page box. choices: [{key, text, danger?, disabled?}].
 * The primary key defaults to the last choice. Focus starts on Cancel unless focus is 'primary'.
 * Resolves the chosen key, or '' when the box was cancelled (Cancel, Escape).
 * A box asked for while another is open waits its turn, in order.
 */
function openBox(opts) {
  return new Promise(resolve => {
    boxQueue.push({ opts, resolve });
    pumpBox();
  });
}

function pumpBox() {
  if (confirmResolve || !boxQueue.length) return;
  const { opts, resolve } = boxQueue.shift();
  const { title, body = [], cancel = 'Cancel', choices, bindOk, primary, focus = 'cancel' } = opts;
  const dlg = $('#confirmBox');
  $('#confirmTitle').textContent = title;
  $('#confirmBody').replaceChildren(...body.filter(Boolean));
  const okBtn = $('#confirmOk');
  $$('#confirmBox .choice').forEach(b => b.remove());
  const selected = choices.find(c => c.key === primary) || choices[choices.length - 1];
  const buttons = choices.map(c => c === selected ? okBtn : h('button', {
    class: 'btn choice' + (c.danger ? ' danger' : ''), text: c.text, disabled: !!c.disabled,
    onclick: () => dlg.close(c.key)
  }));
  okBtn.parentElement.append(...buttons);
  okBtn.textContent = selected.text;
  okBtn.dataset.key = selected.key;
  okBtn.disabled = !!selected.disabled;
  okBtn.classList.toggle('danger', !!selected.danger);
  if (bindOk) bindOk(text => { okBtn.textContent = text; });
  const cancelBtn = $('#confirmCancel');
  cancelBtn.textContent = cancel;
  dlg.returnValue = '';
  confirmResolve = resolve;
  if (dlg.open) dlg.close();
  dlg.showModal();
  (focus === 'primary' && !okBtn.disabled ? okBtn : cancelBtn).focus();
}

/** In-page confirm. body: array of nodes. Resolves true only when the OK button was pressed. */
function confirmBox({ title, body = [], ok = 'OK', cancel = 'Cancel', danger = false, bindOk }) {
  return openBox({ title, body, cancel, choices: [{ key: 'ok', text: ok, danger }], bindOk }).then(k => k === 'ok');
}

/** A box with more than one way forward (choices as in openBox). Resolves the chosen key, or null on cancel. */
function chooseBox({ title, body = [], cancel = 'Cancel', choices, primary, focus }) {
  return openBox({ title, body, cancel, choices, primary, focus }).then(k => (k && k !== 'cancel' ? k : null));
}

function initConfirmBox() {
  const dlg = $('#confirmBox');
  $('#confirmOk').addEventListener('click', ev => dlg.close(ev.currentTarget.dataset.key || 'ok'));
  $('#confirmCancel').addEventListener('click', () => dlg.close('cancel'));
  // Escape closes the dialog with an empty returnValue: that's a cancel.
  dlg.addEventListener('close', () => {
    const value = dlg.returnValue;
    const r = confirmResolve;
    confirmResolve = null;
    if (r) r(value);
    pumpBox();
  });
}

const updates = createUpdates({
  invoke, say, confirmBox,
  listBusy: () => home.queue.busy() || !!home.pendingRun
});

// ===== router =======================================================================================

const app = {
  info: null,      // app_info(): {preview_setup, repo_root, version, pc_name, app_name}
  current: 'loading'
};

// What the setup screens (setup.js) need from the rest of the page.
const setupHooks = {
  go: (name, params) => go(name, params),
  current: () => app.current,
  preview: () => !!(app.info && app.info.preview_setup),
  pcName: () => (app.info && app.info.pc_name) || '',
  confirmBox: opts => confirmBox(opts),
  /** Setup is done (or skipped to Home): Home starts polling; `text` is shown under its status. */
  afterSetup(text, kind) {
    home.started = true;
    go('home');
    if (text) say('homeMsg', text, kind);
    pollSoon();
  },
  /** Signed in again from Home's "PikPak signed you out". */
  afterSigninAgain(text, kind) {
    go('home');
    if (text) say('homeMsg', text, kind);
    pollStatus();
    refreshSpace();
  }
};

const screens = {
  loading: {},
  // `setup` is the entry: the welcome screen, or with {signin: true} the sign-in screen in "sign in again" mode.
  setup: { show: params => go(params.signin ? 'signin' : 'welcome', { again: !!params.signin }) },
  ...setupScreens(setupHooks),
  ...restoreScreens(setupHooks),
  home: { show: showHome, inApp: true },
  restore: { show: showRestore, inApp: true },
  settings: settingsScreen({
    confirmBox,
    changeKind: (path, to, msgId) => changeKind(path, to, msgId),
    preview: () => !!(app.info && app.info.preview_setup),
    pcName: () => (app.info && app.info.pc_name) || ''
  })
};

function go(name, params = {}) {
  const screen = screens[name];
  if (!screen) return;
  closeMenus();
  pressed = homeHeld = false;   // the press was on the screen that goes
  const left = screens[app.current];
  if (left && left.hide && app.current !== name) left.hide();
  app.current = name;
  $$('.screen').forEach(s => s.classList.toggle('on', s.id === 's-' + name));
  $('#appbar').hidden = !screen.inApp;
  window.scrollTo(0, 0);
  if (screen.show) screen.show(params);
}

document.addEventListener('click', e => {
  const g = e.target.closest('[data-go]');
  if (g) go(g.dataset.go);
});

// ===== home =========================================================================================

const home = {
  status: null,    // last GuiStatus
  error: null,     // {code, message} when the last status call failed
  space: null,     // {used, total} from `about` or the status, whichever came last
  spaceError: null,
  started: false,  // polling runs once the app is set up
  inflight: null,
  again: false,
  lastPoll: 0,
  timer: null,
  fastUntil: 0,    // poll every 10 s until then (right after Sync now / Repair)
  pendingRun: null,
  pendingConversion: null,
  revealKey: null, // the row marked by the last Show or reveal
  focusKey: null,  // a row to focus once its level is listed
  configBusy: false,
  adding: false,   // an Add is being asked about (Add folder is off meanwhile)
  quitting: false,
  epoch: null,     // the last quit-state event's epoch; app.info.quit_epoch before any
  queue: createQueue(),
  watchLoaded: false, // the folder watcher has been asked to load its list since this page loaded
  tree: newTree()  // the folder view (tree.js): the open level and the folders.tree answers
};

const queue = home.queue;
let queueReveal = null;

const runner = createRunner({
  queue,
  hold: () => holdForQueue(),
  check: item => checkAction(item),
  run: item => runQueueItem(item),
  changed: item => onQueueChanged(item),
  locked: () => pollSoon(10000)
});

const isRunning = () => !!home.status && (home.status.SyncRunning || home.status.Situation === 'running');
const syncActivity = initSyncActivity($('#syncActivity'), {
  onExpand: () => { if (isRunning()) pollSoon(); },
  getFolderEligibility: token => {
    if (home.error) return null;
    const row = statusRows().find(folder => folder.RunToken === token);
    if (!row) return null;
    return {
      available: !row.Paused && !row.Stopped && !row.Missing && !ID_ISSUES.includes(row.IssueKind),
      repair: ['needs-repair', 'delete-safety', 'stuck-upload'].includes(row.IssueKind),
      canRepair: canRepair(row) && !row.Paused && !row.Stopped && !row.Missing
    };
  },
  onFolderHelp: token => {
    go('home');
    const row = statusRows().find(folder => folder.RunToken === token);
    if (row) revealFolder(row);
  }
});

function showHome() {
  renderHome();
  refreshSpace();
  if (home.started && Date.now() - home.lastPoll > 5000) pollStatus();
}

/** Starts the status polling; the setup flow calls this once the app is set up. */
function startPolling() {
  home.started = true;
  pollStatus();
}

/** Reads `status`; repeats every 10 s while a run is going (or just started), else every 60 s. */
function pollStatus() {
  if (!home.started) return Promise.resolve();
  if (home.inflight) { home.again = true; return home.inflight; }
  clearTimeout(home.timer);
  home.inflight = (async () => {
    try {
      home.status = await call('status');
      home.error = null;
      // Once Home works (also right after setup), the watcher loads the folder list it watches.
      if (!home.watchLoaded) { home.watchLoaded = true; invoke('watch_reload').catch(() => {}); }
      const sp = home.status.Space || {};
      if (sp.UsedBytes !== null && sp.UsedBytes !== undefined && sp.TotalBytes) {
        home.space = { used: Number(sp.UsedBytes), total: Number(sp.TotalBytes) };
      }
    } catch (e) {
      home.error = e;
    }
    home.lastPoll = Date.now();
    if (home.pendingRun) {
      const pending = resolvePendingRun(home.pendingRun, home.error ? null : home.status, home.lastPoll);
      if (pending !== 'starting') {
        home.pendingRun = null;
        if (pending === 'timeout') {
          const message = "PikPak Sync couldn't confirm that the sync started. Check the status or try again.";
          say('homeMsg', message, 'problem');
        }
      }
    }
    if (home.pendingConversion) {
      const pending = resolvePendingConversion(home.pendingConversion, home.error ? null : home.status, home.lastPoll);
      if (pending !== 'starting') home.pendingConversion = null;
    }
    if (app.current === 'home') renderHome();
    syncActivity.refresh(home.status, home.pendingRun);
    updateTray();
    updates.onStatus(home.status, home.error);
  })().finally(() => {
    home.inflight = null;
    if (home.again) {
      home.again = false;
      pollStatus();
    } else {
      const fast = isRunning() || home.status?.ConversionActive || Date.now() < home.fastUntil;
      clearTimeout(home.timer);
      home.timer = setTimeout(pollStatus, home.pendingRun || (fast && !document.hidden && syncActivity.expanded) ? 3000 : fast ? 10000 : 60000);
    }
    runner.kick();
  });
  return home.inflight;
}

function pollSoon(ms = 3000) {
  home.fastUntil = Date.now() + 2 * 60 * 1000;
  clearTimeout(home.timer);
  home.timer = setTimeout(pollStatus, ms);
}
watchPurgeRequests(syncActivity.onPurgeRequest);

function onWindowBack() {
  if (home.started && Date.now() - home.lastPoll > 3000) pollStatus();
}
window.addEventListener('focus', onWindowBack);
document.addEventListener('visibilitychange', () => { if (!document.hidden) onWindowBack(); });

/** "PikPak Sync", or "PikPak Sync (dev · <folder>)" when the app runs scripts from a repo or worktree. */
function appName() {
  return (app.info && app.info.app_name) || 'PikPak Sync';
}

function updateTray() {
  let tone = 'attention';
  const name = appName();
  let tooltip = name + ": couldn't check your folders";
  const s = home.status;
  if (!home.error && s) {
    tone = s.Situation === 'running' ? 'working' : (s.Tone === 'ok' ? 'ok' : 'attention');
    tooltip = name + ': ' + (s.Title || '');
    // Keeps the tray's Pause/Resume item right when syncing was paused or resumed elsewhere.
    if (s.Situation !== 'config-error') invoke('set_tray_paused', { paused: s.Situation === 'paused' }).catch(() => {});
  }
  invoke('set_tray_status', { tone, tooltip }).catch(() => {});
}

function renderHome() {
  if (heldByPress()) return;
  renderStatusBlock();
  const detection = $('#homeDetectionNote');
  const cd = home.status?.ChangeDetection;
  detection.textContent = detectionText(cd) || pendingText(cd, home.status) || '';
  detection.hidden = !detection.textContent;
  renderMigrationBanner();
  renderQueue();
  renderAddButton();
  renderFolders();
  renderSpace();
  renderDay();
  renderMonth();
}

function renderStatusBlock() {
  if (heldByPress()) return;
  const st = $('#status');
  let tone = '';
  let title = 'Checking your folders' + ELLIPSIS;
  let detail = '';
  const actions = [];
  const s = home.status;
  if (home.pendingRun) {
    title = 'Starting sync' + ELLIPSIS;
    detail = 'Waiting for the sync to report its status.';
  } else if (home.error) {
    tone = 'bad';
    title = "Couldn't check your folders";
    detail = messageOf(home.error, 'Try again in a moment.');
    actions.push(h('button', { class: 'btn btn-primary', 'data-focus-key': 'retry', text: 'Try again', onclick: () => pollStatus() }));
  } else if (s) {
    tone = s.Tone === 'warn' || s.Tone === 'bad' ? s.Tone : '';
    title = s.Title || '';
    detail = s.Detail || '';
    if (s.Situation === 'signed-out') {
      actions.push(h('button', { class: 'btn btn-primary', 'data-focus-key': 'sign-in', text: 'Sign in again', onclick: () => go('setup', { signin: true }) }));
    } else if (s.Situation === 'config-error') {
      actions.push(h('button', { class: 'btn btn-primary', 'data-focus-key': 'settings', text: 'Open settings', onclick: () => go('settings') }));
    } else if (canStartSync(s, home.pendingRun, home.error)) {
      const broken = asList(s.Folders).find(canRepair);
      if (s.Situation === 'attention' && broken) {
        const off = queue.busy();
        actions.push(h('button', {
          class: 'btn', 'data-focus-key': 'repair', text: 'Repair ' + broken.Name, disabled: off,
          title: off ? LIST_BUSY : null, onclick: () => repairFolder(broken)
        }));
      }
      const syncOff = queue.busy();
      actions.push(h('button', {
        class: 'btn btn-primary', 'data-focus-key': 'sync', text: 'Sync now', disabled: syncOff,
        title: syncOff ? LIST_BUSY : null, onclick: backUpNow
      }));
    }
  }
  st.className = 'status' + (tone ? ' ' + tone : '');
  const headline = $('#statusTitle');
  if (headline.textContent !== title) headline.textContent = title;
  if ($('#statusDetail').textContent !== detail) $('#statusDetail').textContent = detail;
  const statusActions = $('#statusActions');
  replaceKeepingFocus(statusActions, actions, headline);
  statusActions.hidden = !actions.length;
  renderBackupNote();
}

/** The quiet note when the folder list hasn't reached PikPak for a while (status.backup.stale). */
function renderBackupNote() {
  const el = $('#homeBackupNote');
  const b = !home.error && home.status && home.status.backup;
  const since = b && b.stale === true ? fmtDay(String(b.failingSince || '').slice(0, 10)) : '';
  el.textContent = since ? "Your folder list couldn't be backed up to PikPak since " + since + '.' : '';
  el.hidden = !since;
}

/** Ask the engine to launch a full sync and track the request with normal status polling. */
async function requestSync() {
  return requestRun('sync.start');
}

async function requestTargetedSync(keys) {
  if (!Array.isArray(keys) || keys.length === 0 ||
      !keys.every(key => typeof key === 'string' && key.trim() && !key.includes('\0'))) {
    return { started: false };
  }
  return requestRun('sync.startTargets', { keys });
}

async function requestRun(action, args) {
  if (home.pendingRun) {
    return { started: false, message: 'A sync is already starting. It may not include this change. Use Sync now when it finishes.' };
  }
  const status = home.error ? null : home.status;
  if (['signed-out', 'config-error'].includes(status?.Situation)) {
    return { started: false, message: [status.Title, status.Detail].filter(Boolean).join('. ') };
  }
  const request = startPendingRun(status, Date.now());
  home.pendingRun = request;
  if (action === 'sync.start') say('homeMsg', '');
  syncActivity.refresh(home.status, home.pendingRun);
  renderStatusBlock();
  pollSoon();
  try {
    const epoch = typeof home.epoch === 'number' ? home.epoch : app?.info?.quit_epoch;
    const result = typeof epoch === 'number' ? await call(action, args, { epoch }) : await call(action, args);
    const targeted = action === 'sync.startTargets';
    const details = targeted ? { dropped: asList(result?.dropped), syncDeferred: asList(result?.syncDeferred) } : {};
    if (targeted ? result?.started !== true : result?.started === false) {
      const superseded = home.pendingRun !== request;
      if (!superseded) home.pendingRun = null;
      const preview = asList(result?.preview);
      if (preview.length) return { started: false, preview, superseded, ...details };
      if (targeted && (details.dropped.length || details.syncDeferred.length)) {
        return { started: false, superseded, ...details };
      }
      return { started: false, message: "The sync couldn't start. Try again.", superseded, ...details };
    }
    return { started: true, ...details };
  } catch (e) {
    if (e?.timedOut) {
      return { started: false, uncertain: true, message: "PikPak Sync couldn't confirm that the sync started. Check the status." };
    }
    const superseded = home.pendingRun !== request;
    if (!superseded) home.pendingRun = null;
    return { started: false, message: messageOf(e, "The sync couldn't start. Try again."), superseded };
  } finally {
    if (app.current === 'home') renderStatusBlock();
    syncActivity.refresh(home.status, home.pendingRun);
  }
}

async function backUpNow() {
  if (!canStartSync(home.status, home.pendingRun, home.error)) return;
  const result = await requestSync();
  if (result.superseded || result.uncertain) return;
  if (result.preview) say('homeMsg', result.preview.join(' '), 'quiet');
  else if (!result.started) say('homeMsg', result.message, 'problem');
}

function pillClass(tone) {
  return ['wait', 'warn', 'bad', 'neutral'].includes(tone) ? 'pill ' + tone : 'pill';
}

// ===== the folder action list on Home ===============================================================

/** The current page epoch: the last quit-state event's, else the one app_info reported. */
function currentEpoch() {
  if (typeof home.epoch === 'number') return home.epoch;
  const e = Number(app.info?.quit_epoch);
  return Number.isFinite(e) ? e : undefined;
}

function holdForQueue() {
  return holdReason({
    status: home.status,
    pendingRun: home.pendingRun,
    conversionPending: home.pendingConversion,
    outside: home.configBusy || mig.open,
    quitting: home.quitting
  });
}

/** Why an outside change can't start now, or null. */
function outsideWhy() {
  if (queue.busy()) return LIST_BUSY;
  if (isRunning() || home.pendingRun) return RUNNING_TIP;
  if (home.configBusy) return 'Another change is running. Try again when it has finished.';
  return null;
}

/** A fresh status read, or null when it couldn't be read. */
async function freshStatus() {
  if (home.inflight) await home.inflight;
  await pollStatus();
  return home.error ? null : home.status;
}

/** sync.folder, tracked as a pending run: kept on started and on a timeout, cleared on queued, preview or error. */
async function startFolderSync(path) {
  const request = startPendingRun(home.error ? null : home.status, Date.now());
  home.pendingRun = request;
  syncActivity.refresh(home.status, home.pendingRun);
  if (app.current === 'home') renderStatusBlock();
  pollSoon();
  const clear = () => {
    if (home.pendingRun === request) home.pendingRun = null;
    syncActivity.refresh(home.status, home.pendingRun);
    if (app.current === 'home') renderStatusBlock();
  };
  let answer;
  try {
    answer = await call('sync.folder', { path }, { epoch: currentEpoch() });
  } catch (e) {
    if (e?.timedOut) {
      pollSoon();
      throw e;
    }
    clear();
    throw e;
  }
  const preview = asList(answer?.preview).length > 0;
  if (answer?.queued || preview || answer?.started !== true) {
    clear();
    return answer;
  }
  return answer;
}

function kickQueue() {
  runner.kick();
}

/** Adds a click's request to the list, unless the app is quitting. */
function enqueue(request) {
  if (home.quitting) return;
  const r = queue.add(request);
  if (r.result === 'duplicate') {
    say('foldersMsg', r.text, 'problem');
    return;
  }
  if (r.result === 'added') {
    say('queueMsg', '');
    announceQueue(r.item, 'waiting');
  }
  onQueueChanged(null);
  runner.kick();
}

function announceQueue(item, state) {
  const el = $('#queueLive');
  if (!el || !item) return;
  let text;
  if (state === 'running') text = item.name + ': ' + runningText(item);
  else if (state === 'waiting') text = item.name + ': ' + labelOf(item) + ', waiting';
  else text = item.name + ': ' + item.text;
  el.textContent = text;
}

function flushQueueMade() {
  const n = queue.takeMade();
  if (n === null) return;
  const el = $('#queueMsg');
  if (!el) return;
  el.textContent = madeText(n);
  el.className = 'msg done';
  el.hidden = false;
}

function queueRow(item) {
  const running = item.state === 'running';
  const waiting = item.state === 'waiting';
  const mark = running ? '\u25CF' : waiting ? '\u25CB' : '!';
  const text = running ? runningText(item) : waiting ? labelOf(item) : item.text;
  const again = canDeleteAgain(item, queue.expectedRows(statusRows()));
  const buttons = [];
  if (again) {
    buttons.push(h('button', {
      class: 'btn btn-quiet qbtn', type: 'button', 'data-focus-key': 'again', text: 'Delete again',
      onclick: () => againQueueItem(item)
    }));
  }
  if (!running) {
    buttons.push(h('button', {
      class: 'btn btn-quiet qx', type: 'button', 'data-focus-key': 'remove', text: '\u00D7',
      'aria-label': waiting ? 'Cancel ' + labelOf(item) + ' for ' + item.name : 'Dismiss the message about ' + item.name,
      onclick: () => removeQueueItem(item.id)
    }));
  }
  return h('div', { class: 'qrow ' + item.state, 'data-folder-key': 'q|' + item.id, 'data-state': item.state },
    h('span', { class: 'qmark', 'aria-hidden': 'true', text: mark }),
    h('span', { class: 'qname', title: item.path, text: item.name }),
    h('span', { class: 'qtext', text }),
    item.detail ? h('span', { class: 'qdetail', text: item.detail }) : null,
    h('span', { class: 'qbtns' }, buttons));
}

function removeQueueItem(id) {
  if (!queue.remove(id)) return;
  onQueueChanged(null);
  runner.kick();
}

function againQueueItem(item) {
  queue.remove(item.id);
  deleteAgain(item);
  onQueueChanged(null);
}

function renderQueue() {
  flushQueueMade();
  if (heldByPress()) return;
  const counts = queue.counts();
  const items = queue.items();
  const section = $('#queue');
  const list = $('#queueList');
  const why = holdForQueue();
  section.hidden = false;
  $('#queueTitle').textContent = headingText(counts);
  $('#queueCancel').hidden = counts.waiting === 0;
  $('#queueNote').hidden = !(counts.waiting > 0 && why === 'sync');
  const fallback = items.length ? $('#queueTitle') : $('#statusTitle');
  replaceKeepingFocus(list, items.map(queueRow), fallback);
  if (!items.length) section.hidden = true;
}

function onQueueChanged(item) {
  if (item) announceQueue(item, item.state);
  flushQueueMade();
  if (app.current === 'home') renderHome();
  else renderQueue();
  const reveal = queueReveal;
  if (reveal) {
    queueReveal = null;
    if (!queue.busy()) revealPath(reveal);
  }
}

/** The runner's run: runAction, then a fresh status and open levels for the kinds that don't refresh themselves. */
async function runQueueItem(item) {
  const outcome = await runAction(item);
  if (outcome?.reveal) queueReveal = outcome.reveal;
  if (outcome?.result !== 'locked' && outcome?.result !== 'dropped' &&
      item.kind !== 'add' && item.kind !== 'start' && item.kind !== 'startAll') {
    await refreshAfterChange();
  }
  return outcome;
}

function renderAddButton() {
  const btn = $('#addFolder');
  if (!btn) return;
  btn.disabled = !!home.adding;
  btn.title = home.adding ? 'Finish adding the folder you chose first.' : '';
}

/** After an Add flow ends, gives keyboard focus back to Add folder unless something else holds it now. */
function restoreAddFocus() {
  setTimeout(() => {
    const btn = $('#addFolder');
    if (!btn || home.adding || btn.disabled) return;
    if ($('dialog[open]') || $('.menu')) return;
    const a = document.activeElement;
    const free = !a || a === document.body || a === document.documentElement || a === btn
      || !!(a.closest && a.closest('#confirmBox'));
    if (free) btn.focus({ preventScroll: true });
  }, 0);
}

// The sync skipped these folders because of their ID: the row's own buttons sort them out, not Repair
// (a repair would merge into the same check and skip again).
const ID_ISSUES = ['folder-identity-mismatch', 'folder-marker-missing', 'folder-duplicate-id'];
const canRepair = f => f.Pill === 'Needs attention' && !ID_ISSUES.includes(f.IssueKind);

/** The folder's row as it will be once the list's running and waiting items have run. */
function expectedRowFor(f) {
  if (!f) return f;
  const key = folderKey(f);
  return queue.expectedRows(statusRows()).find(r => folderKey(r) === key) || f;
}

/** The icon that starts a paused or stopped folder again, on the row's own line; the menu has the same item in words. */
function goButton(f) {
  // A folder waiting to be removed offers only Open folder.
  if (f.Removing) return null;
  // A folder inside a stopped one starts with it: no icon (the row says which folder it is inside).
  const stopped = f.Stopped && (f.StoppedBy === null || f.StoppedBy === undefined);
  if (!stopped && (f.Stopped || !f.Paused)) return null;
  const text = stopped ? 'Start sync' : 'Resume';
  return h('button', {
    class: 'btn btn-quiet row-go', type: 'button', 'aria-label': text + ' ' + f.Name, 'data-focus-key': text, title: text,
    onclick: () => (stopped ? startFolder(f, false) : pauseFolder(f, false))
  });
}

/** The buttons on a row's second line, for a problem with the folder: Locate..., Use this folder anyway, Choose... */
function rowButtons(f) {
  const off = queue.busy() || isRunning();
  const why = queue.busy() ? LIST_BUSY : RUNNING_TIP;
  const btn = (text, fn) => h('button', {
    class: 'btn', text, 'data-focus-key': text, disabled: off, title: off ? why : null, onclick: fn
  });
  const out = [];
  if (f.Stopped || f.Paused) return null;
  if (f.IssueKind === 'folder-duplicate-id') {
    out.push(btn('Choose' + ELLIPSIS, () => chooseSameId(f)));
  } else if (f.IssueKind === 'folder-identity-mismatch' || f.IssueKind === 'folder-marker-missing') {
    out.push(btn('Locate' + ELLIPSIS, () => locateFolder(f)));
    out.push(btn('Use this folder anyway', () => adoptFolder(f)));
  } else if (f.Missing === 'folder') {
    // A drive that isn't connected only waits: no button.
    out.push(btn('Locate' + ELLIPSIS, () => locateFolder(f)));
  }
  return out.length ? h('div', { class: 'row-actions row-btns' }, out) : null;
}

const RUNNING_TIP = 'A sync is running. Try again when it has finished.';
const GO_MARK = String.fromCharCode(0x203A);      // the arrow of a folder that opens, and between the names of the path
const MORE_MARK = String.fromCharCode(0x22EF);    // the midline ellipsis on the menu button
// What opens a menu: a row's menu, the path's dropdowns and the problems pill.
const OPENERS = '.more, .jump, .prob';
// True when renderFolders was skipped because a menu was open: closing the menu draws the rows then.
let foldersSkipped = false;
// A redraw between a press and its release replaces the pressed button, and the browser then sends no click. So Home
// is not drawn while the left button is down on one of its controls; endPress draws it once.
let pressed = false;
let homeHeld = false;   // a draw was held back by the press
const heldByPress = () => pressed && (homeHeld = true);

function endPress() {
  if (!pressed) return;
  pressed = false;
  // Later, because the click comes right after the release, in the same turn.
  if (homeHeld) setTimeout(drawHeld, 0);
}

function drawHeld() {
  if (!homeHeld || pressed) return;   // pressed again: that release draws
  homeHeld = false;
  renderHome();
}

const statusRows = () => asList(home.status && home.status.Folders);
const kindTag = kind => h('span', { class: kind === 'encrypted' ? 'kind enc' : 'kind', text: kindText(kind) });
const levelAt = path => (path === null ? null : home.tree.levels.get(normPath(path)));

function replaceKeepingFocus(container, children, fallback) {
  const previous = document.activeElement;
  const focused = container.contains(previous);
  const row = focused ? previous.closest('[data-folder-key]') : null;
  const control = focused ? previous.dataset.focusKey : null;
  container.replaceChildren(...children);
  if (!focused) return;
  const nextRow = row ? $$('[data-folder-key]', container).find(el => el.dataset.folderKey === row.dataset.folderKey) : null;
  const scope = row ? nextRow : container;
  const nextControl = control && scope ? $$('[data-focus-key]', scope).find(el => el.dataset.focusKey === control && !el.disabled) : null;
  (nextControl || nextRow || fallback)?.focus({ preventScroll: true });
}

/** Shows a level (path null: Home) and lists it again. key: the row to focus there; mark: also highlight it. */
function openLevel(path, key = null, mark = false) {
  closeMenus();
  home.tree.at = path;
  home.revealKey = mark ? key : null;
  home.focusKey = null;
  $('#folderFilter').value = '';
  if (path === null) renderFolders(); else listLevel(path);
  if (key && focusRow(key)) {
    if (levelAt(path)?.loading) home.focusKey = key;
    return;
  }
  home.focusKey = key;
  $('#homePath [aria-current]').focus();
}

function focusRow(key) {
  const row = $$('#homeFolders [data-folder-key]').find(el => el.dataset.folderKey === key);
  if (!row) return false;
  row.scrollIntoView({ block: 'nearest' });
  row.focus({ preventScroll: true });
  return true;
}

/** Opens the level that shows a set-up folder's row, marks the row and focuses it. */
function revealFolder(folder) {
  openLevel(parentLevel(folder.Local, statusRows()), folderKey(folder), true);
}

/** A folder just added or located: show its row, unless the user is already doing something else on the page. */
function revealPath(path) {
  const row = rowAt(path, statusRows());
  if (!row || app.current !== 'home' || $('.menu') || $('dialog[open]') || document.activeElement === $('#folderFilter')) return;
  revealFolder(row);
}

/** A button that opens and closes a menu (OPENERS): a second click closes it. */
function opener(props, open) {
  const button = h('button', { type: 'button', 'aria-expanded': 'false', ...props });
  button.addEventListener('click', () => {
    const wasOpen = button.getAttribute('aria-expanded') === 'true';
    closeMenus();
    if (wasOpen) return;
    button.setAttribute('aria-expanded', 'true');
    open(button);
  });
  return button;
}

/** The path above the list: Home and the folders down to the open level, a dropdown after each but the last. */
function renderPath(rows) {
  const steps = trail(home.tree.at, rows);
  const out = [];
  steps.forEach((step, i) => {
    const key = normPath(step.path);
    const next = steps[i + 1];
    if (!next) {
      out.push(h('span', { class: 'crumb', text: step.name, title: step.path, 'aria-current': 'page', tabindex: '-1', 'data-focus-key': 'crumb|' + key }));
      return;
    }
    out.push(h('button', {
      class: 'crumb', type: 'button', text: step.name, title: step.path, 'data-focus-key': 'crumb|' + key,
      onclick: () => openLevel(step.path, rowKey(next.path, rows))
    }));
    out.push(opener({
      class: 'jump', text: GO_MARK, title: 'Folders in ' + step.name, 'aria-label': 'Folders in ' + step.name,
      'aria-haspopup': 'menu', 'data-focus-key': 'jump|' + key
    }, button => openJump(button, step, next.path)));
  });
  const here = out[out.length - 1];
  if (home.tree.at !== null) out.push(kindTag(kindAt(home.tree.at, rows)));
  replaceKeepingFocus($('#homePath'), out, here);
  return here;
}

function renderFolders() {
  if (heldByPress()) return;
  // Don't pull the rows away while a menu is open; closing it (or the next poll) catches up.
  if ($('#homePath .menu, #homeFolders .menu')) { foldersSkipped = true; return; }
  foldersSkipped = false;
  const rows = statusRows();
  const list = $('#homeFolders');
  const filter = $('#folderFilter');
  const filterHadFocus = document.activeElement === filter;
  // The open folder left the list: back to Home.
  if (nearestLevel(home.tree.at, rows) !== home.tree.at) { home.tree.at = null; filter.value = ''; }
  const at = home.tree.at;
  const here = renderPath(rows);
  if (!rows.length) {
    if (filterHadFocus) here.focus();
    filter.hidden = true;
    replaceKeepingFocus(list, [levelNote(home.status ? 'No folders are synced yet.'
      : home.error ? "Your folders couldn't be listed." : 'Checking' + ELLIPSIS)], here);
    return;
  }
  const lv = levelAt(at);
  const views = levelChildren(at, lv && lv.data, rows).map(c => ({ ...rowView(c, at, rows), child: c }));
  const hideFilter = !filterShown(views.length, filter.value);
  if (hideFilter && filterHadFocus) here.focus();
  filter.hidden = hideFilter;
  const hits = filterRows(views, filter.value);
  const out = hits.map(folderRow);
  if (views.length && !hits.length) out.push(levelNote('No folders here match that name.'));
  if (at !== null) out.push(...levelNotes(at, lv));
  replaceKeepingFocus(list, out, here);
  if (!home.focusKey) return;
  // The row openLevel was asked to focus may only be here now, and it may move as the level answers.
  const active = document.activeElement;
  const focusedKey = active && active.matches?.('[data-folder-key]') ? active.dataset.folderKey : null;
  const waiting = focusedKey === home.focusKey || active === here;
  if (!waiting) { home.focusKey = null; return; }
  focusRow(home.focusKey);
  if (!lv || !lv.loading) home.focusKey = null;
}

const levelNote = (text, extra) => h('div', { class: 'hrow tnote' }, h('span', { class: 'small', text }), extra || null);

/** The lines under a level's rows: loading, what went wrong, what is not shown. */
function levelNotes(path, lv) {
  if (lv && lv.error) {
    return [levelNote(lv.error, h('button', { class: 'btn btn-quiet', text: 'Try again', 'data-focus-key': 'retry-level', onclick: () => listLevel(path) }))];
  }
  if (!lv || !lv.data) return [levelNote('Loading' + ELLIPSIS)];
  return levelLines(lv.data).map(text => levelNote(text));
}

/** One folder's row (v: rowView, and the child it is for). */
function folderRow(v) {
  const f = v.view.row;
  const ef = f ? expectedRowFor(f) : null;
  const waitNote = queue.note(v.path);
  const main = [v.openable
    ? h('button', { class: 'fname hname', type: 'button', text: v.name, title: v.path, 'aria-label': 'Open ' + v.name, 'data-focus-key': 'open' })
    : h('span', { class: 'fname hname', text: v.name, title: v.path })];
  if (v.kind && !v.stub) {
    const tag = kindTag(v.kind);
    if (f && f.Private) { tag.dataset.focusKey = 'pikpak-name'; pikpakTip(tag, f.Name); }
    main.push(tag);
  }
  if (v.pcPath) main.push(h('span', { class: 'fpath', text: v.pcPath, title: v.pcPath }));
  const row = h('div', {
    class: 'hrow' + (v.dim ? ' paused' : '') + (home.revealKey === v.key ? ' revealed' : ''), 'data-folder-key': v.key, tabindex: '-1'
  });
  const problems = problemText(v.problems.length);
  const line = h('div', { class: v.openable ? 'hline can-open' : 'hline' }, main,
    h('span', { class: 'hright' },
      problems ? opener({ class: 'pill warn prob', text: problems, 'data-focus-key': 'problems' }, () => openProblems(row, v)) : null,
      ef ? goButton(ef) : null,
      v.state ? stateText(v) : null,
      h('span', { class: 'hgo', 'aria-hidden': 'true', text: v.openable ? GO_MARK : '' }),
      v.stub ? null : opener({
        class: 'btn btn-quiet more', text: MORE_MARK, title: 'More', 'aria-label': 'Options for ' + v.name,
        'aria-haspopup': 'menu', 'data-focus-key': 'options'
      }, () => (f ? openFolderMenu(row, f) : openSubMenu(row, v.child, v.view)))));
  if (v.openable) {
    line.addEventListener('click', e => {
      const button = e.target.closest('button');
      if (!button || button.classList.contains('hname')) openLevel(v.path);
    });
  }
  row.append(line);
  const buttons = f ? rowButtons(f) : null;
  if (v.issue || buttons || waitNote) {
    row.append(h('div', { class: 'hnote' },
      waitNote ? h('div', { class: 'hnote-wait small', text: waitNote }) : null,
      v.issue ? h('div', { class: v.issue.warn ? 'fissue warn' : 'fissue', text: v.issue.text }) : null, buttons));
  }
  return row;
}

/** A row's state: muted text or a pill, with its details (and a PikPak name no tag shows) on hover and focus. */
function stateText(v) {
  const el = h('span', { class: 'hstate' + (v.state.pill ? ' ' + pillClass(v.state.pill) : '') }, h('span', { text: v.state.text }));
  const f = v.view.row;
  const named = f && f.Private && !v.kind;
  const lines = v.details.length || named ? [v.state.text, ...v.details] : [];
  if (!lines.length && !named) { el.title = v.state.text; return el; }
  el.dataset.focusKey = 'state';
  el.setAttribute('role', 'note');
  return pikpakTip(el, named ? f.Name : null, lines);
}

/** Lists one level (folders.tree) and draws it; an answer for a level dropped or asked again meanwhile is ignored. */
async function listLevel(path) {
  const req = requestLevel(home.tree, path);
  if (app.current === 'home') renderFolders();
  let result;
  try {
    result = { data: await call('folders.tree', { path }) };
  } catch (e) {
    result = { error: messageOf(e, "The folders inside couldn't be listed. Try again.") };
  }
  if (!settleLevel(home.tree, path, req, result)) return;
  if (normPath(home.tree.at) === normPath(path) && result.data?.missing && !canOpen(path, false, statusRows())) {
    // The open folder is gone from this PC, with no set-up folder inside to reach: one level up, and look again there.
    home.tree.at = parentLevel(path, statusRows());
    $('#folderFilter').value = '';
    if (home.tree.at !== null) { listLevel(home.tree.at); return; }
  }
  if (app.current !== 'home') return;
  renderFolders();
  if (jump && !jump.filled) fillJump();
}

/** After a change made from Home (never on the status poll): the other kept answers go, the open level is listed again. */
function reloadOpenLevels() {
  dropLevels(home.tree, home.tree.at);
  if (home.tree.at !== null) listLevel(home.tree.at);
  if (jump && !jump.filled && jump.step.path !== null) listLevel(jump.step.path);
}

/**
 * After a change made from Home: a fresh status, then the open level listed against it. A poll already in flight may
 * have read the status before the change, so wait for it and poll again.
 */
async function refreshAfterChange() {
  if (home.inflight) await home.inflight;
  await pollStatus();
  reloadOpenLevels();
}

// The open path dropdown: { step, next, menu, button, filled }.
let jump = null;

/** The dropdown after a name in the path: the folders at that level. next: the open branch, marked. */
function openJump(button, step, next) {
  const menu = h('div', { class: 'menu jump-menu', role: 'menu', 'aria-label': 'Folders in ' + step.name });
  $('#homePath').append(menu);
  jump = { step, next, menu, button, filled: false };
  const lv = levelAt(step.path);
  if (step.path !== null && !(lv && (lv.data || lv.loading))) listLevel(step.path);
  fillJump();
}

function fillJump() {
  const { step, next, menu, button } = jump;
  const lv = levelAt(step.path);
  if (step.path !== null && !(lv && lv.data)) {
    menu.replaceChildren(h('p', { class: 'small', text: lv && lv.error ? lv.error : 'Loading' + ELLIPSIS }),
      ...(lv && lv.error ? [h('button', { type: 'button', role: 'menuitem', text: 'Try again', onclick: () => { listLevel(step.path); fillJump(); button.focus(); } })] : []));
  } else {
    jump.filled = true;
    const items = jumpItems(step.path, lv && lv.data, next, statusRows()).map(i => h('button', {
      type: 'button', role: 'menuitem', class: i.here ? 'here' : null, 'aria-current': i.here ? 'true' : null, text: i.name, title: i.path,
      onclick: () => (i.openable ? openLevel(i.path) : openLevel(step.path, i.key))
    }));
    menu.replaceChildren(...items, ...(lv ? levelLines(lv.data).map(text => h('p', { class: 'small', text })) : []));
  }
  // Under its arrow, but never past the end of the path bar.
  menu.style.top = button.offsetTop + button.offsetHeight + 4 + 'px';
  menu.style.left = Math.max(0, Math.min(button.offsetLeft, $('#homePath').clientWidth - menu.offsetWidth)) + 'px';
  const first = menu.querySelector('.here') || menu.querySelector('button');
  if (first && [button, document.body].includes(document.activeElement)) first.focus();
}

/** The popup of a row's problems pill: each problem folder inside it, where it is, what is wrong, and Show. */
function openProblems(row, v) {
  const pop = h('div', { class: 'menu pop', role: 'group', 'aria-label': 'Problems inside ' + v.name }, v.problems.map(p =>
    h('div', { class: 'prob-item' },
      h('div', {},
        h('b', { text: p.name }),
        h('span', { class: 'small', text: p.where, title: p.row.Local }),
        h('span', { class: 'fissue warn', text: p.why })),
      h('button', { class: 'btn btn-quiet', type: 'button', text: 'Show', 'aria-label': 'Show ' + p.name, onclick: () => revealFolder(p.row) }))));
  row.append(pop);
  pop.querySelector('button').focus();
}

/** The menu under a row. items: [text, fn, class, off, why]; an item that is off says why in its title. */
function showMenu(row, items) {
  const menu = h('div', { class: 'menu', role: 'menu' }, items.map(([text, fn, cls, off, why]) =>
    h('button', {
      role: 'menuitem', class: cls || null, text, disabled: !!off, title: off ? (why || RUNNING_TIP) : null,
      onclick: () => { closeMenus(); fn(); }
    })));
  row.append(menu);
  const first = menu.querySelector('button:not([disabled])');
  if (first) first.focus();
}

function openFolderMenu(row, present) {
  // The menu follows what the folder will be once its waiting items have run.
  const rows = queue.expectedRows(statusRows());
  const key = folderKey(present);
  const f = rows.find(r => folderKey(r) === key) || present;
  const running = isRunning();
  const listBusy = queue.busy();
  const outsideOff = listBusy || running;
  const outsideWhy = listBusy ? LIST_BUSY : null;
  const items = [['Open folder', () => openFolder(f.Local)]];
  if (f.Removing) {
    showMenu(row, items);
    return;
  }
  if (f.Stopped) {
    // A stopped folder offers only Start sync (not inside another stopped folder) and, at the top level, Remove from list.
    if (f.StoppedBy === null || f.StoppedBy === undefined) {
      items.push(['Start sync', () => startFolder(f, false)]);
      if (f.StoppedInside > 0) items.push(['Start sync for all subfolders', () => startFolder(f, true)]);
    }
    if (f.TopLevel) items.push(['Remove from list', () => forgetFolder(f)]);
  } else {
    items.push(['Sync this folder', () => syncFolder({ name: f.Name, private: !!f.Private, path: f.Local, setUp: true }), null, f.Paused,
      f.Paused ? 'Paused. Resume it first.' : null]);
    if (canRepair(f)) items.push(['Repair', () => repairFolder(f), null, outsideOff, outsideWhy]);
    // A paused folder can't be changed (the change syncs it one last time first): Resume it first.
    if (!f.Paused) {
      items.push(f.Private
        ? ['Remove encryption', () => changeKind(f.Local, 'plain'), null, outsideOff, outsideWhy]
        : ['Make encrypted', () => changeKind(f.Local, 'encrypted'), null, outsideOff, outsideWhy]);
    }
    items.push(f.Paused
      ? ['Resume', () => pauseFolder(f, false)]
      : ['Pause syncing', () => pauseFolder(f, true)]);
    if (f.StoppedInside > 0) items.push(['Start sync for all subfolders', () => startFolder(f, true)]);
    items.push(['Stop sync', () => stopFolder(f), 'danger']);
  }
  showMenu(row, items);
}

/**
 * A not-set-up subfolder's menu: Open folder (unless it is gone), Make encrypted / Remove encryption and Stop sync (off,
 * with the reason, when they can't). With Stop sync waiting it offers Start sync, which removes the waiting Stop.
 */
function openSubMenu(row, child, view) {
  const rows = queue.expectedRows(statusRows());
  const ev = childView(child, rows);
  const running = isRunning();
  const listBusy = queue.busy();
  const items = [];
  if (!child.missing) {
    items.push(['Open folder', () => openFolder(child.path)]);
    if (ev.owner && ev.state !== 'stopped' && !child.link && !child.unreadable) {
      const paused = ev.state === 'paused';
      items.push(['Sync this folder', () => syncFolder({ name: child.name, private: ev.kind === 'encrypted', path: child.path, setUp: false }),
        null, paused, paused ? 'Paused. Resume it first.' : null]);
    }
  }
  const change = subKindChange(ev, running, listBusy);
  items.push([change.text, () => changeKind(child.path, change.to), null, change.off, change.why]);
  const pendingStop = queue.waitingStopInside(child.path);
  const runningStop = queue.items().some(it =>
    it.kind === 'stopInside' && it.state === 'running' && normPath(it.path) === normPath(child.path));
  if (pendingStop || runningStop) {
    const can = !!pendingStop && queue.canCancelStopInside(child.path);
    items.push(['Start sync', () => {
      if (!pendingStop) return;
      queue.remove(pendingStop.id);
      onQueueChanged(null);
      runner.kick();
    }, null, !can, !can ? LIST_BUSY : null]);
  } else {
    items.push(['Stop sync', () => stopInsideFolder(child, ev), 'danger', !ev.stopOk, ev.stopOk ? null : ev.stopWhy]);
  }
  showMenu(row, items);
}

/** The button whose menu is open. */
const openerNow = () => $$(OPENERS).find(b => b.getAttribute('aria-expanded') === 'true');

function closeMenus() {
  const had = $$('.menu').length > 0;
  $$('.menu').forEach(m => m.remove());
  jump = null;
  openerNow()?.setAttribute('aria-expanded', 'false');
  // A redraw was held back while the menu was open. Later, so a click that opens another menu keeps its row.
  if (had && foldersSkipped) setTimeout(() => { if (foldersSkipped && app.current === 'home') renderFolders(); }, 0);
}

document.addEventListener('click', e => {
  // A click inside a menu or an opener is handled there; a redrawn button still leaves its path behind.
  const inside = e.composedPath().some(n => n.matches && (n.matches('.menu') || n.matches(OPENERS)));
  if (!inside) closeMenus();
});
document.addEventListener('keydown', e => {
  const menu = $('.menu');
  if (!menu) return;
  if (e.key === 'Escape') {
    const button = openerNow();
    closeMenus();
    if (button) button.focus();
  } else if (menu.getAttribute('role') === 'menu' && (e.key === 'ArrowDown' || e.key === 'ArrowUp')) {
    const items = $$('button:not([disabled])', menu);
    if (!items.length) return;
    e.preventDefault();
    const i = items.indexOf(document.activeElement);
    items[e.key === 'ArrowDown' ? (i + 1) % items.length : (i <= 0 ? items.length : i) - 1].focus();
  }
});

// Only a press that can become a click on Home counts. A press on a scrollbar has no release event.
document.addEventListener('mousedown', e => {
  if (e.button === 0 && e.target.closest('#s-home button, #s-home .can-open')) pressed = true;
}, true);
// mouseup is not sent over a disabled button, pointerup is. A move with the button up means the release was missed.
for (const type of ['mouseup', 'pointerup', 'pointermove', 'pointercancel']) {
  document.addEventListener(type, e => { if (!(e.buttons & 1)) endPress(); }, true);
}
window.addEventListener('blur', endPress);   // not capturing: every blur inside the page would end the press

async function openFolder(path) {
  try {
    await openPath(path);
  } catch (e) {
    say('foldersMsg', "Couldn't open " + path + '. Check that the folder is still there.', 'problem');
  }
}

/**
 * Add an encrypted folder. A folder that is synced already, or lies inside a plain folder that syncs (neither stopped
 * nor paused), is changed instead (the Make encrypted box), so its plain copy is deleted once the new one is checked.
 */
async function addEncrypted(btn) {
  say('foldersMsg', '');
  let path;
  try { path = await pickFolder('Choose a folder to encrypt'); }
  catch (e) { say('foldersMsg', "The folder window didn't open. Try again.", 'problem'); return; }
  if (!path) return;
  btn.disabled = true;
  try {
    const rows = statusRows();
    const expected = queue.expectedRows(rows);
    const route = encryptRoute(path, rows) === 'change' || encryptRoute(path, expected) === 'change';
    if (route && outsideWhy()) {
      say('foldersMsg', 'Encrypting ' + path + ' changes a folder that is already synced. Add it again when nothing is waiting and no sync is running.', 'problem');
      return;
    }
    if (route) await changeKind(path, 'encrypted');
    else await addEncryptedFolder(path);
  } finally {
    btn.disabled = false;
  }
}

const ADD_MODE_KEY = 'pikpak.addMode';

async function chooseFolderSync(btn) {
  if (home.adding) return;
  home.adding = true;
  renderAddButton();
  try {
    let addMode = 'encrypted';
    try {
      if (localStorage.getItem(ADD_MODE_KEY) === 'standard') addMode = 'standard';
    } catch { /* Storage can be unavailable. */ }
    const choice = await chooseBox({
      title: 'Add folder',
      body: [
        h('p', {}, h('b', { text: 'Standard sync' }), h('br'), 'Files upload as they are and can be opened in the PikPak app.'),
        h('p', {}, h('b', { text: 'Encrypted sync' }), h('br'), 'Files are encrypted on this PC before upload. You can also choose a folder inside a synced folder.')
      ],
      choices: [{ key: 'standard', text: 'Standard sync' }, { key: 'encrypted', text: 'Encrypted sync' }],
      primary: addMode,
      focus: 'primary'
    });
    if (!choice) return;
    try { localStorage.setItem(ADD_MODE_KEY, choice); }
    catch { /* The choice still applies to this add. */ }
    if (choice === 'standard') await addFolder();
    if (choice === 'encrypted') await addEncrypted(btn);
  } finally {
    home.adding = false;
    renderAddButton();
    restoreAddFocus();
  }
}

/**
 * Change a folder between synced and encrypted (to: 'encrypted' | 'plain'). Asks first, then starts the
 * background job (folders.convert). msgId: where the progress line goes (Home's or Settings'). Returns true
 * when the job was started.
 */
async function changeKind(path, to, msgId = 'foldersMsg') {
  const why = outsideWhy();
  if (why) { say(msgId, why, 'problem'); return false; }
  home.configBusy = true;
  try {
    say(msgId, 'Checking the folder' + ELLIPSIS, 'busy');
    let r;
    try { r = await call('folders.convertReview', { path, to }); }
    catch (e) { say(msgId, messageOf(e, "The folder couldn't be checked. Try again."), 'problem'); return false; }
    say(msgId, '');
    const name = r.name || baseName(path);
    // The words, and whether OK and the delete box are on, come from convert.js (too little free space: OK is off).
    const box = convertBox({ ...r, name, path: r.path || path }, to);
    const del = h('input', { type: 'checkbox', checked: box.deleteChecked, disabled: box.deleteDisabled });
    const body = [
      ...box.paragraphs.map(text => h('p', { text })),
      h('label', { class: 'check' }, del,
        h('span', {}, h('b', { text: 'Delete the old copy from PikPak' }), h('br'),
          h('span', { class: 'small', text: box.deleteNote })))
    ];
    const key = await openBox({ title: box.title, body, choices: [{ key: 'ok', text: box.okText, disabled: box.okDisabled }] });
    if (key !== 'ok') return false;
    say(msgId, 'Starting the change' + ELLIPSIS, 'busy');
    let started;
    try {
      started = await call('folders.convert', { path, to, deleteOldCopy: !box.deleteDisabled && del.checked });
    } catch (e) {
      say(msgId, messageOf(e, "The change couldn't start. Try again."), 'problem');
      return false;
    }
    if (started && started.started === false) {
      // Preview mode: nothing was started.
      say(msgId, 'Preview: ' + asList(started.preview).map(String).join(' ') + ' Nothing was changed.', 'done');
      return false;
    }
    home.pendingConversion = startPendingConversion(home.error ? null : home.status, Date.now());
    say(msgId, 'Changing ' + name + '. This runs in the background; you get a notification when it is done.', 'done');
    pollSoon();
    return true;
  } finally {
    home.configBusy = false;
    kickQueue();
  }
}

/** Repair = Invoke-Sync -Resync <name> (private:<name> for an encrypted folder); the README's "A folder keeps failing" comes first. */
async function repairFolder(f) {
  const why = outsideWhy();
  if (why) { say('homeMsg', why, 'problem'); return; }
  home.configBusy = true;
  try {
    const ok = await confirmBox({
      title: 'Repair ' + f.Name + '?',
      // Delete-safety: Repair merges both sides, so it brings the deleted files back.
      body: f.IssueKind === 'delete-safety' ? [
        f.Issue ? h('p', { text: f.Issue }) : null,
        h('p', { text: 'Nothing was deleted: the sync of this folder stopped on purpose.' }),
        h('ul', {},
          h('li', { text: 'Repair brings the deleted files back: it merges this PC and PikPak, so every file that is still on one side is copied to the other again.' }),
          h('li', { text: "Copying them back counts against PikPak's upload limit, so a big folder can take several days." }),
          h('li', { text: "If you deleted the files on purpose, don't repair. Raise 'Stop and ask me if a sync would delete more than' in Settings, Advanced, for one sync, then set it back." }))
      ] : [
        f.Issue ? h('p', { text: f.Issue }) : null,
        h('p', { text: 'Nothing was deleted: the sync of this folder stopped on purpose.' }),
        h('ul', {},
          h('li', { text: "If PikPak's copy was deleted by mistake, restore it from the PikPak app's Trash if you can, then wait for the next sync." }),
          h('li', { text: 'Otherwise, Repair merges this PC and PikPak. Nothing is deleted; if a file differs on the two sides, the replaced copy is kept in your deleted files for 30 days.' }),
          h('li', { text: "Whatever is missing is uploaded. That counts against PikPak's upload limit, so a big folder can take several days." }),
          h('li', { text: 'If you really meant to delete the folder from PikPak, delete it on this PC instead, or remove it from syncing.' }))
      ],
      ok: 'Repair'
    });
    if (!ok) return;
    say('homeMsg', 'Starting the repair of ' + f.Name + ELLIPSIS, 'busy');
    try {
      await call('sync.repair', { name: f.Name, private: !!f.Private });
      say('homeMsg', 'Repairing ' + f.Name + '. It runs in the background; you can keep using your PC.', 'done');
      pollSoon();
    } catch (e) {
      say('homeMsg', messageOf(e, "The repair couldn't start. Try again."), 'problem');
    }
  } finally {
    home.configBusy = false;
    kickQueue();
  }
}

let spaceInflight = false;
async function refreshSpace() {
  if (spaceInflight || !home.started) return;
  spaceInflight = true;
  try {
    const a = await call('about');
    if (a && a.usedBytes !== null && a.usedBytes !== undefined && a.totalBytes) {
      home.space = { used: Number(a.usedBytes), total: Number(a.totalBytes) };
    }
    home.spaceError = null;
  } catch (e) {
    home.spaceError = e;
  } finally {
    spaceInflight = false;
  }
  if (app.current === 'home') renderSpace();
}

function setBar(barId, fillId, pct, over) {
  $('#' + fillId).style.width = Math.max(0, Math.min(100, pct)) + '%';
  $('#' + barId).classList.toggle('over', !!over);
}

function renderSpace() {
  const sp = home.space;
  if (!sp || !sp.total) {
    setBar('spaceBar', 'spaceFill', 0, false);
    $('#spaceText').textContent = home.spaceError || home.error ? "Couldn't check right now." : 'Checking' + ELLIPSIS;
    return;
  }
  const pct = sp.used / sp.total * 100;
  setBar('spaceBar', 'spaceFill', pct, pct >= 90);
  $('#spaceText').textContent = fmtSize(sp.used) + ' of ' + fmtSize(sp.total) + ' used';
}

const DAY_NOTE = "This is the daily limit you set, not PikPak's own. Syncing waits for tomorrow if you reach it. Change it in Settings, under Advanced.";
const MONTH_NOTE = 'This is the monthly limit you set, kept under what PikPak allows apps. Syncing waits for the 1st if you reach it.';

function renderDay() {
  const d = home.status && home.status.Day;
  if (!d) {
    setBar('dayBar', 'dayFill', 0, false);
    $('#dayText').textContent = home.error ? "Couldn't check right now." : 'Checking' + ELLIPSIS;
    return;
  }
  const used = Number(d.UsedGB) || 0;
  const budget = Number(d.BudgetGB) || 0;
  const pct = budget ? used / budget * 100 : 0;
  setBar('dayBar', 'dayFill', pct, budget && pct >= 100);
  $('#dayText').textContent = fmtSize(used * GIB) + (budget ? ' of ' + fmtSize(budget * GIB) : '');
  $('#dayNote').textContent = budget ? DAY_NOTE : 'No daily limit is set. You can set one in Settings, under Advanced.';
}

function renderMonth() {
  const m = home.status && home.status.Month;
  if (!m) {
    setBar('monthBar', 'monthFill', 0, false);
    $('#monthText').textContent = home.error ? "Couldn't check right now." : 'Checking' + ELLIPSIS;
    return;
  }
  const used = Number(m.UsedGB) || 0;
  const budget = Number(m.BudgetGB) || 0;
  const pct = budget ? used / budget * 100 : 0;
  setBar('monthBar', 'monthFill', pct, budget && pct >= 100);
  $('#monthText').textContent = fmtSize(used * GIB) + (budget ? ' of ' + fmtSize(budget * GIB) : '');
  $('#monthNote').textContent = budget ? MONTH_NOTE : "No monthly limit is set. PikPak's own limit for apps still applies.";
}

/** PikPak's own web page, in the default browser. */
async function openPikpak(btn) {
  btn.disabled = true;
  say('shortcutMsg', '');
  try {
    await openUrl('https://mypikpak.com/drive');
  } catch (e) {
    say('shortcutMsg', messageOf(e, "PikPak couldn't be opened in your browser. Try again."), 'problem');
  } finally {
    btn.disabled = false;
  }
}

// ===== get back a deleted file ======================================================================

const restore = {
  items: null,           // HoldingItem list, null while loading or after a failed listing
  failed: false,         // the last listing failed: no list, only Try again
  restored: new Map(),   // item key -> restoredTo
  restoring: new Set(),  // item keys with a restore under way
  seq: 0
};

const itemKey = it => [it.Source, it.Date, it.Private ? 'enc' : 'plain', it.Pair, it.RelPath].join('|');

async function showRestore() {
  const seq = ++restore.seq;
  restore.items = null;
  restore.failed = false;
  renderRestore();
  say('restoreMsg', 'Looking for deleted files' + ELLIPSIS, 'busy');
  let items = null;
  let note = '';
  let kind = 'quiet';
  try {
    const r = await callFull('holding.list');
    items = asList(r.data);
    note = r.warning || '';
  } catch (e) {
    // Never "No deleted files" after a failed listing: the error and Try again, no list.
    note = messageOf(e, "The deleted files couldn't be listed. Try again.");
    kind = 'problem';
  }
  if (seq !== restore.seq) return;
  restore.items = items;
  restore.failed = items === null;
  say('restoreMsg', note, kind);
  renderRestore();
}

function renderRestore() {
  const list = $('#restoreList');
  if (restore.failed) {
    list.hidden = false;
    list.replaceChildren(h('div', { class: 'lrow empty' }, h('button', { class: 'btn', text: 'Try again', onclick: showRestore })));
    return;
  }
  if (restore.items === null) { list.hidden = true; list.replaceChildren(); return; }
  list.hidden = false;
  const q = $('#restoreSearch').value.trim().toLowerCase();
  const shown = restore.items.filter(it => !q
    || String(it.Name || '').toLowerCase().includes(q)
    || String(it.RelPath || '').toLowerCase().includes(q));
  if (!restore.items.length) {
    list.replaceChildren(h('div', { class: 'lrow empty', text: 'No deleted files from the last 30 days.' }));
    return;
  }
  if (!shown.length) {
    list.replaceChildren(h('div', { class: 'lrow empty', text: 'No deleted files match "' + $('#restoreSearch').value.trim() + '".' }));
    return;
  }
  list.replaceChildren(...shown.map(it => {
    const rel = String(it.RelPath || '');
    const cut = rel.lastIndexOf('\\');
    const from = 'From ' + it.Pair + (cut > 0 ? '\\' + rel.slice(0, cut) : '');
    const key = itemKey(it);
    const done = restore.restored.get(key);
    let action;
    if (done !== undefined) {
      action = h('span', { class: 'pill', text: 'Back in ' + it.Pair, title: done || '' });
    } else if (restore.restoring.has(key)) {
      action = h('button', { class: 'btn', text: 'Restoring' + ELLIPSIS, disabled: true });
    } else {
      action = h('button', { class: 'btn', text: 'Restore', onclick: () => restoreItem(it) });
    }
    return h('div', { class: 'lrow' },
      h('div', {}, h('div', { class: 'fname', text: it.Name }), h('div', { class: 'fpath', text: from, title: it.RestoreTo || '' }, ...(it.Private ? [' ', h('span', { class: 'pill wait', text: 'Encrypted' })] : []))),
      h('span', { class: 'small', text: 'Deleted ' + fmtDay(it.Date) }),
      action);
  }));
}

async function restoreItem(it) {
  // One restore per item at a time: a re-drawn list (search, reopening the screen) shows it as under way.
  const key = itemKey(it);
  if (restore.restoring.has(key) || restore.restored.has(key)) return;
  restore.restoring.add(key);
  renderRestore();
  say('restoreMsg', '');
  try {
    const r = await call('holding.restore', { item: it });
    const to = (r && r.restoredTo) || '';
    restore.restored.set(key, to);
    if (to && baseName(to) !== it.Name) {
      say('restoreMsg', it.Name + ' is back as "' + baseName(to) + '", because a file with that name is already there.', 'done');
    }
  } catch (e) {
    say('restoreMsg', messageOf(e, it.Name + " couldn't be restored. Try again."), 'problem');
  } finally {
    restore.restoring.delete(key);
    renderRestore();
  }
}

// ===== reorganise PikPak for the new folder tree ====================================================

// The box's state. plan: the migration.preview answer. answers: unconnected folder (index) -> 'keep' | 'delete'.
// confirmed: indexes whose delete the owner confirmed. holdingOk: the tick box for the old encrypted holding.
const mig = {
  open: false, busy: false, finished: false,
  plan: null, answers: new Map(), confirmed: new Set(), holdingOk: false, inputs: []
};

/** The banner above Home's folder list: shown while the status says the layout is not migrated yet. */
function renderMigrationBanner() {
  const needed = !home.error && !!home.status && home.status.LayoutMigrationNeeded === true;
  $('#migrationBanner').hidden = !needed;
  const btn = $('#migrationOpen');
  const off = queue.busy() || isRunning();
  btn.disabled = off;
  btn.title = off ? (queue.busy() ? LIST_BUSY : RUNNING_TIP) : '';
}

/** What the owner has answered, ready for migration.run; null while something is still unanswered. */
function migrationDecisions() {
  const plan = mig.plan;
  if (!plan) return null;
  const decisions = {};
  let hasDelete = false;
  const list = asList(plan.unconnected);
  for (let i = 0; i < list.length; i++) {
    const a = mig.answers.get(i);
    if (a !== 'keep' && a !== 'delete') return null;
    if (a === 'delete') {
      if (!mig.confirmed.has(i)) return null;
      hasDelete = true;
    }
    decisions[list[i].rawName] = a;
  }
  if (plan.holding) {
    if (!mig.holdingOk) return null;
    decisions._holding = 'delete';
    hasDelete = true;
  }
  return { decisions, confirmDelete: hasDelete };
}

/** Enables or disables the box's controls from its state. */
function updateMigrationControls() {
  const go = $('#migrationGo');
  go.disabled = mig.busy || mig.finished || migrationDecisions() === null;
  go.hidden = mig.finished;
  go.textContent = mig.busy && mig.plan ? 'Reorganising' + ELLIPSIS : 'Reorganise now';
  const cancel = $('#migrationCancel');
  cancel.disabled = mig.busy;
  cancel.textContent = mig.finished ? 'Close' : 'Cancel';
  for (const el of mig.inputs) el.disabled = mig.busy;
  $$('#migrationBody .mig-confirm').forEach(row => {
    row.hidden = mig.answers.get(Number(row.dataset.index)) !== 'delete';
  });
}

/** The box's body for a preview: the moves, one choice per unconnected folder, the holding tick box. */
function buildMigrationBody(plan) {
  mig.inputs = [];
  const nodes = [h('p', { text: 'PikPak Sync moves your folders in PikPak into the new folder tree. The moves happen inside PikPak: nothing is uploaded or downloaded.' })];
  const moves = asList(plan.moves);
  if (moves.length) {
    nodes.push(h('h4', { class: 'section', text: 'What will move' }));
    nodes.push(h('ul', { class: 'mig-moves' }, moves.map(m =>
      h('li', { text: m.name + ': ' + m.from + ' → ' + m.to }))));
  } else {
    nodes.push(h('p', { text: 'Nothing needs to move.' }));
  }
  const unconnected = asList(plan.unconnected);
  if (unconnected.length) {
    nodes.push(h('h4', { class: 'section', text: "Encrypted folders in PikPak that aren't on this PC" }));
    nodes.push(h('p', { class: 'small', text: 'Keep it leaves a folder in PikPak, in a folder called _unconnected. Choose what happens to each one.' }));
    unconnected.forEach((u, i) => {
      const name = u.name || 'This folder';
      mig.answers.set(i, 'keep');
      const radio = (value, text) => {
        const input = h('input', { type: 'radio', name: 'mig-choice-' + i, value, checked: value === 'keep' });
        input.addEventListener('change', () => {
          if (!input.checked) return;
          mig.answers.set(i, value);
          if (value === 'keep') { mig.confirmed.delete(i); sure.checked = false; }
          updateMigrationControls();
        });
        mig.inputs.push(input);
        return h('label', { class: 'check' }, input, h('span', { text }));
      };
      const sure = h('input', { type: 'checkbox' });
      sure.addEventListener('change', () => {
        if (sure.checked) mig.confirmed.add(i); else mig.confirmed.delete(i);
        updateMigrationControls();
      });
      mig.inputs.push(sure);
      nodes.push(h('div', { class: 'mig-folder' },
        h('div', { class: 'fname', text: name }),
        radio('keep', 'Keep it'),
        radio('delete', 'Delete it'),
        h('div', { class: 'mig-confirm', 'data-index': i, hidden: true },
          h('p', { class: 'mig-warn', text: 'This deletes ' + name + ' from PikPak for good.' }),
          h('label', { class: 'check' }, sure, h('span', { text: 'Yes, delete ' + name + ' for good' })))));
    });
  }
  if (plan.holding) {
    const tick = h('input', { type: 'checkbox' });
    tick.addEventListener('change', () => { mig.holdingOk = tick.checked; updateMigrationControls(); });
    mig.inputs.push(tick);
    nodes.push(h('h4', { class: 'section', text: 'Old deleted files' }));
    nodes.push(h('label', { class: 'check' }, tick,
      h('span', { text: 'Deleted encrypted files kept until ' + fmtDay(plan.holding.newest) + ' will be removed' })));
  }
  return nodes;
}

/** Banner button: opens the box and asks migration.preview what would happen. */
async function openMigration() {
  const dlg = $('#migrationBox');
  if (mig.open || dlg.open) return;
  Object.assign(mig, { open: true, busy: true, finished: false, plan: null, holdingOk: false, inputs: [] });
  mig.answers.clear();
  mig.confirmed.clear();
  say('migrationMsg', '');
  $('#migrationBody').replaceChildren(h('p', { class: 'small', text: 'Checking PikPak' + ELLIPSIS }));
  updateMigrationControls();
  dlg.showModal();
  try {
    const plan = await call('migration.preview');
    if (!plan || plan.ok === false) {
      $('#migrationBody').replaceChildren();
      say('migrationMsg', (plan && plan.message) || "PikPak couldn't be checked. Try again.", 'problem');
    } else {
      mig.plan = plan;
      $('#migrationBody').replaceChildren(...buildMigrationBody(plan));
    }
  } catch (e) {
    $('#migrationBody').replaceChildren();
    say('migrationMsg', messageOf(e, "PikPak couldn't be checked. Try again."), 'problem');
  } finally {
    mig.busy = false;
    updateMigrationControls();
  }
}

/** Reorganise now: migration.run with the answers. On success the banner goes and a sync starts. */
async function runMigration() {
  const answered = migrationDecisions();
  if (!answered || mig.busy || mig.finished) return;
  mig.busy = true;
  updateMigrationControls();
  say('migrationMsg', 'Reorganising PikPak' + ELLIPSIS + ' This can take several minutes. Keep PikPak Sync open.', 'busy');
  let r = null;
  try {
    r = await call('migration.run', { decisions: answered.decisions, confirmDelete: answered.confirmDelete });
  } catch (e) {
    say('migrationMsg', messageOf(e, "PikPak couldn't be reorganised. Try again; it carries on where it stopped."), 'problem');
  }
  mig.busy = false;
  if (!r) { updateMigrationControls(); pollStatus(); return; }
  const lines = asList(r.preview).map(String);
  if (lines.length) {
    // Preview mode: nothing was changed.
    say('migrationMsg', 'Preview: ' + lines.join(' ') + ' Nothing was changed.', 'done');
    updateMigrationControls();
    return;
  }
  if (r.ok !== true) {
    say('migrationMsg', r.message || "PikPak couldn't be reorganised. Try again; it carries on where it stopped.", 'problem');
    updateMigrationControls();
    pollStatus();
    return;
  }
  mig.finished = true;
  updateMigrationControls();
  if (home.status) home.status.LayoutMigrationNeeded = false;
  renderMigrationBanner();
  let text = r.message || 'PikPak is reorganised.';
  say('migrationMsg', text, 'done');
  await pollStatus();
  try {
    await call('sync.start');
    text += ' A sync has started.';
    pollSoon();
  } catch (e) {
    text += " The first sync couldn't start: " + messageOf(e, 'Try Sync now.');
  }
  say('migrationMsg', text, 'done');
  say('homeMsg', text, 'done');
}

function initMigrationBox() {
  const dlg = $('#migrationBox');
  $('#migrationOpen').addEventListener('click', () => openMigration());
  $('#migrationGo').addEventListener('click', () => runMigration());
  $('#migrationCancel').addEventListener('click', () => { if (!mig.busy) dlg.close(); });
  // Escape must not close the box while PikPak is being checked or moved.
  dlg.addEventListener('cancel', ev => { if (mig.busy) ev.preventDefault(); });
  dlg.addEventListener('close', () => { mig.open = false; kickQueue(); });
}

// ===== start-up =====================================================================================

function wire() {
  initConfirmBox();
  initMigrationBox();
  initFolderBoxes({
    confirmBox,
    chooseBox,
    rows: () => asList(home.status && home.status.Folders),
    isBusy: () => home.configBusy,
    setBusy: on => { home.configBusy = !!on; if (!on) kickQueue(); },
    // The status first, so a folder just stopped draws as its own row when its level is listed again.
    refresh: refreshAfterChange,
    reveal: revealPath,
    startTargetedSync: requestTargetedSync,
    refreshSoon: () => pollSoon(),
    expectedRows: () => queue.expectedRows(statusRows()),
    outsideWhy: () => outsideWhy(),
    alreadyAdding: path => queue.alreadyText('add', path),
    enqueue: request => enqueue(request),
    freshStatus: () => freshStatus(),
    startFolderSync: path => startFolderSync(path),
    epoch: () => currentEpoch()
  });
  wireSetup();
  wireRestore();
  wireSettings();
  $('#addFolder').addEventListener('click', ev => chooseFolderSync(ev.currentTarget));
  $('#queueCancel').addEventListener('click', () => {
    queue.cancelWaiting();
    onQueueChanged(null);
    runner.kick();
    const target = queue.items().length ? $('#queueTitle') : $('#statusTitle');
    target?.focus({ preventScroll: true });
  });
  $('#folderFilter').addEventListener('input', () => { closeMenus(); renderFolders(); });
  $('#openPikpak').addEventListener('click', ev => openPikpak(ev.currentTarget));
  $('#restoreSearch').addEventListener('input', renderRestore);
  // The tray's Sync now / Pause run outside the page: look at the status again afterwards.
  listen('tray-action', ev => {
    const p = (ev && ev.payload) || {};
    if (p.action === 'sync.start' && p.result && p.result.ok) {
      if (!home.pendingRun) home.pendingRun = startPendingRun(home.error ? null : home.status, Date.now());
      pollSoon();
    } else pollStatus();
    if (app.current === 'settings') settingsTrayChanged();
  }).catch(() => {});
  // Quit: Rust decides, the page empties its waiting list and follows the new epoch.
  listen('quit-state', ev => {
    const p = (ev && ev.payload) || {};
    if (p.quitting) {
      queue.quit();
      if (typeof p.epoch === 'number') home.epoch = p.epoch;
      home.quitting = true;
      say('queueMsg', '');
      if (app.current === 'home') renderHome();
      else renderQueue();
    } else {
      home.quitting = false;
      if (typeof p.epoch === 'number') home.epoch = p.epoch;
      updateTray();
      if (app.current === 'home') renderHome();
      else renderQueue();
      runner.kick();
    }
  }).catch(() => {});
  // The app's folder watcher marked a changed folder or started its sync: show it now, not at the next poll.
  listen('folder-changed', () => pollSoon()).catch(() => {});
}

async function start() {
  wire();
  try { app.info = await invoke('app_info'); } catch (e) { app.info = null; }
  document.title = appName();
  $('.appname').textContent = appName();
  if (app.info && app.info.preview_setup) {
    // Preview mode walks the setup screens whatever this PC has; every call runs as a preview.
    setPreviewAll(true);
    $('#previewBanner').hidden = false;
    go('setup');
    return;
  }
  let failure = null;
  try { await call('config.get'); } catch (e) { failure = e; }
  // The engine answered, so this version works: the old copy and a leftover download can go.
  if (failure?.code !== 'internal') invoke('update_started').catch(() => {});
  // Any other failure (a broken settings file, the helper not starting): Home shows it as its status.
  if (failure?.code === 'config-missing') { go('setup'); return; }
  home.started = true;
  go('home'); // showHome reads `status` and `about`, and polling carries on from there
  runCleanupOnce();
}

/**
 * One-time cleanup of what the old version left on this PC (drives, Explorer menu, old sync trigger).
 * Runs once per app start, after the first status read so Home is never delayed. A failure is ignored
 * here: the bridge has already logged it.
 */
async function runCleanupOnce() {
  try {
    if (home.inflight) await home.inflight;
    await call('cleanup');
  } catch (e) { /* logged by the bridge; never blocks the app */ }
  // Folders set up before folder IDs get theirs once (adopting an ID file already in the folder).
  // While a sync runs it answers `later`; the next app start tries again.
  try {
    const r = await call('folders.ensureIds');
    if (r && Number(r.assigned) > 0 && !asList(r.preview).length) pollStatus();
  } catch (e) {
    console.error('folders.ensureIds failed:', e);
  }
}

start();
