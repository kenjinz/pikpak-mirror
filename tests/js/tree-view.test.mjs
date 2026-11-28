// The Home tree view's words and open/loading state (gui/ui/tree.js), as app.js and folders.js draw them. Run: node --test
import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  childView, canOpen, kindText, attentionText, subPill, subLines, stopInsideText, stopInsideCount,
  newTree, isOpen, requestLevel, settleLevel, closeLevel, openPaths, subKindChange, encryptRoute,
  attentionRows, folderKey, revealSteps, revealChildren
} from '../../gui/ui/tree.js';

const row = (Local, over = {}) => ({
  Name: over.Name || Local.split(/[\\/]/).filter(Boolean).pop(), Local, Private: false, Pill: 'Up to date', PillTone: 'ok',
  Paused: false, Stopped: false, TopLevel: true, ...over
});
const kid = (path, over = {}) => ({
  name: path.split('\\').pop(), path, missing: false, unreadable: false, link: false, hasChildren: false, synced: true,
  recordedKind: null, ...over
});
const DOT = String.fromCharCode(0x00B7);

test('kindText names the kind, and says when it is inherited', () => {
  assert.equal(kindText('encrypted', false), 'Encrypted');
  assert.equal(kindText('plain', false), 'Plain');
  assert.equal(kindText('encrypted', true), 'Encrypted ' + DOT + ' inherited');
  assert.equal(kindText('plain', true), 'Plain ' + DOT + ' inherited');
});

test('attentionText is null for none, singular for one, plural for more', () => {
  assert.equal(attentionText(0), null);
  assert.equal(attentionText(undefined), null);
  assert.equal(attentionText(1), '1 folder inside needs attention.');
  assert.equal(attentionText(3), '3 folders inside need attention.');
});

test('an implicit folder shows inclusion at rest and activity only while its owner is current', () => {
  const parent = row('D:\\Parent');
  const child = kid('D:\\Parent\\Child');
  assert.equal(subPill(childView(child, [parent])).text, 'Included in Parent');
  assert.equal(subPill(childView(child, [{ ...parent, RunState: 'current' }])).text, 'Syncing with Parent');
  assert.equal(subPill(childView(child, [{ ...parent, Paused: true }])).text, 'Paused');
  assert.equal(subPill(childView(child, [{ ...parent, Stopped: true }])).text, 'Stopped');
});

test('each actionable nested folder has a direct reveal path even when folders were never listed', () => {
  const parent = row('D:\\Parent');
  const target = row('D:\\Parent\\Unloaded\\Secret', { Id: 'abc', Private: true, TopLevel: false, Missing: 'drive', PillTone: 'warn' });
  const paused = row('D:\\Parent\\Paused', { TopLevel: false, Paused: true, PillTone: 'bad' });
  const rows = [parent, target, paused];
  assert.deepEqual(attentionRows(rows), [target]);
  assert.notEqual(folderKey(target), folderKey(paused));
  assert.deepEqual(revealSteps(target, rows), [parent.Local, 'D:\\Parent\\Unloaded']);
  const existing = kid('D:\\Parent\\Listed');
  const [listed, bridge] = revealChildren(parent.Local, [existing], target);
  assert.equal(listed, existing);
  assert.equal(bridge.path, 'D:\\Parent\\Unloaded');
  assert.deepEqual(revealChildren(bridge.path, [], target).map(c => c.path), [target.Local]);
});

test('subLines shows stopWhy only for missing, unreadable, link and mismatch; Not synced yet only while syncing', () => {
  const plain = [row('D:\\Parent')];
  const p = 'D:\\Parent\\Docs';
  const lines = c => subLines(c, childView(c, plain));
  assert.deepEqual(lines(kid(p)), { issue: null, notSynced: false });
  assert.deepEqual(lines(kid(p, { synced: false })), { issue: null, notSynced: true });
  assert.deepEqual(lines(kid(p, { missing: true, synced: false })), { issue: 'Not found on this PC.', notSynced: false });
  assert.deepEqual(lines(kid(p, { link: true, synced: false })),
    { issue: 'A link: PikPak Sync does not follow it.', notSynced: false });
  assert.deepEqual(lines(kid(p, { unreadable: true, synced: false })),
    { issue: "This folder couldn't be read.", notSynced: true });
  assert.equal(lines(kid(p, { recordedKind: 'private' })).issue,
    'Its ID file says it was set up as an encrypted folder. Use Add a folder on it to keep that kind.');
  // stopped / paused: the pill says so, no issue line, no Not synced yet
  const stopped = [row('D:\\Parent', { Stopped: true })];
  const c = kid(p, { synced: false });
  assert.deepEqual(subLines(c, childView(c, stopped)), { issue: null, notSynced: false });
  const paused = [row('D:\\Parent', { Paused: true })];
  assert.deepEqual(subLines(c, childView(c, paused)), { issue: null, notSynced: false });
});

test('stopInsideText: the box words for a plain and an encrypted subfolder, with and without set-up folders inside', () => {
  const c = kid('D:\\Parent\\Docs');
  const plain = stopInsideText(c, childView(c, [row('D:\\Parent', { Name: 'Parent' })]), 0);
  assert.equal(plain.title, 'Stop syncing Docs?');
  assert.deepEqual(plain.body, [
    'Nothing is deleted: the folder stays on this PC, and its copy stays in PikPak.',
    'It is added to your folders as a synced folder, stopped, so Parent leaves it alone. Use Start sync on its row to sync it again.'
  ]);
  assert.equal(plain.done, 'Docs is stopped. Nothing was deleted.');
  const enc = stopInsideText(c, childView(c, [row('D:\\Parent', { Name: 'Lock', Private: true })]), 1);
  assert.equal(enc.body[1],
    'It is added to your folders as an encrypted folder, stopped, so Lock leaves it alone. Use Start sync on its row to sync it again.');
  assert.equal(enc.body[2], 'The 1 set-up folder inside it stops too.');
  assert.equal(stopInsideText(c, childView(c, [row('D:\\Parent')]), 4).body[2], 'The 4 set-up folders inside it stop too.');
});

test('a level opens loading, settles with its answer, and keeps its last answer while it is listed again', () => {
  const t = newTree();
  assert.equal(isOpen(t, 'D:\\Parent'), false);
  const r1 = requestLevel(t, 'D:\\Parent\\');
  assert.equal(isOpen(t, 'd:/parent'), true);
  assert.deepEqual(t.levels.get('d:\\parent'), { path: 'D:\\Parent\\', loading: true, error: null, data: null, req: r1 });
  assert.equal(settleLevel(t, 'D:\\Parent', r1, { data: { children: [] } }), true);
  assert.deepEqual(t.levels.get('d:\\parent').data, { children: [] });
  assert.equal(t.levels.get('d:\\parent').loading, false);
  const r2 = requestLevel(t, 'D:\\Parent');
  assert.equal(t.levels.get('d:\\parent').loading, true);
  assert.deepEqual(t.levels.get('d:\\parent').data, { children: [] });
  assert.equal(settleLevel(t, 'D:\\Parent', r2, { error: 'Nope.' }), true);
  assert.equal(t.levels.get('d:\\parent').error, 'Nope.');
  assert.equal(t.levels.get('d:\\parent').data, null);
});

test('an answer for a closed level, or an older request, is dropped', () => {
  const t = newTree();
  const r1 = requestLevel(t, 'D:\\Parent');
  closeLevel(t, 'D:\\Parent');
  assert.equal(settleLevel(t, 'D:\\Parent', r1, { data: { children: [] } }), false);
  assert.equal(t.levels.has('d:\\parent'), false);
  // closed and opened again: the first answer is not the one asked for now
  const r2 = requestLevel(t, 'D:\\Parent');
  const r3 = requestLevel(t, 'D:\\Parent');
  assert.equal(settleLevel(t, 'D:\\Parent', r2, { data: { children: ['old'] } }), false);
  assert.equal(t.levels.get('d:\\parent').loading, true);
  assert.equal(settleLevel(t, 'D:\\Parent', r3, { data: { children: ['new'] } }), true);
});

test('closing a level closes the levels open under it; openPaths lists what is open, in the spelling asked', () => {
  const t = newTree();
  requestLevel(t, 'D:\\Parent');
  requestLevel(t, 'D:\\Parent\\Docs');
  requestLevel(t, 'D:\\ParentX');
  assert.deepEqual(openPaths(t), ['D:\\Parent', 'D:\\Parent\\Docs', 'D:\\ParentX']);
  closeLevel(t, 'd:/parent/');
  assert.deepEqual(openPaths(t), ['D:\\ParentX']);
  assert.equal(isOpen(t, 'D:\\Parent\\Docs'), false);
  assert.equal(t.levels.has('d:\\parent\\docs'), false);
});

test('canOpen: a folder with folders inside, or with a set-up folder under it even when it is gone or unreadable', () => {
  const rows = [row('D:/Parent'), row('D:/Parent/Gone/Lock', { Stopped: true, TopLevel: false })];
  assert.equal(canOpen('D:/Parent', true, rows), true);
  assert.equal(canOpen('D:/Parent/Empty', false, rows), false);
  // a missing or unreadable folder lists no children, but a stopped set-up folder under it must stay reachable
  assert.equal(canOpen('D:/Parent/Gone', false, rows), true);
  assert.equal(canOpen('d:/parent/gone/', false, rows), true);
  // the row itself does not count, nor a sibling whose name starts the same
  assert.equal(canOpen('D:/Parent/Gone/Lock', false, rows), false);
  assert.equal(canOpen('D:/Parent/Go', false, rows), false);
  // a missing top row with a set-up folder under it
  assert.equal(canOpen('D:/Parent', false, rows), true);
  assert.equal(canOpen('D:/Parent', false, []), false);
  assert.equal(canOpen('D:/Parent', false, null), false);
});

test('stopInsideCount counts the set-up folders under the path without their own Stopped', () => {
  const P = 'D:\\Parent\\Docs';
  const rows = [
    row('D:\\Parent', { Name: 'Parent' }),
    row(P + '\\A', { TopLevel: false }),
    // stopped on its own, inside a folder that is stopped too: the backend leaves it as it is
    row(P + '\\B', { TopLevel: false, Stopped: true, OwnStopped: true }),
    row(P + '\\B\\C', { TopLevel: false, Stopped: true, OwnStopped: true }),
    // stopped only because B is: no flag of its own, so the backend sets one
    row(P + '\\B\\D', { TopLevel: false, Stopped: true, OwnStopped: false }),
    // no OwnStopped field: falls back to Stopped
    row(P + '\\E', { TopLevel: false, Stopped: true }),
    row(P + 'X\\F', { TopLevel: false }),
    row(P, { TopLevel: false })
  ];
  assert.equal(stopInsideCount(P, rows), 2);
  assert.equal(stopInsideCount(P.toLowerCase() + '\\', rows), 2);
  assert.equal(stopInsideCount('D:\\Other', rows), 0);
  assert.equal(stopInsideCount(P, null), 0);
});


test('subKindChange: Make encrypted on a plain subfolder, Remove encryption on an encrypted one, off with the reason', () => {
  const RUN = 'A sync is running. Try again when it has finished.';
  const p = 'D:\\Parent\\Docs';
  const plain = [row('D:\\Parent')];
  const enc = [row('D:\\Parent', { Private: true })];
  assert.deepEqual(subKindChange(childView(kid(p), plain), false), { text: 'Make encrypted', to: 'encrypted', off: false, why: null });
  assert.deepEqual(subKindChange(childView(kid(p), enc), false), { text: 'Remove encryption', to: 'plain', off: false, why: null });
  // while a sync runs
  assert.deepEqual(subKindChange(childView(kid(p), plain), true), { text: 'Make encrypted', to: 'encrypted', off: true, why: RUN });
  // not offered as Stop sync is not: the same reason
  const paused = [row('D:\\Parent', { Paused: true })];
  assert.deepEqual(subKindChange(childView(kid(p), paused), false),
    { text: 'Make encrypted', to: 'encrypted', off: true, why: 'Resume Parent first.' });
  assert.deepEqual(subKindChange(childView(kid(p, { missing: true }), enc), true),
    { text: 'Remove encryption', to: 'plain', off: true, why: 'Not found on this PC.' });
});

test('encryptRoute: a synced folder, or a folder inside a plain syncing one, is changed; anything else is added', () => {
  const rows = [
    row('D:\\Parent'), row('D:\\Parent\\Lock', { Private: true, TopLevel: false }),
    row('D:\\Halt', { Stopped: true }), row('D:\\Rest', { Paused: true })
  ];
  assert.equal(encryptRoute('D:\\Parent', rows), 'change');
  assert.equal(encryptRoute('d:/parent/', rows), 'change');
  assert.equal(encryptRoute('D:\\Parent\\Docs\\Sub', rows), 'change');
  assert.equal(encryptRoute('D:\\Parent\\Lock', rows), 'add');
  assert.equal(encryptRoute('D:\\Parent\\Lock\\In', rows), 'add');
  assert.equal(encryptRoute('D:\\Halt\\Sub', rows), 'add');
  assert.equal(encryptRoute('D:\\Rest\\Sub', rows), 'add');
  assert.equal(encryptRoute('D:\\Elsewhere', rows), 'add');
  assert.equal(encryptRoute('D:\\Parent', []), 'add');
});
