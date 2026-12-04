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
