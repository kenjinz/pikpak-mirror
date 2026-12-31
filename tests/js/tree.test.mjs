// The Home tree view's pure model: rows, owners, child state, level footers. Run: node --test
import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  normPath, isUnder, topRows, rowAt, ownerRow, childView, levelLines, folderKey,
  kindAt, rowKey, trail, parentLevel, nearestLevel, levelChildren, problemsUnder
} from '../../gui/ui/tree.js';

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
  assert.equal('inherited' in v, false);
  assert.equal('attention' in v, false);
  assert.equal(v.state, 'paused');
  assert.equal(v.mismatch, false);
  assert.equal(v.stopOk, false);
  assert.equal(v.stopWhy, null);
  const stopped = childView(kid('D:\\Parent\\Sub'), [parent, { ...sub, Paused: false, Stopped: true, Private: true }]);
  assert.equal(stopped.kind, 'encrypted');
  assert.equal(stopped.state, 'stopped');
});

test('a plain subfolder of an encrypted folder takes its kind and state', () => {
  const parent = row('D:\\Parent', { Private: true, Name: 'Lock' });
  const v = childView(kid('D:\\Parent\\Docs'), [parent]);
  assert.equal(v.row, null);
  assert.equal(v.owner, parent);
  assert.equal(v.kind, 'encrypted');
  assert.deepEqual(Object.keys(v).sort(), ['kind', 'mismatch', 'owner', 'row', 'state', 'stopOk', 'stopWhy']);
  assert.equal(v.state, 'syncing');
  const paused = childView(kid('D:\\Parent\\Docs'), [{ ...parent, Paused: true }]);
  assert.equal(paused.state, 'paused');
  const stopped = childView(kid('D:\\Parent\\Docs'), [{ ...parent, Stopped: true }]);
  assert.equal(stopped.state, 'stopped');
  const plainOwner = childView(kid('D:\\Parent\\Docs'), [row('D:\\Parent')]);
  assert.equal(plainOwner.kind, 'plain');
  assert.equal(plainOwner.owner.Local, 'D:\\Parent');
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

test('childView uses the row a child already carries', () => {
  const top = row('D:\\Parent', { Private: true, Paused: true });
  const v = childView({ name: 'Parent', path: top.Local, hasChildren: true, row: top }, []);
  assert.equal(v.row, top);
  assert.equal(v.kind, 'encrypted');
  assert.equal(v.state, 'paused');
});

test('kindAt is the kind of the set-up folder at or around the path, plain when there is none', () => {
  const rows = [
    row('D:\\Lock', { Private: true }), row('D:\\Lock\\Open', { TopLevel: false }), row('D:\\Plain')
  ];
  assert.equal(kindAt('D:\\Lock', rows), 'encrypted');
  assert.equal(kindAt('d:/lock/deep/er/', rows), 'encrypted');
  assert.equal(kindAt('D:\\Lock\\Open', rows), 'plain');
  assert.equal(kindAt('D:\\Lock\\Open\\In', rows), 'plain');
  assert.equal(kindAt('D:\\Plain\\In', rows), 'plain');
  assert.equal(kindAt('D:\\LockX', rows), 'plain');
  assert.equal(kindAt('E:\\Else', rows), 'plain');
});

test('rowKey is the folder key of a set-up folder, and child| plus the normal path otherwise', () => {
  const sub = row('D:\\Parent\\Sub', { TopLevel: false, Id: 'abc', Private: true });
  const rows = [row('D:\\Parent'), sub];
  assert.equal(rowKey('d:/parent/sub/', rows), folderKey(sub));
  assert.equal(rowKey('D:/Parent/Docs/', rows), 'child|d:\\parent\\docs');
});

const HOME = { path: null, name: 'Home' };
const names = t => t.map(x => x.name);
const norms = t => t.map(x => x.path === null ? null : normPath(x.path));

test('trail runs from Home down to the folder, keeping the spelling', () => {
  const rows = [row('D:\\Parent', { Name: 'Photos' }), row('D:\\Parent\\Docs\\Set', { Name: 'Vault', TopLevel: false })];
  assert.deepEqual(trail('D:\\Parent', rows), [HOME, { path: 'D:\\Parent', name: 'Photos' }]);
  assert.deepEqual(trail('D:\\Parent\\Docs\\Set\\Deep', rows), [
    HOME,
    { path: 'D:\\Parent', name: 'Photos' },
    { path: 'D:\\Parent\\Docs', name: 'Docs' },
    { path: 'D:\\Parent\\Docs\\Set', name: 'Vault' },
    { path: 'D:\\Parent\\Docs\\Set\\Deep', name: 'Deep' }
  ]);
});

test('trail takes another spelling of the path: case, forward slashes, a trailing backslash', () => {
  const rows = [row('D:\\Parent', { Name: 'Photos' })];
  for (const spelled of ['d:\\PARENT\\Docs', 'D:/Parent/Docs', 'D:\\Parent\\Docs\\', 'D:/Parent/Docs//']) {
    const t = trail(spelled, rows);
    assert.deepEqual(names(t), ['Home', 'Photos', 'Docs'], spelled);
    assert.deepEqual(norms(t), [null, 'd:\\parent', 'd:\\parent\\docs'], spelled);
    assert.ok(t.slice(1).every(x => !x.path.includes('/')), spelled);
    assert.ok(!t[2].path.endsWith('\\'), spelled);
  }
  assert.equal(trail('D:/Parent/MiXed', rows)[2].name, 'MiXed');
  assert.equal(trail('D:/Parent/MiXed', rows)[2].path, 'D:\\Parent\\MiXed');
});

test('trail under a drive root that is a top-level folder', () => {
  const rows = [row('D:\\', { Name: 'Disk' })];
  const t = trail('D:\\Docs\\Sub', rows);
  assert.deepEqual(names(t), ['Home', 'Disk', 'Docs', 'Sub']);
  assert.deepEqual(norms(t), [null, 'd:', 'd:\\docs', 'd:\\docs\\sub']);
  assert.ok(t.slice(1).every(x => !x.path.includes('\\\\')), 'a doubled backslash');
  assert.deepEqual(names(trail('D:\\', rows)), ['Home', 'Disk']);
});

test('trail is only Home for null and for a path under no top-level folder', () => {
  const rows = [row('D:\\Parent')];
  assert.deepEqual(trail(null, rows), [HOME]);
  assert.deepEqual(trail('E:\\Else\\Docs', rows), [HOME]);
  assert.deepEqual(trail('D:\\ParentX', rows), [HOME]);
  assert.deepEqual(trail('D:\\Parent', []), [HOME]);
});

test('parentLevel is the level that shows the row, null for a top-level folder, null and an unknown path', () => {
  const rows = [row('D:\\Parent'), row('D:\\Parent\\A\\Set', { TopLevel: false })];
  assert.equal(normPath(parentLevel('D:\\Parent\\A\\Set', rows)), 'd:\\parent\\a');
  assert.equal(normPath(parentLevel('d:/parent/a/', rows)), 'd:\\parent');
  assert.equal(parentLevel('D:\\Parent', rows), null);
  assert.equal(parentLevel(null, rows), null);
  assert.equal(parentLevel('E:\\Else\\Docs', rows), null);
  assert.equal(normPath(parentLevel('D:\\Docs', [row('D:\\')])), 'd:');
});

test('nearestLevel keeps the path while a top-level folder is at or above it', () => {
  const rows = [row('D:\\Parent')];
  assert.equal(nearestLevel('D:\\Parent', rows), 'D:\\Parent');
  assert.equal(nearestLevel('D:\\Parent\\A\\B', rows), 'D:\\Parent\\A\\B');
  assert.equal(nearestLevel('E:\\Gone\\A', rows), null);
  assert.equal(nearestLevel('D:\\Parent\\A', []), null);
  assert.equal(nearestLevel(null, rows), null);
});

test('levelChildren at Home is one entry per top-level folder, in order, carrying its row', () => {
  const b = row('D:\\B', { Name: 'Bee' });
  const sub = row('D:\\B\\Sub', { TopLevel: false });
  const a = row('D:\\A', { Missing: 'drive' });
  assert.deepEqual(levelChildren(null, null, [b, sub, a]), [
    { path: 'D:\\B', name: 'Bee', hasChildren: true, row: b },
    { path: 'D:\\A', name: 'A', hasChildren: false, row: a }
  ]);
});

test('levelChildren with no listing gives one stub for the first step toward a set-up folder', () => {
  const rows = [row('D:\\Parent'), row('D:\\Parent\\Gone\\Lock', { TopLevel: false })];
  const out = levelChildren('D:\\Parent', null, rows);
  assert.equal(out.length, 1);
  assert.equal(out[0].name, 'Gone');
  assert.equal(normPath(out[0].path), 'd:\\parent\\gone');
  assert.equal(out[0].hasChildren, false);
  assert.equal(out[0].stub, true);
});

test('levelChildren does not repeat a listed child, and gives one stub for two folders below the same child', () => {
  const rows = [
    row('D:\\Parent'),
    row('D:\\Parent\\Listed\\In', { TopLevel: false }),
    row('D:\\Parent\\Gone\\One', { TopLevel: false }),
    row('D:\\Parent\\Gone\\Two', { TopLevel: false }),
    row('D:\\Parent\\Set', { TopLevel: false })
  ];
  const listed = kid('D:\\Parent\\LISTED');
  const out = levelChildren('d:/parent/', { children: [listed] }, rows);
  assert.equal(out[0], listed);
  assert.deepEqual(out.slice(1).map(c => normPath(c.path)).sort(), ['d:\\parent\\gone', 'd:\\parent\\set']);
  assert.ok(out.slice(1).every(c => c.stub === true));
  // only the stub that is itself set up may have an arrow of its own
  assert.deepEqual(Object.fromEntries(out.slice(1).map(c => [normPath(c.path), c.hasChildren])),
    { 'd:\\parent\\gone': false, 'd:\\parent\\set': true });
});

test('levelChildren: a stub that is itself set up has folders inside unless its folder is missing', () => {
  const rows = [
    row('D:\\Parent'),
    row('D:\\Parent\\Here', { TopLevel: false }),
    row('D:\\Parent\\Away', { TopLevel: false, Missing: 'folder' }),
    row('D:\\Parent\\Way\\Deep', { TopLevel: false })
  ];
  const out = levelChildren('D:\\Parent', null, rows);
  assert.ok(out.every(c => c.stub === true));
  assert.deepEqual(Object.fromEntries(out.map(c => [c.name, c.hasChildren])), { Here: true, Away: false, Way: false });
});

test('levelChildren: D:\\ParentX is not under D:\\Parent', () => {
  const rows = [row('D:\\Parent'), row('D:\\ParentX'), row('D:\\ParentX\\A', { TopLevel: false })];
  assert.deepEqual(levelChildren('D:\\Parent', null, rows), []);
});

test('problemsUnder names each problem folder, where it is and what is wrong, in row order', () => {
  const rows = [
    row('D:\\Parent', { Name: 'Photos', PillTone: 'bad' }),
    row('D:\\Parent\\B\\Shots', { TopLevel: false, PillTone: 'warn', Pill: 'Waiting to sync', Issue: '' }),
    row('D:\\Parent\\A', { Name: 'Albums', TopLevel: false }),
    row('D:\\Parent\\A\\Shots', { TopLevel: false, PillTone: 'bad', Pill: 'Sync incomplete', Issue: 'Two files failed.' }),
    row('D:\\Parent\\Stopped', { TopLevel: false, PillTone: 'bad', Stopped: true }),
    row('D:\\Parent\\Paused', { TopLevel: false, PillTone: 'warn', Paused: true }),
    row('D:\\Parent\\Fine', { TopLevel: false, PillTone: 'wait' }),
    row('D:\\ParentX', { PillTone: 'bad' })
  ];
  const out = problemsUnder('d:/parent/', rows);
  assert.deepEqual(out.map(p => p.row), [rows[1], rows[3]]);
  assert.deepEqual(out.map(p => p.key), [folderKey(rows[1]), folderKey(rows[3])]);
  assert.notEqual(out[0].key, out[1].key);
  assert.deepEqual(out.map(p => p.name), ['Shots', 'Shots']);
  assert.deepEqual(out.map(p => p.where), ['in Photos \u203A B', 'in Photos \u203A Albums']);
  assert.deepEqual(out.map(p => p.why), ['Waiting to sync', 'Two files failed.']);
  assert.deepEqual(problemsUnder('D:\\Parent\\A', rows).map(p => p.where), ['in Photos \u203A Albums']);
  assert.deepEqual(problemsUnder('D:\\Parent\\A\\Shots', rows), []);
  assert.deepEqual(problemsUnder('D:\\Parent\\Fine', rows), []);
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
