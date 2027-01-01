import assert from 'node:assert/strict';
import test from 'node:test';
import { limitNumber } from '../../gui/ui/util.js';

test('limitNumber reads a blank field and 0 as no limit', () => {
  for (const text of ['', '  ', '0']) assert.equal(limitNumber(text), 0);
});

test('limitNumber reads whole numbers and refuses the rest', () => {
  assert.equal(limitNumber(' 8 '), 8);
  for (const text of ['-1', '1.5', '1,5', 'abc', 'Infinity']) assert.equal(limitNumber(text), null);
});
