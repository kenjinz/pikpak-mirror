// The Home folder list's words, row view and level store (gui/ui/tree.js), as app.js and folders.js draw them.
// Run: node --test
import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  childView, canOpen, kindText, stopInsideText, stopInsideCount, newTree, requestLevel, settleLevel, subKindChange,
  encryptRoute, attentionRows, folderKey, normPath, levelChildren, problemText, problemsUnder, rowState, rowView,
  filterShown, filterRows, jumpItems, dropLevels, rowKey
} from '../../gui/ui/tree.js';

const row = (Local, over = {}) => ({
  Name: over.Name || Local.split(/[\\/]/).filter(Boolean).pop(), Local, Private: false, Pill: 'Up to date', PillTone: 'ok',
  Paused: false, Stopped: false, TopLevel: true, ...over
});
const kid = (path, over = {}) => ({
  name: path.split('\\').pop(), path, missing: false, unreadable: false, link: false, hasChildren: false, synced: true,
  recordedKind: null, ...over
});
const stubKid = path => ({ name: path.split('\\').pop(), path, hasChildren: false, stub: true });
const P = 'D:\\Parent';
const C = 'D:\\Parent\\Docs';
const state = (child, rows) => rowState(child, childView(child, rows));

test('kindText names the kind only', () => {
  assert.equal(kindText('encrypted'), 'Encrypted');
  assert.equal(kindText('plain'), 'Plain');
  assert.equal(kindText('encrypted', true), 'Encrypted');
  assert.equal(kindText('plain', true), 'Plain');
});

test('problemText is null for none, singular for one, plural for more', () => {
  assert.equal(problemText(0), null);
  assert.equal(problemText(-1), null);
  assert.equal(problemText(1), '1 problem inside');
  assert.equal(problemText(3), '3 problems inside');
});

test('attentionRows leaves out paused folders, and two folders have different keys', () => {
  const target = row('D:\\Parent\\Unloaded\\Secret', { Id: 'abc', Private: true, TopLevel: false, Missing: 'drive', PillTone: 'warn' });
  const paused = row('D:\\Parent\\Paused', { TopLevel: false, Paused: true, PillTone: 'bad' });
  assert.deepEqual(attentionRows([row(P), target, paused]), [target]);
  assert.notEqual(folderKey(target), folderKey(paused));
});

// rowState: the table of plan section 3.2, one test per line, first match wins.

test('rowState: a set-up folder that is stopped or paused shows its pill as wait', () => {
  for (const flag of ['Stopped', 'Paused']) {
    const rows = [row(C, { [flag]: true, Pill: flag, PillTone: 'bad', RunState: 'current', CoverageActive: true })];
    assert.deepEqual(state(kid(C), rows), { text: flag, pill: 'wait' });
  }
});

test('rowState: a set-up folder that waits its turn in a running sync is plain text', () => {
  for (const over of [{ RunState: 'current' }, { RunState: 'queued' }, { CoverageActive: true }]) {
    const rows = [row(C, { Pill: 'Waiting', PillTone: 'wait', ...over })];
    assert.deepEqual(state(kid(C), rows), { text: 'Waiting', pill: null }, JSON.stringify(over));
  }
});

test('rowState: a set-up folder with tone wait, warn or bad is a pill of that tone', () => {
  const cases = [
    ['First sync incomplete', 'wait', undefined], ['Waiting', 'wait', 'run-wait'], ['Changes waiting', 'wait', undefined],
    ['Sync incomplete', 'warn', undefined], ['Transfer limit reached', 'warn', 'current'], ['Failed', 'bad', 'queued']
  ];
  for (const [Pill, PillTone, RunState] of cases) {
    assert.deepEqual(state(kid(C), [row(C, { Pill, PillTone, RunState })]), { text: Pill, pill: PillTone }, Pill);
  }
});

test('rowState: a set-up folder with any other tone is plain text, whatever the listing says of it', () => {
  for (const PillTone of ['ok', 'neutral']) {
    const rows = [row(C, { Pill: 'Completed', PillTone })];
    const child = kid(C, { missing: true, unreadable: true, link: true, synced: false });
    assert.deepEqual(state(child, rows), { text: 'Completed', pill: null });
  }
});

test('rowState: not found, unreadable and link, in that order, before anything about the owner', () => {
  const stopped = [row(P, { Stopped: true })];
  assert.deepEqual(state(kid(C, { missing: true, unreadable: true, link: true }), stopped), { text: 'Not found', pill: 'warn' });
  assert.deepEqual(state(kid(C, { unreadable: true, link: true }), stopped), { text: "Can't be read", pill: 'warn' });
  assert.deepEqual(state(kid(C, { link: true, recordedKind: 'private' }), stopped), { text: 'Link', pill: 'warn' });
});

test('rowState: another kind in the ID file comes before stopped, paused and not synced', () => {
  const child = kid(C, { recordedKind: 'private', synced: false });
  assert.deepEqual(state(child, [row(P, { Stopped: true })]), { text: 'Different kind', pill: 'warn' });
  assert.deepEqual(state(child, [row(P)]), { text: 'Different kind', pill: 'warn' });
});

test('rowState: inside a stopped or paused folder', () => {
  const child = kid(C, { synced: false });
  assert.deepEqual(state(child, [row(P, { Stopped: true, RunState: 'current' })]), { text: 'Stopped', pill: 'wait' });
  assert.deepEqual(state(child, [row(P, { Paused: true, RunState: 'current' })]), { text: 'Paused', pill: 'wait' });
});

test('rowState: not synced yet, only when synced is false', () => {
  assert.deepEqual(state(kid(C, { synced: false }), [row(P, { RunState: 'current' })]), { text: 'Not synced yet', pill: 'wait' });
  assert.deepEqual(state(kid(C, { synced: false }), []), { text: 'Not synced yet', pill: 'wait' });
});

test('rowState: no owner is Folder', () => {
  assert.deepEqual(state(kid('E:\\Else\\Docs'), [row(P)]), { text: 'Folder', pill: null });
});

test('rowState: syncing with the owner while it is current or its coverage is active', () => {
  assert.deepEqual(state(kid(C), [row(P, { RunState: 'current' })]), { text: 'Syncing with Parent', pill: null });
  assert.deepEqual(state(kid(C), [row(P, { CoverageActive: true, CoverageName: 'Photos' })]),
    { text: 'Syncing with Photos', pill: null });
});

test('rowState: otherwise included in the owner, by its coverage name or its name', () => {
  assert.deepEqual(state(kid(C), [row(P)]), { text: 'Included in Parent', pill: null });
  assert.deepEqual(state(kid(C), [row(P, { CoverageName: 'Photos', RunState: 'queued' })]), { text: 'Included in Photos', pill: null });
  assert.deepEqual(state(kid(C), [row(P, { PillTone: 'bad', Pill: 'Failed' })]), { text: 'Included in Parent', pill: null });
});

// rowView: plan section 3.3

const FIELDS = ['key', 'name', 'path', 'view', 'stub', 'openable', 'kind', 'pcPath', 'dim', 'state', 'details', 'issue', 'problems'];

test('rowView of a top-level folder: every field', () => {
  const top = row(P, { Name: 'Photos', Private: true, LastSynced: 'today at 12:45' });
  const rows = [top];
  const [child] = levelChildren(null, null, rows);
  const v = rowView(child, null, rows);
  assert.deepEqual(Object.keys(v).sort(), [...FIELDS].sort());
  assert.equal(v.key, folderKey(top));
  assert.equal(v.name, 'Photos');
  assert.equal(v.path, P);
  assert.deepEqual(v.view, childView(child, rows));
  assert.equal(v.stub, false);
  assert.equal(v.openable, true);
  assert.equal(v.kind, 'encrypted');
  assert.equal(v.pcPath, P);
  assert.equal(v.dim, false);
  assert.deepEqual(v.state, { text: 'Up to date', pill: null });
  assert.deepEqual(v.details, ['Last synced today at 12:45']);
  assert.equal(v.issue, null);
  assert.deepEqual(v.problems, []);
});

test('rowView of a subfolder that is not set up: every field', () => {
  const rows = [row(P, { LastSynced: 'yesterday at 12:00' })];
  const child = kid(C);
  const v = rowView(child, P, rows);
  assert.deepEqual(Object.keys(v).sort(), [...FIELDS].sort());
  assert.equal(v.key, 'child|d:\\parent\\docs');
  assert.equal(v.name, 'Docs');
  assert.equal(v.path, C);
  assert.deepEqual(v.view, childView(child, rows));
  assert.equal(v.stub, false);
  assert.equal(v.openable, false);
  assert.equal(v.kind, null);
  assert.equal(v.pcPath, null);
  assert.equal(v.dim, false);
  assert.deepEqual(v.state, { text: 'Included in Parent', pill: null });
  assert.deepEqual(v.details, ['Parent last synced yesterday at 12:00']);
  assert.equal(v.issue, null);
  assert.deepEqual(v.problems, []);
  assert.equal(rowView(kid(C, { hasChildren: true }), P, rows).openable, true);
});

test('rowView: every top-level row has a tag and a PC path', () => {
  const rows = [row(P), row('D:\\Lock', { Private: true })];
  const views = levelChildren(null, null, rows).map(c => rowView(c, null, rows));
  assert.deepEqual(views.map(v => v.kind), ['plain', 'encrypted']);
  assert.deepEqual(views.map(v => v.pcPath), [P, 'D:\\Lock']);
});

test('rowView: a subfolder has a tag only when its kind differs from the open folder', () => {
  const same = row(C, { Name: 'Set', TopLevel: false });
  const other = row(P + '\\Vault', { TopLevel: false, Private: true });
  const rows = [row(P), same, other];
  const s = rowView(kid(C), P, rows);
  assert.equal(s.kind, null);
  assert.equal(s.name, 'Set');
  assert.equal(s.key, folderKey(same));
  assert.equal(s.pcPath, null);
  assert.equal(rowView(kid(other.Local), P, rows).kind, 'encrypted');
  const enc = [row(P, { Private: true }), row(C, { TopLevel: false, Private: true }), row(P + '\\Open', { TopLevel: false })];
  assert.equal(rowView(kid(C), P, enc).kind, null);
  assert.equal(rowView(kid(P + '\\Other'), P, enc).kind, null);
  assert.equal(rowView(kid(P + '\\Open'), P, enc).kind, 'plain');
});

test('rowView is dim unless the folder is syncing', () => {
  assert.equal(rowView(kid(C), P, [row(P, { Stopped: true })]).dim, true);
  assert.equal(rowView(kid(C), P, [row(P, { Paused: true })]).dim, true);
  assert.equal(rowView(kid(C), P, [row(P), row(C, { TopLevel: false, Paused: true })]).dim, true);
  assert.equal(rowView(kid(C), P, [row(P)]).dim, false);
});

test('rowView of a stub: openable, with no state, details or issue', () => {
  const rows = [row(P, { LastSynced: 'today at 12:45' }), row(C + '\\Lock', { TopLevel: false, PillTone: 'bad' })];
  const [child] = levelChildren(P, null, rows);
  const v = rowView(child, P, rows);
  assert.equal(v.stub, true);
  assert.equal(v.openable, true);
  assert.equal(v.name, 'Docs');
  assert.equal(v.state, null);
  assert.deepEqual(v.details, []);
  assert.equal(v.issue, null);
  assert.equal(v.problems.length, 1);
  assert.deepEqual(v.problems, problemsUnder(v.path, rows));
});

test('rowView of a stub that is set up itself is a normal row', () => {
  const rows = [row(P), row(C, { Name: 'Set', TopLevel: false, LastSynced: 'today at 12:45', Issue: 'Drive is away.', PillTone: 'warn', Pill: 'Missing' })];
  const v = rowView(stubKid(C), P, rows);
  assert.equal(v.stub, false);
  assert.equal(v.name, 'Set');
  assert.deepEqual(v.state, { text: 'Missing', pill: 'warn' });
  assert.deepEqual(v.details, ['Last synced today at 12:45']);
  assert.deepEqual(v.issue, { text: 'Drive is away.', warn: true });
});

test('rowView details: progress, the old copy, then the last sync, each only when it applies', () => {
  const OLD = 'Its old copy in PikPak is deleted once the new copy is complete and checked.';
  const set = over => rowView(kid(C), P, [row(P), row(C, { TopLevel: false, ...over })]).details;
  assert.deepEqual(set({ ProgressDetail: '2 of 5 files', OldCopyPending: true, LastSynced: 'today at 12:45' }),
    ['2 of 5 files', OLD, 'Last synced today at 12:45']);
  assert.deepEqual(set({ LastSynced: 'today at 12:45', CoverageName: 'Photos' }), ['Photos last synced today at 12:45']);
  assert.deepEqual(set({ OldCopyPending: true }), [OLD]);
  assert.deepEqual(set({}), []);
});

test('rowView details of a folder that is not set up: only its owner\'s last sync', () => {
  const owner = over => rowView(kid(C), P, [row(P, over)]).details;
  assert.deepEqual(owner({ LastSynced: 'today at 12:45', CoverageName: 'Photos', ProgressDetail: '2 of 5 files', OldCopyPending: true }),
    ['Photos last synced today at 12:45']);
  assert.deepEqual(owner({}), []);
  assert.deepEqual(rowView(kid('E:\\Else'), P, [row(P, { LastSynced: 'today at 12:45' })]).details, []);
});

test('rowView issue of a set-up folder: inside a stopped folder first, else its Issue, warn unless the tone is bad', () => {
  const set = over => rowView(kid(C), P, [row(P), row(C, { TopLevel: false, ...over })]).issue;
  assert.deepEqual(set({ Stopped: true, StoppedBy: P, Issue: 'Other.', PillTone: 'bad' }),
    { text: 'Inside D:\\Parent, which is stopped.', warn: true });
  assert.deepEqual(set({ Issue: 'Two files failed.', PillTone: 'bad' }), { text: 'Two files failed.', warn: false });
  assert.deepEqual(set({ Issue: 'Low space.', PillTone: 'warn' }), { text: 'Low space.', warn: true });
  assert.deepEqual(set({ Issue: 'Note.', PillTone: 'wait' }), { text: 'Note.', warn: true });
  assert.equal(set({}), null);
  assert.equal(set({ Stopped: true }), null);
});

test('rowView issue of a folder that is not set up: why it is missing, unreadable, a link or of another kind', () => {
  const rows = [row(P)];
  for (const over of [{ missing: true }, { unreadable: true }, { link: true }, { recordedKind: 'private' }]) {
    const child = kid(C, over);
    assert.deepEqual(rowView(child, P, rows).issue, { text: childView(child, rows).stopWhy, warn: true }, JSON.stringify(over));
  }
  assert.equal(rowView(kid(C, { synced: false }), P, rows).issue, null);
  assert.equal(rowView(kid(C), P, [row(P, { Stopped: true })]).issue, null);
  assert.equal(rowView(kid(C), P, [row(P, { Paused: true })]).issue, null);
});

test('rowView carries the problem folders inside', () => {
  const rows = [row(P, { PillTone: 'bad' }), row(C + '\\A', { TopLevel: false, PillTone: 'bad', Pill: 'Failed' })];
  const [top] = levelChildren(null, null, rows);
  const v = rowView(top, null, rows);
  assert.deepEqual(v.problems, problemsUnder(P, rows));
  assert.deepEqual(v.problems.map(x => x.row), [rows[1]]);
});

test('filterShown: more than 4 folders, or something typed', () => {
  assert.equal(filterShown(4, ''), false);
  assert.equal(filterShown(5, ''), true);
  assert.equal(filterShown(4, '   '), false);
  assert.equal(filterShown(1, 'a'), true);
  assert.equal(filterShown(0, ' a '), true);
});

test('filterRows keeps the names holding the trimmed query, ignoring case', () => {
  const items = [{ name: 'Photos' }, { name: 'photo backup' }, { name: 'Music' }, { name: 'Nh\u1EA1c' }];
  assert.deepEqual(filterRows(items, ''), items);
  assert.deepEqual(filterRows(items, '   '), items);
  assert.deepEqual(filterRows(items, ' PHOTO '), [items[0], items[1]]);
  assert.deepEqual(filterRows(items, 'NH\u1EA0'), [items[3]]);
  assert.deepEqual(filterRows(items, 'video'), []);
});

test('jumpItems lists the folders of a level and marks the open branch', () => {
  const rows = [row(P)];
  const data = { children: [kid(P + '\\A', { hasChildren: true }), kid(P + '\\B')] };
  assert.deepEqual(jumpItems(P, data, 'd:/parent/a/', rows), [
    { path: P + '\\A', name: 'A', key: rowKey(P + '\\A', rows), openable: true, here: true },
    { path: P + '\\B', name: 'B', key: rowKey(P + '\\B', rows), openable: false, here: false }
  ]);
});

test('jumpItems adds the open branch at the end when the level does not list it', () => {
  const rows = [row(P)];
  const out = jumpItems(P, { children: [kid(P + '\\A')] }, P + '\\Zed', rows);
  assert.equal(out.length, 2);
  assert.equal(out[0].here, false);
  assert.equal(normPath(out[1].path), 'd:\\parent\\zed');
  assert.equal(out[1].name, 'Zed');
  assert.equal(out[1].key, rowKey(P + '\\Zed', rows));
  assert.equal(out[1].openable, true);
  assert.equal(out[1].here, true);
});

test('jumpItems at Home lists the top-level folders', () => {
  const a = row('D:\\A', { Name: 'Aye' });
  const b = row('D:\\B');
  const out = jumpItems(null, null, 'D:\\B', [a, b]);
  assert.deepEqual(out.map(x => [x.path, x.name, x.key, x.openable, x.here]), [
    ['D:\\A', 'Aye', folderKey(a), true, false],
    ['D:\\B', 'B', folderKey(b), true, true]
  ]);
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

test('a new tree is at Home with no levels', () => {
  assert.deepEqual(newTree(), { at: null, levels: new Map(), seq: 0 });
});

test('a level loads, settles with its answer, and keeps its last answer while it is listed again', () => {
  const t = newTree();
  t.at = 'D:\\Elsewhere';
  const r1 = requestLevel(t, 'D:\\Parent\\');
  assert.equal(t.at, 'D:\\Elsewhere');
  assert.deepEqual(t.levels.get('d:\\parent'), { path: 'D:\\Parent\\', loading: true, error: null, data: null, req: r1 });
  assert.equal(settleLevel(t, P, r1, { data: { children: [] } }), true);
  assert.deepEqual(t.levels.get('d:\\parent').data, { children: [] });
  assert.equal(t.levels.get('d:\\parent').loading, false);
  assert.equal(t.at, 'D:\\Elsewhere');
  const r2 = requestLevel(t, P);
  assert.notEqual(r2, r1);
  assert.equal(t.levels.get('d:\\parent').loading, true);
  assert.deepEqual(t.levels.get('d:\\parent').data, { children: [] });
  assert.equal(settleLevel(t, P, r2, { error: 'Nope.' }), true);
  assert.equal(t.levels.get('d:\\parent').loading, false);
  assert.equal(t.levels.get('d:\\parent').error, 'Nope.');
  assert.equal(t.levels.get('d:\\parent').data, null);
  requestLevel(t, P);
  assert.equal(t.levels.get('d:\\parent').error, null);
});

test('an answer for an older request, or a dropped level, changes nothing', () => {
  const t = newTree();
  const r1 = requestLevel(t, P);
  dropLevels(t, null);
  assert.equal(settleLevel(t, P, r1, { data: { children: [] } }), false);
  assert.equal(t.levels.size, 0);
  const r2 = requestLevel(t, P);
  const r3 = requestLevel(t, P);
  assert.equal(settleLevel(t, P, r2, { data: { children: ['old'] } }), false);
  assert.equal(t.levels.get('d:\\parent').loading, true);
  assert.equal(t.levels.get('d:\\parent').data, null);
  assert.equal(settleLevel(t, P, r3, { data: { children: ['new'] } }), true);
  assert.deepEqual(t.levels.get('d:\\parent').data, { children: ['new'] });
});

test('dropLevels keeps only the one level, or none for null, and leaves the open level as it is', () => {
  const t = newTree();
  t.at = C;
  requestLevel(t, P);
  const r = requestLevel(t, C);
  requestLevel(t, C + '\\Deep');
  dropLevels(t, 'd:/parent/docs/');
  assert.deepEqual([...t.levels.keys()], ['d:\\parent\\docs']);
  assert.equal(t.at, C);
  assert.equal(settleLevel(t, C, r, { data: { children: [] } }), true);
  dropLevels(t, null);
  assert.equal(t.levels.size, 0);
  assert.equal(t.at, C);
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

test('subKindChange: off while folder changes wait or run, before the word about a sync', () => {
  const BUSY = 'Waiting for your folder changes to finish.';
  const p = 'D:\\Parent\\Docs';
  const plain = [row('D:\\Parent')];
  assert.deepEqual(subKindChange(childView(kid(p), plain), false, true), { text: 'Make encrypted', to: 'encrypted', off: true, why: BUSY });
  assert.deepEqual(subKindChange(childView(kid(p), plain), true, true), { text: 'Make encrypted', to: 'encrypted', off: true, why: BUSY });
  assert.deepEqual(subKindChange(childView(kid(p), plain), false, false), { text: 'Make encrypted', to: 'encrypted', off: false, why: null });
  // the folder's own reason still comes first
  assert.deepEqual(subKindChange(childView(kid(p), [row('D:\\Parent', { Paused: true })]), true, true),
    { text: 'Make encrypted', to: 'encrypted', off: true, why: 'Resume Parent first.' });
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
