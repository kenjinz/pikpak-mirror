// The listed folder actions of gui/ui/folders.js: a click asks and adds to the list; checkAction looks again before
// an item runs; runAction makes its calls and says how it ended. Fake Tauri bridge and hooks; nothing real is run.
// Run: node --test
import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  initFolderBoxes, syncFolder, pauseFolder, stopFolder, stopInsideFolder, startFolder, forgetFolder, deleteAgain,
  addFolder, addEncryptedFolder, locateFolder, checkAction, runAction
} from '../../gui/ui/folders.js';
import { CHANGED, NOT_CHECKED } from '../../gui/ui/action-queue.js';

const DOCS = 'D:\\Docs';
const leaf = path => path.split('\\').filter(Boolean).pop();
const row = (Local, over = {}) => ({
  Name: leaf(Local), Local, Private: false, Stopped: false, OwnStopped: false, Paused: false, ...over
});
const item = (kind, over = {}) => ({
  id: 1, state: 'running', kind, name: 'Docs', private: false, path: DOCS, setUp: true, ...over
});
const addItem = () => item('add', {
  name: DOCS, setUp: false,
  add: { args: { path: DOCS, encrypted: false }, explicit: false, identifyEncrypted: false, basis: {} }
});
const ok = (data = {}, warning) => ({ ok: true, data, warning });
const fail = (code, message) => ({ ok: false, error: { code, message } });
const timesOut = () => { throw 'internal: timed out'; };
// Calls that only read, or follow a change by themselves: not listed in env.events.
const QUIET = ['backup.push', 'folders.identify', 'private.review', 'folders.size', 'config.get'];

/** env's fields are read at the time of each call, so a test may change them as it goes. */
function setup(t, over = {}) {
  const env = {
    picked: DOCS, rows: [], status: undefined, answers: {}, confirm: true, tick: false, choices: [], outside: null,
    adding: null, launch: { started: true }, synced: { started: true }, epoch: 3,
    events: [], invokes: [], boxes: [], requests: [], busy: false, ...over
  };
  class Element {
    children = [];
    append(...kids) { this.children.push(...kids); }
    replaceChildren(...kids) { this.children = kids; }
    setAttribute(key, value) { this[key] = key === 'checked' ? true : value; }
    addEventListener() {}
  }
  const all = nodes => nodes.filter(n => n instanceof Element).flatMap(n => [n, ...all(n.children)]);
  env.msg = new Element();
  env.homeMsg = new Element();
  t.mock.method(globalThis, 'setTimeout', () => 0);
  t.mock.method(console, 'error', () => {});
  globalThis.Node = Element;
  globalThis.document = {
    createElement: () => new Element(),
    getElementById: id => ({ foldersMsg: env.msg, homeMsg: env.homeMsg })[id] || null
  };
  globalThis.window = {
    __TAURI__: {
      dialog: { open: async () => env.picked },
      core: { invoke: async (cmd, payload) => {
        assert.equal(cmd, 'gui_action');
        env.invokes.push(payload);
        const { action, args } = payload;
        if (!QUIET.includes(action)) env.events.push([action, args]);
        const answer = env.answers[action] ?? ok();
        return typeof answer === 'function' ? answer(args) : answer;
      } }
    }
  };
  t.after(() => {
    delete globalThis.Node;
    delete globalThis.document;
    delete globalThis.window;
  });
  const box = (kind, b) => env.boxes.push({ kind, title: b.title, busy: env.busy, msg: env.msg.textContent || '' });
  initFolderBoxes({
    confirmBox: async b => {
      box('confirm', b);
      if (env.tick) for (const e of all(b.body)) if (e.type === 'checkbox') e.checked = true;
      return env.confirm;
    },
    chooseBox: async b => { box('choose', b); return env.choices.shift() ?? null; },
    rows: () => env.rows,
    expectedRows: () => env.rows,
    isBusy: () => env.busy,
    setBusy: value => { env.busy = value; },
    refresh: async () => { env.events.push(['refresh']); },
    refreshSoon: () => {},
    reveal: at => { env.events.push(['reveal', at]); },
    startTargetedSync: async keys => { env.events.push(['sync.startTargets', keys]); return env.launch; },
    outsideWhy: () => env.outside,
    alreadyAdding: () => env.adding,
    enqueue: request => { env.requests.push(request); },
    freshStatus: async () => (env.status !== undefined ? env.status : { Situation: 'ok', Folders: env.rows }),
    startFolderSync: async path => {
      env.events.push(['startFolderSync', path]);
      if (env.synced instanceof Error || env.synced?.code) throw env.synced;
      return env.synced;
    },
    epoch: () => env.epoch
  });
  return env;
}

const pick = (request, ...keys) => Object.fromEntries(keys.map(k => [k, request[k]]));
const FOLDER = ['kind', 'name', 'private', 'path', 'setUp'];
const added = (kind, over = {}) => ({ kind, name: 'Docs', private: false, path: DOCS, setUp: true, ...over });

test('a confirmed stop is added with its choices and calls nothing', async t => {
  const env = setup(t, { rows: [row(DOCS)], tick: true });
  await stopFolder(env.rows[0]);
  assert.deepEqual(env.boxes.map(b => b.title), ['Stop syncing Docs?']);
  assert.equal(env.requests.length, 1);
  assert.deepEqual(pick(env.requests[0], ...FOLDER, 'deleteRemote'), added('stop', { deleteRemote: true }));
  assert.deepEqual(env.invokes, []);
  assert.ok(!env.msg.textContent && !env.homeMsg.textContent, 'no progress line');

  env.tick = false;
  await stopFolder(env.rows[0]);
  assert.ok(!env.requests[1].deleteRemote, 'not ticked, not deleted');

  env.confirm = false;
  env.tick = true;
  await stopFolder(env.rows[0]);
  assert.equal(env.requests.length, 2, 'a cancelled box adds nothing');
  assert.deepEqual(env.invokes, []);
});

test('pause, resume, start and sync are added without a box', async t => {
  const env = setup(t, { rows: [row(DOCS)], busy: true });
  const docs = env.rows[0];
  await pauseFolder(docs, true);
  await pauseFolder(docs, false);
  await startFolder(docs, false);
  await startFolder(docs, true);
  await syncFolder({ name: 'Docs', private: false, path: DOCS, setUp: true });
  await syncFolder({ name: 'In', private: null, path: DOCS + '\\In', setUp: false });
  assert.deepEqual(env.requests.map(r => pick(r, ...FOLDER)), [
    added('pause'), added('resume'), added('start'), added('startAll'), added('sync'),
    { kind: 'sync', name: 'In', private: null, path: DOCS + '\\In', setUp: false }
  ]);
  assert.deepEqual(env.boxes, []);
  assert.deepEqual(env.events, []);
  assert.deepEqual(env.invokes, []);
});

test('remove, stop inside and delete again are added', async t => {
  const env = setup(t, { rows: [row(DOCS, { Private: true })] });
  await forgetFolder(env.rows[0]);
  await stopInsideFolder({ name: 'In', path: DOCS + '\\In' }, { owner: env.rows[0], kind: 'encrypted' });
  await deleteAgain(item('stop', { private: true, deleteRemote: true, state: 'failed', again: true }));
  assert.deepEqual(env.boxes.map(b => b.title), ['Remove Docs from the list?', 'Stop syncing In?']);
  assert.deepEqual(pick(env.requests[0], ...FOLDER), added('forget', { private: true }));
  assert.deepEqual(pick(env.requests[1], 'kind', 'name', 'path', 'setUp'),
    { kind: 'stopInside', name: 'In', path: DOCS + '\\In', setUp: false });
  assert.deepEqual(pick(env.requests[2], 'kind', 'name', 'private', 'path'),
    { kind: 'deleteRemote', name: 'Docs', private: true, path: DOCS });
  assert.deepEqual(env.invokes, []);

  env.confirm = false;
  await forgetFolder(env.rows[0]);
  await stopInsideFolder({ name: 'In', path: DOCS + '\\In' }, { owner: env.rows[0], kind: 'encrypted' });
  assert.equal(env.requests.length, 3);
});

test('a row that changed name, kind or path fails as changed', async t => {
  const env = setup(t, { rows: [row(DOCS)] });
  assert.equal(await checkAction(item('pause')), null);
  for (const changed of [row(DOCS, { Name: 'Documents' }), row(DOCS, { Private: true }), row('E:\\Docs', { Name: 'Docs' })]) {
    env.rows = [changed];
    assert.equal(await checkAction(item('pause')), CHANGED, JSON.stringify(changed));
  }
  env.rows = [];
  assert.equal(await checkAction(item('stop')), CHANGED, 'not listed any more');
  // A subfolder that is not set up has no row to compare: the engine checks its path.
  assert.equal(await checkAction(item('stopInside', { private: null, setUp: false, path: DOCS + '\\In' })), null);
});

test('an unreadable status fails the check', async t => {
  const env = setup(t, { rows: [row(DOCS)], answers: { 'folders.identify': ok({ case: 'new', path: DOCS }) } });
  await addFolder();
  const items = [item('pause'), item('stopInside', { setUp: false }), env.requests[0]];
  for (const status of [null, { Situation: 'config-error', Folders: env.rows }]) {
    env.status = status;
    for (const one of items) assert.equal(await checkAction(one), NOT_CHECKED, one.kind + ' ' + JSON.stringify(status));
  }
});

test('an add is identified again with the same choice', async t => {
  const env = setup(t);
  const identified = [];
  let answer = ok({ case: 'new', path: DOCS, kind: 'synced' });
  env.answers['folders.identify'] = args => { identified.push(args); return answer; };
  for (const encrypted of [false, true]) {
    env.tick = encrypted;
    env.requests = [];
    answer = ok({ case: 'new', path: DOCS, kind: 'synced' });
    await addFolder();
    const [request] = env.requests;
    assert.deepEqual(pick(request, 'kind', 'name', 'path', 'setUp'), { kind: 'add', name: DOCS, path: DOCS, setUp: false });
    assert.deepEqual(request.add.args, { path: DOCS, encrypted });
    assert.equal(request.add.explicit, false);
    assert.equal(request.add.identifyEncrypted, encrypted);

    identified.length = 0;
    assert.equal(await checkAction(request), null);
    assert.deepEqual(identified, [{ path: DOCS, encrypted }]);

    answer = ok({ case: 'reconnect', path: DOCS, kind: 'synced', pikpak: { name: 'Docs', matches: true } });
    assert.equal(await checkAction(request), CHANGED);
    answer = ok({ case: 'new', path: DOCS, kind: 'synced' }, "PikPak couldn't be checked for an earlier copy of this folder.");
    assert.equal(await checkAction(request), NOT_CHECKED);
    answer = fail('not-found', "The folder D:\\Docs wasn't found.");
    assert.equal(await checkAction(request), NOT_CHECKED);
  }
});

test('the add check says so until the box opens', async t => {
  const env = setup(t);
  const lines = [];
  env.answers['folders.identify'] = () => { lines.push(env.msg.textContent); return ok({ case: 'new', path: DOCS }); };
  await addFolder();
  assert.deepEqual(lines, ['Checking the folder…']);
  assert.deepEqual(env.boxes.map(b => [b.title, b.msg, b.busy]), [['Add this folder?', '', false]]);
  assert.ok(!env.msg.textContent);
});

test('a folder already waiting to be added is said so', async t => {
  const env = setup(t, { adding: 'D:\\Docs is already waiting to be added.' });
  await addFolder();
  assert.equal(env.msg.textContent, 'D:\\Docs is already waiting to be added.');
  assert.equal(env.msg.className, 'msg problem');
  assert.deepEqual(env.boxes, []);
  assert.deepEqual(env.requests, []);
  assert.deepEqual(env.invokes, []);
});

test('an encrypted add that now lies in a syncing plain folder fails as changed', async t => {
  const inside = DOCS + '\\Secret';
  const env = setup(t, { picked: inside, answers: {
    'folders.identify': ok({ case: 'new', path: inside, kind: 'encrypted' }),
    'private.review': ok({ plainCopy: { found: false, verified: true } })
  } });
  await addEncryptedFolder(inside);
  const [request] = env.requests;
  assert.deepEqual(request.add.args, { path: inside, encrypted: true, reviewed: true });
  assert.equal(request.add.explicit, true);
  assert.equal(request.add.identifyEncrypted, true);
  assert.equal(await checkAction(request), null);

  env.rows = [row(DOCS)];
  assert.equal(await checkAction(request), CHANGED, 'a readable copy could be left behind');
  for (const over of [{ Stopped: true, OwnStopped: true }, { Paused: true }, { Private: true }]) {
    env.rows = [row(DOCS, over)];
    assert.equal(await checkAction(request), null, JSON.stringify(over));
  }

  // The same folder added with Home's standard Add is not held to that.
  env.rows = [];
  env.requests = [];
  env.answers['folders.identify'] = ok({ case: 'new', path: inside });
  await addFolder();
  env.rows = [row(DOCS)];
  assert.equal(await checkAction(env.requests[0]), null);
});

const CALLS = [
  ['pause', 'folders.pause', { name: 'Docs', private: false }, 'Paused.'],
  ['resume', 'folders.resume', { name: 'Docs', private: false }, 'Resumed.'],
  ['stop', 'folders.stop', { name: 'Docs', private: false }, 'Stopped.'],
  ['stopInside', 'folders.stopInside', { path: DOCS }, 'Stopped.'],
  ['start', 'folders.start', { name: 'Docs', private: false, all: false }, 'Started.'],
  ['startAll', 'folders.start', { name: 'Docs', private: false, all: true }, 'Started.'],
  ['forget', 'folders.forget', { name: 'Docs', private: false }, 'Removed from the list.'],
  ['add', 'folders.add', { path: DOCS, encrypted: false }, 'Added.'],
  ['deleteRemote', 'folders.deleteRemote', { name: 'Docs', private: false }, 'Deleted.']
];
const itemOf = kind => (kind === 'add' ? addItem()
  : item(kind, kind === 'stopInside' ? { private: null, setUp: false } : {}));

test('each kind makes its call and says how it ended', async t => {
  const env = setup(t, { rows: [row(DOCS)] });
  for (const [kind, action, args, done] of CALLS) {
    env.answers = {};
    env.events = [];
    let got = await runAction(itemOf(kind));
    assert.equal(got.result, 'done', kind);
    assert.ok(!got.warning && !got.preview, kind + ' needs no line');
    assert.equal(got.reveal, kind === 'add' ? DOCS : undefined, kind);
    assert.deepEqual(env.events.filter(e => e[0] !== 'refresh'), [[action, args]], kind);

    env.answers = { [action]: ok({}, 'Remote check was unavailable.') };
    got = await runAction(itemOf(kind));
    assert.equal(got.result, 'done', kind);
    assert.equal(got.warning, done + ' Remote check was unavailable.', kind);

    env.answers = { [action]: ok({ preview: ['Would do it.', 'Would tell.'] }) };
    env.events = [];
    got = await runAction(itemOf(kind));
    assert.equal(got.result, 'done', kind);
    assert.equal(got.preview, true, kind);
    assert.equal(got.warning, 'Preview: Would do it. Would tell. Nothing was changed.', kind);
    assert.deepEqual(env.events.map(e => e[0]), [action], kind + ': a preview launches nothing');

    if (kind === 'deleteRemote') continue;
    env.answers = { [action]: fail('internal', 'Folder is busy.') };
    got = await runAction(itemOf(kind));
    assert.deepEqual([got.result, got.text, !!got.again], ['failed', 'Folder is busy.', false], kind);
  }
  assert.deepEqual(env.boxes, [], 'running asks nothing');
});

test('sync this folder is a tracked launch, and queued counts as done', async t => {
  const env = setup(t);
  for (const synced of [{ started: true, scope: { name: 'Docs' } }, { queued: true, scope: { name: 'Docs' } }]) {
    env.synced = synced;
    env.events = [];
    const got = await runAction(item('sync'));
    assert.equal(got.result, 'done');
    assert.ok(!got.warning);
    assert.deepEqual(env.events, [['startFolderSync', DOCS]]);
  }
  assert.deepEqual(env.invokes, [], 'the hook makes the call');
  env.synced = { code: 'internal', message: "The folder sync couldn't start." };
  assert.deepEqual(pick(await runAction(item('sync')), 'result', 'text'),
    { result: 'failed', text: "The folder sync couldn't start." });
});

test('a stop whose delete failed offers delete again', async t => {
  const env = setup(t, { rows: [row(DOCS, { Stopped: true })], answers: {
    'folders.stop': ok({ remote: { error: 'PikPak said no.' } }, 'Remote check was unavailable.')
  } });
  const got = await runAction(item('stop', { deleteRemote: true }));
  assert.equal(got.result, 'failed');
  assert.equal(got.text, "Stopped. The PikPak copy couldn't be deleted.");
  assert.match(got.detail, /PikPak said no\./);
  assert.match(got.detail, /Remote check was unavailable\./);
  assert.equal(got.again, true);
  assert.deepEqual(env.events, [['folders.stop', { name: 'Docs', private: false, deleteRemote: true }]]);
  assert.deepEqual(env.boxes, []);

  for (const remote of [{ deleted: true }, { alreadyGone: true }]) {
    env.answers = { 'folders.stop': ok({ remote }) };
    const done = await runAction(item('stop', { deleteRemote: true }));
    assert.equal(done.result, 'done');
    assert.ok(!done.warning);
  }
});

test('a failed delete can be tried again', async t => {
  const env = setup(t, { answers: { 'folders.deleteRemote': fail('internal', 'No connection.') } });
  assert.deepEqual(pick(await runAction(item('deleteRemote')), 'result', 'text', 'detail', 'again'),
    { result: 'failed', text: "The PikPak copy couldn't be deleted.", detail: 'No connection.', again: true });
  env.answers = { 'folders.deleteRemote': timesOut };
  assert.deepEqual(pick(await runAction(item('deleteRemote')), 'result', 'text', 'again'),
    { result: 'failed', text: "Deleting the PikPak copy couldn't be confirmed.", again: true });
});

test('a stop with delete that timed out reads the status', async t => {
  const env = setup(t, { rows: [row(DOCS, { Stopped: true, OwnStopped: true })], answers: { 'folders.stop': timesOut } });
  const stopped = await runAction(item('stop', { deleteRemote: true }));
  assert.deepEqual(pick(stopped, 'result', 'text', 'again'),
    { result: 'failed', text: "Stopped. Deleting the PikPak copy couldn't be confirmed.", again: true });

  for (const status of [{ Situation: 'ok', Folders: [row(DOCS)] }, null]) {
    env.status = status;
    const got = await runAction(item('stop', { deleteRemote: true }));
    assert.equal(got.result, 'failed');
    assert.match(got.text, /taking longer than expected/);
    assert.ok(!got.again, 'an ordinary failure');
  }
  assert.equal(env.events.filter(e => e[0] === 'folders.stop').length, 3, 'nothing is retried by itself');
  assert.equal(env.events.filter(e => e[0] === 'folders.deleteRemote').length, 0);
});

test('remove that answers locked after the folder is gone is done', async t => {
  const message = 'A sync started. The folder was removed; its backup is updated later.';
  const env = setup(t, { rows: [], answers: { 'folders.forget': fail('locked', message) } });
  assert.deepEqual(pick(await runAction(item('forget')), 'result', 'warning'), { result: 'done', warning: message });
  env.rows = [row(DOCS, { Stopped: true })];
  assert.equal((await runAction(item('forget'))).result, 'locked');
  env.status = null;
  assert.deepEqual(pick(await runAction(item('forget')), 'result', 'text'), { result: 'failed', text: NOT_CHECKED });
});

test('remove that answers locked with a config-error status fails the check', async t => {
  const env = setup(t, { answers: { 'folders.forget': fail('locked', 'A sync started.') } });
  // Such a status lists nothing, or what it lists can't be trusted: it never says the folder is gone.
  for (const Folders of [[], [row(DOCS, { Stopped: true })]]) {
    env.status = { Situation: 'config-error', Folders };
    assert.deepEqual(pick(await runAction(item('forget')), 'result', 'text'), { result: 'failed', text: NOT_CHECKED });
  }
});

test('locked and quitting are not failures', async t => {
  const env = setup(t, { rows: [row(DOCS)] });
  for (const [code, result] of [['locked', 'locked'], ['quitting', 'dropped']]) {
    for (const [kind, action] of CALLS) {
      env.answers = { [action]: fail(code, 'Not now.') };
      env.events = [];
      assert.equal((await runAction(itemOf(kind))).result, result, kind + ' ' + code);
      assert.deepEqual(env.events.map(e => e[0]), [action], kind + ' ' + code + ': nothing else is done');
    }
    env.synced = { code, message: 'Not now.' };
    assert.equal((await runAction(item('sync'))).result, result, 'sync ' + code);
  }
});

test('a saved start whose sync is refused is done with a warning', async t => {
  const env = setup(t);
  const saved = (data, warning) => ok({ syncTargets: ['Docs'], ...data }, warning);
  const cases = [
    ['refused', saved(), { started: false, message: 'Syncing is paused. Turn it back on in Settings first.' },
      /Syncing is paused\./],
    ['deferred by the save', saved({ syncDeferred: [{ name: 'Docs', reason: "Syncs when 'Parent' is resumed." }] }),
      { started: true }, /Docs: Syncs when 'Parent' is resumed\./],
    ['deferred by the launch', saved(), { started: false, syncDeferred: [{ name: 'Docs', reason: 'Syncs tomorrow.' }] },
      /Docs: Syncs tomorrow\./],
    ['dropped', saved(), { started: true, dropped: [{ key: 'Docs', reason: 'The folder was removed.' }] },
      /Docs: The folder was removed\./],
    ['timed out', saved(), { started: false, uncertain: true, message: "PikPak Sync couldn't confirm that the sync started. Check the status." },
      /couldn't confirm that the sync started/]
  ];
  for (const [kind, action, done] of [['start', 'folders.start', 'Started. '], ['add', 'folders.add', 'Added. ']]) {
    for (const [name, answer, launch, want] of cases) {
      env.answers = { [action]: answer };
      env.launch = launch;
      env.events = [];
      const got = await runAction(itemOf(kind));
      assert.equal(got.result, 'done', name);
      assert.ok(got.warning.startsWith(done), name + ': ' + got.warning);
      assert.match(got.warning, want, name);
      assert.equal(got.reveal, kind === 'add' ? DOCS : undefined, name);
      assert.deepEqual(env.events.map(e => e[0]), [action, 'refresh', 'sync.startTargets'], name);
    }
  }
});

// The engine's refusal of a first sync while a sync runs: its last two sentences contradict each other.
const BUSY = 'PikPak Sync is busy right now: a sync is running, or PikPak is being reorganised.';
const AGAIN = 'Try again when it has finished.';
const NEXT_RUN = 'The folders will sync with the next run.';
const FIRST_SYNC_REFUSED = `${BUSY} ${AGAIN} ${NEXT_RUN}`;

test('a refused first sync that will run by itself does not say to try again', async t => {
  const env = setup(t, { answers: {
    'folders.add': ok({ syncTargets: ['Docs'] }), 'folders.start': ok({ syncTargets: ['Docs'] })
  } });
  const cases = [
    [FIRST_SYNC_REFUSED, `${BUSY} ${NEXT_RUN}`],
    // With only one of the two sentences, the message stays word for word.
    [`${BUSY} ${AGAIN}`, `${BUSY} ${AGAIN}`],
    [`Syncing is paused. ${NEXT_RUN}`, `Syncing is paused. ${NEXT_RUN}`]
  ];
  for (const [kind, done] of [['add', 'Added.'], ['start', 'Started.'], ['startAll', 'Started.']]) {
    for (const [message, want] of cases) {
      env.launch = { started: false, message };
      const got = await runAction(itemOf(kind));
      assert.deepEqual(pick(got, 'result', 'warning'), { result: 'done', warning: `${done} ${want}` }, `${kind}: ${message}`);
    }
  }
});

test('the line after Locate leaves out try again in the same way', async t => {
  const path = 'E:\\Docs';
  const env = setup(t, { rows: [row(DOCS)], picked: path, launch: { started: false, message: FIRST_SYNC_REFUSED }, answers: {
    'folders.locateReview': ok({ match: 'same', oldPath: DOCS }), 'folders.locate': ok({ syncTargets: ['Docs'] })
  } });
  await locateFolder(env.rows[0]);
  assert.equal(env.msg.textContent, `Docs now uses ${path}. ${BUSY} ${NEXT_RUN}`);
});

test('moved and same-ID adds wait for the list', async t => {
  const env = setup(t);
  const configured = { name: 'Old', private: false, path: 'D:\\Old' };
  const rest = ' Add it again when nothing is waiting and no sync is running.';
  for (const [identified, text, title] of [
    [{ case: 'moved', configured: { ...configured, exists: false } }, "D:\\Docs looks like 'Old', which has moved." + rest,
      'Same folder, moved?'],
    [{ case: 'copy', configured: { ...configured, exists: true } }, "D:\\Docs has the same ID as 'Old'." + rest,
      'Two folders have the same ID']
  ]) {
    env.answers = { 'folders.identify': ok({ path: DOCS, ...identified }) };
    env.boxes = [];
    for (const why of ['Waiting for your folder changes to finish.', 'A sync is running. Try again when it has finished.']) {
      env.outside = why;
      await addFolder();
      assert.equal(env.msg.textContent, text);
      assert.equal(env.msg.className, 'msg problem');
    }
    assert.deepEqual(env.boxes, []);

    env.outside = null;
    await addFolder();
    assert.deepEqual(env.boxes.map(b => [b.title, b.busy]), [[title, true]], 'today\'s box, holding the config lock');
    assert.equal(env.busy, false);
  }
  assert.deepEqual(env.requests, []);
  assert.deepEqual(env.events, []);
});

test('every call carries the page\'s epoch', async t => {
  // 0 is an epoch like any other: the first one.
  const env = setup(t, { rows: [row(DOCS)], epoch: 0 });
  for (const [kind] of CALLS) await runAction(itemOf(kind));
  const listed = env.invokes.filter(p => p.action !== 'backup.push');
  assert.equal(listed.length, CALLS.length);
  for (const payload of listed) assert.equal(payload.epoch, 0, payload.action);

  env.epoch = 7;
  env.invokes = [];
  await runAction(item('stop', { deleteRemote: true }));
  assert.equal(env.invokes.find(p => p.action === 'folders.stop').epoch, 7);

  const outside = env.invokes.filter(p => p.action === 'backup.push');
  assert.ok(outside.length, 'the backup follows a change');
  env.invokes = [];
  env.answers = {
    'folders.identify': ok({ case: 'new', path: DOCS }),
    'folders.locateReview': ok({ match: 'other', otherName: 'Else' })
  };
  await addFolder();
  await locateFolder(env.rows[0]);
  assert.deepEqual([...new Set(env.invokes.map(p => p.action))].sort(),
    ['folders.identify', 'folders.locateReview', 'folders.size']);
  for (const payload of [...outside, ...env.invokes]) assert.ok(!('epoch' in payload), payload.action);

  env.epoch = undefined;
  env.invokes = [];
  await runAction(item('pause'));
  assert.ok(!('epoch' in env.invokes[0]), 'no epoch when the page has none');
});
