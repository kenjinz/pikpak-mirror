import { test } from 'node:test';
import assert from 'node:assert/strict';
import { addFolder, initFolderBoxes, locateFolder, runAction, startFolder } from '../../gui/ui/folders.js';

const path = 'D:\\Docs';

function setup(t, { save = { ok: true, data: { syncTargets: ['Docs'] } }, launch = { started: true }, launchError, refreshError,
  confirm = true, encrypted = false, identified = {}, choices = [], keeper = 'a',
  locate = { ok: true, data: { saved: true } }, review = { match: 'same', oldPath: 'D:\\Old', nested: [] }, reveal = false } = {}) {
  class Element {
    children = [];
    append(child) { this.children.push(child); }
    replaceChildren(...children) { this.children = children; }
    setAttribute(key, value) { this[key] = key === 'checked' ? true : value; }
    addEventListener() {}
  }
  const msg = new Element();
  const calls = [];
  const requests = [];
  const launchedBusy = [];   // whether the config lock was held at each launch
  t.mock.method(globalThis, 'setTimeout', () => 0);
  globalThis.Node = Element;
  globalThis.document = {
    createElement: () => new Element(),
    getElementById: id => id === 'foldersMsg' ? msg : null
  };
  globalThis.window = {
    __TAURI__: {
      dialog: { open: async () => path },
      core: { invoke: async (_cmd, { action, args }) => {
        if (action === 'folders.start' || action === 'folders.add') {
          calls.push([action, args]);
          return save;
        }
        if (action === 'folders.locate') {
          calls.push([action, args]);
          return locate;
        }
        if (action === 'folders.locateReview') {
          calls.push([action, args]);
          return { ok: true, data: review };
        }
        if (action === 'folders.identify') return { ok: true, data: { case: 'new', path, ...identified } };
        return { ok: true };
      } }
    }
  };
  t.after(() => {
    delete globalThis.Node;
    delete globalThis.document;
    delete globalThis.window;
  });
  let busy = false;
  initFolderBoxes({
    enqueue: request => { requests.push(request); },
    outsideWhy: () => null,
    alreadyAdding: () => null,
    freshStatus: async () => ({ Situation: 'ok', Folders: [] }),
    expectedRows: () => [],
    rows: () => [],
    epoch: () => 1,
    ...(reveal ? { reveal: at => { calls.push(['reveal', at]); } } : {}),
    isBusy: () => busy,
    setBusy: value => { busy = value; },
    refresh: async () => {
      calls.push(['refresh']);
      if (refreshError) throw refreshError;
    },
    startSync: async () => { calls.push(['sync.start']); return launch; },
    startTargetedSync: async keys => {
      launchedBusy.push(busy);
      calls.push(['sync.startTargets', keys]);
      if (launchError) throw launchError;
      return launch;
    },
    confirmBox: async ({ body }) => {
      const checkbox = body.flatMap(element => element?.children || []).find(element => element.id === 'addEncrypted');
      if (checkbox) checkbox.checked = encrypted;
      const radios = body.flatMap(element => element?.children || []).filter(element => element.name === 'keepsId');
      for (const radio of radios) radio.checked = radio.value === keeper;
      return confirm;
    },
    chooseBox: async () => choices.shift()
  });
  /** Clicks Add folder; when that adds an item to the list, runs it. Resolves its outcome, or null. */
  const add = async () => {
    await addFolder();
    return requests.length ? runAction(requests.at(-1)) : null;
  };
  /** Clicks Start sync on the Docs row and runs the item it adds. */
  const start = async (all = false) => {
    await startFolder({ Name: 'Docs', Local: path }, all);
    return runAction(requests.at(-1));
  };
  return { calls, msg, requests, add, start, launchedBusy };
}

for (const all of [false, true]) {
  test(`Start sync saves ${all ? 'all' : 'one'} before launching the returned roots once`, async t => {
    const keys = all ? ['Docs', 'private:Vault', 'Owned child'] : ['Docs'];
    const { calls, start } = setup(t, { save: { ok: true, data: { syncTargets: keys } } });
    const outcome = await start(all);
    assert.deepEqual(calls, [['folders.start', { name: 'Docs', private: false, all }], ['refresh'], ['sync.startTargets', keys]]);
    assert.equal(outcome.result, 'done');
    assert.equal(outcome.warning, undefined);
  });
}

for (const encrypted of [false, true]) {
  test(`Home adds a ${encrypted ? 'new encrypted' : 'plain'} folder and syncs its returned key`, async t => {
    const keys = [encrypted ? 'private:Vault' : 'Docs & Media'];
    const { calls, add } = setup(t, { encrypted, save: { ok: true, data: { syncTargets: keys } } });
    const outcome = await add();
    assert.deepEqual(calls, [['folders.add', { path, encrypted }], ['refresh'], ['sync.startTargets', keys]]);
    assert.equal(outcome.result, 'done');
    assert.equal(outcome.warning, undefined);
  });
}

test('reconnecting a PikPak folder starts one sync after the save', async t => {
  const { calls, add } = setup(t, {
    identified: { case: 'reconnect', pikpak: { name: 'Old Docs', matches: true } },
    choices: ['reconnect']
  });
  await add();
  assert.deepEqual(calls, [['folders.add', { path, encrypted: false, remote: 'Old Docs' }], ['refresh'], ['sync.startTargets', ['Docs']]]);
});

test('Keep both starts a sync after adding the copy with a new ID', async t => {
  const { calls, launchedBusy } = setup(t, {
    identified: { case: 'copy', configured: { path: 'D:\\Old', name: 'Old', exists: true } },
    choices: ['both']
  });
  await addFolder();
  assert.deepEqual(calls, [['folders.add', { path, encrypted: false, newId: true }], ['refresh'], ['sync.startTargets', ['Docs']]]);
  assert.deepEqual(launchedBusy, [true]);
});

test('Keep both after Locate launches only the new-ID Add result', async t => {
  const { calls, launchedBusy } = setup(t, {
    identified: { case: 'copy', configured: { path: 'D:\\Old', name: 'Old', exists: true } },
    choices: ['both'],
    keeper: 'b',
    locate: { ok: true, data: { saved: true, syncTargets: ['Old'] } },
    save: { ok: true, data: { syncTargets: ['Old (2)'] } }
  });
  await addFolder();
  assert.deepEqual(calls, [
    ['folders.locate', { name: 'Old', private: false, path, movePikpak: false, force: false, alsoLocate: [], deferSync: true }],
    ['folders.add', { path: 'D:\\Old', encrypted: false, newId: true }],
    ['refresh'],
    ['sync.startTargets', ['Old (2)']]
  ]);
  assert.deepEqual(launchedBusy, [true]);
});

test('Locate relinks the selected encrypted descendant and launches the saved keys once after refresh', async t => {
  const inner = path + '\\Inner';
  const keys = ['Gone', 'private:Inner'];
  const { calls, msg, launchedBusy } = setup(t, {
    locate: { ok: true, data: { saved: true, syncTargets: keys } },
    review: { match: 'same', oldPath: 'D:\\Old', nested: [
      { kind: 'encrypted', path: inner, configured: { name: 'Inner', private: true, exists: false } },
      { kind: 'encrypted', path: path + '\\AlreadyThere', configured: { name: 'AlreadyThere', private: true, exists: true } }
    ] }
  });
  await locateFolder({ Name: 'Gone' });
  assert.deepEqual(calls, [
    ['folders.locateReview', { name: 'Gone', private: false, path }],
    ['folders.locate', { name: 'Gone', private: false, path, movePikpak: false, force: false, alsoLocate: [{ name: 'Inner', path: inner }] }],
    ['refresh'],
    ['sync.startTargets', keys]
  ]);
  assert.match(msg.textContent, /Gone now uses.*A sync has started\./);
  assert.equal(msg.className, 'msg done');
  assert.deepEqual(launchedBusy, [true]);
});

test('Locate keeps a paused save and displays the deferred reason without launching', async t => {
  const { calls, msg } = setup(t, { locate: { ok: true, data: {
    saved: true, syncTargets: [], syncDeferred: [{ name: 'Gone', reason: "Syncs when 'Gone' is resumed." }]
  } } });
  await locateFolder({ Name: 'Gone' });
  assert.deepEqual(calls.map(([action]) => action), ['folders.locateReview', 'folders.locate', 'refresh']);
  assert.match(msg.textContent, /Gone now uses.*Syncs when 'Gone' is resumed\./);
  assert.equal(msg.className, 'msg problem');
});

test('a cancelled add does not save or start syncing', async t => {
  const { calls, requests, add } = setup(t, { confirm: false });
  await add();
  assert.deepEqual(requests, []);
  assert.deepEqual(calls, []);
});

test('a refused folder start cannot trigger a sync', async t => {
  const { calls, start } = setup(t, { save: { ok: false, error: { message: 'Folder is busy.' } } });
  const outcome = await start();
  assert.deepEqual(calls.map(([action]) => action), ['folders.start']);
  assert.deepEqual([outcome.result, outcome.text], ['failed', 'Folder is busy.']);
});

test('a refused launch preserves the saved change and its warning', async t => {
  const { calls, start } = setup(t, {
    save: { ok: true, data: { syncTargets: ['Docs'] }, warning: 'Remote check was unavailable.' },
    launch: { started: false, message: 'Syncing is paused. Turn it back on in Settings first.' }
  });
  const outcome = await start();
  assert.deepEqual(calls.map(([action]) => action), ['folders.start', 'refresh', 'sync.startTargets']);
  assert.equal(outcome.result, 'done');
  assert.match(outcome.warning, /^Started\. .*Syncing is paused\..*Remote check was unavailable\./);
});

test('an unexpected launch rejection reports the saved add and an unconfirmed sync', async t => {
  const { calls, add } = setup(t, { launchError: new Error('Unexpected launch error') });
  const outcome = await add();
  assert.deepEqual(calls.map(([action]) => action), ['folders.add', 'refresh', 'sync.startTargets']);
  assert.equal(outcome.result, 'done');
  assert.match(outcome.warning, /^Added\. PikPak Sync couldn't confirm that the sync started\. Check the status\./);
});

test('a failed refresh does not suppress the launch after a successful save', async t => {
  const { calls, start } = setup(t, { refreshError: new Error('Status unavailable') });
  const outcome = await start();
  assert.deepEqual(calls.map(([action]) => action), ['folders.start', 'refresh', 'sync.startTargets']);
  assert.equal(outcome.result, 'done');
  assert.equal(outcome.warning, undefined);
});

test('a preview uses the engine wording without requesting or inventing a full launch', async t => {
  const { calls, start } = setup(t, { save: { ok: true, data: { preview: ['Would start Docs.', 'Would wait for the next sync.'], syncTargets: ['Docs'] } } });
  const outcome = await start();
  assert.deepEqual(calls.map(([action]) => action), ['folders.start']);
  assert.deepEqual([outcome.result, outcome.preview], ['done', true]);
  assert.match(outcome.warning, /Preview: Would start Docs\. Would wait for the next sync\./);
  assert.doesNotMatch(outcome.warning, /Would start a sync now/);
});

for (const [name, data] of Object.entries({
  missing: {},
  empty: { syncTargets: [] },
  nonarray: { syncTargets: 'Docs' }
})) {
  test(`a save with ${name} targets never requests any sync`, async t => {
    const { calls, add } = setup(t, { save: { ok: true, data } });
    const outcome = await add();
    assert.deepEqual(calls.map(([action]) => action), ['folders.add', 'refresh']);
    assert.equal(outcome.result, 'done');
    assert.equal(outcome.warning, undefined);
  });
}

test('a deferred save explains the pause and does not launch anything', async t => {
  const { calls, start } = setup(t, { save: { ok: true, data: {
    syncTargets: [], syncDeferred: [{ name: 'Docs', reason: "Syncs when 'Parent' is resumed." }]
  } } });
  const outcome = await start();
  assert.deepEqual(calls.map(([action]) => action), ['folders.start', 'refresh']);
  assert.match(outcome.warning, /^Started\. .*Parent.*resumed/);
});

test('Start all launches eligible roots and also reports a deferred branch', async t => {
  const keys = ['Docs', 'private:Vault'];
  const { calls, start } = setup(t, { save: { ok: true, data: {
    syncTargets: keys, syncDeferred: [{ name: 'Paused branch', reason: 'Syncs when the folder is resumed.' }]
  } } });
  const outcome = await start(true);
  assert.deepEqual(calls.at(-1), ['sync.startTargets', keys]);
  assert.match(outcome.warning, /Paused branch.*resumed/);
});

const reveals = calls => calls.filter(([action]) => action === 'reveal').map(([, at]) => at);

test('an add names the folder to reveal, after its sync is launched', async t => {
  const { calls, add } = setup(t, { reveal: true });
  const outcome = await add();
  assert.deepEqual(calls.map(([action]) => action), ['folders.add', 'refresh', 'sync.startTargets']);
  assert.equal(outcome.reveal, path);
  // The list reveals it, and only when nothing else waits.
  assert.deepEqual(reveals(calls), []);
});

test('a locate reveals the located folder, after its sync is launched', async t => {
  const { calls } = setup(t, { reveal: true, locate: { ok: true, data: { saved: true, syncTargets: ['Gone'] } } });
  await locateFolder({ Name: 'Gone' });
  assert.deepEqual(calls.map(([action]) => action),
    ['folders.locateReview', 'folders.locate', 'refresh', 'sync.startTargets', 'reveal']);
  assert.deepEqual(reveals(calls), [path]);
});

test('Keep both reveals the added copy', async t => {
  const { calls } = setup(t, {
    reveal: true,
    identified: { case: 'copy', configured: { path: 'D:\\Old', name: 'Old', exists: true } },
    choices: ['both']
  });
  await addFolder();
  assert.deepEqual(reveals(calls), [path]);
  assert.deepEqual(calls.at(-1), ['reveal', path]);
});

test('Keep both after Locate reveals the added copy only', async t => {
  const { calls } = setup(t, {
    reveal: true,
    identified: { case: 'copy', configured: { path: 'D:\\Old', name: 'Old', exists: true } },
    choices: ['both'],
    keeper: 'b',
    locate: { ok: true, data: { saved: true, syncTargets: ['Old'] } },
    save: { ok: true, data: { syncTargets: ['Old (2)'] } }
  });
  await addFolder();
  assert.deepEqual(reveals(calls), ['D:\\Old']);
  assert.deepEqual(calls.at(-1), ['reveal', 'D:\\Old']);
});

test('a cancelled add or locate reveals nothing', async t => {
  const { calls, add } = setup(t, { reveal: true, confirm: false });
  await add();
  await locateFolder({ Name: 'Gone' });
  assert.deepEqual(reveals(calls), []);
});

test('a refused add reveals nothing', async t => {
  const { calls, add } = setup(t, { reveal: true, save: { ok: false, error: { message: 'Folder is busy.' } } });
  const outcome = await add();
  assert.equal(outcome.result, 'failed');
  assert.equal(outcome.reveal, undefined);
  assert.deepEqual(calls.map(([action]) => action), ['folders.add']);
});

test('a refused locate reveals nothing', async t => {
  const { calls } = setup(t, { reveal: true, locate: { ok: false, error: { message: 'Folder is busy.' } } });
  await locateFolder({ Name: 'Gone' });
  assert.ok(calls.some(([action]) => action === 'folders.locate'));
  assert.deepEqual(reveals(calls), []);
});
