// Settings has no speed limit. settings.js can't be loaded in Node (it imports bridge.js), so this reads the source.
// Run: node --test
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';

const ui = file => readFileSync(new URL('../../gui/ui/' + file, import.meta.url), 'utf8');
const html = ui('index.html');
const js = ui('settings.js');

for (const [file, src] of [['index.html', html], ['settings.js', js]]) {
  test(file + ' has no speed limit switch, hours or text', () => {
    for (const re of [/bwlimit/i, /setBw/, /advBw/, /go easy/i, /uploads slowly/i]) {
      assert.doesNotMatch(src, re);
    }
  });
}

test('every $(\'#id\') in settings.js exists in index.html', () => {
  const used = new Set([...js.matchAll(/\$\(\s*['"]#([\w-]+)['"]\s*\)/g)].map(x => x[1]));
  assert.ok(used.size > 20, 'found only ' + used.size + ' ids in settings.js');
  const declared = new Set([...html.matchAll(/\bid="([\w-]+)"/g)].map(x => x[1]));
  assert.deepEqual([...used].filter(id => !declared.has(id)), []);
});
