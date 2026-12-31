// One check session: its own headless Edge (driven over the DevTools protocol, no packages) on the preview page.
import { spawn, spawnSync } from 'node:child_process';
import { existsSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { rm } from 'node:fs/promises';
import { join } from 'node:path';
import { pageHooks, extraFolders } from './page.mjs';

/** The Edge to run: the EDGE variable, or one of the usual Windows installs. Throws when there is none. */
export function findEdge(env = process.env) {
  if (env.EDGE) {
    if (existsSync(env.EDGE)) return env.EDGE;
    throw new Error('EDGE points to a file that is not there: ' + env.EDGE);
  }
  const places = [env['ProgramFiles(x86)'], env.ProgramFiles, env.LOCALAPPDATA].filter(Boolean)
    .map(p => join(p, 'Microsoft', 'Edge', 'Application', 'msedge.exe'));
  const found = places.find(p => existsSync(p));
  if (found) return found;
  throw new Error('Microsoft Edge was not found. Set the EDGE variable to msedge.exe. Looked at: ' + places.join('; '));
}

// A busy machine makes a session slow, not stuck, so there is no limit on a whole session: each protocol call (and the
// launch) has its own. run.mjs has the limit on the run as a whole.
const CALL_MS = 30000;
const STALL = 'no answer in ';
const within = (p, what, ms = CALL_MS) => {
  let t;
  const late = new Promise((_, no) => { t = setTimeout(() => no(new Error(STALL + ms / 1000 + ' s: ' + what)), ms); });
  return Promise.race([p, late]).finally(() => clearTimeout(t));
};

// The browsers still up, so that run.mjs can stop them however the run ends.
const live = new Set();
export function stopBrowsers() {
  for (const edge of live) spawnSync('taskkill', ['/T', '/F', '/PID', String(edge.pid)], { stdio: 'ignore' });
  live.clear();
}
// Edge's helper processes can hold files of a profile for some seconds after it has exited, hence the retries.
const RM = { recursive: true, force: true, maxRetries: 10, retryDelay: 200 };
export const removeDir = dir => {
  try { rmSync(dir, RM); } catch { /* run.mjs names what is left */ }
};

/**
 * Runs one session: check.run(tools) against the page at url. A call Edge never answers is a stall; the session is then
 * run once more and says so, but only if the stall was its one failure, so a retry cannot drop a failed check.
 */
export async function session(check, run) {
  const first = await attempt(check, run);
  if (first.failed.length !== 1 || !first.failed[0].includes(STALL)) return first;
  const again = await attempt(check, run);
  again.retried = first.failed[0].slice(0, 300);
  return again;
}

async function attempt(check, { url, edgePath, temp, shots, progress }) {
  const log = [], failed = [], pictures = [];
  const slug = check.name.replace(/\W+/g, '-');
  const began = Date.now();
  let total = 0, lastStep = 'starting Edge', finished = false, capture = null, failureShot = false;
  // So that run.mjs can still count and name the checks of a session it has to give up on.
  progress(() => ({ doing: lastStep, total, failed }));

  const ok = (what, good, got) => {
    total++;
    log.push((good ? 'ok   ' : 'FAIL ') + what + (good ? '' : '  got ' + JSON.stringify(got)));
    if (good) return;
    failed.push(log.at(-1).slice(5));
    // A picture of the first failure.
    if (capture && !failureShot) { failureShot = true; pictures.push(capture(slug + '-failure.png').catch(() => {})); }
  };

  const profile = mkdtempSync(join(temp, 'profile-'));
  const edge = spawn(edgePath, ['--headless=new', '--remote-debugging-port=0', '--user-data-dir=' + profile, '--no-first-run',
    '--disable-background-timer-throttling', '--disable-renderer-backgrounding', '--disable-backgrounding-occluded-windows',
    '--disable-features=CalculateNativeWinOcclusion', '--window-size=1100,800', 'about:blank']);
  live.add(edge);
  const closed = new Promise(r => { edge.on('exit', r); edge.on('error', r); });
  try {
    const browser = await within(new Promise((yes, no) => {
      let text = '';
      edge.stderr.on('data', d => { text += d; const m = text.match(/ws:\/\/[^\s]+/); if (m) yes(m[0]); });
      edge.on('error', no);
      edge.on('exit', () => no(new Error('Edge closed: ' + text)));
    }), 'Edge start');
    const base = browser.replace(/^ws/, 'http').replace(/\/devtools.*/, '');
    const page = (await within(fetch(base + '/json').then(r => r.json()), 'page list')).find(x => x.type === 'page');
    const ws = new WebSocket(page.webSocketDebuggerUrl);
    await within(new Promise(r => { ws.onopen = r; }), 'socket');
    let id = 0;
    const waiting = new Map();
    ws.onmessage = m => {
      const d = JSON.parse(m.data);
      if (d.id) { waiting.get(d.id)(d); waiting.delete(d.id); }
      else if (d.method === 'Runtime.exceptionThrown') ok('no page error', false, d.params.exceptionDetails.exception?.description);
    };
    const send = (method, params = {}) => within(new Promise(r => { waiting.set(++id, r); ws.send(JSON.stringify({ id, method, params })); }),
      method + ' ' + (params.type || '') + ' during ' + lastStep.slice(0, 200));
    const sleep = ms => new Promise(r => setTimeout(r, ms));
    const ev = async expression => {
      lastStep = expression;
      const r = await send('Runtime.evaluate', { expression, awaitPromise: true, returnByValue: true });
      if (r.result.exceptionDetails) throw new Error(expression + '\n' + r.result.exceptionDetails.exception?.description);
      return r.result.result.value;
    };
    const screenshot = async () => (await send('Page.captureScreenshot', { format: 'png' })).result.data;
    capture = async file => writeFileSync(join(temp, file), Buffer.from(await screenshot(), 'base64'));
    // Only with --shots. frame() draws one and drops it: headless Edge can hold back an event until a frame is drawn.
    const shot = async file => { if (shots) await capture(slug + '-' + file); };
    const frame = async () => { await screenshot(); };
    const size = async (width, height) => {
      await send('Emulation.setDeviceMetricsOverride', { width, height, deviceScaleFactor: 1, mobile: false });
      await sleep(60);
    };
    const key = async (k, code = k, vk = 0, text, modifiers = 0) => {
      await send('Input.dispatchKeyEvent', { type: 'keyDown', key: k, code, windowsVirtualKeyCode: vk, text, modifiers });
      await send('Input.dispatchKeyEvent', { type: 'keyUp', key: k, code, windowsVirtualKeyCode: vk, modifiers });
    };
    // Escape, then a turn of the page's timers: closing a menu redraws the rows it held back, which must not happen
    // between aiming at the next control and pressing it.
    const esc = async () => { await key('Escape', 'Escape', 27); await ev('new Promise(r=>setTimeout(r,0))'); };
    const hover = async el => {
      const [x, y] = await ev(`(()=>{const e=${el};e.scrollIntoView({block:'nearest'});const b=e.getBoundingClientRect();return [b.x+b.width/2,b.y+b.height/2]})()`);
      await send('Input.dispatchMouseEvent', { type: 'mouseMoved', x, y });
    };
    const until = async (e, ms = 20000) => {
      const t = Date.now();
      while (Date.now() - t < ms) { if (await ev(`!!(${e})`)) return true; await sleep(20); }
      return false;
    };
    // Every call the page made is answered, and the page has drawn.
    const idle = async () => {
      if (!await until('fake.done===fake.calls.length')) ok('the page settles', false, await ev('fake.calls.slice(-4)'));
      await sleep(30);
    };
    // A status poll, as when the window gets the focus again. Date.now is moved on so the app does not skip it. False, and a
    // failed check, when the app reads no status: a check of what survives a poll would pass with nothing redrawn.
    const poll = async () => {
      await ev(`(()=>{window.__n=fake.calls.filter(c=>c[0]==='status').length;window.__now=window.__now||Date.now.bind(Date);window.__skew=(window.__skew||0)+5000;const s=window.__skew;Date.now=()=>window.__now()+s;window.dispatchEvent(new Event('focus'))})()`);
      const polled = await until("fake.calls.filter(c=>c[0]==='status').length>window.__n", 5000);
      if (!polled) ok('a poll reads the status', false, await ev('fake.calls.slice(-4)'));
      await idle();
      return polled;
    };
    // A real click: press and release at one point. No mouseMoved: it is answered with the next drawn frame, and
    // headless Edge at times draws one only every few seconds.
    const clickAt = async (x, y) => {
      for (const type of ['mousePressed', 'mouseReleased']) await send('Input.dispatchMouseEvent', { type, x, y, button: 'left', clickCount: 1 });
    };
    // press(el): a click that must reach the control. A click that reaches anything else fails, and is never tried again.
    const press = async el => {
      const p = await ev(`(()=>{const e=${el};const hit=()=>{const b=e.getBoundingClientRect(),x=b.x+b.width/2,y=b.y+b.height/2,t=document.elementFromPoint(x,y);return {x,y,ok:!!t&&(t===e||e.contains(t))}};
        e.scrollIntoView({block:'nearest',inline:'nearest'});let h=hit();if(!h.ok){e.scrollIntoView({block:'center'});h=hit()}if(h.ok)aim(e);return h})()`);
      if (!p.ok) { ok('the control can be clicked: ' + el.slice(-140), false, p); await ev(`(${el}).click()`); return; }
      await clickAt(p.x, p.y);
      const missed = await ev('missed()');
      if (missed) ok('the click landed on the control: ' + el.slice(-140), false, missed);
    };
    const click = async el => { await press(el); await idle(); };

    // row(path): the row of the folder at path.
    const row = p => `[...document.querySelectorAll('#homeFolders [data-folder-key]')].find(r=>r.dataset.folderKey.endsWith(${JSON.stringify('|' + p.toLowerCase())}))`;
    const where = () => ev(`[...document.querySelectorAll('.crumb')].map(e=>e.textContent).join('/')`);
    const home = async () => { if (await ev(`!!document.querySelector('button.crumb')`)) await click(`document.querySelector('button.crumb')`); else await idle(); };
    const open = async p => { await click(`(${row(p)}).querySelector('.hname')`); };
    // From Home, opens the levels above path, so its row is drawn.
    const show = async p => {
      const parts = p.split('\\');
      await home();
      for (let i = 2; i < parts.length; i++) await open(parts.slice(0, i).join('\\'));
      if (!await until(row(p))) throw new Error('no row for ' + p);
    };

    lastStep = 'loading the page';
    await send('Page.enable'); await send('Runtime.enable'); await size(1100, 800);
    // Focused from the start. Otherwise the first press focuses the page and the app polls on 'focus' (if 3 s have passed,
    // as on a busy machine): a status read no check asked for, drawn once the button is up.
    await send('Emulation.setFocusEmulationEnabled', { enabled: true });
    await send('Page.navigate', { url });
    if (!await until("window.fake && document.querySelector('#homeFolders .more')")) throw new Error('page did not load');
    await ev(`(${pageHooks})();${check.plain ? '' : `(${extraFolders})();`}fake.delay=5`);
    await poll();

    await check.run({ send, ev, sleep, size, shot, frame, key, esc, hover, ok, until, idle, poll, row, where, home, open, show, clickAt, press, click });
    finished = true;
    lastStep = 'closing Edge';
    await Promise.all(pictures);
    await send('Browser.close').catch(() => {});
  } catch (e) {
    ok(check.name + ': ran to the end', false, e.message.slice(0, 600));
  }
  await Promise.all(pictures);
  lastStep = 'waiting for Edge to exit';
  await within(closed, 'Edge exit', 5000).catch(() => {});
  if (edge.exitCode === null) spawnSync('taskkill', ['/T', '/F', '/PID', String(edge.pid)], { stdio: 'ignore' });
  live.delete(edge);
  // Without blocking, so the other sessions go on meanwhile.
  await rm(profile, RM).catch(() => {});
  return { name: check.name, log, failed, total, finished, seconds: (Date.now() - began) / 1000 };
}
