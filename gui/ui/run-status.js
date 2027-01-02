const START_TIMEOUT_MS = 2 * 60 * 1000;

export function startPendingRun(status, now) {
  return { runId: status?.RunId, stamp: status?.RunStamp, expires: now + START_TIMEOUT_MS, since: now };
}

export function resolvePendingRun(pending, status, now) {
  if (status) {
    if (status.RunKind === 'active' || (!status.RunId && status.Situation === 'running')) return 'observed';
    if (status.RunId && pending.runId && status.RunId !== pending.runId) return 'observed';
    if (status.RunStamp !== pending.stamp && Date.parse(status.RunStamp) >= pending.since) return 'observed';
  }
  return now >= pending.expires ? 'timeout' : 'starting';
}

export function startPendingConversion(status, now) {
  return { stamp: status?.ConversionStamp, expires: now + START_TIMEOUT_MS };
}

export function resolvePendingConversion(pending, status, now) {
  if (status && (status.ConversionActive || status.ConversionStamp !== pending.stamp)) return 'observed';
  return now >= pending.expires ? 'timeout' : 'starting';
}
