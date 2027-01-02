// The Home page checks in headless Edge, on fake data only (preview.mjs): no Tauri, PowerShell, config or PikPak.
// Usage, from the repo root: node tests/browser/run.mjs [ui folder, default gui/ui] [--shots]
// Exit 0 only when every check passed and every session finished, 1 otherwise, 2 when Edge or the UI folder is missing.
// The EDGE variable names another msedge.exe. --shots keeps screenshots; a failure is pictured without it. Two and a half to three minutes.
import { existsSync, mkdtempSync, readdirSync } from 'node:fs';
import { availableParallelism, tmpdir } from 'node:os';
import { join } from 'node:path';
import { serve, UI } from './preview.mjs';
import { findEdge, session, stopBrowsers, removeDir } from './harness.mjs';
import menus from './menus.mjs';
import rows from './rows.mjs';
import keyboard from './keyboard.mjs';
import reveal from './reveal.mjs';
import browsing from './browsing.mjs';
import press from './press.mjs';
import folderChanges from './queue.mjs';

const DEADLINE_MS = 240000;
// The long sessions first. Half the processors, at most six browsers, so the computer stays usable.
const CHECKS = [...menus, ...rows, ...folderChanges, ...reveal, ...keyboard, ...browsing, ...press];
const AT_ONCE = Math.max(2, Math.min(6, Math.floor(availableParallelism() / 2)));

const args = process.argv.slice(2);
const shots = args.includes('--shots');
const ui = args.find(a => !a.startsWith('--')) || UI;
let edgePath;
try {
  edgePath = findEdge();
  if (!existsSync(join(ui, 'index.html'))) throw new Error('No index.html in the UI folder ' + ui);
} catch (e) {
  console.error('FAIL ' + e.message);
  console.log('0 checks run.');
  process.exit(2);
}

const started = Date.now();
const temp = mkdtempSync(join(tmpdir(), 'pikpak-home-'));
const results = [];
const running = new Map();   // name -> a function that says how far it is

// Browsers and profiles go, however the run ends; screenshots stay.
function cleanUp() {
  stopBrowsers();
  // Browsers only just stopped can hold their profiles for a few seconds more.
  const wait = new Int32Array(new SharedArrayBuffer(4));
  for (let tries = 0; tries < 20; tries++) {
    const profiles = readdirSync(temp, { withFileTypes: true }).filter(e => e.isDirectory());
    if (!profiles.length) break;
    if (tries) Atomics.wait(wait, 0, 0, 500);
    for (const p of profiles) removeDir(join(temp, p.name));
  }
  if (!readdirSync(temp).length) removeDir(temp);
}
const leftIn = () => (existsSync(temp) ? readdirSync(temp) : []);

function finish(why) {
  const open = [...running].map(([name, state]) => ({ name, ...state() }));
  const all = [...results, ...open];
  const failed = all.flatMap(r => r.failed.map(f => r.name + ': ' + f));
  const unfinished = [...results.filter(r => !r.finished).map(r => r.name),
    ...open.map(r => r.name + ' (at: ' + r.doing.slice(0, 200) + ')'),
    ...CHECKS.filter(c => !running.has(c.name) && !results.some(r => r.name === c.name)).map(c => c.name + ' (not started)')];
  const total = all.reduce((n, r) => n + r.total, 0);
  cleanUp();
  if (why) console.log('FAIL ' + why);
  for (const f of failed) console.log('failed: ' + f.slice(0, 600));
  for (const u of unfinished) console.log('not finished: ' + u);
  if (leftIn().some(n => n.endsWith('.png'))) console.log('screenshots: ' + temp);
  if (leftIn().some(n => !n.endsWith('.png'))) console.log('could not remove all browser profiles in ' + temp);
  const good = !why && !failed.length && !unfinished.length && total > 0;
  console.log(`${total} checks: ${total - failed.length} passed, ${failed.length} failed; ${unfinished.length} of ${CHECKS.length} sessions not finished, ` +
    `${results.filter(r => r.retried).length} retried after a stall; ${((Date.now() - started) / 1000).toFixed(1)} s`);
  process.exit(good ? 0 : 1);
}

const server = await serve(ui);
const url = 'http://127.0.0.1:' + server.address().port + '/';
// Ctrl+C, Ctrl+Break, a closed console window, a kill that asks. The line first: cleaning up takes some seconds.
for (const signal of ['SIGINT', 'SIGBREAK', 'SIGHUP', 'SIGTERM']) {
  process.on(signal, () => {
    console.log(signal + ': stopping the browsers and cleaning up');
    finish('stopped by ' + signal);
  });
}
process.on('uncaughtException', e => finish(e.stack || String(e)));
process.on('unhandledRejection', e => finish(e?.stack || String(e)));
setTimeout(() => finish('not finished after ' + DEADLINE_MS / 1000 + ' s'), DEADLINE_MS).unref();

const queue = [...CHECKS];
await Promise.all(Array.from({ length: AT_ONCE }, async () => {
  for (let check = queue.shift(); check; check = queue.shift()) {
    const result = await session(check, { url, edgePath, temp, shots, progress: state => running.set(check.name, state) });
    running.delete(check.name);
    results.push(result);
    console.log([`== ${result.name} (${result.seconds.toFixed(1)} s)`, ...(result.retried ? ['note: retried after a stall: ' + result.retried] : []),
      ...result.log].join('\n'));
  }
}));
server.close();
finish();
