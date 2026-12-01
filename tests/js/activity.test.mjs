import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { activityError, activityEventLabel, activityPhase, activityProgress, activityStatusKey, canStartSync, currentActivityFolder, failureAdvice } from '../../gui/ui/activity.js';
import { callFull, watchPurgeRequests } from '../../gui/ui/bridge.js';

test('only measured file progress is determinate', () => {
  assert.equal(activityProgress({ Bytes: 42, Size: 100 }), 42);
  assert.equal(activityProgress({ Bytes: 42, Size: 0 }), undefined);
  assert.equal(activityProgress({ Bytes: 101, Size: 100 }), undefined);
});

test('history labels confirmed transfers, removals and conversion outcomes', () => {
  assert.equal(activityEventLabel({ Kind: 'ok', Dir: 'down' }), 'Downloaded');
  assert.equal(activityEventLabel({ Kind: 'ok', Op: 'removal', Side: 'pc', Fate: 'holding' }), 'Moved to holding on this PC');
  assert.equal(activityEventLabel({ Kind: 'ok', Op: 'removal', Side: 'pikpak', Fate: 'removed' }), 'Removed from PikPak');
  assert.equal(activityEventLabel({ Kind: 'ok', Op: 'removal', Scope: 'folder', Outcome: 'removed' }), 'Folder removed from PikPak');
  assert.equal(activityEventLabel({ Kind: 'noop', Op: 'removal', Scope: 'folder', Outcome: 'already-gone' }), 'Folder already absent from PikPak');
  assert.equal(activityEventLabel({ Kind: 'failed', Op: 'removal', Scope: 'folder', Outcome: 'interrupted' }), 'PikPak folder removal interrupted');
  assert.equal(activityEventLabel({ Op: 'conversion', To: 'plain', Switched: true, Outcome: 'follow-up' }), 'Made readable · sync needs attention');
  assert.equal(activityEventLabel({ Op: 'conversion', To: 'encrypted', Outcome: 'interrupted', Phase: 'switching' }), 'Encryption change interrupted');
});

test('an interrupted folder retains its outcome when it finished', () => {
  assert.equal(activityPhase({ Phase: 'applying' }, 'interrupted'), 'Stopped before it finished');
  assert.equal(activityPhase({ Outcome: 'synced' }, 'interrupted'), 'Synced');
});

test('selects only the live current folder and preserves its measured upload', () => {
  const upload = { Name: 'Photos', Private: true, Phase: 'applying', Active: [{ Path: 'a.jpg', Bytes: 42, Size: 100, Dir: 'up' }] };
  const journal = { RunId: 'new', Order: ['scanning', 'photos', 'waiting'], Folders: {
    scanning: { Phase: 'listing' }, photos: upload, waiting: { Phase: 'waiting' }
  } };
  const run = { Kind: 'active', Run: { RunId: 'new', Phase: 'syncing', Current: 'photos', Done: {} } };
  assert.equal(currentActivityFolder(journal, run, 'new'), upload);
  assert.equal(activityProgress(currentActivityFolder(journal, run, 'new').Active[0]), 42);
  for (const Kind of ['finished', 'interrupted']) {
    assert.equal(currentActivityFolder(journal, { ...run, Kind }, 'new'), undefined);
  }
  assert.equal(currentActivityFolder({ ...journal, RunId: 'old' }, run, 'new'), undefined);
});

test('falls back only to a unique in-progress folder when the current token is missing', () => {
  const waiting = { Phase: 'waiting' };
  const comparing = { Phase: 'listing' };
  const journal = { RunId: 'new', Order: ['a', 'b', 'c'], Folders: { a: waiting, b: waiting, c: { Phase: 'done', Outcome: 'synced' } } };
  const run = { Kind: 'active', Run: { RunId: 'new', Phase: 'syncing', Current: 'missing', Done: {} } };
  assert.equal(currentActivityFolder(journal, run, 'new'), undefined);
  journal.Folders.b = comparing;
  assert.equal(currentActivityFolder(journal, run, 'new'), comparing);
  run.Run.Done.b = 'synced';
  assert.equal(currentActivityFolder(journal, run, 'new'), undefined);
  delete run.Run.Done.b;
  journal.Folders.a = { Phase: 'validating' };
  assert.equal(currentActivityFolder(journal, run, 'new'), undefined);
});

test('Activity markup has one current-folder section and keeps Repair on Home', () => {
  const html = readFileSync(new URL('../../gui/ui/index.html', import.meta.url), 'utf8');
  assert.equal([...html.matchAll(/<section class="activity-current"[^>]* hidden>/g)].length, 1);
  assert.doesNotMatch(html, /class="activity-folders"/);
  assert.doesNotMatch(html, /\bactivity-sync(?:-message)?\b/);
  assert.doesNotMatch(html, /\bactivity-(?:history|actions)\b/);
  assert.doesNotMatch(html, /\bactivity-type\b/);
  assert.match(html, /class="activity-tabs" role="tablist"/);
  assert.match(html, /class="[^"]*activity-help[^"]*"[^>]*>Repair on Home<\/button>/);
});

test('only an unknown activity action means the engine is unsupported', () => {
  assert.equal(activityError({ code: 'bad-request', message: "Unknown action 'activity.get'." }), 'unsupported');
  assert.equal(activityError({ code: 'bad-request', message: 'Invalid run ID.' }), 'unavailable');
});

test('the panel tracks run identity and uses the same Sync now gate as Home', () => {
  assert.notEqual(activityStatusKey({ RunId: 'x', RunKind: 'active' }), activityStatusKey({ RunId: 'x', RunKind: 'finished' }));
  assert.equal(canStartSync({ Situation: 'attention' }, false, false), true);
  assert.equal(canStartSync({ Situation: 'signed-out' }, false, false), false);
  assert.equal(canStartSync({ SyncRunning: true }, false, false), false);
  assert.equal(canStartSync({ Situation: 'ok' }, true, false), false);
  assert.equal(canStartSync({ Situation: 'ok' }, false, true), false);
});

test('next-sync advice is limited to recoverable failures on eligible current folders', () => {
  const failure = { Dir: 'up', Retryable: true };
  assert.match(failureAdvice(failure, { Outcome: 'budget-cut' }, { available: true }), /next eligible sync/);
  assert.equal(failureAdvice(failure, { Outcome: 'failed' }, { repair: true, available: true }), '');
  assert.equal(failureAdvice({ Dir: 'up', Retryable: false }, { Outcome: 'budget-cut' }, { available: true }), '');
  assert.equal(failureAdvice(failure, { Outcome: 'budget-cut' }, { available: false }), '');
});

test('folder stop still returns its reply for Home and queues a backup', async t => {
  const actions = [];
  const data = { remote: { error: 'The PikPak copy could not be deleted.' } };
  const warning = 'Review this folder on Home.';
  globalThis.window = { __TAURI__: { core: { invoke(_command, { action }) {
    actions.push(action);
    return Promise.resolve(action === 'folders.stop' ? { ok: true, data, warning } : { ok: true });
  } } } };
  t.after(() => { delete globalThis.window; });
  assert.deepEqual(await callFull('folders.stop', { name: 'Photos', deleteRemote: true }), { data, warning });
  assert.deepEqual(actions, ['folders.stop', 'backup.push']);
});

test('only actual purge requests prompt a read refresh while the action is in flight', async t => {
  const hints = [];
  let finish;
  watchPurgeRequests(delta => hints.push(delta));
  globalThis.window = { __TAURI__: { core: { invoke(_command, { action, args, preview }) {
    if (action === 'folders.stop' && !preview && args.deleteRemote) {
      return new Promise(resolve => { finish = resolve; });
    }
    return Promise.resolve({ ok: true });
  } } } };
  t.after(() => { watchPurgeRequests(undefined); delete globalThis.window; });
  await callFull('folders.stop', { name: 'Photos' });
  await callFull('folders.stop', { name: 'Photos', deleteRemote: true }, { preview: true });
  assert.deepEqual(hints, []);
  const purge = callFull('folders.stop', { name: 'Photos', deleteRemote: true });
  assert.deepEqual(hints, [1]);
  finish({ ok: true });
  await purge;
  assert.deepEqual(hints, [1, -1]);
});
