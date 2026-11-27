// app.js can't be loaded in Node (it imports bridge.js and draws the page at load), so this reads its source: every
// `home.<field>` it uses must be declared in the `const home = { ... }` literal, so no field is undefined at first use.
// Run: node --test
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';

const src = readFileSync(new URL('../../gui/ui/app.js', import.meta.url), 'utf8');

test('every home.<field> app.js uses is declared in the home object', () => {
  const m = src.match(/const home = \{([\s\S]*?)\n\};/);
  assert.ok(m, 'the home object literal was not found');
  const declared = new Set([...m[1].matchAll(/^\s*([A-Za-z_$][\w$]*)\s*:/gm)].map(x => x[1]));
  const used = new Set([...src.matchAll(/\bhome\.([A-Za-z_$][\w$]*)/g)].map(x => x[1]));
  const missing = [...used].filter(k => !declared.has(k));
  assert.deepEqual(missing, []);
  assert.ok(declared.has('tree'), 'home.tree is not declared');
  assert.match(m[1], /tree:\s*newTree\(\)/);
});

test('every name app.js and folders.js import from tree.js and folders.js is exported there', () => {
  const exportsOf = file => new Set([...readFileSync(new URL('../../gui/ui/' + file, import.meta.url), 'utf8')
    .matchAll(/^export (?:async )?(?:function|const|let) ([A-Za-z_$][\w$]*)/gm)].map(x => x[1]));
  const importsFrom = (source, file) => {
    const end = source.indexOf("} from './" + file + "'");
    assert.ok(end > 0, 'no import of ' + file);
    const start = source.lastIndexOf('import {', end);
    return source.slice(start + 'import {'.length, end).split(',').map(x => x.trim()).filter(Boolean);
  };
  const folders = readFileSync(new URL('../../gui/ui/folders.js', import.meta.url), 'utf8');
  for (const [source, file] of [[src, 'tree.js'], [src, 'folders.js'], [folders, 'tree.js']]) {
    const have = exportsOf(file);
    assert.deepEqual(importsFrom(source, file).filter(n => !have.has(n)), [], file);
  }
});
