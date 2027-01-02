// Home's folder view, the pure part: which status rows are top level, which set-up folder owns a path, the path to an
// open level and the folders in it, and what each row says (kind, state, details, issue, problems inside). Also the
// words folders.js puts on the Stop box, and the answers kept per level. No DOM, so Node can test it
// (tests/js/tree.test.mjs, tests/js/tree-view.test.mjs). Nothing here asks the PC or PikPak anything.

import { LIST_BUSY } from './action-queue.js';

const HOP = ' ' + String.fromCharCode(0x203A) + ' ';  // between the names of a path

/** A path with backslashes and no trailing backslash, in its own spelling. */
const cleanPath = p => String(p || '').replace(/\//g, '\\').replace(/\\+$/, '');

/** A path as a comparison key: lower case, backslashes, no trailing backslash. */
export function normPath(p) {
  return cleanPath(p).toLowerCase();
}

/** True when path lies strictly inside parent. */
export function isUnder(path, parent) {
  const a = normPath(path);
  const b = normPath(parent);
  return b !== '' && a.length > b.length && a.startsWith(b + '\\');
}

const list = rows => (Array.isArray(rows) ? rows : []);

/** The rows nothing encloses (a row without TopLevel counts as top level), in order. */
export function topRows(rows) {
  return list(rows).filter(r => r && r.TopLevel !== false);
}

/** The status row whose folder is exactly path, or null. */
export function rowAt(path, rows) {
  const k = normPath(path);
  if (k === '') return null;
  return list(rows).find(r => r && normPath(r.Local) === k) || null;
}

/** The row at path, or the deepest row path lies under, or null. */
export function ownerRow(path, rows) {
  let best = null;
  let bestLen = -1;
  for (const r of list(rows)) {
    if (!r || !r.Local) continue;
    const k = normPath(r.Local);
    if ((k === normPath(path) || isUnder(path, r.Local)) && k.length > bestLen) {
      best = r;
      bestLen = k.length;
    }
  }
  return best;
}

/** Configured folders with a problem the user can locate or inspect. */
export function attentionRows(rows) {
  return list(rows).filter(r =>
    r && r.Local && (r.PillTone === 'bad' || r.PillTone === 'warn') && !r.Stopped && !r.Paused
  );
}

export function folderKey(row) {
  // A copied marker can give multiple rows the same ID. Their tree locations still distinguish them.
  return [row.Id || '', row.Private ? 'encrypted' : 'plain', normPath(row.Local)].join('|');
}

/** The key of the row that shows path: its status row's, or one made from the path when it is not set up. */
export function rowKey(path, rows) {
  const r = rowAt(path, rows);
  return r ? folderKey(r) : 'child|' + normPath(path);
}

/**
 * The levels from Home down to path: [{ path, name }], Home first with path null. Only Home when path is null or no
 * top-level folder holds it. A set-up folder on the way goes by its own name.
 */
export function trail(path, rows) {
  const out = [{ path: null, name: 'Home' }];
  const k = normPath(path);
  const root = k === '' ? null : topRows(rows).find(r => normPath(r.Local) === k || isUnder(path, r.Local));
  if (!root) return out;
  out.push({ path: root.Local, name: root.Name });
  let at = cleanPath(root.Local);
  for (const part of cleanPath(path).slice(at.length + 1).split('\\').filter(Boolean)) {
    at += '\\' + part;
    const row = rowAt(at, rows);
    out.push({ path: at, name: row ? row.Name : part });
  }
  return out;
}

/** The level that shows path's own row: null for Home. */
export function parentLevel(path, rows) {
  const t = trail(path, rows);
  return t.length > 1 ? t[t.length - 2].path : null;
}

/** path while a folder on the list still holds it, else null (Home). */
export function nearestLevel(path, rows) {
  return trail(path, rows).length > 1 ? path : null;
}

/**
 * The folders of a level, as folders.tree children. path null: the top-level folders. Otherwise the listed ones
 * (data: the folders.tree answer, or null), then the way to every set-up folder under path that was not listed, so it
 * stays reachable while the level loads, fails or is incomplete ({ stub: true }).
 */
export function levelChildren(path, data, rows) {
  if (path === null) return topRows(rows).map(r => ({ path: r.Local, name: r.Name, hasChildren: !r.Missing, row: r }));
  const out = list(data && data.children).filter(Boolean);
  const have = new Set(out.map(c => normPath(c.path)));
  const from = cleanPath(path).length + 1;
  for (const r of list(rows)) {
    if (!r || !isUnder(r.Local, path)) continue;
    const full = cleanPath(r.Local);
    const name = full.slice(from).split('\\')[0];
    const childPath = full.slice(0, from + name.length);
    if (have.has(normPath(childPath))) continue;
    have.add(normPath(childPath));
    const at = rowAt(childPath, rows);
    out.push({ path: childPath, name, hasChildren: at ? !at.Missing : false, stub: true });
  }
  return out;
}

const kindOf = r => (r && r.Private ? 'encrypted' : 'plain');

/** The kind of the folder at path: its own, or that of the set-up folder it lies in. */
export function kindAt(path, rows) {
  return kindOf(ownerRow(path, rows));
}

const stateOf = r => (r && r.Stopped ? 'stopped' : r && r.Paused ? 'paused' : 'syncing');

/**
 * What one listed child is. A set-up child is its status row; any other takes kind and state from the set-up folder it
 * lies under. stopOk: Stop sync is offered; stopWhy: the line saying why it is not (null when it is, or when the child
 * is set up already).
 */
export function childView(child, rows) {
  const path = child && child.path;
  const row = (child && child.row) || rowAt(path, rows);
  if (row) return { row, owner: null, kind: kindOf(row), state: stateOf(row), mismatch: false, stopOk: false, stopWhy: null };
  const owner = ownerRow(path, rows);
  if (!owner) return { row: null, owner: null, kind: 'plain', state: 'syncing', mismatch: false, stopOk: false, stopWhy: null };
  const kind = kindOf(owner);
  const state = stateOf(owner);
  const recorded = child.recordedKind;
  const mismatch = !!recorded && (recorded === 'private' ? 'encrypted' : 'plain') !== kind;
  let stopWhy = null;
  if (child.missing) stopWhy = 'Not found on this PC.';
  else if (child.unreadable) stopWhy = "This folder couldn't be read.";
  else if (child.link) stopWhy = 'A link: PikPak Sync does not follow it.';
  else if (mismatch) {
    stopWhy = 'Its ID file says it was set up as ' + (recorded === 'private' ? 'an encrypted' : 'a synced') +
      ' folder. Use Add a folder on it to keep that kind.';
  } else if (state === 'stopped') stopWhy = 'It is stopped with ' + owner.Name + '.';
  else if (state === 'paused') stopWhy = 'Resume ' + owner.Name + ' first.';
  return { row: null, owner, kind, state, mismatch, stopOk: state === 'syncing' && stopWhy === null, stopWhy };
}

/** The footer lines of a loaded level (a folders.tree answer), in order. */
export function levelLines(level) {
  const lv = level || {};
  const lines = [];
  const kids = Array.isArray(lv.children) ? lv.children : [];
  if (lv.unreadable) lines.push("This folder couldn't be read, so its folders aren't shown.");
  if (lv.missing) lines.push('This folder is not on this PC.');
  if (kids.length === 0 && !lv.unreadable && !lv.missing) lines.push('No folders inside.');
  const more = Number(lv.more) || 0;
  if (more > 0) lines.push(more === 1 ? '1 more folder is not shown.' : more + ' more folders are not shown.');
  if (lv.complete === false) lines.push('Not every folder inside could be listed in time.');
  return lines;
}

/**
 * True when a row can be opened: the folder has folders inside (hasChildren), or a status row lies under it.
 * The second keeps a set-up folder under a gone or unreadable folder reachable, so it can still be started.
 */
export function canOpen(path, hasChildren, rows) {
  return !!hasChildren || list(rows).some(r => r && isUnder(r.Local, path) && normPath(r.Local) !== normPath(path));
}

// ===== what a row says ===============================================================================

/** The kind tag. */
export function kindText(kind) {
  return kind === 'encrypted' ? 'Encrypted' : 'Plain';
}

/** The pill of a row with problem folders inside it, or null when there are none. */
export function problemText(n) {
  const k = Number(n) || 0;
  if (k <= 0) return null;
  return k === 1 ? '1 problem inside' : k + ' problems inside';
}

/** The set-up folders under path that need attention, for the problems popup: key, name, where it is, what is wrong. */
export function problemsUnder(path, rows) {
  return attentionRows(rows).filter(r => isUnder(r.Local, path)).map(r => ({
    key: folderKey(r), row: r, name: r.Name,
    where: 'in ' + trail(r.Local, rows).slice(1, -1).map(t => t.name).join(HOP),
    why: r.Issue || r.Pill
  }));
}

/** A row's state: { text, pill }. pill null: a normal state, plain muted text; else the pill's tone. */
export function rowState(child, view) {
  const r = view.row;
  if (r) {
    const loud = ['wait', 'warn', 'bad'].includes(r.PillTone);
    const busy = r.PillTone === 'wait' && (r.RunState === 'current' || r.RunState === 'queued' || !!r.CoverageActive);
    if (r.Stopped || r.Paused) return { text: r.Pill, pill: 'wait' };
    return { text: r.Pill, pill: loud && !busy ? r.PillTone : null };
  }
  if (child.missing) return { text: 'Not found', pill: 'warn' };
  if (child.unreadable) return { text: "Can't be read", pill: 'warn' };
  if (child.link) return { text: 'Link', pill: 'warn' };
  if (view.mismatch) return { text: 'Different kind', pill: 'warn' };
  if (view.state === 'stopped') return { text: 'Stopped', pill: 'wait' };
  if (view.state === 'paused') return { text: 'Paused', pill: 'wait' };
  if (child.synced === false) return { text: 'Not synced yet', pill: 'wait' };
  const o = view.owner;
  if (!o) return { text: 'Folder', pill: null };
  const active = o.RunState === 'current' || o.CoverageActive;
  return { text: (active ? 'Syncing with ' : 'Included in ') + (o.CoverageName || o.Name), pill: null };
}

/** The lines behind a row's state (shown on hover or focus): progress, the old copy, the last sync. */
function rowDetails(view) {
  const r = view.row;
  const o = r || view.owner;
  const who = r ? r.CoverageName : o && (o.CoverageName || o.Name);
  return [
    r && r.ProgressDetail,
    r && r.OldCopyPending ? 'Its old copy in PikPak is deleted once the new copy is complete and checked.' : null,
    o && o.LastSynced ? (who ? who + ' last synced ' : 'Last synced ') + o.LastSynced : null
  ].filter(Boolean);
}

/** The second line's text: { text, warn }, or null when nothing is wrong. */
function rowIssue(child, view) {
  const r = view.row;
  if (!r) {
    return child.missing || child.unreadable || child.link || view.mismatch ? { text: view.stopWhy, warn: true } : null;
  }
  if (r.StoppedBy !== null && r.StoppedBy !== undefined) {
    return { text: 'Inside ' + r.StoppedBy + ', which is stopped.', warn: true };
  }
  return r.Issue ? { text: r.Issue, warn: r.PillTone !== 'bad' } : null;
}

/**
 * Everything a row shows. child: a levelChildren entry; parent: the level's path (null for Home).
 * { key, name, path, view, stub, openable, kind, pcPath, dim, state, details, issue, problems }
 * kind: the tag's kind, or null for no tag (a subfolder of the same kind as its parent). pcPath: top-level rows only.
 * state is null on a stub (a folder known only from a set-up folder below it).
 */
export function rowView(child, parent, rows) {
  const view = childView(child, rows);
  const stub = !!child.stub && !view.row;
  return {
    key: view.row ? folderKey(view.row) : rowKey(child.path, rows),
    name: view.row ? view.row.Name : child.name,
    path: child.path, view, stub,
    openable: canOpen(child.path, child.hasChildren, rows),
    kind: parent === null || view.kind !== kindAt(parent, rows) ? view.kind : null,
    pcPath: parent === null ? child.path : null,
    dim: view.state !== 'syncing',
    state: stub ? null : rowState(child, view),
    details: stub ? [] : rowDetails(view),
    issue: stub ? null : rowIssue(child, view),
    problems: problemsUnder(child.path, rows)
  };
}

/** True when the level gets the filter box: more than 4 folders, or something is typed in it. */
export function filterShown(count, query) {
  return count > 4 || String(query || '').trim() !== '';
}

/** The items (with a name) whose name holds the typed text, whatever its case; all of them when nothing is typed. */
export function filterRows(items, query) {
  const q = String(query || '').trim().toLowerCase();
  return items.filter(i => String(i.name).toLowerCase().includes(q));
}

/**
 * A path dropdown's folders: those of level path. next: the path of the branch that is open below it, marked here (and
 * added when the level does not list it). [{ path, name, key, openable, here }]
 */
export function jumpItems(path, data, next, rows) {
  const items = levelChildren(path, data, rows).map(c => {
    const row = c.row || rowAt(c.path, rows);
    return {
      path: c.path, name: row ? row.Name : c.name, key: rowKey(c.path, rows),
      openable: canOpen(c.path, c.hasChildren, rows), here: normPath(c.path) === normPath(next)
    };
  });
  if (next && !items.some(i => i.here)) {
    items.push({ ...trail(next, rows).pop(), key: rowKey(next, rows), openable: true, here: true });
  }
  return items;
}

/**
 * How many set-up folders under path folders.stopInside actually changes: those without their OWN Stopped (status
 * rows carry OwnStopped; Stopped alone also counts a folder stopped only because of one around it). A row without
 * OwnStopped falls back to Stopped.
 */
export function stopInsideCount(path, rows) {
  return list(rows).filter(r => r && isUnder(r.Local, path) && !(typeof r.OwnStopped === 'boolean' ? r.OwnStopped : r.Stopped)).length;
}

/** The Stop sync box for a subfolder that is not set up: title, paragraphs, and the done line. n: set-up folders inside it that stop too. */
export function stopInsideText(child, view, n) {
  const body = [
    'Nothing is deleted: the folder stays on this PC, and its copy stays in PikPak.',
    'It is added to your folders as ' + (view.kind === 'encrypted' ? 'an encrypted' : 'a synced') + ' folder, stopped, so ' +
      (view.owner ? view.owner.Name : 'the folder it is in') + ' leaves it alone. Use Start sync on its row to sync it again.'
  ];
  if (n > 0) body.push('The ' + n + (n === 1 ? ' set-up folder inside it stops too.' : ' set-up folders inside it stop too.'));
  return { title: 'Stop syncing ' + child.name + '?', body, done: child.name + ' is stopped. Nothing was deleted.' };
}

// ===== changing a folder's kind =====================================================================

const RUNNING_WHY = 'A sync is running. Try again when it has finished.';

/**
 * The change-of-kind item on a not-set-up subfolder's menu: Make encrypted (in a plain folder) or Remove encryption
 * (in an encrypted one). Off when Stop sync is (view.stopWhy says why), while the list is busy (LIST_BUSY), or while
 * a sync runs.
 */
export function subKindChange(view, running, listBusy = false) {
  const v = view || {};
  const toEnc = v.kind !== 'encrypted';
  return {
    text: toEnc ? 'Make encrypted' : 'Remove encryption', to: toEnc ? 'encrypted' : 'plain',
    off: !v.stopOk || !!listBusy || !!running,
    why: !v.stopOk && v.stopWhy ? v.stopWhy : listBusy ? LIST_BUSY : running ? RUNNING_WHY : null
  };
}

/**
 * What Add an encrypted folder does with the chosen path: 'change' (the Make encrypted box) for a synced folder itself
 * or a folder inside a plain one that is neither stopped nor paused, so its plain copy is deleted after the new one is
 * checked; 'add' for anything else.
 */
export function encryptRoute(path, rows) {
  const owner = ownerRow(path, rows);
  if (!owner || owner.Private) return 'add';
  if (normPath(owner.Local) === normPath(path)) return 'change';
  return owner.Stopped || owner.Paused ? 'add' : 'change';
}

// ===== the open level and the kept answers ==========================================================

/** Home's folder view: at (the open level's path, null for Home) and levels (normPath -> { path, loading, error, data, req }). */
export function newTree() {
  return { at: null, levels: new Map(), seq: 0 };
}

/** Marks path's level loading, keeping the last answer meanwhile. Returns the request's number. */
export function requestLevel(tree, path) {
  const k = normPath(path);
  const old = tree.levels.get(k);
  const req = ++tree.seq;
  tree.levels.set(k, { path, loading: true, error: null, data: old ? old.data : null, req });
  return req;
}

/**
 * Settles request req of path with { data } or { error }. Returns false (and changes nothing) when the level was
 * dropped meanwhile or a newer request for it is under way.
 */
export function settleLevel(tree, path, req, result) {
  const k = normPath(path);
  const lv = tree.levels.get(k);
  if (!lv || lv.req !== req) return false;
  const r = result || {};
  const failed = r.error !== undefined && r.error !== null;
  tree.levels.set(k, { path: lv.path, loading: false, error: failed ? String(r.error) : null, data: failed ? null : (r.data || null), req });
  return true;
}

/** Forgets every kept answer but keep's (a path, or null for none): a change can have made them wrong. */
export function dropLevels(tree, keep) {
  const k = normPath(keep);
  for (const key of [...tree.levels.keys()]) if (key !== k) tree.levels.delete(key);
}
