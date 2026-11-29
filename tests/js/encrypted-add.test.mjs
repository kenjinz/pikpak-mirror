import { test } from 'node:test';
import assert from 'node:assert/strict';
import { addEncryptedFolder, initFolderBoxes } from '../../gui/ui/folders.js';

const path = 'D:\\Docs';

async function add(t, { identified = {}, warning, review = {}, errors = {} } = {}) {
  class Element {
    children = [];
    append(child) { this.children.push(child); }
    setAttribute() {}
  }

  const msg = new Element();
  const result = { adds: [], boxes: [], refreshes: 0, msg };
  const responses = {
    'folders.identify': { ok: true, data: { case: 'new', path, ...identified }, warning },
    'private.review': { ok: true, data: review },
    'folders.size': { ok: true, data: { bytes: 2048, complete: true } },
    'folders.add': { ok: true },
    'backup.push': { ok: true }
  };
  t.mock.method(globalThis, 'setTimeout', () => 0);
  globalThis.Node = Element;
  globalThis.document = {
    createElement: () => new Element(),
    getElementById: id => id === 'foldersMsg' ? msg : null
  };
  globalThis.window = {
    __TAURI__: { core: { invoke: async (_cmd, { action, args }) => {
      if (action === 'folders.add') result.adds.push(args);
      if (errors[action]) return { ok: false, error: { message: errors[action] } };
      return responses[action];
    } } }
  };
  t.after(() => {
    delete globalThis.Node;
    delete globalThis.document;
    delete globalThis.window;
  });
  let busy = false;
  initFolderBoxes({
    isBusy: () => busy,
    setBusy: value => { busy = value; },
    refresh: async () => { result.refreshes++; },
    confirmBox: async box => { result.boxes.push(box); return false; }
  });
  await addEncryptedFolder(path, 'foldersMsg');
  return result;
}

test('a clean explicit encrypted add saves and refreshes without a second confirmation', async t => {
  const { adds, boxes, refreshes, msg } = await add(t);
  assert.deepEqual(boxes, []);
  assert.deepEqual(adds, [{ path, encrypted: true, reviewed: true }]);
  assert.equal(refreshes, 1);
  assert.match(msg.textContent, /added as an encrypted folder \(2 KB\)/);
});

for (const [reason, input] of Object.entries({
  'a plain PikPak copy': { review: { plainCopy: { found: true } } },
  'an unverified plain-copy check': { review: { plainCopy: { verified: false } } },
  'an existing plain pair': { review: { alsoPair: 'Docs' } },
  'a PikPak check warning': { warning: 'PikPak check failed' },
  'a previously synced ID': { identified: { marker: {}, kind: 'synced' } },
  'a claimed plain ID': { identified: { case: 'copy', configured: { path: 'D:\\Old', name: 'Old' } } },
  'a nested folder': { identified: { insideByKind: { encrypted: [{ name: 'Child', kind: 'synced' }] } } },
  'an incomplete nested-folder check': { identified: { insideComplete: false } },
  'a long path': { identified: { longPaths: { encrypted: [{ path, length: 256 }] } } }
})) {
  test(`an explicit encrypted add still asks about ${reason} and honors Cancel`, async t => {
    const { adds, boxes } = await add(t, input);
    assert.deepEqual(boxes.map(box => box.title), ['Make this folder encrypted?']);
    assert.deepEqual(adds, []);
  });
}

for (const action of ['folders.identify', 'private.review']) {
  test(`an encrypted add stops if ${action} fails`, async t => {
    const { adds, boxes, msg } = await add(t, { errors: { [action]: 'Check failed' } });
    assert.deepEqual(adds, []);
    assert.deepEqual(boxes, []);
    assert.equal(msg.textContent, 'Check failed');
  });
}

test('a refused encrypted save reports its error without retrying as standard', async t => {
  const { adds, boxes, refreshes, msg } = await add(t, { errors: { 'folders.add': 'Recovery key required' } });
  assert.deepEqual(boxes, []);
  assert.deepEqual(adds, [{ path, encrypted: true, reviewed: true }]);
  assert.equal(refreshes, 0);
  assert.equal(msg.textContent, 'Recovery key required');
});
