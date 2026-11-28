import { test } from 'node:test';
import assert from 'node:assert/strict';
import { startPendingRun, resolvePendingRun } from '../../gui/ui/run-status.js';

test('a fast completion clears Starting only when the run changed', () => {
  const before = { RunId: 'last', RunKind: 'finished', RunStamp: 'old' };
  const pending = startPendingRun(before, 1000);
  assert.equal(resolvePendingRun(pending, before, 4000), 'starting');
  assert.equal(resolvePendingRun(pending, { ...before, RunId: 'new' }, 4000), 'observed');
});

test('Starting has a bounded wait and can use legacy live evidence', () => {
  const pending = startPendingRun(null, 1000);
  assert.equal(resolvePendingRun(pending, { Situation: 'running' }, 4000), 'observed');
  assert.equal(resolvePendingRun(pending, { RunId: 'stale', RunKind: 'finished', RunStamp: '1970-01-01T00:00:00Z' }, 4000), 'starting');
  assert.equal(resolvePendingRun(pending, null, 121001), 'timeout');
});
