// Moving through the folder view on the fake's own folders: dropdowns, loading and errors, the filter, menus and the
// problems popup, and what a change made from Home redraws. Rows are found by name here.

const q = s => `document.querySelector(${JSON.stringify(s)})`;
const row = n => `[...document.querySelectorAll('.hrow')].find(r=>r.querySelector('.hname')?.textContent===${JSON.stringify(n)})`;
const crumbAt = i => `[...document.querySelectorAll('.crumb')][${i}]`;
const arrow = i => `[...document.querySelectorAll('.jump')][${i}]`;
const item = text => `[...document.querySelectorAll('.menu button')].find(b=>b.textContent===${JSON.stringify(text)})`;
const SECOND_SHOW = `[...document.querySelectorAll('.pop button')][1]`;

const helpers = ({ ev, click }) => ({
  names: () => ev(`[...document.querySelectorAll('.hname')].map(e=>e.textContent)`),
  // [class or tag, text, the key of the row it is in, its own key] of what has the focus
  act: () => ev(`(()=>{const a=document.activeElement;return [a.className||a.tagName||'',a.textContent.slice(0,40),a.closest?.('[data-folder-key]')?.dataset.folderKey||'',a.dataset.focusKey||'']})()`),
  listed: () => ev(`fake.calls.filter(c=>c[0]==='folders.tree').map(c=>c[1].path)`),
  forget: () => ev(`fake.calls.length=0;fake.done=0`),
  enter: n => click(`${row(n)}.querySelector('.hname')`)
});

async function dropdown(t) {
  const { ev, ok, where, click, press, idle, poll, shot } = t, { names, act, listed, forget, enter } = helpers(t);
  ok('Home lists the top-level folders', (await names()).join() === 'Photos,Work,Music,Empty', await names());
  ok('nothing is listed on the PC at the start', !(await listed()).length);
  await enter('Work'); await enter('Clients'); await enter('Globex');
  await forget();
  await click(crumbAt(0)); await click(`${row('Work')}.querySelector('.prob')`); await click(SECOND_SHOW);
  let a = await act();
  ok('Show in the problems popup focuses the folder in its level', a[2].includes('reports') && await where() === 'Home/Work/Clients/Globex', [a, await where()]);
  ok('Show lists only the level it opens', (await listed()).join() === 'D:\\Work\\Clients\\Globex', await listed());
  await ev(`hold('folders.tree')`);
  await press(arrow(2)); a = await act();
  ok('the dropdown of a level already listed fills at once', a[0] === 'here' && a[1] === 'Globex', a);
  await ev(`release('folders.tree')`); await idle();
  const polled = await poll(); a = await act(); ok('an open dropdown survives a poll', polled && a[0] === 'here' && a[1] === 'Globex', a);
  await click(`[...document.querySelectorAll('.menu button')][0]`);
  ok('a folder picked in the dropdown opens', await where() === 'Home/Work/Clients/Acme', await where());
  // Work is listed again for this dropdown only if its answer was dropped; the pick is looked at before and after.
  await press(arrow(1)); await idle();
  await ev(`hold('folders.tree')`);
  await press(item('Notes')); a = await act();
  ok('a folder with nothing inside, picked in the dropdown, gets its row focused', await where() === 'Home/Work' && a[2].endsWith('notes'), [await where(), a]);
  await ev(`release('folders.tree')`); await idle(); a = await act(); ok('and keeps the focus when its level answers', a[2].endsWith('notes'), a);
  await shot('leaf.png');
}

async function loading(t) {
  const { ev, ok, where, click, press, idle, esc, shot } = t, { names, act, enter } = helpers(t);
  await click(`${row('Work')}.querySelector('.prob')`); await click(SECOND_SHOW);
  await ev(`hold('folders.tree')`);
  await press(arrow(2));
  const early = await ev(`${q('.menu')}.textContent`);
  ok('a dropdown says Loading until its level answers', early.startsWith('Loading'), early);
  await ev(`release('folders.tree')`); await idle();
  let a = await act(); ok('the dropdown fills with the focus on the current folder', a[0] === 'here' && a[1] === 'Globex', a);
  await shot('dropdown.png');
  await esc(); a = await act(); ok('Esc on a dropdown goes back to its arrow', a[3].startsWith('jump|'), a);
  await ev(`fake.fail.add('D:\\\\Work\\\\Clients')`); await click(crumbAt(2));
  const note = await ev(`${q('.tnote')}?.textContent`);
  ok('a level that cannot be read says so, with Try again', note === "That folder couldn't be read.Try again", note);
  ok('set-up folders stay reachable on a level that cannot be read', (await names()).join() === 'Acme,Globex', await names());
  a = await act(); ok('going back up focuses the row it came from', a[2].includes('globex'), a);
  await enter('Globex'); await press(arrow(2)); await idle();
  const failed = await ev(`${q('.menu')}.textContent`);
  ok('a dropdown that cannot be read offers Try again', failed.endsWith('Try again'), failed);
  await ev(`fake.fail.clear();hold('folders.tree')`); await press(q('.menu button'));
  ok('Try again keeps the dropdown open', await ev(`!!${q('.menu')}`));
  await ev(`release('folders.tree')`); await idle(); a = await act(); ok('Try again fills the dropdown', a[0] === 'here' && a[1] === 'Globex', a);
}

async function filtering(t) {
  const { ev, ok, where, click, press, idle, until, poll, key, shot } = t, { names, act, enter } = helpers(t);
  await enter('Photos'); ok('a long level has a filter', !(await ev(`${q('#folderFilter')}.hidden`)));
  await click(q('#folderFilter')); for (const c of 'WAL') await key(c, 'Key' + c, c.charCodeAt(0), c);
  ok('the filter narrows the rows', (await names()).join() === 'Wallpapers', await names());
  const polled = await poll();
  const kept = await ev(`[document.activeElement.id,document.activeElement.value,document.activeElement.selectionStart].join()`);
  ok('a poll keeps the filter and the caret', polled && kept === 'folderFilter,WAL,3' && (await names()).length === 1, kept);
  await key('Z', 'KeyZ', 90, 'Z');
  const none = await ev(`${q('#homeFolders')}.textContent`);
  ok('no match says so, and how many are not shown', none.startsWith('No folders here match that name.12 more'), none);
  await shot('filter.png');
  await click(crumbAt(0)); ok('going back clears and hides the filter', await ev(`${q('#folderFilter')}.value===''&&${q('#folderFilter')}.hidden`));
  await ev(`hold('folders.tree')`); await press(`${row('Work')}.querySelector('.hname')`); await press(q('.crumb'));
  await ev(`release('folders.tree')`); await idle();
  ok('a late answer after going elsewhere changes nothing', await where() === 'Home' && (await names())[0] === 'Photos', await names());
  await enter('Photos'); await enter('2026'); await enter('March'); await enter('Beach trip');
  await ev(`delete fake.pc['D:\\\\Photos'].kids['2026'].kids.March`); await click(`${row('Edited')}.querySelector('.hname')`);
  await until(`[...document.querySelectorAll('.crumb')].map(e=>e.textContent).join('/')==='Home/Photos/2026'`, 5000); await idle();
  ok('a folder that is gone: the nearest level that is left', await where() === 'Home/Photos/2026' && !(await names()).includes('March'), [await where(), await names()]);
  let a = await act(); ok('a folder that is gone: focus on the current name in the path', a[1] === '2026', a);
  await ev(`(()=>{fake.status.Folders=fake.status.Folders.filter(f=>!f.Local.startsWith('D:\\\\Photos'))})()`); await poll();
  a = await act(); ok('the open folder leaves the list: Home', await where() === 'Home' && a[1] === 'Home', [await where(), a]);
}

async function menusAndPopup(t) {
  const { ev, ok, where, click, idle, poll, key, esc, hover, size, sleep, shot } = t, { names, act, enter } = helpers(t);
  await enter('Work'); await enter('Gone'); await enter('Deep');
  ok('a set-up folder under missing parents is reachable', (await names()).join() === 'Kept', await names());
  await click(crumbAt(1)); let a = await act(); ok('a click higher in the path focuses the branch it came from', a[2].includes('gone'), a);
  await click(`${row('Clients')}.querySelector('.more')`);
  const items = await ev(`[...document.querySelectorAll('.menu button')].map(b=>b.textContent+(b.disabled?'*':'')).join()`);
  ok('the menu of a folder inside an encrypted one', items === 'Open folder,Sync this folder,Remove encryption,Stop sync', items);
  await key('ArrowDown'); let polled = await poll(); a = await act(); ok('an open menu survives a poll, with its focus', polled && a[1] === 'Sync this folder', a);
  await esc(); a = await act(); ok('Esc on a menu goes back to its button', a[3] === 'options', a);
  await sleep(30); a = await act(); ok('the focus stays after the redraw held back by the menu', a[3] === 'options', a);
  const pill = `${row('Work')}.querySelector('.prob')`;
  await click(crumbAt(0)); await click(pill); a = await act(); ok('a click on the problems pill focuses Show', a[1] === 'Show', a);
  polled = await poll(); ok('the problems popup survives a poll', polled && await ev(`!!${q('.pop')}`));
  await click(pill); ok('a second click on the pill closes the popup', !(await ev(`!!${q('.pop')}`)));
  await click(pill); await esc(); a = await act(); ok('Esc on a popup opened by click goes back to the pill', a[3] === 'problems', a);
  await click(pill); await click(q('#s-home h4.section:not(#queueTitle)')); ok('a click outside closes the popup', !(await ev(`!!${q('.pop')}`)));
  ok('the pill and its popup do not open the row', await where() === 'Home', await where());
  await hover(`${row('Work')}.querySelector('.hstate')`); await sleep(300); await shot('tip.png');
  await size(860, 600); await enter('Work'); await enter('Clients'); await enter('Acme');
  const fits = () => ev(`[document.documentElement.scrollWidth,innerWidth]`);
  let [page, width] = await fits(); await shot('860.png'); ok('no sideways scroll at 860, two levels down', page <= width, page);
  await size(430, 600); await idle();
  [page, width] = await fits(); await shot('430.png'); ok('no sideways scroll at 430, two levels down', page <= width, page);
}

async function changes(t) {
  const { ev, ok, where, click, until, idle, key, esc } = t, { act, listed, forget, enter } = helpers(t);
  await enter('Photos'); await enter('Family'); await forget();
  await click(`${row('Kids')}.querySelector('.more')`); await click(item('Stop sync'));
  await until(`${q('#confirmBox')}.open`); await click(q('#confirmOk'));
  await until(`${row('Kids')}.querySelector('.hstate').textContent==='Stopped'`); await idle();
  ok('after Stop sync inside: the row has Start sync, at the same level', await ev(`${row('Kids')}.querySelector('.row-go')?.title`) === 'Start sync' && await where() === 'Home/Photos/Family', await where());
  ok('after a change only the open level is listed again', (await listed()).join() === 'D:\\Photos\\Family', await listed());
  await forget(); await click(arrow(1));
  ok('after a change a dropped level is listed again for its dropdown', (await listed()).join() === 'D:\\Photos', await listed());
  await esc();
  await click(crumbAt(0)); await enter('Work'); await ev(`fake.pick='D:\\\\Photos\\\\Family\\\\Weddings'`);
  await click(q('#addFolder')); await until(`${q('#confirmBox')}.open`);
  await click(`[...document.querySelectorAll('#confirmBox button')].find(b=>b.textContent==='Standard sync')`);
  await until(`${q('#confirmTitle')}.textContent==='Add this folder?'&&${q('#confirmBox')}.open`); await click(q('#confirmOk'));
  await until(`document.querySelectorAll('.crumb').length===3&&!!${q('.revealed')}`); await idle();
  let a = await act(); ok('a folder added from inside another is revealed', await where() === 'Home/Photos/Family' && a[2].includes('weddings'), [await where(), a]);
  await key('Tab', 'Tab', 9); a = await act(); ok('Tab from a revealed row goes into it', a[3] === 'open', a);
}

// plain: the fake's own folders, none added.
export default [
  { name: 'show and dropdown', run: dropdown, plain: true },
  { name: 'loading, errors, retry', run: loading, plain: true },
  { name: 'filter, late answer, folder gone', run: filtering, plain: true },
  { name: 'menus and popup', run: menusAndPopup, plain: true },
  { name: 'a change, an added folder', run: changes, plain: true }
];
