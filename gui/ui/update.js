// App updates: the Home banner and Settings "App updates". Rust does the network and file work; this page
// decides when to ask. It only reads the sync status Home already has and never starts or stops a sync.

import { openUrl, listen } from './bridge.js';
import { ELLIPSIS, $, h, asList, messageOf, fmtDay } from './util.js';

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
  return 'Update to ' + version + ' will start when ' + (why === 'sync' ? 'the sync finishes.' : 'PikPak Sync finishes what it is doing.');
}

const errorText = (e, fallback) => (typeof e === 'string' ? e : messageOf(e, fallback));
const hasPage = () => typeof document !== 'undefined';

const saveDialog = defaultPath => window.__TAURI__.dialog.save(
  { title: 'Save a copy of PikPak Sync', defaultPath, filters: [{ name: 'Program', extensions: ['exe'] }] });

/** The instance the Settings hooks below talk to. */
let current = null;

export function createUpdates({ invoke, say, confirmBox, now = Date.now, pickDest = saveDialog }) {
  let state = null;       // update_state()
  let lastCheck;          // when this run last asked GitHub
  let job = null;         // {version, phase: 'downloading' | 'saving' | 'waiting' | 'installing', why, done, total}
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
    if (checkDue(lastCheck, now())) check().catch(() => {}); // a quiet check that fails shows nothing
    if (job?.phase === 'waiting') {
      if (why === 'idle') install();
      else { job.why = why; render(); }
    }
  }

  async function checkNow() {
    say('updMsg', 'Checking' + ELLIPSIS, 'busy');
    try {
      const feed = await check();
      say('updMsg', feed.latest ? 'PikPak Sync ' + feed.latest + ' is available.' : 'You have the newest version.');
    } catch (e) {
      say('updMsg', errorText(e, 'Couldn’t reach GitHub. Try again later.'), 'problem');
    }
  }

  /** Runs one download with its progress. False when it failed or was cancelled. */
  async function download(mine, command, args) {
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
      if (job === mine) await invoke(command, args);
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
    const body = !hasPage() ? [] : [
      h('p', { text: 'PikPak Sync closes and opens again on the new version. Your folders and settings stay as they are.' }),
      h('p', { text: 'Before you update, check that all your folders have finished syncing.' })
    ];
    if (!await confirmBox({ title: 'Update to ' + version + '?', body, ok: 'Update' }) || job) return;
    const mine = { version, phase: 'downloading' };
    if (!await download(mine, 'update_download', { version })) return;
    mine.phase = 'waiting';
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

  async function saveCopy(version) {
    if (job) return;
    const dest = await pickDest('PikPak-Sync-v' + version + '-windows-x64.exe');
    if (!dest || job) return;
    if (!await download({ version, phase: 'saving' }, 'update_save_copy', { version, dest })) return;
    job = null;
    say('updMsg', 'Saved a copy of ' + version + ' to ' + dest + '.');
    render();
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

  function renderBanner() {
    if (!hasPage()) return;
    const feed = state?.feed;   // the banner: only a newer release that is not a prerelease
    const found = !state?.off && asList(feed?.releases).find(r => r.version === feed.latest && r.relation === 'newer' && !r.prerelease);
    const shown = found || (job && job.phase !== 'saving');
    $('#updateBanner').hidden = !shown;
    if (!shown) return;
    const named = (job?.phase !== 'saving' && job?.version) || found.version;
    const notes = asList(feed?.releases).find(r => r.version === named);
    $('#updateBannerTitle').textContent = 'PikPak Sync ' + named + ' is available.';
    Object.assign($('#updateBannerNotes'), { hidden: !notes }).dataset.url = notes?.notesUrl || '';
    Object.assign($('#updateBannerGo'), { hidden: !found || !!job }).dataset.version = found ? found.version : '';
    showJob('#updateBannerNote', '#updateBannerCancel');
  }

  function row(r) {
    const button = (text, run, primary) =>
      h('button', { class: primary ? 'btn btn-primary' : 'btn', text, disabled: !!job, onclick: () => run(r.version) });
    const label = [r.version, fmtDay(String(r.date || '').slice(0, 10)), r.relation === 'current' ? 'installed' : '', r.prerelease ? 'prerelease' : '']
      .filter(Boolean).join(' · ');
    return h('div', { class: 'srow' },
      h('span', {}, label + ' ',
        h('button', { class: 'btn btn-quiet', text: 'What’s new', onclick: () => openUrl(r.notesUrl).catch(() => {}) })),
      h('span', { class: 'row-actions' },
        !r.installable ? h('span', { class: 'small', text: 'No verified download' }) : null,
        r.installable && !state.off && r.relation === 'newer' ? button('Update' + ELLIPSIS, update, true) : null,
        r.installable && !state.off ? button('Save a copy' + ELLIPSIS, saveCopy) : null));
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
    const rows = asList(state.feed?.releases).map(row);
    $('#updList').hidden = !rows.length;
    $('#updList').replaceChildren(...rows);
    $('#updNote').textContent = 'PikPak Sync looks for new versions on GitHub once a day and downloads only when you click. An update '
      + 'keeps the previous version next to the app as ' + state.oldName + '; delete it whenever you like once the new version works. '
      + 'The next update replaces it. Downloads use ' + exe.replace(/\.exe$/i, '.download') + ' in the same folder.';
    showJob('#updJob', '#updCancel');
  }

  return (current = { onStatus, checkNow, update, cancel, saveCopy, renderSettings, renderBanner, refresh });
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
  click('#updateBannerGo', b => current.update(b.dataset.version));
  click('#updateBannerNotes', b => openUrl(b.dataset.url).catch(() => {}));
}
