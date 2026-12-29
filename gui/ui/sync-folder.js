export function scopeText(answer) {
  const { name, partOf } = answer.scope;
  if (answer.queued) return `${name} is queued for sync.`;
  const scope = partOf ? `${name}, which ${partOf} is part of` : name;
  return `Syncing ${scope}. It runs in the background.`;
}

const detectionReasons = {
  'too-large': 'the folder takes too long to scan',
  'list-failed': 'the folder could not be read',
  'baseline-write-failed': 'the last scan could not be saved',
  'queue-corrupt': 'the pending sync queue needs recovery',
  'watch-off': 'the Windows watch task is off or missing',
  'watch-overdue': 'the Windows watch task has not reported recently',
  'watch-failed': 'the last watch check could not finish',
  'sync-paused': 'syncing is paused',
  layout: 'PikPak needs to be reorganised',
};

export function detectionText(cd) {
  if (!cd) return null;
  const reasonText = reason => detectionReasons[reason] || 'change detection needs a recheck';
  if (cd.Mode === 'off') {
    return `Watching this PC for changes is off: ${reasonText(cd.Reason || cd.LastError)}. Changes are found at the next full sync.`;
  }
  const untrusted = Array.isArray(cd.Untrusted) ? cd.Untrusted : [];
  if (untrusted.length) {
    const reasons = Array.from(new Set(untrusted.map(folder => reasonText(folder.Reason))));
    const count = untrusted.length;
    return `Changes on this PC in ${count} folder${count === 1 ? '' : 's'} are found at the next full sync (${reasons.join(', ')}).`;
  }
  if (cd.LastError) {
    return `Watching this PC for changes is off: ${reasonText(cd.LastError)}. Changes are found at the next full sync.`;
  }
  return null;
}

const MONTHS = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

// "14:02" today, "3 Dec 14:02" on another day (local time). null for an unreadable time.
export function clockText(iso, now = new Date()) {
  const d = new Date(iso);
  if (!iso || Number.isNaN(d.getTime())) return null;
  const time = `${String(d.getHours()).padStart(2, '0')}:${String(d.getMinutes()).padStart(2, '0')}`;
  const sameDay = d.getFullYear() === now.getFullYear() && d.getMonth() === now.getMonth() && d.getDate() === now.getDate();
  return sameDay ? time : `${d.getDate()} ${MONTHS[d.getMonth()]} ${time}`;
}

// The Home line that answers "is what I saved in PikPak yet?". Quiet whenever detectionText has a warning
// to give, or while a folder still waits for a recheck, so it never claims more than the watch task knows.
export function pendingText(cd, status, now = new Date()) {
  if (!cd || cd.Mode === 'off' || cd.LastError) return null;
  const waiting = Number(cd.Waiting) || 0;
  if (waiting > 0) {
    const since = clockText(cd.WaitingSince, now);
    let text = `Changes in ${waiting} folder${waiting === 1 ? '' : 's'} on this PC are not in PikPak yet`;
    text += since ? ` (since ${since}).` : '.';
    const day = status?.Day;
    const dayFull = day && day.BudgetGB != null && Number(day.UsedGB) >= Number(day.BudgetGB);
    if (dayFull) text += " They upload after today's transfer limit resets.";
    else if (status?.SyncRunning) text += ' A sync is running now.';
    else text += ' They upload at the next check, within about 5 minutes.';
    return text;
  }
  const untrusted = Array.isArray(cd.Untrusted) ? cd.Untrusted : [];
  if (untrusted.length || Number(cd.Checking) > 0) return null;
  // A folder with a problem, a first sync or an unfinished run is not in PikPak, whatever the queue says.
  const folders = Array.isArray(status?.Folders) ? status.Folders : [];
  const unsettled = folders.some(f => !f.Paused && !f.Stopped && !f.CoverageName && !['Up to date', 'Completed'].includes(f.Pill));
  if (unsettled || status?.SyncRunning) return null;
  const checked = clockText(cd.LastScan, now);
  return checked ? `Every change found on this PC is in PikPak. Last check: ${checked}.` : null;
}
