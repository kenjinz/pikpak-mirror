// The change-of-kind box's words (gui/ui/convert.js), from a folders.convertReview answer. Run: node --test
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { convertBox } from '../../gui/ui/convert.js';

const MB = 1 / 1024;
const review = (over = {}) => ({
  name: 'Docs', path: 'D:\\Parent\\Docs', setUp: true, sizeGB: 2, sizeComplete: true, freeGB: 5, needGB: 2 + 128 * MB,
  spaceOk: true, days: 2, moved: [], oldCopyPlace: 'in PikPak at PikPak/PC-Mirror/D/Parent/Docs', note: null,
  canDeleteOldCopy: true, purgeRefusal: null, ...over
});
const DELETE_OK = "It is deleted only after the new copy is complete and checked, then it goes to PikPak's trash. " +
  'Empty the trash there to remove it for good.';

test('words the upload, the days and the moved folders', () => {
  const b = convertBox(review({
    moved: [{ name: 'Lock', path: 'D:\\Parent\\Docs\\Lock', encrypted: true }, { name: 'Sub', path: 'D:\\Parent\\Docs\\Sub', encrypted: false }]
  }), 'encrypted');
  assert.equal(b.title, 'Make Docs encrypted?');
  assert.equal(b.okText, 'Make encrypted');
  assert.equal(b.okDisabled, false);
  assert.deepEqual(b.paragraphs, [
    "PikPak can't read Docs afterwards. Another app needs your recovery key to open the files.",
    'The folder is uploaded again (2 GB). That counts toward your daily transfer limit: about 2 days at your limit.',
    'Set up inside it, kept as they are and moved in PikPak (not uploaded again): Lock, Sub.',
    'The old copy is in PikPak at PikPak/PC-Mirror/D/Parent/Docs.'
  ]);
  assert.equal(b.deleteChecked, true);
  assert.equal(b.deleteDisabled, false);
  assert.equal(b.deleteNote, DELETE_OK);
  // one day or less: no days; a size cut short says "more than"; the note comes before the old copy
  const p = convertBox(review({ sizeGB: 0.5, sizeComplete: false, days: 1, note: "Sub is then synced as part of 'Docs'." }), 'plain');
  assert.equal(p.title, 'Remove encryption from Docs?');
  assert.equal(p.okText, 'Remove encryption');
  assert.deepEqual(p.paragraphs, [
    'PikPak can read the files in Docs afterwards. They are no longer locked with your recovery key.',
    'The folder is uploaded again (more than 512 MB). That counts toward your daily transfer limit.',
    "Sub is then synced as part of 'Docs'.",
    'The old copy is in PikPak at PikPak/PC-Mirror/D/Parent/Docs.'
  ]);
  // no size (the folder is not on this PC), no days (the daily limit is off), no name (the path's last part)
  const n = convertBox(review({ name: '', sizeGB: null, days: null }), 'encrypted');
  assert.equal(n.title, 'Make Docs encrypted?');
  assert.equal(n.paragraphs[1], 'The folder is uploaded again. That counts toward your daily transfer limit.');
});

test('too little space disables OK and says how much is free and needed', () => {
  const b = convertBox(review({ freeGB: 100 * MB, needGB: 129 * MB, sizeGB: 1 * MB, days: 1, spaceOk: false }), 'encrypted');
  assert.equal(b.okDisabled, true);
  assert.ok(b.paragraphs.includes(
    'PikPak has 100 MB free, and this change needs 129 MB: the new copy is uploaded before the old one is deleted. ' +
    'Free up space in PikPak first.'), b.paragraphs.join('\n'));
  // it comes after the upload line and before the old copy
  assert.equal(b.paragraphs.length, 4);
  assert.match(b.paragraphs[2], /^PikPak has /);
});

test('unknown space only warns', () => {
  for (const spaceOk of [null, undefined]) {
    const b = convertBox(review({ spaceOk, freeGB: null }), 'encrypted');
    assert.equal(b.okDisabled, false);
    assert.equal(b.paragraphs[2], "PikPak's free space couldn't be checked. The change checks it again before it starts.");
  }
  // enough space: no space line at all
  assert.ok(!convertBox(review(), 'encrypted').paragraphs.some(t => /free space|PikPak has/.test(t)));
});

test('a folder whose old copy cannot be deleted gets the box off with the reason', () => {
  const b = convertBox(review({ canDeleteOldCopy: false, purgeRefusal: 'the folder has no ID yet' }), 'encrypted');
  assert.equal(b.deleteChecked, false);
  assert.equal(b.deleteDisabled, true);
  assert.equal(b.deleteNote, "It can't be deleted safely, so it stays in PikPak. (the folder has no ID yet)");
  assert.equal(b.okDisabled, false);
  const n = convertBox(review({ canDeleteOldCopy: false, purgeRefusal: null }), 'encrypted');
  assert.equal(n.deleteNote, "It can't be deleted safely, so it stays in PikPak.");
});
