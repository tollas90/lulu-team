// Belgrade group back office: sign-in, my schedule, and the manager's rota.
// Everything a person can see or change is decided by the database's access rules;
// these pages only show what the database returns.
import { SUPABASE_URL, SUPABASE_KEY } from './config.js';

const sb = window.__MOCK_SB__ || (await import('https://cdn.jsdelivr.net/npm/@supabase/supabase-js@2/+esm'))
  .createClient(SUPABASE_URL, SUPABASE_KEY, { auth: { persistSession: true, detectSessionInUrl: true } });

const $ = (s, el = document) => el.querySelector(s);
const view = $('#view');
const sheet = $('#sheet');
const MANAGER_ROLES = ['manager', 'gm', 'area_manager', 'owner'];
const DAYS = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
const KIND_LABEL = { work: 'Work', off: 'Off', annual_leave: 'Leave', sick: 'Sick' };

let me = null;   // { person_id, full_name, restaurant_id, roles: [{role, restaurant_id}], restaurants: [...] }

// ------------------------------------------------------------------ small helpers
const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
const pad = (n) => String(n).padStart(2, '0');
const ymd = (d) => `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}`;
const parseYmd = (s) => { const [y, m, d] = s.split('-').map(Number); return new Date(y, m - 1, d); };
const addDays = (s, n) => { const d = parseYmd(s); d.setDate(d.getDate() + n); return ymd(d); };
const monday = (s) => { const d = parseYmd(s); const k = (d.getDay() + 6) % 7; d.setDate(d.getDate() - k); return ymd(d); };
const today = () => ymd(new Date());
const hhmm = (ts) => (ts ? ts.slice(11, 16) : '');
const dayLabel = (s) => parseYmd(s).toLocaleDateString('en-GB', { weekday: 'short', day: 'numeric', month: 'short' });
const shiftHours = (s) => s.kind !== 'work' ? 0
  : ((new Date(s.end_at) - new Date(s.start_at)) / 60000 - (s.break_min || 0)) / 60;
const isManagerOf = (rid) => me?.roles.some((r) => MANAGER_ROLES.includes(r.role) && (r.restaurant_id === null || r.restaurant_id === rid));
const managedRestaurants = () => (me?.restaurants || []).filter((r) => isManagerOf(r.id));

function fail(err) {
  console.error(err);
  view.insertAdjacentHTML('afterbegin', `<p class="error">Something went wrong: ${esc(err.message || err)}. Please try again.</p>`);
}
async function q(promise) {
  const { data, error } = await promise;
  if (error) throw error;
  return data;
}
function route() {
  const [path, query] = (location.hash.slice(1) || '/schedule').split('?');
  return { path, params: new URLSearchParams(query || '') };
}
function go(hash) { if (location.hash === hash) render(); else location.hash = hash; }

// ------------------------------------------------------------------ sign-in
function showSignIn(msg = '') {
  $('#nav').hidden = true; $('#signout').hidden = true;
  view.innerHTML = `
    <div class="card narrow">
      <h1>Sign in</h1>
      <p class="muted">Enter the email your manager has on file. We'll email you a sign-in link.</p>
      <form id="f-email">
        <label for="email">Email</label>
        <input id="email" type="email" autocomplete="email" required>
        <div class="row end" style="margin-top:14px"><button class="primary" type="submit">Email me a link</button></div>
      </form>
      <form id="f-code" hidden>
        <p>Check your email and tap the link. If the email shows a 6-digit code instead, enter it here.</p>
        <label for="code">Code</label>
        <input id="code" inputmode="numeric" autocomplete="one-time-code" pattern="[0-9]{6}">
        <div class="row end" style="margin-top:14px">
          <button class="link" type="button" id="again">Use another email</button>
          <button class="primary" type="submit">Sign in</button>
        </div>
      </form>
      <p class="error" id="msg">${esc(msg)}</p>
    </div>`;
  const fe = $('#f-email'), fc = $('#f-code');
  fe.onsubmit = async (e) => {
    e.preventDefault();
    const btn = fe.querySelector('button'); btn.disabled = true; $('#msg').textContent = '';
    const { error } = await sb.auth.signInWithOtp({
      email: $('#email').value.trim(),
      options: { emailRedirectTo: location.origin + location.pathname },
    });
    btn.disabled = false;
    if (error) { $('#msg').textContent = error.message; return; }
    fe.hidden = true; fc.hidden = false; $('#code').focus();
  };
  $('#again').onclick = () => { fc.hidden = true; fe.hidden = false; };
  fc.onsubmit = async (e) => {
    e.preventDefault();
    const { error } = await sb.auth.verifyOtp({ email: $('#email').value.trim(), token: $('#code').value.trim(), type: 'email' });
    if (error) $('#msg').textContent = 'That code did not work. Ask for a new link.';
  };
}

async function loadMe() {
  await sb.rpc('link_me');
  me = await q(sb.rpc('whoami'));
  return me;
}

function showNotOnList(email) {
  $('#nav').hidden = true; $('#signout').hidden = false;
  view.innerHTML = `<div class="card narrow"><h1>Not on the staff list yet</h1>
    <p>You signed in as <b>${esc(email)}</b>, but no staff record uses this email.
    Ask your manager to add it, then sign in again.</p></div>`;
}

function renderNav(path) {
  const items = [['/schedule', 'My schedule']];
  if (managedRestaurants().length) items.push(['/rota', 'Rota']);
  const nav = $('#nav');
  nav.innerHTML = items.map(([h, t]) => `<a href="#${h}" class="${path === h ? 'on' : ''}">${t}</a>`).join('');
  nav.hidden = false; $('#signout').hidden = false;
  $('#brand').textContent = me.restaurants.length === 1 ? me.restaurants[0].name : 'Back office';
}

// ------------------------------------------------------------------ my schedule
async function showSchedule() {
  const start = monday(today()), end = addDays(start, 13);
  const shifts = await q(sb.from('shifts').select('work_date, kind, start_at, end_at, break_min, note')
    .eq('person_id', me.person_id).gte('work_date', start).lte('work_date', end).order('work_date'));
  const published = new Set((await q(sb.from('rota_weeks').select('week_start, status')
    .eq('restaurant_id', me.restaurant_id).gte('week_start', start).lte('week_start', end)))
    .filter((w) => w.status !== 'draft').map((w) => w.week_start));
  const byDay = Object.groupBy ? Object.groupBy(shifts, (s) => s.work_date) : shifts.reduce((a, s) => ((a[s.work_date] ||= []).push(s), a), {});
  const week = (from) => Array.from({ length: 7 }, (_, i) => addDays(from, i)).map((d) => {
    const list = byDay[d] || [];
    const txt = list.length ? list.map(shiftText).join(', ')
      : `<span class="muted">${published.has(from) ? 'No shift' : 'Not published yet'}</span>`;
    return `<div class="card day ${d === today() ? 'today' : ''}"><span>${dayLabel(d)}</span><span>${txt}</span></div>`;
  }).join('');
  const total = shifts.reduce((a, s) => a + shiftHours(s), 0);
  view.innerHTML = `<h1>Hello, ${esc(me.full_name.split(' ')[0])}</h1>
    <h2>This week</h2><div class="days">${week(start)}</div>
    <h2>Next week</h2><div class="days">${week(addDays(start, 7))}</div>
    <p class="muted">${total.toFixed(1)} h scheduled over these two weeks.</p>`;
}
function shiftText(s) {
  if (s.kind === 'work') return `<span class="shift">${hhmm(s.start_at)}–${hhmm(s.end_at)}</span>`;
  if (s.kind === 'annual_leave') return '<span class="shift al">Leave</span>';
  return `<span class="shift off">${KIND_LABEL[s.kind]}</span>`;
}

// ------------------------------------------------------------------ rota (managers)
async function showRota(params) {
  const mine = managedRestaurants();
  if (!mine.length) { go('#/schedule'); return; }
  const rid = params.get('r') && mine.some((r) => r.id === params.get('r')) ? params.get('r') : mine[0].id;
  const week = monday(params.get('w') || addDays(today(), 7));
  const end = addDays(week, 6);
  const days = Array.from({ length: 7 }, (_, i) => addDays(week, i));

  const [depts, people, weeks, shifts, warnings] = await Promise.all([
    q(sb.from('departments').select('id, name, section, sort_order').eq('restaurant_id', rid).order('sort_order')),
    q(sb.from('people').select('id, full_name, department_id, end_date').eq('restaurant_id', rid).order('full_name')),
    q(sb.from('rota_weeks').select('id, status, published_at').eq('restaurant_id', rid).eq('week_start', week)),
    q(sb.from('shifts').select('id, person_id, work_date, kind, start_at, end_at, break_min').eq('restaurant_id', rid)
      .gte('work_date', week).lte('work_date', end)),
    q(sb.rpc('rota_warnings', { rid, week })),
  ]);
  const wk = weeks[0];
  const status = wk?.status || 'none';
  const readOnly = status === 'locked' || status === 'none';
  const active = people.filter((p) => !p.end_date || p.end_date >= week);
  const cellOf = (pid, d) => shifts.filter((s) => s.person_id === pid && s.work_date === d);

  const groups = [];
  for (const section of ['FOH', 'BOH']) {
    const ds = depts.filter((d) => d.section === section);
    if (!ds.length) continue;
    groups.push({ section: section === 'FOH' ? 'Front of house' : 'Back of house', depts: ds.map((d) => ({ ...d, people: active.filter((p) => p.department_id === d.id) })) });
  }
  const loose = active.filter((p) => !depts.some((d) => d.id === p.department_id));
  if (loose.length) groups.push({ section: 'Other', depts: [{ id: null, name: 'No department', section: 'FOH', people: loose }] });

  const rows = groups.map((g) => `<tr class="section"><td colspan="9">${g.section}</td></tr>` + g.depts.map((d) =>
    `<tr class="dept"><td colspan="9">${esc(d.name)}</td></tr>` + (d.people.length ? d.people.map((p) => {
      const hrs = days.reduce((a, day) => a + cellOf(p.id, day).reduce((b, s) => b + shiftHours(s), 0), 0);
      return `<tr class="${d.section}"><td class="name">${esc(p.full_name)}</td>` +
        days.map((day) => `<td class="cell ${readOnly ? 'ro' : ''}" data-p="${p.id}" data-d="${day}" data-dept="${d.id || ''}">${cellOf(p.id, day).map(shiftText).join('') || '&nbsp;'}</td>`).join('') +
        `<td class="hrs">${hrs ? hrs.toFixed(1) + ' h' : ''}</td></tr>`;
    }).join('') : `<tr><td colspan="9" class="muted">Nobody in this department yet</td></tr>`)).join('')).join('');

  const restaurantPicker = mine.length > 1
    ? `<select id="pick-r">${mine.map((r) => `<option value="${r.id}" ${r.id === rid ? 'selected' : ''}>${esc(r.name)}</option>`).join('')}</select>` : '';
  const actions = {
    none: `<button class="primary" id="start">Start this week</button>`,
    draft: `<button id="copy">Copy last week</button><button class="primary" id="publish">Publish</button>`,
    published: `<button id="unpublish">Back to draft</button><button id="lock">Lock week</button>`,
    locked: '',
  }[status];

  view.innerHTML = `
    <div class="row"><h1>Rota</h1>${restaurantPicker}<span class="spacer"></span>
      <button id="prev" aria-label="Previous week">‹</button>
      <strong>${dayLabel(week)} – ${dayLabel(end)}</strong>
      <button id="next" aria-label="Next week">›</button></div>
    <div class="row" style="margin:8px 0 12px">
      <span class="pill ${status}">${{ none: 'Not started', draft: 'Draft: staff cannot see it', published: 'Published', locked: 'Locked' }[status]}</span>
      <span class="spacer"></span>${actions}</div>
    ${warnings.length ? `<div class="notice"><strong>Labour rule warnings</strong><ul>${warnings.map((w) =>
      `<li>${w.full_name ? esc(w.full_name) + ': ' : ''}${w.work_date && w.full_name ? dayLabel(w.work_date) + ', ' : ''}${esc(w.warning)}</li>`).join('')}</ul></div>` : ''}
    ${status === 'none' ? '<p class="muted">Start the week to plan shifts. Staff see it only after you publish.</p>' : ''}
    <div class="grid-wrap"><table class="rota"><thead><tr><th>Name</th>${days.map((d) => `<th>${dayLabel(d)}</th>`).join('')}<th>Week</th></tr></thead>
    <tbody>${rows || '<tr><td colspan="9" class="muted">No staff yet. Add people to this restaurant first.</td></tr>'}</tbody></table></div>`;

  const nav = (w, r = rid) => go(`#/rota?r=${r}&w=${w}`);
  $('#prev').onclick = () => nav(addDays(week, -7));
  $('#next').onclick = () => nav(addDays(week, 7));
  if ($('#pick-r')) $('#pick-r').onchange = (e) => nav(week, e.target.value);
  const act = (id, fn) => { const b = $('#' + id); if (b) b.onclick = async () => { b.disabled = true; try { await fn(); nav(week); } catch (e) { fail(e); b.disabled = false; } }; };
  act('start', () => q(sb.from('rota_weeks').insert({ restaurant_id: rid, week_start: week })));
  // Warnings stay visible above the grid; publishing with warnings is allowed.
  act('publish', async () => {
    await q(sb.from('rota_weeks').update({ status: 'published', published_at: new Date().toISOString(), published_by: me.person_id }).eq('id', wk.id));
  });
  act('unpublish', () => q(sb.from('rota_weeks').update({ status: 'draft' }).eq('id', wk.id)));
  act('lock', () => q(sb.from('rota_weeks').update({ status: 'locked' }).eq('id', wk.id)));
  act('copy', async () => {
    const prev = await q(sb.from('shifts').select('person_id, department_id, work_date, kind, start_at, end_at, break_min, note')
      .eq('restaurant_id', rid).gte('work_date', addDays(week, -7)).lte('work_date', addDays(week, -1)));
    const plus7 = (ts) => ts && (addDays(ts.slice(0, 10), 7) + ts.slice(10));
    const rowsToAdd = prev.filter((s) => !cellOf(s.person_id, addDays(s.work_date, 7)).length)
      .map((s) => ({ ...s, restaurant_id: rid, work_date: addDays(s.work_date, 7), start_at: plus7(s.start_at), end_at: plus7(s.end_at) }));
    if (rowsToAdd.length) await q(sb.from('shifts').insert(rowsToAdd));
  });

  if (!readOnly) view.querySelectorAll('td.cell').forEach((td) => {
    td.onclick = () => editCell({ rid, pid: td.dataset.p, day: td.dataset.d, dept: td.dataset.dept || null,
      name: active.find((p) => p.id === td.dataset.p).full_name, existing: cellOf(td.dataset.p, td.dataset.d)[0], after: () => nav(week) });
  });
}

function editCell({ rid, pid, day, dept, name, existing, after }) {
  let kind = existing?.kind || 'work';
  sheet.innerHTML = `<div class="card" role="dialog" aria-label="Edit shift">
    <div class="row"><strong>${esc(name)}</strong><span class="spacer"></span><span class="muted">${dayLabel(day)}</span></div>
    <div class="kinds">${Object.entries(KIND_LABEL).map(([k, t]) => `<button type="button" data-k="${k}" class="${k === kind ? 'on' : ''}">${t}</button>`).join('')}</div>
    <div id="times">
      <div class="two"><div><label for="s">Start</label><input id="s" type="time" value="${hhmm(existing?.start_at) || '09:00'}"></div>
      <div><label for="e">End</label><input id="e" type="time" value="${hhmm(existing?.end_at) || '17:00'}"></div></div>
      <label for="b">Break (minutes)</label><input id="b" type="number" min="0" step="5" value="${existing?.break_min ?? 30}">
      <p class="muted" style="font-size:13px">An end time earlier than the start runs past midnight.</p>
    </div>
    <p class="error" id="emsg"></p>
    <div class="row end">${existing ? '<button id="clear">Clear</button>' : ''}<span class="spacer"></span>
      <button class="link" id="cancel">Cancel</button><button class="primary" id="save">Save</button></div></div>`;
  sheet.hidden = false;
  const times = $('#times', sheet);
  const setKind = (k) => { kind = k; sheet.querySelectorAll('.kinds button').forEach((b) => b.classList.toggle('on', b.dataset.k === k)); times.hidden = k !== 'work'; };
  setKind(kind);
  sheet.querySelectorAll('.kinds button').forEach((b) => { b.onclick = () => setKind(b.dataset.k); });
  const close = () => { sheet.hidden = true; sheet.innerHTML = ''; };
  $('#cancel', sheet).onclick = close;
  sheet.onclick = (e) => { if (e.target === sheet) close(); };
  const run = async (fn) => { try { await fn(); close(); after(); } catch (e) { $('#emsg', sheet).textContent = e.message; } };
  if (existing) $('#clear', sheet).onclick = () => run(() => q(sb.from('shifts').delete().eq('id', existing.id)));
  $('#save', sheet).onclick = () => run(async () => {
    const row = { restaurant_id: rid, person_id: pid, department_id: dept, work_date: day, kind, start_at: null, end_at: null, break_min: 0 };
    if (kind === 'work') {
      const s = $('#s', sheet).value, e = $('#e', sheet).value;
      if (!s || !e) throw new Error('Enter a start and an end time');
      row.start_at = `${day}T${s}:00`;
      row.end_at = `${e <= s ? addDays(day, 1) : day}T${e}:00`;
      row.break_min = Math.max(0, parseInt($('#b', sheet).value || '0', 10));
    }
    if (existing) await q(sb.from('shifts').update(row).eq('id', existing.id));
    else await q(sb.from('shifts').insert(row));
  });
}

// ------------------------------------------------------------------ router
async function render() {
  try {
    const { data: { session } } = await sb.auth.getSession();
    if (!session) { showSignIn(); return; }
    if (!me) await loadMe();
    if (!me) { showNotOnList(session.user.email); return; }
    const { path, params } = route();
    renderNav(path);
    if (path === '/rota') await showRota(params);
    else await showSchedule();
  } catch (e) { fail(e); }
}

$('#signout').onclick = async () => { await sb.auth.signOut(); me = null; location.hash = ''; render(); };
sb.auth.onAuthStateChange((event) => { if (event === 'SIGNED_IN' && !me) render(); });
window.addEventListener('hashchange', render);
render();
