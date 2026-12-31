// Home by keyboard alone, and no sideways scrolling with anything open.

const P = 'D:\\Photos', W = 'D:\\Work';

async function keyboard({ ev, sleep, size, shot, key, ok, idle, row, where, show, click, home, esc }) {
  const act = () => ev(`(()=>{const a=document.activeElement;return {tag:a.tagName,id:a.id,cls:a.className,text:a.textContent.slice(0,40),label:a.getAttribute('aria-label')||'',row:a.closest?.('[data-folder-key]')?.querySelector('.hname')?.textContent||''}})()`);
  const enter = async () => { await key('Enter', 'Enter', 13, '\r'); await idle(); };
  // Tab forward until the focused element matches (a JS test of a = activeElement). Keyboard only.
  const tabTo = async (what, test) => {
    for (let i = 0; i < 150; i++) {
      await key('Tab', 'Tab', 9);
      if (await ev(`(()=>{const a=document.activeElement;return !!(${test})})()`)) return true;
    }
    ok('Tab reaches ' + what, false, await act()); return false;
  };
  const inRow = n => `a.closest('[data-folder-key]')?.querySelector('.hname')?.textContent===${JSON.stringify(n)}`;
  const name = n => `a.classList.contains('hname')&&a.textContent===${JSON.stringify(n)}`;

  await tabTo('Work', name('Work')); await enter();
  ok('Enter on a name opens the folder', await where() === 'Home/Work', await where());
  await tabTo('Clients', name('Clients')); await enter();
  await tabTo('the Home arrow', `a.classList.contains('jump')&&a.getAttribute('aria-label')==='Folders in Home'`); await enter();
  let a = await act();
  ok('Enter on an arrow of the path opens its dropdown with focus in it', await ev(`!!document.querySelector('.jump-menu')`) && a.text === 'Work', a);
  await esc(); a = await act();
  ok('Esc closes the dropdown, focus back on the arrow', !(await ev(`!!document.querySelector('.menu')`)) && a.label === 'Folders in Home', a);
  await enter(); await tabTo('Photos in the dropdown', `a.closest('.jump-menu')&&a.textContent==='Photos'`); await enter();
  ok('Enter on a folder of the dropdown opens it', await where() === 'Home/Photos', await where());
  await tabTo('the filter', `a.id==='folderFilter'`);
  for (const c of 'fam') await key(c, 'Key' + c.toUpperCase(), c.toUpperCase().charCodeAt(0), c);
  await tabTo('Family', name('Family')); await enter();
  ok('typing in the filter, then Enter on the match, opens it', await where() === 'Home/Photos/Family', await where());
  await tabTo('the Home crumb', `a.matches('button.crumb')&&a.textContent==='Home'`); await enter();
  ok('Enter on a name in the path goes back', await where() === 'Home', await where());
  await tabTo('the Work problems pill', `a.classList.contains('prob')&&${inRow('Work')}`); await enter();
  a = await act(); ok('Enter on the problems pill opens the popup with focus on Show', a.text === 'Show', a);
  await esc(); a = await act(); ok('Esc closes the popup, focus back on the pill', String(a.cls).includes('prob') && !(await ev(`!!document.querySelector('.pop')`)), a);
  await enter(); await tabTo('the second Show', `a.getAttribute('aria-label')==='Show Reports'`); await enter();
  a = await act(); ok('Enter on Show lands on the row', await where() === 'Home/Work/Clients/Globex' && a.row === 'Reports', a);
  await tabTo('its menu button', `a.classList.contains('more')&&${inRow('Reports')}`); await enter();
  a = await act(); ok('Enter on "..." opens the menu with focus in it', await ev(`!!document.activeElement.closest('.menu')`), a);
  await tabTo('Remove encryption in the menu', `a.closest('.menu')&&a.textContent==='Remove encryption'`);
  await esc(); a = await act(); ok('Esc closes the menu, focus back on its button', String(a.cls).includes('more'), a);
  await tabTo('the Home crumb', `a.matches('button.crumb')&&a.textContent==='Home'`); await enter();
  await tabTo('Music Resume', `a.classList.contains('row-go')&&${inRow('Music')}`);
  await tabTo('Add folder', `a.id==='addFolder'`); await enter();
  ok('Enter on Add folder opens its box', await ev(`document.querySelector('#confirmBox').open`));
  await esc(); await sleep(50);
  ok('Esc closes the box', !(await ev(`document.querySelector('#confirmBox').open`)));
  // The error line's Try again.
  await ev(`fake.fail.add('D:\\\\Photos')`);
  await key('Tab', 'Tab', 9, undefined, 8);
  await ev(`document.querySelector('#homePath [aria-current]').focus()`);
  await tabTo('Photos', name('Photos')); await enter();
  await ev(`fake.fail.clear()`);
  await tabTo('Try again', `a.dataset.focusKey==='retry-level'`); await enter();
  ok('Enter on Try again lists the level', await ev(`!document.querySelector('[data-focus-key=retry-level]')&&!![...document.querySelectorAll('.hname')].find(e=>e.textContent==='Family')`));

  // No sideways scrolling, with each thing that opens.
  const wide = () => ev(`(()=>{const w=document.documentElement.scrollWidth;if(w<=innerWidth)return 0;const a=document.activeElement,s=getComputedStyle(a,'::after'),b=a.getBoundingClientRect();return {w,focus:a.className,left:b.left,right:b.right,tipWidth:s.width,tipLeft:s.left,tipRight:s.right,ws:s.whiteSpace,content:s.content.slice(0,80)}})()`);
  for (const width of [860, 430]) {
    await size(width, 700);
    const check = async what => { const w = await wide(); ok(`no sideways scroll at ${width}: ${what}`, !w, w); await shot(`${width}-${what.replace(/\W+/g, '-')}.png`); };
    await home(); await check('Home');
    await click(`(${row(W)}).querySelector('.prob')`); await check('problems popup'); await esc();
    await click(`(${row(W)}).querySelector('.more')`); await check('row menu'); await esc();
    await show(P + '\\Private'); await click(`(${row(P + '\\Private')}).querySelector('.hname')`); await check('a subfolder level');
    await click(`[...document.querySelectorAll('.jump')].at(-1)`); await check('dropdown'); await esc();
    await show(P + '\\Private'); await check('Photos level, which has a long folder name');
    await show(P + '\\A folder with a really long name that goes on and on, to see where the line is cut off at the end');
    await click(`(${row(P + '\\A folder with a really long name that goes on and on, to see where the line is cut off at the end')}).querySelector('.hname')`); await check('long name in the path');
  }

  // the state tip at 430 px, on a level without the long name so nothing else widens the page
  await size(430, 700);
  await ev(`delete fake.pc['D:\\\\Photos'].kids['A folder with a really long name that goes on and on, to see where the line is cut off at the end']`);
  await show(P + '\\Private');
  await ev(`(${row(P + '\\Private')}).querySelector('.hstate').focus()`);
  await key('Tab', 'Tab', 9); await key('Tab', 'Tab', 9, undefined, 8); await sleep(700);
  const t = await ev(`(()=>{const e=document.activeElement,c=getComputedStyle(e,'::after'),b=e.getBoundingClientRect();const left=b.left+parseFloat(c.left);return {on:e.className,left:Math.round(left),right:Math.round(left+parseFloat(c.width)+2*parseFloat(c.paddingLeft)+2),window:innerWidth,scroll:document.documentElement.scrollWidth}})()`);
  await shot('430-state-tip.png');
  ok('no sideways scroll at 430 with the state tip open', t.scroll <= t.window, t);
  ok('the state tip is wholly inside the window at 430', t.on === 'hstate tip' && t.left >= 0 && t.right <= t.window, t);
}

export default [{ name: 'keyboard and widths', run: keyboard }];
