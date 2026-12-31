// What runs inside the page, on top of the fake bridge of preview.mjs: hooks every check uses, and the extra folders
// most of them look at. Both are sent to the browser as source text, so they use nothing from this file's scope.

export function pageHooks() {
  // Nothing on the page moves by the clock, only when a check asks. Two timers of the app would:
  // - A "done" note (say() in util.js) removes itself after 20 s and the list below moves up a row's height. A click aimed
  //   just before that lands on the next menu item, or misses "..." so that no menu opens.
  // - The next status poll (pollStatus in app.js) redraws the rows. The app holds that draw while the button is down on
  //   Home, but not between aiming at a control and pressing it, and it would draw what a check has only just changed
  //   in the fake. The checks poll themselves.
  const timer = window.setTimeout.bind(window);
  window.setTimeout = (fn, ms, ...a) => (ms === 20000 || fn.name === 'pollStatus' ? 0 : timer(fn, ms, ...a));

  // ovr[action] answers an action instead of the fake. hold(action): answers for it wait until release(action), so a
  // check can look while the call is still out.
  const f = window.fake, held = {}, invoke = window.__TAURI__.core.invoke;
  window.ovr = {};
  window.hold = a => { let free; const p = new Promise(r => { free = r; }); held[a] = { p, free }; };
  window.release = a => { held[a]?.free(); delete held[a]; };
  window.__TAURI__.core.invoke = async (cmd, args) => {
    const wait = cmd === 'gui_action' && held[args.action];
    if (wait) { const r = await invoke(cmd, args); await wait.p; return r; }
    if (cmd !== 'gui_action' || !window.ovr[args.action]) return invoke(cmd, args);
    f.calls.push([args.action, args.args]);
    try { return { ok: true, data: window.ovr[args.action](args.args) }; } finally { f.done++; }
  };

  // How often the confirm box has closed.
  window.closedBoxes = 0;
  document.querySelector('#confirmBox').addEventListener('close', () => window.closedBoxes++);

  // Watches one press: aim at the control, press and release, then missed() says where the click went if not there.
  // The list may be redrawn between aiming and pressing, which gives an equal new element, so the row, class, label and
  // text are compared, not the node. No click event at all can mean a redraw between press and release took it: the app
  // holds its draws during a press, so that is a failure of the hold.
  const name = e => {
    const t = e.closest('button,[tabindex],[data-focus-key]') || e;
    return [t.closest('[data-folder-key]')?.dataset.folderKey, t.className, t.getAttribute('aria-label'), t.textContent].join('|');
  };
  let want = '', got = null, seen = [], observer;
  window.aim = el => {
    want = name(el); got = null; seen = [];
    const t0 = performance.now(), at = () => ' @' + Math.round(performance.now() - t0);
    const once = { capture: true, once: true };
    document.addEventListener('click', e => { got = name(e.target); }, once);
    for (const n of ['mousedown', 'mouseup']) {
      document.addEventListener(n, e => seen.push(n + ' ' + e.target.className + (e.target.isConnected ? '' : ' (replaced)') + at()), once);
    }
    observer?.disconnect();
    observer = new MutationObserver(m => seen.push('redraw ' + [...new Set(m.map(r => r.target.id || r.target.className))].join() + at()));
    for (const list of document.querySelectorAll('#homeFolders,#homePath')) observer.observe(list, { childList: true, subtree: true });
  };
  window.missed = () => (got === want ? '' : 'aimed at ' + want + ' but the click reached ' + (got || 'nothing')
    + '; during the press: ' + seen.join(', ') + '; calls ' + f.calls.slice(-4).map(c => c[0]).join() + ' (' + f.done + '/' + f.calls.length + ')');
}

/** Folders in every state a row can be in, added to the fake's own. */
export function extraFolders() {
  const f = window.fake, rows = f.status.Folders, base = rows[0];
  const row = (Local, over) => ({ ...base, Name: Local.split('\\').pop(), Local, Id: 'id-' + Local, RunToken: Local, TopLevel: false,
    StoppedInside: 0, LastSynced: 'today at 10:12', ...over });
  const dir = (kids = {}) => ({ kids });
  Object.assign(f.pc['D:\\Photos'].kids, { Mism: dir(), Nomark: dir() });
  f.pc['E:\\Stopped'] = dir({ In: dir(), Free: dir() });
  f.pc['F:\\Away'] = dir();
  const bad = { Pill: 'Needs attention', PillTone: 'warn' };
  rows.push(row('D:\\Photos\\Mism', { ...bad, IssueKind: 'folder-identity-mismatch', Issue: 'The ID does not match.' }));
  rows.push(row('D:\\Photos\\Nomark', { ...bad, IssueKind: 'folder-marker-missing', Issue: 'The ID file is gone.' }));
  rows.push(row('E:\\Stopped', { TopLevel: true, Pill: 'Stopped', PillTone: 'wait', Stopped: true, OwnStopped: true, StoppedInside: 1 }));
  rows.push(row('E:\\Stopped\\In', { Pill: 'Stopped', PillTone: 'wait', Stopped: true, OwnStopped: true, StoppedBy: 'E:\\Stopped' }));
  rows.push(row('F:\\Away', { TopLevel: true, Pill: 'Drive not connected', PillTone: 'warn', Missing: 'drive', Issue: 'Connect the drive for this folder.' }));
  Object.assign(rows.find(r => r.Local === 'D:\\Photos\\Private'), { ProgressDetail: '2 of 5 files', OldCopyPending: true, LastSynced: 'today at 12:45' });
}
