// Getting to a folder's row (problems popup, activity panel, add, locate) and what changes under the user.

const P = 'D:\\Photos', W = 'D:\\Work';

async function popupsAndReveal({ ev, sleep, size, shot, ok, until, idle, poll, row, where, show, click, home }) {
  const marked = () => ev(`(()=>{const a=document.activeElement,b=a.getBoundingClientRect();return {name:a.querySelector?.('.hname')?.textContent||a.tagName,revealed:a.classList.contains('revealed'),marks:document.querySelectorAll('.revealed').length,inView:b.top>=0&&b.bottom<=innerHeight+1}})()`);
  const landed = async (label, path, name) => {
    const at = await where(), m = await marked();
    ok(label, at === path && m.name === name && m.revealed && m.marks === 1 && m.inView, { at, ...m });
  };
  const popup = async (p, expect) => {
    await home();
    await click(`(${row(p)}).querySelector('.prob')`);
    const got = await ev(`[...document.querySelectorAll('.prob-item')].map(i=>[i.querySelector('b').textContent,i.querySelector('.small').textContent,i.querySelector('.fissue').textContent,i.querySelector('button').textContent,i.querySelector('button').getAttribute('aria-label')])`);
    ok(`the problems popup of ${p} names each folder, where it is, what is wrong, and Show`, JSON.stringify(got) === JSON.stringify(expect.map(([n, w, y]) => [n, w, y, 'Show', 'Show ' + n])), got);
    const pill = await ev(`(${row(p)}).querySelector('.prob').textContent`);
    ok(`the problems pill of ${p} counts them`, pill === expect.length + ' problems inside', pill);
  };
  await popup(W, [['Invoices', 'in Work › Clients › Acme', 'If you moved this folder, use Locate to show where it went.'],
    ['Reports', 'in Work › Clients › Globex', 'This folder needs a repair run.']]);
  await shot('problems-popup.png');
  await click(`document.querySelectorAll('.pop button')[0]`);
  await landed('Show opens the level, marks and focuses the row', 'Home/Work/Clients/Acme', 'Invoices');
  await popup(P, [['Mism', 'in Photos', 'The ID does not match.'], ['Nomark', 'in Photos', 'The ID file is gone.']]);
  await size(1100, 320);
  await click(`document.querySelectorAll('.pop button')[1]`);
  await landed('Show scrolls to the row in a short window, level not listed before', 'Home/Photos', 'Nomark');
  await popup(P, [['Mism', 'in Photos', 'The ID does not match.'], ['Nomark', 'in Photos', 'The ID file is gone.']]);
  await click(`document.querySelectorAll('.pop button')[1]`);
  await landed('Show scrolls to the row in a short window, level listed before', 'Home/Photos', 'Nomark');
  await size(1100, 800);

  // The activity panel's help link.
  await home();
  await ev(`window.ovr['activity.get']=()=>({runId:'r',currentRunId:'r',run:null,conversions:[],events:[],more:false,journal:{RunId:'x',Order:['D:\\\\Work\\\\Clients\\\\Globex\\\\Reports'],Totals:{failed:1},Folders:{'D:\\\\Work\\\\Clients\\\\Globex\\\\Reports':{Name:'Reports',Outcome:'failed',BytesUploaded:0}}}});fake.status.RunStamp='new'`);
  await poll();
  await until(`!document.querySelector('#syncActivity').hidden`);
  await click(`document.querySelector('.activity-toggle')`);
  const help = await until(`!document.querySelector('.activity-help').hidden`);
  ok('the activity panel shows its help link', help);
  if (help) {
    await click(`document.querySelector('.activity-help')`);
    await landed('the help link of the activity panel reveals the folder', 'Home/Work/Clients/Globex', 'Reports');
  }

  // Add, from Home.
  await home();
  await ev(`fake.pick='D:\\\\Photos\\\\Family\\\\Weddings'`);
  await click(`document.querySelector('#addFolder')`);
  await click(`[...document.querySelectorAll('#confirmBox button')].find(b=>b.textContent==='Standard sync')`);
  await until(`document.querySelector('#confirmTitle').textContent==='Add this folder?'&&document.querySelector('#confirmBox').open`);
  await click(`document.querySelector('#confirmOk')`);
  await until(`document.querySelector('.revealed')`); await sleep(100); await idle();
  await landed('a folder added from Home is revealed', 'Home/Photos/Family', 'Weddings');

  // Locate: the folder turns up somewhere else.
  await show(W + '\\Clients\\Acme\\Invoices');
  await ev(`(()=>{const f=fake;f.pc['D:\\\\Work'].kids.Clients.kids.Globex.kids.Invoices={kids:{}};f.pick='D:\\\\Work\\\\Clients\\\\Globex\\\\Invoices';
    window.ovr['folders.locateReview']=()=>({match:'same',oldPath:'D:\\\\Work\\\\Clients\\\\Acme\\\\Invoices',nested:[]});
    window.ovr['folders.locate']=a=>{const r=f.status.Folders.find(r=>r.Name===a.name);Object.assign(r,{Local:a.path,Missing:null,Pill:'Up to date',PillTone:'ok',Issue:null,IssueKind:null});return {saved:true,syncTargets:[]}}})()`);
  await click(`(${row(W + '\\Clients\\Acme\\Invoices')}).querySelector('.row-btns button')`);
  await until(`document.querySelector('#confirmBox').open`);
  await click(`document.querySelector('#confirmOk')`);
  await until(`document.querySelector('.revealed')&&document.querySelectorAll('.crumb')[3]?.textContent==='Globex'`); await sleep(100); await idle();
  await landed('a located folder is revealed where it is now', 'Home/Work/Clients/Globex', 'Invoices');
}

// Show into a long level, and long names and paths at narrow widths.
async function showAndNarrow({ ev, sleep, size, shot, ok, until, idle, poll, row, show, click, home }) {
  const WIDTHS = [860, 700, 573, 430];
  const widths = async (label, file) => {
    for (const w of WIDTHS) {
      await size(w, 700);
      const got = await ev(`(()=>{const off=[...document.querySelectorAll('#homeFolders .more')].filter(b=>b.getBoundingClientRect().right>innerWidth).length;return {page:document.documentElement.scrollWidth,window:innerWidth,menuButtonsOffScreen:off}})()`);
      await shot(`${file}-${w}.png`);
      ok(`no sideways scroll and every "..." inside the window at ${w}: ${label}`, got.page <= got.window && !got.menuButtonsOffScreen, got);
    }
    await size(1100, 800);
  };

  // Show first: Clients\\Globex has not been listed yet in this page.
  await size(1100, 800);
  await ev(`(()=>{const g=fake.pc['D:\\\\Work'].kids.Clients.kids.Globex.kids;for(let i=1;i<=35;i++)g['Folder '+String(i).padStart(2,'0')]={kids:{}}})()`);
  await home();
  await click(`(${row(W)}).querySelector('.prob')`);
  await click(`[...document.querySelectorAll('.pop button')].find(b=>b.getAttribute('aria-label')==='Show Reports')`);
  await until(`document.querySelectorAll('#homeFolders .hrow:not(.tnote)').length===36`); await idle();
  const got = await ev(`(()=>{const a=document.activeElement,b=a.getBoundingClientRect();return {name:a.querySelector?.('.hname')?.textContent||a.tagName,revealed:a.classList.contains('revealed'),top:Math.round(b.top),bottom:Math.round(b.bottom),window:innerHeight,rows:document.querySelectorAll('#homeFolders .hrow:not(.tnote)').length}})()`);
  await shot('show-long-level.png');
  ok('Show into an unlisted level with 35 other folders ends with the row inside the window',
    got.name === 'Reports' && got.revealed && got.rows === 36 && got.top >= 0 && got.bottom <= got.window, got);
  await ev('window.scrollTo(0,0)'); const first = await poll(), second = await poll(); await sleep(60);
  const kept = await ev(`({scrollY,row:document.activeElement.querySelector?.('.hname')?.textContent||document.activeElement.tagName})`);
  ok('later polls leave the scroll where the user put it, the focus stays on the revealed row', first && second && kept.scrollY === 0 && kept.row === 'Reports', kept);

  const long = 'D:\\Users\\Someone\\Documents\\Projects and archives\\Customer deliveries 2026\\Photos from the summer trip';
  const name39 = 'E:\\Holiday photographs and videos 2019-26';
  for (const [label, path, file] of [['top-level folder with a long PC path', long, 'long-path'], ['top-level folder with a 39-character name', name39, 'long-name']]) {
    await home();
    await ev(`(()=>{const p=${JSON.stringify(path)};fake.pc[p]={kids:{}};fake.status.Folders.push({...fake.status.Folders[0],Name:p.split('\\\\').pop(),Local:p,Id:'id-long',RunToken:p,TopLevel:true,StoppedInside:0})})()`);
    await poll();
    await widths(label, file);
    await ev(`fake.status.Folders=fake.status.Folders.filter(f=>f.Id!=='id-long')`);
    await poll();
  }
  await show(P + '\\Private');
  await widths('a level listing a very long folder name', 'long-level');
}

// What changes under the user: an open menu, a change made from Home, a level that shrinks or goes.
async function changesUnder({ ev, sleep, shot, key, ok, until, idle, poll, row, show, click, press, home, esc }) {
  const SYNC = `[...document.querySelectorAll('#statusActions button')].find(b=>b.textContent==='Sync now')`;
  await ev(`window.ovr['sync.start']=()=>({started:false});window.ovr['folders.pause']=()=>({})`);
  const photos = over => ev(`Object.assign(fake.status.Folders.find(f=>f.Local==='D:\\\\Photos'),${JSON.stringify(over)})`);
  const syncing = { Pill: 'Syncing now', PillTone: 'wait', RunState: 'current' };
  const idleRow = { Pill: 'Up to date', PillTone: 'ok', RunState: null };
  const stateOf = p => ev(`(${row(p)}).querySelector('.hstate > span').textContent`);
  for (const [what, open, watch, want] of [
    ['row menu', async () => { await home(); await click(`(${row(P)}).querySelector('.more')`); }, P, 'Syncing now'],
    ['problems popup', async () => { await home(); await click(`(${row(P)}).querySelector('.prob')`); }, P, 'Syncing now'],
    ['path dropdown', async () => { await show(P + '\\Family'); await click(`document.querySelector('.jump')`); }, P + '\\Family', 'Syncing with Photos']
  ]) {
    await photos(idleRow); await poll();
    await open();
    const was = await ev(`!!document.querySelector('.menu')&&!!(${SYNC})`);
    await press(SYNC); await sleep(60); await idle();
    const closed = await ev(`!document.querySelector('.menu')`);
    await photos(syncing); await poll(); await sleep(60);
    const state = await stateOf(watch);
    ok(`Sync now closes an open ${what}`, was && closed, { was, closed });
    ok(`after Sync now closed the ${what}, the next poll updates the rows`, state === want, state);
    await esc(); await sleep(30);
  }
  await photos(idleRow); await poll();

  // A dropdown opened before the refresh after a change ends.
  await home();
  await click(`(${row(W)}).querySelector('.prob')`);
  await click(`[...document.querySelectorAll('.pop button')].find(b=>b.getAttribute('aria-label')==='Show Reports')`);
  await press(`(${row(W + '\\Clients\\Globex\\Reports')}).querySelector('.more')`);
  await ev(`hold('status');hold('folders.tree')`);
  const asked = a => `fake.calls.filter(c=>c[0]==='${a}').length`;
  const polls = await ev(asked('status'));
  await press(`[...document.querySelectorAll('.menu button')].find(b=>b.textContent==='Pause syncing')`);
  await until(asked('status') + '>' + polls);
  await press(`document.querySelectorAll('.jump')[2]`);
  const early = await ev(`document.querySelector('.jump-menu')?.textContent||''`);
  const lists = await ev(asked('folders.tree'));
  await ev(`release('status')`);
  await until(asked('folders.tree') + '>' + lists);
  await ev(`release('folders.tree')`);
  await idle(); await until(`!(document.querySelector('.jump-menu')?.textContent||'').startsWith('Loading')`, 3000);
  const late = await ev(`document.querySelector('.jump-menu')?.textContent||'(closed)'`);
  ok('a dropdown opened during the refresh after a change fills in', early.startsWith('Loading') && late.includes('Globex') && !late.startsWith('Loading'), { early, late });
  await esc(); await sleep(30);

  // An encrypted row with no tag.
  await ev(`fake.status.Folders.find(f=>f.Local==='D:\\\\Photos\\\\Private\\\\Scans').LastSynced=null`); await poll();
  await show(P + '\\Private\\Scans'); await sleep(80);
  const s = await ev(`(()=>{const e=(${row(P + '\\Private\\Scans')}).querySelector('.hstate');return {text:e.textContent,label:e.getAttribute('aria-label')||'',tip:e.dataset.tip||''}})()`);
  ok('an encrypted row with no tag and no last sync keeps its words in its name and tip',
    s.label.includes(s.text) && s.tip.split('\n')[0] === s.text && /In PikPak: /.test(s.label), s);

  // The level loses its filter because it now lists 4 folders or fewer.
  const focus = () => ev(`(()=>{const a=document.activeElement;return {tag:a.tagName,id:a.id,onPath:!!a.closest('#homePath'),filterHidden:document.querySelector('#folderFilter').hidden,at:[...document.querySelectorAll('.crumb')].map(e=>e.textContent).join('/')}})()`);
  await ev(`(()=>{const k=fake.pc['E:\\\\Music'].kids;for(const n of ['x1','x2','x3','x4'])k[n]={kids:{}}})()`);
  await home(); await click(`(${row('E:\\Music')}).querySelector('.hname')`);
  await ev(`(()=>{const k=fake.pc['E:\\\\Music'].kids;for(const n of ['x1','x2','x3','x4'])delete k[n]})()`);
  await home(); await ev(`hold('folders.tree')`);
  await ev(`(${row('E:\\Music')}).querySelector('.hname').click();document.querySelector('#folderFilter').focus()`);
  const before = await focus();
  await ev(`release('folders.tree')`); await idle(); await sleep(60);
  let f = await focus();
  ok('the filter hides under the caret because the level shrank: focus goes to the path', before.id === 'folderFilter' && f.filterHidden && f.onPath, { before, after: f });

  // The open folder leaves the list.
  await home(); await click(`(${row(P)}).querySelector('.hname')`);
  await ev(`document.querySelector('#folderFilter').focus()`);
  await ev(`fake.status.Folders=fake.status.Folders.filter(f=>!/Photos|Stopped|Away/.test(f.Local.split('\\\\')[1]))`); await poll(); await sleep(60);
  f = await focus();
  ok('the open folder leaves the list with the caret in the filter: Home, focus on the path', f.at === 'Home' && f.onPath, f);
}

export default [
  { name: 'problems popup and reveal', run: popupsAndReveal },
  { name: 'show and narrow widths', run: showAndNarrow },
  { name: 'changes under the user', run: changesUnder }
];
