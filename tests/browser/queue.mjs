// The list of folder changes on Home: what runs, waits and failed, and how the rest of the page follows it.

const LIST_BUSY = 'Waiting for your folder changes to finish.';
const NOT_DELETED = "Stopped. The PikPak copy couldn't be deleted.";
// The calls of the changes that go through the list.
const LISTED = "['folders.add','folders.pause','folders.resume','folders.stop','folders.stopInside','folders.start','folders.forget','folders.deleteRemote','sync.folder']";
// A second stopped folder at the top level, so that one can be started and another removed.
const OLD = "(()=>{const f=fake,b=f.status.Folders.find(r=>r.Local==='E:\\\\Stopped');f.pc['G:\\\\Old']={kids:{}};" +
  "f.status.Folders.push({...b,Name:'Old',Local:'G:\\\\Old',Id:'id-old',RunToken:'G:\\\\Old',StoppedInside:0})})()";
// The window is hidden in the tray.
const HIDE = "Object.defineProperty(document,'hidden',{value:true,configurable:true});" +
  "Object.defineProperty(document,'visibilityState',{value:'hidden',configurable:true});document.dispatchEvent(new Event('visibilitychange'))";

const q = s => `document.querySelector(${JSON.stringify(s)})`;
const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);
const count = (t, action) => t.ev(`fake.calls.filter(c=>c[0]===${JSON.stringify(action)}).length`);
const called = (t, action, n = 1) => t.until(`fake.calls.filter(c=>c[0]===${JSON.stringify(action)}).length>=${n}`, 5000);
const listed = t => t.ev(`fake.calls.filter(c=>${LISTED}.includes(c[0])).map(c=>c[0])`);
const args = (t, action) => t.ev(`fake.calls.filter(c=>c[0]===${JSON.stringify(action)}).map(c=>c[1])`);
// [[state, mark, name, text, detail]] of the list.
const list = t => t.ev(`[...document.querySelectorAll('#queueList .qrow')].map(r=>[r.dataset.state,r.querySelector('.qmark').textContent,r.querySelector('.qname').textContent,r.querySelector('.qtext').textContent,r.querySelector('.qdetail')?.textContent??''])`);
const states = async t => (await list(t)).map(r => r[0]);
const line = name => `[...document.querySelectorAll('#queueList .qrow')].find(r=>r.querySelector('.qname').textContent===${JSON.stringify(name)})`;
const text = (t, s) => t.ev(`${q(s)}?.textContent??null`);
const gone = t => t.until(`${q('#queue')}.hidden`, 5000);
const note = (t, p) => t.ev(`(${t.row(p)}).querySelector('.hnote-wait')?.textContent??''`);

// Presses the button that says label in the box that is open (or about to), and waits until that box has closed.
async function answer(t, label) {
  const button = `[...document.querySelectorAll('#confirmBox .row-actions button')].find(b=>b.textContent===${JSON.stringify(label)})`;
  if (!await t.until(`${q('#confirmBox')}.open&&!!(${button})`, 5000)) {
    t.ok(`a box with "${label}" opens`, false, await t.ev(`${q('#confirmBox')}.open&&${q('#confirmTitle')}.textContent`));
    return;
  }
  const closed = await t.ev('window.closedBoxes');
  await t.press(button);
  await t.frame();
  await t.until(`window.closedBoxes>${closed}`, 5000);
}

// The menu of the folder at p, which is drawn: picks an item.
async function menu(t, p, item) {
  await t.press(`(${t.row(p)}).querySelector('.more')`);
  const button = `[...document.querySelectorAll('.menu button')].find(b=>b.textContent===${JSON.stringify(item)}&&!b.disabled)`;
  if (!await t.ev(`!!(${button})`)) {
    t.ok(`the menu of ${p} has "${item}"`, false, await t.ev(`[...document.querySelectorAll('.menu button')].map(b=>b.textContent+(b.disabled?' (off)':''))`));
    await t.esc();
    return;
  }
  await t.press(button);
}

// The items of that menu.
async function items(t, p) {
  await t.press(`(${t.row(p)}).querySelector('.more')`);
  const got = await t.ev(`[...document.querySelectorAll('.menu button')].map(b=>b.textContent)`);
  await t.esc();
  return got;
}

async function stop(t, p) {
  await menu(t, p, 'Stop sync');
  await answer(t, 'Stop sync');
}

// Stop sync with the PikPak copy.
async function stopAndDelete(t, p) {
  await menu(t, p, 'Stop sync');
  await t.until(`${q('#confirmBox')}.open`, 5000);
  await t.press(`${q('#confirmBox input[type=checkbox]')}`);
  await answer(t, 'Stop sync and delete from PikPak');
}

// Picks path in Add folder, as a standard folder, up to the box that asks about it.
async function pickToAdd(t, path) {
  await t.ev(`fake.pc[${JSON.stringify(path)}]={kids:{}};fake.pick=${JSON.stringify(path)}`);
  await t.press(q('#addFolder'));
  await answer(t, 'Standard sync');
}

async function add(t, path) {
  await pickToAdd(t, path);
  await answer(t, 'Add folder');
}

const fiveStops = {
  name: 'five stops, five boxes, one after another',
  async run(t) {
    const five = ['D:\\Photos', 'D:\\Work', 'E:\\Music', 'E:\\Empty', 'F:\\Away'];
    await t.ev(`hold('folders.stop')`);
    for (const p of five) await stop(t, p);
    await t.idle();
    const first = await list(t);
    t.ok('one runs while four wait', same(first.map(r => [r[0], r[1], r[2], r[3]]), [
      ['running', '●', 'Photos', 'Stopping…'], ['waiting', '○', 'Work', 'Stop sync'], ['waiting', '○', 'Music', 'Stop sync'],
      ['waiting', '○', 'Empty', 'Stop sync'], ['waiting', '○', 'Away', 'Stop sync']]), first);
    const marked = await t.ev(`[...document.querySelectorAll('#queueList .qrow')].every(r=>r.dataset.folderKey.startsWith('q|')&&r.querySelector('.qmark').getAttribute('aria-hidden')==='true')`);
    t.ok('each line has its key, and its mark is not read out', marked);
    t.ok('a running line has no x', await t.ev(`!(${line('Photos')})?.querySelector('[data-focus-key="remove"]')`));
    t.ok('the heading counts them', await text(t, '#queueTitle') === 'Folder changes: 1 running, 4 waiting', await text(t, '#queueTitle'));
    for (let n = 1; n <= 5; n++) {
      await called(t, 'folders.stop', n);
      await t.sleep(150);
      t.ok(`call ${n} is the only one out`, await count(t, 'folders.stop') === n, await count(t, 'folders.stop'));
      await t.ev(`release('folders.stop');hold('folders.stop')`);
    }
    await t.ev(`release('folders.stop')`);
    await t.idle();
    const sent = await args(t, 'folders.stop');
    t.ok('five calls, in the order of the clicks', same(sent, [{ name: 'Photos', private: false }, { name: 'Work', private: true },
      { name: 'Music', private: false }, { name: 'Empty', private: false }, { name: 'Away', private: false }]), sent);
    t.ok('the list is gone', await gone(t));
    t.ok('one line says how many', await text(t, '#queueMsg') === '5 folder changes made.', await text(t, '#queueMsg'));
  }
};

const duringSync = {
  name: 'clicks during a sync wait, also hidden',
  async run(t) {
    await t.ev(OLD);
    await t.ev(`fake.status.SyncRunning=true`);
    await t.poll();
    await add(t, 'H:\\New');
    await menu(t, 'D:\\Work', 'Pause syncing');
    await menu(t, 'E:\\Music', 'Resume');
    await stop(t, 'E:\\Empty');
    await menu(t, 'E:\\Stopped', 'Start sync');
    await menu(t, 'G:\\Old', 'Remove from list');
    await answer(t, 'Remove from list');
    await t.idle();
    const rows = await list(t);
    t.ok('six lines wait', same(rows, [['waiting', '○', 'H:\\New', 'Add folder', ''], ['waiting', '○', 'Work', 'Pause syncing', ''],
      ['waiting', '○', 'Music', 'Resume', ''], ['waiting', '○', 'Empty', 'Stop sync', ''], ['waiting', '○', 'Stopped', 'Start sync', ''],
      ['waiting', '○', 'Old', 'Remove from list', '']]), rows);
    t.ok('nothing is sent', !(await listed(t)).length, await listed(t));
    t.ok('the note says when they start', await t.ev(`!${q('#queueNote')}.hidden`) && await text(t, '#queueNote') === 'They start when the sync has finished.');
    t.ok('the last click is announced', await text(t, '#queueLive') === 'Old: Remove from list, waiting', await text(t, '#queueLive'));

    await t.ev(HIDE);
    await t.ev(`fake.status.SyncRunning=false`);
    await t.poll();
    await t.until(`fake.calls.filter(c=>${LISTED}.includes(c[0])).length>=6`, 10000);
    await t.idle();
    const sent = await listed(t);
    t.ok('with the window hidden, all six run in order', same(sent, ['folders.add', 'folders.pause', 'folders.resume', 'folders.stop', 'folders.start', 'folders.forget']), sent);
    t.ok('the list is gone', await gone(t));
    t.ok('one line says how many', await text(t, '#queueMsg') === '6 folder changes made.', await text(t, '#queueMsg'));
  }
};

const twoAdds = {
  name: 'two adds, each with its own sync',
  async run(t) {
    await t.ev(`window.ovr['folders.add']=a=>({syncTargets:['synced:'+a.path]});window.ovr['sync.startTargets']=()=>({started:true})`);
    await add(t, 'H:\\One');
    t.ok('the first is added and its sync asked for', await called(t, 'sync.startTargets'), await listed(t));
    await t.idle();
    await add(t, 'H:\\Two');
    await t.idle();
    t.ok('the second waits right after the launch', await count(t, 'folders.add') === 1 && same(await states(t), ['waiting']), await list(t));
    await t.poll();
    t.ok('and while the run has not shown in the status', await count(t, 'folders.add') === 1, await count(t, 'folders.add'));
    await t.ev(`Object.assign(fake.status,{RunId:'run-1',RunKind:'active',RunStamp:new Date().toISOString(),SyncRunning:true})`);
    await t.poll();
    t.ok('and while the run goes', await count(t, 'folders.add') === 1, await count(t, 'folders.add'));
    await t.ev(`Object.assign(fake.status,{RunKind:'finished',SyncRunning:false})`);
    await t.poll();
    t.ok('it is added once the run has ended', await called(t, 'folders.add', 2), await count(t, 'folders.add'));
    await called(t, 'sync.startTargets', 2);
    await t.idle();
    const paths = (await args(t, 'folders.add')).map(a => a.path), keys = await args(t, 'sync.startTargets');
    t.ok('each add starts its own sync', same(paths, ['H:\\One', 'H:\\Two']) && same(keys.map(k => k.keys), [['synced:H:\\One'], ['synced:H:\\Two']]), [paths, keys]);
  }
};

const menuFollows = {
  name: 'the menu follows what is waiting',
  async run(t) {
    const p = 'E:\\Empty', on = ['Open folder', 'Sync this folder', 'Make encrypted', 'Pause syncing', 'Stop sync'];
    await t.ev(`fake.status.SyncRunning=true`);
    await t.poll();
    await stop(t, p);
    await t.idle();
    t.ok('after Stop: Start sync and Remove from list', same(await items(t, p), ['Open folder', 'Start sync', 'Remove from list']), await items(t, p));
    t.ok('the row says Stop waiting', await note(t, p) === 'Stop waiting', await note(t, p));
    const go = await t.ev(`(${t.row(p)}).querySelector('.row-go')?.getAttribute('aria-label')`);
    t.ok('the row has the Start sync button', go === 'Start sync Empty', go);
    await menu(t, p, 'Start sync');
    await t.idle();
    t.ok('Start takes it back', await gone(t) && await note(t, p) === '', await list(t));
    t.ok('the menu is as before', same(await items(t, p), on), await items(t, p));

    await stop(t, p);
    await menu(t, p, 'Remove from list');
    await answer(t, 'Remove from list');
    await t.idle();
    t.ok('after Remove: only Open folder', same(await items(t, p), ['Open folder']), await items(t, p));
    t.ok('the row says Remove waiting', await note(t, p) === 'Remove waiting', await note(t, p));
    await t.click(q('#queueCancel'));
    t.ok('Cancel waiting empties the list', await gone(t) && same(await items(t, p), on), await list(t));

    await t.show('D:\\Photos\\Family');
    await stop(t, 'D:\\Photos\\Family');
    await t.idle();
    const sub = await items(t, 'D:\\Photos\\Family');
    t.ok('a subfolder that is not set up offers Start sync', sub.includes('Start sync') && !sub.includes('Stop sync'), sub);
    t.ok('and says Stop waiting', await note(t, 'D:\\Photos\\Family') === 'Stop waiting', await note(t, 'D:\\Photos\\Family'));
    await menu(t, 'D:\\Photos\\Family', 'Start sync');
    await t.idle();
    t.ok('which removes the waiting Stop', await gone(t), await list(t));
    t.ok('nothing was ever sent', !(await listed(t)).length, await listed(t));
  }
};

// The controls whose changes stay outside the list, as [on, why] each; 'absent' when not there.
const ROW_BUTTONS = [['D:\\Work\\Clients\\Acme\\Invoices', 'Locate…'], ['D:\\Photos\\Mism', 'Use this folder anyway'], ['E:\\Empty', 'Choose…']];
const MENU_ITEMS = [['D:\\Work\\Clients\\Globex\\Reports', 'Repair'], ['D:\\Work\\Clients\\Globex\\Reports', 'Remove encryption'],
  ['D:\\Photos', 'Make encrypted'], ['D:\\Photos\\Family', 'Make encrypted']];
async function outside(t, statusButtons) {
  const got = {};
  const read = el => t.ev(`(()=>{const b=${el};return b?[!b.disabled,b.disabled?b.title:'']:'absent'})()`);
  await t.home();
  if (statusButtons) {
    got['Sync now'] = await read(q('#statusActions [data-focus-key="sync"]'));
    got['Repair on the status'] = await read(q('#statusActions [data-focus-key="repair"]'));
  }
  got['Reorganise'] = await read(q('#migrationOpen'));
  for (const [p, label] of ROW_BUTTONS) {
    await t.show(p);
    got[`${label} on ${p}`] = await read(`[...(${t.row(p)}).querySelectorAll('.row-btns button')].find(b=>b.textContent===${JSON.stringify(label)})`);
  }
  for (const [p, label] of MENU_ITEMS) {
    await t.show(p);
    await t.press(`(${t.row(p)}).querySelector('.more')`);
    got[`${label} on ${p}`] = await read(`[...document.querySelectorAll('.menu button')].find(b=>b.textContent===${JSON.stringify(label)})`);
    await t.esc();
  }
  await t.home();
  return got;
}
const all = (t, got, want, when) => {
  for (const [name, state] of Object.entries(got)) t.ok(`${name}, ${when}`, same(state, want), state);
};

const outsideOff = {
  name: 'outside controls are off while the list is busy',
  async run(t) {
    await t.ev(`fake.status.LayoutMigrationNeeded=true`);
    await t.poll();
    all(t, await outside(t, true), [true, ''], 'with an empty list');
    await t.ev(`hold('folders.pause')`);
    await menu(t, 'F:\\Away', 'Pause syncing');
    await called(t, 'folders.pause');
    await t.idle();
    all(t, await outside(t, true), [false, LIST_BUSY], 'while a change runs');

    // An encrypted add of a folder that is synced already is a change outside the list.
    await t.ev(`fake.pick='D:\\\\Photos\\\\Family'`);
    await t.press(q('#addFolder'));
    await answer(t, 'Encrypted sync');
    await t.idle();
    const said = await text(t, '#foldersMsg');
    t.ok('an encrypted add of a synced folder asks to add it again later',
      said === 'Encrypting D:\\Photos\\Family changes a folder that is already synced. Add it again when nothing is waiting and no sync is running.', said);
    t.ok('and starts no change', !await count(t, 'folders.convertReview') && !await t.ev(`${q('#confirmBox')}.open`));
    // A box that should not be there would cover the rows read next.
    await t.ev(`if(${q('#confirmBox')}.open)${q('#confirmCancel')}.click()`);

    await t.ev(`fake.status.SyncRunning=true`);
    await t.poll();
    all(t, await outside(t, false), [false, LIST_BUSY], 'while a change runs and a sync');
    await t.ev(`fake.status.SyncRunning=false;release('folders.pause')`);
    await t.poll();
    await gone(t);
    all(t, await outside(t, true), [true, ''], 'once the list is empty again');
  }
};

const failedDelete = {
  name: 'a failed delete offers Delete again',
  async run(t) {
    await t.ev(`fake.remoteError="PikPak didn't answer."`);
    await stopAndDelete(t, 'E:\\Empty');
    await t.until(`(${line('Empty')})?.dataset.state==='failed'`, 5000);
    await t.idle();
    t.ok('the failed line has Delete again', await t.ev(`(${line('Empty')})?.querySelector('[data-focus-key="again"]')?.textContent`) === 'Delete again', await list(t));
    // Starting the folder again ends the offer.
    await menu(t, 'E:\\Empty', 'Start sync');
    await called(t, 'folders.start');
    await t.idle();
    t.ok('gone after Start, with the line kept', await t.ev(`!!(${line('Empty')})&&!(${line('Empty')}).querySelector('[data-focus-key="again"]')`), await list(t));
    await t.click(`(${line('Empty')}).querySelector('[data-focus-key="remove"]')`);
    t.ok('x dismisses the line', await gone(t), await list(t));

    await stopAndDelete(t, 'D:\\Work');
    await t.until(`(${line('Work')})?.dataset.state==='failed'`, 5000);
    await t.idle();
    const rows = await list(t);
    t.ok('the line says what failed and why', same(rows, [['failed', '!', 'Work', NOT_DELETED, "PikPak didn't answer."]]), rows);
    await t.sleep(200);
    t.ok('no box comes up', !await t.ev(`${q('#confirmBox')}.open`), await text(t, '#confirmTitle'));
    t.ok('it is announced', await text(t, '#queueLive') === 'Work: ' + NOT_DELETED, await text(t, '#queueLive'));
    const x = await t.ev(`(${line('Work')}).querySelector('[data-focus-key="remove"]').getAttribute('aria-label')`);
    t.ok('the x says what it dismisses', x === 'Dismiss the message about Work', x);
    t.ok('nothing waits: no Cancel waiting', await t.ev(`${q('#queueCancel')}.hidden`) && await text(t, '#queueTitle') === 'Folder changes', await text(t, '#queueTitle'));
    t.ok('nothing is deleted by itself', !await count(t, 'folders.deleteRemote'));

    await t.ev(`fake.remoteError='';hold('folders.deleteRemote')`);
    await t.press(`(${line('Work')}).querySelector('[data-focus-key="again"]')`);
    await called(t, 'folders.deleteRemote');
    await t.idle();
    const again = await list(t);
    t.ok('the line is replaced by the running delete', same(again, [['running', '●', 'Work', 'Deleting the PikPak copy…', '']]), again);
    await t.ev(`release('folders.deleteRemote')`);
    await t.idle();
    const sent = await args(t, 'folders.deleteRemote');
    t.ok('one click sends one delete', same(sent, [{ name: 'Work', private: true }]), sent);
    t.ok('the list is gone', await gone(t), await list(t));
  }
};

const boxTurns = {
  name: 'boxes take turns',
  async run(t) {
    await t.ev(`hold('folders.identify')`);
    await pickToAdd(t, 'H:\\New');
    await called(t, 'folders.identify');
    await t.idle();
    const off = await t.ev(`[${q('#addFolder')}.disabled,${q('#addFolder')}.title]`);
    t.ok('Add folder is off while one Add is being asked about', same(off, [true, 'Finish adding the folder you chose first.']), off);
    await menu(t, 'D:\\Work', 'Stop sync');
    await t.until(`${q('#confirmBox')}.open`, 5000);
    await t.ev(`release('folders.identify')`);
    await t.idle();
    await t.sleep(200);
    t.ok('the open Stop box stays', await text(t, '#confirmTitle') === 'Stop syncing Work?', await text(t, '#confirmTitle'));
    await answer(t, 'Stop sync');
    t.ok('the Add box opens after it', await t.until(`${q('#confirmBox')}.open&&${q('#confirmTitle')}.textContent==='Add this folder?'`, 5000), await text(t, '#confirmTitle'));
    t.ok('the Stop answer is kept, and runs while the Add box is open', await called(t, 'folders.stop') && await count(t, 'folders.add') === 0, await listed(t));
    await answer(t, 'Add folder');
    await called(t, 'folders.add');
    await t.idle();
    t.ok('both ran', same(await listed(t), ['folders.stop', 'folders.add']), await listed(t));
    t.ok('Add folder is on again', !await t.ev(`${q('#addFolder')}.disabled`));
  }
};

const otherMessages = {
  name: 'queue items leave the other messages alone',
  async run(t) {
    const messages = () => t.ev(`['#homeMsg','#foldersMsg'].map(s=>{const m=document.querySelector(s);return [m.textContent,m.hidden]})`);
    await t.ev(`for(const s of ['#homeMsg','#foldersMsg']){const m=document.querySelector(s);m.textContent='Kept.';m.hidden=false}`);
    await t.ev(`window.ovr['folders.pause']=()=>{throw new Error('no')};hold('folders.resume')`);
    await menu(t, 'D:\\Work', 'Pause syncing');
    await t.until(`(${line('Work')})?.dataset.state==='failed'`, 5000);
    await menu(t, 'E:\\Music', 'Resume');
    await called(t, 'folders.resume');
    await t.idle();
    t.ok('unchanged while one runs and one has failed', same(await messages(), [['Kept.', false], ['Kept.', false]]), await messages());
    await t.ev(`release('folders.resume')`);
    await t.idle();
    t.ok('the failed line stays, the other is done', same(await states(t), ['failed']), await list(t));
    t.ok('unchanged after the run', same(await messages(), [['Kept.', false], ['Kept.', false]]), await messages());
  }
};

const focusStays = {
  name: 'focus stays',
  async run(t) {
    await t.ev(`fake.status.SyncRunning=true`);
    await t.poll();
    await menu(t, 'D:\\Work', 'Pause syncing');
    await menu(t, 'E:\\Music', 'Resume');
    await stop(t, 'E:\\Empty');
    await t.idle();
    const x = name => `(${line(name)})?.querySelector('[data-focus-key="remove"]')`;
    const focused = () => t.ev(`(()=>{const a=document.activeElement;return [a.id,a.closest('.qrow')?.querySelector('.qname').textContent??'',a.dataset.focusKey??'']})()`);
    const label = await t.ev(`${x('Music')}.getAttribute('aria-label')`);
    t.ok('the x says what it cancels', label === 'Cancel Resume for Music', label);
    await t.ev(`${x('Music')}.focus()`);
    // A click from a script leaves the focus where it is: the list is redrawn under it.
    await t.ev(`${x('Work')}.click()`);
    await t.idle();
    t.ok('focus stays on the x of another line through a redraw', same(await focused(), ['', 'Music', 'remove']) && (await list(t)).length === 2, await focused());
    await t.poll();
    t.ok('and through a poll', same(await focused(), ['', 'Music', 'remove']), await focused());
    await t.ev(`${x('Music')}.click()`);
    await t.idle();
    t.ok('to the list heading when its line goes', (await focused())[0] === 'queueTitle', await focused());
    await t.ev(`${x('Empty')}.focus();${x('Empty')}.click()`);
    await t.idle();
    t.ok('to the status heading when the list goes', await gone(t) && (await focused())[0] === 'statusTitle', await focused());
  }
};

const quit = {
  name: 'a quit empties the list',
  async run(t) {
    // The epoch each call carries.
    await t.ev(`(()=>{window.sent=[];const inner=window.__TAURI__.core.invoke;window.__TAURI__.core.invoke=(c,a)=>{if(c==='gui_action')sent.push([a.action,a.epoch??null]);return inner(c,a)}})()`);
    await t.ev(`window.ovr['folders.resume']=()=>{throw new Error('no')}`);
    await menu(t, 'E:\\Music', 'Resume');
    await t.until(`(${line('Music')})?.dataset.state==='failed'`, 5000);
    await t.ev(`delete window.ovr['folders.resume'];hold('folders.stop')`);
    await stop(t, 'D:\\Work');
    await called(t, 'folders.stop');
    await menu(t, 'F:\\Away', 'Pause syncing');
    await stop(t, 'E:\\Empty');
    await t.idle();
    t.ok('one runs, two wait, one failed', same(await states(t), ['running', 'waiting', 'waiting', 'failed']), await list(t));
    await t.ev(`fake.emit('quit-state',{quitting:true,epoch:1})`);
    await t.idle();
    const left = await list(t);
    t.ok('only the running line is left', same(left.map(r => [r[0], r[2]]), [['running', 'Work']]), left);
    await menu(t, 'F:\\Away', 'Pause syncing');
    await t.idle();
    t.ok('nothing is added while quitting', (await list(t)).length === 1, await list(t));
    await t.ev(`fake.emit('quit-state',{quitting:false,epoch:1});release('folders.stop')`);
    await t.idle();
    await t.poll();
    t.ok('nothing dropped is sent', same(await listed(t), ['folders.resume', 'folders.stop']), await listed(t));
    await menu(t, 'F:\\Away', 'Pause syncing');
    await called(t, 'folders.pause');
    await t.idle();
    const epochs = await t.ev(`sent.filter(c=>c[0]==='folders.stop'||c[0]==='folders.pause')`);
    t.ok('the next call has the new epoch', same(epochs, [['folders.stop', 0], ['folders.pause', 1]]), epochs);
  }
};

const narrow = {
  name: 'no sideways scroll at 860 and 430',
  async run(t) {
    await t.ev(`fake.remoteError='PikPak refused '+'PC-Mirror/'+'averylongfoldername'.repeat(12)`);
    await stopAndDelete(t, 'D:\\Work');
    await t.until(`(${line('Work')})?.dataset.state==='failed'`, 5000);
    await t.ev(`fake.status.SyncRunning=true`);
    await t.poll();
    await add(t, 'H:\\' + 'A very long folder name '.repeat(5) + 'and' + 'onemorepartwithoutanyspace'.repeat(5));
    await t.idle();
    t.ok('a long name and a long reason are listed', same(await states(t), ['waiting', 'failed']), await list(t));
    for (const width of [860, 430]) {
      await t.size(width, 700);
      await t.idle();
      const got = await t.ev(`({page:document.documentElement.scrollWidth,window:innerWidth,off:[...document.querySelectorAll('#queue button,#queue .qname,#queue .qdetail')].filter(e=>e.getBoundingClientRect().right>innerWidth).map(e=>e.className)})`);
      t.ok(`no sideways scroll at ${width}`, got.page <= got.window && !got.off.length, got);
      await t.shot(width + '.png');
    }
  }
};

// ===== changes outside the list =====

const rowButton = (t, p, label) => t.press(`[...(${t.row(p)}).querySelectorAll('.row-btns button')].find(b=>b.textContent===${JSON.stringify(label)})`);
const boxOpens = (t, title) => t.until(`${q('#confirmBox')}.open&&${q('#confirmTitle')}.textContent===${JSON.stringify(title)}`, 5000);
// Pause syncing or Resume on the row at p, from a script: that also works while a box is open over the page.
const toggle = (t, p) => t.ev(`(()=>{(${t.row(p)}).querySelector('.more').click();[...document.querySelectorAll('.menu button')].find(b=>b.textContent==='Pause syncing'||b.textContent==='Resume').click()})()`);
const TOGGLES = "fake.calls.filter(c=>c[0]==='folders.pause'||c[0]==='folders.resume').length";
const say = what => `window.ovr['folders.identify']=a=>(${what})`;
const LATER = 'Add it again when nothing is waiting and no sync is running.';
const MUSIC = "configured:{name:'Music',path:'E:\\\\Music',private:false,exists:true}";
const MOVED = say("{case:'moved',path:a.path,kind:'synced',configured:{name:'Music',path:'E:\\\\Music',private:false,exists:false}}");
const SAME_ID = say(`{case:'copy',path:a.path,kind:'synced',${MUSIC}}`);

// From here on the next call of action waits for window.refuse() and then answers an error.
const refuseLater = (t, action) => t.ev(`(()=>{const inner=window.__TAURI__.core.invoke;window.__TAURI__.core.invoke=async(c,a)=>{` +
  `if(c!=='gui_action'||a.action!==${JSON.stringify(action)})return inner(c,a);window.__TAURI__.core.invoke=inner;` +
  `fake.calls.push([a.action,a.args]);fake.done++;await new Promise(r=>{window.refuse=r});return {ok:false,error:{code:'refused',message:'No.'}}}})()`);

// An outside change is open (its call is out, or its box is). A click on the row at p joins the list and waits. end()
// ends the outside change; the checks poll only when asked, so the click can then be sent only by the list itself.
async function goesOn(t, what, p, end) {
  const before = await t.ev(TOGGLES);
  await toggle(t, p);
  await t.idle();
  t.ok(`${what}: the click waits`, await t.ev(TOGGLES) === before && same(await states(t), ['waiting']), await list(t));
  await end();
  const sent = await t.until(`${TOGGLES}>${before}`, 2000);
  t.ok(`${what}: it is sent without waiting for a poll`, sent, await list(t));
  // So that the next case starts with an empty list.
  if (!sent) await t.poll();
  await t.idle();
  await gone(t);
}
const cancel = t => () => answer(t, 'Cancel');

// Add folder on path, in a case that needs an outside change: it says so and starts nothing.
async function refused(t, path, mode, want) {
  if (path.startsWith('H:')) await t.ev(`fake.pc[${JSON.stringify(path)}]={kids:{}}`);
  await t.ev(`fake.pick=${JSON.stringify(path)}`);
  await t.press(q('#addFolder'));
  await answer(t, mode);
  await t.until(`${q('#foldersMsg')}.textContent===${JSON.stringify(want)}`, 3000);
  await t.idle();
  t.ok(`${path}: says to add it again`, await text(t, '#foldersMsg') === want, await text(t, '#foldersMsg'));
  const open = await t.ev(`${q('#confirmBox')}.open&&${q('#confirmTitle')}.textContent`);
  t.ok(`${path}: no box`, !open, open);
  if (open) await t.ev(`${q('#confirmCancel')}.click()`);
}

const addDuringOutside = {
  name: 'Add folder works while an outside change runs',
  async run(t) {
    await t.ev(`hold('folders.adopt')`);
    await t.show('D:\\Photos\\Mism');
    await rowButton(t, 'D:\\Photos\\Mism', 'Use this folder anyway');
    await answer(t, 'Use this folder');
    await called(t, 'folders.adopt');
    await t.idle();
    await t.home();
    const button = await t.ev(`[${q('#addFolder')}.disabled,${q('#addFolder')}.title]`);
    t.ok('Add folder is on', same(button, [false, '']), button);

    await t.ev(MOVED);
    await refused(t, 'H:\\Moved', 'Standard sync', "H:\\Moved looks like 'Music', which has moved. " + LATER);
    await t.ev(SAME_ID);
    await refused(t, 'H:\\Copy', 'Standard sync', "H:\\Copy has the same ID as 'Music'. " + LATER);
    await t.ev(`delete window.ovr['folders.identify']`);
    await refused(t, 'D:\\Photos\\Family', 'Encrypted sync', 'Encrypting D:\\Photos\\Family changes a folder that is already synced. ' + LATER);
    t.ok('none of them starts a change', !await count(t, 'folders.locate') && !await count(t, 'folders.convertReview') && !(await listed(t)).length, await listed(t));

    await t.ev(`hold('folders.identify')`);
    await pickToAdd(t, 'H:\\Plain');
    await t.idle();
    const asking = await t.ev(`[${q('#addFolder')}.disabled,${q('#addFolder')}.title]`);
    t.ok('a second Add is off while the first is being asked about', same(asking, [true, 'Finish adding the folder you chose first.']), asking);
    await t.ev(`release('folders.identify')`);
    await answer(t, 'Add folder');
    await t.idle();
    await t.ev(`fake.pc['H:\\\\Enc']={kids:{}};fake.pick='H:\\\\Enc'`);
    await t.press(q('#addFolder'));
    await answer(t, 'Encrypted sync');
    await t.until(`document.querySelectorAll('#queueList .qrow').length===2`, 5000);
    await t.idle();
    await t.poll();
    const rows = await list(t);
    t.ok('a standard and an encrypted add wait', same(rows.map(r => [r[0], r[2], r[3]]), [['waiting', 'H:\\Plain', 'Add folder'], ['waiting', 'H:\\Enc', 'Add folder']]), rows);
    t.ok('neither is sent while the change runs', !await count(t, 'folders.add'), await listed(t));
    await t.ev(`release('folders.adopt')`);
    await t.poll();
    t.ok('both are added once it has ended', await called(t, 'folders.add', 2), await list(t));
    await t.idle();
    const sent = (await args(t, 'folders.add')).map(a => [a.path, !!a.encrypted]);
    t.ok('in the order of the clicks', same(sent, [['H:\\Plain', false], ['H:\\Enc', true]]), sent);
  }
};

const outsideCancelled = {
  name: 'the list goes on at once when an outside change is cancelled',
  async run(t) {
    const mism = 'D:\\Photos\\Mism', beside = 'D:\\Photos\\Private';

    await t.show(mism);
    await rowButton(t, mism, 'Use this folder anyway');
    await boxOpens(t, 'Use this folder anyway?');
    await goesOn(t, 'Use this folder anyway, cancelled', beside, cancel(t));

    await t.ev(`fake.pick='D:\\\\Photos\\\\Moved';window.ovr['folders.locateReview']=()=>({match:'same',oldPath:'D:\\\\Photos\\\\Mism'})`);
    await t.show(mism);
    await rowButton(t, mism, 'Locate…');
    await boxOpens(t, 'Locate Mism?');
    await goesOn(t, 'Locate, cancelled at its box', beside, cancel(t));

    // The folder picker stays open until window.picked answers it.
    await t.ev(`(()=>{const inner=window.__TAURI__.core.invoke;window.__TAURI__.core.invoke=(c,a)=>{if(c!=='plugin:dialog|open')return inner(c,a);window.__TAURI__.core.invoke=inner;return new Promise(r=>{window.picked=r})}})()`);
    await t.show(mism);
    await rowButton(t, mism, 'Locate…');
    await t.until('window.picked', 3000);
    await goesOn(t, 'Locate, cancelled at the folder picker', beside, () => t.ev('picked(null)'));

    // E:\Empty and F:\Away carry the same ID.
    await t.ev(`fake.status.Folders.find(r=>r.Local==='F:\\\\Away').Id=fake.status.Folders.find(r=>r.Local==='E:\\\\Empty').Id`);
    await t.poll();
    await t.home();
    await rowButton(t, 'E:\\Empty', 'Choose…');
    await boxOpens(t, 'Two folders have the same ID');
    await goesOn(t, 'Choose, cancelled', 'D:\\Work', cancel(t));

    for (const [what, identify, path, title] of [['Add of a moved folder', MOVED, 'H:\\Moved', 'Same folder, moved?'],
      ['Add of a folder with the same ID', SAME_ID, 'H:\\Copy', 'Two folders have the same ID']]) {
      await t.ev(identify);
      await t.home();
      await pickToAdd(t, path);
      await boxOpens(t, title);
      await goesOn(t, what + ', cancelled', 'D:\\Work', cancel(t));
    }
  }
};

const outsideWorked = {
  name: 'the list goes on at once when an outside change has worked',
  async run(t) {
    const mism = 'D:\\Photos\\Mism', beside = 'D:\\Photos\\Private';

    await t.ev(`hold('folders.adopt')`);
    await t.show(mism);
    await rowButton(t, mism, 'Use this folder anyway');
    await answer(t, 'Use this folder');
    await called(t, 'folders.adopt');
    await goesOn(t, 'Use this folder anyway', beside, () => t.ev(`release('folders.adopt')`));

    await t.ev(`fake.pick='D:\\\\Photos\\\\Moved';window.ovr['folders.locateReview']=()=>({match:'same',oldPath:'D:\\\\Photos\\\\Mism'});hold('folders.locate')`);
    await t.show(mism);
    await rowButton(t, mism, 'Locate…');
    await answer(t, 'Use this folder');
    await called(t, 'folders.locate');
    await goesOn(t, 'Locate', beside, () => t.ev(`release('folders.locate')`));

    await t.ev(`fake.status.Folders.find(r=>r.Local==='F:\\\\Away').Id=fake.status.Folders.find(r=>r.Local==='E:\\\\Empty').Id;hold('folders.stop')`);
    await t.poll();
    await t.home();
    await rowButton(t, 'E:\\Empty', 'Choose…');
    await answer(t, 'Keep E:\\Empty only');
    await called(t, 'folders.stop');
    await goesOn(t, 'Choose', 'D:\\Work', () => t.ev(`release('folders.stop')`));
  }
};

const outsideFailed = {
  name: 'the list goes on at once when an outside change has failed',
  async run(t) {
    const mism = 'D:\\Photos\\Mism', beside = 'D:\\Photos\\Private';

    await refuseLater(t, 'folders.adopt');
    await t.show(mism);
    await rowButton(t, mism, 'Use this folder anyway');
    await answer(t, 'Use this folder');
    await called(t, 'folders.adopt');
    await goesOn(t, 'Use this folder anyway', beside, () => t.ev('refuse()'));

    await t.ev(`fake.pick='D:\\\\Photos\\\\Moved'`);
    await refuseLater(t, 'folders.locateReview');
    await t.show(mism);
    await rowButton(t, mism, 'Locate…');
    await called(t, 'folders.locateReview');
    await goesOn(t, 'the check before Locate', beside, () => t.ev('refuse()'));

    await t.ev(`window.ovr['folders.locateReview']=()=>({match:'same',oldPath:'D:\\\\Photos\\\\Mism'})`);
    await refuseLater(t, 'folders.locate');
    await t.show(mism);
    await rowButton(t, mism, 'Locate…');
    await answer(t, 'Use this folder');
    await called(t, 'folders.locate');
    await goesOn(t, 'Locate', beside, () => t.ev('refuse()'));

    await t.ev(`fake.status.Folders.find(r=>r.Local==='F:\\\\Away').Id=fake.status.Folders.find(r=>r.Local==='E:\\\\Empty').Id`);
    await t.poll();
    await refuseLater(t, 'folders.stop');
    await t.home();
    await rowButton(t, 'E:\\Empty', 'Choose…');
    await answer(t, 'Keep E:\\Empty only');
    await called(t, 'folders.stop');
    await goesOn(t, 'Choose', 'D:\\Work', () => t.ev('refuse()'));
  }
};

const CHECKING = 'Checking the folder\u2026';

// Picks path in Add folder as mode and holds the folder check, so the line still says that it is checking.
async function startCheck(t, path, mode) {
  await t.ev(`hold('folders.identify');fake.pc[${JSON.stringify(path)}]={kids:{}};fake.pick=${JSON.stringify(path)}`);
  await t.press(q('#addFolder'));
  await answer(t, mode);
  await t.until(`${q('#foldersMsg')}.textContent===${JSON.stringify(CHECKING)}`, 3000);
  t.ok(`${path}: the line says it is checking`, await text(t, '#foldersMsg') === CHECKING, await text(t, '#foldersMsg'));
}
// Lets the check end, up to where the add has its box or has been sent.
async function endCheck(t, mode) {
  const before = await count(t, 'folders.add');
  await t.ev(`release('folders.identify')`);
  if (mode === 'Standard sync') await boxOpens(t, 'Add this folder?');
  else await called(t, 'folders.add', before + 1);
  await t.idle();
}
const shown = t => t.ev(`${q('#foldersMsg')}.hidden?'':${q('#foldersMsg')}.textContent`);

const addKeepsMessage = {
  name: 'a failure that arrives while Add checks the folder stays on the line',
  async run(t) {
    const mism = 'D:\\Photos\\Mism';
    for (const [path, mode] of [['H:\\Plain', 'Standard sync'], ['H:\\Enc', 'Encrypted sync']]) {
      const before = await count(t, 'folders.adopt');
      await refuseLater(t, 'folders.adopt');
      await t.show(mism);
      await rowButton(t, mism, 'Use this folder anyway');
      await answer(t, 'Use this folder');
      await called(t, 'folders.adopt', before + 1);
      await t.home();
      await startCheck(t, path, mode);
      await t.ev('refuse()');
      await t.until(`${q('#foldersMsg')}.textContent==='No.'`, 3000);
      t.ok(`${mode}: the other change fails during the check and says so`, await shown(t) === 'No.', await shown(t));
      await endCheck(t, mode);
      t.ok(`${mode}: its message is still there when the check has ended`, await shown(t) === 'No.', await shown(t));
      if (mode === 'Standard sync') {
        await answer(t, 'Add folder');
        await called(t, 'folders.add');
        await t.idle();
        t.ok(`${mode}: and after the folder has been added`, await shown(t) === 'No.', await shown(t));
      }
      await gone(t);
    }
    // With no other change the check's own line goes.
    for (const [path, mode] of [['H:\\Alone', 'Standard sync'], ['H:\\AloneEnc', 'Encrypted sync']]) {
      await startCheck(t, path, mode);
      await endCheck(t, mode);
      t.ok(`${mode}, nothing else running: the line is cleared`, await shown(t) === '', await shown(t));
      if (mode === 'Standard sync') await answer(t, 'Cancel');
      await t.idle();
      await gone(t);
    }
  }
};

// ===== where the focus goes =====

const focused = t => t.ev(`document.activeElement.id||document.activeElement.tagName`);
async function focusOn(t, id, what) {
  await t.until(`document.activeElement.id===${JSON.stringify(id)}`, 2000);
  t.ok(what, await focused(t) === id, await focused(t));
}
// Add folder from the keyboard: the first box is open afterwards.
async function startAdd(t, path) {
  await t.ev(path === null ? 'fake.pick=null' : `fake.pc[${JSON.stringify(path)}]={kids:{}};fake.pick=${JSON.stringify(path)}`);
  await t.ev(`${q('#addFolder')}.focus()`);
  await t.key('Enter', 'Enter', 13, '\r');
  await boxOpens(t, 'Add folder');
}
async function escape(t) {
  const closed = await t.ev('window.closedBoxes');
  await t.esc();
  await t.frame();
  await t.until(`window.closedBoxes>${closed}`, 5000);
  await t.idle();
}

const addFocus = {
  name: 'focus returns to Add folder when it ends without a change',
  async run(t) {
    const back = what => focusOn(t, 'addFolder', what + ': the focus is on Add folder');
    await startAdd(t, 'H:\\X');
    await escape(t);
    await back('Escape at the first box');

    await startAdd(t, 'H:\\X');
    await answer(t, 'Cancel');
    await back('Cancel at the first box');

    await startAdd(t, 'H:\\X');
    await answer(t, 'Standard sync');
    await boxOpens(t, 'Add this folder?');
    await escape(t);
    await back('Escape at the second box');

    await startAdd(t, null);
    await answer(t, 'Standard sync');
    await t.idle();
    await back('the folder picker cancelled');

    await refuseLater(t, 'folders.identify');
    await startAdd(t, 'H:\\X');
    await answer(t, 'Standard sync');
    await called(t, 'folders.identify', 2);
    await t.ev('refuse()');
    await t.idle();
    await back("the folder couldn't be checked");

    // During a sync a confirmed add only waits: nothing takes the focus.
    await t.ev(`fake.status.SyncRunning=true`);
    await t.poll();
    await startAdd(t, 'H:\\X');
    await answer(t, 'Standard sync');
    await answer(t, 'Add folder');
    await t.idle();
    await back('an add that waits');
    await startAdd(t, 'H:\\X');
    await answer(t, 'Standard sync');
    await t.idle();
    t.ok('the folder is already waiting', await text(t, '#foldersMsg') === 'H:\\X is already waiting to be added.', await text(t, '#foldersMsg'));
    await back('already waiting to be added');

    const before = await count(t, 'folders.identify');
    await refuseLater(t, 'folders.identify');
    await startAdd(t, 'H:\\Y');
    await answer(t, 'Standard sync');
    await called(t, 'folders.identify', before + 1);
    await t.ev(`${q('#openPikpak')}.focus()`);
    await t.ev('refuse()');
    await t.idle();
    await t.sleep(200);
    t.ok('focus that the owner moved meanwhile stays there', await focused(t) === 'openPikpak', await focused(t));
  }
};

const cancelWaitingFocus = {
  name: 'after Cancel waiting the focus goes to a heading',
  async run(t) {
    await t.ev(`fake.status.SyncRunning=true`);
    await t.poll();
    await menu(t, 'D:\\Work', 'Pause syncing');
    await t.idle();
    await t.click(q('#queueCancel'));
    t.ok('the list goes', await gone(t), await list(t));
    await focusOn(t, 'statusTitle', 'without a list: the status heading');

    await t.ev(`fake.status.SyncRunning=false`);
    await t.poll();
    await t.ev(`hold('folders.pause')`);
    await menu(t, 'D:\\Work', 'Pause syncing');
    await called(t, 'folders.pause');
    await menu(t, 'F:\\Away', 'Pause syncing');
    await t.idle();
    await t.click(q('#queueCancel'));
    t.ok('the running line stays', same(await states(t), ['running']), await list(t));
    await focusOn(t, 'queueTitle', 'with the list still shown: its heading');
    await t.ev(`release('folders.pause')`);
    await t.idle();

    await t.ev(`fake.status.SyncRunning=true`);
    await t.poll();
    await menu(t, 'E:\\Music', 'Resume');
    await t.idle();
    await t.ev(`${q('#queueCancel')}.focus()`);
    await t.key('Enter', 'Enter', 13, '\r');
    await t.idle();
    await focusOn(t, 'statusTitle', 'by keyboard too');
  }
};

// ===== what else holds the list =====

const traySync = {
  name: 'a tray Sync now holds the list until its run has ended',
  async run(t) {
    await t.ev(`fake.emit('tray-action',{action:'sync.start',result:{ok:true,data:{started:true}}})`);
    await menu(t, 'D:\\Work', 'Pause syncing');
    await t.idle();
    const waits = async when => t.ok(`it waits ${when}`, !await count(t, 'folders.pause') && same(await states(t), ['waiting']), await list(t));
    await waits('right after the tray started the sync');
    await t.poll();
    await waits('while the run has not shown in the status');
    await t.ev(`Object.assign(fake.status,{RunId:'run-1',RunKind:'active',RunStamp:new Date().toISOString(),SyncRunning:true})`);
    await t.poll();
    await waits('while the run goes');
    await t.ev(`Object.assign(fake.status,{RunKind:'finished',SyncRunning:false})`);
    await t.poll();
    t.ok('it is sent once the run has ended', await called(t, 'folders.pause'), await list(t));
    await t.idle();
    t.ok('the list is gone', await gone(t), await list(t));
  }
};

const conversion = {
  name: 'the list waits for a started encryption change',
  async run(t) {
    await t.ev(`window.ovr['folders.convertReview']=a=>({name:'Work',path:a.path});window.ovr['folders.convert']=()=>({started:true})`);
    await menu(t, 'D:\\Work', 'Remove encryption');
    await answer(t, 'Remove encryption');
    t.ok('the change is started', await called(t, 'folders.convert'), await count(t, 'folders.convert'));
    await t.idle();
    await menu(t, 'F:\\Away', 'Pause syncing');
    await t.idle();
    const waits = async when => t.ok(`it waits ${when}`, !await count(t, 'folders.pause') && same(await states(t), ['waiting']), await list(t));
    await waits('right after the change was started');
    await t.poll();
    await waits('through a status that has not changed yet');
    await t.ev(`Object.assign(fake.status,{ConversionActive:true,ConversionStamp:'stamp-1'})`);
    await t.poll();
    await waits('while the change is active');
    await t.ev(`fake.status.ConversionActive=false`);
    await t.poll();
    t.ok('it is sent once the change has ended', await called(t, 'folders.pause'), await list(t));
    await t.idle();
    t.ok('the list is gone', await gone(t), await list(t));
  }
};

export default [fiveStops, duringSync, twoAdds, menuFollows, outsideOff, failedDelete, boxTurns, otherMessages, focusStays, quit, narrow,
  addDuringOutside, outsideCancelled, outsideWorked, outsideFailed, addKeepsMessage, addFocus, cancelWaitingFocus, traySync, conversion];
