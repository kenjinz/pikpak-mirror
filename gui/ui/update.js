// App updates: the Home banner and Settings "App updates". Rust does the network and file work; this page
// decides when to ask. It only reads the sync status Home already has and never starts or stops a sync.

import { openUrl, listen } from './bridge.js';
import { ELLIPSIS, $, h, messageOf } from './util.js';

const DAY = 24 * 60 * 60 * 1000;
const MB = 1024 * 1024;

/** 'idle', or why an install must wait. A failed status read is 'unknown', whatever an older status said. */
export function idleFrom(status, error) {
  if (error || !status) return 'unknown';
  if (status.SyncRunning || status.Situation === 'running') return 'sync';
  if (status.ConversionActive) return 'conversion';
  return status.PurgeActive ? 'purge' : 'idle';
}

export const checkDue = (lastAt, now) => lastAt === undefined || lastAt === null || now - lastAt >= DAY;

function waitingText(version, why) {
  if (why === 'unknown') return 'PikPak Sync can’t tell whether a sync is running, so the update to ' + version + ' waits.';
  if (why === 'folders') return 'Update to ' + version + ' will start when your folder changes are finished.';
  return 'Update to ' + version + ' will start when ' + (why === 'sync' ? 'the sync finishes.' : 'PikPak Sync finishes what it is doing.');
}

const errorText = (e, fallback) => (typeof e === 'string' ? e : messageOf(e, fallback));
const hasPage = () => typeof document !== 'undefined';

/** The instance the Settings hooks below talk to. */
let current = null;

export function createUpdates({ invoke, say, confirmBox, now = Date.now, listBusy = () => false }) {
  let state = null;       // update_state()
  let lastCheck;          // when this run last asked GitHub
  let job = null;         // {version, notesUrl, phase: 'downloading' | 'waiting' | 'installing', why, done, total}
  let why = 'unknown';    // idleFrom of the last status poll

  const tell = (text, kind) => { say('homeMsg', text, kind); say('updMsg', text, kind); };
  const problem = text => tell(text, 'problem');
  const render = () => { renderBanner(); renderSettings(); };

  async function refresh() {
    try { state = await invoke('update_state'); } catch (e) { /* keep what is shown */ }
    render();
  }

  async function check() {
    lastCheck = now();
    const feed = await invoke('update_check');
    state = { ...(state || await invoke('update_state')), feed };
    render();
    return feed;
  }

  function onStatus(status, error) {
    why = idleFrom(status, error);
    if (why === 'idle' && listBusy()) why = 'folders';
    if (checkDue(lastCheck, now())) check().catch(() => {}); // a quiet check that fails shows nothing
    if (job?.phase === 'waiting') {
      if (why === 'idle') install();
      else { job.why = why; render(); }
    }
  }

  /** The Settings button. A newer version shows as its own row, so only the other answers need a message. */
  async function checkNow() {
    say('updMsg', 'Checking' + ELLIPSIS, 'busy');
    try {
      const feed = await check();
      say('updMsg', feed.latest ? '' : 'You have the newest version.');
    } catch (e) {
      say('updMsg', errorText(e, 'Couldn’t reach GitHub. Try again later.'), 'problem');
    }
  }

  /** Runs one download with its progress. False when it failed or was cancelled. */
  async function download(mine) {
    job = mine;
    tell('');
    render();
    let off;
    try {
      if (hasPage()) off = await listen('update-progress', ({ payload: p }) => {
        if (job !== mine || p.version !== mine.version) return;
        mine.done = p.done;
        mine.total = p.total;
        render();
      });
      if (job === mine) await invoke('update_download', { version: mine.version });
    } catch (e) {
      if (job === mine) {
        job = null;
        problem(errorText(e, 'The download didn’t work. Try again later.'));
        render();
      }
    } finally {
      off?.();
    }
    return job === mine;
  }

  async function update(version) {
    if (job) return;
    const latest = state?.feed?.latest;
    const notesUrl = latest?.version === version ? latest.notesUrl : '';
    const body = !hasPage() ? [] : [
      h('p', { text: 'PikPak Sync closes and opens again on the new version. Your folders and settings stay as they are.' }),
      h('p', { text: 'Before you update, check that all your folders have finished syncing.' })
    ];
    if (!await confirmBox({ title: 'Update to ' + version + '?', body, ok: 'Update' }) || job) return;
    const mine = { version, notesUrl, phase: 'downloading' };
    if (!await download(mine)) return;
    mine.phase = 'waiting';
    if (why === 'idle' && listBusy()) why = 'folders';
    mine.why = why === 'idle' ? 'app' : why;
    render();
    if (why === 'idle') install();
  }

  async function install() {
    const mine = job;
    mine.phase = 'installing';
    render();
    try {
      const answer = await invoke('update_install', { version: mine.version, minimized: hasPage() && document.hidden });
      if (job !== mine || !answer?.busy) return; // cancelled, or restarting
      mine.phase = 'waiting';
      mine.why = answer.busy;
    } catch (e) {
      if (job !== mine) return;
      job = null;
      problem(errorText(e, 'The update couldn’t replace the app. You still have the version you were using.'));
    }
    render();
  }

  async function cancel() {
    job = null;
    render();
    await invoke('update_cancel');
    await refresh();
  }

  function jobText() {
    if (!job) return '';
    if (job.phase === 'waiting') return waitingText(job.version, job.why);
    if (job.phase === 'installing') return 'Updating to ' + job.version + ELLIPSIS;
    const size = job.total ? ' ' + Math.round(job.done / MB) + ' of ' + Math.round(job.total / MB) + ' MB' : '';
    return 'Downloading ' + job.version + ELLIPSIS + size;
  }

  function showJob(textId, cancelId) {
    const text = $(textId);
    text.textContent = jobText();
    text.hidden = !job;
    $(cancelId).hidden = !job || job.phase === 'installing';
  }

  /** The banner or the Settings row: the version being installed, or else the newer one found. */
  function renderFound(id, shown) {
    $(id).hidden = !shown;
    if (!shown) return;
    $(id + 'Title').textContent = 'PikPak Sync ' + shown.version + ' is available.';
    Object.assign($(id + 'Notes'), { hidden: !shown.notesUrl }).dataset.url = shown.notesUrl;
    Object.assign($(id + 'Go'), { hidden: !!job || !!state?.off }).dataset.version = shown.version;
  }

  function renderBanner() {
    if (!hasPage()) return;
    renderFound('#updateBanner', job || (state?.off ? null : state?.feed?.latest));
    showJob('#updateBannerNote', '#updateBannerCancel');
  }

  function renderSettings() {
    if (!hasPage() || !state) return;
    const exe = state.exeName;
    $('#updCurrent').textContent = 'Version ' + state.current;
    const off = {
      dev: 'Updates are off in development builds.',
      preview: 'Updates are off in preview mode.',
      'old-copy': 'This is the previous version, kept by an update. Open ' + exe + ' instead. To go back to this version: quit, delete '
        + exe + ', and open this file again.'
    }[state.off] || '';
    $('#updOff').textContent = off;
    $('#updOff').hidden = !off;
    const at = state.feed?.checkedAt;
    $('#updChecked').textContent = at ? 'Last checked ' + new Date(at).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' }) + '.' : '';
    renderFound('#updFound', job || state.feed?.latest);
    $('#updNote').textContent = 'PikPak Sync looks for new versions on GitHub once a day and downloads only when you click. An update '
      + 'keeps the previous version next to the app as ' + state.oldName + ' until the new version has started and works, then deletes it. '
      + 'Downloads use ' + exe.replace(/\.exe$/i, '.download') + ' in the same folder.';
    showJob('#updJob', '#updCancel');
  }

  return (current = { onStatus, checkNow, update, cancel, renderSettings, renderBanner, refresh });
}

/** Settings opened: show what Rust already knows (no network). */
export function showUpdateSection() {
  return current?.refresh();
}

export function wireUpdates() {
  const click = (id, run) => $(id).addEventListener('click', ev => run(ev.currentTarget));
  click('#updCheck', () => current.checkNow());
  click('#updCancel', () => current.cancel());
  click('#updateBannerCancel', () => current.cancel());
  for (const id of ['#updateBanner', '#updFound']) {
    click(id + 'Go', b => current.update(b.dataset.version));
    click(id + 'Notes', b => openUrl(b.dataset.url).catch(() => {}));
  }
}
