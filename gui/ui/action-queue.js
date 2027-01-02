// The folder action queue on Home: what is waiting, its rules (order, opposites, dependent failures,
// expected rows), texts and the small runner. No page or Tauri code, so Node can test it
// (tests/js/action-queue.test.mjs).

import { normPath, isUnder } from './tree.js';
import { ELLIPSIS } from './util.js';

export const CHANGED = 'This folder has changed since you chose this.';
export const NOT_CHECKED = "The folder couldn't be checked.";
export const NOT_RUN = 'Not run: an earlier change failed.';
export const LIST_BUSY = 'Waiting for your folder changes to finish.';

const KINDS = ['add', 'pause', 'resume', 'stop', 'stopInside', 'start', 'startAll', 'forget', 'sync', 'deleteRemote'];

const LABELS = {
  add: 'Add folder',
  pause: 'Pause syncing',
  resume: 'Resume',
  stop: 'Stop sync',
  stopInside: 'Stop sync',
  start: 'Start sync',
  startAll: 'Start sync for all subfolders',
  forget: 'Remove from list',
  sync: 'Sync this folder',
  deleteRemote: 'Delete the PikPak copy'
};

const RUNNING = {
  add: 'Adding',
  pause: 'Pausing',
  resume: 'Resuming',
  stop: 'Stopping',
  stopInside: 'Stopping',
  start: 'Starting',
  startAll: 'Starting',
  forget: 'Removing',
  sync: 'Starting the sync',
  deleteRemote: 'Deleting the PikPak copy'
};

const NOTES = {
  add: null,
  pause: 'Pause waiting',
  resume: 'Resume waiting',
  stop: 'Stop waiting',
  stopInside: 'Stop waiting',
  start: 'Start waiting',
  startAll: 'Start waiting',
  forget: 'Remove waiting',
  sync: 'Sync waiting',
  deleteRemote: 'Delete waiting'
};

const DONE = {
  add: 'Added.',
  pause: 'Paused.',
  resume: 'Resumed.',
  stop: 'Stopped.',
  stopInside: 'Stopped.',
  start: 'Started.',
  startAll: 'Started.',
  forget: 'Removed from the list.',
  sync: 'Sync requested.',
  deleteRemote: 'Deleted.'
};

const isStopDelete = item => item && item.kind === 'stop' && item.deleteRemote === true;

export function labelOf(item) {
  if (isStopDelete(item)) return 'Stop sync and delete from PikPak';
  return LABELS[item?.kind] || '';
}

export function runningText(item) {
  if (isStopDelete(item)) return 'Deleting the PikPak copy' + ELLIPSIS;
  const text = RUNNING[item?.kind];
  return text ? text + ELLIPSIS : '';
}

export function doneText(item) {
  return DONE[item?.kind] || '';
}

/** The note on the folder's row while this item waits, or null when it has none. */
function noteOf(item) {
  return item && item.kind in NOTES ? NOTES[item.kind] : null;
}

export function headingText(counts) {
  const running = Number(counts?.running) || 0;
  const waiting = Number(counts?.waiting) || 0;
  const parts = [];
  if (running > 0) parts.push(running + ' running');
  if (waiting > 0) parts.push(waiting + ' waiting');
  return parts.length ? 'Folder changes: ' + parts.join(', ') : 'Folder changes';
}

export function madeText(n) {
  const k = Number(n) || 0;
  return k + ' folder change' + (k === 1 ? '' : 's') + ' made.';
}

const listOf = rows => (Array.isArray(rows) ? rows : []);

/** True when rows holds a row with the same name, kind and path as item. */
export const sameFolder = (item, rows) => listOf(rows).some(r =>
  r && r.Name === item?.name && !!r.Private === !!item?.private && normPath(r.Local) === normPath(item?.path));

/** True when the two paths are the same, or one lies inside the other. */
export function related(a, b) {
  const x = normPath(a);
  const y = normPath(b);
  if (x === '' || y === '') return false;
  return x === y || isUnder(a, b) || isUnder(b, a);
}

// The two kinds of stop (and stop with delete) count as one action.
const actionGroup = kind => (kind === 'stopInside' ? 'stop' : kind);

function oppositeKinds(request) {
  if (request.kind === 'pause') return ['resume'];
  if (request.kind === 'resume') return ['pause'];
  if (request.kind === 'start') return ['stop', 'stopInside'];
  if (request.kind === 'stop' && request.deleteRemote !== true) return ['start'];
  if (request.kind === 'stopInside') return ['start'];
  return [];
}

function waitingForPath(list, path) {
  const k = normPath(path);
  for (let i = list.length - 1; i >= 0; i--) {
    const it = list[i];
    if (it.state === 'waiting' && normPath(it.path) === k) return it;
  }
  return null;
}

/**
 * The waiting opposite item a new request would cancel, or null. It must be the folder's latest waiting
 * item and no other waiting item may lie strictly inside or around its folder.
 */
function oppositeTarget(list, request) {
  const kinds = oppositeKinds(request);
  if (!kinds.length) return null;
  const latest = waitingForPath(list, request.path);
  if (!latest || !kinds.includes(latest.kind)) return null;
  if (latest.kind === 'stop' && latest.deleteRemote === true) return null;
  const layer = normPath(latest.path);
  const blocked = list.some(it => it !== latest && it.state === 'waiting'
    && normPath(it.path) !== layer && related(it.path, latest.path));
  return blocked ? null : latest;
}

function duplicateItem(list, kind, path) {
  const group = actionGroup(kind);
  const k = normPath(path);
  return list.find(it => (it.state === 'waiting' || it.state === 'running')
    && actionGroup(it.kind) === group && normPath(it.path) === k) || null;
}

function duplicateText(item, path) {
  if (item.kind === 'add') {
    const p = path || item.path;
    return item.state === 'running' ? p + ' is already being added.' : p + ' is already waiting to be added.';
  }
  const label = labelOf(item);
  const name = item.name || item.path;
  return item.state === 'running'
    ? label + ' is already running for ' + name + '.'
    : label + ' is already waiting for ' + name + '.';
}

export function createQueue() {
  let seq = 0;
  let made = 0;
  const list = [];

  const count = state => list.filter(it => it.state === state).length;
  const busy = () => list.some(it => it.state === 'running' || it.state === 'waiting');

  function ordered() {
    const running = list.filter(it => it.state === 'running');
    const waiting = list.filter(it => it.state === 'waiting');
    const rest = list.filter(it => it.state !== 'running' && it.state !== 'waiting');
    return [...running, ...waiting, ...rest];
  }

  function add(request) {
    const req = request || {};
    const target = oppositeTarget(list, req);
    if (target) {
      list.splice(list.indexOf(target), 1);
      return { result: 'cancelled', item: target, text: '' };
    }
    const dup = duplicateItem(list, req.kind, req.path);
    if (dup) return { result: 'duplicate', item: dup, text: duplicateText(dup, req.path) };
    const item = { ...req, id: ++seq, state: 'waiting', text: '', detail: '', again: false };
    list.push(item);
    return { result: 'added', item, text: '' };
  }

  function alreadyText(kind, path) {
    const dup = duplicateItem(list, kind, path);
    if (!dup) return null;
    if (kind === 'add' || dup.kind === 'add') {
      const p = kind === 'add' ? path : dup.path;
      return dup.state === 'running' ? p + ' is already being added.' : p + ' is already waiting to be added.';
    }
    return duplicateText(dup, path);
  }

  function next() {
    if (list.some(it => it.state === 'running')) return null;
    return list.find(it => it.state === 'waiting') || null;
  }

  function begin(id) {
    const item = list.find(it => it.id === id);
    if (!item || item.state !== 'waiting') return false;
    if (list.some(it => it.state === 'running')) return false;
    const first = next();
    if (!first || first.id !== id) return false;
    item.state = 'running';
    item.text = runningText(item);
    item.detail = '';
    item.again = false;
    return true;
  }

  function finish(id, outcome) {
    const item = list.find(it => it.id === id);
    if (!item) return;
    const out = outcome || { result: 'dropped' };
    if (out.result === 'done') {
      if (out.warning) {
        item.state = 'warning';
        item.text = String(out.warning);
        item.detail = out.detail ? String(out.detail) : '';
        item.again = false;
        if (!out.preview) made += 1;
      } else if (out.preview) {
        item.state = 'warning';
        item.text = out.text ? String(out.text) : '';
        item.detail = out.detail ? String(out.detail) : '';
        item.again = false;
      } else {
        list.splice(list.indexOf(item), 1);
        made += 1;
      }
    } else if (out.result === 'failed') {
      item.state = 'failed';
      item.text = out.text || '';
      item.detail = out.detail ? String(out.detail) : '';
      item.again = out.again === true;
      // Only the failed folder's own waiting items inherit the failure (not their relatives in turn).
      for (const other of list) {
        if (other !== item && other.state === 'waiting' && related(other.path, item.path)) {
          other.state = 'failed';
          other.text = NOT_RUN;
          other.detail = '';
          other.again = false;
        }
      }
    } else if (out.result === 'locked') {
      item.state = 'waiting';
      item.text = '';
      item.detail = '';
      item.again = false;
      list.splice(list.indexOf(item), 1);
      list.unshift(item);
    } else if (out.result === 'dropped') {
      list.splice(list.indexOf(item), 1);
    }
  }

  function remove(id) {
    const item = list.find(it => it.id === id);
    if (!item || item.state === 'running') return false;
    list.splice(list.indexOf(item), 1);
    return true;
  }

  function cancelWaiting() {
    for (let i = list.length - 1; i >= 0; i--) {
      if (list[i].state === 'waiting') list.splice(i, 1);
    }
  }

  function quit() {
    for (let i = list.length - 1; i >= 0; i--) {
      if (list[i].state !== 'running') list.splice(i, 1);
    }
    made = 0;
  }

  function counts() {
    return { running: count('running'), waiting: count('waiting'), failed: count('failed'), warning: count('warning') };
  }

  function expectedRows(rows) {
    const original = listOf(rows);
    const out = original.map(r => ({ ...r }));
    const before = new Map();
    for (const r of original) if (r && r.Local) before.set(normPath(r.Local), r);
    for (const item of ordered()) {
      if (item.state !== 'running' && item.state !== 'waiting') continue;
      applyItem(out, before, item);
    }
    recomputeTree(out);
    return out;
  }

  function waitingStopInside(path) {
    const k = normPath(path);
    return list.find(it => it.state === 'waiting' && it.kind === 'stopInside' && normPath(it.path) === k) || null;
  }

  function canCancelStopInside(path) {
    const target = oppositeTarget(list, { kind: 'start', path });
    return !!target && target.kind === 'stopInside';
  }

  function note(path) {
    const latest = waitingForPath(list, path);
    return latest ? noteOf(latest) : null;
  }

  function takeMade() {
    if (busy() || made <= 0) return null;
    const n = made;
    made = 0;
    return n;
  }

  return {
    add, alreadyText, items: ordered, next, begin, finish, remove, cancelWaiting, quit,
    counts, busy, expectedRows, waitingStopInside, canCancelStopInside, note, takeMade
  };
}

const pathIs = (r, path) => r && normPath(r.Local) === normPath(path);
const insidePath = (r, path) => r && isUnder(r.Local, path);
const aroundPath = (r, path) => r && (normPath(r.Local) === normPath(path) || isUnder(r.Local, path));

function applyItem(rows, before, item) {
  const path = item.path;
  if (!item.kind || !path) return;
  if (item.kind === 'stop') {
    for (const r of rows) if (aroundPath(r, path)) r.OwnStopped = true;
  } else if (item.kind === 'stopInside') {
    for (const r of rows) if (insidePath(r, path)) r.OwnStopped = true;
  } else if (item.kind === 'start') {
    for (const r of rows) if (pathIs(r, path)) r.OwnStopped = false;
  } else if (item.kind === 'startAll') {
    for (const r of rows) if (aroundPath(r, path)) r.OwnStopped = false;
  } else if (item.kind === 'pause') {
    for (const r of rows) if (aroundPath(r, path)) r.Paused = true;
  } else if (item.kind === 'resume') {
    for (const r of rows) {
      if (pathIs(r, path)) r.Paused = false;
      else if (insidePath(r, path)) {
        const was = before.get(normPath(r.Local));
        r.Paused = !!(was && was.Paused);
      }
    }
  } else if (item.kind === 'forget') {
    for (const r of rows) if (pathIs(r, path)) r.Removing = true;
  }
}

function recomputeTree(rows) {
  const active = rows.filter(r => r && !r.Removing);
  for (const r of rows) {
    if (!r) continue;
    let stoppedBy = null;
    let bestLen = Infinity;
    let top = true;
    for (const o of active) {
      if (o === r) continue;
      if (isUnder(r.Local, o.Local)) {
        top = false;
        if (o.OwnStopped) {
          const len = normPath(o.Local).length;
          if (len < bestLen) { bestLen = len; stoppedBy = o.Local; }
        }
      }
    }
    r.StoppedBy = stoppedBy;
    r.Stopped = !!r.OwnStopped || stoppedBy !== null;
    r.StoppedInside = active.filter(o => o !== r && isUnder(o.Local, r.Local) && o.OwnStopped).length;
    r.TopLevel = top;
  }
}

function samePlain(a, b) {
  return JSON.stringify(a) === JSON.stringify(b);
}

function insideBasis(id, kind) {
  const raw = id && id.insideByKind ? id.insideByKind[kind] : null;
  const arr = Array.isArray(raw) ? raw : (raw ? [raw] : []);
  return arr.filter(Boolean)
    .map(n => ({ path: normPath(n.path), kind: n.kind === 'encrypted' ? 'encrypted' : 'synced' }))
    .sort((a, b) => {
      const ka = a.path + '|' + a.kind;
      const kb = b.path + '|' + b.kind;
      return ka < kb ? -1 : ka > kb ? 1 : 0;
    });
}

/** The plain data an add box was based on (D9): case, configured match, PikPak match, folders inside. */
export function addBasis(identifyAnswer, kind) {
  const id = identifyAnswer || {};
  const cfg = id.configured || null;
  const unchecked = !!id.warning;
  const pk = unchecked ? null : (id.pikpak || null);
  return {
    case: id.case || null,
    configured: cfg ? {
      name: String(cfg.name || ''),
      private: !!cfg.private,
      path: normPath(cfg.path || ''),
      exists: cfg.exists !== false
    } : null,
    pikpak: pk ? {
      remote: String(pk.remote || ''),
      name: String(pk.name || ''),
      matches: !!pk.matches,
      id: pk.id === null || pk.id === undefined ? '' : String(pk.id)
    } : null,
    inside: insideBasis(id, kind),
    unchecked
  };
}

/** null when the add is still the one the box showed, NOT_CHECKED or CHANGED otherwise. */
export function compareBasis(was, now) {
  if (!was || !now) return CHANGED;
  if (!was.unchecked && now.unchecked) return NOT_CHECKED;
  if (was.case !== now.case) return CHANGED;
  if (!samePlain(was.configured, now.configured)) return CHANGED;
  if (!samePlain(was.pikpak, now.pikpak)) return CHANGED;
  if (!samePlain(was.inside, now.inside)) return CHANGED;
  return null;
}

export function canDeleteAgain(item, expectedRows) {
  if (!item || item.state !== 'failed' || item.again !== true) return false;
  const row = listOf(expectedRows).find(r => r && sameFolder(item, [r]));
  return !!row && !!row.Stopped && !row.Removing;
}

/** Why the list can't start anything now, checked in the order of the return type. */
export function holdReason({ status, pendingRun, conversionPending, outside, quitting } = {}) {
  if (quitting) return 'quitting';
  if (outside) return 'outside';
  if (pendingRun || (status && (status.SyncRunning || status.Situation === 'running'))) return 'sync';
  if (conversionPending || (status && status.ConversionActive)) return 'conversion';
  return null;
}

/**
 * The queue's runner: one pass takes the next waiting item, checks it, runs it and so on until nothing
 * is waiting or hold() says to stop. A kick during a pass shares its promise and makes it look once more.
 */
export function createRunner({ queue, hold, check, run, changed, locked }) {
  let active = null;
  let kicked = false;
  let afterLock = false;

  function kick() {
    if (active) {
      if (!afterLock) kicked = true;
      return active;
    }
    kicked = false;
    afterLock = false;
    let settlePass;
    const pass = new Promise(resolve => { settlePass = resolve; });
    active = pass;
    (async () => {
      try {
        for (;;) {
          const item = queue.next();
          if (!item) {
            if (kicked && !afterLock) { kicked = false; continue; }
            break;
          }
          if (hold()) {
            if (kicked && !afterLock) { kicked = false; continue; }
            break;
          }
          let failure = null;
          try {
            failure = await check(item);
          } catch {
            failure = NOT_CHECKED;
          }
          const first = queue.next();
          const stillWaiting = queue.items().some(i => i.id === item.id && i.state === 'waiting');
          if (!stillWaiting || !first || first.id !== item.id) continue;
          if (failure) {
            queue.finish(item.id, { result: 'failed', text: failure });
            changed?.(queue.items().find(i => i.id === item.id) || null);
            continue;
          }
          if (hold()) {
            if (kicked && !afterLock) { kicked = false; continue; }
            break;
          }
          if (!queue.begin(item.id)) continue;
          const running = queue.items().find(i => i.id === item.id) || item;
          changed?.(running);
          let outcome;
          try {
            outcome = await run(running);
          } catch {
            outcome = { result: 'failed', text: "That change couldn't be done. Try again." };
          }
          if (!outcome || typeof outcome !== 'object') outcome = { result: 'dropped' };
          queue.finish(item.id, outcome);
          const left = queue.items().find(i => i.id === item.id) || null;
          if (outcome.result === 'locked') {
            afterLock = true;
            locked?.();
            changed?.(left);
            break;
          }
          changed?.(left);
        }
      } finally {
        active = null;
        settlePass();
      }
    })();
    return pass;
  }

  return { kick };
}
