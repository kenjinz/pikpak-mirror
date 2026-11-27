// The Home tree view's pure model: rows, owners, child state, level footers. Run: node --test
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { normPath, isUnder, topRows, rowAt, ownerRow, attentionUnder, childView, levelLines } from '../../gui/ui/tree.js';

const row = (Local, over = {}) => ({
  Name: over.Name || Local.split(/[\\/]/).filter(Boolean).pop(), Local, Private: false, Pill: 'Up to date', PillTone: 'ok',
  Paused: false, Stopped: false, TopLevel: true, ...over
});
const kid = (path, over = {}) => ({
  name: path.split('\\').pop(), path, missing: false, unreadable: false, link: false, hasChildren: false, synced: false,
  recordedKind: null, ...over
});
const NHAC = 'Nh' + String.fromCharCode(0x1EA1) + 'c';

test('normPath lower-cases, uses backslashes and drops trailing backslashes', () => {
  assert.equal(normPath('D:/Parent/Docs//'), 'd:\\parent\\docs');
  assert.equal(normPath(null), '');
  assert.equal(isUnder('D:\\Parent\\Docs', 'd:/parent'), true);
  assert.equal(isUnder('D:\\Parent', 'D:\\Parent'), false);
  assert.equal(isUnder('D:\\ParentX', 'D:\\Parent'), false);
});

test('topRows keeps top-level rows only, in order; a row without TopLevel counts as top-level', () => {
  const a = row('D:\\Parent');
  const b = row('D:\\Parent\\Sub', { TopLevel: false });
  const c = { Name: 'C', Local: 'D:\\C' };
  assert.deepEqual(topRows([a, b, c]), [a, c]);
  assert.deepEqual(topRows([]), []);
});

test('ownerRow finds the deepest set-up folder whatever the spelling (case, slashes, trailing backslash, non-ASCII)', () => {
  const parent = row('D:\\Parent');
  const sub = row('D:\\Parent\\Sub', { TopLevel: false });
  const nhac = row('D:\\Parent\\' + NHAC, { TopLevel: false });
  const rows = [parent, sub, nhac];
  assert.equal(ownerRow('d:/parent/sub/deep/er\\', rows), sub);
  assert.equal(ownerRow('D:\\PARENT\\SUB', rows), sub);
  assert.equal(ownerRow('D:\\Parent\\Other', rows), parent);
  assert.equal(ownerRow('d:/parent/' + NHAC.toUpperCase() + '/x', rows), nhac);
  assert.equal(ownerRow('D:\\ParentX\\a', rows), null);
  assert.equal(ownerRow('E:\\Else', rows), null);
  assert.equal(rowAt('d:/parent/sub/', rows), sub);
  assert.equal(rowAt('D:\\Parent\\Other', rows), null);
});

test('a set-up child is its status row: kind set on it, state from the row', () => {
  const parent = row('D:\\Parent', { Private: true });
  const sub = row('D:\\Parent\\Sub', { TopLevel: false, Private: false, Paused: true });
  const rows = [parent, sub];
  const v = childView(kid('D:\\Parent\\Sub', { recordedKind: 'private' }), rows);
  assert.equal(v.row, sub);
  assert.equal(v.owner, null);
  assert.equal(v.kind, 'plain');
  assert.equal(v.inherited, false);
  assert.equal(v.state, 'paused');
  assert.equal(v.mismatch, false);
  assert.equal(v.stopOk, false);
  assert.equal(v.stopWhy, null);
  const stopped = childView(kid('D:\\Parent\\Sub'), [parent, { ...sub, Paused: false, Stopped: true, Private: true }]);
  assert.equal(stopped.kind, 'encrypted');
  assert.equal(stopped.state, 'stopped');
});

test('a plain subfolder of an encrypted folder inherits encrypted and the parent state', () => {
  const parent = row('D:\\Parent', { Private: true, Name: 'Lock' });
  const v = childView(kid('D:\\Parent\\Docs'), [parent]);
  assert.equal(v.row, null);
  assert.equal(v.owner, parent);
  assert.equal(v.kind, 'encrypted');
  assert.equal(v.inherited, true);
  assert.equal(v.state, 'syncing');
  const paused = childView(kid('D:\\Parent\\Docs'), [{ ...parent, Paused: true }]);
  assert.equal(paused.state, 'paused');
  const stopped = childView(kid('D:\\Parent\\Docs'), [{ ...parent, Stopped: true }]);
  assert.equal(stopped.state, 'stopped');
  const plainOwner = childView(kid('D:\\Parent\\Docs'), [row('D:\\Parent')]);
  assert.equal(plainOwner.kind, 'plain');
  assert.equal(plainOwner.inherited, true);
  const none = childView(kid('E:\\Else\\Docs'), [parent]);
  assert.equal(none.owner, null);
  assert.equal(none.kind, 'plain');
  assert.equal(none.state, 'syncing');
  assert.equal(none.stopOk, false);
});

test('stop is offered only on a syncing, readable, present, non-link subfolder with no other-kind ID file', () => {
  const plain = [row('D:\\Parent')];
  const enc = [row('D:\\Parent', { Private: true })];
  const p = 'D:\\Parent\\Docs';
  assert.equal(childView(kid(p), plain).stopOk, true);
  assert.equal(childView(kid(p, { recordedKind: 'pair' }), plain).stopOk, true);
  assert.equal(childView(kid(p, { recordedKind: 'private' }), enc).stopOk, true);
  assert.equal(childView(kid(p, { missing: true }), plain).stopOk, false);
  assert.equal(childView(kid(p, { unreadable: true }), plain).stopOk, false);
  assert.equal(childView(kid(p, { link: true }), plain).stopOk, false);
  const mm = childView(kid(p, { recordedKind: 'private' }), plain);
  assert.equal(mm.mismatch, true);
  assert.equal(mm.stopOk, false);
  assert.equal(childView(kid(p, { recordedKind: 'pair' }), enc).mismatch, true);
  assert.equal(childView(kid(p), [row('D:\\Parent', { Paused: true })]).stopOk, false);
  assert.equal(childView(kid(p), [row('D:\\Parent', { Stopped: true })]).stopOk, false);
});

test('stopWhy names the folder to resume or the folder it is stopped with', () => {
  const p = 'D:\\Parent\\Docs';
  const plain = [row('D:\\Parent', { Name: 'Photos' })];
  const enc = [row('D:\\Parent', { Name: 'Lock', Private: true })];
  assert.equal(childView(kid(p, { missing: true }), plain).stopWhy, 'Not found on this PC.');
  assert.equal(childView(kid(p, { unreadable: true }), plain).stopWhy, "This folder couldn't be read.");
  assert.equal(childView(kid(p, { link: true }), plain).stopWhy, 'A link: PikPak Sync does not follow it.');
  assert.equal(childView(kid(p, { recordedKind: 'private' }), plain).stopWhy,
    'Its ID file says it was set up as an encrypted folder. Use Add a folder on it to keep that kind.');
  assert.equal(childView(kid(p, { recordedKind: 'pair' }), enc).stopWhy,
    'Its ID file says it was set up as a synced folder. Use Add a folder on it to keep that kind.');
  assert.equal(childView(kid(p), [row('D:\\Parent', { Name: 'Photos', Stopped: true })]).stopWhy, 'It is stopped with Photos.');
  assert.equal(childView(kid(p), [row('D:\\Parent', { Name: 'Photos', Paused: true })]).stopWhy, 'Resume Photos first.');
  assert.equal(childView(kid(p), plain).stopWhy, null);
  // first match wins: missing, unreadable, link, mismatch, stopped
  assert.equal(childView(kid(p, { missing: true, unreadable: true, link: true }), [row('D:\\Parent', { Stopped: true })]).stopWhy,
    'Not found on this PC.');
  assert.equal(childView(kid(p, { link: true, recordedKind: 'private' }), plain).stopWhy, 'A link: PikPak Sync does not follow it.');
  assert.equal(childView(kid(p, { recordedKind: 'private' }), [row('D:\\Parent', { Name: 'Photos', Stopped: true })]).stopWhy,
    'Its ID file says it was set up as an encrypted folder. Use Add a folder on it to keep that kind.');
});

test('attentionUnder counts problems under a folder, not stopped or paused ones, not the folder itself', () => {
  const rows = [
    row('D:\\Parent', { PillTone: 'bad' }),
    row('D:\\Parent\\A', { PillTone: 'bad', TopLevel: false }),
    row('D:\\Parent\\B', { PillTone: 'warn', TopLevel: false }),
    row('D:\\Parent\\C', { PillTone: 'ok', TopLevel: false }),
    row('D:\\Parent\\D', { PillTone: 'bad', Stopped: true, TopLevel: false }),
    row('D:\\Parent\\E', { PillTone: 'warn', Paused: true, TopLevel: false }),
    row('D:\\ParentX', { PillTone: 'bad' })
  ];
  assert.equal(attentionUnder('D:\\Parent', rows), 2);
  assert.equal(attentionUnder('d:/parent/', rows), 2);
  assert.equal(attentionUnder('D:\\Parent\\C', rows), 0);
  assert.equal(childView(kid('D:\\Parent\\Deep'), rows).attention, 0);
  assert.equal(childView(kid('D:\\Parent\\Deep'), rows).owner.Local, 'D:\\Parent');
});

test('levelLines words more, gave-up, empty, unreadable and missing levels', () => {
  const lv = over => ({ path: 'D:\\Parent', missing: false, unreadable: false, complete: true, more: 0, children: [kid('D:\\Parent\\a')], ...over });
  assert.deepEqual(levelLines(lv()), []);
  assert.deepEqual(levelLines(lv({ children: [] })), ['No folders inside.']);
  assert.deepEqual(levelLines(lv({ unreadable: true, children: [] })), ["This folder couldn't be read, so its folders aren't shown."]);
  assert.deepEqual(levelLines(lv({ missing: true, children: [] })), ['This folder is not on this PC.']);
  assert.deepEqual(levelLines(lv({ more: 1 })), ['1 more folder is not shown.']);
  assert.deepEqual(levelLines(lv({ more: 12 })), ['12 more folders are not shown.']);
  assert.deepEqual(levelLines(lv({ complete: false })), ['Not every folder inside could be listed in time.']);
  assert.deepEqual(levelLines(lv({ more: 3, complete: false, children: [] })),
    ['No folders inside.', '3 more folders are not shown.', 'Not every folder inside could be listed in time.']);
  assert.deepEqual(levelLines(lv({ unreadable: true, complete: false })),
    ["This folder couldn't be read, so its folders aren't shown.", 'Not every folder inside could be listed in time.']);
});
