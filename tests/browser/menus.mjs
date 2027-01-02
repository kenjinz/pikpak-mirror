// Every row's "..." menu and buttons: the items in order, what is off and why, and what each item does.

// One row per folder: [path, menu items, row buttons]. The Resume / Start sync icon counts as a button, by its label
// without the folder's name. After an item or button:
//   !       drawn as dangerous
//   +       a change outside the list of folder changes: off while a sync runs, and while a folder change waits or runs
//   =word   always off, for the reason OFF[word]
const ROWS = [
  ['D:\\Photos', 'Open folder, Sync this folder, Make encrypted+, Pause syncing, Start sync for all subfolders, Stop sync!', ''],
  ['D:\\Work', 'Open folder, Sync this folder, Remove encryption+, Pause syncing, Start sync for all subfolders, Stop sync!', ''],
  ['E:\\Music', 'Open folder, Sync this folder=paused, Resume, Stop sync!', 'Resume'],
  ['E:\\Empty', 'Open folder, Sync this folder, Make encrypted+, Pause syncing, Stop sync!', 'Choose…+'],
  ['E:\\Stopped', 'Open folder, Start sync, Start sync for all subfolders, Remove from list', 'Start sync'],
  ['F:\\Away', 'Open folder, Sync this folder, Make encrypted+, Pause syncing, Stop sync!', ''],
  ['D:\\Photos\\Raw files', 'Open folder, Start sync', 'Start sync'],
  ['D:\\Photos\\Private', 'Open folder, Sync this folder, Remove encryption+, Pause syncing, Stop sync!', ''],
  ['D:\\Photos\\Private\\Scans', 'Open folder, Sync this folder, Remove encryption+, Pause syncing, Stop sync!', ''],
  ['D:\\Photos\\Mism', 'Open folder, Sync this folder, Make encrypted+, Pause syncing, Stop sync!', 'Locate…+, Use this folder anyway+'],
  ['D:\\Photos\\Nomark', 'Open folder, Sync this folder, Make encrypted+, Pause syncing, Stop sync!', 'Locate…+, Use this folder anyway+'],
  ['D:\\Work\\Clients\\Acme\\Invoices', 'Open folder, Sync this folder, Remove encryption+, Pause syncing, Stop sync!', 'Locate…+'],
  ['D:\\Work\\Clients\\Globex\\Reports', 'Open folder, Sync this folder, Repair+, Remove encryption+, Pause syncing, Stop sync!', ''],
  ['E:\\Stopped\\In', 'Open folder', ''],
  ['D:\\Photos\\Family', 'Open folder, Sync this folder, Make encrypted+, Stop sync!', ''],
  ['D:\\Photos\\Wallpapers', 'Open folder, Sync this folder, Make encrypted+, Stop sync!', ''],
  ['D:\\Photos\\Shortcut', 'Open folder, Make encrypted=link, Stop sync!=link', ''],
  ['D:\\Photos\\Locked', 'Open folder, Make encrypted=unreadable, Stop sync!=unreadable', ''],
  ['D:\\Photos\\Was encrypted', 'Open folder, Sync this folder, Make encrypted=wasEncrypted, Stop sync!=wasEncrypted', ''],
  ['D:\\Photos\\Private\\Documents', 'Open folder, Sync this folder, Remove encryption+, Stop sync!', ''],
  ['D:\\Work\\Notes', 'Open folder, Sync this folder, Remove encryption+, Stop sync!', ''],
  ['D:\\Work\\Gone', 'Remove encryption=missing, Stop sync!=missing', ''],
  ['E:\\Music\\Albums', 'Open folder, Sync this folder=paused, Make encrypted=inPaused, Stop sync!=inPaused', ''],
  ['E:\\Stopped\\Free', 'Open folder, Make encrypted=inStopped, Stop sync!=inStopped', '']
];
const RUNNING = 'A sync is running. Try again when it has finished.';
const LIST_BUSY = 'Waiting for your folder changes to finish.';
const OFF = {
  paused: 'Paused. Resume it first.',
  link: 'A link: PikPak Sync does not follow it.',
  unreadable: "This folder couldn't be read.",
  wasEncrypted: 'Its ID file says it was set up as an encrypted folder. Use Add a folder on it to keep that kind.',
  missing: 'Not found on this PC.',
  inPaused: 'Resume Music first.',
  inStopped: 'It is stopped with Stopped.'
};
const MODES = {
  idle: 'fake.status.SyncRunning=false',
  'sync running, can queue': 'fake.status.SyncRunning=true;fake.status.ChangeDetection={CanQueue:true}',
  'sync running, cannot queue': 'fake.status.SyncRunning=true;fake.status.ChangeDetection={CanQueue:false}'
};
// A fourth mode, 'list busy', is set up by its own check: a folder change runs.

// [[text, off, reason, dangerous]] of a list in ROWS, as it must show in mode.
const expected = (list, mode) => (list ? list.split(', ') : []).map(spec => {
  const [, text, danger, mark] = spec.match(/^(.*?)(!?)(\+|=\w+)?$/);
  const outside = mark === '+' && mode !== 'idle';
  const reason = mark?.startsWith('=') ? OFF[mark.slice(1)] : outside ? (mode === 'list busy' ? LIST_BUSY : RUNNING) : '';
  return [text, !!reason, reason, !!danger];
});

// What a menu item does: the actions it sends, with their arguments, and the box it opens. {n} is the folder's name.
// The set-up folders of ROWS that are encrypted.
const PRIVATE = ['D:\\Work', 'D:\\Photos\\Private', 'D:\\Photos\\Private\\Scans', 'D:\\Work\\Clients\\Acme\\Invoices', 'D:\\Work\\Clients\\Globex\\Reports'];
// How an action names the folder at path.
const folder = path => ({ name: path.split('\\').pop(), private: PRIVATE.includes(path) });
const STAYS = 'Your files on this PC will stay in place.New and changed files in it are no longer synced. It stays on Home, marked Stopped, so you can start it again.';
const ALSO_DELETE = 'Also delete this folder from PikPakThis deletes the PikPak copy of the folder and the copies of any folders inside it.';
const KEPT = kind => 'Nothing is deleted: the folder stays on this PC, and its copy stays in PikPak.It is added to your folders as ' + kind;
const AGAIN = 'The folder is uploaded again. That counts toward your daily transfer limit.' +
  "PikPak's free space couldn't be checked. The change checks it again before it starts.The old copy is in PikPak." +
  "Delete the old copy from PikPakIt is deleted only after the new copy is complete and checked, then it goes to PikPak's trash. " +
  'Empty the trash there to remove it for good.';
// actions(path): [[action, arguments]] an item on the folder at path sends.
const sends = (action, args) => ({ actions: path => [[action, args(path)]] });
const box = (title, body, ok, actions = () => []) => ({ actions, title, body, buttons: ['Cancel', ok] });
const review = to => path => [['folders.convertReview', { path, to }]];
const encrypt = box('Make {n} encrypted?', "PikPak can't read {n} afterwards. Another app needs your recovery key to open the files." + AGAIN,
  'Make encrypted', review('encrypted'));
const decrypt = box('Remove encryption from {n}?', 'PikPak can read the files in {n} afterwards. They are no longer locked with your recovery key.' + AGAIN,
  'Remove encryption', review('plain'));
const stop = inside => box('Stop syncing {n}?', STAYS + inside + ALSO_DELETE, 'Stop sync');
const stopSub = kept => box('Stop syncing {n}?', KEPT(kept) + ' Use Start sync on its row to sync it again.', 'Stop sync');
const repair = box('Repair {n}?', "This folder needs a repair run.Nothing was deleted: the sync of this folder stopped on purpose." +
  "If PikPak's copy was deleted by mistake, restore it from the PikPak app's Trash if you can, then wait for the next sync." +
  'Otherwise, Repair merges this PC and PikPak. Nothing is deleted; if a file differs on the two sides, the replaced copy is kept in your deleted files for 30 days.' +
  "Whatever is missing is uploaded. That counts against PikPak's upload limit, so a big folder can take several days." +
  'If you really meant to delete the folder from PikPak, delete it on this PC instead, or remove it from syncing.', 'Repair');
const forget = box('Remove {n} from the list?', 'Nothing is deleted: the folder stays on this PC and its copy stays in PikPak. If you add it again, it keeps its kind.',
  'Remove from list');

// Items that are the same wherever they are on: what they do.
const ITEMS = {
  'Sync this folder': sends('sync.folder', path => ({ path })),
  'Make encrypted': encrypt,
  'Remove encryption': decrypt,
  'Pause syncing': sends('folders.pause', folder),
  Resume: sends('folders.resume', folder),
  'Start sync': sends('folders.start', path => ({ ...folder(path), all: false })),
  'Start sync for all subfolders': sends('folders.start', path => ({ ...folder(path), all: true })),
  'Remove from list': forget,
  Repair: repair
};
// "Stop sync" says what is inside the folder, or what a subfolder becomes.
const inside = n => 'The ' + n + (n === 1 ? ' set-up folder inside it stops too.' : ' set-up folders inside it stop too.');
const STOPS = {
  'D:\\Photos': stop(inside(4)),
  'D:\\Work': stop(inside(2)),
  'D:\\Photos\\Private': stop(inside(1)),
  'D:\\Photos\\Family': stopSub('a synced folder, stopped, so Photos leaves it alone.'),
  'D:\\Photos\\Wallpapers': stopSub('a synced folder, stopped, so Photos leaves it alone.'),
  'D:\\Photos\\Private\\Documents': stopSub('an encrypted folder, stopped, so Private leaves it alone.'),
  'D:\\Work\\Notes': stopSub('an encrypted folder, stopped, so Work leaves it alone.')
};
const does = (path, item) => {
  const what = item === 'Stop sync' ? STOPS[path] || stop('') : ITEMS[item];
  if (!what) return undefined;
  const name = path.split('\\').pop(), named = s => s?.split('{n}').join(name);
  return { ...what, actions: what.actions(path), title: named(what.title), body: named(what.body) };
};

// The answers the page asks for by itself; every other call is an action the item sent.
const BACKGROUND = "['status','folders.tree','private.pikpakNames','config.get','activity.get','cleanup','folders.ensureIds','backup.push','about']";

async function readRow({ ev, press, row, esc }, p) {
  const r = row(p);
  const name = ' ' + p.split('\\').pop();
  const buttons = await ev(`[...(${r}).querySelectorAll('.row-go,.row-btns button')].map(b=>[b.textContent||b.getAttribute('aria-label').replace(${JSON.stringify(name)},''),b.disabled,b.disabled?b.title:'',b.classList.contains('danger')])`);
  await press(`(${r}).querySelector('.more')`);
  const items = await ev(`[...document.querySelectorAll('.menu button')].map(b=>[b.textContent,b.disabled,b.disabled?b.title:'',b.classList.contains('danger')])`);
  await esc();
  return { items, buttons };
}

async function compare(t, p, mode, items, buttons) {
  await t.show(p);
  const got = await readRow(t, p);
  const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);
  t.ok(`menu of ${p}, ${mode}: items, order, off and why`, same(got.items, expected(items, mode)), got.items);
  t.ok(`row buttons of ${p}, ${mode}`, same(got.buttons, expected(buttons, mode)), got.buttons);
  return got;
}

// Picks an item and reports what it did, then cancels any box.
async function pick({ ev, sleep, press, row, until, frame }, p, item) {
  await ev(`window.__closed=window.closedBoxes;window.__from=fake.calls.length`);
  await press(`(${row(p)}).querySelector('.more')`);
  await press(`[...document.querySelectorAll('.menu button')].find(b=>b.textContent===${JSON.stringify(item)})`);
  // Until the box and the calls stop changing.
  let last = '', same = 0;
  for (let n = 0; n < 500 && same < 5; n++) {
    await sleep(20);
    const now = await ev(`[fake.calls.length,fake.done,document.querySelector('#confirmBox').open].join()`);
    const [calls, done] = now.split(',');
    same = now === last && calls === done ? same + 1 : 0;
    last = now;
  }
  const got = await ev(`(()=>{const d=document.querySelector('#confirmBox');const o={actions:fake.calls.slice(window.__from).filter(c=>!${BACKGROUND}.includes(c[0]))};
    if(d.open){o.title=d.querySelector('#confirmTitle').textContent;o.body=d.querySelector('#confirmBody').textContent;o.buttons=[...d.querySelectorAll('.row-actions button')].map(b=>b.textContent);document.querySelector('#confirmCancel').click()}return o})()`);
  // The box's close event can wait for a drawn frame.
  if (got.title) { await frame(); await until('window.closedBoxes>window.__closed'); }
  return got;
}

// With nothing running: each menu and its row buttons, then what every item that is on does.
const PARTS = 4;
// The fake's status stays as it is: a change would otherwise alter the folders still to be picked. A queued answer lets
// the list go on at once after "Sync this folder".
const KEEP = "for(const a of ['pause','resume','stop','stopInside','start','forget','deleteRemote'])window.ovr['folders.'+a]=()=>({});" +
  "window.ovr['sync.folder']=()=>({queued:true})";
const actions = part => ({
  name: `menus and their actions, ${part + 1} of ${PARTS}`,
  async run(t) {
    await t.ev(MODES.idle); await t.ev(KEEP); await t.poll();
    for (const [p, items, buttons] of ROWS.filter((_, i) => i % PARTS === part)) {
      const shown = (await compare(t, p, 'idle', items, buttons)).items;
      for (const [text, off] of expected(items, 'idle')) {
        if (off || text === 'Open folder') continue;
        if (!shown.some(i => i[0] === text && !i[1])) {
          t.ok(`${text} on ${p}: the actions sent and the box opened`, false, 'the menu has no such item that is on');
          continue;
        }
        // Opening the levels again from Home only when the row is gone.
        if (!await t.ev(`!!(${t.row(p)})`)) await t.show(p);
        const got = await pick(t, p, text), want = does(p, text);
        const fields = o => o && JSON.stringify([o.actions, o.title, o.body, o.buttons]);
        t.ok(`${text} on ${p}: the actions sent and the box opened`, fields(got) === fields(want), got);
      }
    }
  }
});

const whileSyncing = {
  name: 'menus while a sync runs',
  async run(t) {
    for (const mode of ['sync running, can queue', 'sync running, cannot queue']) {
      await t.ev(MODES[mode]); await t.poll();
      for (const [p, items, buttons] of ROWS) await compare(t, p, mode, items, buttons);
    }
  }
};

// While a folder change runs, the changes outside the list are off. The one that runs is on a folder of its own, so
// that it concerns none of ROWS.
const whileBusy = {
  name: 'menus while the list is busy',
  async run(t) {
    await t.ev(MODES.idle);
    await t.ev(`(()=>{const f=fake;f.pc['G:\\\\Busy']={kids:{}};f.status.Folders.push({...f.status.Folders[0],Name:'Busy',Local:'G:\\\\Busy',Id:'id-busy',RunToken:'G:\\\\Busy',StoppedInside:0});hold('folders.pause')})()`);
    await t.poll();
    await t.home();
    await t.press(`(${t.row('G:\\Busy')}).querySelector('.more')`);
    await t.press(`[...document.querySelectorAll('.menu button')].find(b=>b.textContent==='Pause syncing')`);
    t.ok('a folder change runs', await t.until("fake.calls.some(c=>c[0]==='folders.pause')", 5000));
    await t.idle();
    for (const [p, items, buttons] of ROWS) await compare(t, p, 'list busy', items, buttons);
    await t.ev(`release('folders.pause')`);
    await t.idle();
  }
};

export default [...Array.from({ length: PARTS }, (_, part) => actions(part)), whileSyncing, whileBusy];
