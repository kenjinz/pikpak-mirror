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
