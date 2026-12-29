// The page's half of the updater (simple-updater-plan.md). Status shapes and errors are what bridge.js hands app.js.
// Run: node --test
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { checkDue, createUpdates, idleFrom } from '../../gui/ui/update.js';

const HOUR = 60 * 60 * 1000;
const START = Date.parse('2026-12-28T08:00:00Z');
const idle = { Situation: 'ok', SyncRunning: false, ConversionActive: false, PurgeActive: false };
const busyStatuses = [
  ['sync', { ...idle, SyncRunning: true }],
  ['conversion', { ...idle, ConversionActive: true }],
  ['purge', { ...idle, PurgeActive: true }],
];
const failed = { code: 'internal', message: 'Something went wrong in PikPak Sync. Details are in the log.' };
const release = (version, relation, prerelease = false) =>
  ({ version, relation, prerelease, installable: true, date: '2026-11-01', notesUrl: 'https://github.com/kenjinz/pikpak-mirror/releases/tag/v' + version });
const feed = { checkedAt: new Date(START).toISOString(), latest: '0.5.0', releases: [release('0.5.0', 'newer'), release('0.4.0', 'current')] };
const settle = () => new Promise(r => setImmediate(r));

// A stand-in for the Rust commands. Like Tauri it rejects with a plain string, a cancelled download rejects, and it
// refuses to install what it has not downloaded.
function fakeApp(over = {}) {
  let clock = START;
  let downloaded = null;
  let abort = null;
  const calls = [];
  const said = [];
  const answers = {
    update_state: () => ({ current: '0.4.0', off: null, exeName: 'X.exe', oldName: 'X.old.exe', feed: null }),
    update_check: () => feed,
    update_download: ({ version }) => { downloaded = version; },
    update_install: ({ version }) => {
      if (version !== downloaded) throw 'The update has not been downloaded.';
      return { busy: 'sync' };
    },
    update_cancel: () => { downloaded = null; abort?.('Cancelled.'); },
    ...over,
  };
  const deps = {
    invoke: async (cmd, args) => {
      calls.push([cmd, args]);
      assert.ok(answers[cmd], 'unknown command ' + cmd);
      return answers[cmd](args, { hold: () => new Promise((_, reject) => { abort = reject; }) });
    },
    say: (...message) => said.push(message),
    confirmBox: async () => true,
    now: () => clock,
  };
  const updates = createUpdates(deps);
  return {
    updates, calls, said, deps,
    count: cmd => calls.filter(c => c[0] === cmd).length,
    later: ms => { clock += ms; },
    async poll(status = idle, error = null) { await updates.onStatus(status, error); await settle(); },
  };
}

test('only a status that says nothing is running is idle', () => {
  assert.equal(idleFrom(idle, null), 'idle');
  for (const [reason, status] of busyStatuses) assert.equal(idleFrom(status, null), reason);
  assert.equal(idleFrom(null, null), 'unknown');
  assert.equal(idleFrom(undefined, failed), 'unknown');
  // Home keeps the last good status after a failed read; it must not count.
  assert.equal(idleFrom(idle, failed), 'unknown');
});

test('a check is due at first and then once a day', () => {
  assert.ok(checkDue(undefined, START));
  assert.ok(!checkDue(START, START + 23 * HOUR));
  assert.ok(checkDue(START, START + 25 * HOUR));
});

test('polling checks quietly once in 24 hours and never downloads or installs', async () => {
  const app = fakeApp();
  for (let hour = 0; hour < 24; hour++) { await app.poll(); app.later(HOUR - 1); }
  assert.equal(app.count('update_check'), 1);
  app.later(HOUR);
  await app.poll();
  assert.equal(app.count('update_check'), 2);
  assert.equal(app.count('update_download') + app.count('update_install'), 0);
  await app.updates.checkNow();
  assert.equal(app.count('update_check'), 3);
});

test('a failed quiet check says nothing and still counts as the check of the day', async () => {
  const app = fakeApp({ update_check: () => { throw "Couldn't reach GitHub. Try again later."; } });
  await app.poll();
  app.later(23 * HOUR);
  await app.poll();
  assert.equal(app.count('update_check'), 1);
  assert.deepEqual(app.said.filter(m => JSON.stringify(m).includes('GitHub')), []);
  app.later(2 * HOUR);
  await app.poll();
  assert.equal(app.count('update_check'), 2);
});

test('a queued update asks once per idle poll, never while the page is busy, until the sync ends', async () => {
  let answer = { busy: 'sync' };
  const app = fakeApp({ update_install: () => answer });
  await app.poll(busyStatuses[0][1]);
  await app.updates.update('0.5.0');
  await settle();
  assert.equal(app.count('update_download'), 1);
  for (const [, status] of busyStatuses) await app.poll(status);
  await app.poll(null, failed);
  await app.poll(idle, failed);
  assert.equal(app.count('update_install'), 0);
  for (let n = 1; n <= 3; n++) { await app.poll(); assert.equal(app.count('update_install'), n); }
  answer = new Promise(() => {}); // success: the process exits and nothing returns
  await app.poll();
  assert.equal(app.count('update_install'), 4);
  assert.equal(app.calls.findLast(c => c[0] === 'update_install')[1].version, '0.5.0');
});

test('Cancel while waiting deletes the download and stops the retries', async () => {
  const app = fakeApp();
  await app.poll(busyStatuses[0][1]);
  await app.updates.update('0.5.0');
  await app.updates.cancel();
  await app.poll();
  await app.poll();
  assert.equal(app.count('update_cancel'), 1);
  assert.equal(app.count('update_install'), 0);
});

test('Cancel during a download stops it, and the update never starts', async () => {
  const app = fakeApp({ update_download: (_args, rust) => rust.hold() });
  await app.poll();
  const running = app.updates.update('0.5.0');
  await settle();
  assert.equal(app.count('update_download'), 1);
  await app.updates.cancel();
  await running;
  await app.poll();
  assert.equal(app.count('update_cancel'), 1);
  assert.equal(app.count('update_install'), 0);
});

test('a refused confirmation or a failed download queues nothing', async () => {
  const refused = fakeApp();
  refused.deps.confirmBox = async () => false;
  await createUpdates(refused.deps).update('0.5.0');
  assert.equal(refused.count('update_download'), 0);

  const broken = fakeApp({ update_download: () => { throw "The download didn't match the release and was deleted."; } });
  await broken.poll();
  await broken.updates.update('0.5.0');
  await broken.poll();
  assert.equal(broken.count('update_install'), 0);
});

// Just enough DOM for the banner and the Settings rows: elements by id, and what h() builds.
function fakePage(t) {
  class El {
    children = []; dataset = {}; hidden = false; textContent = ''; on = {};
    append(...kids) { this.children.push(...kids); }
    replaceChildren(...kids) { this.children = kids; }
    setAttribute(key, value) { this[key] = value; }
    addEventListener(type, run) { this.on[type] = run; }
    get text() { return this.textContent + this.children.map(c => c.text ?? c).join(''); }
    buttons() { return this.children.flatMap(c => (c instanceof El ? [...(c.tag === 'button' ? [c.textContent] : []), ...c.buttons()] : [])); }
  }
  const byId = {};
  globalThis.Node = El;
  globalThis.document = {
    createElement: tag => Object.assign(new El(), { tag }),
    querySelector: id => (byId[id] ??= new El()),
  };
  t.after(() => { delete globalThis.Node; delete globalThis.document; });
  return id => document.querySelector('#' + id);
}

test('the banner appears only for a newer release that is not a prerelease', async t => {
  const at = fakePage(t);
  const shown = async (check, state) => {
    at('updateBanner').hidden = true;
    const app = fakeApp({ update_check: check, ...state });
    await app.poll();
    return !at('updateBanner').hidden;
  };
  assert.ok(await shown(() => feed));
  assert.match(at('updateBannerTitle').textContent, /0\.5\.0 is available/);
  assert.ok(!await shown(() => ({ ...feed, latest: null, releases: [release('0.4.0', 'current')] })));
  assert.ok(!await shown(() => ({ ...feed, latest: null, releases: [release('0.6.0', 'newer', true)] })));
  assert.ok(!await shown(() => { throw 'offline'; }));
});

test('the banner links the notes of the version it names, and none when that version is no longer listed', async t => {
  const at = fakePage(t);
  globalThis.window = {};
  t.after(() => { delete globalThis.window; });
  let releases = [release('0.5.0', 'newer')];
  const app = fakeApp({ update_check: () => ({ ...feed, latest: releases[0].version, releases }) });
  await app.poll({ ...idle, SyncRunning: true });
  await app.updates.update('0.5.0');
  releases = [release('0.6.0', 'newer'), release('0.5.0', 'newer')];
  await app.updates.checkNow();
  assert.match(at('updateBannerTitle').textContent, /0\.5\.0/);
  assert.equal(at('updateBannerNotes').dataset.url, releases[1].notesUrl);
  assert.ok(!at('updateBannerNotes').hidden);
  releases = [release('0.6.0', 'newer')];
  await app.updates.checkNow();
  assert.ok(at('updateBannerNotes').hidden);
});

test('saving a copy of an older version leaves the banner on the newer one', async t => {
  const at = fakePage(t);
  globalThis.window = { __TAURI__: { dialog: { save: async () => 'D:\\copy.exe' } } };
  t.after(() => { delete globalThis.window; });
  const releases = [release('0.5.0', 'newer'), release('0.3.0', 'older')];
  const app = fakeApp({ update_check: () => ({ ...feed, releases }), update_save_copy: (_args, rust) => rust.hold() });
  await app.poll();
  const saving = app.updates.saveCopy('0.3.0');
  await settle();
  assert.equal(app.count('update_save_copy'), 1);
  assert.match(at('updateBannerTitle').textContent, /0\.5\.0/);
  assert.equal(at('updateBannerNotes').dataset.url, releases[0].notesUrl);
  await app.updates.cancel();
  await saving;
});

test('Settings offers Update on newer releases and a saved copy of every one, neither when updates are off', async t => {
  const at = fakePage(t);
  const releases = [release('0.5.0', 'newer'), release('0.4.0', 'current'), release('0.3.0', 'older')];
  const rows = async off => {
    const app = fakeApp({
      update_state: () => ({ current: '0.4.0', off, exeName: 'X.exe', oldName: 'X.old.exe', feed: { ...feed, releases } }),
    });
    await app.updates.refresh();
    return at('updList').children.map(row => row.buttons().filter(b => !b.startsWith('What')));
  };
  assert.deepEqual(await rows(null), [['Update…', 'Save a copy…'], ['Save a copy…'], ['Save a copy…']]);
  assert.deepEqual(await rows('dev'), [[], [], []]);
  assert.equal(at('updOff').textContent, 'Updates are off in development builds.');
  await rows('old-copy');
  assert.match(at('updOff').textContent, /previous version.*X\.exe/);
});

test('app start reports a working version after the engine answers, not after a helper failure', async () => {
  const src = readFileSync(new URL('../../gui/ui/app.js', import.meta.url), 'utf8');
  assert.match(src, /updates\.onStatus\(home\.status, home\.error\)/);
  const body = src.match(/async function start\(\) \{[\s\S]*?\n\}/)[0];
  for (const [code, told] of [[null, 1], ['config-missing', 1], ['config-invalid', 1], ['internal', 0]]) {
    const sent = [];
    const noop = () => {};
    const stubs = {
      wire: noop, app: {}, appName: () => '', document: {}, $: () => ({}), setPreviewAll: noop, go: noop, home: {},
      runCleanupOnce: noop,
      invoke: async cmd => { sent.push(cmd); return {}; },
      call: async () => { if (code) throw { code }; },
    };
    await new Function(...Object.keys(stubs), body + '\nreturn start();')(...Object.values(stubs));
    assert.equal(sent.filter(c => c === 'update_started').length, told, String(code));
  }
});
