// The Home tree view's pure model: which status rows are top level, which set-up folder owns a path, and what a listed
// child (a folders.tree entry) shows: its kind, its state, whether Stop sync is offered and why not; the words app.js and
// folders.js put on the rows and the Stop box; and which levels are open. No imports and no DOM, so Node can test it
// (tests/js/tree.test.mjs, tests/js/tree-view.test.mjs). Nothing here asks the PC or PikPak anything.

/** A path as a comparison key: lower case, backslashes, no trailing backslash. */
export function normPath(p) {
  return String(p || '').replace(/\//g, '\\').replace(/\\+$/, '').toLowerCase();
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

export function attentionUnder(path, rows) {
  return attentionRows(rows).filter(r => isUnder(r.Local, path)).length;
}

export function folderKey(row) {
  // A copied marker can give multiple rows the same ID. Their tree locations still distinguish them.
  return [row.Id || '', row.Private ? 'encrypted' : 'plain', normPath(row.Local)].join('|');
}

/** The levels between a configured row and the top of its branch, including unconfigured ancestors. */
export function revealSteps(target, rows) {
  if (target.TopLevel !== false) return [];
  const root = topRows(rows).find(r => isUnder(target.Local, r.Local));
  if (!root) return [];
  const path = target.Local.replace(/\//g, '\\');
  const rest = path.slice(normPath(root.Local).length + 1).split('\\');
  const steps = [root.Local];
  let prefix = root.Local.replace(/[\\/]+$/, '');
  for (const part of rest.slice(0, -1)) {
    prefix += '\\' + part;
    steps.push(prefix);
  }
  return steps;
}

/** Keep the requested branch reachable when listing is incomplete or the drive is absent. */
export function revealChildren(path, listed, target) {
  if (!target || !isUnder(target.Local, path)) return listed;
  const full = target.Local.replace(/\//g, '\\');
  const parentLength = normPath(path).length;
  const name = full.slice(parentLength + 1).split('\\')[0];
  const childPath = full.slice(0, parentLength + 1 + name.length);
  if (listed.some(c => normPath(c.path) === normPath(childPath))) return listed;
  return [...listed, { path: childPath, name, hasChildren: isUnder(full, childPath), revealOnly: true }];
}

const kindOf = r => (r && r.Private ? 'encrypted' : 'plain');
const stateOf = r => (r && r.Stopped ? 'stopped' : r && r.Paused ? 'paused' : 'syncing');

/**
 * What one listed child shows. A set-up child is its status row; any other takes kind and state from the set-up
 * folder it lies under. stopOk: Stop sync is offered; stopWhy: the line saying why it is not (null when it is, or
 * when the child is set up already).
 */
export function childView(child, rows) {
  const path = child && child.path;
  const attention = attentionUnder(path, rows);
  const row = rowAt(path, rows);
  if (row) {
    return {
      row, owner: null, kind: kindOf(row), inherited: false, state: stateOf(row), mismatch: false,
      stopOk: false, stopWhy: null, attention
    };
  }
  const owner = ownerRow(path, rows);
  if (!owner) {
    return {
      row: null, owner: null, kind: 'plain', inherited: false, state: 'syncing', mismatch: false,
      stopOk: false, stopWhy: null, attention
    };
  }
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
  return {
    row: null, owner, kind, inherited: true, state, mismatch,
    stopOk: state === 'syncing' && stopWhy === null, stopWhy, attention
  };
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
 * True when a row gets the expand toggle: the folder has folders inside (hasChildren), or a status row lies under it.
 * The second keeps a set-up folder under a gone or unreadable folder reachable, so it can still be started.
 */
export function canOpen(path, hasChildren, rows) {
  return !!hasChildren || list(rows).some(r => r && isUnder(r.Local, path) && normPath(r.Local) !== normPath(path));
}

// ===== what a row says ===============================================================================

/** A row's kind tag: Encrypted / Plain, with " - inherited" (a middle dot) when the kind comes from the folder it lies in. */
export function kindText(kind, inherited) {
  return (kind === 'encrypted' ? 'Encrypted' : 'Plain') + (inherited ? ' ' + String.fromCharCode(0x00B7) + ' inherited' : '');
}

/** The line under a collapsed row with rows needing attention inside it, or null when there are none. */
export function attentionText(n) {
  const k = Number(n) || 0;
  if (k <= 0) return null;
  return k === 1 ? '1 folder inside needs attention.' : k + ' folders inside need attention.';
}

/** The pill of a row that is not set up: its state, from the set-up folder it lies in. */
export function subPill(view) {
  if (view.state === 'stopped') return { text: 'Stopped', cls: 'pill wait' };
  if (view.state === 'paused') return { text: 'Paused', cls: 'pill wait' };
  const owner = view.owner;
  if (!owner) return { text: 'Folder', cls: 'pill neutral' };
  const name = owner.CoverageName || owner.Name;
  if (view.stopOk && (owner.RunState === 'current' || owner.CoverageActive)) {
    return { text: 'Syncing with ' + name, cls: 'pill wait' };
  }
  return { text: 'Included in ' + name, cls: 'pill neutral' };
}

/**
 * The lines under a row that is not set up: issue (view.stopWhy, only when the child is missing, unreadable, a link
 * or set up as the other kind; a stopped or paused state shows in the pill instead) and notSynced ("Not synced yet.":
 * its ID is not in the ID index, it is syncing, and it is neither missing nor a link).
 */
export function subLines(child, view) {
  const c = child || {};
  const v = view || {};
  const issue = c.missing || c.unreadable || c.link || v.mismatch ? (v.stopWhy || null) : null;
  const notSynced = c.synced === false && v.state === 'syncing' && !c.missing && !c.link;
  return { issue, notSynced };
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
 * The change-of-kind item on a not-set-up subfolder's menu: Make encrypted (plain, inherited) or Remove encryption
 * (encrypted, inherited). Off when Stop sync is (view.stopWhy says why) or while a sync runs.
 */
export function subKindChange(view, running) {
  const v = view || {};
  const toEnc = v.kind !== 'encrypted';
  return {
    text: toEnc ? 'Make encrypted' : 'Remove encryption', to: toEnc ? 'encrypted' : 'plain',
    off: !v.stopOk || !!running, why: !v.stopOk && v.stopWhy ? v.stopWhy : running ? RUNNING_WHY : null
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

// ===== which levels are open ========================================================================

/** The tree's state: open (normPath keys) and levels (normPath -> { path, loading, error, data, req }). */
export function newTree() {
  return { open: new Set(), levels: new Map(), seq: 0 };
}

export function isOpen(tree, path) {
  return tree.open.has(normPath(path));
}

/** Opens path (if it is not) and marks its level loading, keeping the last answer meanwhile. Returns the request's number. */
export function requestLevel(tree, path) {
  const k = normPath(path);
  const old = tree.levels.get(k);
  const req = ++tree.seq;
  tree.open.add(k);
  tree.levels.set(k, { path, loading: true, error: null, data: old ? old.data : null, req });
  return req;
}

/**
 * Settles request req of path with { data } or { error }. Returns false (and changes nothing) when the level was
 * closed meanwhile or a newer request for it is under way.
 */
export function settleLevel(tree, path, req, result) {
  const k = normPath(path);
  const lv = tree.levels.get(k);
  if (!tree.open.has(k) || !lv || lv.req !== req) return false;
  const r = result || {};
  const failed = r.error !== undefined && r.error !== null;
  tree.levels.set(k, { path: lv.path, loading: false, error: failed ? String(r.error) : null, data: failed ? null : (r.data || null), req });
  return true;
}

/** Closes path and every level open under it; their answers are dropped, so opening again lists again. */
export function closeLevel(tree, path) {
  const k = normPath(path);
  for (const o of [...tree.open]) {
    if (o === k || isUnder(o, k)) { tree.open.delete(o); tree.levels.delete(o); }
  }
}

/** The open levels' paths, as they were asked for. */
export function openPaths(tree) {
  return [...tree.open].map(k => (tree.levels.get(k) || { path: k }).path);
}
