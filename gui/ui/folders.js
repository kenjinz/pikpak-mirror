// Home's folder boxes for folder IDs: the queue's actions (ask, then add to the list), Locate..., Use this folder
// anyway, Give a new ID, the same-ID box, and Add a folder (which first asks folders.identify who the folder is).
// app.js renders the rows and the menu and hands these functions its confirm boxes (initFolderBoxes).
// Nothing here changes an ID, moves anything in PikPak or switches a folder's path without a box first.

import { call, callFull, pickFolder } from './bridge.js';
import { ELLIPSIS, h, asList, say, messageOf, fmtSize, fmtDay, baseName } from './util.js';
import { normPath, stopInsideCount, stopInsideText, encryptRoute } from './tree.js';
import { addBasis, compareBasis, sameFolder, doneText, CHANGED, NOT_CHECKED } from './action-queue.js';

const HOME_MSG = 'foldersMsg';
const DASH = String.fromCharCode(0x2014); // em dash

// From app.js: confirmBox(opts) -> bool, chooseBox(opts) -> key | null, rows() (status Folders),
// isBusy(), setBusy(on), refresh() (status now), startTargetedSync(keys), refreshSoon() (a run just started),
// reveal(path) (show the row of a folder just added or located), expectedRows(), outsideWhy(), alreadyAdding(path),
// enqueue(request), freshStatus(), startFolderSync(path), epoch().
let hooks = null;

export function initFolderBoxes(x) {
  hooks = x;
}

// ===== small helpers ================================================================================

/** One outside change at a time (Home's config lock): a second click while one runs does nothing. */
async function locked(fn) {
  if (hooks.isBusy()) return;
  hooks.setBusy(true);
  try {
    await fn();
  } finally {
    hooks.setBusy(false);
  }
}

const p = text => h('p', { text });

/** folders.add, marked reviewed during an explicit encrypted add. */
const addCall = (args, explicit = false) => callFull('folders.add', explicit ? { ...args, reviewed: true } : args);
const samePath = (a, b) => String(a || '').replace(/[\\/]+$/, '').toLowerCase() === String(b || '').replace(/[\\/]+$/, '').toLowerCase();

/** A done line, or in preview mode what would have happened. */
function sayResult(r, doneText) {
  const lines = r && !Array.isArray(r) ? asList(r.preview).map(String) : [];
  if (lines.length) say(HOME_MSG, 'Preview: ' + lines.join(' ') + ' Nothing was changed.', 'done');
  else say(HOME_MSG, doneText, 'done');
  return lines.length > 0;
}

/** {text, changed}: the folder's size in words (null when unknown) and its last-changed day (null when unknown). */
async function measure(path) {
  try {
    const s = await call('folders.size', { path, maxSeconds: 8 });
    if (s && s.bytes !== null && s.bytes !== undefined) {
      return { text: (s.complete ? '' : 'more than ') + fmtSize(Number(s.bytes)), changed: s.changed || null };
    }
  } catch (e) { /* only information */ }
  return { text: null, changed: null };
}

const sizeWords = m => (m && m.text) || 'size not known';

/**
 * The set-up folders inside the chosen one (folders.identify insideByKind[kind]), one line each, then the notes
 * under the list. Returns an array of nodes (empty when there is nothing to say).
 */
function insideList(rows, complete, problem) {
  const items = asList(rows).map(n => {
    const kind = n.kind === 'encrypted' ? 'encrypted' : 'synced';
    const name = n.name || baseName(n.path);
    let tail = '';
    if (n.state === 'syncing') tail = 'set up on its own';
    else if (n.state === 'paused') tail = 'paused';
    else if (n.state === 'stopped') tail = 'stopped; it stays stopped';
    else if (n.state === 'added') tail = 'its ID file says it was set up ' + kind + '; it is added ' + kind + ' too';
    else if (n.state === 'added-stopped') tail = 'added ' + kind + ', and stopped like the folder it is in';
    return h('li', { text: 'Inside it: ' + name + ' (' + kind + ')' + (tail ? ' ' + DASH + ' ' + tail : '') });
  });
  return [
    items.length ? h('ul', {}, items) : null,
    complete === false ? h('p', { class: 'small', text: 'Not every folder inside could be checked.' }) : null,
    problem ? h('p', { class: 'msg problem', text: String(problem) }) : null
  ].filter(Boolean);
}

/** One problem line per folder whose sync list name would be too long (folders.identify longPaths[kind]). */
function longPathLines(paths) {
  return asList(paths).map(x => h('p', { class: 'msg problem',
    text: 'The path ' + x.path + ' is too long to sync: its sync list name would be ' + x.length
      + ' characters, and Windows allows 255. Choose a folder with a shorter path, or shorten the names above it.' }));
}

/** The kind an add box adds the folder as (before the tick can change it). */
const addKind = (id, explicit = false) => (explicit || id.kind === 'encrypted' ? 'encrypted' : 'synced');

/** Everything the add box says about what lies inside the chosen folder when it is added as kind ('synced' | 'encrypted'). */
function insideNotes(id, kind) {
  const by = k => (id[k] && id[k][kind]) || null;
  return [...insideList(by('insideByKind'), id.insideComplete, by('insideProblem')), ...longPathLines(by('longPaths'))];
}

/** Lines every add box shows under the question: the kind note, a PikPak check that failed, the folders inside. */
const addNotes = (id, explicit = false) => [
  id.kindNote ? p(String(id.kindNote)) : null,
  id.warning ? h('p', { class: 'small', text: String(id.warning) }) : null,
  ...insideNotes(id, addKind(id, explicit)),
  ...asList(id.extraNotes)
];

/** The status row (or configured folder) a box acts on: {name, private, path, insidePair}. */
const fromRow = f => ({ name: f.Name, private: !!f.Private, path: f.Local || '', insidePair: !!f.InsidePair });
const fromConfigured = c => ({ name: c.name, private: !!c.private, path: c.path || '', exists: c.exists !== false });

// The PikPak folder synced folders live under (MirrorRoot). Read once; '' while it couldn't be read (asked again next time).
let mirrorRootCache = '';
async function mirrorRoot() {
  if (mirrorRootCache) return mirrorRootCache;
  try {
    const cfg = await call('config.get');
    if (cfg && cfg.MirrorRoot) mirrorRootCache = String(cfg.MirrorRoot);
  } catch (e) { /* the box then names no place */ }
  return mirrorRootCache;
}

// ===== Adding to the list (ask, then enqueue) =======================================================

/** The rows under folder f (their paths lie inside f's). */
const rowsUnder = f => hooks.rows().filter(x => x !== f && normPath(x.Local).startsWith(normPath(f.Local) + '\\'));

/** Sync this folder: a set-up folder's row, or a subfolder that isn't set up. No box. */
export function syncFolder({ name, private: priv, path, setUp }) {
  hooks.enqueue?.({ kind: 'sync', name, private: priv === null || priv === undefined ? null : !!priv, path, setUp: !!setUp });
}

/** Pause syncing (pause = true) or Resume. No box: nothing is deleted and Resume undoes it. */
export function pauseFolder(f, pause) {
  hooks.enqueue?.({ kind: pause ? 'pause' : 'resume', name: f.Name, private: !!f.Private, path: f.Local, setUp: true });
}

/** Stop sync and optionally delete the PikPak copy. The box shows at once; only a confirmed action joins the list. */
export async function stopFolder(f) {
  const n = rowsUnder(f).filter(x => !x.Stopped).length;
  const body = [
    p('Your files on this PC will stay in place.'),
    p('New and changed files in it are no longer synced. It stays on Home, marked Stopped, so you can start it again.')
  ];
  if (n > 0) body.push(p('The ' + n + (n === 1 ? ' set-up folder inside it stops too.' : ' set-up folders inside it stop too.')));
  const del = h('input', { type: 'checkbox' });
  const hint = p('This deletes the PikPak copy of the folder and the copies of any folders inside it.');
  hint.hidden = true;
  body.push(h('label', { class: 'check' }, del, h('span', { text: 'Also delete this folder from PikPak' })), hint);
  const ok = await hooks.confirmBox({
    title: 'Stop syncing ' + f.Name + '?', body, ok: 'Stop sync', danger: true,
    bindOk: setText => del.addEventListener('change', () => {
      hint.hidden = !del.checked;
      setText(del.checked ? 'Stop sync and delete from PikPak' : 'Stop sync');
    })
  });
  if (!ok) return;
  hooks.enqueue?.({
    kind: 'stop', name: f.Name, private: !!f.Private, path: f.Local, setUp: true, deleteRemote: del.checked === true
  });
}

/** Stop sync on a subfolder that is not set up: a box first, then the list adds it as a stopped folder. */
export async function stopInsideFolder(child, view) {
  const n = stopInsideCount(child.path, hooks.rows());
  const t = stopInsideText(child, view, n);
  const ok = await hooks.confirmBox({ title: t.title, body: t.body.map(p), ok: 'Stop sync', danger: true });
  if (!ok) return;
  hooks.enqueue?.({
    kind: 'stopInside', name: child.name, private: view?.kind === 'encrypted', path: child.path, setUp: false
  });
}

/** Start sync (all: also every stopped folder inside it). No box: the first sync merges both sides and deletes nothing. */
export function startFolder(f, all) {
  hooks.enqueue?.({
    kind: all === true ? 'startAll' : 'start', name: f.Name, private: !!f.Private, path: f.Local, setUp: true
  });
}

/** Remove from list (a stopped top-level folder): a box first; every file and ID file stays where it is. */
export async function forgetFolder(f) {
  const ok = await hooks.confirmBox({
    title: 'Remove ' + f.Name + ' from the list?',
    body: [p('Nothing is deleted: the folder stays on this PC and its copy stays in PikPak. If you add it again, it keeps its kind.')],
    ok: 'Remove from list'
  });
  if (!ok) return;
  hooks.enqueue?.({ kind: 'forget', name: f.Name, private: !!f.Private, path: f.Local, setUp: true });
}

/** The Delete again button on a failed stop-with-delete line: adds folders.deleteRemote for the same folder. */
export function deleteAgain(item) {
  hooks.enqueue?.({ kind: 'deleteRemote', name: item.name, private: item.private, path: item.path, setUp: true });
}

// ===== Checking and running a listed action =========================================================

export async function checkAction(item) {
  if (!item) return NOT_CHECKED;
  if (item.kind === 'add') {
    const choice = item.add || {};
    let answer;
    try {
      answer = await identify(item.path, choice.identifyEncrypted === true, hooks.epoch?.());
    } catch {
      return NOT_CHECKED;
    }
    const kind = choice.args?.encrypted ? 'encrypted' : 'synced';
    const changed = compareBasis(choice.basis, addBasis(answer, kind));
    if (changed) return changed;
  }
  const status = await hooks.freshStatus?.();
  if (!status || status.Situation === 'config-error') return NOT_CHECKED;
  const rows = asList(status.Folders);
  if (item.setUp && !sameFolder(item, rows)) return CHANGED;
  if (item.kind === 'add' && item.add?.explicit && encryptRoute(item.path, rows) !== 'add') return CHANGED;
  return null;
}

const previewOutcome = lines => ({
  result: 'done', preview: true, warning: 'Preview: ' + lines.join(' ') + ' Nothing was changed.'
});

function failedOutcome(e, fallback) {
  if (e?.code === 'locked') return { result: 'locked' };
  if (e?.code === 'quitting') return { result: 'dropped' };
  return { result: 'failed', text: messageOf(e, fallback) };
}

function doneOutcome(item, r, extra = {}) {
  const lines = asList(r?.data?.preview).map(String);
  if (lines.length) return previewOutcome(lines);
  const warning = r?.warning ? doneText(item) + ' ' + r.warning : '';
  return warning ? { result: 'done', warning, ...extra } : { result: 'done', ...extra };
}

const outcomeLine = (launch, startedDetail = '') => (launch.sync?.started
  ? 'A sync has started.' + startedDetail
  : launch.sync?.preview?.join(' ') || launch.sync?.message);

/** The parts of a launch after a save: refresh, request the saved keys, and what was deferred or dropped. */
async function launchSync(result) {
  const pre = asList(result?.data?.preview).map(String);
  if (pre.length) return { preview: pre, sync: null, deferred: [] };
  try {
    await hooks.refresh();
  } catch (e) {
    // The save succeeded. Status polling will retry independently of the launch.
  }
  const keys = result?.data?.syncTargets;
  let sync = null;
  if (Array.isArray(keys) && keys.length > 0 &&
      keys.every(key => typeof key === 'string' && key.trim() && !key.includes('\0'))) {
    try {
      sync = await hooks.startTargetedSync(keys);
    } catch {
      sync = { started: false, message: "PikPak Sync couldn't confirm that the sync started. Check the status." };
    }
  }
  // A first sync refused while busy will run by itself; the engine's "try again" sentence contradicts that.
  if (sync && sync.started === false && typeof sync.message === 'string' &&
      sync.message.includes('The folders will sync with the next run.')) {
    sync = { ...sync, message: sync.message.replace(/\s*Try again when it has finished\./, '') };
  }
  const deferred = [...asList(result?.data?.syncDeferred), ...asList(sync?.syncDeferred), ...asList(sync?.dropped)]
    .filter(item => item?.reason)
    .map(item => [item.name || item.key, item.reason].filter(Boolean).join(': '));
  return { preview: [], sync, deferred };
}

/** Refresh the saved folder before requesting a sync. Report the save even if the launch is refused. */
async function syncAfter(r, doneText, startedDetail = '') {
  const launch = await launchSync(r);
  if (launch.preview.length) {
    sayResult(r.data, doneText);
    return;
  }
  const outcome = outcomeLine(launch, startedDetail);
  say(HOME_MSG, [doneText, outcome, ...launch.deferred, r.warning].filter(Boolean).join(' '),
    (launch.sync && !launch.sync.started) || launch.deferred.length || r.warning ? 'problem' : 'done');
}

/** A done line (or the preview), followed by the call's warning when it has one (then it stays until replaced). */
function doneWithWarning(r, doneText) {
  if (sayResult(r.data, doneText) || !r.warning) return;
  say(HOME_MSG, doneText + ' ' + r.warning, 'problem');
}

/** Runs one list item's engine call(s) and answers what happened (see action-queue.js Outcome). */
export async function runAction(item) {
  const opts = { epoch: hooks.epoch?.() };
  const kind = item?.kind;
  if (kind === 'pause' || kind === 'resume') {
    try {
      const r = await callFull(kind === 'pause' ? 'folders.pause' : 'folders.resume',
        { name: item.name, private: !!item.private }, opts);
      return doneOutcome(item, r);
    } catch (e) {
      return failedOutcome(e, kind === 'pause' ? "That folder couldn't be paused. Try again." : "That folder couldn't be resumed. Try again.");
    }
  }
  if (kind === 'stopInside') {
    try {
      const r = await callFull('folders.stopInside', { path: item.path }, opts);
      return doneOutcome(item, r);
    } catch (e) {
      return failedOutcome(e, "That folder couldn't be stopped. Try again.");
    }
  }
  if (kind === 'stop') {
    const args = { name: item.name, private: !!item.private };
    if (item.deleteRemote) args.deleteRemote = true;
    let r;
    try {
      r = await callFull('folders.stop', args, opts);
    } catch (e) {
      if (e?.code === 'locked' || e?.code === 'quitting') return failedOutcome(e);
      if (e?.timedOut && item.deleteRemote) {
        const status = await hooks.freshStatus?.();
        const row = status ? asList(status.Folders).find(x => x && sameFolder(item, [x])) : null;
        if (row && row.Stopped) {
          return { result: 'failed', text: "Stopped. Deleting the PikPak copy couldn't be confirmed.", again: true };
        }
      }
      return failedOutcome(e, "That folder couldn't be stopped. Try again.");
    }
    if (r.data?.remote?.error) {
      return {
        result: 'failed',
        text: "Stopped. The PikPak copy couldn't be deleted.",
        detail: [String(r.data.remote.error), r.warning].filter(Boolean).join(' '),
        again: true
      };
    }
    return doneOutcome(item, r);
  }
  if (kind === 'start' || kind === 'startAll') {
    let r;
    try {
      r = await callFull('folders.start', { name: item.name, private: !!item.private, all: kind === 'startAll' }, opts);
    } catch (e) {
      return failedOutcome(e, "That folder couldn't be started. Try again.");
    }
    const before = asList(r.data?.preview).map(String);
    if (before.length) return previewOutcome(before);
    const launch = await launchSync(r);
    if (launch.preview.length) return previewOutcome(launch.preview);
    if (!(launch.sync && !launch.sync.started) && !launch.deferred.length && !r.warning) return { result: 'done' };
    return { result: 'done', warning: [doneText(item), outcomeLine(launch), ...launch.deferred, r.warning].filter(Boolean).join(' ') };
  }
  if (kind === 'forget') {
    try {
      const r = await callFull('folders.forget', { name: item.name, private: !!item.private }, opts);
      return doneOutcome(item, r);
    } catch (e) {
      if (e?.code === 'quitting') return { result: 'dropped' };
      if (e?.code === 'locked') {
        const status = await hooks.freshStatus?.();
        if (!status || status.Situation === 'config-error') return { result: 'failed', text: NOT_CHECKED };
        if (!sameFolder(item, asList(status.Folders))) {
          return { result: 'done', warning: messageOf(e, doneText(item)) };
        }
        return { result: 'locked' };
      }
      return { result: 'failed', text: messageOf(e, "That folder couldn't be removed from the list. Try again.") };
    }
  }
  if (kind === 'sync') {
    let answer;
    try {
      answer = await hooks.startFolderSync(item.path);
    } catch (e) {
      return failedOutcome(e, "The folder sync couldn't start. Try again.");
    }
    const lines = asList(answer?.preview).map(String);
    if (lines.length) return previewOutcome(lines);
    return { result: 'done' };
  }
  if (kind === 'add') {
    const args = item.add?.args || { path: item.path, encrypted: !!item.private };
    let r;
    try {
      r = await callFull('folders.add', args, opts);
    } catch (e) {
      return failedOutcome(e, "That folder couldn't be added. Try again.");
    }
    const before = asList(r.data?.preview).map(String);
    if (before.length) return previewOutcome(before);
    const launch = await launchSync(r);
    if (launch.preview.length) return previewOutcome(launch.preview);
    if (!(launch.sync && !launch.sync.started) && !launch.deferred.length && !r.warning) {
      return { result: 'done', reveal: item.path };
    }
    return {
      result: 'done',
      warning: [doneText(item), outcomeLine(launch), ...launch.deferred, r.warning].filter(Boolean).join(' '),
      reveal: item.path
    };
  }
  if (kind === 'deleteRemote') {
    let r;
    try {
      r = await callFull('folders.deleteRemote', { name: item.name, private: !!item.private }, opts);
    } catch (e) {
      if (e?.code === 'locked' || e?.code === 'quitting') return failedOutcome(e);
      if (e?.timedOut) return { result: 'failed', text: "Deleting the PikPak copy couldn't be confirmed.", again: true };
      return {
        result: 'failed', text: "The PikPak copy couldn't be deleted.",
        detail: messageOf(e, "The PikPak copy couldn't be deleted."), again: true
      };
    }
    if (r.data?.error) {
      return {
        result: 'failed', text: "The PikPak copy couldn't be deleted.",
        detail: String(r.data.error), again: true
      };
    }
    return doneOutcome(item, r);
  }
  return { result: 'failed', text: "That change couldn't be done. Try again." };
}

// ===== Locate... ====================================================================================

/** Locate... on a row: pick where the folder is now, then the Locate box. */
export function locateFolder(f) {
  return locked(async () => {
    say(HOME_MSG, '');
    let path;
    try {
      path = await pickFolder('Where is ' + f.Name + ' now?');
    } catch (e) {
      say(HOME_MSG, "The folder picker didn't open. Try again.", 'problem');
      return;
    }
    if (!path) return;
    await locateTo(fromRow(f), path);
  });
}

/** The Locate box for folder t ({name, private}) at path: locateReview, the box, then folders.locate. */
async function locateTo(t, path) {
  say(HOME_MSG, 'Checking the folder' + ELLIPSIS, 'busy');
  let r;
  try {
    r = await call('folders.locateReview', { name: t.name, private: t.private, path });
  } catch (e) {
    say(HOME_MSG, messageOf(e, "The folder couldn't be checked. Try again."), 'problem');
    return false;
  }
  if (r.match === 'other') {
    say(HOME_MSG, "This is '" + (r.otherName || baseName(path)) + "', not '" + t.name + "'.", 'problem');
    return false;
  }
  const body = [
    p(r.match === 'same'
      ? "This is '" + t.name + "' (was at " + r.oldPath + '). Use it from now on?'
      : "This folder has no ID, so PikPak Sync can't tell if it is '" + t.name + "'. Use it anyway?"),
    h('p', {}, h('b', { text: path }))
  ];
  let move = null;
  if (!t.private && r.newRemote) {
    const root = await mirrorRoot();
    move = h('input', { type: 'checkbox', checked: true });
    body.push(h('label', { class: 'check' }, move,
      h('span', { text: root
        ? 'Also move it in PikPak to ' + root + '/' + r.newRemote + ' (moved inside PikPak, nothing is uploaded)'
        : 'Also move it in PikPak (moved inside PikPak, nothing is uploaded)' })));
  }
  // Encrypted folders that moved with it are switched in the same step: the parent never goes without them,
  // or a sync of the parent could upload them readable.
  const also = asList(r.nested).filter(n => n.kind === 'encrypted' && n.configured && n.configured.private && n.configured.exists === false);
  for (const n of also) {
    body.push(h('label', { class: 'check' }, h('input', { type: 'checkbox', checked: true, disabled: true }),
      h('span', { text: n.configured.name + ' moved with it: update it too' })));
  }
  body.push(p('The first sync merges both sides and deletes nothing.'));
  say(HOME_MSG, '');
  const ok = await hooks.confirmBox({ title: 'Locate ' + t.name + '?', body, ok: 'Use this folder' });
  if (!ok) return false;
  const movePikpak = !!(move && move.checked);
  say(HOME_MSG, (movePikpak ? 'Moving ' + t.name + ' in PikPak' : 'Switching ' + t.name + ' to ' + path) + ELLIPSIS, 'busy');
  try {
    const res = await callFull('folders.locate', {
      name: t.name, private: t.private, path, movePikpak, force: r.match === 'none',
      alsoLocate: also.map(n => ({ name: n.configured.name, path: n.path }))
    });
    await syncAfter(res, t.name + ' now uses ' + path + '.', ' The first sync merges both sides and deletes nothing.');
    hooks.reveal?.(path);
    return true;
  } catch (e) {
    say(HOME_MSG, messageOf(e, "The folder couldn't be switched. Nothing was changed."), 'problem');
    return false;
  }
}

// ===== Use this folder anyway / Give a new ID ========================================================

/** Use this folder anyway: the folder at the configured path takes the ID; a merge (Repair) starts. */
export function adoptFolder(f) {
  return locked(async () => {
    const ok = await hooks.confirmBox({
      title: 'Use this folder anyway?',
      body: [p('Use the folder at ' + f.Local + " as '" + f.Name + "'? Its files and the PikPak copy are merged; nothing is deleted.")],
      ok: 'Use this folder'
    });
    if (!ok) return;
    say(HOME_MSG, 'Starting the merge of ' + f.Name + ELLIPSIS, 'busy');
    try {
      const r = await call('folders.adopt', { name: f.Name, private: !!f.Private });
      sayResult(r, f.Name + ' uses the folder at ' + f.Local + '. The merge runs in the background; you can keep using your PC.');
      hooks.refreshSoon();
    } catch (e) {
      say(HOME_MSG, messageOf(e, "The folder couldn't be used. Try again."), 'problem');
    }
  });
}

/** Give a new ID (menu): the folder starts a new copy in PikPak; the old copy stays where it is. */
export function giveNewId(f) {
  return locked(async () => {
    say(HOME_MSG, 'Checking the folder' + ELLIPSIS, 'busy');
    const m = await measure(f.Local);
    say(HOME_MSG, '');
    const ok = await hooks.confirmBox({
      title: 'Give ' + f.Name + ' a new ID?',
      body: [p(f.Name + ' gets a new ID and is uploaded as a new folder (' + sizeWords(m) + '). The current copy in PikPak stays where it is.')],
      ok: 'Give a new ID'
    });
    if (!ok) return;
    say(HOME_MSG, 'Giving ' + f.Name + ' a new ID' + ELLIPSIS, 'busy');
    try {
      const r = await call('folders.newId', { name: f.Name, private: !!f.Private });
      sayResult(r, f.Name + ' has a new ID. It is uploaded as a new folder from the next sync on.');
      await hooks.refresh();
    } catch (e) {
      say(HOME_MSG, messageOf(e, "The folder couldn't get a new ID. Try again."), 'problem');
    }
  });
}

// ===== the same-ID box ==============================================================================

/** Choose... on a folder-duplicate-id row: the other configured folder with the same ID is on Home too. */
export function chooseSameId(f) {
  return locked(async () => {
    say(HOME_MSG, '');
    const id = String(f.Id || '').toLowerCase();
    const other = hooks.rows().find(x => x !== f && id && String(x.Id || '').toLowerCase() === id
      && !(x.Name === f.Name && !!x.Private === !!f.Private));
    if (!other) {
      say(HOME_MSG, "The other folder with the same ID isn't listed any more. Check again after the next sync.", 'problem');
      return;
    }
    await sameIdBox({ a: fromRow(f), b: fromRow(other), fromIssue: true });
  });
}

/**
 * Two folders on this PC carry the same ID. a: the configured folder ({name, private, path}); b: the other one,
 * configured too when fromIssue, else only a path picked in Add a folder. encrypted: the kind a new copy gets.
 */
async function sameIdBox({ a, b, fromIssue, encrypted = a.private, notes = [], explicit = false }) {
  say(HOME_MSG, 'Checking both folders' + ELLIPSIS, 'busy');
  const ma = await measure(a.path);
  const mb = await measure(b.path);
  say(HOME_MSG, '');
  const line = (path, m) => h('li', {}, h('b', { text: path }), h('br'),
    h('span', { class: 'small', text: sizeWords(m) + (m.changed ? ', last changed ' + fmtDay(m.changed) : '') }));
  // From the issue, "Keep A only" stops B and "Switch to B" stops A (they stay on Home, marked Stopped).
  const choice = await hooks.chooseBox({
    title: 'Two folders have the same ID',
    body: [
      p(fromIssue
        ? "These folders both say they are '" + a.name + "', so neither is synced until you choose."
        : "The folder you chose has the same ID as '" + a.name + "', which is synced from here:"),
      h('ul', {}, line(a.path, ma), line(b.path, mb)),
      fromIssue ? p('Switch to ' + b.path + ' stops syncing the other one; nothing is deleted.') : null,
      ...notes
    ],
    choices: [
      { key: 'keep', text: 'Keep ' + a.path + ' only' },
      { key: 'switch', text: 'Switch to ' + b.path },
      { key: 'both', text: 'Keep both' }
    ]
  });
  if (choice === 'keep') {
    if (!fromIssue) { say(HOME_MSG, 'Nothing was added.', 'done'); return; }
    await stopEntry(b);
  } else if (choice === 'switch') {
    if (fromIssue) await stopEntry(a);
    else await locateTo(a, b.path);
  } else if (choice === 'both') {
    await keepBoth({ a, b, fromIssue, encrypted, sizes: { a: ma, b: mb }, canSwap: fromIssue || a.exists !== false, explicit });
  }
}

/** Stops one configured folder of a same-ID pair (folders.stop). Nothing is deleted. */
async function stopEntry(e) {
  say(HOME_MSG, 'Stopping ' + e.name + ELLIPSIS, 'busy');
  try {
    const r = await callFull('folders.stop', { name: e.name, private: !!e.private });
    doneWithWarning(r, e.path + ' is stopped. Nothing was deleted.');
    await hooks.refresh();
  } catch (err) {
    say(HOME_MSG, messageOf(err, "That folder couldn't be stopped. Try again."), 'problem');
  }
}

/**
 * Keep both: one keeps the ID and its PikPak place (default: a, the configured one), the other gets a new ID
 * and is uploaded as a new folder. canSwap: false when a's folder is gone (moved), so only b can get the new ID.
 */
async function keepBoth({ a, b, fromIssue, encrypted, sizes, canSwap, explicit = false }) {
  const sentence = h('p');
  const setSentence = keeper => {
    const other = keeper === 'a' ? b : a;
    const m = keeper === 'a' ? sizes.b : sizes.a;
    sentence.textContent = other.path + ' gets a new ID and is uploaded as a new folder (' + sizeWords(m) + ').';
  };
  const body = [];
  const radios = [];
  if (canSwap) {
    body.push(p('Which one keeps the ID and its place in PikPak?'));
    for (const [key, f] of [['a', a], ['b', b]]) {
      const r = h('input', { type: 'radio', name: 'keepsId', value: key, checked: key === 'a' });
      r.addEventListener('change', () => { if (r.checked) setSentence(key); });
      radios.push(r);
      body.push(h('label', { class: 'check' }, r, h('span', { text: f.path })));
    }
  }
  setSentence('a');
  body.push(sentence);
  const ok = await hooks.confirmBox({ title: 'Keep both folders?', body, ok: 'Keep both' });
  if (!ok) return;
  const keeper = (radios.find(r => r.checked) || { value: 'a' }).value;
  const fresh = keeper === 'a' ? b : a;
  say(HOME_MSG, 'Giving ' + fresh.path + ' a new ID' + ELLIPSIS, 'busy');
  try {
    if (fromIssue) {
      // Both are configured: the other entry gets the new ID (and a place of its own).
      const r = await call('folders.newId', { name: fresh.name, private: fresh.private });
      sayResult(r, fresh.path + ' has a new ID. It is uploaded as a new folder from the next sync on.');
    } else if (keeper === 'a') {
      const r = await addCall({ path: b.path, encrypted, newId: true }, explicit);
      await syncAfter(r, b.path + ' is added with a new ID.');
      hooks.reveal?.(b.path);
      return;
    } else {
      // b takes over a's ID and place (a Locate that keeps the PikPak place), then a is added as a new folder.
      const r = await call('folders.locate', {
        name: a.name, private: a.private, path: b.path, movePikpak: false, force: false, alsoLocate: [], deferSync: true
      });
      if (sayResult(r, '')) {
        say(HOME_MSG, 'Preview: ' + asList(r.preview).map(String).join(' ') + ' Would then add ' + a.path + ' with a new ID. Nothing was changed.', 'done');
      } else {
        // The locate is done; a failed add must say plainly that a's old folder is not synced now.
        try {
          const r2 = await addCall({ path: a.path, encrypted, newId: true }, explicit);
          await syncAfter(r2, a.name + ' now uses ' + b.path + ', and ' + a.path + ' is added with a new ID.');
          hooks.reveal?.(a.path);
          return;
        } catch (e2) {
          let why = messageOf(e2, 'it could not be added.');
          if (!/[.!?]$/.test(why)) why += '.';
          say(HOME_MSG, "'" + a.name + "' now uses " + b.path + ' and keeps its place in PikPak. ' + a.path
            + " was not added, so it isn't synced: " + why + ' You can add it again with Add folder.', 'problem');
        }
      }
    }
    await hooks.refresh();
  } catch (e) {
    say(HOME_MSG, messageOf(e, "That couldn't be done. Try again."), 'problem');
    await hooks.refresh();
  }
}

// ===== Add a folder =================================================================================

const CHECKING = 'Checking the folder' + ELLIPSIS;

/** Clears the Add check line only when it still shows its own text (another change's message stays). */
function clearChecking() {
  const el = document.getElementById(HOME_MSG);
  if (el && el.textContent === CHECKING) say(HOME_MSG, '');
}

/** Add a folder: pick it, ask folders.identify who it is, then the box for its case. */
export async function addFolder() {
  say(HOME_MSG, '');
  let path;
  try {
    path = await pickFolder('Choose a folder to sync');
  } catch (e) {
    say(HOME_MSG, "The folder picker didn't open. Try again.", 'problem');
    return;
  }
  if (!path) return;
  const already = hooks.alreadyAdding?.(path);
  if (already) { say(HOME_MSG, String(already), 'problem'); return; }
  say(HOME_MSG, CHECKING, 'busy');
  let id;
  try {
    id = await identify(path, false);
  } catch (e) {
    say(HOME_MSG, messageOf(e, "The folder couldn't be checked. Try again."), 'problem');
    return;
  }
  // Nothing is uploaded before the choice. The size is a best guess within a few seconds.
  const size = await measure(path);
  clearChecking();
  await addByCase(id, size, { explicit: false, identifyEncrypted: false });
}

/**
 * Add an explicitly selected encrypted folder (path already picked). Use the same folder recognition as a
 * standard add, with encryption forced on and any concerns from private.review shown before adding.
 */
export async function addEncryptedFolder(path) {
  say(HOME_MSG, CHECKING, 'busy');
  let id, review;
  try {
    [id, review] = await Promise.all([identify(path, true), call('private.review', { path })]);
  } catch (e) {
    say(HOME_MSG, messageOf(e, "The folder couldn't be checked. Try again."), 'problem');
    return;
  }
  const plain = (review && review.plainCopy) || {};
  id.extraNotes = [
    plain.found ? h('p', { class: 'msg problem', text: 'A plain copy is already on PikPak. Making this folder encrypted does not remove it; delete that copy in PikPak if you don' + String.fromCharCode(0x2019) + 't want it there.' }) : null,
    !plain.found && plain.verified === false ? h('p', { class: 'msg problem', text: plain.message || "We couldn't check whether a plain copy is already on PikPak." }) : null,
    review && review.alsoPair ? p('It will stop being synced normally (' + review.alsoPair + ').') : null
  ];
  const size = await measure(path);
  clearChecking();
  await addByCase(id, size, { explicit: true, identifyEncrypted: true });
}

async function identify(path, encrypted, epoch) {
  const r = await callFull('folders.identify', { path, encrypted }, { epoch });
  return { ...(r.data || {}), warning: r.warning };
}

const OUTSIDE_TAIL = 'Add it again when nothing is waiting and no sync is running.';

/** folders.add arguments, marked reviewed during an explicit encrypted add. */
const reviewedAdd = (args, opts) => (opts.explicit ? { ...args, reviewed: true } : args);

function enqueueAdd(args, answer, kindChosen, opts) {
  hooks.enqueue?.({
    kind: 'add',
    name: args.path,
    private: !!args.encrypted,
    path: args.path,
    setUp: false,
    add: {
      args,
      explicit: opts.explicit === true,
      identifyEncrypted: opts.identifyEncrypted === true,
      basis: addBasis(answer, kindChosen)
    }
  });
}

async function addByCase(id, size, opts) {
  const c = id.configured;
  if (id.case === 'copy' && c && samePath(c.path, id.path) && c.stopped) {
    say(HOME_MSG, id.path + ' is set up already and stopped. Use Start sync on its row.', 'problem');
    return;
  }
  if (id.case === 'copy' && c && samePath(c.path, id.path)) {
    say(HOME_MSG, id.path + " is already synced (as '" + c.name + "').", 'problem');
    return;
  }
  // An explicit encrypted add never re-points or swaps a folder that a synced folder's ID file claims (that would
  // upload it readable): it becomes a new encrypted folder with its own ID.
  if (opts.explicit && (id.kind !== 'encrypted' || ((id.case === 'copy' || id.case === 'moved') && c && !c.private))) {
    return addNewEncrypted(id, size, opts);
  }
  // A stopped copy (at another path) is not offered Switch or Merge: Locate refuses a stopped folder.
  if (id.case === 'copy' && c && c.stopped) {
    say(HOME_MSG, "'" + c.name + "' is set up already and stopped. Use Start sync on its row.", 'problem');
    return;
  }
  if (id.case === 'moved') return addMoved(id, size, opts);
  if (id.case === 'copy') return addSameId(id, c, opts);
  if (id.case === 'reconnect') return addReconnect(id, opts);
  return addNew(id, size, opts);
}

async function addSameId(id, c, opts) {
  if (hooks.outsideWhy?.()) {
    say(HOME_MSG, id.path + " has the same ID as '" + c.name + "'. " + OUTSIDE_TAIL, 'problem');
    return;
  }
  await locked(() => sameIdBox({
    a: fromConfigured(c), b: { path: id.path }, fromIssue: false,
    encrypted: opts.explicit || id.kind === 'encrypted',
    notes: addNotes(id, opts.explicit), explicit: opts.explicit
  }));
}

async function addNew(id, size, opts) {
  // An explicit encrypted add always goes encrypted; a folder whose ID file says it was synced normally then gets
  // a new ID (its old copy in PikPak stays where it is).
  if (opts.explicit) return addNewEncrypted(id, size, opts);
  // The kind in the folder's ID file wins over the tick: then the tick shows it and can't be changed.
  const box = h('input', { type: 'checkbox', id: 'addEncrypted', checked: id.kind === 'encrypted', disabled: !!id.marker });
  // What lies inside depends on the kind: it is listed again when the tick changes.
  const inside = h('div', { id: 'addInside' });
  const fillInside = () => inside.replaceChildren(...insideNotes(id, box.checked ? 'encrypted' : 'synced'));
  fillInside();
  box.addEventListener('change', fillInside);
  const ok = await hooks.confirmBox({
    title: 'Add this folder?',
    body: [
      h('p', {}, h('b', { text: id.path })),
      p('Size: ' + (size.text || 'not known') + '.'),
      id.kindNote ? p(String(id.kindNote)) : null,
      id.warning ? h('p', { class: 'small', text: String(id.warning) }) : null,
      inside,
      ...asList(id.extraNotes),
      h('label', { class: 'check' }, box,
        h('span', {}, h('b', { text: 'Encrypt this folder' }), h('br'),
          h('span', { class: 'small', text: "PikPak can't read it. Another app needs your recovery key to open the files." })))
    ],
    ok: 'Add folder'
  });
  if (!ok) return;
  const encrypted = !!box.checked;
  let answer = id;
  let identifyEncrypted = opts.identifyEncrypted;
  if (encrypted && id.kind !== 'encrypted') {
    // PikPak was checked for an earlier synced copy; an encrypted folder lives elsewhere there: look again.
    say(HOME_MSG, CHECKING, 'busy');
    let again;
    try {
      again = await identify(id.path, true);
    } catch (e) {
      say(HOME_MSG, messageOf(e, "The folder couldn't be checked. Try again."), 'problem');
      return;
    }
    clearChecking();
    if (again.case !== 'new') return addByCase(again, size, { explicit: false, identifyEncrypted: true });
    answer = again;
    identifyEncrypted = true;
  }
  enqueueAdd({ path: id.path, encrypted }, answer, encrypted ? 'encrypted' : 'synced',
    { explicit: false, identifyEncrypted });
}

/** Explicit encrypted add. A synced ID file means a new ID and needs confirmation. */
async function addNewEncrypted(id, size, opts) {
  const c = id.configured;
  const claimed = (id.case === 'copy' || id.case === 'moved') && c && !c.private;
  const wasSynced = claimed || (!!id.marker && id.kind !== 'encrypted');
  const inside = insideNotes(id, 'encrypted');
  const extra = asList(id.extraNotes).filter(Boolean);
  const base = reviewedAdd({ path: id.path, encrypted: true }, opts);
  if (!wasSynced && !id.warning && !inside.length && !extra.length) {
    enqueueAdd(base, id, 'encrypted', opts);
    return;
  }
  const ok = await hooks.confirmBox({
    title: 'Make this folder encrypted?',
    body: [
      h('p', {}, h('b', { text: id.path })),
      p('Size: ' + (size.text || 'not known') + '.'),
      p("It will be locked with your recovery key before it's uploaded."),
      claimed
        ? p("This folder has the ID of the synced folder '" + c.name + "'. It will be added as a new encrypted folder with its own ID.")
        : wasSynced ? p('This folder was synced normally before. Encrypted, it gets a new ID; its old copy in PikPak stays where it is.') : null,
      id.warning ? h('p', { class: 'small', text: String(id.warning) }) : null,
      ...inside,
      ...extra
    ],
    ok: 'Make encrypted'
  });
  if (!ok) return;
  enqueueAdd(wasSynced ? { ...base, newId: true } : base, id, 'encrypted', opts);
}

async function addMoved(id, size, opts) {
  const c = id.configured;
  if (hooks.outsideWhy?.()) {
    say(HOME_MSG, id.path + " looks like '" + c.name + "', which has moved. " + OUTSIDE_TAIL, 'problem');
    return;
  }
  await locked(async () => {
    const choice = await hooks.chooseBox({
      title: 'Same folder, moved?',
      body: [
        p("This looks like '" + c.name + "', which was at " + c.path + '. Same folder, moved?'),
        h('p', {}, h('b', { text: id.path })),
        ...addNotes(id, opts.explicit)
      ],
      choices: [
        { key: 'separate', text: 'Add as a separate folder' },
        { key: 'use', text: 'Use this one' }
      ]
    });
    if (choice === 'use') {
      await locateTo(fromConfigured(c), id.path);
    } else if (choice === 'separate') {
      const a = fromConfigured(c);
      await keepBoth({
        a, b: { path: id.path }, fromIssue: false, encrypted: opts.explicit || id.kind === 'encrypted',
        sizes: { a: { text: null, changed: null }, b: size }, canSwap: a.exists, explicit: opts.explicit
      });
    }
  });
}

async function addReconnect(id, opts) {
  const pk = id.pikpak || {};
  const encrypted = id.kind === 'encrypted';
  const choice = await hooks.chooseBox({
    title: pk.matches ? 'Reconnect this folder?' : 'PikPak already has this folder name',
    body: [
      p(pk.matches
        ? "This folder was synced before, as '" + pk.name + "'. Reconnect to it?"
        : "PikPak already has a folder called '" + pk.name + "' that belongs to another folder. Reconnect to it, or start a new one?"),
      h('p', {}, h('b', { text: id.path })),
      ...addNotes(id, opts.explicit)
    ],
    choices: [
      { key: 'new', text: 'Start a new copy' },
      { key: 'reconnect', text: 'Reconnect' }
    ]
  });
  const kind = encrypted ? 'encrypted' : 'synced';
  if (choice === 'reconnect') {
    const args = { path: id.path, encrypted };
    if (encrypted) args.name = pk.name; else args.remote = pk.name;
    // The ID of the ID file in PikPak (also when it isn't this folder's): the folder takes it, so its first sync
    // isn't stopped by the PikPak ID check. This box is the owner's confirmation.
    if (pk.id) args.id = pk.id;
    else if (pk.matches && id.marker && id.marker.id) args.id = id.marker.id;
    enqueueAdd(reviewedAdd(args, opts), id, kind, opts);
  } else if (choice === 'new') {
    enqueueAdd(reviewedAdd({ path: id.path, encrypted, newId: true }, opts), id, kind, opts);
  }
}
