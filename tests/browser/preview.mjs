// Serves gui/ui with a fake Tauri bridge, for looking at Home in a browser. Nothing real is read or run: no Tauri, no
// PowerShell, no config, no PikPak. The browser checks (run.mjs) serve the page with it too.
// Usage, from the repo root: node tests/browser/preview.mjs [ui folder, default gui/ui] [port, default 4173]
import { createServer } from 'node:http';
import { readFile } from 'node:fs/promises';
import { join, normalize, extname, resolve, sep } from 'node:path';
import { fileURLToPath } from 'node:url';

export const UI = fileURLToPath(new URL('../../gui/ui', import.meta.url));
const types = { '.html': 'text/html', '.js': 'text/javascript', '.css': 'text/css' };

function fake() {
  const dir = (kids = {}, over = {}) => ({ kids, ...over });
  const months = () => Object.fromEntries(['April', 'February', 'January', 'June', 'March', 'May'].map(m => [m, dir()]));
  const pc = {
    'D:\\Photos': dir({
      '2025': dir(months()),
      '2026': dir({
        January: dir(), February: dir(),
        March: dir({ 'Beach trip': dir({ Edited: dir({ Prints: dir() }), Originals: dir() }), Birthday: dir() }),
        April: dir({}, { synced: false }), May: dir({}, { synced: false })
      }),
      'A folder with a really long name that goes on and on, to see where the line is cut off at the end': dir({ Inside: dir() }),
      Family: dir({ Kids: dir(), Weddings: dir({ Ceremony: dir(), Party: dir() }) }),
      Private: dir({ Documents: dir(), Scans: dir() }),
      'Raw files': dir({ 'Camera A': dir(), 'Camera B': dir() }),
      Shortcut: dir({}, { link: true }), Locked: dir({}, { unreadable: true }),
      'Was encrypted': dir({}, { recordedKind: 'private' }), Wallpapers: dir()
    }, { more: 12, complete: false }),
    'D:\\Work': dir({ Clients: dir({ Acme: dir({ Contracts: dir() }), Globex: dir({ Reports: dir() }) }), Notes: dir(), Templates: dir() }),
    'E:\\Music': dir({ Albums: dir({ Live: dir(), Studio: dir() }), Playlists: dir() }),
    'E:\\Empty': dir()
  };
  const row = (Local, over = {}) => ({
    Name: Local.split('\\').pop(), Local, Private: false, Pill: 'Up to date', PillTone: 'ok', Issue: null, IssueKind: null, Paused: false,
    Missing: null, Id: 'id-' + Local, Stopped: false, OwnStopped: false, StoppedBy: null, StoppedInside: 0, TopLevel: true, RunToken: Local,
    RunState: null, ProgressDetail: null, LastSynced: 'today at 10:12', CoverageName: null, CoverageActive: false, OldCopyPending: false, ...over
  });
  const inner = { TopLevel: false };
  const status = {
    Situation: 'attention', Tone: 'warn', Title: '2 folders need attention', Detail: 'Fake data for a look at the page.', SyncRunning: false,
    Space: { UsedBytes: 3e9, TotalBytes: 6e9 }, ChangeDetection: { CanQueue: true },
    RunId: 'run-0', RunKind: 'finished', RunStamp: '2027-01-01T08:00:00.000Z', ConversionActive: false, ConversionStamp: '',
    Folders: [
      row('D:\\Photos', { StoppedInside: 1 }),
      row('D:\\Photos\\Raw files', { ...inner, Pill: 'Stopped', PillTone: 'wait', Stopped: true, OwnStopped: true }),
      row('D:\\Photos\\Private', { ...inner, Private: true, CoverageName: null, OldCopyPending: true }),
      row('D:\\Photos\\Private\\Scans', { ...inner, Private: true, Pill: 'Included in Private', PillTone: 'neutral', CoverageName: 'Private' }),
      row('D:\\Work', { StoppedInside: 1, Private: true, Pill: 'First sync incomplete', PillTone: 'wait', ProgressDetail: 'A transfer limit stopped this folder.', LastSynced: null }),
      row('D:\\Work\\Clients\\Acme\\Invoices', { ...inner, Private: true, Pill: 'Folder not found', PillTone: 'warn', Missing: 'folder', IssueKind: 'folder-missing', Issue: 'If you moved this folder, use Locate to show where it went.' }),
      row('D:\\Work\\Clients\\Globex\\Reports', { ...inner, Private: true, Pill: 'Needs attention', PillTone: 'bad', IssueKind: 'needs-repair', Issue: 'This folder needs a repair run.' }),
      row('D:\\Work\\Gone\\Deep\\Kept', { ...inner, Private: false, Pill: 'Stopped', PillTone: 'wait', Stopped: true, OwnStopped: true }),
      row('E:\\Music', { Paused: true, Pill: 'Paused', PillTone: 'wait' }),
      row('E:\\Empty', { Pill: 'Needs attention', PillTone: 'bad', IssueKind: 'folder-duplicate-id', Issue: 'Two folders have the same ID.' })
    ]
  };
  const find = path => {
    const top = Object.keys(pc).find(k => path === k || path.startsWith(k + '\\'));
    let d = top && pc[top];
    for (const part of top ? path.slice(top.length).split('\\').filter(Boolean) : []) d = d && d.kids[part];
    return d || null;
  };
  const level = path => {
    const d = find(path);
    const names = new Set(Object.keys(d ? d.kids : {}));
    for (const r of status.Folders) if (r.Local.startsWith(path + '\\')) names.add(r.Local.slice(path.length + 1).split('\\')[0]);
    return {
      path, missing: !d, unreadable: !!(d && d.unreadable), complete: !(d && d.complete === false), more: (d && d.more) || 0,
      children: [...names].sort((a, b) => a.localeCompare(b)).map(name => {
        const c = find(path + '\\' + name);
        return { name, path: path + '\\' + name, missing: !c, unreadable: !!(c && c.unreadable), link: !!(c && c.link),
          hasChildren: !!(c && !c.link && Object.keys(c.kids).length), synced: !!c && c.synced !== false, recordedKind: (c && c.recordedKind) || null };
      })
    };
  };
  // For tests and the console: fake.pc, fake.status, fake.calls, fake.done (calls answered), fake.delay (ms), fake.fail (paths
  // that answer an error), fake.emit(name, payload) (an event from the app), fake.remoteError (why a PikPak copy stays).
  const state = window.fake = { pc, status, calls: [], done: 0, delay: 150, fail: new Set(), remoteError: '', find };
  const heard = {};
  state.emit = (name, payload) => { for (const f of heard[name] || []) f({ event: name, payload }); };
  const actions = {
    status: () => structuredClone(status),
    about: () => ({ usedBytes: 3e9, totalBytes: 6e9 }),
    'config.get': () => ({ MirrorRoot: 'PC-Mirror' }),
    'folders.tree': a => { if (state.fail.has(a.path)) throw new Error("That folder couldn't be read."); return level(a.path); },
    'private.pikpakNames': a => ({ folders: a.names.map(name => ({ name, pikpak: 'PC-Mirror/D/x7f3k2-' + name.length })) })
  };
  // Changes only this page's fake status, as the engine would: a new row, one taken off the list, and who is stopped or
  // paused afterwards.
  const put = (Local, over) => {
    status.Folders = status.Folders.filter(r => r.Local !== Local);
    status.Folders.push(row(Local, { TopLevel: !status.Folders.some(r => Local.startsWith(r.Local + '\\')), ...over }));
    return {};
  };
  const under = (path, base) => path.toLowerCase().startsWith(base.toLowerCase() + '\\');
  const named = a => status.Folders.find(r => r.Name === a.name && r.Private === !!a.private);
  const inside = f => status.Folders.filter(r => under(r.Local, f.Local));
  // Sets on the rows, then reads off them who is stopped, by which folder around it, and what each pill says.
  const change = (rows, set) => {
    for (const r of rows) Object.assign(r, set);
    for (const r of rows) {
      const by = status.Folders.filter(x => x.OwnStopped && under(r.Local, x.Local)).sort((a, b) => a.Local.length - b.Local.length)[0];
      Object.assign(r, { Stopped: r.OwnStopped || !!by, StoppedBy: by ? by.Local : null });
      const [Pill, PillTone] = r.Stopped ? ['Stopped', 'wait'] : r.Paused ? ['Paused', 'wait'] : ['Up to date', 'ok'];
      Object.assign(r, { Pill, PillTone });
    }
    for (const r of status.Folders) {
      if (rows.some(x => x === r || under(x.Local, r.Local))) r.StoppedInside = inside(r).filter(x => x.OwnStopped).length;
    }
    return {};
  };
  const tree = f => [f, ...inside(f)];
  state.pick = 'D:\\Photos\\Family\\Kids'; // what the folder picker answers
  Object.assign(actions, {
    'folders.stopInside': a => { put(a.path, {}); return change([status.Folders.at(-1)], { OwnStopped: true }); },
    'folders.identify': a => ({ case: 'new', path: a.path, kind: a.encrypted ? 'encrypted' : 'synced' }),
    'private.review': () => ({ plainCopy: { found: false, verified: true } }),
    'folders.add': a => put(a.path, { Private: !!a.encrypted }),
    'folders.pause': a => change(tree(named(a)), { Paused: true }),
    'folders.resume': a => change(tree(named(a)), { Paused: false }),
    'folders.stop': a => {
      change(tree(named(a)), { OwnStopped: true });
      return a.deleteRemote ? { remote: state.remoteError ? { error: state.remoteError } : { deleted: true } } : {};
    },
    'folders.start': a => { const f = named(a); return change(a.all ? tree(f) : [f], { OwnStopped: false }); },
    'folders.forget': a => { status.Folders = status.Folders.filter(r => r.Name !== a.name || r.Private !== a.private); return {}; },
    'folders.deleteRemote': () => ({ deleted: true }),
    'sync.folder': () => ({ queued: true })
  });
  const listen = async (name, f) => { (heard[name] ||= []).push(f); return () => { heard[name] = heard[name].filter(x => x !== f); }; };
  window.__TAURI__ = { event: { listen }, core: { invoke: async (cmd, args) => {
    if (cmd === 'app_info') return { preview_setup: false, version: '0.0.0', pc_name: 'FAKE', app_name: 'PikPak Sync (fake data)', quit_epoch: 0 };
    if (cmd === 'plugin:dialog|open') return state.pick;
    if (cmd !== 'gui_action') return null;
    state.calls.push([args.action, args.args]);
    await new Promise(r => setTimeout(r, state.delay));
    try {
      const run = actions[args.action];
      return { ok: true, data: run ? run(args.args) : { preview: ['Fake data: ' + args.action + ' does nothing here.'] } };
    } catch (e) { return { ok: false, error: { code: 'internal', message: e.message } }; } finally { state.done++; }
  } } };
}

/** Starts serving the UI folder dir. port 0 takes any free port. Resolves to the listening server. */
export function serve(dir = UI, port = 0) {
  const root = resolve(dir);
  const server = createServer(async (req, res) => {
    const url = decodeURIComponent(new URL(req.url, 'http://x').pathname);
    if (url === '/fake.js') { res.writeHead(200, { 'content-type': 'text/javascript' }); res.end('(' + fake + ')();'); return; }
    const file = normalize(join(root, url === '/' ? 'index.html' : url));
    if (!file.startsWith(root + sep)) { res.writeHead(404); res.end(); return; }
    try {
      let body = await readFile(file);
      if (file.endsWith('index.html')) body = body.toString().replace('<script type="module"', '<script src="/fake.js"></script><script type="module"');
      res.writeHead(200, { 'content-type': (types[extname(file)] || 'application/octet-stream') + '; charset=utf-8', 'cache-control': 'no-store' });
      res.end(body);
    } catch { res.writeHead(404); res.end(); }
  });
  return new Promise((yes, no) => { server.once('error', no); server.listen(port, '127.0.0.1', () => yes(server)); });
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const server = await serve(process.argv[2] || UI, Number(process.argv[3]) || 4173);
  console.log('http://127.0.0.1:' + server.address().port);
}
