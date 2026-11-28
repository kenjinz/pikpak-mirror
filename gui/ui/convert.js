// The change-of-kind box's words (Make encrypted / Remove encryption), from a folders.convertReview answer. No DOM and
// nothing asked of the PC or PikPak, so Node can test it (tests/js/convert.test.mjs); app.js draws the box.

import { GIB, fmtSize } from './util.js';

const has = v => v !== null && v !== undefined;
const leaf = p => String(p || '').split(/[\\/]/).filter(Boolean).pop() || '';
const gb = v => fmtSize(Number(v) * GIB);

/**
 * The box for review (folders.convertReview) and to ('encrypted' | 'plain'): { title, paragraphs, okText, okDisabled,
 * deleteChecked, deleteDisabled, deleteNote }. OK is off when PikPak has too little free space (spaceOk false); the
 * Delete the old copy box is ticked and on unless the old copy can't be deleted safely.
 */
export function convertBox(review, to) {
  const r = review || {};
  const name = r.name || leaf(r.path);
  const toEnc = to === 'encrypted';
  const paragraphs = [];
  paragraphs.push(toEnc
    ? "PikPak can't read " + name + ' afterwards. Another app needs your recovery key to open the files.'
    : 'PikPak can read the files in ' + name + ' afterwards. They are no longer locked with your recovery key.');
  const sizeText = has(r.sizeGB) ? ' (' + (r.sizeComplete === false ? 'more than ' : '') + gb(r.sizeGB) + ')' : '';
  const days = Number(r.days);
  paragraphs.push('The folder is uploaded again' + sizeText + '. That counts toward your daily transfer limit' +
    (has(r.days) && days > 1 ? ': about ' + days + ' days at your limit.' : '.'));
  const moved = (Array.isArray(r.moved) ? r.moved : has(r.moved) ? [r.moved] : []).filter(Boolean);
  if (moved.length) {
    paragraphs.push('Set up inside it, kept as they are and moved in PikPak (not uploaded again): ' +
      moved.map(m => m.name || leaf(m.path)).join(', ') + '.');
  }
  if (r.spaceOk === false) {
    paragraphs.push('PikPak has ' + gb(r.freeGB) + ' free, and this change needs ' + gb(r.needGB) +
      ': the new copy is uploaded before the old one is deleted. Free up space in PikPak first.');
  } else if (r.spaceOk === null || r.spaceOk === undefined) {
    paragraphs.push("PikPak's free space couldn't be checked. The change checks it again before it starts.");
  }
  if (r.note) paragraphs.push(String(r.note));
  paragraphs.push('The old copy is ' + (r.oldCopyPlace || 'in PikPak') + '.');
  const canDelete = r.canDeleteOldCopy !== false;
  return {
    title: toEnc ? 'Make ' + name + ' encrypted?' : 'Remove encryption from ' + name + '?',
    paragraphs,
    okText: toEnc ? 'Make encrypted' : 'Remove encryption',
    okDisabled: r.spaceOk === false,
    deleteChecked: canDelete,
    deleteDisabled: !canDelete,
    deleteNote: canDelete
      ? "It is deleted only after the new copy is complete and checked, then it goes to PikPak's trash. Empty the trash there to remove it for good."
      : "It can't be deleted safely, so it stays in PikPak." + (r.purgeRefusal ? ' (' + r.purgeRefusal + ')' : '')
  };
}
