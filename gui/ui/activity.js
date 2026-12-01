import { call } from './bridge.js';
import { $, h, asList, fmtSize } from './util.js';

const PAGE_SIZE = 100;
const FILTERS = [['synced', 'Synced'], ['failed', 'Failed'], ['all', 'All']];
const CONVERSION_PHASES = {
  checking: 'Checking the folder', 'last-sync': 'Syncing before the change', switching: 'Changing folder settings',
  'first-sync': 'Syncing in the new form', finishing: 'Checking the old copy'
};
const OUTCOMES = { synced: 'Synced', 'budget-cut': 'Transfer limit reached', failed: 'Needs attention', skipped: 'Skipped' };
const RUN_OUTCOMES = {
  failed: 'Needs attention', partial: 'Some folders need attention', 'budget-stopped': 'Transfer limit reached',
  'day-paused': 'Daily transfer limit reached', 'month-paused': 'Monthly transfer limit reached', 'migration-needed': 'Layout update required'
};
const RUN_PHASES = { checking: 'Checking folders', reconciling: 'Reconciling folders', syncing: 'Syncing', finishing: 'Finishing sync' };
const PHASES = {
  waiting: 'Waiting', listing: 'Comparing PC and PikPak', applying: 'Applying changes', validating: 'Checking the result'
};

export function activityProgress(file) {
  const { Bytes, Size } = file;
  return Number.isFinite(Bytes) && Number.isFinite(Size) && Size > 0 && Bytes >= 0 && Bytes <= Size ? Bytes : undefined;
}

export function activityPhase(folder, kind) {
  if (folder.Outcome) return OUTCOMES[folder.Outcome] || 'Finished';
  if (kind === 'interrupted') return 'Stopped before it finished';
  if (kind === 'finished') return 'Not reached in this run';
  return PHASES[folder.Phase] || 'Waiting';
}

export function currentActivityFolder(journal, run, currentRunId) {
  const status = run?.Run;
  if (!currentRunId || run?.Kind !== 'active' || status?.Phase !== 'syncing' ||
      status.RunId !== currentRunId || journal?.RunId !== currentRunId || journal.Finished) return undefined;

  const isInProgress = token => {
    const folder = journal.Folders?.[token];
    return !status.Done?.[token] && !folder?.Outcome &&
      ['listing', 'applying', 'validating'].includes(folder?.Phase);
  };
  if (journal.Folders?.[status.Current]) {
    return isInProgress(status.Current) ? journal.Folders[status.Current] : undefined;
  }
  const candidates = asList(journal.Order).filter(isInProgress);
  return candidates.length === 1 ? journal.Folders[candidates[0]] : undefined;
}

export function activityError(error) {
  return error?.code === 'bad-request' && /^Unknown action ['"]activity\.get['"]/.test(error.message)
    ? 'unsupported' : 'unavailable';
}

export function activityStatusKey(status) {
  return JSON.stringify([status?.RunId, status?.RunKind, status?.RunStamp, Boolean(status?.SyncRunning), status?.ConversionStamp, status?.PurgeStamp]);
}

export function canStartSync(status, pending, error) {
  return Boolean(status && !error && !pending && !status.SyncRunning &&
    !['running', 'signed-out', 'config-error'].includes(status.Situation));
}

export function failureAdvice(entry, folder, eligibility) {
  return entry?.Retryable && eligibility?.available && !eligibility.repair &&
    (!folder?.Outcome || folder.Outcome === 'budget-cut')
    ? 'The next eligible sync can try this file again once the other program releases it.'
    : '';
}

function size(bytes) {
  return bytes === 0 ? '0 B' : fmtSize(bytes);
}

function when(time) {
  const date = new Date(time);
  return time && !Number.isNaN(+date) ? date.toLocaleString([], { dateStyle: 'short', timeStyle: 'short' }) : '';
}

function fileRow(file) {
  const bytes = activityProgress(file);
  const label = file.Dir === 'up' ? 'Uploading' : file.Dir === 'down' ? 'Downloading' : 'Transferring';
  const amount = bytes === undefined ? '' : `${size(bytes)} of ${size(file.Size)}`;
  return h('li', {},
    h('div', { text: file.Path }),
    h('div', { class: 'small', text: [label, amount].filter(Boolean).join(' · ') }),
    h('progress', { max: bytes === undefined ? null : file.Size, value: bytes, 'aria-label': `${label} ${file.Path}`, 'aria-valuetext': amount || null }));
}

function renderCurrentFolder(section, folder) {
  section.hidden = !folder;
  if (!folder) {
    section.replaceChildren();
    return;
  }
  const phase = activityPhase(folder, 'active');
  const counts = folder.Phase === 'listing'
    ? [folder.Listed && `${folder.Listed.toLocaleString()} items listed`, folder.Checks && `${folder.Checks.toLocaleString()} checked`]
    : [];
  if (folder.BytesDone > 0) counts.push(`${size(folder.BytesDone)} transferred`);
  if (folder.FilesDone > 0) counts.push(`${folder.FilesDone.toLocaleString()} uploaded`);
  if (folder.FilesFailed > 0) counts.push(`${folder.FilesFailed.toLocaleString()} failed`);
  const active = asList(folder.Active);
  section.replaceChildren(...[
    h('strong', { text: folder.Name }), folder.Private && h('span', { class: 'small', text: ' · Encrypted' }),
    h('div', { class: 'small', text: [phase, ...counts.filter(Boolean)].join(' · ') }),
    folder.Reason && h('div', { class: 'small', text: folder.Reason }),
    !active.length &&
      h('progress', { 'aria-label': `${phase} in ${folder.Name}` }),
    active.length > 0 && h('ul', { class: 'activity-files' }, active.map(fileRow))
  ].filter(Boolean));
}

export function activityEventLabel(event) {
  if (event.Op === 'removal') {
    if (event.Scope === 'folder') {
      return {
        removed: 'Folder removed from PikPak', 'already-gone': 'Folder already absent from PikPak',
        failed: 'PikPak folder removal failed', interrupted: 'PikPak folder removal interrupted',
        unknown: 'PikPak folder removal status unknown'
      }[event.Outcome];
    }
    const side = event.Side === 'pc' ? 'this PC' : 'PikPak';
    if (event.Kind !== 'ok') return `Removal failed on ${side}`;
    return event.Fate === 'holding' ? `Moved to holding on ${side}` : `Removed from ${side}`;
  }
  if (event.Op === 'conversion') {
    const change = event.To === 'encrypted' ? 'Encryption change' : 'Decryption change';
    const changed = event.To === 'encrypted' ? 'Encrypted' : 'Made readable';
    if (event.Outcome === 'interrupted') return event.Switched ? `${changed} · sync interrupted` : `${change} interrupted`;
    if (event.Outcome === 'attention') return `${change} needs attention`;
    if (event.Outcome === 'unchanged') return `${change} stopped before switching`;
    return event.Outcome === 'follow-up' ? `${changed} · sync needs attention` : changed;
  }
  return event.Kind === 'attempt' ? 'Transfer attempt failed' : event.Kind === 'failed' ? 'Failed'
    : event.Dir === 'up' ? 'Uploaded' : event.Dir === 'down' ? 'Downloaded' : 'Copied';
}

function eventRow(event, folder, eligibility) {
  const oldCopy = event.Op === 'conversion' && event.Switched &&
    ({ pending: 'Old copy cleanup is pending', removed: 'Old copy removed', kept: 'Old copy kept', unverified: 'Old copy cleanup unconfirmed' })[event.OldCopy];
  return h('li', {},
    h('div', { text: event.Path }),
    h('div', { class: 'small', text: [folder?.Name, activityEventLabel(event), event.Private && 'Encrypted', oldCopy,
      event.Size >= 0 && event.Size != null && size(event.Size), when(event.T)].filter(Boolean).join(' · ') }),
    event.Reason && h('div', { class: 'small', text: event.Reason }),
    event.Scope === 'folder' && event.Op === 'removal' && event.Kind === 'failed' &&
      h('div', { class: 'small', text: 'Check the folder in PikPak before trying again.' }),
    event.Kind === 'failed' && failureAdvice(event, folder, eligibility) &&
      h('div', { class: 'small', text: failureAdvice(event, folder, eligibility) }));
}

export function initSyncActivity(root, { onExpand, onFolderHelp, getFolderEligibility }) {
  const toggle = $('.activity-toggle', root);
  const panel = $('#syncActivityPanel', root);
  const announcement = $('.activity-announcement', root);
  const currentFolder = $('.activity-current', root);
  const conversion = $('.activity-conversion', root);
  const removal = $('.activity-removal', root);
  const tabs = $('.activity-tabs', root);
  const events = $('.activity-events', root);
  const empty = $('.activity-empty', root);
  const omitted = $('.activity-omitted', root);
  const paging = $('.activity-paging', root);
  const prev = $('.activity-prev', root);
  const next = $('.activity-next', root);
  const help = $('.activity-help', root);
  const missingFailures = $('.activity-missing-failures', root);
  let expanded = false;
  let supported = true;
  let data;
  let filter = 'synced';
  let pageId = '';
  let pageBoundaries = [''];
  let cursor;
  let count = 0;
  let more = false;
  let generation = 0;
  let pending;
  let lastAnnouncement = '';
  let announcedAt = 0;
  let hasFailureHelp = false;
  let homeStatus;
  let starting;
  let fetchedKey;
  let purgeRequests = 0;
  let purgeTimer;

  try { expanded = localStorage.getItem('pikpak.activityExpanded') === 'true'; }
  catch { /* Storage can be unavailable. */ }

  function redrawShell() {
    const run = data?.run;
    const active = run?.Kind === 'active';
    const currentJob = asList(data?.conversions).find(job => job.Kind === 'active');
    const progress = run?.Run;
    const completed = Object.keys(progress?.Done || {}).length;
    const total = asList(progress?.Order).length;
    const liveFolders = data?.journal && data.journal.RunId === data.currentRunId ? Object.values(data.journal.Folders) : [];
    const uploaded = liveFolders.reduce((bytes, folder) => bytes + folder.BytesUploaded, 0);
    const shown = data?.journal;
    const failed = data?.failures?.count ?? shown?.Totals?.failed ?? 0;
    const hasFileActivity = data?.hasFileActivity ?? Boolean(shown?.Totals?.ok || shown?.Totals?.failed || shown?.Totals?.omitted);
    const fileDate = hasFileActivity && when(shown?.Finished || shown?.Updated || shown?.Started);
    const lastFiles = fileDate ? `Last file changes ${fileDate}` : '';
    const currentPhase = RUN_PHASES[progress?.Phase] || 'Syncing';
    const converting = currentJob ? (currentJob.To === 'encrypted' ? 'Encrypting folder' : 'Making folder readable')
      : homeStatus?.ConversionActive ? 'Changing folder encryption' : '';
    const removing = data?.purge ? data.purge.Kind === 'active' : homeStatus?.PurgeActive;
    const title = (starting ? 'Starting sync…' : '') || (removing ? 'Removing folder from PikPak' : '') || converting || (active
      ? (total ? `${currentPhase} · ${completed} of ${total} folders finished` : currentPhase)
      : run?.Kind === 'interrupted' ? 'Sync interrupted'
      : lastFiles || (progress?.Finished ? `Last sync ${when(progress.Finished)}` : 'Sync activity'));
    const summary = active ? uploaded > 0 && `${size(uploaded)} uploaded`
      : failed > 0 ? `${failed} file${failed === 1 ? '' : 's'} failed` : RUN_OUTCOMES[shown?.Result || (shown ? null : progress?.Result)];
    const secondaryDate = !active && lastFiles !== title ? lastFiles : '';
    toggle.textContent = [title, secondaryDate, summary].filter(Boolean).join(' · ');
    root.hidden = !supported || !data;
    panel.hidden = !expanded;
    toggle.setAttribute('aria-expanded', String(expanded));
    const state = [title, progress?.Phase, progress?.Current, currentJob?.Phase, failed, secondaryDate].join('|');
    if (state !== lastAnnouncement && Date.now() - announcedAt >= 10000) {
      announcement.textContent = [title, secondaryDate].filter(Boolean).join(' · ');
      lastAnnouncement = state;
      announcedAt = Date.now();
    }
  }

  function redraw() {
    redrawShell();
    if (!expanded) return;
    const journal = data?.journal;
    renderCurrentFolder(currentFolder, currentActivityFolder(journal, data?.run, data?.currentRunId));
    const job = asList(data?.conversions).find(item => item.Kind === 'active');
    conversion.hidden = !job;
    if (job) {
      const phase = CONVERSION_PHASES[job.Phase];
      conversion.replaceChildren(h('strong', { text: job.Name }), h('div', { class: 'small', text: phase }),
        h('progress', { 'aria-label': phase }));
    } else conversion.replaceChildren();
    const purge = data?.purge;
    removal.hidden = purge?.Kind !== 'active';
    if (removal.hidden) removal.replaceChildren();
    else {
      const phase = 'Removing folder from PikPak';
      removal.replaceChildren(...[
        h('strong', { text: purge.Name }),
        purge.Private && h('span', { class: 'small', text: ' · Encrypted' }),
        h('div', { class: 'small', text: phase }),
        h('progress', { 'aria-label': phase })
      ].filter(Boolean));
    }
    const failed = data?.failures?.count || 0;
    const totalFailed = failed + (data?.conversionFailures || 0) + (data?.purgeFailures || 0);
    tabButtons[1].textContent = totalFailed ? `Failed (${totalFailed})` : 'Failed';
    for (const tab of tabButtons) {
      const selected = tab.dataset.filter === filter;
      tab.setAttribute('aria-selected', String(selected));
      tab.tabIndex = selected ? 0 : -1;
    }
    $('#activityFilePanel', root).setAttribute('aria-labelledby', 'activity-tab-' + filter);
    empty.hidden = count > 0;
    empty.textContent = filter === 'synced' ? 'No completed changes on this page.' : filter === 'failed'
      ? 'No failures on this page.' : 'No activity on this page.';
    const dropped = journal?.Totals?.omitted || 0;
    const untrackedRemovals = journal?.Totals?.untrackedRemovals || 0;
    omitted.hidden = dropped === 0 && untrackedRemovals === 0;
    omitted.textContent = [
      dropped > 0 && `${dropped.toLocaleString()} file events were omitted from this run’s history.`,
      untrackedRemovals > 0 && `${untrackedRemovals.toLocaleString()} queued removals exceeded the tracking limit.`
    ].filter(Boolean).join(' ');
    const untracked = data?.failures?.omitted || 0;
    missingFailures.hidden = untracked === 0;
    missingFailures.textContent = `${failed.toLocaleString()} unresolved files are listed. ${untracked.toLocaleString()} additional failure observations could not be tracked.`;
    paging.hidden = !more && pageBoundaries.length === 1;
    prev.disabled = pageBoundaries.length === 1;
    next.disabled = !more;
    hasFailureHelp = asList(journal?.Order).find(token =>
      journal.Folders?.[token]?.Outcome === 'failed' && getFolderEligibility(token)?.canRepair);
    help.hidden = !hasFailureHelp;
  }

  function clearPage() {
    generation++;
    cursor = null;
    count = 0;
    more = false;
    events.replaceChildren();
  }

  function poll(force = true) {
    if (!supported || document.hidden) return Promise.resolve();
    if (pending) return pending;
    const key = activityStatusKey(homeStatus);
    if (!force && data && fetchedKey === key && !(expanded && homeStatus?.RunKind === 'active')) return Promise.resolve();
    const requestedGeneration = generation;
    pending = call('activity.get', {
      cursorRunId: pageId || undefined, before: pageBoundaries.at(-1) || undefined,
      limit: PAGE_SIZE, filter, sort: 'newest', events: expanded
    }).then(result => {
      if (requestedGeneration !== generation) return;
      data = result;
      fetchedKey = key;
      const id = data.runId || '';
      if (pageId !== id) {
        clearPage();
        pageBoundaries = [''];
        pageId = id;
      }
      const incoming = asList(data.events);
      if (expanded) {
        // The first page follows live work. Older pages retain their exclusive time/key boundary.
        events.replaceChildren(...incoming.map(event =>
          eventRow(event, data.journal?.Folders?.[event.Tok],
            data.runId === data.currentRunId ? getFolderEligibility(event.Tok) : null)));
        count = incoming.length;
        cursor = data.nextBefore;
        more = data.more;
      }
      redraw();
    }).catch(error => {
      if (activityError(error) === 'unsupported') {
        supported = false;
        redrawShell();
      }
    }).finally(() => {
      pending = null;
      if (requestedGeneration !== generation && expanded) poll();
      else if (key !== activityStatusKey(homeStatus)) poll(false);
    });
    return pending;
  }

  function setExpanded(value) {
    expanded = value;
    try { localStorage.setItem('pikpak.activityExpanded', String(value)); }
    catch { /* The preference still applies to this window. */ }
    redraw();
    if (expanded) {
      // Invalidate a collapsed read before asking for events.
      generation++;
      poll();
      onExpand();
    }
  }

  function setFilter(value) {
    if (value === filter) return;
    filter = value;
    pageBoundaries = [''];
    clearPage();
    redraw();
    poll();
  }

  const tabButtons = FILTERS.map(([key, label]) => h('button', {
    role: 'tab', class: 'btn btn-quiet', id: 'activity-tab-' + key, 'aria-controls': 'activityFilePanel',
    'data-filter': key, text: label, onclick: () => setFilter(key)
  }));
  tabs.append(...tabButtons);
  tabs.addEventListener('keydown', e => {
    const index = tabButtons.indexOf(e.target);
    if (index < 0) return;
    const destination = { ArrowLeft: (index + 2) % 3, ArrowRight: (index + 1) % 3, Home: 0, End: 2 }[e.key];
    if (destination === undefined) return;
    e.preventDefault();
    const tab = tabButtons[destination];
    tab.focus();
    setFilter(tab.dataset.filter);
  });
  toggle.addEventListener('click', () => setExpanded(!expanded));
  root.addEventListener('keydown', e => {
    if (expanded && e.key === 'Escape') { e.stopPropagation(); setExpanded(false); toggle.focus(); }
  });
  next.addEventListener('click', () => {
    if (!more) return;
    if (!cursor) return;
    pageBoundaries.push(cursor);
    clearPage();
    poll();
  });
  prev.addEventListener('click', () => {
    if (pageBoundaries.length === 1) return;
    pageBoundaries.pop();
    clearPage();
    poll();
  });
  help.addEventListener('click', () => {
    if (!hasFailureHelp || !getFolderEligibility(hasFailureHelp)?.canRepair) return;
    setExpanded(false);
    onFolderHelp(hasFailureHelp);
  });

  return {
    refresh(status, pendingRun) {
      homeStatus = status;
      starting = Boolean(pendingRun);
      redraw();
      return poll(false);
    },
    onPurgeRequest(delta) {
      purgeRequests += delta;
      if (delta > 0 && purgeRequests === 1) {
        // Read the journal directly while the write is in flight, without an account status refresh.
        purgeTimer = setInterval(() => poll(), 3000);
      } else if (!purgeRequests) {
        clearInterval(purgeTimer);
        // A read already in flight may have missed the terminal outcome.
        Promise.resolve(pending).then(() => poll());
      }
    },
    get expanded() { return expanded && supported; }
  };
}
