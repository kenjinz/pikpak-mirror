// The scrambled folder an encrypted folder has in PikPak (PC-Mirror/<its place in the tree>/<scrambled>, the
// folders above it plain unless they are encrypted too): a hover tooltip on Home and Settings.
// The bridge works it out from the recovery key on this PC
// (private.pikpakNames) without contacting PikPak. Answers are kept in memory only, for this window's life:
// nothing is written to disk, and nothing pairs a real name with its scrambled one outside the encryption.

import { call } from './bridge.js';

const known = new Map();     // Name -> 'PC-Mirror/.../<scrambled>'
const failed = new Set();    // names the last lookup couldn't answer
let pending = null;          // the lookup in flight: Promise

/** Looks up the names not known yet (one bridge call for all of them). Resolves when they are known or failed. */
async function lookUp(names) {
  const missing = [...new Set(names)].filter(n => n && !known.has(n));
  if (!missing.length) return;
  if (pending) { await pending.catch(() => {}); return lookUp(names); }
  pending = call('private.pikpakNames', { names: missing });
  try {
    const r = await pending;
    for (const f of [].concat((r && r.folders) || [])) if (f && f.name && f.pikpak) known.set(String(f.name), String(f.pikpak));
  } catch (e) { /* left as failed below */ }
  finally { pending = null; }
  for (const n of missing) { if (known.has(n)) failed.delete(n); else failed.add(n); }
}

const tipText = name => (known.has(name) ? 'In PikPak: ' + known.get(name) : failed.has(name) ? "PikPak name couldn't be worked out" : '');

/**
 * Gives el a hover (and keyboard focus) tooltip naming the encrypted folder's place in PikPak. Fills it in when
 * the lookup answers, so the rows never wait for it. lines: what the tooltip says before that; name null: only those.
 */
export function pikpakTip(el, name, lines = []) {
  el.classList.add('tip');
  el.tabIndex = 0;
  const fill = () => {
    const all = [...lines, name ? tipText(name) : ''].filter(Boolean);
    if (all.length) { el.dataset.tip = all.join('\n'); el.setAttribute('aria-label', all.join('. ')); }
  };
  fill();
  if (name && !known.has(name)) lookUp([name]).then(fill);
  return el;
}
