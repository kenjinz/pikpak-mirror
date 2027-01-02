// A press held over a refresh: the button goes down, a status poll (or a level's answer) comes back, the button goes up.
// The press must keep its click, and Home must catch up by itself afterwards, however the press ends.

const W = 'D:\\Work', C = 'D:\\Work\\Clients';
const q = s => `document.querySelector(${JSON.stringify(s)})`;
const SYNC_NOW = `[...document.querySelectorAll('#statusActions button')].find(b=>b.textContent==='Sync now')`;

const helpers = t => {
  const { send, ev, ok, poll, row, until } = t;
  const mouse = (type, x, y, button = 'left', buttons) => send('Input.dispatchMouseEvent',
    { type, x, y, button, clickCount: 1, buttons: buttons ?? (type === 'mouseReleased' ? 0 : { left: 1, right: 2, middle: 4, none: 0 }[button]) });

  // The centre of el, or with empty a point of a row's first line that is the line itself or its right-hand box. Null when
  // nothing there can be pressed.
  const point = (el, empty) => ev(`(()=>{const e=${el};if(!e)return null;e.scrollIntoView({block:'nearest'});const b=e.getBoundingClientRect(),y=b.y+b.height/2;
    if(!${!!empty}){const x=b.x+b.width/2,t=document.elementFromPoint(x,y);return t&&e.contains(t)?{x,y}:null}
    for(let x=b.right-3;x>b.x;x-=3){const t=document.elementFromPoint(x,y);if(t===e||t===e.querySelector('.hright'))return {x,y}}return null})()`);

  // Presses on el and keeps the button down. Remembers the elements a redraw would replace. Null, and a failed check,
  // when the press did not reach the control: what follows would then pass or fail for the wrong reason.
  const down = async (label, el, empty) => {
    const at = await point(el, empty);
    if (!at) { ok(`${label}: the control can be pressed`, false, el); return null; }
    await ev(`(()=>{const e=${el};window.__held={el:e,status:document.querySelector('#statusActions button'),path:document.querySelector('#homePath .crumb')};
      window.__down=false;document.addEventListener('mousedown',ev=>{window.__down=e.contains(ev.target)},{capture:true,once:true})})()`);
    await mouse('mousePressed', at.x, at.y);
    const reached = await ev('window.__down');
    ok(`${label}: the press reaches the control`, reached, reached);
    return at;
  };

  // New data in the fake that both a status block and the list of the level at (null: Home) would show.
  let n = 0, level = null;
  const change = async at => {
    n++;
    level = at;
    await ev(`(()=>{const rows=fake.status.Folders.filter(r=>!r.Name.startsWith('zz new '));const Name='zz new ${n}',at=${JSON.stringify(at)},Local=(at||'Z:')+'\\\\'+Name;
      rows.push({...fake.status.Folders[0],Name,Local,Id:'id-'+Name,RunToken:Local,TopLevel:at===null,StoppedInside:0,Pill:'Up to date',PillTone:'ok'});
      fake.status.Folders=rows;fake.status.Title='Newest ${n}'})()`);
  };
  const shown = () => ev(`({title:document.querySelector('#statusTitle').textContent,list:[...document.querySelectorAll('#homeFolders .hname')].some(e=>e.textContent==='zz new ${n}')})`);
  const connected = () => ev(`(()=>{const h=window.__held;return {el:h.el.isConnected,status:!h.status||h.status.isConnected,path:!h.path||h.path.isConnected}})()`);
  // True once the headline of the last change is drawn; an earlier change's headline does not count.
  const titleDrawn = () => `document.querySelector('#statusTitle').textContent==='Newest ${n}'`;

  // A poll while the button is down must leave all of Home as it is.
  const refresh = async (label, at = null) => {
    const before = await ev(`document.querySelector('#statusTitle').textContent`);
    await change(at);
    const polled = await poll(), s = await shown(), c = await connected();
    ok(`${label}: a poll during the press replaces nothing`, polled && c.el && c.status && c.path && s.title === before && !s.list, { polled, ...c, ...s, before });
  };

  // Home shows the last change, with no further poll asked for.
  const caughtUp = async (label, what = 'all') => {
    const title = what === 'list' ? 'true' : titleDrawn();
    const list = what === 'title' ? 'true' : `[...document.querySelectorAll('#homeFolders .hname')].some(e=>e.textContent==='zz new ${n}')`;
    const good = await until(`${title}&&${list}`, 3000);
    ok(`${label}: Home draws the newest status by itself`, good, { ...await shown(), want: n, level });
  };

  // Later polls draw again.
  const drawsAgain = async (label, at = null) => {
    await change(at);
    await poll();
    await caughtUp(`${label}, then a new poll`);
  };

  const rowPart = (p, sel) => `(${row(p)}).querySelector('${sel}')`;
  return { mouse, point, down, change, shown, connected, titleDrawn, refresh, caughtUp, drawsAgain, rowPart };
};

const stubs = `window.ovr['folders.resume']=window.ovr['folders.start']=window.ovr['sync.start']=()=>({})`;

// One press over a poll on one control. opens: the menu the click opens, goes: the level it goes to, calls: the action
// it starts.
async function holdOn(t, h, label, el, { at = null, empty, opens, goes, calls }) {
  const { ev, ok, idle, where, esc, until } = t;
  const p = await h.down(label, el, empty);
  if (!p) return;
  await h.refresh(label, at);
  const before = await ev('fake.calls.length');
  await h.mouse('mouseReleased', p.x, p.y);
  await idle();
  if (opens) {
    const opened = await ev(`!!${q(opens)}`);
    ok(`${label}: the click opens it`, opened, opened);
    // The status block is drawn at once; the list and the path wait for the menu to close.
    const drawn = await until(h.titleDrawn(), 3000);
    await ev('new Promise(r=>setTimeout(r,0))');
    const s = await h.shown(), c = await h.connected(), still = await ev(`!!${q(opens)}`);
    ok(`${label}: with it open, the status is drawn and the list stays`, opened && drawn && still && !s.list && c.el && c.path, { drawn, still, ...s, ...c });
    await esc();
    await h.caughtUp(`${label}, once closed`);
  } else if (goes) {
    const now = await where();
    ok(`${label}: the click opens ${goes}`, now === goes, now);
    // The list is of the new level by now, so the headline shows whether the held status was drawn.
    await h.caughtUp(label, 'title');
  } else {
    const started = await ev(`fake.calls.slice(${before}).map(c=>c[0])`);
    ok(`${label}: the click calls ${calls}`, started.includes(calls), started);
    // Sync now's own headline replaces the status's, so only the list can show the held draw.
    await h.caughtUp(label, calls === 'sync.start' ? 'list' : 'all');
  }
}

async function rowControls(t) {
  const { ev, size, home, row } = t, h = helpers(t);
  await size(1100, 1400);
  await ev(stubs);
  for (const [label, el, how] of [
    ['a row name', h.rowPart(W, '.hname'), { goes: 'Home/Work' }],
    ['an empty part of a row', `(${row(W)}).querySelector('.hline')`, { empty: true, goes: 'Home/Work' }],
    ['the "..." button', h.rowPart(W, '.more'), { opens: '.menu' }],
    ['the problems pill', h.rowPart(W, '.prob'), { opens: '.pop' }],
    ['the Resume icon', h.rowPart('E:\\Music', '.row-go'), { calls: 'folders.resume' }],
    ['the Start sync icon', h.rowPart('E:\\Stopped', '.row-go'), { calls: 'folders.start' }]
  ]) {
    await home();
    await holdOn(t, h, label, el, how);
  }
}

async function pathAndStatus(t) {
  const { ev, size, home, show, open } = t, h = helpers(t);
  await size(1100, 1400);
  await ev(stubs);
  const inClients = async () => { await show(C); await open(C); };
  await inClients();
  await holdOn(t, h, 'a path bar name', `[...document.querySelectorAll('button.crumb')][1]`, { at: C, goes: 'Home/Work' });
  await inClients();
  await holdOn(t, h, 'a path bar arrow', q('.jump'), { at: C, opens: '.jump-menu' });
  // Last: a started sync takes the button away.
  await home();
  await holdOn(t, h, 'Sync now', SYNC_NOW, { calls: 'sync.start' });
}

async function endings(t) {
  const { ev, ok, size, idle, esc, send, home } = t, h = helpers(t);
  await size(1100, 1400);
  await home();
  const more = h.rowPart(W, '.more');
  // The release an ending leaves to be sent, outside the page so that it clicks nothing.
  const away = () => h.mouse('mouseReleased', -50, -50);
  const other = q('#s-home h4.section:not(#queueTitle)'), off = q('#openPikpak');
  for (const [label, end, cleanUp] of [
    ['released outside the window', away],
    ['released on another element', async () => { const p = await h.point(other); ok('there is another element to release on', !!p, p); if (p) await h.mouse('mouseReleased', p.x, p.y); else await away(); }],
    ['released over a disabled button', async () => {
      await ev(`${off}.disabled=true`);
      const p = await h.point(off);
      ok('there is a disabled button to release on', !!p, p);
      if (p) await h.mouse('mouseReleased', p.x, p.y); else await away();
    }],
    ['pointercancel', () => ev(`document.body.dispatchEvent(new PointerEvent('pointercancel',{bubbles:true}))`), away],
    ['window blur', () => ev(`window.dispatchEvent(new Event('blur'))`), away],
    ['a lost release, then a move with no button down', () => h.mouse('mouseMoved', 5, 5, 'none'), away]
  ]) {
    await esc();
    if (!await h.down(label, more)) continue;
    await h.refresh(label);
    await end();
    await h.caughtUp(label);
    // Before any cleanup release, which would itself end a hold that was left.
    await h.drawsAgain(label);
    if (cleanUp) await cleanUp();
    await ev(`${off}.disabled=false`);
    await idle();
  }

  // Leaving Home with the button still down: nothing of the press is left when Home is shown again.
  await esc();
  const label = 'leaving Home during a press';
  if (await h.down(label, more)) {
    await h.refresh(label);
    await ev(`document.querySelector('#appbar [data-go="settings"]').click()`);
    await idle();
    await ev(`document.querySelector('#appbar [data-go="home"]').click()`);
    await idle();
    await h.caughtUp(label);
    await h.drawsAgain(label);
    await away();
    await idle();
  }

  // Right and middle presses hold nothing.
  for (const button of ['right', 'middle']) {
    await esc();
    const p = await h.point(more);
    ok(`there is a "..." button for a ${button} press`, !!p, p);
    if (!p) continue;
    await ev(`window.__down=null;document.addEventListener('mousedown',e=>{window.__down=e.button},{capture:true,once:true})`);
    await h.mouse('mousePressed', p.x, p.y, button);
    const got = await ev('window.__down');
    ok(`the ${button} press reaches the page`, got === (button === 'right' ? 2 : 1), got);
    await h.change(null);
    await t.poll();
    await h.caughtUp(`with the ${button} button down`);
    await h.mouse('mouseReleased', p.x, p.y, button);
    await idle();
  }

  // The right button released while the left is down does not end the hold.
  await esc();
  const both = 'right pressed and released during a left press';
  const p = await h.down(both, more);
  if (!p) return;
  await send('Input.dispatchMouseEvent', { type: 'mousePressed', x: p.x, y: p.y, button: 'right', buttons: 3, clickCount: 1 });
  await h.mouse('mouseReleased', p.x, p.y, 'right', 1);
  await h.refresh(both);
  await h.mouse('mouseReleased', p.x, p.y);
  await idle();
  await esc();
  await h.caughtUp(both);
}

// A level's answer arrives during a press on the path bar: nothing is replaced until the release.
async function levelAnswer(t) {
  const { ev, ok, idle, press, where, home, row } = t, h = helpers(t);
  await home();
  await ev(`hold('folders.tree')`);
  await press(`(${row('D:\\Photos')}).querySelector('.hname')`);
  const note = () => ev(`[...document.querySelectorAll('#homeFolders .tnote')].map(e=>e.textContent).join()`);
  const loading = await note();
  ok('a level not listed before says Loading', loading.startsWith('Loading'), loading);
  const label = 'a path bar name, as a level answers';
  const p = await h.down(label, q('button.crumb'));
  if (!p) return;
  await ev(`release('folders.tree')`);
  await idle();
  const now = await note(), c = await h.connected();
  ok(`${label}: the answer replaces nothing during the press`, now.startsWith('Loading') && c.el && c.path && c.status, { now, ...c });
  await h.mouse('mouseReleased', p.x, p.y);
  await idle();
  const at = await where();
  ok(`${label}: the click goes to Home`, at === 'Home', at);
  await h.drawsAgain(label);
}

// The held draw and presses that overlap: a second press, a second button, and a status drawn outside a poll.
async function overlaps(t) {
  const { ev, ok, send, size, idle, esc, home, until } = t, h = helpers(t);
  await size(1100, 1400);
  await ev(stubs);
  await home();
  const more = h.rowPart(W, '.more');

  // A second press before the held draw has run: that press holds it too, and its release draws. The first release and
  // the second press are events made in the page, in one task, as no two protocol calls are sure to beat the draw.
  const again = 'a second press before the held draw runs';
  let p = await h.down(again, more);
  if (p) {
    await h.refresh(again);
    await ev(`(()=>{const e=window.__held.el,send=(type,buttons)=>e.dispatchEvent(new MouseEvent(type,{bubbles:true,button:0,buttons}));
      send('mouseup',0);send('mousedown',1);return new Promise(r=>setTimeout(r,0))})()`);
    const s = await h.shown(), c = await h.connected();
    ok(`${again}: nothing is replaced during the second press`, c.el && c.status && c.path && !s.list, { ...c, ...s });
    await h.mouse('mouseReleased', p.x, p.y);
    await idle();
    await esc();
    await h.caughtUp(again);
  }

  // Released on another element, so there is no click and no menu to hold the list.
  const chord = 'the left button released while the right one is down';
  const other = await h.point(q('#s-home h4.section:not(#queueTitle)'));
  ok(`${chord}: there is another element to release on`, !!other, other);
  await esc();
  p = other && await h.down(chord, more);
  if (p) {
    await send('Input.dispatchMouseEvent', { type: 'mousePressed', x: p.x, y: p.y, button: 'right', buttons: 3, clickCount: 1 });
    await h.refresh(chord);
    await h.mouse('mouseReleased', other.x, other.y, 'left', 2);
    await h.caughtUp(chord);
    await h.mouse('mouseReleased', other.x, other.y, 'right');
    await idle();
  }

  // A sync asked for during a press draws the status directly, not through a poll. Sync now is clicked from the page, as
  // the mouse is busy. Last: a started sync takes the button away.
  const sync = 'a sync asked for during a press';
  await esc();
  p = await h.down(sync, more);
  if (!p) return;
  const title = () => ev(`document.querySelector('#statusTitle').textContent`);
  const before = await title(), calls = await ev('fake.calls.length');
  await ev(`(${SYNC_NOW}).click()`);
  await idle();
  const started = await ev(`fake.calls.slice(${calls}).some(c=>c[0]==='sync.start')`), now = await title(), c = await h.connected();
  ok(`${sync}: the sync starts and the status is not replaced`, started && now === before && c.el && c.status, { started, before, now, ...c });
  await h.mouse('mouseReleased', p.x, p.y);
  await idle();
  const drawn = await until(`document.querySelector('#statusTitle').textContent==='Starting sync\u2026'`, 3000);
  ok(`${sync}: the status is drawn after the release`, drawn, await title());
}

export default [
  { name: 'press over a refresh: rows', run: rowControls },
  { name: 'press over a refresh: path bar and status', run: pathAndStatus },
  { name: 'press over a refresh: how it ends', run: endings },
  { name: 'press over a refresh: a level answer', run: levelAnswer },
  { name: 'press over a refresh: overlapping presses and draws', run: overlaps }
];
