// app.js can't be loaded in Node (it imports bridge.js and draws the page at load), so this reads its source: every
// `home.<field>` it uses must be declared in the `const home = { ... }` literal, so no field is undefined at first use.
// Run: node --test
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { canStartSync } from '../../gui/ui/activity.js';
import { startPendingRun } from '../../gui/ui/run-status.js';
import { asList, messageOf } from '../../gui/ui/util.js';

const src = readFileSync(new URL('../../gui/ui/app.js', import.meta.url), 'utf8');

test('every home.<field> app.js uses is declared in the home object', () => {
  const m = src.match(/const home = \{([\s\S]*?)\n\};/);
  assert.ok(m, 'the home object literal was not found');
  const declared = new Set([...m[1].matchAll(/^\s*([A-Za-z_$][\w$]*)\s*:/gm)].map(x => x[1]));
  const used = new Set([...src.matchAll(/\bhome\.([A-Za-z_$][\w$]*)/g)].map(x => x[1]));
  const missing = [...used].filter(k => !declared.has(k));
  assert.deepEqual(missing, []);
  assert.ok(declared.has('tree'), 'home.tree is not declared');
  assert.match(m[1], /tree:\s*newTree\(\)/);
});

test('every name app.js and folders.js import from tree.js and folders.js is exported there', () => {
  const exportsOf = file => new Set([...readFileSync(new URL('../../gui/ui/' + file, import.meta.url), 'utf8')
    .matchAll(/^export (?:async )?(?:function|const|let) ([A-Za-z_$][\w$]*)/gm)].map(x => x[1]));
  const importsFrom = (source, file) => {
    const end = source.indexOf("} from './" + file + "'");
    assert.ok(end > 0, 'no import of ' + file);
    const start = source.lastIndexOf('import {', end);
    return source.slice(start + 'import {'.length, end).split(',').map(x => x.trim()).filter(Boolean);
  };
  const folders = readFileSync(new URL('../../gui/ui/folders.js', import.meta.url), 'utf8');
  for (const [source, file] of [[src, 'tree.js'], [src, 'folders.js'], [folders, 'tree.js']]) {
    const have = exportsOf(file);
    assert.deepEqual(importsFrom(source, file).filter(n => !have.has(n)), [], file);
  }
});

test('a refresh after a change waits for a poll in flight, polls again, then lists the open levels', () => {
  const m = src.match(/async function refreshAfterChange\(\) \{([\s\S]*?)\n\}/);
  assert.ok(m, 'refreshAfterChange was not found');
  const body = m[1];
  const at = re => body.search(re);
  assert.ok(at(/await home\.inflight/) >= 0, 'does not wait for the poll in flight');
  assert.ok(at(/await home\.inflight/) < at(/await pollStatus\(\)/), 'polls before the one in flight ends');
  assert.ok(at(/await pollStatus\(\)/) < at(/reloadOpenLevels\(\)/), 'lists the levels before the fresh status');
  assert.match(src, /refresh: refreshAfterChange,/);
});

// Run the real launcher and click handler without booting the UI. Substitute the Tauri call and rendering effects.
function appLauncher(call) {
  const home = { status: { Situation: 'ok' }, pendingRun: null };
  const feedback = [];
  const noop = () => {};
  const launchers = src.slice(src.indexOf('function renderBackupNote()'), src.indexOf('function pillClass('));
  const build = new Function('home', 'app', 'call', 'startPendingRun', 'canStartSync', 'asList', 'messageOf',
    'say', 'syncActivity', 'renderStatusBlock', 'pollSoon',
    launchers + '\nreturn { requestSync, backUpNow, requestTargetedSync: typeof requestTargetedSync === "function" ? requestTargetedSync : undefined };');
  return {
    home, feedback,
    ...build(home, { current: 'home' }, call, startPendingRun, canStartSync, asList, messageOf,
      (...message) => feedback.push(message), { refresh: noop }, noop, noop)
  };
}

test('an existing start blocks a second launch and does not promise to include the new save', async () => {
  let finish;
  const calls = [];
  const { requestSync, backUpNow } = appLauncher(action => {
    calls.push(action);
    return new Promise(resolve => { finish = resolve; });
  });
  const manual = backUpNow();
  const saved = await requestSync();
  assert.equal(saved.started, false);
  assert.match(saved.message, /may not include this change/);
  assert.deepEqual(calls, ['sync.start']);
  finish({ started: true });
  await manual;
});

test('a launch timeout keeps polling and is reported as unconfirmed', async () => {
  const { home, requestSync } = appLauncher(async () => { throw { timedOut: true }; });
  const result = await requestSync();
  assert.equal(result.started, false);
  assert.equal(result.uncertain, true);
  assert.match(result.message, /couldn't confirm/);
  assert.ok(home.pendingRun);
});

test('manual Sync now still surfaces a refusal and clears the pending request', async () => {
  const calls = [];
  const { home, feedback, backUpNow } = appLauncher(async (action, args) => {
    calls.push([action, args]);
    throw { message: 'Turn syncing back on in Settings.' };
  });
  await backUpNow();
  assert.equal(calls.length, 1);
  assert.equal(calls[0][0], 'sync.start');
  assert.deepEqual(calls[0][1] ?? {}, {});
  assert.deepEqual(feedback.at(-1), ['homeMsg', 'Turn syncing back on in Settings.', 'problem']);
  assert.equal(home.pendingRun, null);
});

test('the targeted launcher sends the exact saved keys, without calling the full action', async () => {
  const calls = [];
  const keys = ['-Docs & 100% "quoted"', 'private:Nhạc'];
  const { requestTargetedSync } = appLauncher(async (action, args) => {
    calls.push([action, args]);
    return { started: true };
  });
  assert.equal((await requestTargetedSync(keys)).started, true);
  assert.deepEqual(calls, [['sync.startTargets', { keys }]]);
});

test('the targeted launcher ignores missing, empty and non-array keys', async () => {
  const calls = [];
  const { home, requestTargetedSync } = appLauncher(async action => { calls.push(action); });
  for (const keys of [undefined, [], 'Docs']) await requestTargetedSync(keys);
  assert.deepEqual(calls, []);
  assert.equal(home.pendingRun, null);
});

test('active launch tracking blocks a second targeted request', async () => {
  let finish;
  const calls = [];
  const { backUpNow, requestTargetedSync } = appLauncher(action => {
    calls.push(action);
    return new Promise(resolve => { finish = resolve; });
  });
  const manual = backUpNow();
  try {
    const result = await requestTargetedSync(['Docs']);
    assert.equal(result.started, false);
    assert.match(result.message, /already starting|already running/);
    assert.deepEqual(calls, ['sync.start']);
  } finally {
    finish({ started: true });
    await manual;
  }
});

test('an uncertain targeted timeout keeps polling without starting a full sync', async () => {
  const calls = [];
  const { home, requestTargetedSync } = appLauncher(async action => {
    calls.push(action);
    throw { timedOut: true };
  });
  const result = await requestTargetedSync(['Docs']);
  assert.equal(result.started, false);
  assert.equal(result.uncertain, true);
  assert.match(result.message, /couldn't confirm/);
  assert.ok(home.pendingRun);
  assert.deepEqual(calls, ['sync.startTargets']);
});

for (const message of [
  'A sync is running right now. The folder will sync on the next run.',
  'Syncing is paused. Turn it back on in Settings first.',
  "Today's transfer limit is reached. The folder will sync after the limit resets tomorrow."
]) {
  test(`a targeted launch refusal is surfaced without a fallback: ${message}`, async () => {
    const calls = [];
    const { home, requestTargetedSync } = appLauncher(async action => {
      calls.push(action);
      throw { message };
    });
    const result = await requestTargetedSync(['Docs']);
    assert.equal(result.started, false);
    assert.ok(result.message.includes(message));
    assert.equal(home.pendingRun, null);
    assert.deepEqual(calls, ['sync.startTargets']);
  });
}

for (const Situation of ['signed-out', 'config-error']) {
  test(`a verified ${Situation} status blocks targeted launch`, async () => {
    const calls = [];
    const { home, requestTargetedSync } = appLauncher(async action => { calls.push(action); });
    home.status = { Situation, Title: 'Check settings', Detail: 'Resolve the problem first.' };
    const result = await requestTargetedSync(['Docs']);
    assert.equal(result.started, false);
    assert.match(result.message, /Check settings.*Resolve the problem first/);
    assert.deepEqual(calls, []);
    assert.equal(home.pendingRun, null);
  });
}

test('a stale targeted refusal leaves the newer pending launch in place', async () => {
  let finish;
  const { home, requestTargetedSync } = appLauncher(() => new Promise(resolve => { finish = resolve; }));
  const old = requestTargetedSync(['Docs']);
  const newer = { requestedAt: 42 };
  home.pendingRun = newer;
  finish({ started: false, dropped: [{ key: 'Docs', reason: 'The folder was removed.' }] });
  const result = await old;
  assert.equal(result.started, false);
  assert.equal(result.superseded, true);
  assert.equal(home.pendingRun, newer);
});
