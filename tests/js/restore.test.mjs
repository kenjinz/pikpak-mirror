// restoreArg's pure core: what setup.finish gets as args.restore. Run: node --test tests/js/
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { buildRestoreArg } from '../../gui/ui/restore.js';

const pairRow = (name, path, extra = {}) => ({
  kind: 'pair', name, path, on: true,
  src: { Name: name, Local: 'D:/Old/' + name, Remote: name, Resolved: { Path: path }, ...extra }
});
const encRow = (name, path, src = {}) => ({ kind: 'enc', name, path, on: true, src: { name, ...src } });
const state = (over = {}) => ({
  discover: null, rows: [], encrypted: null, keySkipped: false, fromScan: false, scanLayout: null, ...over
});

test('a backup restore: pairs lose Resolved, encrypted entries keep FromPath, settings and saved come along', () => {
  const backup = {
    Saved: '2026-11-20T10:00:00Z',
    GlobalFilters: '- *.tmp',
    Config: { Layout: 'old', DailyBudgetGB: 5 },
    Pairs: []
  };
  const entry = { Path: 'D:/Old/Safe', Name: 'Safe', Id: 'abc' };
  const encPairs = [{ Name: 'Inner' }];
  const arg = buildRestoreArg(state({
    discover: { backup },
    rows: [
      pairRow('Photos', 'E:/New/Photos'),
      encRow('Safe', 'E:/New/Safe', { id: 'abc', entry })
    ],
    encrypted: { folders: [], pairs: encPairs }
  }));
  assert.equal(arg.pairs.length, 1);
  assert.equal(arg.pairs[0].Name, 'Photos');
  assert.equal(arg.pairs[0].Local, 'E:/New/Photos');
  assert.equal('Resolved' in arg.pairs[0], false);
  assert.deepEqual(arg.privatePaths, [{ Path: 'E:/New/Safe', Name: 'Safe', Id: 'abc', FromPath: 'D:/Old/Safe' }]);
  assert.deepEqual(arg.encryptedPairs, encPairs);
  assert.equal(arg.globalFilters, '- *.tmp');
  assert.deepEqual(arg.settings, backup.Config);
  assert.equal(arg.saved, '2026-11-20T10:00:00Z');
  assert.equal(arg.keySkipped, false);
});

test('an encrypted row without a backup entry gets Path, Name and Id', () => {
  const arg = buildRestoreArg(state({
    rows: [encRow('Safe', 'E:/Safe', { id: 42 }), encRow('Open', 'E:/Open')]
  }));
  assert.deepEqual(arg.privatePaths, [
    { Path: 'E:/Safe', Name: 'Safe', Id: '42' },
    { Path: 'E:/Open', Name: 'Open' }
  ]);
});

test('unticked rows and rows without a path are left out', () => {
  const off = pairRow('Kept', 'E:/Kept');
  off.on = false;
  const arg = buildRestoreArg(state({
    rows: [off, pairRow('Lock', null), encRow('Safe', null), pairRow('Top', 'E:/Top')]
  }));
  assert.deepEqual(arg.pairs.map(p => p.Name), ['Top']);
  assert.deepEqual(arg.privatePaths, []);
});

test('a skipped key sends no encryptedPairs', () => {
  const arg = buildRestoreArg(state({
    encrypted: { folders: [], pairs: [{ Name: 'Inner' }] },
    keySkipped: true
  }));
  assert.deepEqual(arg.encryptedPairs, []);
  assert.equal(arg.keySkipped, true);
});

test('a scan restore on the tree sends settings {Layout: "tree"}, an old-layout scan sends none, and neither sends saved or filters', () => {
  const backup = { Saved: 'x', GlobalFilters: '- *.tmp', Config: { Layout: 'old' } };
  const tree = buildRestoreArg(state({ discover: { backup }, fromScan: true, scanLayout: 'tree' }));
  assert.deepEqual(tree.settings, { Layout: 'tree' });
  assert.equal('saved' in tree, false);
  assert.equal(tree.globalFilters, '');

  const old = buildRestoreArg(state({ discover: { backup }, fromScan: true, scanLayout: 'old' }));
  assert.equal('settings' in old, false);
  assert.equal('saved' in old, false);
  assert.equal(old.globalFilters, '');

  const noBackup = buildRestoreArg(state({ fromScan: true, scanLayout: 'tree' }));
  assert.deepEqual(noBackup.settings, { Layout: 'tree' });
});
