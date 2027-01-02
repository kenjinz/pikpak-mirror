// The list of folder actions and its rules (gui/ui/action-queue.js): order, opposites, duplicates, what a failure
// stops, how the rows will look, and the runner that sends one action at a time. check and run are fakes.
// Run: node --test
import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  CHANGED, NOT_CHECKED, NOT_RUN, LIST_BUSY, createQueue, createRunner, related, labelOf, runningText, doneText,
  headingText, madeText, canDeleteAgain, addBasis, compareBasis, holdReason
} from '../../gui/ui/action-queue.js';
import { startPendingRun, resolvePendingRun } from '../../gui/ui/run-status.js';

const DONE = { result: 'done' };
const settle = () => new Promise(r => setImmediate(r));
const LIMIT = { timeout: 5000 };   // a pass that never ends fails its test instead of hanging the run

const leaf = path => path.split('\\').filter(Boolean).pop();
const request = (kind, path, over = {}) => ({ kind, name: leaf(path), private: false, path, setUp: true, ...over });
const addRequest = path => ({
  kind: 'add', name: path, private: false, path, setUp: false,
  add: { args: { path, encrypted: false }, explicit: false, identifyEncrypted: false, basis: {} }
});
const put = (queue, kind, path, over) => queue.add(request(kind, path, over));
const what = items => items.map(i => i.kind + ' ' + i.path);
const states = items => items.map(i => i.state);

/** A queue with a runner whose runs stay open until end(outcome). */
function rig({ hold = () => null, check = async () => null } = {}) {
  const queue = createQueue();
  const seen = { checks: [], runs: [], changes: 0, locked: 0, most: 0 };
  const open = [];
  const runner = createRunner({
    queue,
    hold,
    check: item => { seen.checks.push(item.kind + ' ' + item.path); return check(item); },
    run: item => new Promise((resolve, reject) => {
      seen.runs.push(item.kind + ' ' + item.path);
      open.push({ resolve, reject });
      seen.most = Math.max(seen.most, open.length);
    }),
    changed: () => { seen.changes++; },
    locked: () => { seen.locked++; }
  });
  const end = outcome => open.shift().resolve(outcome);
  return { queue, runner, seen, open, end };
}

/** Takes the first waiting item to its end, as the runner would. */
function runOne(queue, outcome) {
  const item = queue.next();
  assert.equal(queue.begin(item.id), true);
  queue.finish(item.id, outcome);
  return item;
}

test('five confirmed stops run one after another', LIMIT, async () => {
  const t = rig();
  const paths = ['D:\\A', 'D:\\B', 'D:\\C', 'D:\\D', 'D:\\E'];
  for (const path of paths) assert.equal(put(t.queue, 'stop', path).result, 'added');
  const pass = t.runner.kick();
  for (let i = 0; i < paths.length; i++) {
    await settle();
    assert.equal(t.seen.runs.length, i + 1, 'the next one starts only after the answer');
    assert.equal(t.open.length, 1);
    assert.deepEqual(t.queue.counts(), { running: 1, waiting: 4 - i, failed: 0, warning: 0 });
    assert.equal(t.queue.next(), null, 'nothing is next while one runs');
    const before = t.seen.changes;
    t.end(DONE);
    await settle();
    assert.ok(t.seen.changes > before, 'the page is told of the change');
  }
  await pass;
  assert.deepEqual(t.seen.runs, paths.map(p => 'stop ' + p));
  assert.deepEqual(t.seen.checks, paths.map(p => 'stop ' + p));
  assert.equal(t.seen.most, 1);
  assert.deepEqual(t.queue.items(), []);
  assert.equal(t.queue.busy(), false);
  assert.equal(t.queue.takeMade(), 5);
});

test('nothing starts during a sync, then the list carries on', LIMIT, async () => {
  let reason = 'sync';
  const t = rig({ hold: () => reason });
  put(t.queue, 'pause', 'D:\\A');
  put(t.queue, 'stop', 'D:\\B');
  await t.runner.kick();
  assert.deepEqual(t.seen.checks, []);
  assert.deepEqual(t.seen.runs, []);
  assert.deepEqual(states(t.queue.items()), ['waiting', 'waiting']);

  reason = null;
  const pass = t.runner.kick();
  await settle();
  t.end(DONE);
  await settle();
  t.end(DONE);
  await pass;
  assert.deepEqual(t.seen.runs, ['pause D:\\A', 'stop D:\\B']);
});

test('the second of two adds waits for the first one\'s sync', LIMIT, async () => {
  let status = { Situation: 'ok', SyncRunning: false, RunId: '1', RunKind: 'finished', RunStamp: 'old' };
  let pendingRun = null;
  const hold = () => holdReason({ status, pendingRun, conversionPending: null, outside: false, quitting: false });
  const t = rig({ hold });
  t.queue.add(addRequest('D:\\One'));
  t.queue.add(addRequest('D:\\Two'));
  const first = t.runner.kick();
  await settle();
  assert.deepEqual(t.seen.runs, ['add D:\\One']);
  pendingRun = startPendingRun(status, 1000);   // what launching its sync does
  t.end(DONE);
  await first;
  assert.deepEqual(t.seen.runs, ['add D:\\One']);

  // The run shows in the status: no longer pending, and still a sync.
  status = { ...status, SyncRunning: true, RunId: '2', RunKind: 'active' };
  assert.equal(resolvePendingRun(pendingRun, status, 4000), 'observed');
  pendingRun = null;
  await t.runner.kick();
  assert.deepEqual(t.seen.runs, ['add D:\\One']);
  assert.deepEqual(t.seen.checks, ['add D:\\One']);

  status = { ...status, SyncRunning: false, RunKind: 'finished' };
  const second = t.runner.kick();
  await settle();
  assert.deepEqual(t.seen.runs, ['add D:\\One', 'add D:\\Two']);
  t.end(DONE);
  await second;
});

test('a run that ended between two polls lets the list go on', LIMIT, async () => {
  const before = { Situation: 'ok', SyncRunning: false, RunId: '1', RunKind: 'finished', RunStamp: 'old' };
  let status = before;
  let pendingRun = startPendingRun(before, 1000);
  const t = rig({ hold: () => holdReason({ status, pendingRun, conversionPending: null, outside: false, quitting: false }) });
  put(t.queue, 'pause', 'D:\\A');
  await t.runner.kick();
  assert.deepEqual(t.seen.runs, []);

  status = { ...before, RunId: '2' };
  assert.equal(resolvePendingRun(pendingRun, status, 11000), 'observed');
  pendingRun = null;
  assert.equal(holdReason({ status, pendingRun, conversionPending: null, outside: false, quitting: false }), null);
  const pass = t.runner.kick();
  await settle();
  assert.deepEqual(t.seen.runs, ['pause D:\\A']);
  t.end(DONE);
  await pass;
});

test('a failed read during a sync holds the list and fails nothing', LIMIT, async () => {
  // Home keeps the last status it could read; the failed poll changes nothing in it.
  const status = { Situation: 'running', SyncRunning: true, RunId: '2', RunKind: 'active', RunStamp: 'now' };
  assert.equal(holdReason({ status, pendingRun: null, conversionPending: null, outside: false, quitting: false }), 'sync');
  const pending = startPendingRun({ RunId: '1', RunStamp: 'old' }, 1000);
  assert.equal(resolvePendingRun(pending, null, 4000), 'starting');
  assert.equal(holdReason({
    status: { Situation: 'ok', SyncRunning: false }, pendingRun: pending, conversionPending: null, outside: false, quitting: false
  }), 'sync');

  const t = rig({ hold: () => holdReason({ status, pendingRun: null, conversionPending: null, outside: false, quitting: false }) });
  put(t.queue, 'stop', 'D:\\A');
  await t.runner.kick();
  assert.deepEqual(t.seen.checks, []);
  assert.deepEqual(states(t.queue.items()), ['waiting']);
  assert.equal(t.queue.counts().failed, 0);
});

test('locked puts the item back in front', LIMIT, async () => {
  for (const kickAgain of [false, true]) {
    const t = rig();
    put(t.queue, 'pause', 'D:\\A');
    put(t.queue, 'stop', 'D:\\B');
    const pass = t.runner.kick();
    await settle();
    if (kickAgain) assert.equal(t.runner.kick(), pass, 'a kick during a pass is that pass');
    t.end({ result: 'locked' });
    await pass;
    await settle();
    assert.deepEqual(what(t.queue.items()), ['pause D:\\A', 'stop D:\\B']);
    assert.deepEqual(states(t.queue.items()), ['waiting', 'waiting']);
    assert.equal(t.queue.counts().failed, 0);
    assert.deepEqual(t.seen.runs, ['pause D:\\A'], 'no second try in the same pass');
    assert.equal(t.seen.locked, 1);

    const later = t.runner.kick();
    await settle();
    assert.deepEqual(t.seen.runs, ['pause D:\\A', 'pause D:\\A']);
    t.end(DONE);
    await settle();
    t.end(DONE);
    await later;
  }
});

test('a failed stop keeps the waiting remove from running', LIMIT, async () => {
  const t = rig();
  put(t.queue, 'stop', 'D:\\A');
  put(t.queue, 'forget', 'D:\\A');
  put(t.queue, 'pause', 'D:\\A\\Inner');
  put(t.queue, 'pause', 'D:\\B');
  const pass = t.runner.kick();
  await settle();
  t.end({ result: 'failed', text: 'That folder could not be stopped.' });
  await settle();
  assert.deepEqual(t.seen.runs, ['stop D:\\A', 'pause D:\\B']);
  assert.deepEqual(t.seen.checks, ['stop D:\\A', 'pause D:\\B']);
  t.end(DONE);
  await pass;

  const left = t.queue.items();
  assert.deepEqual(what(left).sort(), ['forget D:\\A', 'pause D:\\A\\Inner', 'stop D:\\A']);
  assert.deepEqual(states(left), ['failed', 'failed', 'failed']);
  const text = kind => left.find(i => i.kind === kind).text;
  assert.equal(text('stop'), 'That folder could not be stopped.');
  assert.equal(text('forget'), NOT_RUN);
  assert.equal(text('pause'), NOT_RUN);
  assert.equal(t.queue.counts().failed, 3);
  assert.equal(t.queue.busy(), false);
});

test('not run reaches folders around the failed one and is not passed on', LIMIT, async () => {
  const t = rig();
  put(t.queue, 'stop', 'D:\\P\\Child');
  put(t.queue, 'pause', 'D:\\P');
  put(t.queue, 'pause', 'D:\\P\\Other');
  const pass = t.runner.kick();
  await settle();
  t.end({ result: 'failed', text: 'No.' });
  await settle();
  assert.deepEqual(t.seen.runs, ['stop D:\\P\\Child', 'pause D:\\P\\Other']);
  t.end(DONE);
  await pass;
  assert.equal(t.queue.items().find(i => i.path === 'D:\\P').text, NOT_RUN);
});

test('a check or a run that fails or throws leaves a failed line and the list goes on', LIMIT, async () => {
  const t = rig({
    check: async item => {
      if (item.path === 'D:\\Changed') return CHANGED;
      if (item.path === 'D:\\Broken') throw new Error('boom');
      return null;
    }
  });
  for (const path of ['D:\\Changed', 'D:\\Broken', 'D:\\Throws', 'D:\\Fine']) put(t.queue, 'pause', path);
  const pass = t.runner.kick();
  await settle();
  assert.deepEqual(t.seen.runs, ['pause D:\\Throws']);
  t.open.shift().reject(new Error('boom'));
  await settle();
  assert.deepEqual(t.seen.runs, ['pause D:\\Throws', 'pause D:\\Fine']);
  t.end(DONE);
  await pass;
  assert.deepEqual(t.queue.items().map(i => [i.path, i.state, i.text]).sort(), [
    ['D:\\Broken', 'failed', NOT_CHECKED],
    ['D:\\Changed', 'failed', CHANGED],
    ['D:\\Throws', 'failed', "That change couldn't be done. Try again."]
  ]);
});

test('an item removed during its check is not run', LIMIT, async () => {
  const ways = {
    remove: (queue, id) => assert.equal(queue.remove(id), true),
    'the opposite action': queue => assert.equal(put(queue, 'resume', 'D:\\A').result, 'cancelled'),
    cancelWaiting: queue => queue.cancelWaiting(),
    quit: queue => queue.quit()
  };
  for (const [how, takeAway] of Object.entries(ways)) {
    let checked;
    const t = rig({
      check: item => item.path === 'D:\\A' ? new Promise(resolve => { checked = resolve; }) : Promise.resolve(null)
    });
    const { item } = put(t.queue, 'pause', 'D:\\A');
    put(t.queue, 'pause', 'D:\\B');
    const pass = t.runner.kick();
    await settle();
    takeAway(t.queue, item.id);
    checked(null);
    await settle();
    const rest = how === 'remove' || how === 'the opposite action' ? ['pause D:\\B'] : [];
    assert.deepEqual(t.seen.runs, rest, how);
    if (rest.length) t.end(DONE);
    await pass;
    assert.deepEqual(t.queue.items(), [], how);
  }
});

test('related folders are found by whole path parts', () => {
  assert.equal(related('D:\\Photos', 'd:\\photos\\'), true);
  assert.equal(related('D:\\Photos', 'D:\\Photos\\2025'), true);
  assert.equal(related('D:\\Photos\\2025', 'D:\\Photos'), true);
  assert.equal(related('D:\\Photos', 'D:\\Photos2'), false);
  assert.equal(related('D:\\Photos2', 'D:\\Photos'), false);
  assert.equal(related('D:\\Photos\\2025', 'D:\\Photos\\2026'), false);

  const queue = createQueue();
  put(queue, 'stop', 'D:\\Photos');
  put(queue, 'pause', 'D:\\Photos2');
  runOne(queue, { result: 'failed', text: 'No.' });
  assert.equal(queue.next().path, 'D:\\Photos2', 'a look-alike path is not held back');
});

test('the opposite cancels only the latest waiting item', () => {
  const after = (...steps) => {
    const queue = createQueue();
    const results = steps.map(([kind, path = 'D:\\A', over]) => put(queue, kind, path, over).result);
    return { queue, last: results.at(-1), left: what(queue.items()) };
  };
  const pairs = [['pause', 'resume'], ['resume', 'pause'], ['stop', 'start'], ['start', 'stop'], ['stopInside', 'start']];
  for (const [first, second] of pairs) {
    const got = after([first], [second]);
    assert.equal(got.last, 'cancelled', first + ' then ' + second);
    assert.deepEqual(got.left, [], first + ' then ' + second);
  }

  const del = ['stop', 'D:\\A', { deleteRemote: true }];
  assert.equal(after(del, ['start']).last, 'added', 'a stop that deletes is never cancelled');
  assert.equal(after(['start'], del).last, 'added', 'a stop that deletes cancels nothing');

  assert.equal(after(['stop'], ['pause', 'D:\\A\\In'], ['start']).last, 'added', 'a waiting item inside');
  assert.equal(after(['pause', 'D:\\P'], ['pause', 'D:\\P\\A'], ['resume', 'D:\\P\\A']).last, 'added', 'a waiting item around');
  assert.equal(after(['pause'], ['pause', 'D:\\B'], ['resume']).last, 'cancelled', 'an unrelated item does not matter');

  const covered = after(['pause'], ['stop'], ['resume']);
  assert.equal(covered.last, 'added', 'the pause is not the latest for that folder');
  assert.deepEqual(covered.left, ['pause D:\\A', 'stop D:\\A', 'resume D:\\A']);

  assert.equal(after(['stop'], ['startAll']).last, 'added');
  assert.equal(after(['startAll'], ['stop']).last, 'added');

  const running = createQueue();
  running.begin(put(running, 'pause', 'D:\\A').item.id);
  assert.equal(put(running, 'resume', 'D:\\A').result, 'added', 'a running item is not cancelled');
  assert.deepEqual(states(running.items()), ['running', 'waiting']);

  // The same rule, as a subfolder's menu asks it.
  const sub = { private: null, setUp: false };
  const inside = createQueue();
  assert.equal(inside.waitingStopInside('D:\\P\\Sub'), null);
  const { item } = put(inside, 'stopInside', 'D:\\P\\Sub', sub);
  assert.equal(inside.waitingStopInside('d:\\p\\sub\\').id, item.id);
  assert.equal(inside.canCancelStopInside('D:\\P\\Sub'), true);
  put(inside, 'sync', 'D:\\P\\Sub\\Deep', sub);
  assert.equal(inside.canCancelStopInside('D:\\P\\Sub'), false);
  inside.begin(item.id);
  assert.equal(inside.waitingStopInside('D:\\P\\Sub'), null, 'it runs: no longer waiting');
});

test('the same action is not added twice', () => {
  const queue = createQueue();
  assert.equal(queue.alreadyText('pause', 'D:\\Music'), null);
  const first = put(queue, 'pause', 'D:\\Music');
  assert.equal(first.result, 'added');
  assert.equal(first.text, '');
  const waiting = 'Pause syncing is already waiting for Music.';
  assert.equal(queue.alreadyText('pause', 'D:\\Music'), waiting);
  assert.equal(queue.alreadyText('resume', 'D:\\Music'), null);
  assert.equal(queue.alreadyText('pause', 'D:\\Other'), null);
  const before = structuredClone(queue.items());
  const again = put(queue, 'pause', 'D:\\Music');
  assert.equal(again.result, 'duplicate');
  assert.equal(again.text, waiting);
  assert.deepEqual(queue.items(), before);

  queue.begin(first.item.id);
  const running = 'Pause syncing is already running for Music.';
  assert.equal(put(queue, 'pause', 'D:\\Music').text, running);
  assert.equal(queue.alreadyText('pause', 'D:\\Music'), running);
  assert.equal(queue.items().length, 1);

  const adds = createQueue();
  const added = adds.add(addRequest('D:\\Scans'));
  assert.equal(adds.alreadyText('add', 'D:\\Scans'), 'D:\\Scans is already waiting to be added.');
  assert.equal(adds.add(addRequest('D:\\Scans')).text, 'D:\\Scans is already waiting to be added.');
  adds.begin(added.item.id);
  assert.equal(adds.add(addRequest('D:\\Scans')).text, 'D:\\Scans is already being added.');
  assert.equal(adds.items().length, 1);

  // The two kinds of stop are one action.
  for (const [one, two] of [['stop', 'stop'], ['stop', 'stopInside'], ['stopInside', 'stop']]) {
    const stops = createQueue();
    put(stops, one, 'D:\\A');
    assert.equal(put(stops, two, 'D:\\A', { deleteRemote: true }).result, 'duplicate', one + ' then ' + two);
    assert.equal(stops.items().length, 1);
  }
});

const row = (Local, over = {}) => ({
  Name: leaf(Local), Local, Private: false, Paused: false, Stopped: false, OwnStopped: false, StoppedBy: null,
  StoppedInside: 0, TopLevel: true, ...over
});
const STOPPED = { Stopped: true, OwnStopped: true };
const inner = { TopLevel: false };

test('expected rows after stop, start, pause, resume and remove', () => {
  const P = 'D:\\P', A = 'D:\\P\\A', B = 'D:\\P\\B';
  const facts = (rows, ...fields) => [P, A, B].map(path => {
    const r = rows.find(x => x.Local === path);
    return fields.map(f => r[f]);
  });
  const STOP_FACTS = ['OwnStopped', 'Stopped', 'StoppedBy', 'StoppedInside', 'TopLevel'];
  const expected = (rows, queue) => {
    const was = structuredClone(rows);
    const out = queue.expectedRows(rows);
    assert.deepEqual(rows, was, 'the rows given are unchanged');
    return out;
  };
  const of = (...kinds) => {
    const queue = createQueue();
    for (const kind of kinds) put(queue, kind, P);
    return queue;
  };

  const oneStopped = [row(P, { StoppedInside: 1 }), row(A, { ...inner, ...STOPPED }), row(B, inner)];
  assert.deepEqual(facts(expected(oneStopped, of('stop')), ...STOP_FACTS), [
    [true, true, null, 2, true],
    [true, true, P, 0, false],
    [true, true, P, 0, false]
  ]);

  const allStopped = [
    row(P, { ...STOPPED, StoppedInside: 2 }), row(A, { ...inner, ...STOPPED, StoppedBy: P }),
    row(B, { ...inner, ...STOPPED, StoppedBy: P })
  ];
  assert.deepEqual(facts(expected(allStopped, of('start')), ...STOP_FACTS), [
    [false, false, null, 2, true],
    [true, true, null, 0, false],
    [true, true, null, 0, false]
  ]);
  assert.deepEqual(facts(expected(allStopped, of('startAll')), ...STOP_FACTS), [
    [false, false, null, 0, true],
    [false, false, null, 0, false],
    [false, false, null, 0, false]
  ]);

  const onePaused = [row(P), row(A, { ...inner, Paused: true }), row(B, inner)];
  assert.deepEqual(facts(expected(onePaused, of('pause')), 'Paused'), [[true], [true], [true]]);
  // A pause that runs, then a resume that waits: the folders inside go back to what the status said.
  const both = of('pause');
  both.begin(both.next().id);
  put(both, 'resume', P);
  assert.deepEqual(facts(expected(onePaused, both), 'Paused'), [[false], [true], [false]]);

  const removed = expected(allStopped, of('forget'));
  assert.equal(removed.find(r => r.Local === P).Removing, true);
  assert.deepEqual(facts(removed, 'Stopped', 'StoppedBy', 'TopLevel').slice(1), [[true, null, true], [true, null, true]]);
  assert.equal(removed.length, 3, 'the row stays');

  // The running item first, then the waiting ones.
  const chain = of('stop');
  chain.begin(chain.next().id);
  put(chain, 'startAll', P);
  assert.deepEqual(facts(expected(oneStopped, chain), 'Stopped'), [[false], [false], [false]]);
});

test('quit keeps only the running item', () => {
  const queue = createQueue();
  for (const path of ['D:\\A', 'D:\\B', 'D:\\C', 'D:\\D', 'D:\\E', 'D:\\F']) put(queue, 'pause', path);
  runOne(queue, DONE);
  runOne(queue, { result: 'done', warning: 'Saved, but not synced.' });
  runOne(queue, { result: 'failed', text: 'No.' });
  const running = queue.next();
  queue.begin(running.id);
  assert.deepEqual(queue.counts(), { running: 1, waiting: 2, failed: 1, warning: 1 });

  queue.quit();
  assert.deepEqual(what(queue.items()), ['pause D:\\D']);
  assert.deepEqual(queue.counts(), { running: 1, waiting: 0, failed: 0, warning: 0 });
  queue.finish(running.id, DONE);
  assert.equal(queue.takeMade(), 1, 'only what ended after the quit');
});

test('made is told once, after the last item', () => {
  const queue = createQueue();
  put(queue, 'pause', 'D:\\A');
  put(queue, 'pause', 'D:\\B');
  assert.equal(queue.takeMade(), null);
  runOne(queue, DONE);
  assert.equal(queue.takeMade(), null, 'one still waits');
  const last = queue.next();
  queue.begin(last.id);
  assert.equal(queue.takeMade(), null, 'one still runs');
  queue.finish(last.id, DONE);
  assert.equal(queue.takeMade(), 2);
  assert.equal(queue.takeMade(), null);

  put(queue, 'pause', 'D:\\C');
  put(queue, 'pause', 'D:\\D');
  put(queue, 'pause', 'D:\\E');
  runOne(queue, DONE);
  const preview = 'Preview: Would pause D. Nothing was changed.';
  runOne(queue, { result: 'done', preview: true, warning: preview });
  runOne(queue, { result: 'done', warning: 'Saved, but not synced.' });
  assert.equal(queue.takeMade(), 2, 'a preview changed nothing');
  assert.deepEqual(queue.items().map(i => [i.path, i.text]).sort(), [['D:\\D', preview], ['D:\\E', 'Saved, but not synced.']]);
  assert.equal(queue.items().find(i => i.path === 'D:\\E').state, 'warning');
  assert.equal(queue.busy(), false);

  // A dropped action leaves no line and is not counted; a line is dismissed with remove.
  for (const item of queue.items()) assert.equal(queue.remove(item.id), true);
  put(queue, 'pause', 'D:\\F');
  put(queue, 'pause', 'D:\\G');
  runOne(queue, { result: 'dropped' });
  assert.deepEqual(what(queue.items()), ['pause D:\\G']);
  const running = queue.next();
  queue.begin(running.id);
  assert.equal(queue.remove(running.id), false, 'a running item cannot be removed');
  queue.finish(running.id, DONE);
  assert.equal(queue.takeMade(), 1);
});

test('an add is compared by case, matches and folders inside', () => {
  const inside = [{ path: 'D:\\Docs\\In', kind: 'synced', name: 'In', state: 'syncing' }];
  const answer = {
    case: 'new', path: 'D:\\Docs', kind: 'synced', marker: null, configured: null, pikpak: null,
    insideByKind: { synced: inside, encrypted: inside }, insideComplete: true, warning: null
  };
  const was = addBasis(answer, 'synced');
  assert.deepEqual(structuredClone(was), was, 'plain data');
  const now = (over, basis = was) => compareBasis(basis, addBasis({ ...structuredClone(answer), ...over }, 'synced'));
  const withInside = list => ({ insideByKind: { synced: list, encrypted: list } });
  assert.equal(now({}), null);

  assert.equal(now({ case: 'reconnect', pikpak: { name: 'Docs', matches: true } }), CHANGED);

  const old = { name: 'Old', private: false, path: 'D:\\Old', exists: true, stopped: false };
  const copy = addBasis({ ...answer, case: 'copy', configured: old }, 'synced');
  assert.equal(now({ case: 'copy', configured: old }, copy), null);
  assert.equal(now({ case: 'copy', configured: { ...old, name: 'Other', path: 'D:\\Other' } }, copy), CHANGED);
  assert.equal(now({ case: 'moved', configured: { ...old, exists: false } }, copy), CHANGED);

  const match = { name: 'Docs', matches: true, id: 'x' };
  const reconnect = addBasis({ ...answer, case: 'reconnect', pikpak: match }, 'synced');
  assert.equal(now({ case: 'reconnect', pikpak: match }, reconnect), null);
  assert.equal(now({ case: 'reconnect', pikpak: { ...match, matches: false } }, reconnect), CHANGED);
  assert.equal(now({ case: 'reconnect', pikpak: { ...match, name: 'Docs 2' } }, reconnect), CHANGED);

  assert.equal(now(withInside([])), CHANGED);
  assert.equal(now(withInside([...inside, { ...inside[0], path: 'D:\\Docs\\New', name: 'New' }])), CHANGED);
  assert.equal(now(withInside([{ ...inside[0], path: 'D:\\Docs\\Elsewhere' }])), CHANGED);
  assert.equal(now(withInside([{ ...inside[0], kind: 'encrypted' }])), CHANGED);
  for (const state of ['paused', 'stopped']) assert.equal(now(withInside([{ ...inside[0], state }])), null, state);

  const warning = "PikPak couldn't be checked for an earlier copy of this folder.";
  assert.equal(now({ warning }), NOT_CHECKED);
  assert.equal(now({ warning }, addBasis({ ...answer, warning }, 'synced')), null);
});

test('delete again goes away once the folder is started or removed', () => {
  const path = 'D:\\Old docs';
  const rows = [row(path, STOPPED)];
  const queue = createQueue();
  put(queue, 'stop', path, { deleteRemote: true });
  runOne(queue, { result: 'failed', text: "Stopped. The PikPak copy couldn't be deleted.", detail: 'No connection.', again: true });
  const [failed] = queue.items();
  assert.equal(failed.state, 'failed');
  assert.equal(failed.detail, 'No connection.');
  assert.equal(failed.again, true);
  const offered = (list = rows) => canDeleteAgain(failed, queue.expectedRows(list));

  assert.equal(offered(), true);
  assert.equal(offered([]), false, 'the folder is not listed');
  assert.equal(offered([row(path)]), false, 'the folder syncs again');

  const start = put(queue, 'start', path).item;
  assert.equal(offered(), false, 'a start waits');
  queue.remove(start.id);
  assert.equal(offered(), true);

  const forget = put(queue, 'forget', path).item;
  assert.equal(offered(), false, 'a remove waits');
  queue.remove(forget.id);

  const running = put(queue, 'start', path).item;
  queue.begin(running.id);
  assert.equal(offered(), false, 'a start runs');

  const plain = createQueue();
  put(plain, 'stop', path);
  runOne(plain, { result: 'failed', text: 'No.' });
  assert.equal(canDeleteAgain(plain.items()[0], plain.expectedRows(rows)), false, 'an ordinary failure');
});

test('texts', () => {
  const table = [
    ['add', {}, 'Add folder', 'Adding…', null, 'Added.'],
    ['pause', {}, 'Pause syncing', 'Pausing…', 'Pause waiting', 'Paused.'],
    ['resume', {}, 'Resume', 'Resuming…', 'Resume waiting', 'Resumed.'],
    ['stop', {}, 'Stop sync', 'Stopping…', 'Stop waiting', 'Stopped.'],
    ['stopInside', {}, 'Stop sync', 'Stopping…', 'Stop waiting', 'Stopped.'],
    ['stop', { deleteRemote: true }, 'Stop sync and delete from PikPak', 'Deleting the PikPak copy…', 'Stop waiting', 'Stopped.'],
    ['start', {}, 'Start sync', 'Starting…', 'Start waiting', 'Started.'],
    ['startAll', {}, 'Start sync for all subfolders', 'Starting…', 'Start waiting', 'Started.'],
    ['forget', {}, 'Remove from list', 'Removing…', 'Remove waiting', 'Removed from the list.'],
    ['sync', {}, 'Sync this folder', 'Starting the sync…', 'Sync waiting', 'Sync requested.'],
    ['deleteRemote', {}, 'Delete the PikPak copy', 'Deleting the PikPak copy…', 'Delete waiting', 'Deleted.']
  ];
  for (const [kind, over, label, running, note, done] of table) {
    const queue = createQueue();
    const { item } = queue.add(kind === 'add' ? addRequest('D:\\A') : request(kind, 'D:\\A', over));
    assert.deepEqual([labelOf(item), runningText(item), queue.note('D:\\A'), doneText(item)],
      [label, running, note, done], kind + JSON.stringify(over));
  }

  const notes = createQueue();
  assert.equal(notes.note('D:\\A'), null);
  put(notes, 'pause', 'D:\\A');
  put(notes, 'stop', 'D:\\A');
  assert.equal(notes.note('D:\\A'), 'Stop waiting', 'the latest waiting item');

  assert.equal(headingText({ running: 1, waiting: 3, failed: 0, warning: 0 }), 'Folder changes: 1 running, 3 waiting');
  assert.equal(headingText({ running: 0, waiting: 3, failed: 1, warning: 0 }), 'Folder changes: 3 waiting');
  assert.equal(headingText({ running: 1, waiting: 0, failed: 0, warning: 0 }), 'Folder changes: 1 running');
  assert.equal(headingText({ running: 0, waiting: 0, failed: 2, warning: 1 }), 'Folder changes');
  assert.equal(madeText(1), '1 folder change made.');
  assert.equal(madeText(4), '4 folder changes made.');
  assert.equal(CHANGED, 'This folder has changed since you chose this.');
  assert.equal(NOT_CHECKED, "The folder couldn't be checked.");
  assert.equal(NOT_RUN, 'Not run: an earlier change failed.');
  assert.equal(LIST_BUSY, 'Waiting for your folder changes to finish.');
});

test('why the list holds, the first reason first', () => {
  const calm = { status: { Situation: 'ok', SyncRunning: false }, pendingRun: null, conversionPending: null, outside: false, quitting: false };
  const why = over => holdReason({ ...calm, ...over });
  const syncing = { status: { Situation: 'ok', SyncRunning: true } };
  const conversion = { conversionPending: { stamp: 'a', expires: 1 } };
  assert.equal(why({}), null);
  assert.equal(why(syncing), 'sync');
  assert.equal(why({ status: { Situation: 'running' } }), 'sync');
  assert.equal(why({ pendingRun: { expires: 1 } }), 'sync');
  assert.equal(why(conversion), 'conversion');
  assert.equal(why({ status: { Situation: 'ok', ConversionActive: true } }), 'conversion');
  assert.equal(why({ ...conversion, ...syncing }), 'sync');
  assert.equal(why({ ...syncing, outside: true }), 'outside');
  assert.equal(why({ ...syncing, outside: true, quitting: true }), 'quitting');
});
