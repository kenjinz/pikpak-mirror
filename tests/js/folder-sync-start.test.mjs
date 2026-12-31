import { test } from 'node:test';
import assert from 'node:assert/strict';
import { addFolder, initFolderBoxes, locateFolder, startFolder } from '../../gui/ui/folders.js';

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
    ...(reveal ? { reveal: at => { calls.push(['reveal', at]); } } : {}),
    isBusy: () => busy,
    setBusy: value => { busy = value; },
    refresh: async () => {
      calls.push(['refresh']);
      if (refreshError) throw refreshError;
    },
    startSync: async () => { calls.push(['sync.start']); return launch; },
    startTargetedSync: async keys => {
      assert.equal(busy, true);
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
  return { calls, msg };
}

for (const all of [false, true]) {
  test(`Start sync saves ${all ? 'all' : 'one'} before launching the returned roots once`, async t => {
    const keys = all ? ['Docs', 'private:Vault', 'Owned child'] : ['Docs'];
    const { calls, msg } = setup(t, { save: { ok: true, data: { syncTargets: keys } } });
    await startFolder({ Name: 'Docs' }, all);
    assert.deepEqual(calls, [['folders.start', { name: 'Docs', private: false, all }], ['refresh'], ['sync.startTargets', keys]]);
    assert.match(msg.textContent, /A sync has started.*merges both sides and deletes nothing/);
  });
}

for (const encrypted of [false, true]) {
  test(`Home adds a ${encrypted ? 'new encrypted' : 'plain'} folder and syncs its returned key`, async t => {
    const keys = [encrypted ? 'private:Vault' : 'Docs & Media'];
    const { calls, msg } = setup(t, { encrypted, save: { ok: true, data: { syncTargets: keys } } });
    await addFolder();
    assert.deepEqual(calls, [['folders.add', { path, encrypted }], ['refresh'], ['sync.startTargets', keys]]);
    assert.match(msg.textContent, /is added.*A sync has started/);
  });
}

test('reconnecting a PikPak folder starts one sync after the save', async t => {
  const { calls } = setup(t, {
    identified: { case: 'reconnect', pikpak: { name: 'Old Docs', matches: true } },
    choices: ['reconnect']
  });
  await addFolder();
  assert.deepEqual(calls, [['folders.add', { path, encrypted: false, remote: 'Old Docs' }], ['refresh'], ['sync.startTargets', ['Docs']]]);
});

test('Keep both starts a sync after adding the copy with a new ID', async t => {
  const { calls } = setup(t, {
    identified: { case: 'copy', configured: { path: 'D:\\Old', name: 'Old', exists: true } },
    choices: ['both']
  });
  await addFolder();
  assert.deepEqual(calls, [['folders.add', { path, encrypted: false, newId: true }], ['refresh'], ['sync.startTargets', ['Docs']]]);
});

test('Keep both after Locate launches only the new-ID Add result', async t => {
  const { calls } = setup(t, {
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
});

test('Locate relinks the selected encrypted descendant and launches the saved keys once after refresh', async t => {
  const inner = path + '\\Inner';
  const keys = ['Gone', 'private:Inner'];
  const { calls, msg } = setup(t, {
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
  const { calls } = setup(t, { confirm: false });
  await addFolder();
  assert.deepEqual(calls, []);
});

test('a refused folder start cannot trigger a sync', async t => {
  const { calls, msg } = setup(t, { save: { ok: false, error: { message: 'Folder is busy.' } } });
  await startFolder({ Name: 'Docs' }, false);
  assert.deepEqual(calls.map(([action]) => action), ['folders.start']);
  assert.equal(msg.textContent, 'Folder is busy.');
});

test('a refused launch preserves the saved change and its warning', async t => {
  const { calls, msg } = setup(t, {
    save: { ok: true, data: { syncTargets: ['Docs'] }, warning: 'Remote check was unavailable.' },
    launch: { started: false, message: 'Syncing is paused. Turn it back on in Settings first.' }
  });
  await startFolder({ Name: 'Docs' }, false);
  assert.deepEqual(calls.map(([action]) => action), ['folders.start', 'refresh', 'sync.startTargets']);
  assert.match(msg.textContent, /Docs is started.*Syncing is paused\..*Remote check was unavailable\./);
  assert.equal(msg.className, 'msg problem');
});

test('an unexpected launch rejection reports the saved add and an unconfirmed sync', async t => {
  const { calls, msg } = setup(t, { launchError: new Error('Unexpected launch error') });
  await addFolder();
  assert.deepEqual(calls.map(([action]) => action), ['folders.add', 'refresh', 'sync.startTargets']);
  assert.match(msg.textContent, /Docs is added\. PikPak Sync couldn't confirm that the sync started\. Check the status\./);
  assert.equal(msg.className, 'msg problem');
});

test('a failed refresh does not suppress the launch after a successful save', async t => {
  const { calls, msg } = setup(t, { refreshError: new Error('Status unavailable') });
  await startFolder({ Name: 'Docs' }, false);
  assert.deepEqual(calls.map(([action]) => action), ['folders.start', 'refresh', 'sync.startTargets']);
  assert.match(msg.textContent, /Docs is started.*A sync has started/);
});

test('a preview uses the engine wording without requesting or inventing a full launch', async t => {
  const { calls, msg } = setup(t, { save: { ok: true, data: { preview: ['Would start Docs.', 'Would wait for the next sync.'], syncTargets: ['Docs'] } } });
  await startFolder({ Name: 'Docs' }, false);
  assert.deepEqual(calls.map(([action]) => action), ['folders.start']);
  assert.match(msg.textContent, /Preview: Would start Docs\. Would wait for the next sync\./);
  assert.doesNotMatch(msg.textContent, /Would start a sync now/);
});

for (const [name, data] of Object.entries({
  missing: {},
  empty: { syncTargets: [] },
  nonarray: { syncTargets: 'Docs' }
})) {
  test(`a save with ${name} targets never requests any sync`, async t => {
    const { calls, msg } = setup(t, { save: { ok: true, data } });
    await addFolder();
    assert.deepEqual(calls.map(([action]) => action), ['folders.add', 'refresh']);
    assert.match(msg.textContent, /Docs is added/);
    assert.doesNotMatch(msg.textContent, /has started/);
  });
}

test('a deferred save explains the pause and does not launch anything', async t => {
  const { calls, msg } = setup(t, { save: { ok: true, data: {
    syncTargets: [], syncDeferred: [{ name: 'Docs', reason: "Syncs when 'Parent' is resumed." }]
  } } });
  await startFolder({ Name: 'Docs' }, false);
  assert.deepEqual(calls.map(([action]) => action), ['folders.start', 'refresh']);
  assert.match(msg.textContent, /Docs is started.*Parent.*resumed/);
});

test('Start all launches eligible roots and also reports a deferred branch', async t => {
  const keys = ['Docs', 'private:Vault'];
  const { calls, msg } = setup(t, { save: { ok: true, data: {
    syncTargets: keys, syncDeferred: [{ name: 'Paused branch', reason: 'Syncs when the folder is resumed.' }]
  } } });
  await startFolder({ Name: 'Docs' }, true);
  assert.deepEqual(calls.at(-1), ['sync.startTargets', keys]);
  assert.match(msg.textContent, /Paused branch.*resumed/);
});

const reveals = calls => calls.filter(([action]) => action === 'reveal').map(([, at]) => at);

test('an add reveals the added folder once, after its sync is launched', async t => {
  const { calls } = setup(t, { reveal: true });
  await addFolder();
  assert.deepEqual(calls.map(([action]) => action), ['folders.add', 'refresh', 'sync.startTargets', 'reveal']);
  assert.deepEqual(reveals(calls), [path]);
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
  const { calls } = setup(t, { reveal: true, confirm: false });
  await addFolder();
  await locateFolder({ Name: 'Gone' });
  assert.deepEqual(reveals(calls), []);
});

test('a refused add reveals nothing', async t => {
  const { calls } = setup(t, { reveal: true, save: { ok: false, error: { message: 'Folder is busy.' } } });
  await addFolder();
  assert.deepEqual(calls.map(([action]) => action), ['folders.add']);
});

test('a refused locate reveals nothing', async t => {
  const { calls } = setup(t, { reveal: true, locate: { ok: false, error: { message: 'Folder is busy.' } } });
  await locateFolder({ Name: 'Gone' });
  assert.ok(calls.some(([action]) => action === 'folders.locate'));
  assert.deepEqual(reveals(calls), []);
});
