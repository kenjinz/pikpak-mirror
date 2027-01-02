import { test } from 'node:test';
import assert from 'node:assert/strict';
import { addEncryptedFolder, initFolderBoxes, runAction } from '../../gui/ui/folders.js';

const path = 'D:\\Docs';

async function add(t, { identified = {}, warning, review = {}, errors = {}, saved = { syncTargets: ['private:Vault'] } } = {}) {
  class Element {
    children = [];
    append(child) { this.children.push(child); }
    setAttribute() {}
  }

  const msg = new Element();
  const result = { adds: [], boxes: [], refreshes: 0, order: [], launches: [], requests: [], outcome: null, msg };
  const responses = {
    'folders.identify': { ok: true, data: { case: 'new', path, ...identified }, warning },
    'private.review': { ok: true, data: review },
    'folders.size': { ok: true, data: { bytes: 2048, complete: true } },
    'folders.add': { ok: true, data: saved },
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
      if (action === 'folders.add') {
        result.order.push(action);
        result.adds.push(args);
      }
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
    enqueue: request => { result.requests.push(request); },
    outsideWhy: () => null,
    alreadyAdding: () => null,
    freshStatus: async () => ({ Situation: 'ok', Folders: [] }),
    expectedRows: () => [],
    rows: () => [],
    epoch: () => 1,
    isBusy: () => busy,
    setBusy: value => { busy = value; },
    refresh: async () => { result.refreshes++; },
    startSync: async () => { result.order.push('sync.start'); return { started: true }; },
    startTargetedSync: async keys => {
      result.order.push('sync.startTargets');
      result.launches.push(keys);
      return { started: true };
    },
    confirmBox: async box => { result.boxes.push(box); return false; }
  });
  await addEncryptedFolder(path);
  // What the list then does with the item added.
  if (result.requests.length) result.outcome = await runAction(result.requests[0]);
  return result;
}

test('a clean explicit encrypted add saves and refreshes without a second confirmation', async t => {
  const { adds, boxes, refreshes, order, launches, requests, outcome } = await add(t);
  assert.deepEqual(boxes, []);
  assert.equal(requests.length, 1);
  assert.deepEqual([requests[0].add.explicit, requests[0].add.identifyEncrypted], [true, true]);
  assert.deepEqual(adds, [{ path, encrypted: true, reviewed: true }]);
  assert.equal(refreshes, 1);
  assert.deepEqual(order, ['folders.add', 'sync.startTargets']);
  assert.deepEqual(launches, [['private:Vault']]);
  assert.deepEqual([outcome.result, outcome.warning, outcome.reveal], ['done', undefined, path]);
});

test('a deferred Settings add explains why and never starts a full sync', async t => {
  const { refreshes, order, launches, outcome } = await add(t, { saved: {
    syncTargets: [], syncDeferred: [{ name: 'Vault', reason: "Syncs when 'Parent' is resumed." }]
  } });
  assert.equal(refreshes, 1);
  assert.deepEqual(order, ['folders.add']);
  assert.deepEqual(launches, []);
  assert.equal(outcome.result, 'done');
  assert.match(outcome.warning, /^Added\. .*Parent.*resumed/);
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
    const { adds, boxes, order, requests } = await add(t, input);
    assert.deepEqual(requests, []);
    assert.deepEqual(boxes.map(box => box.title), ['Make this folder encrypted?']);
    assert.deepEqual(adds, []);
    assert.deepEqual(order, []);
  });
}

for (const action of ['folders.identify', 'private.review']) {
  test(`an encrypted add stops if ${action} fails`, async t => {
    const { adds, boxes, requests, msg } = await add(t, { errors: { [action]: 'Check failed' } });
    assert.deepEqual(requests, []);
    assert.deepEqual(adds, []);
    assert.deepEqual(boxes, []);
    assert.equal(msg.textContent, 'Check failed');
  });
}

test('a refused encrypted save reports its error without retrying as standard', async t => {
  const { adds, boxes, refreshes, order, outcome } = await add(t, { errors: { 'folders.add': 'Recovery key required' } });
  assert.deepEqual(boxes, []);
  assert.deepEqual(adds, [{ path, encrypted: true, reviewed: true }]);
  assert.equal(refreshes, 0);
  assert.deepEqual(order, ['folders.add']);
  assert.deepEqual([outcome.result, outcome.text], ['failed', 'Recovery key required']);
});
