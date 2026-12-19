// shh for Windows — the window. Everything that touches a file, a server or a
// process goes through `invoke`; this side draws, and keeps the reconnect clock.
'use strict';

const { invoke } = window.__TAURI__.core;
const { listen } = window.__TAURI__.event;

const S = {
  data: null,          // what `load` returned
  page: 'dashboard',
  view: 'page',        // 'page' | 'terminal'
  sessions: [],        // open tabs, in order
  current: null,       // id of the tab on screen
  reach: {},           // server slug → answers on its ssh port
  reachAt: 0,
  background: null,    // { sessions, failed } | null while unknown
  backgroundLoading: false,
  files: { server: null, path: '~', listing: null, selected: new Set(), hidden: false, loading: false, error: null },
  icons: {},           // custom icon file name → data: URL
};

// ───────────────────────── small helpers

function h(tag, attrs, ...kids) {
  const el = document.createElement(tag);
  for (const [k, v] of Object.entries(attrs || {})) {
    if (v == null || v === false) continue;
    if (k === 'class') el.className = v;
    else if (k === 'html') el.innerHTML = v;
    else if (k.startsWith('on')) el.addEventListener(k.slice(2), v);
    else if (k === 'value') el.value = v;
    else if (v === true) el.setAttribute(k, '');
    else el.setAttribute(k, v);
  }
  for (const kid of kids.flat()) {
    if (kid == null || kid === false) continue;
    el.append(kid.nodeType ? kid : document.createTextNode(String(kid)));
  }
  return el;
}
const $ = (id) => document.getElementById(id);

function toast(text) {
  const t = h('div', { class: 'toast' }, text);
  $('toasts').append(t);
  setTimeout(() => t.remove(), 3200);
}

/** Run a command; on failure say why and return undefined. */
async function call(cmd, args) {
  try {
    return await invoke(cmd, args);
  } catch (e) {
    toast(String(e));
    return undefined;
  }
}

const ICONS = {
  dashboard: '<rect x="3" y="3" width="7" height="7" rx="1.5"/><rect x="14" y="3" width="7" height="7" rx="1.5"/><rect x="3" y="14" width="7" height="7" rx="1.5"/><rect x="14" y="14" width="7" height="7" rx="1.5"/>',
  projects: '<path d="M3 7a2 2 0 0 1 2-2h4l2 2h8a2 2 0 0 1 2 2v8a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2z"/>',
  servers: '<rect x="3" y="4" width="18" height="7" rx="2"/><rect x="3" y="13" width="18" height="7" rx="2"/><path d="M7 7.5h.01M7 16.5h.01"/>',
  sessions: '<rect x="3" y="4" width="18" height="16" rx="2"/><path d="m7 9 3 3-3 3M13 15h4"/>',
  files: '<path d="M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8z"/><path d="M14 3v5h5"/>',
  settings: '<circle cx="12" cy="12" r="3"/><path d="M19.4 15a1.7 1.7 0 0 0 .3 1.8l.1.1a2 2 0 1 1-2.8 2.8l-.1-.1a1.7 1.7 0 0 0-1.8-.3 1.7 1.7 0 0 0-1 1.5V21a2 2 0 1 1-4 0v-.1a1.7 1.7 0 0 0-1-1.5 1.7 1.7 0 0 0-1.8.3l-.1.1a2 2 0 1 1-2.8-2.8l.1-.1a1.7 1.7 0 0 0 .3-1.8 1.7 1.7 0 0 0-1.5-1H3a2 2 0 1 1 0-4h.1a1.7 1.7 0 0 0 1.5-1 1.7 1.7 0 0 0-.3-1.8l-.1-.1a2 2 0 1 1 2.8-2.8l.1.1a1.7 1.7 0 0 0 1.8.3h.1a1.7 1.7 0 0 0 1-1.5V3a2 2 0 1 1 4 0v.1a1.7 1.7 0 0 0 1 1.5 1.7 1.7 0 0 0 1.8-.3l.1-.1a2 2 0 1 1 2.8 2.8l-.1.1a1.7 1.7 0 0 0-.3 1.8v.1a1.7 1.7 0 0 0 1.5 1H21a2 2 0 1 1 0 4h-.1a1.7 1.7 0 0 0-1.5 1z"/>',
};
function svgIcon(name) {
  return h('span', { html: `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round">${ICONS[name] || ''}</svg>`, style: 'display:contents' });
}

const rgbCss = (rgb, a = 1) => `rgba(${rgb[0]},${rgb[1]},${rgb[2]},${a})`;

/** The square that stands for a server, project or agent. */
function chip(icon, { rgb, name = '', small = false } = {}) {
  const el = h('span', { class: 'chip' + (small ? ' sm' : '') });
  if (rgb) {
    el.style.background = rgbCss(rgb, 0.18);
    el.style.color = rgbCss(rgb);
  }
  if (icon && icon.kind === 'emoji') {
    el.textContent = icon.value;
  } else if (icon && icon.kind === 'mark' && S.data.marks[icon.value]) {
    el.innerHTML = S.data.marks[icon.value];
  } else if (icon && icon.kind === 'image') {
    const img = h('img', { alt: '' });
    el.append(img);
    customIcon(icon.value).then((url) => { if (url) img.src = url; else el.textContent = initial(name); });
  } else {
    // an SF Symbol name saved by the Mac app has nothing to draw with here
    el.textContent = initial(name);
  }
  return el;
}
const initial = (name) => (name.trim()[0] || '•').toUpperCase();

async function customIcon(name) {
  if (!(name in S.icons)) S.icons[name] = invoke('icon_data', { name }).catch(() => null);
  return S.icons[name];
}

function ago(seconds) {
  if (!seconds) return 'never';
  const d = Date.now() / 1000 - seconds;
  if (d < 60) return 'just now';
  if (d < 3600) return `${Math.floor(d / 60)} min ago`;
  if (d < 86400) return `${Math.floor(d / 3600)} h ago`;
  if (d < 86400 * 30) return `${Math.floor(d / 86400)} d ago`;
  return new Date(seconds * 1000).toLocaleDateString();
}
function bytes(n) {
  if (n < 1024) return `${n} B`;
  const units = ['KB', 'MB', 'GB', 'TB'];
  let i = -1;
  do { n /= 1024; i++; } while (n >= 1024 && i < units.length - 1);
  return `${n < 10 ? n.toFixed(1) : Math.round(n)} ${units[i]}`;
}

const server = (slug) => S.data.servers.find((s) => s.slug === slug);
const agentOf = (p) => S.data.agents.find((a) => a.id === (p.agent || S.data.settings.defaultAgent));
const session = (id) => S.sessions.find((s) => s.id === id);

// ───────────────────────── modals

function openModal({ title, body, actions = [], wide = false, cls = '', onClose }) {
  const close = () => { scrim.remove(); document.removeEventListener('keydown', onKey, true); if (onClose) onClose(); refocus(); };
  const onKey = (e) => {
    if (e.key === 'Escape') { e.stopPropagation(); close(); }
    if (e.key === 'Enter' && !e.shiftKey && e.target.tagName !== 'BUTTON' && e.target.tagName !== 'SELECT') {
      const primary = modal.querySelector('footer .primary');
      if (primary) { e.preventDefault(); primary.click(); }
    }
  };
  const footer = h('footer', {}, actions.map((a) =>
    a === 'spacer' ? h('span', { class: 'spacer' })
      : h('button', { class: 'btn ' + (a.kind || ''), onclick: () => a.run(close) }, a.label)));
  const modal = h('div', { class: `modal ${wide ? 'wide' : ''} ${cls}` },
    title && h('header', {}, title), h('div', { class: 'body' }, body), actions.length ? footer : null);
  const scrim = h('div', { class: 'scrim', onmousedown: (e) => { if (e.target === scrim) close(); } }, modal);
  $('modals').append(scrim);
  document.addEventListener('keydown', onKey, true);
  const first = modal.querySelector('input, select');
  if (first) first.focus();
  return close;
}

function confirmBox(title, text, verb, then) {
  openModal({
    title,
    body: h('p', {}, text),
    actions: ['spacer', { label: 'Cancel', run: (c) => c() }, { label: verb, kind: 'danger', run: (c) => { c(); then(); } }],
  });
}

function field(label, control, hint) {
  return h('div', { class: 'field' }, h('label', {}, label), control, hint && h('div', { class: 'hint' }, hint));
}
function seg(options, value, onChange) {
  const el = h('div', { class: 'seg' });
  const draw = () => {
    el.replaceChildren(...options.map(([v, label]) =>
      h('button', { class: v === value ? 'on' : '', type: 'button', onclick: () => { value = v; draw(); onChange(v); } }, label)));
  };
  draw();
  return el;
}
function toggle(on, onChange) {
  const el = h('button', { class: 'switch' + (on ? ' on' : ''), type: 'button', role: 'switch', 'aria-checked': String(on) });
  el.addEventListener('click', () => { on = !on; el.classList.toggle('on', on); el.setAttribute('aria-checked', String(on)); onChange(on); });
  return el;
}

// ───────────────────────── icon picker

const EMOJI = ('📁 📂 🗂️ 📦 🚀 ⚡ 🔥 🌐 🖥️ 💻 🗄️ 🛢️ ☁️ 🔒 🔑 🛡️ 🧪 🔧 ⚙️ 🧰 📊 📈 💬 🤖 🧠 🎯 🎨 🛒 💳 📮 📝 📚 🏠 🏢 🏭 🌱 🌍 🐳 🐧 🍎 🪟 ' +
  '🟢 🔵 🟣 🟠 🔴 ⭐ 💎 🧊 🎮 🎵 📷 🧭 🛰️ 🤫').split(' ');

function iconField(state, opts) {
  const holder = h('span', {});
  const draw = () => holder.replaceChildren(chip(state.icon, opts()));
  draw();
  return h('div', { class: 'inline', style: 'align-items:center' }, holder,
    h('button', { class: 'btn', type: 'button', onclick: () => pickIcon((icon) => { state.icon = icon; draw(); }) }, 'Choose…'),
    h('button', { class: 'btn ghost', type: 'button', onclick: () => { state.icon = null; draw(); } }, 'None'));
}

function pickIcon(done) {
  const body = h('div', {});
  const typed = h('input', { type: 'text', placeholder: 'or type any emoji and press Enter', maxlength: '8' });
  let close;
  const choose = (icon) => { close(); done(icon); };
  typed.addEventListener('keydown', (e) => {
    if (e.key === 'Enter' && typed.value.trim()) { e.preventDefault(); e.stopPropagation(); choose({ kind: 'emoji', value: typed.value.trim() }); }
  });
  const custom = h('div', { class: 'grid-pick' });
  const file = h('input', { type: 'file', accept: 'image/*', hidden: true });
  file.addEventListener('change', async () => {
    const f = file.files[0];
    if (!f) return;
    try {
      const png = await squarePng(f, 256);
      const icon = await invoke('import_icon', { stem: f.name.replace(/\.[^.]+$/, ''), png });
      choose(icon);
    } catch (e) { toast(`Could not use that image: ${e}`); }
  });
  body.append(
    h('h2', { style: 'margin-top:0' }, 'Agents and tools'),
    h('div', { class: 'grid-pick' }, Object.keys(S.data.marks).map((id) =>
      h('button', { type: 'button', title: id, html: S.data.marks[id], onclick: () => choose({ kind: 'mark', value: id }) }))),
    h('h2', {}, 'Emoji'),
    h('div', { class: 'grid-pick' }, EMOJI.map((e) => h('button', { type: 'button', onclick: () => choose({ kind: 'emoji', value: e }) }, e))),
    h('div', { style: 'margin-top:8px' }, typed),
    h('h2', {}, 'Your images'), custom, file);
  invoke('custom_icons').then((names) => {
    custom.replaceChildren(
      ...names.map((name) => {
        const img = h('img', { alt: name });
        customIcon(name).then((url) => { if (url) img.src = url; });
        return h('button', { type: 'button', title: name, onclick: () => choose({ kind: 'image', value: name }) }, img);
      }),
      h('button', { type: 'button', title: 'Add an image…', onclick: () => file.click() }, '+'));
  });
  close = openModal({ title: 'Choose an icon', body, wide: true, actions: ['spacer', { label: 'Cancel', run: (c) => c() }] });
}

/** Aspect-fit an image into a transparent square PNG; returns base64. */
function squarePng(blob, side) {
  return new Promise((resolve, reject) => {
    const url = URL.createObjectURL(blob);
    const img = new Image();
    img.onload = () => {
      const c = document.createElement('canvas');
      c.width = c.height = side;
      const k = Math.min(side / img.width, side / img.height, 1);
      const [w, hh] = [img.width * k, img.height * k];
      c.getContext('2d').drawImage(img, (side - w) / 2, (side - hh) / 2, w, hh);
      URL.revokeObjectURL(url);
      resolve(c.toDataURL('image/png').split(',')[1]);
    };
    img.onerror = () => { URL.revokeObjectURL(url); reject(new Error('not an image this app can read')); };
    img.src = url;
  });
}

// ───────────────────────── forms

function editServer(slug) {
  const old = slug ? server(slug) : null;
  const st = { icon: old ? old.icon : null, auth: old ? old.auth : 'pass' };
  const name = h('input', { type: 'text', value: old ? old.title : '', placeholder: 'SaaS server' });
  const host = h('input', { type: 'text', class: 'mono', value: old ? old.host : '', placeholder: '203.0.113.10' });
  const user = h('input', { type: 'text', class: 'mono', value: old ? old.user : '', placeholder: 'root' });
  const port = h('input', { type: 'text', class: 'mono', value: old ? old.port : '22' });
  const pass = h('input', { type: 'password', placeholder: old && old.hasPassword ? 'Saved — leave blank to keep it' : 'Leave blank to be asked each time' });
  const key = h('input', { type: 'text', class: 'mono', value: old ? old.keyPath : '', placeholder: '~/.ssh/id_ed25519' });
  const passField = field('Password', pass, 'Stored in servers.conf, readable only by your account.');
  const keyField = field('Private key', h('div', { class: 'inline' }, key,
    h('button', { class: 'btn', type: 'button', onclick: async () => { const p = await call('pick_key_file'); if (p) key.value = p; } }, 'Browse…')),
  'Leave blank to use your ssh agent and default keys.');
  const sync = () => { passField.hidden = st.auth !== 'pass'; keyField.hidden = st.auth !== 'key'; };
  sync();
  const body = h('div', {},
    field('Name', name),
    h('div', { class: 'cols' }, field('Host', host), field('User', user), field('Port', port)),
    field('Sign in with', seg([['pass', 'Password'], ['key', 'Key']], st.auth, (v) => { st.auth = v; sync(); })),
    passField, keyField,
    field('Icon', iconField(st, () => ({ rgb: old ? old.rgb : null, name: name.value }))));
  const actions = [];
  if (old) {
    actions.push({
      label: 'Delete', kind: 'danger', run: (close) => confirmBox('Delete this server?',
        'Its projects are kept and shown as orphans until you remove or re-point them.', 'Delete',
        async () => { if ((await call('delete_server', { slug })) !== undefined) { close(); await reload(); } }),
    });
  }
  actions.push('spacer', { label: 'Cancel', run: (c) => c() }, {
    label: 'Save', kind: 'primary', run: async (close) => {
      try {
        await invoke('save_server', { input: {
          original: slug || null, title: name.value, host: host.value, user: user.value, port: port.value,
          auth: st.auth, password: pass.value, keyPath: key.value, icon: st.icon,
        } });
        close();
        S.reachAt = 0;
        await reload();
      } catch (e) { toast(String(e)); }
    },
  });
  openModal({ title: old ? 'Edit server' : 'New server', body, actions });
}

function editProject(id, presetServer) {
  if (!S.data.servers.length) { toast('Add a server first'); return; }
  const old = id ? S.data.projects.find((p) => p.id === id) : null;
  const st = { icon: old ? old.icon : null };
  const name = h('input', { type: 'text', value: old ? old.name : '', placeholder: 'CRM' });
  const srv = h('select', {}, S.data.servers.map((s) => h('option', { value: s.slug }, `${s.title} — ${s.display}`)));
  if (old && !server(old.server)) srv.prepend(h('option', { value: old.server }, `${old.server} (missing)`));
  srv.value = old ? old.server : (presetServer || S.data.servers[0].slug);
  const path = h('input', { type: 'text', class: 'mono', value: old ? old.path : '~', placeholder: '~' });
  const def = S.data.agents.find((a) => a.id === S.data.settings.defaultAgent);
  const agent = h('select', {}, h('option', { value: '' }, `Default${def ? ` (${def.name})` : ''}`),
    S.data.agents.map((a) => h('option', { value: a.id }, a.name)));
  agent.value = old && old.agent ? old.agent : '';
  const body = h('div', {},
    field('Name', name),
    field('Server', srv),
    field('Directory', h('div', { class: 'inline' }, path,
      h('button', { class: 'btn', type: 'button', onclick: () => browseDirs(srv.value, path.value, (p) => { path.value = p; }) }, 'Browse…')),
    'Where the agent starts. ~ is your home directory on the server.'),
    field('Opens with', agent),
    field('Icon', iconField(st, () => ({ name: name.value }))));
  const actions = [];
  if (old) {
    actions.push({
      label: 'Delete', kind: 'danger', run: (close) => confirmBox('Delete this project?',
        'Nothing on the server is touched.', 'Delete',
        async () => { if ((await call('delete_project', { id })) !== undefined) { close(); await reload(); } }),
    });
  }
  actions.push('spacer', { label: 'Cancel', run: (c) => c() }, {
    label: 'Save', kind: 'primary', run: async (close) => {
      try {
        await invoke('save_project', { input: {
          id: id || null, name: name.value, server: srv.value, path: path.value, agent: agent.value || null, icon: st.icon,
        } });
        close();
        if (!old) S.page = 'projects';
        await reload();
      } catch (e) { toast(String(e)); }
    },
  });
  openModal({ title: old ? 'Edit project' : 'New project', body, actions });
}

/** Walk the server's directories instead of remembering a path. */
function browseDirs(slug, start, done) {
  const crumb = h('div', { class: 'crumb' }, 'Connecting…');
  const list = h('div', { class: 'listbox' });
  let here = null;
  const go = async (path) => {
    list.replaceChildren(h('div', { class: 'muted' }, h('span', { class: 'spinner' })));
    try {
      const l = await invoke('list_dirs', { server: slug, path });
      here = l.path;
      crumb.textContent = l.path;
      const up = l.path === '/' ? [] : [h('button', { type: 'button', onclick: () => go(l.path.replace(/\/[^/]*$/, '') || '/') }, '📂 ..')];
      list.replaceChildren(...up, ...l.directories.map((d) =>
        h('button', { type: 'button', onclick: () => go(l.path === '/' ? `/${d}` : `${l.path}/${d}`) }, `📁 ${d}`)));
      if (!l.directories.length && !up.length) list.append(h('div', { class: 'muted' }, 'No folders here'));
    } catch (e) {
      list.replaceChildren(h('div', { class: 'muted' }, String(e)));
    }
  };
  openModal({
    title: 'Choose a directory', body: h('div', {}, crumb, list), wide: true,
    actions: ['spacer', { label: 'Cancel', run: (c) => c() },
      { label: 'Use this folder', kind: 'primary', run: (c) => { if (here) { c(); done(here); } } }],
  });
  go(start && start.trim() ? start.trim() : '~');
}

function editAgent(id) {
  const old = id ? S.data.agents.find((a) => a.id === id) : null;
  const st = { icon: old ? old.icon : null, keep: old ? old.keepShell : true };
  const name = h('input', { type: 'text', value: old ? old.name : '' });
  const command = h('input', { type: 'text', class: 'mono', value: old ? old.command : '', placeholder: 'claude' });
  const shell = h('input', { type: 'text', class: 'mono', value: old ? old.shell : '${SHELL:-/bin/sh} -lic' });
  const body = h('div', {},
    field('Name', name),
    field('Command', command, 'Run in the project directory. Leave blank for a plain shell.'),
    field('Shell', shell, 'How the command is launched on the server. -i loads the interactive profile, where most agents put themselves on PATH.'),
    h('div', { class: 'row', style: 'padding:6px 0;border:0;min-height:0' },
      h('div', { class: 'main' }, h('div', { class: 'title' }, 'Leave a shell open afterwards'),
        h('div', { class: 'subtitle' }, 'When the command exits you land in a login shell instead of the session ending.')),
      toggle(st.keep, (v) => { st.keep = v; })),
    field('Icon', iconField(st, () => ({ name: name.value }))));
  const actions = [];
  if (old) {
    actions.push({
      label: 'Delete', kind: 'danger', run: (close) => confirmBox('Delete this agent?',
        'Projects that use it go back to the default agent.', 'Delete',
        async () => { if ((await call('delete_agent', { id })) !== undefined) { close(); await reload(); } }),
    });
  }
  actions.push('spacer', { label: 'Cancel', run: (c) => c() }, {
    label: 'Save', kind: 'primary', run: async (close) => {
      try {
        await invoke('save_agent', { agent: {
          id: old ? old.id : '', name: name.value, command: command.value, shell: shell.value,
          keepShell: st.keep, builtin: old ? old.builtin : false, icon: st.icon,
        } });
        close();
        await reload();
      } catch (e) { toast(String(e)); }
    },
  });
  openModal({ title: old ? 'Edit agent' : 'New agent', body, actions });
}

// ───────────────────────── pages

const NAV = [['dashboard', 'Dashboard'], ['projects', 'Projects'], ['servers', 'Servers'],
  ['sessions', 'Sessions'], ['files', 'Files'], ['settings', 'Settings']];

function showPage(id) {
  S.page = id;
  S.view = 'page';
  // remembered for next launch, as the other shh apps do
  if (S.data.settings.lastSection !== id && !S.data.readOnly) {
    S.data.settings.lastSection = id;
    invoke('save_settings', { patch: { lastSection: id } }).catch(() => {});
  }
  if (id === 'sessions') loadBackground();
  if (id === 'dashboard' || id === 'servers') checkReach();
  if (id === 'files') ensureFiles();
  render();
}

function render() {
  if (!S.data) return;
  renderChrome();
  $('page').hidden = S.view !== 'page';
  $('terminal-view').hidden = S.view !== 'terminal';
  if (S.view === 'page') {
    const scroll = $('page').scrollTop;
    const inner = h('div', { class: 'page-inner' }, PAGES[S.page]());
    $('page').replaceChildren(inner);
    $('page').scrollTop = scroll;
  } else {
    renderTerminalView();
  }
}

function renderChrome() {
  const counts = { projects: S.data.projects.length, servers: S.data.servers.length, sessions: S.sessions.length };
  $('nav').replaceChildren(...NAV.map(([id, label]) =>
    h('button', { class: 'nav-item' + (S.view === 'page' && S.page === id ? ' on' : ''), onclick: () => showPage(id) },
      svgIcon(id), label, counts[id] ? h('span', { class: 'count' }, counts[id]) : null)));
  $('open-label').hidden = !S.sessions.length;
  $('side-sessions').replaceChildren(...S.sessions.map((s) =>
    h('button', {
      class: 'side-session' + (S.view === 'terminal' && S.current === s.id ? ' on' : ''),
      title: s.display, onclick: () => focusSession(s.id),
    }, stateDot(s), h('span', { class: 'name' }, s.title), s.attention ? h('span', { class: 'attn' }) : null)));
  $('side-foot').textContent = `shh ${S.data.version}`;
  const banner = $('banner');
  if (!S.data.ssh) {
    banner.hidden = false;
    banner.textContent = 'The OpenSSH client was not found. Install it from Settings → System → Optional features → “OpenSSH Client”, then restart shh.';
  } else if (S.data.loadError) {
    banner.hidden = false;
    banner.textContent = `sshm.json could not be read (${S.data.loadError}). Nothing will be written to it until that is fixed.`;
  } else if (S.data.readOnly) {
    banner.hidden = false;
    banner.textContent = 'sshm.json was written by a newer shh. This version shows it but will not change it.';
  } else {
    banner.hidden = true;
  }
}

function stateDot(s) {
  const el = h('span', { class: 'dot' });
  if (s.state === 'running') el.style.background = rgbCss(s.rgb);
  else if (s.state === 'connecting' || s.state === 'reconnecting') el.classList.add('wait', 'pulse');
  else if (s.state === 'ended' && !s.clean) el.classList.add('bad');
  return el;
}

function reachDot(slug) {
  const r = S.reach[slug];
  return h('span', { class: 'dot ' + (r === true ? 'ok' : r === false ? 'bad' : ''), title: r === true ? 'Reachable' : r === false ? 'Not answering' : 'Checking…' });
}

function emptyState(big, title, text, button) {
  return h('div', { class: 'empty' }, h('div', { class: 'big' }, big), h('div', { class: 't' }, title), h('div', {}, text),
    button && h('button', { class: 'btn primary', onclick: button.run }, button.label));
}

function projectRow(p) {
  const s = server(p.server);
  const a = agentOf(p);
  const where = s ? `${s.title} · ${p.path}` : `${p.server} is missing · ${p.path}`;
  const open = (force) => openSession({ kind: 'project', id: p.id, force });
  return h('div', { class: 'row click', ondblclick: () => open(false) },
    chip(p.icon || (a && a.icon), { rgb: s && s.rgb, name: p.name }),
    h('div', { class: 'main' }, h('div', { class: 'title' }, p.name), h('div', { class: 'subtitle' }, where)),
    a ? h('span', { class: 'badge' }, a.name) : null,
    h('div', { class: 'actions' },
      h('button', { class: 'btn ghost small', title: 'Open another tab for this project', onclick: () => open(true) }, '+ Tab'),
      h('button', { class: 'btn ghost small', onclick: () => editProject(p.id) }, 'Edit'),
      h('button', { class: 'btn primary small', disabled: !s, onclick: () => open(false) }, 'Open')));
}

function serverRow(s) {
  return h('div', { class: 'row click', ondblclick: () => openSession({ kind: 'shell', server: s.slug }) },
    chip(s.icon, { rgb: s.rgb, name: s.title }),
    h('div', { class: 'main' },
      h('div', { class: 'title' }, s.title),
      h('div', { class: 'subtitle' }, s.display)),
    reachDot(s.slug),
    h('span', { class: 'badge' }, s.auth === 'key' ? 'KEY' : 'PASS'),
    h('div', { class: 'actions' },
      h('button', { class: 'btn ghost small', onclick: () => { S.files.server = s.slug; S.files.path = '~'; S.files.listing = null; showPage('files'); } }, 'Files'),
      h('button', { class: 'btn ghost small', onclick: () => editServer(s.slug) }, 'Edit'),
      h('button', { class: 'btn primary small', onclick: () => openSession({ kind: 'shell', server: s.slug }) }, 'Shell')));
}

const PAGES = {
  dashboard() {
    const recent = [...S.data.projects].sort((a, b) => (b.lastOpenedAt || 0) - (a.lastOpenedAt || 0)).slice(0, 6);
    const live = S.sessions.filter((s) => s.state !== 'ended').length;
    const up = S.data.servers.filter((s) => S.reach[s.slug] === true).length;
    const out = [
      h('div', { class: 'page-head' }, h('h1', {}, 'Dashboard'), h('span', { class: 'spacer' }),
        h('button', { class: 'btn', onclick: openPalette }, 'Search  Ctrl+Shift+P')),
      h('div', { class: 'tiles' },
        tile(S.data.projects.length, 'Projects'), tile(S.data.servers.length, 'Servers'),
        tile(Object.keys(S.reach).length ? `${up}/${S.data.servers.length}` : '–', 'Reachable'),
        tile(live, 'Live sessions')),
    ];
    if (!S.data.servers.length) {
      out.push(emptyState('🤫', 'Start with a server', 'Add the machine you ssh into, then a project on it.',
        { label: 'New server', run: () => editServer(null) }));
      return out;
    }
    out.push(h('h2', {}, 'Recent projects'));
    out.push(recent.length ? h('div', { class: 'card' }, recent.map(projectRow))
      : emptyState('📁', 'No projects yet', 'A project is a directory on a server and the agent that opens in it.',
        { label: 'New project', run: () => editProject(null) }));
    out.push(h('h2', {}, 'Servers'), h('div', { class: 'card' }, S.data.servers.map(serverRow)));
    return out;
  },

  projects() {
    const list = [...S.data.projects].sort((a, b) => (a.order || 0) - (b.order || 0));
    return [
      h('div', { class: 'page-head' }, h('h1', {}, 'Projects'), h('span', { class: 'spacer' }),
        h('button', { class: 'btn primary', onclick: () => editProject(null) }, 'New project')),
      list.length ? h('div', { class: 'card' }, list.map(projectRow))
        : emptyState('📁', 'No projects yet', 'A project is a directory on a server and the agent that opens in it.',
          { label: 'New project', run: () => editProject(null) }),
    ];
  },

  servers() {
    return [
      h('div', { class: 'page-head' }, h('h1', {}, 'Servers'), h('span', { class: 'spacer' }),
        h('button', { class: 'btn primary', onclick: () => editServer(null) }, 'New server')),
      S.data.servers.length ? h('div', { class: 'card' }, S.data.servers.map(serverRow))
        : emptyState('🖥️', 'No servers yet', 'Servers live in servers.conf, the same file sshm and the other shh apps use.',
          { label: 'New server', run: () => editServer(null) }),
    ];
  },

  sessions() {
    const out = [h('div', { class: 'page-head' }, h('h1', {}, 'Sessions'), h('span', { class: 'spacer' }),
      h('button', { class: 'btn', disabled: S.backgroundLoading, onclick: loadBackground },
        S.backgroundLoading ? h('span', { class: 'spinner' }) : null, 'Refresh'))];
    out.push(h('h2', { style: 'margin-top:0' }, 'Open in this window'));
    out.push(S.sessions.length ? h('div', { class: 'card' }, S.sessions.map((s) =>
      h('div', { class: 'row click', ondblclick: () => focusSession(s.id) },
        stateDot(s),
        h('div', { class: 'main' }, h('div', { class: 'title' }, s.title),
          h('div', { class: 'subtitle' }, `${s.serverTitle} · ${stateText(s)}${s.tmuxName ? ` · tmux ${s.tmuxName}` : ''}`)),
        h('div', { class: 'actions' },
          h('button', { class: 'btn ghost small', onclick: () => closeSession(s.id) }, 'Close'),
          h('button', { class: 'btn primary small', onclick: () => focusSession(s.id) }, 'Show')))))
      : h('div', { class: 'card' }, h('div', { class: 'row' }, h('div', { class: 'main subtitle' }, 'Nothing open. Open a project or a server shell.'))));

    out.push(h('h2', {}, 'Still running on your servers'));
    const open = new Set(S.sessions.map((s) => `${s.server}/${s.tmuxName}`));
    const bg = S.background;
    if (!bg) {
      out.push(h('div', { class: 'card' }, h('div', { class: 'row' }, h('span', { class: 'spinner' }), h('div', { class: 'main subtitle' }, 'Asking each server…'))));
      return out;
    }
    const rows = bg.sessions.filter((b) => !open.has(`${b.server}/${b.name}`));
    out.push(h('div', { class: 'card' }, rows.length ? rows.map((b) => {
      const s = server(b.server);
      const p = S.data.projects.find((x) => x.id.slice(0, 4).toLowerCase() === b.id4);
      const also = b.attachedClients > 0 ? ` · attached elsewhere (${b.attachedClients})` : '';
      return h('div', { class: 'row' },
        chip(p && p.icon, { rgb: s && s.rgb, name: p ? p.name : b.slug }),
        h('div', { class: 'main' },
          h('div', { class: 'title' }, p ? `${p.name}${b.ordinal > 1 ? ` #${b.ordinal}` : ''}` : b.name),
          h('div', { class: 'subtitle' }, `${s ? s.title : b.server} · last output ${ago(b.lastActivity)}${also}`)),
        h('div', { class: 'actions' },
          h('button', { class: 'btn ghost small danger', onclick: () => confirmBox('End this session?',
            'Whatever is running in it on the server is stopped.', 'End session',
            async () => { if ((await call('kill_background', { server: b.server, name: b.name })) !== undefined) loadBackground(); }) }, 'End'),
          h('button', { class: 'btn primary small', onclick: () => openSession({ kind: 'attach', server: b.server, tmux: b.name }) }, 'Attach')));
    }) : h('div', { class: 'row' }, h('div', { class: 'main subtitle' },
      'None. Sessions opened from a project keep running in tmux on the server when a tab closes or the link drops, and show up here.'))));
    const failed = Object.entries(bg.failed);
    if (failed.length) {
      out.push(h('h2', {}, 'Could not ask'), h('div', { class: 'card' }, failed.map(([slug, why]) =>
        h('div', { class: 'row' }, h('span', { class: 'dot bad' }),
          h('div', { class: 'main' }, h('div', { class: 'title' }, (server(slug) || { title: slug }).title), h('div', { class: 'subtitle' }, why))))));
    }
    return out;
  },

  files() {
    const f = S.files;
    if (!S.data.servers.length) {
      return [h('div', { class: 'page-head' }, h('h1', {}, 'Files')),
        emptyState('🖥️', 'No servers yet', 'Add a server to browse its files.', { label: 'New server', run: () => editServer(null) })];
    }
    const pick = h('select', { onchange: (e) => { f.server = e.target.value; f.path = '~'; f.listing = null; loadFiles(); } },
      S.data.servers.map((s) => h('option', { value: s.slug }, s.title)));
    pick.value = f.server;
    const path = h('input', { type: 'text', class: 'mono', value: f.listing ? f.listing.path : f.path });
    path.addEventListener('keydown', (e) => { if (e.key === 'Enter') { f.path = path.value.trim() || '~'; loadFiles(); } });
    const here = f.listing ? f.listing.path : null;
    const join = (name) => (here === '/' ? `/${name}` : `${here}/${name}`);
    const entries = f.listing ? f.listing.entries.filter((e) => f.hidden || !e.name.startsWith('.')) : [];
    const sel = entries.filter((e) => f.selected.has(e.name));
    const busy = f.loading;

    const out = [
      h('div', { class: 'page-head' }, h('h1', {}, 'Files'), h('span', { class: 'spacer' }), pick),
      h('div', { class: 'pathbar' },
        h('button', { class: 'btn', disabled: !here || here === '/', title: 'Up one folder', onclick: () => { f.path = here.replace(/\/[^/]*$/, '') || '/'; loadFiles(); } }, '↑'),
        path,
        h('button', { class: 'btn', disabled: busy, onclick: () => { f.path = path.value.trim() || '~'; loadFiles(); } }, busy ? h('span', { class: 'spinner' }) : 'Go')),
      h('div', { class: 'toolbar' },
        h('button', { class: 'btn small', disabled: !here, onclick: () => uploadPicked(false) }, 'Upload files'),
        h('button', { class: 'btn small', disabled: !here, onclick: () => uploadPicked(true) }, 'Upload folder'),
        h('button', { class: 'btn small', disabled: !here, onclick: () => promptName('New folder', '', async (name) => {
          if ((await call('files_mkdir', { server: f.server, path: join(name) })) !== undefined) loadFiles();
        }) }, 'New folder'),
        h('span', { class: 'spacer' }),
        h('button', { class: 'btn small', disabled: !sel.length, onclick: () => downloadSelected(sel.map((e) => ({ path: join(e.name), isDir: e.isDir }))) }, 'Download'),
        h('button', { class: 'btn small', disabled: sel.length !== 1, onclick: () => promptName('Rename', sel[0].name, async (name) => {
          if ((await call('files_rename', { server: f.server, from: join(sel[0].name), to: join(name) })) !== undefined) loadFiles();
        }) }, 'Rename'),
        h('button', { class: 'btn small danger', disabled: !sel.length, onclick: () => confirmBox(
          sel.length === 1 ? `Delete “${sel[0].name}”?` : `Delete ${sel.length} items?`,
          'This removes them from the server for good, folders and everything in them included.', 'Delete',
          async () => { if ((await call('files_delete', { server: f.server, paths: sel.map((e) => join(e.name)) })) !== undefined) loadFiles(); }) }, 'Delete'),
        h('button', { class: 'btn small ghost', onclick: () => { f.hidden = !f.hidden; render(); } }, f.hidden ? 'Hide dotfiles' : 'Show dotfiles')),
    ];
    if (f.error) {
      out.push(h('div', { class: 'card' }, h('div', { class: 'row' }, h('span', { class: 'dot bad' }), h('div', { class: 'main' }, f.error))));
    } else if (!f.listing) {
      out.push(h('div', { class: 'card' }, h('div', { class: 'row' }, h('span', { class: 'spinner' }), h('div', { class: 'main subtitle' }, 'Connecting…'))));
    } else if (!entries.length) {
      out.push(h('div', { class: 'card' }, h('div', { class: 'row' }, h('div', { class: 'main subtitle' }, 'This folder is empty. Drop files on the window to upload them here.'))));
    } else {
      out.push(h('div', { class: 'card' }, h('table', { class: 'files' },
        h('thead', {}, h('tr', {}, h('th', {}, 'Name'), h('th', { class: 'num' }, 'Size'), h('th', {}, 'Modified'), h('th', {}, 'Mode'))),
        h('tbody', {}, entries.map((e) => h('tr', {
          class: f.selected.has(e.name) ? 'sel' : '',
          onclick: (ev) => {
            if (ev.ctrlKey || ev.metaKey) { f.selected.has(e.name) ? f.selected.delete(e.name) : f.selected.add(e.name); }
            else { f.selected = new Set([e.name]); }
            render();
          },
          ondblclick: () => {
            if (e.isDir) { f.path = join(e.name); loadFiles(); }
            else downloadSelected([{ path: join(e.name), isDir: false }]);
          },
        },
        h('td', { class: 'name', title: e.name }, h('span', { class: 'ico' }, e.isDir ? '📁' : e.isLink ? '🔗' : '📄'), e.name),
        h('td', { class: 'num' }, e.isDir ? '' : bytes(e.size)),
        h('td', {}, ago(e.modified)),
        h('td', { class: 'mode' }, e.mode)))))));
    }
    return out;
  },

  settings() {
    const st = S.data.settings;
    const set = (patch) => saveSettings(patch);
    const sw = (title, sub, key) => h('div', { class: 'row' },
      h('div', { class: 'main' }, h('div', { class: 'title' }, title), sub && h('div', { class: 'subtitle' }, sub)),
      toggle(st[key] !== false && st[key] !== undefined ? !!st[key] : false, (v) => set({ [key]: v })));
    const def = h('select', { style: 'width:auto', onchange: (e) => set({ defaultAgent: e.target.value }) },
      S.data.agents.map((a) => h('option', { value: a.id }, a.name)));
    def.value = st.defaultAgent;
    const updateLine = h('div', { class: 'subtitle' }, `You have ${S.data.version}.`);
    return [
      h('div', { class: 'page-head' }, h('h1', {}, 'Settings')),

      h('h2', { style: 'margin-top:0' }, 'Agents'),
      h('div', { class: 'card' },
        h('div', { class: 'row' }, h('div', { class: 'main' }, h('div', { class: 'title' }, 'Default agent'),
          h('div', { class: 'subtitle' }, 'What a project opens with unless it says otherwise.')), def),
        S.data.agents.map((a) => h('div', { class: 'row click', ondblclick: () => editAgent(a.id) },
          chip(a.icon, { name: a.name }),
          h('div', { class: 'main' }, h('div', { class: 'title' }, a.name),
            h('div', { class: 'subtitle', style: 'font-family:var(--mono)' }, a.command || 'login shell')),
          h('div', { class: 'actions' }, h('button', { class: 'btn ghost small', onclick: () => editAgent(a.id) }, 'Edit')))),
        h('div', { class: 'row' }, h('div', { class: 'main' }), h('button', { class: 'btn small', onclick: () => editAgent(null) }, 'New agent'))),

      h('h2', {}, 'Sessions'),
      h('div', { class: 'card' },
        sw('Keep sessions running on the server', 'Projects open inside tmux, so the agent survives a closed tab or a dropped link. Needs tmux on the server.', 'durableSessions'),
        sw('Reconnect by itself', 'When the link drops, try again with a growing pause between attempts.', 'autoReconnect'),
        S.data.multiplex ? sw('Share one connection per server', 'New tabs and file listings ride the first login.', 'shareConnectionPerServer') : null,
        sw('Upload pasted images', 'Pasting an image into a session uploads it and types its path on the server.', 'pasteImagesToServer')),

      h('h2', {}, 'Notifications'),
      h('div', { class: 'card' },
        sw('When a session rings the bell', 'Agents ring it when they are waiting for you.', 'notifyOnBell'),
        sw('When a program on the server asks', 'OSC 9 and OSC 777 notifications.', 'notifyOnRemote'),
        sw('When a connection drops or comes back', null, 'notifyOnDisconnect'),
        sw('When a long run goes quiet', 'A guess that a command finished: steady output, then silence.', 'notifyOnIdle'),
        sw('Bell sound', null, 'bellSound')),

      h('h2', {}, 'Appearance'),
      h('div', { class: 'card' },
        h('div', { class: 'row' }, h('div', { class: 'main' }, h('div', { class: 'title' }, 'Theme')),
          seg([['system', 'System'], ['light', 'Light'], ['dark', 'Dark']], st.theme, (v) => set({ theme: v }))),
        h('div', { class: 'row' }, h('div', { class: 'main' }, h('div', { class: 'title' }, 'Terminal text size')),
          h('div', { class: 'stepper' },
            h('button', { class: 'btn small', onclick: () => set({ fontSize: Math.max(8, st.fontSize - 1) }) }, '−'),
            h('span', {}, st.fontSize),
            h('button', { class: 'btn small', onclick: () => set({ fontSize: Math.min(28, st.fontSize + 1) }) }, '+')))),

      h('h2', {}, 'Configuration'),
      h('div', { class: 'card' },
        h('div', { class: 'row' },
          h('div', { class: 'main' }, h('div', { class: 'title' }, 'Config folder'),
            h('div', { class: 'subtitle', style: 'font-family:var(--mono)', title: S.data.configDir }, S.data.configDir)),
          h('button', { class: 'btn small', onclick: () => call('open_config_dir') }, 'Open'))),

      h('h2', {}, 'Updates'),
      h('div', { class: 'card' },
        h('div', { class: 'row' },
          h('div', { class: 'main' }, h('div', { class: 'title' }, 'shh for Windows'), updateLine),
          h('button', { class: 'btn small', onclick: async (e) => {
            e.target.disabled = true;
            const u = await call('check_update');
            e.target.disabled = false;
            if (!u) return;
            if (u.newer) {
              updateLine.textContent = `${u.tag} is available.`;
              e.target.textContent = 'Download';
              e.target.onclick = () => call('open_url', { url: u.url });
            } else updateLine.textContent = `You have ${S.data.version}, the newest release.`;
          } }, 'Check now')),
        sw('Check when shh starts', null, 'automaticUpdates')),
    ];
  },
};

function tile(value, label) {
  return h('div', { class: 'tile' }, h('div', { class: 'value' }, value), h('div', { class: 'label' }, label));
}

function promptName(title, initialValue, done) {
  const input = h('input', { type: 'text', value: initialValue });
  openModal({
    title, body: field('Name', input),
    actions: ['spacer', { label: 'Cancel', run: (c) => c() }, { label: 'OK', kind: 'primary', run: (c) => {
      const v = input.value.trim();
      if (!v || v.includes('/')) { toast('A name can\'t be empty or contain /'); return; }
      c(); done(v);
    } }],
  });
  input.select();
}

// ───────────────────────── data

async function reload() {
  S.data = await invoke('load');
  applyTheme();
  for (const s of S.sessions) s.term.options.fontSize = S.data.settings.fontSize;
  render();
  if (S.view === 'terminal') fitCurrent();
}

async function saveSettings(patch) {
  Object.assign(S.data.settings, patch);
  await call('save_settings', { patch });
  await reload();
}

function applyTheme() {
  const t = S.data ? S.data.settings.theme : 'dark';
  const dark = t === 'dark' || (t !== 'light' && matchMedia('(prefers-color-scheme: dark)').matches);
  document.documentElement.dataset.theme = dark ? 'dark' : 'light';
}
matchMedia('(prefers-color-scheme: dark)').addEventListener('change', applyTheme);

async function checkReach() {
  if (Date.now() - S.reachAt < 30000) return;
  S.reachAt = Date.now();
  try {
    S.reach = await invoke('reachability');
    if (S.view === 'page' && (S.page === 'dashboard' || S.page === 'servers')) render();
  } catch (_) { /* a failed check just leaves the dots grey */ }
}

async function loadBackground() {
  if (S.backgroundLoading) return;
  S.backgroundLoading = true;
  render();
  try { S.background = await invoke('background_sessions'); } catch (e) { toast(String(e)); }
  S.backgroundLoading = false;
  render();
}

function ensureFiles() {
  const f = S.files;
  if (!f.server || !server(f.server)) { f.server = S.data.servers[0] ? S.data.servers[0].slug : null; f.listing = null; }
  if (f.server && !f.listing && !f.loading) loadFiles();
}

async function loadFiles() {
  const f = S.files;
  if (!f.server) return;
  const asked = `${f.server}\n${f.path}`;
  f.loading = true; f.error = null; f.asked = asked;
  render();
  try {
    const l = await invoke('files_list', { server: f.server, path: f.path });
    if (f.asked !== asked) return;
    f.listing = l; f.path = l.path; f.selected = new Set();
  } catch (e) {
    if (f.asked !== asked) return;
    f.error = String(e);
  }
  f.loading = false;
  render();
}

async function uploadPaths(paths) {
  const f = S.files;
  if (!f.listing || !paths.length) return;
  toast(`Uploading ${paths.length === 1 ? '1 item' : `${paths.length} items`}…`);
  const n = await call('files_upload', { server: f.server, directory: f.listing.path, paths });
  if (n !== undefined) { toast('Uploaded'); loadFiles(); }
}
async function uploadPicked(folder) {
  const paths = await call('pick_files', { folder });
  if (paths && paths.length) uploadPaths(paths);
}
async function downloadSelected(items) {
  const where = await call('files_download', { server: S.files.server, items });
  if (where) toast(`Saved to ${where}`);
}

// ───────────────────────── sessions

const BACKOFF = [1, 2, 4, 8, 15, 30, 30, 30];
/** Sustained output before silence counts as "a long run", and the silence that ends it. */
const BURST_MIN = 3000, IDLE_GAP = 15000;
// The remote app may have died mid-escape; put the terminal back.
const RESET = '\x1b>\x1b[?1000l\x1b[?1002l\x1b[?1003l\x1b[?1005l\x1b[?1006l\x1b[?1015l\x1b[?1004l\x1b[?2004l\x1b[?1l\x1b[?25h\x1b[0m';

function termTheme(rgb) {
  // The server's colour follows you into the session: a faint wash on the
  // background and the vivid hue on the cursor, as in the TUI.
  const [r, g, b] = rgb.map((v) => v / 255);
  const c = (v) => Math.round(v * 255);
  return {
    background: `rgb(${c(0.10 + r * 0.09)},${c(0.10 + g * 0.09)},${c(0.12 + b * 0.09)})`,
    foreground: 'rgb(230,230,235)',
    cursor: rgbCss(rgb), cursorAccent: '#111',
    selectionBackground: rgbCss(rgb, 0.35),
  };
}

async function openSession(request) {
  const info = await call('open_session', { request });
  if (!info) return;
  if (info.existing && session(info.id)) { focusSession(info.id); return; }

  const theme = termTheme(info.rgb);
  const term = new Terminal({
    fontFamily: getComputedStyle(document.documentElement).getPropertyValue('--mono'),
    fontSize: S.data.settings.fontSize,
    scrollback: 20000,
    cursorBlink: true,
    allowProposedApi: true,
    theme,
    // tells xterm.js it is behind ConPTY, which has its own ideas about
    // wrapping and where the cursor is after a resize
    ...(S.data.platform === 'windows'
      ? { windowsPty: { backend: 'conpty', buildNumber: S.data.windowsBuild || 19045 } } : {}),
  });
  const fit = new FitAddon.FitAddon();
  term.loadAddon(fit);
  term.loadAddon(new WebLinksAddon.WebLinksAddon((_e, url) => call('open_url', { url })));
  const host = h('div', { class: 'term-host' });
  host.style.background = theme.background;
  $('terms').append(host);

  const s = {
    ...info, term, fit, host,
    state: 'idle', clean: true, statusText: '', attempt: 0, timer: null, lastLaunch: 0,
    tmuxName: null, attention: false, lastOutput: 0, burstStart: 0, idleArmed: false,
    writes: Promise.resolve(),
  };
  S.sessions.push(s);
  S.current = s.id;
  S.view = 'terminal';
  render();
  term.open(host);

  // one write at a time, in order: keystrokes must not overtake each other
  const send = (data) => { s.writes = s.writes.then(() => invoke('write_session', { id: s.id, data })).catch(() => {}); };
  s.send = send;
  term.onData(send);
  term.onBinary(send);
  term.onResize(({ cols, rows }) => invoke('resize_session', { id: s.id, cols, rows }));
  term.onBell(() => { if (S.data.settings.notifyOnBell) notifyUser(s, s.title, 'Ready for you'); });
  // OSC 9 is also ConEmu's progress report ("9;4;…"): that is not a message
  term.parser.registerOscHandler(9, (data) => { if (!/^\d+;/.test(data)) remoteNote(s, '', data); return true; });
  term.parser.registerOscHandler(777, (data) => {
    const p = data.split(';');
    if (p[0] === 'notify') remoteNote(s, p[1] || '', p.slice(2).join(';'));
    return true;
  });

  term.attachCustomKeyEventHandler((e) => {
    if (e.type !== 'keydown') return true;
    const k = e.key.toLowerCase();
    const mod = e.ctrlKey || e.metaKey;
    if (appShortcut(e)) return false;
    if (mod && k === 'c' && (e.shiftKey || term.hasSelection())) {
      copySelection(s);
      e.preventDefault();
      return false;
    }
    // let the browser raise a paste event: that is where an image can be read
    if (mod && k === 'v') return false;
    return true;
  });
  host.addEventListener('paste', (e) => pasteInto(s, e), true);
  host.addEventListener('contextmenu', async (e) => {
    e.preventDefault();
    if (term.hasSelection()) { copySelection(s); return; }
    const text = await call('clipboard_text');
    if (text) term.paste(text);
  });

  // not on an animation frame: those stop while the window is hidden, and a
  // session must still start then
  fitCurrent();
  launch(s);
  term.focus();
}

function copySelection(s) {
  const text = s.term.getSelection();
  if (!text) return;
  navigator.clipboard.writeText(text).catch(() => document.execCommand('copy'));
  s.term.clearSelection();
}

async function pasteInto(s, e) {
  const items = [...(e.clipboardData ? e.clipboardData.items : [])];
  const image = items.find((i) => i.kind === 'file' && i.type.startsWith('image/'));
  if (!image || !S.data.settings.pasteImagesToServer || s.state !== 'running') return; // xterm pastes the text
  e.preventDefault();
  e.stopPropagation();
  const blob = image.getAsFile();
  if (!blob) return;
  toast('Uploading image…');
  try {
    const png = await toPng(blob);
    const path = await invoke('upload_image', { id: s.id, png });
    s.send(`${path} `);
  } catch (err) { toast(`Upload failed: ${err}`); }
}

function toPng(blob) {
  if (blob.type === 'image/png') {
    return new Promise((resolve, reject) => {
      const r = new FileReader();
      r.onload = () => resolve(String(r.result).split(',')[1]);
      r.onerror = () => reject(r.error);
      r.readAsDataURL(blob);
    });
  }
  return new Promise((resolve, reject) => {
    const url = URL.createObjectURL(blob);
    const img = new Image();
    img.onload = () => {
      const c = document.createElement('canvas');
      c.width = img.width; c.height = img.height;
      c.getContext('2d').drawImage(img, 0, 0);
      URL.revokeObjectURL(url);
      resolve(c.toDataURL('image/png').split(',')[1]);
    };
    img.onerror = () => { URL.revokeObjectURL(url); reject(new Error('unreadable image')); };
    img.src = url;
  });
}

async function launch(s) {
  clearTimeout(s.timer);
  setState(s, 'connecting', '');
  s.lastLaunch = Date.now();
  const wasRetrying = s.attempt > 0;
  try {
    await invoke('start_session', { id: s.id, cols: s.term.cols, rows: s.term.rows });
  } catch (e) {
    s.term.write(`${String(e).replace(/\n/g, '\r\n')}\r\n`);
    s.clean = false;
    setState(s, 'ended', `Session ended — ${e}`);
    return;
  }
  setState(s, 'running', '');
  // only call it a recovery once the new connection has actually held
  if (wasRetrying) {
    setTimeout(() => {
      if (s.state === 'running' && S.data.settings.notifyOnDisconnect) notifyUser(s, s.title, 'Reconnected');
    }, 5000);
  }
}

function setState(s, state, text) {
  s.state = state;
  s.statusText = text;
  renderChrome();
  if (S.view === 'terminal') renderTerminalView();
  else if (S.page === 'sessions' || S.page === 'dashboard') render();
}

function stateText(s) {
  return { idle: 'starting', connecting: 'connecting', running: 'connected', reconnecting: 'reconnecting', ended: 'ended' }[s.state];
}

function onExit(ev) {
  const s = session(ev.id);
  if (!s) return;
  s.term.write(RESET);
  // a session that held for a while and then dropped is a fresh failure
  if (Date.now() - s.lastLaunch > 30000) s.attempt = 0;
  const st = S.data.settings;
  if (ev.transport && st.autoReconnect && s.durable) {
    if (st.notifyOnDisconnect) notifyUser(s, s.title, 'Connection lost — reconnecting');
    scheduleReconnect(s);
    return;
  }
  if (ev.code !== 0 && st.notifyOnDisconnect) notifyUser(s, s.title, ev.detail || `exit ${ev.code}`);
  s.attempt = 0;
  s.clean = ev.code === 0;
  setState(s, 'ended', ev.detail ? `Session ended — ${ev.detail}` : 'Session ended');
}

function scheduleReconnect(s) {
  if (s.attempt >= BACKOFF.length) {
    s.clean = false;
    setState(s, 'ended', 'Session ended — ssh lost the connection or could not reach the host');
    return;
  }
  let left = BACKOFF[s.attempt];
  s.attempt += 1;
  const tick = () => {
    if (s.state !== 'reconnecting') return;
    // don't burn attempts against a dead interface
    if (navigator.onLine) left -= 1;
    if (left <= 0) { reconnectNow(s); return; }
    show();
    s.timer = setTimeout(tick, 1000);
  };
  const show = () => setState(s, 'reconnecting', navigator.onLine
    ? `Connection lost — retry ${s.attempt} of ${BACKOFF.length} in ${left}s`
    : 'Offline — waiting for the network to come back');
  show();
  s.timer = setTimeout(tick, 1000);
}

function reconnectNow(s) {
  clearTimeout(s.timer);
  if (s.state === 'connecting' || s.state === 'running') return;
  s.term.write('\r\n');
  launch(s);
}

function onData(ev) {
  const s = session(ev.id);
  if (!s) return;
  const bin = atob(ev.data);
  const buf = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) buf[i] = bin.charCodeAt(i);
  s.term.write(buf);
  outputSeen(s);
}

/** Guess that a long-running command finished when output goes quiet. An idle
 *  shell echoing a keystroke must never arm this. */
function outputSeen(s) {
  if (!S.data.settings.notifyOnIdle) return;
  const now = Date.now();
  if (!s.lastOutput || now - s.lastOutput > IDLE_GAP) s.burstStart = now;
  s.lastOutput = now;
  if (now - s.burstStart >= BURST_MIN) s.idleArmed = true;
}
setInterval(() => {
  const now = Date.now();
  for (const s of S.sessions) {
    if (s.idleArmed && now - s.lastOutput >= IDLE_GAP) {
      s.idleArmed = false;
      s.burstStart = 0;
      if (s.state === 'running') notifyUser(s, s.title, 'Finished');
    }
  }
}, 1000);

function remoteNote(s, title, body) {
  if (S.data.settings.notifyOnRemote && body) notifyUser(s, title || s.title, body);
}

/** Something in a session wants the user — but only say so for a session they
 *  are not already looking at. */
function notifyUser(s, title, body) {
  const watching = document.hasFocus() && S.view === 'terminal' && S.current === s.id;
  if (watching) return;
  s.attention = true;
  renderChrome();
  if (S.view === 'terminal') renderTabs();
  invoke('notify', { title, body }).catch(() => {});
}

function focusSession(id) {
  const s = session(id);
  if (!s) return;
  S.current = id;
  S.view = 'terminal';
  s.attention = false;
  render();
  fitCurrent();
  s.term.focus();
}

function closeSession(id) {
  const i = S.sessions.findIndex((s) => s.id === id);
  if (i < 0) return;
  const [s] = S.sessions.splice(i, 1);
  clearTimeout(s.timer);
  invoke('close_session', { id }).catch(() => {});
  s.term.dispose();
  s.host.remove();
  if (S.current === id) {
    const next = S.sessions[Math.min(i, S.sessions.length - 1)];
    S.current = next ? next.id : null;
    if (!next && S.view === 'terminal') S.view = 'page';
  }
  render();
  if (S.view === 'terminal') { fitCurrent(); const c = session(S.current); if (c) c.term.focus(); }
}

function renderTabs() {
  $('tabbar').replaceChildren(
    ...S.sessions.map((s) => h('div', {
      class: 'tab' + (s.id === S.current ? ' on' : ''), title: `${s.display}${s.tmuxName ? `\ntmux ${s.tmuxName}` : ''}`,
      onmousedown: (e) => { if (e.button === 1) { e.preventDefault(); closeSession(s.id); } else if (e.button === 0 && !e.target.classList.contains('x')) focusSession(s.id); },
    }, stateDot(s), h('span', { class: 'name' }, s.title), s.attention ? h('span', { class: 'attn' }) : null,
    h('button', { class: 'x', title: 'Close', onclick: (e) => { e.stopPropagation(); closeSession(s.id); } }, '×'))),
    h('button', { class: 'tab-new', title: 'Open… (Ctrl+Shift+P)', onclick: openPalette }, '+'));
}

function renderTerminalView() {
  renderTabs();
  for (const s of S.sessions) s.host.hidden = s.id !== S.current;
  const cur = session(S.current);
  const bar = $('statusbar');
  bar.hidden = !(cur && cur.statusText);
  if (cur) {
    $('status-text').textContent = cur.statusText;
    $('status-retry').hidden = !(cur.state === 'ended' || cur.state === 'reconnecting');
    $('terminal-view').style.background = termTheme(cur.rgb).background;
  }
}

function fitCurrent() {
  const s = session(S.current);
  if (!s || S.view !== 'terminal' || s.host.hidden) return;
  try { s.fit.fit(); } catch (_) { /* not laid out yet */ }
}

function refocus() {
  if ($('modals').children.length) return;
  const s = session(S.current);
  if (s && S.view === 'terminal') s.term.focus();
}

// ───────────────────────── palette and shortcuts

/** Projects, servers, live sessions and pages in one list, filtered as you
 *  type; Enter runs the first match. */
function openPalette() {
  if (document.querySelector('.palette')) return;
  const items = [];
  for (const s of S.sessions) items.push({ label: s.title, kind: 'Switch to', icon: stateDot(s), run: () => focusSession(s.id) });
  for (const p of S.data.projects) {
    const sv = server(p.server);
    const a = agentOf(p);
    items.push({ label: p.name, kind: `Open · ${sv ? sv.title : p.server}`, icon: chip(p.icon || (a && a.icon), { rgb: sv && sv.rgb, name: p.name, small: true }), run: () => openSession({ kind: 'project', id: p.id, force: false }) });
  }
  for (const sv of S.data.servers) items.push({ label: sv.title, kind: `Shell · ${sv.display}`, icon: chip(sv.icon, { rgb: sv.rgb, name: sv.title, small: true }), run: () => openSession({ kind: 'shell', server: sv.slug }) });
  for (const [id, label] of NAV) items.push({ label, kind: 'Go to', icon: null, run: () => showPage(id) });
  items.push({ label: 'New project', kind: 'Action', run: () => editProject(null) }, { label: 'New server', kind: 'Action', run: () => editServer(null) });

  const input = h('input', { type: 'text', placeholder: 'Open a project, a server, a page…' });
  const list = h('div', { class: 'listbox' });
  let shown = [], at = 0, close;
  const draw = () => {
    const q = input.value.trim().toLowerCase();
    shown = items.filter((i) => !q || `${i.label} ${i.kind}`.toLowerCase().includes(q));
    at = Math.min(at, Math.max(0, shown.length - 1));
    list.replaceChildren(...(shown.length ? shown.map((i, n) =>
      h('button', { type: 'button', class: n === at ? 'on' : '', onclick: () => { close(); i.run(); } },
        i.icon ? i.icon.cloneNode(true) : null, i.label, h('span', { class: 'kind' }, i.kind)))
      : [h('div', { class: 'muted' }, 'Nothing matches')]));
    const on = list.querySelector('.on');
    if (on) on.scrollIntoView({ block: 'nearest' });
  };
  input.addEventListener('input', () => { at = 0; draw(); });
  input.addEventListener('keydown', (e) => {
    if (e.key === 'ArrowDown') { at = Math.min(at + 1, shown.length - 1); draw(); e.preventDefault(); }
    else if (e.key === 'ArrowUp') { at = Math.max(at - 1, 0); draw(); e.preventDefault(); }
    else if (e.key === 'Enter') { e.preventDefault(); e.stopPropagation(); const i = shown[at]; if (i) { close(); i.run(); } }
  });
  close = openModal({ body: h('div', {}, input, list), cls: 'palette' });
  const body = document.querySelector('.palette .body');
  body.style.padding = '0';
  draw();
  input.focus();
}

/** Window shortcuts. Ctrl alone belongs to the shell inside a terminal, so
 *  these use Ctrl+Shift or Alt, as Windows Terminal does. Returns true when
 *  the key was one of ours. */
function appShortcut(e) {
  if (e.type !== 'keydown') return false;
  const k = e.key.toLowerCase();
  const mod = e.ctrlKey || e.metaKey;
  const done = () => { e.preventDefault(); e.stopPropagation(); return true; };
  if (mod && e.shiftKey && k === 'p') { openPalette(); return done(); }
  if (mod && e.shiftKey && k === 'w') { if (S.view === 'terminal' && S.current) closeSession(S.current); return done(); }
  if (e.ctrlKey && k === 'tab' && S.sessions.length) {
    const i = S.sessions.findIndex((s) => s.id === S.current);
    const n = S.sessions.length;
    focusSession(S.sessions[(i + (e.shiftKey ? n - 1 : 1)) % n].id);
    return done();
  }
  if (e.altKey && !mod && /^[1-9]$/.test(e.key) && S.sessions[Number(e.key) - 1]) {
    focusSession(S.sessions[Number(e.key) - 1].id);
    return done();
  }
  if (mod && (k === '=' || k === '+')) { saveSettings({ fontSize: Math.min(28, S.data.settings.fontSize + 1) }); return done(); }
  if (mod && k === '-') { saveSettings({ fontSize: Math.max(8, S.data.settings.fontSize - 1) }); return done(); }
  return false;
}
document.addEventListener('keydown', (e) => {
  // inside a terminal, xterm's own handler has already had its turn
  if (e.target.closest && e.target.closest('.xterm')) return;
  appShortcut(e);
});

// ───────────────────────── wiring

$('status-retry').addEventListener('click', () => {
  const s = session(S.current);
  if (s) { s.attempt = 0; s.state = 'ended'; reconnectNow(s); }
});
new ResizeObserver(() => fitCurrent()).observe($('terms'));
window.addEventListener('focus', () => {
  const s = session(S.current);
  if (s && S.view === 'terminal' && s.attention) { s.attention = false; renderChrome(); renderTabs(); }
});
// the webview's own menu (Reload, Inspect) has no place in the app
document.addEventListener('contextmenu', (e) => {
  if (!(e.target.closest && e.target.closest('input, .term-host'))) e.preventDefault();
});

async function onDrop(paths) {
  if (!paths || !paths.length) return;
  if (S.view === 'terminal') {
    const s = session(S.current);
    if (!s || s.state !== 'running') { toast('Connect the session before dropping files on it'); return; }
    toast('Uploading…');
    try {
      const typed = await invoke('upload_to_session', { id: s.id, paths });
      s.send(`${typed} `);
      s.term.focus();
    } catch (e) { toast(`Upload failed: ${e}`); }
  } else if (S.page === 'files') {
    uploadPaths(paths);
  }
}

async function start() {
  await listen('pty-data', (e) => onData(e.payload));
  await listen('pty-exit', (e) => onExit(e.payload));
  await listen('session-tmux', (e) => { const s = session(e.payload.id); if (s) s.tmuxName = e.payload.tmuxName; });
  await listen('config-changed', () => reload());
  await listen('tauri://drag-drop', (e) => onDrop(e.payload.paths));
  await listen('tauri://drag-enter', () => { const s = session(S.current); if (s && S.view === 'terminal') s.host.classList.add('drop'); });
  for (const name of ['tauri://drag-leave', 'tauri://drag-drop']) {
    await listen(name, () => document.querySelectorAll('.term-host.drop').forEach((el) => el.classList.remove('drop')));
  }
  await reload();
  const last = S.data.settings.lastSection;
  showPage(PAGES[last] ? last : 'dashboard');
  if (S.data.settings.automaticUpdates) {
    invoke('check_update').then((u) => { if (u && u.newer) toast(`shh ${u.tag} is available — see Settings → Updates`); }).catch(() => {});
  }
}
start().catch((e) => { document.body.textContent = `shh could not start: ${e}`; });
