import assert from 'node:assert/strict';
import test from 'node:test';

// Import within the tests so a missing feature module leaves test discovery intact.
test('scopeText names the region that is syncing', async () => {
  const { scopeText } = await import('../../gui/ui/sync-folder.js');
  assert.equal(
    scopeText({ started: true, scope: { name: 'Docs', private: false, partOf: null } }),
    'Syncing Docs. It runs in the background.',
  );
});

test('scopeText explains that a child syncs with its owning region', async () => {
  const { scopeText } = await import('../../gui/ui/sync-folder.js');
  assert.equal(
    scopeText({ started: true, scope: { name: 'Docs', private: false, partOf: 'Invoices' } }),
    'Syncing Docs, which Invoices is part of. It runs in the background.',
  );
});

test('scopeText names a queued region', async () => {
  const { scopeText } = await import('../../gui/ui/sync-folder.js');
  assert.equal(
    scopeText({ queued: true, scope: { name: 'Docs', private: false, partOf: null } }),
    'Docs is queued for sync.',
  );
});

test('detectionText stays quiet when inventory coverage is healthy', async () => {
  const { detectionText } = await import('../../gui/ui/sync-folder.js');
  assert.equal(detectionText({ Mode: 'inventory', Pending: 2, Untrusted: [], LastError: null }), null);
});

test('detectionText explains full-sync fallback for large and unreadable folders', async () => {
  const { detectionText } = await import('../../gui/ui/sync-folder.js');
  for (const [reason, explanation] of [
    ['too-large', /large|time|too long/i],
    ['list-failed', /list|read|scan/i],
  ]) {
    const cd = {
      Mode: 'inventory',
      Pending: 0,
      Untrusted: [{ Name: 'Private fixture title', Private: true, Reason: reason }],
    };
    const text = detectionText(cd);
    assert.match(text, /^Changes on this PC in 1 folder are found at the next full sync \(/);
    assert.match(text, explanation);
    assert.doesNotMatch(text, /Private fixture title|too-large|list-failed/);
  }
});

test('detectionText gives a readable reason and fallback when the queue is corrupt', async () => {
  const { detectionText } = await import('../../gui/ui/sync-folder.js');
  const text = detectionText({ Mode: 'off', Reason: 'queue-corrupt', LastError: 'queue-corrupt', Untrusted: [] });
  assert.match(text, /^Watching this PC for changes is off: .+\. Changes are found at the next full sync\.$/);
  assert.match(text, /queue|pending/i);
  assert.doesNotMatch(text, /queue-corrupt/);
});

const NOW = new Date(2026, 11, 9, 14, 30);
const at = (h, m, day = 9) => new Date(2026, 11, day, h, m).toISOString();
const calm = { Day: { UsedGB: 0.1, BudgetGB: 5 }, Folders: [{ Name: 'Docs', Pill: 'Up to date' }] };

test('clockText shows the time today and the date on another day', async () => {
  const { clockText } = await import('../../gui/ui/sync-folder.js');
  assert.equal(clockText(at(9, 5), NOW), '09:05');
  assert.equal(clockText(at(23, 40, 8), NOW), '8 Dec 23:40');
  assert.equal(clockText(null, NOW), null);
  assert.equal(clockText('not a date', NOW), null);
});

test('pendingText counts folders with changes waiting and says when they upload', async () => {
  const { pendingText } = await import('../../gui/ui/sync-folder.js');
  const cd = { Mode: 'inventory', Waiting: 2, Checking: 0, WaitingSince: at(14, 2), Untrusted: [] };
  assert.equal(
    pendingText(cd, calm, NOW),
    'Changes in 2 folders on this PC are not in PikPak yet (since 14:02). They upload at the next check, within about 5 minutes.',
  );
  assert.match(pendingText({ ...cd, Waiting: 1 }, calm, NOW), /^Changes in 1 folder on this PC/);
});

test('pendingText names the daily limit or a running sync as the reason to wait', async () => {
  const { pendingText } = await import('../../gui/ui/sync-folder.js');
  const cd = { Mode: 'inventory', Waiting: 1, WaitingSince: at(14, 2), Untrusted: [] };
  assert.match(pendingText(cd, { ...calm, Day: { UsedGB: 5, BudgetGB: 5 } }, NOW), /today's transfer limit resets\.$/);
  assert.match(pendingText(cd, { ...calm, SyncRunning: true }, NOW), /A sync is running now\.$/);
});

test('pendingText says everything found is in PikPak only when nothing is unsettled', async () => {
  const { pendingText } = await import('../../gui/ui/sync-folder.js');
  const cd = { Mode: 'inventory', Waiting: 0, Checking: 0, LastScan: at(14, 10), Untrusted: [] };
  assert.equal(pendingText(cd, calm, NOW), 'Every change found on this PC is in PikPak. Last check: 14:10.');
  const paused = { ...calm, Folders: [...calm.Folders, { Name: 'Old', Pill: 'Paused', Paused: true }] };
  assert.match(pendingText(cd, paused, NOW), /^Every change/);
  for (const pill of ['Needs attention', 'First sync incomplete', 'Waiting', 'Sync incomplete']) {
    assert.equal(pendingText(cd, { ...calm, Folders: [{ Name: 'Docs', Pill: pill }] }, NOW), null, pill);
  }
  assert.equal(pendingText(cd, { ...calm, SyncRunning: true }, NOW), null);
  assert.equal(pendingText({ ...cd, Checking: 1 }, calm, NOW), null);
  assert.equal(pendingText({ ...cd, LastScan: null }, calm, NOW), null);
});

test('pendingText stays quiet when change detection is off or degraded', async () => {
  const { pendingText } = await import('../../gui/ui/sync-folder.js');
  const base = { Mode: 'inventory', Waiting: 1, WaitingSince: at(14, 2), LastScan: at(14, 10), Untrusted: [] };
  assert.equal(pendingText({ ...base, Mode: 'off', Reason: 'watch-off' }, calm, NOW), null);
  assert.equal(pendingText({ ...base, LastError: 'watch-failed' }, calm, NOW), null);
  assert.equal(pendingText(null, calm, NOW), null);
  assert.equal(pendingText({ ...base, Waiting: 0, Untrusted: [{ Name: 'Encrypted folder', Private: true, Reason: 'too-large' }] }, calm, NOW), null);
});
