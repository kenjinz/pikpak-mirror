// The Home tree view's pure model: which status rows are top level, which set-up folder owns a path, and what a listed
// child (a folders.tree entry) shows: its kind, its state, whether Stop sync is offered and why not. No imports and no
// DOM, so Node can test it (tests/js/tree.test.mjs). Nothing here asks the PC or PikPak anything.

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

/** How many rows strictly under path have a problem (bad or warn pill) and are neither stopped nor paused. */
export function attentionUnder(path, rows) {
  return list(rows).filter(r =>
    r && isUnder(r.Local, path) && (r.PillTone === 'bad' || r.PillTone === 'warn') && !r.Stopped && !r.Paused
  ).length;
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
