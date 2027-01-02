// How a row looks and what a click on it does: path bar tag, row height, tips, second line, long names.

const P = 'D:\\Photos', W = 'D:\\Work';

const tip = el => `(()=>{const e=${el};const s=getComputedStyle(e,'::after');return {tip:e.dataset.tip||'',shown:s.content,focused:document.activeElement===e,tab:e.tabIndex}})()`;

async function looks({ ev, sleep, size, shot, hover, ok, row, show, click, home, key }) {
  await home();
  ok('the path bar has no tag at Home', !(await ev(`!!document.querySelector('#homePath .kind')`)));
  const bar = `(()=>{const k=[...document.querySelector('#homePath').children].filter(e=>!e.classList.contains('menu'));const t=k.at(-1),c=k.at(-2);
    return {cls:t.className,text:t.textContent,after:!!c&&c.getAttribute('aria-current')==='page'&&t.getBoundingClientRect().left>=c.getBoundingClientRect().right}})()`;
  for (const [p, kind] of [[P, 'Plain'], [W, 'Encrypted'], [P + '\\Private', 'Encrypted'], [W + '\\Clients', 'Encrypted'], [P + '\\Family', 'Plain']]) {
    await show(p); await click(`(${row(p)}).querySelector('.hname')`);
    const t = await ev(bar);
    ok(`the path bar ends with the ${kind} tag in ${p}`, t.cls === (kind === 'Encrypted' ? 'kind enc' : 'kind') && t.text === kind && t.after, t);
  }

  // Every row with no second line is one line, 32 px.
  for (const width of [1100, 860]) {
    await size(width, 800);
    const heights = [];
    for (const p of [null, P, W, W + '\\Clients']) {
      if (p) { await show(p); await click(`(${row(p)}).querySelector('.hname')`); } else await home();
      heights.push(...await ev(`[...document.querySelectorAll('#homeFolders .hrow:not(.tnote)')].filter(r=>!r.querySelector('.hnote')).map(r=>[r.querySelector('.hname').textContent.slice(0,20),r.querySelector('.hline').getBoundingClientRect().height,r.getBoundingClientRect().height])`));
      if (!p) await shot(`home-${width}.png`);
    }
    ok(`${heights.length} rows with one line are 32 px high at ${width} px (the row may add its 1 px border)`,
      heights.length > 8 && heights.every(([, line, box]) => line === 32 && box <= 33), heights.filter(([, line, box]) => line !== 32 || box > 33));
  }
  await size(1100, 800);
  await home();
  ok('a row on Home names no subfolder and counts none', await ev(`![...document.querySelectorAll('#homeFolders .hrow')].some(r=>/Raw files|Clients|Albums|\\d+ folders?\\b/.test(r.textContent))`));

  // A state's details: in order, under the state's own words, on hover and on focus, never as text on the page.
  const priv = P + '\\Private';
  await show(priv);
  const state = `(${row(priv)}).querySelector('.hstate')`;
  const want = ['Up to date', '2 of 5 files', 'Its old copy in PikPak is deleted once the new copy is complete and checked.', 'Last synced today at 12:45'];
  await hover(state); await sleep(300);
  let t = await ev(tip(state));
  ok('the state tip has its lines in order, on hover', t.tip === want.join('\n') && t.shown.includes('2 of 5 files') && t.shown.includes('old copy') && t.shown.includes('Last synced'), t);
  await shot('state-tip.png');
  await hover(`document.querySelector('#s-home h4.section:not(#queueTitle)')`);
  await ev(`(${row(priv)}).querySelector('[data-focus-key=pikpak-name]').focus()`);
  await key('Tab', 'Tab', 9); await sleep(80);
  t = await ev(tip(state));
  ok('the state tip shows on keyboard focus', t.focused && t.shown.includes('2 of 5 files') && t.shown.includes('Last synced'), t);
  const visible = await ev(`(${row(priv)}).innerText`);
  ok('the state details are not text on the page', !/last synced|old copy|2 of 5/i.test(visible), visible);
  await show(P + '\\Family');
  t = await ev(tip(`(${row(P + '\\Family')}).querySelector('.hstate')`));
  ok('the state tip of a subfolder says whose last sync it was', t.tip === 'Included in Photos\nPhotos last synced today at 10:12', t);

  // A second line exactly for a problem; a paused or stopped folder stays on one line, with its icon.
  const second = async (p, expect) => {
    if (p) { await show(p); await click(`(${row(p)}).querySelector('.hname')`); } else await home();
    const got = await ev(`[...document.querySelectorAll('#homeFolders .hrow:not(.tnote)')].map(r=>[r.querySelector('.hname').textContent,!!r.querySelector('.hnote'),!!r.querySelector('.hnote')&&!r.querySelector('.hnote').textContent])`);
    const wrong = got.filter(([n, has, empty]) => has !== expect.includes(n) || empty);
    const missing = expect.filter(n => !got.some(g => g[0] === n));
    ok(`a second line only for a problem, in ${p || 'Home'}`, !wrong.length && !missing.length, { wrong, missing });
  };
  await second(null, ['Empty', 'Away']);
  await second(P, ['Mism', 'Nomark', 'Shortcut', 'Locked', 'Was encrypted']);
  await second('E:\\Stopped', ['In']);
  await second(W, ['Gone']);

  // The PikPak name, on the tag of an encrypted folder or, with no tag, in the state tip.
  const named = async (p, sel, label) => {
    await show(p);
    const el = `(${row(p)}).querySelector('${sel}')`;
    await ev(`document.activeElement.blur()`);
    await hover(el); await sleep(300);
    let t = await ev(tip(el));
    ok(`the PikPak name shows on hover: ${label}`, /In PikPak: PC-Mirror\//.test(t.shown), t);
    await hover(`document.querySelector('#s-home h4.section:not(#queueTitle)')`);
    await ev(`(${row(p)}).focus()`);
    let n = 0;
    while (n++ < 8 && !(await ev(`document.activeElement===${el}`))) await key('Tab', 'Tab', 9);
    await sleep(80);
    t = await ev(tip(el));
    ok(`the PikPak name shows on focus by Tab: ${label}`, t.focused && /In PikPak: PC-Mirror\//.test(t.shown), t);
  };
  await named(W, '.kind', 'tag, top-level encrypted');
  await named(P + '\\Private', '.kind', 'tag, encrypted inside plain');
  await named(P + '\\Private\\Scans', '.hstate', 'no tag (encrypted inside encrypted), in the state tip');
  ok('an encrypted folder inside an encrypted one has no tag', !(await ev(`!!(${row(P + '\\Private\\Scans')}).querySelector('.kind')`)));
  await shot('pikpak-name-tip.png');
}

// A click on an empty part of a row's first line opens it; another button on the row does not. And a top-level folder's
// own problem shows on its own row.
async function rowClicks({ ev, size, shot, ok, idle, poll, row, where, show, click, clickAt, home, esc }) {
  // Real mouse events on a point of the first line that is the line itself or its right-hand box: no text, no button.
  const clickEmpty = async p => {
    const el = `(()=>{const l=(${row(p)}).querySelector('.hline');l.scrollIntoView({block:'center'});const b=l.getBoundingClientRect(),y=b.y+b.height/2;
      for(let x=b.right-3;x>b.x;x-=3){const t=document.elementFromPoint(x,y);if(t===l||t===l.querySelector('.hright'))return {x,y,what:t.className}}return null})()`;
    const at = await ev(el);
    // what the press, release and click reached, for the report if the row does not open
    await ev(`window.__ev=[];for(const n of ['mousedown','mouseup','click'])document.addEventListener(n,e=>window.__ev.push(n+' '+e.target.className+(e.target.isConnected?'':' (redrawn)')),{capture:true,once:true})`);
    if (at) await clickAt(at.x, at.y);
    await idle();
    if (at) at.events = await ev('window.__ev');
    return at;
  };
  await ev(`window.ovr['folders.resume']=window.ovr['folders.start']=()=>({})`);
  for (const width of [1100, 430]) {
    await size(width, 800);
    for (const [p, want] of [[W, 'Home/Work'], [P, 'Home/Photos'], ['E:\\Music', 'Home/Music']]) {
      await home();
      const at = await clickEmpty(p), now = await where();
      ok(`a click on an empty part of the first line opens ${p}, at ${width}`, !!at && now === want, { at, now });
    }
    await show(P + '\\Private');
    let at = await clickEmpty(P + '\\Private'), now = await where();
    ok(`a click on an empty part of the first line opens a subfolder row, at ${width}`, !!at && now === 'Home/Photos/Private', { at, now });
    for (const [p, sel, label, opened] of [[W, '.more', 'the "..." button', '.menu'], [W, '.prob', 'the problems pill', '.pop'], ['E:\\Music', '.row-go', 'Resume', null], ['E:\\Stopped', '.row-go', 'Start sync', null]]) {
      await home();
      const calls = await ev('fake.calls.length');
      await click(`(${row(p)}).querySelector('${sel}')`);
      const got = await ev(`({at:[...document.querySelectorAll('.crumb')].map(e=>e.textContent).join('/'),opened:${opened ? `!!document.querySelector('${opened}')` : `fake.calls.slice(${calls}).some(c=>c[0]==='${label === 'Resume' ? 'folders.resume' : 'folders.start'}')`}})`);
      ok(`${label} on ${p} does its own thing and does not open the row, at ${width}`, got.at === 'Home' && got.opened, got);
      await esc();
    }
  }

  await size(1100, 800);
  await ev(`(()=>{const p='E:\\\\Broken';fake.pc[p]={kids:{Inner:{kids:{}}}};fake.status.Folders.push({...fake.status.Folders[0],Name:'Broken',Local:p,Id:'id-broken',RunToken:p,TopLevel:true,StoppedInside:0,Pill:'Needs attention',PillTone:'warn',IssueKind:'needs-repair',Issue:'Broken needs a repair run.'})})()`);
  await poll(); await home();
  for (const [p, state, issue, button] of [['E:\\Broken', 'Needs attention', 'Broken needs a repair run.', null],
    ['E:\\Empty', 'Needs attention', 'Two folders have the same ID.', 'Choose…'], ['F:\\Away', 'Drive not connected', 'Connect the drive for this folder.', null]]) {
    const got = await ev(`(()=>{const r=${row(p)};const seen=e=>!!e&&e.getBoundingClientRect().height>0;const s=r.querySelector('.hstate'),i=r.querySelector('.hnote .fissue');
      return {state:seen(s)?s.textContent:null,issue:seen(i)?i.textContent:null,buttons:[...r.querySelectorAll('.hnote button')].map(b=>b.textContent),inside:!!r.querySelector('.prob'),
        times:[...document.querySelectorAll('#s-home .fissue')].filter(e=>e.textContent===${JSON.stringify(issue)}).length}})()`);
    ok(`the problem of top-level ${p} is on its own row, once, and not counted as inside`,
      got.state === state && got.issue === issue && got.times === 1 && !got.inside && (!button || got.buttons.includes(button)), got);
  }
  await shot('own-problems.png');
}

// A long name gives way before the state words, the problems pill or the menu button
async function longNames({ ev, size, shot, ok, poll, row, show, click, home }) {
  const name = (start, n) => (start + ' folder with a very long name ').repeat(9).slice(0, n - 1) + 'z';
  const LENGTHS = [40, 100, 150];
  const attention = LENGTHS.map(n => 'E:\\' + name('Broken', n)), stopped = LENGTHS.map(n => 'E:\\' + name('Halted', n));
  const inside = P + '\\' + name('Included', 150);
  await ev(`(()=>{const rows=fake.status.Folders,base=rows[0];
    const add=(Local,over)=>rows.push({...base,Name:Local.split('\\\\').pop(),Local,Id:'long'+Local,RunToken:Local,StoppedInside:0,...over});
    for(const p of ${JSON.stringify(attention)}){fake.pc[p]={kids:{Inner:{kids:{}}}};
      add(p,{TopLevel:true,Pill:'Needs attention',PillTone:'warn',IssueKind:'needs-repair',Issue:'This folder needs a repair run.'});
      add(p+'\\\\Inner',{TopLevel:false,Pill:'Needs attention',PillTone:'warn',Issue:'Broken inside.'})}
    for(const p of ${JSON.stringify(stopped)}){fake.pc[p]={kids:{}};add(p,{TopLevel:true,Pill:'Stopped',PillTone:'wait',Stopped:true,OwnStopped:true})}
    fake.pc['D:\\\\Photos'].kids[${JSON.stringify(inside.split('\\').pop())}]={kids:{}}})()`);
  await poll();
  const measure = p => ev(`(()=>{const r=${row(p)},t=r.querySelector('.hstate > span'),b=t.getBoundingClientRect(),h=t.parentElement.getBoundingClientRect();
    const range=document.createRange();range.selectNodeContents(t);const full=range.getBoundingClientRect().width;
    const inWindow=e=>{if(!e)return null;const x=e.getBoundingClientRect();return x.width>0&&x.left>=0&&x.right<=innerWidth};
    return {text:t.textContent,needs:t.scrollWidth,has:t.clientWidth,textPx:+full.toFixed(3),boxPx:+b.width.toFixed(3),visible:Math.round(Math.max(0,Math.min(b.right,h.right,innerWidth)-Math.max(b.left,h.left,0))),
      prob:inWindow(r.querySelector('.prob')),more:inWindow(r.querySelector('.more')),page:document.documentElement.scrollWidth-innerWidth}})()`);
  // scrollWidth and clientWidth are rounded, and a fraction of a pixel short already draws an ellipsis
  const readable = m => m.has > 0 && m.needs <= m.has && m.textPx <= m.boxPx + 0.01 && m.visible >= m.has;
  const group = async (label, paths, want, pill, width) => {
    const got = [];
    for (let i = 0; i < paths.length; i++) got.push({ name: paths[i].split('\\').pop().length, ...await measure(paths[i]) });
    ok(`state "${want}" is whole, ${label}, beside names of ${got.map(g => g.name).join(', ')} characters, at ${width}`,
      got.every(g => g.text === want && readable(g)), got.filter(g => g.text !== want || !readable(g)));
    ok(`${pill ? 'problems pill and ' : ''}"..." inside the window and no sideways scroll, ${label} with a long name, at ${width}`,
      got.every(g => g.more && (!pill || g.prob) && g.page <= 0), got.filter(g => !g.more || (pill && !g.prob) || g.page > 0));
  };
  for (const width of [1100, 860, 700, 573, 430]) {
    await size(width, 800); await home();
    await group('needs attention with a problems pill', attention, 'Needs attention', true, width);
    await group('stopped', stopped, 'Stopped', false, width);
    await shot(`long-names-${width}.png`);
    await click(`(${row(P)}).querySelector('.hname')`);
    await group('ordinary subfolder', [inside], 'Included in Photos', false, width);
  }
}

export default [
  { name: 'tags, heights, tips and second lines', run: looks },
  { name: 'clicks on a row, own problems', run: rowClicks },
  { name: 'long names', run: longNames }
];
