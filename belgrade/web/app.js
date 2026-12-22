// Belgrade group back office.
// Staff: name + PIN; my schedule, days off and leave.
// Managers: email + strong password + 2-step; Close the day, hours, rota, requests, people and access, control centre.
// Everything a person can see or change is decided by the database's access rules;
// these pages only show what the database returns.
import { SUPABASE_URL, SUPABASE_KEY } from './config.js';
import { startI18n, tr as trText, lang as uiLang, srNums, srLabel, toSr, SERVER_NOTE } from './i18n.js';
startI18n();

// Board r19: the app of a newer release can arrive on a page an older one kept on the phone (the v98 page has no More
// button). Fetch the new page and reload: first through the new service worker, then by dropping the kept copies.
if (!document.getElementById('more-btn') || !document.getElementById('pickbar')) {
  const tries = Number(sessionStorage.getItem('shell-reload') || 0);
  if (tries < 2) {
    sessionStorage.setItem('shell-reload', String(tries + 1));
    const update = async () => {
      const reg = await navigator.serviceWorker?.getRegistration();
      await reg?.update();
      const w = reg?.installing || reg?.waiting;
      if (w) await new Promise((ok) => w.addEventListener('statechange', () => { if (w.state === 'activated' || w.state === 'redundant') ok(); }));
      if (tries && navigator.onLine) for (const k of await caches.keys()) await caches.delete(k);
    };
    await Promise.race([update().catch((e) => console.error(e)), new Promise((ok) => setTimeout(ok, 8000))]);
    location.reload();
  } else {
    document.querySelector('#view').innerHTML = `<div class="narrow" style="margin-top:4vh"><h1>${trText('The app was updated')}</h1><p class="lead">${trText('Close the app and open it again.')}</p><p><a href="">${trText('Try again')}</a></p></div>`;
  }
  await new Promise(() => {});   // nothing below may run on the old page
}
sessionStorage.removeItem('shell-reload');

// Pinned to an exact version so a new release can never change sign-in without us testing it first.
let lib = null;
try { lib = window.__MOCK_SB__ || window.__SB__ ? null : await import('/vendor/supabase-js-2.120.0.js'); }
catch (e) {
  document.querySelector('#view').innerHTML = '<div class="narrow" style="margin-top:4vh"><h1>No connection</h1><p class="lead">The page could not load. Check the wifi, then <a href="">try again</a>.</p></div>';
  throw e;
}
// The door (door.js) made the sign-in client already: use that one.
const sb = window.__MOCK_SB__ || window.__SB__ || lib
  .createClient(SUPABASE_URL, SUPABASE_KEY, { auth: { persistSession: true, detectSessionInUrl: true, experimental: { passkey: true } },
    global: { fetch: timedFetch } });
// On poor mall wifi a request that hangs would block every later screen: give up after 15 seconds.
function timedFetch(url, opts = {}) {
  const t = AbortSignal.timeout ? AbortSignal.timeout(15000) : null;
  const signal = !t ? opts.signal : !opts.signal ? t : AbortSignal.any ? AbortSignal.any([opts.signal, t]) : opts.signal;
  return fetch(url, { ...opts, signal });
}

const $ = (s, el = document) => el.querySelector(s);
const view = $('#view');
const sheet = $('#sheet');
const MANAGER_ROLES = ['supervisor', 'manager', 'gm', 'area_manager', 'ceo', 'owner'];
const DAYS = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
// Decision 4: one sentence everywhere on who can reopen a locked week.
const LOCK_RULE = 'Weeks lock by themselves on payroll day once every hour is confirmed. The GM can reopen a week until payroll day, then group HR.';
const KIND_LABEL = { work: 'Work', off: 'Off', annual_leave: 'Leave', sick: 'Sick' };

let me = null;   // { person_id, full_name, restaurant_id, roles: [{role, restaurant_id}], restaurants: [...] }

// ------------------------------------------------------------------ small helpers
const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
const pad = (n) => String(n).padStart(2, '0');
const ymd = (d) => `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}`;
const parseYmd = (s) => { const [y, m, d] = s.split('-').map(Number); return new Date(y, m - 1, d); };
const addDays = (s, n) => { const d = parseYmd(s); d.setDate(d.getDate() + n); return ymd(d); };
const monday = (s) => { const d = parseYmd(s); const k = (d.getDay() + 6) % 7; d.setDate(d.getDate() - k); return ymd(d); };
// Belgrade time, whatever time zone the phone or laptop is set to: "YYYY-MM-DD HH:MM:SS".
// Worked out at most once a second: big tables call these for every row, and date formatting is slow.
let nowCache = { t: 0, v: '' };
const nowBG = () => { const n = Date.now(); if (n - nowCache.t > 1000) nowCache = { t: n, v: new Date(n).toLocaleString('sv-SE', { timeZone: 'Europe/Belgrade' }) }; return nowCache.v; };
const memo = (fn) => { const m = new Map(); return (k) => { if (m.has(k)) return m.get(k); const v = fn(k); if (m.size > 5000) m.clear(); m.set(k, v); return v; }; };
const today = () => nowBG().slice(0, 10);
// The trading day runs 06:00 to 06:00, so a night shift still belongs to the day it started.
const businessDay = () => (Number(nowBG().slice(11, 13)) < 6 ? addDays(today(), -1) : today());
// Rota and hours times are Belgrade wall-clock times. Turn them into real moments, so a night over a clock change
// counts its real length (9 h in October, 7 h in March), the same way the database pays it.
// The offset changes only on a whole hour, so it is worked out once per hour.
const bgOffsetH = memo((h) => { const ms = h * 3600e3; return Date.parse(new Date(ms).toLocaleString('sv-SE', { timeZone: 'Europe/Belgrade' }).replace(' ', 'T') + 'Z') - ms; });
const bgOffset = (ms) => bgOffsetH(Math.floor(ms / 3600e3));
const tsMs = (ts) => {
  if (/(Z|[+-]\d\d:?\d\d)$/.test(ts)) return Date.parse(ts);
  const wall = Date.parse(ts.slice(0, 19) + 'Z');
  return wall - bgOffset(wall - bgOffset(wall));
};
// For searching names: Petrovic finds Petrović, Djordje finds Đorđe, either way round.
const fold = (t) => String(t || '').toLowerCase().replace(/đ/g, 'dj').normalize('NFD').replace(/\p{M}/gu, '').replace(/\s+/g, ' ').trim();
const hhmm = (ts) => (ts ? ts.slice(11, 16) : '');
const dayLabel = memo((s) => parseYmd(s).toLocaleDateString('en-GB', { weekday: 'short', day: 'numeric', month: 'short' }).replace('Sept', 'Sep'));
const shiftHours = (s) => s.kind !== 'work' ? 0
  : ((tsMs(s.end_at) - tsMs(s.start_at)) / 60000 - (s.break_min || 0)) / 60;
// With the access presets loaded, the pages follow them; otherwise (older database) the levels as before.
const canAt = (rid, area, lvl = 1) => ((me?.acc?.[rid] || {})[area] || 0) >= lvl;
const isManagerOf = (rid) => isHeadOffice(rid) ? false : me?.acc ? !!me.strong && (canAt(rid, 'rota_edit') || canAt(rid, 'hours', 2) || canAt(rid, 'end_of_day', 2)) : !!me?.strong && me.roles.some((r) => MANAGER_ROLES.includes(r.role) && (r.restaurant_id === null || r.restaurant_id === rid));
const managedRestaurants = () => (me?.restaurants || []).filter((r) => isManagerOf(r.id));
// Board 3, decision 7: group HR opens the rota, hours and End of day of every restaurant, read only.
const hrViewRestaurants = () => (me?.strong && me.is_group_hr && !isOwner() ? (me.restaurants || []).filter((r) => r.kind !== 'head_office' && !isManagerOf(r.id)) : []);
const viewOnlyPill = () => `<span class="pill" title="${esc(trText('Group HR can look but not change'))}">${trText('View only')}</span>`;
// Everything that changes something is switched off; moving between days, weeks and restaurants still works.
function lockView() {
  view.querySelectorAll('form input, form select, form textarea, form button, button.primary, button.chipbtn#setup, .addnote, [data-ok], [data-dec], [data-confirm]').forEach((el) => { el.disabled = true; });
  view.querySelectorAll('form button[type=submit], button.primary').forEach((el) => { el.hidden = true; });
}

// Network trouble in plain words; anything else as the database said it.
function plainError(err) {
  const m = String(err?.message || err || '');
  if (err?.name === 'TimeoutError' || err?.name === 'AbortError' || /Failed to fetch|NetworkError|Load failed|timed out|aborted/i.test(m)) {
    return navigator.onLine === false ? 'You are offline. Check the wifi or mobile data, then try again.' : 'The connection is slow. Check the wifi, then try again.';
  }
  if (/JWT expired|invalid JWT|Auth session missing/i.test(m)) return 'Your sign-in has ended. Sign in again.';
  if (/row-level security|permission denied for/i.test(m)) return "You don't have access to this.";
  if (/people_email_unique/i.test(m)) return 'Someone already has this email. If it is this person’s old record, do not add them again: open it and use New start.';
  if (/duplicate key value/i.test(m)) return 'This already exists.';
  if (/violates check constraint/i.test(m)) return 'Some of what you typed is not allowed. Check the fields and try again.';
  if (/violates foreign key constraint/i.test(m)) return 'This is still used somewhere else, so it cannot be changed.';
  if (/violates not-null constraint|null value in column/i.test(m)) return 'Fill in all the required fields.';
  if (/invalid input syntax|out of range for type|numeric field overflow|value too long|date\/time field value/i.test(m)) return 'Check what you typed: a number or a date is not right, or the text is too long.';
  if (/(function|column|relation) .+ does not exist|schema cache|statement timeout|deadlock detected|^PGRST/i.test(m)) return 'Something went wrong. Reload the page and try again.';
  return m;
}
// fail(err, true) is for a page that could not load: it replaces the page. Inside a page (a button that failed)
// the message goes on top and what was typed stays.
let pageLoading = false;
function fail(err, page = pageLoading) {
  console.error(err);
  if (!page && view.firstElementChild) {
    view.querySelector(':scope > .fail-top')?.remove();
    const box = document.createElement('p'); box.className = 'error fail fail-top'; box.setAttribute('role', 'alert');
    box.innerHTML = `${esc(trText(plainError(err)))} <button type="button" class="link">OK</button>`;
    box.querySelector('button').onclick = () => box.remove();
    view.prepend(box); box.scrollIntoView({ block: 'nearest' }); window.scrollTo({ top: 0, behavior: 'smooth' });
    return;
  }
  // A page that could not load: a heading, the cause in plain words, a way to try again and a way out. Details fold away.
  const { title, cause, signin } = errorCause(err);
  view.className = '';
  view.innerHTML = `<div class="narrow errpage" role="alert"><p class="eyebrow">Something went wrong</p><h1>${esc(trText(title))}</h1>
    <p class="lead">${esc(trText(cause))}</p>
    <div class="row" style="margin:18px 0">${signin ? '<button type="button" class="primary signout-x">Sign in again</button>' : '<button type="button" class="primary retry">Try again</button>'}
      ${me && !signin ? '<a class="btn" href="#/">Go to Today</a>' : ''}${!me && !signin && !/fetch|network|load failed|timed out|abort/i.test(String(err?.message || err) + (err?.name || '')) ? '<button type="button" class="link signout-x">Sign out</button>' : ''}</div>
    <details class="muted"><summary>Details for support</summary><code data-raw>${esc(String(err?.message || err || ''))}</code></details></div>`;
  // A network fault only needs the page drawn again; anything else may be an old copy of the app, so load it afresh.
  view.querySelector('.retry')?.addEventListener('click', () => (/fetch|network|load failed|timed out|abort/i.test(String(err?.message || err) + (err?.name || '')) ? render() : location.reload()));
  view.querySelector('.signout-x')?.addEventListener('click', async () => { await dropPush(); await sb.auth.signOut({ scope: 'local' }).catch(() => {}); me = null; location.hash = '#/'; location.reload(); });
}
// What went wrong, as a person would say it.
function errorCause(err) {
  const m = String(err?.message || err || '');
  const code = String(err?.code || '');
  if (/JWT expired|invalid JWT|refresh token|not authenticated|Auth session missing/i.test(m) || code === 'PGRST301' || err?.status === 401)
    return { title: 'Your sign-in has ended', cause: 'Sign in again to carry on. Nothing you saved is lost.', signin: true };
  if (/row-level security|permission denied|not allowed|42501/i.test(m) || code === '42501')
    return { title: "You don't have access to this", cause: 'Your access does not cover this page or this restaurant. Ask your GM or HR if you need it.' };
  if (err?.name === 'TimeoutError' || err?.name === 'AbortError' || /Failed to fetch|NetworkError|Load failed|timed out|aborted/i.test(m))
    return { title: navigator.onLine === false ? 'You are offline' : 'The connection is slow', cause: plainError(err) };
  return { title: 'This page could not load', cause: m.length < 160 && !/[{}<>]|violates|constraint|relation|column|function/i.test(m) ? m : 'Try again in a moment. If it keeps happening, tell your GM.' };
}
async function q(promise) {
  const { data, error } = await promise;
  if (error) throw error;
  return data;
}
function route() {
  const [path, query] = (location.hash.slice(1) || '/').split('?');
  return { path, params: new URLSearchParams(query || '') };
}
// A page the person may not open: back to Today with a short note instead of a silent bounce.
function noAccess() { noAccessPage(); }
function go(hash) { if (location.hash === hash) render(); else location.hash = hash; }
// Three plain outcomes instead of a bounce: the page does not exist, the item is gone, or it is not yours to open.
function outcomePage(eyebrow, title, text, [href, label] = ['#/', 'Today']) {
  view.className = '';
  view.innerHTML = `<div class="narrow outcome"><p class="eyebrow">${esc(trText(eyebrow))}</p><h1>${esc(trText(title))}</h1>
    <p class="lead">${esc(trText(text))}</p>
    <div class="row" style="margin-top:18px"><a class="btn primary" href="${href}">${esc(trText(label === 'Today' ? 'Go to Today' : 'Back to ' + label))}</a>
      ${href !== '#/' ? '<a class="btn" href="#/">Go to Today</a>' : ''}<button type="button" class="link" id="oc-back">Go back</button></div></div>`;
  $('#oc-back').onclick = () => history.back();
}
const notFoundPage = () => outcomePage('Not found', 'There is no page here', 'The link may be mistyped or out of date.');
const gonePage = (title, text, back) => outcomePage('Item gone', title, text, back);
function noAccessPage(text = 'Your access does not cover this page. Ask your GM or group HR if you need it.') {
  const r = currentRestaurant();
  outcomePage('No access', "You don't have access to this", `${trText(text)} ${trText("You're signed in as {x}.").replace('{x}', `${me?.full_name || ''}${r && !inGroup ? ' · ' + r.name : ''}`)}`);
}

// ------------------------------------------------------------------ one Lafayette environment, each restaurant in its own colours
// The frame (oat page, Lafayette logo, footer) never changes; a restaurant brings only its logo and colours.
const LAF = { logo: '/logos/lafayette.png', header: '#f4f1ec', text: '#1f2421', accent: '#1f2421', tone: 'light' };
// A QR code or bookmark can open one restaurant directly: team.lafayette.rs/bottega
const PATH_SLUG = (location.pathname.match(/^\/([a-z0-9-]{1,32})\/?$/) || [])[1] || null;
if (PATH_SLUG && PATH_SLUG !== 'index') localStorage.setItem('door_slug', PATH_SLUG);
let doorList = null;
async function doors() {
  if (!doorList) doorList = await q(sb.rpc('login_restaurants'));
  return doorList;
}
function lum(hex) {
  const c = hex.replace('#', '').match(/../g).map((h) => { const v = parseInt(h, 16) / 255; return v <= 0.03928 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4; });
  return 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2];
}
function readableOnWhite(hex) {
  if (!/^#[0-9a-f]{6}$/i.test(hex || '')) return '#0b0b0b';
  let c = hex.replace('#', '').match(/../g).map((h) => parseInt(h, 16));
  for (let i = 0; i < 20 && 1.05 / (lum('#' + c.map((v) => v.toString(16).padStart(2, '0')).join('')) + 0.05) < 4.5; i++) c = c.map((v) => Math.round(v * 0.92));
  return '#' + c.map((v) => v.toString(16).padStart(2, '0')).join('');
}
function applyTheme(th, name) {
  const t = { ...LAF, ...(th || {}) };
  const st = document.documentElement.style;
  // Buttons, table heads, tabs and charts take the restaurant's accent, darkened if needed so white text on it stays readable (4.5:1).
  const acc = readableOnWhite(t.accent);
  // Readability guard (board 3, decision 13): header text that is too faint on its header turns black or white.
  const ok6 = (h) => /^#[0-9a-f]{6}$/i.test(h || '');
  const ratio = (a, b) => (Math.max(lum(a), lum(b)) + 0.05) / (Math.min(lum(a), lum(b)) + 0.05);
  const hdFg = ok6(t.header) && ok6(t.text) && ratio(t.header, t.text) < 3 ? (ratio(t.header, '#ffffff') >= ratio(t.header, '#0b0b0b') ? '#ffffff' : '#0b0b0b') : t.text;
  st.setProperty('--hd', t.header); st.setProperty('--hd-fg', hdFg); st.setProperty('--accent', acc); st.setProperty('--black', acc);
  document.body.classList.toggle('hd-light', t.tone === 'light');
  const img = $('#logo-img');
  if (img && img.getAttribute('src') !== t.logo) img.src = t.logo;
  if (img) img.alt = name || 'Lafayette Group';
  document.querySelector('meta[name="theme-color"]')?.setAttribute('content', t.header);
}
// The restaurant a signed-in person is working in now: the one they picked, else their home restaurant.
function currentRestaurant() {
  const list = me?.restaurants || [];
  const code = localStorage.getItem('restaurant');
  // Head office is not a restaurant: never the one a page opens on while a real restaurant is there.
  const real = list.filter((r) => r.kind !== 'head_office').sort((a, b) => !!a.closed - !!b.closed);
  return real.find((r) => r.code === code) || real.find((r) => r.id === me?.restaurant_id) || real[0] || list[0] || null;
}
function setCurrentRestaurant(r) { if (r) localStorage.setItem('restaurant', r.code); }
// The restaurant a page opens on: the one in the address (which then becomes the current one, header included),
// else the one in the header, else home, else the first the person may use here.
function pageRestaurant(mine, want) {
  const byId = (id) => mine.find((r) => r.id === id);
  const r = byId(want) || byId(currentRestaurant()?.id) || byId(me?.restaurant_id) || mine[0];
  if (r && r.code && r.code !== currentRestaurant()?.code && (me.restaurants || []).some((x) => x.code === r.code)) {
    setCurrentRestaurant(r);
    const full = (me.restaurants || []).find((x) => x.code === r.code);
    if (!inGroup) applyTheme(full?.theme, full?.name);
  }
  return r?.id;
}
const GROUP_PATHS = /^\/(cc|people|person|hr|letter|g|exports|health|setup-left)(\/|$)/;
// Group level: owners, the CEO, group HR and area managers.
const groupRoles = () => (me?.strong ? me.roles.filter((r) => ['owner', 'ceo', 'group_hr', 'area_manager'].includes(r.role)) : []);
const coversRole = (roles, rid) => me?.strong && me.roles.some((r) => roles.includes(r.role) && (r.restaurant_id === null || r.restaurant_id === rid));
// Reporting at group level: owners, the CEO and area managers (their own restaurants).
const reportRestaurants = () => (me?.restaurants || []).filter((r) => me?.acc ? me.strong && canAt(r.id, 'group') && canAt(r.id, 'sales') : coversRole(['owner', 'ceo', 'area_manager'], r.id));
// The HR hub at group level: group HR, owners and the CEO.
const groupHrRestaurants = () => (me?.restaurants || []).filter((r) => me?.acc ? me.strong && canAt(r.id, 'group') && canAt(r.id, 'hr_records', 2) : coversRole(['owner', 'ceo', 'group_hr'], r.id));
const isGroupUser = () => reportRestaurants().length > 0 || groupHrRestaurants().length > 0;
// Reporting pages: the group reporters' restaurants, plus a GM's own restaurant (decision 4: GMs get the same reporting, for their restaurant).
const ccRestaurants = () => { const g = reportRestaurants();
  return g.concat((me?.restaurants || []).filter((r) => !g.some((x) => x.id === r.id)
    && (me?.acc ? !!me.strong && canAt(r.id, 'sales', 2) && canAt(r.id, 'control_centre', 2) : coversRole(['gm'], r.id))))
    .filter((r) => r.kind !== 'head_office'); };   // head office has no sales: it is not a restaurant in the figures

// ------------------------------------------------------------------ sign-in (signed out)
// The sign-in screens are in door.js: staff with name + PIN, managers with email + strong password + a second step.

// Signed out: the door (door.js) takes over. This file is for signed-in people only, so it never draws the sign-in screens.
function signedOutPage() { location.reload(); }
const LOCK_ICON = '<svg viewBox="0 0 24 24"><rect x="5" y="11" width="14" height="9.5"/><path d="M8 11V8a4 4 0 0 1 8 0v3"/></svg>';
const passkeysOn = () => typeof sb.auth.signInWithPasskey === 'function';

// ------------------------------------------------------------------ second step and passwords (signed in)
function sessionMethods(session) {
  try {
    const p = JSON.parse(atob(session.access_token.split('.')[1].replace(/-/g, '+').replace(/_/g, '/')));
    return (p.amr || []).map((m) => m.method);
  } catch { return []; }
}
const hasManagerRole = () => (me?.roles || []).some((r) => r.role !== 'staff');

const PW_RULES = [
  [(p) => p.length >= 12, 'at least 12 characters'],
  [(p) => /[a-z]/.test(p) && /[A-Z]/.test(p), 'upper and lower case letters'],
  [(p) => /\d/.test(p), 'a number'],
  [(p) => /[^A-Za-z0-9]/.test(p), 'a symbol'],
];

function showSetPassword(after) {
  view.className = 'narrowpage';
  view.innerHTML = `<div class="narrow"><p class="eyebrow">Manager · step 1 of 2</p><h1>Set your password</h1>
    <p class="lead">Use a password you do not use anywhere else.</p>
    <form id="f-new">
      <input type="email" autocomplete="username" value="${esc(me?.email || '')}" hidden>
      <label for="p1">New password</label><input id="p1" type="password" autocomplete="new-password" required>
      <ul class="rules" id="rules">${PW_RULES.map(([, t]) => `<li>${t}</li>`).join('')}</ul>
      <label for="p2">Same password again</label><input id="p2" type="password" autocomplete="new-password" required>
      <p class="error" id="msg" role="alert"></p>
      <button class="primary" type="submit" style="width:100%">Save password</button>
    </form><p style="margin-top:24px"><button class="link" id="out">Sign out</button></p></div>`;
  $('#out').onclick = signOut;
  const p1 = $('#p1');
  p1.oninput = () => $('#rules').querySelectorAll('li').forEach((li, i) => li.classList.toggle('met', PW_RULES[i][0](p1.value)));
  p1.focus();
  $('#f-new').onsubmit = async (e) => {
    e.preventDefault();
    const pw = p1.value;
    const missing = PW_RULES.filter(([ok]) => !ok(pw)).map(([, t]) => t);
    if (missing.length) { $('#msg').textContent = 'The password needs ' + missing.join(', ') + '.'; return; }
    if (pw !== $('#p2').value) { $('#msg').textContent = 'The two passwords are not the same.'; return; }
    const btn = e.target.querySelector('button'); btn.disabled = true;
    const { error } = await sb.auth.updateUser({ password: pw, data: { temp_password: false } });
    if (error) { $('#msg').textContent = error.message; btn.disabled = false; return; }
    sessionStorage.setItem('pw_set', '1');
    after();
  };
}

async function showSecondStep() {
  view.className = 'narrowpage';
  const { data, error } = await sb.auth.mfa.listFactors();
  if (error) throw error;
  const verified = (data.totp || []).filter((f) => f.status === 'verified');
  if (verified.length) {
    view.innerHTML = `<div class="narrow"><p class="eyebrow">Manager · 2-step</p><h1>Enter your code</h1>
      <p class="lead">Open your authenticator app and type the 6-digit code for Lafayette Team (set up before December 2026: Bottega team).</p>
      <form id="f-code"><label for="code">Code</label>
        <input id="code" inputmode="numeric" autocomplete="one-time-code" pattern="[0-9]{6}" maxlength="6" required>
        <p class="error" id="msg" role="alert"></p>
        <button class="primary" type="submit" style="width:100%">Continue</button></form>
      <p style="margin-top:24px"><button class="link" id="out">Sign out</button></p></div>`;
    $('#code').focus();
    $('#out').onclick = signOut;
    $('#f-code').onsubmit = (e) => verifyCode(e, verified[0].id);
    return;
  }
  // No authenticator yet: set one up now. A set-up started earlier in this session is shown again (same code),
  // so leaving the page to install the app does not make the scanned code useless. Other unfinished set-ups are cleared.
  let en = null;
  try { const kept = JSON.parse(sessionStorage.getItem('totp_setup') || 'null');
        if (kept && (data.all || []).some((x) => x.id === kept.id && x.status !== 'verified')) en = { data: kept }; } catch { /* ignore */ }
  if (!en) {
    for (const f of (data.all || []).filter((x) => x.status !== 'verified')) await sb.auth.mfa.unenroll({ factorId: f.id });
    en = await sb.auth.mfa.enroll({ factorType: 'totp', friendlyName: 'Lafayette Team ' + new Date().toISOString().slice(0, 16) });
    if (en.error) throw en.error;
    sessionStorage.setItem('totp_setup', JSON.stringify({ id: en.data.id, totp: { qr_code: en.data.totp.qr_code, secret: en.data.totp.secret, uri: en.data.totp.uri } }));
  }
  view.innerHTML = `<div class="narrow"><p class="eyebrow">Manager · ${sessionStorage.getItem('pw_set') ? 'step 2 of 2' : '2-step'}</p>
    <h1>Turn on 2-step sign-in</h1>
    <p class="lead">Managers see pay, hours and the takings, so every sign-in needs a code from your phone as well as your password.</p>
    <ol class="steps"><li>Install an authenticator app (Google Authenticator, Microsoft Authenticator or 1Password).</li>
      <li>In the app, add an account and scan this code.</li>
      <li>Type the 6-digit code the app shows.</li></ol>
    <div class="qr"><img alt="Code to scan with your authenticator app" src="${esc(en.data.totp.qr_code)}"></div>
    ${en.data.totp.uri ? `<p><a class="button" href="${esc(en.data.totp.uri)}">On this phone? Open in authenticator app</a></p>` : ''}
    <p class="muted" style="font-size:13px">Can't scan? Enter this key in the app: <code>${esc(en.data.totp.secret)}</code></p>
    <form id="f-code"><label for="code">Code from the app</label>
      <input id="code" inputmode="numeric" autocomplete="one-time-code" pattern="[0-9]{6}" maxlength="6" required>
      <p class="error" id="msg" role="alert"></p>
      <button class="primary" type="submit" style="width:100%">Turn on</button></form>
    <p style="margin-top:24px"><button class="link" id="out">Sign out</button></p></div>`;
  $('#out').onclick = signOut;
  $('#f-code').onsubmit = (e) => verifyCode(e, en.data.id);
}

async function verifyCode(e, factorId) {
  e.preventDefault();
  const btn = e.target.querySelector('button'); btn.disabled = true; $('#msg').textContent = '';
  const { error } = await sb.auth.mfa.challengeAndVerify({ factorId, code: $('#code').value.trim() });
  if (error) { $('#msg').textContent = 'That code did not work. Check the time on your phone and try the next code.'; btn.disabled = false; return; }
  sessionStorage.removeItem('pw_set'); sessionStorage.removeItem('totp_setup');
  me = null; go('#/');
}

async function showSecurity() {
  view.className = 'narrowpage';
  const { data } = await sb.auth.mfa.listFactors();
  const totp = (data?.totp || []).filter((f) => f.status === 'verified');
  view.innerHTML = `<p class="eyebrow">Me</p><h1>Sign-in and security</h1>
    <div class="list">
      <div class="card item"><div class="t"><b>Password</b><span class="muted">At least 12 characters with upper and lower case, a number and a symbol.</span></div>
        <button id="chpw">Change</button></div>
      <div class="card item"><div class="t"><b>2-step code</b><span class="muted">${totp.length ? 'On: ' + totp.map((f) => esc(f.friendly_name || 'authenticator app')).join(', ') : 'Not set up'}</span></div>
        <span class="pill ${totp.length ? 'approved' : 'pending'}">${totp.length ? 'On' : 'Off'}</span></div>
      ${passkeysOn() && me?.strong ? `<div class="card item"><div class="t"><b>Passkey</b><span class="muted">Sign in with Face ID, Touch ID or Windows Hello instead of password and code.</span></div>
        <button id="addpk">Add a passkey</button></div>` : ''}
    </div><p class="error" id="msg"></p>`;
  $('#chpw').onclick = () => showSetPassword(() => go('#/'));
  if ($('#addpk')) $('#addpk').onclick = async () => {
    const { error } = await sb.auth.registerPasskey();
    $('#msg').textContent = error ? 'Could not add the passkey: ' + error.message : '';
    if (!error) $('#msg').outerHTML = '<div class="ok">Passkey added. Next time choose "Sign in with a passkey".</div>';
  };
}

async function loadMe() {
  // Fresh board M: who I am, what I can reach and the audit lists are asked at the same time (one wait on weak wifi,
  // not four). Only a first sign-in, not yet linked to a staff record, links first and asks again.
  const ask = () => Promise.all([
    q(sb.rpc('whoami')),
    q(sb.rpc('my_access_all')).catch(() => null),
    q(sb.from('form_templates').select('id, key, title, title_sr, restaurant_id').eq('kind', 'audit').eq('active', true).order('key')).catch(() => []),
    q(sb.rpc('audit_places')).catch(() => []),
  ]);
  let [who, rows, aud, places] = await ask();
  if (!who) { await sb.rpc('link_me'); [who, rows, aud, places] = await ask(); }
  me = who;
  // What this person can reach, per restaurant, from the access presets and any extra access.
  if (me) {
    // Another person on this device: forget the last one's restaurant, page and "come back to" link.
    const prev = localStorage.getItem('last_pid');
    if (prev && prev !== me.person_id) { for (const k of ['hub_r', 'hub_p']) localStorage.removeItem(k); if (sessionStorage.getItem('after_login_pid') && sessionStorage.getItem('after_login_pid') !== me.person_id) sessionStorage.removeItem('after_login'); sessionStorage.removeItem('landed'); }
    localStorage.setItem('last_pid', me.person_id);
    if (Array.isArray(rows)) { me.acc = {}; for (const x of rows) (me.acc[x.restaurant_id] ||= {})[x.area] = x.level; }
    // a restaurant past its last day stays for history, reports and last payroll, marked closed
    for (const r of me.restaurants || []) if (r.closed) r.name = `${r.name} (${trText('closed')})`;
    // HR phase 4: which restaurants have audit checklists (Bottega first).
    me.audits = me.strong || me.lead_department ? aud || [] : [];
    me.auditPlaces = (me.strong || me.lead_department) && Array.isArray(places) ? places : [];
  }
  // "This is my phone" belongs to the person who ticked it, not to the device.
  if (me && localStorage.getItem('my_phone') === '1' && !localStorage.getItem('my_phone_pid')) localStorage.setItem('my_phone_pid', me.person_id);
  if (me) dropForeignPush();
  return me;
}

function showNotOnList(email) {
  setChrome(false);
  view.innerHTML = `<div class="narrow"><p class="eyebrow">Team</p><h1>Not on the staff list yet</h1>
    <p>You signed in as <b>${esc(email)}</b>, but no staff record uses this email.
    Ask your manager to add it, then sign in again.</p><p style="margin-top:24px"><button class="link" id="out">Sign out</button></p></div>`;
  $('#out').onclick = signOut;
}

// ------------------------------------------------------------------ header, menu and home tiles
const ICON = {
  cal: '<svg viewBox="0 0 24 24"><rect x="3.5" y="5" width="17" height="15.5"/><path d="M3.5 10h17M8 3v4M16 3v4"/></svg>',
  leave: '<svg viewBox="0 0 24 24"><path d="M12 3v3M12 18v3M3 12h3M18 12h3M5.6 5.6l2.1 2.1M16.3 16.3l2.1 2.1M5.6 18.4l2.1-2.1M16.3 7.7l2.1-2.1"/><circle cx="12" cy="12" r="3.5"/></svg>',
  clock: '<svg viewBox="0 0 24 24"><circle cx="12" cy="12" r="8.5"/><path d="M12 7.5V12l3 2"/></svg>',
  doc: '<svg viewBox="0 0 24 24"><path d="M6 3h8l4 4v14H6z"/><path d="M14 3v4h4M9 12h6M9 16h6"/></svg>',
  grid: '<svg viewBox="0 0 24 24"><rect x="4" y="4" width="7" height="7"/><rect x="13" y="4" width="7" height="7"/><rect x="4" y="13" width="7" height="7"/><rect x="13" y="13" width="7" height="7"/></svg>',
  check: '<svg viewBox="0 0 24 24"><path d="M4 12.5l5 5L20 6.5"/></svg>',
  moon: '<svg viewBox="0 0 24 24"><path d="M19 14.5A7.5 7.5 0 0 1 9.5 5a7.5 7.5 0 1 0 9.5 9.5z"/></svg>',
  chart: '<svg viewBox="0 0 24 24"><path d="M4 20h16M7 16v-5M12 16V7M17 16v-8"/></svg>',
  people: '<svg viewBox="0 0 24 24"><circle cx="9" cy="8.5" r="3.3"/><path d="M3 20c.9-3.2 3.2-5 6-5s5.1 1.8 6 5"/><path d="M15.5 5.5a3.2 3.2 0 0 1 0 6.2M18 15.3c1.5.7 2.5 2.3 3 4.7"/></svg>',
  lock: LOCK_ICON,
  tasks: '<svg viewBox="0 0 24 24"><path d="M4 6.5l1.8 1.8L9 5M4 13l1.8 1.8L9 11.5M4 19.5l1.8 1.8L9 18M12 7h8M12 13.5h8M12 20h8"/></svg>',
  me: '<svg viewBox="0 0 24 24"><circle cx="12" cy="8" r="3.8"/><path d="M4.5 20.5c1-4 3.8-6 7.5-6s6.500 2 7.5 6"/></svg>',
  pay: '<svg viewBox="0 0 24 24"><rect x="3" y="6" width="18" height="12"/><circle cx="12" cy="12" r="2.800"/><path d="M6 9h1M17 15h1"/></svg>',
  more: '<svg viewBox="0 0 24 24"><rect x="4" y="4" width="6.500" height="6.500"/><rect x="13.500" y="4" width="6.500" height="6.500"/><rect x="4" y="13.500" width="6.500" height="6.500"/><rect x="13.500" y="13.500" width="6.500" height="6.500"/></svg>',
  gear: '<svg viewBox="0 0 24 24"><circle cx="12" cy="12" r="3"/><path d="M12 3v3M12 18v3M3 12h3M18 12h3M5.600 5.600l2.100 2.100M16.300 16.300l2.100 2.100M5.600 18.400l2.100-2.100M16.300 7.700l2.100-2.100"/></svg>',
};
// Simplify (22 Dec): at most four tabs per role; everything else is on the More page. One name per thing.
// Lafayette Group level: the pages group roles may open (used to know who has a group view at all).
const GROUP_MAIN = ['/g/today', '/cc', '/people'];
const groupPages = () => GROUP_MAIN.filter((h) => h === '/g/today' ? (isOwner() || !!me?.is_ceo || groupHrRestaurants().length > 0) : h === '/cc' ? reportRestaurants().length : groupHrRestaurants().length).map((h) => [h]);
let inGroup = false;
const isManagerUser = () => managedRestaurants().length > 0;
// Who is this, for the tabs: owners and the CEO; managers and GMs; group HR; everyone else (staff, shift and department leads).
const roleKind = () => (isOwner() || me?.is_ceo ? 'owner' : isManagerUser() ? 'mgr' : groupHrRestaurants().length ? 'hr' : reportRestaurants().length ? 'owner' : 'staff');
const groupKind = () => ['owner', 'hr'].includes(roleKind()) && isGroupUser();
const hasOwnShifts = () => !!me?.restaurant_id && !me.head_office;
// [hash, name, icon]
function mainPages() {
  const k = roleKind();
  if (k === 'mgr') return [['/', 'Today', 'check'], ['/rota', 'Rota', 'grid'], ['/tasks', 'Tasks', 'tasks'], ['/staff', 'Team', 'people']];
  if (k === 'hr') return [['/people', 'People', 'people'], ['/tasks', 'Tasks', 'tasks'], ['/hr/payroll', 'Payroll', 'pay'], ['/more', 'More', 'more']];
  if (k === 'owner') return [['/g/today', 'Today', 'check'], ['/cc', 'Reports', 'chart'], ['/tasks', 'Tasks', 'tasks'], ['/people', 'People', 'people']]
    .filter(([h]) => h === '/g/today' ? groupPages().some(([x]) => x === h) : h === '/cc' ? reportRestaurants().length : h === '/people' ? groupHrRestaurants().length : true);
  return [['/', 'Today', 'check'], hasOwnShifts() ? ['/team', 'My rota', 'cal'] : null, ['/tasks', 'Tasks', 'tasks'], me?.person_id ? ['/me', 'Me', 'me'] : null].filter(Boolean);
}
const homePath = () => mainPages()[0]?.[0] || '/';
// Restaurants whose people you can open: the ones you manage, and every one where you are HR.
// All HR data lives at group level now; restaurants keep only the Team page (PINs and clock times).
const peopleRestaurants = () => groupHrRestaurants();
const isHeadOffice = (rid) => (me?.restaurants || []).some((r) => r.id === rid && r.kind === 'head_office');
// Pages that live under one of the tabs, so the right tab stays lit (anything else lights nothing: it came from More).
const SECTION_OF = { '/letter': '/me', '/security': '/me', '/privacy': '/me', '/myhours': '/me', '/leave': '/me', '/person': '/people', '/hr/pay': '/hr/payroll', '/hr/payslips': '/hr/payroll', '/signoff': '/tasks', '/extra': '/tasks', '/survey': '/tasks', '/borrow': '/tasks', '/form': '/tasks', '/cc/labour': '/cc', '/cc/cash': '/cc', '/cc/audits': '/cc', '/cc/forecast': '/cc', '/cc/team': '/cc', '/cc/rank': '/cc', '/cc/payroll': '/cc', '/weekhours': '/end' };

function setChrome(signedIn) {
  $('#more-btn').hidden = !signedIn;
  $('#tabs').hidden = !signedIn;
  document.body.classList.toggle('has-tabs', signedIn);
  if (!signedIn) { const p = $('#pickbar'); if (p) { p.hidden = true; p.innerHTML = ''; delete p.dataset.opts; } }
}
function renderNav(path) {
  setChrome(true);
  const main = mainPages();
  const here = SECTION_OF[path] && main.some(([h]) => h === SECTION_OF[path]) ? SECTION_OF[path] : path;
  $('#tabs').innerHTML = main.map(([h, t, ic]) =>
    `<a href="#${h}" class="${here === h ? 'on' : ''}" ${here === h ? 'aria-current="page"' : ''}>${ICON[ic]}<span>${t}</span></a>`).join('');
  // Every role gets the More button in the header; group HR has More as a tab instead.
  const mb = $('#more-btn');
  mb.hidden = main.some(([h]) => h === '/more');
  mb.classList.toggle('on', path === '/more');
  $('header.top .logo')?.setAttribute('href', '#' + homePath());
  renderPicker();
}
// The restaurant picker at the top filters the same tabs (owners, CEO and group HR: "All restaurants" or one;
// people who work in more than one restaurant: which one). The logo always goes home: there is no other frame.
const pickerRests = () => (me.restaurants || []).filter((r) => !r.closed && (groupKind() ? true : r.kind !== 'head_office'));
const pickedRest = () => (me.restaurants || []).find((r) => r.id === localStorage.getItem('hub_r') && !r.closed) || null;
// Board r19: the picker is the one source of the restaurant. An address that names one (a task or a link) sets it.
function syncPick(want) {
  if (want === 'all') { if (groupKind()) localStorage.setItem('hub_r', 'all'); return; }
  const r = pickerRests().find((x) => x.id === want);
  if (!r) return;
  if (groupKind()) localStorage.setItem('hub_r', r.id);
  if (r.kind !== 'head_office') localStorage.setItem('restaurant', r.code);
}
// The picker at the top already offers each of these: the page needs no selector of its own.
const pickerCovers = (ids) => { const top = pickerRests(); return top.length > 1 && ids.every((id) => top.some((r) => r.id === id)); };
// A page for one restaurant. With "All restaurants" picked (or one this page does not have) it says so and asks:
// null. Otherwise the restaurant the address or the picker names (undefined: the page's own default).
function oneRestaurant(places, want, title, el = view) {
  if (places.some((p) => p.id === want)) return want;
  if (!groupKind()) return want || undefined;
  const top = pickedRest()?.id;
  if (places.some((p) => p.id === top)) return top;
  if (places.length < 2) return places[0]?.id;
  el.innerHTML = `${el === view ? `<h1>${esc(trText(title))}</h1>` : ''}<p class="notice">${esc(trText('This page is for one restaurant. Pick one.'))}</p>
    <div class="row pickone">${places.map((p) => `<button type="button" data-one="${esc(p.id)}" data-raw>${esc(p.name)}</button>`).join('')}</div>`;
  el.querySelectorAll('[data-one]').forEach((b) => { b.onclick = () => { syncPick(b.dataset.one); render(); }; });
  return null;
}
// A restaurant choice inside a page: a filter (never a second row of tabs), and left out when the picker at the top
// already names one of these.
function placePick(places, rid, href) {
  if (places.length < 2) return places.length ? `<p class="muted" data-raw>${esc(places[0][1])}</p>` : '';
  const covered = pickerCovers(places.map(([id]) => id)) && (!groupKind() || pickedRest()?.id === rid);
  return covered ? `<p class="muted" data-raw>${esc(places.find(([id]) => id === rid)?.[1] || '')}</p>`
    : `<div class="placesel noprint"><select data-places aria-label="${esc(trText('Restaurant'))}">${places.map(([id, n]) => `<option value="${esc(href(id))}"${id === rid ? ' selected' : ''} data-raw>${esc(n)}</option>`).join('')}</select></div>`;
}
document.addEventListener('change', (e) => { if (e.target.matches?.('select[data-places]')) go(e.target.value); });
function renderPicker() {
  const bar = $('#pickbar'); if (!bar || !me) return;
  const list = pickerRests();
  if (list.length < 2) { bar.hidden = true; bar.innerHTML = ''; delete bar.dataset.opts; return; }
  const group = groupKind();
  const opts = (group ? `<option value="all">${esc(trText('All restaurants'))}</option>` : '') + list.map((r) => `<option value="${r.id}" data-raw>${esc(r.name)}</option>`).join('');
  bar.hidden = false;
  if (bar.dataset.opts !== opts) { bar.dataset.opts = opts; bar.innerHTML = `<label for="rpick">${esc(trText('Restaurant'))}</label><select id="rpick">${opts}</select>`; }
  const sel = bar.querySelector('select');
  sel.value = group ? (list.some((r) => r.id === localStorage.getItem('hub_r')) ? localStorage.getItem('hub_r') : 'all') : currentRestaurant()?.id;
  const was = sel.value;
  sel.onchange = () => {
    // Ask about unsaved typing before anything is written: on Cancel the picker keeps naming the page on screen.
    if (leaveGuard?.('nav') && !confirm(trText('Leave the page? What you typed is not saved yet.'))) { sel.value = was; return; }
    leaveGuard = null;
    const r = list.find((x) => x.id === sel.value);
    if (group) localStorage.setItem('hub_r', r ? r.id : 'all');
    if (r && r.kind !== 'head_office') localStorage.setItem('restaurant', r.code);
    // the address may name another restaurant: the picker wins
    const { path, params } = route();
    params.delete('r');
    const qs = params.toString();
    const next = `#${path}${qs ? '?' + qs : ''}`;
    if (location.hash === next || (!location.hash && next === '#/')) render(); else location.hash = next;
  };
}

// ------------------------------------------------------------------ More: everything that is not a tab, grouped by job
// Only what this role can open. Tile names are the page headings.
function moreGroups() {
  const k = roleKind(), mgr = isManagerUser(), hr = groupHrRestaurants().length > 0, hrView = hrViewRestaurants().length > 0;
  const rc = currentRestaurant(), rq = rc && !groupKind() ? `?r=${rc.id}` : '';
  const tabs = new Set(mainPages().map(([h]) => h));
  const t = (h, name, icon, desc) => ({ h, name, icon, desc });
  const g = (name, list) => [name, list.filter(Boolean).filter((x) => !tabs.has(x.h.split('?')[0]))];
  const strong = !!me.strong;
  const staffHere = !me.head_office && (mgr || !!me.restaurant_id);
  return [
    g('Service', [
      k !== 'staff' && !tabs.has('/') && hasOwnShifts() ? t('/', 'My shift', 'clock', 'Your shift and clock in') : null,
      mgr || hrView ? t('/rota', 'Rota', 'grid', mgr ? 'Plan the week, notes for the team, days off' : "Look at any restaurant's rota (view only)") : null,
      mgr && k !== 'mgr' ? t('/staff', 'Team', 'people', 'Help with PINs and clock times') : null,
      hasOwnShifts() && k !== 'staff' ? t('/team', 'My rota', 'cal', 'Your shifts and who works when') : null,
      me.lead_department ? t('/lead', 'My department', 'grid', 'Plan the rota and confirm clocked hours') : null,
      mgr ? t('/requests', 'Days off requests', 'leave', 'Approve requests and record sickness') : null,
      mgr ? t('/borrow', 'Cover asked by other restaurants', 'people', 'Lend someone for a shift') : null,
      staffHere ? t('/issues', 'Incidents and repairs', 'doc', 'Report something broken or an accident') : (hr || k === 'owner' ? t('/issues', 'Incidents and repairs', 'doc', 'Report something broken or an accident') : null),
    ]),
    g('Close the day', [
      mgr || hrView ? t('/end', 'End of day', 'moon', mgr ? 'Takings, cash and confirming hours' : 'Takings and hours, view only') : null,
      managedRestaurants().length ? t('/weekhours', 'Hours for the week', 'clock', 'Confirm a week of hours') : null,
      isOwner() ? t('/handhours', 'Hours typed by hand', 'clock', 'Every hour typed or changed by hand') : null,
    ]),
    g('People', [
      hr ? t('/people', 'People', 'people', 'Contracts, pay, documents and checks') : null,
      hr && !ccRestaurants().length ? t('/cc/team', 'Headcount and turnover', 'chart', 'Who started, who left, sickness and no-shows') : null,
      hr ? t('/hr/leave', 'Leave and absence', 'leave', 'Open requests and days used') : null,
      hr ? t('/hr/checks', 'Contracts and checks', 'check', 'Contracts, probation and certificates') : null,
      hr ? t('/hr/forms', 'Manager feedback', 'doc', 'Starter checks and monthly feedback') : null,
      canSurvey() ? t('/hr/surveys', 'Staff surveys', 'doc', 'Anonymous surveys') : null,
      (mgr && isHrOf(rc?.id)) || hr ? t(`/doc-dates${rq}`, 'Documents: valid until', 'doc', 'Expiry dates of papers') : null,
    ]),
    g('Money and reports', [
      ccRestaurants().length ? t('/cc', 'Reports', 'chart', 'Sales, labour, cash and audits') : null,
      hr ? t('/hr/payroll', 'Payroll', 'pay', 'Month payroll, pay items and payslips') : null,
      ccRestaurants().length || hr ? t('/exports', 'Exports', 'doc', 'All the files to download') : null,
    ]),
    g('Food safety', [
      staffHere ? t('/checklists', 'Checklists', 'check', 'Opening and closing checks') : null,
      auditRestaurants().length ? t('/audits', 'Audits', 'check', 'Audits and corrective actions') : null,
      hr ? t('/audit-templates', 'Audit templates', 'doc', 'The questions of each audit') : null,
      inspectRestaurants().length ? t(`/inspect${rq}`, 'Labour inspection', 'lock', 'Who is here today and their papers, for an inspector') : null,
    ]),
    g('Settings', [
      isHrOf(rc?.id) || hr ? t('/settings', 'Settings', 'gear', hr ? 'Restaurant, group, law and access' : 'Restaurant settings') : null,
    ]),
    g('Me', [
      me.person_id ? t('/me', 'Me', 'me', 'Hours, days off, payslips and your details') : null,
      staffHere && me.restaurant_id && !me.head_office ? t('/myhours', 'My hours', 'clock', 'What you clocked and what is paid') : null,
      me.restaurant_id && !me.head_office ? t('/leave', 'Days off', 'leave', 'Ask for time off, see what is left') : null,
      strong ? t('/security', 'Sign-in and security', 'lock', 'Password, 2-step sign-in and devices') : null,
      t('/privacy', 'Your data', 'doc', 'What we keep about you and why'),
    ]),
  ].filter(([, list]) => list.length);
}
function showMore() {
  view.className = '';
  view.innerHTML = `<h1>${trText('More')}</h1>${moreGroups().map(([name, list]) => `<section><h2>${trText(name)}</h2><div class="tiles small">${list.map((x) =>
    `<a class="tile" href="#${x.h}"><span class="ic">${ICON[x.icon]}</span><span class="t"><b>${trText(x.name)}</b><span>${trText(x.desc)}</span></span></a>`).join('')}</div></section>`).join('')}
    <p style="margin-top:28px"><span data-raw>${esc(me.full_name)}</span> · <button type="button" class="link" id="d-signout">${trText('Sign out')}</button></p>`;
  $('#d-signout').onclick = () => signOut();
}

// ------------------------------------------------------------------ times typed as 24-hour hh:mm
// Phones show the browser's own time picker in 12-hour form for English; restaurants here use 24-hour time.
const timeField = (attrs, v = '', cls = '') => `<input type="text" inputmode="numeric" autocomplete="off" maxlength="5" placeholder="hh:mm" class="tm ${cls}" value="${esc(v)}" ${attrs}>`;
function normTime(raw) {
  const t = String(raw || '').trim().replace(/[.,h ]/g, ':');
  if (!t) return '';
  let h, m;
  if (t.includes(':')) [h, m] = t.split(':');
  else if (t.length <= 2) { h = t; m = '0'; }
  else { h = t.slice(0, t.length - 2); m = t.slice(-2); }
  h = Number(h); m = Number(m || 0);
  if (!Number.isInteger(h) || !Number.isInteger(m) || h < 0 || h > 24 || m < 0 || m > 59 || (h === 24 && m)) return null;
  return `${pad(h % 24)}:${pad(m)}`;
}
const timeOf = (el, what = 'time') => {
  const v = normTime(el.value);
  if (v === null) { el.focus(); throw new Error(trText('"{x}" is not a time. Use 24-hour time, e.g. 16:30.').replace('{x}', el.value)); }
  return v;
};
document.addEventListener('focusout', (e) => {
  if (!e.target.matches?.('input.tm')) return;
  const v = normTime(e.target.value);
  if (v) { e.target.dataset.h24 = /^\s*24/.test(e.target.value) ? '1' : ''; e.target.value = v; }
  e.target.classList.toggle('bad-input', v === null);
});

// ------------------------------------------------------------------ clock in and out
const timeBG = (iso) => new Date(iso).toLocaleTimeString('en-GB', { hour: '2-digit', minute: '2-digit', timeZone: 'Europe/Belgrade' });
const toLocalInput = (iso) => new Date(iso).toLocaleString('sv-SE', { timeZone: 'Europe/Belgrade' }).replace(' ', 'T').slice(0, 16);
const isoBG = (iso) => toLocalInput(iso).slice(0, 10);
function getPosition() {
  return new Promise((resolve, reject) => {
    if (!navigator.geolocation) { reject(new Error('This phone cannot share its location. Ask your manager.')); return; }
    navigator.geolocation.getCurrentPosition(resolve, (err) => {
      reject(new Error(err.code === 1
        ? 'Location is blocked. Allow location for this site in your phone settings (Safari: aA › Website Settings › Location; Chrome: the lock icon › Permissions), then try again.'
        : 'Your phone could not find its location. Step near a window or the entrance and try again.'));
    }, { enableHighAccuracy: true, timeout: 20000, maximumAge: 0 });
  });
}

// The clock button, as it sits on the Today page.
function clockHtml(st, rid) {
  const places = st.restaurants || [];
  if (!places.length) return '';
  const open = st.open;
  const place = places.find((r) => r.id === (open?.restaurant_id || rid)) || places[0];
  const picker = !open && places.length > 1
    ? `<label for="c-r">Restaurant</label><select id="c-r">${places.map((r) => `<option value="${r.id}" ${r.id === place.id ? 'selected' : ''}>${esc(r.name)}</option>`).join('')}</select>` : '';
  const btn = place.located || place.anywhere
    ? `<button class="primary clockbtn ${open ? 'out' : ''}" id="c-go">${open ? 'Clock out' : 'Clock in'}</button>`
    : `<p class="muted">Clocking in opens once your GM sets the restaurant's location.</p>`;
  const status = open ? `<p class="clockstate"><span class="dot"></span>Clocked in since <b>${timeBG(open.in_at)}</b></p>`
    : st.today.length ? `<p class="clockstate muted">Today: ${st.today.map((t) => `${timeBG(t.in_at)}–${t.out_at ? timeBG(t.out_at) : 'now'}`).join(', ')}</p>` : '';
  // fresh board A: a clock-in left open (over 16 h, or over 10 h and still open) can be closed by the person, saying when they left
  const left = st.stale || (open && Date.now() - new Date(open.in_at).getTime() > 10 * 36e5 ? open : null);
  const leftMax = nowBG().replace(' ', 'T').slice(0, 16);
  const forgot = left ? `<div class="notice forgotout"><b>${trText('Did you forget to clock out?')}</b>
    <p style="margin:4px 0 8px">${trText('You clocked in at {r} on {d} at {t}.').replace('{r}', esc(left.restaurant || '')).replace('{d}', dayLabel(isoBG(left.in_at))).replace('{t}', timeBG(left.in_at))} ${trText('Tell us when you left. Your manager checks it.')}</p>
    <label for="c-left">${trText('When did you leave?')}</label><input type="datetime-local" id="c-left" data-entry="${left.id}" min="${toLocalInput(left.in_at)}" max="${leftMax}" value="${toLocalInput(new Date(Math.min(Date.now(), new Date(left.in_at).getTime() + 8 * 36e5)).toISOString())}">
    <div class="row end" style="margin-top:8px"><button type="button" class="primary" id="c-forgot">${trText('Save the time I left')}</button></div>
    <p class="error" id="c-fmsg" role="alert"></p></div>` : '';
  const photoNote = !open && place.photo ? `<p class="fine">${trText('This restaurant asks for a photo of you at clock-in. Your camera opens when you tap Clock in.')}</p><input type="file" id="c-photo" accept="image/*" capture="user" hidden>` : '';
  return `<div class="clock">${forgot}${status}${picker}${btn}${photoNote}<p class="error" id="c-msg" role="alert"></p>
    <p class="fine">${place.anywhere && !open ? 'Test mode: clocking works from anywhere. ' : !open ? `Works within ${place.radius} m of ${esc(place.name)}. ` : ''}Only your distance is kept, never where you are. The time comes from our server.</p></div>`;
}
function bindClock(st) {
  const places = st.restaurants || [];
  if ($('#c-forgot')) $('#c-forgot').onclick = async (e) => {
    const inp = $('#c-left'); e.target.disabled = true; $('#c-fmsg').textContent = '';
    try {
      if (!inp.value) throw new Error(trText('When did you leave?'));
      await q(sb.rpc('forgot_clock_out', { entry: inp.dataset.entry, out_local: `${inp.value.slice(0, 16)}:00` }));
      sessionStorage.setItem('flash', trText('Saved. Your manager checks the time and confirms the hours.')); render();
    } catch (err) { $('#c-fmsg').textContent = plainError(err); e.target.disabled = false; }
  };
  const b = $('#c-go'); if (!b) return;
  const open = st.open;
  let photo = null;
  const askPhoto = () => new Promise((resolve, reject) => {
    const inp = $('#c-photo') || Object.assign(document.createElement('input'), { type: 'file', accept: 'image/*', capture: 'user' });
    inp.value = '';
    let done = false;
    const no = () => { if (!done) { done = true; reject(new Error(trText('Take a photo to clock in.'))); } };
    inp.onchange = () => { if (done) return; done = true; inp.files[0] ? resolve(inp.files[0]) : no(); };
    // R: the camera closed without a photo. Browsers that know "cancel" say so; others only give the page focus back.
    inp.oncancel = no;
    window.addEventListener('focus', () => setTimeout(() => { if (!inp.files?.length) no(); }, 1500), { once: true });
    inp.click();
  });
  const uploadClockPhoto = async (rid, file) => {
    if (file.size > 25e6) throw new Error('That photo is too large. Take it again with the camera.');
    const blob = await shrinkImage(file, 800).catch(() => { throw new Error('This file is not a photo the app can read. Take the photo with the camera.'); });
    const path = `${rid}/${me.person_id}/${Date.now()}.jpg`;
    const { error } = await sb.storage.from('clock-photos').upload(path, blob, { upsert: false, contentType: 'image/jpeg' });
    if (error) throw new Error(`${trText('The photo could not be saved')}: ${error.message}`);
    return path;
  };
  b.onclick = async () => {
    const rid = open?.restaurant_id || $('#c-r')?.value || (places.find((r) => r.id === currentRestaurant()?.id) || places.find((r) => r.id === me.restaurant_id) || places[0]).id;
    const place = places.find((r) => r.id === rid) || places[0];
    const mins = open ? Math.max(0, Math.floor((Date.now() - new Date(open.in_at).getTime()) / 6e4)) : null;
    if (open && mins < 10 && !await askShortOut(mins)) return;
    b.disabled = true; $('#c-msg').textContent = '';
    try {
      // fresh board Q5: someone lent to a restaurant with clock-in photos reads its photo notice once first
      if (!open && place.photo && !photo && await q(sb.rpc('photo_notice_needed', { rid })).catch(() => false)) {
        const ok = await new Promise((resolve) => {
          sheet.innerHTML = `<div class="card" role="dialog" aria-modal="true"><h2 style="margin-top:0">${trText('Clock-in photos here')}</h2>
            <p>${trText('This restaurant takes a photo when you clock in, to show it was you. Only its managers and group HR see it, and it is deleted after 90 days.')}</p>
            <div class="row"><button type="button" class="primary" id="pn-ok">${trText('I understand')}</button><button type="button" id="pn-no">${trText('Cancel')}</button></div></div>`;
          sheet.hidden = false;
          $('#pn-ok').onclick = () => { sheet.hidden = true; resolve(true); }; $('#pn-no').onclick = () => { sheet.hidden = true; resolve(false); };
        });
        if (!ok) { b.disabled = false; b.textContent = 'Clock in'; return; }
        await q(sb.rpc('confirm_photo_notice', { rid }));
      }
      if (!open && place.photo && !photo) { b.textContent = trText('Taking the photo…'); photo = await uploadClockPhoto(rid, await askPhoto()); }
      b.textContent = 'Checking your location…';
      let c = { latitude: null, longitude: null, accuracy: null };
      try { c = (await getPosition()).coords; } catch (geoErr) { if (!place.anywhere) throw geoErr; }
      let r = await q(sb.rpc('clock', { rid, act: open ? 'out' : 'in', lat: c.latitude, lng: c.longitude, acc: c.accuracy, ...(photo ? { photo } : {}) }));
      if (r.status === 'photo_needed') {   // the GM switched photos on since the page loaded
        photo = await uploadClockPhoto(rid, await askPhoto());
        r = await q(sb.rpc('clock', { rid, act: 'in', lat: c.latitude, lng: c.longitude, acc: c.accuracy, photo }));
      }
      const msg = {
        too_far: `You are about ${r.distance_m} m away. Clocking works within ${r.radius_m} m of the restaurant.`,
        weak_signal: `Your location is too rough right now (about ${r.accuracy_m} m). Step near a window or the entrance and try again.`,
        already_in: `You are already clocked in since ${r.in_at ? timeBG(r.in_at) : 'earlier'}.`,
        not_in: 'You are not clocked in.',
      }[r.status];
      if (r.status === 'already_in' || r.status === 'not_in') { sessionStorage.setItem('flash', msg); render(); return; }
      if (msg) throw new Error(msg);
      sessionStorage.setItem('flash', r.status === 'in' ? `Clocked in at ${timeBG(r.at)}. Have a good shift.` : `Clocked out at ${timeBG(r.at)}: ${r.hours} hours. Your manager will confirm them.`);
      render();
    } catch (err) { $('#c-msg').textContent = plainError(err); b.disabled = false; b.textContent = open ? 'Clock out' : 'Clock in'; }
  };
}

// Package T: a clock-out right after a clock-in is usually a slip of the finger, so it is asked first.
const askShortOut = (mins) => new Promise((resolve) => {
  sheet.innerHTML = `<div class="card" role="dialog" aria-modal="true"><h2 style="margin-top:0">${trText(mins === 1 ? 'Clock out after 1 minute?' : 'Clock out after {n} minutes?').replace('{n}', mins)}</h2>
    <div class="row end" style="margin-top:16px"><button type="button" id="so-no">${trText('Cancel')}</button><button type="button" class="primary" id="so-ok">${trText('Clock out')}</button></div></div>`;
  sheet.hidden = false;
  const end = (v) => { sheet.hidden = true; sheet.innerHTML = ''; sheet.onclick = null; resolve(v); };
  $('#so-ok', sheet).onclick = () => end(true); $('#so-no', sheet).onclick = () => end(false);
  sheet.onclick = (e) => { if (e.target === sheet) end(false); };
  $('#so-no', sheet).focus();
});
const shortClock = (h) => !!(h.clock_in && h.clock_out && !h.no_show && tsMs(h.clock_out) - tsMs(h.clock_in) < 10 * 6e4);
// Original against amended: the clocked times, shown only when what is paid differs from them.
const clockedNote = (h, cin = h.clock_in, cout = h.clock_out) => (!h.no_show && cin && cout && (hhmm(cin) !== hhmm(h.start_at) || hhmm(cout) !== hhmm(h.end_at))
  ? `${trText('Clocked')} ${hhmm(cin)}–${hhmm(cout)}` : '');

// ------------------------------------------------------------------ requests: one way to decide, used on Today, Rota and Requests
async function decideRequest(id, patch) {
  const done = await q(sb.from('requests').update({ ...patch, decided_by: me.person_id, decided_at: new Date().toISOString() }).eq('id', id).eq('status', 'pending').select('id'));
  if (!done.length) throw new Error('This request was already decided or cancelled. Refresh to see it.');
}
function askDecline(done) {
  sheet.innerHTML = `<form class="card" role="dialog" aria-modal="true" aria-label="Decline request"><h2 style="margin-top:0">Decline request</h2>
    <label for="why">Reason the person will see</label><input id="why" required maxlength="200">
    <p class="error" id="why-m" role="alert"></p>
    <div class="row end" style="margin-top:16px"><button class="link" type="button" id="no">Back</button><button class="primary" type="submit">Decline</button></div></form>`;
  sheet.hidden = false; $('#why', sheet).focus();
  const close = () => { sheet.hidden = true; sheet.innerHTML = ''; };
  $('#no', sheet).onclick = close;
  sheet.onclick = (e) => { if (e.target === sheet) close(); };
  $('form', sheet).onsubmit = async (e) => {
    e.preventDefault(); const why = $('#why', sheet).value.trim(); if (!why) return;
    const sb2 = $('button[type=submit]', sheet); sb2.disabled = true;
    try { await done(why); close(); } catch (err) { $('#why-m', sheet).textContent = plainError(err); sb2.disabled = false; }
  };
}
// Approve / Decline buttons inside `root`, wired to the database; `after` runs once a decision is saved.
function bindDecisions(root, after) {
  root.querySelectorAll('[data-ok]').forEach((b) => { b.onclick = async (e) => {
    e.stopPropagation(); b.disabled = true;
    try { await decideRequest(b.dataset.ok, { status: 'approved' }); sessionStorage.setItem('flash', 'Approved. The person can see it now.'); after(); } catch (err) { fail(err); b.disabled = false; }
  }; });
  root.querySelectorAll('[data-dec]').forEach((b) => { b.onclick = (e) => {
    e.stopPropagation();
    askDecline(async (why) => { await decideRequest(b.dataset.dec, { status: 'declined', decline_reason: why }); sessionStorage.setItem('flash', 'Declined. The person sees your reason.'); after(); });
  }; });
}
// Annual leave decided less than 15 days before it starts (Art. 75): said on the card where the decision is made (fresh board B).
const lateLeave = (r) => { if (r.kind !== 'annual_leave' || (r.status && r.status !== 'pending')) return ''; const n = Math.round((parseYmd(r.start_date) - parseYmd(businessDay())) / 864e5);
  return n < 15 ? `<span class="pill pending">${trText('Starts in {n} days: the law wants the decision 15 days before. Approve only if the person asked for these dates.').replace('{n}', Math.max(n, 0))}</span>` : ''; };
// Why paid leave is asked, said where it is decided (round 13): the law gives it, so it is not declined blind.
const WHY_CARD = { 'Your wedding': 'Wedding', 'Birth of your child': 'Birth of their child' };
const leaveWhy = (r) => (r.kind === 'paid_leave' && r.reason && r.reason !== '-'
  ? `<span class="leavewhy">${trText('Reason')}: <span data-raw style="display:inline">${esc(srLang() ? reasonTxt(r.reason) : WHY_CARD[r.reason] || r.reason)}</span>${/^Religious holiday/.test(r.reason) ? ` · ${trText('Paid holiday by law')}` : ''}</span>` : '');
const requestCard = (r, name, extra = '', readOnly = false) => `<div class="card item req">
  <div class="t"><b>${esc(name)}</b><span>${REQ_LABEL[r.kind]} · ${range(r)}</span>${leaveWhy(r)}${extra || r.note ? `<span class="muted">${extra}${r.note ? esc(r.note) : ''}</span>` : ''}${readOnly ? '' : lateLeave(r)}</div>
  <div class="row">${readOnly ? `<a class="btn golink" href="#/tasks?f=requests">${trText('Decide in Tasks')} ›</a>` : `<button data-dec="${r.id}">Decline</button>${r.kind === 'swap' && !r.swap_agreed_at ? '<span class="pill pending">Colleague has not agreed</span>' : `<button class="primary" data-ok="${r.id}">Approve</button>`}`}</div></div>`;

// Owners and group HR who also work shifts: their own clock-in and shifts, nothing about a restaurant.
async function showMyShift() {
  const [mine, st] = await Promise.all([myShifts(), q(sb.rpc('clock_status')).catch((e) => { console.error(e); return 'failed'; })]);
  view.innerHTML = `<h1>${trText('My shift')}</h1><div class="card todaycard"><div class="big">${mine.todayText}</div>${mine.notesFor(businessDay())}
    ${st === 'failed' ? `<p class="error" role="alert">${trText('Clock-in is not available right now.')} <button type="button" class="link" id="clk-retry">${trText('Try again')}</button></p>` : clockHtml(st, currentRestaurant()?.id || me.restaurant_id)}</div>
    <h2>${trText('Coming up')}</h2>${mine.upcoming}${myHoursLink()}`;
  if (st === 'failed') $('#clk-retry').onclick = () => render(); else bindClock(st);
}

// ------------------------------------------------------------------ Today: the home page for everyone
async function showToday() {
  view.className = 'narrowpage';
  if (groupKind()) return showMyShift();
  const t = businessDay();
  const managed = managedRestaurants();
  const hrOnly = !managed.length && hrRestaurants().length > 0;   // Group HR without a manager role
  const hasShifts = !!me.restaurant_id && !me.head_office;   // head office: no clock-in, rota or hours
  const where = currentRestaurant()?.name || (managed.length > 1 ? trText('All restaurants') : managed[0]?.name || '');
  const dateLine = parseYmd(t).toLocaleDateString('en-GB', { weekday: 'long', day: 'numeric', month: 'long' });

  itemsFailed = null;
  const [mine, todo, st, glance, news, borrowAsks, own] = await Promise.all([
    hasShifts ? myShifts() : null,
    managed.length ? managerTodo(managed) : hrOnly ? managerTodo(hrRestaurants(), true) : null,
    hasShifts ? q(sb.rpc('clock_status')).catch((e) => { console.error(e); return 'failed'; }) : null,
    managed.length ? managerGlance(managed).catch((e) => { console.error(e); return { html: '', late: '' }; }) : { html: '', late: '' },
    me.person_id ? q(sb.from('notifications').select('id, title_en, body_en, title_sr, body_sr, url, created_at').eq('person_id', me.person_id)
      .is('read_at', null).order('created_at', { ascending: false }).limit(8)).catch(() => []) : [],
    managed.length ? q(sb.rpc('borrow_inbox')).then((x) => x || []).catch(() => []) : [],
    myItems(managed.length ? ['signoff', 'checklist'] : []),
  ]);
  const todoItems = todo ? todo.items.concat(borrowItems(borrowAsks).map((x) => ({ ...x, ctx: true })), glance.opsItems || [], own) : own;
  const todoHtml = topTasks(todoItems);
  // Notifications: offered once on Today (with the iPhone steps), not buried on the Me page.
  const pushOffer = me.person_id && 'Notification' in window && Notification.permission === 'default' && !localStorage.getItem('push_offer_seen')
    ? `<div class="card pushoffer"><b>${trText('Get a message when the rota is out or a shift changes')}</b>
      <p class="muted" style="margin:6px 0 10px">${/iPhone|iPad/.test(navigator.userAgent) && !navigator.standalone ? trText('On iPhone: tap Share, then Add to Home Screen. Open the app from there and tap Turn on.') : trText('One tap. You can turn it off on the Me page.')}</p>
      <div class="row"><button type="button" class="link" id="po-no">${trText('Not now')}</button><a class="btn primary" href="#/me" id="po-yes">${trText('Turn on')}</a></div></div>` : '';
  // New for you: rota published, shift changed, request decided, swap asked. Already in both languages.
  const newsHtml = newsSection(news);

  const todayCard = mine ? `<div class="card todaycard">
      <p class="eyebrow" style="margin:0 0 6px">Today</p>
      <div class="big">${mine.todayText}</div>
      ${mine.notesFor(t)}
      ${st === 'failed' ? '<p class="error" role="alert">Clock-in is not available right now. <button type="button" class="link" id="clk-retry">Try again</button></p>' : st ? clockHtml(st, currentRestaurant()?.id || me.restaurant_id) : ''}
    </div>` : '';

  const audMine = !managed.length && me.person_id ? await auditMine() : { html: '', list: [] };
  const hello = `<p class="eyebrow">${esc(where || 'HR')} · ${dateLine}</p><h1>Hello, <span data-raw>${esc(me.full_name.split(' ')[0])}</span></h1>`;
  if (!managed.length) {
    // Shift lead (a tick on a team member): the whole day, clock people out, mark no-shows. No pay, no confirming.
    const leadRid = !hrOnly && me.restaurant_id && me.shift_lead ? me.restaurant_id : null;
    const lead = leadRid ? await shiftLeadCard(leadRid).catch((e) => { console.error(e); return ''; }) : '';
    const onDuty = leadRid && st && st !== 'failed' && st.open;
    view.innerHTML = `${hello}
      ${todayCard}
      ${audMine.html}
      ${todoHtml}
      ${onDuty ? `<a class="card item linkcard" href="#/inspect?r=${leadRid}"><div class="t"><b>${trText('Labour inspection')}</b><span class="muted">${trText('Who is here today and their papers, for an inspector')}</span></div><span class="chev">›</span></a>` : ''}
      ${lead}
      ${newsHtml}
      ${pushOffer}
      ${mine ? '' : me.head_office ? `<div class="notice">${trText('You are recorded at head office: there is no clock-in, rota, leave or pay here.')}</div>`
      : '<div class="notice">Your profile is not linked to a restaurant yet. Ask HR to add you to one.</div>'}`;
  } else {
    // End of day is the big button at closing time (from 15:00 until the trading day ends at 06:00)
    const h = Number(nowBG().slice(11, 13)), closing = h >= 15 || h < 6;
    view.innerHTML = `${hello}
      <div class="row todaybtns"><a class="btn ${closing ? 'primary big' : ''}" href="#/end">${trText('End of day')}</a>
        ${isOwner() || me.is_ceo ? '' : `<a class="btn" href="#/requests?absent=sick">${trText('Record sickness')}</a>`}</div>
      ${glance.late}
      ${todoHtml}
      ${newsHtml}
      ${glance.html}
      ${todayCard ? `<details class="more myshift"${(st && st !== 'failed' && (st.open || st.stale)) || mine?.todayText.includes('class="shift"') ? ' open' : ''}><summary>${trText('My shift')}</summary>${todayCard}${myHoursLink()}</details>` : ''}`;
  }
  bindDecisions(view, () => render());
  bindWaiting();
  if (st === 'failed') $('#clk-retry').onclick = () => render(); else if (st) bindClock(st);
  bindShiftLead();
  wireNews();
  bindSwapAnswers(view);
  if ($('#aud-mine')) bindActions($('#aud-mine'), audMine.list);
  if ($('#po-no')) $('#po-no').onclick = () => { localStorage.setItem('push_offer_seen', '1'); $('.pushoffer')?.remove(); };
  if ($('#po-yes')) $('#po-yes').onclick = () => { localStorage.setItem('push_offer_seen', '1'); sessionStorage.setItem('push_now', '1'); };
}

// The person's own two weeks, as text for Today.
async function myShifts(swap = false) {
  const t = businessDay(), start = monday(t), end = addDays(t, 13);
  // home restaurant and the one picked now (someone covering sees that restaurant's week and notes too)
  const here = currentRestaurant()?.id;
  const myRids = [...new Set([me.restaurant_id, here].filter(Boolean))];
  const [shifts, weeks, dayNotes, dept, left] = await Promise.all([
    q(sb.from('shifts').select('restaurant_id, work_date, kind, start_at, end_at, break_min, note').eq('person_id', me.person_id).gte('work_date', start).lte('work_date', end).order('work_date')),
    q(sb.from('rota_weeks').select('restaurant_id, week_start, status').in('restaurant_id', myRids).gte('week_start', start).lte('week_start', end)),
    q(sb.from('rota_notes').select('restaurant_id, day, kind, title, detail, department_id').in('restaurant_id', myRids).gte('day', start).lte('day', end).order('created_at')).catch(() => []),
    q(sb.from('people').select('department_id').eq('id', me.person_id)).then((r) => r[0]?.department_id).catch(() => null),
    q(sb.rpc('leave_left', { pid: me.person_id, yr: Number(t.slice(0, 4)) })).catch(() => null),
  ]);
  const published = new Set(weeks.filter((w) => w.status !== 'draft').map((w) => w.restaurant_id + w.week_start));
  const where = new Map(shifts.map((s) => [s.work_date, s.restaurant_id]));
  const notesFor = (d) => dayNotes.filter((n) => n.day === d && n.restaurant_id === (where.get(d) || here || me.restaurant_id) && (!n.department_id || n.department_id === dept))
    .map((n) => `<div class="daynote"><b>${esc(n.title)}</b>${n.detail ? ` <span class="muted">${esc(n.detail)}</span>` : ''}</div>`).join('');
  const on = (d) => shifts.filter((s) => s.work_date === d);
  const at = (x) => x.restaurant_id && x.restaurant_id !== me.restaurant_id ? ` <small class="pos" data-raw>· ${esc((me.restaurants || []).find((r) => r.id === x.restaurant_id)?.name || '')}</small>` : '';
  const txt = (x) => shiftText(x) + at(x);
  const isPub = (d) => published.has((where.get(d) || me.restaurant_id) + monday(d)) || (!where.has(d) && [...published].some((k) => k.endsWith(monday(d))));
  const todayText = !isPub(t) ? '<span class="muted">Not published yet</span>'
    : on(t).length ? on(t).map(txt).join(' ') : '<span class="muted">No shift today</span>';
  let upcoming = '<div class="days compact">';
  for (let i = 1; i <= 13; i++) {
    const d = addDays(t, i);
    if (!isPub(d)) {
      // One line for a whole week that is not out yet.
      if (d === monday(d) || i === 1) upcoming += `<div class="card day"><span>Week of ${dayLabel(monday(d))}</span><span class="muted">Not published yet</span></div>`;
      continue;
    }
    const mayAsk = swap && on(d).some((x) => x.kind === 'work' && x.restaurant_id === me.restaurant_id);
    upcoming += `<div class="card day"><span>${dayLabel(d)}</span><span>${on(d).length ? on(d).map(txt).join(', ') : '<span class="muted">Off</span>'}</span>${mayAsk ? `<a class="btn swapbtn" href="#/leave?swap=${d}">${trText('Ask to swap')}</a>` : ''}${notesFor(d)}</div>`;
  }
  upcoming += '</div>';
  const total = shifts.filter((s) => isPub(s.work_date)).reduce((a, s) => a + shiftHours(s), 0);
  if (total) upcoming += `<p class="muted" style="font-size:13px">${total.toFixed(1)} h published over these two weeks.</p>`;
  return { todayText, notesFor, upcoming, left };
}

// Package T: my own hours, by week or month, and "Ask to fix".
const myHoursLink = () => `<a class="card item linkcard" href="#/myhours"><div class="t"><b>${trText('My hours')}</b><span class="muted">${trText('What you clocked, what is paid, and ask to fix a mistake')}</span></div><span class="chev">›</span></a>`;
function askHoursFix(day, rid) {
  const t = today();
  sheet.innerHTML = `<form class="card" role="dialog" aria-modal="true" aria-label="${esc(trText('Ask to fix'))}"><h2 style="margin-top:0">${trText('Ask to fix')}</h2>
    ${day ? `<p class="muted">${dayLabel(day)}</p>` : `<label for="fx-d">${trText('Day')}</label><input type="date" id="fx-d" required min="${addDays(t, -35)}" max="${t}" value="${businessDay()}">`}
    <label for="fx-n">${trText('What is wrong?')}</label><textarea id="fx-n" required maxlength="500" rows="3"></textarea>
    <div class="two"><div><label for="fx-s">${trText('Right start (optional)')}</label>${timeField('id="fx-s"')}</div><div><label for="fx-e">${trText('Right end (optional)')}</label>${timeField('id="fx-e"')}</div></div>
    <p class="error" id="fx-m" role="alert"></p>
    <div class="row end sheetfoot"><button type="button" id="fx-c">${trText('Cancel')}</button><button class="primary" type="submit">${trText('Send to manager')}</button></div></form>`;
  sheet.hidden = false; $('#fx-n', sheet).focus();
  const close = () => { sheet.hidden = true; sheet.innerHTML = ''; };
  $('#fx-c', sheet).onclick = close;
  $('form', sheet).onsubmit = async (e) => {
    e.preventDefault(); const btn = $('button[type=submit]', sheet); btn.disabled = true; $('#fx-m', sheet).textContent = '';
    try {
      const note = $('#fx-n', sheet).value.trim();
      if (!note) throw new Error(trText('Say what is wrong'));
      await q(sb.rpc('ask_hours_fix', { p_date: day || $('#fx-d', sheet).value, p_note: note, p_start: timeOf($('#fx-s', sheet)) || null, p_end: timeOf($('#fx-e', sheet)) || null, p_rid: rid || null }));
      close(); sessionStorage.setItem('flash', trText('Sent to your manager.')); render();
    } catch (err) { $('#fx-m', sheet).textContent = trText(plainError(err)); btn.disabled = false; }
  };
}
const FIX_PILL = { open: ['pending', 'Waiting for your manager'], done: ['approved', 'Done'], declined: ['declined', 'Declined'] };
async function showMyHours(params) {
  view.className = 'narrowpage';
  if (!me.person_id || !me.restaurant_id || me.head_office) return gonePage('No hours here', 'Hours are kept only for people who work shifts in a restaurant.', ['#/', 'Today']);
  const month = params.get('v') === 'month';
  const at = /^\d{4}-\d\d-\d\d$/.test(params.get('d') || '') ? params.get('d') : businessDay();
  const from = month ? at.slice(0, 8) + '01' : monday(at);
  const nextFrom = month ? addDays(from, 32).slice(0, 8) + '01' : addDays(from, 7);
  const to = addDays(nextFrom, -1);
  const [hours, clocks, asks] = await Promise.all([
    q(sb.from('hours').select('id, restaurant_id, work_date, start_at, end_at, break_min, no_show, confirmed_by, hand_made, edited_by, editors, clock_in, clock_out').eq('person_id', me.person_id).gte('work_date', from).lte('work_date', to).order('work_date').order('start_at')),
    q(sb.from('clock_entries').select('restaurant_id, work_date, in_at, out_at, hours_id').eq('person_id', me.person_id).gte('work_date', from).lte('work_date', to).order('in_at')).catch(() => []),
    q(sb.from('hour_fix_requests').select('id, restaurant_id, work_date, note, suggested_start, suggested_end, status, answer, created_at').eq('person_id', me.person_id).order('created_at', { ascending: false }).limit(20)).then((r) => r || []).catch(() => []),
  ]);
  const editorOf = (h) => h.edited_by || (h.editors || [])[(h.editors || []).length - 1] || null;
  const eids = [...new Set((hours || []).filter((h) => h.hand_made).map(editorOf).filter(Boolean))];
  const editors = eids.length ? await q(sb.from('colleagues').select('id, full_name').in('id', eids)).catch(() => []) : [];
  const rname = (id) => (me.restaurants || []).find((r) => r.id === id)?.name || '';
  const net = (h) => (h.no_show ? 0 : Math.max(0, (tsMs(h.end_at) - tsMs(h.start_at)) / 36e5 - (h.break_min || 0) / 60));
  const sum = (l) => l.reduce((a, h) => a + net(h), 0);
  const openFor = (d) => asks.some((a) => a.work_date === d && a.status === 'open');
  const canAsk = (d) => d >= addDays(today(), -35) && d <= today() && !openFor(d);
  const fixBtn = (d, rid) => (openFor(d) ? `<span class="muted">${trText('You asked to fix this day')}</span>`
    : canAsk(d) ? `<button type="button" class="link fixday" data-d="${d}" data-r="${rid}">${trText('Ask to fix')}</button>` : '');
  const card = (d, rid, pill, lines, foot) => ({ d, html: `<div class="card myday"><div class="row"><b style="margin-right:auto">${dayLabel(d)}</b>${pill}</div>
    <p class="muted" style="margin:4px 0" data-raw>${esc(rname(rid))}</p>${lines}<div class="row end">${foot}</div></div>` });
  const days = (hours || []).map((h) => {
    const es = clocks.filter((c) => c.hours_id === h.id);
    const cin = h.clock_in ? hhmm(h.clock_in) : es[0] ? timeBG(es[0].in_at) : '';
    const cout = h.clock_out ? hhmm(h.clock_out) : es.length && es[es.length - 1].out_at ? timeBG(es[es.length - 1].out_at) : '';
    const pill = h.confirmed_by ? `<span class="pill approved">${trText('Confirmed')}</span>` : h.hand_made ? `<span class="pill pending">${trText('Typed by hand')}</span>` : `<span class="pill pending">${trText('Waiting for your manager')}</span>`;
    const ed = editorOf(h), who = ed ? editors.find((x) => x.id === ed)?.full_name || trText('your manager') : '';
    const hand = h.hand_made ? `<p class="muted" style="margin:4px 0">${ed ? `${esc(trText('Typed by {x}').replace('{x}', who))}` : `${trText('Typed by hand')}: ${trText('before change tracking')}`}</p>` : '';
    const lines = h.no_show ? `<p>${trText('No-show')} · 0 h</p>`
      : `<p style="margin:4px 0">${trText('Paid')}: <b>${hhmm(h.start_at)}–${hhmm(h.end_at)}</b> · ${trText('Break')} ${h.break_min || 0} min · <b>${n2(net(h))} h</b></p>
        <p class="muted" style="margin:4px 0">${trText('Clocked')} ${cin ? `${cin}–${cout}` : '–'}</p>${hand}`;
    return card(h.work_date, h.restaurant_id, pill, lines, fixBtn(h.work_date, h.restaurant_id));
  });
  // a clock-in with no hours row yet (still working)
  clocks.filter((c) => !c.hours_id && !(hours || []).some((h) => h.work_date === c.work_date)).forEach((c) => days.push(card(c.work_date, c.restaurant_id,
    `<span class="pill pending">${trText(c.out_at ? 'Waiting for your manager' : 'Still clocked in')}</span>`,
    `<p style="margin:4px 0">${trText('Clocked')}: ${timeBG(c.in_at)}–${c.out_at ? timeBG(c.out_at) : ''}</p>`, fixBtn(c.work_date, c.restaurant_id))));
  days.sort((a, b) => a.d.localeCompare(b.d));
  const link = (v, d) => `#/myhours?v=${v}&d=${d}`;
  view.innerHTML = `<p class="eyebrow"><a href="#/">${trText('Today')}</a></p><h1>${trText('My hours')}</h1>
    <div class="seg" style="margin-top:0"><button type="button" id="mh-w" class="${month ? '' : 'on'}">${trText('Week')}</button><button type="button" id="mh-m" class="${month ? 'on' : ''}">${trText('Month')}</button></div>
    <div class="row weeknav" style="margin:12px 0"><button id="mh-prev" aria-label="${esc(trText(month ? 'Previous month' : 'Week before'))}">‹</button><b style="min-width:180px;text-align:center">${month ? monthName(from) : `${trText('Week of')} ${dayLabel(from)}`}</b>
      <button id="mh-next" aria-label="${esc(trText(month ? 'Next month' : 'Next week'))}" ${nextFrom > today() ? 'disabled' : ''}>›</button></div>
    <div class="kpis mini"><div class="kpi"><span class="k">${trText('Total')}</span><span class="v">${n2(sum(hours || []))} h</span></div>
      <div class="kpi"><span class="k">${trText('Confirmed')}</span><span class="v">${n2(sum((hours || []).filter((h) => h.confirmed_by)))} h</span></div>
      <div class="kpi"><span class="k">${trText('Not confirmed yet')}</span><span class="v">${n2(sum((hours || []).filter((h) => !h.confirmed_by)))} h</span></div></div>
    <div class="list">${days.map((x) => x.html).join('') || `<p class="muted">${trText(month ? 'No hours this month' : 'No hours this week')}</p>`}</div>
    <p><button type="button" class="link" id="mh-missing">${trText('A day is missing')}</button></p>
    ${asks.length ? `<h2>${trText('My requests to fix hours')}</h2><div class="list">${asks.map((a) => `<div class="card item"><div class="t"><b>${dayLabel(a.work_date)}</b><span class="muted" data-raw>${esc(a.note)}${a.suggested_start || a.suggested_end ? ` (${esc(String(a.suggested_start || '').slice(0, 5))}–${esc(String(a.suggested_end || '').slice(0, 5))})` : ''}</span>${a.answer ? `<span><span>${trText('Answer')}</span>: <span data-raw>${esc(a.answer)}</span></span>` : ''}</div>
      <span class="pill ${FIX_PILL[a.status]?.[0] || ''}">${trText(FIX_PILL[a.status]?.[1] || a.status)}</span></div>`).join('')}</div>` : ''}`;
  $('#mh-w').onclick = () => go(link('week', at));
  $('#mh-m').onclick = () => go(link('month', at));
  $('#mh-prev').onclick = () => go(link(month ? 'month' : 'week', month ? addDays(from, -1).slice(0, 8) + '01' : addDays(from, -7)));
  $('#mh-next').onclick = () => go(link(month ? 'month' : 'week', nextFrom));
  view.querySelectorAll('.fixday').forEach((b) => { b.onclick = () => askHoursFix(b.dataset.d, b.dataset.r); });
  $('#mh-missing').onclick = () => askHoursFix(null, null);
}

// Today at a glance: who is on, who is late, the forecast, today's notes and last night's handover.
const PEOPLE_NOTES = ['note_staff', 'note_incidents', 'notes'];
async function withCloseNotes(rows, ids, day) {
  if (!rows?.length) return rows || [];
  const extra = await q(sb.from('close_notes').select('restaurant_id, note_staff, note_incidents, notes').in('restaurant_id', ids).eq('business_date', day)).catch(() => []);
  return rows.map((c) => { const x = (extra || []).find((n) => n.restaurant_id === c.restaurant_id); return x ? { ...c, note_staff: x.note_staff, note_incidents: x.note_incidents, notes: x.notes } : c; });
}
const HANDOVER = [['note_incidents', 'Incidents'], ['note_maintenance', 'Maintenance'], ['note_kitchen', 'Kitchen and stock'],
  ['note_staff', 'Team'], ['note_service', 'Guests and service'], ['notes', 'Other']];
async function managerGlance(managed) {
  const t = businessDay(), y = addDays(t, -1), ids = managed.map((r) => r.id), multi = ids.length > 1;
  const nowMs = Date.now(), hour = Number(nowBG().slice(11, 13));
  // R: everything that does not need the shift list is asked at the same time (slow wifi: one wait, not three)
  const [shifts, clocks, notes, last0, tonight, plans, yrep, depts, noShows, lists, ops] = await Promise.all([
    allRows(() => sb.from('shifts').select('restaurant_id, person_id, department_id, start_at, end_at').in('restaurant_id', ids).eq('work_date', t).eq('kind', 'work').order('start_at').order('id')),
    allRows(() => sb.from('clock_entries').select('restaurant_id, person_id, in_at, out_at').in('restaurant_id', ids).eq('work_date', t).order('id')).catch(() => []),
    q(sb.from('rota_notes').select('restaurant_id, title, detail').in('restaurant_id', ids).eq('day', t).order('created_at')).catch(() => []),
    q(sb.from('daily_closes').select('restaurant_id, ' + HANDOVER.map(([k]) => k).join(', ')).in('restaurant_id', ids).eq('business_date', y)).catch(() => []),
    q(sb.from('daily_closes').select('restaurant_id').in('restaurant_id', ids).eq('business_date', t)).catch(() => []),
    ids.length <= 3 ? Promise.all(ids.map((id) => q(sb.rpc('rota_plan', { rid: id, week: monday(t) })).then((rows) => (rows || []).find((x) => x.day === t)).catch(() => null))) : [],
    // Yesterday's sales against budget and labour %: what the old Report tab showed, now on Today.
    loadFirstCloses().then(() => q(sb.rpc('report', { d_from: y, d_to: y, only_rid: multi ? null : ids[0] }))).catch(() => []),
    q(sb.from('departments').select('id, name, sort_order').in('restaurant_id', ids).order('sort_order')),
    q(sb.from('hours').select('person_id').in('restaurant_id', ids).eq('work_date', t).eq('no_show', true)).catch(() => []),
    myChecklists(), myIssues(),
  ]);
  const last = await withCloseNotes(last0, ids, y);
  const pids = [...new Set(shifts.map((x) => x.person_id))];
  const [people, phones] = await Promise.all([
    pids.length ? inChunks(pids, (c) => sb.from('people').select('id, full_name').in('id', c).order('id')) : [],
    pids.length ? inChunks(pids, (c) => sb.from('people').select('id, phone').in('id', c).order('id')).catch(() => []) : [],
  ]);
  const lateCards = [], lateItems = [];
  const nameOf = (id) => people.find((p) => p.id === id)?.full_name || 'Someone';
  const blocks = managed.map((r, i) => {
    const sh = shifts.filter((x) => x.restaurant_id === r.id);
    const ck = clocks.filter((x) => x.restaurant_id === r.id);
    const heads = new Set(sh.map((x) => x.person_id)).size;
    const byDept = depts.filter((d) => sh.some((x) => x.department_id === d.id))
      .map((d) => `${esc(d.name)} ${new Set(sh.filter((x) => x.department_id === d.id).map((x) => x.person_id)).size}`);
    // Late: their first shift started more than 10 minutes ago and they have not clocked in.
    const latePids = pids.filter((pid) => { const first = sh.find((x) => x.person_id === pid); return first && tsMs(first.start_at) < nowMs - 10 * 60e3 && tsMs(first.end_at) > nowMs && !ck.some((c) => c.person_id === pid) && !noShows.some((h) => h.person_id === pid) && pid !== me.person_id; });
    const late = latePids.map((pid) => `${esc(nameOf(pid))} (${hhmm(sh.find((x) => x.person_id === pid).start_at)})`);
    // Fresh board G: the late people go to the top of Today, with a call and a no-show button each.
    for (const pid of latePids) {
      lateItems.push(inboxItem('late', t, { href: '#/', title: `${multi ? `<span data-raw>${esc(r.name)}</span>: ` : ''}<span>${trText('Not clocked in yet')}</span>: <span data-raw>${esc(nameOf(pid))}</span>`, sub: `${trText('Rota')} ${hhmm(sh.find((x) => x.person_id === pid).start_at)}` }));
      const first = sh.find((x) => x.person_id === pid), tel = (phones.find((x) => x.id === pid)?.phone || '').replace(/[^\d+]/g, '');
      lateCards.push(`<div class="card item"><div class="t"><b data-raw>${esc(nameOf(pid))}</b><span class="muted">${multi ? `<span data-raw>${esc(r.name)}</span> · ` : ''}${trText('Rota')} ${hhmm(first.start_at)}–${hhmm(first.end_at)}</span></div>
        ${tel ? `<a class="btn" href="tel:${esc(tel)}">${trText('Call')}</a>` : ''}<button type="button" class="ns" data-nsp="${pid}" data-nsr="${r.id}">${trText('No-show')}</button></div>`);
    }
    const inNow = ck.filter((c) => !c.out_at).length;
    const fc = plans[i];
    const hand = last.find((c) => c.restaurant_id === r.id);
    const handLines = hand ? HANDOVER.filter(([k]) => (hand[k] || '').trim()).map(([k, label]) => `<div class="daynote"><b>${label}</b> <span class="muted">${esc(hand[k])}</span></div>`) : [];
    const dayNotes = notes.filter((n) => n.restaurant_id === r.id).map((n) => `<div class="daynote"><b>${esc(n.title)}</b>${n.detail ? ` <span class="muted">${esc(n.detail)}</span>` : ''}</div>`);
    const yr = (yrep || []).find((x) => x.restaurant_id === r.id && x.closed);
    const ck2 = lists.filter((x) => x.restaurant_id === r.id), nOpen = ops.issues.filter((x) => x.restaurant_id === r.id && x.status === 'open').length;
    if (multi && !heads && !late.length && !handLines.length && !nOpen) return '';
    return `<div class="card glance">${multi ? `<p class="label" style="margin-top:0">${esc(r.name)}</p>` : ''}
      <div class="gl-row">
        <div><span class="k">On today</span><b>${heads}</b><span class="muted">${byDept.join(' · ') || 'Nobody on the rota'}</span></div>
        <div><span class="k">Clocked in now</span><b>${inNow}</b><span class="muted">${late.length ? '' : 'Nobody late'}</span></div>
        ${yr ? `<div><span class="k">Yesterday</span><b>${rsd(yr.net_sales)}</b><span class="muted">RSD${Number(yr.budget_sales) ? ` · ${Number(yr.net_sales) >= Number(yr.budget_sales) ? trText('above budget') : trText('below budget')} ${rsd(yr.budget_sales)}` : ''}${yr.labour_pct != null ? ` · ${trText('labour')} ${pct(yr.labour_pct)}${Number(yr.unconfirmed_hours) > 0 ? ` (${trText('provisional')})` : ''}` : ''}</span></div>` : ''}
        ${fc && fc.forecast_sales != null ? `<div><span class="k">Forecast</span><b>${rsd(fc.forecast_sales)}</b><span class="muted">RSD · ${rsd(fc.forecast_covers)} covers</span></div>` : ''}
      </div>
      ${late.length ? `<div class="notice"><b>Not clocked in yet:</b> ${late.join(', ')}</div>` : ''}
      ${dayNotes.length ? `<p class="label">Today's notes</p>${dayNotes.join('')}` : ''}
      ${ck2.length ? `<p class="label">${trText('Checklists')}</p>${ck2.map((x) => `<div class="daynote"><a href="${checkHref(x)}"><b>${trText(CHECK_TITLE[x.which])}</b></a> <span class="muted">${checkState(x)}</span></div>`).join('')}` : ''}
      <div class="daynote"><a href="#/issues?r=${r.id}"><b>${trText('Open incidents and repairs')}: ${nOpen}</b></a></div>
      ${handLines.length ? `<details class="more"${handLines.length <= 2 ? ' open' : ''}><summary>Last night's handover (${handLines.length})</summary>${handLines.join('')}</details>` : ''}
    </div>`;
  }).join('');
  // Shifts open today (a no-show or sickness): the people free to take them, with a number to call.
  const openToday = await q(sb.from('open_shifts').select('id, restaurant_id, start_at, end_at, job_title').in('restaurant_id', ids).eq('work_date', t).is('filled_at', null).order('start_at')).catch(() => []);
  const openCards = await Promise.all((openToday || []).slice(0, 6).map(async (o) => {
    const free = ((await q(sb.rpc('cover_candidates', { oid: o.id })).catch(() => [])) || []).filter((c) => !c.blocked && c.phone).slice(0, 3);
    return `<div class="card item"><div class="t"><b>${trText('Shift to cover')} ${hhmm(o.start_at)}–${hhmm(o.end_at)}</b><span class="muted">${multi ? `<span data-raw>${esc(managed.find((r) => r.id === o.restaurant_id)?.name || '')}</span> · ` : ''}<span data-raw>${esc(o.job_title || '')}</span></span>
      ${free.map((c) => `<a class="btn" href="tel:${esc(c.phone.replace(/[^\d+]/g, ''))}">${trText('Call')} <span data-raw>${esc(c.full_name)}</span></a>`).join(' ')}</div>
      <a class="btn golink" href="#/rota?r=${o.restaurant_id}&w=${monday(t)}&cover=1">${trText('Find cover')} ›</a></div>`;
  }));
  const lateHtml = lateCards.length ? `<section aria-labelledby="h-late"><h2 id="h-late">${trText('Not clocked in yet')}</h2><div class="list">${lateCards.join('')}</div><p class="error" id="lead-m" role="alert"></p></section>` : '';
  const openHtml = openCards.length ? `<section aria-labelledby="h-cover"><h2 id="h-cover">${trText('Shifts to cover today')}</h2><div class="list">${openCards.join('')}</div></section>` : '';
  return { lateItems, opsItems: opsItems(lists, ops.issues, ids), html: blocks ? `<h2>Today at a glance</h2>${blocks}` : '', late: lateHtml + openHtml };
}

// The shift lead's card on Today: who is on, who is in, who is late. Clock out and no-show in one tap each.
async function shiftLeadCard(rid) {
  const nowMs = Date.now();
  // Today only: names, shift times and the clock (board 3, decision 2). No personal details, no other days.
  const day = await q(sb.rpc('lead_today', { rid }));
  const shifts = day.filter((x) => x.start_at).map((x) => ({ person_id: x.person_id, start_at: x.start_at, end_at: x.end_at }));
  const clocks = day.filter((x) => x.entry_id).map((x) => ({ id: x.entry_id, person_id: x.person_id, in_at: x.in_at, out_at: x.out_at }));
  const hrs = day.filter((x) => x.no_show).map((x) => ({ person_id: x.person_id, no_show: true }));
  const nm = (id) => day.find((p) => p.person_id === id)?.full_name || trText('A colleague');
  const inNow = clocks.filter((c) => !c.out_at && c.person_id !== me.person_id);
  const late = [...new Set(shifts.map((x) => x.person_id))].filter((pid) => pid !== me.person_id).map((pid) => shifts.find((x) => x.person_id === pid))
    .filter((sh) => tsMs(sh.start_at) < nowMs - 10 * 60e3 && !clocks.some((c) => c.person_id === sh.person_id) && !hrs.some((h) => h.person_id === sh.person_id && h.no_show));
  return `<section aria-labelledby="h-lead"><h2 id="h-lead">${trText('Shift lead')}</h2><div class="card glance">
    <div class="gl-row"><div><span class="k">${trText('On today')}</span><b>${new Set(shifts.map((x) => x.person_id)).size}</b></div>
      <div><span class="k">${trText('Clocked in now')}</span><b>${clocks.filter((c) => !c.out_at).length}</b></div></div>
    ${late.length ? `<p class="label">${trText('Not clocked in yet')}</p><div class="list">${late.map((sh) => `<div class="card item"><div class="t"><b data-raw>${esc(nm(sh.person_id))}</b><span class="muted">${trText('Rota')} ${hhmm(sh.start_at)}–${hhmm(sh.end_at)}</span></div>
      <button type="button" class="ns" data-nsp="${sh.person_id}" data-nsr="${rid}">${trText('No-show')}</button></div>`).join('')}</div>` : ''}
    ${inNow.length ? `<p class="label">${trText('Clocked in')}</p><div class="list">${inNow.map((c) => `<div class="card item"><div class="t"><b data-raw>${esc(nm(c.person_id))}</b><span class="muted">${trText('since')} ${timeBG(c.in_at)}</span></div>
      <button type="button" data-out="${c.id}">${trText('Clock out now')}</button></div>`).join('')}</div>` : ''}
    <p class="error" id="lead-m" role="alert"></p></div></section>`;
}
function bindShiftLead() {
  view.querySelectorAll('[data-out]').forEach((b) => { b.onclick = async () => {
    b.disabled = true;
    try { await q(sb.rpc('close_clock_entry', { entry: b.dataset.out, out_local: nowBG().replace(' ', 'T').slice(0, 16) + ':00' }));
      sessionStorage.setItem('flash', trText('Clocked out.')); render(); }
    catch (e) { $('#lead-m').textContent = plainError(e); b.disabled = false; } }; });
  view.querySelectorAll('[data-nsp]').forEach((b) => { b.onclick = () => askReason(trText('No-show'), trText('What happened'), async (why) => {
    const nsr = b.dataset.nsr, manages = managedRestaurants().some((r) => r.id === nsr);
    await q(sb.rpc('mark_no_show', { pid: b.dataset.nsp, rid: nsr, day: businessDay(), why: why || null }));
    sessionStorage.setItem('flash', trText('Marked as a no-show. The manager sees it on End of day.')); render();
    // askReason closes its sheet after this returns, so the offer opens on the next tick.
    if (manages) setTimeout(() => offerCover(nsr, businessDay()), 0);
  }); });
}
function offerCover(rid, day) {
  sheet.innerHTML = `<div class="card" role="dialog" aria-modal="true" aria-label="${trText('Find cover')}"><h2 style="margin-top:0">${trText('Find cover?')}</h2>
    <p class="muted">${trText('Their shift is now open. See who is free and call them.')}</p>
    <div class="row end" style="margin-top:12px"><button type="button" class="link" id="oc-later">${trText('Later')}</button><button type="button" class="primary" id="oc-go">${trText('Find cover')}</button></div></div>`;
  sheet.hidden = false;
  $('#oc-later', sheet).onclick = () => { sheet.hidden = true; sheet.innerHTML = ''; };
  $('#oc-go', sheet).onclick = () => { sheet.hidden = true; sheet.innerHTML = ''; go(`#/rota?r=${rid}&w=${monday(day)}&cover=1`); };
}

// ------------------------------------------------------------------ one inbox, three tiers (package U)
// Act now = money or legal risk today. Today = confirm, approve, sign off. This week = everything with more time.
// The one place that says which kind of thing belongs where; app.inbox_counts in the database follows the same rules.
const TIERS = [['act', 'Now', 1], ['today', 'Today', 3], ['week', 'Later', 10]];   // [key, title, days before it is overdue]
const TIER_OF = { injury: 'act', incident: 'today', checklist: 'today', repair: 'week', close: 'act', cash: 'act', late: 'act', fix: 'act', papers_today: 'act', pay_blocked: 'act', failed: 'act',
  hours: 'today', request: 'today', signoff: 'today', slip: 'today', approve: 'today', soon: 'today', papers: 'today',
  health_cron: 'act', health: 'week', probation: 'week', form: 'week', docs: 'week', audit: 'week', other: 'week' };
// An overdue thing is marked and moves up one tier. `since` = the day it became due (none: it never goes overdue).
function inboxItem(kind, since, it) {
  const age = since ? Math.max(0, Math.round((parseYmd(businessDay()) - parseYmd(since)) / 864e5)) : null;
  const i = TIERS.findIndex(([k]) => k === (TIER_OF[kind] || 'week'));
  const overdue = age != null && age > TIERS[i][2];
  return { ...it, kind, age, overdue, tier: TIERS[overdue ? Math.max(0, i - 1) : i][0] };
}
const dayOf = (ts) => (ts ? belgradeTime(ts).slice(0, 10) : null);
const ageText = (n) => (n == null ? '' : n === 0 ? trText('Received today') : n === 1 ? trText('1 day old') : trText('{n} days old').replace('{n}', n));
const overPill = () => `<span class="pill declined over">${trText('Overdue')}</span>`;
function inboxCard(it) {
  if (it.card) return it.card(it);
  return `<a class="card item todo ${it.tier === 'act' ? 'bad' : ''}" href="${it.href}"><div class="t"><b>${it.title}</b><span class="muted"><span>${it.sub}</span>${it.age == null ? '' : ` · <span>${ageText(it.age)}</span>`}</span></div>${it.overdue ? overPill() : it.tag ? `<span class="pill ${it.tier === 'act' ? 'declined' : 'pending'}">${it.tag}</span>` : ''}<span class="chev">›</span></a>`;
}
const byAge = (a, b) => !!b.soon - !!a.soon || b.overdue - a.overdue || (b.age ?? -1) - (a.age ?? -1);
const inTier = (items, k) => items.filter((x) => x.tier === k).sort(byAge);
// Fresh board G: another restaurant asks to borrow one of my people.
const borrowItems = (asks) => (asks.length ? [inboxItem('soon', null, { href: '#/borrow', title: trText('Cover asked by other restaurants'),
  sub: asks.length === 1 ? trText('1 ask waiting for your answer') : trText('{n} asks waiting for your answer').replace('{n}', asks.length) })] : []);
// Today shows the top three only, and how many there are in all. Context cards (extra hours, borrow, survey) show
// when they are needed and are not repeated in the list.
const byUrgency = (items) => TIERS.flatMap(([k]) => inTier(items, k));
function topTasks(items) {
  const ctx = items.filter((x) => x.ctx), rest = byUrgency(items.filter((x) => !x.ctx)), act = inTier(items, 'act');
  const asks = items.filter((x) => x.req), soon = asks.filter((x) => x.soon).length;
  const asksLine = asks.length ? `<a class="card item linkcard reqline ${soon ? 'todo bad' : ''}" href="#/tasks?f=requests"><div class="t"><b>${trText('Day-off and leave requests waiting: {n}').replace('{n}', asks.length)}</b>${soon ? `<span class="muted">${trText('Starting within 2 days: {n}').replace('{n}', soon)}</span>` : ''}</div><span class="chev">›</span></a>` : '';
  return `${asksLine ? `<div class="list">${asksLine}</div>` : ''}${ctx.length ? `<div class="list ctxcards">${ctx.map(inboxCard).join('')}</div>` : ''}
    <section class="todo-now" aria-labelledby="h-todo"><h2 id="h-todo">${trText('Tasks')}${act.length ? ` <span class="muted" style="font-size:15px">${trText('{n} to act on now').replace('{n}', act.length)}</span>` : ''}</h2>
    ${failedNote()}${rest.length ? `<div class="list">${rest.slice(0, 3).map(inboxCard).join('')}</div>` : itemsFailed ? '' : `<div class="ok">${trText('Nothing to act on right now.')}</div>`}
    <a class="card item linkcard alltasks" href="#/tasks"><div class="t"><b>${trText('All tasks ({n})').replace('{n}', items.length)}</b></div><span class="chev">›</span></a></section>`;
}
// What waits for this person themselves: one reader per source, all drawn the same way. Step 2 adds sources here.
const TASK_SOURCES = {
  swap: async () => {
    const rs = await q(sb.from('requests').select('id, person_id, kind, start_date, end_date, note, swap_agreed_at, created_at').eq('kind', 'swap').eq('swap_person_id', me.person_id).eq('status', 'pending').order('start_date'));
    const open = (rs || []).filter((r) => !r.swap_agreed_at);
    if (!open.length) return [];
    const ps = await q(sb.from('colleagues').select('id, full_name').in('id', open.map((r) => r.person_id))).catch(() => []);
    return open.map((r) => inboxItem('request', dayOf(r.created_at), { card: () => swapCard(r, ps.find((x) => x.id === r.person_id)?.full_name || trText('A colleague')) }));
  },
  signoff: async () => ((await q(sb.from('close_signoffs').select('id, restaurant_id, business_date, role, asked_at').eq('person_id', me.person_id).is('answer', null).order('asked_at'))) || [])
    .map((x) => inboxItem('signoff', dayOf(x.asked_at), { href: `#/signoff?id=${x.id}`, title: trText('Confirm the close'), sub: `${trText(SIGN_ROLE[x.role] || x.role)} · ${dayLabel(x.business_date)}`, tag: trText('To confirm') })),
  extra: async () => ((await q(sb.from('extra_hours').select('id, week_start, hours').eq('person_id', me.person_id).is('agreed_at', null).is('declined_at', null).gte('week_start', addDays(today(), -6)).order('week_start'))) || [])
    .map((x) => inboxItem('signoff', null, { ctx: true, href: `#/extra?id=${x.id}`, title: trText('Extra hours?'), sub: `${trText('Week of')} ${dayLabel(x.week_start)} · ${x.hours} h`, tag: trText('To answer') })),
  checklist: async () => {
    const list = await myChecklists(), now = checklistNow();
    return list.filter((c) => checkPart(c.which) === now && !c.done).map((c) => inboxItem('checklist', null, { href: checkHref(c), title: `${trText(CHECK_TITLE[c.which])}`, sub: `<span data-raw>${esc(c.restaurant)}</span> · ${checkState(c)}`, tag: trText('To do') }));
  },
  survey: async () => (await mySurveys()).map((x) => inboxItem('other', null, { ctx: true, card: () => surveyCards([x]) })),
  letter: async () => ((await q(sb.from('leave_letters').select('request_id').eq('person_id', me.person_id).is('received_at', null).is('voided_at', null))) || [])
    .map((x) => inboxItem('signoff', null, { href: `#/letter?id=${x.request_id}`, title: trText('Leave decision'), sub: trText('Confirm you received it'), tag: trText('To confirm') })),
  fix: async () => ((await q(sb.from('hour_fix_requests').select('id, work_date, status, answer, created_at').eq('person_id', me.person_id).order('created_at', { ascending: false }).limit(10))) || [])
    .filter((a) => a.status !== 'open' && String(a.created_at || '').slice(0, 10) >= addDays(today(), -14))
    .map((a) => inboxItem('other', null, { href: `#/myhours?d=${a.work_date}`, title: trText('Your request to fix hours is answered'), sub: `${dayLabel(a.work_date)} · ${trText(FIX_PILL[a.status]?.[1] || a.status)}` })),
};
// Board r19: what failed to load ('offline' or 'error'), so an empty list never reads as done.
let itemsFailed = null;
const failedNote = () => (itemsFailed ? `<div class="notice" role="alert">${esc(trText(itemsFailed === 'offline' ? 'No connection. Check wifi or mobile data, then try again.' : 'Some of the list could not load. Try again.'))} <button type="button" class="link" onclick="location.reload()">${esc(trText('Try again'))}</button></div>` : '');
async function myItems(skip = []) {
  if (!me.person_id) return [];
  const own = !me.head_office && !!me.restaurant_id;
  const keys = Object.keys(TASK_SOURCES).filter((k) => !skip.includes(k) && (own || k === 'signoff' || k === 'survey'));
  return (await Promise.all(keys.map((k) => TASK_SOURCES[k]().catch((e) => {
    console.error(e);
    itemsFailed = navigator.onLine === false || /fetch|network|load failed|timed out|abort/i.test(String(e?.message || e) + (e?.name || '')) ? 'offline' : 'error';
    return [];
  })))).flat();
}
// Owners and group HR: what needs them across the restaurants, closes to confirm and hours waiting for them.
async function groupInbox() {
  const rests = (me.restaurants || []).filter((r) => r.kind !== 'head_office' && !r.closed);
  const all = ccRestaurants().length ? (me.restaurants || []).filter((r) => !r.closed) : rests;
  const hrToo = !isOwner() && !!me.is_group_hr;
  const [att, signs, waitH, hr, health, iss] = await Promise.all([
    ownerAttention(all).catch((e) => { console.error(e); return [inboxItem('failed', null, { href: '#/tasks', title: trText('Some of the list could not load'), sub: trText('Try again in a minute.') })]; }),
    !hrToo && me.person_id ? q(sb.from('close_signoffs').select('id, restaurant_id, business_date, role, asked_at').eq('person_id', me.person_id).is('answer', null).order('asked_at')).then((r) => r || []).catch(() => []) : [],
    // fresh board N5: hours a GM typed or changed wait for an owner or group HR
    isOwner() || me.is_group_hr ? q(sb.rpc('hours_waiting_me', { lim: 30 })).then((r) => r || []).catch(() => []) : [],
    hrToo && hrRestaurants().length ? managerTodo(hrRestaurants(), true) : null,
    canSystem() ? q(sb.rpc('health_report')).catch(() => []) : [],
    isOwner() || me.is_ceo ? q(sb.rpc('owner_incidents')).then((x) => x || []).catch(() => []) : [],
  ]);
  const items = hr ? att.filter((x) => !x.people).concat(hr.items) : att;
  for (const f of isOwner() ? await verifyWaiting() : []) items.push(inboxItem('approve', null, { href: `#/audits?r=${f.restaurant_id}`, title: `<span data-raw>${esc(f.restaurant)}</span>: ${trText('Verify a corrective action')}: <span data-raw>${esc(actionLabel(f))}</span>`, sub: trText(AUD_SEV[f.severity] || 'Minor'), tag: trText('To check') }));
  // Every open incident is for the owners too: where, what kind, how urgent. No words anyone typed.
  for (const i of Array.isArray(iss) ? iss : []) items.push(inboxItem('injury', dayOf(i.created_at), { href: `#/issues?r=${i.restaurant_id}`,
    title: `<span data-raw>${esc(i.restaurant)}</span>: ${trText(i.injury ? 'Incident with injury' : 'Incident')}`,
    sub: `${trText(ISSUE_CAT[i.category] || 'Other')}${i.urgent ? ` · ${trText('Act now')}` : ''}`, tag: trText('Still open') }));
  for (const c of Array.isArray(health) ? health : []) if (c.ok === false) items.push(inboxItem(c.check === 'jobs' || c.check === 'push' ? 'health_cron' : 'health', null, { href: '#/health', title: `${trText('System check')}: ${trText(HEALTH_NAME[c.check] || c.check)}`, sub: `<span data-raw>${esc(srLang() ? c.detail_sr : c.detail_en)}</span>` }));
  for (const x of signs) items.push(inboxItem('signoff', dayOf(x.asked_at), { href: `#/signoff?id=${x.id}`, title: `${trText('Confirm the close')}: <span data-raw>${esc((me.restaurants || []).find((r) => r.id === x.restaurant_id)?.name || '')}</span>`, sub: `${trText(SIGN_ROLE[x.role] || x.role)} · ${dayLabel(x.business_date)}`, tag: trText('To confirm') }));
  for (const h of waitH) items.push(inboxItem('hours', addDays(h.work_date, 1), { rid: h.restaurant_id, card: (it) => `<div class="card item"><div class="t"><b data-raw>${esc(h.person)}</b><span class="muted"><span data-raw>${esc(h.restaurant)}</span> · ${dayLabel(h.work_date)} · ${hhmm(h.start_at)}–${hhmm(h.end_at)} · ${n2(h.hours)} h · ${trText('typed by')} <span data-raw>${esc(h.edited_by || '')}</span> · <span>${ageText(it.age)}</span></span></div>
    ${it.overdue ? overPill() : ''}<a class="link" href="#/end?r=${h.restaurant_id}&d=${h.work_date}&at=hours">${trText('Open')}</a> <button type="button" class="wh-c" data-id="${h.id}">${trText('Confirm')}</button></div>` }));
  return items;
}
// A group list narrowed to the restaurant picked at the top: items that name another restaurant are left out.
const forPicked = (items) => { const p = groupKind() ? pickedRest() : null;
  return !p ? items : items.filter((x) => { const id = x.rid || /[?&]r=([^&'"]+)/.exec(x.href || '')?.[1]; return !id || id === 'all' || id === p.id; }); };
async function showTasks(params) {
  view.className = 'narrowpage';
  const group = groupKind();
  const managed = managedRestaurants();
  const boss = group || managed.length > 0 || hrRestaurants().length > 0;
  let items = [];
  // "Decide in Tasks" (Days off requests, Rota, Today): only the requests, to answer in place.
  const only = params?.get('f') === 'requests' && managed.length > 0;
  itemsFailed = null;
  if (only) items = (await managerTodo(managed)).items.filter((x) => x.req);
  else if (group) items = forPicked(await groupInbox());
  else if (boss) {
    const [todo, asks, glance] = await Promise.all([
      managed.length ? managerTodo(managed) : managerTodo(hrRestaurants(), true),
      managed.length ? q(sb.rpc('borrow_inbox')).then((x) => x || []).catch(() => []) : [],
      managed.length ? managerGlance(managed).catch((e) => { console.error(e); return {}; }) : {},
    ]);
    items = todo.items.concat(borrowItems(asks), glance.lateItems || [], glance.opsItems || []);
  }
  if (boss && !only) items = items.concat(await doctorNoteItems());
  // their own pending things too (managers: sign-offs and checklists are in the lists above already)
  if (!only) items = items.concat(await myItems(boss ? (group ? ['signoff'] : ['signoff', 'checklist']) : []));
  const aud = !boss && me.person_id ? await auditMine() : { html: '', list: [] };
  // group HR has no Today tab: what is new for them shows here
  const news = group && roleKind() === 'hr' && me.person_id ? await q(sb.from('notifications').select('id, title_en, body_en, title_sr, body_sr, url, created_at').eq('person_id', me.person_id)
    .is('read_at', null).order('created_at', { ascending: false }).limit(8)).catch(() => []) : [];
  const count = (k) => inTier(items, k).length;
  const where = group ? pickedRest()?.name || trText('All restaurants') : !boss ? currentRestaurant()?.name || '' : managed.length > 1 || !managed.length ? trText('All restaurants') : managed[0].name;
  const sections = TIERS.map(([k, title]) => {
    const list = inTier(items, k);
    if (!list.length) return '';
    const cards = (l) => `<div class="list">${l.map(inboxCard).join('')}</div>`;
    return `<section aria-labelledby="h-in-${k}"><h2 id="h-in-${k}">${trText(title)} <span class="muted" style="font-size:15px">(${list.length})</span></h2>${cards(list.slice(0, 15))}
      ${list.length > 15 ? `<details class="more"><summary>${trText('Show {n} more').replace('{n}', list.length - 15)}</summary>${cards(list.slice(15))}</details>` : ''}</section>`;
  }).join('');
  view.innerHTML = `<p class="eyebrow">${esc(where)}</p><h1>${trText('Tasks')}</h1>
    ${only ? `<p class="muted">${trText('Day-off and leave requests')} · <a href="#/tasks">${trText('Show all tasks')}</a></p>` : `<p class="muted">${trText('{a} now · {t} today · {w} later').replace('{a}', count('act')).replace('{t}', count('today')).replace('{w}', count('week'))}</p>`}
    ${failedNote()}
    ${newsSection(news)}
    ${aud.html}
    ${sections || (aud.html || itemsFailed ? '' : `<div class="ok">${trText(only ? 'No requests waiting.' : 'All done. Nothing is waiting for you.')}</div>`)}
    ${boss && !group ? `<p style="margin:16px 0 0"><a href="#/requests">${trText('Past requests and decisions')}</a></p>` : ''}`;
  bindDecisions(view, () => render());
  bindWaiting();
  bindSickNotes(view, noteReqs());   // doctor's notes waiting for HR: View, Accept, Ask again
  bindSwapAnswers(view);
  wireNews();
  if ($('#aud-mine')) bindActions($('#aud-mine'), aud.list);
}
function bindWaiting() {
  view.querySelectorAll('.wh-c').forEach((b) => { b.onclick = async () => {
    b.disabled = true;
    try { const r = await q(sb.rpc('confirm_hours_v2', { rows: [{ id: b.dataset.id }] })); if (Number(r?.confirmed)) b.closest('.card').remove(); else { b.textContent = trText('Someone else must confirm'); } }
    catch (err) { b.textContent = plainError(err); }
  }; });
}

// What a manager should do next, newest problems first. Each line opens the exact screen.
// Owners (Zsolt 17 Dec): one daily list of what needs an owner's attention, across every restaurant. Each line opens the page to act on.
// Owners' morning brief (Zsolt 17 Dec): one row per restaurant for yesterday, a traffic light from 5 parts
// (sales, labour, cash and controls, audits, people) with the reason shown, compared with budget and the same
// weekday last week. Controls are flagged against the restaurant's own last 8 weeks. Owners and the CEO only.
// "New for you": unread notices, already in both languages (used on Today and on the group Today).
function newsSection(news) {
  const sr = (localStorage.getItem('lang') || 'sr') === 'sr';
  return news.length ? `<section class="news" aria-labelledby="h-news"><div class="row"><h2 id="h-news" style="margin:0">New for you</h2><span class="spacer"></span>
      <button type="button" class="link" id="news-read">Mark all as read</button></div><div class="list">${news.map((n) => `<a class="card item newsitem" href="${esc(/^#\//.test(n.url) ? n.url : '#/')}" data-nid="${n.id}">
      <div class="t" data-raw><b>${esc(sr ? n.title_sr : n.title_en)}</b><span class="muted">${esc(sr ? n.body_sr : n.body_en)}</span></div><span class="chev">›</span></a>`).join('')}</div></section>` : '';
}
function wireNews() {
  if ($('#news-read')) $('#news-read').onclick = async () => {
    try { await q(sb.rpc('mark_notifications_read', { ids: null })); $('.news')?.remove(); } catch (e) { fail(e); } };
  // Tapping a notice: it goes away at once and opens the page it is about.
  view.querySelectorAll('a.newsitem').forEach((a) => { a.addEventListener('click', async (e) => {
    e.preventDefault(); const to = a.getAttribute('href'); a.remove();
    if (!view.querySelector('a.newsitem')) view.querySelector('.news')?.remove();
    await sb.rpc('mark_notifications_read', { ids: [a.dataset.nid] }).then(() => {}, () => {});
    go(to);
  }); });
}
const LIGHT = { red: 'Red', amber: 'Amber', green: 'Green', grey: 'No data' };
const lightDot = (c) => `<span class="tl ${c}" role="img" aria-label="${esc(trText(LIGHT[c]))}"></span>`;
// Cash, card and payment differences judged by size (round 16): a reason is always there (the close cannot be saved
// without one), so the size decides. Above the tolerance = amber, above 3x = red; the reason is shown with the amount.
function cashChecks(x, tol) {
  const out = [];
  const one = (v, label, reason) => {
    const a = Math.abs(Number(v) || 0);
    if (a > tol) out.push({ c: a > 3 * tol ? 'red' : 'amber', t: `${trText(label)} ${rsd(v)} RSD${reason ? ` (${reason})` : ''}` });
  };
  one(x.cash_diff, 'cash', x.diff_reason);
  one(x.card_diff, 'cards', x.card_diff_reason);
  one(x.pay_gap, 'payments ≠ Z report', x.pay_gap_reason);
  return out;
}
// What stops someone working, for owners' Today: one call shared by the brief and the attention list (fresh board F).
let seriousP = null;
const alertText = (w) => { const i = w.indexOf(': '); return i < 0 ? trText(w) : `${trText(w.slice(0, i))}: ${trText(w.slice(i + 2))}`; };
function seriousAlerts() {
  if (!seriousP || Date.now() - seriousP.t > 30000) seriousP = { t: Date.now(), p: q(sb.rpc('hr_alerts_serious')).catch(() => []) };
  return seriousP.p;
}
async function ownerBrief(rests, mode = 'today') {
  const bd = businessDay(), y = addDays(bd, -1), ids = rests.map((r) => r.id);
  const [rows, notes, scores, alerts, sick, gs] = await Promise.all([
    // 57 days of every restaurant in one call runs past the server's time limit: one restaurant per call, 3 at a time
    reportRows(addDays(y, -56), y, ids).catch((e) => { console.error(e); return null; }),
    q(sb.from('daily_closes').select('restaurant_id, note_service, note_kitchen, note_staff, note_maintenance, note_incidents').in('restaurant_id', ids).eq('business_date', y)).catch(() => []),
    q(sb.rpc('audit_scores', { d_from: addDays(bd, -30), d_to: bd })).catch(() => []),
    seriousAlerts(),
    q(sb.from('requests').select('restaurant_id').in('restaurant_id', ids).eq('kind', 'sick').eq('status', 'approved').lte('start_date', bd).gte('end_date', bd)).catch(() => []),
    q(sb.from('group_settings').select('cash_tolerance')).catch(() => []),
  ]);
  const tol = Number(gs?.[0]?.cash_tolerance ?? 300) || 300;
  rests = rests.filter((r) => !notYet(r.id, y));
  // The figures did not load (time-out, connection): say so, never "not closed" (fresh board E/F).
  if (rows == null) return `<section aria-labelledby="h-brief" class="brief brief2"><h2 id="h-brief">${trText('Yesterday')} <span class="muted" style="font-size:15px;font-weight:400">${dayLabel(y)}</span></h2>
      <div class="notice" role="alert">${trText('The figures could not load. Try again in a minute.')} <button type="button" class="link" onclick="location.reload()">${trText('Try again')}</button></div></section>`;
  const pct = (a, b) => (b ? Math.round((a / b - 1) * 100) : null);
  const sgn = (n) => (n == null ? '' : `${n > 0 ? '+' : ''}${n}%`);
  const worst = (cs) => ['red', 'amber', 'green'].find((c) => cs.includes(c)) || 'grey';
  // Group comparisons use matching pairs only (round 16): sales against budget only where there is a budget,
  // against last week only where both days were closed.
  let totS = 0, totB = 0, totSB = 0, totLw = 0, totSLw = 0;
  const lines = rests.map((r) => {
    const mine = (rows || []).filter((x) => x.restaurant_id === r.id);
    const x = mine.find((z) => z.business_date === y);
    const lw = mine.find((z) => z.business_date === addDays(y, -7));
    const parts = {};
    const lost = !!rows.failed?.includes(r.name);   // did not load: never shown as "not closed"
    // 1 sales
    if (lost) parts.sales = ['grey', trText('could not load')];
    else if (!x || !x.closed) parts.sales = ['red', trText('yesterday is not closed')];
    else {
      const vb = pct(Number(x.net_sales), Number(x.budget_sales)), vw = lw?.closed ? pct(Number(x.net_sales), Number(lw.net_sales)) : null;
      const v = vb ?? vw;
      parts.sales = [v == null ? 'grey' : v < (vb != null ? -15 : -20) ? 'red' : v < (vb != null ? -5 : -10) ? 'amber' : 'green',
        [vb != null && `${sgn(vb)} ${trText('vs budget')}`, vw != null && `${sgn(vw)} ${trText('vs last week')}`].filter(Boolean).join(' · ') || trText('No budget')];
      const s = Number(x.net_sales) || 0, b = Number(x.budget_sales) || 0, w = lw?.closed ? Number(lw.net_sales) || 0 : 0;
      totS += s;
      if (b > 0) { totB += b; totSB += s; }
      if (w > 0) { totLw += w; totSLw += s; }
    }
    // 2 labour
    // people with no pay rate cost 0 in labour: the figure is too low, so it is never green (round 16)
    const noRate = Number(x?.missing_rates) || 0, prov = Number(x?.unconfirmed_hours) > 0 ? ` (${trText('provisional')})` : '';
    // closed with no hours: labour is only salaries, so it looks cheap; never green (fresh board E)
    if (x?.closed && !(Number(x.hours) > 0)) parts.labour = ['amber', trText('hours missing for this day')];
    else if (x?.closed && x.labour_pct != null && x.labour_target != null) {
      const l = Number(x.labour_pct), t = Number(x.labour_target);
      const c = l > t + 5 ? 'red' : l > t + 2 || noRate ? 'amber' : 'green';
      parts.labour = [c, `${l.toFixed(1)}% (${trText('target')} ${t.toFixed(0)}%)${prov}${noRate ? ` · ${noRate === 1 ? trText('1 person without a pay rate') : trText('{n} people without a pay rate').replace('{n}', noRate)}` : ''}`];
    } else parts.labour = [x?.closed && noRate ? 'amber' : 'grey', x?.closed && x.labour_pct != null ? `${Number(x.labour_pct).toFixed(1)}%${prov}${noRate ? ` · ${trText('{n} people without a pay rate').replace('{n}', noRate)}` : ''}` : '–'];
    // 3 cash and controls: voids, comps and discounts against this restaurant's own last 8 weeks
    if (x?.closed) {
      const ratio = (z) => (Number(z.net_sales) > 0 ? (Number(z.voids_comps || 0) + Number(z.discounts || 0)) / Number(z.net_sales) : null);
      const hist = mine.filter((z) => z.closed && z.business_date < y).map(ratio).filter((v) => v != null);
      const now = ratio(x), mean = hist.reduce((a, b) => a + b, 0) / (hist.length || 1);
      const sd = Math.sqrt(hist.reduce((a, b) => a + (b - mean) ** 2, 0) / (hist.length || 1));
      const why = [];
      let c = 'green';
      if (Number(x.signoffs_refused)) { c = 'red'; why.push(trText('close refused')); }
      for (const k of cashChecks(x, tol)) { if (k.c === 'red' || c === 'green') c = k.c; why.push(k.t); }
      if (now != null && hist.length >= 10 && now - mean > 0.01 && now > mean + 2 * sd) {
        if (c !== 'red') c = now > mean + 3 * sd ? 'red' : 'amber';
        why.push(`${trText('voids and discounts')} ${(now * 100).toFixed(1)}% (${trText('normal')} ${(mean * 100).toFixed(1)}%)`);
      }
      parts.cash = [c, why.join(' · ') || (now != null ? `${trText('voids and discounts')} ${(now * 100).toFixed(1)}%` : trText('OK'))];
    } else parts.cash = ['grey', '–'];
    // 4 audits
    const au = (scores || []).filter((a) => a.restaurant_id === r.id && a.last_score != null);
    // fresh board I (owner decision 6): outside audits drive the light; self-checks only show, labelled
    const outA = au.filter((a) => !a.self_check), selfA = au.filter((a) => a.self_check);
    if (au.some((a) => a.last_failed)) parts.audit = ['red', trText('Failed - critical')];
    else if (outA.length) { const lo = Math.min(...outA.map((a) => Number(a.last_score))); parts.audit = [lo < 60 ? 'red' : lo < 80 ? 'amber' : 'green', `${Math.round(lo)}%`]; }
    else if (selfA.length) { const lo = Math.min(...selfA.map((a) => Number(a.last_score))); parts.audit = [lo < 60 ? 'amber' : 'grey', `${Math.round(lo)}% · ${trText('self-assessment')}`]; }
    else parts.audit = ['grey', trText('No audit in 30 days')];
    // 5 people
    const ser = (alerts || []).filter((a) => a.restaurant_id === r.id && /has expired|decide now|Cannot work yet|contract has ended/.test(a.what)).length;
    const sk = (sick || []).filter((s) => s.restaurant_id === r.id).length;
    parts.people = [ser ? 'red' : sk ? 'amber' : 'green', [ser && (ser === 1 ? trText('1 issue to decide') : trText('{n} issues to decide').replace('{n}', ser)), sk && `${sk} ${trText('off sick today')}`].filter(Boolean).join(' · ') || trText('OK')];
    const light = worst(Object.values(parts).map((p) => p[0]));
    return { r, x, parts, light, lost };
  });
  const cell = (p, href) => `<td class="wrap">${lightDot(p[0])} <a href="${href}" data-raw>${esc(srNums(p[1]))}</a></td>`;
  const href = (r, x) => ({ sales: x?.closed ? `#/cc?r=${r.id}` : `#/end?r=${r.id}&d=${y}`, labour: `#/cc/labour?r=${r.id}`, cash: `#/cc/cash?r=${r.id}`, audit: `#/audits?r=${r.id}`, people: '#/tasks' });
  const PART = [['sales', 'Against plan'], ['labour', 'Labour'], ['cash', 'Cash and controls'], ['audit', 'Audits'], ['people', 'People']];
  const salesTxt = (x) => (x?.closed ? `<b>${rsd(x.net_sales)}</b> RSD<br><span class="muted">${x.covers ?? '–'} ${trText('covers')} · ${rsd(x.avg_spend)}</span>` : '–');
  const rowsHtml = lines.map(({ r, x, parts, light }) => `<tr><td data-raw>${lightDot(light)} <b>${esc(r.name)}</b></td>
    <td class="wrap">${salesTxt(x)}</td>${PART.map(([k]) => cell(parts[k], href(r, x)[k])).join('')}</tr>`).join('');
  // Phones: one card per restaurant, every light with its reason on its own line (Zsolt 17 Dec: no sideways scrolling).
  const cardsHtml = lines.map(({ r, x, parts, light }) => `<div class="card briefcard"><div class="row" style="align-items:baseline"><span data-raw>${lightDot(light)} <b>${esc(r.name)}</b></span><span class="spacer"></span><span>${x?.closed ? `<b>${rsd(x.net_sales)}</b> RSD` : '–'}</span></div>
    ${x?.closed ? `<div class="muted" style="font-size:13px;margin:2px 0 6px">${x.covers ?? '–'} ${trText('covers')} · ${trText('avg spend')} ${rsd(x.avg_spend)}</div>` : ''}
    ${PART.map(([k, t]) => `<a class="bline" href="${href(r, x)[k]}">${lightDot(parts[k][0])}<span><span class="muted">${trText(t)}</span> <span data-raw>${esc(srNums(parts[k][1]))}</span></span></a>`).join('')}</div>`).join('');
  const NOTE = [['note_incidents', 'Incidents'], ['note_service', 'Service and guests'], ['note_kitchen', 'Kitchen'], ['note_staff', 'Staff'], ['note_maintenance', 'Maintenance']];
  const noteHtml = (notes || []).flatMap((n) => NOTE.filter(([k]) => (n[k] || '').trim()).map(([k, t]) => `<div class="card"><p class="muted" style="margin:0 0 4px" data-raw>${esc(rests.find((r) => r.id === n.restaurant_id)?.name || '')} · ${trText(t)}</p><p style="margin:0;white-space:pre-wrap" data-raw>${esc(n[k])}</p></div>`)).join('');
  const reds = lines.filter((l) => l.light === 'red').length, ambers = lines.filter((l) => l.light === 'amber').length, greens = lines.filter((l) => l.light === 'green').length;
  if (mode === 'today') {
    // Today (Zsolt 17 Dec, "looks like a spreadsheet"): the group's numbers big on top, then one card per restaurant
    // with its light and why; the full table is in Reports.
    const closed = lines.filter((l) => l.x?.closed);
    const withCov = closed.filter((l) => Number(l.x.covers) > 0);
    const cov = withCov.reduce((a, l) => a + Number(l.x.covers), 0), covS = withCov.reduce((a, l) => a + (Number(l.x.net_sales) || 0), 0);
    const labS = closed.filter((l) => l.x.labour_pct != null).reduce((a, l) => a + Number(l.x.net_sales || 0), 0);
    const lab = labS ? closed.filter((l) => l.x.labour_pct != null).reduce((a, l) => a + Number(l.x.labour_pct) * Number(l.x.net_sales || 0), 0) / labS : null;
    const tgtS = closed.filter((l) => l.x.labour_target != null).reduce((a, l) => a + Number(l.x.net_sales || 0), 0);
    const tgt = tgtS ? closed.filter((l) => l.x.labour_target != null).reduce((a, l) => a + Number(l.x.labour_target) * Number(l.x.net_sales || 0), 0) / tgtS : null;
    const vB = totB ? pct(totSB, totB) : null, vW = totLw ? pct(totSLw, totLw) : null;
    const part = (n, all) => (n < all ? ` <span class="muted">(${n}/${all})</span>` : '');
    const nB = lines.filter((l) => l.x?.closed && Number(l.x.budget_sales) > 0).length;
    const cls = (v) => (v == null ? '' : v >= 0 ? 'good' : v < -5 ? 'bad' : '');
    const known = lines.filter((l) => !l.lost).length;
    const hero = `<div class="kpis hero">
      <div class="kpi"><span class="k">${trText('Sales')}</span><span class="v">${rsd(totS)} <small>RSD</small></span>
        <span class="d">${closed.length < known ? `<span class="bad">${trText('{n} of {m} closed').replace('{n}', closed.length).replace('{m}', known)}</span>${vB != null || vW != null ? ' · ' : ''}` : ''}${vB != null ? `<span class="${cls(vB)}">${sgn(vB)} ${trText('vs budget')}</span>${part(nB, closed.length)}` : ''}${vB != null && vW != null ? ' · ' : ''}${vW != null ? `<span class="${cls(vW)}">${sgn(vW)} ${trText('vs last week')}</span>` : ''}${vB == null && vW == null && closed.length === known ? '&nbsp;' : ''}</span></div>
      <div class="kpi"><span class="k">${trText('Covers')}</span><span class="v">${cov ? rsd(cov) : '–'}</span><span class="d">${cov ? `${trText('avg spend')} ${rsd(covS / cov)} RSD` : '&nbsp;'}</span></div>
      <div class="kpi"><span class="k">${trText('Labour')}</span><span class="v ${lab != null && tgt != null && lab > tgt + 2 ? 'bad' : ''}">${lab != null ? lab.toFixed(1) + '%' : '–'}</span><span class="d">${tgt != null ? `${trText('target')} ${tgt.toFixed(0)}%` : trText('of sales')}${closed.some((l) => Number(l.x.missing_rates) > 0) ? ` · <span class="bad">${trText('pay rates missing')}</span>` : closed.some((l) => Number(l.x.unconfirmed_hours) > 0) ? ` · ${trText('provisional')}` : ''}</span></div>
      <div class="kpi"><span class="k">${trText('Restaurants')}</span><span class="v lights">${lightDot('green')}${greens} ${lightDot('amber')}${ambers} ${lightDot('red')}${reds}</span>
        <span class="d">${reds + ambers ? (reds + ambers === 1 ? trText('1 needs a look') : trText('{n} need a look').replace('{n}', reds + ambers)) : trText('All on track')}</span></div></div>`;
    const ord = { red: 0, amber: 1, grey: 2, green: 3 };
    const cards = [...lines].sort((a, b) => ord[a.light] - ord[b.light] || a.r.name.localeCompare(b.r.name)).map(({ r, x, parts, light, lost }) => {
      const why = PART.filter(([k]) => ['red', 'amber'].includes(parts[k][0])).map(([k, t]) => `<a href="${href(r, x)[k]}" class="${parts[k][0]}">${lightDot(parts[k][0])} <b>${trText(t)}</b> <span data-raw>${esc(srNums(parts[k][1]))}</span></a>`).join('');
      const vb = x?.closed && Number(x.budget_sales) ? pct(Number(x.net_sales), Number(x.budget_sales)) : null;
      return `<div class="card rcard l-${light}"><div class="rhead"><span class="rname" data-raw>${lightDot(light)} ${esc(r.name)}</span><span class="spacer"></span>
          <a class="rsales" href="${href(r, x).sales}">${x?.closed ? `${rsd(x.net_sales)} <small>RSD</small>` : `<span class="${lost ? 'muted' : 'bad'}">${trText(lost ? 'could not load' : 'Not closed')}</span>`}</a></div>
        ${x?.closed ? `<div class="muted rsub">${x.covers ?? '–'} ${trText('covers')} · ${trText('avg spend')} ${rsd(x.avg_spend)}${vb != null ? ` · <span class="${cls(vb)}">${sgn(vb)} ${trText('vs budget')}</span>` : ''}</div>` : ''}
        ${why ? `<div class="rwhy">${why}</div>` : lost ? '' : `<p class="rok">${trText('All on track')}</p>`}
        <div class="rchips">${PART.filter(([k]) => !['red', 'amber'].includes(parts[k][0])).map(([k, t]) => `<a href="${href(r, x)[k]}" title="${esc(srNums(parts[k][1]))}">${lightDot(parts[k][0])} ${trText(t)}</a>`).join('')}</div></div>`;
    }).join('');
    return `<section aria-labelledby="h-brief" class="brief brief2"><h2 id="h-brief">${trText('Yesterday')} <span class="muted" style="font-size:15px;font-weight:400">${dayLabel(y)}</span></h2>
      ${repFailNote(rows)}${hero}<div class="rcards">${cards}</div>
      <p class="muted" style="font-size:13px;margin-top:8px">${trText('Tap a line to open it.')} <a href="#/cc">${trText('Full table in Reports')} ›</a></p>
      ${noteHtml ? `<details class="todo-fold"><summary><h3 style="margin:8px 0">${trText('Last night\'s notes')}</h3></summary><div class="list">${noteHtml}</div></details>` : ''}
    </section>`;
  }
  return `<section aria-labelledby="h-brief" class="brief"><h2 id="h-brief">${trText('Morning brief')} <span class="muted" style="font-size:15px;font-weight:400">${dayLabel(y)}</span></h2>
    <p style="margin:0 0 10px">${lightDot('green')} ${greens} &nbsp; ${lightDot('amber')} ${ambers} &nbsp; ${lightDot('red')} ${reds}
      &nbsp;·&nbsp; ${trText('Sales')} <b>${rsd(totS)}</b> RSD${totB ? ` (${sgn(pct(totSB, totB))} ${trText('vs budget')})` : ''}${totLw ? ` · ${sgn(pct(totSLw, totLw))} ${trText('vs last week')}` : ''}</p>
    ${repFailNote(rows)}<div class="briefcards">${cardsHtml}</div><div class="grid-wrap brieftable"><table class="board"><thead><tr><th>${trText('Restaurant')}</th><th>${trText('Sales')}</th><th>${trText('Against plan')}</th><th>${trText('Labour')}</th><th>${trText('Cash and controls')}</th><th>${trText('Audits')}</th><th>${trText('People')}</th></tr></thead><tbody>${rowsHtml}</tbody></table></div>
    ${noteHtml ? `<details class="todo-fold"><summary><h3 style="margin:8px 0">${trText('Last night\'s notes')}</h3></summary><div class="list">${noteHtml}</div></details>` : ''}
  </section>`;
}
// Lafayette Group > Today (Zsolt 17 Dec): opens first for owners, CEO and group HR. Owners and the CEO get the
// morning brief; everyone here gets what needs them and any survey sent to them.
async function showGroupToday() {
  if (!groupPages().some(([h]) => h === '/g/today')) return noAccess();
  view.className = '';
  const picked = pickedRest()?.kind !== 'head_office' ? pickedRest() : null;
  const rests = (me.restaurants || []).filter((r) => r.kind !== 'head_office' && !r.closed && (!picked || r.id === picked.id));
  const ownerish = isOwner() || !!me.is_ceo;
  const dateLine = parseYmd(businessDay()).toLocaleDateString('en-GB', { weekday: 'long', day: 'numeric', month: 'long' });
  // One restaurant picked: who is on, who is late and last night's notes, as on its own Today.
  const glanceP = picked && isManagerOf(picked.id) ? managerGlance([picked]).catch((e) => { console.error(e); return { html: '', late: '' }; }) : { html: '', late: '' };
  itemsFailed = null;
  const [brief, allItems, svs, news, setup] = await Promise.all([
    ownerish ? ownerBrief(rests).catch((e) => { console.error(e); return ''; }) : '',
    groupInbox(),
    mySurveys(),
    me.person_id ? q(sb.from('notifications').select('id, title_en, body_en, title_sr, body_sr, url, created_at').eq('person_id', me.person_id)
      .is('read_at', null).order('created_at', { ascending: false }).limit(8)).catch(() => []) : [],
    isOwner() ? q(sb.rpc('setup_report')).catch(() => []) : []]);
  const left = Array.isArray(setup) ? setup.filter((x) => x.done === false).length : 0;
  const items = forPicked(allItems), glance = await glanceP;
  view.innerHTML = `<p class="eyebrow">${esc(picked?.name || 'Lafayette Group')} · ${dateLine}</p><h1>Hello, <span data-raw>${esc(me.full_name.split(' ')[0])}</span></h1>
    ${svs.length ? `<div class="list" style="margin-bottom:16px">${surveyCards(svs)}</div>` : ''}
    ${newsSection(news || [])}
    ${glance.late}
    ${left ? `<div class="list" style="margin-bottom:16px"><a class="card item linkcard" href="#/settings?g=setup"><div class="t"><b>${trText('Settings only you can fill: {n} left').replace('{n}', left)}</b></div><span class="chev">›</span></a></div>` : ''}
    ${brief}
    ${ownerish && ccRestaurants().length ? '<div id="g-month"></div>' : ''}
    ${topTasks(items)}
    ${glance.html}`;
  wireNews();
  bindWaiting();
  bindDecisions(view, () => render());
  // Package W: the month-end forecast, filled in after the page shows.
  const slot = $('#g-month');
  if (slot) loadMonthForecast(ccRestaurants().filter((r) => !picked || r.id === picked.id)).then((mf) => {
    if (!slot.isConnected || !mf.list.length) return;
    slot.innerHTML = `<section><h2>${esc(monthName(mf.m0))}</h2>${repFailNote(mf.rows)}${forecastKpis(mf.total, false)}${closedDaysNote(mf.total)}
      <p><a href="#/cc?open=forecast&r=all">${trText('Month forecast by restaurant')} ›</a></p></section>`;
  }).catch((e) => console.error(e));
}
const unclosedDays = () => q(sb.rpc('unclosed_days')).then((r) => r || []).catch(() => []);
async function ownerAttention(managed) {
  const bd = businessDay(), y = addDays(bd, -1), ids = managed.map((r) => r.id);
  const rname = (id) => esc(managed.find((r) => r.id === id)?.name || '');
  const lastMon = addDays(monday(bd), -7), salesIds = new Set(reportRestaurants().map((r) => r.id));
  const slipsP = q(sb.rpc('slips_to_check')).catch(() => []);
  const handP = allRows(() => sb.rpc('hand_hours', { p_from: lastMon, p_to: addDays(lastMon, 6) })).catch(() => []);
  const zgP = Promise.all(ids.filter((id) => salesIds.has(id)).map((id) => q(sb.rpc('z_gaps', { rid: id, p_from: isOwner() ? Z_SINCE : addDays(bd, -7), p_to: y })).then((r) => [id, r || []]).catch(() => [id, []])));
  const [yrep, rates, items, audit, alerts, wage, pclosed, gs, usage] = await Promise.all([
    loadFirstCloses().then(() => q(sb.rpc('report', { d_from: y, d_to: y, only_rid: null }))).catch((e) => { console.error(e); return null; }),
    q(sb.from('pay_rates').select('person_id, set_by, set_at').eq('status', 'pending')).catch(() => []),
    q(sb.from('pay_changes').select('person_id, requested_by, created_at').eq('status', 'pending')).catch(() => []),
    q(sb.rpc('audit_attention')).catch(() => []),
    seriousAlerts(),
    q(sb.rpc('min_wage_now')).catch(() => null),
    q(sb.from('payroll_closes').select('restaurant_id, month').eq('month', addDays(bd.slice(0, 8) + '01', -1).slice(0, 8) + '01')).catch(() => []),
    q(sb.from('group_settings').select('cash_tolerance')).catch(() => []),
    isOwner() ? q(sb.rpc('db_usage')).catch(() => null) : null,
  ]);
  const slips = await slipsP;
  const tol = Number(gs?.[0]?.cash_tolerance ?? 300) || 300;
  const out = [];
  const add = (kind, since, href, title, sub, more = {}) => out.push(inboxItem(kind, since, { href, title, sub, ...more }));
  const oldest = (list, k) => list.map((x) => dayOf(x[k])).filter(Boolean).sort()[0] || null;
  // Money first: yesterday's close, cash and sign-offs, sales against budget, labour.
  if (yrep == null) add('failed', null, '#/g/today', trText('Yesterday\'s figures could not load'), trText('Try again in a minute. This is not a missing close.'));
  else for (const r of managed) {
    // group HR has no sales access: report() returns nothing for them, which is not the same as "not closed" (round 12)
    if (r.kind === 'head_office' || !salesIds.has(r.id) || notYet(r.id, y)) continue;
    const x = (yrep || []).find((z) => z.restaurant_id === r.id && z.business_date === y);
    if (!x || !x.closed) { add('close', bd, `#/close?r=${r.id}&d=${y}`, `${rname(r.id)}: ${trText('yesterday is not closed')}`, trText('No end-of-day close for yesterday')); continue; }
    if (Number(x.signoffs_refused)) add('cash', bd, `#/cc/cash?r=${r.id}`, `${rname(r.id)}: ${trText('a close was refused by the witness or approver')}`, trText('Check the cash with the GM'));
    for (const k of cashChecks(x, tol)) add('cash', bd, `#/cc/cash?r=${r.id}`, `${rname(r.id)}: ${esc(k.t)}`, trText('Check the cash with the GM'));
    const b = Number(x.budget_sales);
    if (b && Number(x.net_sales) < b * 0.9) add('other', bd, `#/cc?r=${r.id}`, `${rname(r.id)}: ${trText('sales {p}% below budget').replace('{p}', Math.round((1 - Number(x.net_sales) / b) * 100))}`, `${rsd(x.net_sales)} / ${rsd(b)} RSD`);
    if (x.labour_pct != null && x.labour_target != null && Number(x.labour_pct) > Number(x.labour_target) + 2) add('other', bd, `#/cc/labour?r=${r.id}`, `${rname(r.id)}: ${trText('labour {p}% of sales').replace('{p}', Number(x.labour_pct).toFixed(1))}`, trText('Target {p}%').replace('{p}', Number(x.labour_target).toFixed(1)));
  }
  if (isOwner()) for (const [id, ds] of Object.entries((await unclosedDays()).reduce((m, x) => ({ ...m, [x.restaurant_id]: [...(m[x.restaurant_id] || []), x.business_date] }), {})))
    add('close', addDays(ds[0], 1), `#/end?r=${id}&d=${ds[0]}`, `${rname(id)}: ${trText(ds.length === 1 ? '1 day older than a week is not closed' : '{n} days older than a week are not closed').replace('{n}', ds.length)}`, `${trText('Oldest')}: ${dayLabel(ds[0])}`);
  // Next month's sales budget, from the 20th: the comparisons are empty without it.
  if (isOwner() && Number(bd.slice(8, 10)) >= 20) {
    const nm = addMonths(bd.slice(0, 8) + '01', 1);
    const set = await q(sb.from('restaurant_budgets').select('restaurant_id, sales_budget').eq('month', nm).in('restaurant_id', ids)).catch(() => null);
    const no = set ? managed.filter((r) => r.kind !== 'head_office' && !set.some((x) => x.restaurant_id === r.id && x.sales_budget != null)) : [];
    if (no.length) add('other', bd, `#/people?r=${no[0].id}&budget=1`, trText('Next month\'s sales budget is not set'), `<span data-raw>${no.map((r) => esc(r.name)).join(', ')}</span>`);
  }
  // Card slips nobody compared with the typed total for over two days (fresh board A).
  for (const id of ids) { const old = (slips || []).filter((x) => x.restaurant_id === id && x.business_date < addDays(bd, -1)); if (old.length) add('slip', addDays(old[0].business_date, 1), `#/end?r=${id}&d=${old[0].business_date}&at=takings`, `${rname(id)}: ${old.length === 1 ? trText('1 close not checked by a second person') : trText('{n} closes not checked by a second person').replace('{n}', old.length)}`, trText('A manager or the witness compares the slip and Z report photos with the typed figures')); }
  // fresh board I: hours typed by hand (not from the clock) last week, with who typed and who confirmed them
  const hand = await handP;
  for (const id of ids) { const hs = hand.filter((x) => x.restaurant_id === id); if (hs.length)
    add('other', addDays(lastMon, 7), `#/handhours?from=${lastMon}&r=${id}`, `${rname(id)}: ${trText('{n} rows of hours typed by hand last week').replace('{n}', hs.length)}`,
      `${n2(hs.reduce((t, x) => t + Number(x.hours || 0), 0))} h · ${trText('who typed and who confirmed them')}`); }
  // fresh board N8: Z numbers repeated or skipped. Owners keep the line until one of them explains it.
  const zg = await zgP;
  for (const [id, bad] of zg) { if (bad.length)
    add('cash', addDays(bad[0].business_date, 1), isOwner() ? `#/cc/cash?r=${id}` : `#/end?r=${id}&d=${bad[0].business_date}&at=takings`, `${rname(id)}: ${trText('Z numbers missing, repeated or skipped')}`, bad.slice(0, 5).map((x) => `${dayLabel(x.business_date)} ${x.problem === 'missing' ? trText('no Z number') : `Z ${esc(x.z_number || '')}`}`).join(' · ') + (bad.length > 5 ? ` · +${bad.length - 5}` : '')); }
  // Decisions only an owner or group HR takes.
  const myRateList = (rates || []).filter((r) => r.set_by !== me.person_id && r.person_id !== me.person_id), myRates = myRateList.length;
  if (myRates) add('approve', oldest(myRateList, 'set_at'), '#/hr/pay', myRates === 1 ? trText('1 pay rate waits for your approval') : trText('{n} pay rates wait for your approval').replace('{n}', myRates), trText('Approve or turn down'));
  const myItemList = (items || []).filter((r) => r.requested_by !== me.person_id && r.person_id !== me.person_id), myItems = myItemList.length;
  if (myItems) add('approve', oldest(myItemList, 'created_at'), '#/hr/pay', myItems === 1 ? trText('1 advance or deduction waits for approval') : trText('{n} advances or deductions wait for approval').replace('{n}', myItems), trText('Approve or reject'));
  const day = Number(bd.slice(8, 10));
  const open = managed.filter((r) => r.kind !== 'head_office' && !notYet(r.id, addDays(bd.slice(0, 8) + '01', -1)) && !(pclosed || []).some((c) => c.restaurant_id === r.id));
  if (day >= 5 && open.length) add(day >= 10 ? 'pay_blocked' : 'approve', addDays(bd.slice(0, 8) + '01', 4), '#/hr/payroll', trText('Last month\'s payroll is not closed'), open.map((r) => rname(r.id)).join(', '));
  if (wage && wage.amount == null) add('approve', null, '#/settings?g=law', trText('The minimum hourly wage is not set'), trText('Payroll cannot check pay against the legal minimum'));
  // Audits: one line, and only when something needs an owner.
  if (audit?.length) {
    const WHY = { critical: 'critical failure in the last 7 days', overdue: 'overdue critical action', repeat: 'repeat failure', stale: 'no independent audit for 60 days' };
    const why = audit.filter((a) => a.kind !== 'recurring').reduce((m, a) => (m.set(a.restaurant_id, [...(m.get(a.restaurant_id) || []), trText(WHY[a.kind])]), m), new Map());
    const rec = audit.find((a) => a.kind === 'recurring');
    const sub = [...why].map(([id, list]) => `<span data-raw>${rname(id) || esc(auditPlace(id)?.name || '')}</span>: ${list.join(', ')}`);
    if (rec) sub.push(trText('Recurring problems: {n}').replace('{n}', rec.n));
    add(audit.some((a) => a.kind === 'critical' || a.kind === 'overdue') ? 'fix' : 'audit', null, why.size ? `#/audits?r=${[...why.keys()][0]}` : '#/cc/audits', trText('Audits'), sub.join(' · '), { audits: true });
  }
  // People: only what can stop someone working or costs a deadline.
  const serious = (alerts || []).filter((a) => /has expired|decide now|Cannot work yet|contract has ended/.test(a.what));
  // Someone on today's rota without valid papers is a risk today; the rest can wait until later in the day.
  const onToday = serious.length ? new Set(await q(sb.from('shifts').select('person_id').in('restaurant_id', ids).eq('work_date', bd).eq('kind', 'work')).then((r) => (r || []).map((x) => x.person_id)).catch(() => [])) : new Set();
  const risk = (a) => /has expired|Cannot work yet/.test(a.what) && onToday.has(a.person_id);
  for (const [kind, list] of [['papers_today', serious.filter(risk)], ['papers', serious.filter((a) => !risk(a))]]) {
    if (!list.length) continue;
    add(kind, list.filter((a) => a.due && a.days < 0).map((a) => a.due).sort()[0] || null, '#/hr/checks?r=all&w=30',
      list.length === 1 ? trText('1 people issue needs a decision') : trText('{n} people issues need a decision').replace('{n}', list.length),
      `${kind === 'papers_today' ? `${trText('On the rota today')} · ` : ''}${[...new Set(list.map((a) => a.what.replace(/:.*/, '')))].slice(0, 3).map((x) => trText(x)).join(' · ')}`, { people: true });
  }
  // Space on the free plan: when the database or the files pass 70%, it is time to move up (fresh board F).
  if (usage) for (const [k, lim, t] of [['db_mb', 'db_limit_mb', 'Database'], ['files_mb', 'files_limit_mb', 'Photos and files']]) {
    const used = Number(usage[k]) || 0, max = Number(usage[lim]) || 0;
    if (max && used > 0.7 * max) add(used > 0.9 * max ? 'approve' : 'other', null, '#/settings?g=law', `${trText(t)}: ${Math.round(100 * used / max)}% ${trText('of the plan\'s space used')}`, trText('Move to a bigger plan before it is full: when it is full, nobody can clock in.'));
  }
  return out;
}
async function managerTodo(managed, hrOnly = false) {
  const bd = businessDay(), ids = managed.map((r) => r.id), y = addDays(bd, -1), nextWeek = addDays(monday(bd), 7);
  const multi = ids.length > 1;
  const rn = (id) => (multi ? `${esc(managed.find((r) => r.id === id)?.name || '')}: ` : '');
  const none = Promise.resolve([]);
  // Fresh board M: the server orders HR deadlines (late first, then soonest, then missing papers). All are read, to count them by tier.
  const alertsP = q(sb.rpc('hr_alerts_top', { rids: ids, lim: 1000 })).catch(() => []);
  const [closes, open, weeks, reqs, alerts] = await Promise.all(hrOnly ? [none, none, none, none, alertsP] : [
    q(sb.from('daily_closes').select('restaurant_id, business_date').in('restaurant_id', ids).gte('business_date', addDays(bd, -8)).lte('business_date', bd)),
    allRows(() => sb.from('hours').select('restaurant_id, work_date, person_id, edited_by, editors').in('restaurant_id', ids).is('confirmed_by', null)
      .gte('work_date', addDays(bd, -14)).lt('work_date', bd).neq('person_id', me.person_id).order('id')),
    q(sb.from('rota_weeks').select('restaurant_id, status').in('restaurant_id', ids).eq('week_start', nextWeek)),
    allRows(() => sb.from('requests').select('id, restaurant_id, person_id, kind, start_date, end_date, note, reason, swap_agreed_at, swap_person_id, created_at').in('restaurant_id', ids)
      .eq('status', 'pending').neq('person_id', me.person_id).order('start_date').order('id')).then(withFaith),
    alertsP,
  ]);
  const names = reqs.length ? await inChunks([...new Set(reqs.flatMap((r) => [r.person_id, r.swap_person_id]).filter(Boolean))], (c) => sb.from('people').select('id, full_name').in('id', c).order('id')) : [];
  const swaps = reqs.filter((r) => r.kind === 'swap');
  const swapShifts = swaps.length ? await q(sb.from('shifts').select('person_id, work_date, start_at, end_at').in('person_id', swaps.map((r) => r.person_id))
    .gte('work_date', swaps.map((r) => r.start_date).sort()[0]).lte('work_date', swaps.map((r) => r.end_date).sort().pop()).eq('kind', 'work').order('start_at')).catch(() => []) : [];
  const items = [];
  const hrNow = Number(nowBG().slice(11, 13));
  const line = (kind, since, href, title, sub, tag) => items.push(inboxItem(kind, since, { href, title, sub, tag }));
  const onToday = alerts.length ? new Set(await q(sb.from('shifts').select('person_id').in('restaurant_id', ids).eq('work_date', bd).eq('kind', 'work')).then((r) => (r || []).map((x) => x.person_id)).catch(() => [])) : new Set();
  // Package T: people who asked to have their hours fixed.
  if (!hrOnly) {
    const fixes = await q(sb.from('hour_fix_requests').select('id, restaurant_id, person_id, work_date, note, created_at').in('restaurant_id', ids).eq('status', 'open').neq('person_id', me.person_id).order('work_date')).then((r) => r || []).catch(() => []);
    const who = fixes.length ? await inChunks([...new Set(fixes.map((f) => f.person_id))], (c) => sb.from('people').select('id, full_name').in('id', c).order('id')).catch(() => []) : [];
    for (const f of fixes) line('fix', dayOf(f.created_at), `#/end?r=${f.restaurant_id}&d=${f.work_date}&at=hours`, `${rn(f.restaurant_id)}${trText('Hours to fix')}: <span data-raw>${esc(who.find((p) => p.id === f.person_id)?.full_name || '')}</span>`, `${dayLabel(f.work_date)} · <span data-raw>${esc(f.note)}</span>`, trText('To answer'));
  }
  // Closes where someone named me as witness or approver: confirm it was me (panel round 1).
  const mySigns = await q(sb.from('close_signoffs').select('id, restaurant_id, business_date, role, asked_at').eq('person_id', me.person_id).is('answer', null).order('asked_at')).then((r) => r || []).catch(() => []);
  for (const x of mySigns) line('signoff', dayOf(x.asked_at), `#/signoff?id=${x.id}`, `${trText('Confirm the close')}: ${esc((me.restaurants || []).find((r) => r.id === x.restaurant_id)?.name || '')}`, `${trText(SIGN_ROLE[x.role] || x.role)} · ${dayLabel(x.business_date)}`, trText('To confirm'));
  // After 22:00 tonight's close comes first.
  if (!hrOnly && (hrNow >= 22 || hrNow < 6)) for (const id of ids.filter((x) => !closes.some((c) => c.restaurant_id === x && c.business_date === bd))) line('close', bd, `#/end?r=${id}&d=${bd}`, `${rn(id)}${trText('Close tonight')}`, trText('Takings, covers and the cash count'), '');
  // Every day of the last week that was not closed, oldest first: a missed Sunday stays here until it is done.
  // Days before the restaurant's first close in that week are left out (a new restaurant starts with yesterday).
  const firsts = hrOnly ? {} : await loadFirstCloses();
  for (const id of hrOnly ? [] : ids) {
    const done = closes.filter((c) => c.restaurant_id === id).map((c) => c.business_date).sort();
    for (let i = 7; i >= 1; i--) {
      const d = addDays(bd, -i);
      if (notYet(id, d) || done.includes(d) || (d !== y && !(firsts?.[id] && d > firsts[id]) && (!done.length || d < done[0]))) continue;
      line('close', addDays(d, 1), `#/end?r=${id}&d=${d}`, `${rn(id)}Close ${dayLabel(d)}`, d === y ? 'Takings, covers and the cash count' : 'Missed: still not closed', 'Not closed');
    }
  }
  // Board R11: older days never closed stay here (GM and group HR) until someone closes them.
  for (const x of await unclosedDays()) line('close', addDays(x.business_date, 1), `#/end?r=${x.restaurant_id}&d=${x.business_date}`,
    `<span data-raw>${esc(x.restaurant)}</span>: ${trText('Close {d}').replace('{d}', dayLabel(x.business_date))}`,
    isOwner() || me.is_group_hr ? trText('Missed for more than 7 days: still not closed') : trText('More than 7 days ago: ask group HR or an owner to close it'), trText('Not closed'));
  const byDay = {};
  // Rows I typed or changed wait for someone else: they are not on my list.
  open.filter((h) => h.edited_by !== me.person_id && !(h.editors || []).includes(me.person_id)).forEach((h) => { const k = h.restaurant_id + '|' + h.work_date; byDay[k] = (byDay[k] || 0) + 1; });
  // Fresh board G: a week with hours to confirm on two or more days is one line that opens the week view.
  const byWeek = {};
  Object.entries(byDay).forEach(([k, n]) => { const [id, d] = k.split('|'); const wk = id + '|' + monday(d); (byWeek[wk] ||= []).push([d, n]); });
  Object.entries(byWeek).sort(([a], [b]) => b.localeCompare(a)).forEach(([k, ds]) => {
    const [id, w] = k.split('|'), n = ds.reduce((a, [, x]) => a + x, 0);
    const since = addDays(ds.map(([d]) => d).sort()[0], 1);
    if (ds.length === 1) { const [d] = ds[0]; line('hours', since, `#/end?r=${id}&d=${d}&at=hours`, `${rn(id)}Confirm hours for ${dayLabel(d)}`, `${n} ${n === 1 ? 'person' : 'people'} to check`, `${n} to check`); return; }
    line('hours', since, `#/weekhours?r=${id}&w=${w}`, `${rn(id)}${trText('Confirm hours for the week of')} ${dayLabel(w)}`, `${ds.length} ${trText('days')} · ${n} ${trText('rows to check')}`, `${n} ${trText('to check')}`);
  });
  // Card slips to compare with the typed terminal total: someone other than the closer (fresh board A).
  const slips = hrOnly ? [] : await q(sb.rpc('slips_to_check')).catch(() => []);
  for (const x of (slips || []).filter((z) => z.can_check && ids.includes(z.restaurant_id)))
    line('slip', addDays(x.business_date, 1), `#/end?r=${x.restaurant_id}&d=${x.business_date}&at=takings`, `${rn(x.restaurant_id)}${trText(Number(x.card_payments) > 0 ? 'Check the card slip' : 'Check the Z report')}: ${dayLabel(x.business_date)}`, `${trText('Closed by')} ${esc(x.closer || '')} · ${rsd(Number(x.card_payments) > 0 ? x.card_terminal : x.net_sales)} RSD`, trText('To check'));
  // Shifts freed by approved leave in the next two weeks: someone has to cover them.
  const openS = hrOnly ? [] : await q(sb.from('open_shifts').select('restaurant_id, work_date').in('restaurant_id', ids).is('filled_at', null)
    .gte('work_date', bd).lte('work_date', addDays(bd, 13)).order('work_date')).catch(() => []);
  for (const id of ids) {
    const os = openS.filter((o) => o.restaurant_id === id);
    if (os.length) line(os[0].work_date <= addDays(bd, 2) ? 'soon' : 'other', null, `#/rota?r=${id}&w=${monday(os[0].work_date)}&cover=1`, `${rn(id)}${os.length === 1 ? trText('1 shift to cover') : trText('{n} shifts to cover').replace('{n}', os.length)}`, `${trText('First one')} ${dayLabel(os[0].work_date)}`, trText('To cover'));
  }
  for (const id of ids) {
    if (hrOnly) break;
    const w = weeks.find((x) => x.restaurant_id === id);
    if (!w || w.status === 'draft') line(nextWeek <= addDays(bd, 3) ? 'soon' : 'other', null, `#/rota?r=${id}&w=${nextWeek}`, `${rn(id)}Publish next week's rota`, `Week of ${dayLabel(nextWeek)}: ${w ? 'draft, staff cannot see it' : 'not started'}`, w ? 'Draft' : 'Not started');
  }
  (alerts || []).filter((a) => ids.includes(a.restaurant_id)).forEach((a) => {
    const when = a.due == null ? 'Missing' : a.days < 0 ? `${-a.days} ${a.days === -1 ? 'day' : 'days'} ago` : a.days === 0 ? 'Today' : `In ${a.days} ${a.days === 1 ? 'day' : 'days'}`;
    const kind = /has expired|Cannot work yet/.test(a.what) && onToday.has(a.person_id) ? 'papers_today' : /has expired|decide now|Cannot work yet|contract has ended/.test(a.what) ? 'papers' : /Probation/.test(a.what) ? 'probation' : 'docs';
    const sec = /certificate|permit|hygiene|cannot work|CROSO|signed|missing/i.test(a.what) ? 'checks' : /contract|probation/i.test(a.what) ? 'contract' : /document/i.test(a.what) ? 'documents' : 'checks';
    line(kind, a.due && a.days < 0 ? a.due : null, `#/person?id=${a.person_id}&section=${sec}`, `${rn(a.restaurant_id)}${esc(alertText(a.what))}: <span data-raw>${esc(a.full_name)}</span>`, a.due ? dayLabel(a.due) : 'Add it on their starter list', when);
  });
  // Leaves with days worked in them, for whoever can fix them (hours at any restaurant count).
  const wol = await q(sb.rpc('worked_on_leave_list')).catch(() => []);
  for (const w of wol || []) {
    if (w.person_id === me.person_id) continue;
    line('other', w.first_day, `#/person?id=${w.person_id}&section=leave`, `${rn(w.restaurant_id)}${esc(trText('Worked during leave'))}: ${esc(w.full_name)}`,
      w.days > 1 ? `${dayLabel(w.first_day)} +${w.days - 1}` : dayLabel(w.first_day), trText('To fix'));
  }
  // HR phase 3: starter checks and monthly HR feedback due in the next 3 days (or late).
  const forms = hrOnly ? [] : await q(sb.rpc('forms_due')).catch(() => 0).then(() => q(sb.from('form_entries')
    .select('id, restaurant_id, person_id, stage, due_on, form_templates(title), people!form_entries_person_id_fkey(full_name)')
    .in('restaurant_id', ids).eq('kind', 'hr').eq('status', 'open').lte('due_on', addDays(bd, 3)).order('due_on'))).catch(() => []);
  for (const f of forms) {
    if (f.person_id === me.person_id) continue;
    const who = f.people?.full_name ? `: ${esc(f.people.full_name)}` : '';
    const what = f.stage === 'day30' ? trText('30 days in') : f.stage === 'probation' ? trText('Probation ends in 14 days') : trText('This month');
    line('form', f.due_on, `#/form?id=${f.id}`, `${rn(f.restaurant_id)}${esc(trText(f.form_templates?.title || 'Form'))}${who}`, `${what} · ${dayLabel(f.due_on)}`,
      f.due_on < bd ? trText('Late') : trText('To fill in'));
  }
  // Fixes that wait for my check (the server says whose turn it is).
  if (!hrOnly) for (const f of await verifyWaiting()) if (ids.includes(f.restaurant_id)) line('approve', null, `#/audits?r=${f.restaurant_id}`, `${rn(f.restaurant_id)}${trText('Verify a corrective action')}: <span data-raw>${esc(actionLabel(f))}</span>`, trText(AUD_SEV[f.severity] || 'Minor'), trText('To check'));
  // HR phase 4: audits started and not finished, fixes waiting, and checklists not done for a week.
  const audIds = hrOnly ? [] : ids.filter((id) => auditsFor(id).length);
  if (audIds.length) {
    const [aOpen, aFix, aSc] = await Promise.all([
      q(sb.from('form_entries').select('id, restaurant_id, created_at, independent, started_by, form_templates(key, title, title_sr)').in('restaurant_id', audIds).eq('kind', 'audit').eq('status', 'open')).catch(() => []),
      q(sb.from('audit_fixes').select('id, restaurant_id, label, label_sr, assignee, due_at, status, fixed_by, created_at').in('restaurant_id', audIds).in('status', ['open', 'verify']).order('created_at')).catch(() => []),
      q(sb.rpc('audit_scores', { d_from: addDays(bd, -365), d_to: bd })).catch(() => []),
    ]);
    for (const a of aOpen.filter((x) => !x.independent || x.started_by === me.person_id)) line('audit', dayOf(a.created_at), `#/form?id=${a.id}`, `${rn(a.restaurant_id)}${trText('Finish the audit')}: ${esc(auditTitle(a.form_templates))}`, `${trText('Started')} ${dayLabel(belgradeTime(a.created_at).slice(0, 10))}`, trText('Started'));
    for (const id of audIds) {
      const gm = me.roles.some((r) => r.role === 'gm' && (r.restaurant_id === id || r.restaurant_id === null));
      const fx = aFix.filter((f) => f.restaurant_id === id && f.status === 'open');
      const late = fx.filter((f) => f.due_at && Date.parse(f.due_at) < Date.now() && (gm || f.assignee === me.person_id));
      for (const f of late) line('fix', dayOf(f.due_at), `#/audits?r=${id}`, `${rn(id)}${trText('Overdue corrective action')}: <span data-raw>${esc(actionLabel(f))}</span>`, `${trText('Deadline')} ${auditWhen(f.due_at)}`, trText('Overdue'));
      if (fx.length > late.length) line('audit', dayOf(fx[0].created_at), `#/audits?r=${id}`, `${rn(id)}${trText('Open corrective actions: {n}').replace('{n}', fx.length - late.length)}`, `${trText('Oldest')} ${dayLabel(belgradeTime(fx[0].created_at).slice(0, 10))}`, trText('To fix'));
      for (const t of auditsFor(id)) {
        if (aOpen.some((a) => a.restaurant_id === id && a.form_templates?.key === t.key)) continue;
        const sc = aSc.filter((x) => x.restaurant_id === id && x.key === t.key).sort((a, b) => (a.last_at < b.last_at ? 1 : -1))[0];
        const days = sc ? Math.round((Date.parse(bd) - Date.parse(belgradeTime(sc.last_at).slice(0, 10))) / 864e5) : null;
        const every = /^audit_(kitchen|bar|pastry)$/.test(t.key) ? 7 : 30;
        if (days == null || days >= every) line('audit', days == null ? null : addDays(bd, every - days), `#/audits?r=${id}`, `${rn(id)}${esc(auditTitle(t))}`, days == null ? trText('Not done in the app yet') : trText('Last done {n} days ago').replace('{n}', days), trText('Due'));
      }
    }
  }
  const nameOf = (id) => names.find((p) => p.id === id)?.full_name || 'Someone';
  // Every waiting request is decided in place: its card keeps Approve and Decline.
  for (const r of reqs) {
    const n = Math.round((parseYmd(r.start_date) - parseYmd(bd)) / 864e5);
    const o = reqs.filter((x) => x.id !== r.id && x.restaurant_id === r.restaurant_id && x.start_date <= r.end_date && x.end_date >= r.start_date).length;
    const swapLine = r.kind === 'swap' && r.swap_person_id ? `<span style="display:block"><b><span data-raw>${esc(nameOf(r.person_id))}</span> → <span data-raw>${esc(nameOf(r.swap_person_id))}</span></b>: ${
      (swapShifts || []).filter((x) => x.person_id === r.person_id && x.work_date >= r.start_date && x.work_date <= r.end_date).map((x) => `${dayLabel(x.work_date)} ${hhmm(x.start_at)}–${hhmm(x.end_at)}`).join(', ')}</span>` : '';
    // a request that starts within two days is for now, and comes first
    const soon = n <= 2;
    const item = inboxItem('request', dayOf(r.created_at), { req: true, soon, card: (it) => requestCard(r, (multi ? `${managed.find((x) => x.id === r.restaurant_id)?.name || ''}: ` : '') + nameOf(r.person_id),
      `${swapLine}${it.overdue ? overPill() + ' ' : ''}${it.age == null ? '' : `<span>${ageText(it.age)}</span>. `}${n < 0 ? '' : `<b>${n === 0 ? trText('Starts today') : n === 1 ? trText('Starts tomorrow') : trText('In {n} days').replace('{n}', n)}</b>`}${o ? `${trText('{n} more asked off then').replace('{n}', o)}. ` : ''}<a href="#/rota?r=${r.restaurant_id}&w=${monday(r.start_date)}">See the rota for that week</a>. `) });
    if (soon) item.tier = 'act';
    items.push(item);
  }
  return { items };
}

// A shift worked in another position than the person's usual one shows it.
function shiftText(s, title) {
  const pos = s.job_title && s.job_title !== (typeof title === 'string' ? title : s.job_title) ? ` <small class="pos">${esc(s.job_title)}</small>` : '';
  if (s.kind === 'work') return `<span class="shift">${hhmm(s.start_at)}–${hhmm(s.end_at)}${pos}</span>`;
  if (s.kind === 'annual_leave') return '<span class="shift al">Leave</span>';
  return `<span class="shift off">${KIND_LABEL[s.kind]}</span>`;
}

// ------------------------------------------------------------------ rota (managers)
// Highest position first: the restaurant's own order, else a sensible guess from the title.
function defaultRank(t) {
  const x = (t || '').toLowerCase().trim();
  if (!x) return 99;
  const rules = [[/(general|restaurant|operations) manager|executive chef|direktor/, 10], [/^head chef|chef de cuisine/, 12], [/assistant manager|deputy manager/, 20],
    [/sous chef/, 22], [/manager/, 25], [/supervisor/, 30], [/^head /, 40], [/sommelier|chef de partie/, 50], [/(fish|grill|pastry|breakfast|sauce|cold|hot) chef/, 55],
    [/bartender|waiter|waitress/, 60], [/host/, 65], [/barista|commis/, 70], [/runner|bar back|prep|steward|dishwash/, 80], [/cleaner|porter/, 90]];
  return (rules.find(([re]) => re.test(x)) || [0, 75])[1];
}
function rotaRanker(positions) {
  const m = new Map((positions || []).map((p) => [p.name.trim().toLowerCase(), p.rank]));
  return (t) => m.get((t || '').trim().toLowerCase()) ?? defaultRank(t);
}
// Departments, their groups, who is in which group and the order of positions: one sheet on the rota.
async function rotaSetup(rid, done) {
  let changed = false;
  const close = () => { sheet.hidden = true; sheet.innerHTML = ''; if (changed) done(); };
  const draw = async (msg = '', err = false) => {
    const [depts, groups, members, positions, people] = await Promise.all([
      q(sb.from('departments').select('id, name, section, sort_order').eq('restaurant_id', rid).order('sort_order').order('name')),
      q(sb.from('rota_groups').select('id, department_id, name, sort_order').eq('restaurant_id', rid).order('sort_order').order('name')),
      q(sb.from('rota_group_members').select('person_id, group_id').eq('restaurant_id', rid)),
      q(sb.from('positions').select('id, name, rank').eq('restaurant_id', rid)),
      q(sb.from('people').select('id, full_name, department_id, job_title, end_date').eq('restaurant_id', rid).eq('off_rota', false).order('full_name')),
    ]);
    const today0 = businessDay();
    const active = people.filter((p) => !p.end_date || p.end_date >= today0);
    const pos = [...positions].sort((a, b) => a.rank - b.rank || a.name.localeCompare(b.name));
    const gOf = new Map(members.map((m) => [m.person_id, m.group_id]));
    const rankOf = rotaRanker(positions);
    const arrows = (kind, id, i, n) => `<span class="ord"><button type="button" class="icon sm" data-mv="${kind}" data-id="${id}" data-dir="-1" ${i === 0 ? 'disabled' : ''} aria-label="Move up">↑</button><button type="button" class="icon sm" data-mv="${kind}" data-id="${id}" data-dir="1" ${i === n - 1 ? 'disabled' : ''} aria-label="Move down">↓</button></span>`;
    sheet.innerHTML = `<div class="card wide setup" role="dialog" aria-modal="true" aria-label="Departments and groups"><h2 style="margin-top:0">Departments and groups</h2>
      <p class="muted">The rota lists departments in this order. Inside a department, people without a group come first, then each group. Inside each, the highest position comes first.</p>
      ${msg ? `<div class="${err ? 'error' : 'ok'}" role="status">${esc(msg)}</div>` : ''}
      ${['FOH', 'BOH'].map((sec) => { const sd = depts.filter((d) => d.section === sec); return sd.length ? `<p class="label" style="margin-top:16px">${sec === 'FOH' ? 'Front of house' : 'Back of house'}</p>` + sd.map((d, i) => {
        const gs = groups.filter((g) => g.department_id === d.id);
        const ps = active.filter((p) => p.department_id === d.id).sort((a, b) => rankOf(a.job_title) - rankOf(b.job_title) || a.full_name.localeCompare(b.full_name));
        return `<section class="sdept"><div class="row"><b class="dn">${esc(d.name)}</b><span class="muted" data-raw>${ps.length}</span><span class="spacer"></span>
          <button type="button" class="link" data-ren="${d.id}">Rename</button>${ps.length ? '' : `<button type="button" class="link" data-deldept="${d.id}">Remove</button>`}${arrows('d', d.id, i, sd.length)}</div>
          <div class="sgroups">${gs.map((g, j) => `<span class="sg"><span>${esc(g.name)}</span>${arrows('g', g.id, j, gs.length)}<button type="button" class="icon sm" data-delg="${g.id}" aria-label="Remove group ${esc(g.name)}">×</button></span>`).join('')}
            <form class="addg" data-dept="${d.id}"><input name="g" maxlength="40" placeholder="New group, e.g. Pastry" aria-label="New group in ${esc(d.name)}"><button type="submit">Add group</button></form></div>
          ${gs.length && ps.length ? `<details><summary>Who is in which group</summary><div class="who">${ps.map((p) => `<label class="whorow"><span>${esc(p.full_name)}<small class="muted"> ${esc(p.job_title || '')}</small></span>
            <select data-pg="${p.id}"><option value="">No group</option>${gs.map((g) => `<option value="${g.id}" ${gOf.get(p.id) === g.id ? 'selected' : ''}>${esc(g.name)}</option>`).join('')}</select></label>`).join('')}</div></details>` : ''}
        </section>`; }).join('') : ''; }).join('')}
      <form id="addd" class="row" style="margin-top:14px"><input name="n" maxlength="40" placeholder="New department, e.g. Events" aria-label="New department" required>
        <select name="s" aria-label="Front or back of house"><option value="FOH">Front of house</option><option value="BOH">Back of house</option></select><button type="submit">Add department</button></form>
      <h3>Positions, highest first</h3>
      <div class="poslist">${pos.map((p, i) => `<div class="posrow"><span>${esc(p.name)}</span>${arrows('p', p.id, i, pos.length)}</div>`).join('') || '<p class="muted">No positions yet. Add a position on a person in HR.</p>'}</div>
      <div class="row end" style="margin-top:12px"><button type="button" id="sh-c">Done</button></div></div>`;
    sheet.hidden = false;
    $('#sh-c', sheet).onclick = close; sheet.onclick = (e) => { if (e.target === sheet) close(); };
    const run = async (fn, ok) => { try { await fn(); changed = true; await draw(ok); } catch (e) { await draw(plainError(e), true); } };
    // move up/down: renumber the whole list so the order is always clean
    sheet.querySelectorAll('[data-mv]').forEach((b) => { b.onclick = () => run(async () => {
      const kind = b.dataset.mv, dir = Number(b.dataset.dir);
      const list = kind === 'd' ? depts.filter((d) => d.section === depts.find((x) => x.id === b.dataset.id).section) : kind === 'p' ? pos : groups.filter((g) => g.department_id === groups.find((x) => x.id === b.dataset.id).department_id);
      const i = list.findIndex((x) => x.id === b.dataset.id), o = [...list];
      [o[i], o[i + dir]] = [o[i + dir], o[i]];
      const table = kind === 'd' ? 'departments' : kind === 'p' ? 'positions' : 'rota_groups', col = kind === 'p' ? 'rank' : 'sort_order';
      await Promise.all(o.map((x, k) => q(sb.from(table).update({ [col]: (k + 1) * 10 }).eq('id', x.id))));
    }, ''); });
    sheet.querySelectorAll('[data-ren]').forEach((b) => { b.onclick = () => {
      const d = depts.find((x) => x.id === b.dataset.ren);
      b.closest('.row').querySelector('.dn').outerHTML = `<form class="ren row"><input value="${esc(d.name)}" maxlength="40" aria-label="Department name" required><button type="submit">Save</button></form>`;
      const f = b.closest('.row').querySelector('form.ren'); f.querySelector('input').focus();
      f.onsubmit = (e) => { e.preventDefault(); run(() => q(sb.from('departments').update({ name: f.querySelector('input').value.trim() }).eq('id', d.id)), 'Department renamed.'); };
    }; });
    sheet.querySelectorAll('[data-deldept]').forEach((b) => { b.onclick = () => run(() => q(sb.from('departments').delete().eq('id', b.dataset.deldept)), 'Department removed.'); });
    sheet.querySelectorAll('[data-delg]').forEach((b) => { b.onclick = () => run(() => q(sb.from('rota_groups').delete().eq('id', b.dataset.delg)), 'Group removed. Its people are back in the department without a group.'); });
    sheet.querySelectorAll('form.addg').forEach((f) => { f.onsubmit = (e) => { e.preventDefault(); const n = f.g.value.trim(); if (!n) return;
      const gs = groups.filter((g) => g.department_id === f.dataset.dept);
      run(() => q(sb.from('rota_groups').insert({ restaurant_id: rid, department_id: f.dataset.dept, name: n, sort_order: (gs.length + 1) * 10 })), 'Group added.'); }; });
    $('#addd', sheet).onsubmit = (e) => { e.preventDefault(); const f = e.target;
      run(() => q(sb.from('departments').insert({ restaurant_id: rid, name: f.n.value.trim(), section: f.s.value, sort_order: (depts.length + 1) * 10 })), 'Department added.'); };
    sheet.querySelectorAll('[data-pg]').forEach((s) => { s.onchange = () => run(() => s.value
      ? q(sb.from('rota_group_members').upsert({ person_id: s.dataset.pg, group_id: s.value, restaurant_id: rid }))
      : q(sb.from('rota_group_members').delete().eq('person_id', s.dataset.pg)), 'Saved.'); });
  };
  try { await draw(); } catch (e) { fail(e); }
}

let rotaQuick = false, rotaStatic = null;
async function showRota(params) {
  let mine = managedRestaurants();
  const viewOnly = !mine.length && hrViewRestaurants().length > 0;
  if (viewOnly) mine = hrViewRestaurants();
  if (!mine.length) { return noAccess(); }
  const want = oneRestaurant(mine, params.get('r'), 'Rota');
  if (want === null) return;
  const rid = pageRestaurant(mine, want);
  // Opens on this week (who is on today); planning next week is one tap away.
  const week = monday(/^\d{4}-\d\d-\d\d$/.test(params.get('w') || '') ? params.get('w') : businessDay());
  const end = addDays(week, 6);
  const thisWeek = monday(businessDay());
  const days = Array.from({ length: 7 }, (_, i) => addDays(week, i));
  let warnFailed = false;

  // After saving a cell, the lists that a cell save cannot change (departments, people, positions, groups, usual shifts)
  // are reused for up to 2 minutes, so a save re-reads only the week itself.
  const ckey = `${rid}|${week}`, quick = rotaQuick && rotaStatic?.key === ckey && Date.now() - rotaStatic.at < 120000;
  rotaQuick = false;
  const keep = (i, make) => (quick ? Promise.resolve(rotaStatic.data[i]) : make());
  const [depts, homePeople, weeks, shifts, warnings, notes, plan, asks, positions, rgroups, rmembers, openShifts, recent, guests] = await Promise.all([
    keep(0, () => q(sb.from('departments').select('id, name, section, sort_order').eq('restaurant_id', rid).order('sort_order').order('name'))),
    keep(1, () => q(sb.from('people').select('id, full_name, department_id, end_date, job_title, agency').eq('restaurant_id', rid).eq('off_rota', false).order('full_name'))),
    q(sb.from('rota_weeks').select('id, status, published_at').eq('restaurant_id', rid).eq('week_start', week)),
    q(sb.from('shifts').select('id, person_id, department_id, work_date, kind, start_at, end_at, break_min, job_title').eq('restaurant_id', rid)
      .gte('work_date', week).lte('work_date', end)),
    q(sb.rpc('rota_warnings', { rid, week })).catch((e) => { console.error(e); warnFailed = true; return []; }),
    q(sb.from('rota_notes').select('id, day, kind, title, detail, department_id').eq('restaurant_id', rid).gte('day', week).lte('day', end).order('created_at')),
    q(sb.rpc('rota_plan', { rid, week })).catch((e) => { console.error(e); return []; }),
    q(sb.from('requests').select('id, person_id, kind, start_date, end_date, status, note, reason').eq('restaurant_id', rid)
      .in('kind', ['day_off', 'annual_leave', 'sick', 'paid_leave', 'unpaid_leave', 'maternity']).in('status', ['approved', 'pending']).lte('start_date', end).gte('end_date', week)).then(withFaith),
    // rota order: department, then group, then highest position first (empty until the tables exist)
    keep(8, () => q(sb.from('positions').select('id, name, rank').eq('restaurant_id', rid)).catch(() => [])),
    keep(9, () => q(sb.from('rota_groups').select('id, department_id, name, sort_order').eq('restaurant_id', rid).order('sort_order').order('name')).catch(() => [])),
    keep(10, () => q(sb.from('rota_group_members').select('person_id, group_id').eq('restaurant_id', rid)).catch(() => [])),
    // shifts freed by approved leave, waiting for someone to cover them
    q(sb.from('open_shifts').select('id, department_id, work_date, start_at, end_at, job_title, from_person, reason').eq('restaurant_id', rid)
      .is('filled_at', null).gte('work_date', week).lte('work_date', end).order('work_date').order('start_at')).catch(() => []),
    // the shifts this restaurant uses most (last 4 weeks): one-tap presets in the cell editor
    keep(12, () => q(sb.from('shifts').select('start_at, end_at, break_min').eq('restaurant_id', rid).eq('kind', 'work').gte('work_date', addDays(week, -28)).lt('work_date', week).limit(2000)).catch(() => [])),
    // people lent to this restaurant this week (board 3): they show on the grid under their name and home restaurant
    q(sb.rpc('rota_guests', { rid, week })).catch(() => []),
  ]);
  rotaStatic = { key: ckey, at: quick ? rotaStatic.at : Date.now(), data: { 0: depts, 1: homePeople, 8: positions, 9: rgroups, 10: rmembers, 12: recent } };
  const people = homePeople.concat((guests || []).filter((g) => !homePeople.some((p) => p.id === g.id))
    .map((g) => ({ ...g, guest: true, job_title: [g.job_title, trText('on loan from {x}').replace('{x}', g.home)].filter(Boolean).join(' · ') })));
  const presets = Object.values(recent.reduce((m, x) => { const k = `${hhmm(x.start_at)}-${hhmm(x.end_at)}-${x.break_min || 0}`;
    (m[k] ||= { s: hhmm(x.start_at), e: hhmm(x.end_at), b: x.break_min || 0, n: 0 }).n++; return m; }, {})).sort((a, b) => b.n - a.n).slice(0, 6).sort((a, b) => a.s.localeCompare(b.s));
  // A shift on an approved day off is a warning like any other (red, and it opens the cell).
  for (const a of asks.filter((x) => x.status === 'approved')) {
    for (const sh of shifts.filter((x) => x.person_id === a.person_id && x.kind === 'work' && x.work_date >= a.start_date && x.work_date <= a.end_date)) {
      warnings.push({ person_id: a.person_id, full_name: people.find((p) => p.id === a.person_id)?.full_name || '', work_date: sh.work_date, warning: trText('Has a shift on an approved day off or leave') });
    }
  }
  const wk = weeks[0];
  const status = wk?.status || 'none';
  const readOnly = viewOnly || status === 'locked' || status === 'none';
  const active = people.filter((p) => !p.end_date || p.end_date >= week);
  const cellOf = (pid, d) => shifts.filter((s) => s.person_id === pid && s.work_date === d);
  const askTag = (pid, d) => {
    const a = asks.find((x) => x.person_id === pid && d >= x.start_date && d <= x.end_date);
    if (!a) return '';
    const what = (REQ_LABEL[a.kind] || 'day off').toLowerCase();
    if (a.status === 'approved' && cellOf(pid, d).some((x) => x.kind === 'work')) return `<span class="ask bad">${esc(trText('Works on an approved {x}').replace('{x}', trText(what)))}</span>`;
    return a.status === 'approved' ? `<span class="ask ok">Approved ${what}</span>`
      : a.person_id === me.person_id ? `<span class="ask">Asked: ${what}</span>` : `<button type="button" class="ask" data-req="${a.id}">Asked: ${what} ›</button>`;
  };
  const NOTE_KIND = { event: 'Event', vip: 'VIP', delivery: 'Delivery', maintenance: 'Maintenance', training: 'Training', info: 'Info' };
  const notesRow = `<tr class="notes"><td class="name">Notes for the team</td>${days.map((day) => `<td>${notes.filter((n) => n.day === day).map((n) =>
      `<button type="button" class="note k-${n.kind}" data-note="${n.id}" title="${esc(n.detail || '')}"><b>${NOTE_KIND[n.kind]}</b> <span data-raw>${esc(n.title)}</span></button>`).join('')}
      <button type="button" class="addnote" data-d="${day}" aria-label="Add a note for ${dayLabel(day)}" title="Add a note">+</button></td>`).join('')}<td></td></tr>`;
  const seesPay = plan.some((x) => x.planned_cost != null);
  // Amber just over target, red only when clearly over, so red keeps its meaning.
  const lvl = (v, tg) => (v == null ? '' : Number(v) > tg + 2 ? 'bad' : Number(v) > tg ? 'warn' : '');
  const pendingAsks = asks.filter((a) => a.status === 'pending' && a.person_id !== me.person_id);
  const nameOfP = (id) => people.find((p) => p.id === id)?.full_name || 'Someone';
  const target = Number(plan[0]?.target_pct ?? LABOUR_TARGET);
  const deptHeads = (day, section) => new Set(shifts.filter((s) => s.work_date === day && s.kind === 'work'
      && (depts.find((dp) => dp.id === (s.department_id || people.find((pp) => pp.id === s.person_id)?.department_id))?.section || 'FOH') === section).map((s) => s.person_id)).size;
  const canForecast = me?.strong && me.roles.some((r) => ['gm', 'area_manager', 'owner'].includes(r.role) && (r.restaurant_id === null || r.restaurant_id === rid));
  const planRows = plan.length ? `<tfoot>
    <tr><td class="name">Forecast sales${canForecast ? '<span class="muted" style="display:block;font-size:12px">Tap a day to set it</span>' : ''}</td>${plan.map((x) => `<td class="n">${canForecast
      ? `<button class="link fc ${x.forecast_set ? 'fc-set' : ''}" type="button" data-fc="${x.day}" aria-label="Forecast for ${dayLabel(x.day)}${x.forecast_set ? ', set by hand' : ''}">${x.forecast_sales != null ? rsd(x.forecast_sales) : 'Set'}</button>`
      : `<span class="${x.forecast_set ? 'fc-set' : ''}">${x.forecast_sales != null ? rsd(x.forecast_sales) : '–'}</span>`}${x.forecast_note ? `<span class="muted" style="display:block;font-size:11px">${esc(x.forecast_note)}</span>` : ''}</td>`).join('')}<td class="n">${rsd(plan.reduce((a, x) => a + Number(x.forecast_sales || 0), 0))}</td></tr>
    <tr><td class="name">Forecast covers</td>${plan.map((x) => `<td class="n">${x.forecast_covers != null ? rsd(x.forecast_covers) : '–'}</td>`).join('')}<td></td></tr>
    <tr><td class="name">People on (FOH / BOH)</td>${days.map((day) => `<td class="n">${deptHeads(day, 'FOH')} / ${deptHeads(day, 'BOH')}</td>`).join('')}<td></td></tr>
    <tr><td class="name">Planned hours</td>${plan.map((x) => `<td class="n">${Number(x.planned_hours).toFixed(1)}</td>`).join('')}<td class="n">${plan.reduce((a, x) => a + Number(x.planned_hours), 0).toFixed(1)}</td></tr>
    <tr><td class="name">Sales per planned hour</td>${plan.map((x) => `<td class="n">${x.forecast_sales && Number(x.planned_hours) ? rsd(x.forecast_sales / x.planned_hours) : '–'}</td>`).join('')}<td></td></tr>
    ${seesPay ? `<tr><td class="name">Planned labour %</td>${plan.map((x) => `<td class="n ${lvl(x.planned_pct, target)}">${x.planned_pct != null ? pct(Number(x.planned_pct)) : '–'}</td>`).join('')}<td class="n">${(() => {
      const withF = plan.filter((x) => Number(x.forecast_sales) > 0);
      const fs = withF.reduce((a, x) => a + Number(x.forecast_sales), 0), pc = withF.reduce((a, x) => a + Number(x.planned_cost || 0), 0);
      return fs ? pct(100 * pc / fs) : '–'; })()}</td></tr>` : ''}
  </tfoot>` : '';

  // Inside a department: people without a group first (usually the head of the department), then each group;
  // inside each, the highest position first, then by name.
  const rankOf = rotaRanker(positions);
  const groupOf = new Map(rmembers.map((m) => [m.person_id, m.group_id]));
  const byRank = (a, b) => rankOf(a.job_title) - rankOf(b.job_title) || a.full_name.localeCompare(b.full_name);
  const withSubs = (d, ps) => {
    const gs = rgroups.filter((g) => g.department_id === d.id);
    const subs = [{ id: null, name: '', people: ps.filter((p) => !gs.some((g) => g.id === groupOf.get(p.id))).sort(byRank) }]
      .concat(gs.map((g) => ({ id: g.id, name: g.name, people: ps.filter((p) => groupOf.get(p.id) === g.id).sort(byRank) })));
    return { ...d, subs, people: subs.flatMap((x) => x.people) };
  };
  const groups = [];
  for (const section of ['FOH', 'BOH']) {
    const ds = depts.filter((d) => d.section === section);
    if (!ds.length) continue;
    groups.push({ section: section === 'FOH' ? 'Front of house' : 'Back of house', depts: ds.map((d) => withSubs(d, active.filter((p) => p.department_id === d.id))) });
  }
  const loose = active.filter((p) => !p.guest && !depts.some((d) => d.id === p.department_id));
  if (loose.length) groups.push({ section: 'Other', depts: [withSubs({ id: null, name: 'No department', section: 'FOH' }, loose)] });
  const lent = active.filter((p) => p.guest && !depts.some((d) => d.id === p.department_id));
  if (lent.length) groups.push({ section: trText('On loan'), depts: [withSubs({ id: null, name: trText('From another restaurant'), section: 'FOH' }, lent)] });

  const rows = groups.map((g) => `<tr class="section"><td colspan="9">${g.section}</td></tr>` + g.depts.map((d) =>
    `<tr class="dept"><td colspan="9" data-raw>${esc(d.name)}</td></tr>` + (d.people.length ? d.subs.filter((sg) => sg.people.length).map((sg) => (sg.name ? `<tr class="grp"><td colspan="9" data-raw>${esc(sg.name)}</td></tr>` : '') + sg.people.map((p) => {
      const hrs = days.reduce((a, day) => a + cellOf(p.id, day).reduce((b, s) => b + shiftHours(s), 0), 0);
      return `<tr class="${d.section}"><td class="name" data-raw>${esc(p.full_name)}${p.agency ? ` <small class="pill">${trText('agency')}</small>` : ''}${p.job_title ? `<span class="pos">${esc(p.job_title)}</span>` : ''}</td>` +
        days.map((day) => `<td class="cell ${readOnly ? 'ro' : ''}" data-p="${p.id}" data-d="${day}" data-dept="${d.id || ''}">${cellOf(p.id, day).map((x) => shiftText(x, p.job_title || '')).join('')}${askTag(p.id, day)}${!cellOf(p.id, day).length && !askTag(p.id, day) ? '&nbsp;' : ''}</td>`).join('') +
        `<td class="hrs">${hrs ? hrs.toFixed(1) + ' h' : ''}</td></tr>`;
    }).join('')).join('') : `<tr><td colspan="9" class="muted">Nobody in this department yet</td></tr>`)).join('')).join('');

  // Phones get one day at a time instead of the wide grid.
  const phone = window.matchMedia('(max-width: 640px)').matches;
  const pick = days.includes(params.get('d')) ? params.get('d') : days.includes(today()) ? today() : week;
  const dayView = () => {
    const x = plan.find((p) => p.day === pick);
    const list = groups.map((g) => g.depts.map((d) => d.people.length ? `<p class="label">${esc(d.name)}</p>` + d.subs.filter((sg) => sg.people.length).map((sg) => `${sg.name ? `<p class="sublabel">${esc(sg.name)}</p>` : ''}<div class="list">${sg.people.map((p) => {
      const inner = cellOf(p.id, pick).map((x) => shiftText(x, p.job_title || '')).join('') + askTag(p.id, pick);
      return `<div class="card item cell ${readOnly ? 'ro' : ''}" data-p="${p.id}" data-d="${pick}" data-dept="${d.id || ''}" ${readOnly ? '' : `role="button" tabindex="0" aria-label="${esc(p.full_name)}, ${dayLabel(pick)}: edit"`}><div class="t" data-raw><b>${esc(p.full_name)}</b>${p.job_title ? `<span class="muted">${esc(p.job_title)}</span>` : ''}</div><div>${inner || '<span class="muted">–</span>'}</div></div>`;
    }).join('')}</div>`).join('') : '').join('')).join('');
    return `<div class="daychips" role="group" aria-label="Day">${days.map((d) => `<button type="button" aria-pressed="${d === pick}" class="${d === pick ? 'on' : ''}" data-d="${d}">${DAYS[(parseYmd(d).getDay() + 6) % 7]}<small>${parseYmd(d).getDate()}</small></button>`).join('')}</div>
      <div class="phonenotes">${notes.filter((n) => n.day === pick).map((n) => `<button type="button" class="note k-${n.kind}" data-note="${n.id}"><b>${NOTE_KIND[n.kind]}</b> <span data-raw>${esc(n.title)}</span></button>`).join('')}
        <button type="button" class="link addnote" data-d="${pick}">+ Note for the team</button></div>
      ${x ? `<div class="kpis mini"><div class="kpi"><span class="k">Forecast</span><span class="v">${x.forecast_sales != null ? rsd(x.forecast_sales) : '–'}</span></div>
        <div class="kpi"><span class="k">Planned hours</span><span class="v">${Number(x.planned_hours).toFixed(1)}</span></div>
        ${seesPay ? `<div class="kpi"><span class="k">Labour</span><span class="v ${lvl(x.planned_pct, target)}">${x.planned_pct != null ? pct(Number(x.planned_pct)) : '–'}</span></div>` : ''}</div>` : ''}
      ${list || '<p class="muted">No staff yet. People are added by group HR: ask HR to add them.</p>'}`;
  };
  const canSetUp = me?.acc ? canAt(rid, 'rota_edit', 2) : isManagerOf(rid);
  const restaurantPicker = mine.length > 1 && !pickerCovers(mine.map((r) => r.id))
    ? `<select id="pick-r">${mine.map((r) => `<option value="${r.id}" ${r.id === rid ? 'selected' : ''}>${esc(r.name)}</option>`).join('')}</select>` : '';
  let actions = {
    none: `<button id="start">Start empty</button><button class="primary" id="startcopy">Start from last week</button>`,
    draft: `<button id="copy">Copy last week</button><button class="primary" id="publish">Publish</button>`,
    published: `<button id="unpublish">Back to draft</button><button id="lock">Lock week</button>`,
    // GM or above until the payroll cut-off, group HR after it; the database checks the date.
    locked: (me.is_group_hr || coversRole(['gm', 'area_manager', 'ceo', 'owner'], rid)) ? '<button id="unlock">Reopen week</button>' : '',
  }[status];
  if (viewOnly) actions = status === 'locked' && me.is_group_hr ? '<button id="unlock">Reopen week</button>' : ''; else actions = `<a class="btn" href="#/requests?absent=sick">${trText('Record sickness')}</a>` + actions;

  view.innerHTML = `
    <p class="eyebrow">${esc(mine.find((r) => r.id === rid)?.name || '')}</p>
    <div class="row weekbar"><h1 style="margin:0">Rota</h1>${restaurantPicker ? `<div style="min-width:200px">${restaurantPicker}</div>` : ''}<span class="spacer"></span>
      <button class="icon" id="prev" aria-label="Previous week">‹</button>
      <strong>${phone ? `${parseYmd(week).getDate()}.${parseYmd(week).getMonth() + 1}. – ${parseYmd(end).getDate()}.${parseYmd(end).getMonth() + 1}.` : `${dayLabel(week)} – ${dayLabel(end)}`}</strong>
      <button class="icon" id="next" aria-label="Next week">›</button>
      ${week === thisWeek ? '<button class="link" id="plannext">Plan next week ›</button>' : week !== thisWeek ? '<button class="link" id="thisweek">This week</button>' : ''}</div>
    <div class="row" style="margin:16px 0">
      ${viewOnly ? viewOnlyPill() : ''}<span class="pill ${status}">${{ none: 'Not started', draft: 'Draft: staff cannot see it', published: 'Published', locked: 'Locked' }[status]}</span>${status === 'locked' ? `<span class="muted locknote">${esc(trText(LOCK_RULE))}</span>` : ''}
      ${warnFailed ? `<span class="muted">${esc(trText('Labour rule checks could not load.'))} <button type="button" class="link" onclick="location.reload()">${esc(trText('Try again'))}</button></span>` : ''}
      ${(() => { const chips = `${warnings.length ? `<button type="button" class="chipbtn warn" id="show-warn">${warnings.length} labour rule ${warnings.length === 1 ? 'warning' : 'warnings'}</button>` : ''}
      ${pendingAsks.length ? `<button type="button" class="chipbtn" id="show-asks">${pendingAsks.length} ${pendingAsks.length === 1 ? 'request' : 'requests'} waiting</button>` : ''}
      ${openShifts.length ? `<button type="button" class="chipbtn warn" id="show-open">${openShifts.length} ${openShifts.length === 1 ? 'shift' : 'shifts'} to cover</button>` : ''}`;
        const n = (warnings.length ? 1 : 0) + (pendingAsks.length ? 1 : 0) + (openShifts.length ? 1 : 0);
        const setup = canSetUp ? '<button type="button" class="chipbtn" id="setup">Departments and groups</button>' : '';
        // Phones: one chip for what needs a look, the rest under More, so the team is on the first screen.
        return phone ? `${n ? `<details class="chipmore warn"><summary>${trText('{n} to look at').replace('{n}', warnings.length + pendingAsks.length + openShifts.length)}</summary><div class="chipbox">${chips}</div></details>` : ''}${setup ? `<details class="chipmore"><summary>${trText('More')}</summary><div class="chipbox">${setup}</div></details>` : ''}`
          : chips + setup; })()}
      <span class="spacer"></span>${actions}</div>
    ${status === 'none' && !viewOnly ? '<p class="muted">Start the week to plan shifts. Staff see it only after you publish.</p>' : ''}
    ${phone ? dayView() : `<div class="grid-wrap"><table class="rota"><thead><tr><th>Name</th>${days.map((d) => `<th>${dayLabel(d)}</th>`).join('')}<th>Week</th></tr></thead>
    <tbody>${notesRow}${rows || '<tr><td colspan="9" class="muted">No staff yet. People are added by group HR: ask HR to add them.</td></tr>'}</tbody>${planRows}</table></div>`}
    ${plan.length ? `<p class="muted" style="font-size:13px">Forecast: sales without VAT, the average of the same weekday over the last 4 weeks of End of day; underlined days were set by hand.${seesPay ? ` Planned labour includes salaries and employer contributions; target ${target}%.` : ''}</p>` : ''}`;

  const nav = (w, r = rid) => go(`#/rota?r=${r}&w=${w}${phone && w === week ? `&d=${pick}` : ''}`);
  bindDecisions(view, () => nav(week));
  // Warnings and requests open on top of the rota, so the grid keeps the space.
  const openSheet = (label, inner, after) => {
    sheet.innerHTML = `<div class="card wide" role="dialog" aria-modal="true" aria-label="${label}"><h2 style="margin-top:0">${label}</h2>${inner}
      <div class="row end" style="margin-top:12px"><button type="button" id="sh-c">Close</button></div></div>`;
    sheet.hidden = false; $('#sh-c', sheet).focus();
    const close = () => { sheet.hidden = true; sheet.innerHTML = ''; };
    $('#sh-c', sheet).onclick = close; sheet.onclick = (e) => { if (e.target === sheet) close(); };
    if (after) after();
  };
  if ($('#setup')) $('#setup').onclick = () => rotaSetup(rid, () => nav(week));
  // Shifts freed by approved leave: pick who covers, best fits first (same department, fewest hours this week).
  const deptName = (id) => depts.find((d) => d.id === id)?.name || '';
  const showOpen = () => openSheet('Shifts to cover', `<div class="list">${openShifts.map((o) => `<div class="card item"><div class="t">
      <b>${dayLabel(o.work_date)} ${hhmm(o.start_at)}–${hhmm(o.end_at)}</b><span class="muted">${esc([deptName(o.department_id), o.job_title].filter(Boolean).join(' · '))}</span></div>
      <p class="muted" style="margin:4px 0">${o.from_person ? `<span data-raw>${esc(nameOfP(o.from_person))}</span> · ` : ''}<span>${esc(trText({ leave: 'Leave', sick: 'Sick', day_off: 'Day off', 'day off': 'Day off', no_show: 'No-show' }[o.reason] || o.reason || ''))}</span></p>
      <div class="row end"><button type="button" class="link" data-odel="${o.id}">No cover needed</button><button type="button" class="primary" data-ofind="${o.id}">Find cover</button></div></div>`).join('')}</div>`, () => {
    sheet.querySelectorAll('[data-odel]').forEach((b) => { b.onclick = async () => {
      b.disabled = true;
      try { await q(sb.from('open_shifts').delete().eq('id', b.dataset.odel)); sessionStorage.setItem('flash', 'Removed from the shifts to cover.'); sheet.hidden = true; sheet.innerHTML = ''; nav(week); }
      catch (e) { fail(e); b.disabled = false; } }; });
    sheet.querySelectorAll('[data-ofind]').forEach((b) => { b.onclick = async () => {
      const o = openShifts.find((x) => x.id === b.dataset.ofind);
      b.disabled = true;
      let cands;
      try { cands = await q(sb.rpc('cover_candidates', { oid: o.id })); } catch (e) { fail(e); b.disabled = false; return; }
      openSheet(`Who covers ${dayLabel(o.work_date)} ${hhmm(o.start_at)}–${hhmm(o.end_at)}?`, (cands.length
        ? `<p class="muted">Free at that time, not on leave. Same department first, then fewest hours this week.</p><div class="list">${cands.map((c) => `<div class="card item row">
            <div class="t" style="flex:1"><b data-raw>${esc(c.full_name)}</b><span class="muted">${esc([c.department, c.job_title].filter(Boolean).join(' · '))} · ${Number(c.week_hours).toFixed(1)} h this week</span>
            ${c.phone ? `<a href="tel:${esc(c.phone.replace(/[^\d+]/g, ''))}">${trText('Call')} <span data-raw>${esc(c.phone)}</span></a>` : ''}
            ${c.blocked ? `<span class="pill declined">${esc(c.blocked)}</span>` : ''}</div>
            ${c.blocked ? '' : `<button type="button" class="primary" data-cpick="${c.person_id}">Give the shift</button>`}</div>`).join('')}</div>`
        : '<p class="muted">Nobody here is free at that time. Ask another restaurant of the group, or change the shift.</p>') + `<div class="row end" style="margin-top:12px"><button type="button" id="c-else">${trText('Ask another restaurant')}</button></div>`, () => {
        sheet.querySelectorAll('[data-cpick]').forEach((x) => { x.onclick = async () => {
          x.disabled = true;
          try { await q(sb.rpc('fill_open_shift', { oid: o.id, pid: x.dataset.cpick })); sessionStorage.setItem('flash', 'Shift covered. They see it on their rota.'); sheet.hidden = true; sheet.innerHTML = ''; nav(week); }
          catch (e) { fail(e); x.disabled = false; } }; });
        // Fresh board G: free people at the other restaurants; their GM gets a one-tap ask and lends them for the day.
        $('#c-else', sheet).onclick = async (ev) => {
          ev.target.disabled = true;
          let far;
          try { far = (await q(sb.rpc('cover_elsewhere', { oid: o.id }))) || []; } catch (e) { fail(e); ev.target.disabled = false; return; }
          openSheet(`${trText('Ask another restaurant')}: ${dayLabel(o.work_date)} ${hhmm(o.start_at)}–${hhmm(o.end_at)}`, far.length
            ? `<p class="muted">${trText('Free at that time at the other restaurants, with 11 hours of rest around the shift. Their GM gets the ask and says yes or no; a yes puts them on your rota for that day.')}</p>
              <label for="c-note">${trText('Note for their GM (optional)')}</label><input id="c-note" maxlength="300">
              <div class="list" style="margin-top:12px">${far.map((c) => `<div class="card item row">
              <div class="t" style="flex:1"><b data-raw>${esc(c.full_name)}</b><span class="muted"><span data-raw>${esc(c.home)}</span> · ${esc([c.department, c.job_title].filter(Boolean).join(' · '))}</span>
              ${c.blocked ? `<span class="pill declined">${esc(c.blocked)}</span>` : ''}</div>
              ${c.blocked ? '' : c.asked ? `<span class="pill pending">${trText('Asked')}</span>` : `<button type="button" class="primary" data-bask="${c.person_id}">${trText('Ask their GM')}</button>`}</div>`).join('')}</div>`
            : `<p class="muted">${trText('Nobody at the other restaurants is free at that time either.')}</p>`, () => {
            sheet.querySelectorAll('[data-bask]').forEach((x) => { x.onclick = async () => {
              x.disabled = true;
              try {
                await q(sb.rpc('ask_borrow', { oid: o.id, pid: x.dataset.bask, p_note: $('#c-note', sheet)?.value.trim() || null }));
                x.outerHTML = `<span class="pill pending">${trText('Asked')}</span>`;
              } catch (e) { fail(e); x.disabled = false; } }; });
          });
        };
      });
    }; });
  });
  if ($('#show-open')) $('#show-open').onclick = showOpen;
  if (params.get('cover') === '1' && openShifts.length) { history.replaceState(null, '', `#/rota?r=${rid}&w=${week}`); showOpen(); }
  if ($('#show-warn')) $('#show-warn').onclick = () => openSheet('Labour rule warnings', `<ul class="warnlist">${warnings.map((w) =>
    `<li>${w.person_id && w.work_date && !readOnly ? `<button type="button" class="link wgo" data-p="${w.person_id}" data-d="${w.work_date}">` : ''}${w.full_name ? `<span data-raw>${esc(w.full_name)}</span>: ` : ''}${w.work_date && w.full_name ? `<span>${dayLabel(w.work_date)}</span>, ` : ''}<span>${esc(w.warning)}</span>${w.person_id && w.work_date && !readOnly ? ' ›</button>' : ''}</li>`).join('')}</ul>`,
    () => sheet.querySelectorAll('.wgo').forEach((b) => { b.onclick = () => {
      sheet.hidden = true; sheet.innerHTML = '';
      const cell = view.querySelector(`.cell[data-p="${b.dataset.p}"][data-d="${b.dataset.d}"]`);
      if (cell) { cell.scrollIntoView({ block: "center" }); cell.click(); } else go(`#/rota?r=${rid}&w=${week}&d=${b.dataset.d}`);
    }; }));
  if ($('#show-asks')) $('#show-asks').onclick = () => openSheet('Requests waiting this week',
    `<p class="muted">${trText('Requests are decided in Tasks.')}</p><div class="list">${pendingAsks.map((a) => requestCard(a, nameOfP(a.person_id), '', true)).join('')}</div>`,
    () => sheet.querySelectorAll('a.golink').forEach((a) => { a.onclick = () => { sheet.hidden = true; sheet.innerHTML = ''; }; }));
  view.querySelectorAll('button.ask[data-req]').forEach((b) => { b.onclick = (e) => {
    e.stopPropagation();
    const a = asks.find((x) => x.id === b.dataset.req);
    sheet.innerHTML = `<div class="card" role="dialog" aria-modal="true" aria-label="Request">${requestCard(a, nameOfP(a.person_id), '', true)}<div class="row end" style="margin-top:12px"><button class="link" id="rq-c">Close</button></div></div>`;
    sheet.hidden = false;
    $('#rq-c', sheet).onclick = () => { sheet.hidden = true; sheet.innerHTML = ''; };
    sheet.onclick = (ev) => { if (ev.target === sheet) { sheet.hidden = true; sheet.innerHTML = ''; } };
    sheet.querySelectorAll('a.golink').forEach((l) => { l.onclick = () => { sheet.hidden = true; sheet.innerHTML = ''; }; });
  }; });
  view.querySelectorAll('.daychips button').forEach((b) => { b.onclick = () => go(`#/rota?r=${rid}&w=${week}&d=${b.dataset.d}`); });
  $('#prev').onclick = () => nav(addDays(week, -7));
  $('#next').onclick = () => nav(addDays(week, 7));
  if ($('#plannext')) $('#plannext').onclick = () => nav(addDays(week, 7));
  if ($('#thisweek')) $('#thisweek').onclick = () => nav(thisWeek);
  if ($('#pick-r')) $('#pick-r').onchange = (e) => nav(week, e.target.value);
  const act = (id, fn, msg, ask) => { const b = $('#' + id); if (!b) return; b.onclick = async () => {
    // Undoing what staff can already see asks for a second tap first.
    // The button keeps its place and a short label; what the second tap means goes on a line under the buttons.
    // A double click doesn't count as the second tap.
    if (ask && !b.dataset.sure) {
      b.dataset.sure = String(Date.now()); b.textContent = trText(ask[0]); b.classList.add('primary');
      b.closest('.row')?.insertAdjacentHTML('afterend', `<p class="muted asknote" role="status" style="margin:-8px 0 12px;text-align:right">${esc(trText(ask[1]))}</p>`);
      return;
    }
    if (ask && Date.now() - Number(b.dataset.sure) < 400) return;
    b.disabled = true;
    try { const r = await fn(); const m = typeof msg === 'function' ? msg(r) : msg; if (m) sessionStorage.setItem('flash', m); nav(week); }
    catch (e) { fail(e); b.disabled = false; } }; };
  act('start', () => q(sb.from('rota_weeks').insert({ restaurant_id: rid, week_start: week })), 'Week started. Staff see it once you publish.');
  // Publishing with labour rule warnings is allowed, after a second tap that says how many there are.
  act('publish', async () => {
    await q(sb.from('rota_weeks').update({ status: 'published' }).eq('id', wk.id));
  }, `Published. Staff can see the week of ${dayLabel(week)} now.`,
  warnings.length ? ['Publish anyway', `Tap again to publish with ${warnings.length} ${warnings.length === 1 ? 'warning' : 'warnings'}`] : null);
  act('unpublish', () => q(sb.from('rota_weeks').update({ status: 'draft' }).eq('id', wk.id)), 'Back to draft. Staff no longer see this week.', ['Yes, back to draft', 'Tap again: staff will no longer see it']);
  act('lock', () => q(sb.from('rota_weeks').update({ status: 'locked' }).eq('id', wk.id)), `Week locked. ${trText(LOCK_RULE)}`, ['Yes, lock it', 'Tap again: hours and pay for this week become final']);
  if ($('#unlock')) $('#unlock').onclick = () => {
    sheet.innerHTML = `<form class="card" role="dialog" aria-modal="true" aria-label="Reopen the week"><h2 style="margin-top:0">Reopen the week of ${dayLabel(week)}</h2>
      <p class="muted">Hours, End of day and pay rates for this week can be changed again until it is locked. The reason is kept.</p>
      <label for="ul-r">Reason</label><input id="ul-r" required placeholder="e.g. hours missing for one person">
      <p class="error" id="ul-m" role="alert"></p>
      <div class="row end" style="margin-top:12px"><button type="button" id="ul-c">Cancel</button><button class="primary" type="submit">Reopen</button></div></form>`;
    sheet.hidden = false; $('#ul-r', sheet).focus();
    const close = () => { sheet.hidden = true; sheet.innerHTML = ''; };
    $('#ul-c', sheet).onclick = close;
    $('form', sheet).onsubmit = async (e) => {
      e.preventDefault(); e.submitter.disabled = true;
      try {
        await q(sb.from('rota_weeks').update({ status: 'published', reopen_reason: $('#ul-r', sheet).value.trim() }).eq('id', wk.id));
        close(); sessionStorage.setItem('flash', 'Week reopened. Lock it again when the changes are done.'); nav(week);
      } catch (err) { $('#ul-m', sheet).textContent = plainError(err); e.submitter.disabled = false; }
    };
  };
  view.querySelectorAll('button.fc').forEach((b) => { b.onclick = () => {
    const x = plan.find((y) => y.day === b.dataset.fc);
    sheet.innerHTML = `<form class="card" role="dialog" aria-modal="true" aria-label="Forecast"><h2 style="margin-top:0">Forecast for ${dayLabel(x.day)}</h2>
      <p class="muted">For holidays, mall events or anything the 4-week average cannot know. Sales without VAT.</p>
      <div class="two"><div><label for="fc-s">Sales, RSD</label><input id="fc-s" inputmode="decimal" value="${x.forecast_set && x.forecast_sales != null ? Math.round(x.forecast_sales) : ''}" placeholder="${x.forecast_sales != null ? rsd(x.forecast_sales) : ''}"></div>
        <div><label for="fc-c">Covers</label><input id="fc-c" inputmode="numeric" value="${x.forecast_set && x.forecast_covers != null ? x.forecast_covers : ''}"></div></div>
      <label for="fc-n">Why (optional)</label><input id="fc-n" value="${esc(x.forecast_note || '')}" placeholder="e.g. New Year's Eve, mall late opening">
      <p class="error" id="fc-m" role="alert"></p>
      <div class="row end" style="margin-top:12px">${x.forecast_set ? '<button type="button" class="link" id="fc-x">Back to the average</button><span class="spacer"></span>' : ''}<button type="button" id="fc-cl">Cancel</button><button class="primary" type="submit">Save</button></div></form>`;
    sheet.hidden = false; $('#fc-s', sheet).focus();
    const close = () => { sheet.hidden = true; sheet.innerHTML = ''; b.focus(); };
    $('#fc-cl', sheet).onclick = close;
    if ($('#fc-x', sheet)) $('#fc-x', sheet).onclick = async () => {
      try { await q(sb.from('forecast_overrides').delete().eq('restaurant_id', rid).eq('day', x.day)); close(); nav(week); }
      catch (err) { $('#fc-m', sheet).textContent = plainError(err); }
    };
    $('form', sheet).onsubmit = async (e) => {
      e.preventDefault(); e.submitter.disabled = true;
      try {
        const sv = $('#fc-s', sheet).value.trim(), cv = $('#fc-c', sheet).value.trim();
        const sales = sv ? parseMoney(sv) : null, covers = cv ? Number(cv) : null;
        if (sales == null && covers == null) throw new Error('Enter the sales, the covers or both.');
        if ((sales != null && !(sales >= 0)) || (covers != null && !(Number.isInteger(covers) && covers >= 0))) throw new Error('Check the numbers.');
        await q(sb.from('forecast_overrides').upsert({ restaurant_id: rid, day: x.day, sales, covers, note: $('#fc-n', sheet).value.trim() || null }));
        close(); sessionStorage.setItem('flash', `Forecast for ${dayLabel(x.day)} saved.`); nav(week);
      } catch (err) { $('#fc-m', sheet).textContent = plainError(err); e.submitter.disabled = false; }
    };
  }; });
  const copyLastWeek = async () => {
    const prev = await q(sb.from('shifts').select('person_id, department_id, work_date, kind, start_at, end_at, break_min, note, job_title')
      .eq('restaurant_id', rid).gte('work_date', addDays(week, -7)).lte('work_date', addDays(week, -1)));
    const plus7 = (ts) => ts && (addDays(ts.slice(0, 10), 7) + ts.slice(10));
    const rowsToAdd = prev.filter((s) => s.kind === 'work' && active.some((p) => p.id === s.person_id && (!p.end_date || p.end_date >= addDays(s.work_date, 7)))
        && !cellOf(s.person_id, addDays(s.work_date, 7)).length
        && !asks.some((a) => a.status === 'approved' && a.person_id === s.person_id && addDays(s.work_date, 7) >= a.start_date && addDays(s.work_date, 7) <= a.end_date))
      .map((s) => ({ ...s, restaurant_id: rid, work_date: addDays(s.work_date, 7), start_at: plus7(s.start_at), end_at: plus7(s.end_at) }));
    // Row by row on the server (fresh board G): a shift a hard rule refuses is skipped and named, the rest is copied.
    let skipped = [];
    let n = 0;
    for (let i = 0; i < rowsToAdd.length; i += 400) {
      const [res] = await q(sb.rpc('copy_shifts', { rows: rowsToAdd.slice(i, i + 400) }));
      n += res?.added || 0; skipped = skipped.concat(res?.skipped || []);
    }
    return { n, of: prev.filter((s) => s.kind === 'work').length, refused: skipped };
  };
  const copyMsg = ({ n, of, refused = [] }) => {
    const why = refused.length ? ' ' + trText('Not copied because of a rule:') + ' ' + refused.slice(0, 6).map((x) => `${people.find((p) => p.id === x.person_id)?.full_name || x.person || '?'} (${dayLabel(x.date)}: ${trText(x.why)})`).join('; ') + (refused.length > 6 ? ` +${refused.length - 6}` : '') + '.' : '';
    return trText(n ? `Copied ${n} ${n === 1 ? 'shift' : 'shifts'} from last week.${of > n + refused.length ? ` ${of - n - refused.length} skipped: the cell was already filled, the person has left or is on approved leave.` : ''}`
      : of ? 'Nothing copied: every shift from last week clashed with a filled cell, a leaver or approved leave.' : 'Nothing to copy: last week has no shifts.') + why;   // translated here: the names after it are data
  };
  act('copy', copyLastWeek, copyMsg);
  // One step: start the week and fill it from last week.
  act('startcopy', async () => { await q(sb.from('rota_weeks').insert({ restaurant_id: rid, week_start: week })); return copyLastWeek(); },
    (r) => `${trText('Week started from last week.')} ${copyMsg(r)} ${trText('Staff see it once you publish.')}`);

  const editNote = (day, n) => {
    sheet.innerHTML = `<form class="card" role="dialog" aria-modal="true" aria-label="Note for the team"><h2 style="margin-top:0">${n ? 'Edit note' : 'Add a note'}: ${dayLabel(day)}</h2>
      <p class="muted" style="font-size:13px">Staff see notes once the week is published, on their schedule.</p>
      <label for="n-k">Type</label><select id="n-k">${Object.entries(NOTE_KIND).map(([k, t]) => `<option value="${k}" ${(n?.kind || 'info') === k ? 'selected' : ''}>${t}</option>`).join('')}</select>
      <label for="n-t">Title</label><input id="n-t" maxlength="120" required value="${esc(n?.title || '')}" placeholder="e.g. Wedding, 80 guests from 19:00">
      <label for="n-d">Details (optional)</label><textarea id="n-d" rows="3" maxlength="1000" placeholder="Dress code, set menu, terrace closed…">${esc(n?.detail || '')}</textarea>
      <label for="n-dep">For</label><select id="n-dep"><option value="">Everyone</option>${depts.map((dp) => `<option value="${dp.id}" ${n?.department_id === dp.id ? 'selected' : ''}>${esc(dp.name)}</option>`).join('')}</select>
      <p class="error" id="n-m" role="alert"></p>
      <div class="row end" style="margin-top:12px">${n ? '<button type="button" id="n-del">Delete</button><span class="spacer"></span>' : ''}<button type="button" id="n-c">Cancel</button><button class="primary" type="submit">Save</button></div></form>`;
    sheet.hidden = false; $('#n-t', sheet).focus();
    const close = () => { sheet.hidden = true; sheet.innerHTML = ''; };
    $('#n-c', sheet).onclick = close;
    if (n) $('#n-del', sheet).onclick = async (e) => { e.target.disabled = true; try { await q(sb.from('rota_notes').delete().eq('id', n.id)); close(); nav(week); } catch (err) { $('#n-m', sheet).textContent = plainError(err); e.target.disabled = false; } };
    $('form', sheet).onsubmit = async (e) => {
      e.preventDefault(); e.submitter.disabled = true;
      const row = { kind: $('#n-k', sheet).value, title: $('#n-t', sheet).value.trim(), detail: $('#n-d', sheet).value.trim() || null, department_id: $('#n-dep', sheet).value || null };
      try {
        if (n) await q(sb.from('rota_notes').update(row).eq('id', n.id));
        else await q(sb.from('rota_notes').insert({ ...row, restaurant_id: rid, day }));
        close(); nav(week);
      } catch (err) { $('#n-m', sheet).textContent = plainError(err); e.submitter.disabled = false; }
    };
  };
  view.querySelectorAll('button.addnote').forEach((b) => { if (viewOnly) b.hidden = true; else b.onclick = () => editNote(b.dataset.d, null); });
  view.querySelectorAll('button.note').forEach((b) => { b.onclick = () => { const n = notes.find((x) => x.id === b.dataset.note); editNote(n.day, n); }; });

  if (!readOnly) view.querySelectorAll('.cell[data-p]').forEach((td) => {
    if (td.getAttribute('role') === 'button') td.onkeydown = (e) => { if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); td.click(); } };
    td.onclick = (e) => {
      if (e.target.closest('button')) return;
      const base = { rid, pid: td.dataset.p, day: td.dataset.d, dept: td.dataset.dept || null,
        name: active.find((p) => p.id === td.dataset.p).full_name, title: active.find((p) => p.id === td.dataset.p).job_title || '', after: () => { rotaQuick = true; nav(week); },
        presets, restOfWeek: days.filter((d) => d > td.dataset.d && !cellOf(td.dataset.p, d).length && !asks.some((a) => a.status === 'approved' && a.person_id === td.dataset.p && d >= a.start_date && d <= a.end_date)) };
      const list = cellOf(td.dataset.p, td.dataset.d);
      if (list.length < 2) { editCell({ ...base, existing: list[0], canAdd: list[0]?.kind === 'work' }); return; }
      sheet.innerHTML = `<div class="card" role="dialog" aria-label="Pick a shift"><div class="row"><strong>${esc(base.name)}</strong><span class="spacer"></span><span class="muted">${dayLabel(base.day)}</span></div>
        <div class="list" style="margin-top:12px">${list.map((s, i) => `<button class="card item" data-i="${i}" style="text-align:left">${shiftText(s)}</button>`).join('')}</div>
        <div class="row end" style="margin-top:12px"><button class="link" id="cancel">Cancel</button><button id="another">+ Add another shift</button></div></div>`;
      sheet.hidden = false;
      $('#cancel', sheet).onclick = () => { sheet.hidden = true; sheet.innerHTML = ''; };
      $('#another', sheet).onclick = () => editCell({ ...base, existing: null });
      sheet.querySelectorAll('[data-i]').forEach((b) => { b.onclick = () => editCell({ ...base, existing: list[Number(b.dataset.i)] }); });
    };
  });
}

const POSITIONS = ['Waiter', 'Head waiter', 'Runner', 'Host', 'Bartender', 'Barista', 'Sommelier', 'Cashier', 'Restaurant manager',
  'Head chef', 'Sous chef', 'Chef de partie', 'Cook', 'Commis', 'Pastry chef', 'Pizza chef', 'Kitchen porter', 'Dishwasher', 'Cleaner'];
const positionList = (id) => `<datalist id="${id}">${POSITIONS.map((x) => `<option value="${x}"></option>`).join('')}</datalist>`;
function editCell({ rid, pid, day, dept, name, title = '', existing, after, canAdd = false, presets = [], restOfWeek = [] }) {
  let kind = existing?.kind || 'work';
  sheet.innerHTML = `<div class="card" role="dialog" aria-label="Edit shift">
    <div class="row"><strong>${esc(name)}</strong><span class="spacer"></span><span class="muted">${dayLabel(day)}</span></div>
    <div class="kinds">${Object.entries(KIND_LABEL).filter(([k]) => k === 'work' || k === 'off' || k === kind).map(([k, t]) => `<button type="button" data-k="${k}" aria-pressed="${k === kind}" class="${k === kind ? 'on' : ''}">${t}</button>`).join('')}</div>
    <p class="fine" style="margin:4px 0 8px"><a href="#/requests?absent=sick&p=${encodeURIComponent(pid || '')}&d=${day}">${trText('Record sickness or leave')} ›</a> ${trText('Absences are recorded in Days off requests, so they are paid and counted.')}</p>
    <div id="times">
      ${presets.length ? `<div class="presets" role="group" aria-label="Usual shifts">${presets.map((x, i) => `<button type="button" class="chipbtn" data-pre="${i}">${x.s}–${x.e}${x.b ? ` <small>${x.b}′</small>` : ''}</button>`).join('')}</div>` : ''}
      <div class="two"><div><label for="s">Start</label>${timeField('id="s"', hhmm(existing?.start_at) || '09:00')}</div>
      <div><label for="e">End</label>${timeField('id="e"', hhmm(existing?.end_at) || '17:00')}</div></div>
      <label for="b">Unpaid break (minutes)</label><p class="muted" style="font-size:13px;margin:0 0 6px">Leave at 0. The legal break is paid working time.</p><input id="b" type="text" inputmode="numeric" value="${existing?.break_min ?? 0}">
      <p class="muted" style="font-size:13px">An end time earlier than the start runs past midnight.</p>
      <label for="pos">Position on this shift</label><input id="pos" list="pos-l" maxlength="60" value="${esc(existing?.job_title || title)}" placeholder="e.g. Waiter">${positionList('pos-l')}
    </div>
    <p class="muted" id="xh-line" style="font-size:13px" hidden></p>
    <p class="error" id="emsg"></p>
    <div class="row end">${existing ? '<button id="clear">Clear</button>' : ''}${canAdd ? '<button class="link" id="second">+ Second shift</button>' : ''}<span class="spacer"></span>
      <button class="link" id="cancel">Cancel</button>${!existing && restOfWeek.length ? `<button id="saveall">Save, and same for the rest of the week (${restOfWeek.length})</button>` : ''}<button class="primary" id="save">Save</button></div></div>`;
  sheet.hidden = false;
  // extra hours asked or agreed for this person's week; a manager can withdraw a waiting ask
  { const d0 = new Date(`${day}T12:00:00Z`), wk = addDays(day, -((d0.getUTCDay() + 6) % 7));
    q(sb.from('extra_hours').select('id, hours, agreed_at, declined_at').eq('person_id', pid).eq('week_start', wk)).then((xs) => {
      const el = $('#xh-line', sheet); if (!el || !xs?.length) return;
      const ok = xs.filter((x) => x.agreed_at).reduce((a, x) => a + Number(x.hours), 0), wait = xs.find((x) => !x.agreed_at && !x.declined_at);
      el.innerHTML = `${ok ? `${trText('Extra hours agreed this week')}: <b>${ok} h</b>` : ''}${ok && wait ? ' · ' : ''}${wait ? `${trText('Waiting for their answer')}: <b>${wait.hours} h</b> <button type="button" class="link" id="xh-wd">${trText('Withdraw')}</button>` : ''}`;
      el.hidden = false;
      if (wait) $('#xh-wd', sheet).onclick = async (ev) => {
        ev.target.disabled = true;
        try { await q(sb.rpc('withdraw_extra_hours', { xid: wait.id })); ev.target.replaceWith(document.createTextNode(trText('Withdrawn.'))); }
        catch (err) { $('#emsg', sheet).textContent = plainError(err); ev.target.disabled = false; }
      };
    }).catch(() => {}); }
  const times = $('#times', sheet);
  const setKind = (k) => { kind = k; sheet.querySelectorAll('.kinds button').forEach((b) => { b.classList.toggle('on', b.dataset.k === k); b.setAttribute('aria-pressed', String(b.dataset.k === k)); }); times.hidden = k !== 'work'; };
  setKind(kind);
  sheet.querySelectorAll('.kinds button').forEach((b) => { b.onclick = () => setKind(b.dataset.k); });
  const close = () => { sheet.hidden = true; sheet.innerHTML = ''; };
  $('#cancel', sheet).onclick = close;
  sheet.onclick = (e) => { if (e.target === sheet) close(); };
  let busy = false;
  const run = async (fn) => {
    if (busy) return; busy = true;
    sheet.querySelectorAll('button').forEach((b) => { b.disabled = true; });
    try { await fn(); close(); after(); }
    catch (e) {
      $('#emsg', sheet).textContent = plainError(e); sheet.querySelectorAll('button').forEach((b) => { b.disabled = false; }); busy = false;
      // above a part-time contract: ask the person to agree to the extra hours this week (they answer with their PIN)
      if (/part-time contract/.test(e?.message || '') && kind === 'work') {
        $('#emsg', sheet).insertAdjacentHTML('beforeend', ` <span class="row" style="gap:6px;margin-top:6px"><input id="xh-h" type="number" min="1" max="20" step="0.5" value="4" style="max-width:80px" aria-label="${esc(trText('Extra hours'))}"><button type="button" id="xh-ask">${trText('Ask them to agree to extra hours')}</button></span>`);
        $('#xh-ask', sheet).onclick = async (ev) => {
          ev.target.disabled = true;
          try { await q(sb.rpc('ask_extra_hours', { pid, week: day, hrs: Number($('#xh-h', sheet).value), at_rid: rid })); $('#emsg', sheet).className = 'ok'; $('#emsg', sheet).textContent = trText('Asked. Save the shift once they agree.'); }
          catch (err) { fail(err); ev.target.disabled = false; }
        };
      }
    }
  };
  if (existing) $('#clear', sheet).onclick = () => run(() => q(sb.from('shifts').delete().eq('id', existing.id)));
  if (canAdd) $('#second', sheet).onclick = () => editCell({ rid, pid, day, dept, name, existing: null, after, presets });
  const build = (d) => {
    const row = { restaurant_id: rid, person_id: pid, department_id: dept, work_date: d, kind, start_at: null, end_at: null, break_min: 0 };
    if (kind === 'work') {
      const s = timeOf($('#s', sheet)), e = timeOf($('#e', sheet));
      if (!s || !e) throw new Error('Enter a start and an end time');
      if ($('#s', sheet).dataset.h24 === '1' || /^\s*24/.test($('#s', sheet).value)) throw new Error('A shift cannot start at 24:00. Use 00:00 on the next day.');
      if (s === e) throw new Error('Start and end are the same time');
      row.start_at = `${d}T${s}:00`;
      row.end_at = `${e <= s ? addDays(d, 1) : d}T${e}:00`;
      const bRaw = $('#b', sheet).value.trim(), brk = bRaw === '' ? 0 : Number(bRaw);
      if (!Number.isInteger(brk) || brk < 0) throw new Error('The break is in whole minutes, e.g. 30');
      if ((tsMs(row.end_at) - tsMs(row.start_at)) / 6e4 <= brk) throw new Error('The break is longer than the shift');
      row.break_min = brk;
      row.job_title = $('#pos', sheet).value.trim() || null;
    }
    return row;
  };
  $('#save', sheet).onclick = () => run(async () => {
    const row = build(day);
    if (existing) await q(sb.from('shifts').update(row).eq('id', existing.id));
    else await q(sb.from('shifts').insert(row));
  });
  if ($('#saveall', sheet)) $('#saveall', sheet).onclick = () => run(async () => { await q(sb.from('shifts').insert([day, ...restOfWeek].map(build))); });
  // A usual shift: one tap fills the times and saves.
  sheet.querySelectorAll('[data-pre]').forEach((b) => { b.onclick = () => {
    const x = presets[Number(b.dataset.pre)]; $('#s', sheet).value = x.s; $('#e', sheet).value = x.e; $('#b', sheet).value = String(x.b);
    $('#save', sheet).click();
  }; });
}

// ------------------------------------------------------------------ numbers
// Z report photos: made smaller on the phone (about 300 KB), then kept privately per restaurant and day.
async function shrinkImage(file, max = 1600) {
  const bmp = await createImageBitmap(file);
  const k = Math.min(1, max / Math.max(bmp.width, bmp.height));
  const cv = document.createElement('canvas');
  cv.width = Math.round(bmp.width * k); cv.height = Math.round(bmp.height * k);
  cv.getContext('2d').drawImage(bmp, 0, 0, cv.width, cv.height);
  return new Promise((res, rej) => cv.toBlob((b) => (b ? res(b) : rej(new Error('The photo could not be read'))), 'image/jpeg', 0.8));
}
// Board r4: sickness free text, injury flag and the doctor's-note file come only through request_health() (the person and group HR).
async function withHealth(list) {
  const ids = (list || []).filter((r) => r.kind === 'sick' || r.kind === 'maternity').map((r) => r.id);
  for (let i = 0; i < ids.length; i += 500) {
    const rows = await q(sb.rpc('request_health', { ids: ids.slice(i, i + 500) })).catch((e) => { console.error(e); return []; });
    for (const h of Array.isArray(rows) ? rows : []) { const r = list.find((x) => x.id === h.id); if (r) for (const [k, v] of Object.entries(h)) if (v != null) r[k] = v; }
  }
  return list;
}
function sickNoteHtml(r) {
  if (r.kind !== 'sick' || r.status !== 'approved' || !lawOn('sicknote')) return '';
  const can = r.person_id === me.person_id || !!me.hr_role;
  const up = (t) => (can ? `<button type="button" class="link" data-note="${r.id}">${trText(t)}</button>` : '');
  const waiting = r.note_waiting || (r.doctor_note_file && !r.doctor_note);
  if (waiting) {
    const may = r.person_id !== me.person_id && !!me.hr_role;
    if (!may && r.person_id !== me.person_id) return `<span class="pill pending">${trText('Doctor\'s note: with HR to check')}</span>`;
    return `<span class="pill pending">${trText(may ? 'Doctor\'s note to check' : 'Doctor\'s note: with HR to check')}</span>${r.doctor_note_file ? `<button type="button" class="link" data-noteview="${r.id}">${trText('View note')}</button>${up('Replace')}` : ''}${may ? `<button type="button" class="link" data-noteok="${r.id}">${trText('Accept the note')}</button><button type="button" class="link" data-noteagain="${r.id}">${trText('Ask again')}</button>` : ''}`;
  }
  if (r.doctor_note_file) return `<span class="pill approved">${trText('Doctor\'s note in')}</span><button type="button" class="link" data-noteview="${r.id}">${trText('View note')}</button>${up('Replace')}`;
  if (r.doctor_note) return `<span class="pill approved">${trText('Doctor\'s note in')}</span>${up('Add doctor\'s note photo')}`;
  if (r.doctor_note === false) return can ? up('Add doctor\'s note photo') : `<span class="pill pending">${trText('Doctor\'s note missing')}</span>`;
  return '';
}
function bindSickNotes(root, reqs) {
  root.querySelectorAll('[data-noteok]').forEach((b) => { b.onclick = async () => {
    b.disabled = true;
    try { await q(sb.rpc('accept_doctor_note', { req: b.dataset.noteok })); sessionStorage.setItem('flash', trText('Doctor\'s note accepted.')); render(); }
    catch (err) { fail(err); b.disabled = false; }
  }; });
  root.querySelectorAll('[data-noteagain]').forEach((b) => { b.onclick = () => {
    askReason(trText('Ask for the doctor\'s note again'), trText('What is wrong with it'), async (why) => { await q(sb.rpc('ask_doctor_note_again', { req: b.dataset.noteagain, why })); render(); });
  }; });
  root.querySelectorAll('[data-note]').forEach((b) => { b.onclick = () => {
    const r = reqs.find((x) => x.id === b.dataset.note); if (!r) return;
    const inp = Object.assign(document.createElement('input'), { type: 'file', accept: 'image/*,application/pdf' });
    inp.onchange = async () => {
      const f = inp.files?.[0]; if (!f) return;
      const label = b.textContent; b.disabled = true; b.textContent = trText('Saving the photo…');
      try { await saveDoctorNote(r, f); sessionStorage.setItem('flash', trText('Doctor\'s note saved.')); render(); }
      catch (err) { fail(err); b.disabled = false; b.textContent = label; }
    };
    inp.click();
  }; });
  root.querySelectorAll('[data-noteview]').forEach((b) => { b.onclick = async () => {
    const r = reqs.find((x) => x.id === b.dataset.noteview); if (!r) return;
    b.disabled = true;
    try {
      await logOpen('sick-notes', r.doctor_note_file);
      const { data, error } = await sb.storage.from('sick-notes').createSignedUrl(r.doctor_note_file, 120);
      if (error) throw error;
      sheet.innerHTML = `<div class="card" role="dialog" aria-modal="true" aria-label="${esc(trText('Doctor\'s note'))}"><h2 style="margin-top:0">${trText('Doctor\'s note')}</h2>
        ${r.doctor_note_file.endsWith('.pdf') ? `<a class="btn" href="${esc(data.signedUrl)}" target="_blank" rel="noopener">${trText('Open the PDF')}</a>` : `<img src="${esc(data.signedUrl)}" alt="${esc(trText('Doctor\'s note'))}" style="max-width:100%;display:block">`}
        <div class="row end" style="margin-top:12px"><button type="button" id="dn-c">${trText('Close')}</button></div></div>`;
      sheet.hidden = false; $('#dn-c', sheet).focus(); $('#dn-c', sheet).onclick = () => { sheet.hidden = true; sheet.innerHTML = ''; };
    } catch (err) { fail(err); } finally { b.disabled = false; }
  }; });
}
// Group HR: the notes waiting, as Inbox lines with Accept and Ask again.
let waitingNotes = [];
async function doctorNoteItems() {
  if (!me.hr_role) return [];
  waitingNotes = (await q(sb.rpc('doctor_notes_waiting')).catch(() => [])) || [];
  return waitingNotes.map((n) => inboxItem('approve', null, { card: () => `<div class="card item"><div class="t"><b data-raw>${esc(n.name)}</b><span class="muted">${trText('Doctor\'s note to check')} · ${dayLabel(n.from)}${n.to !== n.from ? ` – ${dayLabel(n.to)}` : ''}</span></div>
    <button type="button" class="link" data-noteview="${n.id}">${trText('View note')}</button><button type="button" data-noteok="${n.id}">${trText('Accept the note')}</button><button type="button" class="link" data-noteagain="${n.id}">${trText('Ask again')}</button></div>` }));
}
const noteReqs = () => waitingNotes.map((n) => ({ id: n.id, person_id: n.person_id, doctor_note_file: n.file }));
async function saveDoctorNote(r, file) {
  if (!(file.type === 'application/pdf' || /^image\/(jpe?g|png|webp|heic|heif)$/.test(file.type))) throw new Error(trText('Only a photo or a PDF can be added as a doctor\'s note.'));
  if (file.size > 25e6) throw new Error(trText('That photo is too large. Take it again with the camera.'));
  const pdf = file.type === 'application/pdf';
  const blob = pdf ? file : await shrinkImage(file).catch(() => { throw new Error(trText('This file is not a photo the app can read. Take the photo with the camera.')); });
  if (blob.size > 3e6) throw new Error(trText('That photo is too large. Take it again with the camera.'));
  const path = `${r.restaurant_id}/${r.person_id}/${r.id}-${Date.now()}.${pdf ? 'pdf' : 'jpg'}`;
  const { error } = await sb.storage.from('sick-notes').upload(path, blob, { upsert: false, contentType: pdf ? 'application/pdf' : 'image/jpeg' });
  if (error) throw new Error(`${trText('The photo could not be saved')}: ${error.message}`);
  await q(sb.rpc('set_doctor_note_file', { req: r.id, path }));
}
// A photo taken before the day began cannot be that day's slip.
const OLD_PHOTO = 'That photo is older than the day you are closing. Take a new photo for this day';
const oldPhoto = (f, day) => !!f?.lastModified && f.lastModified < new Date(`${day}T00:00:00`).getTime();
async function uploadZ(rid, day, file) {
  if (file.size > 25e6) throw new Error('That photo is too large. Take it again with the camera.');
  const blob = await shrinkImage(file).catch(() => { throw new Error('This file is not a photo the app can read. Take the photo with the camera.'); });
  if (blob.size > 3e6) throw new Error('That photo is too large. Take it again with the camera.');
  // A new file every time: an earlier photo is never overwritten, even if saving the close then fails.
  const path = `${rid}/${day}-${Date.now()}.jpg`;
  const { error } = await sb.storage.from('z-reports').upload(path, blob, { upsert: false, contentType: 'image/jpeg' });
  if (error) throw new Error(`${trText('The photo could not be saved')}: ${error.message}`);
  return path;
}

function parseMoney(raw) {
  let t = String(raw ?? '').trim().replace(/[\s\u00a0']/g, '');
  if (!t) return 0;
  if (!/^-?[\d.,]+$/.test(t)) return NaN;
  const lastDot = t.lastIndexOf('.'), lastComma = t.lastIndexOf(',');
  if (lastDot >= 0 && lastComma >= 0) {             // both: the last one is the decimal mark
    const dec = lastDot > lastComma ? '.' : ',';
    t = t.split(dec === '.' ? ',' : '.').join('');
    if (t.split(dec).length > 2) return NaN;
    t = t.replace(dec, '.');
  } else if (lastDot >= 0 || lastComma >= 0) {      // one kind: groups of three are thousands, otherwise a decimal mark
    const m = lastDot >= 0 ? '.' : ',';
    if (new RegExp(`^-?[1-9]\\d{0,2}(\\${m}\\d{3})+$`).test(t)) t = t.split(m).join('');
    else if (t.split(m).length === 2) t = t.replace(m, '.');
    else return NaN;
  }
  if (/\.\d{3,}$/.test(t)) return NaN;              // amounts have at most 2 decimals
  return Number(t);
}
const rsd = (n) => n == null ? '–' : Math.round(n).toLocaleString('en-GB');
// for text the translator does not walk (data-raw, confirm boxes): the number in the screen's language
const rsdL = (n) => srNums(rsd(n));
const pct = (n, d = 1) => n == null || !isFinite(n) ? '–' : n.toFixed(d) + '%';
const delta = (now, before) => (now == null || !Number.isFinite(Number(now)) || !before) ? null : ((now - before) / before) * 100;
const sum = (rows, k) => rows.reduce((a, r) => a + (Number(r[k]) || 0), 0);
let LABOUR_TARGET = 28;   // % of net sales; the group setting from the report replaces it

// R (decision 5): labour cost counts only from a restaurant's first close in the app (days before that have
// salaries but no sales). FIRST_CLOSE is filled by loadFirstCloses() before reports are drawn.
let FIRST_CLOSE = null;
let OPENING = {};
// before a restaurant's opening date nothing is missing: no close, no light, no task
const notYet = (rid, day) => !!OPENING[rid] && day < OPENING[rid];
async function loadFirstCloses() {
  if (FIRST_CLOSE) return FIRST_CLOSE;
  const [r, o] = await Promise.all([q(sb.rpc('first_closes')).catch(() => null), q(sb.from('restaurants').select('id, opening_date')).catch(() => [])]);
  OPENING = Object.fromEntries((o || []).filter((x) => x.opening_date).map((x) => [x.id, x.opening_date]));
  if (!r) return {};
  FIRST_CLOSE = Object.fromEntries(r.map((x) => [x.restaurant_id, x.first_day]));
  return FIRST_CLOSE;
}
const sinceFirst = (r) => !FIRST_CLOSE || (FIRST_CLOSE[r.restaurant_id] != null && r.business_date >= FIRST_CLOSE[r.restaurant_id]);
// Comparisons (ChatGPT review decision 3): only days closed on both sides, matched by restaurant and day in the period.
function matchClosed(now, prev, from, pFrom) {
  const off = (d, f) => Math.round((parseYmd(d) - parseYmd(f)) / 864e5);
  const p = new Map(prev.map((r) => [r.restaurant_id + '|' + off(r.business_date, pFrom), r]));
  const due = now.filter((r) => r.business_date < businessDay());
  const a = [], b = [];
  for (const r of due) { const o = p.get(r.restaurant_id + '|' + off(r.business_date, from)); if (r.closed && o?.closed) { a.push(r); b.push(o); } }
  return { a, b, n: a.length, of: due.length };
}
const closedNote = (m) => m.n < m.of ? `${m.n} ${trText('of')} ${m.of} ${trText('closed')}` : '';

function totals(rows) {
  const sales = sum(rows, 'net_sales'), covers = sum(rows, 'covers'), hours = sum(rows, 'hours');
  // Labour % (owner decision, 18 Dec): all labour cost of the period, every day closed or not (salaries, other labour
  // costs and days the restaurant does not trade included), over the sales of the period. Hours still to confirm are
  // costed provisionally by the database, so such a figure (or one with days not closed yet) is marked provisional.
  // Sales per hour stays on closed days with hours.
  const both = rows.filter((r) => r.closed && Number(r.hours) > 0);
  const bSales = sum(both, 'net_sales'), bHours = sum(both, 'hours');
  const counted = rows.filter((r) => (r.closed || r.business_date < businessDay()) && sinceFirst(r));
  const costRows = counted.filter((r) => r.labour_cost != null);
  const cost = costRows.length ? sum(costRows, 'labour_cost') : null;
  const cSales = sum(rows.filter((r) => r.closed), 'net_sales');
  return { sales, covers, hours, cost,
    avg: covers ? sales / covers : null,
    labourPct: cost != null && cSales ? (100 * cost) / cSales : null,
    provisional: counted.some((r) => Number(r.unconfirmed_hours) > 0 || (!r.closed && r.labour_cost != null && Number(r.hours) > 0)),
    splh: bHours ? bSales / bHours : null,
    // a day with no close, or closed with sales but no hours, after the first close (a closed-all-day day has neither)
    incomplete: rows.filter((r) => !r.pre && r.business_date < businessDay() && sinceFirst(r) && (!r.closed || (!(Number(r.hours) > 0) && Number(r.net_sales) > 0))).length,
    unconfirmed: sum(rows, 'unconfirmed_hours'),
    noRate: Math.max(0, ...rows.map((r) => Number(r.missing_rates) || 0)),
    // Differences either way add up (+500 and −500 are two problems, not none).
    // report() gives pay_gap only when it is above the cash tolerance; a "not me" from a witness counts as a cash day too
    cash: rows.reduce((a, r) => a + Math.abs(Number(r.cash_diff) || 0) + Math.abs(Number(r.card_diff) || 0) + Math.abs(Number(r.pay_gap) || 0), 0),
    cashDays: rows.filter((r) => cashOff(r) || Number(r.signoffs_refused)
      // a confirmation still unanswered 2 days later counts too
      || (Number(r.signoffs_waiting) && r.business_date < addDays(businessDay(), -2))).length,
    voids: sum(rows, 'voids_comps'),
    missing: rows.filter((r) => !r.pre && !r.closed && r.business_date < businessDay()).length };
}

// ------------------------------------------------------------------ control centre
function periodRange(p, params = new URLSearchParams(), vs = 'prev') {
  // The trading day runs to 06:00, so before then "yesterday" is the day before the one still trading.
  const y = addDays(businessDay(), -1);
  let from, to, label;
  if (p === 'lw') { from = addDays(monday(businessDay()), -7); to = addDays(from, 6); label = 'Last week, Monday to Sunday'; }
  else if (p === 'y') { from = to = y; label = 'Yesterday'; }
  else if (p === 'mtd') { const first = businessDay().slice(0, 8) + '01'; from = first > y ? monthStart(y) : first; to = y; label = first > y ? 'Last month' : 'Month to date'; }
  else if (p === 'lm') { from = addMonths(businessDay(), -1); to = monthEnd(from); label = 'Last month'; }
  else if (p === 'q') { const d = parseYmd(y); from = ymd(new Date(d.getFullYear(), Math.floor(d.getMonth() / 3) * 3, 1)); to = y; label = 'Quarter to date'; }
  else if (p === 'ytd') { from = y.slice(0, 4) + '-01-01'; to = y; label = 'Year to date'; }
  else if (p === 'c' && isYmd(params.get('f')) && isYmd(params.get('t')) && params.get('f') <= params.get('t')) {
    from = params.get('f'); to = params.get('t'); if (to > today()) to = today();
    if (Math.round((parseYmd(to) - parseYmd(from)) / 864e5) > 365) from = addDays(to, -365);
    label = 'Chosen dates';
  } else { const n = p === '30' ? 30 : 7; from = addDays(y, -(n - 1)); to = y; label = `Last ${n} days`; }
  const len = Math.round((parseYmd(to) - parseYmd(from)) / 864e5) + 1;
  let pFrom, pTo, vsLabel;
  if (vs === 'ly') { pFrom = addDays(from, -364); pTo = addDays(to, -364); vsLabel = 'same weekdays last year'; }
  else if (p === 'y') { pFrom = pTo = addDays(y, -7); vsLabel = 'same day last week'; }
  else if (p === 'lw') { pFrom = addDays(from, -7); pTo = addDays(to, -7); vsLabel = 'the week before'; }
  else if (p === 'mtd' || p === 'lm') { pFrom = addMonths(from, -1); const e = monthEnd(pFrom); pTo = addDays(pFrom, len - 1) > e ? e : addDays(pFrom, len - 1); vsLabel = p === 'lm' ? 'the month before' : 'same days last month'; }
  else { pTo = addDays(from, -1); pFrom = addDays(from, -len); vsLabel = `the ${len} days before`; }
  return [from, to, pFrom, pTo, label, vsLabel];
}

async function showCC(params) {
  if (!ccRestaurants().length) { return noAccess(); }
  const st = await ccState(params);
  const { mine, p, rsel, from, to, pFrom, pTo, vsLabel } = st;

  const lastMon = addDays(monday(businessDay()), -7);
  const [allNow, allPrev, pending, adopt, deptNow, deptPrev, wk] = await Promise.all([
    reportRows(from, to),
    reportRows(pFrom, pTo),
    allRows(() => sb.from('requests').select('restaurant_id').in('restaurant_id', mine.map((r) => r.id)).eq('status', 'pending').order('id')),
    q(sb.rpc('adoption', { d_from: addDays(today(), -14), d_to: addDays(today(), -1) })).catch(() => null),
    deptRows(from, to).catch(() => null),
    deptRows(pFrom, pTo).catch(() => null),
    reportRows(addDays(lastMon, -7), addDays(lastMon, 6)).catch(() => null),
  ]);
  const pick = (rows) => rsel === 'all' ? rows : rows.filter((r) => r.restaurant_id === rsel);
  const now = pick(allNow), prev = pick(allPrev);
  // Each restaurant has its own target: one restaurant uses its own, all together a sales-weighted mix.
  const tgtOf = (r) => (r.labour_target != null ? Number(r.labour_target) : LABOUR_TARGET);
  { const withT = now.filter((r) => r.labour_target != null);
    const w = sum(withT, 'net_sales');
    if (withT.length) LABOUR_TARGET = Math.round(10 * (w ? withT.reduce((a, r) => a + tgtOf(r) * (Number(r.net_sales) || 0), 0) / w : tgtOf(withT[0]))) / 10; }
  const t = totals(now), tp = totals(prev);
  // changes against before: only days closed on both sides
  const m = matchClosed(now, prev, from, pFrom), mt = totals(m.a), mp = totals(m.b);
  const seesPay = now.some((r) => r.labour_cost != null);

  // one number per tile, the change against the period before underneath
  const kpi = (title, value, d, better = 'up', note = '') => {
    const flat = d != null && Math.abs(d) < 0.05;
    const cls = d == null || flat ? '' : (d >= 0) === (better === 'up') ? 'good' : 'bad';
    const arrow = flat ? '=' : d >= 0 ? '▲' : '▼';
    return `<div class="kpi"><span class="k">${title}</span><span class="v">${value}</span>
      <span class="d ${cls}">${d == null ? note || '&nbsp;' : `${arrow} ${Math.abs(d).toFixed(1)}% ${trText('vs ' + vsLabel)}`}</span></div>`;
  };
  // Budget and last year only over closed days: a day not closed yet would count as no sales.
  const closedNow = now.filter((r) => r.closed);
  const bud = sum(closedNow, 'budget_sales'), ly = sum(closedNow.filter((r) => r.ly_sales != null), 'ly_sales');
  const lySales = sum(closedNow.filter((r) => r.ly_sales != null), 'net_sales'), budSales = sum(closedNow, 'net_sales');
  const openN = now.filter((r) => !r.pre && !r.closed && r.business_date < businessDay()).length;
  const openNote = openN ? (openN === 1 ? ' · 1 day not closed is left out' : ` · ${openN} days not closed are left out`) : '';
  const kpis = [
    kpi('Sales without VAT, RSD', rsd(t.sales), delta(mt.sales, mp.sales)),
    bud ? kpi('Against budget', pct(100 * budSales / bud, 0), null, 'up', `Budget ${rsd(bud)} RSD${openNote}`) : '',
    ly ? kpi('Against last year', `${lySales >= ly ? '+' : '−'}${Math.abs(100 * (lySales - ly) / ly).toFixed(1)}%`, null, 'up', `Same weekdays, ${rsd(ly)} RSD${openNote}`) : '',
    kpi('Covers', rsd(t.covers), delta(mt.covers, mp.covers)),
    kpi('Average spend, RSD', rsd(t.avg), delta(mt.avg, mp.avg)),
    seesPay ? kpi('Labour cost', pct(t.labourPct), t.labourPct != null && tp.labourPct != null ? t.labourPct - tp.labourPct : null, 'down', `Target ${LABOUR_TARGET}%${t.provisional ? ` · ${trText('provisional')}` : ''}${t.incomplete ? ` · ${trText('Incomplete days')}: ${t.incomplete}` : ''}`)
      .replace(/% vs/, ' pts vs') : kpi('Labour hours', rsd(t.hours), delta(mt.hours, mp.hours), 'down'),
    kpi('Sales per labour hour, RSD', rsd(t.splh), delta(mt.splh, mp.splh)),
  ].join('') + (m.n < m.of ? `<p class="muted kpi-note">${trText('Changes compare only days closed on both sides')}: ${closedNote(m)}.</p>` : '');

  // daily sales, all chosen restaurants together
  const byDay = {};
  for (const r of now) {
    const d = (byDay[r.business_date] ||= { date: r.business_date, sales: 0, closed: 0, n: 0, cost: 0, hasCost: false, hours: 0 });
    d.sales += Number(r.net_sales) || 0; d.n += 1; d.pre = d.pre !== false && !!r.pre; d.closed += r.closed ? 1 : 0; d.hours += Number(r.hours) || 0;
    if (r.labour_cost != null) { d.cost += Number(r.labour_cost); d.hasCost = true; }
    if (!r.closed || Number(r.unconfirmed_hours) > 0) d.partial = true;
  }
  // Labour % per day only where every restaurant closed and confirmed all its hours.
  for (const d of Object.values(byDay)) if (d.partial) d.hasCost = false;
  const days = Object.values(byDay).sort((a, b) => a.date.localeCompare(b.date));

  // mother board: one row per restaurant
  const boardRows = mine.filter((r) => rsel === 'all' || r.id === rsel).map((r) => {
    const rows = allNow.filter((x) => x.restaurant_id === r.id);
    const a = totals(rows);
    const cl = rows.filter((x) => x.closed);
    a.bud = sum(cl, 'budget_sales'); a.budSales = sum(cl, 'net_sales'); a.ly = sum(cl.filter((x) => x.ly_sales != null), 'ly_sales'); a.lySales = sum(cl.filter((x) => x.ly_sales != null), 'net_sales');
    a.target = rows.find((x) => x.labour_target != null) ? tgtOf(rows.find((x) => x.labour_target != null)) : LABOUR_TARGET;
    const mm = matchClosed(rows, allPrev.filter((x) => x.restaurant_id === r.id), from, pFrom);
    return { r, a, d: delta(totals(mm.a).sales, totals(mm.b).sales) };
  }).sort((x, y) => y.a.sales - x.a.sales);

  view.innerHTML = `${ccHead(st, trText('Reports'))}
    ${ccBar('/cc', st, { dept: true })}${repFailNote(allNow, allPrev)}
    <p class="muted" style="margin:0 0 16px;font-size:13px">From End of day and confirmed hours${seesPay ? `; labour cost includes salaries, night, holiday and overtime premiums and employer contributions` : ``}.</p>
    <div class="kpis">${kpis}</div>
    <h2>Restaurants</h2>
    <div class="ccphone">${boardRows.filter(({ a }) => !st.only || a.missing || a.cash || (a.labourPct != null && a.labourPct > a.target) || (a.bud && a.budSales < a.bud)).map(({ r, a }) => `<div class="card"><b><a href="#/cc?p=${esc(p)}&r=${esc(r.id)}" data-raw>${esc(r.name)}</a></b><div class="kvs">
      <div class="kv"><span>${trText('Sales without VAT, RSD')}</span><b>${rsd(a.sales)}</b></div>
      ${seesPay ? `<div class="kv"><span>${trText('Labour %')}</span><b class="${a.labourPct > a.target ? 'bad' : ''}">${pct(a.labourPct)}</b></div>` : ''}
      <div class="kv"><span>${trText('Cash and card differences, RSD')}</span><b class="${a.cash ? 'bad' : ''}">${a.cash ? rsd(a.cash) : '0'}</b></div>
      ${a.missing ? `<div class="kv"><span>${trText('Days not closed')}</span><b class="bad">${a.missing}</b></div>` : ''}</div></div>`).join('')}</div>
    <div class="grid-wrap sticky1 cctable"><table class="board sortable" id="cc-rt"><thead><tr><th data-sort="t">Restaurant</th><th class="n" data-sort="n">Sales, RSD</th><th class="n" data-sort="n">vs before</th><th class="n" data-sort="n">Budget, RSD</th><th class="n" data-sort="n">vs budget</th><th class="n" data-sort="n">vs last year</th><th class="n" data-sort="n">Covers</th>
      <th class="n" data-sort="n">Avg spend, RSD</th>${seesPay ? '<th class="n" data-sort="n">Labour</th><th class="n" data-sort="n">Labour target</th>' : ''}<th class="n" data-sort="n">Sales / hour, RSD</th><th class="n" data-sort="n">Days not closed</th><th class="n" data-sort="n">Cash and card differences, RSD</th></tr></thead>
      <tbody>${boardRows.filter(({ a }) => !st.only || a.missing || a.cash || (a.labourPct != null && a.labourPct > a.target) || (a.bud && a.budSales < a.bud)).map(({ r, a, d }) => `<tr><td><a href="#/cc?p=${esc(p)}&r=${esc(r.id)}">${esc(r.name)}</a></td><td class="n" data-v="${a.sales || 0}">${rsd(a.sales)}</td>
        <td class="n ${d == null || Math.abs(d) < 0.05 ? '' : d > 0 ? 'good' : 'bad'}" data-v="${d ?? ''}">${d == null ? '–' : Math.abs(d) < 0.05 ? '0.0%' : (d > 0 ? '+' : '') + d.toFixed(1) + '%'}</td>
        <td class="n" data-v="${a.bud || ''}">${a.bud ? rsd(a.bud) : '–'}</td>
        <td class="n ${a.bud && a.budSales < a.bud ? 'bad' : ''}" data-v="${a.bud ? 100 * a.budSales / a.bud : ''}">${a.bud ? pct(100 * a.budSales / a.bud, 0) : '–'}</td>
        <td class="n ${a.ly && a.lySales < a.ly ? 'bad' : a.ly ? 'good' : ''}" data-v="${a.ly ? 100 * (a.lySales - a.ly) / a.ly : ''}">${a.ly ? `${a.lySales >= a.ly ? '+' : '−'}${Math.abs(100 * (a.lySales - a.ly) / a.ly).toFixed(1)}%` : '–'}</td><td class="n" data-v="${a.covers || 0}">${rsd(a.covers)}</td>
        <td class="n" data-v="${a.avg || 0}">${rsd(a.avg)}</td>${seesPay ? `<td class="n ${a.labourPct > a.target ? 'bad' : ''}" data-v="${a.labourPct ?? ''}">${pct(a.labourPct)}</td><td class="n" data-v="${a.target ?? ''}">${a.target != null ? a.target + '%' : '–'}</td>` : ''}
        <td class="n" data-v="${a.splh || 0}">${rsd(a.splh)}</td><td class="n ${a.missing ? 'bad' : ''}" data-v="${a.missing || 0}">${a.missing || ''}</td><td class="n ${a.cash ? 'bad' : ''}" data-v="${a.cash || 0}">${a.cash ? `${a.cashDays} ${a.cashDays === 1 ? 'day' : 'days'}, ${rsd(a.cash)}` : ''}</td></tr>`).join('')}</tbody>
      ${boardRows.length > 1 ? `<tfoot><tr class="total"><td>Total</td><td class="n">${rsd(t.sales)}</td><td class="n">${(() => { const dd = delta(mt.sales, mp.sales); return dd == null ? '–' : (dd > 0 ? '+' : '') + dd.toFixed(1) + '%'; })()}</td><td class="n">${bud ? rsd(bud) : '–'}</td><td class="n">${bud ? pct(100 * budSales / bud, 0) : '–'}</td><td class="n">${ly ? `${lySales >= ly ? '+' : '−'}${Math.abs(100 * (lySales - ly) / ly).toFixed(1)}%` : '–'}</td>
        <td class="n">${rsd(t.covers)}</td><td class="n">${rsd(t.covers ? t.sales / t.covers : null)}</td>${seesPay ? `<td class="n">${pct(t.labourPct)}</td><td class="n">${LABOUR_TARGET}%</td>` : ''}<td class="n"></td><td class="n">${boardRows.reduce((x, { a }) => x + (a.missing || 0), 0) || ''}</td><td class="n"></td></tr></tfoot>` : ''}</table></div>
    <p class="muted" style="font-size:13px">${trText('Sales without VAT, in RSD')}, ${esc(trText(st.label).toLowerCase())}. ${trText('Tap a column heading to sort.')}</p>
    <div id="cc-brief"></div>
    <h2>What needs a look</h2>
    <div class="list" id="insights">${insights(now, prev, t, tp, mine, pending, seesPay, mt, mp).filter((i) => !st.only || ['bad', 'warn'].includes(i.level)).map((i) =>
      `<div class="insight lv-${i.level}"><span class="tag">${i.tag}</span><span>${i.text}</span></div>`).join('') || '<div class="ok">Nothing unusual in this period.</div>'}</div>
    ${days.length > 1 ? `<div class="row" style="margin-top:32px"><h2 style="margin:0">Sales by day, without VAT</h2><span class="spacer"></span>
      <button class="link" id="tbl">Show as table</button></div>
      <div id="chart">${salesChart(days)}</div><div id="daytable" hidden>${dayTable(days, seesPay)}</div>` : ''}
    ${p === 'lw' ? '' : !wk || wk.failed?.length ? couldNot('Week in review') : weeklyDigest(pick(wk), st, seesPay)}
    ${!deptNow ? couldNot('Labour by department') : deptBlock(deptNow.filter((x) => (rsel === 'all' || x.restaurant_id === rsel) && (st.dept === 'all' || fold(x.department || '') === st.dept)), (deptPrev || []).filter((x) => rsel === 'all' || x.restaurant_id === rsel), now, vsLabel, mine.length > 1 && rsel === 'all')}
    ${deptNow && !deptPrev ? `<p class="muted" style="font-size:13px" role="alert">${trText('The period before could not load, so there is no comparison.')} <button type="button" class="link" onclick="location.reload()">${trText('Try again')}</button></p>` : ''}
    ${!adopt ? couldNot('Is the team using it?') : adoptionBlock(adopt.filter((x) => rsel === 'all' || x.restaurant_id === rsel))}`;

  bindCcBar('/cc', st);
  ccSections(params, [['forecast', 'Forecast', showCCForecast], ['rank', 'Ranking', showCCRank]]);
  // owners and the CEO: yesterday's traffic lights per restaurant, as a table (moved here from Today)
  if ((isOwner() || me.is_ceo) && $('#cc-brief')) ownerBrief((me.restaurants || []).filter((r) => r.kind !== 'head_office' && !r.closed), 'table')
    .then((h) => { if ($('#cc-brief')) $('#cc-brief').innerHTML = h; }).catch((e) => console.error(e));
  if ($('#tbl')) $('#tbl').onclick = (e) => {
    const show = $('#daytable').hidden; $('#daytable').hidden = !show; $('#chart').hidden = show;
    e.target.textContent = show ? 'Show as chart' : 'Show as table';
  };
}

// ---- Exports: every reporting file for the chosen period and restaurants
// At group level every table can go to Excel as it is shown (filters and period included).
function tableDownloads(path) {
  view.querySelectorAll('table.board').forEach((t, i) => {
    if (t.dataset.dl || t.closest('.sheet')) return; t.dataset.dl = '1';
    const b = document.createElement('button'); b.className = 'link dlt'; b.type = 'button'; b.textContent = trText('Download this table (CSV)');
    b.onclick = () => {
      // Raw values: a cell's own number when it has one, otherwise the text read in the page's language
      // (Serbian writes 2.039 for two thousand and 5,3 for five point three), so the file never mixes them up.
      const sr = (localStorage.getItem('lang') || 'sr') === 'sr';
      const rows = [...t.querySelectorAll('tr')].filter((tr) => !tr.hidden).map((tr) => [...tr.children].map((c) => {
        if (c.dataset.v !== undefined && c.dataset.v !== '' && Number.isFinite(Number(c.dataset.v))) return Math.round(Number(c.dataset.v) * 100) / 100;
        const v = c.textContent.replace(/\s+/g, ' ').trim();
        let n = v.replace(/^\+/, '').replace(/^−/, '-').replace(/\s?%$/, '');
        n = sr ? n.replace(/\./g, '').replace(',', '.') : n.replace(/,/g, '');
        return /^-?\d+(\.\d+)?$/.test(n) ? Number(n) : v; }));
      const h1 = view.querySelector('h1')?.textContent.trim().toLowerCase().replace(/[^a-z0-9]+/g, '-') || 'table';
      downloadCsv(`${h1}${i ? '-' + (i + 1) : ''}-${today()}.csv`, rows[0] || [], rows.slice(1));
    };
    (t.closest('.grid-wrap') || t).after(b);
  });
}

// Sortable tables: tap a heading to sort by it (again to reverse). The total row stays at the bottom.
document.addEventListener('click', (e) => {
  const th = e.target.closest('table.sortable th[data-sort]'); if (!th) return;
  const tbl = th.closest('table'), i = [...th.parentElement.children].indexOf(th), body = tbl.tBodies[0];
  const dir = th.getAttribute('aria-sort') === 'descending' ? 1 : -1;
  tbl.querySelectorAll('th[aria-sort]').forEach((x) => x.removeAttribute('aria-sort'));
  th.setAttribute('aria-sort', dir === 1 ? 'ascending' : 'descending');
  const key = (tr) => { const c = tr.children[i]; if (th.dataset.sort === 't') return c.textContent.trim(); const v = c.dataset.v; return v === '' || v == null ? -Infinity : Number(v); };
  [...body.rows].sort((a, b) => { const x = key(a), y = key(b); return (typeof x === 'string' ? x.localeCompare(y) : x - y) * dir; }).forEach((tr) => body.append(tr));
});

// Is the app being used? Last 14 days, per restaurant.
function adoptionBlock(rows) {
  if (!rows.length) return '';
  const share = (a, b) => (b ? Math.round((100 * a) / b) : null);
  const cell = (v) => `<td class="n">${v == null ? '–' : `${v}%<div class="bar" aria-hidden="true"><i style="width:${v}%"></i></div>`}</td>`;
  return `<h2>Is the team using it?</h2><p class="muted" style="margin-top:-8px">Last 14 days. Sign-ins over the last 30 days.</p>
    <div class="grid-wrap adopt"><table class="board"><thead><tr><th>Restaurant</th><th class="n">Staff with a PIN</th><th class="n">Signed in</th><th class="n">Shifts clocked</th>
      <th class="n">Closed by 11:00</th><th class="n">Rota out by Thursday</th><th class="n">Requests answered in 48 h</th></tr></thead>
    <tbody>${rows.map((x) => `<tr><td>${esc(x.restaurant)}</td>${cell(share(x.with_pin, x.staff))}${cell(share(x.signed_in_30d, x.staff))}${cell(share(x.shifts_clocked, x.shifts))}
      ${cell(share(x.closes_by_11, x.days))}${cell(share(x.rota_by_thursday, x.weeks))}${cell(share(x.requests_in_48h, x.requests_decided))}</tr>`).join('')}</tbody></table></div>`;
}

// CSV for Excel and the accountant: UTF-8 with a byte-order mark so č, ć, đ, š, ž open correctly.
// Files for the accountant (fresh board decision 6): Serbian headers, semicolons, decimal comma, dd.mm.yyyy.
const CSV_WORDS = { approved: 'odobreno', pending: 'na čekanju', declined: 'odbijeno', cancelled: 'otkazano', withdrawn: 'povučeno', yes: 'da', no: 'ne',
  employee: 'zaposleni', casual: 'povremeni', rota: 'iz rasporeda', clock: 'sa sata', changed: 'izmenjeno', typed: 'uneto ručno', app: 'u aplikaciji', paper: 'na papiru',
  annual_leave: 'godišnji odmor', paid_leave: 'plaćeno odsustvo', unpaid_leave: 'neplaćeno odsustvo', sick: 'bolovanje', maternity: 'porodiljsko odsustvo', swap: 'zamena smene',
  draft: 'nacrt', published: 'objavljeno', locked: 'zaključano', 'First part': 'prvi deo', 'Second part': 'drugi deo', Whole: 'ceo' };
function csvValue(v) {
  if (v == null || v === '') return '';
  if (typeof v === 'number') return Number.isFinite(v) ? String(v).replace('.', ',') : '';
  if (typeof v === 'boolean') return v ? 'da' : 'ne';
  const t = String(v);
  if (/^-?\d+(\.\d+)?$/.test(t) && !/^-?0\d/.test(t)) return t.replace('.', ',');
  let m = t.match(/^(\d{4})-(\d{2})-(\d{2})(?:[T ](\d{2}):(\d{2}))?/);
  if (m && (t.length === 10 || /^\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}/.test(t))) return `${m[3]}.${m[2]}.${m[1]}` + (m[4] ? ` ${m[4]}:${m[5]}` : '');
  m = t.match(/^(\d{4})-(\d{2})$/);
  if (m) return `${m[2]}.${m[1]}`;
  if (SERVER_NOTE.test(t)) return toSr(t);
  if (CSV_WORDS[t]) return CSV_WORDS[t];   // stored codes (status, source, kind) in Serbian
  return /[A-Za-z]/.test(t) ? srLabel(t) : t;   // fixed words (Approved, Yes, contract types) in Serbian; names and notes stay as typed
}
function downloadCsv(name, head, rows) {
  sb.rpc('log_export', { file: String(name).slice(0, 200), n: rows.length }).then(() => {}, () => {});   // who downloaded what (package C)
  // Real numbers go out as they are; any text that a spreadsheet could run as a formula gets a leading ' (OWASP list incl. tab and CR).
  const cell = (v) => { const t = csvValue(v); if (t === '') return '';
    if (/^-?\d+(,\d+)?$/.test(t) && !/^-?0\d/.test(t)) return t;
    const safe = /^[=+\-@\t\r]/.test(t) ? "'" + t : t; return /[";\n\r\t']/.test(safe) ? `"${safe.replace(/"/g, '""')}"` : safe; };
  const text = '\ufeff' + [head.map((h) => { const y = String(h).match(/^Leave left (\d{4})$/); return y ? `Preostalo dana odmora ${y[1]}` : srLabel(h); }), ...rows].map((r) => r.map(cell).join(';')).join('\r\n');
  const url = URL.createObjectURL(new Blob([text], { type: 'text/csv;charset=utf-8' }));
  const a = document.createElement('a'); a.href = url; a.download = name; document.body.append(a); a.click(); a.remove();
  setTimeout(() => URL.revokeObjectURL(url), 2000);
}

// Plain-language findings, worst first.
function insights(now, prev, t, tp, mine, pending, seesPay, mt = t, mp = tp) {
  const out = [];
  const name = (id) => mine.length > 1 ? esc(mine.find((r) => r.id === id)?.name || '') + ': ' : '';
  const missing = now.filter((r) => !r.pre && !r.closed && r.business_date < businessDay());
  if (missing.length) out.push({ level: 'bad', tag: 'Not closed', text: missing.length <= 4
    ? trText('{x} is not closed yet.').replace('{x}', missing.map((r) => name(r.restaurant_id) + trText(dayLabel(r.business_date))).join(', '))
    : trText('{n} days are not closed yet.').replace('{n}', missing.length) });
  // Board 3: one line per kind once there are more than 3, so the list stays short at 20 restaurants.
  const cash = now.filter((x) => Math.abs(Number(x.cash_diff) || 0) > CASH_TOL), cards = now.filter((x) => Math.abs(Number(x.card_diff) || 0) > CASH_TOL), inc = now.filter((x) => (x.incidents || '').trim());
  const sumAbs = (rs, k) => rs.reduce((a, r) => a + Math.abs(Number(r[k]) || 0), 0);
  if (cash.length > 3) out.push({ level: 'bad', tag: 'Cash', text: `${trText('Cash differences on {n} days').replace('{n}', cash.length)}, ${rsd(sumAbs(cash, 'cash_diff'))} RSD ${trText('either way')}. <a href="#/cc/cash">${trText('Open Cash')}</a>` });
  else for (const r of cash) {
    out.push({ level: 'bad', tag: 'Cash', text: `${name(r.restaurant_id)}${dayLabel(r.business_date)}: ${Number(r.cash_diff) > 0 ? '+' : ''}${rsd(r.cash_diff)} RSD. ${esc(r.diff_reason || '')}` });
  }
  if (cards.length > 3) out.push({ level: 'bad', tag: 'Cards', text: `${trText('Card differences on {n} days').replace('{n}', cards.length)}, ${rsd(sumAbs(cards, 'card_diff'))} RSD ${trText('either way')}. <a href="#/cc/cash">${trText('Open Cash')}</a>` });
  else for (const r of cards) {
    out.push({ level: 'bad', tag: 'Cards', text: `${name(r.restaurant_id)}${dayLabel(r.business_date)}: ${trText('terminal {x} RSD against the POS.').replace('{x}', (Number(r.card_diff) > 0 ? '+' : '') + rsd(r.card_diff))} ${esc(r.card_diff_reason || '')}` });
  }
  if (inc.length > 3) out.push({ level: 'warn', tag: 'Incident', text: `${trText('{n} days with an incident note').replace('{n}', inc.length)}: ${inc.slice(-3).map((r) => `<a href="#/end?r=${r.restaurant_id}&d=${r.business_date}&at=takings">${name(r.restaurant_id)}${dayLabel(r.business_date)}</a>`).join(', ')}…` });
  else for (const r of inc) {
    out.push({ level: 'warn', tag: 'Incident', text: `${name(r.restaurant_id)}${dayLabel(r.business_date)}: ${esc(r.incidents)} <a href="#/end?r=${r.restaurant_id}&d=${r.business_date}&at=takings">Open the day</a>` });
  }
  if (seesPay) {
    if (t.noRate) out.push({ level: 'bad', tag: 'Pay', text: trText('People with hours but no pay rate: {n}. Labour cost is too low until you add it in People.').replace('{n}', t.noRate) });
    const tg = (r) => (r.labour_target != null ? Number(r.labour_target) : LABOUR_TARGET);
    const high = now.filter((r) => r.closed && r.labour_pct != null && Number(r.labour_pct) > tg(r));
    if (high.length) out.push({ level: 'warn', tag: 'Labour', text: `${trText('Days with labour cost above target: {n}').replace('{n}', high.length)}: ` +
      high.slice(0, 4).map((r) => `${name(r.restaurant_id)}${trText(dayLabel(r.business_date))} ${trText(pct(Number(r.labour_pct)))} / ${tg(r)}%`).join(', ') + '.' });
  }
  if (t.unconfirmed > 0) {
    const first = now.filter((r) => Number(r.unconfirmed_hours) > 0).sort((a, b) => a.business_date.localeCompare(b.business_date))[0];
    out.push({ level: 'warn', tag: 'Hours', text: `${trText('Hours not confirmed yet: {n}. Labour cost counts them provisionally until they are.').replace('{n}', trText(t.unconfirmed.toFixed(1)))} <a href="#/end?r=${first.restaurant_id}&d=${first.business_date}&at=hours">${trText('Confirm hours')}</a>` });
  }
  // changes only over days closed on both sides
  const dSales = delta(mt.sales, mp.sales);
  if (dSales != null && Math.abs(dSales) >= 5) out.push({ level: dSales < 0 ? 'warn' : 'good', tag: 'Sales',
    text: trText(dSales < 0 ? 'Sales down {p}% on the period before ({a} against {b} RSD).' : 'Sales up {p}% on the period before ({a} against {b} RSD).')
      .replace('{p}', trText(Math.abs(dSales).toFixed(1))).replace('{a}', trText(rsd(mt.sales))).replace('{b}', trText(rsd(mp.sales))) });
  const dAvg = delta(mt.avg, mp.avg), dCov = delta(mt.covers, mp.covers);
  if (dAvg != null && dCov != null && Math.sign(dAvg) !== Math.sign(dCov) && Math.abs(dAvg) >= 3) out.push({ level: 'info', tag: 'Spend',
    text: trText(dCov >= 0 ? 'Covers up {a}% but average spend down {b}%: worth a look at upselling.' : 'Covers down {a}% but average spend up {b}%: worth a look at upselling.')
      .replace('{a}', Math.abs(dCov).toFixed(0)).replace('{b}', Math.abs(dAvg).toFixed(0)) });
  if (t.sales && t.voids / t.sales > 0.02) out.push({ level: 'warn', tag: 'Voids', text: trText('Voids and comps are {x} of sales (keep under 2%).').replace('{x}', trText(pct(100 * t.voids / t.sales))) });
  const dSplh = delta(mt.splh, mp.splh);
  if (dSplh != null && dSplh <= -8) out.push({ level: 'warn', tag: 'Rota', text: trText('Sales per labour hour fell {x}%: more hours for less business. Check the rota against covers.').replace('{x}', Math.abs(dSplh).toFixed(0)) });
  const wk = {};
  for (const r of now.filter((x) => x.closed)) { const k = parseYmd(r.business_date).getDay(); (wk[k] ||= []).push(Number(r.net_sales)); }
  const avgs = Object.entries(wk).map(([k, v]) => [Number(k), v.reduce((a, b) => a + b, 0) / v.length]).sort((a, b) => b[1] - a[1]);
  if (avgs.length >= 5) {
    const dn = (k) => ['Sunday', 'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday'][k];
    out.push({ level: 'info', tag: 'Pattern', text: trText('Busiest day {a} ({x} RSD on average), quietest {b} ({y}).').replace('{a}', trText(dn(avgs[0][0]))).replace('{x}', trText(rsd(avgs[0][1])))
      .replace('{b}', trText(dn(avgs[avgs.length - 1][0]))).replace('{y}', trText(rsd(avgs[avgs.length - 1][1]))) });
  }
  if (pending.length) out.push({ level: 'info', tag: 'Team', text: `${trText('Day-off and leave requests waiting: {n}.').replace('{n}', pending.length)} <a href="#/requests">${trText('Open requests')}</a>` });
  const order = { bad: 0, warn: 1, good: 2, info: 3 };
  return out.sort((a, b) => order[a.level] - order[b.level]).slice(0, 8);
}

// One series, so no legend. Each bar has a hover tooltip; a table view sits beside it.
function salesChart(days) {
  // Drawn at the width it is shown at, so the text stays 11 px on a phone and on a wide screen.
  const W = Math.round(Math.max(300, Math.min(1200, view.clientWidth || 760))), H = 220, padL = 48, padB = 26, padT = 10;
  const max = Math.max(...days.map((d) => d.sales), 1);
  const step = niceStep(max / 4), top = Math.ceil(max / step) * step;
  const bw = (W - padL) / days.length, gap = Math.max(2, bw * 0.25);
  const y = (v) => padT + (H - padT - padB) * (1 - v / top);
  const grid = Array.from({ length: Math.round(top / step) + 1 }, (_, i) => i * step).map((v) =>
    `<line x1="${padL}" x2="${W}" y1="${y(v)}" y2="${y(v)}" class="gl"/><text x="${padL - 8}" y="${y(v) + 4}" class="ax" text-anchor="end">${v >= 1e6 ? (v / 1e6).toFixed(1) + 'M' : Math.round(v / 1000) + 'k'}</text>`).join('');
  const every = Math.ceil(days.length / Math.max(4, Math.floor((W - padL) / 48)));
  const bars = days.map((d, i) => {
    const x = padL + i * bw + gap / 2, w = bw - gap, h = Math.max(0, y(0) - y(d.sales));
    const path = h ? `M${x},${y(0)} V${y(d.sales)} H${x + w} V${y(0)} Z` : '';
    const tip = `${dayLabel(d.date)}: ${rsd(d.sales)} RSD${d.closed < d.n ? ` (${d.n - d.closed} not closed)` : ''}${d.hasCost && d.sales ? `, ${trText('labour')} ${pct(100 * d.cost / d.sales)}` : ''}`;
    return `<g class="bar${d.closed < d.n ? ' open' : ''}"><rect x="${padL + i * bw}" y="${padT}" width="${bw}" height="${H - padT - padB}" class="hit"><title>${tip}</title></rect>
      ${path ? `<path d="${path}"><title>${tip}</title></path>` : `<text x="${x + w / 2}" y="${y(0) - 6}" class="ax" text-anchor="middle">–</text>`}
      ${i % every === 0 ? `<text x="${x + w / 2}" y="${H - 8}" class="ax" text-anchor="middle">${parseYmd(d.date).getDate()}</text>` : ''}</g>`;
  }).join('');
  return `<svg class="chart" viewBox="0 0 ${W} ${H}" width="${W}" height="${H}" role="img" aria-label="Sales without VAT by day">${grid}<line x1="${padL}" x2="${W}" y1="${y(0)}" y2="${y(0)}" class="base"/>${bars}</svg>`;
}
// Labour by department: hours and (for pay roles) cost, share of labour, % of that restaurant's sales, and the change.
// The comparison period as a whole sentence each, so Serbian gets the right case.
const CHANGE_VS = { 'same weekdays last year': 'Change is against the same weekdays last year.', 'same day last week': 'Change is against the same day last week.',
  'the week before': 'Change is against the week before.', 'same days last month': 'Change is against the same days last month.', 'the month before': 'Change is against the month before.' };
const changeVs = (v) => { const n = /^the (\d+) days before$/.exec(v)?.[1]; return n ? trText('Change is against the {n} days before.').replace('{n}', n) : trText(CHANGE_VS[v] || `Change is against ${v}.`); };
const COMPARED = { 'same weekdays last year': 'Compared with the same weekdays last year.', 'same day last week': 'Compared with the same day last week.',
  'the week before': 'Compared with the week before.', 'same days last month': 'Compared with the same days last month.', 'the month before': 'Compared with the month before.' };
const comparedWith = (v) => { const n = /^the (\d+) days before$/.exec(v)?.[1]; return n ? trText('Compared with the {n} days before.').replace('{n}', n) : trText(COMPARED[v] || `Compared with ${v}.`); };
function deptBlock(rows, prev, report, vsLabel, showRest) {
  if (!rows.length) return '';
  const pay = rows.some((r) => r.labour_cost != null);
  const salesOf = (rid) => sum(report.filter((r) => r.restaurant_id === rid && r.closed), 'net_sales');
  const totalCost = sum(rows, 'labour_cost'), totalHours = sum(rows, 'hours');
  const before = (r) => prev.find((x) => x.restaurant_id === r.restaurant_id && x.department_id === r.department_id);
  const bar = (v) => `<span class="dbar"><i style="width:${Math.max(0, Math.min(100, v)).toFixed(1)}%"></i></span>`;
  const body = rows.map((r) => {
    const b = before(r), share = pay ? (totalCost ? 100 * r.labour_cost / totalCost : null) : (totalHours ? 100 * r.hours / totalHours : null);
    const sales = salesOf(r.restaurant_id), ofSales = pay && sales ? 100 * r.labour_cost / sales : null;
    const d = pay ? delta(Number(r.labour_cost), b ? Number(b.labour_cost) : null) : delta(Number(r.hours), b ? Number(b.hours) : null);
    return `<tr>${showRest ? `<td>${esc(r.restaurant)}</td>` : ''}<td>${esc(r.department)}${r.section ? ` <span class="muted">${r.section}</span>` : ''}</td>
      <td class="n">${rsd(r.people)}</td><td class="n">${Number(r.hours).toFixed(1)}${Number(r.unconfirmed_hours) > 0 ? ` <span class="muted" title="Not confirmed yet">+${Number(r.unconfirmed_hours).toFixed(1)}</span>` : ''}</td>
      ${pay ? `<td class="n">${rsd(r.labour_cost)}</td><td class="n">${pct(ofSales)}</td>` : ''}
      <td class="n">${share == null ? '–' : `${bar(share)} ${pct(share, 0)}`}</td>
      <td class="n ${d == null || Math.abs(d) < 0.05 ? '' : d > 0 ? 'bad' : 'good'}">${d == null ? '–' : (d > 0 ? '+' : '') + d.toFixed(1) + '%'}</td></tr>`;
  }).join('');
  return `<h2>Labour by department</h2>
    <p class="muted" style="margin-top:-8px">Confirmed hours${pay ? ' and labour cost (pay, premiums, salaries, paid absences and employer contributions)' : ''}, by each person's department. <span>${esc(changeVs(vsLabel))}</span></p>
    <div class="grid-wrap"><table class="board dept"><thead><tr>${showRest ? '<th>Restaurant</th>' : ''}<th>Department</th><th class="n">People</th><th class="n">Hours</th>
      ${pay ? '<th class="n">Labour cost, RSD</th><th class="n">% of sales</th>' : ''}<th class="n">${pay ? 'Share of labour cost' : 'Share of hours'}</th><th class="n">vs before</th></tr></thead>
      <tbody>${body}</tbody>
      <tfoot><tr>${showRest ? '<td></td>' : ''}<td><b>Total</b></td><td class="n">${rsd(sum(rows, 'people'))}</td><td class="n"><b>${totalHours.toFixed(1)}</b></td>
        ${pay ? `<td class="n"><b>${rsd(totalCost)}</b></td><td class="n">${pct((() => { const s2 = [...new Set(rows.map((r) => r.restaurant_id))].reduce((a, id) => a + salesOf(id), 0); return s2 ? 100 * totalCost / s2 : null; })())}</td>` : ''}<td></td><td></td></tr></tfoot></table></div>`;
}
function niceStep(raw) { const p = 10 ** Math.floor(Math.log10(raw || 1)); return [1, 2, 2.5, 5, 10].map((m) => m * p).find((s) => s >= raw); }
function dayTable(days, seesPay) {
  return `<div class="grid-wrap"><table class="board"><thead><tr><th>Day</th><th class="n">Sales without VAT, RSD</th><th class="n">Labour hours</th>${seesPay ? '<th class="n">Labour</th>' : ''}<th class="n">Closed</th></tr></thead>
    <tbody>${days.map((d) => `<tr><td>${dayLabel(d.date)}${d.pre ? ` <span class="muted">· ${trText('pre-opening')}</span>` : ''}</td><td class="n">${rsd(d.sales)}</td><td class="n">${rsd(d.hours)}</td>
      ${seesPay ? `<td class="n">${d.hasCost && d.sales ? pct(100 * d.cost / d.sales) : '–'}</td>` : ''}<td class="n">${d.closed}/${d.n}</td></tr>`).join('')}</tbody></table></div>`;
}

// ------------------------------------------------------------------ End of day: takings and cash, then hours, for one day
// Late at night the GM closes today; during the day they usually finish yesterday.
const endOfDayDefault = () => { const h = Number(nowBG().slice(11, 13)); return h >= 6 && h < 17 ? addDays(today(), -1) : businessDay(); };

// ---- Kitchen lead: the rota and the clocked hours of their own department. No money, pay or other departments.
// Typed but unsaved rota times, kept per person and day while the lead moves between days (board round 17).
const leadDrafts = new Map();   // "me|restaurant|week|person|day" -> { s, e, b }
const leadFails = new Map();    // the same keys -> why the last save of that draft was refused
async function showLead(params) {
  if (!me.lead_department) return noAccess();
  const w = /^\d{4}-\d\d-\d\d$/.test(params.get('w') || '') ? monday(params.get('w')) : monday(businessDay());
  const data = await q(sb.rpc('lead_week', { week: w }));
  const certs = (await q(sb.rpc('cert_register', { rid: data.restaurant_id })).catch(() => [])) || [];
  const warns = data.warnings || [], weekH = data.week_hours || {};
  const days = [0, 1, 2, 3, 4, 5, 6].map((i) => addDays(w, i));
  const day = days.includes(params.get('d')) ? params.get('d') : days.includes(businessDay()) ? businessDay() : days[0];
  const rid = data.restaurant_id, locked = data.status === 'locked', past = day < today();
  const nm = (id) => data.people.find((p) => p.id === id)?.name || '';
  const can = data.hours.filter((h) => h.can);
  const net = (h) => { const m = (t) => Number(t.slice(0, 2)) * 60 + Number(t.slice(3, 5)); let d = m(h.end) - m(h.start); if (d <= 0) d += 1440; return Math.max(0, d - (h.break_min || 0)) / 60; };
  const rowOf = (p) => {
    const ss = data.shifts.filter((s) => s.person_id === p.id && s.day === day), s = ss[0];
    const own = p.id === me.person_id && data.status === 'published';
    const off = (data.away || []).filter((a) => a.person_id === p.id);
    const today_ = off.filter((a) => a.from <= day && a.to >= day), okOff = today_.find((a) => !a.pending), asked = today_.find((a) => a.pending);
    const offTxt = (a) => trText({ leave: a.pending ? 'Leave asked' : 'On leave', 'day off': a.pending ? 'Day off asked' : 'Day off', away: a.pending ? 'Away asked' : 'Away' }[a.what] || 'Away');
    const fixed = ss.length > 1 || (s && s.kind !== 'work') || past || locked || own || (okOff && !s);
    const who = `<b data-raw>${esc(p.name)}</b>${p.job_title ? ` <span class="muted" data-raw>${esc(p.job_title)}</span>` : ''} <span class="muted">${trText('{n} h this week').replace('{n}', n2(weekH[p.id] || 0))}</span>${warns.some((x) => x.person_id === p.id) ? ` <span class="pill declined">${trText('Warning')}</span>` : ''}${okOff ? ` <span class="pill declined">${offTxt(okOff)}</span>` : ''}${asked ? ` <span class="pill pending">${offTxt(asked)}</span>` : ''}${off.length ? `<small class="muted" style="display:block">${off.map((a) => `${offTxt(a)}: ${dayLabel(a.from)}${a.to !== a.from ? ` – ${dayLabel(a.to)}` : ''}`).join(' · ')}</small>` : ''}`;
    if (fixed) return `<div class="card item"><div class="t">${who}<span class="muted">${ss.length ? ss.map((x) => (x.kind === 'work' ? `${x.start}–${x.end}` : trText(KIND_LABEL[x.kind] || x.kind))).join(', ') : trText('No shift')}${own && !past && !locked ? ` · ${trText('Your own published shift is changed by the GM')}` : ''}</span></div></div>`;
    return `<div class="card item leadrow" data-ask="${asked ? esc(offTxt(asked)) : ''}" data-p="${p.id}" data-s="${s?.start || ''}" data-e="${s?.end || ''}" data-b="${s?.break_min ?? ''}"><div class="t">${who}</div>
      <div class="row leadtimes"><label>${trText('Start')}${timeField('', s?.start || '', 'ls')}</label><label>${trText('End')}${timeField('', s?.end || '', 'le')}</label>
      <label>${trText('Break, min')}<input type="text" inputmode="numeric" class="lb" value="${s?.break_min ?? ''}" placeholder="0"></label></div></div>`;
  };
  view.className = 'narrowpage';
  view.innerHTML = `<p class="eyebrow" data-raw>${esc(data.department || '')}</p><h1>${trText('My department')}</h1>
    <div class="row weeknav" style="margin:12px 0"><button id="ld-prev" aria-label="${esc(trText('Week before'))}">‹</button><b style="min-width:180px;text-align:center">${trText('Week of')} ${dayLabel(w)}</b>
      <button id="ld-next" aria-label="${esc(trText('Next week'))}">›</button></div>
    ${locked ? `<div class="notice">${trText('This week is locked: hours and pay are final.')}</div>` : ''}
    ${warns.length ? `<div class="notice ldwarn"><b>${trText('Labour rule warnings')}</b><ul class="warnlist">${warns.map((x) => `<li>${x.full_name ? `<span data-raw>${esc(x.full_name)}</span>${x.work_date ? `, ${dayLabel(x.work_date)}` : ''}: ` : ''}<span>${esc(trText(x.warning))}</span></li>`).join('')}</ul></div>` : ''}
    <section aria-labelledby="h-ld-r"><h2 id="h-ld-r">${trText('Rota')}</h2>
      <div class="row ld-days">${days.map((d) => `<button type="button" class="chipbtn${d === day ? ' on' : ''}" data-d="${d}"${d === day ? ' aria-current="true"' : ''}>${dayLabel(d)}</button>`).join('')}</div>
      <div class="list" style="margin-top:12px">${data.people.map(rowOf).join('') || `<div class="card">${trText('Nobody in this department yet.')}</div>`}</div>
      <p class="muted" style="font-size:13px">${trText('Empty both times to remove a shift. Split shifts, days off and leave are changed by the manager.')}</p>
      <p class="notice warn" id="ld-unsaved" role="status" hidden></p>
      <div id="ld-fails"></div>
      <p class="error" id="ld-m" role="alert"></p>
      ${!past && !locked && data.people.length ? `<div class="row end"><button type="button" class="primary" id="ld-save">${trText('Save the day')}</button></div>` : ''}</section>
    <section aria-labelledby="h-ld-h"><h2 id="h-ld-h">${trText('Hours to confirm')}</h2>
      ${data.hours.length ? `<div class="list">${data.hours.map((h) => `<div class="card item"><div class="t"><b data-raw>${esc(h.name)}</b><span class="muted">${dayLabel(h.day)} · ${h.start}–${h.end} · ${n2(net(h))} h</span></div>
        <span class="pill ${h.confirmed ? 'approved' : h.can ? 'pending' : ''}">${trText(h.confirmed ? 'Confirmed' : h.can ? 'To check' : h.clocked ? 'The manager confirms' : 'Not clocked: the manager confirms')}</span></div>`).join('')}</div>` : `<div class="card">${trText('No hours this week')}</div>`}
      <p class="muted" style="font-size:13px">${trText('You confirm only hours that came from the clock, for your own department. Typed hours and your own wait for the manager.')} ${trText('So do rows more than 30 minutes longer than the rota.')}</p>
      <p class="error" id="ld-hm" role="alert"></p>
      ${can.length ? `<div class="row end"><button type="button" class="primary" id="ld-ok">${trText('Confirm {n} clocked rows').replace('{n}', can.length)}</button></div>` : ''}</section>
    ${certs.length ? `<section aria-labelledby="h-ld-c"><h2 id="h-ld-c">${trText('Certificates')}</h2><div class="list">${certs.map((c) => { const one = (t, until) => `${trText(t)}: ${until ? `<span class="${until < today() ? 'bad' : ''}">${srDate(until)}${until < today() ? ` (${trText('Expired')})` : ''}</span>` : `<span class="bad">${trText('Missing')}</span>`}`;
      return `<div class="card item"><div class="t"><b data-raw>${esc(c.full_name)}</b>${c.home_name ? `<small class="muted">${trText('Home restaurant')}: <span data-raw>${esc(c.home_name)}</span></small>` : ''}<span class="muted">${one('Health certificate', c.health_until)} · ${one('Hygiene minimum', c.hygiene_until)}</span></div></div>`; }).join('')}</div></section>` : ''}
    ${auditPlace(rid) ? `<p><a href="#/audits?r=${rid}">${trText('Audits')} ›</a>${canSeeChecks(rid) ? ` · <a href="#/checkhistory?r=${rid}">${trText('Kitchen checklists, past days')} ›</a>` : ''}</p>` : ''}`;
  const to = (ww, d) => go(`#/lead?w=${ww}${d ? `&d=${d}` : ''}`);
  $('#ld-prev').onclick = () => to(addDays(w, -7));
  $('#ld-next').onclick = () => to(addDays(w, 7));
  view.querySelectorAll('[data-d]').forEach((b) => { b.onclick = () => to(w, b.dataset.d); });
  const mine = `${me.person_id}|${rid}|`, week = `${mine}${w}|`;
  const savedOf = (pid, d) => { const s = data.shifts.find((x) => x.person_id === pid && x.day === d); return { s: s?.start || '', e: s?.end || '', b: String(s?.break_min ?? '') }; };
  const draftDays = () => [...new Set([...leadDrafts.keys()].filter((k) => k.startsWith(week)).map((k) => k.split('|')[4]))].sort();
  const showDrafts = () => {
    const ds = draftDays();
    view.querySelectorAll('[data-d]').forEach((b) => { b.classList.toggle('draft', ds.includes(b.dataset.d)); b.title = ds.includes(b.dataset.d) ? trText('Not saved yet') : ''; });
    const other = ds.filter((d) => d !== day);
    const note = $('#ld-unsaved');
    note.hidden = !other.length; note.textContent = other.length ? `${trText('Not saved yet')}: ${other.map(dayLabel).join(', ')}. ${trText('Save keeps every day you changed.')}` : '';
  };
  // what could not be saved: which day, why, and a way to drop that draft (it does not hold back the others)
  const showFails = () => {
    const box = $('#ld-fails'), bad = [...leadFails].filter(([k]) => k.startsWith(week) && leadDrafts.has(k));
    box.innerHTML = bad.length ? `<div class="notice warn" role="alert"><b>${trText('Not saved')}</b>${bad.map(([k, why]) => { const [, , , pid, d] = k.split('|');
      return `<div class="row" style="gap:8px;margin-top:6px;align-items:center"><span><span data-raw>${esc(nm(pid))}</span>, <span>${esc(dayLabel(d))}</span>: <span>${esc(why)}</span></span><span class="spacer"></span><button type="button" data-drop="${esc(k)}">${trText('Discard')}</button></div>`; }).join('')}</div>` : '';
    box.querySelectorAll('[data-drop]').forEach((b) => { b.onclick = () => { leadDrafts.delete(b.dataset.drop); leadFails.delete(b.dataset.drop); render(); }; });
  };
  view.querySelectorAll('.leadrow').forEach((tr) => {
    const key = `${week}${tr.dataset.p}|${day}`, f = { s: tr.querySelector('.ls'), e: tr.querySelector('.le'), b: tr.querySelector('.lb') };
    const d = leadDrafts.get(key);
    if (d) Object.keys(f).forEach((k) => { f[k].value = d[k]; });
    const keep = () => {
      const v = { s: f.s.value.trim(), e: f.e.value.trim(), b: f.b.value.trim() };
      const old = leadDrafts.get(key);
      if (old && (old.s !== v.s || old.e !== v.e || old.b !== v.b)) leadFails.delete(key);
      if (v.s === tr.dataset.s && v.e === tr.dataset.e && v.b === tr.dataset.b) leadDrafts.delete(key); else leadDrafts.set(key, v);
      showDrafts(); showFails();
    };
    tr.addEventListener('input', keep); tr.addEventListener('focusout', () => setTimeout(keep, 0));
  });
  showDrafts(); showFails();
  // leaving this page (not changing the day or week) asks first; closing the tab does too
  leaveGuard = (why) => [...leadDrafts.keys()].some((k) => k.startsWith(mine)) && !(why === 'nav' && location.hash.startsWith('#/lead'));
  if ($('#ld-save')) $('#ld-save').onclick = async (e) => {
    const btn = e.target; btn.disabled = true; $('#ld-m').textContent = '';
    try {
      const todo = [], refused = new Map();
      for (const [key, v] of [...leadDrafts].filter(([k]) => k.startsWith(week)).sort(([a], [b]) => a.split('|')[4].localeCompare(b.split('|')[4]))) {
        const [, , , pid, d] = key.split('|'), old = savedOf(pid, d), who = `${nm(pid)}${d === day ? '' : `, ${dayLabel(d)}`}`;
        const s = normTime(v.s), en = normTime(v.e);
        leadFails.delete(key);
        if (s === null || en === null) { refused.set(key, trText('"{x}" is not a time. Use 24-hour time, e.g. 16:30.').replace('{x}', s === null ? v.s : v.e)); continue; }
        if (s === old.s && en === old.e && v.b === old.b) { leadDrafts.delete(key); continue; }
        if (!!s !== !!en) { refused.set(key, trText('enter both a start and an end')); continue; }
        if (v.b !== '' && !/^\d{1,3}$/.test(v.b)) { refused.set(key, trText('the break is in whole minutes')); continue; }
        if (!s && !old.s) { leadDrafts.delete(key); continue; }
        todo.push({ key, who, x: { p_pid: pid, p_day: d, p_start: s || null, p_end: en || null, p_break: Number(v.b || 0) } });
      }
      refused.forEach((why, k) => leadFails.set(k, why));
      if (!todo.length) { $('#ld-m').textContent = leadFails.size ? '' : trText('Nothing changed.'); btn.disabled = false; showDrafts(); showFails(); return; }
      // a shift over a request that still waits: say so once before saving
      const ask = todo.filter((t) => t.x.p_start).map((t) => ({ t, a: (data.away || []).find((a) => a.person_id === t.x.p_pid && a.pending && a.from <= t.x.p_day && a.to >= t.x.p_day) })).filter((y) => y.a);
      const askKey = ask.map((y) => y.t.key).join();
      if (ask.length && btn.dataset.sure !== askKey) {
        btn.dataset.sure = askKey; btn.disabled = false;
        $('#ld-m').textContent = `${ask.map((y) => `${y.t.who}: ${trText({ leave: 'Leave asked', 'day off': 'Day off asked' }[y.a.what] || 'Away asked')}`).join(', ')}. ${trText('Tap Save again to plan the shift anyway.')}`; return;
      }
      let saved = 0;
      for (const t of todo) {   // oldest day first; one refusal never blocks the rest
        try { await q(sb.rpc('lead_save_shift', t.x)); leadDrafts.delete(t.key); saved += 1; } catch (err) { leadFails.set(t.key, trText(plainError(err))); }
      }
      if (saved) { if (![...leadFails.keys()].some((k) => k.startsWith(week) && leadDrafts.has(k))) sessionStorage.setItem('flash', trText('Saved.')); render(); }
      else { btn.disabled = false; showDrafts(); showFails(); }
    } catch (err) { $('#ld-m').textContent = plainError(err); btn.disabled = false; showDrafts(); }
  };
  if ($('#ld-ok')) $('#ld-ok').onclick = async (e) => {
    e.target.disabled = true; $('#ld-hm').textContent = '';
    try { const n = await q(sb.rpc('lead_confirm_hours', { ids: can.map((h) => h.id) }));
      sessionStorage.setItem('flash', trText('{n} rows confirmed.').replace('{n}', Number(n) || 0)); render(); }
    catch (err) { $('#ld-hm').textContent = plainError(err); e.target.disabled = false; }
  };
}

// Witness and approver lists: whoever cannot confirm yet (PIN given by someone else, no code from group HR) is set
// apart and greyed. They can still be named; the confirmation waits until they enter the code.
async function markLocked(rid) {
  const sels = ['#c-wit', '#c-pap', '#c-vap', '#c-eap'].map((x) => $(x)).filter(Boolean);
  const pids = [...new Set(sels.flatMap((el) => [...el.options].map((o) => o.value)).filter(Boolean))];
  if (!pids.length) return;
  const locked = new Set(await q(sb.rpc('close_locked_people', { rid, pids })).catch(() => []) || []);
  if (!locked.size) return;
  for (const el of sels) {
    const off = [...el.options].filter((o) => locked.has(o.value));
    if (!off.length || !el.isConnected) continue;
    const picked = el.value, g = document.createElement('optgroup');
    g.label = trText('Cannot confirm yet: needs a code from group HR'); g.className = 'pinlocked';
    off.forEach((o) => g.append(o));
    el.append(g); el.value = picked;
    const hint = document.createElement('p'); hint.className = 'muted pinhint'; hint.setAttribute('role', 'status');
    hint.textContent = trText('This person cannot confirm yet: they must first enter a code from group HR under Me. Name someone else, a manager for example, or they confirm later.');
    const show = () => { hint.hidden = !locked.has(el.value); };
    el.addEventListener('change', show); el.after(hint); show();
  }
}

// Fresh board G: a whole week of hours for one restaurant on one screen. Clean rows are confirmed in one tap; anything
// odd (over 12 hours, a no-show, your own hours) opens that day on End of day. The week is locked from here too.
async function showWeekHours(params) {
  const mine = managedRestaurants();
  if (!mine.length) return noAccess();
  const want = oneRestaurant(mine, params.get('r'), 'Hours for the week');
  if (want === null) return;
  const rid = pageRestaurant(mine, want);
  const w = /^\d{4}-\d\d-\d\d$/.test(params.get('w') || '') ? monday(params.get('w')) : monday(addDays(businessDay(), -1));
  const days = [0, 1, 2, 3, 4, 5, 6].map((i) => addDays(w, i));
  const [rows, wk] = await Promise.all([
    allRows(() => sb.from('hours').select('id, person_id, work_date, start_at, end_at, break_min, no_show, source, confirmed_by, hand_made, clock_in, clock_out, lead_stretched').eq('restaurant_id', rid).gte('work_date', w).lte('work_date', days[6]).order('work_date').order('id')),
    q(sb.from('rota_weeks').select('id, status').eq('restaurant_id', rid).eq('week_start', w)).then((r) => r?.[0] || null).catch(() => null),
  ]);
  const shs = await allRows(() => sb.from('shifts').select('id, person_id, work_date, start_at, end_at, kind').eq('restaurant_id', rid).gte('work_date', w).lte('work_date', days[6]).order('id')).catch(() => []);
  // fresh board N6: clean = on the rota and within 15 minutes of it
  const rotaOff = (h) => { const ss = shs.filter((x) => x.person_id === h.person_id && x.work_date === h.work_date && (x.kind || 'work') === 'work');
    if (!ss.length) return trText('not on the rota');
    return ss.some((x) => Math.abs(tsMs(h.start_at) - tsMs(x.start_at)) <= 15 * 6e4 && tsMs(h.end_at) <= tsMs(x.end_at) + 15 * 6e4) ? '' : trText('outside the rota times'); };
  const pids = [...new Set(rows.map((h) => h.person_id))];
  const ppl = pids.length ? await inChunks(pids, (c) => sb.from('people').select('id, full_name').in('id', c).order('id')).catch(() => []) : [];
  const nm = (id) => ppl.find((p) => p.id === id)?.full_name || '';
  const net = (h) => Math.max(0, (tsMs(h.end_at) - tsMs(h.start_at)) / 36e5 - (h.break_min || 0) / 60);
  // fresh board I: only hours that came from the clock are clean; anything typed, filled from the rota or told afterwards needs a look
  const odd = (h) => h.person_id === me.person_id ? trText('your own hours') : h.no_show ? trText('no-show') : net(h) > 12 ? trText('over 12 h')
    : h.lead_stretched ? trText('the department lead made this shift longer')
    : (h.hand_made || !h.clock_in || !h.clock_out) ? trText('not from the clock') : shortClock(h) ? trText('very short') : rotaOff(h);
  const clean = rows.filter((h) => !h.confirmed_by && !odd(h));
  const waiting = rows.filter((h) => !h.confirmed_by && !h.no_show);
  const locked = wk?.status === 'locked';
  const canLock = wk && !locked && days[6] < businessDay() && !waiting.length;
  const name = (me.restaurants || []).find((r) => r.id === rid)?.name || '';
  view.className = '';
  view.innerHTML = `<p class="eyebrow"><a href="#/end?r=${rid}">${trText('End of day')}</a></p><h1>${trText('Hours for the week')}</h1>
    <p class="muted" data-raw>${esc(name)}</p>
    <div class="row weeknav" style="margin:12px 0"><button id="wh-prev" aria-label="${esc(trText('Week before'))}">‹</button><b style="min-width:200px;text-align:center">${trText('Week of')} ${dayLabel(w)}</b>
      <button id="wh-next" aria-label="${esc(trText('Next week'))}" ${addDays(w, 7) > businessDay() ? 'disabled' : ''}>›</button></div>
    ${locked ? `<div class="notice">${trText('This week is locked: hours and pay are final.')}</div>` : ''}
    <div class="row" style="margin:8px 0 12px;gap:8px">
      ${clean.length && !locked ? `<button class="primary" id="wh-ok">${trText('Confirm {n} clean rows').replace('{n}', clean.length)}</button>` : ''}
      ${canLock ? `<button id="wh-lock">${trText('Lock the week')}</button>` : ''}
      <span class="muted">${waiting.length ? trText('{n} rows still to confirm').replace('{n}', waiting.length) : rows.length ? trText('All hours confirmed') : trText('No hours this week')}</span></div>
    <p class="error" id="wh-m" role="alert"></p>
    ${rows.length ? `<div class="grid-wrap"><table class="board weekhours"><thead><tr><th>${trText('Name')}</th>${days.map((d) => `<th><a style="color:inherit" href="#/end?r=${rid}&d=${d}&at=hours">${dayLabel(d)}</a></th>`).join('')}<th class="n">${trText('Total')}</th></tr></thead><tbody>
      ${ppl.sort((a, b) => a.full_name.localeCompare(b.full_name)).map((p) => { const mineRows = rows.filter((h) => h.person_id === p.id);
        const tot = n2(mineRows.filter((h) => !h.no_show).reduce((a, h) => a + net(h), 0));
        return `<tr><td><span data-raw>${esc(p.full_name)}</span><small class="wh-tot">${trText('Total')} ${tot} h</small></td>${days.map((d) => { const hs = mineRows.filter((h) => h.work_date === d);
          return `<td>${hs.map((h) => { const o = odd(h); return `<a class="whc ${h.confirmed_by ? 'muted' : o ? 'bad' : ''}" href="#/end?r=${rid}&d=${d}&at=hours" title="${esc(o)}">${h.no_show ? trText('No-show') : `${hhmm(h.start_at)}–${hhmm(h.end_at)} · ${n2(net(h))} h`}${h.confirmed_by ? ' ✓' : o ? ' !' : ''}</a>${shortClock(h) ? ` <span class="pill pending">${trText('Very short')}</span>` : ''}`; }).join('<br>')}</td>`; }).join('')}
          <td class="n">${tot}</td></tr>`; }).join('')}</tbody></table></div>
      <p class="muted" style="font-size:13px">${trText('✓ confirmed · ! needs a look on End of day (not from the clock, not on the rota or outside its times, over 12 hours, a no-show or your own hours). Tap a day to change times or breaks.')}</p>` : ''}`;
  $('#wh-prev').onclick = () => go(`#/weekhours?r=${rid}&w=${addDays(w, -7)}`);
  $('#wh-next').onclick = () => go(`#/weekhours?r=${rid}&w=${addDays(w, 7)}`);
  if ($('#wh-ok')) $('#wh-ok').onclick = async (e) => {
    e.target.disabled = true; $('#wh-m').textContent = '';
    try {
      let n = 0;
      for (let i = 0; i < clean.length; i += 300) n += Number((await q(sb.rpc('confirm_hours_v2', { rows: clean.slice(i, i + 300).map((h) => ({ id: h.id })) })))?.confirmed || 0);
      sessionStorage.setItem('flash', trText('{n} rows confirmed.').replace('{n}', n)); render();
    } catch (err) { $('#wh-m').textContent = plainError(err); e.target.disabled = false; }
  };
  if ($('#wh-lock')) $('#wh-lock').onclick = async (e) => {
    if (!e.target.dataset.sure) { e.target.dataset.sure = '1'; e.target.textContent = trText('Tap again: hours and pay for this week become final'); e.target.classList.add('primary'); return; }
    e.target.disabled = true;
    try { await q(sb.from('rota_weeks').update({ status: 'locked' }).eq('id', wk.id)); sessionStorage.setItem('flash', trText('Week locked.')); render(); }
    catch (err) { $('#wh-m').textContent = plainError(err); e.target.disabled = false; }
  };
}

async function showEnd(params) {
  let mine = managedRestaurants();
  const viewOnly = !mine.length && hrViewRestaurants().length > 0;
  if (viewOnly) mine = hrViewRestaurants();
  if (!mine.length) { return noAccess(); }
  const want = oneRestaurant(mine, params.get('r'), 'End of day');
  if (want === null) return;
  const rid = pageRestaurant(mine, want);
  let day = /^\d{4}-\d\d-\d\d$/.test(params.get('d') || '') ? params.get('d') : endOfDayDefault();
  if (day > businessDay()) day = businessDay();
  // Opened from the menu: start on the oldest day of the last week that still needs work (not closed, or hours to confirm).
  let olderNote = '';
  if (!params.get('d')) {
    const from = addDays(day, -7);
    const [cl, un] = await Promise.all([
      q(sb.from('daily_closes').select('business_date').eq('restaurant_id', rid).gte('business_date', from).lt('business_date', day)).catch(() => []),
      q(sb.from('hours').select('work_date, edited_by').eq('restaurant_id', rid).is('confirmed_by', null).neq('person_id', me.person_id).gte('work_date', from).lt('work_date', day).limit(200)).catch(() => []),
    ]);
    const done = cl.map((x) => x.business_date).sort();
    const need = [];
    await loadFirstCloses();
    for (let d = from; d < day; d = addDays(d, 1)) if ((done.length && d > done[0] && !done.includes(d) && !notYet(rid, d)) || un.some((h) => h.work_date === d && h.edited_by !== me.person_id)) need.push(d);
    if (need.length) { day = need[0]; olderNote = trText('Opened on {d}: the oldest day that still needs closing or hours confirmed.').replace('{d}', dayLabel(day)); }
  }
  const [existing, people, hours, shifts, clocks, restRow, gs, wkRow] = await Promise.all([
    q(sb.from('daily_closes').select('*').eq('restaurant_id', rid).eq('business_date', day)),
    q(sb.from('people').select('id, full_name, department_id, end_date').eq('restaurant_id', rid).eq('off_rota', false).order('full_name')),
    q(sb.from('hours').select('id, person_id, start_at, end_at, break_min, source, confirmed_by, no_show, note, clock_in, clock_out, rota_start, early_ok, hand_made, edited_by, editors').eq('restaurant_id', rid).eq('work_date', day))
      .catch(() => q(sb.from('hours').select('id, person_id, start_at, end_at, break_min, source, confirmed_by, no_show, note').eq('restaurant_id', rid).eq('work_date', day))),
    q(sb.from('shifts').select('person_id, start_at, end_at, break_min, kind').eq('restaurant_id', rid).eq('work_date', day)),
    q(sb.from('clock_entries').select('id, person_id, in_at, out_at, in_photo, in_distance_m, in_accuracy_m, out_told, closed_by').eq('restaurant_id', rid).eq('work_date', day).order('in_at'))
      .catch(() => q(sb.from('clock_entries').select('id, person_id, in_at, out_at').eq('restaurant_id', rid).eq('work_date', day).order('in_at'))).catch(() => []),
    q(sb.from('restaurants').select('card_terminals, standard_float').eq('id', rid)).catch(() => []),
    q(sb.from('group_settings').select('void_approval_limit, paid_out_limit, cash_tolerance')).catch(() => q(sb.from('group_settings').select('void_approval_limit, paid_out_limit')).catch(() => [])),
    q(sb.from('rota_weeks').select('status').eq('restaurant_id', rid).eq('week_start', monday(day))).catch(() => []),
  ]);
  const c = (await withCloseNotes(existing, [rid], day))[0];
  const fixes = await q(sb.from('hour_fix_requests').select('id, person_id, note, suggested_start, suggested_end').eq('restaurant_id', rid).eq('work_date', day).eq('status', 'open').order('created_at')).then((r) => r || []).catch(() => []);
  // A day already closed: changing its figures needs a second manager and a reason (board 3).
  const approvers = c ? await q(sb.rpc('close_approvers', { rid })).catch(() => []) : [];
  // Named witnesses and approvers confirm the close themselves (panel round 1).
  const signs = c ? await q(sb.from('close_signoffs').select('role, person_id, answer, note').eq('close_id', c.id).order('asked_at')).then((r) => r || []).catch(() => []) : [];
  const cashTol = Number(gs[0]?.cash_tolerance ?? 300);
  const terms = restRow[0]?.card_terminals || [];
  const stdFloat = restRow[0]?.standard_float != null ? Number(restRow[0].standard_float) : null;
  const voidLimit = Number(gs[0]?.void_approval_limit ?? 5000);
  const paidLimit = Number(gs[0]?.paid_out_limit ?? 5000);
  const locked = wkRow[0]?.status === 'locked';
  // fresh board I: people from another restaurant (borrowed) and whoever typed or closed something have names too
  const known = new Set(people.map((p) => p.id));
  const others = [...new Set([...hours.map((h) => h.person_id), ...hours.map((h) => h.edited_by), ...hours.flatMap((h) => h.editors || []), ...fixes.map((f) => f.person_id), ...shifts.map((x) => x.person_id),
    ...clocks.map((x) => x.person_id), ...clocks.map((x) => x.closed_by)].filter((id) => id && !known.has(id)))];
  const extra = others.length ? await q(sb.rpc('day_names', { rid, d: day })).catch(() => []) || [] : [];
  const nameOf = (id) => people.find((p) => p.id === id)?.full_name || extra.find((p) => p.id === id)?.full_name || '';
  const hrsOf = (h) => (h.no_show ? 0 : ((tsMs(h.end_at) - tsMs(h.start_at)) / 6e4 - h.break_min) / 60);
  // A typed start before 06:00 is after midnight (the trading day runs 06:00 to 06:00), unless it is the time already saved.
  const startDay = (s, orig) => (orig && hhmm(orig) === s ? orig.slice(0, 10) : s < '06:00' ? addDays(day, 1) : day);
  const stamps = (s, en, orig) => { const sd = startDay(s, orig); return [`${sd}T${s}:00`, `${en <= s ? addDays(sd, 1) : sd}T${en}:00`]; };
  const rows = hours.slice().sort((a, b) => nameOf(a.person_id).localeCompare(nameOf(b.person_id)));
  const planned = shifts.filter((s) => s.kind === 'work');
  const notIn = planned.filter((s) => !hours.some((h) => h.person_id === s.person_id));
  // Only shifts that have ended, and nobody with a clock-in: their real times come from the clock.
  const fillable = new Set(notIn.filter((s) => tsMs(s.end_at) <= tsMs(nowBG().replace(' ', 'T')) && !clocks.some((x) => x.person_id === s.person_id)).map((s) => s.person_id)).size;
  const unconfirmed = rows.filter((h) => !h.confirmed_by && h.person_id !== me.person_id && h.edited_by !== me.person_id).length;
  const total = rows.reduce((a, h) => a + hrsOf(h), 0);
  const addable = people.filter((p) => (!p.end_date || p.end_date >= day) && !hours.some((h) => h.person_id === p.id));
  const editing = (!c || (params.get('edit') === '1' && !c.closed_all_day)) && !locked;
  // Board R11: a day missed for more than 7 days is closed by group HR (with a reason) or an owner; say so before the form.
  const late = !c && day < addDays(businessDay(), -7), mayLate = !!me.strong && (isOwner() || !!me.is_group_hr);
  const nav = (d, r = rid, extra = '') => go(`#/end?r=${r}&d=${d}${extra}`);

  const num = (id, label, v, hint = '') => `<div><label for="${id}">${label}</label><input id="${id}" type="text" inputmode="${id === 'c-covers' ? 'numeric' : 'decimal'}" autocomplete="off" value="${v ?? ''}" ${hint}></div>`;
  const NOTES = [['note_service', 'Guests and service', 'Complaints, praise, VIPs, big tables'], ['note_kitchen', 'Kitchen and stock', 'Ran out of, waste, deliveries'],
    ['note_staff', 'Team', 'Late, sick, sent home, cover'], ['note_maintenance', 'Maintenance', 'Broken, needs repair'], ['note_incidents', 'Incidents', 'Accidents, security, anything serious'],
    ['notes', 'Anything else for the GM', '']];
  const filled = c ? NOTES.filter(([k]) => (c[k] || '').trim()) : [];
  // one box for the notes; a repair has its own line, the only one the owners read
  const noteInit = { txt: c ? [...new Set(NOTES.filter(([k]) => k !== 'note_maintenance' && (c[k] || '').trim()).map(([k]) => c[k].trim()))].join('\n') : '',
    inc: !!c?.note_incidents, fix: !!c?.note_maintenance, fixt: (c?.note_maintenance || '').trim() };
  const history = c ? await q(sb.from('close_note_history').select('field, old_text, new_text, reason, changed_by_name, changed_at').eq('restaurant_id', rid).eq('business_date', day).order('changed_at')).then((r) => r || []).catch(() => []) : [];
  const pay = c ? Number(c.cash_expected) + Number(c.card_payments || 0) + Number(c.other_payments || 0) : 0;
  const money = (label, v, cls = '') => `<div class="kv ${cls}"><span>${label}</span><b>${rsd(v)}</b></div>`;
  const exVat = (x) => Number(x.sales_ex_vat ?? (Number(x.net_sales) - Number(x.vat_20 || 0) - Number(x.vat_10 || 0)));
  const whenBG = (iso) => new Date(iso).toLocaleString(srLang() ? 'sr-Latn-RS' : 'en-GB', { day: 'numeric', month: 'short', hour: '2-digit', minute: '2-digit', timeZone: 'Europe/Belgrade' });
  const step1 = !c && locked ? `<div class="card" id="lockedbox"><p style="margin:0">${trText('This week is locked, so no close can be added.')} ${trText(LOCK_RULE)}</p>${me.is_group_hr || isOwner() ? `<p style="margin:10px 0 0"><a class="btn" href="#/rota?r=${rid}&w=${monday(day)}">${trText('Reopen week')}</a></p>` : ''}</div>`
    : late && !mayLate ? `<div class="card" id="latebox"><p style="margin:0">${trText('This day is more than 7 days ago and is not closed. Ask group HR or an owner to close it. It stays on the list until then.')}</p></div>`
    : !editing ? `<div class="card done">
      <div class="row"><div class="t" style="flex:1"><b data-raw>${esc(trText('{x} RSD without VAT').replace('{x}', rsdL(exVat(c))))} · ${esc(trText(`${c.covers} covers`))}</b>
        <span class="muted" style="display:block" data-raw>${[c.covers ? trText('{x} RSD a cover.').replace('{x}', rsdL(exVat(c) / c.covers)) : '', c.z_number ? trText('Z report {x}.').replace('{x}', c.z_number) : '',
          `${trText('Closed by {x}').replace('{x}', nameOf(c.closed_by) || trText('a manager'))}${c.witness_id ? trText(', counted with {x}').replace('{x}', nameOf(c.witness_id)) : ''}.`,
          c.edited_at ? trText('Changed by {x}, {d}.').replace('{x}', nameOf(c.edited_by) || trText('a manager')).replace('{d}', whenBG(c.edited_at)) : ''].filter(Boolean).map(esc).join(' ')}</span></div>
        ${locked ? '<span class="pill">Locked with the week</span>' : !c.closed_all_day ? '<button class="link" id="edit">Correct</button>' : coversRole(['gm', 'area_manager', 'ceo', 'owner'], rid) ? `<button class="link" id="undoclosed">${trText('Undo closed all day')}</button>` : ''}</div>
      <div class="row" style="margin:12px 0 4px;gap:6px">
        ${Math.round(Number(c.cash_diff)) ? `<span class="pill declined">${c.cash_diff > 0 ? 'Cash over' : 'Cash short'} ${rsd(Math.abs(c.cash_diff))} RSD</span>` : '<span class="pill approved">Cash OK</span>'}
        ${c.card_terminal == null ? '<span class="pill">Card terminal not checked</span>' : Math.round(Number(c.card_diff)) ? `<span class="pill declined">${c.card_diff > 0 ? 'Cards over' : 'Cards short'} ${rsd(Math.abs(c.card_diff))} RSD</span>` : '<span class="pill approved">Cards OK</span>'}
        ${Math.abs(Number(c.pay_gap) || 0) > cashTol ? `<span class="pill declined">${trText('Payments vs sales')} ${Number(c.pay_gap) > 0 ? '−' : '+'}${rsd(Math.abs(c.pay_gap))} RSD</span>` : ''}
        ${signs.filter((x) => !x.answer).length ? `<span class="pill pending">${trText('Waiting for {n} to confirm').replace('{n}', esc(signs.filter((x) => !x.answer).map((x) => nameOf(x.person_id) || trText('someone')).join(', ')))}</span>` : ''}
        ${signs.filter((x) => x.answer === 'no').map((x) => `<span class="pill declined">${esc(nameOf(x.person_id) || trText('Someone'))}: ${trText('not me')}${x.note ? ` · ${esc(x.note)}` : ''}</span>`).join('')}
        ${filled.length ? `<span class="pill" data-raw>${esc(trText(`${filled.length} ${filled.length === 1 ? 'note' : 'notes'}`))}</span>` : ''}
        ${c.terminal_file ? `<button class="link" id="tphoto" type="button">${trText('Card slip photo')}</button> ` : ''}
        ${!c.closed_all_day && day >= '2026-12-17' && (Number(c.card_payments) > 0 || Number(c.net_sales) > 0) ? (c.slip_checked_at ? (c.slip_ok ? `<span class="pill approved">${trText(Number(c.card_payments) > 0 ? 'Slip checked' : 'Z report checked')}</span>` : `<span class="pill declined">${trText(Number(c.card_payments) > 0 ? 'Slip does not match' : 'Z report does not match')}${c.slip_note ? ` · ${esc(c.slip_note)}` : ''}</span>`)
          : c.closed_by !== me.person_id && c.witness_id !== me.person_id && !viewOnly ? `<button class="link" id="slipchk" type="button">${trText(Number(c.card_payments) > 0 ? 'Check the card slip' : 'Check the Z report')}</button> ` : `<span class="pill pending">${trText(Number(c.card_payments) > 0 ? 'Slip not checked yet' : 'Z report not checked yet')}</span> `) : ''}${c.report_file ? '<button class="link" id="zphoto" type="button">Z report photo</button>' : `<span class="pill pending">No Z photo</span>${locked ? '' : ' <button class="link" id="zadd" type="button">Add photo</button><input type="file" id="zfile" accept="image/*" capture="environment" hidden>'}`}</div>
      ${c.closed_all_day ? `<p class="note"><b>${trText('Closed all day')}</b>: ${esc(c.closed_reason || '')}</p>` : ''}
      ${c.late_reason ? `<p class="muted" style="font-size:13px">${trText('Closed late')}: <span data-raw>${esc(c.late_reason)}</span></p>` : ''}
      <div class="kvs">
        ${money('Sales incl. VAT', c.net_sales)}${Number(c.vat_20) ? money('VAT 20%', c.vat_20) : ''}${Number(c.vat_10) ? money('VAT 10%', c.vat_10) : ''}
        ${money('Sales without VAT', exVat(c), 'tot')}
        ${c.gross_sales != null ? money('Gross sales', c.gross_sales) : ''}
        ${money('Cash (POS)', c.cash_expected)}${money('Cards', c.card_payments)}${Number(c.other_payments) ? money('Other payments', c.other_payments) : ''}
        ${money('Payments total', pay, 'tot')}
        ${Array.isArray(c.terminals) && c.terminals.length ? c.terminals.map((t) => money(`Terminal: ${esc(t.name)}`, t.amount)).join('') : ''}
        ${Number(c.float_amount) ? money('Float left in the till', c.float_amount) : ''}${Number(c.paid_outs) ? money(`Paid out: ${esc(c.paid_out_reason || '')}`, c.paid_outs) : ''}
        ${Number(c.tips_paid_cash) ? money('Card tips paid from the till', c.tips_paid_cash) : ''}
        ${money('Cash tips', c.cash_tips)}${money('Card tips', c.card_tips)}${money('Tips total', Number(c.cash_tips) + Number(c.card_tips), 'tot')}
        ${Number(c.voids) + Number(c.comps) + Number(c.discounts) + Number(c.refunds) ? money('Voids, comps, discounts, refunds', Number(c.voids) + Number(c.comps) + Number(c.discounts) + Number(c.refunds)) : ''}
      </div>
      ${c.void_approver_id ? `<p class="muted" style="font-size:13px"><span data-raw>${esc(trText('Voids and comps approved by {x}').replace('{x}', nameOf(c.void_approver_id)))}: ${esc(c.void_reason || '')}</span></p>` : ''}
      ${c.diff_reason ? `<p class="muted" style="font-size:13px"><span>${trText('Cash')}</span>: <span data-raw>${esc(c.diff_reason)}</span></p>` : ''}${c.pay_gap_reason ? `<p class="muted" style="font-size:13px">${trText('Payments vs sales')}: ${esc(c.pay_gap_reason)}</p>` : ''}${c.card_diff_reason ? `<p class="muted" style="font-size:13px"><span>${trText('Cards')}</span>: <span data-raw>${esc(c.card_diff_reason)}</span></p>` : ''}
      ${filled.map(([k, t]) => `<div class="daynote"><b>${t}</b> <span class="muted">${esc(c[k])}</span></div>`).join('')}
      ${history.length ? `<details class="fold"><summary>${trText('Changes to the notes')} (${history.length})</summary>${history.map((h) => `<div class="daynote"><b>${trText((NOTES.find(([k]) => k === h.field) || [])[1] || 'Notes')}</b> <span class="muted">${whenBG(h.changed_at)} · <span data-raw>${esc(h.changed_by_name || '')}</span>${h.reason ? ` · <span data-raw>${esc(h.reason)}</span>` : ''}</span>
        <div style="white-space:pre-wrap">${trText('Before')}: <span data-raw>${esc(h.old_text || '–')}</span></div><div style="white-space:pre-wrap">${trText('After')}: <span data-raw>${esc(h.new_text || '–')}</span></div></div>`).join('')}</details>` : ''}</div>`
    : `<div class="closewrap"><form id="f-close" class="card">
      <p class="muted" style="margin-top:0">${trText('Take a photo of the Z report, type sales and covers, then the POS cash and cards, and count the cash.')}</p>
      ${late ? `<div class="notice"><strong>${trText('This day is more than 7 days ago. You are closing it late.')}</strong><label for="c-late">${trText('Why is it closed late?')}</label><input id="c-late" maxlength="300"></div>` : ''}
      ${!c && (coversRole(['gm', 'area_manager', 'ceo', 'owner'], rid) || (late && mayLate)) ? `<p style="margin:0 0 10px"><button type="button" class="link" id="c-closed">${trText('Closed all day? (holiday, private event, repairs)')}</button></p>
      <div id="closedbox" class="card" hidden><label for="c-cwhy2">${trText('Why was the restaurant closed?')}</label>
        <select id="c-cwhy2"><option value="">${trText('Choose')}</option>${['Public holiday', 'Private event', 'Repairs', 'Inspection or closure order', 'Other'].map((x) => `<option>${trText(x)}</option>`).join('')}</select>
        <input id="c-cwhy3" placeholder="${trText('A few words (optional)')}" style="margin-top:6px">
        <p class="muted" style="font-size:13px">${trText('No sales, no cash count, no witness and no Z photo. Owners see the reason.')}</p>
        <button type="button" class="primary" id="c-closedok">${trText('Save as closed all day')}</button> <span id="c-closedm" class="err" role="alert"></span></div>` : ''}
      <h3>Z report</h3>
      <div><label for="c-zf">${trText('Photo of the Z report')}</label><input id="c-zf" type="file" accept="image/*" capture="environment">
        ${c?.report_file ? `<span class="muted" style="font-size:13px">${trText('A photo is saved. Choose one only to replace it.')}</span>` : ''}</div>
      <div><label for="c-z">${trText('Z report number')}</label><input id="c-z" autocomplete="off" inputmode="numeric" value="${esc(c?.z_number || '')}"></div>
      <div class="two">${num('c-sales', 'Sales incl. VAT, RSD', c?.net_sales, 'required')}${num('c-covers', 'Covers', c?.covers, 'required')}</div>
      <details class="fold"${Number(c?.vat_10) || (c?.vat_20 != null && Math.abs(Number(c.vat_20) - Number(c.net_sales) * 20 / 120) > 1) ? ' open' : ''}><summary>${trText('VAT')} <span class="muted">${trText('optional: VAT is worked out at 20% if left empty')}</span></summary>
        <div class="two">${num('c-v20', 'VAT 20%', c?.vat_20 ?? '')}${num('c-v10', 'VAT 10%', c?.vat_10 ?? '')}</div></details>
      <h3>Payments (POS report)</h3>
      <div class="two">${num('c-exp', 'Cash', c?.cash_expected, 'required')}${num('c-card', 'Cards', c?.card_payments ?? '', 'required')}</div>
      ${terms.length ? `<div class="two">${terms.map((t, i) => num(`t-${i}`, `${esc(t)}, batch total`, (Array.isArray(c?.terminals) ? c.terminals.find((x) => x.name === t)?.amount : null) ?? '')).join('')}</div>`
        : `<div class="two">${num('c-term', 'Card terminal total', c?.card_terminal ?? '')}<div class="paysum"><span class="muted" id="paytot"></span></div></div>`}
      ${terms.length ? '<div class="two"><div></div><div class="paysum"><span class="muted" id="paytot"></span></div></div>' : ''}
      <p class="muted" style="font-size:13px;margin-top:-4px">The terminal batch totals include card tips.</p>
      <div><label for="c-tf">${trText('Photo of the card terminal end-of-day slip')}</label><input id="c-tf" type="file" accept="image/*" capture="environment">
        ${c?.terminal_file ? `<span class="muted" style="font-size:13px">${trText('A photo is saved. Choose one only to replace it.')}</span>` : ''}</div>
      <div id="cardbox" class="notice" hidden>
        <strong id="cardtxt"></strong>
        <label for="c-cwhy">Reason for the card difference</label><input id="c-cwhy" value="${esc(c?.card_diff_reason || '')}" placeholder="e.g. slip voided on the terminal only">
      </div>
      <div id="gapbox" class="notice" hidden>
        <strong id="gaptxt"></strong>
        <label for="c-gwhy">${trText('Why payments and sales differ')}</label><input id="c-gwhy" maxlength="300" value="${esc(c?.pay_gap_reason || '')}" placeholder="${trText('e.g. vouchers sold, invoice to pay later')}">
        <span class="muted" style="font-size:13px">${trText('A witness confirms it below.')}</span>
      </div>
      <h3>Count the cash</h3>
      <div class="two">${num('c-cnt', 'Cash counted, float included', c?.cash_counted, 'required')}<div class="paysum"><span class="muted" id="exptxt"></span></div></div>
      ${c ? `<div class="notice" id="editbox">
        <strong>${trText('This day is already closed.')}</strong> <span class="muted">${trText('Changing a figure needs a second manager and a reason. Changing a note needs a reason.')}</span>
        ${c.changed_after_close ? `<p class="muted" style="margin:6px 0 0">${trText('Changed after the close')}${c.original_sales != null ? ` · ${trText('sales before')} ${rsd(c.original_sales)} → ${rsd(c.net_sales)} RSD` : ''}${c.original_cash != null ? ` · ${trText('cash counted before')} ${rsd(c.original_cash)} → ${rsd(c.cash_counted)} RSD` : ''}${c.original_cash_diff != null ? ` · ${trText('first cash difference')} ${rsd(c.original_cash_diff)} RSD` : ''}${c.edit_reason ? ` · ${esc(c.edit_reason)}` : ''}</p>` : ''}
        <label for="c-ewhy">${trText('Why the figures change')}</label><input id="c-ewhy" maxlength="300">
        <label for="c-eap">${trText('Approved by (a second manager)')}</label><select id="c-eap"><option value="">${trText('Choose…')}</option>
          ${approvers.map((p) => `<option value="${p.id}">${esc(p.full_name)}</option>`).join('')}</select>
      </div>` : ''}
      <div id="diffbox" class="notice" hidden>
        <strong id="difftxt"></strong>
        <div id="c-why-wrap"><label for="c-why">Reason for the cash difference</label><input id="c-why" value="${esc(c?.diff_reason || '')}"></div>
        <label for="c-wit">Witness (counted with you)</label><select id="c-wit"><option value="">Choose…</option>
          ${people.filter((p) => p.id !== me.person_id && p.id !== c?.closed_by && (!p.end_date || p.end_date >= day)).map((p) => `<option value="${p.id}" ${p.id === c?.witness_id ? 'selected' : ''}>${esc(p.full_name)}</option>`).join('')}</select>
      </div>
      ${(() => {
        // Everything else stays folded until it is not 0 (decision 6): most nights it is the usual float and nothing else.
        const extra = c && (Number(c.gross_sales) || Number(c.other_payments) || Number(c.paid_outs) || Number(c.tips_paid_cash) || Number(c.cash_tips) || Number(c.card_tips)
          || (stdFloat != null && Math.abs(Number(c.float_amount) - stdFloat) >= 0.005) || Number(c.voids) || Number(c.comps) || Number(c.discounts) || Number(c.refunds));
        return `<details class="more" id="c-more"${extra ? ' open' : ''}><summary>${trText('Float, paid-outs, tips, voids and other payments')} <span class="muted">${trText('only if not 0')}</span></summary>
        <div class="two">${num('c-float', stdFloat != null ? `Float left in the till (usually ${rsd(stdFloat)})` : 'Float left in the till', c ? c.float_amount : '', stdFloat != null ? `placeholder="${rsd(stdFloat)}"` : '')}${num('c-tpaid', 'Card tips paid from the till', c?.tips_paid_cash ?? 0)}</div>
        <div id="floatbox" hidden><label for="c-fwhy">Why is the float different from usual?</label><input id="c-fwhy" value="${esc(c?.float_reason || '')}" placeholder="e.g. change bought for the weekend"></div>
        <div class="two">${num('c-paid', 'Paid-outs', c?.paid_outs ?? 0)}<div><label for="c-pwhy">What were they for?</label><input id="c-pwhy" value="${esc(c?.paid_out_reason || '')}" placeholder="e.g. ice, taxi for staff"></div></div>
        <div id="pobox" class="notice" hidden>
          <strong>Paid-outs are over ${rsd(paidLimit)} RSD. Who approved them?</strong>
          <label for="c-pap">Approved by (not you)</label><select id="c-pap"><option value="">Choose…</option>
            ${people.filter((p) => p.id !== me.person_id && p.id !== c?.closed_by && (!p.end_date || p.end_date >= day)).map((p) => `<option value="${p.id}" ${p.id === c?.paid_out_approver_id ? 'selected' : ''}>${esc(p.full_name)}</option>`).join('')}</select>
        </div>
        <div class="two">${num('c-ctip', 'Cash tips', c?.cash_tips ?? 0)}${num('c-ktip', 'Card tips', c?.card_tips ?? 0)}</div>
        <div class="two">${num('c-oth', 'Other payments (transfer, vouchers)', c?.other_payments ?? 0)}${num('c-gross', 'Gross sales (optional)', c?.gross_sales)}</div>
        <div id="othbox" hidden><label for="c-othn">${trText('What are the other payments? Transfer, voucher or invoice, and the reference')}</label><input id="c-othn" maxlength="200" value="${esc(c?.other_payments_note || '')}"></div>
        <div class="two">${num('c-voids', 'Voids', c?.voids ?? 0)}${num('c-comps', 'Comps', c?.comps ?? 0)}</div>
        <div class="two">${num('c-disc', 'Discounts', c?.discounts ?? 0)}${num('c-ref', 'Refunds', c?.refunds ?? 0)}</div>
        <div id="voidbox" class="notice" hidden>
          <strong>Voids and comps are over ${rsd(voidLimit)} RSD. Who approved them, and why?</strong>
          <label for="c-vap">Approved by</label><select id="c-vap"><option value="">Choose…</option>
            ${people.filter((p) => (!p.end_date || p.end_date >= day)).map((p) => `<option value="${p.id}" ${p.id === c?.void_approver_id ? 'selected' : ''}>${esc(p.full_name)}</option>`).join('')}</select>
          <label for="c-vwhy">Reason</label><input id="c-vwhy" value="${esc(c?.void_reason || '')}" placeholder="e.g. wrong table rung in, VIP comps">
        </div></details>`; })()}
      <h3>Notes for the GM</h3>
      <textarea id="n-one" rows="3" aria-label="Notes for the GM" placeholder="${trText('Guests, kitchen, team, repairs: anything the next shift should know')}">${esc(noteInit.txt)}</textarea>
      <p class="muted" style="font-size:13px;margin:4px 0">${trText('No health details here: no diagnoses or reasons for sickness.')}</p>
      <label class="check" for="n-inc"><input type="checkbox" id="n-inc"${c?.note_incidents ? ' checked' : ''}> <span>${trText('This was an incident (accident, security, anything serious)')}</span></label>
      <label class="check" for="n-fix"><input type="checkbox" id="n-fix"${c?.note_maintenance ? ' checked' : ''}> <span>${trText('Something is broken and needs repair')}</span></label>
      <div id="fixbox"${noteInit.fix ? '' : ' hidden'}><label for="n-fixt">${trText('What is broken?')}</label><input id="n-fixt" maxlength="200" value="${esc(noteInit.fixt)}">
        <p class="muted" style="font-size:13px;margin:4px 0">${trText('The owners see this line. No names or health details here.')}</p></div>
      <div id="nwhybox" hidden><label for="c-nwhy">${trText('Why the note changes')}</label><input id="c-nwhy" maxlength="300">
        <p class="muted" style="font-size:13px;margin:4px 0">${trText('The old text is kept. The GM is told.')}</p></div>
      <p class="error" id="c-msg" role="alert"></p>
      <div class="row end" style="margin-top:12px">${c ? '<button type="button" class="link" id="c-cancel">Cancel</button>' : ''}<button class="primary" type="submit">${c ? 'Save changes' : 'Save the close'}</button></div>
    </form>
    <aside class="card live" id="live" aria-label="Summary so far"><h3 style="margin-top:0">So far</h3><div class="kvs" id="live-k"></div></aside></div>`;

  // Rota against clock-in against the hours to pay, in minutes from midnight of the day.
  const localOf = (iso) => (iso ? new Date(iso).toLocaleString('sv-SE', { timeZone: 'Europe/Belgrade' }).replace(' ', 'T') : null);
  const minsOf = (lt) => (lt ? Math.round((parseYmd(lt.slice(0, 10)) - parseYmd(day)) / 864e5) * 1440 + Number(lt.slice(11, 13)) * 60 + Number(lt.slice(14, 16)) : null);
  const clockOf = (pid) => {
    const es = clocks.filter((x) => x.person_id === pid);
    if (!es.length) return null;
    const last = es[es.length - 1];
    const by = es.find((x) => x.out_at && x.closed_by && x.closed_by !== x.person_id && !x.out_told);
    return { in: localOf(es[0].in_at), out: last.out_at ? localOf(last.out_at) : null, open: !last.out_at, n: es.length, by: by?.closed_by || null, told: es.some((x) => x.out_told) };
  };
  const fmtH = (h) => (h == null ? '–' : `${h > 0 ? '+' : h < 0 ? '−' : ''}${Math.abs(h).toFixed(2)} h`);
  const flagsOf = (h, sft, ck) => {
    const f = [];
    if (!sft) f.push(['Not on rota', 'pending']);
    if (!ck) f.push([clocks.length ? 'Did not clock in' : 'No clock-in', clocks.length ? 'pending' : '']);
    if (ck?.open) f.push(['Still clocked in', 'declined']);
    if (ck?.by) f.push([trText('Clocked out by {x}').replace('{x}', nameOf(ck.by) || trText('someone else')), 'declined']);
    const ed = h.edited_by || (h.editors || [])[(h.editors || []).length - 1];
    if (h.hand_made) f.push([ed ? trText('Typed by {x}').replace('{x}', nameOf(ed) || trText('someone')) : `${trText('Typed by hand')}: ${trText('before change tracking')}`, 'pending']);
    if (shortClock(h)) f.push([trText('Very short'), 'pending']);
    if (sft && ck) {
      const late = minsOf(ck.in) - minsOf(sft.start_at), early = minsOf(sft.end_at) - minsOf(ck.out);
      if (late > 5) f.push([`Late ${late} min`, 'pending']); else if (late < -15) f.push([`In ${-late} min early`, '']);
      if (ck.out && early > 10) f.push([`Left ${early} min early`, 'pending']); else if (ck.out && early < -15) f.push([`Stayed ${-early} min longer`, 'pending']);
    }
    return f.map(([t, cl]) => `<span class="pill ${cl}">${t}</span>`).join(' ');
  };
  // Package T: what the person asked to have fixed, with Done and Decline, on their first row of the day.
  const fixHtml = (f) => `<span class="fixask" style="display:block;margin-top:6px"><span class="pill declined">${trText('Asks to fix')}</span> <span data-raw>${esc(f.note)}</span>
    ${f.suggested_start || f.suggested_end ? `<span class="muted">(${esc(String(f.suggested_start || '').slice(0, 5))}–${esc(String(f.suggested_end || '').slice(0, 5))})</span>` : ''}
    ${viewOnly || f.person_id === me.person_id ? '' : `<button type="button" class="link" data-fixok="${f.id}">${trText('Done')}</button> <button type="button" class="link" data-fixno="${f.id}">${trText('Decline')}</button>`}</span>`;
  const fixesElsewhere = fixes.filter((f) => !rows.some((h) => h.person_id === f.person_id));
  let sumRota = 0, sumClock = 0;
  const hoursRows = rows.map((h) => {
    const sft = planned.find((x) => x.person_id === h.person_id);
    const ck = clockOf(h.person_id);
    const rotaGross = sft ? (tsMs(sft.end_at) - tsMs(sft.start_at)) / 36e5 : null;
    const rotaH = sft ? rotaGross - (sft.break_min || 0) / 60 : null;
    const clockH = ck?.out ? (tsMs(ck.out) - tsMs(ck.in)) / 36e5 : null;
    sumRota += rotaGross || 0; sumClock += clockH || 0;
    const who = esc(nameOf(h.person_id)), dis = h.no_show ? 'disabled' : '', own = h.person_id === me.person_id;
    const vs = rotaH != null && !h.no_show ? hrsOf(h) - rotaH : null;
    const canUse = ck?.out && !ck.by && !ck.told && !h.no_show && (hhmm(ck.in) !== hhmm(h.start_at) || hhmm(ck.out) !== hhmm(h.end_at));
    return `<tr data-id="${h.id}" data-rota="${rotaH ?? ''}" data-noshow="${h.no_show ? 1 : ''}" data-own="${own ? 1 : ''}" ${canUse ? `data-cin="${hhmm(ck.in)}" data-cout="${hhmm(ck.out)}"` : ''}>
      <td class="who"><b data-raw>${who}</b>
        <span class="flags">${h.no_show ? `<span class="pill declined">No-show</span> <span class="muted" style="font-size:13px">${esc(noteTxt(h.note))}</span>` : flagsOf(h, sft, ck)}</span>
        ${!h.no_show && h.clock_in && h.rota_start && h.clock_in < h.rota_start && !h.early_ok && !own
          ? `<span class="earlynote">Pay starts at the rota time ${hhmm(h.rota_start)}. <button class="link early" type="button" data-early="${h.id}">Pay from ${hhmm(h.clock_in)}</button></span>`
          : h.early_ok ? '<span class="pill approved">Early start approved</span>' : ''}${rows.find((x) => x.person_id === h.person_id) === h ? fixes.filter((f) => f.person_id === h.person_id).map(fixHtml).join('') : ''}</td>
      <td data-l="Rota" class="cmp">${sft ? `${hhmm(sft.start_at)}–${hhmm(sft.end_at)}` : '–'}</td>
      <td data-l="Clocked" class="cmp">${ck ? `${hhmm(ck.in)}–${ck.out ? hhmm(ck.out) : 'now'}` : '–'}${canUse ? '<br><button class="link useclock" type="button">Use clock times</button>' : ''}</td>
      <td data-l="Start">${timeField(`aria-label="${who} start" ${dis}`, hhmm(h.start_at), 'hs')}${(() => { const one = rows.filter((x) => x.person_id === h.person_id).length === 1;
        const o = clockedNote(h, h.clock_in || (one && ck?.in), h.clock_out || (one && ck?.out)); return o ? `<small class="muted" style="display:block;white-space:nowrap">${o}</small>` : ''; })()}</td>
      <td data-l="End">${timeField(`aria-label="${who} end" ${dis}`, hhmm(h.end_at), 'he')}</td>
      <td data-l="Unpaid break" class="n"><input type="text" inputmode="numeric" class="hb" value="${h.break_min}" aria-label="${who} unpaid break in minutes" ${dis}></td>
      <td data-l="To pay" class="n hrs-v ${hrsOf(h) > 12 ? 'warn' : ''}"><b>${hrsOf(h).toFixed(2)}</b>${hrsOf(h) > 12 ? `<br><small>${trText('Over 12 h: the legal limit for one day')}</small>` : ''}</td>
      <td data-l="vs rota" class="n vs-v ${vs != null && Math.abs(vs) > 0.25 ? 'warn' : 'muted'}">${fmtH(vs)}</td>
      <td class="st">${h.confirmed_by ? '<span class="pill approved">Confirmed</span>' : own ? '<span class="pill">Another manager confirms</span>' : h.edited_by === me.person_id ? `<span class="pill">${trText('Someone else confirms what you typed')}</span>` : '<span class="pill pending">To check</span>'}
        <button class="link ns" type="button">${h.no_show ? 'Undo no-show' : 'No-show'}</button></td></tr>`;
  }).join('');
  const stillIn = clocks.filter((x) => !x.out_at);
  // fresh board A: what the manager should look at before confirming: photos, a told clock-out, a location too exact to be real
  const clockNotes = clocks.filter((x) => x.in_photo || x.out_told || (x.in_distance_m != null && x.in_distance_m <= 1 && x.in_accuracy_m != null && x.in_accuracy_m <= 5));
  const clockNotesHtml = clockNotes.length ? `<div class="notice"><b>${trText('Check before confirming')}</b><ul style="margin:6px 0 0 18px;padding:0">${clockNotes.map((x) => `<li>${esc(nameOf(x.person_id))} ${timeBG(x.in_at)}:
    ${x.in_photo ? `<button class="link cphoto" type="button" data-f="${esc(x.in_photo)}" data-n="${esc(nameOf(x.person_id))}">${trText('Clock-in photo')}</button>` : ''}
    ${x.out_told ? `<span class="pill pending">${trText('Forgot to clock out: told the time afterwards')}</span>` : ''}
    ${x.in_distance_m != null && x.in_distance_m <= 1 && x.in_accuracy_m != null && x.in_accuracy_m <= 5 ? `<span class="pill pending">${trText('Location exactly on the spot: check it was really them')}</span>` : ''}</li>`).join('')}</ul></div>` : '';
  const useAll = rows.some((h) => { const ck = clockOf(h.person_id); return ck?.out && !h.no_show && (hhmm(ck.in) !== hhmm(h.start_at) || hhmm(ck.out) !== hhmm(h.end_at)); });

  view.className = '';
  view.innerHTML = `<p class="eyebrow">${esc(mine.find((r) => r.id === rid)?.name || '')}</p>
    ${olderNote ? `<div class="notice" role="status">${esc(olderNote)}</div>` : ''}
    <div class="row weekbar"><h1 style="margin:0">End of day</h1>${viewOnly && !(late && mayLate) ? viewOnlyPill() : ''}
      ${mine.length > 1 && !pickerCovers(mine.map((r) => r.id)) ? `<div style="min-width:200px"><select id="e-r" aria-label="Restaurant">${mine.map((r) => `<option value="${r.id}" ${r.id === rid ? 'selected' : ''}>${esc(r.name)}</option>`).join('')}</select></div>` : ''}
      <span class="spacer"></span>
      <button class="icon" id="prev" aria-label="Previous day">‹</button>
      <label class="daypick"><span class="sr">Day</span><input type="date" id="e-d" value="${day}" max="${businessDay()}"><strong>${dayLabel(day)}</strong></label>
      <button class="icon" id="next" aria-label="Next day" ${day >= today() ? 'disabled' : ''}>›</button></div>
    ${viewOnly && !c ? `<div class="notice" role="status">${trText('This day is not closed yet.')}</div>` : ''}
    <ol class="stepper">
      <li class="${c ? 'done' : 'now'}"><button type="button" data-step="1"><span>1</span>Takings and cash</button></li>
      <li class="${c && !unconfirmed && rows.length ? 'done' : c ? 'now' : ''}"><button type="button" data-step="2"><span>2</span>Confirm hours</button></li>
    </ol>
    <div class="endgrid">
    <section aria-labelledby="h-s1"><h2 id="h-s1">1 · Takings and cash</h2>${step1}</section>
    <section aria-labelledby="h-s2" id="hours"><div class="row"><h2 id="h-s2" style="margin-right:auto">2 · Confirm hours</h2>${viewOnly ? '' : `<a class="link" href="#/weekhours?r=${rid}&w=${monday(day)}">${trText('Whole week')} ›</a>`}</div>
      ${rows.length ? `<div class="kpis mini cmpk"><div class="kpi"><span class="k">Rota, before breaks</span><span class="v">${sumRota.toFixed(1)} h</span></div>
        <div class="kpi"><span class="k">Clocked, before breaks</span><span class="v">${clocks.length ? sumClock.toFixed(1) + ' h' : '–'}</span></div>
        <div class="kpi"><span class="k">To pay</span><span class="v" id="paytot-h">${total.toFixed(1)} h</span></div></div>` : ''}
      <p class="muted" style="margin-top:8px">${rows.length - rows.filter((h) => h.no_show).length} ${rows.length === 1 ? 'person' : 'people'}. ${unconfirmed ? `<b>${unconfirmed} to check.</b>` : rows.length ? 'All confirmed.' : ''}
        ${useAll ? ' <button class="link" id="useall" type="button">Use clock times for everyone</button>' : ''}</p>
      ${clockNotesHtml}
      ${fixesElsewhere.length ? `<div class="notice">${fixesElsewhere.map((f) => `<div><b data-raw>${esc(nameOf(f.person_id))}</b>${fixHtml(f)}</div>`).join('')}</div>` : ''}
      ${stillIn.length ? `<div class="notice">${trText('Still clocked in:')} ${stillIn.map((x) => `<span data-raw>${esc(nameOf(x.person_id))}</span> ${trText('since')} ${timeBG(x.in_at)}${!locked && x.person_id !== me.person_id ? ` <button class="link clkout" type="button" data-ce="${x.id}" data-n="${esc(nameOf(x.person_id))}" data-in="${timeBG(x.in_at)}">Clock out at…</button>` : ''}`).join(', ')}. <span>${trText(day < businessDay() ? 'Their hours appear when they clock out, or when you clock them out here.' : 'Their hours appear when they clock out.')}</span></div>` : ''}
      ${notIn.length ? `<div class="notice row">${trText(notIn.length === 1 ? '{n} person was on the rota with no hours yet.' : '{n} people were on the rota with no hours yet.').replace('{n}', notIn.length)}<span class="spacer"></span>${fillable ? '<button id="fill">Fill from the rota</button>' : ''}</div>` : ''}
      ${rows.length ? `<div class="grid-wrap"><table class="board hours"><thead><tr><th>Name</th><th>Rota</th><th>Clocked</th><th>Start</th><th>End</th><th class="n">Break, min</th><th class="n">To pay</th><th class="n">vs rota</th><th></th></tr></thead>
        <tbody>${hoursRows}</tbody></table></div>` : '<p class="muted">No hours for this day yet.</p>'}
      ${addable.length && !locked ? '<p style="margin:12px 0 0"><button class="link" id="add">+ Add someone who worked</button></p>' : ''}
      <p class="error" id="h-msg" role="alert"></p>
    </section></div>
    ${rows.some((h) => h.person_id !== me.person_id) && !locked ? `<div class="stickybar${c ? '' : ' nofloat'}" id="h-bar"${unconfirmed ? '' : ' hidden'}><span id="bar-t">${unconfirmed ? `${unconfirmed} to check for ${dayLabel(day)}` : trText('Changed hours are not saved yet')}</span><button class="primary" id="confirm">${unconfirmed ? `Confirm hours (${unconfirmed})` : trText('Save changes')}</button></div>` : ''}`;

  $('#prev').onclick = () => nav(addDays(day, -1));
  $('#next').onclick = () => nav(addDays(day, 1));
  $('#e-d').onchange = (e) => { if (e.target.value) nav(e.target.value); };
  if ($('#e-r')) $('#e-r').onchange = (e) => nav(day, e.target.value);
  if ($('#edit')) $('#edit').onclick = () => nav(day, rid, '&edit=1');
  if ($('#undoclosed')) $('#undoclosed').onclick = async (e) => {
    const why = prompt(trText('Why do you undo "closed all day"? Owners are told.'));
    if (!why?.trim()) return;
    e.target.disabled = true;
    try { await q(sb.rpc('undo_closed_day', { p_close: c.id, why: why.trim() })); sessionStorage.setItem('flash', trText('Undone. The day can be closed normally.')); render(); }
    catch (err) { fail(err); e.target.disabled = false; }
  };
  const showPhoto = (file, title, bucket = 'z-reports') => async (e) => {
    e.target.disabled = true;
    try {
      const { data, error } = await sb.storage.from(bucket).download(file);
      if (error) throw error;
      const url = URL.createObjectURL(data);
      sheet.innerHTML = `<div class="card" role="dialog" aria-modal="true" aria-label="${esc(title)}"><h2 style="margin-top:0">${esc(title)}</h2>
        <img src="${url}" alt="${esc(title)} ${dayLabel(day)}" style="max-width:100%;display:block">
        <div class="row end" style="margin-top:12px"><button type="button" id="z-c">${trText('Close')}</button></div></div>`;
      sheet.hidden = false; $('#z-c', sheet).focus();
      $('#z-c', sheet).onclick = () => { sheet.hidden = true; sheet.innerHTML = ''; URL.revokeObjectURL(url); e.target.focus(); };
    } catch (err) { fail(err); } finally { e.target.disabled = false; }
  };
  if ($('#tphoto')) $('#tphoto').onclick = showPhoto(c.terminal_file, trText('Card slip photo'));
  view.querySelectorAll('.cphoto').forEach((b) => { b.onclick = showPhoto(b.dataset.f, `${b.dataset.n}: ${trText('Clock-in photo')}`, 'clock-photos'); });
  // A second person compares the card slip photo with the typed terminal total (fresh board A).
  if ($('#slipchk')) $('#slipchk').onclick = async (e) => {
    e.target.disabled = true;
    let url = '', zurl = '';
    const cards = Number(c.card_payments) > 0, title = trText(cards ? 'Check the card slip' : 'Check the Z report');
    const gap = cards ? Number(c.card_diff || 0) : 0, off = Math.abs(gap) > cashTol;
    if (c.terminal_file) try { const { data } = await sb.storage.from('z-reports').download(c.terminal_file); if (data) url = URL.createObjectURL(data); } catch (err) { console.error(err); }
    // fresh board I: the Z photo is compared with the typed sales in the same check
    if (c.report_file) try { const { data } = await sb.storage.from('z-reports').download(c.report_file); if (data) zurl = URL.createObjectURL(data); } catch (err) { console.error(err); }
    sheet.innerHTML = `<form class="card" role="dialog" aria-modal="true" aria-label="${title}"><h2 style="margin-top:0">${title}</h2>
      <div class="kvs"><div class="kv"><span>${trText('Cash counted, float included')}</span><b>${rsd(c.cash_counted)} RSD</b></div>
        <div class="kv"><span>${trText('Cards')}</span><b>${rsd(c.card_payments)} RSD</b></div><div class="kv"><span>${trText('Card tips')}</span><b>${rsd(c.card_tips)} RSD</b></div></div>
      ${cards ? `<p>${trText('Typed terminal total')}: <b>${rsd(c.card_terminal)} RSD</b>. ${trText('Does the slip photo show the same total?')}</p>
      ${off ? `<p class="note error">${trText('The terminal total is not the card sales plus tips ({n} RSD off). Say what does not match.').replace('{n}', rsd(Math.abs(gap)))}</p>` : ''}
      ${url ? `<img src="${url}" alt="${trText('Card slip photo')}" style="max-width:100%;display:block;margin-bottom:12px">` : `<p class="muted">${trText('The photo could not be loaded.')}</p>`}` : ''}
      <p>${trText('Typed sales with VAT')}: <b>${rsd(c.net_sales)} RSD</b>. ${trText('Does the Z report photo show the same sales?')}</p>
      <p>${(c.z_number ? trText('Is the slip dated {d}, with Z number {n}?').replace('{n}', esc(c.z_number)) : trText('Is the slip dated {d}? No Z number was typed.')).replace('{d}', dayLabel(day))}</p>
      ${zurl ? `<img src="${zurl}" alt="${trText('Z report photo')}" style="max-width:100%;display:block;margin-bottom:12px">` : `<p class="muted">${trText('The photo could not be loaded.')}</p>`}
      <label for="sl-n">${trText('If something does not match: what do the photos show?')}</label><input id="sl-n" maxlength="300">
      <p class="error" id="sl-m" role="alert"></p>
      <div class="row end sheetfoot"><button type="button" id="sl-c">${trText('Cancel')}</button><button type="button" id="sl-no">${trText('Does not match')}</button><button class="primary" type="submit"${off ? ' disabled' : ''}>${trText('Matches')}</button></div></form>`;
    sheet.hidden = false;
    const close = () => { sheet.hidden = true; sheet.innerHTML = ''; if (url) URL.revokeObjectURL(url); if (zurl) URL.revokeObjectURL(zurl); e.target.disabled = false; };
    $('#sl-c', sheet).onclick = close;
    const send = async (ok) => {
      const note = $('#sl-n', sheet).value.trim();
      if (!ok && !note) { $('#sl-m', sheet).textContent = trText('Say what does not match'); $('#sl-n', sheet).focus(); return; }
      try { await q(sb.rpc('check_close_slip', { cid: c.id, ok, note_text: note || null })); close();
        sessionStorage.setItem('flash', ok ? trText(cards ? 'Card slip checked.' : 'Z report checked.') : trText(cards ? 'Card slip marked as not matching. The owners are told.' : 'Z report marked as not matching. The owners are told.')); render(); }
      catch (err) { $('#sl-m', sheet).textContent = plainError(err); }
    };
    $('#sl-no', sheet).onclick = () => send(false);
    $('form', sheet).onsubmit = (ev) => { ev.preventDefault(); send(true); };
  };
  if ($('#zphoto')) $('#zphoto').onclick = async (e) => {
    e.target.disabled = true;
    try {
      const { data, error } = await sb.storage.from('z-reports').download(c.report_file);
      if (error) throw error;
      const url = URL.createObjectURL(data);
      sheet.innerHTML = `<div class="card" role="dialog" aria-modal="true" aria-label="Z report photo"><h2 style="margin-top:0">Z report ${esc(c.z_number || '')}</h2>
        <img src="${url}" alt="Photo of the Z report for ${dayLabel(day)}" style="max-width:100%;display:block">
        <div class="row end" style="margin-top:12px"><button type="button" id="z-c">Close</button></div></div>`;
      sheet.hidden = false; $('#z-c', sheet).focus();
      $('#z-c', sheet).onclick = () => { sheet.hidden = true; sheet.innerHTML = ''; URL.revokeObjectURL(url); e.target.focus(); };
    } catch (err) { fail(err); } finally { e.target.disabled = false; }
  };
  if ($('#zadd')) $('#zadd').onclick = () => $('#zfile').click();
  if ($('#zfile')) $('#zfile').onchange = async (e) => {
    const f = e.target.files[0]; if (!f) return;
    try {
      if (oldPhoto(f, day)) throw new Error(trText(OLD_PHOTO));
      const path = await uploadZ(rid, day, f);
      await q(sb.from('daily_closes').update({ report_file: path }).eq('id', c.id));
      sessionStorage.setItem('flash', 'Z report photo saved.'); nav(day);
    } catch (err) { fail(err); }
  };
  if ($('#c-cancel')) $('#c-cancel').onclick = () => { typed = false; nav(day); };
  // Two steps, one on screen at a time. Both stay in the page, so nothing typed is lost when switching.
  const stepKey = `${rid}:${day}`;
  const showStep = (n) => {
    $('.endgrid').dataset.step = n;
    view.querySelectorAll('[data-step]').forEach((b) => { if (b.tagName === 'BUTTON') b.setAttribute('aria-current', b.dataset.step === String(n) ? 'step' : 'false'); });
    sessionStorage.setItem('end_step', `${stepKey}:${n}`);
  };
  const kept = (sessionStorage.getItem('end_step') || '').startsWith(`${stepKey}:`) ? Number(sessionStorage.getItem('end_step').split(':').pop()) : 0;
  // Step 2 opens for a link about hours, or from the menu on a closed day with hours to confirm; money links open step 1.
  const at = params.get('at');
  showStep(at === 'hours' ? 2 : at === 'takings' || params.get('edit') === '1' ? 1 : kept || (!params.get('d') && c && unconfirmed ? 2 : 1));
  view.querySelectorAll('.stepper [data-step]').forEach((b) => { b.onclick = () => {
    const n = Number(b.dataset.step);
    if (n === 1 && $('.endgrid').dataset.step === '2' && hoursDirty() && !confirm(trText('The hour corrections are not saved yet. Go to the takings anyway? They stay on step 2.'))) return;
    showStep(n);
    // the step picked by hand wins over the one in the address when the page is drawn again
    if (params.get('at')) { const h = location.hash.replace(/&at=[a-z]+/, ''); history.replaceState(null, '', h); shownHash = h; params.delete('at'); }
  }; });

  markLocked(rid);
  // Step 1: takings, payments, money checks, tips and notes
  let typed = false;
  const closeDirty = () => typed && !!$('#f-close') && document.body.contains($('#f-close'));
  // Corrected times not yet saved (step 2). A reload of this same day keeps them; going anywhere else asks first.
  const hKey = `end_hours:${rid}:${day}`;
  const hourRows = () => [...view.querySelectorAll('table.board.hours tr[data-id]:not([data-own="1"])')];
  const hourInputs = (tr) => ['.hs', '.he', '.hb'].map((k) => tr.querySelector(k));
  const rowDirty = (tr) => hourInputs(tr).some((el) => el && el.value !== el.defaultValue);
  const hoursDirty = () => hourRows().some(rowDirty);
  const stashHours = () => {
    const v = {}; hourRows().filter(rowDirty).forEach((tr) => { const els = hourInputs(tr); v[tr.dataset.id] = { was: els.map((el) => el.defaultValue), now: els.map((el) => el.value) }; });
    if (Object.keys(v).length) sessionStorage.setItem(hKey, JSON.stringify(v)); else sessionStorage.removeItem(hKey);
  };
  const hoursSaved = () => { sessionStorage.removeItem(hKey); hourRows().forEach((tr) => hourInputs(tr).forEach((el) => { el.defaultValue = el.value; })); };
  const sameDay = () => { const [path, qs] = location.hash.slice(1).split('?'), p = new URLSearchParams(qs || ''); return path === '/end' && p.get('d') === day && (p.get('r') || rid) === rid; };
  leaveGuard = (why) => closeDirty() || (hoursDirty() && !(why === 'nav' && sameDay()));
  if ($('#c-closed')) {
    $('#c-closed').onclick = () => { $('#closedbox').hidden = !$('#closedbox').hidden; };
    $('#c-closedok').onclick = async (e) => {
      const why = [$('#c-cwhy2').value, $('#c-cwhy3').value.trim()].filter(Boolean).join(': ');
      if (!$('#c-cwhy2').value) { $('#c-closedm').textContent = trText('Say why the restaurant was closed (holiday, private event, repairs)'); return; }
      if (late && $('#c-late').value.trim().length < 3) { $('#c-closedm').textContent = trText('Say why this day is closed late'); $('#c-late').focus(); return; }
      if (!confirm(trText('Save {day} as closed all day? Owners are told and nobody can clock in.').replace('{day}', dayLabel(day)))) return;
      e.target.disabled = true;
      try {
        await q(sb.from('daily_closes').insert({ restaurant_id: rid, business_date: day, net_sales: 0, covers: 0, cash_expected: 0, cash_counted: 0, card_payments: 0,
          closed_all_day: true, closed_reason: why, closed_by: me.person_id, ...(late ? { late_reason: $('#c-late').value.trim() } : {}) }));
        sessionStorage.setItem('flash', trText('Saved as closed all day.')); render();
      } catch (err) { $('#c-closedm').textContent = plainError(err); e.target.disabled = false; }
    };
  }
  if ($('#f-close')) {
    // A draft on this device: kept as the manager types, put back if they are signed out or the page closes.
    const dKey = `close_draft:${rid}:${day}`;
    const fields = () => [...$('#f-close').querySelectorAll('input[id]:not([type=file]), select[id], textarea[id]')];
    try {
      const dr = JSON.parse(localStorage.getItem(dKey) || 'null');
      if (dr && dr.v && (!c || params.get('edit') === '1')) {
        fields().forEach((el) => { if (dr.v[el.id] != null && dr.v[el.id] !== '') el.value = dr.v[el.id]; });
        typed = true;
        $('#f-close').insertAdjacentHTML('afterbegin', `<div class="notice" role="status">${esc(trText('Your draft from {t} is back.').replace('{t}', dr.at))} <button type="button" class="link" id="dr-x">${esc(trText('Start again'))}</button></div>`);
        $('#dr-x').onclick = () => { localStorage.removeItem(dKey); typed = false; render(); };
      }
    } catch (e) { localStorage.removeItem(dKey); }
    let dTimer = null;
    $('#f-close').addEventListener('input', () => { clearTimeout(dTimer); dTimer = setTimeout(() => {
      if (!$('#f-close')) return;   // saved or left meanwhile: keep no draft of it
      const v = {}; fields().forEach((el) => { v[el.id] = el.value; });
      try { localStorage.setItem(dKey, JSON.stringify({ at: nowBG().slice(11, 16), v })); } catch (e) { /* full: skip */ }
    }, 400); });
    $('#f-close').addEventListener('input', () => { typed = true; });
    const notesNow = () => { const fix = $('#n-fix').checked; return { txt: $('#n-one').value.trim(), inc: $('#n-inc').checked, fix, fixt: fix ? $('#n-fixt').value.trim() : '' }; };
    const notesSame = () => { const n = notesNow(); return n.txt === noteInit.txt && n.inc === noteInit.inc && n.fix === noteInit.fix && n.fixt === (noteInit.fix ? noteInit.fixt : ''); };
    const noteBoxes = () => { $('#fixbox').hidden = !$('#n-fix').checked; $('#nwhybox').hidden = !c || notesSame(); };
    $('#f-close').addEventListener('input', noteBoxes); $('#f-close').addEventListener('change', noteBoxes); noteBoxes();
    const val = (id) => parseMoney($(id).value);
    const has = (id) => $(id).value.trim() !== '';
    // a float other than the usual one is counted with a witness too (fresh board A)
    const floatOff = () => stdFloat != null && has('#c-float') && Math.abs(val('#c-float') - stdFloat) >= 0.005;
    const termIds = terms.map((_, i) => `#t-${i}`);
    const termHas = () => (terms.length ? termIds.some(has) : has('#c-term'));
    const termTotal = () => (terms.length ? termIds.reduce((a2, id) => a2 + (has(id) ? val(id) : 0), 0) : val('#c-term'));
    const expected = () => val('#c-exp') - val('#c-paid') - val('#c-tpaid');
    const flt = () => (has('#c-float') ? val('#c-float') : (stdFloat ?? 0));   // empty = the usual float
    const upd = () => {
      const d = (val('#c-cnt') - flt()) - expected();
      const show = has('#c-cnt') && has('#c-exp') && Math.abs(d) > cashTol;
      const gtot = val('#c-exp') + val('#c-card') + val('#c-oth');
      const gapv = val('#c-sales') - gtot;
      const gshow = has('#c-sales') && (has('#c-exp') || has('#c-card')) && Number.isFinite(gapv) && Math.abs(gapv) > cashTol;
      $('#gapbox').hidden = !gshow;
      $('#gaptxt').textContent = gshow ? (gapv > 0 ? trText('Payments are {n} RSD below the Z sales. Give a reason and a witness.') : trText('Payments are {n} RSD above the Z sales. Give a reason and a witness.')).replace('{n}', rsd(Math.abs(gapv))) : '';
      $('#othbox').hidden = !(val('#c-oth') > 0);
      const noSales = has('#c-sales') && val('#c-sales') === 0;
      const cbig = termHas() && has('#c-card') && Math.abs(termTotal() - val('#c-card') - val('#c-ktip')) > cashTol, tbig = val('#c-tpaid') > cashTol;
      $('#diffbox').hidden = !(show || gshow || noSales || val('#c-oth') > cashTol || floatOff() || cbig || tbig);
      $('#c-why-wrap').hidden = !show;
      const bad = ['#c-cnt', '#c-exp', '#c-float', '#c-paid', '#c-tpaid', '#c-card', '#c-oth', '#c-sales'].some((id) => $(id) && has(id) && !Number.isFinite(val(id)));
      $('#difftxt').textContent = noSales && !show ? trText('A day with no sales needs a witness.') : show && !bad ? (d > 0 ? `Cash is over by ${rsd(Math.abs(d))} RSD. Give a reason and a witness.` : `Cash is short by ${rsd(Math.abs(d))} RSD. Give a reason and a witness.`)
        : !bad && cbig ? trText('A card difference above {n} RSD needs a witness.').replace('{n}', rsd(cashTol)) : !bad && tbig ? trText('Card tips paid from the till above {n} RSD need a witness.').replace('{n}', rsd(cashTol)) : '';
      $('#exptxt').innerHTML = has('#c-exp') && !bad ? `<span>Expected in the till: ${rsd(expected() + flt())} RSD</span> (<span>POS cash</span>${val('#c-paid') ? ' − <span>paid-outs</span>' : ''}${val('#c-tpaid') ? ' − <span>tips paid</span>' : ''}${flt() ? ' + <span>float</span>' : ''})` : bad ? '<span>Check the amounts: one of them is not a number.</span>' : '';
      // card tips go through the terminal too: terminal = POS card payments + card tips
      const cd = termTotal() - val('#c-card') - val('#c-ktip');
      const cshow = termHas() && has('#c-card') && Math.abs(cd) >= 0.005;
      $('#cardbox').hidden = !cshow;
      $('#cardtxt').textContent = cshow && !bad ? (cd > 0 ? `The card terminals show ${rsd(Math.abs(cd))} RSD more than card payments plus card tips. Give a reason.` : `The card terminals show ${rsd(Math.abs(cd))} RSD less than card payments plus card tips. Give a reason.`) : '';
      $('#floatbox').hidden = !(stdFloat != null && has('#c-float') && Math.abs(val('#c-float') - stdFloat) >= 0.005);
      $('#pobox').hidden = !(val('#c-paid') > paidLimit);
      $('#voidbox').hidden = !(val('#c-voids') + val('#c-comps') > voidLimit);
      if (!$('#voidbox').hidden) $('#voidbox').closest('details').open = true;
      const tot = val('#c-exp') + val('#c-card') + val('#c-oth');
      const gap = Math.abs(tot - val('#c-sales'));
      $('#paytot').textContent = bad || !(has('#c-sales') && (has('#c-exp') || has('#c-card'))) ? ''
        : gap < 1 ? `Payments ${rsd(tot)} RSD · matches sales` : tot > val('#c-sales') ? `Payments ${rsd(tot)} RSD · ${rsd(gap)} above sales` : `Payments ${rsd(tot)} RSD · ${rsd(gap)} below sales`;
      // the summary beside the form
      const ok = (x) => (Number.isFinite(x) ? x : 0);
      const ex = !has('#c-v20') && !has('#c-v10') ? ok(val('#c-sales')) * 100 / 120 : ok(val('#c-sales')) - ok(val('#c-v20')) - ok(val('#c-v10'));
      const line = (k, v, cls = '') => `<div class="kv ${cls}"><span>${k}</span><b>${v}</b></div>`;
      $('#live-k').innerHTML = [
        line('Sales without VAT', has('#c-sales') ? `${rsd(ex)} RSD` : '–', 'tot'),
        line('Average spend', has('#c-sales') && val('#c-covers') > 0 ? `${rsd(ex / val('#c-covers'))} RSD` : '–'),
        line('Payments vs sales', bad ? '–' : has('#c-sales') && (has('#c-exp') || has('#c-card')) ? (Math.abs(tot - val('#c-sales')) < 1 ? 'Match' : `${tot > val('#c-sales') ? '+' : '−'}${rsd(Math.abs(tot - val('#c-sales')))} RSD`) : '–', Math.abs(tot - val('#c-sales')) >= 1 && has('#c-sales') && (has('#c-exp') || has('#c-card')) ? 'warn' : ''),
        line('Cash', bad ? 'Check the amounts' : has('#c-cnt') && has('#c-exp') ? (show ? `${d > 0 ? 'Over' : 'Short'} ${rsd(Math.abs(d))} RSD` : 'OK') : '–', show || bad ? 'warn' : ''),
        line('Cards', bad ? '–' : termHas() && has('#c-card') ? (cshow ? `${cd > 0 ? '+' : '−'}${rsd(Math.abs(cd))} RSD` : 'OK') : 'Not checked', cshow ? 'warn' : ''),
        line('Tips', `${rsd(ok(val('#c-ctip')) + ok(val('#c-ktip')))} RSD`),
        line('Voids and comps', `${rsd(ok(val('#c-voids')) + ok(val('#c-comps')))} RSD`, $('#voidbox').hidden ? '' : 'warn'),
      ].join('');
    };
    $('#f-close').addEventListener('input', upd);
    upd();
    $('#f-close').onsubmit = async (e) => {
      e.preventDefault();
      const btn = e.submitter; btn.disabled = true; $('#c-msg').textContent = '';
      try {
        // Every problem at once, not one per attempt: each field is marked and the list is shown above the button.
        const probs = [];
        const flag = (id, msg) => { const el = $(id); if (el) { const det = el.closest('details'); if (det) det.open = true;
          el.setAttribute('aria-invalid', 'true'); el.setAttribute('aria-describedby', 'c-msg'); el.addEventListener('input', () => el.removeAttribute('aria-invalid'), { once: true }); }
          probs.push({ id, msg }); };
        for (const id of ['#c-sales', '#c-covers', '#c-v20', '#c-v10', '#c-gross', '#c-exp', '#c-card', '#c-oth', '#c-cnt', ...(terms.length ? termIds : ['#c-term']), '#c-float', '#c-paid', '#c-tpaid', '#c-ctip', '#c-ktip', '#c-voids', '#c-comps', '#c-disc', '#c-ref']) {
          if (!Number.isFinite(val(id)) || val(id) < 0) {
            const el = $(id), lab = (view.querySelector(`label[for="${id.slice(1)}"]`)?.textContent || '').trim();
            flag(id, lab ? `${lab}: "${el.value}" is not an amount. Write it like 845000 or 845.000 or 1.234,50` : `"${el.value}" is not an amount. Write it like 845000 or 845.000 or 1.234,50`);
          }
        }
        if (val('#c-v20') + val('#c-v10') > val('#c-sales')) flag('#c-v20', 'The VAT is more than the sales. Check the Z report.');
        else if (val('#c-v20') > val('#c-sales') * 20 / 120 + 1 || val('#c-v10') > val('#c-sales') * 10 / 110 + 1) flag('#c-v20', 'Enter the VAT amounts from the Z report, not the sales they are charged on: VAT 20% is at most a sixth of the sales.');
        const photo = $('#c-zf').files[0];
        if (!photo && !c?.report_file) flag('#c-zf', 'Add a photo of the Z report.');
        if (oldPhoto(photo, day)) flag('#c-zf', OLD_PHOTO);
        if (oldPhoto($('#c-tf').files[0], day)) flag('#c-tf', OLD_PHOTO);
        // a day with takings has a Z number (round 13): without it the number sequence cannot be checked
        if ((val('#c-sales') > 0 || val('#c-card') > 0) && !/\d/.test($('#c-z').value) && (!c || c.z_number)) flag('#c-z', 'Enter the number printed on the Z report.');
        if (val('#c-paid') > 0 && !$('#c-pwhy').value.trim()) flag('#c-pwhy', 'Say what the paid-outs were for.');
        if (!$('#floatbox').hidden && !$('#c-fwhy').value.trim()) flag('#c-fwhy', 'Say why the float is different from usual.');
        if (!$('#pobox').hidden && !$('#c-pap').value) flag('#c-pap', `Paid-outs over ${rsd(paidLimit)} RSD need the name of a second person who approved them.`);
        if (val('#c-tpaid') > val('#c-ktip')) flag('#c-tpaid', 'Card tips paid from the till can\'t be more than the card tips.');
        if (val('#c-ktip') > val('#c-card')) flag('#c-ktip', 'Card tips can\'t be more than the card payments.');
        const gap = !$('#gapbox').hidden;
        const diff = !$('#diffbox').hidden && !$('#c-why-wrap').hidden, cdiff = !$('#cardbox').hidden, vbox = !$('#voidbox').hidden;
        if (vbox && (!$('#c-vap').value || !$('#c-vwhy').value.trim())) flag(!$('#c-vap').value ? '#c-vap' : '#c-vwhy', `Voids and comps over ${rsd(voidLimit)} RSD need who approved them and why.`);
        if (diff && (!$('#c-why').value.trim() || !$('#c-wit').value)) flag(!$('#c-why').value.trim() ? '#c-why' : '#c-wit', 'A cash difference needs a reason and a witness.');
        if (cdiff && !$('#c-cwhy').value.trim()) flag('#c-cwhy', 'A card difference needs a reason.');
        const differsNow = (id, old) => !c || Math.abs(val(id) - Number(old || 0)) >= 0.005;
        const cbig = cdiff && Math.abs(termTotal() - val('#c-card') - val('#c-ktip')) > cashTol
          && (differsNow('#c-card', c?.card_payments) || differsNow('#c-ktip', c?.card_tips) || Math.abs(termTotal() - Number(c?.card_terminal || 0)) >= 0.005);
        const tbig = val('#c-tpaid') > cashTol && differsNow('#c-tpaid', c?.tips_paid_cash);
        if (cbig && $('#c-cwhy').value.trim() && $('#c-cwhy').value.trim().length < 10) flag('#c-cwhy', 'A card difference this large needs a reason in a few words.');
        if (cbig && !$('#c-wit').value) flag('#c-wit', 'A card difference this large needs a witness who is not the closer.');
        if (tbig && !$('#c-wit').value) flag('#c-wit', 'Card tips paid from the till this large need a witness who is not the closer.');
        if (gap && !$('#c-gwhy').value.trim()) flag('#c-gwhy', 'Payments that do not match the Z sales need a reason.');
        if (gap && !diff && !$('#c-wit').value) flag('#c-wit', 'Payments that do not match the Z sales need a witness.');
        if (val('#c-oth') > 0 && !$('#c-othn').value.trim()) flag('#c-othn', 'Say what the other payments are (transfer, voucher or invoice) and the reference.');
        if (val('#c-oth') > cashTol && !$('#c-wit').value) flag('#c-wit', 'Other payments above the cash tolerance need a witness who is not the closer.');
        if (has('#c-sales') && val('#c-sales') === 0 && !$('#c-wit').value) flag('#c-wit', 'A day with no sales needs a witness.');
        if (floatOff() && !$('#c-wit').value) flag('#c-wit', 'A float other than usual needs a witness who is not the closer.');
        if ($('#n-inc').checked && !noteInit.inc && !$('#n-one').value.trim()) flag('#n-one', 'Say what happened');
        if ($('#n-fix').checked && !$('#n-fixt').value.trim()) flag('#n-fixt', 'Say what is broken');
        if (c && !notesSame() && $('#c-nwhy').value.trim().length < 3) flag('#c-nwhy', 'This day is closed. Say why the note changes');
        const slip = $('#c-tf').files[0];
        if (val('#c-card') > 0 && !slip && !c?.terminal_file && (!c || Math.abs(val('#c-card') - Number(c.card_payments)) >= 0.005)) flag('#c-tf', 'Add a photo of the card terminal\'s end-of-day slip.');
        if (val('#c-card') > 0 && !termHas()) flag(terms.length ? termIds[0] : '#c-term', 'Enter the card terminal total: card payments are checked against it.');
        if (late && $('#c-late').value.trim().length < 3) flag('#c-late', 'Say why this day is closed late');
        if (probs.length) {
          $(probs[0].id)?.focus();
          const err = new Error(probs.length === 1 ? trText(probs[0].msg) : `${trText('{n} things to fix:').replace('{n}', probs.length)} ` + probs.map((x, i) => `${i + 1}. ${trText(x.msg)}`).join(' '));
          err.list = probs; throw err;
        }
        const report_file = photo ? await uploadZ(rid, day, photo) : c?.report_file || null;
        const terminal_file = slip ? await uploadZ(rid, `${day}-slip`, slip) : c?.terminal_file || null;
        const row = { restaurant_id: rid, business_date: day, net_sales: val('#c-sales'), covers: Math.round(val('#c-covers')),
          gross_sales: has('#c-gross') ? val('#c-gross') : null,
          voids: val('#c-voids'), comps: val('#c-comps'), discounts: val('#c-disc'), refunds: val('#c-ref'),
          cash_expected: val('#c-exp'), cash_counted: val('#c-cnt'), card_payments: val('#c-card'), other_payments: val('#c-oth'),
          // Restaurant service in Serbia is 20% VAT: with both boxes empty the VAT is worked out from the sales (board 3, decision 11).
          vat_20: !has('#c-v20') && !has('#c-v10') ? Math.round(val('#c-sales') * 20 / 120 * 100) / 100 : val('#c-v20'), vat_10: val('#c-v10'), z_number: $('#c-z').value.trim() || null, report_file, terminal_file,
          float_amount: has('#c-float') ? val('#c-float') : (stdFloat ?? 0), float_reason: $('#floatbox').hidden ? null : $('#c-fwhy').value.trim(), paid_outs: val('#c-paid'), paid_out_reason: val('#c-paid') > 0 ? $('#c-pwhy').value.trim() : null,
          paid_out_approver_id: $('#pobox').hidden ? null : $('#c-pap').value,
          tips_paid_cash: val('#c-tpaid'),
          terminals: terms.length && termHas() ? terms.map((t, i) => ({ name: t, amount: has(`#t-${i}`) ? val(`#t-${i}`) : 0 })) : null,
          card_terminal: termHas() ? termTotal() : null, card_diff_reason: cdiff ? $('#c-cwhy').value.trim() : null,
          void_approver_id: vbox ? $('#c-vap').value : null, void_reason: vbox ? $('#c-vwhy').value.trim() : null,
          cash_tips: val('#c-ctip'), card_tips: val('#c-ktip'),
          diff_reason: diff ? $('#c-why').value.trim() : null, witness_id: diff || gap || cbig || tbig || val('#c-sales') === 0 || val('#c-oth') > cashTol || floatOff() ? $('#c-wit').value || null : null,
          other_payments_note: val('#c-oth') > 0 ? $('#c-othn').value.trim() : null,
          pay_gap_reason: gap ? $('#c-gwhy').value.trim() : null };
        if (late) row.late_reason = $('#c-late').value.trim();
        // One note box (decision 6): an incident goes where reporting reads incidents, anything else to the GM's notes.
        // an empty note about people is sent as '' (cleared); null would leave the kept one in place
        NOTES.forEach(([k]) => { row[k] = PEOPLE_NOTES.includes(k) ? '' : null; });
        { const n = notesNow();
          if (n.inc) row.note_incidents = n.txt; else row.notes = n.txt;
          if (n.fix) row.note_maintenance = n.fixt; }
        // notes left as they were are not sent, so nothing moves between them
        if (c && notesSame()) NOTES.forEach(([k]) => { delete row[k]; });
        else if (c) row.note_reason = $('#c-nwhy').value.trim();
        if (c) {
          // a reason or witness once saved stays (the database refuses to clear them)
          if (!row.diff_reason && c.diff_reason) row.diff_reason = c.diff_reason;
          if (!row.witness_id && c.witness_id) row.witness_id = c.witness_id;
          if (!row.pay_gap_reason && c.pay_gap_reason) row.pay_gap_reason = c.pay_gap_reason;
          const free = new Set([...(c.report_file ? [] : ['report_file']), ...(c.terminal_file ? [] : ['terminal_file']), 'diff_reason', 'pay_gap_reason', 'card_diff_reason', 'float_reason', 'paid_out_reason', 'void_reason', 'note_reason', ...NOTES.map(([k]) => k)]);
          const same = (a, b) => (a == null || a === '') && (b == null || b === '') ? true
            : typeof a === 'object' || typeof b === 'object' ? JSON.stringify(a ?? null) === JSON.stringify(b ?? null)
            : Number.isFinite(Number(a)) && Number.isFinite(Number(b)) && a !== '' && b !== '' ? Math.abs(Number(a) - Number(b)) < 0.005 : String(a) === String(b);
          const changed = Object.keys(row).some((k) => !free.has(k) && k !== 'restaurant_id' && k !== 'business_date' && !same(row[k], c[k]));
          if (changed) {
            if (!$('#c-ewhy').value.trim() || !$('#c-eap').value) {
              const id = !$('#c-ewhy').value.trim() ? '#c-ewhy' : '#c-eap';
              $(id).setAttribute('aria-invalid', 'true'); $(id).focus();
              throw new Error(trText('This day is already closed. Say why the figures change and choose the second manager who approves it.'));
            }
            row.edit_reason = $('#c-ewhy').value.trim(); row.edit_approver_id = $('#c-eap').value;
          }
        }
        if (c) {
          const now = await q(sb.from('daily_closes').select('edited_at').eq('id', c.id));
          if (now[0] && (now[0].edited_at || null) !== (c.edited_at || null)) throw new Error(trText('Someone else changed this day while you had it open. Refresh the page to see their figures.'));
        }
        try {
          if (c) await q(sb.from('daily_closes').update(row).eq('id', c.id));
          else await q(sb.from('daily_closes').insert({ ...row, closed_by: me.person_id }));
        } catch (dbErr) {
          const m = String(dbErr.message || '');
          if (/duplicate key/.test(m)) throw new Error('Another manager has just closed this day. Refresh the page to see their figures.');
          if (/witness/.test(m) && !/above/i.test(m)) throw new Error('The witness must be someone other than the manager who closed the day.');
          if (/is locked/.test(m)) throw new Error(`${trText('This week is locked.')} ${trText(LOCK_RULE)}`);
          throw dbErr;
        }
        typed = false; localStorage.removeItem(`close_draft:${rid}:${day}`);
        // the database logs the incident and the repair; the incident can have details added now or later
        if (row.note_incidents && row.note_incidents !== c?.note_incidents && !c?.note_incidents) sessionStorage.setItem('alsolog', JSON.stringify({ rid, day, text: row.note_incidents }));
        sessionStorage.setItem('flash', unconfirmed ? `${dayLabel(day)} is closed. Now confirm the hours below.` : `${dayLabel(day)} is closed. The control centre has the new figures.`);
        nav(day, rid, unconfirmed ? '&at=hours' : '');
      } catch (err) {
        if (err.list?.length > 1) $('#c-msg').innerHTML = `${esc(trText('{n} things to fix:').replace('{n}', err.list.length))}<ol>${err.list.map((x) => `<li><a href="${x.id}" data-go="${x.id}">${esc(trText(x.msg))}</a></li>`).join('')}</ol>`;
        else $('#c-msg').textContent = plainError(err);
        $('#c-msg').querySelectorAll('[data-go]').forEach((l) => { l.onclick = (ev) => { ev.preventDefault(); $(l.dataset.go)?.focus(); }; });
        btn.disabled = false;
      }
    };
  }

  // Keep "To pay", "vs rota" and the total in step with what the manager types.
  const rowHours = (tr) => {
    if (tr.dataset.noshow) return 0;
    const s = normTime(tr.querySelector('.hs').value), en = normTime(tr.querySelector('.he').value), brk = parseInt(tr.querySelector('.hb').value, 10) || 0;
    if (!s || !en) return null;
    const orig = rows.find((h) => h.id === tr.dataset.id), [a, b] = stamps(s, en, orig?.start_at);
    return ((tsMs(b) - tsMs(a)) / 6e4 - brk) / 60;
  };
  const refresh = (tr) => {
    const hv = rowHours(tr), rota = tr.dataset.rota === '' ? null : Number(tr.dataset.rota);
    tr.querySelector('.hrs-v b').textContent = hv == null ? '–' : hv.toFixed(2);
    const vc = tr.querySelector('.vs-v'), vs = hv != null && rota != null && !tr.dataset.noshow ? hv - rota : null;
    vc.textContent = fmtH(vs); vc.className = `n vs-v ${vs != null && Math.abs(vs) > 0.25 ? 'warn' : 'muted'}`;
    if ($('#paytot-h')) $('#paytot-h').textContent = `${[...view.querySelectorAll('tr[data-id]')].reduce((a, r) => a + (rowHours(r) || 0), 0).toFixed(1)} h`;
  };
  const showSave = () => { if ($('#h-bar')) $('#h-bar').hidden = false; };
  view.querySelectorAll('tr[data-id]').forEach((tr) => tr.querySelectorAll('.hs, .he, .hb').forEach((el) => { el.addEventListener('input', () => { refresh(tr); showSave(); stashHours(); }); el.addEventListener('change', () => { refresh(tr); showSave(); stashHours(); }); }));
  const useClock = (tr) => { tr.querySelector('.hs').value = tr.dataset.cin; tr.querySelector('.he').value = tr.dataset.cout; tr.classList.add('changed'); refresh(tr); showSave(); stashHours(); };
  { let kept2 = {}; try { kept2 = JSON.parse(sessionStorage.getItem(hKey) || '{}'); } catch (_) { sessionStorage.removeItem(hKey); }
    let back = 0;
    hourRows().forEach((tr) => {
      const x = kept2[tr.dataset.id], els = hourInputs(tr);
      // only on top of the times they were typed over: if someone else saved the row since, theirs stay
      if (!x || !els.every((el, i) => el && !el.disabled && el.defaultValue === x.was[i])) return;
      els.forEach((el, i) => { el.value = x.now[i]; }); refresh(tr); showSave(); back++;
    });
    if (back) view.querySelector('table.board.hours')?.parentElement.insertAdjacentHTML('beforebegin', `<div class="notice" role="status">${esc(trText('Your hour changes are back. They are not saved yet.'))}</div>`); }
  // Decision 7: an early start is paid only once a manager approves it (rounded to 15 minutes).
  view.querySelectorAll('button.early').forEach((b) => { b.onclick = async () => {
    b.disabled = true;
    try { await q(sb.rpc('approve_early_start', { hid: b.dataset.early })); sessionStorage.setItem('flash', 'Early start approved. Pay starts at the clock-in, rounded to 15 minutes.'); render(); }
    catch (e) { fail(e); b.disabled = false; } }; });
  view.querySelectorAll('button.useclock').forEach((b) => { b.onclick = () => { useClock(b.closest('tr')); b.remove(); }; });
  // Someone forgot to clock out: the manager sets the time, the hours appear unconfirmed, then are confirmed as usual.
  view.querySelectorAll('.clkout').forEach((b) => { b.onclick = () => {
    sheet.innerHTML = `<form class="card" aria-label="Clock out"><h2 style="margin-top:0">${esc(trText('Clock out {x}').replace('{x}', b.dataset.n))}</h2>
      <p class="muted">${esc(trText('Clocked in at {t} on {d}. When did they finish? A time before {t} counts as after midnight.').replace(/\{t\}/g, b.dataset.in).replace('{d}', trText(dayLabel(day))))}</p>
      <label for="co-t">Clock-out time</label>${timeField('id="co-t" required')}
      <p class="error" id="co-msg" role="alert"></p>
      <div class="row end sheetfoot"><button type="button" id="co-c">Cancel</button><button class="primary" type="submit">Clock out</button></div></form>`;
    sheet.hidden = false;
    const close = () => { sheet.hidden = true; sheet.innerHTML = ''; };
    $('#co-c', sheet).onclick = close;
    $('form', sheet).onsubmit = async (e) => {
      e.preventDefault(); const sbm = e.submitter; if (sbm) sbm.disabled = true;
      try {
        const t = timeOf($('#co-t', sheet));
        const d = t < b.dataset.in ? addDays(day, 1) : day;
        const r = await q(sb.rpc('close_clock_entry', { entry: b.dataset.ce, out_local: `${d} ${t}:00` }));
        close(); sessionStorage.setItem('flash', trText('{x} clocked out at {t}: {h} hours to confirm.').replace('{x}', b.dataset.n).replace('{t}', t).replace('{h}', trText(String(r.hours)))); render();
      } catch (err) { $('#co-msg', sheet).textContent = plainError(err); if (sbm) sbm.disabled = false; }
    };
  }; });
  if ($('#useall')) $('#useall').onclick = (e) => {
    view.querySelectorAll('tr[data-cin]').forEach((tr) => { useClock(tr); tr.querySelector('.useclock')?.remove(); });
    e.target.textContent = 'Clock times filled in. Check, then confirm.'; e.target.disabled = true;
  };

  // Step 2: hours
  // These reload the page, so unsaved takings are asked about before anything is saved.
  const okToLeave = () => !closeDirty() || (confirm(trText('Leave the page? What you typed is not saved yet.')) && ((typed = false), true));
  const answerFix = async (id, ok, answer) => { await q(sb.rpc('answer_hours_fix', { id, ok, answer })); sessionStorage.setItem('flash', trText('Answered. The person is told.')); nav(day, rid, '&at=hours'); };
  // Done saves the corrected times first (the typed ones, else the suggested ones), and only then marks the request done.
  view.querySelectorAll('[data-fixok]').forEach((b) => { b.onclick = async () => {
    if (!okToLeave()) return;
    const f = fixes.find((x) => x.id === b.dataset.fixok); if (!f) return;
    const h = rows.find((x) => x.person_id === f.person_id && !x.no_show);
    const tr = h && view.querySelector(`tr[data-id="${h.id}"]`);
    const ss = String(f.suggested_start || '').slice(0, 5), se = String(f.suggested_end || '').slice(0, 5);
    b.disabled = true; $('#h-msg').textContent = '';
    try {
      let s1 = tr ? timeOf(tr.querySelector('.hs')) : '', e1 = tr ? timeOf(tr.querySelector('.he')) : '';
      const brk = tr ? Number(tr.querySelector('.hb').value.trim() || 0) : 0;
      let changed = !!tr && (s1 !== hhmm(h.start_at) || e1 !== hhmm(h.end_at) || brk !== h.break_min);
      const differs = (ss && ss !== s1) || (se && se !== e1);
      if (!changed && differs && (tr || (ss && se))) {
        if (tr) { tr.querySelector('.hs').value = ss || s1; tr.querySelector('.he').value = se || e1; refresh(tr); showSave(); }
        if (!confirm(trText('Save {t} and mark the request done?').replace('{t}', `${ss || s1}–${se || e1}`))) { b.disabled = false; return; }
        s1 = ss || s1; e1 = se || e1; changed = true;
      }
      if (changed) {
        const [start_at, end_at] = stamps(s1, e1, h?.start_at);
        if (h) await q(sb.rpc('confirm_hours_v2', { rows: [{ id: h.id, start_at, end_at, break_min: brk }] }));
        else await q(sb.from('hours').insert({ restaurant_id: rid, person_id: f.person_id, work_date: day, start_at, end_at, break_min: 0, source: 'changed' }));
        if (tr) hourInputs(tr).forEach((el) => { el.defaultValue = el.value; });
        stashHours();
        return await answerFix(f.id, true, null);
      }
      if ((ss || se) && !differs) return await answerFix(f.id, true, null);
      const why = prompt(trText('Nothing was changed. Write an answer for the person, or cancel and change the time first.'));
      if (why?.trim()) return await answerFix(f.id, true, why.trim());
      b.disabled = false;
    } catch (err) { $('#h-msg').textContent = plainError(err); b.disabled = false; }
  }; });
  view.querySelectorAll('[data-fixno]').forEach((b) => { b.onclick = () => { if (okToLeave()) askDecline((why) => answerFix(b.dataset.fixno, false, why)); }; });
  view.querySelectorAll('button.ns').forEach((b) => { b.onclick = () => {
    if (!okToLeave()) return;
    const tr = b.closest('tr'), h = rows.find((x) => x.id === tr.dataset.id);
    if (h.no_show) { q(sb.from('hours').update({ no_show: false, note: null }).eq('id', h.id)).then(() => nav(day), (err) => { $('#h-msg').textContent = plainError(err); }); return; }
    sheet.innerHTML = `<form class="card" role="dialog" aria-modal="true" aria-label="Mark as no-show"><h2 style="margin-top:0">No-show: ${esc(nameOf(h.person_id))}</h2>
      <p class="muted">${trText('They will count 0 hours for {d}. The reason is kept.').replace('{d}', dayLabel(day))}</p>
      <label for="ns-r">Reason</label><input id="ns-r" required placeholder="e.g. did not come, no call">
      <p class="error" id="ns-m" role="alert"></p>
      <div class="row end" style="margin-top:12px"><button type="button" id="ns-c">Cancel</button><button class="primary" type="submit">Mark no-show</button></div></form>`;
    sheet.hidden = false; $('#ns-r', sheet).focus();
    const close = () => { sheet.hidden = true; sheet.innerHTML = ''; b.focus(); };
    $('#ns-c', sheet).onclick = close;
    $('form', sheet).onsubmit = async (e) => {
      e.preventDefault(); e.submitter.disabled = true;
      try { await q(sb.from('hours').update({ no_show: true, note: $('#ns-r', sheet).value.trim() }).eq('id', h.id)); close(); nav(day); if (day === businessDay()) setTimeout(() => offerCover(rid, day), 300); }
      catch (err) { $('#ns-m', sheet).textContent = plainError(err); e.submitter.disabled = false; }
    };
  }; });
  if ($('#add')) $('#add').onclick = () => {
    if (!okToLeave()) return;
    sheet.innerHTML = `<form class="card" role="dialog" aria-modal="true" aria-label="Add someone who worked"><h2 style="margin-top:0">Add someone who worked</h2>
      <p class="muted" style="margin:0">${dayLabel(day)}</p>
      <label for="a-p">Person</label><select id="a-p" required><option value="">Pick a person</option>${addable.map((p) => `<option value="${p.id}">${esc(p.full_name)}</option>`).join('')}</select>
      <div class="two"><div><label for="a-s">Start</label>${timeField('id="a-s" required')}</div><div><label for="a-e">End</label>${timeField('id="a-e" required')}</div></div>
      <p class="muted" style="font-size:13px">An end earlier than the start runs past midnight.</p>
      <p class="error" id="a-m" role="alert"></p>
      <div class="row end" style="margin-top:12px"><button type="button" id="a-c">Cancel</button><button class="primary" type="submit">Add</button></div></form>`;
    sheet.hidden = false; $('#a-p', sheet).focus();
    const close = () => { sheet.hidden = true; sheet.innerHTML = ''; };
    $('#a-c', sheet).onclick = close;
    $('form', sheet).onsubmit = async (e) => {
      e.preventDefault(); e.submitter.disabled = true;
      try {
        const s = timeOf($('#a-s', sheet)), en = timeOf($('#a-e', sheet));
        if (!s || !en) throw new Error('Enter a start and an end time');
        if (s === en) throw new Error('Start and end are the same time');
        const [start_at, end_at] = stamps(s, en, null);
        await q(sb.from('hours').insert({ restaurant_id: rid, person_id: $('#a-p', sheet).value, work_date: day, start_at, end_at, break_min: 0, source: 'changed' }));
        close(); nav(day, rid, '&at=hours');
      } catch (err) { $('#a-m', sheet).textContent = plainError(err); e.submitter.disabled = false; }
    };
  };
  if ($('#fill')) $('#fill').onclick = async (e) => { if (!okToLeave()) return;
    if (!confirm(trText('Fill {n} people with their rota times? Only shifts that have ended, for people who did not clock in.').replace('{n}', fillable))) return;
    e.target.disabled = true; try { await q(sb.rpc('hours_from_rota', { rid, d: day })); nav(day, rid, '&at=hours'); } catch (err) { fail(err); } finally { e.target.disabled = false; } };
  if ($('#confirm')) $('#confirm').onclick = async (e) => {
    // Typed takings that are not saved yet would be lost when the page reloads after confirming.
    if (closeDirty()) {
      // the takings are on step 1: go there and say why above its Save button
      showStep(1);
      $('#c-msg').textContent = trText('Save the takings first: they are not saved yet.');
      $('#c-msg').scrollIntoView({ behavior: 'smooth', block: 'center' });
      return;
    }
    e.target.disabled = true; $('#h-msg').textContent = '';
    // Check every row first, so nothing is saved when one of them is wrong.
    const todo = [];
    try {
      for (const tr of view.querySelectorAll('tr[data-id]')) {
        if (tr.dataset.own) continue;
        const orig = rows.find((h) => h.id === tr.dataset.id), who = tr.querySelector('.who b').textContent;
        if (tr.dataset.noshow) { if (!orig.confirmed_by) todo.push([who, orig.id, {}]); continue; }
        const s = timeOf(tr.querySelector('.hs')), en = timeOf(tr.querySelector('.he'));
        if (!s || !en) throw new Error(`Enter a start and end for ${who}`);
        if (s === en) throw new Error(`${who}: ${trText('start and end are the same time')}`);
        const brkRaw = tr.querySelector('.hb').value.trim(), brk = brkRaw === '' ? 0 : Number(brkRaw);
        if (!Number.isInteger(brk) || brk < 0) throw new Error(`${who}: the break is in whole minutes, e.g. 30`);
        const [start_at, end_at] = stamps(s, en, orig.start_at);
        if ((tsMs(end_at) - tsMs(start_at)) / 6e4 <= brk) throw new Error(`${who}: the break is longer than the shift`);
        const changed = start_at !== orig.start_at.slice(0, 19) || end_at !== orig.end_at.slice(0, 19) || orig.break_min !== brk;
        if (orig.confirmed_by && !changed) continue;
        if (!changed && orig.edited_by === me.person_id) continue;   // typed by me: waits for someone else
        todo.push([who, orig.id, changed ? { start_at, end_at, break_min: brk } : {}]);
      }
    } catch (err) { $('#h-msg').textContent = plainError(err); e.target.disabled = false; return; }
    if (!todo.length) { $('#h-msg').textContent = trText('Nothing was saved or confirmed. The rows you typed wait for someone else.'); e.target.disabled = false; return; }
    // One request for the whole day, all or nothing (fresh board F: one request per person was slow on mall wifi).
    try {
      const res = todo.length ? await q(sb.rpc('confirm_hours_v2', { rows: todo.map(([, id, patch]) => ({ id, ...patch })) })) : null;
      const wait = res?.waiting || [];
      hoursSaved();
      // fresh board I: hours you typed or moved outside the clock wait for someone else (an owner or group HR when you are the GM)
      sessionStorage.setItem('flash', wait.length
        ? trText('Hours saved. Waiting for someone else to confirm what was typed: {x}').replace('{x}', wait.map((w) => w.person).join(', '))
        : rows.some((h) => h.person_id === me.person_id) ? `Hours for ${dayLabel(day)} confirmed. Your own hours wait for another manager.` : `Hours for ${dayLabel(day)} confirmed.`);
      nav(day);
    } catch (err) { $('#h-msg').textContent = plainError(err); e.target.disabled = false; }
  };
  if (viewOnly) {
    lockView();
    // group HR closing a day missed for more than a week: that form alone is open
    if (late && mayLate) $('#f-close')?.querySelectorAll('input, select, textarea, button').forEach((el) => { el.disabled = false; if (el.matches('[type=submit], .primary')) el.hidden = false; });
  }
}

// ------------------------------------------------------------------ people and access (HR)
const ROLE_LABEL = { staff: 'Staff', supervisor: 'Supervisor', manager: 'Manager', gm: 'GM', area_manager: 'Area manager', group_hr: 'Group HR', ceo: 'CEO', owner: 'Owner' };
const LEVEL_NOTE = { staff: 'own schedule, days off, clock in', supervisor: 'their department\'s rota and hours, signs in with email', manager: 'rota, end of day, requests here', gm: 'plus day-to-day HR and settings here; pay waits for group HR',
  area_manager: 'manager of the restaurants they are given', group_hr: 'HR in every restaurant', ceo: 'group reporting and HR in every restaurant', owner: 'everything' };
const isHrOf = (rid) => me?.acc ? !!me.strong && canAt(rid, 'hr_records', 2) : me?.strong && me.roles.some((r) => ['gm', 'group_hr', 'owner'].includes(r.role) && (r.restaurant_id === null || r.restaurant_id === rid));
const isOwner = () => me?.strong && me.roles.some((r) => r.role === 'owner');

async function showPeople(params) {
  const mine = peopleRestaurants();
  if (!mine.length) { return noAccess(); }
  // Board r19: the picker decides. "All restaurants" lists every one; adding, importing and budgets need one (rid null).
  const sel = params.get('r') || (groupKind() ? localStorage.getItem('hub_r') : currentRestaurant()?.id);
  const rid = mine.find((r) => r.id === sel)?.id || (groupKind() && mine.length > 1 ? null : (mine.find((r) => r.id === me.restaurant_id) || mine[0]).id);
  const shown = rid ? mine.filter((r) => r.id === rid) : mine;
  const rids = shown.map((r) => r.id);
  const [people, depts, pins] = await Promise.all([
    allRows(() => sb.from('people').select('id, restaurant_id, full_name, department_id, email, phone, employment_type, start_date, end_date, hr_pending, job_title').in('restaurant_id', rids).eq('is_system', false).order('full_name').order('id')),
    q(sb.from('departments').select('id, restaurant_id, name, section').in('restaurant_id', rids).order('sort_order')),
    Promise.all(rids.map((r) => q(sb.rpc('pin_status', { rid: r })))).then((x) => x.flat()),
  ]);
  const roles = rids.some((r) => isHrOf(r)) && people.length ? await inChunks(people.map((p) => p.id), (c) => sb.from('role_assignments').select('person_id, role').in('person_id', c).order('id')) : [];
  const showLeft = params.get('left') === '1';
  // From "Settings only you can fill": only the people whose šifra is missing.
  const noSifra = params.get('nosifra') === '1' && !showLeft;
  const sifra = noSifra ? await allRows(() => sb.from('people').select('id, payroll_no, agency').in('restaurant_id', rids).order('id')) : [];
  const lacks = new Set(sifra.filter((x) => !x.agency && !String(x.payroll_no || '').trim()).map((x) => x.id));
  const list = people.filter((p) => showLeft ? p.end_date && p.end_date < today() : (!p.end_date || p.end_date >= today()) && (!noSifra || lacks.has(p.id)));
  const pin = (id) => pins.find((x) => x.person_id === id);
  const rolesOf = (id) => roles.filter((r) => r.person_id === id && r.role !== 'staff').map((r) => ROLE_LABEL[r.role]);
  const doneStarter = async (id, b) => { b.disabled = true; try { await q(sb.from('people').update({ hr_pending: false }).eq('id', id)); render(); } catch (e) { b.disabled = false; b.textContent = plainError(e); } };
  view.className = '';
  const hr = rids.some((r) => isHrOf(r));
  let place = null;
  let budgets = [];
  if (rid && hr) [place, budgets] = await Promise.all([
    q(sb.from('restaurants').select('id, name, latitude, clock_radius_m, clock_anywhere, card_terminals, standard_float').eq('id', rid)).then((r) => r[0] || null).catch(() => null),
    q(sb.from('restaurant_budgets').select('month, sales_budget, labour_target_pct').eq('restaurant_id', rid).gte('month', addDays(today().slice(0, 8) + '01', -62)).order('month')).catch(() => []),
  ]);
  const months = [0, 1, 2, 3].map((k) => { const d = parseYmd(today().slice(0, 8) + '01'); return ymd(new Date(d.getFullYear(), d.getMonth() + k, 1)); });
  const budgetShut = (m) => !isOwner() && m <= monthStart(today());   // board R11: this month is the owner's
  const rName = (id) => mine.find((r) => r.id === id)?.name || '';
  const rq = rid ? `?r=${encodeURIComponent(rid)}` : '';
  view.innerHTML = `<p class="eyebrow">${roleKind() === 'hr' ? 'HR · ' : ''}${rid ? esc(rName(rid)) : trText('All restaurants')}</p>
    <div class="row"><h1 style="margin:0">People</h1>
      ${rid && mine.length > 1 && !pickerCovers(mine.map((r) => r.id)) ? `<div style="min-width:200px"><select id="p-r">${mine.map((r) => `<option value="${r.id}" ${r.id === rid ? 'selected' : ''}>${esc(r.name)}</option>`).join('')}</select></div>` : ''}
      <span class="spacer"></span>${rid ? `${isHrOf(rid) ? '<button id="imp">Import from a spreadsheet</button><button id="slips">Print PIN slips</button>' : ''}<button class="primary" id="add">Add a person</button>` : ''}</div>
    ${rid ? '' : `<p class="muted">${trText('Pick one restaurant at the top to add a person, import a list or print PIN slips.')}</p>`}
    ${hrRestaurants().length ? `<div class="row peoplelinks noprint"><a class="btn" href="#/hr/checks${rq}">${trText('Contracts and checks')}</a><a class="btn" href="#/hr/leave${rq}">${trText('Leave and absence')}</a><a class="btn" href="#/hr/forms${rq}">${trText('Manager feedback')}</a>${canSurvey() ? `<a class="btn" href="#/hr/surveys">${trText('Staff surveys')}</a>` : ''}<span class="spacer"></span>${exportsBtn(rid || 'all')}</div>` : ''}
    <div class="row" style="margin:16px 0"><input id="find" type="search" aria-label="Search people by name" placeholder="Search by name" style="max-width:320px"><span class="spacer"></span>
      <button class="link" id="left">${showLeft ? 'Show current team' : 'Show people who left'}</button></div>
    ${noSifra ? `<div class="notice">${trText('Only people without a payroll number (šifra) are shown.')} <a href="#/people${rq}">${trText('Show everyone')}</a></div>` : ''}
    ${(() => { const waiting = list.filter((p) => p.hr_pending); const canDo = me.strong && (me.is_group_hr || isOwner());
      return waiting.length ? `<section class="card" style="margin:0 0 16px"><h2 style="margin-top:0">${trText('New starters waiting for HR')} <span class="muted" style="font-weight:300">${waiting.length}</span></h2>
        <p class="muted" style="margin-top:-8px">${trText('Added by the GM. Complete the contract, CROSO and pay, then mark them done.')}</p>
        <div class="list">${waiting.map((p) => `<div class="card item"><div class="t"><a href="#/person?id=${p.id}"><b data-raw>${esc(p.full_name)}</b></a><span class="muted">${esc(p.job_title || '')}${p.start_date ? ' · ' + trText('first day') + ' ' + dayLabel(p.start_date) : ''}</span></div>
          ${canDo ? `<button class="link" data-done="${p.id}">${trText('Done')}</button>` : `<span class="pill pending">${trText('Waiting for HR')}</span>`}</div>`).join('')}</div></section>` : ''; })()}
    <p class="muted">${list.length} people. Staff sign in with their name and a PIN; managers with email, password and a 2-step code. Only problems are flagged.</p>
    ${shown.flatMap((r) => depts.filter((d) => d.restaurant_id === r.id || !d.restaurant_id).concat([{ id: null, name: 'No department' }]).map((d) => ({ ...d, r }))).map((d) => {
      const ps = list.filter((p) => (p.department_id || null) === d.id && (!p.restaurant_id || p.restaurant_id === d.r.id));
      return ps.length ? `<section class="dept"><h2>${rid ? '' : `<span data-raw>${esc(d.r.name)}</span> · `}<span${d.id ? ' data-raw' : ''}>${esc(d.name)}</span> <span class="muted" style="font-weight:300">${ps.length}</span></h2><div class="list">${ps.map((p) => {
        const pi = pin(p.id), rl = rolesOf(p.id);
        return `<a class="card item person" href="#/person?id=${p.id}" data-name="${esc(fold(p.full_name))}" style="text-decoration:none">
          <div class="t"><b>${esc(p.full_name)}</b><span class="muted">${p.employment_type === 'casual' ? 'Casual' : ''}${p.start_date ? `${p.employment_type === 'casual' ? ', since' : 'Since'} ` + parseYmd(p.start_date).toLocaleDateString('en-GB', { month: 'short', year: 'numeric' }) : ''}</span></div>
          ${rl.map((r) => `<span class="pill">${r}</span>`).join('')}
          ${rl.length ? '' : pi?.locked ? '<span class="pill declined">PIN locked</span>' : pi?.has_pin || !hr ? '' : '<span class="pill pending">No PIN</span>'}<span class="chev">›</span></a>`;
      }).join('')}</div></section>` : '';
    }).join('')}
    <p class="muted" id="nomatch" hidden></p>
    <section id="elsewhere" hidden></section>
    ${!rid && hr ? `<h2>${trText('Budgets')}</h2><p class="muted">${trText('Budgets are set for one restaurant. Pick one.')}</p><div class="row">${shown.filter((r) => r.kind !== 'head_office').map((r) => `<a class="btn" href="#/people?r=${r.id}&budget=1" data-raw>${esc(r.name)}</a>`).join('')}</div>` : ''}
    ${hr && place ? `<h2>${trText('Budgets')}</h2><p class="muted">Clock-in location, card terminals and the float are set by the GM in <a href="#/settings">Settings</a> at restaurant level.</p>
      <details class="card fold" id="bud" ${params.get('budget') === '1' ? 'open' : ''}><summary>Budget and labour target <span class="muted">${budgets.some((b) => b.month === months[0]) ? 'This month set' : 'This month not set'}</span></summary>
        <p class="muted">Monthly sales budget without VAT, and the labour target for the month. The control centre and the rota compare against them. Leave the target empty to use the group's ${LABOUR_TARGET}%.</p>
        ${isOwner() ? '' : `<p class="muted">${trText('Only an owner can change this month. Owners are told when you change a later month.')}</p>`}
        <div class="grid-wrap"><table class="board"><thead><tr><th>Month</th><th class="n">Sales budget, RSD</th><th class="n">Labour target %</th></tr></thead><tbody>
        ${months.map((m) => { const b = budgets.find((x) => x.month === m); return `<tr data-m="${m}"><td>${parseYmd(m).toLocaleDateString('en-GB', { month: 'long', year: 'numeric' })}</td>
          <td class="n"><input class="bs" inputmode="decimal" aria-label="Sales budget" ${budgetShut(m) ? 'disabled' : ''} value="${b?.sales_budget != null ? Math.round(b.sales_budget) : ''}"></td>
          <td class="n"><input class="bt" inputmode="decimal" aria-label="Labour target" ${budgetShut(m) ? 'disabled' : ''} value="${b?.labour_target_pct ?? ''}" style="max-width:90px"></td></tr>`; }).join('')}</tbody></table></div>
        <div class="row" style="margin-top:12px"><button id="b-save">Save budgets</button></div><p class="error" id="b-msg" role="alert"></p></details>` : ''}`;
  if ($('#b-save')) $('#b-save').onclick = async (e) => {
    e.target.disabled = true; $('#b-msg').textContent = '';
    try {
      const up = [], del = [];
      for (const tr of view.querySelectorAll('tr[data-m]')) {
        if (budgetShut(tr.dataset.m)) continue;
        const bs = tr.querySelector('.bs').value.trim(), bt = tr.querySelector('.bt').value.trim().replace(',', '.');
        const sales = bs ? parseMoney(bs) : null, tgt = bt ? Number(bt) : null;
        if ((bs && !(sales >= 0)) || (bt && !(tgt > 0 && tgt < 100))) throw new Error(`Check the figures for ${tr.cells[0].textContent}`);
        if (sales == null && tgt == null) del.push(tr.dataset.m); else up.push({ restaurant_id: rid, month: tr.dataset.m, sales_budget: sales, labour_target_pct: tgt });
      }
      if (up.length) await q(sb.from('restaurant_budgets').upsert(up));
      if (del.length) await q(sb.from('restaurant_budgets').delete().eq('restaurant_id', rid).in('month', del));
      sessionStorage.setItem('flash', 'Budgets saved.'); render();
    } catch (err) { $('#b-msg').textContent = plainError(err); e.target.disabled = false; }
  };
  if (params.get('budget') === '1') setTimeout(() => $('#bud')?.scrollIntoView({ block: 'start' }), 0);
  if ($('#p-r')) $('#p-r').onchange = (e) => go(`#/people?r=${e.target.value}`);
  $('#left').onclick = () => go(`#/people${rq}${showLeft ? '' : `${rq ? '&' : '?'}left=1`}`);
  view.querySelectorAll('[data-done]').forEach((b) => { b.onclick = () => doneStarter(b.dataset.done, b); });
  if ($('#add')) $('#add').onclick = () => go(`#/person?new=1&r=${rid}`);
  if ($('#imp')) $('#imp').onclick = () => importPeople(rid, depts, people);
  if ($('#slips')) $('#slips').onclick = () => pinSlips(rid, people.filter((p) => (!p.end_date || p.end_date >= today()) && !rolesOf(p.id).length && !pin(p.id)?.has_pin));
  // Someone in another restaurant you manage: searched too, loaded once on the first search.
  let others = null;
  const loadOthers = async () => {
    if (others || !rid || mine.length < 2) return others || [];
    const ids = mine.filter((r) => r.id !== rid).map((r) => r.id), out = [];
    for (let from = 0; ; from += 1000) {
      const page = await q(sb.from('people').select('id, full_name, restaurant_id, end_date').in('restaurant_id', ids).order('full_name').range(from, from + 999));
      out.push(...page); if (page.length < 1000) break;
    }
    others = out.map((p) => ({ ...p, key: fold(p.full_name) }));
    return others;
  };
  const showElsewhere = async (words) => {
    const box = $('#elsewhere');
    if (!words.length || !rid || mine.length < 2) { box.hidden = true; return 0; }
    const list = (await loadOthers()).filter((p) => words.every((w) => p.key.includes(w)) && (showLeft ? p.end_date && p.end_date < today() : !p.end_date || p.end_date >= today())).slice(0, 30);
    box.hidden = !list.length;
    box.innerHTML = list.length ? `<h2>In your other restaurants</h2><div class="list">${list.map((p) => `<a class="card item" href="#/person?id=${p.id}" style="text-decoration:none"><div class="t"><b>${esc(p.full_name)}</b><span class="muted">${esc(mine.find((r) => r.id === p.restaurant_id)?.name || '')}</span></div><span class="chev">›</span></a>`).join('')}</div>` : '';
    return list.length;
  };
  $('#find').oninput = async (e) => {
    const words = fold(e.target.value).split(' ').filter(Boolean);
    let n = 0;
    view.querySelectorAll('.person').forEach((a) => { a.hidden = !words.every((w) => a.dataset.name.includes(w)); if (!a.hidden) n++; });
    view.querySelectorAll('section.dept').forEach((sec) => { sec.hidden = !sec.querySelector('.person:not([hidden])'); });
    const nm = $('#nomatch');
    try { n += await showElsewhere(words); } catch (err) { console.error(err); }
    nm.hidden = n > 0;
    nm.innerHTML = n ? '' : `Nobody called "${esc(e.target.value.trim())}"${showLeft ? '.' : ` here. <button class="link" id="nm-left">Search people who left</button>`}`;
    if ($('#nm-left')) $('#nm-left').onclick = () => go(`#/people${rq}${rq ? '&' : '?'}left=1`);
  };
}

// ------------------------------------------------------------------ people: import from a spreadsheet, and PIN slips
const newPin = () => { let v; do { v = String(100000 + (crypto.getRandomValues(new Uint32Array(1))[0] % 900000)); }
  while (/^(\d)\1+$/.test(v) || /^(\d\d)\1\1$/.test(v) || /^(\d\d\d)\1$/.test(v) || '0123456789012'.includes(v) || '9876543210987'.includes(v)); return v; };
function parseCsv(text) {
  const lines = text.replace(/^\uFEFF/, '').split(/\r?\n/).filter((l) => l.trim());
  if (!lines.length) return [];
  const sep = (lines[0].match(/;/g) || []).length > (lines[0].match(/,/g) || []).length ? ';' : lines[0].includes('\t') ? '\t' : ',';
  const cells = (l) => { const out = []; let cur = '', qt = false;
    for (let i = 0; i < l.length; i++) { const c = l[i];
      if (qt) { if (c === '"' && l[i + 1] === '"') { cur += '"'; i++; } else if (c === '"') qt = false; else cur += c; }
      else if (c === '"') qt = true; else if (c === sep) { out.push(cur.trim()); cur = ''; } else cur += c; }
    out.push(cur.trim()); return out; };
  return lines.map(cells);
}
const CONTRACT_WORDS = { permanent: 'indefinite', indefinite: 'indefinite', neodredjeno: 'indefinite', 'fixed term': 'fixed_term', odredjeno: 'fixed_term', 'part time': 'part_time',
  temporary: 'temporary', seasonal: 'temporary', casual: 'temporary', povremeni: 'temporary', student: 'student', 'second job': 'supplementary', dopunski: 'supplementary' };
// Only real dates: 2027-03-01 or 1.3.2027 (day first). Slashes are refused: 3/1/2027 could be either way round.
function readDate(v) {
  v = String(v || '').trim();
  if (!v) return null;
  let y, mo, d, m = v.match(/^(\d{4})-(\d{1,2})-(\d{1,2})$/);
  if (m) [, y, mo, d] = m;
  else if ((m = v.match(/^(\d{1,2})\.\s?(\d{1,2})\.\s?(\d{4})\.?$/))) [, d, mo, y] = m;
  else return undefined;
  const dt = new Date(Date.UTC(+y, +mo - 1, +d));
  if (dt.getUTCFullYear() !== +y || dt.getUTCMonth() !== +mo - 1 || dt.getUTCDate() !== +d) return undefined;
  return `${y}-${String(mo).padStart(2, '0')}-${String(d).padStart(2, '0')}`;
}
// The same name rule as the database (app.norm_name): Cyrillic to Latin, no accents, word order ignored.
const CYR = { а: 'a', б: 'b', в: 'v', г: 'g', д: 'd', ђ: 'dj', е: 'e', ж: 'z', з: 'z', и: 'i', ј: 'j', к: 'k', л: 'l', љ: 'lj', м: 'm', н: 'n', њ: 'nj', о: 'o', п: 'p', р: 'r', с: 's', т: 't', ћ: 'c', у: 'u', ф: 'f', х: 'h', ц: 'c', ч: 'c', џ: 'dz', ш: 's' };
const normName = (t) => String(t || '').toLowerCase().replace(/đ/g, 'dj').replace(/[а-шђјљњћџ]/g, (c) => CYR[c] ?? c)
  .normalize('NFD').replace(/\p{M}/gu, '').replace(/[^a-z ]+/g, ' ').split(/\s+/).filter(Boolean).sort().join(' ');
// Amounts as people type them in Serbia or abroad: 1.200 / 1,200 / 1.234,50 / 1 200.
function readRate(v) {
  const t = String(v || '').replace(/[^\d,.\s]/g, '').trim();
  if (!t) return null;
  const n = parseMoney(t);
  return Number.isFinite(n) ? n : NaN;
}
function importPeople(rid, depts, existing) {
  sheet.innerHTML = `<form class="card wide" role="dialog" aria-modal="true" aria-label="Import people"><h2 style="margin-top:0">Import from a spreadsheet</h2>
    <p class="muted" style="margin-top:0">Save the sheet as CSV with these columns, in this order, with a heading row: <b>name, department, start date, contract, email, hourly rate, position, date of birth</b>. Only the name is needed (a date of birth is needed before the person can go on the rota). Dates as 1.3.2027 or 2027-03-01. Contract: permanent, fixed term, part time, temporary, student or second job.</p>
    <input type="file" id="im-f" accept=".csv,text/csv,text/plain">
    <div id="im-prev"></div><p class="error" id="im-m" role="alert"></p>
    <div class="row end" style="margin-top:12px"><button type="button" id="im-c">Close</button><button class="primary" type="submit" id="im-go" disabled>Import</button></div></form>`;
  sheet.hidden = false; $('#im-f', sheet).focus();
  const close = () => { sheet.hidden = true; sheet.innerHTML = ''; };
  $('#im-c', sheet).onclick = close;
  let rows = [];
  // Only current staff count: a rehire may share a name with someone who left.
  const have = new Set(existing.filter((p) => !p.end_date || p.end_date >= today()).map((p) => normName(p.full_name)));
  $('#im-f', sheet).onchange = async (e) => {
    const file = e.target.files[0]; if (!file) return;
    const grid = parseCsv(await file.text());
    // A heading row has heading words in several columns, not just a name containing "ime".
    const isHead = (r) => r && r.filter((c) => /^(name|full name|ime|ime i prezime|department|odeljenje|start|start date|contract|ugovor|email|e-mail|imejl|rate|hourly rate|satnica)$/i.test(String(c || '').trim())).length >= 1
      && /^(name|full name|ime|ime i prezime)$/i.test(String(r[0] || '').trim());
    const body = grid.length && isHead(grid[0]) ? grid.slice(1) : grid;
    const seen = new Set();
    rows = body.slice(0, 500).map(([name, dept, start, contract, email, rate, position, born]) => {
      const r = { full_name: (name || '').replace(/\s+/g, ' ').trim(), problems: [] };
      if (!r.full_name) r.problems.push('No name');
      else if (have.has(normName(r.full_name)) || seen.has(normName(r.full_name))) r.problems.push('Already on the list');
      seen.add(normName(r.full_name));
      const d = dept ? depts.find((x) => fold(x.name) === fold(dept)) : null;
      if (dept && !d) r.problems.push(`No department "${dept}"`);
      r.department_id = d?.id || null;
      r.start_date = readDate(start); if (r.start_date === undefined) { r.problems.push(`Date "${start}"?`); r.start_date = null; }
      r.contract_type = contract ? CONTRACT_WORDS[fold(contract)] : 'indefinite'; if (!r.contract_type) { r.problems.push(`Contract "${contract}"?`); r.contract_type = 'indefinite'; }
      r.job_title = (position || '').trim().slice(0, 60) || null;
      r.date_of_birth = readDate(born); if (r.date_of_birth === undefined || r.date_of_birth > today()) { r.problems.push(`Date "${born}"?`); r.date_of_birth = null; }
      r.email = (email || '').trim() || null; if (r.email && !/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(r.email)) r.problems.push('Email?');
      r.rate = readRate(rate); if (rate && !(r.rate > 0)) { r.problems.push('Rate?'); r.rate = null; }
      else if (r.rate != null && r.rate < 100) r.problems.push(`Rate ${r.rate} RSD an hour?`);
      return r;
    });
    const ok = rows.filter((r) => !r.problems.length);
    $('#im-prev', sheet).innerHTML = `<p><b>${rows.length - ok.length ? trText('{n} ready to import, {n} with problems (left out).').replace('{n}', ok.length).replace('{n}', rows.length - ok.length) : trText('{n} ready to import.').replace('{n}', ok.length)}</b></p>
      <div class="grid-wrap" style="max-height:320px;overflow:auto"><table class="board"><thead><tr><th>Name</th><th>Check</th><th>Department</th><th>Start</th><th>Contract</th><th class="n">Rate</th></tr></thead><tbody>
      ${rows.map((r) => `<tr><td data-raw>${esc(r.full_name)}</td><td class="${r.problems.length ? 'warn' : ''}">${esc(r.problems.join(', ')) || 'OK'}</td><td>${esc(depts.find((x) => x.id === r.department_id)?.name || '')}</td><td>${r.start_date ? dayLabel(r.start_date) : ''}</td>
        <td>${CONTRACT_LABEL[r.contract_type]}</td><td class="n">${r.rate ? r.rate.toLocaleString('en-GB', { maximumFractionDigits: 2 }) : ''}</td></tr>`).join('')}</tbody></table></div>`;
    $('#im-go', sheet).disabled = !ok.length;
  };
  $('form', sheet).onsubmit = async (e) => {
    e.preventDefault(); const go1 = $('#im-go', sheet); go1.disabled = true;
    const ok = rows.filter((r) => !r.problems.length); let done = 0;
    try {
      for (const r of ok) {
        const [made] = await q(sb.from('people').insert({ restaurant_id: rid, full_name: r.full_name, department_id: r.department_id, start_date: r.start_date, email: r.email, ...(r.date_of_birth ? { date_of_birth: r.date_of_birth } : {}),
          contract_type: r.contract_type, job_title: r.job_title, employment_type: ['temporary', 'student', 'supplementary'].includes(r.contract_type) ? 'casual' : 'employee' }).select('id'));
        await q(sb.from('role_assignments').insert({ person_id: made.id, role: 'staff', restaurant_id: rid }));
        if (r.rate) await q(sb.from('pay_rates').insert({ restaurant_id: rid, person_id: made.id, effective_from: r.start_date || today(), hourly_rate: r.rate }));
        done++; go1.textContent = `Importing ${done} of ${ok.length}…`;
      }
      close(); sessionStorage.setItem('flash', `${done} people imported. Next: Print PIN slips so they can sign in.`); render();
    } catch (err) {
      // Drop the rows already saved, so pressing Import again carries on from the one that stopped.
      const saved = ok.slice(0, done);
      saved.forEach((r) => have.add(normName(r.full_name)));
      rows = rows.filter((r) => !saved.includes(r));
      $('#im-m', sheet).textContent = `${done} imported, then stopped at ${ok[done]?.full_name}: ${plainError(err)}`; go1.textContent = 'Import the rest'; go1.disabled = false;
      if (done) $('#im-c', sheet).onclick = () => { close(); render(); };
    }
  };
}
async function pinSlips(rid, people) {
  const place = me.restaurants.find((r) => r.id === rid)?.name || '';
  sheet.innerHTML = `<form class="card" role="dialog" aria-modal="true" aria-label="PIN slips"><h2 style="margin-top:0">Print PIN slips</h2>
    ${people.length ? `<p>New PINs for the <b>${people.length}</b> staff who have none yet. Each slip shows the name and PIN once: print it, cut it, and hand each slip over in person.</p>
    <div class="list" style="max-height:220px;overflow:auto">${people.map((p) => `<label class="check"><input type="checkbox" value="${p.id}" checked> ${esc(p.full_name)}</label>`).join('')}</div>`
    : '<p>Everyone already has a PIN. To give someone a new one, open their page and use Reset PIN.</p>'}
    <p class="error" id="ps-m" role="alert"></p>
    <div class="row end" style="margin-top:12px"><button type="button" id="ps-c">Close</button>${people.length ? '<button class="primary" type="submit">Make PINs and print</button>' : ''}</div></form>`;
  sheet.hidden = false;
  const close = () => { sheet.hidden = true; sheet.innerHTML = ''; };
  $('#ps-c', sheet).onclick = close;
  $('form', sheet).onsubmit = async (e) => {
    e.preventDefault(); e.submitter.disabled = true;
    const ids = [...sheet.querySelectorAll('input[type=checkbox]:checked')].map((x) => x.value);
    const slips = [], failed = [];
    for (const id of ids) {
      const name = people.find((p) => p.id === id).full_name;
      try { const v = newPin(); await q(sb.rpc('set_pin', { pid: id, pin: v })); slips.push([name, v]); }
      catch (err) { failed.push([name, plainError(err)]); }
      e.submitter.textContent = `PIN ${slips.length + failed.length} of ${ids.length}…`;
    }
    if (!slips.length) { $('#ps-m', sheet).innerHTML = failed.map(([n, m]) => `<span>No PIN made for ${esc(n)}: ${esc(m)}</span>`).join('<br>'); e.submitter.disabled = false; return; }
    close();
    const addr = location.origin + location.pathname;
    view.className = 'narrowpage';
    view.innerHTML = `<div class="row noprint"><p class="muted" style="margin:0">These PINs are shown only now. Print them before leaving this page.</p><span class="spacer"></span><button id="ps-back">Done</button><button class="primary" id="ps-print">Print</button></div>
      ${failed.length ? `<p class="error noprint">${failed.map(([n, m]) => `No PIN made for ${esc(n)}: ${esc(m)}`).join('<br>')}</p>` : ''}
      <div class="slips">${slips.map(([n, v]) => `<div class="slip"><b>${esc(n)}</b><span>${esc(place)}</span><span class="pinv">${v}</span>
        <span class="muted">${esc(trText('Sign in at {x}: choose Staff, type your name and this PIN. Keep it to yourself.').replace('{x}', addr.replace(/^https?:\/\//, '')))}</span></div>`).join('')}</div>`;
    $('#ps-print').onclick = () => window.print();
    $('#ps-back').onclick = () => { view.innerHTML = ''; render(); };
  };
}

const CONTRACT_LABEL = { indefinite: 'Permanent', fixed_term: 'Fixed term', part_time: 'Part time', temporary: 'Temporary or seasonal',
  student: 'Student (cooperative)', supplementary: 'Second job' };
const PAY_KIND = { advance: 'Advance', loan: 'Loan', deduction: 'Disciplinary deduction', bonus: 'Bonus', fine: 'Fine', settlement: 'Settlement', rate_change: 'Rate change',
  allowance: 'Allowance (meal, transport, other)', severance: 'Severance', unused_leave: 'Pay for unused leave' };
const CHECKS = {
  start: [['contract_signed', 'Contract signed', 'Before the first shift'], ['croso_registered', 'Registered with CROSO', 'At the latest the day before the first shift'],
    ['safety_training', 'Safety at work training', ''], ['health_check', 'Health certificate (sanitarna knjižica)', 'Food staff, renewed every 6 months']],
  leave: [['croso_deregistered', 'Deregistered with CROSO', 'Within 3 days of the last day'], ['final_pay', 'Final pay done', 'Within 30 days'],
    ['unused_leave_paid', 'Unused leave paid out', ''], ['equipment_returned', 'Uniform, keys and equipment back', '']],
  // Dated checks that are not needed by everyone: listed, never counted as missing (HR phase 2).
  more: [['work_permit', 'Work or residence permit', 'Foreign workers only: Today warns 60 days before it runs out'],
    ['hygiene_minimum', 'Hygiene minimum (higijenski minimum)', 'Kitchen and bar staff']],
  minor: [['parental_consent', 'Written consent of a parent or guardian', 'Under 18 (Art. 25)'], ['medical_fitness', 'Medical fitness finding for this work', 'Under 18, before starting (Art. 25)']],
};
const EXPIRY_CHECKS = ['health_check', 'work_permit', 'hygiene_minimum'];
const HR_ONLY_CHECKS = ['croso_registered', 'croso_deregistered', 'final_pay', 'unused_leave_paid', 'parental_consent', 'medical_fitness'];
// Work permit dates stop work when they run out: only group HR records them (fresh board K).
const GROUP_HR_CHECKS = ['work_permit'];
const WEEKDAY_SHORT = [[1, 'Mon'], [2, 'Tue'], [3, 'Wed'], [4, 'Thu'], [5, 'Fri'], [6, 'Sat'], [7, 'Sun']];
const plusMonths = (s, k) => { const d = parseYmd(s); const t = new Date(d.getFullYear(), d.getMonth() + k, d.getDate()); return ymd(t); };
const isMinor = (dob) => !!dob && plusMonths(dob, 18 * 12) > today();

async function showPerson(params) {
  const isNew = params.get('new') === '1';
  // Only a restaurant this manager runs: a value typed into the link is never put on the page.
  const mineIds = peopleRestaurants().map((r) => r.id);
  let p = { restaurant_id: mineIds.includes(params.get('r')) ? params.get('r') : (mineIds.includes(me.restaurant_id) ? me.restaurant_id : mineIds[0]), employment_type: 'employee' };
  if (!isNew) {
    const rows = await q(sb.from('people').select('*').eq('id', params.get('id')));
    if (!rows.length) { return gonePage('This person is not on the list', 'They may have been removed, or the link is mistyped.', hrRestaurants().length ? ['#/people', 'People'] : ['#/staff', 'Team']); }
    p = rows[0];
  }
  const rid = p.restaurant_id;
  if (!rid || !(isManagerOf(rid) || isHrOf(rid))) { return noAccess(); }
  const hr = isHrOf(rid);
  const ho = isHeadOffice(rid);   // head office: name, position, contact and dates only
  const yr = Number(today().slice(0, 4));
  const [depts, roles, pins, rates, checks, items, carry, left, companies, gset] = await Promise.all([
    q(sb.from('departments').select('id, name').eq('restaurant_id', rid).order('sort_order')),
    !isNew && hr ? q(sb.from('role_assignments').select('id, role, restaurant_id, valid_from, valid_until').eq('person_id', p.id)) : Promise.resolve([]),
    !isNew ? q(sb.rpc('pin_status', { rid })) : Promise.resolve([]),
    !isNew && hr ? q(sb.from('pay_rates').select('*').eq('person_id', p.id).order('effective_from', { ascending: false })) : Promise.resolve([]),
    !isNew ? q(sb.from('person_checks').select('item, done_on, expires_on, note').eq('person_id', p.id)).catch(() => []) : Promise.resolve([]),
    !isNew && hr ? q(sb.from('pay_changes').select('id, kind, amount, effective_date, note, status, requested_by, decision_ref, consent, monthly_installment, created_at')
      .eq('person_id', p.id).neq('kind', 'rate_change').order('effective_date', { ascending: false }).limit(20)).catch(() => []) : Promise.resolve([]),
    !isNew && hr ? q(sb.from('leave_balances').select('year, carry_days').eq('person_id', p.id).eq('year', yr)).catch(() => []) : Promise.resolve([]),
    !isNew ? q(sb.rpc('leave_left', { pid: p.id, yr })).catch(() => null) : Promise.resolve(null),
    hr ? q(sb.from('companies').select('id, name, pib').order('name')).catch(() => []) : Promise.resolve([]),
    q(sb.from('group_settings').select('starter_checks_from')).catch(() => []),
  ]);
  const pin = pins.find((x) => x.person_id === p.id);
  const groupHr = !!me.is_group_hr || isOwner();
  // Decision 13: a new starter works only once the contract is signed and CROSO is done (or HR allowed it with a reason).
  const checksFrom = gset[0]?.starter_checks_from || '2026-12-01';
  const missingStart = !isNew && !ho && p.start_date && p.start_date >= checksFrom && !p.start_override
    ? [['contract_signed', 'Contract not signed'], ['croso_registered', 'CROSO registration not done']].filter(([k]) => !checks.some((c) => c.item === k && c.done_on)).map(([, t]) => t) : [];
  const elsewhere = roles.filter((r) => r.restaurant_id && r.restaurant_id !== rid);
  // Someone who already signs in gets a new PIN from HR only (a manager-set PIN would let them see that person's data).
  const canPin = hr || !p.user_id;
  // Fixed-term work is limited to 24 months in total (Art. 37).
  const over24 = lawOn('fixed') && p.contract_type === 'fixed_term' && p.start_date && p.contract_end && p.contract_end > plusMonths(p.start_date, 24);
  const leaving = !!p.end_date;
  const listItems = [...CHECKS.start, ...(isMinor(p.date_of_birth) ? CHECKS.minor : []), ...(leaving ? CHECKS.leave : [])];
  const extraItems = CHECKS.more;
  const hrOnly = !hr && !isNew ? 'disabled' : '';
  const chk = (k) => checks.find((c) => c.item === k);
  const doneCount = listItems.filter(([k]) => chk(k)?.done_on).length;
  const above = roles.filter((r) => r.role !== 'staff' && (!r.valid_until || r.valid_until >= today()));
  const rate = rates.filter((r) => (r.status || 'approved') === 'approved').find((r) => r.effective_from <= today()) || rates.filter((r) => (r.status || 'approved') === 'approved').slice(-1)[0];
  const nextRate = rates.filter((r) => (r.status || 'approved') === 'approved').find((r) => r.effective_from > today());
  const ORDER = ['staff', 'supervisor', 'manager', 'gm', 'area_manager', 'group_hr', 'ceo', 'owner'];
  const myRank = Math.max(-1, ...me.roles.filter((r) => r.restaurant_id === null || r.restaurant_id === rid).map((r) => ORDER.indexOf(r.role)));
  // Decision 3: access levels are given by group HR (and the CEO or an owner), not by the GM.
  // Fixed levels (simplify decision 1): Team, Manager, GM, Group HR, Owner. Supervisor is now a "shift lead" tick; CEO counts as owner.
  const grantable = isOwner() ? ['manager', 'gm', 'group_hr', 'owner'] : groupHr ? ['manager', 'gm'].filter((r) => ORDER.indexOf(r) < myRank) : [];
  const isGmHere = myRank >= ORDER.indexOf('gm');
  const acting = roles.find((r) => r.role === 'manager' && r.restaurant_id === rid && r.valid_until);
  const topRole = above.filter((r) => r.restaurant_id === null || r.restaurant_id === rid).map((r) => r.role).sort((a, b) => ORDER.indexOf(b) - ORDER.indexOf(a))[0] || 'staff';
  const restName = (id) => (me.restaurants || []).find((r) => r.id === id)?.name || 'another restaurant';
  const ratePending = rates.filter((r) => r.status === 'pending');
  const approvedRates = rates.filter((r) => (r.status || 'approved') === 'approved');
  const locked = (topRole !== 'staff' && !grantable.includes(topRole)) || (!isOwner() && p.id === me.person_id);
  const photo = !isNew && p.photo_path ? await photoUrl(p.photo_path) : null;
  view.className = 'narrowpage';
  const backTo = roleKind() !== 'mgr' && hrRestaurants().some((r) => r.id === rid) ? `#/people?r=${esc(rid)}` : '#/staff';
  view.innerHTML = `<p class="eyebrow"><a href="${backTo}">${backTo === '#/staff' ? 'Team' : 'People'}</a></p>
    <h1 class="withphoto">${photo ? `<img class="avatar" src="${esc(photo)}" alt="">` : ''}${isNew ? 'Add a person' : esc(p.full_name)}</h1>
    <form id="f-p" class="card">
      <label for="pn">Full name</label><input id="pn" required value="${esc(p.full_name || '')}">
      <p class="muted" style="font-size:13px;margin:4px 0 0">Staff type this name to sign in, so write it as they will.</p>
      <label for="pj">Position</label><input id="pj" list="pj-l" maxlength="60" value="${esc(p.job_title || '')}" placeholder="e.g. Waiter, Chef de partie">${positionList('pj-l')}
      <label for="pg">Wording in Serbian letters</label><select id="pg"><option value="">Not set: Zaposleni/a</option><option value="m"${p.gender === 'm' ? ' selected' : ''}>Man: Zaposleni</option><option value="f"${p.gender === 'f' ? ' selected' : ''}>Woman: Zaposlena</option></select>
      <div class="two"><div><label for="pd">Department</label><select id="pd"><option value="">None</option>${depts.map((d) => `<option value="${d.id}" ${d.id === p.department_id ? 'selected' : ''}>${esc(d.name)}</option>`).join('')}</select></div>
        <div ${ho ? 'hidden' : ''}><label for="pt">Contract</label><select ${hrOnly} id="pt">${Object.entries(CONTRACT_LABEL).map(([k, v]) => `<option value="${k}" ${k === (p.contract_type || (p.employment_type === 'casual' ? 'temporary' : 'indefinite')) ? 'selected' : ''}>${v}</option>`).join('')}</select></div></div>
      ${hr && !ho ? `<label for="pemp">Employer</label><select ${hrOnly} id="pemp">${companies.length && !p.employer_id ? `<option value="" selected>${trText('Choose employer')}</option>` : ''}${companies.map((c) => `<option value="${c.id}" ${c.id === p.employer_id ? 'selected' : ''}>${esc(c.name)}${c.pib ? ' · PIB ' + esc(c.pib) : ''}</option>`).join('')}${companies.length ? '' : '<option value="">The restaurant\'s company</option>'}</select>` : ''}
      <div class="two"><div ${ho ? 'hidden' : ''}><label for="pce">Contract ends</label><input ${hrOnly} id="pce" type="date" value="${p.contract_end || ''}"></div>
        <div ${ho ? 'hidden' : ''}><label for="ppe">Probation ends</label><input ${hrOnly} id="ppe" type="date" value="${p.probation_end || ''}"></div></div>
      <div class="two"><div ${ho ? 'hidden' : ''}><label for="pwh">Contracted hours a week</label><input ${hrOnly} id="pwh" type="number" inputmode="decimal" min="1" max="40" step="0.5" placeholder="40 (full time)" value="${p.week_hours ?? ''}"></div><div ${ho || isNew ? 'hidden' : ''}><label for="pwf">Hours and working days change from</label><input ${hrOnly} id="pwf" type="date" value="${today()}"></div></div>
      ${!isNew && !ho ? `<p class="muted" style="font-size:13px;margin:4px 0 0">${trText('A change of contract hours or working days counts from this date. Days before it keep the old terms, so closed months do not change.')}</p>` : ''}
      ${over24 ? '<div class="notice" role="status">This fixed-term contract runs past 24 months from the start date. Over 24 months it usually becomes permanent (Art. 37): check with HR or the lawyer.</div>' : ''}
      <div class="two"><div ${ho ? 'hidden' : ''}><label for="pdob">Date of birth</label><input ${hrOnly} id="pdob" type="date" value="${p.date_of_birth || ''}"></div>
        <div ${ho ? 'hidden' : ''}><label for="pnn">No nights or overtime until</label><input ${hrOnly} id="pnn" type="date" value="${p.no_nights_until || ''}"></div></div>
      <p class="muted" style="font-size:13px;margin:4px 0 0">Date of birth flags under-18s on the rota. "No nights or overtime" is for pregnancy or a doctor's advice: the rota warns until that day.</p>
      <div class="two"><div><label for="pe">Email</label><input id="pe" type="email" value="${esc(p.email || '')}"></div>
        <div><label for="pp">Phone</label><input id="pp" type="tel" value="${esc(p.phone || '')}"></div></div>
      <div class="two"><div><label for="ps">Start date</label><input ${hrOnly} id="ps" type="date" value="${p.start_date || ''}"></div>
        <div ${ho ? 'hidden' : ''}><label for="pl">Leave days a year</label><input ${hrOnly} id="pl" type="number" inputmode="decimal" min="0" step="0.5" placeholder="Legal minimum" value="${p.annual_leave_days ?? ''}"></div></div>
      <fieldset class="wdays" ${ho ? 'hidden' : ''}><legend>Usual working days</legend>${WEEKDAY_SHORT.map(([n, l]) => `<label class="check"><input type="checkbox" name="wd" value="${n}" ${hrOnly} ${(p.work_days || [1, 2, 3, 4, 5]).includes(n) ? 'checked' : ''}> ${l}</label>`).join('')}</fieldset>
      <label class="check" ${ho ? 'hidden' : ''}><input type="checkbox" id="poff" ${hrOnly} ${p.off_rota ? 'checked' : ''}> Back office: never on a rota</label>
      <label class="check" ${ho ? 'hidden' : ''}><input type="checkbox" id="pag" ${hrOnly} ${p.agency ? 'checked' : ''}> Agency or student service: works here, employed by them (no contract checks, no HR documents or payslips here)</label>
      <p class="muted" style="font-size:13px;margin:4px 0 0">${trText('Leave, sick and paid days count on these days.')} ${hrOnly ? trText('Contract, dates, leave days and working days are changed by HR or the GM.') : ''}</p>
      <label for="px">Last day (when someone leaves)</label><input ${hrOnly} id="px" type="date" value="${p.end_date || ''}">
      ${hrOnly ? '<p class="muted" style="font-size:13px;margin:4px 0 0">HR sets the last day. Tell HR when someone is leaving.</p>' : ''}
      <p class="error" id="msg"></p>
      <div class="row end"><button class="primary" type="submit">${isNew ? 'Add' : 'Save'}</button></div>
    </form>
    ${isNew ? '' : `
    <details class="card fold" ${!above.length && (!pin?.has_pin || pin?.locked) ? 'open' : ''}><summary>Sign-in <span class="muted">${above.length ? 'Email and 2-step' : pin?.locked ? 'PIN locked' : pin?.has_pin ? 'PIN set' : 'No PIN yet'}</span></summary>${above.length ? `<p>Signs in as a manager with <b>${esc(p.email || 'no email yet')}</b>, a strong password and a 2-step code. ${p.email ? '' : '<span class="error">Add an email above first.</span>'}</p>
      ${hr ? `<div class="row"><button type="button" id="mk-login">Make a temporary password</button></div>
      <p class="muted" style="font-size:13px">For a new manager, or one who forgot their password. Give it to them in person: they choose their own password and set up the 2-step code when they first sign in.</p>` : '<p class="muted" style="font-size:13px">HR or the GM gives managers a temporary password.</p>'}`
      : `<p>${pin?.locked ? '<span class="pill declined">Locked after 5 wrong PINs</span> Setting a new PIN unlocks it.' : pin?.has_pin ? `${trText('PIN set')} ${fullDate(String(pin.set_at).slice(0, 10))}.` : 'No PIN yet: this person cannot sign in.'}</p>
      ${canPin ? `<form id="f-pin" class="row"><input id="newpin" aria-label="New PIN, 6 digits" inputmode="numeric" pattern="[0-9]{6}" maxlength="6" placeholder="6 digits" style="max-width:180px" required>
        <button type="button" id="gen">Make one up</button><button class="primary" type="submit">${pin?.has_pin ? 'Reset PIN' : 'Set PIN'}</button></form>
      <p class="muted" style="font-size:13px">Tell the person their PIN face to face. It works once, within 7 days: at their first sign-in they choose their own, so nobody else knows it.${p.user_id ? ' A reset signs them out on every phone.' : ''}</p>`
      : '<p class="muted" style="font-size:13px">This person already signs in. If they forgot their PIN, HR sets a new one.</p>'}`}
      <p class="error" id="pinmsg"></p></details>
    ${hr && !ho && p.id !== me.person_id ? `<details class="card fold"><summary>Leave <span class="muted">${left != null ? `${Number(left)} days left in ${yr}` : ''}</span></summary>
      <p class="muted" style="margin-top:0">Days carried over from ${yr - 1} can only be used until the end of June ${yr} (31 December after maternity or child-care leave). From 2028 the app works them out; for ${yr <= 2027 ? yr : 'an earlier year'} enter the opening balance here.</p>
      <form id="f-carry" class="row"><div><label for="cy">Days carried into ${yr}</label><input id="cy" type="number" inputmode="decimal" min="0" max="40" step="0.5" value="${carry[0]?.carry_days ?? ''}" placeholder="${yr <= 2027 ? '0' : 'Worked out'}" style="max-width:140px"></div>
        <button type="submit" style="align-self:flex-end">Save</button></form><p class="error" id="cymsg" role="alert"></p></details>` : ''}
    ${hr ? `<details class="card fold"><summary>Access <span class="muted">${ROLE_LABEL[topRole] || 'Staff'}</span></summary>
      ${locked ? `<p>${ROLE_LABEL[topRole] || 'Staff'}: ${p.id === me.person_id ? 'someone above you changes your own access.' : 'only someone above this level can change it.'}</p>` : `<p class="muted" style="margin-top:0">One level. Each level includes everything below it.</p>
      ${['staff', ...grantable].map((r) => `<label class="check"><input type="radio" name="lvl" value="${r}" ${r === topRole ? 'checked' : ''}> ${ROLE_LABEL[r]} <span class="muted">${LEVEL_NOTE[r]}</span></label>`).join('')}`}
      ${!grantable.length && !locked ? '<p class="muted" style="font-size:13px">Group HR gives access levels.</p>' : ''}
      ${topRole === 'staff' && p.id !== me.person_id ? `<label class="check" for="p-lead" style="margin-top:12px"><input type="checkbox" id="p-lead"${p.shift_lead ? ' checked' : ''}${isGmHere || groupHr ? '' : ' disabled'}> <span><b>${trText('Shift lead')}</b> <span class="muted">${trText('sees the whole day with their PIN, clocks people out and marks no-shows. No pay, no confirming hours.')}</span></span></label>` : ''}
      ${topRole === 'staff' && p.id !== me.person_id && p.department_id ? `<label class="check" for="p-dlead" style="margin-top:12px"><input type="checkbox" id="p-dlead"${p.lead_department === p.department_id ? ' checked' : ''}${isGmHere || groupHr ? '' : ' disabled'}> <span><b>${trText('Leads their department')}</b> <span class="muted">${trText('plans the rota and confirms clocked hours of their own department only. No pay, cash or sales.')}</span></span></label>` : ''}
      ${isGmHere && p.id !== me.person_id && (topRole === 'staff' || acting) ? `<h3 style="margin:18px 0 6px;font-size:14px">${trText('Acting manager')}</h3>
        ${acting ? `<div class="card item"><div class="t"><b>${trText('Acting manager until {d}').replace('{d}', dayLabel(acting.valid_until))}</b></div><button type="button" data-rmrole="${acting.id}">${trText('End now')}</button></div>`
        : `<form id="f-act" class="row" style="flex-wrap:wrap;align-items:flex-end"><div><label for="act-u">${trText('Manager here until')}</label><input id="act-u" type="date" min="${today()}" max="${addDays(today(), 92)}" required></div><button type="submit">${trText('Make acting manager')}</button></form>
        <p class="muted" style="font-size:13px">${trText('For holiday cover, up to 3 months. While it lasts they sign in with email and a 2-step code, not their PIN: make them a temporary password under Sign-in. Their PIN works again afterwards. The owners are told.')}</p>`}` : ''}
      <h3 style="margin:18px 0 6px;font-size:14px">Also works at</h3>
      ${elsewhere.length ? `<div class="list">${elsewhere.map((r) => `<div class="card item"><div class="t"><b>${esc(restName(r.restaurant_id))}</b>
        <span class="muted">${ROLE_LABEL[r.role] || esc(r.role)}${r.valid_from ? ` from ${dayLabel(r.valid_from)}` : ''}${r.valid_until ? ` until ${dayLabel(r.valid_until)}` : ''}</span></div>
        ${grantable.length || isOwner() || (isGmHere && r.valid_until) ? `<button type="button" data-rmrole="${r.id}">Remove</button>` : ''}</div>`).join('')}</div>` : '<p class="muted" style="margin:0">Only here.</p>'}
      ${grantable.length || isOwner() || isGmHere ? `<form id="f-also" class="row" style="margin-top:10px;flex-wrap:wrap;align-items:flex-end">
        <div><label for="aw-r">Restaurant</label><select id="aw-r">${(me.restaurants || []).filter((r) => r.id !== rid && r.kind !== 'head_office').map((r) => `<option value="${r.id}">${esc(r.name)}</option>`).join('')}</select></div>
        <div><label for="aw-l">As</label><select id="aw-l">${['staff', ...grantable.filter((r) => ['manager', 'gm'].includes(r))].map((r) => `<option value="${r}">${ROLE_LABEL[r]}</option>`).join('')}</select></div>
        <div><label for="aw-f">From</label><input id="aw-f" type="date" value="${today()}"></div>
        <div><label for="aw-u">Until</label><input id="aw-u" type="date"${grantable.length || isOwner() ? '' : ` required max="${addDays(today(), 92)}"`}></div>
        <button type="submit">Add</button></form>
        <p class="muted" style="font-size:13px">For cover, an acting manager or someone shared between restaurants. Hours there are costed to that restaurant at their own rate; pay stays with their employer.</p>` : ''}
      ${groupHr && p.id !== me.person_id ? '<div class="row" style="margin-top:14px"><button type="button" id="transfer">Transfer to another restaurant</button></div>' : ''}
      <p class="error" id="rmsg"></p></details>
    <details class="card fold" ${ho ? 'hidden' : ''}><summary>Pay <span class="muted">${rate ? `${rate.monthly_gross ? rsd(rate.monthly_gross) + ' RSD a month' : rsd(rate.hourly_rate) + ' RSD an hour'}` : 'No rate yet'}</span></summary>
      <p>${rate ? `${rate.monthly_gross ? rsd(rate.monthly_gross) + ' RSD a month gross, ' : ''}${rsd(rate.hourly_rate)} RSD an hour, from ${dayLabel(rate.effective_from)}.` : 'No pay rate yet.'}${nextRate ? ` <span class="muted">Changes on ${dayLabel(nextRate.effective_from)}.</span>` : ''}</p>
      ${ratePending.map((r) => `<div class="card item"><div class="t"><b>Waiting for group HR: ${r.monthly_gross ? rsd(r.monthly_gross) + ' RSD a month' : rsd(r.hourly_rate) + ' RSD an hour'}</b>
        <span class="muted">From ${dayLabel(r.effective_from)}</span></div>
        ${groupHr && r.set_by !== me.person_id && p.id !== me.person_id ? `<button type="button" data-rrej="${r.id}">Turn down</button><button type="button" class="primary" data-rok="${r.id}">Approve</button>` : '<span class="pill pending">Waiting</span>'}</div>`).join('')}
      <form id="f-rate"><div class="two"><div><label for="rh">Hourly rate, RSD</label><input id="rh" type="number" inputmode="numeric" min="1" step="1" value="${rate?.hourly_rate ?? ''}"></div>
        <div><label for="rm">Or monthly salary, gross RSD</label><input id="rm" type="number" inputmode="numeric" min="1" step="1" value="${rate?.monthly_gross ?? ''}" placeholder="Hourly staff: leave empty"></div></div>
        <label for="rf">From</label><input id="rf" type="date" value="${today()}" required style="max-width:200px">
        <p class="muted" style="font-size:13px">${groupHr ? 'A rate you set applies at once.' : 'Group HR approves the new rate before it counts.'} One rate per person: it applies wherever they work.</p>
        <div class="row end" style="margin-top:12px"><button type="submit">${groupHr ? 'Save rate' : 'Ask for this rate'}</button></div></form>
      <p class="error" id="paymsg"></p></details>
    <details class="card fold" ${ho ? 'hidden' : ''}><summary>Advances and deductions <span class="muted">${items.filter((i) => i.status === 'pending').length ? items.filter((i) => i.status === 'pending').length + ' waiting' : items.length ? items.length + ' recorded' : 'None'}</span></summary>
      ${items.length ? `<div class="list">${items.map((i) => `<div class="card item"><div class="t"><b>${PAY_KIND[i.kind] || esc(i.kind)} · ${rsd(i.amount)} RSD</b>
        <span class="muted">From ${dayLabel(i.effective_date)}${i.monthly_installment ? `, ${rsd(i.monthly_installment)} RSD a month` : ''}${i.decision_ref ? `. Decision ${esc(i.decision_ref)}` : ''}${i.consent ? '. Signed consent' : ''}${i.note ? `. ${esc(i.note)}` : ''}</span></div>
        ${i.status === 'pending' && groupHr && i.requested_by !== me.person_id && p.id !== me.person_id ? `<button data-prej="${i.id}">Reject</button><button class="primary" data-pok="${i.id}">Approve</button>`
          : `<span class="pill ${i.status === 'rejected' ? 'declined' : i.status}">${i.status === 'pending' ? (p.id === me.person_id ? 'Someone else approves your own pay items' : 'Waiting for group HR') : i.status === 'approved' ? 'Approved' : 'Rejected'}</span>`}</div>`).join('')}</div>` : ''}
      <form id="f-item" style="margin-top:12px"><div class="two"><div><label for="ik">Type</label><select id="ik">${['advance', 'loan', 'deduction', 'bonus', 'allowance', 'severance', 'unused_leave'].map((k) => `<option value="${k}">${trText(PAY_KIND[k])}</option>`).join('')}</select></div>
        <div><label for="ia">Amount, RSD</label><input id="ia" type="number" inputmode="numeric" min="1" step="1" required></div></div>
        <div id="iat-b" hidden><label for="iat">${trText('Which allowance')}</label><select id="iat"><option value="meal">${trText('Meal allowance')}</option><option value="transport">${trText('Transport allowance')}</option><option value="other">${trText('Other allowance')}</option></select></div>
        <div class="two"><div><label for="idt">From</label><input id="idt" type="date" value="${today()}" required></div>
        <div id="im-b"><label for="im">Paid back a month, RSD</label><input id="im" type="number" inputmode="numeric" min="1" step="1" placeholder="All at once"></div></div>
        <div id="ir-b" hidden><label for="ir">Number and date of the written decision (rešenje)</label><input id="ir" maxlength="80" placeholder="e.g. 14/2026 of 10 Dec 2026"></div>
        <label class="check" id="ic-b" for="ic"><input type="checkbox" id="ic"> <span>The person signed their consent to pay it back from pay</span></label>
        <label for="in">Note</label><input id="in" maxlength="200">
        <p class="muted" style="font-size:13px">Group HR approves it (someone ranked above the person). Paying back is capped at a third of monthly pay. Fines are not allowed: use a disciplinary deduction with the written decision (at most 20% of base pay, for up to 3 months).</p>
        <p class="error" id="imsg" role="alert"></p>
        <div class="row end"><button type="submit">Ask for approval</button></div></form></details>` : '<p class="muted">Access and pay are set by the GM or HR.</p>'}
    ${missingStart.length ? `<div class="notice" role="status"><b>Cannot work yet</b><ul style="margin:6px 0">${missingStart.map((t) => `<li>${t}</li>`).join('')}</ul>Until this is done, nobody can put them on the rota and they cannot clock in.
      ${hr ? '<button type="button" class="link" id="allow-start">Allow work now, with a reason</button>' : 'HR can allow it with a reason.'}</div>` : ''}
    ${p.start_override ? `<p class="muted" style="font-size:13px">Allowed to work before the starter checks: ${esc(p.start_override)}</p>` : ''}
    ${!isNew && chk('work_permit')?.expires_on && chk('work_permit').expires_on < today() ? `<div class="notice" role="status"><b>${trText('The work permit expired on {d}.').replace('{d}', srDate(chk('work_permit').expires_on))}</b>
      ${p.permit_ok_until && p.permit_ok_until >= today() ? `${trText('Group HR allowed work until {d}').replace('{d}', srDate(p.permit_ok_until))}: <span data-raw>${esc(p.permit_ok_reason || '')}</span>` : trText('No rota, clock-in or hours until group HR saves the new expiry date.')}
      ${groupHr ? `<div class="row" style="margin-top:8px"><button type="button" id="pm-ok">${trText('Allow work while the permit is renewed')}</button></div>` : ''}</div>` : ''}
    ${!isNew && !ho ? '<div id="wol-slot"></div><div id="docs-slot"></div><div id="hrx-slot"></div>' : ''}
    ${ho ? `<div class="notice" role="status">${trText('Head office: no contract, pay, rota, leave or HR files are kept for this person.')}</div>` : ''}
    <details class="card fold" ${missingStart.length ? 'open' : ''} ${ho ? 'hidden' : ''}><summary>${leaving ? 'Starter and leaver list' : 'Starter list'} <span class="muted">${doneCount} of ${listItems.length} done</span></summary>
      <form id="f-chk"><div class="list checks">${listItems.concat(extraItems).map(([k, label, help]) => { const c = chk(k); return `<div class="card item chk" data-k="${k}">
        <div class="t"><b>${label}</b>${help ? `<span class="muted">${help}</span>` : ''}</div>
        ${EXPIRY_CHECKS.includes(k) ? (() => { const lk = GROUP_HR_CHECKS.includes(k) && !groupHr ? ` disabled title="${esc(trText('Group HR records this'))}"` : '';
          return `<div class="dates2"><label><span class="muted">Done on</span><input id="cd-${k}" class="cd" type="date" value="${c?.done_on || ''}" style="max-width:160px"${lk}></label>
          <label><span class="muted">Expires</span><input id="ce-${k}" class="ce" type="date" value="${c?.expires_on || ''}" style="max-width:160px"${lk}></label></div>`; })()
          : `<input id="cd-${k}" class="cd" type="date" value="${c?.done_on || ''}" style="max-width:160px" aria-label="${label}: done on" ${!hr && HR_ONLY_CHECKS.includes(k) ? 'disabled title="HR or the GM ticks this"' : ''}>`}</div>`; }).join('')}</div>
        <p class="muted" style="font-size:13px">Put the date each one was done. The health certificate expiry is set 6 months ahead unless you change it; Today warns 30 days before.</p>
        <p class="error" id="kmsg" role="alert"></p>
        <div class="row end"><button type="submit">Save list</button></div></form></details>`}`;

  if ($('#pm-ok')) $('#pm-ok').onclick = () => {
    sheet.innerHTML = `<form class="card" role="dialog" aria-modal="true" aria-label="${esc(trText('Allow work while the permit is renewed'))}"><h2 style="margin-top:0">${trText('Allow work while the permit is renewed')}</h2>
      <p class="muted">${trText('At most 30 days. The reason is kept on the person, for example the renewal application number.')}</p>
      <label for="pm-d">${trText('Allowed until')}</label><input id="pm-d" type="date" required min="${today()}" max="${addDays(today(), 30)}" value="${addDays(today(), 14)}">
      <label for="pm-r">${trText('Reason')}</label><input id="pm-r" required maxlength="200">
      <p class="error" id="pm-m" role="alert"></p>
      <div class="row end sheetfoot"><button type="button" id="pm-c">${trText('Cancel')}</button><button class="primary" type="submit">${trText('Save')}</button></div></form>`;
    sheet.hidden = false;
    const close = () => { sheet.hidden = true; sheet.innerHTML = ''; };
    $('#pm-c', sheet).onclick = close;
    $('form', sheet).onsubmit = async (ev) => {
      ev.preventDefault(); const b = ev.submitter; if (b) b.disabled = true;
      try { await q(sb.rpc('allow_work_permit', { pid: p.id, until: $('#pm-d', sheet).value, reason_text: $('#pm-r', sheet).value.trim() })); close();
        sessionStorage.setItem('flash', trText('Saved. They can work until that date.')); render(); }
      catch (err) { $('#pm-m', sheet).textContent = plainError(err); if (b) b.disabled = false; }
    };
  };
  $('#f-p').onsubmit = async (e) => {
    e.preventDefault();
    const btn = e.target.querySelector('button'); btn.disabled = true; $('#msg').textContent = '';
    const ct = $('#pt').value;
    const row = { full_name: $('#pn').value.trim().replace(/\s+/g, ' '), department_id: $('#pd').value || null, job_title: $('#pj').value.trim() || null, gender: $('#pg')?.value || null,
      email: $('#pe').value.trim() || null, phone: $('#pp').value.trim() || null };
    const newEnd = hrOnly ? undefined : ($('#px').value || null);
    if (!hrOnly) Object.assign(row, { no_nights_until: $('#pnn').value || null, ...(isNew ? { end_date: newEnd } : {}) });
    if (!hrOnly) Object.assign(row, { contract_type: ct, employment_type: ['temporary', 'student', 'supplementary'].includes(ct) ? 'casual' : 'employee',
      ...($('#pemp')?.value && $('#pemp').value !== (p.employer_id || '') ? { employer_id: $('#pemp').value } : {}),
      contract_end: $('#pce').value || null, probation_end: $('#ppe').value || null, date_of_birth: $('#pdob').value || null, start_date: $('#ps').value || null,
      annual_leave_days: $('#pl').value === '' ? null : Number($('#pl').value),
      week_hours: $('#pwh').value === '' || Number($('#pwh').value) >= 40 ? null : Number($('#pwh').value),
      work_days: [...view.querySelectorAll('input[name=wd]:checked')].map((x) => Number(x.value)), off_rota: !!$('#poff')?.checked, agency: !!$('#pag')?.checked });
    try {
      if (!hrOnly && !ho) {
        if (['fixed_term', 'temporary'].includes(ct) && !row.contract_end) throw new Error('A fixed-term or temporary contract needs the date it ends');
        if (row.annual_leave_days != null && row.annual_leave_days < 20) throw new Error('Annual leave is at least 20 working days a year (Art. 69)');
        if (row.probation_end && row.start_date && row.probation_end > plusMonths(row.start_date, 6)) throw new Error('Probation is at most 6 months (Art. 36)');
        if (!row.work_days.length) throw new Error('Tick at least one working day');
      }
      if (isNew) {
        const [made] = await q(sb.from('people').insert({ ...row, restaurant_id: rid }).select('id'));
        if (hr) await q(sb.from('role_assignments').insert({ person_id: made.id, role: 'staff', restaurant_id: rid }));
        sessionStorage.setItem('flash', `${row.full_name.split(' ')[0]} is added. ${hr ? 'Now set a PIN and a pay rate below.' : 'Ask HR to set a pay rate.'}`);
        go(`#/person?id=${made.id}`);
      } else {
        if (newEnd !== undefined && newEnd !== (p.end_date || null) && !(await confirmLastDay(p, newEnd))) { btn.disabled = false; return; }
        // Contract hours and working days are dated (fresh board J): saved from the chosen day, earlier days keep the old terms.
        if (!hrOnly && !ho && ((row.week_hours ?? null) !== (p.week_hours == null ? null : Number(p.week_hours))
            || [...row.work_days].sort().join() !== [...(p.work_days || [1, 2, 3, 4, 5])].sort().join())) {
          if (!$('#pwf').value) throw new Error('Give the date the change starts');
          await q(sb.rpc('set_contract_terms', { pid: p.id, p_week_hours: row.week_hours, p_work_days: row.work_days, p_from: $('#pwf').value, p_reason: null }));
        }
        delete row.week_hours; delete row.work_days;
        await q(sb.from('people').update(row).eq('id', p.id)); sessionStorage.setItem('flash', `${row.full_name.split(' ')[0]}'s details saved.`); render();
      }
    } catch (err) { $('#msg').textContent = plainError(err); btn.disabled = false; }
  };
  if ($('#f-chk')) {
    // A new "done" date moves the expiry 6 months on, unless the expiry was typed by hand on this visit.
    let expTyped = false;
    if ($('#ce-health_check')) $('#ce-health_check').addEventListener('input', () => { expTyped = true; });
    view.querySelectorAll('#f-chk .cd').forEach((inp) => { inp.onchange = () => {
      const e = $('#ce-health_check');
      if (inp.id === 'cd-health_check' && inp.value && e && !expTyped) { const d = parseYmd(inp.value); d.setMonth(d.getMonth() + 6); e.value = ymd(d); }
    }; });
    $('#f-chk').onsubmit = async (e) => {
      e.preventDefault(); const btn = e.submitter || e.target.querySelector('button'); btn.disabled = true;
      try {
        const rows = [], clear = [];
        view.querySelectorAll('#f-chk .chk').forEach((el) => {
          const k = el.dataset.k, done = $('.cd', el).value || null, exp = $('.ce', el)?.value || null;
          if ((done || null) === (chk(k)?.done_on || null) && (exp || null) === (chk(k)?.expires_on || null)) return;   // unchanged
          if (done || exp) rows.push({ person_id: p.id, item: k, done_on: done, expires_on: exp });
          else if (chk(k)) clear.push(k);
        });
        if (rows.length) await q(sb.from('person_checks').upsert(rows, { onConflict: 'person_id,item' }));
        if (clear.length) await q(sb.from('person_checks').delete().eq('person_id', p.id).in('item', clear));
        sessionStorage.setItem('flash', 'List saved.'); render();
      } catch (err) { $('#kmsg').textContent = plainError(err); btn.disabled = false; }
    };
  }
  if ($('#f-item')) {
    const kindBox = () => { const k = $('#ik').value; $('#ir-b').hidden = k !== 'deduction'; $('#ic-b').hidden = !['advance', 'loan'].includes(k); $('#im-b').hidden = PLUS_KINDS.includes(k); if ($('#iat-b')) $('#iat-b').hidden = k !== 'allowance'; };
    $('#ik').onchange = kindBox; kindBox();
    $('#f-item').onsubmit = async (e) => {
      e.preventDefault(); const btn = e.submitter || e.target.querySelector('button[type=submit]'); btn.disabled = true; $('#imsg').textContent = '';
      const k = $('#ik').value;
      try {
        if (k === 'deduction' && !$('#ir').value.trim()) throw new Error('A disciplinary deduction needs the number and date of the written decision');
        if (['advance', 'loan'].includes(k) && !$('#ic').checked) throw new Error('Paying back from pay needs the person\'s signed consent');
        await q(sb.from('pay_changes').insert({ restaurant_id: rid, person_id: p.id, kind: k, amount: Number($('#ia').value), effective_date: $('#idt').value,
          monthly_installment: !PLUS_KINDS.includes(k) && $('#im').value ? Number($('#im').value) : null, decision_ref: k === 'deduction' ? $('#ir').value.trim() : null,
          consent: ['advance', 'loan'].includes(k) && $('#ic').checked, allowance_type: k === 'allowance' ? $('#iat').value : null, note: $('#in').value.trim() || null, requested_by: me.person_id, status: 'pending' }));
        sessionStorage.setItem('flash', `${PAY_KIND[k]} sent for approval. Group HR approves it.`); render();
      } catch (err) { $('#imsg').textContent = plainError(err); btn.disabled = false; }
    };
    const decidePay = async (id, status, b) => {
      b.disabled = true;
      try {
        const done = await q(sb.from('pay_changes').update({ status, decided_by: me.person_id }).eq('id', id).eq('status', 'pending').select('id'));
        if (!done.length) throw new Error('This was already decided. Refresh to see it.');
        sessionStorage.setItem('flash', status === 'approved' ? 'Approved for payroll.' : 'Rejected.'); render();
      } catch (err) { fail(err); b.disabled = false; }
    };
    view.querySelectorAll('[data-pok]').forEach((b) => { b.onclick = () => decidePay(b.dataset.pok, 'approved', b); });
    view.querySelectorAll('[data-prej]').forEach((b) => { b.onclick = () => decidePay(b.dataset.prej, 'rejected', b); });
  }
  if ($('#mk-login')) $('#mk-login').onclick = async (e) => {
    const b = e.target, m = $('#pinmsg'); b.disabled = true; m.className = 'error'; m.textContent = '';
    try {
      const { data, error } = await sb.functions.invoke('create-manager-login', { body: { person_id: p.id } });
      if (error || data?.error) throw new Error(data?.error || (await error.context?.json?.().catch(() => null))?.error || 'This did not work. Try again in a minute.');
      m.className = 'ok';
      m.innerHTML = `Temporary password for <b>${esc(data.email)}</b>: <code class="pinv" style="font-size:18px;letter-spacing:.05em">${esc(data.temp_password)}</code><br>Give it to ${esc(p.full_name.split(' ')[0])} in person now; it will not be shown again. They sign in on the manager page and choose their own.`;
    } catch (err) { m.textContent = plainError(err); }
    b.disabled = false;
  };
  if ($('#f-carry')) $('#f-carry').onsubmit = async (e) => {
    e.preventDefault(); const m = $('#cymsg'); m.className = 'error'; m.textContent = '';
    const raw = $('#cy').value.trim();
    try {
      if (raw === '') await q(sb.from('leave_balances').delete().eq('person_id', p.id).eq('year', yr));
      else {
        const v = Number(raw.replace(',', '.'));
        if (!(v >= 0 && v <= 40)) throw new Error('Enter 0 to 40 days.');
        await q(sb.from('leave_balances').upsert({ person_id: p.id, year: yr, carry_days: v, set_by: me.person_id }, { onConflict: 'person_id,year' }));
      }
      sessionStorage.setItem('flash', 'Carry-over saved.'); render();
    } catch (err) { m.textContent = plainError(err); }
  };
  if ($('#gen')) $('#gen').onclick = () => {
    $('#newpin').value = newPin();
  };
  if ($('#f-pin')) $('#f-pin').onsubmit = async (e) => {
    e.preventDefault();
    const v = $('#newpin').value.trim(), m = $('#pinmsg');
    try { await q(sb.rpc('set_pin', { pid: p.id, pin: v })); m.className = 'ok'; m.innerHTML = `PIN saved: <b>${esc(v)}</b>. Tell ${esc(p.full_name.split(' ')[0])} now; it will not be shown again.`; $('#newpin').value = ''; }
    catch (err) { m.className = 'error'; m.textContent = plainError(err); }
  };
  view.querySelectorAll('input[name=lvl]').forEach((rb) => { rb.onchange = async () => {
    const role = rb.value;
    $('#rmsg').textContent = '';
    if (role !== 'staff' && !p.email) {
      $('#rmsg').textContent = 'Add an email first: managers sign in with email.';
      view.querySelectorAll('input[name=lvl]').forEach((x) => { x.checked = x.value === topRole; });
      return;
    }
    // fresh board Q (decision 6): giving group HR needs a reason; every owner and group HR is told at once
    let why = null;
    if (role === 'group_hr') {
      why = $('#ghr-why')?.value.trim();
      if (!why) {
        if (!$('#ghr-why')) $('#rmsg').insertAdjacentHTML('beforebegin', `<div id="ghr-box"><label for="ghr-why">${trText('Why does this person get group HR? Every owner and group HR is told.')}</label><input id="ghr-why" maxlength="300"> <button type="button" id="ghr-ok">${trText('Give group HR')}</button></div>`);
        $('#ghr-ok').onclick = () => { rb.checked = true; rb.onchange(); };
        view.querySelectorAll('input[name=lvl]').forEach((x) => { x.checked = x.value === topRole; });
        $('#ghr-why').focus(); return;
      }
    }
    view.querySelectorAll('input[name=lvl]').forEach((x) => { x.disabled = true; });
    try {
      // Give the new level first, so a refusal never leaves the person with less than before; then take away the old one here.
      const at = ['group_hr', 'ceo', 'owner'].includes(role) ? null : rid;
      if (role !== 'staff' && !above.some((r) => r.role === role && r.restaurant_id === at)) {
        await q(sb.from('role_assignments').insert({ person_id: p.id, role, restaurant_id: at, ...(why ? { reason: why } : {}) }));
      }
      for (const r of above.filter((x) => !(x.role === role && x.restaurant_id === at) && (x.restaurant_id === rid || x.restaurant_id === null))) {
        let del = sb.from('role_assignments').delete().eq('person_id', p.id).eq('role', r.role);
        del = r.restaurant_id === null ? del.is('restaurant_id', null) : del.eq('restaurant_id', r.restaurant_id);
        const gone = await q(del.select('id'));
        if (!gone.length) throw new Error(`${ROLE_LABEL[r.role]} could not be taken away: only someone above that level can.`);
      }
      sessionStorage.setItem('flash', `${p.full_name.split(' ')[0]} is now ${ROLE_LABEL[role]}.`);
      render();
    } catch (err) { sessionStorage.setItem('flash', err.message); render(); }
  }; });
  const decideRate = async (id, status, b) => {
    b.disabled = true;
    try {
      const rt = rates.find((x) => x.id === id);
      if (status === 'approved' && rt && !(await okMinimum(p.id, rt.effective_from, rt.hourly_rate, rt.monthly_gross))) { b.disabled = false; return; }
      const done = await q(sb.from('pay_rates').update({ status }).eq('id', id).eq('status', 'pending').select('id'));
      if (!done.length) throw new Error('This was already decided. Refresh to see it.');
      sessionStorage.setItem('flash', status === 'approved' ? 'Rate approved.' : 'Rate turned down.'); render();
    } catch (err) { fail(err); b.disabled = false; }
  };
  view.querySelectorAll('[data-rok]').forEach((b) => { b.onclick = () => decideRate(b.dataset.rok, 'approved', b); });
  view.querySelectorAll('[data-rrej]').forEach((b) => { b.onclick = () => decideRate(b.dataset.rrej, 'rejected', b); });
  if ($('#p-lead')) $('#p-lead').onchange = async (e) => {
    e.target.disabled = true; $('#rmsg').textContent = '';
    try { const done = await q(sb.from('people').update({ shift_lead: e.target.checked }).eq('id', p.id).select('id'));
      if (!done.length) throw new Error(trText('The GM or HR ticks who is a shift lead'));
      sessionStorage.setItem('flash', e.target.checked ? trText('{x} is now a shift lead.').replace('{x}', p.full_name.split(' ')[0]) : trText('{x} is no longer a shift lead.').replace('{x}', p.full_name.split(' ')[0])); render(); }
    catch (err) { $('#rmsg').textContent = plainError(err); e.target.checked = !e.target.checked; e.target.disabled = false; }
  };
  if ($('#p-dlead')) $('#p-dlead').onchange = async (e) => {
    e.target.disabled = true; $('#rmsg').textContent = '';
    try { const done = await q(sb.from('people').update({ lead_department: e.target.checked ? p.department_id : null }).eq('id', p.id).select('id'));
      if (!done.length) throw new Error(trText('The GM or HR ticks who leads a department'));
      sessionStorage.setItem('flash', trText('Saved.')); render(); }
    catch (err) { $('#rmsg').textContent = plainError(err); e.target.checked = !e.target.checked; e.target.disabled = false; }
  };
  if ($('#f-act')) $('#f-act').onsubmit = async (e) => {
    e.preventDefault(); $('#rmsg').textContent = '';
    try {
      if (!p.email) throw new Error('Add an email first: managers sign in with email.');
      await q(sb.from('role_assignments').insert({ person_id: p.id, role: 'manager', restaurant_id: rid, valid_from: today(), valid_until: $('#act-u').value }));
      sessionStorage.setItem('flash', trText('{x} is acting manager until {d}.').replace('{x}', p.full_name.split(' ')[0]).replace('{d}', dayLabel($('#act-u').value))); render();
    } catch (err) { $('#rmsg').textContent = plainError(err); }
  };
  if ($('#f-also')) $('#f-also').onsubmit = async (e) => {
    e.preventDefault(); $('#rmsg').textContent = '';
    try {
      const role = $('#aw-l').value;
      if (role !== 'staff' && !p.email) throw new Error('Add an email first: supervisors and managers sign in with email.');
      if ($('#aw-u').value && $('#aw-u').value < $('#aw-f').value) throw new Error('The last day is before the first day.');
      await q(sb.from('role_assignments').insert({ person_id: p.id, role, restaurant_id: $('#aw-r').value, valid_from: $('#aw-f').value || null, valid_until: $('#aw-u').value || null }));
      sessionStorage.setItem('flash', `${p.full_name.split(' ')[0]} can now work at ${restName($('#aw-r').value)}.`); render();
    } catch (err) { $('#rmsg').textContent = plainError(err); }
  };
  view.querySelectorAll('[data-rmrole]').forEach((b) => { b.onclick = async () => {
    b.disabled = true;
    try { const gone = await q(sb.from('role_assignments').delete().eq('id', b.dataset.rmrole).select('id'));
      if (!gone.length) throw new Error('Only someone above that level can remove it.'); render(); }
    catch (err) { $('#rmsg').textContent = plainError(err); b.disabled = false; }
  }; });
  if ($('#transfer')) $('#transfer').onclick = () => transferSheet(p, companies);
  if ($('#wol-slot')) workedOnLeaveInto($('#wol-slot'), p).catch(() => {});
  if ($('#docs-slot')) personDocsInto($('#docs-slot'), p).catch(() => {});
  if ($('#hrx-slot')) hrExtrasInto($('#hrx-slot'), p);
  if ($('#allow-start')) $('#allow-start').onclick = () => askReason('Allow work before the checks', 'Reason (kept in the audit trail)', async (why) => {
    await q(sb.rpc('allow_start', { pid: p.id, why })); sessionStorage.setItem('flash', `${p.full_name.split(' ')[0]} can now be rostered and clock in.`); render();
  });
  // Board 3: the change history on the record, for group HR and owners (from the audit log; HR, pay and closes kept 5 years).
  if (!isNew && me.strong && (me.is_group_hr || isOwner())) {
    view.insertAdjacentHTML('beforeend', `<details class="card fold" id="hist" style="margin-top:16px"><summary>${trText('History of changes')} <span class="muted">${trText('who changed what, and when')}</span></summary><div id="hist-b"><p class="muted">${trText('Loading…')}</p></div></details>`);
    const HT = { people: 'Record', pay_rates: 'Pay rate', pay_changes: 'Pay item', requests: 'Leave or absence', role_assignments: 'Access', person_checks: 'Starter checks', hours: 'Hours' };
    const val = (v) => (v == null ? '–' : typeof v === 'object' ? JSON.stringify(v) : String(v)).slice(0, 60);
    $('#hist').addEventListener('toggle', async () => {
      if (!$('#hist').open || $('#hist').dataset.done) return; $('#hist').dataset.done = '1';
      try {
        const rows = (await q(sb.rpc('person_history', { pid: p.id, lim: 200 }))) || [];
        $('#hist-b').innerHTML = rows.length ? `<div class="grid-wrap"><table class="board"><thead><tr><th>${trText('When')}</th><th>${trText('What')}</th><th>${trText('Change')}</th><th>${trText('By')}</th></tr></thead><tbody>
          ${rows.map((h) => { const keys = Object.keys(h.new_row || h.old_row || {}).slice(0, 5);
            const what = h.action === 'UPDATE' ? keys.map((k) => `${esc(k)}: ${esc(val(h.old_row?.[k]))} → ${esc(val(h.new_row?.[k]))}`).join('<br>')
              : `${trText(({ INSERT: 'Added', DELETE: 'Removed', TRANSFER: 'Transferred', CORRECT: 'Corrected', CANCEL: 'Cancelled' })[h.action] || h.action)}`;
            return `<tr><td>${new Date(h.at).toLocaleString('en-GB', { timeZone: 'Europe/Belgrade', day: 'numeric', month: 'short', year: 'numeric', hour: '2-digit', minute: '2-digit' })}</td><td>${trText(HT[h.table_name] || h.table_name)}</td><td class="wrap" data-raw>${what}</td><td data-raw>${esc(h.actor_name || trText('System'))}</td></tr>`; }).join('')}</tbody></table></div>`
          : `<p class="muted">${trText('No changes recorded yet.')}</p>`;
      } catch (err) { $('#hist-b').innerHTML = `<p class="error">${esc(plainError(err))}</p>`; }
    });
  }
  if (!isNew) {
    const pills = [];
    if (missingStart.length) pills.push(['declined', 'Cannot work yet']);
    if (!above.length && pin?.locked) pills.push(['declined', 'PIN locked']);
    else if (!above.length && !pin?.has_pin) pills.push(['pending', 'No PIN yet']);
    if (p.shift_lead) pills.push(['', 'Shift lead']);
    if (p.agency) pills.push(['', 'Agency staff']);
    if (p.end_date) pills.push(['pending', trText('Last day {d}').replace('{d}', dayLabel(p.end_date))]);
    personSections(p, { restaurant: restName(rid), contract: ho ? 'Head office' : CONTRACT_LABEL[p.contract_type || (p.employment_type === 'casual' ? 'temporary' : 'indefinite')], pills, photo, open: missingStart.length ? 'checks' : 'contract', want: params.get('section') });
  }
  if ($('#f-rate')) $('#f-rate').onsubmit = async (e) => {
    e.preventDefault();
    try {
      const hRate = $('#rh').value === '' ? null : Number($('#rh').value), mRate = $('#rm').value === '' ? null : Number($('#rm').value);
      if (hRate == null && mRate == null) throw new Error('Enter an hourly rate or a monthly salary');
      if (!(await okMinimum(p.id, $('#rf').value, hRate, mRate))) return;
      await q(sb.from('pay_rates').upsert({ restaurant_id: rid, person_id: p.id, effective_from: $('#rf').value, hourly_rate: hRate, monthly_gross: mRate }, { onConflict: 'person_id,effective_from' }));
      sessionStorage.setItem('flash', groupHr ? trText('New rate from {d} saved. A second person (group HR or an owner) approves it on Payroll.').replace('{d}', dayLabel($('#rf').value)) : `New rate from ${dayLabel($('#rf').value)} sent to group HR for approval.`); render(); }
    catch (err) { $('#paymsg').textContent = plainError(err); }
  };
}

// The person page: a summary card, then six sections. The forms are built above and moved into their section here.
const PSECTIONS = [['contract', 'Contract'], ['pay', 'Pay'], ['leave', 'Leave and sickness'], ['docs', 'Documents'], ['checks', 'Checks'], ['history', 'History']];
// A section shows its content directly: a fold inside it becomes a plain block (the heading only when it adds something).
function unfold(box) {
  box.querySelectorAll('.psec-b details.fold:not(#hist)').forEach((det) => {
    const sum = det.querySelector(':scope > summary'), sec = det.closest('.psec');
    const own = [...sum.childNodes].filter((n) => n.nodeType === 3).map((n) => n.textContent).join('').trim();
    const same = [sec.dataset.title, trText(sec.dataset.title)].includes(own);
    const div = document.createElement('div'); div.className = 'card psec-part';
    const head = document.createElement(same ? 'p' : 'h3');
    head.append(...[...sum.childNodes].filter((n) => !(same && n.nodeType === 3)));
    sum.remove();
    if (head.textContent.trim()) div.append(head);
    div.append(...det.childNodes);
    det.replaceWith(div);
  });
}
function personSections(p, info) {
  const form = $('#f-p');
  const h1 = view.querySelector('h1');
  $('.avatar', h1)?.remove();
  h1.insertAdjacentHTML('afterend', `<div class="card psum">${info.photo ? `<img class="avatar" src="${esc(info.photo)}" alt="">` : ''}<div>
    <b data-raw>${esc(p.job_title || '')}</b>
    <span class="muted"><span data-raw>${esc(info.restaurant)}</span> · <span>${esc(info.contract)}</span></span>
    <div class="row">${info.pills.map(([cl, t]) => `<span class="pill ${cl}">${esc(t)}</span>`).join('')}</div></div></div>`);
  const notices = [...view.children].filter((el) => el.matches('.notice'));
  const foldOf = (inner) => $(inner)?.closest('details.fold');
  const parts = {
    contract: [form, foldOf('#pinmsg'), foldOf('#rmsg'), $('#rehire'), ...view.querySelectorAll(':scope > p.muted')],
    pay: [foldOf('#paymsg'), foldOf('#f-item')],
    leave: [foldOf('#f-carry'), foldOf('#f-hrx'), $('#wol-slot'), $('#hrx-more')],
    docs: [$('#docs-slot'), $('#hx-export')?.closest('.card')],
    checks: [foldOf('#f-chk')],
    history: [$('#hist')],
  };
  const box = document.createElement('div'); box.className = 'psecs';
  const kept = (sessionStorage.getItem('psec') || '').split(':');
  // A task or warning link names its section (#section=pay); it wins over the one used last time.
  const want = info.want === 'documents' ? 'docs' : info.want;
  const first = PSECTIONS.some(([k]) => k === want) ? want : kept[0] === p.id ? kept[1] : info.open;
  for (const [key, title] of PSECTIONS) {
    const d = document.createElement('details'); d.className = 'card fold psec'; d.dataset.sec = key; d.dataset.title = title;
    d.innerHTML = `<summary>${trText(title)}</summary><div class="psec-b"></div>`;
    d.lastElementChild.append(...parts[key].filter(Boolean));
    d.open = key === first;
    d.addEventListener('toggle', () => {
      if (d.open) sessionStorage.setItem('psec', `${p.id}:${key}`);
      if (d.open && matchMedia('(max-width: 640px)').matches) box.querySelectorAll('.psec[open]').forEach((o) => { if (o !== d) o.open = false; });
      if (key === 'history' && d.open && $('#hist')) $('#hist').open = true;
    });
    box.append(d);
  }
  $('#hrx-slot')?.remove();
  view.append(...notices, box);
  unfold(box);
  new MutationObserver(() => unfold(box)).observe(box, { childList: true, subtree: true });   // parts that load later
  if (want) setTimeout(() => box.querySelector('.psec[open]')?.scrollIntoView({ block: 'start' }), 0);
}

// A rate under the legal minimum hourly wage is shown before it is saved or approved.
async function okMinimum(pid, from, hourly, gross) {
  const min = await q(sb.rpc('rate_below_min', { pid, p_from: from, p_hourly: hourly, p_gross: gross })).catch(() => null);
  return min == null || confirm(trText('This pay is below the minimum hourly wage ({n} RSD). Save it anyway?').replace('{n}', rsdL(min)));
}
// A short reason asked in a sheet; `done(reason)` saves it.
// HR or the GM corrects the dates of a recorded absence or approved leave, or cancels it (board 3).
const canCorrectAt = (rid) => !!me?.strong && (groupHrRestaurants().some((r) => r.id === rid) || canAt(rid, 'hr_records', 2)
  || (canAt(rid, 'rota_edit', 2) && me.roles.some((x) => ['gm', 'area_manager', 'owner', 'ceo'].includes(x.role) && (x.restaurant_id === null || x.restaurant_id === rid))));
// A last day shortens or cancels leave that runs past it: show what first, ask a reason where the law needs one (round 13).
// Moving the last day later or clearing it puts them back.
async function confirmLastDay(p, d) {
  const [hits, rule] = await Promise.all([q(sb.rpc('last_day_preview', { pid: p.id, d })), q(sb.rpc('last_day_rule', { pid: p.id, d }))]);
  const list = (hits || []).filter((h) => h.action === 'cut' || h.action === 'cancel');
  const back = (hits || []).filter((h) => h.action === 'back');
  const stays = (hits || []).filter((h) => h.action === 'stays');
  if (!list.length && !stays.length && !rule.reason && !rule.back) { await q(sb.rpc('set_last_day', { pid: p.id, d, p_reason: null })); return true; }
  const blocked = rule.hr_only && !me.is_group_hr;
  const why = rule.closed ? `${trText('This changes the closed payroll for')} ${rule.closed}. ${trText('Why? It goes to the payroll provider as a correction.')}`
    : rule.maternity ? trText('Maternity leave: who asked to end employment, and when (resignation or agreement, ZOR art. 187)')
    : trText('Why employment ends during a sickness with a doctor\'s note');
  return new Promise((resolve) => {
    sheet.innerHTML = `<form class="card" role="dialog" aria-modal="true" aria-label="${esc(trText('Last day'))}"><h2 style="margin-top:0">${esc(trText('Last day'))}: ${d ? fullDate(d) : trText('none')}</h2>
      ${list.length ? `<p>${trText('These run past the last day. They will be shortened or cancelled, and the person is told. If the last day changes again, they come back.')}</p>
      <ul>${list.map((h) => `<li>${trText(REQ_LABEL[h.kind] || h.kind)} ${fullDate(h.start_date)} – ${fullDate(h.end_date)}${h.status === 'pending' ? ` (${trText('waiting')})` : ''}: <b>${trText(h.action === 'cancel' ? 'cancelled' : 'ends on the last day')}</b></li>`).join('')}</ul>` : ''}
      ${stays.length ? `<p>${trText('These cannot come back (not enough leave left, or other leave is booked on those days). They stay as they are; book them again if needed:')}</p>
      <ul>${stays.map((h) => `<li>${trText(REQ_LABEL[h.kind] || h.kind)} ${fullDate(h.start_date)} – ${fullDate(h.end_date)}</li>`).join('')}</ul>` : ''}
      ${back.length ? `<p>${trText('These come back as they were:')}</p>
      <ul>${back.map((h) => `<li>${trText(REQ_LABEL[h.kind] || h.kind)} ${fullDate(h.start_date)} – ${fullDate(h.end_date)}${h.status === 'pending' ? ` (${trText('waiting')})` : ''}</li>`).join('')}</ul>` : ''}
      ${rule.back && !back.length && !list.length && !stays.length ? `<p>${trText('Leave and absences cut by the old last day stay as they are: other leave has been booked on those days since.')}</p>` : ''}
      ${blocked ? `<div class="notice" role="status">${trText('Group HR changes this last day: it touches a maternity leave or a closed payroll month.')}</div>`
        : rule.reason ? `<label for="ld-w">${esc(why)}</label><input id="ld-w" required minlength="10" maxlength="300">` : ''}
      <p class="error" id="ld-m" role="alert"></p>
      <div class="row end" style="margin-top:16px"><button class="link" type="button" id="no">${trText('Back')}</button>${blocked ? '' : `<button class="primary" type="submit">${trText('Save the last day')}</button>`}</div></form>`;
    sheet.hidden = false;
    const close = (ok) => { sheet.hidden = true; sheet.innerHTML = ''; resolve(ok); };
    $('#no', sheet).onclick = () => close(false);
    sheet.onclick = (e) => { if (e.target === sheet) close(false); };
    $('form', sheet).onsubmit = async (e) => {
      e.preventDefault(); const b = $('button[type=submit]', sheet); if (!b) return; b.disabled = true;
      try { await q(sb.rpc('set_last_day', { pid: p.id, d, p_reason: $('#ld-w', sheet)?.value.trim() || null })); close(true); }
      catch (err) { $('#ld-m', sheet).textContent = plainError(err); b.disabled = false; }
    };
  });
}

function correctSheet(r, who) {
  sheet.innerHTML = `<form class="card" role="dialog" aria-modal="true" aria-label="${esc(trText('Correct or cancel'))}"><h2 style="margin-top:0">${esc(trText('Correct or cancel'))}</h2>
    <p class="muted" style="margin-top:-8px">${esc(who)} · ${REQ_LABEL[r.kind] || esc(r.kind)}</p>
    <div class="two"><div><label for="cr-s">${trText('From')}</label><input id="cr-s" type="date" value="${r.start_date}"></div>
      <div><label for="cr-e">${trText('To')}</label><input id="cr-e" type="date" value="${r.end_date}"></div></div>
    <label class="check" for="cr-x"><input type="checkbox" id="cr-x"> <span>${trText('Cancel it completely (entered by mistake)')}</span></label>
    ${r.kind === 'sick' && 'at_work' in r ? `<label class="check" for="cr-dn"><input type="checkbox" id="cr-dn" ${r.doctor_note ? 'checked' : ''} ${me.hr_role || r.doctor_note ? '' : 'disabled'}> <span>${trText('Doctor\'s note (doznaka) received')}</span></label>
      <label class="check" for="cr-aw"><input type="checkbox" id="cr-aw" ${r.at_work ? 'checked' : ''}> <span>${trText('Injury at work (paid 100%)')}</span></label>` : ''}
    ${r.kind === 'sick' && me.hr_role ? `<label for="cr-kind">${trText('Kind of sickness (for the pay file)')}</label><select id="cr-kind">${[['illness', 'Sickness'], ['pregnancy', 'Pregnancy maintenance'], ['donation', 'Blood, tissue or organ donation'], ['care', 'Care of a family member']].map(([v, t]) => `<option value="${v}">${trText(t)}</option>`).join('')}</select>` : ''}
    <label for="cr-w">${trText('Why')}</label><input id="cr-w" required maxlength="200" placeholder="${esc(trText('e.g. back at work on Thursday'))}">
    <p class="muted" style="font-size:13px">${trText('Shifts taken off the rota for these days do not come back by themselves: put them back on the rota if needed.')}</p>
    <p class="error" id="cr-m" role="alert"></p>
    <div class="row end" style="margin-top:16px"><button class="link" type="button" id="no">${trText('Back')}</button><button class="primary" type="submit">${trText('Save')}</button></div></form>`;
  sheet.hidden = false;
  const close = () => { sheet.hidden = true; sheet.innerHTML = ''; };
  $('#no', sheet).onclick = close;
  sheet.onclick = (e) => { if (e.target === sheet) close(); };
  const kindSel = $('#cr-kind', sheet);
  let kindWas = 'illness';
  if (kindSel) q(sb.from('sick_types').select('code').eq('request_id', r.id)).then((x) => { kindWas = x?.[0]?.code || 'illness'; kindSel.value = kindWas; }).catch(() => { kindSel.disabled = true; });
  $('#cr-x', sheet).onchange = (e) => { $('#cr-s', sheet).disabled = $('#cr-e', sheet).disabled = e.target.checked; };
  $('form', sheet).onsubmit = async (e) => {
    e.preventDefault(); const why = $('#cr-w', sheet).value.trim(); if (!why) return;
    const b = $('button[type=submit]', sheet); b.disabled = true;
    const cancel = $('#cr-x', sheet).checked;
    const dn = $('#cr-dn', sheet), aw = $('#cr-aw', sheet);
    const flags = !cancel && dn && (dn.checked !== !!r.doctor_note || aw.checked !== !!r.at_work);
    const dates = cancel || $('#cr-s', sheet).value !== r.start_date || $('#cr-e', sheet).value !== r.end_date;
    try {
      if (flags) await q(sb.rpc('set_sick_details', { req: r.id, p_note: dn.checked, p_at_work: aw.checked, p_reason: why }));
      const kindChanged = !cancel && kindSel && !kindSel.disabled && kindSel.value !== kindWas;
      if (kindChanged) await q(sb.rpc('set_sick_type', { req: r.id, p_code: kindSel.value }));
      if (kindChanged && !flags && !dates) { close(); sessionStorage.setItem('flash', trText('Saved.')); render(); return; }
      if (flags && !dates) { close(); sessionStorage.setItem('flash', trText('Saved. Group HR is told.')); render(); return; }
      await q(sb.rpc('correct_request', { req: r.id, p_start: cancel ? null : $('#cr-s', sheet).value, p_end: cancel ? null : $('#cr-e', sheet).value, p_cancel: cancel, why }));
      close(); sessionStorage.setItem('flash', trText(cancel ? 'Cancelled. It is kept in the history with the reason.' : 'Corrected. The old dates are kept in the history.')); render();
    } catch (err) { $('#cr-m', sheet).textContent = plainError(err); b.disabled = false; }
  };
}

// Board 3, decision 5: the GM adds a starter with 5 fields. They get a PIN and go on the rota (once the contract and
// CROSO are ticked); group HR completes the contract and approves the pay from "New starters" on People.
function starterSheet(r, depts) {
  sheet.innerHTML = `<form class="card" role="dialog" aria-modal="true" aria-label="${esc(trText('Add a starter'))}"><h2 style="margin-top:0">${esc(trText('Add a starter'))}</h2>
    <p class="muted" style="margin-top:-8px">${trText('Group HR then completes the contract and approves the pay.')}</p>
    <label for="st-n">${trText('Full name')}</label><input id="st-n" required maxlength="80">
    <label for="st-j">${trText('Position')}</label><input id="st-j" required list="st-jl" maxlength="60">${positionList('st-jl')}
    <label for="st-d">${trText('Department')}</label><select id="st-d"><option value="">–</option>${depts.map((d) => `<option value="${d.id}">${esc(d.name)}</option>`).join('')}</select>
    <label for="st-s">${trText('First day')}</label><input id="st-s" type="date" required value="${today()}">
    <label for="st-b">${trText('Date of birth')}</label><input id="st-b" type="date" required max="${today()}">
    <p class="fine" style="margin:2px 0 0">${trText('Needed for the under-18 rules (night work, 8 h a day, parent\'s consent).')}</p>
    <label for="st-r">${trText('Pay')}</label><div class="two"><input id="st-r" type="number" min="1" step="1" inputmode="numeric" required aria-label="${esc(trText('Amount in RSD'))}">
      <select id="st-k" aria-label="${esc(trText('Per hour or per month'))}"><option value="h">${trText('RSD per hour')}</option><option value="m">${trText('RSD per month, gross')}</option></select></div>
    <p class="error" id="st-m" role="alert"></p>
    <div class="row end" style="margin-top:16px"><button class="link" type="button" id="no">${trText('Back')}</button><button class="primary" type="submit">${trText('Add')}</button></div></form>`;
  sheet.hidden = false;
  const close = () => { sheet.hidden = true; sheet.innerHTML = ''; };
  $('#no', sheet).onclick = close;
  sheet.onclick = (e) => { if (e.target === sheet) close(); };
  $('form', sheet).onsubmit = async (e) => {
    e.preventDefault(); const b = $('button[type=submit]', sheet); b.disabled = true;
    const name = $('#st-n', sheet).value.trim().replace(/\s+/g, ' '); const start = $('#st-s', sheet).value; const amt = Number($('#st-r', sheet).value);
    try {
      const [made] = await q(sb.from('people').insert({ restaurant_id: r.id, full_name: name, job_title: $('#st-j', sheet).value.trim(),
        department_id: $('#st-d', sheet).value || null, start_date: start, date_of_birth: $('#st-b', sheet).value || null }).select('id'));
      await q(sb.from('pay_rates').insert({ restaurant_id: r.id, person_id: made.id, effective_from: start,
        ...($('#st-k', sheet).value === 'm' ? { monthly_gross: amt } : { hourly_rate: amt }) }));
      close(); sessionStorage.setItem('flash', trText('{x} is added and waits for group HR. Give them a PIN with "New PIN".').replace('{x}', name.split(' ')[0])); render();
    } catch (err) { $('#st-m', sheet).textContent = plainError(err); b.disabled = false; }
  };
}

function askReason(title, label, done) {
  sheet.innerHTML = `<form class="card" role="dialog" aria-modal="true" aria-label="${esc(trText(title))}"><h2 style="margin-top:0">${esc(title)}</h2>
    <label for="why">${esc(label)}</label><input id="why" required maxlength="200">
    <p class="error" id="why-m" role="alert"></p>
    <div class="row end" style="margin-top:16px"><button class="link" type="button" id="no">Back</button><button class="primary" type="submit">Save</button></div></form>`;
  sheet.hidden = false;
  const close = () => { sheet.hidden = true; sheet.innerHTML = ''; };
  $('#no', sheet).onclick = close;
  sheet.onclick = (e) => { if (e.target === sheet) close(); };
  $('form', sheet).onsubmit = async (e) => {
    e.preventDefault(); const why = $('#why', sheet).value.trim(); if (!why) return;
    const b = $('button[type=submit]', sheet); b.disabled = true;
    try { await done(why); close(); } catch (err) { $('#why-m', sheet).textContent = plainError(err); b.disabled = false; }
  };
}
// Transfer: one record moves, so years of service, leave and pay items stay with the person.
function transferSheet(p, companies) {
  const others = (me.restaurants || []).filter((r) => r.id !== p.restaurant_id);
  sheet.innerHTML = `<form class="card" role="dialog" aria-modal="true" aria-label="${esc(trText('Transfer'))}"><h2 style="margin-top:0">${esc(trText('Transfer {x}').replace('{x}', p.full_name))}</h2>
    <label for="t-r">To</label><select id="t-r">${others.map((r) => `<option value="${r.id}">${esc(r.name)}</option>`).join('')}</select>
    <label for="t-d">Department</label><select id="t-d"><option value="">None</option></select>
    <label for="t-f">From</label><input id="t-f" type="date" value="${today()}" max="${today()}" required>
    <p class="muted" style="font-size:13px">${trText('Within the same company, dated today or earlier: one record moves, years of service, leave and pay items stay. Their access in the old restaurant ends the day before; past hours stay where they were worked.')}</p>
    <p class="muted" style="font-size:13px">${trText('To another company: put a last day on this person here. From the next day use New start on this page: their email, PIN, documents and years of service go with them. Do not add them as a new starter.')}</p>
    <p><button type="button" class="link" id="t-new">${p.end_date && p.end_date < today() ? trText('Open New start') : trText('Put in the last day')}</button></p>
    <p class="error" id="t-m" role="alert"></p>
    <div class="row end" style="margin-top:16px"><button class="link" type="button" id="no">Back</button><button class="primary" type="submit">Transfer</button></div></form>`;
  sheet.hidden = false;
  const close = () => { sheet.hidden = true; sheet.innerHTML = ''; };
  const loadDeps = async () => {
    const ds = await q(sb.from('departments').select('id, name').eq('restaurant_id', $('#t-r', sheet).value).order('sort_order')).catch(() => []);
    $('#t-d', sheet).innerHTML = `<option value="">None</option>${ds.map((d) => `<option value="${d.id}">${esc(d.name)}</option>`).join('')}`;
  };
  $('#t-r', sheet).onchange = loadDeps; loadDeps();
  $('#t-new', sheet).onclick = () => {
    close();
    const fold = p.end_date && p.end_date < today() ? $('#rehire') : null, el = fold || $('#px');
    if (!el) return;
    // after the closing sheet has handed focus back to the Transfer button
    setTimeout(() => {
      const sec = el.closest('details.psec'); if (sec) sec.open = true;
      if (fold) fold.open = true;
      ((fold && $('summary', fold)) || el).focus({ preventScroll: true });
      el.scrollIntoView({ block: 'center' });
    }, 60);
  };
  $('#no', sheet).onclick = close;
  sheet.onclick = (e) => { if (e.target === sheet) close(); };
  $('form', sheet).onsubmit = async (e) => {
    e.preventDefault(); const b = $('button[type=submit]', sheet); b.disabled = true;
    try {
      const to = $('#t-r', sheet).value;
      await q(sb.rpc('transfer_person', { pid: p.id, new_rid: to, new_dep: $('#t-d', sheet).value || null, p_from: $('#t-f', sheet).value, new_employer: null }));
      close(); sessionStorage.setItem('flash', `${p.full_name.split(' ')[0]} now works at ${others.find((r) => r.id === to)?.name || 'the new restaurant'}.`);
      go(`#/person?id=${p.id}`);
    } catch (err) { $('#t-m', sheet).textContent = plainError(err); b.disabled = false; }
  };
}

// ------------------------------------------------------------------ days off and leave (staff)
const STATUS_LABEL = { pending: 'Waiting', approved: 'Approved', declined: 'Declined', cancelled: 'Cancelled' };
const REQ_LABEL = { day_off: 'Day off', annual_leave: 'Annual leave', swap: 'Someone takes my shift', sick: 'Sick', paid_leave: 'Paid leave', unpaid_leave: 'Unpaid leave', maternity: 'Maternity leave' };
const range = (r) => r.start_date === r.end_date ? dayLabel(r.start_date) : `${dayLabel(r.start_date)} – ${dayLabel(r.end_date)}`;

// ------------------------------------------------------------------ team rota (staff, view only)
// The published week for the whole team: names, positions and times. No notes about people, no absences, no pay.
async function showTeamRota(params) {
  const rid = currentRestaurant()?.id || me.restaurant_id;
  if (!rid) { return noAccess(); }
  const week = monday(/^\d{4}-\d\d-\d\d$/.test(params.get('w') || '') ? params.get('w') : businessDay());
  const [rows0, positions, rgroups, rmembers] = await Promise.all([
    q(sb.rpc('team_rota', { rid, week })),
    q(sb.from('positions').select('name, rank').eq('restaurant_id', rid)).catch(() => []),
    q(sb.from('rota_groups').select('id, department_id, sort_order, name').eq('restaurant_id', rid).order('sort_order').order('name')).catch(() => []),
    q(sb.from('rota_group_members').select('person_id, group_id').eq('restaurant_id', rid)).catch(() => [])]);
  const rows = rows0 || [];
  // Same order as the manager's rota: departments in their order; inside each, people without a group first
  // (usually the head of the department), then each group; inside each, the highest position first, then by name.
  const rankOf = rotaRanker(positions || []);
  const groupAt = new Map((rgroups || []).map((g, i) => [g.id, i + 1]));
  const groupOf = new Map((rmembers || []).map((m) => [m.person_id, groupAt.get(m.group_id) || 0]));
  const byRota = (a, b) => (groupOf.get(a.person_id) || 0) - (groupOf.get(b.person_id) || 0)
    || rankOf(a.job_title) - rankOf(b.job_title) || a.full_name.localeCompare(b.full_name) || String(a.start_at).localeCompare(String(b.start_at));
  const days = Array.from({ length: 7 }, (_, i) => addDays(week, i));
  const pickDay = days.includes(params.get('d')) ? params.get('d') : days.includes(businessDay()) ? businessDay() : week;
  const nav = (w, d = '') => go(`#/team?w=${w}${d ? `&d=${d}` : ''}`);
  const on = rows.filter((r) => r.work_date === pickDay);
  const depts = [...new Set(on.map((r) => r.department || 'Other'))];
  view.className = 'narrowpage';
  const thisWk = monday(businessDay());
  const own = me.person_id && me.restaurant_id && !me.head_office ? await myShifts(true).catch((e) => { console.error(e); return null; }) : null;
  view.innerHTML = `<p class="eyebrow" data-raw>${esc(currentRestaurant()?.name || '')}</p><h1>${trText('My rota')}</h1>
    ${own ? `<section class="myrota"><h2>${trText('My shifts')}</h2><div class="card todaycard"><p class="eyebrow" style="margin:0 0 6px">${trText('Today')}</p><div class="big">${own.todayText}</div>${own.notesFor(businessDay())}</div>${own.upcoming}</section>` : ''}
    <h2>${trText('Team rota')}</h2>
    <div class="row weeknav" style="gap:8px"><button id="tw-prev" aria-label="Previous week">‹</button><strong>Week of ${dayLabel(week)}</strong><button id="tw-next" aria-label="Next week">›</button>
      <span class="spacer"></span>${pickDay !== businessDay() ? '<button type="button" id="tw-today">Today</button>' : ''}</div>
    <div class="daychips one" role="group" aria-label="Day" style="margin-top:12px">${days.map((d) => `<button type="button" aria-pressed="${d === pickDay}" class="${d === pickDay ? 'on' : ''}" data-d="${d}"><span>${DAYS[(parseYmd(d).getDay() + 6) % 7]}</span><b>${Number(d.slice(8))}</b></button>`).join('')}</div>
    ${!rows.length ? '<p class="muted" style="margin-top:16px">This week is not published yet.</p>'
      : !on.length ? `<p class="muted" style="margin-top:16px">Nobody is on the rota on ${dayLabel(pickDay)}.</p>`
      : depts.map((dn) => `<p class="label" data-raw>${esc(dn)}</p><div class="list">${on.filter((r) => (r.department || 'Other') === dn).sort(byRota).map((r) =>
        `<div class="card item ${r.person_id === me.person_id ? 'me' : ''}"><div class="t" data-raw><b>${esc(r.full_name)}</b>${r.job_title ? `<span class="muted">${esc(r.job_title)}</span>` : ''}</div>
          <span class="shift">${hhmm(r.start_at)}–${hhmm(r.end_at)}</span></div>`).join('')}</div>`).join('')}
    <p class="muted" style="font-size:13px;margin-top:16px">${trText(own?.upcoming.includes('swapbtn') ? 'View only. To give a shift away, tap "Ask to swap" on your shift above, or talk to your manager.' : 'View only. To give a shift away, talk to your manager.')}</p>`;
  $('#tw-prev').onclick = () => nav(addDays(week, -7));
  $('#tw-next').onclick = () => nav(addDays(week, 7));
  if ($('#tw-today')) $('#tw-today').onclick = () => nav(thisWk, businessDay());
  view.querySelectorAll('.daychips button').forEach((b) => { b.onclick = () => nav(week, b.dataset.d); });
}

async function showLeave(params) {
  await loadHolidays();
  view.className = 'narrowpage';
  if (me.head_office) { return gonePage('No leave at head office', 'Head office has no contracts, leave or pay in the app.', ['#/', 'Today']); }
  const yr = new Date().getFullYear();
  const t = today();
  // Fresh board G: from November, leave asked now is mostly for next year, so that balance is shown too.
  const nextToo = new Date().getMonth() >= 10;
  const [left, mine, askedOfMe, myShiftsAhead, allMates, leftNext] = await Promise.all([
    q(sb.rpc('leave_left', { pid: me.person_id, yr })).catch((e) => { console.error(e); return undefined; }),
    q(sb.from('requests').select('id, restaurant_id, person_id, kind, start_date, end_date, note, reason, status, decline_reason, swap_person_id, swap_agreed_at, created_at')
      .eq('person_id', me.person_id).order('start_date', { ascending: false }).limit(30)).then(withFaith),
    q(sb.from('requests').select('id, person_id, start_date, end_date, note, swap_agreed_at').eq('kind', 'swap').eq('swap_person_id', me.person_id).eq('status', 'pending').order('start_date')).catch(() => []),
    me.restaurant_id ? q(sb.from('shifts').select('work_date, start_at, end_at').eq('person_id', me.person_id).eq('kind', 'work').gt('work_date', t).lte('work_date', addDays(t, 27)).order('work_date')).catch(() => []) : [],
    me.restaurant_id ? q(sb.from('colleagues').select('id, full_name, department_id').eq('restaurant_id', me.restaurant_id).order('full_name')).catch(() => []) : [],
    nextToo ? q(sb.rpc('leave_left', { pid: me.person_id, yr: yr + 1 })).catch(() => null) : null,
  ]);
  await withHealth(mine);
  const unsigned = new Set((await q(sb.from('leave_letters').select('request_id').eq('person_id', me.person_id).is('received_at', null).is('voided_at', null)).catch(() => [])).map((x) => x.request_id));
  // Who could take my shift: my own department first; anyone already working that day is shown but cannot be picked.
  const myDept = allMates.find((m) => m.id === me.person_id)?.department_id || null;
  const mates = allMates.filter((m) => m.id !== me.person_id).sort((a, b) => ((b.department_id === myDept) - (a.department_id === myDept)) || a.full_name.localeCompare(b.full_name));
  const busy = {};
  if (myShiftsAhead.length && mates.length) {
    const weeks = [...new Set(myShiftsAhead.map((x) => monday(x.work_date)))];
    (await Promise.all(weeks.map((w) => q(sb.rpc('team_rota', { rid: me.restaurant_id, week: w })).catch(() => []))))
      .flat().forEach((r) => { if (r) (busy[r.work_date] ||= new Set()).add(r.person_id); });
  }
  const mateOptions = (d) => `<option value="">Choose…</option>${mates.map((m) => { const b = busy[d]?.has(m.id);
    return `<option value="${m.id}" ${b ? 'disabled' : ''}>${esc(m.full_name)}${b ? ' · ' + esc(trText('already working')) : m.department_id === myDept && myDept ? '' : ''}</option>`; }).join('')}`;
  const mateName = (id) => mates.find((m) => m.id === id)?.full_name || 'a colleague';
  view.innerHTML = `<p class="eyebrow">${esc(me.restaurants.find((r) => r.id === me.restaurant_id)?.name || '')}</p><h1>Days off</h1>
    <p class="lead">Your manager sees your request the next time they open the app, and the answer shows here.</p>
    <div class="card stat"><span class="n">${left === undefined ? '…' : left ?? '–'}</span><span>${left === undefined ? `${trText('Your leave balance could not load.')} <button type="button" class="link" onclick="location.reload()">${trText('Try again')}</button>` : `${trText('annual leave days left in')} ${yr}`}</span></div>
    ${leftNext != null ? `<div class="card stat"><span class="n">${leftNext}</span><span>${trText('annual leave days for')} ${yr + 1}</span></div>` : ''}
    ${askedOfMe.length ? `<h2>Swaps asked of you</h2><div class="list">${askedOfMe.map((r) => swapCard(r, mateName(r.person_id))).join('')}</div>` : ''}
    <h2>New request</h2>
    <form id="f-req" class="card">
      <div class="kinds" id="rk">
        <button type="button" data-k="day_off" class="on">Day off</button>
        <button type="button" data-k="annual_leave">Annual leave</button>
        <button type="button" data-k="paid_leave">Paid leave</button>
        <button type="button" data-k="unpaid_leave">Unpaid leave</button>
        ${myShiftsAhead.length && mates.length ? '<button type="button" data-k="swap">Ask someone to take my shift</button>' : ''}
      </div>
      <p class="muted" id="rk-help" style="font-size:13px"></p>
      <p class="muted" style="font-size:13px">Ill? Call your manager. They record your sick days, and you bring the doctor's note (doznaka).</p>
      <div id="pl-box" hidden><label for="pl-r">Reason</label><select id="pl-r"><option value="">Choose…</option>
        ${['Your wedding', 'Birth of your child', 'Death in the family', 'Moving house', 'Blood donation', 'Other'].map((x) => `<option value="${x}">${x}</option>`).join('')}${holidayOptions(await loadHolidays())}</select></div>
      <div id="sw-box" hidden><div class="two"><div><label for="sw-d">Your shift</label><select id="sw-d">${myShiftsAhead.map((x) => `<option value="${x.work_date}">${dayLabel(x.work_date)}, ${hhmm(x.start_at)}–${hhmm(x.end_at)}</option>`).join('')}</select></div>
        <div><label for="sw-p">Who takes it</label><select id="sw-p">${mateOptions(myShiftsAhead[0]?.work_date)}</select></div></div></div>
      <div class="two" id="dates-box"><div><label for="rs">From</label><input id="rs" type="date" min="${t}" value="${addDays(t, 7)}" required></div>
      <div><label for="re">To</label><input id="re" type="date" min="${t}" value="${addDays(t, 7)}" required></div></div>
      <label for="rn">Note for your manager (optional)</label><input id="rn" maxlength="200">
      <p class="error" id="rmsg"></p>
      <div class="row end"><button class="primary" type="submit">Send request</button></div>
    </form>
    <h2>My requests</h2>
    <div class="list">${mine.length ? mine.map((r) => `<div class="card item">
      <div class="t"><b>${trText(REQ_LABEL[r.kind])}${r.kind === 'swap' ? ` ${trText('with')} <span data-raw>${esc(mateName(r.swap_person_id))}</span>` : ''} · ${range(r)}</b>
        <span class="muted">${r.kind === 'swap' && r.status === 'pending' ? (r.swap_agreed_at ? 'Your colleague agreed. Waiting for the manager. ' : 'Waiting for your colleague to agree. ') : ''}${r.reason ? typed(reasonTxt(r.reason) + '.') : ''}${typed(r.note)}${r.status === 'declined' ? `Declined: ${esc(r.decline_reason)}` : ''}</span></div>
      ${LETTER_KINDS.includes(r.kind) && r.status === 'approved' ? `<a class="link" href="#/letter?id=${r.id}">${unsigned.has(r.id) ? trText('Decision: confirm you received it') : 'Decision'}</a>` : ''}
      <span class="pill ${r.status}">${STATUS_LABEL[r.status] || esc(r.status)}</span>
      ${sickNoteHtml(r)}${r.status === 'pending' ? `<button class="link" data-cancel="${r.id}">Cancel</button>` : ''}</div>`).join('')
      : '<p class="muted">No requests yet.</p>'}</div>`;

  let kind = 'day_off';
  const leaveHelp = () => { const y = Number(($('#rs')?.value || t).slice(0, 4)), n = y === yr + 1 && leftNext != null ? leftNext : y === yr ? left : null;
    return `${lawOn('al15') ? trText('Ask at least 15 days ahead.') + ' ' : ''}${n == null ? '' : trText('You have {n} days left for {x}.').replace('{n}', n).replace('{x}', y)}`; };
  const HELP = { day_off: '', annual_leave: '',
    sick: 'Call your manager as well. Bring the doctor\'s note (doznaka) within 3 days.', paid_leave: 'Up to 5 working days, for example for your wedding, the birth of your child or a death in the family.',
    unpaid_leave: 'Unpaid leave needs your manager\'s agreement.',
    swap: 'Your colleague agrees first, then your manager approves and the rota changes by itself.' };
  view.querySelectorAll('#rk button').forEach((b) => { b.onclick = () => {
    kind = b.dataset.k; view.querySelectorAll('#rk button').forEach((x) => x.classList.toggle('on', x === b));
    $('#rk-help').textContent = kind === 'annual_leave' ? leaveHelp() : HELP[kind] || '';
    $('#pl-box').hidden = kind !== 'paid_leave';
    $('#sw-box').hidden = kind !== 'swap'; $('#dates-box').hidden = kind === 'swap';
    $('#rs').required = kind !== 'swap'; $('#re').required = kind !== 'swap';
    const min = kind === 'sick' ? addDays(t, -7) : kind === 'annual_leave' && lawOn('al15') ? addDays(t, 15) : t;
    $('#rs').min = min; $('#re').min = min;
    if (kind === 'sick' && $('#rs').value > t) { $('#rs').value = t; $('#re').value = t; }
    if ($('#rs').value < min) { $('#rs').value = min; if ($('#re').value < min) $('#re').value = min; }
    if (kind === 'annual_leave') $('#rk-help').textContent = leaveHelp();
  }; });
  $('#rs').onchange = () => { if ($('#re').value < $('#rs').value) $('#re').value = $('#rs').value; if (kind === 'annual_leave') $('#rk-help').textContent = leaveHelp(); };
  $('#pl-r').onchange = () => pickHoliday($('#pl-r'), $('#rs'), $('#re'));
  if ($('#sw-d')) $('#sw-d').onchange = () => { const v = $('#sw-p').value; $('#sw-p').innerHTML = mateOptions($('#sw-d').value); if (!busy[$('#sw-d').value]?.has(v)) $('#sw-p').value = v; };
  $('#f-req').onsubmit = async (e) => {
    e.preventDefault();
    const btn = e.target.querySelector('button[type=submit]'); btn.disabled = true;
    try {
      if (kind === 'swap') {
        if (!$('#sw-p').value) throw new Error('Choose who takes your shift');
        const d = $('#sw-d').value;
        await q(sb.from('requests').insert({ restaurant_id: me.restaurant_id, person_id: me.person_id, kind: 'swap', start_date: d, end_date: d,
          swap_person_id: $('#sw-p').value, note: $('#rn').value.trim() || null }));
        sessionStorage.setItem('flash', trText('Swap asked. {x} agrees first, then your manager.').replace('{x}', $('#sw-p').selectedOptions[0].textContent.split(' ')[0]));
        render(); return;
      }
      if ($('#re').value < $('#rs').value) throw new Error('The end date is before the start date');
      if (kind === 'paid_leave' && !$('#pl-r').value) throw new Error('Choose the reason for paid leave');
      await q(sb.from('requests').insert({ restaurant_id: me.restaurant_id, person_id: me.person_id, kind,
        start_date: $('#rs').value, end_date: $('#re').value, note: $('#rn').value.trim() || null,
        reason: kind === 'paid_leave' ? $('#pl-r').value : null }));
      sessionStorage.setItem('flash', kind === 'sick' ? trText('Sickness recorded. Your manager is told. Bring the doctor\'s note (doznaka) when you have it.') : 'Request sent. You will see the answer here.');
      render();
    } catch (err) { $('#rmsg').textContent = plainError(err); btn.disabled = false; }
  };
  // From "Ask to swap" in My rota: the swap form opens on that shift.
  const swapDay = params?.get('swap');
  if (swapDay && $('#sw-d') && myShiftsAhead.some((x) => x.work_date === swapDay)) {
    view.querySelector('#rk [data-k="swap"]').click();
    $('#sw-d').value = swapDay; $('#sw-d').dispatchEvent(new Event('change'));
    setTimeout(() => $('#f-req')?.scrollIntoView({ block: 'start' }), 0);
  }
  bindSwapAnswers(view);
  bindSickNotes(view, mine);
  view.querySelectorAll('[data-cancel]').forEach((b) => { b.onclick = async () => {
    b.disabled = true;
    try { await q(sb.rpc('cancel_request', { req: b.dataset.cancel })); sessionStorage.setItem('flash', 'Request cancelled.'); render(); } catch (err) { fail(err); b.disabled = false; }
  }; });
}

// Swap asked of you: "I agree" / "I can't", on Today and in Days off.
const swapCard = (r, who) => `<div class="card item swapask"><div class="t"><b>${esc(trText('{x} asks you to take their shift').replace('{x}', who))}</b>
  <span>${range(r)}</span>${r.note ? `<span class="muted">${esc(r.note)}</span>` : ''}</div>
  ${r.swap_agreed_at ? `<div class="row"><span class="pill pending">${trText('You agreed. Waiting for the manager')}</span><button data-nope="${r.id}">I can't any more</button></div>` : `<div class="row"><button data-nope="${r.id}">I can't</button><button class="primary" data-agree="${r.id}">I agree</button></div>`}</div>`;
function bindSwapAnswers(view) {
  view.querySelectorAll('[data-agree]').forEach((b) => { b.onclick = async () => {
    b.disabled = true;
    try { await q(sb.rpc('agree_swap', { req: b.dataset.agree })); sessionStorage.setItem('flash', trText('Thanks. Your manager approves the swap next; you get a message when the shift is yours.')); render(); } catch (err) { fail(err); b.disabled = false; }
  }; });
  // Saying no (also after agreeing, until the manager approves): a reason is optional.
  view.querySelectorAll('[data-nope]').forEach((b) => { b.onclick = async () => {
    const row = b.closest('.row');
    if (!b.dataset.sure) {
      b.dataset.sure = '1'; b.textContent = trText('Send: I can\'t'); b.classList.add('primary');
      row.insertAdjacentHTML('afterend', `<div class="nope-why"><label for="why-${b.dataset.nope}">Reason (optional)</label><input id="why-${b.dataset.nope}" maxlength="200" placeholder="e.g. I have an exam that day"><p class="muted" style="font-size:13px;margin:4px 0 0">Your colleague sees that you cannot take the shift.</p></div>`);
      $(`#why-${b.dataset.nope}`).focus();
      return;
    }
    b.disabled = true;
    try { await q(sb.rpc('decline_swap', { req: b.dataset.nope, why: $(`#why-${b.dataset.nope}`)?.value.trim() || null })); sessionStorage.setItem('flash', 'Done. Your colleague sees that you cannot take this shift.'); render(); } catch (err) { fail(err); b.disabled = false; }
  }; });
}

// ------------------------------------------------------------------ requests (managers)
async function showRequests(params) {
  await loadHolidays();
  const mine = managedRestaurants();
  if (!mine.length) { return noAccess(); }
  view.className = 'narrowpage';
  const showAll = params.get('all') === '1';
  let query = sb.from('requests').select('id, restaurant_id, person_id, kind, start_date, end_date, note, reason, status, decline_reason, swap_agreed_at, swap_person_id, created_at')
    .in('restaurant_id', mine.map((r) => r.id)).neq('person_id', me.person_id);
  query = showAll ? query.order('created_at', { ascending: false }).limit(50) : query.eq('status', 'pending').order('start_date');
  const reqs = await withFaith(await withHealth(await q(query)));
  const pids = [...new Set(reqs.map((r) => r.person_id))];
  const allIds = [...new Set(pids.concat(reqs.map((r) => r.swap_person_id).filter(Boolean)))];
  const people = allIds.length ? await inChunks(allIds, (c) => sb.from('people').select('id, full_name').in('id', c).order('id')) : [];
  const nameOf = (id) => people.find((p) => p.id === id)?.full_name || 'Someone';
  const notice = (r) => { const n = Math.round((parseYmd(r.start_date) - parseYmd(today())) / 864e5);
    if (!(r.kind === 'annual_leave' && r.status === 'pending' && n < LEAVE_NOTICE)) return '';
    const when = n < 0 ? (n === -1 ? 'Started yesterday' : `Started ${-n} days ago`) : n === 0 ? 'Starts today' : `Starts in ${n} ${n === 1 ? 'day' : 'days'}`;
    return `<b class="warn">${when}: the law asks for the decision ${LEAVE_NOTICE} days before.</b> `; };
  const left = await leaveLeftMany(pids);
  const rname = (id) => mine.length > 1 ? ` · ${esc(mine.find((r) => r.id === id)?.name || '')}` : '';

  view.innerHTML = `<p class="eyebrow"><a href="#/">Today</a></p><div class="row"><h1 style="margin:0">Days off requests</h1><span class="spacer"></span>
      <button class="link" id="toggle">${showAll ? 'Show waiting only' : 'Show recent decisions'}</button><button id="absent">Record an absence</button></div>
    <p class="lead" style="margin-top:8px">${showAll ? 'The last 50 requests.' : 'Days off waiting for you. You decide them in Tasks.'}</p>
    <div class="list">${reqs.length ? reqs.map((r) => `<div class="card item">
      <div class="t"><b>${esc(nameOf(r.person_id))}${rname(r.restaurant_id)}</b>
        <span>${trText(REQ_LABEL[r.kind])}${r.kind === 'swap' ? ` ${trText('with')} <span data-raw>${esc(nameOf(r.swap_person_id))}</span>` : ''} · ${range(r)}</span>
        <span class="muted">${notice(r)}${r.kind === 'swap' && r.status === 'pending' ? (r.swap_agreed_at ? `${esc(nameOf(r.swap_person_id).split(' ')[0])} agreed. Approving moves the shift. ` : `Waiting for ${esc(nameOf(r.swap_person_id).split(' ')[0])} to agree. `) : ''}${r.kind === 'annual_leave' ? `<span>${left[r.person_id] ?? '–'} days left this year.</span> ` : ''}${r.reason ? typed(reasonTxt(r.reason) + '.') : ''}${typed(r.note)}${r.status === 'declined' ? `Declined: ${esc(r.decline_reason)}` : ''}</span></div>
      ${r.status === 'pending' && managedRestaurants().some((m) => m.id === r.restaurant_id) ? `<a class="btn golink" href="#/tasks?f=requests">${trText('Decide in Tasks')} ›</a>`
        : r.status === 'pending' ? `<button data-dec="${r.id}">Decline</button>${r.kind === 'swap' && !r.swap_agreed_at ? '' : `<button class="primary" data-ok="${r.id}">Approve</button>`}`
        : `${LETTER_KINDS.includes(r.kind) && r.status === 'approved' ? `<a class="link" href="#/letter?id=${r.id}">${trText(r.kind === 'annual_leave' ? 'Leave decision' : 'Absence decision')}</a>` : ''}${sickNoteHtml(r)}${r.status === 'approved' && r.kind !== 'swap' && (r.kind !== 'maternity' || me.is_group_hr) && canCorrectAt(r.restaurant_id) ? `<button class="link" data-fix="${r.id}">${trText('Correct')}</button>` : ''}<span class="pill ${r.status}">${STATUS_LABEL[r.status] || esc(r.status)}</span>`}</div>`).join('')
      : `<div class="ok">${showAll ? 'No requests yet.' : 'Nothing waiting. All requests are decided.'}</div>`}</div>`;

  $('#toggle').onclick = () => go(showAll ? '#/requests' : '#/requests?all=1');
  view.querySelectorAll('[data-fix]').forEach((b) => { b.onclick = () => { const r = reqs.find((x) => x.id === b.dataset.fix); if (r) correctSheet(r, nameOf(r.person_id)); }; });
  bindSickNotes(view, reqs);
  $('#absent').onclick = async () => {
    const staff = await allRows(() => sb.from('people').select('id, full_name, restaurant_id, end_date').in('restaurant_id', mine.map((r) => r.id)).neq('id', me.person_id).order('full_name').order('id'));
    const t = today();
    sheet.innerHTML = `<form class="card" role="dialog" aria-modal="true" aria-label="Record an absence"><h2 style="margin-top:0">Record an absence</h2>
      <label for="ab-p">Person</label><select id="ab-p" required><option value="">Choose…</option>${staff.filter((p) => !p.end_date || p.end_date >= t).map((p) => `<option value="${p.id}" data-r="${p.restaurant_id}">${esc(p.full_name)}${rname(p.restaurant_id)}</option>`).join('')}</select>
      <label for="ab-k">Type</label><select id="ab-k"><option value="sick">Sick</option><option value="paid_leave">Paid leave</option><option value="unpaid_leave">Unpaid leave</option></select>
      <p class="muted" style="font-size:13px;margin:4px 0 0">${esc(trText('Maternity leave: group HR records it, with the birth date.'))}</p>
      <div class="two"><div><label for="ab-s">From</label><input id="ab-s" type="date" value="${t}" required></div><div><label for="ab-e">To</label><input id="ab-e" type="date" value="${t}" required></div></div>
      <div id="ab-rb" hidden><label for="ab-r">Reason</label><select id="ab-r"><option value="">Choose…</option>${['Your wedding', 'Birth of your child', 'Death in the family', 'Moving house', 'Blood donation', 'Other'].map((x) => `<option value="${x}">${x}</option>`).join('')}${holidayOptions(await loadHolidays())}</select>
        <p class="muted" style="font-size:13px;margin:4px 0 0">Death in the family and blood donation don't count towards the 5 paid days a year.</p></div>
      <div id="ab-db"><label class="check" for="ab-d"${me.hr_role ? '' : ' hidden'}><input type="checkbox" id="ab-d"> <span>Doctor's note (doznaka) received</span></label>
      <label class="check" for="ab-w"><input type="checkbox" id="ab-w"> <span>Injury at work or work-related illness (paid at 100%)</span></label></div>
      <p class="muted" style="font-size:13px">Sick days are paid at 65% for the first 30 days (100% for an injury at work). From day 31 the employer pays and claims it back from RFZO. Recorded absences are approved straight away.</p>
      <p class="error" id="ab-m" role="alert"></p>
      <div class="row end" style="margin-top:12px"><button type="button" id="ab-c">Cancel</button><button class="primary" type="submit">Record</button></div></form>`;
    sheet.hidden = false; $('#ab-p', sheet).focus();
    if (!(me.is_group_hr || isOwner())) { $('#ab-s', sheet).min = addDays(t, -7); $('#ab-s', sheet).insertAdjacentHTML('afterend', `<span class="muted" style="font-size:12px">${trText('Older days: ask HR')}</span>`); }
    const close = () => { sheet.hidden = true; sheet.innerHTML = ''; $('#absent').focus(); };
    $('#ab-c', sheet).onclick = close;
    $('#ab-k', sheet).onchange = (e) => { $('#ab-rb', sheet).hidden = e.target.value !== 'paid_leave'; $('#ab-db', sheet).hidden = e.target.value !== 'sick'; };
    $('#ab-r', sheet).onchange = () => pickHoliday($('#ab-r', sheet), $('#ab-s', sheet), $('#ab-e', sheet));
    $('#ab-s', sheet).onchange = () => { if ($('#ab-e', sheet).value < $('#ab-s', sheet).value) $('#ab-e', sheet).value = $('#ab-s', sheet).value; };
    $('form', sheet).onsubmit = async (e) => {
      e.preventDefault(); e.submitter.disabled = true;
      try {
        const opt = $('#ab-p', sheet).selectedOptions[0], k = $('#ab-k', sheet).value;
        if (!opt?.value) throw new Error('Choose the person');
        if ($('#ab-e', sheet).value < $('#ab-s', sheet).value) throw new Error('The end date is before the start date');
        if (k === 'paid_leave' && !$('#ab-r', sheet).value.trim()) throw new Error('Paid leave needs a reason');
        await q(sb.from('requests').insert({ restaurant_id: opt.dataset.r, person_id: opt.value, kind: k, start_date: $('#ab-s', sheet).value, end_date: $('#ab-e', sheet).value,
          status: 'approved', decided_by: me.person_id, reason: k === 'paid_leave' ? $('#ab-r', sheet).value.trim() : null, doctor_note: k === 'sick' && $('#ab-d', sheet).checked, at_work: k === 'sick' && $('#ab-w', sheet).checked }));
        close(); sessionStorage.setItem('flash', `${REQ_LABEL[k]} recorded for ${opt.textContent}.`); go('#/requests?all=1');
      } catch (err) { $('#ab-m', sheet).textContent = plainError(err); e.submitter.disabled = false; }
    };
  };
  // Opened from Today or the rota ("Record sickness"): the sheet opens at once with Sick chosen (board 3).
  if (params.get('absent')) {
    await $('#absent').onclick();
    const k = params.get('absent'); if ($('#ab-k', sheet) && ['sick', 'paid_leave', 'unpaid_leave'].includes(k)) { $('#ab-k', sheet).value = k; $('#ab-k', sheet).onchange({ target: $('#ab-k', sheet) }); }
    const who = params.get('p'); if (who && $('#ab-p', sheet)?.querySelector(`option[value="${CSS.escape(who)}"]`)) $('#ab-p', sheet).value = who;
    const d = params.get('d'); if (isYmd(d)) { $('#ab-s', sheet).value = d; $('#ab-e', sheet).value = d; }
  }
  const decide = async (id, patch, b) => {
    b.disabled = true;
    try { await decideRequest(id, patch); render(); }
    catch (err) { fail(err); b.disabled = false; }
  };
  view.querySelectorAll('[data-ok]').forEach((b) => { b.onclick = () => decide(b.dataset.ok, { status: 'approved' }, b); });
  view.querySelectorAll('[data-dec]').forEach((b) => { b.onclick = () => {
    askDecline(async (why) => { await decideRequest(b.dataset.dec, { status: 'declined', decline_reason: why }); render(); });
  }; });
}


// ------------------------------------------------------------------ leave decision letter (rešenje), printable
const LEAVE_NOTICE = 15;
const p2 = (n) => String(n).padStart(2, '0');
const srDate = (s) => { const d = parseYmd(s); return `${p2(d.getDate())}.${p2(d.getMonth() + 1)}.${d.getFullYear()}.`; };
const fullStop = (s) => (s.endsWith('.') ? s : s + '.');
const srStamp = (ts) => srDate(new Date(ts).toLocaleDateString('en-CA', { timeZone: 'Europe/Belgrade' }));
// A tap plus the person's PIN (managers: their 2-step session) to sign that they received or agree to something.
function askPinSign(title, text, done) {
  const pin = !hasManagerRole();
  sheet.innerHTML = `<form class="card" role="dialog" aria-modal="true" aria-label="${esc(title)}"><h2 style="margin-top:0">${esc(title)}</h2>
    <p>${text}</p>
    ${pin ? '<label for="sg-pin">Your PIN</label><input id="sg-pin" type="password" inputmode="numeric" pattern="[0-9]{4,6}" maxlength="6" required autocomplete="off">' : ''}
    <p class="error" id="sg-m" role="alert"></p>
    <div class="row end" style="margin-top:16px"><button class="link" type="button" id="sg-no">Back</button><button class="primary" type="submit">Confirm</button></div></form>`;
  sheet.hidden = false; (pin ? $('#sg-pin', sheet) : $('button[type=submit]', sheet)).focus();
  const close = () => { sheet.hidden = true; sheet.innerHTML = ''; };
  $('#sg-no', sheet).onclick = close;
  sheet.onclick = (e) => { if (e.target === sheet) close(); };
  $('form', sheet).onsubmit = async (e) => {
    e.preventDefault(); const b = $('button[type=submit]', sheet); b.disabled = true;
    try { await done(pin ? $('#sg-pin', sheet).value.trim() : null); close(); } catch (err) { $('#sg-m', sheet).textContent = plainError(err); b.disabled = false; }
  };
}
// ------------------------------------------------------------------ forms (HR phase 3): starter checks and monthly HR feedback
const srLang = () => (localStorage.getItem('lang') || 'sr') === 'sr';
const noteTxt = (n) => (SERVER_NOTE.test(n || '') ? trText(n) : n || '');
// The stored paid-leave reason (a form option) in the screen language; anything typed stays as it is.
const REASON_SR = { 'Your wedding': 'Venčanje', 'Birth of your child': 'Rođenje deteta', 'Death in the family': 'Smrt u porodici', 'Moving house': 'Selidba', 'Blood donation': 'Davanje krvi', Other: 'Drugo' };
const reasonTxt = (r) => (srLang() && REASON_SR[r]) || r;
// The name of a religious holiday shows a faith, so it is kept apart: the database gives it to the person, to whoever
// decides the request and to group HR. Everyone else sees "Religious holiday".
REASON_SR['Religious holiday'] = 'Verski praznik';
async function withFaith(rows) {
  const ids = (rows || []).filter((r) => r.reason === 'Religious holiday').map((r) => r.id);
  if (!ids.length) return rows;
  const got = await inChunks(ids, (c) => sb.from('request_faith').select('request_id, holiday, holiday_sr').in('request_id', c).order('request_id')).catch(() => []);
  for (const r of rows) {
    const f = got.find((x) => x.request_id === r.id);
    if (!f) continue;
    r.reason = `Religious holiday: ${f.holiday}`;
    REASON_SR[r.reason] = `Verski praznik: ${f.holiday_sr}`;
  }
  return rows;
}
// Religious holidays (paid, outside the 5 days): HR's list, read once.
let holidayList = null;
async function loadHolidays(again) {
  if (!holidayList || again) holidayList = (await q(sb.from('religious_holidays').select('id, year, name_en, name_sr, first_day, last_day').order('year').order('first_day')).catch(() => null)) || [];
  for (const h of holidayList) REASON_SR[`Religious holiday: ${h.name_en}`] = `Verski praznik: ${h.name_sr}`;
  return holidayList;
}
const holidayDates = (h) => (h.first_day ? `${fullDate(h.first_day)}${h.last_day !== h.first_day ? ` – ${fullDate(h.last_day)}` : ''}` : `${h.year}, ${trText('your own day')}`);
function holidayOptions(list) {
  const t = today(), seen = new Set();
  const next = list.filter((h) => h.year >= Number(t.slice(0, 4)) && (!h.last_day || h.last_day >= addDays(t, -7)))
    .filter((h) => h.first_day || (!seen.has(h.name_en) && seen.add(h.name_en)));
  return next.length ? `<optgroup label="${esc(trText('Religious holiday (paid, not one of the 5 days)'))}">${next.map((h) =>
    `<option value="${esc(`Religious holiday: ${h.name_en}`)}" data-s="${h.first_day || ''}" data-e="${h.last_day || ''}" data-raw>${esc(srLang() ? h.name_sr : h.name_en)}${h.first_day ? ` · ${esc(holidayDates(h))}` : ''}</option>`).join('')}</optgroup>` : '';
}
const pickHoliday = (sel, from, to) => { const o = sel.selectedOptions[0]; if (o?.dataset.s) { from.value = o.dataset.s; to.value = o.dataset.e; } };
// What was typed or stored, in its own element so the sentences around it still translate.
const typed = (s) => (s ? `<span data-raw>${esc(s)}</span> ` : '');
const fLabel = (f) => (srLang() && f.label_sr) || f.label;
const FORM_STAGE = { day30: '30 days in', probation: 'Probation ends in 14 days' };
async function showForm(params) {
  view.className = 'narrowpage';
  const id = params.get('id') || '';
  const back = hrRestaurants().length ? ['#/hr/forms', 'Manager feedback'] : ['#/', 'Today'];
  const [e] = await q(sb.from('form_entries').select('*, form_templates(key, title, title_sr), people!form_entries_person_id_fkey(full_name, job_title), filler:people!form_entries_filled_by_fkey(full_name)').eq('id', id)).catch(() => []);
  if (!e) return gonePage('This form is not available', 'It may be done already, or it is for another restaurant.', back);
  if (e.kind === 'audit') return showAuditForm(e);
  if (e.kind === 'checklist') return go(`#/checklists?r=${e.restaurant_id}`);
  const done = e.status === 'done', canFix = isHrOf(e.restaurant_id);
  const editable = !done || canFix;
  const title = (srLang() && e.form_templates?.title_sr) || e.form_templates?.title || 'Form';
  const sub = [e.people?.full_name, e.people?.job_title, FORM_STAGE[e.stage] ? trText(FORM_STAGE[e.stage]) : e.stage, (me.restaurants || []).find((r) => r.id === e.restaurant_id)?.name].filter(Boolean);
  const field = (f) => { const v = e.answers?.[f.id] ?? ''; const req = f.required ? ' <span class="muted">*</span>' : '';
    if (f.type === 'choice') return `<fieldset class="choice" style="border:0;padding:0;margin:0 0 14px"><legend class="lbl" data-raw style="padding:0;margin-bottom:6px">${esc(fLabel(f))}${req}</legend>${f.options.map((o) =>
      `<label class="check"><input type="radio" name="f-${esc(f.id)}" value="${esc(o)}" ${v === o ? 'checked' : ''} ${editable ? '' : 'disabled'}> ${esc(trText(o))}</label>`).join('')}</fieldset>`;
    return `<label for="f-${esc(f.id)}" data-raw>${esc(fLabel(f))}${req}</label><textarea id="f-${esc(f.id)}" rows="3" maxlength="2000" ${editable ? '' : 'disabled'}>${esc(v)}</textarea>`; };
  view.innerHTML = `<p class="eyebrow"><a href="${back[0]}">${esc(trText(back[1]))}</a></p><h1 data-raw>${esc(title)}</h1>
    <p class="muted" data-raw>${sub.map(esc).join(' · ')}</p>
    ${done ? `<div class="ok">${esc(trText('Done'))}: ${esc(e.filler?.full_name || '')}, ${fullDate((e.filled_at || '').slice(0, 10))}</div>` : `<p class="muted">${esc(trText('Due'))} ${fullStop(fullDate(e.due_on))} ${esc(trText('Only you, the GM and HR see the answers.'))}</p>`}
    <form id="fm" class="card">${(e.fields || []).map(field).join('')}
      <p class="error" id="fm-m" role="alert"></p>
      ${editable ? `<div class="row end"><button class="primary" type="submit">${esc(trText(done ? 'Save correction' : 'Done'))}</button></div>` : ''}</form>`;
  if (!editable) return;
  $('#fm').onsubmit = async (ev) => {
    ev.preventDefault(); const b = $('#fm button[type=submit]'); b.disabled = true; $('#fm-m').textContent = '';
    const ans = {};
    for (const f of e.fields || []) {
      const v = f.type === 'choice' ? view.querySelector(`input[name="f-${CSS.escape(f.id)}"]:checked`)?.value : $(`#f-${CSS.escape(f.id)}`)?.value.trim();
      if (v) ans[f.id] = v;
    }
    try { await q(sb.rpc('save_form', { entry: e.id, ans, finish: true })); sessionStorage.setItem('flash', trText('Saved. Thank you.')); go(back[0] === '#/hr/forms' ? `#/hr/forms?r=${e.restaurant_id}` : '#/'); }
    catch (err) { $('#fm-m').textContent = plainError(err); b.disabled = false; }
  };
}
async function showHrForms(params) {
  if (!hrGuard()) return;
  const pick = hrPick(params);
  const ids = pick.chosen.map((r) => r.id);
  await q(sb.rpc('forms_due')).catch(() => 0);
  const rows = await allRows(() => sb.from('form_entries').select('id, restaurant_id, stage, due_on, status, filled_at, answers, form_templates(key, title), people!form_entries_person_id_fkey(full_name)')
    .in('restaurant_id', ids).eq('kind', 'hr').gte('due_on', addDays(today(), -365)).order('due_on', { ascending: false }).order('id'));
  const open = rows.filter((r) => r.status === 'open'), done = rows.filter((r) => r.status === 'done');
  const brief = (r) => r.form_templates?.key === 'starter_check' ? [r.answers?.meets && `${trText('Meets expectations?')} ${trText(r.answers.meets)}`, r.answers?.decision && trText(r.answers.decision)].filter(Boolean).join(' · ')
    : (r.answers?.issues || '').slice(0, 90);
  const table = (list) => `<div class="grid-wrap"><table class="board"><thead><tr><th>${trText('Form')}</th><th>${trText('About')}</th>${pick.rsel === 'all' ? `<th>${trText('Restaurant')}</th>` : ''}<th>${trText('Due')}</th><th>${trText('Answer')}</th></tr></thead><tbody>
    ${list.map((r) => `<tr><td><a href="#/form?id=${r.id}">${esc(trText(r.form_templates?.title || ''))}</a></td><td data-raw>${esc(r.people?.full_name || r.stage)}${FORM_STAGE[r.stage] ? ` <span class="muted">${esc(trText(FORM_STAGE[r.stage]))}</span>` : ''}</td>
      ${pick.rsel === 'all' ? `<td>${esc(pick.rn(r.restaurant_id))}</td>` : ''}<td class="${r.status === 'open' && r.due_on < today() ? 'bad' : ''}">${fullDate(r.due_on)}</td><td class="wrap" data-raw>${esc(brief(r))}</td></tr>`).join('')}</tbody></table></div>`;
  view.innerHTML = `${hrHead(trText('Manager feedback'), '/hr/forms', pick)}<p class="subtabs"><a href="#/people?r=${encodeURIComponent(pick.rsel || '')}">‹ ${trText('All people')}</a></p>
    ${hrFilters('/hr/forms', pick, null, { periods: false })}
    <p class="muted">${esc(trText('New starter checks (30 days in and 14 days before probation ends) and the monthly HR feedback. Managers fill them in from Today.'))}</p>
    <h2>${trText('Waiting')} <span class="muted" style="font-weight:300">${open.length}</span></h2>${open.length ? table(open) : `<div class="card"><p style="margin:0">${trText('Nothing waiting.')}</p></div>`}
    <h2>${trText('Done')} <span class="muted" style="font-weight:300">${done.length}</span></h2>${done.length ? table(done) : `<div class="card"><p style="margin:0">${trText('None yet.')}</p></div>`}`;
  bindHrFilters('/hr/forms', pick, hrPeriod(params), '');
}
// ------------------------------------------------------------------ package V: opening and closing checklists, incidents and maintenance
const CHECK_TITLE = { opening: 'Opening checklist', closing: 'Closing checklist', kitchen_opening: 'Kitchen opening checklist', kitchen_closing: 'Kitchen closing checklist' };
const CHECK_KINDS = ['opening', 'kitchen_opening', 'closing', 'kitchen_closing'];
const checkPart = (which) => String(which).replace('kitchen_', '');
const numBad = (f, v) => v !== undefined && v !== '' && ((f.min != null && Number(v) < Number(f.min)) || (f.max != null && Number(v) > Number(f.max)));
const itemBad = (f, ans) => (f.type === 'number' ? numBad(f, ans[f.id]) : ans[f.id] === 'no');
const rangeText = (f) => `${f.min ?? ''}${f.min != null && f.max != null ? ' … ' : ''}${f.max ?? ''} ${f.unit || ''}`.trim();
const answerText = (f, v) => (v === undefined || v === '' ? '–' : f.type === 'number' ? `${esc(v)} ${esc(f.unit || '')}` : trText(v === 'yes' ? 'Yes' : 'No'));
// Which checklist Today asks for: opening until 12:00, closing from 18:00 (and after midnight), Belgrade time.
const checklistNow = () => { const h = Number(nowBG().slice(11, 13)); return h >= 18 || h < 6 ? 'closing' : h < 12 ? 'opening' : null; };
const myChecklists = () => q(sb.rpc('today_checklists')).then((x) => (Array.isArray(x) ? x : [])).catch(() => []);
const myIssues = () => q(sb.rpc('issues_list')).then((x) => ({ places: x?.places || [], issues: x?.issues || [], hidden: x?.injuries_hidden || {} })).catch(() => ({ places: [], issues: [], hidden: {} }));
const isProblem = (f, ans) => (f.type === 'number' ? numBad(f, ans[f.id]) : !!f.alert && ans[f.id] === 'no');
const outOfRange = (c) => (c.fields || []).filter((f) => isProblem(f, c.answers || {})).length;
const outText = (n) => trText(`${n} ${n === 1 ? 'problem' : 'problems'}`);
const checkState = (c) => { const n = outOfRange(c), who = `<span data-raw>${esc(c.by || '')}</span> ${c.at ? hhmm(belgradeTime(c.at)) : ''}`;
  if (!c.done) return `${trText('Not done yet')}${n ? ` · <b class="bad">${outText(n)}</b>` : ''}`;
  return n ? `<b class="bad">${trText('Done')} - ${outText(n)}</b>: ${who}` : `${trText('Done')}: ${who}`; };
const issueTitle = (i) => (srLang() && i.title_sr) || i.title;
// what closed it: a person's words as typed; the automatic note translated
const closeNoteHtml = (i) => (i.closed_note === 'Withdrawn: mis-tap' ? `<span>${trText('Withdrawn: mis-tap')}</span>` : `<span data-raw>${esc(i.closed_note || '')}</span>`);
const actNow = (i) => i.details_due || i.injury || (i.urgent && (i.kind === 'maintenance' || i.category === 'food_safety'));
const checkHref = (c) => `#/checklists?r=${c.restaurant_id}&k=${c.which}`;
const ISSUE_CAT = { food_safety: 'Food safety', accident: 'Accident or injury', security: 'Security', equipment: 'Equipment or building', other: 'Other' };
const issuePills = (i) => `<span class="pill ${i.injury ? 'declined' : 'pending'}">${trText(i.kind === 'maintenance' ? 'Repair' : 'Incident')}</span>${i.injury ? `<span class="pill declined">${trText('Injury')}</span>` : ''}${i.urgent && i.status === 'open' ? `<span class="pill declined">${trText('Act now')}</span>` : ''}<span class="pill">${trText(ISSUE_CAT[i.category] || 'Other')}</span>`;
const issuesLink = () => `<a class="card item linkcard" href="#/issues"><div class="t"><b>${trText('Incidents and repairs')}</b><span class="muted">${trText('Report something broken or an accident')}</span></div><span class="chev">›</span></a>`;
// Inbox lines: today's checklists not done, open incidents (injury: act now), open repairs (this week).
function opsItems(lists, issues, ids) {
  const bd = businessDay(), h = Number(nowBG().slice(11, 13)), many = ids.length > 1, out = [];
  const at = (name) => (many ? `<span data-raw>${esc(name)}</span>: ` : '');
  for (const c of lists) {
    if (c.done || !ids.includes(c.restaurant_id)) continue;
    if (checkPart(c.which) === 'closing' ? !(h >= 18 || h < 6) : h < 6) continue;
    out.push(inboxItem('checklist', bd, { href: checkHref(c), title: `${at(c.restaurant)}${trText(CHECK_TITLE[c.which])}`, sub: trText('Not done yet'), tag: trText('To do') }));
  }
  for (const i of issues) {
    if (i.status !== 'open' || !ids.includes(i.restaurant_id)) continue;
    const since = dayOf(i.created_at);
    out.push(inboxItem(actNow(i) ? 'injury' : i.kind === 'maintenance' ? 'repair' : 'incident', since, { href: `#/issues?r=${i.restaurant_id}`,
      title: `${at(i.restaurant)}${i.details_due && i.can_details !== false ? `${trText('Add incident details')}: ` : ''}<span data-raw>${esc(issueTitle(i))}</span>`,
      sub: trText(i.done_by ? 'Waiting for a second check' : i.category === 'food_safety' && i.urgent ? 'Food safety' : i.kind === 'maintenance' ? 'Repair' : i.injury ? 'Incident with injury' : 'Incident'), tag: trText(i.details_due && i.can_details !== false ? 'To do' : 'Still open') }));
  }
  return out;
}
async function showChecklists(params) {
  view.className = 'narrowpage';
  const all = await myChecklists();
  const head = `<p class="eyebrow"><a href="#/">${trText('Today')}</a></p><h1>${trText('Checklists')}</h1>`;
  if (!all.length) { view.innerHTML = `${head}<div class="notice">${trText('Checklists are for people on shift today and for managers.')}</div>`; return; }
  const places = [...new Map(all.map((c) => [c.restaurant_id, c.restaurant]))];
  const want = oneRestaurant(places.map(([id, name]) => ({ id, name })), params.get('r'), 'Checklists');
  if (want === null) return;
  const rid = [want, currentRestaurant()?.id].find((x) => places.some(([id]) => id === x)) || places[0][0];
  const k = CHECK_KINDS.includes(params.get('k')) ? params.get('k') : checklistNow() || (Number(nowBG().slice(11, 13)) < 15 ? 'opening' : 'closing');
  const c = all.find((x) => x.restaurant_id === rid && x.which === k);
  if (!c) return gonePage('This checklist is not available', 'It is not set up for this restaurant.', ['#/', 'Today']);
  const mgr = isManagerOf(rid), editable = !c.done || mgr, ans = { ...c.answers };
  const was = (f) => (c.corrected_at && c.original && (c.original[f.id] !== c.answers[f.id] || (c.original[f.id + '_note'] || '') !== (c.answers[f.id + '_note'] || ''))
    ? `<p class="muted waswas">${trText('Was')}: ${answerText(f, c.original[f.id])}${c.original[f.id + '_note'] ? `, <span data-raw>${esc(c.original[f.id + '_note'])}</span>` : ''}</p>` : '');
  const note = (f) => `<div class="more" ${itemBad(f, ans) ? '' : 'hidden'}><input type="text" maxlength="200" data-note aria-label="${esc(trText('Short note: what is wrong?'))}" placeholder="${esc(trText('Short note: what is wrong?'))}" value="${esc(ans[f.id + '_note'] || '')}" ${editable ? '' : 'disabled'}></div>`;
  const item = (f) => (f.type === 'number'
    ? `<div class="auditem${numBad(f, ans[f.id]) ? ' a-no' : ans[f.id] !== undefined ? ' a-yes' : ''}" data-id="${esc(f.id)}"><div class="lbl" data-raw>${esc(fLabel(f))}</div>
    <div class="numrow"><input type="text" inputmode="text" autocomplete="off" maxlength="9" class="ck-num" data-num aria-label="${esc(fLabel(f))}" value="${esc(ans[f.id] ?? '')}" ${editable ? '' : 'disabled'}><span>${esc(f.unit || '')}</span><span class="muted">${f.min != null || f.max != null ? `${trText('Allowed')}: ${esc(rangeText(f))}` : ''}${f.optional ? ` · ${trText('only if it applies')}` : ''}</span></div>${note(f)}${was(f)}</div>`
    : `<div class="auditem${ans[f.id] ? ' a-' + ans[f.id] : ''}" data-id="${esc(f.id)}"><div class="lbl" data-raw>${esc(fLabel(f))}</div>
    <div class="seg aseg" role="radiogroup" aria-label="${esc(fLabel(f))}">${[['yes', 'Yes'], ['no', 'No']].map(([v, t]) => `<button type="button" role="radio" aria-checked="${ans[f.id] === v}" class="${ans[f.id] === v ? 'on' : ''}" data-a="${v}" ${editable ? '' : 'disabled'}>${trText(t)}</button>`).join('')}</div>
    ${note(f)}${was(f)}</div>`);
  const editRow = (f) => `<div class="card" data-row data-iid="${esc(f.id || '')}" style="padding:10px;margin-bottom:8px"><label>${trText('English')}<input type="text" maxlength="200" data-en value="${esc(f.label || '')}"></label>
    <label>${trText('Serbian')}<input type="text" maxlength="200" data-sr value="${esc(f.label_sr || '')}"></label>
    <label>${trText('Answer')}<select data-type><option value="yesno">${trText('Yes or No')}</option><option value="number" ${f.type === 'number' ? 'selected' : ''}>${trText('A number with limits')}</option></select></label>
    <label class="check alertset" ${f.type === 'number' ? 'hidden' : ''}><input type="checkbox" data-alert ${f.alert ? 'checked' : ''}> <span>${trText('“No” is a problem: tell the managers')}</span></label>
    <div class="row numset" ${f.type === 'number' ? '' : 'hidden'} style="gap:8px"><label>${trText('Unit')}<input type="text" maxlength="10" size="5" data-unit value="${esc(f.unit || '')}"></label><label>${trText('Lowest')}<input type="text" inputmode="text" size="5" data-min value="${esc(f.min ?? '')}"></label><label>${trText('Highest')}<input type="text" inputmode="text" size="5" data-max value="${esc(f.max ?? '')}"></label></div>
    <button type="button" class="link" data-del>${trText('Remove')}</button></div>`;
  view.innerHTML = `${head}
    ${placePick(places, rid, (id) => `#/checklists?r=${id}&k=${k}`)}
    <p class="subtabs">${CHECK_KINDS.filter((w) => all.some((y) => y.restaurant_id === rid && y.which === w)).map((w) => { const x = all.find((y) => y.restaurant_id === rid && y.which === w); return `<a href="#/checklists?r=${rid}&k=${w}" class="${w === k ? 'on' : ''}">${trText(CHECK_TITLE[w])}${x?.done ? ' ✓' : ''}</a>`; }).join(' · ')}</p>
    ${mgr || canSeeChecks(rid) ? `<p><a href="#/checkhistory?r=${rid}">${trText('Past days and printing')}</a></p>` : ''}
    ${c.done ? `<div class="${outOfRange(c) ? 'notice' : 'ok'}">${checkState(c)}${c.corrected_at ? `<br>${trText('Corrected by')} <span data-raw>${esc(c.corrected_by || '')}</span> ${hhmm(belgradeTime(c.corrected_at))}` : ''}</div>` : ''}
    <section class="audsec">${c.fields.map(item).join('')}</section>
    <p class="error" id="ck-m" role="alert"></p><p class="muted" id="ck-s" aria-live="polite" style="font-size:13px"></p>
    ${c.done ? '' : `<div class="row end"><button type="button" class="primary" id="ck-fin">${trText('Finish')}</button></div>`}
    ${c.can_edit ? `<details class="card fold" id="ck-ed"><summary>${trText('Edit items')}</summary><p class="muted">${trText('A checklist already started today keeps its items.')}</p><div id="ck-rows">${c.items.map(editRow).join('')}</div>
      <div class="row"><button type="button" id="ck-add">${trText('Add item')}</button><span class="spacer"></span><button type="button" class="primary" id="ck-save">${trText('Save items')}</button></div><p class="error" id="ck-em" role="alert"></p></details>` : ''}`;
  if (c.can_edit) {
    const bindDel = () => { view.querySelectorAll('[data-del]').forEach((b) => { b.onclick = () => b.closest('[data-row]').remove(); });
      view.querySelectorAll('[data-type]').forEach((t) => { t.onchange = () => { $('.numset', t.closest('[data-row]')).hidden = t.value !== 'number'; $('.alertset', t.closest('[data-row]')).hidden = t.value === 'number'; }; }); };
    bindDel();
    $('#ck-add').onclick = () => { $('#ck-rows').insertAdjacentHTML('beforeend', editRow({})); bindDel(); };
    $('#ck-save').onclick = async (e) => {
      e.target.disabled = true; $('#ck-em').textContent = '';
      const num = (v) => v.trim().replace(',', '.');
      const items = [...view.querySelectorAll('[data-row]')].map((r) => ({ id: r.dataset.iid, label: $('[data-en]', r).value.trim(), label_sr: $('[data-sr]', r).value.trim(),
        type: $('[data-type]', r).value, unit: $('[data-unit]', r).value.trim(), min: num($('[data-min]', r).value), max: num($('[data-max]', r).value),
        alert: $('[data-alert]', r).checked, optional: !!c.items.find((x) => x.id === r.dataset.iid)?.optional })).filter((x) => x.label || x.label_sr);
      try { await q(sb.rpc('set_checklist_items', { p_rid: rid, p_which: k, p_items: items })); sessionStorage.setItem('flash', trText('Items saved.')); render(); }
      catch (err) { $('#ck-em').textContent = trText(plainError(err)); e.target.disabled = false; }
    };
  }
  if (!editable) return;
  // Each tick is saved at once, one after the other; only what changed is sent.
  let saving = Promise.resolve();
  const save = (delta, finish = false) => { const run = saving.catch(() => {}).then(() => q(sb.rpc('save_checklist', { p_rid: rid, p_which: k, p_ans: delta, p_finish: finish }))); saving = run; return run; };
  const tick = (delta) => save(delta).then(() => { $('#ck-m').textContent = ''; $('#ck-s').textContent = trText('Saved as you go.'); }).catch((err) => { $('#ck-m').textContent = trText(plainError(err)); });
  view.querySelectorAll('.auditem').forEach((row) => {
    const id = row.dataset.id, f = c.fields.find((x) => x.id === id), nt = $('[data-note]', row), num = $('[data-num]', row);
    const paint = () => { const bad = itemBad(f, ans); row.className = `auditem${ans[id] === undefined || ans[id] === '' ? '' : bad ? ' a-no' : ' a-yes'}`; $('.more', row).hidden = !bad; return bad; };
    row.querySelectorAll('[data-a]').forEach((b) => { b.onclick = () => {
      ans[id] = b.dataset.a;
      row.querySelectorAll('[data-a]').forEach((x) => { x.classList.toggle('on', x === b); x.setAttribute('aria-checked', String(x === b)); });
      const bad = paint();
      if (!c.done || !bad) tick({ [id]: b.dataset.a }); else nt.focus();
    }; });
    if (num) num.onchange = () => {
      const v = num.value.trim().replace(',', '.');
      if (v && !/^-?\d{1,6}(\.\d{1,2})?$/.test(v)) { $('#ck-m').textContent = trText('Type a number.'); return; }
      ans[id] = v; num.value = v; const bad = paint();
      if (!c.done || !bad || (ans[id + '_note'] || '').length >= 2) tick({ [id]: v }); else nt.focus();
    };
    nt.onchange = () => { ans[id + '_note'] = nt.value.trim(); tick({ [id]: ans[id] ?? '', [id + '_note']: ans[id + '_note'] }); };
  });
  if ($('#ck-fin')) $('#ck-fin').onclick = async (e) => {
    e.target.disabled = true; $('#ck-m').textContent = '';
    const delta = {};
    view.querySelectorAll('.auditem').forEach((row) => { const id = row.dataset.id; const n = $('[data-num]', row); if (n) ans[id] = n.value.trim().replace(',', '.'); if (ans[id]) delta[id] = ans[id]; delta[id + '_note'] = $('[data-note]', row).value.trim(); });
    const stop = (msg, f) => { $('#ck-m').textContent = `${trText(msg)}${f ? ` ${fLabel(f)}` : ''}`; e.target.disabled = false; };
    const left = c.fields.find((f) => !f.optional && !delta[f.id]); if (left) return stop('Answer every item first.', left);
    const bare = c.fields.find((f) => itemBad(f, delta) && delta[f.id + '_note'].length < 2); if (bare) return stop('Add a short note to:', bare);
    try { await save(delta, true); sessionStorage.setItem('flash', trText('Saved. Thank you.')); render(); }
    catch (err) { $('#ck-m').textContent = trText(plainError(err)); e.target.disabled = false; }
  };
}
const canSeeHistory = (rid) => isManagerOf(rid) || !!me?.is_group_hr || isOwner();
// Round 6: a kitchen lead reads the kitchen lists' history too.
const canSeeChecks = (rid) => canSeeHistory(rid) || !!auditPlace(rid)?.keys?.includes('audit_kitchen');
// Round 5: past days, month by month, with missed days flagged; prints on A4.
const limitWord = (t) => (['removed', 'alert on No', 'no alert'].includes(t) ? trText(t) : t);
async function showCheckHistory(params) {
  view.className = 'narrowpage checkhist';
  const places = (me.restaurants || []).filter((r) => r.kind !== 'head_office' && canSeeChecks(r.id));
  if (!places.length) return noAccessPage();
  const want = oneRestaurant(places, params.get('r'), 'Checklist history');
  if (want === null) return;
  const rid = places.find((r) => r.id === want)?.id || places.find((r) => r.id === currentRestaurant()?.id)?.id || places[0].id;
  const month = /^\d{4}-\d{2}$/.test(params.get('m') || '') ? params.get('m') : businessDay().slice(0, 7);
  const h = await q(sb.rpc('checklist_history', { p_rid: rid, p_month: `${month}-01` }));
  const lists = h?.lists || [], days = h?.days || [];
  const step = (n) => { const d = parseYmd(`${month}-01`); d.setMonth(d.getMonth() + n); return `#/checkhistory?r=${rid}&m=${ymd(d).slice(0, 7)}`; };
  let missed = 0;
  const one = (d, l) => {
    const e = d.lists?.[l.which];
    if (!e || !e.done) {
      if (d.day < l.since || d.closed) return '';
      if (d.day >= h.today) return `<p class="muted">${trText(CHECK_TITLE[l.which])}: ${trText('Not done yet')}</p>`;
      missed++;
      return `<p><span class="pill declined">${trText('Missed')}</span> ${trText(CHECK_TITLE[l.which])}</p>`;
    }
    const lines = e.fields.filter((f) => itemBad(f, e.answers) || f.type === 'number' || (e.original && e.original[f.id] !== e.answers[f.id])).map((f) => `<li${itemBad(f, e.answers) ? ' class="bad"' : ''}><span data-raw>${esc(fLabel(f))}</span>: <b>${answerText(f, e.answers[f.id])}</b>${f.type === 'number' && (f.min != null || f.max != null) ? ` <span class="muted">(${trText('Allowed')}: <span data-raw>${esc(rangeText(f))}</span>)</span>` : ''}${e.answers[f.id + '_note'] ? `, <span data-raw>${esc(e.answers[f.id + '_note'])}</span>` : ''}${e.original && (e.original[f.id] !== e.answers[f.id] || (e.original[f.id + '_note'] || '') !== (e.answers[f.id + '_note'] || '')) ? ` <span class="muted">(${trText('Was')}: ${answerText(f, e.original[f.id])}${e.original[f.id + '_note'] ? `, <span data-raw>${esc(e.original[f.id + '_note'])}</span>` : ''})</span>` : ''}</li>`).join('');
    return `<p><b>${trText(CHECK_TITLE[l.which])}</b> · <span data-raw>${esc(e.by || '')}</span> ${e.at ? hhmm(belgradeTime(e.at)) : ''}${e.corrected_at ? ` · ${trText('Corrected by')} <span data-raw>${esc(e.corrected_by || '')}</span> ${dayLabel(belgradeTime(e.corrected_at).slice(0, 10))} ${hhmm(belgradeTime(e.corrected_at))}` : ''}</p>${lines ? `<ul>${lines}</ul>` : ''}`;
  };
  const body = days.map((d) => { const x = lists.map((l) => one(d, l)).join(''); return `<div class="card chday"><h3>${dayLabel(d.day)}${d.closed ? ` · ${trText('Closed all day')}` : ''}</h3>${x}</div>`; }).join('');
  view.innerHTML = `<p class="eyebrow noprint"><a href="#/checklists?r=${rid}">${trText('Checklists')}</a></p>
    <h1>${trText('Checklist history')}</h1><p><b data-raw>${esc(h?.restaurant || '')}</b> · ${parseYmd(`${month}-01`).toLocaleDateString(srLang() ? 'sr-Latn-RS' : 'en-GB', { month: 'long', year: 'numeric' })}</p>
    ${places.length > 1 ? placePick(places.map((r) => [r.id, r.name]), rid, (id) => `#/checkhistory?r=${id}&m=${month}`) : ''}
    <div class="row noprint"><a href="${step(-1)}">‹ ${trText('Month before')}</a><a href="${step(1)}">${trText('Month after')} ›</a><span class="spacer"></span><button type="button" id="ch-print">${trText('Print')}</button></div>
    <p>${missed ? `<span class="pill declined">${trText('Missed: {n}').replace('{n}', missed)}</span>` : days.length ? trText('No list missed.') : ''}</p>
    <p class="muted" style="font-size:13px">${trText('Each day shows who signed, every reading, everything not right and every correction. Items not listed were answered Yes.')}</p>
    ${h?.changes?.length ? `<div class="card"><h3>${trText('Changes to limits')}</h3><ul>${h.changes.map((x) => `<li>${dayLabel(belgradeTime(x.at).slice(0, 10))} ${hhmm(belgradeTime(x.at))} · ${trText(CHECK_TITLE[x.which] || '')} · <span data-raw>${esc((srLang() && x.label_sr) || x.label)}</span>: <b>${esc(limitWord(x.old))}</b> → <b>${esc(limitWord(x.new))}</b> · <span data-raw>${esc(x.by || '')}</span></li>`).join('')}</ul></div>` : ''}
    ${body || `<div class="notice">${trText('Nothing recorded for this month.')}</div>`}`;
  $('#ch-print').onclick = () => window.print();
}
async function showIssues(params) {
  view.className = 'narrowpage';
  const { places, issues, hidden } = await myIssues();
  const head = `<p class="eyebrow"><a href="#/">${trText('Today')}</a></p><h1>${trText('Incidents and repairs')}</h1>`;
  if (!places.length && !issues.length && !Object.keys(hidden).length) { view.innerHTML = `${head}<div class="notice">${trText('There is no restaurant for you to report about.')}</div>`; return; }
  const want = places.length ? oneRestaurant(places, params.get('r'), 'Incidents and repairs') : undefined;
  if (want === null) return;
  const rid = places.find((p) => p.id === want)?.id || places.find((p) => p.id === currentRestaurant()?.id)?.id || places[0]?.id;
  const list = issues.filter((i) => !rid || i.restaurant_id === rid);
  const mgr = !!places.find((p) => p.id === rid)?.manager;
  const open = list.filter((i) => i.status === 'open');
  const when = (t) => `${dayLabel(belgradeTime(t).slice(0, 10))} ${hhmm(belgradeTime(t))}`;
  const card = (i) => `<div class="card" style="margin-bottom:10px"><div class="row" style="gap:6px;flex-wrap:wrap">${issuePills(i)}</div>
    <p style="margin:6px 0 2px"><b data-raw>${esc(issueTitle(i))}</b></p>${i.detail ? `<p style="margin:0 0 4px;white-space:pre-wrap" data-raw>${esc(i.detail)}</p>` : ''}
    <p class="muted" style="margin:0;font-size:13px">${i.by ? `<span data-raw>${esc(i.by)}</span> · ` : ''}${when(i.created_at)}</p>${i.photo ? `<button type="button" class="link noprint" data-iphoto="${esc(i.photo)}">${trText('See the photo')}</button>` : ''}
    ${i.status === 'done' ? `<p class="muted" style="margin:6px 0 0;font-size:13px">${trText('Closed')}: <span data-raw>${esc(i.closed_by || '')}</span> · ${when(i.closed_at)}. ${closeNoteHtml(i)}${i.closed_reading != null ? ` · ${trText('New reading')}: <span data-raw>${esc(i.closed_reading)} ${esc(i.unit || '')}</span>` : ''}${i.verified_by ? ` · ${trText('Checked by')} <span data-raw>${esc(i.verified_by)}</span>` : ''}</p>`
      : i.done_by ? `<p style="margin:6px 0 0;font-size:13px">${trText('Marked as done by')} <span data-raw>${esc(i.done_by)}</span>. <span data-raw>${esc(i.done_note || '')}</span>${i.closed_reading != null ? ` · ${trText('New reading')}: <span data-raw>${esc(i.closed_reading)} ${esc(i.unit || '')}</span>` : ''}</p>
        ${i.can_verify ? `<div data-verify="${i.id}" class="row" style="margin-top:8px;gap:8px"><input type="text" maxlength="300" style="flex:1;min-width:0" aria-label="${esc(trText('What is still wrong?'))}" placeholder="${esc(trText('What is still wrong?'))}"><button type="button" data-no>${trText('Not fixed')}</button><button type="button" class="primary" data-ok>${trText('Confirm fixed')}</button></div>` : `<p class="pill pending" style="margin:6px 0 0">${trText('Waiting for a second check')}</p>`}`
      : i.details_due && i.can_details === false ? `<p class="pill pending" style="margin:6px 0 0">${trText('Waiting for the manager to add details')}</p>`
      : mgr && i.details_due ? `<form data-details="${i.id}" style="margin-top:8px"><p class="notice warn" style="margin:0 0 8px">${trText('Add incident details')}</p>${detailFields(i)}<div class="row end"><button type="submit" class="primary">${trText('Save details')}</button></div></form>`
      : mgr || i.can_close ? `<form data-close="${i.id}" class="row" style="margin-top:8px;gap:8px;flex-wrap:wrap">${i.needs_reading ? `<label style="flex-basis:100%">${trText('New reading')} <span class="muted" data-raw>${esc(rangeText(i))}</span><input type="text" inputmode="text" maxlength="9" required data-reading></label>` : ''}<input type="text" data-done required minlength="${i.category === 'food_safety' ? 10 : 2}" maxlength="500" style="flex:1;min-width:0" aria-label="${esc(trText('What was done?'))}" placeholder="${esc(trText('What was done?'))}"><button type="submit">${trText('Close')}</button></form>` : ''}</div>`;
  view.innerHTML = `${head}
    ${placePick(places.map((p) => [p.id, p.name]), rid, (id) => `#/issues?r=${id}`)}
    ${rid ? `<form id="is-f" class="card"><fieldset style="border:0;padding:0;margin:0 0 8px"><label class="check"><input type="radio" name="is-k" value="maintenance" checked> <span>${trText('Something is broken')}</span></label>
      <label class="check"><input type="radio" name="is-k" value="incident"> <span>${trText('Incident (accident, security, anything serious)')}</span></label></fieldset>
      <p class="muted" style="font-size:13px;margin:0 0 8px">${trText('Do not write health details or names of colleagues here.')}</p>
      <label for="is-c">${trText('What kind?')}</label><select id="is-c">${Object.entries(ISSUE_CAT).map(([v, t]) => `<option value="${v}" ${v === 'equipment' ? 'selected' : ''}>${trText(t)}</option>`).join('')}</select>
      <fieldset style="border:0;padding:0;margin:8px 0"><legend>${trText('How urgent?')}</legend><label class="check"><input type="radio" name="is-u" value="now"> <span>${trText('Act now (food or safety)')}</span></label>
      <label class="check"><input type="radio" name="is-u" value="week" checked> <span>${trText('This week')}</span></label></fieldset>
      <label for="is-t">${trText('What happened?')}</label><input id="is-t" type="text" required minlength="2" maxlength="120">
      <label for="is-d">${trText('Details (optional)')}</label><textarea id="is-d" rows="3" maxlength="2000"></textarea><p class="muted" style="font-size:13px;margin:4px 0">${trText('No health details here: no diagnoses or reasons for sickness.')}</p>
      <label class="check" id="is-inj" hidden><input type="checkbox" id="is-i"> <span>${trText('Someone was hurt')}</span></label>
      <label for="is-p">${trText('Photo (optional)')}</label><input id="is-p" type="file" accept="image/*" capture="environment">
      <p class="error" id="is-m" role="alert"></p><div class="row end"><button class="primary" type="submit">${trText('Send report')}</button></div></form>` : ''}
    <h2>${trText('Still open')} <span class="muted" style="font-weight:300">${open.length}</span></h2>${open.length ? open.map(card).join('') : `<div class="ok">${trText('Nothing open.')}</div>`}
    ${hidden[rid] ? `<div class="notice">${trText('Open injury reports: {n}').replace('{n}', hidden[rid])}. ${trText('Details: the GM, managers and group HR')}</div>` : ''}
    ${rid ? `<p><button type="button" id="is-closed">${trText('Closed')}</button></p><div id="is-done"></div>` : ''}
    ${rid && canSeeHistory(rid) ? `<details class="card fold issreg"><summary>${trText('List by dates, to print')}</summary><div class="row noprint" style="gap:8px;flex-wrap:wrap"><label>${trText('From')}<input type="date" id="ir-a" value="${addDays(businessDay(), -90)}"></label><label>${trText('To')}<input type="date" id="ir-b" value="${businessDay()}"></label><button type="button" id="ir-go">${trText('Show')}</button><button type="button" id="ir-print" hidden>${trText('Print')}</button></div><div id="ir-list"></div></details>` : ''}`;
  const bindPhotos = () => view.querySelectorAll('[data-iphoto]').forEach((b) => { b.onclick = async () => {
    try { await logOpen('issue-photos', b.dataset.iphoto); const { data, error } = await sb.storage.from('issue-photos').createSignedUrl(b.dataset.iphoto, 120); if (error) throw new Error(trText('This photo is no longer kept'));
      b.insertAdjacentHTML('afterend', `<img src="${esc(data.signedUrl)}" alt="" style="display:block;max-width:100%;margin-top:6px">`); b.remove(); }
    catch (err) { fail(err); }
  }; });
  bindPhotos();
  if ($('#ir-go')) {
    $('#ir-go').onclick = async () => {
      try {
        const rows = (await q(sb.rpc('issues_register', { p_rid: rid, p_from: $('#ir-a').value, p_to: $('#ir-b').value }))) || [];
        $('#ir-list').innerHTML = `<p><b data-raw>${esc(places.find((p) => p.id === rid)?.name || '')}</b> · ${dayLabel($('#ir-a').value)} – ${dayLabel($('#ir-b').value)} · ${rows.length}</p>` + (rows.length
          ? `<div class="grid-wrap"><table class="board"><thead><tr><th>${trText('Date')}</th><th>${trText('What kind?')}</th><th>${trText('What happened?')}</th><th>${trText('Reported by')}</th><th>${trText('What was done?')}</th></tr></thead><tbody>${rows.map((i) => `<tr><td>${when(i.created_at)}</td><td>${trText(ISSUE_CAT[i.category] || 'Other')}${i.injury ? ` · ${trText('Injury')}` : ''}</td><td data-raw>${esc(issueTitle(i))}${i.detail ? `. ${esc(i.detail)}` : ''}</td><td data-raw>${esc(i.by || '')}</td><td>${i.status === 'done' ? `<span data-raw>${esc(i.closed_by || '')}</span> ${when(i.closed_at)}. ${closeNoteHtml(i)}${i.closed_reading != null ? ` · ${trText('New reading')}: <span data-raw>${esc(i.closed_reading)} ${esc(i.unit || '')}</span>` : ''}${i.verified_by ? ` · ${trText('Checked by')} <span data-raw>${esc(i.verified_by)}</span>` : ''}` : trText('Still open')}</td></tr>`).join('')}</tbody></table></div>`
          : `<p class="muted">${trText('Nothing in this period.')}</p>`);
        $('#ir-print').hidden = false;
      } catch (err) { fail(err); }
    };
    $('#ir-print').onclick = () => { document.body.classList.add('printreg'); window.addEventListener('afterprint', () => document.body.classList.remove('printreg'), { once: true }); window.print(); };
  }
  let off = 0;
  const loadDone = async () => {
    const btn = $('#is-closed'); btn.disabled = true;
    const rows = (await q(sb.rpc('issues_closed', { p_rid: rid, p_offset: off })).catch((e) => { fail(e); return []; })) || [];
    const box = $('#is-done'); box.querySelector('#is-morebtn')?.remove();
    box.insertAdjacentHTML('beforeend', rows.slice(0, 50).map(card).join('') || (off ? '' : `<p class="muted">${trText('Nothing closed yet.')}</p>`));
    off += 50; bindPhotos();
    if (rows.length > 50) { box.insertAdjacentHTML('beforeend', `<button type="button" id="is-morebtn">${trText('Show more')}</button>`); $('#is-morebtn').onclick = loadDone; }
  };
  if ($('#is-closed')) $('#is-closed').onclick = loadDone;
  // one key per form, so a second "Send" after a weak signal does not make a second report
  const key = crypto.randomUUID ? crypto.randomUUID() : null;
  let photoPath = null;
  view.querySelectorAll('input[name="is-k"]').forEach((x) => { x.onchange = () => {
    const inc = x.value === 'incident';
    $('#is-inj').hidden = !inc; $('#is-c').value = inc ? 'other' : 'equipment';
    view.querySelector(`input[name="is-u"][value="${inc ? 'now' : 'week'}"]`).checked = true;
  }; });
  if ($('#is-p')) $('#is-p').onchange = () => { photoPath = null; };
  if ($('#is-f')) $('#is-f').onsubmit = async (e) => {
    e.preventDefault(); const b = $('#is-f button[type=submit]'); b.disabled = true; $('#is-m').textContent = '';
    try {
      const file = $('#is-p').files?.[0];
      if (file && !photoPath) {
        if (file.size > 25e6 || !/^image\//.test(file.type)) throw new Error(trText('This file is not a photo the app can read. Take the photo with the camera.'));
        const blob = await shrinkImage(file), path = `${rid}/${me.person_id}/${Date.now()}.jpg`;
        const { error } = await sb.storage.from('issue-photos').upload(path, blob, { upsert: false, contentType: 'image/jpeg' });
        if (error) throw new Error(`${trText('The photo could not be saved')}: ${error.message}`);
        photoPath = path;
      }
      await q(sb.rpc('report_issue', { p_rid: rid, p_kind: view.querySelector('input[name="is-k"]:checked').value, p_title: $('#is-t').value.trim(), p_detail: $('#is-d').value.trim() || null, p_injury: $('#is-i').checked,
        p_category: $('#is-c').value, p_urgent: view.querySelector('input[name="is-u"]:checked').value === 'now', p_photo: photoPath, p_key: key }));
      sessionStorage.setItem('flash', trText('Reported. Thank you.')); render();
    } catch (err) { $('#is-m').textContent = trText(plainError(err)); b.disabled = false; }
  };
  view.querySelectorAll('[data-close]').forEach((f) => { f.onsubmit = async (e) => {
    e.preventDefault(); const b = $('button', f); b.disabled = true;
    try {
      const r = await q(sb.rpc('close_issue', { p_id: f.dataset.close, p_note: $('[data-done]', f).value.trim(), p_reading: $('[data-reading]', f)?.value.trim() || null }));
      sessionStorage.setItem('flash', trText(r === 'check' ? 'Saved. A second person has to check it before it closes.' : 'Closed.')); render();
    } catch (err) { fail(err); b.disabled = false; }
  }; });
  view.querySelectorAll('[data-verify]').forEach((row) => { const send = (ok) => async (e) => {
    e.target.disabled = true;
    try { await q(sb.rpc('verify_issue', { p_id: row.dataset.verify, p_ok: ok, p_note: $('input', row).value.trim() || null })); sessionStorage.setItem('flash', trText(ok ? 'Closed.' : 'Saved.')); render(); }
    catch (err) { fail(err); e.target.disabled = false; }
  };
    $('[data-ok]', row).onclick = send(true); $('[data-no]', row).onclick = send(false); });
  view.querySelectorAll('[data-details]').forEach((f) => { f.onsubmit = async (e) => {
    e.preventDefault(); const b = $('button', f); b.disabled = true;
    try { await q(sb.rpc('incident_details', { p_id: f.dataset.details, p_injury: $('[data-inj]', f).checked, p_category: $('[data-cat]', f).value })); sessionStorage.setItem('flash', trText('Saved.')); render(); }
    catch (err) { fail(err); b.disabled = false; }
  }; });
}
// Was someone hurt, and what kind: asked on the card after the close and on the report until it is answered.
const detailFields = (i) => `<label class="check"><input type="checkbox" data-inj ${i?.injury ? 'checked' : ''}> <span>${trText('Someone was hurt')}</span></label>
  <label>${trText('What kind?')}<select data-cat>${Object.entries(ISSUE_CAT).map(([v, t]) => `<option value="${v}" ${v === (i?.category || 'other') ? 'selected' : ''}>${trText(t)}</option>`).join('')}</select></label>`;
// After End of day: the incident is already in Incidents and repairs; injury and kind can be added now or later.
async function alsoLogOffer() {
  let o = null; try { o = JSON.parse(sessionStorage.getItem('alsolog') || 'null'); } catch { /* ignore */ }
  if (!o?.day) return;
  const found = (await myIssues()).issues.filter((i) => i.restaurant_id === o.rid && i.details_due && i.status === 'open')
    .sort((a, b) => String(b.created_at).localeCompare(String(a.created_at)))[0];
  if (route().path !== '/end' || !sessionStorage.getItem('alsolog') || $('#alsolog')) return;
  view.insertAdjacentHTML('afterbegin', `<div class="card" id="alsolog" style="margin-bottom:20px"><b>${trText('This incident is now in Incidents and repairs.')}</b><p class="muted" style="margin:6px 0;white-space:pre-wrap" data-raw>${esc(o.text)}</p>
    <p class="muted" style="font-size:13px">${trText('The owners see the restaurant, the kind and how urgent, not the text.')}</p>
    ${detailFields(found)}
    <p class="error" id="al-m" role="alert"></p><div class="row"><button type="button" class="link" id="al-no">${trText('Add details later')}</button><span class="spacer"></span><button type="button" class="primary" id="al-yes">${trText('Save details')}</button></div></div>`);
  const card = $('#alsolog');
  requestAnimationFrame(() => window.scrollTo(0, 0));
  $('#al-no').onclick = () => { sessionStorage.removeItem('alsolog'); card.innerHTML = `<div class="notice" role="status">${esc(trText('It stays on your To do list until you add the details.'))}</div>`; };
  $('#al-yes').onclick = async (e) => {
    e.target.disabled = true;
    try {
      const p_injury = $('[data-inj]', card).checked, p_category = $('[data-cat]', card).value;
      await q(found ? sb.rpc('incident_details', { p_id: found.id, p_injury, p_category }) : sb.rpc('close_incident_details', { p_rid: o.rid, p_day: o.day, p_injury, p_category }));
      card.innerHTML = `<div class="ok" role="status">${esc(trText('Saved.'))}</div>`; sessionStorage.removeItem('alsolog');
    } catch (err) { $('#al-m').textContent = trText(plainError(err)); e.target.disabled = false; }
  };
}

// ------------------------------------------------------------------ audits (HR phase 4; smarter, migration 167)
// Yes = full points, Partly = half, No = 0, N/A (with a reason) left out. A No or Partly on a critical item is
// "Failed - critical" whatever the percentage. Self-assessments and independent audits are kept apart everywhere;
// Ranking uses independent audits only. Every failed item is a corrective action with a person and a deadline.
const AUD_ANS = [['yes', 'Yes'], ['partly', 'Partly'], ['no', 'No'], ['na', 'N/A']];
const AUD_SEV = { critical: 'Critical', major: 'Major', minor: 'Minor' };
const auditTitle = (t) => (srLang() && t?.title_sr) || t?.title || trText('Audit');
const auditPlace = (rid) => (me.auditPlaces || []).find((p) => p.id === rid);
const auditRestaurants = () => (me.auditPlaces || []).filter((p) => auditsFor(p.id).length);
const auditsFor = (rid) => { const k = auditPlace(rid)?.keys; return (me.audits || []).filter((t) => (!t.restaurant_id || t.restaurant_id === rid) && (!k || k.includes(String(t.key).replace(/_[0-9a-f]{8}$/, '')))); };
const auditKind = (independent) => trText(independent ? 'Independent audit' : 'Self-assessment');
const auditWhen = (ts) => { const b = belgradeTime(ts); return `${fullDate(b.slice(0, 10))} ${b.slice(11, 16)}`; };
// Belgrade wall-clock time from a date-time field, back to a moment.
const belgradeIso = (local) => { const d = new Date(local + 'Z'); const off = Date.parse(belgradeTime(d).replace(' ', 'T') + 'Z') - d.getTime(); return new Date(d.getTime() - off).toISOString(); };
// The same sum the database makes, for the running result while filling in.
function auditScore(fields, ans) {
  const secs = [];
  for (const f of fields.filter((x) => x.type === 'check')) {
    let s = secs.find((x) => x.name === f.section);
    if (!s) secs.push(s = { name: f.section, earned: 0, max: 0, crit: false, answered: 0, items: 0, na: 0 });
    const a = ans[f.id]; s.items++;
    if (a) s.answered++;
    if (a === 'na') s.na++; else if (a) s.max += f.points;   // unanswered items do not count as zero
    if (a === 'yes') s.earned += f.points; else if (a === 'partly') s.earned += f.points / 2;
    if ((a === 'no' || a === 'partly') && f.critical) s.crit = true;
  }
  secs.forEach((s) => { s.low = s.na * 10 > s.items * 3; });
  const e = secs.reduce((x, s) => x + s.earned, 0), m = secs.reduce((x, s) => x + s.max, 0);
  return { secs, failed: secs.some((s) => s.crit), low: secs.some((s) => s.low), score: m ? Math.round(1000 * e / m) / 10 : null,
    answered: secs.reduce((x, s) => x + s.answered, 0), items: secs.reduce((x, s) => x + s.items, 0) };
}
const pctTxt = (v) => (v == null ? '–' : `${Number(v).toFixed(1).replace('.0', '')}%`);
// A critical failure never hides behind a good percentage.
const auditResult = (score, failed, low) => `${failed ? `<b class="bad">${trText('Failed - critical')}</b> <span class="muted">${trText('score')} ${pctTxt(score)}</span>` : `<span class="${score != null && score < 80 ? 'bad' : ''}">${pctTxt(score)}</span>`}${low ? ` <span class="pill pending">${trText('Low coverage')}</span>` : ''}`;
async function uploadAuditPhoto(rid, entry, item, file) {
  if (file.size > 25e6) throw new Error(trText('That photo is too large. Take it again with the camera.'));
  const blob = await shrinkImage(file).catch(() => { throw new Error(trText('This file is not a photo the app can read. Take the photo with the camera.')); });
  if (blob.size > 3e6) throw new Error(trText('That photo is too large. Take it again with the camera.'));
  const path = `${rid}/${entry}/${item}-${Date.now()}.jpg`;
  const { error } = await sb.storage.from('audit-photos').upload(path, blob, { upsert: false, contentType: 'image/jpeg' });
  if (error) throw new Error(`${trText('The photo could not be saved')}: ${error.message}`);
  return path;
}
const logOpen = (bucket, path) => q(sb.rpc('log_photo_open', { p_bucket: bucket, p_path: path }));
async function showAuditPhoto(path) {
  try { await logOpen('audit-photos', path); } catch (err) { return fail(err); }
  const { data, error } = await sb.storage.from('audit-photos').download(path);
  if (error) return fail(new Error(trText('This photo is no longer kept')));
  const url = URL.createObjectURL(data);
  sheet.innerHTML = `<div class="card" role="dialog" aria-label="${esc(trText('Photo'))}"><img src="${url}" alt="" style="max-width:100%;display:block"><div class="row end" style="margin-top:12px"><button id="ph-c">${trText('Close')}</button></div></div>`;
  sheet.hidden = false;
  $('#ph-c', sheet).onclick = () => { URL.revokeObjectURL(url); sheet.hidden = true; sheet.innerHTML = ''; };
}
function auditSheet(title, body, submit, done) {
  sheet.innerHTML = `<form class="card" role="dialog" aria-modal="true" aria-label="${esc(title)}"><h2 style="margin-top:0" data-raw>${esc(title)}</h2>${body}
    <p class="error" id="ax-m" role="alert"></p><div class="row end" style="margin-top:12px"><button type="button" id="ax-c">${trText('Cancel')}</button><button class="primary" type="submit">${submit}</button></div></form>`;
  sheet.hidden = false;
  const close = () => { sheet.hidden = true; sheet.innerHTML = ''; };
  $('#ax-c', sheet).onclick = close;
  $('form', sheet).onsubmit = async (ev) => {
    ev.preventDefault(); const b = $('button[type=submit]', sheet); b.disabled = true; $('#ax-m', sheet).textContent = '';
    try { await done(); close(); render(); } catch (err) { $('#ax-m', sheet).textContent = trText(plainError(err)); b.disabled = false; }
  };
}
const actionLabel = (f) => (srLang() && f.label_sr) || f.label;
const verifyWaiting = () => q(sb.rpc('my_audit_actions')).then((x) => (Array.isArray(x) ? x : []).filter((f) => f.status === 'verify')).catch(() => []);
const movedHtml = (f) => (f.due_history || []).map((h) => `<span class="muted audmoved">${trText('Deadline moved')}: ${auditWhen(h.from)} → ${auditWhen(h.to)} · <span data-raw>${esc(h.by || '')}: ${esc(h.reason || '')}</span></span>`).join('');
// One corrective action as a card. can: { done, verify, change }.
function actionCard(f, can, who = '', extra = '') {
  const over = f.status === 'open' && f.due_at && Date.parse(f.due_at) < Date.now();
  return `<div class="card item audact"><div class="t"><b data-raw>${esc(actionLabel(f))}</b>
    <span class="muted">${extra}<span class="pill ${f.severity === 'critical' ? 'declined' : ''}">${trText(AUD_SEV[f.severity] || 'Minor')}</span>${f.is_repeat ? ` <span class="pill declined">${trText('Repeat failure')}</span>` : ''}${over ? ` ${overPill()}` : ''}${f.status === 'verify' ? ` <span class="pill pending">${trText('Waiting for verification')}</span>` : ''}</span>
    <span class="muted">${who ? `<span data-raw>${esc(who)}</span> · ` : ''}${f.due_at ? `${trText('Deadline')} ${auditWhen(f.due_at)}` : ''}${f.note ? ` · <span data-raw>${esc(f.note)}</span>` : ''}</span>${movedHtml(f)}
    ${f.fix_note && f.status === 'verify' ? `<span class="muted" data-raw>${esc(f.fix_note)}</span>` : ''}
    ${f.verify_note && f.status === 'open' ? `<span class="bad">${trText('Sent back')}: <span data-raw>${esc(f.verify_note)}</span></span>` : ''}
    ${f.photo ? `<button type="button" class="link" data-ph="${esc(f.photo)}">${trText('See photo')}</button>` : ''}${f.fix_photo ? `<button type="button" class="link" data-ph="${esc(f.fix_photo)}">${trText('Photo of the fix')}</button>` : ''}</div>
    <div class="audbtns">${can.done && f.status === 'open' ? `<button class="primary" data-done="${f.id}">${trText('Mark done')}</button>` : ''}${can.verify && f.status === 'verify' ? `<button class="primary" data-ok="${f.id}">${trText('Verify')}</button><button data-back="${f.id}">${trText('Send back')}</button>` : ''}${can.change ? `<button class="link" data-change="${f.id}">${trText('Change')}</button>` : ''}</div></div>`;
}
function bindActions(root, list, people = []) {
  const get = (id) => list.find((x) => x.id === id);
  root.querySelectorAll('[data-ph]').forEach((b) => { b.onclick = () => showAuditPhoto(b.dataset.ph); });
  root.querySelectorAll('[data-done]').forEach((b) => { b.onclick = () => {
    const f = get(b.dataset.done);
    auditSheet(actionLabel(f), `<label for="fx-n">${trText('What was done (optional)')}</label><textarea id="fx-n" rows="2" maxlength="500"></textarea>
      <label for="fx-p">${trText(f.photo_needed ? 'Photo of the fix (needed)' : 'Photo of the fix (optional)')}</label><input id="fx-p" type="file" accept="image/*" capture="environment">`, trText('Mark done'), async () => {
      const file = $('#fx-p', sheet).files[0];
      if (f.photo_needed && !file) throw new Error('A photo of the fix is needed for this finding');
      const photo = file ? await uploadAuditPhoto(f.restaurant_id, f.entry_id, 'fix', file) : null;
      await q(sb.rpc('fix_audit_item', { fix: f.id, note_text: $('#fx-n', sheet).value.trim() || null, photo_path: photo }));
      sessionStorage.setItem('flash', trText(f.severity === 'critical' || f.independent ? 'Saved. Someone else now verifies it.' : 'Saved: marked as fixed.'));
    });
  }; });
  root.querySelectorAll('[data-ok]').forEach((b) => { b.onclick = async () => {
    b.disabled = true;
    try { await q(sb.rpc('verify_audit_action', { p_fix: b.dataset.ok, p_ok: true, p_note: null })); sessionStorage.setItem('flash', trText('Verified and closed.')); render(); }
    catch (err) { fail(err); b.disabled = false; }
  }; });
  root.querySelectorAll('[data-back]').forEach((b) => { b.onclick = () => {
    auditSheet(actionLabel(get(b.dataset.back)), `<label for="vb-n">${trText('What is still wrong?')}</label><input id="vb-n" required minlength="3" maxlength="500">`, trText('Send back'),
      () => q(sb.rpc('verify_audit_action', { p_fix: b.dataset.back, p_ok: false, p_note: $('#vb-n', sheet).value.trim() })));
  }; });
  root.querySelectorAll('[data-change]').forEach((b) => { b.onclick = () => {
    const f = get(b.dataset.change);
    auditSheet(actionLabel(f), `<label for="ac-w">${trText('Who does it')}</label><select id="ac-w">${people.map((p) => `<option value="${p.id}"${p.id === f.assignee ? ' selected' : ''}>${esc(p.full_name)}</option>`).join('')}</select>
      <label for="ac-d">${trText('Deadline')}</label><input id="ac-d" type="datetime-local" required value="${belgradeTime(f.due_at || new Date()).slice(0, 16).replace(' ', 'T')}">
      <label for="ac-r">${trText('Why does the deadline move? (needed if you change it)')}</label><input id="ac-r" maxlength="300">`, trText('Save'), () => {
      // an unchanged deadline goes back exactly as it was
      const v = $('#ac-d', sheet).value, same = f.due_at && v === belgradeTime(f.due_at).slice(0, 16).replace(' ', 'T');
      return q(sb.rpc('set_audit_action', { p_fix: f.id, p_assignee: $('#ac-w', sheet).value, p_due: same ? f.due_at : belgradeIso(v), p_reason: $('#ac-r', sheet).value.trim() || null }));
    });
  }; });
}
// Actions given to me (and ones waiting for my check), for Today of people without the Inbox.
async function auditMine() {
  const list = (await q(sb.rpc('my_audit_actions')).catch(() => [])) || [];
  if (!list.length) return { html: '', list };
  return { list, html: `<section class="todo-now" id="aud-mine"><h2>${trText('Corrective actions')}</h2><div class="list">${list.map((f) => actionCard(f, { done: f.mine, verify: !f.mine }, f.restaurant)).join('')}</div></section>` };
}
const recurringHtml = (rec) => (rec.length ? `<h2>${trText('Recurring problems')}</h2><p class="muted" style="margin-top:-8px">${trText('The same item failed at two or more restaurants in the last 60 days.')}</p>
  <div class="list">${rec.map((x) => `<div class="card item"><div class="t"><b data-raw>${esc(actionLabel(x))}</b><span class="muted" data-raw>${esc((srLang() && x.title_sr) || x.title)} · ${esc(x.restaurants)} · ${x.times}×</span></div></div>`).join('')}</div>` : '');
const groupAudits = () => !!me.strong && (isOwner() || !!me.is_group_hr || !!me.is_ceo);

async function showAudits(params) {
  view.className = 'narrowpage';
  const list = auditRestaurants();
  if (!list.length) return outcomePage('Audits', trText('No audits here yet'), trText('Audits are set up for each restaurant by an owner or group HR.'));
  const want = oneRestaurant(list, params.get('r'), 'Audits');
  if (want === null) return;
  const rid = list.some((r) => r.id === want) ? want : (list.find((r) => r.id === currentRestaurant()?.id) || list[0]).id;
  const place = auditPlace(rid), canDo = place.self || place.independent;
  // an independent audit is voided only by an owner or its auditor; a self-assessment by group HR or an owner who did not do it
  const canVoid = (h) => !!(me.strong && (h.independent ? isOwner() || h.filled_by === me.person_id : (me.hr_role || isOwner()) && h.filled_by !== me.person_id));
  const entryCols = 'id, template_id, score, crit_fail, low_coverage, independent, started_by, filled_by, filled_at, voided_at, void_reason, form_templates(key, title, title_sr), filler:people!form_entries_filled_by_fkey(full_name)';
  const fixCols = 'id, entry_id, restaurant_id, item_id, label, label_sr, note, photo, fix_photo, fix_note, status, severity, assignee, due_at, due_history, is_repeat, fixed_by, fixed_at, verified_by, verified_at, verify_note';
  const lim = Math.min(Math.max(Number(params.get('n')) || 30, 30), 990);
  const [open, fixes, closed, hist, people, rec, auditors] = await Promise.all([
    q(sb.from('form_entries').select('id, template_id, independent, started_by, created_at').eq('restaurant_id', rid).eq('kind', 'audit').eq('status', 'open').order('created_at')).catch(() => []),
    q(sb.from('audit_fixes').select(fixCols).eq('restaurant_id', rid).in('status', ['open', 'verify']).order('due_at')).catch(() => []),
    q(sb.from('audit_fixes').select(fixCols).eq('restaurant_id', rid).eq('status', 'done').order('fixed_at', { ascending: false }).limit(lim)).catch(() => []),
    q(sb.from('form_entries').select(entryCols).eq('restaurant_id', rid).eq('kind', 'audit').eq('status', 'done').order('filled_at', { ascending: false }).limit(lim + 1)).catch(() => []),
    canDo || place.manages ? q(sb.rpc('audit_people', { p_rid: rid })).catch(() => []) : [],
    groupAudits() ? q(sb.rpc('audit_recurring')).catch(() => []) : [],
    isOwner() ? q(sb.rpc('auditors_list')).catch(() => []) : [],
  ]);
  const older = (hist || []).length > lim;
  if (older) hist.length = lim;
  // which open findings need a photo of the fix (independent audit, flagged item)
  const needIds = [...new Set((fixes || []).map((f) => f.entry_id))];
  const flds = needIds.length ? await q(sb.from('form_entries').select('id, independent, fields').in('id', needIds)).catch(() => []) : [];
  (fixes || []).forEach((f) => { const x = (flds || []).find((y) => y.id === f.entry_id); f.independent = !!x?.independent; f.photo_needed = !!x?.independent && !!(x.fields || []).find((y) => y.id === f.item_id)?.photo_required; });
  const name = (id) => (people || []).find((p) => p.id === id)?.full_name || (id === me.person_id ? me.full_name : '');
  const mineOpen = (t) => (open || []).find((o) => o.template_id === t.id && (o.independent ? o.started_by === me.person_id : place.self));
  const card = (t) => {
    const last = (ind) => (hist || []).find((h) => h.template_id === t.id && !!h.independent === ind && !h.voided_at);
    const line = (ind) => { const h = last(ind); return `<div class="row audline"><span class="muted">${auditKind(ind)}</span><span class="spacer"></span>${h ? `${auditResult(h.score, h.crit_fail, h.low_coverage)} <span class="muted">${dayLabel(belgradeTime(h.filled_at).slice(0, 10))}</span>` : `<span class="muted">${trText('Not done yet')}</span>`}</div>`; };
    const o = mineOpen(t);
    return `<div class="card"><b data-raw>${esc(auditTitle(t))}</b>${line(true)}${line(false)}
      ${canDo ? `<button class="${o ? 'primary' : ''}" data-start="${esc(t.key)}">${o ? trText('Carry on') : trText(place.independent ? 'Start independent audit' : 'Start self-assessment')}</button>` : ''}</div>`;
  };
  const entryOf = (f) => (hist || []).find((h) => h.id === f.entry_id);
  const canOf = (f) => { const e = entryOf(f), auditor = e && e.filled_by === me.person_id;
    return { done: f.assignee === me.person_id || place.manages || (auditor && e.independent),
      verify: f.fixed_by !== me.person_id && (isOwner() || auditor || (!f.independent && me.roles.some((r) => r.role === 'gm' && (r.restaurant_id === rid || r.restaurant_id === null)))),
      change: place.manages || auditor }; };
  const from = (f) => { const e = entryOf(f); return e ? `<span data-raw>${esc(auditTitle(e.form_templates))}</span> · ${auditKind(e.independent)} · ` : ''; };
  view.innerHTML = `<p class="eyebrow"><a href="#/">${trText('Today')}</a></p><h1>${trText('Audits')}</h1>
    ${placePick(list.map((r) => [r.id, r.name]), rid, (id) => `#/audits?r=${id}`)}
    <p class="audlinks">${ccRestaurants().length ? `<a href="#/cc/audits">${trText('Trends')} ›</a>` : ''}${isOwner() || me.is_group_hr ? ` <a href="#/audit-templates">${trText('Audit templates')} ›</a>` : ''}</p>
    <div class="list">${auditsFor(rid).map(card).join('')}</div>
    <h2>${trText('Corrective actions')} <span class="muted" style="font-weight:300">${(fixes || []).length}</span></h2>
    ${(fixes || []).length ? `<div class="list">${fixes.map((f) => actionCard(f, canOf(f), name(f.assignee), from(f))).join('')}</div>` : `<div class="ok">${trText('Nothing to fix.')}</div>`}
    ${(closed || []).length ? `<details class="card fold audclosed"><summary>${trText('Closed actions')} (${closed.length})</summary>${closed.map((f) => `<div class="audclosedrow"><b data-raw>${esc(actionLabel(f))}</b><br><span class="muted">${from(f)}${trText('Done by')} <span data-raw>${esc(name(f.fixed_by) || '–')}</span>${f.fixed_at ? ` · ${auditWhen(f.fixed_at)}` : ''}${f.verified_by ? ` · ${trText('verified by')} <span data-raw>${esc(name(f.verified_by) || '–')}</span>` : ''}</span>${f.fix_note ? `<br><span data-raw>${esc(f.fix_note)}</span>` : ''}${movedHtml(f)}${f.photo ? ` <button type="button" class="link" data-ph="${esc(f.photo)}">${trText('See photo')}</button>` : ''}${f.fix_photo ? ` <button type="button" class="link" data-ph="${esc(f.fix_photo)}">${trText('Photo of the fix')}</button>` : ''}</div>`).join('')}</details>` : ''}
    <h2>${trText('Done audits')}</h2>
    ${(hist || []).length ? `<div class="list audhist">${hist.map((h) => `<div class="card item${h.voided_at ? ' voided' : ''}"><a class="t" href="#/form?id=${h.id}"><b>${fullDate(belgradeTime(h.filled_at).slice(0, 10))} · <span data-raw>${esc(auditTitle(h.form_templates))}</span></b>
      <span class="audres">${auditResult(h.score, h.crit_fail, h.low_coverage)}</span><span class="muted">${auditKind(h.independent)} · <span data-raw>${esc(h.filler?.full_name || '')}</span>${h.voided_at ? ` · ${esc(trText('voided'))}: <span data-raw>${esc(h.void_reason || '')}</span>` : ''}</span></a>${canVoid(h) && !h.voided_at ? `<button class="link" data-void="${h.id}">${trText('Void')}</button>` : ''}<span class="chev">›</span></div>`).join('')}</div>${older ? `<p><a href="#/audits?r=${rid}&n=${lim + 60}">${trText('Show older')}</a></p>` : ''}`
      : `<div class="card"><p style="margin:0">${trText('None yet.')}</p></div>`}
    ${recurringHtml(rec || [])}
    ${isOwner() && (auditors || []).length ? `<details class="card fold" id="auditors"><summary>${trText('Cross-restaurant auditors')}</summary><p class="muted">${trText('A GM with this can run independent audits at other restaurants, never at their own.')}</p>
      ${auditors.map((a) => `<div class="row audline"><span><b data-raw>${esc(a.full_name)}</b> <span class="muted" data-raw>${esc(a.restaurant || '')}${a.granted ? ` · ${esc(a.reason)}` : ''}</span></span><span class="spacer"></span><button class="link" data-aud="${a.person_id}" data-on="${a.granted ? 1 : 0}">${trText(a.granted ? 'Remove' : 'Give')}</button></div>`).join('')}</details>` : ''}
    <p class="muted" style="font-size:13px">${esc(trText('Yes counts the full points, Partly half, No nothing. N/A needs a reason and is left out. A No or Partly on a critical item is "Failed - critical" whatever the score. Every Partly or No becomes a corrective action with a person and a deadline: critical 24 hours, major 3 days, minor 7 days.'))}</p>`;
  view.querySelectorAll('[data-start]').forEach((b) => { b.onclick = async () => {
    b.disabled = true;
    try { const id = await q(sb.rpc('start_audit', { tkey: b.dataset.start, rid })); go(`#/form?id=${id}`); } catch (err) { fail(err); b.disabled = false; }
  }; });
  view.querySelectorAll('[data-void]').forEach((b) => { b.onclick = async () => {
    const why = prompt(trText('Why is this audit voided? It stays on record and leaves the scores.'));
    if (!why || !why.trim()) return;
    b.disabled = true;
    try { await q(sb.rpc('void_audit', { entry: b.dataset.void, reason: why.trim() })); render(); } catch (err) { fail(err); b.disabled = false; }
  }; });
  view.querySelectorAll('[data-aud]').forEach((b) => { b.onclick = async () => {
    if (b.dataset.on === '1') { b.disabled = true; try { await q(sb.rpc('set_auditor', { p_pid: b.dataset.aud, p_on: false })); render(); } catch (err) { fail(err); b.disabled = false; } return; }
    askReason(trText('Cross-restaurant auditors'), trText('Reason'), async (why) => { await q(sb.rpc('set_auditor', { p_pid: b.dataset.aud, p_on: true, p_reason: why })); render(); });
  }; });
  view.querySelectorAll('.audclosed [data-ph]').forEach((b) => { b.onclick = () => showAuditPhoto(b.dataset.ph); });
  bindActions(view, fixes || [], people || []);
}

// Filling in an audit: one tap per item, a note and a photo when it is not right. Saved as you go.
async function showAuditForm(e) {
  const back = ['#/audits?r=' + e.restaurant_id, 'Audits'];
  const done = e.status === 'done', editable = !done && (e.independent ? e.started_by === me.person_id : !!auditPlace(e.restaurant_id)?.self);
  const ans = { ...(e.answers || {}) };
  // Answers are kept on the phone until the server has them (store rooms have no signal).
  const draftKey = `audit-draft-${e.id}`;
  // Only what was changed here is kept on the phone, so a reload after someone else saved keeps their answers too.
  const changed = new Set();
  if (!done) { try { const d = JSON.parse(localStorage.getItem(draftKey) || '{}'); for (const [k, v] of Object.entries(d.d || (e.rev ? {} : d))) { changed.add(k); if (v === null) delete ans[k]; else ans[k] = v; } } catch { /* ignore a broken draft */ } }
  const set = (k, v) => { if (v === undefined || v === '') delete ans[k]; else ans[k] = v; changed.add(k); };
  const checks = (e.fields || []).filter((f) => f.type === 'check'), texts = (e.fields || []).filter((f) => f.type === 'text');
  const sections = [...new Set(checks.map((f) => f.section))];
  // Fresh board G: headings and items in the screen's language (the Serbian wording is kept as label_sr).
  const secName = (sn) => (!srLang() && checks.find((f) => f.section === sn && f.section_en)?.section_en) || sn;
  const rname = auditPlace(e.restaurant_id)?.name || (me.restaurants || []).find((r) => r.id === e.restaurant_id)?.name || '';
  const [fixes, people, lists] = await Promise.all([
    done ? q(sb.from('audit_fixes').select('item_id, status, is_repeat, fix_note, fix_photo, fixed_at, fixed_by, verified_by, verified_at, due_at, due_history').eq('entry_id', e.id)).catch(() => []) : [],
    editable || (done && auditPlace(e.restaurant_id)) ? q(sb.rpc('audit_people', { p_rid: e.restaurant_id })).catch(() => []) : [],
    /^audit_openclose/.test(e.form_templates?.key || '') ? q(sb.rpc('checklist_days', { p_rid: e.restaurant_id, p_days: 14 })).catch(() => []) : []]);
  const failedA = (a) => a === 'partly' || a === 'no';
  const who = (id) => (people || []).find((p) => p.id === id)?.full_name || (id === me.person_id ? me.full_name : '');
  const proof = (x) => `${x.fixed_at ? `<p class="muted audproof">${trText('Done by')} <span data-raw>${esc(who(x.fixed_by) || '–')}</span> · ${auditWhen(x.fixed_at)}${x.fix_note ? ` · <span data-raw>${esc(x.fix_note)}</span>` : ''}${x.verified_at ? `<br>${trText('verified by')} <span data-raw>${esc(who(x.verified_by) || '–')}</span> · ${auditWhen(x.verified_at)}` : ''}${x.fix_photo ? ` <button type="button" class="link" data-ph="${esc(x.fix_photo)}">${trText('Photo of the fix')}</button>` : ''}</p>` : ''}${movedHtml(x)}`;
  const item = (f) => { const a = ans[f.id] || '', x = done ? (fixes || []).find((y) => y.item_id === f.id) : null;
    return `<div class="auditem${a ? ' a-' + a : ''}" data-id="${esc(f.id)}"><div class="lbl"><span data-raw>${esc(fLabel(f))}</span> <small class="muted">${f.points}</small>${f.critical ? ` <span class="pill declined">${trText('Critical')}</span>` : ''}${f.photo_required && editable ? ` <small class="muted">${trText('photo needed if not right')}</small>` : ''}</div>
      <div class="seg aseg" role="radiogroup" aria-label="${esc(fLabel(f))}">${AUD_ANS.filter(([k]) => !(f.critical && k === 'na') || a === 'na').map(([k, t]) => `<button type="button" role="radio" aria-checked="${a === k}" class="${a === k ? 'on' : ''}" data-a="${k}" ${editable ? '' : 'disabled'}>${trText(t)}</button>`).join('')}</div>
      <div class="more" ${failedA(a) || a === 'na' || ans[f.id + '_note'] || ans[f.id + '_photo'] ? '' : 'hidden'}>
        ${editable ? `<input type="text" maxlength="500" placeholder="${esc(trText(a === 'na' ? 'Why is it not applicable? (needed)' : f.critical ? 'What is wrong (needed for a critical item)' : 'What is wrong? (optional)'))}" value="${esc(ans[f.id + '_note'] || '')}" data-note>
        <label class="btn photo"><span>${trText(ans[f.id + '_photo'] ? 'Change photo' : 'Add photo')}</span><input type="file" accept="image/*" capture="environment" hidden data-photo></label>
        <label class="audwho" ${failedA(a) ? '' : 'hidden'}>${trText('Who does it')} <select data-who><option value="">${esc(trText('The GM'))}</option>${(people || []).map((p) => `<option value="${p.id}"${ans[f.id + '_who'] === p.id ? ' selected' : ''}>${esc(p.full_name)}</option>`).join('')}</select></label>` : `<span data-raw>${esc(ans[f.id + '_note'] || '')}</span>`}
        ${ans[f.id + '_photo'] ? `<button type="button" class="link" data-ph="${esc(ans[f.id + '_photo'])}">${trText('See photo')}</button>` : ''}
        ${x ? ` <span class="pill ${x.status === 'done' ? 'approved' : 'pending'}">${trText(x.status === 'done' ? 'Fixed' : x.status === 'verify' ? 'Waiting for verification' : x.status === 'cancelled' ? 'Cancelled: audit voided' : 'To fix')}</span>${x.is_repeat ? ` <span class="pill declined">${trText('Repeat failure')}</span>` : ''}${proof(x)}` : ''}</div></div>`; };
  const head = () => { const s = auditScore(e.fields || [], ans);
    const score = done ? e.score : s.score, failed = done ? e.crit_fail : s.failed, low = done ? e.low_coverage : s.low;
    return `<div class="card audscore${failed ? ' failed' : ''}">${failed ? `<div class="big bad">${trText('Failed - critical')}</div>` : ''}<div class="row"><b>${trText(failed ? 'Score (shown separately)' : done ? 'Score' : 'Score so far')}</b><span class="spacer"></span><b class="${failed ? '' : 'big'} ${!failed && score != null && score < 80 ? 'bad' : ''}">${pctTxt(score)}</b></div>
      ${low ? `<p class="warn" style="margin:4px 0 0">${trText('Low coverage: over 30% of a section is N/A. This audit is not ranked.')}</p>` : ''}
      <p class="muted" style="margin:4px 0 0">${done ? '' : `${trText('{a} of {n} answered').replace('{a}', s.answered).replace('{n}', s.items)} · `}${s.secs.map((x) => `<span data-raw>${esc(secName(x.name))}</span> ${x.max ? Math.round(100 * x.earned / x.max) + '%' : '–'}${x.crit ? ' (' + trText('critical') + ')' : ''}${x.low ? ' (' + trText('low coverage') + ')' : ''}`).join(' · ')}</p></div>`; };
  const readings = (l) => (l.readings || []).map((x) => `<span class="${x.bad ? 'bad' : ''}"><span data-raw>${esc(fLabel(x))}</span> <b data-raw>${esc(x.v)} ${esc(x.unit || '')}</b></span>`).join('<br>');
  const history = (lists || []).length ? `<details class="card fold" open><summary>${trText('Daily checklists, last 14 days')}</summary><div class="grid-wrap"><table class="board"><thead><tr><th>${trText('Date')}</th><th>${trText('Checklist')}</th><th>${trText('Problems')}</th></tr></thead><tbody>
    ${lists.map((l) => `<tr><td>${dayLabel(l.day)}</td><td>${trText(CHECK_TITLE[l.which])}<br>${l.done ? `<span class="muted">${auditWhen(l.at)} · <span data-raw>${esc(l.by_name || '')}</span></span>` : `<b class="bad">${trText('Not done')}</b>`}${l.readings ? `<br><small>${readings(l)}</small>` : ''}</td><td class="${l.noes + l.out_of_range ? 'bad' : ''}">${l.done || l.out_of_range ? `${l.noes ? `${trText('No')}: ${l.noes}` : ''}${l.noes && l.out_of_range ? '<br>' : ''}${l.out_of_range ? outText(l.out_of_range) : ''}${!l.noes && !l.out_of_range ? '–' : ''}` : '–'}</td></tr>`).join('')}</tbody></table></div></details>` : '';
  view.innerHTML = `<p class="eyebrow"><a href="${back[0]}">${esc(trText(back[1]))}</a></p><h1 data-raw>${esc(auditTitle(e.form_templates))}</h1>
    <p class="muted"><span class="pill ${e.independent ? 'approved' : ''}">${auditKind(e.independent)}</span> <span data-raw>${esc(rname)}</span> · ${fullDate(e.due_on)}${done ? ` · <span data-raw>${esc(e.filler?.full_name || '')}</span>` : ''}</p>
    <div id="ahead">${head()}</div>${history}
    ${sections.map((s, si) => `<section class="audsec"><div class="row"><h2 data-raw style="margin-right:auto">${esc(secName(s))}</h2>${editable ? `<button type="button" class="link" data-allyes="${si}">${trText('All the rest: Yes')}</button>` : ''}</div>${checks.filter((f) => f.section === s).map(item).join('')}</section>`).join('')}
    <section class="audsec">${texts.map((f) => `<label for="f-${esc(f.id)}">${esc(fLabel(f))}</label><textarea id="f-${esc(f.id)}" rows="2" maxlength="2000" ${editable ? '' : 'disabled'}>${esc(ans[f.id] || '')}</textarea>`).join('')}</section>
    <p class="error" id="fm-m" role="alert"></p><p class="muted" id="fm-s" aria-live="polite" style="font-size:13px"></p>
    ${done ? `<div class="row end noprint"><button type="button" id="aud-print">${trText('Print')}</button></div>` : ''}
    ${editable ? `<div class="row end"><button type="button" id="discard">${trText('Discard this audit')}</button><span class="spacer"></span><button class="primary" id="finish">${trText('Finish audit')}</button></div>` : ''}`;
  view.querySelectorAll('[data-ph]').forEach((b) => { b.onclick = () => showAuditPhoto(b.dataset.ph); });
  if ($('#aud-print')) $('#aud-print').onclick = () => window.print();
  if (!editable) return;
  let timer = null, saving = Promise.resolve(), rev = e.rev || 0, edits = 0;
  const collect = () => { texts.forEach((f) => { const v = $(`#f-${CSS.escape(f.id)}`).value.trim(); if (v !== (ans[f.id] || '')) set(f.id, v); }); return ans; };
  const keep = () => { try { localStorage.setItem(draftKey, JSON.stringify({ d: Object.fromEntries([...changed].map((k) => [k, ans[k] ?? null])) })); } catch { /* storage full */ } };
  const save = (finish = false) => {
    // A failed save must not block the next one: each save starts after the previous one, whatever its result.
    let n = 0;
    const run = saving.catch(() => {}).then(() => { n = edits; return q(sb.rpc('save_form', { entry: e.id, ans: collect(), finish, base_rev: rev })); })
      .then((r) => { rev = r?.rev ?? rev; if (n === edits) { localStorage.removeItem(draftKey); changed.clear(); } $('#fm-m').textContent = ''; return r; });
    saving = run; return run;
  };
  // Someone else saved this audit: say so and offer to load theirs; what was changed here stays.
  const saveFail = (err) => {
    $('#fm-m').textContent = trText(plainError(err));
    if (/Someone else saved/.test(err?.message || '')) { keep(); $('#fm-m').insertAdjacentHTML('beforeend', ` <button type="button" class="link" id="fm-reload">${trText('Load it again')}</button>`); $('#fm-reload').onclick = () => render(); $('#fm-m').scrollIntoView({ block: 'center' }); }
  };
  const later = () => { edits++; clearTimeout(timer); $('#fm-s').textContent = ''; collect(); keep(); timer = setTimeout(() => save().then(() => { $('#fm-s').textContent = trText('Saved as you go.'); }).catch(saveFail), 1200); };
  // One tap for a clean section: every item not answered yet becomes Yes (answers already given stay).
  view.querySelectorAll('[data-allyes]').forEach((b) => { b.onclick = () => {
    b.closest('.audsec').querySelectorAll('.auditem').forEach((row) => { if (!ans[row.dataset.id]) row.querySelector('[data-a="yes"]')?.click(); });
  }; });
  view.querySelectorAll('.auditem').forEach((row) => {
    const id = row.dataset.id, f = checks.find((x) => x.id === id), n = $('[data-note]', row), who = $('[data-who]', row);
    row.querySelectorAll('[data-a]').forEach((b) => { b.onclick = () => {
      set(id, b.dataset.a);
      row.querySelectorAll('[data-a]').forEach((x) => { x.classList.toggle('on', x === b); x.setAttribute('aria-checked', String(x === b)); });
      row.className = `auditem a-${b.dataset.a}`;
      $('.more', row).hidden = !failedA(b.dataset.a) && b.dataset.a !== 'na' && !ans[id + '_note'] && !ans[id + '_photo'];
      $('.audwho', row).hidden = !failedA(b.dataset.a);
      if (!failedA(b.dataset.a) && ans[id + '_who']) set(id + '_who');
      n.placeholder = trText(b.dataset.a === 'na' ? 'Why is it not applicable? (needed)' : f.critical ? 'What is wrong (needed for a critical item)' : 'What is wrong? (optional)');
      $('#ahead').innerHTML = head(); later();
    }; });
    if (n) n.oninput = () => { set(id + '_note', n.value.trim()); later(); };
    if (who) who.onchange = () => { set(id + '_who', who.value); later(); };
    const p = $('[data-photo]', row); if (p) p.onchange = async () => {
      const file = p.files[0]; if (!file) return;
      $('#fm-s').textContent = trText('Saving the photo…');
      try { set(id + '_photo', await uploadAuditPhoto(e.restaurant_id, e.id, id, file)); edits++; keep(); await save(); $('#fm-s').textContent = trText('Photo saved.'); p.parentElement.firstElementChild.textContent = trText('Change photo'); }
      catch (err) { saveFail(err); $('#fm-s').textContent = ''; }
    };
  });
  texts.forEach((f) => { $(`#f-${CSS.escape(f.id)}`).oninput = later; });
  // The same rules as the database, checked here first so the items are named in the screen's language and shown.
  const problem = () => {
    const txt = (f, k) => String(ans[f.id + k] || '').trim(), x = (t, list) => (list.length ? [t, list] : null);
    const critNa = checks.filter((f) => f.critical && ans[f.id] === 'na');
    const half = checks.filter((f) => ans[f.id] === 'na').length * 2 > checks.length;
    return x('A critical item cannot be Not applicable. Answer Yes, Partly or No', critNa)
      || x('A critical item marked Partly needs a note saying why', checks.filter((f) => f.critical && ans[f.id] === 'partly' && txt(f, '_note').length < 5))
      || (half ? ['More than half of the items are marked Not applicable. Answer the items that you checked', []] : null)
      || x('Please answer', checks.filter((f) => !ans[f.id]))
      || x('Say why it is not applicable', checks.filter((f) => ans[f.id] === 'na' && txt(f, '_note').length < 3))
      || x('A photo is needed for', checks.filter((f) => f.photo_required && failedA(ans[f.id]) && !ans[f.id + '_photo']));
  };
  $('#finish').onclick = async () => {
    const b = $('#finish'); b.disabled = true; clearTimeout(timer); $('#fm-m').textContent = '';
    view.querySelectorAll('.audmiss').forEach((r) => r.classList.remove('audmiss'));
    const bad = problem();
    if (bad) {
      const [msg, list] = bad, rows = list.map((f) => view.querySelector(`.auditem[data-id="${CSS.escape(f.id)}"]`)).filter(Boolean);
      rows.forEach((r) => { r.classList.add('audmiss'); $('.more', r).hidden = false; });
      $('#fm-m').innerHTML = `${esc(trText(msg))}${list.length ? `: <span data-raw>${esc(list.slice(0, 5).map(fLabel).join('; '))}${list.length > 5 ? ` (+${list.length - 5})` : ''}</span>` : ''}`;
      rows[0]?.scrollIntoView({ block: 'center' }); b.disabled = false; return;
    }
    try { const r = await save(true); sessionStorage.setItem('flash', r?.crit_fail ? `${trText('Audit saved')}: ${trText('Failed - critical')} (${pctTxt(r.score)})` : `${trText('Audit saved')}: ${pctTxt(r?.score)}`); go(back[0]); }
    catch (err) { saveFail(err); b.disabled = false; }
  };
  $('#discard').onclick = async () => {
    if ($('#discard').dataset.sure !== '1') { $('#discard').dataset.sure = '1'; $('#discard').textContent = trText('Tap again to discard'); return; }
    try { clearTimeout(timer); await q(sb.rpc('discard_audit', { entry: e.id })); go(back[0]); } catch (err) { fail(err); }
  };
}

// ---- Audit templates: owners and group HR, for the whole group. An audit keeps the items it was started with.
async function showAuditTemplates(params) {
  view.className = 'narrowpage';
  if (!(isOwner() || (me.strong && me.is_group_hr))) return noAccessPage('Audit templates are changed by owners and group HR.');
  const ts = (await q(sb.from('form_templates').select('id, key, title, title_sr, restaurant_id, version, fields, active').eq('kind', 'audit').order('key'))) || [];
  const rests = (me.restaurants || []).filter((r) => r.kind !== 'head_office');
  const where = (id) => (id ? rests.find((r) => r.id === id)?.name || '' : trText('All restaurants'));
  const live = (t) => (t.fields || []).filter((f) => f.type === 'check' && !f.retired).length;
  const k = params.get('k'), t = k === 'new' ? { key: '', title: '', title_sr: '', restaurant_id: null, active: true, fields: [] } : ts.find((x) => x.key === k);
  if (!t) {
    view.innerHTML = `<p class="eyebrow"><a href="#/audits">${trText('Audits')}</a></p><h1>${trText('Audit templates')}</h1>
      <div class="list">${ts.map((x) => `<a class="card item linkcard" href="#/audit-templates?k=${esc(x.key)}"><div class="t"><b data-raw>${esc(auditTitle(x))}</b><span class="muted"><span data-raw>${esc(where(x.restaurant_id))}</span> · ${trText('{n} items').replace('{n}', live(x))} · ${trText('version')} ${x.version}${x.active ? '' : ` · ${trText('switched off')}`}</span></div><span class="chev">›</span></a>`).join('')}</div>
      <p style="margin-top:14px"><a class="btn" href="#/audit-templates?k=new">${trText('New template')}</a></p>`;
    return;
  }
  const inp = (attr, label, v) => `<label>${trText(label)}<input type="text" maxlength="200" ${attr} value="${esc(v || '')}"></label>`;
  const row = (f) => `<details class="card fold audtpl" data-row data-iid="${esc(f.id || '')}" data-sev="${esc(f.severity || '')}"${f.id ? '' : ' open'}><summary><span data-raw>${esc(fLabel(f) || trText('New item'))}</span>${f.critical ? ` <span class="pill declined">${trText('Critical')}</span>` : ''}${f.retired ? ` <span class="pill">${trText('Retired')}</span>` : ''}${f.only ? ` <span class="pill">${esc(trText('Only {n}').replace('{n}', where(f.only)))}</span>` : ''}</summary>
    ${inp('data-en', 'English', f.label)}${inp('data-sr', 'Serbian', f.label_sr)}
    <div class="two">${inp('data-se', 'Section (English)', f.section_en)}${inp('data-ss', 'Section (Serbian)', f.section)}</div>
    <label>${trText('Points')}<input type="number" min="1" max="100" data-pts value="${f.points || 10}"></label>
    <label class="check"><input type="checkbox" data-crit ${f.critical ? 'checked' : ''}> ${trText('Critical')}</label>
    <label class="check"><input type="checkbox" data-photo ${f.photo_required ? 'checked' : ''}> ${trText('Photo needed if not right')}</label>
    <label class="check"><input type="checkbox" data-ret ${f.retired ? 'checked' : ''}> ${trText('Retired (not in new audits)')}</label></details>`;
  view.innerHTML = `<p class="eyebrow"><a href="#/audit-templates">${trText('Audit templates')}</a></p><h1 data-raw>${esc(k === 'new' ? trText('New template') : auditTitle(t))}</h1>
    <form id="tpl">${inp('id="tp-en" required', 'Name in English', t.title)}${inp('id="tp-sr" required', 'Name in Serbian', t.title_sr)}
      <label>${trText('Used at')}<select id="tp-r"><option value="">${esc(trText('All restaurants'))}</option>${rests.map((r) => `<option value="${r.id}"${r.id === t.restaurant_id ? ' selected' : ''}>${esc(r.name)}</option>`).join('')}</select></label>
      <label class="check"><input type="checkbox" id="tp-on" ${t.active ? 'checked' : ''}> ${trText('In use')}</label>
      <p class="muted">${trText('Audits already started keep the items they started with.')}</p>
      <div id="tp-rows">${(t.fields || []).filter((f) => f.type === 'check').map(row).join('')}</div>
      <p><button type="button" id="tp-add">${trText('Add item')}</button></p>
      <p class="error" id="tp-m" role="alert"></p><div class="row end"><button class="primary" type="submit">${trText('Save template')}</button></div></form>
    ${t.id && t.restaurant_id && rests.some((r) => r.id !== t.restaurant_id) ? `<div class="card"><label>${trText('Copy to restaurant')}<select id="tp-cr">${rests.filter((r) => r.id !== t.restaurant_id).map((r) => `<option value="${r.id}">${esc(r.name)}</option>`).join('')}</select></label>
      <p class="error" id="tp-cm" role="alert"></p><div class="row end"><button type="button" id="tp-copy">${trText('Copy')}</button></div></div>` : ''}`;
  if ($('#tp-copy')) $('#tp-copy').onclick = async (e) => {
    e.target.disabled = true; $('#tp-cm').textContent = '';
    try { await q(sb.rpc('copy_audit_template', { p_template: t.id, p_rid: $('#tp-cr').value })); sessionStorage.setItem('flash', trText('Template copied.')); await loadMe(); go('#/audit-templates'); }
    catch (err) { $('#tp-cm').textContent = trText(plainError(err)); e.target.disabled = false; }
  };
  $('#tp-add').onclick = () => { const last = [...view.querySelectorAll('[data-row]')].pop();
    $('#tp-rows').insertAdjacentHTML('beforeend', row(last ? { section: $('[data-ss]', last).value, section_en: $('[data-se]', last).value } : {})); };
  $('#tpl').onsubmit = async (ev) => {
    ev.preventDefault(); const b = $('#tpl button[type=submit]'); b.disabled = true; $('#tp-m').textContent = '';
    const items = [...view.querySelectorAll('[data-row]')].map((r) => ({ id: r.dataset.iid, severity: r.dataset.sev || null, label: $('[data-en]', r).value.trim(), label_sr: $('[data-sr]', r).value.trim(),
      section_en: $('[data-se]', r).value.trim(), section: $('[data-ss]', r).value.trim(), points: Number($('[data-pts]', r).value) || 10,
      critical: $('[data-crit]', r).checked, photo_required: $('[data-photo]', r).checked, retired: $('[data-ret]', r).checked }));
    try {
      await q(sb.rpc('save_audit_template', { p_key: t.key || null, p_title: $('#tp-en').value.trim(), p_title_sr: $('#tp-sr').value.trim(), p_rid: $('#tp-r').value || null, p_items: items, p_active: $('#tp-on').checked }));
      sessionStorage.setItem('flash', trText('Template saved.')); await loadMe(); go('#/audit-templates');
    } catch (err) { $('#tp-m').textContent = trText(plainError(err)); b.disabled = false; }
  };
}

// ---- Reporting > Audits: per restaurant and checklist, month by month; independent and self kept apart.
function auditChart(months, rows, label) {
  const W = 320, H = 110, L = 30, R = 8, T = 8, B = 20;
  const x = (i) => L + (months.length < 2 ? (W - L - R) / 2 : i * (W - L - R) / (months.length - 1)), y = (v) => T + (H - T - B) * (1 - v / 100);
  const mon = (m) => parseYmd(m).toLocaleDateString(srLang() ? 'sr-Latn-RS' : 'en-GB', { month: 'short' });
  const series = (ind) => {
    const pts = months.map((m, i) => { const r = rows.find((z) => z.month === m && z.independent === ind); return r ? { i, r } : null; }).filter(Boolean);
    const cls = ind ? 'ind' : 'self';
    return `${pts.length > 1 ? `<polyline class="${cls}" points="${pts.map((p) => `${x(p.i)},${y(p.r.avg_score)}`).join(' ')}"/>` : ''}${pts.map((p) => `<circle class="${cls}${p.r.crit_fails ? ' crit' : ''}" cx="${x(p.i)}" cy="${y(p.r.avg_score)}" r="4"><title>${esc(`${mon(p.r.month)} · ${auditKind(ind)} · ${pctTxt(p.r.avg_score)}${p.r.crit_fails ? ` · ${trText('Failed - critical')}` : ''}`)}</title></circle>`).join('')}`;
  };
  return `<svg class="audchart" viewBox="0 0 ${W} ${H}" role="img" aria-label="${esc(label)}">${[0, 50, 100].map((v) => `<line class="grid" x1="${L}" x2="${W - R}" y1="${y(v)}" y2="${y(v)}"/><text x="${L - 4}" y="${y(v) + 3}" text-anchor="end">${v}</text>`).join('')}${months.map((m, i) => `<text x="${x(i)}" y="${H - 6}" text-anchor="middle">${esc(mon(m))}</text>`).join('')}${series(true)}${series(false)}</svg>`;
}
async function showCCAudits(params) {
  const st = await ccState(params); if (!st.mine.length) { return noAccess(); }
  view.className = '';
  const n = [3, 6, 12].includes(Number(params.get('m'))) ? Number(params.get('m')) : 6;
  const [all, rec] = await Promise.all([rpcAll('audit_trend', { p_months: n }, 'restaurant', 'restaurant_id', 'key', 'month', 'independent'), groupAudits() ? q(sb.rpc('audit_recurring')).catch(() => []) : []]);
  const rows = all.filter((x) => st.ids.includes(x.restaurant_id));
  const months = Array.from({ length: n }, (_, i) => addMonths(today(), i - n + 1));
  const groups = [...new Map(rows.map((x) => [x.restaurant_id + x.key, x])).values()];
  const mon = (m) => parseYmd(m).toLocaleDateString(srLang() ? 'sr-Latn-RS' : 'en-GB', { month: 'short', year: '2-digit' });
  const tl = (g) => (srLang() && g.title_sr) || g.title;
  view.innerHTML = `${ccHead(st, trText('Audits'))}${ccTabs('/cc/audits', st)}
    <div class="placesel"><select data-places aria-label="${esc(trText('Period'))}">${[3, 6, 12].map((v) => `<option value="#/cc/audits?r=${st.rsel}&m=${v}"${v === n ? ' selected' : ''}>${esc(trText('{n} months').replace('{n}', v))}</option>`).join('')}</select></div>
    ${rows.length ? `<p class="audkey"><span><i class="ind"></i> ${trText('Independent audit')}</span> <span><i class="self"></i> ${trText('Self-assessment')}</span> <span><i class="crit"></i> ${trText('Failed - critical')}</span></p>
    <div class="audcharts">${groups.map((g) => `<div class="card"><b data-raw>${esc(g.restaurant)} · ${esc(tl(g))}</b>${auditChart(months, rows.filter((x) => x.restaurant_id === g.restaurant_id && x.key === g.key), `${g.restaurant} ${tl(g)}`)}</div>`).join('')}</div>
    <div class="grid-wrap"><table class="board"><thead><tr><th>${trText('Restaurant')}</th><th>${trText('Audit')}</th>${months.map((m) => `<th class="n">${esc(mon(m))}</th>`).join('')}</tr></thead><tbody>
      ${groups.flatMap((g) => [true, false].map((ind) => { const mine = rows.filter((x) => x.restaurant_id === g.restaurant_id && x.key === g.key && x.independent === ind);
        return mine.length ? `<tr><td data-raw>${esc(g.restaurant)}</td><td><span data-raw>${esc(tl(g))}</span><small class="muted" style="display:block">${auditKind(ind)}</small></td>${months.map((m) => { const x = mine.find((z) => z.month === m); return `<td class="n ${x && (x.crit_fails || x.avg_score < 80) ? 'bad' : ''}">${x ? `${pctTxt(x.avg_score)}${x.crit_fails ? ` <b title="${esc(trText('Failed - critical'))}">!</b>` : ''}` : '–'}</td>`; }).join('')}</tr>` : ''; })).join('')}</tbody></table></div>
    <p class="muted" style="font-size:13px">${trText('! = at least one audit that month failed on a critical item.')}</p>` : `<div class="notice">${trText('No audits in this period yet.')}</div>`}
    ${recurringHtml(rec || [])}
    <p><a href="#/audits">${trText('Open audits and corrective actions')} ›</a></p>`;
}
// ------------------------------------------------------------------ HR documents (HR phase 5)
// Group HR adds and opens them; the person opens their own on their own phone after confirming with the PIN.
// GMs and managers never see the files; a GM prints the "valid until" list.
const DOC_KIND = { contract: 'Employment contract', annex: 'Contract annex', id_card: 'ID card or passport', bank: 'Bank account', certificate: 'Certificate', health: 'Health certificate', permit: 'Work or residence permit', cv: 'CV', other: 'Other', payslip: 'Payslip' };
// HR documents: the group HR role only, not owners (owner decision 3, 18 Dec)
const docsHr = () => !!me?.strong && !!me.hr_role;
// Every opening goes through open_document: it is logged and gives a 2-minute read grant (panel round 1).
// Fresh board G: a payslip's name is built in the screen's language from its kind and month (stored titles are English).
function docTitle(d) {
  if (d.kind === 'payslip' && d.pay_month && SLIP_KIND[d.slip_kind]) return `${trText(SLIP_KIND[d.slip_kind])} ${d.pay_month.slice(5, 7)}/${d.pay_month.slice(0, 4)}`;
  return d.title;
}
async function openDoc(d, pin = null) {
  const r = await q(sb.rpc('open_document', { doc: d.id, pin }));
  if (r === 'wrong') throw new Error(trText('Wrong PIN.'));
  if (r === 'pin') {
    askPinSign(docTitle(d), d.kind === 'payslip' ? trText('Enter your PIN to open this payslip.') : trText('Enter your PIN to open your documents for the next 10 minutes.'), async (p) => {
      if ((await q(sb.rpc('open_document', { doc: d.id, pin: p }))) !== 'ok') throw new Error(trText('Wrong PIN.'));
      setTimeout(() => showDocFile(d).catch(fail), 0);   // after the PIN sheet has closed
    });
    return;
  }
  await showDocFile(d);
}
async function showDocFile(d) {
  const { data, error } = await sb.storage.from('hr-docs').download(d.file_path);
  if (error) throw new Error(`${trText('The document could not be opened')}: ${error.message}`);
  const url = URL.createObjectURL(data.type ? data : new Blob([data], { type: d.mime }));
  // Never send the app's own tab to the file (an installed app has no way back).
  if (d.mime !== 'application/pdf') {
    sheet.innerHTML = `<div class="card wide" role="dialog" aria-modal="true" aria-label="${esc(docTitle(d))}"><div class="row"><b data-raw>${esc(docTitle(d))}</b><span class="spacer"></span><button type="button" id="dv-x">${trText('Close')}</button></div><img src="${url}" alt="${esc(docTitle(d))}" style="max-width:100%;margin-top:10px"></div>`;
    sheet.hidden = false;
    const close = () => { sheet.hidden = true; sheet.innerHTML = ''; URL.revokeObjectURL(url); };
    $('#dv-x', sheet).onclick = close; sheet.onclick = (ev) => { if (ev.target === sheet) close(); };
    return;
  }
  const a = document.createElement('a');
  a.href = url; a.download = `${(docTitle(d) || 'document').replace(/[^\p{L}\p{N} ._-]+/gu, '-').trim()}.pdf`; a.rel = 'noopener';
  document.body.append(a); a.click(); a.remove();
  setTimeout(() => URL.revokeObjectURL(url), 60e3);
}
const SLIP_KIND = { pay: 'Payslip', advance: 'Advance', correction: 'Correction' };
const slipNote = (d) => (d.kind !== 'payslip' ? '' : d.delivery === 'paper' ? ` · ${d.paper_given_at ? `${trText('handed over on paper')} ${fullDate(d.paper_given_at.slice(0, 10))}` : `<span class="warn">${trText('to hand over on paper')}</span>`}`
  : d.received_at ? ` · ${trText('opened')} ${fullDate(d.received_at.slice(0, 10))}` : ` · ${trText('not opened yet')}`);
const docRow = (d, canEdit) => `<div class="card item"><div class="t"><b data-raw>${esc(docTitle(d))}</b><span class="muted">${esc(trText(DOC_KIND[d.kind] || d.kind))}${slipNote(d)} · ${trText('added')} ${dayLabel(d.uploaded_at.slice(0, 10))}${d.valid_until ? ` · <span class="${d.valid_until < today() ? 'bad' : d.valid_until <= addDays(today(), 30) ? 'warn' : ''}">${trText('valid until')} ${fullDate(d.valid_until)}</span>` : ''}</span></div>
  <button type="button" data-doc="${d.id}">${trText('Open')}</button>${canEdit ? ` <button type="button" class="link" data-docrm="${d.id}">${trText('Remove')}</button>` : ''}</div>`;
// Group HR (or the owner): sickness or leave recorded late, also into a locked week or a closed month, and a new start.
// Hours worked on a day of approved leave: HR or the GM takes the day out of the leave so it does not count against it.
async function workedOnLeaveInto(slot, p) {
  // Worked days inside an approved leave (hours at every restaurant), and sickness that a manager can end early.
  const rows = (await q(sb.rpc('worked_on_leave', { pid: p.id })).catch(() => []) || []).filter((r) => r.worked?.length || (r.can_end && r.end_date >= today()));
  if (!rows?.length) { slot.innerHTML = ''; return; }
  const yest = addDays(today(), -1);
  const item = (r) => {
    const sick = r.kind === 'sick' || r.kind === 'maternity';
    const days = (r.worked || []).map((d) => dayLabel(d)).join(', ');
    let h = `<div class="wol-r" style="margin:8px 0"><div>${esc(trText(REQ_LABEL[r.kind] || r.kind))} · ${dayLabel(r.start_date)} – ${dayLabel(r.end_date)}</div>`;
    if (r.worked?.length) {
      h += `<div class="muted" style="font-size:13px">${esc(trText('Worked on: {x}').replace('{x}', days))}</div>`;
      if (!r.can_fix) h += `<div class="muted" style="font-size:13px">${esc(trText(r.kind === 'maternity' ? 'Group HR fixes this.' : 'Group HR fixes this: the week is locked or the month is closed.'))}</div>`;
      else if (sick) h += `<div class="muted" style="font-size:13px">${esc(trText('Those hours are paid as work. The sickness stays as one, so the employer\'s 30 days do not start again.'))}</div>
        <button type="button" data-wol="${r.req}" data-d="${r.worked[0]}">${trText('Checked')}</button>`;
      else h += `<button type="button" data-wol="${r.req}" data-d="${r.worked[0]}">${trText('Take the worked days out of the leave')}</button>`;
    }
    if (r.kind === 'maternity' && me.is_group_hr) {
      h += `<div class="row" style="gap:8px;align-items:end;margin-top:6px"><div><label for="bd-${r.req}">${trText('Child\'s birth date')}</label>
        <input id="bd-${r.req}" type="date" max="${today()}" min="${addDays(r.start_date, -14)}"></div>
        <button type="button" data-bd="${r.req}">${trText('Save')}</button></div>
        <p class="muted" style="font-size:13px;margin:2px 0 0">${esc(trText('The leave lasts at least until the child is 3 months old.'))}</p>`;
    }
    if (sick && r.can_end && r.end_date >= today()) {
      const last = yest < r.start_date ? r.start_date : yest;
      h += `<div class="row" style="gap:8px;align-items:end;margin-top:6px"><div><label for="ea-${r.req}">${trText('Back at work: last day of the absence')}</label>
        <input id="ea-${r.req}" type="date" value="${last}" min="${last}" max="${addDays(r.end_date, -1) < today() ? addDays(r.end_date, -1) : today()}"></div>
        <button type="button" data-end="${r.req}">${trText('End it')}</button></div>`;
    }
    return h + '</div>';
  };
  slot.innerHTML = `<div class="card"><b>${trText('Leave and sickness to check')}</b>
    <p class="muted" style="font-size:13px;margin:4px 0 8px">${esc(trText('Worked days are taken out of a leave so they do not count against it. A sickness is ended when they are back.'))}</p>
    ${rows.map(item).join('')}<p class="error" id="wol-m" role="alert"></p></div>`;
  slot.querySelectorAll('[data-wol]').forEach((b) => { b.onclick = async () => {
    b.disabled = true;
    try { await q(sb.rpc('take_day_out_of_leave', { req: b.dataset.wol, d: b.dataset.d })); await workedOnLeaveInto(slot, p); }
    catch (err) { $('#wol-m', slot).textContent = plainError(err); b.disabled = false; }
  }; });
  const mat = rows.filter((r) => r.kind === 'maternity').map((r) => r.req);
  if (mat.length && me.is_group_hr) q(sb.from('requests').select('id, child_birth_date').in('id', mat)).then((xs) => (xs || []).forEach((x) => { const i = $(`#bd-${x.id}`, slot); if (i && x.child_birth_date) i.value = x.child_birth_date; })).catch(() => {});
  slot.querySelectorAll('[data-bd]').forEach((b) => { b.onclick = async () => {
    const v = $(`#bd-${b.dataset.bd}`, slot).value;
    if (!v) { $('#wol-m', slot).textContent = trText('Choose the birth date'); return; }
    b.disabled = true;
    try { const end = await q(sb.rpc('set_child_birth_date', { req: b.dataset.bd, d: v })); b.disabled = false; $('#wol-m', slot).className = 'ok';
      $('#wol-m', slot).textContent = `${trText('Saved. The leave runs to')} ${fullStop(fullDate(end))}`; }
    catch (err) { $('#wol-m', slot).className = 'error'; $('#wol-m', slot).textContent = plainError(err); b.disabled = false; }
  }; });
  slot.querySelectorAll('[data-end]').forEach((b) => { b.onclick = async () => {
    const v = $(`#ea-${b.dataset.end}`, slot).value;
    if (!v) return;
    b.disabled = true;
    try { await q(sb.rpc('end_absence_early', { req: b.dataset.end, last_day: v })); sessionStorage.setItem('flash', trText('Ended. They can clock in again.')); render(); }
    catch (err) { $('#wol-m', slot).textContent = plainError(err); b.disabled = false; }
  }; });
}
function hrExtrasInto(slot, p) {
  if (!(me.strong && (me.is_group_hr || isOwner())) || !p?.id) { slot.remove(); return; }
  const left = p.end_date && p.end_date < today();
  const rs = (me.restaurants || []).filter((r) => r.kind !== 'head_office');
  slot.innerHTML = `<details class="card fold"><summary>${trText('Record an absence (also late)')}</summary>
    <p class="muted" style="font-size:13px">${esc(trText('For a sick note or leave that arrives after the week is locked or the month is closed. It goes into the next payroll file as a correction (up to 6 months back).'))}</p>
    <form id="f-hrx"><div class="two"><div><label for="hx-k">${trText('Type')}</label><select id="hx-k"><option value="sick">${trText('Sick')}</option><option value="annual_leave">${trText('Annual leave')}</option><option value="paid_leave">${trText('Paid leave')}</option><option value="unpaid_leave">${trText('Unpaid leave')}</option><option value="maternity">${trText('Maternity leave')}</option></select></div><div></div></div>
      <div class="two"><div><label for="hx-s">${trText('From')}</label><input id="hx-s" type="date" required></div><div><label for="hx-e">${trText('To')}</label><input id="hx-e" type="date" required></div></div>
      <label for="hx-n">${trText('Note (e.g. sick note number, or why it is late)')}</label><input id="hx-n" maxlength="200" required>
      <div id="hx-rb" hidden><label for="hx-r">${trText('Reason')}</label><input id="hx-r" maxlength="120" list="hx-rl"><datalist id="hx-rl"></datalist></div>
      <div id="hx-bb" hidden><label for="hx-b">${trText('Child\'s birth date (once born)')}</label><input id="hx-b" type="date" max="${today()}">
        <p class="muted" style="font-size:13px;margin:2px 0 0">${esc(trText('The leave lasts at least until the child is 3 months old.'))}</p></div>
      <p class="error" id="hx-m" role="alert"></p><div class="row end"><button class="primary" type="submit">${trText('Record')}</button></div></form></details>
    ${left ? `<details class="card fold" id="rehire"><summary>${trText('New start')}</summary>
      <p class="muted" style="font-size:13px">${esc(trText('For a rehire, a move to another company, or agency to employee. A new record starts; their sign-in moves to it and the old record keeps the history. Set pay and the starter list on the new record.'))}</p>
      <form id="f-rh"><div class="two"><div><label for="rh-r">${trText('Restaurant')}</label><select id="rh-r">${rs.map((r) => `<option value="${r.id}" ${r.id === p.restaurant_id ? 'selected' : ''}>${esc(r.name)}</option>`).join('')}</select></div>
        <div><label for="rh-s">${trText('First day')}</label><input id="rh-s" type="date" min="${addDays(p.end_date, 1)}" required></div></div>
        <label for="rh-e">${trText('Employer')}</label><select id="rh-e"></select>
        <p class="muted" style="font-size:13px;margin-top:2px">${esc(trText('A different employer needs a new privacy notice and new consent for payslips in the app; the person is asked again.'))}</p>
        <label class="check" for="rh-a"><input type="checkbox" id="rh-a"> <span>${trText('Agency staff')}</span></label>
        <p class="muted" style="font-size:13px">${esc(trText('Years of service, the PIN, documents and payslips move to the new record. Agency time does not count as service.'))}</p>
        <p class="error" id="rh-m" role="alert"></p><div class="row end"><button class="primary" type="submit">${trText('Make the new start')}</button></div></form></details>` : ''}
    <div id="hrx-more"></div>
    ${me.hr_role ? `<div class="card"><p class="muted" style="margin-top:0;font-size:13px">${trText('For a request to see one\'s data, also from someone who has left. The download is recorded.')}</p><button type="button" id="hx-export">${trText('Download this person\'s data')}</button><p class="error" id="hx-em" role="alert"></p></div>` : ''}`;
  if ($('#hx-export')) $('#hx-export').onclick = async (e) => {
    e.target.disabled = true; $('#hx-em').textContent = '';
    try { downloadJson(await q(sb.rpc('person_export', { p_person: p.id })), `person-data-${today()}.json`); }
    catch (err) { $('#hx-em').textContent = trText(plainError(err)); }
    e.target.disabled = false;
  };
  // pending requests HR can approve late (locked week or closed month), and the extra hours they agreed to
  Promise.all([
    q(sb.from('requests').select('id, kind, start_date, end_date, note, reason').eq('person_id', p.id).eq('status', 'pending').neq('kind', 'swap').order('start_date')).then(withFaith).catch(() => []),
    q(sb.from('extra_hours').select('id, week_start, hours, agreed_at, declined_at, withdrawn_at').eq('person_id', p.id).order('week_start', { ascending: false }).limit(20)).catch(() => []),
    q(sb.from('requests').select('id, restaurant_id, person_id, kind, status, start_date, end_date').eq('person_id', p.id).eq('kind', 'sick').eq('status', 'approved').order('start_date', { ascending: false }).limit(10)).then(withHealth).catch(() => []),
  ]).then(([pend, xh, sickList]) => {
    const box = $('#hrx-more'); if (!box) return;
    box.innerHTML = `${sickList.length && lawOn('sicknote') ? `<div class="card"><b>${trText('Sick days and doctor\'s notes')}</b>
      ${sickList.map((r) => `<div class="row" style="gap:8px;align-items:center;margin:6px 0;flex-wrap:wrap"><span>${dayLabel(r.start_date)}${r.end_date !== r.start_date ? ` – ${dayLabel(r.end_date)}` : ''}</span>${sickNoteHtml(r)}</div>`).join('')}
      ${me.is_group_hr || p.id === me.person_id ? '' : `<p class="muted" style="font-size:13px">${trText('Only the person or group HR can upload or open the note.')}</p>`}</div>` : ''}${pend.length ? `<div class="card"><b>${trText('Waiting for approval')}</b> <span class="muted">${pend.length}</span>
      <p class="muted" style="font-size:13px;margin:4px 0 8px">${esc(trText('If the week is locked or the month closed, approve it here with a note (e.g. the sick note number).'))}</p>
      ${pend.map((r) => `<div class="row" style="gap:8px;align-items:center;margin:6px 0;flex-wrap:wrap"><span>${esc(trText(REQ_LABEL[r.kind] || r.kind))} · ${dayLabel(r.start_date)}${r.end_date !== r.start_date ? ` – ${dayLabel(r.end_date)}` : ''}</span>${leaveWhy(r)}
        <input data-hrn="${r.id}" maxlength="200" placeholder="${esc(trText('Note'))}" style="max-width:200px"><button type="button" data-hra="${r.id}">${trText('Approve late')}</button></div>`).join('')}
      <p class="error" id="hra-m" role="alert"></p></div>` : ''}
      ${xh.length ? `<details class="card fold"><summary>${trText('Extra hours agreed')} <span class="muted">${xh.filter((x) => x.agreed_at).length}</span></summary>
        <table class="board"><thead><tr><th>${trText('Week of')}</th><th class="n">${trText('Hours')}</th><th>${trText('Answer')}</th></tr></thead><tbody>
        ${xh.map((x) => `<tr><td>${dayLabel(x.week_start)}</td><td class="n">${x.hours}</td><td>${x.agreed_at ? `${trText('Agreed')} ${fullDate(x.agreed_at.slice(0, 10))}` : x.withdrawn_at ? trText('Withdrawn by the restaurant') : x.declined_at ? trText('Said no') : `${trText('Waiting')} <button type="button" class="link" data-xw="${x.id}">${trText('Withdraw')}</button>`}</td></tr>`).join('')}</tbody></table></details>` : ''}`;
    bindSickNotes(box, sickList);
    box.querySelectorAll('[data-xw]').forEach((b) => { b.onclick = async () => {
      b.disabled = true;
      try { await q(sb.rpc('withdraw_extra_hours', { xid: b.dataset.xw })); b.closest('td').textContent = trText('Withdrawn.'); }
      catch (err) { fail(err); b.disabled = false; }
    }; });
    box.querySelectorAll('[data-hra]').forEach((b) => { b.onclick = async () => {
      const note = box.querySelector(`[data-hrn="${b.dataset.hra}"]`).value.trim();
      if (!note) { $('#hra-m', box).textContent = trText('Add a note, e.g. the sick note number or why it is recorded late'); return; }
      b.disabled = true;
      try { await q(sb.rpc('hr_approve_request', { req: b.dataset.hra, note_text: note })); b.closest('.row').innerHTML = `<span class="ok">${trText('Approved.')}</span>`; }
      catch (err) { $('#hra-m', box).textContent = plainError(err); b.disabled = false; }
    }; });
  });
  loadHolidays().then((l) => { const d = $('#hx-rl'); if (d) d.innerHTML = [...new Set(l.map((h) => (srLang() ? `Verski praznik: ${h.name_sr}` : `Religious holiday: ${h.name_en}`)))].map((v) => `<option value="${esc(v)}"></option>`).join(''); });
  $('#hx-k').onchange = (e) => { $('#hx-rb').hidden = e.target.value !== 'paid_leave'; $('#hx-bb').hidden = e.target.value !== 'maternity'; };
  $('#hx-s').onchange = () => { if (!$('#hx-e').value || $('#hx-e').value < $('#hx-s').value) $('#hx-e').value = $('#hx-s').value; };
  $('#f-hrx').onsubmit = async (ev) => {
    ev.preventDefault(); const b = ev.submitter; b.disabled = true; $('#hx-m').textContent = '';
    try {
      await q(sb.rpc('hr_record_absence', { pid: p.id, p_kind: $('#hx-k').value, d_from: $('#hx-s').value, d_to: $('#hx-e').value,
        note_text: $('#hx-n').value.trim(), reason_text: $('#hx-r').value.trim() || null,
        p_birth: $('#hx-k').value === 'maternity' ? ($('#hx-b').value || null) : null }));
      $('#hx-m').className = 'ok'; $('#hx-m').textContent = trText('Recorded. If that month is already closed for payroll, it goes into the next file as a correction.'); ev.target.reset();
    } catch (err) { $('#hx-m').className = 'error'; $('#hx-m').textContent = plainError(err); }
    b.disabled = false;
  };
  if ($('#rh-e')) Promise.all([q(sb.from('companies').select('id, name').order('name')), q(sb.from('restaurants').select('id, company_id'))]).then(([cs, rr]) => {
    const el = $('#rh-e'); if (!el) return;
    const coOf = (rid) => (rr || []).find((r) => r.id === rid)?.company_id || null;
    el.innerHTML = `${p.employer_id ? '' : `<option value="">${trText('The new restaurant\'s company')}</option>`}`
      + (cs || []).map((c) => `<option value="${c.id}" ${c.id === p.employer_id ? 'selected' : ''}>${esc(c.name)}</option>`).join('');
    el.insertAdjacentHTML('afterend', '<p class="notice" id="rh-w" hidden style="font-size:13px"></p>');
    const check = () => {
      const co = coOf($('#rh-r').value), pick = el.value || co, w = $('#rh-w');
      w.hidden = !(co && pick && pick !== co);
      w.textContent = w.hidden ? '' : trText('This employer is not the company of the restaurant you picked. Check it is right: payroll and the recharge between companies follow the employer.');
    };
    el.onchange = check; $('#rh-r').addEventListener('change', check); check();
  }).catch(() => {});
  if ($('#f-rh')) $('#f-rh').onsubmit = async (ev) => {
    ev.preventDefault(); const b = ev.submitter; b.disabled = true; $('#rh-m').textContent = '';
    try {
      const nid = await q(sb.rpc('rehire_person', { old_id: p.id, new_rid: $('#rh-r').value, new_start: $('#rh-s').value, new_agency: $('#rh-a').checked, new_employer: $('#rh-e').value || null }));
      go(`#/person?id=${nid}`);
    } catch (err) { $('#rh-m').textContent = plainError(err); b.disabled = false; }
  };
}
async function personDocsInto(slot, p) {
  if (!docsHr() || !p?.id) { slot.remove(); return; }
  const unlockBtn = () => {
    if ($('#docs-unlock', slot)) $('#docs-unlock', slot).onclick = async (ev) => {
      ev.target.disabled = true;
      try { const code = await q(sb.rpc('hr_unlock_documents', { pid: p.id })); $('#docs-code', slot).textContent = `${trText('Code')}: ${code} (${trText('valid 7 days')})`; ev.target.remove(); } catch (err) { fail(err); ev.target.disabled = false; }
    };
  };
  const lockedBox = (why) => `<div class="notice warn" style="margin:6px 0">${trText(why)} <button type="button" id="docs-unlock">${trText('Make an unlock code')}</button> <b id="docs-code" data-raw></b></div>`;
  if (p.agency) {
    slot.innerHTML = `<p class="muted" style="font-size:13px">${trText('Agency staff have no HR documents here; their agency keeps them.')}</p>${p.docs_locked ? lockedBox('Their PIN was set by someone else. Make a code and give it to them in person, after checking their ID. They enter it under Me with their own PIN.') : ''}`;
    unlockBtn(); return;
  }
  const all = await q(sb.from('hr_documents').select('*').eq('person_id', p.id).order('uploaded_at', { ascending: false })).catch(() => []);
  const docs = all.filter((d) => d.kind !== 'payslip'), slips = all.filter((d) => d.kind === 'payslip');
  slot.innerHTML = `<details class="card fold" ${docs.length ? '' : 'open'}><summary>${trText('Documents')} <span class="muted">${docs.length}</span></summary>
    <p class="muted" style="font-size:13px">${esc(trText('Only group HR and the person see these. The person opens them on their own phone, with their PIN.'))}</p>
    <form id="f-pno" class="row" style="gap:8px;align-items:flex-end;margin-bottom:6px"><div><label for="pno">${trText('Payroll number (šifra)')}</label><input id="pno" maxlength="20" pattern="[A-Za-z0-9][A-Za-z0-9\-]{0,19}" value="${esc(p.payroll_no || '')}" style="max-width:160px"></div><button type="submit">${trText('Save')}</button></form>
    <p class="muted" style="font-size:13px;margin-top:0">${p.payslip_consent_at ? `${trText('Payslips in the app: agreed on')} ${fullDate(p.payslip_consent_at.slice(0, 10))} <button type="button" class="link" id="pc-paper">${trText('Back to paper')}</button>` : trText('Payslips on paper: has not agreed to payslips in the app yet.')}</p>
    ${p.docs_locked ? lockedBox('Documents and payslips are locked because the PIN was set by someone else. Make a code and give it to them in person, after checking their ID. They enter it with their own PIN.') : ''}
    <p class="error" id="pnomsg" role="alert"></p>
    ${docs.length ? `<div class="list">${docs.map((d) => docRow(d, true)).join('')}</div>` : ''}
    ${slips.length ? `<details style="margin-top:10px"><summary>${trText('Payslips')} <span class="muted">${slips.length}</span></summary><div class="list">${slips.map((d) => docRow(d, true)).join('')}</div></details>` : ''}
    <form id="f-doc" style="margin-top:12px"><div class="two"><div><label for="dk">${trText('Kind')}</label><select id="dk">${Object.entries(DOC_KIND).filter(([k]) => k !== 'payslip').map(([k, t]) => `<option value="${k}">${esc(trText(t))}</option>`).join('')}</select></div>
      <div><label for="dv">${trText('Valid until (optional)')}</label><input id="dv" type="date"></div></div>
      <label for="dt">${trText('Title')}</label><input id="dt" maxlength="120" required placeholder="${esc(trText('e.g. Employment contract 2026'))}">
      <label for="df">${trText('File (PDF or photo, up to 10 MB)')}</label><input id="df" type="file" accept="application/pdf,image/jpeg,image/png" required>
      <p class="error" id="dmsg" role="alert"></p><div class="row end"><button class="primary" type="submit">${trText('Add document')}</button></div></form></details>`;
  if ($('#pc-paper', slot)) $('#pc-paper', slot).onclick = async (e) => {
    if (!confirm(trText('This person gets payslips and HR letters on paper from now on. Go ahead?'))) return;
    e.target.disabled = true;
    try { await q(sb.rpc('withdraw_payslip_consent', { pid: p.id })); sessionStorage.setItem('flash', trText('Payslips go on paper from now on.')); render(); }
    catch (err) { $('#pnomsg').textContent = plainError(err); e.target.disabled = false; }
  };
  slot.querySelectorAll('[data-doc]').forEach((b) => { b.onclick = () => openDoc(all.find((d) => d.id === b.dataset.doc)).catch(fail); });
  unlockBtn();
  const pnoForm = $('#f-pno', slot), pnoIn = $('#pno', slot);
  const pnoMsg = document.createElement('p'); pnoMsg.className = 'error'; pnoMsg.id = 'pnonomsg'; pnoMsg.setAttribute('role', 'alert');
  pnoForm.onsubmit = async (ev) => {
    ev.preventDefault(); const b = ev.submitter; b.disabled = true; pnoMsg.textContent = '';
    try { await q(sb.rpc('set_payroll_no', { pid: p.id, no: pnoIn.value.trim() })); p.payroll_no = pnoIn.value.trim() || null; b.textContent = trText('Saved'); }
    catch (err) { pnoMsg.textContent = plainError(err); } finally { b.disabled = false; }
  };
  // Board r19: a pay code is looked for under Pay, at the top.
  view.querySelector('.psec[data-sec="pay"] .psec-b')?.prepend(pnoForm, pnoMsg);
  slot.querySelectorAll('[data-docrm]').forEach((b) => { b.onclick = async () => {
    if (b.dataset.sure !== '1') { b.dataset.sure = '1'; b.textContent = trText('Tap again to remove'); return; }
    try { await q(sb.rpc('remove_hr_document', { doc: b.dataset.docrm })); personDocsInto(slot, p); } catch (err) { fail(err); }
  }; });
  $('#dk', slot).onchange = () => { if (!$('#dt', slot).value) $('#dt', slot).placeholder = trText(DOC_KIND[$('#dk', slot).value]); };
  $('#f-doc', slot).onsubmit = async (ev) => {
    ev.preventDefault(); const b = ev.submitter; b.disabled = true; $('#dmsg', slot).textContent = '';
    try {
      const file = $('#df', slot).files[0];
      if (!file) throw new Error(trText('Pick a file'));
      if (file.size > 10485760) throw new Error(trText('That file is larger than 10 MB.'));
      const mime = ['application/pdf', 'image/jpeg', 'image/png'].includes(file.type) ? file.type : /\.pdf$/i.test(file.name) ? 'application/pdf' : null;
      if (!mime) throw new Error(trText('Only PDF, JPG or PNG files.'));
      const kind = $('#dk', slot).value, ext = { 'application/pdf': 'pdf', 'image/jpeg': 'jpg', 'image/png': 'png' }[mime];
      const path = `${p.id}/${kind}-${Date.now()}.${ext}`;
      const { error } = await sb.storage.from('hr-docs').upload(path, file, { upsert: false, contentType: mime });
      if (error) throw new Error(`${trText('The file could not be saved')}: ${error.message}`);
      await q(sb.rpc('add_hr_document', { pid: p.id, kind, title: $('#dt', slot).value.trim() || trText(DOC_KIND[kind]), path, mime, size_bytes: file.size, valid_until: $('#dv', slot).value || null }));
      personDocsInto(slot, p);
    } catch (err) { $('#dmsg', slot).textContent = plainError(err); b.disabled = false; }
  };
}
// My account: my own documents, only on my own phone and after my PIN.
// Leave kinds that get a written decision (Rešenje) with a PIN receipt: annual, paid and unpaid leave.
const LETTER_KINDS = ['annual_leave', 'paid_leave', 'unpaid_leave'];
// My leave decisions on My account (fresh board L): open, print, confirm receipt.
async function myLettersInto(slot) {
  if (!slot) return;
  const ls = await q(sb.from('leave_letters').select('request_id, number, issued_at, data, received_at').eq('person_id', me.person_id).is('voided_at', null).order('issued_at', { ascending: false }).limit(30)).catch(() => []);
  if (!ls.length) { slot.remove(); return; }
  const KL = { annual_leave: 'Annual leave', paid_leave: 'Paid leave', unpaid_leave: 'Unpaid leave' };
  slot.innerHTML = `<h2>${trText('My leave decisions')}</h2><div class="list">${ls.map((l) => `<a class="card item linkcard" href="#/letter?id=${l.request_id}"><div class="t"><b>${trText(KL[l.data?.kind || 'annual_leave'])}: ${srDate(l.data?.start)}–${srDate(l.data?.end)}</b>
    <span class="muted">${trText('Number')} <span data-raw>${esc(l.number)}</span>${l.received_at ? '' : ` · <span class="pill pending">${trText('Not received yet')}</span>`}</span></div><span class="chev">›</span></a>`).join('')}</div>`;
}
async function myDocsInto(slot) {
  // agency and head-office staff have no HR documents here, but a PIN set by someone else is unlocked with HR's code too
  const codeOnly = me.agency || me.head_office;
  const st = await q(sb.rpc('my_documents_state')).catch(() => null);
  if (!st || (!st.hr_locked && (codeOnly || !st.count))) { slot.remove(); return; }
  const mineOk = hasManagerRole() || ownPhone();
  if (!mineOk && codeOnly) { slot.innerHTML = `<div class="card"><b>${trText('Code from HR')}</b><p class="muted" style="margin:6px 0 0">${esc(trText('The code from HR is entered only on your own phone. Sign in on your phone and tick "This is my phone".'))}</p></div>`; return; }
  if (!mineOk) { slot.innerHTML = `<div class="card"><b>${trText('My documents')}</b><p class="muted" style="margin:6px 0 0">${esc(trText('Your contract and other HR documents open only on your own phone. Sign in on your phone and tick "This is my phone".'))}</p></div>`; return; }
  if (!st.unlocked && st.hr_locked) {
    slot.innerHTML = `<div class="card"><b>${trText(codeOnly ? 'Code from HR' : 'My documents')}</b> <span class="muted">${codeOnly ? '' : st.count || ''}</span><p class="muted" style="margin:6px 0 10px">${esc(trText(codeOnly ? 'Your PIN or password was set by someone else. Ask group HR for your code and enter it here. Until then you cannot confirm a close, a leave decision or extra hours.' : 'Your PIN or password was set by someone else. Ask group HR for your code and enter it here. Until then you cannot confirm a close, a leave decision or extra hours, and your documents stay locked.'))}${st.paper && !codeOnly ? ` ${esc(trText('Until then your payslips are given to you on paper.'))}` : ''}</p>
      <div class="row"><input id="md-code" inputmode="numeric" maxlength="6" autocomplete="one-time-code" placeholder="${esc(trText('Code from HR'))}" style="max-width:160px"><button type="button" id="md-code-go">${trText(codeOnly ? 'Enter the code' : 'Open my documents')}</button></div><p class="error" id="md-code-msg" role="alert"></p></div>`;
    $('#md-code-go', slot).onclick = () => {
      const code = $('#md-code', slot).value.trim();
      if (!/^\d{6}$/.test(code)) { $('#md-code-msg', slot).textContent = trText('Enter the 6-digit code from HR.'); return; }
      askPinSign(trText(codeOnly ? 'Enter the code' : 'Open my documents'), trText(codeOnly ? 'Enter your PIN with the code from HR.' : 'Enter your PIN to open your HR documents on this phone.'), async (pin) => {
        const r = await q(sb.rpc('unlock_my_documents', { pin, code }));
        if (r === 'pin') throw new Error(trText('Wrong PIN.'));
        if (r === 'code') throw new Error(trText('That code is not right'));
        if (r === 'expired') throw new Error(trText('This code is no longer valid. Ask HR for a new one'));
        if (codeOnly) { slot.innerHTML = `<div class="card"><p class="ok" style="margin:0">${trText('Done. You can confirm with your PIN again.')}</p></div>`; return; }
        myDocsInto(slot);
      });
    };
    return;
  }
  if (!st.unlocked) {
    slot.innerHTML = `<div class="card"><b>${trText('My documents')}</b> <span class="muted">${st.count}</span><p class="muted" style="margin:6px 0 10px">${esc(trText('Confirm with your PIN to open them. After a PIN reset you confirm again.'))}</p><button type="button" id="md-open">${trText('Open my documents')}</button></div>`;
    $('#md-open', slot).onclick = () => askPinSign(trText('Open my documents'), trText('Enter your PIN to open your HR documents on this phone.'), async (pin) => {
      if ((await q(sb.rpc('unlock_my_documents', { pin }))) !== 'ok') throw new Error(trText('Wrong PIN.')); myDocsInto(slot);
    });
    return;
  }
  const all = await q(sb.from('hr_documents').select('*').eq('person_id', me.person_id).order('uploaded_at', { ascending: false })).catch(() => []);
  const docs = all.filter((d) => d.kind !== 'payslip'), slips = all.filter((d) => d.kind === 'payslip').sort((a, b) => (b.pay_month || '').localeCompare(a.pay_month || ''));
  slot.innerHTML = `<div class="card"><b>${trText('My documents')}</b>
    ${docs.length ? `<div class="list" style="margin-top:10px">${docs.map((d) => docRow(d, false)).join('')}</div>` : ''}
    ${slips.length ? `<h3 style="margin:16px 0 6px">${trText('My payslips')}</h3><p class="muted" style="font-size:13px;margin:0 0 8px">${esc(trText('Your PIN is asked each time a payslip opens.'))}</p><div class="list">${slips.map((d) => docRow(d, false)).join('')}</div>` : ''}</div>`;
  slot.querySelectorAll('[data-doc]').forEach((b) => { b.onclick = () => {
    const d = all.find((x) => x.id === b.dataset.doc);
    if (d.kind !== 'payslip') { openDoc(d).catch(fail); return; }
    openDoc(d).catch(fail);
  }; });
}
// My details: agree to get payslips and HR letters in the app (tap + PIN); otherwise they come on paper.
async function myPayslipConsentInto(slot) {
  const st = await q(sb.rpc('my_documents_state')).catch(() => null);
  if (!st || st.agency || me.agency) { slot.remove(); return; }
  if (st.consent) {
    slot.innerHTML = `<div class="card"><b>${trText('Payslips in the app')}</b>
      <p class="muted" style="margin:6px 0 10px">${esc(trText('You agreed to get your payslips and HR letters in the app. You can go back to paper at any time.'))}</p>
      <button type="button" id="pc-no">${trText('Back to paper')}</button><p class="error" id="pc-m" role="alert"></p></div>`;
    $('#pc-no', slot).onclick = async (e) => {
      if (!confirm(trText('Get your payslips and HR letters on paper from now on?'))) return;
      e.target.disabled = true;
      try { await q(sb.rpc('withdraw_payslip_consent', { pid: me.person_id })); sessionStorage.setItem('flash', trText('From now on you get payslips on paper.')); render(); }
      catch (err) { $('#pc-m', slot).textContent = plainError(err); e.target.disabled = false; }
    };
    return;
  }
  slot.innerHTML = `<div class="card"><b>${trText('Payslips in the app')}</b>
    ${srLang() ? '' : `<p style="margin:6px 0 4px">I agree to receive my payslips and HR letters electronically in this app, instead of on paper. I can ask HR for paper at any time.</p>`}
    <p class="muted" lang="sr" style="font-size:13px;margin:0 0 10px">Saglasan/na sam da obračun zarade i akta poslodavca primam elektronski u ovoj aplikaciji umesto u papirnom obliku. U svakom trenutku mogu tražiti papirni primerak od HR-a grupe.</p>
    <button type="button" id="pc-yes">${trText('I agree, with my PIN')}</button></div>`;
  $('#pc-yes', slot).onclick = () => askPinSign(trText('Payslips in the app'), trText('Enter your PIN to agree. This is saved with the date and time.'), async (pin) => {
    if (!(await q(sb.rpc('consent_payslips', { pin })))) throw new Error(trText('Wrong PIN.')); slot.innerHTML = `<div class="card"><b>${trText('Payslips in the app')}</b><p class="muted" style="margin:6px 0 0">${trText('Thank you. Your payslips will appear under My documents.')}</p></div>`;
  });
}
// The GM's "valid until" list for printing: names, kind and dates, never the files.
// A witness or approver named in a close confirms it was them, or says it was not (panel round 1).
const SIGN_ROLE = { witness: 'Witness to the cash count', void: 'Approved voids and comps', paid_out: 'Approved paid-outs', edit: 'Approved a change to the figures' };
async function showSignoff(params) {
  view.className = 'narrowpage';
  const x = await q(sb.from('close_signoffs').select('id, restaurant_id, business_date, role, detail, answer, answered_at, note, person_id').eq('id', params.get('id') || '00000000-0000-0000-0000-000000000000')).then((r) => r?.[0]).catch(() => null);
  if (!x || x.person_id !== me.person_id) { view.innerHTML = `<p class="eyebrow"><a href="#/">${trText('Today')}</a></p><h1>${trText('Confirm the close')}</h1><div class="card"><p style="margin:0">${trText('This confirmation is not for you, or it no longer exists.')}</p></div>`; return; }
  const place = (me.restaurants || []).find((r) => r.id === x.restaurant_id)?.name || '';
  view.innerHTML = `<p class="eyebrow"><a href="#/">${trText('Today')}</a></p><h1>${trText('Confirm the close')}</h1>
    <div class="card"><p style="margin:0 0 6px" data-raw><b>${esc(place)}</b> · ${fullDate(x.business_date)}</p>
      <p style="margin:0 0 6px">${trText('You were named as')}: <b>${trText(SIGN_ROLE[x.role] || x.role)}</b></p>
      ${x.detail ? `<p class="muted" style="margin:0" data-raw>${esc(x.detail)}</p>` : ''}</div>
    ${x.answer ? `<div class="${x.answer === 'yes' ? 'ok' : 'notice'}">${x.answer === 'yes' ? trText('You confirmed it was you.') : `${trText('You said it was not you.')}${x.note ? ` <span data-raw>${esc(x.note)}</span>` : ''}`}</div>`
      : `<div class="row" style="gap:8px;margin-top:12px"><button class="primary" id="sg-yes">${trText('Yes, it was me')}</button><button id="sg-no2">${trText('No, it was not me')}</button></div>
         <div id="sg-nobox" hidden><label for="sg-note">${trText('What is wrong')}</label><textarea id="sg-note" rows="3" maxlength="300"></textarea>
         <div class="row end" style="margin-top:8px"><button class="primary" id="sg-send">${trText('Send to the owners')}</button></div></div>`}`;
  if (x.answer) return;
  const answer = (yes, note) => askPinSign(trText('Confirm the close'), yes ? trText('Enter your PIN to confirm it was you.') : trText('Enter your PIN. The owners and the person who closed will see your answer.'), async (pin) => {
    if (!(await q(sb.rpc('answer_close_signoff', { sid: x.id, yes, pin, note_text: note || null })))) throw new Error(trText('Wrong PIN.'));
    sessionStorage.setItem('flash', yes ? trText('Thank you. Confirmed.') : trText('Sent. The owners will look into it.')); render();
  });
  $('#sg-yes').onclick = () => answer(true);
  $('#sg-no2').onclick = () => { $('#sg-nobox').hidden = false; $('#sg-note').focus(); };
  $('#sg-send').onclick = () => { const n = $('#sg-note').value.trim(); if (!n) { $('#sg-note').setAttribute('aria-invalid', 'true'); $('#sg-note').focus(); return; } answer(false, n); };
}
// Fresh board G: another restaurant asks to borrow one of my people for a shift. Yes lends them for that day.
// Fresh board I (owner decision 1): hours typed or changed by hand, not from the clock, for one week: who typed, who confirmed.
async function showHandHours(params) {
  if (!managedRestaurants().length && !hrRestaurants().length && !isOwner()) return noAccess();
  const from = /^\d{4}-\d\d-\d\d$/.test(params.get('from') || '') ? monday(params.get('from')) : addDays(monday(businessDay()), -7);
  const to = addDays(from, 6), only = params.get('r');
  const rows = await allRows(() => sb.rpc('hand_hours', { p_from: from, p_to: to })).catch((e) => { console.error(e); return null; });
  if (rows == null) return noAccess();
  const list = only ? rows.filter((x) => x.restaurant_id === only) : rows;
  view.className = '';
  view.innerHTML = `<p class="eyebrow"><a href="#/g/today">${trText('Today')}</a></p><h1>${trText('Hours typed by hand')}</h1>
    <p class="muted">${trText('Hours that did not come from the clock: typed, filled from the rota, told after a forgotten clock-out, or moved outside the clocked times. Nobody confirms what they typed themselves; what a GM typed is confirmed by an owner or group HR.')}</p>
    <div class="row weeknav" style="margin:12px 0"><button id="hh-prev" aria-label="${esc(trText('Week before'))}">‹</button><b style="min-width:200px;text-align:center">${trText('Week of')} ${dayLabel(from)}</b>
      <button id="hh-next" aria-label="${esc(trText('Next week'))}" ${addDays(from, 7) > businessDay() ? 'disabled' : ''}>›</button></div>
    ${list.length ? `<div class="grid-wrap"><table class="board"><thead><tr><th>${trText('Restaurant')}</th><th>${trText('Day')}</th><th>${trText('Name')}</th><th>${trText('Times')}</th><th class="n">${trText('Hours')}</th>
      <th>${trText('Clock-in')}</th><th>${trText('Typed by')}</th><th>${trText('Confirmed by')}</th><th>${trText('Note')}</th></tr></thead><tbody>
      ${list.map((x) => `<tr><td data-raw>${esc(x.restaurant)}</td><td><a href="#/end?r=${x.restaurant_id}&d=${x.work_date}&at=hours">${dayLabel(x.work_date)}</a></td><td data-raw>${esc(x.person)}</td>
        <td>${hhmm(x.start_at)}–${hhmm(x.end_at)}</td><td class="n">${n2(x.hours)}</td><td>${x.clocked ? trText('Yes') : `<span class="pill pending">${trText('No')}</span>`}</td>
        <td data-raw>${esc(x.edited_by || trText('before change tracking'))}</td><td data-raw>${x.confirmed_by ? esc(x.confirmed_by) : `<span class="pill">${esc(trText('Not yet'))}</span>`}</td><td data-raw><small>${esc(noteTxt(x.note))}</small></td></tr>`).join('')}</tbody></table></div>`
      : `<div class="card"><p style="margin:0">${trText('No hours typed by hand this week.')}</p></div>`}`;
  $('#hh-prev').onclick = () => go(`#/handhours?from=${addDays(from, -7)}${only ? '&r=' + only : ''}`);
  $('#hh-next').onclick = () => go(`#/handhours?from=${addDays(from, 7)}${only ? '&r=' + only : ''}`);
}

async function showBorrow() {
  if (!managedRestaurants().length) return noAccess();
  view.className = 'narrowpage';
  const asks = (await q(sb.rpc('borrow_inbox')).catch(() => [])) || [];
  view.innerHTML = `<p class="eyebrow"><a href="#/">${trText('Today')}</a></p><h1>${trText('Cover asked by other restaurants')}</h1>
    ${asks.length ? `<div class="list">${asks.map((a) => `<div class="card item" data-b="${a.id}"><div class="t">
      <b><span data-raw>${esc(a.full_name)}</span> → <span data-raw>${esc(a.to_restaurant)}</span></b>
      <span>${dayLabel(a.work_date)} ${hhmm(a.start_at)}–${hhmm(a.end_at)}${a.job_title ? ` · <span data-raw>${esc(a.job_title)}</span>` : ''}</span>
      <span class="muted">${trText('Asked by')} <span data-raw>${esc(a.asked_by)}</span>${a.note ? ` · <span data-raw>${esc(a.note)}</span>` : ''}</span></div>
      ${a.still_open ? `<div class="row end" style="margin-top:8px"><input class="b-why" maxlength="300" placeholder="${esc(trText('Reason if no (optional)'))}" style="flex:1;min-width:140px"><button data-no="${a.id}">${trText('No')}</button><button class="primary" data-yes="${a.id}">${trText('Yes, lend them')}</button></div>`
        : `<p class="muted" style="margin:6px 0 0">${trText('Already covered by someone else.')}</p>`}</div>`).join('')}</div>`
      : `<div class="card"><p style="margin:0">${trText('No asks waiting.')}</p></div>`}`;
  const answer = (b, yes) => { b.onclick = async () => {
    b.disabled = true;
    try {
      const r = await q(sb.rpc('answer_borrow', { aid: b.dataset.yes || b.dataset.no, yes, why: yes ? null : b.closest('.row').querySelector('.b-why').value.trim() || null }));
      sessionStorage.setItem('flash', trText(r === 'yes' ? 'Lent for that day. They see the shift on their rota.' : r === 'gone' ? 'The shift was already covered.' : 'Sent: they cannot come.'));
      render();
    } catch (e) { fail(e); b.disabled = false; } }; };
  view.querySelectorAll('[data-yes]').forEach((b) => answer(b, true));
  view.querySelectorAll('[data-no]').forEach((b) => answer(b, false));
}

// A part-timer is asked to work more than the contract in one week: they agree with their PIN (paid +26%) or say no.
async function showExtra(params) {
  view.className = 'narrowpage';
  const x = await q(sb.from('extra_hours').select('*').eq('id', params.get('id') || '00000000-0000-0000-0000-000000000000')).then((r) => r?.[0]).catch(() => null);
  if (!x || x.person_id !== me.person_id) { view.innerHTML = `<p class="eyebrow"><a href="#/">${trText('Today')}</a></p><h1>${trText('Extra hours?')}</h1><div class="card"><p style="margin:0">${trText('This request is not for you, or it no longer exists.')}</p></div>`; return; }
  view.innerHTML = `<p class="eyebrow"><a href="#/">${trText('Today')}</a></p><h1>${trText('Extra hours?')}</h1>
    <div class="card"><p style="margin:0 0 6px"><b>${x.hours} h</b> ${trText('more than your contract')} · ${trText('Week of')} ${fullDate(x.week_start)}</p>
      <p class="muted" style="margin:0" id="xh-who"></p>
      <p class="muted" style="margin:0">${trText('Hours above your contract are paid with the 26% premium. You can say no.')}</p></div>
    ${x.agreed_at ? `<div class="ok">${trText('You agreed.')}</div>` : x.withdrawn_at ? `<div class="notice">${trText('The restaurant withdrew this ask. Nothing to answer.')}</div>` : x.declined_at ? `<div class="notice">${trText('You said no.')}</div>`
      : `<div class="row" style="gap:8px;margin-top:12px"><button class="primary" id="xh-yes">${trText('Yes, I agree')}</button><button id="xh-no">${trText('No')}</button></div>`}`;
  q(sb.rpc('extra_hours_restaurant', { xid: x.id })).then((n) => { if (n && $('#xh-who')) $('#xh-who').textContent = `${trText('Asking restaurant')}: ${n}`; }).catch(() => {});
  if (x.agreed_at || x.declined_at) return;
  $('#xh-yes').onclick = () => askPinSign(trText('Extra hours?'), trText('Enter your PIN to agree.'), async (pin) => {
    if (!(await q(sb.rpc('answer_extra_hours', { xid: x.id, yes: true, pin, hrs: x.hours })))) throw new Error(trText('Wrong PIN.'));
    sessionStorage.setItem('flash', trText('Thank you. Agreed.')); render();
  });
  $('#xh-no').onclick = async (e) => { e.target.disabled = true; try { await q(sb.rpc('answer_extra_hours', { xid: x.id, yes: false, hrs: x.hours })); render(); } catch (err) { fail(err); e.target.disabled = false; } };
}
// ------------------------------------------------------------------ anonymous staff surveys
// Owners or group HR pick questions from a standard bank (or write their own) and send them to a restaurant, a
// department or everyone. Answers keep only the restaurant and department, never the person or the time.
// Results show after closing, for groups of 5 or more. Question types: scale 1-5, nps 0-10 (eNPS), text.
const qText = (x) => esc(uiLang() === 'sr' ? (x.sr || x.en) : x.en);
const canSurvey = () => !!me?.strong && (isOwner() || !!me.is_ceo || !!me.is_group_hr);
const svMinutes = (n) => Math.max(1, Math.ceil((n || 5) / 4));
const surveyCards = (list) => list.map((s) => `<a class="card item todo" href="#/survey?id=${s.id}"><div class="t"><b>${trText('Anonymous survey')}</b><span class="muted" data-raw>${esc(s.title)} · ${trText('Open until')} ${fullDate(s.closes_on)}</span></div><span class="pill">${svMinutes(s.n_questions)} ${trText('min')}</span><span class="chev">›</span></a>`).join('');
const mySurveys = () => (me?.person_id && !me.head_office ? q(sb.rpc('my_surveys')).then((r) => r || []).catch(() => []) : Promise.resolve([]));
async function showSurvey(params) {
  view.className = 'narrowpage';
  const sid = params.get('id') || '';
  const list = await mySurveys();
  const s = list.find((x) => x.id === sid);
  const head = `<p class="eyebrow"><a href="#/">${trText('Today')}</a></p><h1>${trText('Anonymous survey')}</h1>`;
  if (!s) { view.innerHTML = `${head}<div class="card"><p style="margin:0">${trText('Nothing to answer: you already answered, the survey has closed, or it was not sent to you.')}</p></div>`; return; }
  const qs = (await q(sb.rpc('survey_form', { sid })).catch(() => null)) || [];
  const ans = {};
  const scale = (x) => {
    const nps = x.type === 'nps', vals = nps ? [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10] : [1, 2, 3, 4, 5];
    return `<div class="seg scale${nps ? ' nps' : ''}" role="radiogroup" aria-label="${qText(x)}">${vals.map((n) => `<button type="button" role="radio" aria-checked="false" data-q="${x.k}" data-v="${n}">${n}</button>`).join('')}</div>
      <div class="scale-ends"><span>${trText(nps ? 'Not at all likely' : 'Disagree')}</span><span>${trText(nps ? 'Extremely likely' : 'Agree')}</span></div>`;
  };
  view.innerHTML = `${head}<p class="muted" data-raw>${esc(s.title)} · ${trText('Open until')} ${fullDate(s.closes_on)}</p>
    <div class="notice">${trText('Your name is not saved with your answers. After the survey closes, owners and HR see averages for groups of 5 or more, and written answers word for word (without names) where 3 or more people wrote.')}</div>
    <form id="sv" class="card">
      ${qs.map((x, i) => `<fieldset style="border:0;padding:0;margin:0 0 18px"><legend style="margin-bottom:6px"><b><span class="muted">${i + 1}.</span> <span data-raw>${qText(x)}</span></b>${x.type === 'text' ? ` <span class="muted">(${trText('optional')})</span>` : ''}</legend>
        ${x.type === 'text' ? `<textarea data-t="${x.k}" maxlength="600" rows="3" aria-label="${qText(x)}"></textarea><p class="muted" style="font-size:13px;margin:4px 0 0">${trText('Shown word for word. Do not write names or anything that shows who you are.')}</p>` : scale(x)}</fieldset>`).join('')}
      <label for="sv-c">${trText('Anything else? (optional)')}</label>
      <textarea id="sv-c" maxlength="600" rows="4"></textarea>
      <p class="muted" style="font-size:13px">${trText('Shown word for word. Do not write names or anything that shows who you are.')}</p>
      <button class="primary" type="submit">${trText('Send my answers')}</button><p id="sv-msg" role="status"></p>
    </form>`;
  view.querySelectorAll('#sv [data-q]').forEach((b) => { b.onclick = () => {
    ans[b.dataset.q] = Number(b.dataset.v);
    b.parentElement.querySelectorAll('button').forEach((x) => { const on = x === b; x.classList.toggle('on', on); x.setAttribute('aria-checked', on); });
  }; });
  $('#sv').onsubmit = async (e) => {
    e.preventDefault();
    const miss = qs.findIndex((x) => x.type !== 'text' && ans[x.k] == null);
    if (miss >= 0) { $('#sv-msg').textContent = `${trText('Answer every question that has numbers')} (${miss + 1})`; view.querySelectorAll('#sv fieldset')[miss]?.scrollIntoView({ block: 'center' }); return; }
    view.querySelectorAll('#sv [data-t]').forEach((t) => { if (t.value.trim()) ans[t.dataset.t] = t.value.trim(); });
    const btn = e.target.querySelector('button[type=submit]'); btn.disabled = true;
    try { await q(sb.rpc('answer_survey', { sid, a: ans, p_comment: $('#sv-c').value })); sessionStorage.setItem('flash', trText('Sent. Thank you.')); go('#/'); }
    catch (err) { fail(err); btn.disabled = false; }
  };
}
async function showHrSurveys(params) {
  view.className = '';
  if (!canSurvey()) return noAccess();
  const rests = (me.restaurants || []).filter((r) => r.kind !== 'head_office');
  const rn = (id) => (id ? rests.find((r) => r.id === id)?.name || '' : trText('All restaurants'));
  const sid = params.get('id');
  const back = `<p class="subtabs"><a href="#/people">‹ ${trText('All people')}</a>${sid ? ` · <a href="#/hr/surveys">${trText('All surveys')}</a>` : ''}</p>`;
  const list = (await q(sb.rpc('survey_list'))) || [];
  if (sid) {
    const s = list.find((x) => x.id === sid);
    if (!s) { view.innerHTML = `<p class="eyebrow">HR</p><h1>${trText('Staff surveys')}</h1>${back}<div class="card"><p style="margin:0">${trText('This survey is not there any more')}</p></div>`; return; }
    const r = (await q(sb.rpc('survey_results', { sid }))) || { groups: [], answered: 0, invited: 0, open: true };
    const qs = r.questions || [];
    const nums = qs.filter((x) => x.type !== 'text'), texts = qs.filter((x) => x.type === 'text');
    const gname = (g) => esc(g.level === 'all' ? trText('Everyone') : g.level === 'department' ? '· ' + g.name : trText(g.name));
    const cell = (x, v) => (v == null ? '<td>–</td>' : x.type === 'nps'
      ? `<td class="${v < 0 ? 'bad' : v >= 30 ? 'ok' : ''}">${v > 0 ? '+' : ''}${v}</td>`
      : `<td class="${v < 3 ? 'bad' : v >= 4 ? 'ok' : ''}">${v}</td>`);
    const groups = r.groups || [];
    view.innerHTML = `<p class="eyebrow">HR · ${esc(rn(s.restaurant_id))}</p><h1 data-raw>${esc(s.title)}</h1>${back}
      <p class="muted">${trText('Answered')}: <b>${r.answered}</b> / ${r.invited} · ${s.closed ? trText('Closed') : `${trText('Open until')} ${fullDate(s.closes_on)}`}</p>
      ${r.open ? `<div class="notice">${trText('Results show once the survey closes, so nobody can be spotted by watching answers come in.')}</div>
        <button id="sv-close">${trText('Close it now')}</button>
        <h2>${trText('Questions')}</h2><ol>${qs.map((x) => `<li data-raw>${qText(x)}</li>`).join('')}</ol>`
      : r.too_few ? `<div class="notice">${trText('Fewer than 5 people answered, so results are not shown: they would not stay anonymous.')}</div>`
      : `<div class="svcards">${groups.map((g) => `<div class="card"><div class="row" style="align-items:baseline"><b data-raw>${gname(g)}</b><span class="spacer"></span><span class="muted">${g.n} ${trText('answers')}</span></div>
          <table class="svq"><tbody>${nums.map((x) => `<tr><td data-raw>${qText(x)}${x.type === 'nps' ? ' <span class="muted">(eNPS)</span>' : ''}</td>${cell(x, g.scores?.[x.k])}</tr>`).join('')}</tbody></table></div>`).join('')}</div>
        <div class="grid-wrap svtable"><table class="board"><thead><tr><th>${trText('Question')}</th>${groups.map((g) => `<th data-raw>${gname(g)}<br><span class="muted">${g.n}</span></th>`).join('')}</tr></thead><tbody>
        ${nums.map((x) => `<tr><td data-raw>${qText(x)}${x.type === 'nps' ? ' <span class="muted">(eNPS)</span>' : ''}</td>${groups.map((g) => cell(x, g.scores?.[x.k])).join('')}</tr>`).join('')}</tbody></table></div>
        <p class="muted" style="font-size:13px">${trText('Averages from 1 (disagree) to 5 (agree). eNPS runs from -100 to +100: the share who would recommend working here (9-10) minus those who would not (0-6). Groups under 5 answers are merged into their restaurant, so no small group can be worked out.')} ${trText('Written answers show only where 3 or more people wrote.')}</p>
        ${groups.filter((g) => g.level === 'restaurant').map((g) => {
          const blocks = texts.map((x) => (g.texts?.[x.k]?.length ? `<h3 data-raw>${qText(x)}</h3><div class="list">${g.texts[x.k].map((c) => `<div class="card"><p style="margin:0;white-space:pre-wrap" data-raw>${esc(c)}</p></div>`).join('')}</div>` : '')).join('')
            + (g.comments?.length ? `<h3>${trText('Comments')}</h3><div class="list">${g.comments.map((c) => `<div class="card"><p style="margin:0;white-space:pre-wrap" data-raw>${esc(c)}</p></div>`).join('')}</div>` : '');
          return blocks ? `<h2 data-raw>${esc(trText(g.name))}</h2>${blocks}` : '';
        }).join('')}`}`;
    if ($('#sv-close')) $('#sv-close').onclick = async (e) => { e.target.disabled = true; try { await q(sb.rpc('close_survey', { sid })); render(); } catch (err) { fail(err); e.target.disabled = false; } };
    return;
  }
  const bank = (await q(sb.rpc('survey_bank')).catch(() => null)) || [];
  const themes = [...new Set(bank.map((x) => x.theme))];
  view.innerHTML = `<p class="eyebrow">HR</p><h1>${trText('Staff surveys')}</h1>${back}
    <p class="muted">${trText('Answered anonymously. Only owners and group HR see results, after closing, for groups of 5 or more. Owners, the CEO and group HR are not asked.')}</p>
    <form id="sv-new" class="card"><b>${trText('Send a new survey')}</b>
      <label for="sv-t">${trText('Name')}</label><input id="sv-t" maxlength="80" required placeholder="${esc(trText('Team mood, December'))}">
      <div class="two"><div><label for="sv-r">${trText('Who gets it')}</label><select id="sv-r"><option value="">${trText('All restaurants')}</option>${rests.map((r) => `<option value="${r.id}">${esc(r.name)}</option>`).join('')}</select></div>
      <div><label for="sv-d">${trText('Department')}</label><select id="sv-d" disabled><option value="">${trText('All departments')}</option></select></div></div>
      <label for="sv-e">${trText('Closes on')}</label><input id="sv-e" type="date" value="${addDays(today(), 7)}" min="${today()}" max="${addDays(today(), 60)}" required>
      <h3 style="margin-bottom:4px">${trText('Questions')} <span class="muted" id="sv-n"></span></h3>
      <p class="muted" style="margin-top:0;font-size:13px">${trText('Standard staff engagement questions, picked for restaurants. The ticked ones are a good start: about 10 questions take 3 minutes.')}</p>
      <div class="sv-bank">${themes.map((t) => `<fieldset><legend>${trText(t)}</legend>${bank.filter((x) => x.theme === t).map((x) => `<label class="check"><input type="checkbox" data-k="${x.k}" ${x.on ? 'checked' : ''}> <span data-raw>${qText(x)}</span>${x.type === 'nps' ? ' <span class="muted">(0–10, eNPS)</span>' : x.type === 'text' ? ` <span class="muted">(${trText('in words')})</span>` : ''}</label>`).join('')}</fieldset>`).join('')}</div>
      <fieldset style="border:0;padding:0;margin:0"><legend><b>${trText('Your own questions')}</b></legend><div id="sv-own"></div>
        <button type="button" class="link" id="sv-add">+ ${trText('Add a question')}</button></fieldset>
      <button class="primary" type="submit" style="margin-top:12px">${trText('Send')}</button><p id="sv-msg" role="status"></p></form>
    <h2>${trText('Surveys')}</h2>
    ${list.length ? `<div class="grid-wrap"><table class="board"><thead><tr><th>${trText('Name')}</th><th>${trText('Who gets it')}</th><th>${trText('Closes on')}</th><th>${trText('Answered')}</th></tr></thead><tbody>
      ${list.map((s) => `<tr><td><a href="#/hr/surveys?id=${s.id}" data-raw>${esc(s.title)}</a></td><td data-raw>${esc(rn(s.restaurant_id))}</td><td>${s.closed ? trText('Closed') : fullDate(s.closes_on)}</td><td>${s.answered} / ${s.invited}</td></tr>`).join('')}</tbody></table></div>`
      : `<div class="card"><p style="margin:0">${trText('None yet.')}</p></div>`}`;
  const count = () => {
    const n = view.querySelectorAll('#sv-new [data-k]:checked').length + [...view.querySelectorAll('#sv-own .sv-own')].filter((r) => $('[data-en]', r).value.trim()).length;
    $('#sv-n').textContent = `· ${n} · ${trText('about')} ${svMinutes(n)} ${trText('min')}`;
  };
  view.querySelectorAll('#sv-new [data-k]').forEach((c) => { c.onchange = count; });
  let own = 0;
  $('#sv-add').onclick = () => {
    own++;
    const row = document.createElement('div'); row.className = 'sv-own';
    row.innerHTML = `<div class="wide"><label for="sv-oe${own}">${trText('Question')}</label><input id="sv-oe${own}" data-en maxlength="200" placeholder="${esc(trText('e.g. The new kitchen layout works well.'))}"></div>
      <div><label for="sv-os${own}">${trText('Serbian')}</label><input id="sv-os${own}" data-sr maxlength="200" minlength="5"></div>
      <div><label for="sv-ot${own}">${trText('Answer')}</label><select id="sv-ot${own}" data-type><option value="scale">${trText('1 to 5')}</option><option value="text">${trText('In words')}</option></select></div>
      <button type="button" class="link" data-rm aria-label="${esc(trText('Remove'))}">${trText('Remove')}</button>`;
    $('#sv-own').append(row);
    $('[data-en]', row).oninput = count; $('[data-rm]', row).onclick = () => { row.remove(); count(); };
    $('[data-en]', row).focus(); count();
  };
  count();
  $('#sv-r').onchange = async () => {
    const rid = $('#sv-r').value, d = $('#sv-d');
    d.innerHTML = `<option value="">${trText('All departments')}</option>`; d.disabled = !rid;
    if (!rid) return;
    const ds = await q(sb.from('departments').select('id, name, sort_order').eq('restaurant_id', rid).order('sort_order').order('name')).catch(() => []);
    d.innerHTML += ds.map((x) => `<option value="${x.id}">${esc(x.name)}</option>`).join('');
  };
  $('#sv-new').onsubmit = async (e) => {
    e.preventDefault(); const btn = e.target.querySelector('button[type=submit]'); btn.disabled = true;
    const qs = [...view.querySelectorAll('#sv-new [data-k]:checked')].map((c) => ({ k: c.dataset.k }))
      .concat([...view.querySelectorAll('#sv-own .sv-own')].filter((r) => $('[data-en]', r).value.trim())
        .map((r) => ({ en: $('[data-en]', r).value.trim(), sr: $('[data-sr]', r).value.trim(), type: $('[data-type]', r).value })));
    try {
      const id = await q(sb.rpc('create_survey', { p_title: $('#sv-t').value, rid: $('#sv-r').value || null, did: $('#sv-d').value || null, p_closes: $('#sv-e').value, p_questions: qs }));
      sessionStorage.setItem('flash', trText('Sent. Everyone it went to has a message.')); go(`#/hr/surveys?id=${id}`);
    } catch (err) { fail(err); btn.disabled = false; }
  };
}
// ------------------------------------------------------------------ labour inspection (fresh board B)
// Read-only, printable, for the manager on duty: who is here with their papers, the monthly hours record
// (evidencija) and the leave decisions. The database checks access again.
const inspectFull = (rid) => managedRestaurants().some((m) => m.id === rid) || isHrOf(rid) || isOwner();
// A shift lead on duty opens "Here today" too (the database checks they are clocked in there): fresh board K.
const inspectRestaurants = () => (me?.restaurants || []).filter((r) => r.kind !== 'head_office' && (inspectFull(r.id) || (me.shift_lead && r.id === me.restaurant_id)));
const EVID_CODE = { RAD: 'Worked day', GO: 'Annual leave', BO: 'Sick leave', PO: 'Paid leave', NO: 'Unpaid leave', PD: 'Maternity leave', DP: 'Public holiday not worked' };
async function showInspect(params) {
  view.className = '';
  const mine = inspectRestaurants();
  if (!mine.length) return noAccess();
  const want = oneRestaurant(mine, params.get('r'), 'Labour inspection');
  if (want === null) return;
  const rid = mine.some((r) => r.id === want) ? want : (mine.find((r) => r.id === currentRestaurant()?.id) || mine[0]).id;
  const full = inspectFull(rid);
  const tab = full && ['today', 'certs', 'hours', 'leave', 'rota'].includes(params.get('t')) ? params.get('t') : 'today';
  const month = /^\d{4}-\d{2}$/.test(params.get('m') || '') ? params.get('m') : today().slice(0, 7);
  const name = mine.find((r) => r.id === rid)?.name || '';
  const link = (t, extra = '') => `#/inspect?r=${rid}&t=${t}${extra}`;
  const hm = (ts) => (ts ? String(ts).slice(11, 16) : '');
  const num = (x) => (x == null || Number(x) === 0 ? '' : String(Math.round(Number(x) * 100) / 100));
  let body = '';
  let refused = false;
  if (tab === 'today') {
    let rows = [];
    try { rows = (await q(sb.rpc('inspection_today', { rid }))) || []; }
    catch (err) { if (full || !(err?.code === '42501' || /Only a manager/.test(err?.message || ''))) throw err; refused = true; }
    const st = (d, soon = 30) => (!d ? `<span class="pill">${trText('Not on file')}</span>` : d < today() ? `<span class="pill declined">${trText('Expired')} ${srDate(d)}</span>` : `<span class="${d <= addDays(today(), soon) ? 'pill pending' : ''}">${srDate(d)}</span>`);
    body = refused ? `<div class="notice" role="status">${trText('Shift leads open Labour inspection only while clocked in. Clock in first, or ask your manager.')}</div>`
      : rows.length ? `<div class="grid-wrap"><table class="board"><thead><tr><th>${trText('Name')}</th><th>${trText('Shift')}</th><th>${trText('Clocked')}</th><th>${trText('Contract')}</th><th>CROSO</th><th>${trText('Health certificate')}</th><th>${trText('Work permit')}</th></tr></thead><tbody>
      ${rows.map((x) => `<tr><td><b data-raw>${esc(x.full_name)}</b>${x.job_title ? `<br><small class="muted" data-raw>${esc(x.job_title)}</small>` : ''}${x.agency ? `<br><span class="pill">${trText('Agency')}</span>` : ''}${x.under_18 ? `<br><span class="pill ${x.parental_consent && x.medical_fitness ? '' : 'declined'}">${trText('Under 18')}${x.parental_consent && x.medical_fitness ? '' : ': ' + trText('papers missing')}</span>` : ''}${x.blocked ? `<br><span class="pill declined">${esc(trText(x.blocked))}</span>` : ''}</td>
        <td>${x.shift_start ? `${hm(x.shift_start)}–${hm(x.shift_end)}` : '–'}</td>
        <td>${x.clocked_in ? `${timeBG(x.clocked_in)}–${x.clocked_out ? timeBG(x.clocked_out) : trText('now')}` : '–'}</td>
        <td>${x.contract_on ? srDate(x.contract_on) : `<span class="pill declined">${trText('Not on file')}</span>`}</td>
        <td>${x.croso_on ? srDate(x.croso_on) : `<span class="pill declined">${trText('Not on file')}</span>`}</td>
        <td>${st(x.health_until)}</td><td>${x.permit_until ? st(x.permit_until, 60) : '–'}${x.permit_ok_until && x.permit_ok_until >= today() ? `<br><small>${trText('Allowed by HR until')} ${srDate(x.permit_ok_until)}</small>` : ''}</td></tr>`).join('')}</tbody></table></div>`
      : `<div class="card"><p style="margin:0">${trText('Nobody is on the rota or clocked in here today.')}</p></div>`;
  } else if (tab === 'certs') {
    const rows = (await q(sb.rpc('cert_register', { rid }))) || [];
    const cell = (done, until) => (until ? (until < today() ? `<span class="pill declined">${trText('Expired')} ${srDate(until)}</span>` : `<span class="${until <= addDays(today(), 30) ? 'pill pending' : ''}">${srDate(until)}</span>`) : done ? `${trText('Done')} ${srDate(done)}` : `<span class="pill declined">${trText('Not on file')}</span>`);
    body = rows.length ? `<section class="evid"><div class="grid-wrap"><table class="board"><thead><tr><th>${trText('Name')}</th><th>${trText('Department')}</th><th>${trText('Health certificate valid until')}</th><th>${trText('Hygiene minimum valid until')}</th></tr></thead><tbody>${rows.map((x) => `<tr><td><b data-raw>${esc(x.full_name)}</b>${x.job_title ? `<br><small class="muted" data-raw>${esc(x.job_title)}</small>` : ''}${x.home_name ? `<br><small class="muted">${trText('Home restaurant')}: <span data-raw>${esc(x.home_name)}</span></small>` : ''}</td><td data-raw>${esc(x.department || '')}</td><td>${cell(x.health_done, x.health_until)}</td><td>${cell(x.hygiene_done, x.hygiene_until)}</td></tr>`).join('')}</tbody></table></div></section>`
      : `<div class="card"><p style="margin:0">${trText('No staff on file.')}</p></div>`;
  } else if (tab === 'hours') {
    const [rows0, head] = await Promise.all([allRows(() => sb.rpc('evidencija', { rid, month: month + '-01' })), q(sb.rpc('evidencija_head', { rid })).catch(() => null)]);
    const rows = rows0 || [];
    const people = [...new Map(rows.map((x) => [x.person_id, x])).values()];
    body = `<div class="row noprint"><label for="in-m" class="sr">${trText('Month')}</label><input type="month" id="in-m" value="${month}" max="${today().slice(0, 7)}" style="max-width:200px"></div>
      <div class="card evid-head"><b data-raw>${esc(head?.company || name)}</b>${head?.pib ? ` · PIB <span data-raw>${esc(head.pib)}</span>` : ''}${head?.mb ? ` · MB <span data-raw>${esc(head.mb)}</span>` : ''}${head?.address ? `<br><span data-raw>${esc(head.address)}</span>` : ''}
        <br>${trText('Restaurant')}: <span data-raw>${esc(name)}</span> · ${trText('Month')}: ${monthName(month + '-01')}</div>
      <p class="muted" style="font-size:13px">${trText('Codes')}: ${Object.entries(EVID_CODE).map(([k, v]) => `${k} = ${trText(v)}`).join(' · ')}. ${trText('Paid times are what is paid; clock times are when the person actually clocked in and out.')}</p>
      ${people.length ? people.map((pp) => { const mine2 = rows.filter((x) => x.person_id === pp.person_id); const tot = (k) => mine2.reduce((a, x) => a + Number(x[k] || 0), 0);
        return `<section class="evid"><h2 data-raw>${esc(pp.full_name)}${pp.job_title ? ` <small class="muted">${esc(pp.job_title)}</small>` : ''}</h2>
        <div class="grid-wrap"><table class="board"><thead><tr><th>${trText('Day')}</th><th>${trText('Code')}</th><th>${trText('Paid from–to')}</th><th>${trText('Unpaid break')}</th><th>${trText('Hours')}</th><th>${trText('Night')}</th><th>${trText('Holiday')}</th><th>${trText('Day total')}</th><th>${trText('Over 8 h')}</th><th>${trText('Over 40 h a week')}</th><th>${trText('Rest before')}</th><th>${trText('Clocked in–out')}</th><th>${trText('Confirmed by')}</th><th>${trText('Note')}</th></tr></thead><tbody>
        ${mine2.map((x) => `<tr><td>${srDate(x.work_date)}</td><td><b>${esc(x.code)}</b></td><td>${x.start_at ? `${hm(x.start_at)}–${hm(x.end_at)}` : ''}</td><td>${x.break_min ? x.break_min + '′' : ''}</td><td class="n">${num(x.hours)}</td><td class="n">${num(x.night_hours)}</td><td class="n">${num(x.holiday_hours)}</td>
          <td class="n">${x.day_hours == null ? '' : (() => { const hs = mine2.filter((y) => y.work_date === x.work_date && y.code === 'RAD'); const other = Number(x.day_hours) - hs.reduce((a, y) => a + Number(y.hours || 0), 0);
            return other > 0.005 ? `<b>${num(x.day_hours)}</b><br><small>${trText('incl. {h} h at another restaurant').replace('{h}', num(other))}</small>` : hs.length > 1 ? `<b>${num(x.day_hours)}</b>` : ''; })()}</td><td class="n">${num(x.over_8)}</td><td class="n">${num(x.week_over_40)}${x.week_over_40 != null && Number(x.week_elsewhere) > 0 ? `<br><small>${trText('week {w} h, incl. {h} h elsewhere').replace('{w}', num(x.week_hours)).replace('{h}', num(x.week_elsewhere))}</small>` : ''}</td>
          <td class="n">${x.rest_hours != null ? `<span class="pill pending">${num(x.rest_hours)} h</span>` : ''}${x.weekly_rest_short ? `<br><span class="pill declined">${trText('No weekly rest')}</span>` : ''}</td>
          <td>${x.clock_in ? `${hm(x.clock_in)}–${hm(x.clock_out)}` : ''}${x.hand_made ? `<br><small>✎ ${trText('typed or changed by')} <span data-raw>${esc(x.changed_by || '')}</span></small>` : ''}</td><td data-raw>${esc(x.confirmed_by || '')}${x.confirmed_at ? `<br><small class="muted">${srStamp(x.confirmed_at)}</small>` : x.code === 'RAD' ? `<span class="pill pending">${trText('Not confirmed')}</span>` : ''}</td><td><small>${esc(x.code === 'DP' ? (x.note || '') : trText(x.note || ''))}</small></td></tr>`).join('')}
        <tr class="tot"><td colspan="4"><b>${trText('Total')}</b></td><td class="n"><b>${num(tot('hours'))}</b></td><td class="n">${num(tot('night_hours'))}</td><td class="n">${num(tot('holiday_hours'))}</td><td></td><td class="n">${num(tot('over_8'))}</td><td class="n">${num(tot('week_over_40'))}</td><td class="n">${mine2.filter((x) => x.rest_hours != null).length || ''}</td><td colspan="3">${['GO', 'BO', 'PO', 'NO', 'PD', 'DP'].map((c) => { const n = mine2.filter((x) => x.code === c).length; return n ? `${c} ${n}` : ''; }).filter(Boolean).join(' · ')}</td></tr></tbody></table></div></section>`; }).join('')
      : `<div class="card"><p style="margin:0">${trText('No hours or absences this month.')}</p></div>`}
      <p class="muted" style="font-size:13px">${trText('Rest before: hours since the last shift ended, shown when under 12. Over 8 h counts the whole day, split shifts together.')} ${trText('Over 8 h and over 40 h count hours at every restaurant of the group, by the real week (Monday to Sunday, also across months). "No weekly rest": less than 36 hours off in a row (24 h + 12 h, Art. 67) in the 7 days to that day. ✎ = hours typed or changed by hand, not from the clock.')}</p>
      <div class="signline">${trText('For the employer')}: ____________________ &nbsp; ${trText('Date')}: ____________</div>`;
  } else if (tab === 'rota') {
    const rows = (await q(sb.rpc('raspored', { rid, p_month: month + '-01' }))) || [];
    const ST = { draft: 'Draft', published: 'Published', locked: 'Locked' };
    body = `<div class="row noprint"><label for="in-m" class="sr">${trText('Month')}</label><input type="month" id="in-m" value="${month}" style="max-width:200px"></div>
      ${rows.length ? `<section class="evid"><div class="grid-wrap"><table class="board"><thead><tr><th>${trText('Week')}</th><th>${trText('Status')}</th><th>${trText('Published')}</th><th>${trText('Warnings when published')}</th><th>${trText('Shift changes after publishing')}</th></tr></thead><tbody>
      ${rows.map((x) => `<tr><td><a href="#/rota?r=${rid}&w=${x.week_start}">${srDate(x.week_start)}–${srDate(addDays(x.week_start, 6))}</a></td><td>${trText(ST[x.status] || x.status)}</td>
        <td>${x.published_at ? `${srStamp(x.published_at)}${x.published_by ? `<br><small class="muted" data-raw>${esc(x.published_by)}</small>` : ''}${x.late_publish ? `<br><span class="pill pending">${trText('Published less than 5 days before')}</span>` : ''}` : '–'}</td>
        <td>${Array.isArray(x.warnings) && x.warnings.length ? `<details><summary>${x.warnings.length}</summary><small>${x.warnings.map((w) => `<span data-raw>${esc(w.person)}</span>, ${srDate(w.day)}: ${esc(trText(w.warning))}`).join('<br>')}</small></details>` : x.warnings ? '0' : '–'}</td>
        <td>${x.changes_after ? `<details class="rc" data-w="${x.week_start}"><summary>${x.changes_after} · ${trText('last')} ${srStamp(x.last_change)}</summary><div class="rcl muted">…</div></details>` : '0'}</td></tr>`).join('')}</tbody></table></div></section>`
      : `<div class="card"><p style="margin:0">${trText('No rota weeks this month.')}</p></div>`}
      <p class="muted" style="font-size:13px">${trText('Each change to a shift after publishing is kept with who made it and when, for 5 years.')}</p>`;
  } else {
    const from = addDays(today(), -365);
    const rows = (await q(sb.rpc('leave_register', { rid, d_from: from, d_to: addDays(today(), 365) }))) || [];
    const KL = { annual_leave: 'Annual leave', paid_leave: 'Paid leave', unpaid_leave: 'Unpaid leave' };
    body = rows.length ? `<div class="grid-wrap"><table class="board"><thead><tr><th>${trText('Number')}</th><th>${trText('Name')}</th><th>${trText('Leave')}</th><th>${trText('From–to')}</th><th>${trText('Issued')}</th><th>${trText('Received')}</th></tr></thead><tbody>
      ${rows.map((x) => `<tr class="${x.voided_at ? 'muted' : ''}"><td><a href="#/letter?id=${x.request_id}" data-raw>${esc(x.number)}</a></td><td data-raw>${esc(x.full_name)}</td><td>${trText(KL[x.kind] || x.kind)}${x.days != null ? ` · ${x.days}` : ''}</td><td>${srDate(x.start_date)}–${srDate(x.end_date)}</td>
        <td>${srStamp(x.issued_at)}${x.late && !x.voided_at ? `<br><span class="pill pending">${trText('Less than 15 days before')}</span>` : ''}</td>
        <td>${x.voided_at ? `<span class="pill">${trText('Replaced')}</span>` : x.received_at ? `${srStamp(x.received_at)}<br><small class="muted">${trText(x.received_how === 'paper' ? 'Signed on paper' : 'Confirmed in the app with PIN')}</small>` : `<span class="pill pending">${trText('Not received yet')}</span>`}</td></tr>`).join('')}</tbody></table></div>`
      : `<div class="card"><p style="margin:0">${trText('No leave decisions in the last 12 months.')}</p></div>`;
  }
  view.innerHTML = `<p class="eyebrow noprint"><a href="#/">${trText('Today')}</a></p><h1>${trText('Labour inspection')}</h1>
    <p class="muted" data-raw>${esc(name)} · ${fullDate(today())}</p>
    ${mine.length > 1 ? placePick(mine.map((r) => [r.id, r.name]), rid, (id) => `#/inspect?r=${id}&t=${tab}`) : ''}
    ${full ? `<p class="subtabs noprint"><a href="${link('today')}" class="${tab === 'today' ? 'on' : ''}">${trText('Here today')}</a> · <a href="${link('certs')}" class="${tab === 'certs' ? 'on' : ''}">${trText('Certificates')}</a> · <a href="${link('hours', '&m=' + month)}" class="${tab === 'hours' ? 'on' : ''}">${trText('Hours record (evidencija)')}</a> · <a href="${link('rota', '&m=' + month)}" class="${tab === 'rota' ? 'on' : ''}">${trText('Rota (raspored)')}</a> · <a href="${link('leave')}" class="${tab === 'leave' ? 'on' : ''}">${trText('Leave decisions')}</a></p>` : ''}
    <div class="row noprint">${canSeeHistory(rid) ? `<a href="#/checkhistory?r=${rid}">${trText('Checklist history')}</a><a href="#/issues?r=${rid}">${trText('Incidents and repairs')}</a>` : ''}<span class="spacer"></span><button id="print">${trText('Print or save as PDF')}</button></div>
    ${body}
    <p class="muted noprint" style="font-size:13px">${trText('Read only. Contracts and the documents themselves stay with group HR, who can send copies at once.')}</p>`;
  document.body.classList.toggle('evidprint', tab === 'hours' || tab === 'rota');
  // fresh board O5: each change after publishing, with who and when
  const loadRc = async (d) => {
    if (d.dataset.done) return; d.dataset.done = '1';
    const rows = await q(sb.rpc('rota_changes', { rid, p_week: d.dataset.w })).catch(() => null);
    d.querySelector('.rcl').innerHTML = rows ? rows.map((c) => `<small>${srStamp(c.at)} · <span data-raw>${esc(c.who)}</span>: <span data-raw>${esc(c.person || '')}</span> ${srDate(c.work_date)} ${c.was ? esc(c.was) : ''}${c.was && c.now_is ? ' → ' : ''}${c.now_is ? esc(c.now_is) : c.action === 'DELETE' ? trText('removed') : ''}</small>`).join('<br>') || '–' : trText('Could not load the changes.');
  };
  view.querySelectorAll('details.rc').forEach((d) => { d.addEventListener('toggle', () => { if (d.open) loadRc(d); }); });
  // the printed raspored carries the warning texts and every change
  $('#print').onclick = async (e) => {
    e.target.disabled = true;
    view.querySelectorAll('.evid details').forEach((d) => { d.open = true; });
    const list = [...view.querySelectorAll('details.rc')];
    list.forEach((d) => { if (d.dataset.done && d.querySelector('.rcl').textContent === '…') delete d.dataset.done; });
    await Promise.all(list.map(loadRc));
    e.target.disabled = false; window.print();
  };
  if ($('#in-m')) $('#in-m').onchange = (e) => { if (e.target.value) location.hash = link(tab, '&m=' + e.target.value); };
}

async function showDocDates(params) {
  view.className = 'narrowpage';
  const mine = (me.restaurants || []).filter((r) => r.kind !== 'head_office' && isHrOf(r.id));
  if (!mine.length) return noAccess();
  const want = oneRestaurant(mine, params.get('r'), 'Documents: valid until');
  if (want === null) return;
  const rid = mine.some((r) => r.id === want) ? want : (mine.find((r) => r.id === currentRestaurant()?.id) || mine[0]).id;
  const rows = await q(sb.rpc('doc_valid_until', { rid })).catch(() => []);
  view.innerHTML = `<p class="eyebrow noprint"><a href="#/">${trText('Today')}</a></p><h1>${trText('Documents: valid until')}</h1>
    <p class="muted" data-raw>${esc(mine.find((r) => r.id === rid)?.name || '')} · ${fullDate(today())}</p>
    ${mine.length > 1 ? placePick(mine.map((r) => [r.id, r.name]), rid, (id) => `#/doc-dates?r=${id}`) : ''}
    <div class="row noprint"><span class="spacer"></span><button id="print">${trText('Print or save as PDF')}</button></div>
    ${rows.length ? `<div class="grid-wrap"><table class="board"><thead><tr><th>${trText('Name')}</th><th>${trText('Document')}</th><th>${trText('Valid until')}</th></tr></thead><tbody>
      ${rows.map((r) => `<tr><td data-raw>${esc(r.full_name)}</td><td data-raw>${esc(trText(DOC_KIND[r.kind] || r.kind))}: ${esc(r.title)}</td><td class="${r.valid_until < today() ? 'bad' : r.valid_until <= addDays(today(), 30) ? 'warn' : ''}">${fullDate(r.valid_until)}</td></tr>`).join('')}</tbody></table></div>`
      : `<div class="card"><p style="margin:0">${trText('No documents with a valid-until date yet.')}</p></div>`}
    <p class="muted" style="font-size:13px">${esc(trText('Only the dates. The documents themselves stay with group HR.'))}</p>`;
  $('#print').onclick = () => window.print();
}
// The leave decision (Rešenje) in Tamara's wording, shown from the copy frozen when the leave was approved.
// Serbian is the legal text; an English translation follows for information.
const calDaysSr = (n) => (n % 10 === 1 && n % 100 !== 11 ? 'kalendarski dan' : [2, 3, 4].includes(n % 10) && ![12, 13, 14].includes(n % 100) ? 'kalendarska dana' : 'kalendarskih dana');
const daysSr = (n) => (n % 10 === 1 && n % 100 !== 11 ? 'radnog dana' : [2, 3, 4].includes(n % 10) && ![12, 13, 14].includes(n % 100) ? 'radna dana' : 'radnih dana');
async function showLetter(params) {
  view.className = 'narrowpage';
  const back = hrRestaurants().length ? ['#/hr/leave', 'Leave and absence'] : ['#/leave', 'Days off'];
  const id = params.get('id') || '';
  const rows = await q(sb.from('leave_letters').select('*').eq('request_id', id).order('version', { ascending: false })).catch(() => []);
  const L = rows.find((x) => !x.voided_at) || rows[0];
  if (!L) return gonePage('This leave decision is not available', 'Only approved annual, paid and unpaid leave have a decision letter. It may have been cancelled.', back);
  const d = L.data || {}, co = d.company || {};
  const mine = L.person_id === me.person_id, hrHere = isHrOf(L.restaurant_id);
  const part = { first: 'prvi deo godišnjeg odmora', second: 'drugi deo godišnjeg odmora', whole: 'godišnji odmor u celosti' }[d.part] || 'deo godišnjeg odmora';
  const partEn = { first: 'the first part of the annual leave', second: 'the second part of the annual leave', whole: 'the whole annual leave' }[d.part] || 'part of the annual leave';
  const prev = Number(d.from_last_year || 0);
  const job = d.job_title ? `, na radnom mestu: <b>${esc(d.job_title)}</b>,` : '';
  const signer = co.signatory_name ? `${esc(co.signatory_name)}${co.signatory_title ? ', ' + esc(co.signatory_title) : ''}` : '';
  const recd = L.received_at ? new Date(L.received_at).toLocaleString('sr-Latn-RS', { timeZone: 'Europe/Belgrade', dateStyle: 'short', timeStyle: 'short' }) : '';
  // fresh board B: paid leave (Art. 77) and unpaid leave (Art. 78) have their own wording
  // fresh board H: the man/woman forms when HR has set them, else both ("Zaposleni/a"); the name stays as written.
  const gf = (m, f, both) => (d.gender === 'm' ? m : d.gender === 'f' ? f : both);
  const zDat = gf('Zaposlenom', 'Zaposlenoj', 'Zaposlenom/oj'), zNom = gf('Zaposleni', 'Zaposlena', 'Zaposleni/a'), zNomL = zNom.toLowerCase();
  const duzan = gf('dužan', 'dužna', 'dužan/na'), podneo = gf('podneo', 'podnela', 'podneo/la'), primio = gf('primio', 'primila', 'primio/la');
  const zIns = gf('zaposlenim', 'zaposlenom', 'zaposlenim/om'), zDatL = zDat.toLowerCase();
  const kind = d.kind || 'annual_leave', paid = kind === 'paid_leave';
  const LETTER_WHY = { 'Your wedding': 'zaključenja braka', 'Birth of your child': 'rođenja deteta', 'Death in the family': 'smrti člana uže porodice', 'Moving house': 'selidbe', 'Blood donation': 'dobrovoljnog davanja krvi', Other: 'drugih ličnih razloga' };
  const relig = /^Religious holiday/.test(d.reason || '');
  if (relig) {
    // the name is printed for those who may read it (round 13); it is kept with its Serbian form, also if the list changed
    const [w] = await withFaith([{ id, reason: 'Religious holiday' }]);
    d.reason = w.reason;
    LETTER_WHY[d.reason] = `praznovanja verskog praznika${d.reason.includes(':') ? ` (${REASON_SR[d.reason].replace(/^[^:]*: /, '')})` : ''}`;
  }
  const why = d.reason ? `, radi${LETTER_WHY[d.reason] ? '' : ':'} <b>${esc(LETTER_WHY[d.reason] || srLabel(d.reason))}</b>` : '';
  const other = kind === 'annual_leave' ? null : {
    law: relig ? 'člana 192. a u vezi sa članom 114.' : paid ? 'člana 192. a u vezi sa članom 77.' : 'člana 192. a u vezi sa članom 78.',
    title: paid ? 'REŠENJE<br>o korišćenju plaćenog odsustva' : 'REŠENJE<br>o neplaćenom odsustvu',
    body: `<p>1. ${zDat} (ime i prezime: <b>${esc(d.person)}</b>)${job} odobrava se ${paid ? 'plaćeno odsustvo' : 'neplaćeno odsustvo'} u trajanju od <b>${d.days}</b> ${paid ? daysSr(d.days) : calDaysSr(Number(d.days))}, u periodu od <b>${srDate(d.start)}</b> do <b>${srDate(d.end)}</b>${why}, a na rad je ${duzan} da se vrati dana <b>${srDate(d.back)}</b></p>
      <p>2. ${paid ? `Za vreme plaćenog odsustva ${zNomL} ima pravo na naknadu zarade u skladu sa članom 114. Zakona o radu, opštim aktom i ugovorom o radu.` : `Za vreme neplaćenog odsustva ${zDatL} miruju prava i obaveze iz radnog odnosa, ako za pojedina prava i obaveze zakonom, opštim aktom ili ugovorom o radu nije drugačije određeno (član 78. stav 2. Zakona o radu).`}</p>
      <h3>Obrazloženje</h3>
      <p>${zNom} je ${d.asked_on ? `dana ${srDate(d.asked_on)} ` : ''}${podneo} zahtev za ${paid ? 'plaćeno odsustvo' : 'neplaćeno odsustvo'}${why}. Poslodavac je zahtev odobrio u skladu sa ${relig ? 'Zakonom o državnim i drugim praznicima u Republici Srbiji i članom 114. Zakona o radu' : `članom ${paid ? '77.' : '78.'} Zakona o radu i opštim aktom poslodavca`}. Na osnovu iznetog odlučeno je kao u dispozitivu.</p>`,
    en: `Decision on ${paid ? 'paid leave' : 'unpaid leave'}. 1. ${esc(d.person)}${d.job_title ? ', ' + esc(d.job_title) : ''}, is granted ${paid ? 'paid leave' : 'unpaid leave'} of ${d.days} ${paid ? 'working' : 'calendar'} ${Number(d.days) === 1 ? 'day' : 'days'}, from ${srDate(d.start)} to ${srDate(d.end)}${d.reason ? ' (' + esc(d.reason) + ')' : ''}, and returns to work on ${srDate(d.back)} 2. ${paid ? 'During paid leave they are paid as Art. 114 of the Labour Law, the company rules and the contract set out.' : 'During unpaid leave the rights and duties of employment are on hold, unless the law, the company rules or the contract say otherwise (Art. 78).'} Legal remedy: they may bring a case before the competent court within 60 days of receiving this decision.`,
  };
  view.innerHTML = `<p class="eyebrow noprint"><a href="${mine ? '#/leave' : back[0]}">Back</a></p><h1 class="noprint">${trText(kind === 'annual_leave' ? 'Leave decision' : 'Absence decision')}</h1>
    ${L.voided_at ? `<div class="notice noprint" role="status">${trText('This letter was replaced')}: ${esc(trText(L.void_reason || ''))}.</div>` : ''}
    <div class="row noprint"><span class="spacer"></span>
      ${mine && !L.received_at && !L.voided_at ? '<button class="primary" id="got">I received it</button>' : ''}
      ${hrHere && !mine && !L.received_at && !L.voided_at ? '<button id="paper">Received on paper</button>' : ''}
      <button id="print">Print or save as PDF</button></div>
    <article class="letter" data-raw>
      <p>${co.name ? `<b>${esc(co.name)}</b><br>${co.address ? esc(co.address) + '<br>' : ''}${co.pib ? 'PIB ' + esc(co.pib) : ''}${co.pib && co.mb ? ' · ' : ''}${co.mb ? 'MB ' + esc(co.mb) : ''}${co.pib || co.mb ? '<br>' : ''}` : ''}${esc(d.restaurant || '')}<br>Broj: ${esc(L.number)}<br>Datum: ${srDate(d.approved_on || L.issued_at.slice(0, 10))}</p>
      <p>Na osnovu ${other ? other.law : 'člana 192. a u vezi sa članovima 68. do 76.'} Zakona o radu („Sl. glasnik RS", br. 24/2005, 61/2005, 54/2009, 32/2013, 75/2014, 13/2017 – odluka US, 113/2017 i 95/2018 – autentično tumačenje)${relig ? ' i Zakona o državnim i drugim praznicima u Republici Srbiji' : ''}, poslodavac${co.name ? ' ' + esc(co.name) : ''} donosi</p>
      <h2 style="text-align:center">${other ? other.title : `REŠENJE<br>o korišćenju godišnjeg odmora za ${esc(d.year)}. godinu`}</h2>
      ${other ? other.body : `<p>1. ${zDat} (ime i prezime: <b>${esc(d.person)}</b>)${job} utvrđuje se pravo na godišnji odmor za ${esc(d.year)}. godinu u trajanju od <b>${Number(d.entitlement)}</b> ${daysSr(Number(d.entitlement))}.</p>
      <p>2. ${zNom} će koristiti ${part} u trajanju od <b>${d.days}</b> ${daysSr(d.days)}${prev ? ` (od toga ${prev} ${daysSr(prev)} za ${d.year - 1}. godinu)` : ''}, u periodu od <b>${srDate(d.start)}</b> do <b>${srDate(d.end)}</b>, a na rad je ${duzan} da se vrati dana <b>${srDate(d.back)}</b></p>
      <p>3. Za vreme korišćenja godišnjeg odmora ${zNomL} ima pravo na naknadu zarade u skladu sa Zakonom, opštim aktom i ugovorom o radu.</p>
      <h3>Obrazloženje</h3>
      <p>${zNom} ima pravo na godišnji odmor u skladu sa članom 68. Zakona o radu, a njegova dužina utvrđena je u skladu sa članom 69. Zakona o radu i opštim aktom poslodavca. Vreme korišćenja godišnjeg odmora određeno je prema potrebama posla, uz prethodnu konsultaciju sa ${zIns}, u skladu sa članom 75. Zakona o radu. Na osnovu iznetog odlučeno je kao u dispozitivu.</p>`}
      <p><b>Pouka o pravnom leku:</b> protiv ovog rešenja ${zNomL} može pokrenuti spor pred nadležnim sudom u ${esc(co.court_city || 'Beogradu')} u roku od 60 dana od dana dostavljanja rešenja.</p>
      <div class="sign"><div>Rešenje ${primio}:<br>${L.received_at ? `<b>${esc(d.person)}</b><br><span class="muted">${esc(recd)} · ${L.received_how === 'paper' ? 'potpisano na papiru' : 'potvrđeno u aplikaciji PIN-om'}</span>` : `<br>______________________<br>${esc(d.person)}`}</div>
        <div>Za poslodavca:<br><br>______________________<br>${signer || '______________________'}${d.approved_by ? `<br><span class="muted">Odobrenje: ${esc(d.approved_by)}, ${srDate(d.approved_on || L.issued_at.slice(0, 10))}</span>` : ''}</div></div>
      <p style="margin-top:28px">Dostavljeno: ${zDatL}, službi obračuna zarada, arhivi.</p>
      <p class="muted" style="font-size:12px">Kontrolni broj: ${esc(L.fingerprint.slice(0, 16))}${L.version > 1 ? ` · izmena ${L.version}` : ''}</p>
      <section class="translation" lang="en">
        <p class="muted" style="font-size:13px"><b>English translation, for information. The Serbian text above is the legal one.</b></p>
        <p class="muted" style="font-size:13px">${other ? other.en : `Decision on annual leave for ${esc(d.year)}. 1. ${esc(d.person)}${d.job_title ? ', ' + esc(d.job_title) : ''}, is entitled to ${Number(d.entitlement)} working days of annual leave for ${esc(d.year)}. 2. They will take ${partEn}: ${d.days} working days${prev ? ` (${prev} of them for ${d.year - 1})` : ''}, from ${srDate(d.start)} to ${srDate(d.end)}, and return to work on ${srDate(d.back)} 3. During annual leave they are paid leave pay as the law, the company rules and the employment contract set out. Legal remedy: they may bring a case before the competent court within 60 days of receiving this decision.`}</p>
      </section>
    </article>`;
  $('#print').onclick = () => window.print();
  if ($('#got')) $('#got').onclick = () => askPinSign(trText('I received my leave decision'), trText('Confirm that you received this decision. The date and time are saved on it.'), async (pin) => {
    if (!(await q(sb.rpc('confirm_leave_letter', { letter: L.id, pin })))) throw new Error(trText('Wrong PIN.')); sessionStorage.setItem('flash', 'Saved: you received your leave decision.'); render();
  });
  if ($('#paper')) $('#paper').onclick = async () => {
    try { await q(sb.rpc('leave_letter_paper', { letter: L.id })); sessionStorage.setItem('flash', 'Saved: received on paper.'); render(); } catch (err) { fail(err); }
  };
}

// ------------------------------------------------------------------ my details: photo, phone, email
// A small square photo (made 400 px on the phone), kept privately: you, your managers and HR see it.
const photoCache = new Map();
async function photoUrl(path) {
  if (photoCache.has(path)) return photoCache.get(path);
  const { data, error } = await sb.storage.from('profile-photos').download(path);
  if (error || !data) return null;
  const url = URL.createObjectURL(data); photoCache.set(path, url); return url;
}
async function squarePhoto(file, size = 400) {
  const bmp = await createImageBitmap(file).catch(() => { throw new Error('The photo could not be read. Choose a JPG or PNG photo.'); });
  const side = Math.min(bmp.width, bmp.height);
  const cv = document.createElement('canvas');
  cv.width = size; cv.height = size;
  cv.getContext('2d').drawImage(bmp, (bmp.width - side) / 2, (bmp.height - side) / 2, side, side, 0, 0, size, size);
  return new Promise((res, rej) => cv.toBlob((b) => (b ? res(b) : rej(new Error('The photo could not be read'))), 'image/jpeg', 0.82));
}
// Decision 8: web push now (SMS later). One subscription per phone, saved with the language for the message.
function b64urlBytes(s) {
  const b = atob(s.replace(/-/g, '+').replace(/_/g, '/') + '='.repeat((4 - s.length % 4) % 4));
  return Uint8Array.from(b, (c) => c.charCodeAt(0));
}
// The server row for this phone's subscription belongs to the person signed in (null: could not ask).
const pushIsMine = (endpoint) => q(sb.from('push_subscriptions').select('id').eq('endpoint', endpoint)).then((r) => (r || []).length > 0).catch(() => null);
async function phonePush() {
  const reg = await navigator.serviceWorker?.getRegistration().catch(() => null);
  return (await reg?.pushManager?.getSubscription().catch(() => null)) || null;
}
// Signing out: this device stops receiving, so the next person on it gets nothing of yours.
async function dropPush() {
  try {
    const sub = await phonePush(); if (!sub) return;
    await Promise.race([sb.rpc('delete_push_subscription', { p_endpoint: sub.endpoint }), new Promise((r) => setTimeout(r, 4000))]);
    await sub.unsubscribe();
  } catch (e) { console.error(e); }
}
// Someone else's subscription left on this device (their sign-in ran out without a Sign out): turn it off.
async function dropForeignPush() {
  try { const sub = await phonePush(); if (sub && (await pushIsMine(sub.endpoint)) === false) await sub.unsubscribe(); } catch (e) { console.error(e); }
}
async function pushCard() {
  const box = $('#push-st'); if (!box) return;
  const can = 'serviceWorker' in navigator && 'PushManager' in window && 'Notification' in window && location.protocol === 'https:';
  if (!can) {
    box.innerHTML = `<p class="muted">${/iPhone|iPad/.test(navigator.userAgent) ? 'On iPhone: tap Share, then Add to Home Screen, open the app from there and turn notifications on here.' : 'This browser cannot show notifications.'}</p>`;
    return;
  }
  const reg = await navigator.serviceWorker.ready;
  const sub = await reg.pushManager.getSubscription();
  const denied = Notification.permission === 'denied';
  const on = !!sub && (await pushIsMine(sub.endpoint)) !== false;
  box.innerHTML = denied ? '<p class="muted">Notifications are blocked for this site. Allow them in the phone settings, then come back here.</p>'
    : on ? '<p><span class="pill approved">On</span></p><button type="button" id="push-off">Turn off</button>'
    : '<button type="button" class="primary" id="push-on">Turn on</button>';
  if ($('#push-on')) $('#push-on').onclick = async (e) => {
    e.target.disabled = true;
    try {
      if (await Notification.requestPermission() !== 'granted') { pushCard(); return; }
      const key = await q(sb.rpc('push_public_key'));
      if (!key) throw new Error('Notifications are being set up. Try again in a few minutes.');
      const s = await reg.pushManager.subscribe({ userVisibleOnly: true, applicationServerKey: b64urlBytes(key) });
      const j = s.toJSON();
      await q(sb.rpc('save_push_subscription', { p_endpoint: j.endpoint, p_p256dh: j.keys.p256dh, p_auth: j.keys.auth, p_lang: localStorage.getItem('lang') || 'sr' }));
      pushCard();
    } catch (err) { box.insertAdjacentHTML('beforeend', `<p class="error" role="alert">${esc(plainError(err))}</p>`); e.target.disabled = false; }
  };
  if ($('#push-off')) $('#push-off').onclick = async (e) => {
    e.target.disabled = true;
    try { await q(sb.rpc('delete_push_subscription', { p_endpoint: sub.endpoint })); await sub.unsubscribe(); pushCard(); }
    catch (err) { box.insertAdjacentHTML('beforeend', `<p class="error" role="alert">${esc(plainError(err))}</p>`); e.target.disabled = false; }
  };
}
async function showMe() {
  view.className = 'narrowpage';
  const rows = await q(sb.from('people').select('id, full_name, phone, email, photo_path, job_title').eq('id', me.person_id));
  const p = rows[0];
  if (!p) { view.innerHTML = '<h1>Me</h1><div class="notice">Your profile is not linked yet. Ask HR.</div><p><a class="btn" href="#/">Go to Today</a></p>'; return; }
  const signsInWithEmail = hasManagerRole();
  const photo = p.photo_path ? await photoUrl(p.photo_path) : null;
  const own = !!me.restaurant_id && !me.head_office;
  const left = own ? await q(sb.rpc('leave_left', { pid: me.person_id, yr: Number(today().slice(0, 4)) })).catch(() => null) : null;
  view.innerHTML = `<p class="eyebrow">${esc(p.job_title || '')}</p><h1>${trText('Me')}</h1>
    ${own ? `<section id="me-hours"><h2>${trText('Hours')}</h2>${myHoursLink()}</section>
    <section id="me-leave"><h2>${trText('Days off and leave')}</h2><a class="card item linkcard" href="#/leave"><div class="t"><b>${trText('Days off')}</b><span class="muted">${esc(trText('{n} annual leave days left this year').replace('{n}', left ?? '–'))}</span></div><span class="chev">›</span></a></section>` : ''}
    <section id="me-docs"><h2>${trText('Payslips and documents')}</h2><div id="mysv"></div><div id="mycert"></div><div id="mydocs"></div><div id="myletters"></div><div id="mypc"></div></section>
    <h2>${trText('My details')}</h2>
    <div class="card mephoto">
      <div class="ph">${photo ? `<img class="avatar big" src="${esc(photo)}" alt="Your photo">` : `<span class="avatar big empty" aria-hidden="true">${esc(p.full_name.split(' ').map((w) => w[0]).slice(0, 2).join(''))}</span>`}</div>
      <div><b>Profile photo</b><p class="muted" style="margin:4px 0 10px">A clear photo of your face helps the team and managers know who is who. Only you, your managers and HR see it.</p>
      <button type="button" id="me-pick">${photo ? 'Change photo' : 'Add a photo'}</button><input type="file" id="me-file" accept="image/*" hidden>
      ${photo ? ' <button type="button" class="link" id="me-rm">Remove</button>' : ''}</div>
    </div>
    <form id="f-me" class="card">
      <label for="me-ph">Phone number</label><input id="me-ph" type="tel" inputmode="tel" autocomplete="tel" value="${esc(p.phone || '')}" placeholder="+381 64 123 4567">
      <label for="me-em">Email</label><input id="me-em" type="email" autocomplete="email" value="${esc(p.email && !/\.invalid$/.test(p.email) ? p.email : '')}" ${signsInWithEmail ? 'readonly' : ''}>
      ${signsInWithEmail ? '<p class="muted" style="font-size:13px">You sign in with this email, so HR changes it for you.</p>' : '<p class="muted" style="font-size:13px">For messages from your manager and HR. You still sign in with your name and PIN.</p>'}
      <button class="primary" type="submit">Save</button><p id="me-msg" role="status"></p>
    </form>
    <div class="card" id="me-push"><b>Notifications on this phone</b>
      <p class="muted" style="margin:4px 0 10px">A message when the rota is published, your shift changes or a request is decided.</p>
      <div id="push-st"></div></div>
    ${me.strong ? `<section><h2>${trText('Security')}</h2><a class="card item todo" href="#/security"><div class="t"><b>${trText('Sign-in and security')}</b><span class="muted">${trText('Password, 2-step sign-in and devices')}</span></div><span class="chev">›</span></a></section>` : ''}
    <section><h2>${trText('Privacy')}</h2><a class="card item todo" href="#/privacy"><div class="t"><b>${trText('Your data')}</b><span class="muted">${trText('What we keep about you and why')}</span></div><span class="chev">›</span></a></section>
    <p style="margin-top:28px"><button type="button" class="link" id="d-signout">${trText('Sign out')}</button></p>`;
  $('#d-signout').onclick = () => signOut();
  mySurveys().then((l) => { if (l.length && $('#mysv')) $('#mysv').innerHTML = `<div class="list" style="margin-bottom:16px">${surveyCards(l)}</div>`; });
  pushCard().then(() => { if (sessionStorage.getItem('push_now')) { sessionStorage.removeItem('push_now'); const b = $('#me-push'); b?.scrollIntoView({ block: 'center' }); b?.classList.add('hl'); } });
  const msg = (t) => { $('#me-msg').textContent = t; };
  $('#f-me').onsubmit = async (e) => {
    e.preventDefault();
    const b = e.submitter || $('#f-me button'); b.disabled = true;
    try {
      await q(sb.rpc('update_my_details', { p_phone: $('#me-ph').value, p_email: signsInWithEmail ? (p.email || '') : $('#me-em').value }));
      sessionStorage.setItem('flash', 'Your details are saved.'); render();
    } catch (err) { msg(plainError(err)); b.disabled = false; }
  };
  myDocsInto($('#mydocs')).catch(() => {});
  q(sb.rpc('my_certificates')).then((rows) => {
    if (!Array.isArray(rows) || !rows.length || !$('#mycert')) return;
    const name = { health_check: 'Health certificate', hygiene_minimum: 'Hygiene minimum' };
    $('#mycert').innerHTML = `<div class="card"><b>${trText('My certificates')}</b>${rows.map((c) => `<p style="margin:6px 0 0">${trText(name[c.item] || c.item)}: ${c.expires_on
      ? `${trText('valid until')} ${srDate(c.expires_on)}${c.expires_on < today() ? ` <span class="pill declined">${trText('Expired')}</span>` : c.expires_on <= addDays(today(), 30) ? ` <span class="pill pending">${trText('Runs out soon')}</span>` : ''}` : `${trText('Done')} ${srDate(c.done_on)}`}</p>`).join('')}</div>`;
  }).catch(() => {});
  myLettersInto($('#myletters')).catch(() => {});
  myPayslipConsentInto($("#mypc")).catch(() => {});
  $('#me-pick').onclick = () => $('#me-file').click();
  $('#me-file').onchange = async () => {
    const f = $('#me-file').files[0]; if (!f) return;
    msg('Saving the photo…');
    try {
      if (f.size > 25e6) throw new Error('That photo is too large. Choose another one.');
      const blob = await squarePhoto(f);
      const path = `${p.id}/${Date.now()}.jpg`;
      const { error } = await sb.storage.from('profile-photos').upload(path, blob, { upsert: false, contentType: 'image/jpeg' });
      if (error) throw new Error(`${trText('The photo could not be saved')}: ${error.message}`);
      const old = await q(sb.rpc('set_my_photo', { p_path: path }));
      if (old && old !== path) await sb.storage.from('profile-photos').remove([old]);
      sessionStorage.setItem('flash', 'Your photo is saved.'); render();
    } catch (err) { msg(plainError(err)); }
  };
  if ($('#me-rm')) $('#me-rm').onclick = async (e) => {
    if (!confirm(trText('Remove your photo?'))) return;
    e.target.disabled = true;
    try {
      const old = await q(sb.rpc('set_my_photo', { p_path: null }));
      if (old) await sb.storage.from('profile-photos').remove([old]);
      sessionStorage.setItem('flash', 'Your photo is removed.'); render();
    } catch (err) { msg(plainError(err)); e.target.disabled = false; }
  };
}

// ------------------------------------------------------------------ privacy notice and my data
// Wording 2 (fresh board, package C). Serbian is the legal text; English follows it. Tamara checks both before go-live.
// n = privacy_notice(): the employer company, the restaurant and whether it takes clock-in photos.
function privacyCo(n, sr) {
  const c = n?.company;
  if (!c?.name) return sr ? 'poslodavac naveden u tvom ugovoru o radu' : 'the employer named in your employment contract';
  return `${esc(c.name)}${c.address ? `, ${esc(c.address)}` : ''}${c.pib ? `, PIB ${esc(c.pib)}` : ''}${c.mb ? `, MB ${esc(c.mb)}` : ''}`;
}
function privacyHtml(n, sr) {
  const co = privacyCo(n, sr), photo = !!n?.clock_photo, where = n?.restaurant ? esc(n.restaurant) : '';
  if (sr) return `<p><b>Rukovalac.</b> ${co}${where ? ` (restoran ${where})` : ''}. Za sva pitanja o svojim podacima obrati se HR-u grupe.</p>
  <p><b>Koje podatke obrađujemo.</b> Ime i prezime, datum rođenja, kontakt podatke, ugovor o radu, radno mesto, zaradu, dodatke, akontacije i zajmove, raspored, odrađene sate i prijave na posao (vreme i samo udaljenost od restorana, nikada gde se nalazite)${photo ? ', fotografiju pri prijavi na posao' : ''}, profilnu fotografiju ako je dodaš, odmore i odsustva sa rešenjima, obračune zarade, provere pri zaposlenju i odlasku, kopije lične karte ili pasoša, radne dozvole i bankovnog računa, CV i sertifikate, ankete zaposlenih (anonimno, bez imena i vremena), tvoj PIN (samo šifrovan) i evidenciju ko je i kada otvorio tvoja dokumenta, doznake i fotografije incidenata i kontrola, prijave incidenata i kvarova sa fotografijama, fotografije sa kontrola i popravki i beleške uz zatvaranje dana.</p>
  <p><b>Podaci o zdravlju.</b> Bolovanje i doznake, povrede na radu, porodiljsko odsustvo i datum rođenja deteta, sanitarna knjižica i, za mlađe od 18 godina, lekarsko uverenje i saglasnost roditelja. Ako zatražiš verski praznik, njegov naziv otkriva tvoju veroispovest: koristi se samo da dobiješ taj plaćeni dan, a njegov naziv čitaš samo ti, onaj ko odlučuje o zahtevu i HR grupe; ostali vide samo „verski praznik“. Obrađujemo ih samo kada to zahteva zakon o radu, zdravstvenom osiguranju i bezbednosti na radu (član 17. Zakona o zaštiti podataka o ličnosti). Fotografije doznaka i sve što je upisano o bolovanju čitaš samo ti i HR grupe. Menadžeri i GM vide samo datume, vrstu odsustva i da li je doznaka predata. Prijave povreda čitaju onaj ko ih je prijavio, GM i menadžeri tog restorana i HR grupe. Lekarska i sanitarna uverenja vide tvoji menadžeri i HR, a vođa smene dok je prijavljen na posao vidi do kada važe za one koji tog dana rade. Vlasnici vide samo dane odsustva i da je povreda prijavljena, bez dokumenata i podataka o zdravlju (vlasnik koji je i HR grupe vidi što i HR grupe). Lekarske doznake proverava i prihvata HR grupe. Beleške o zaposlenima i incidentima uz zatvaranje dana čitaju menadžeri, vođe smene i GM tog restorana i HR grupe, ne vlasnici. Za svaki incident vlasnici dobijaju samo restoran, vrstu i hitnost, bez teksta. Izmena beleške posle zatvaranja dana traži razlog; stari tekst se čuva i vide ga GM i HR grupe. Ono što upišeš pod „Šta je pokvareno“ vide i vlasnici. U beleške ne upisuj podatke o zdravlju. Obaveštenja o bolovanju i porodiljskom ne navode razlog.</p>
  <p><b>Pravni osnov.</b> Izvršenje ugovora o radu; zakonske obaveze (Zakon o radu, poreski propisi, propisi o evidencijama); legitimni interes za bezbednost sistema i evidenciju pristupa${photo ? ' i za fotografiju pri prijavi, kao dokaz da se prijavila prava osoba' : ''}; tvoj pristanak za prijem obračuna zarade u aplikaciji, koji možeš povući u svakom trenutku (tada ih dobijaš na papiru).</p>
  <p><b>Ko vidi podatke.</b> Ti vidiš svoje podatke. Menadžeri vide zaposlene u svom restoranu. Zaradu vide generalni menadžer, HR, vlasnici i izvršni direktor grupe. Kolege vide raspored smena, tvoje ime, odeljenje i radno mesto. Dokumente i platne listiće vide samo HR i ti. Menadžeri drugih restorana grupe mogu videti tvoje ime i radno mesto kada traže ispomoć. Fotografije pri prijavi na posao vide menadžeri tvog restorana. Šef odeljenja vidi raspored i sate svog tima, datume zdravstvenih i higijenskih potvrda, dane odsustva i kontrole svog odeljenja; vođa smene, dok je prijavljen na posao, otvara današnji spisak za inspekciju za one koji tog dana rade: datum ugovora i prijave (CROSO), do kada važe lekarsko uverenje i radna dozvola i, za mlađe od 18 godina, da li su potrebni papiri predati.</p>
  <p><b>Primaoci.</b> Knjigovodstvena agencija ili obračunska služba koja obračunava zarade, spoljni savetnik za ljudske resurse i državni organi kada to zakon zahteva. Obrađivači u naše ime: Supabase (baza podataka i fajlovi, u EU, Frankfurt), Cloudflare (dostavljanje aplikacije), Google Fonts (slova), a za obaveštenja na telefonu servis tvog telefona (Apple ili Google).</p>
  <p><b>Koliko dugo.</b> Obračuni zarade i platni listići: trajno, kako nalaže Zakon o računovodstvu. Ugovori, rešenja i evidencije o zaposlenima: trajno, kako nalaže Zakon o evidencijama u oblasti rada. Sati i prijave na posao: 5 godina. Evidencija izmena (zarada, sati, raspored, PIN): 5 godina. Kontakt podaci, fotografije i kopije ličnih dokumenata: 1 godinu posle odlaska. Fotografije pri prijavi: 90 dana. Fotografije sa kontrola: ono što je bilo u redu 90 dana, nedostaci i popravke 3 godine. Prijave incidenata i kvarova, tekst i fotografije: 5 godina. Beleške uz zatvaranje dana i istorija njihovih izmena: 5 godina. Evidencija otvaranja fotografija: 5 godina. Posle 10 godina tvoje ime se uklanja iz svega osim dokumenata koji se čuvaju trajno.</p>
  <p><b>Tvoja prava.</b> Pristup i preuzimanje podataka (dugme ispod), ispravka, brisanje, ograničenje obrade, prigovor, prenosivost, povlačenje pristanka bez uticaja na raniju obradu, i pritužba Povereniku za informacije od javnog značaja i zaštitu podataka o ličnosti (www.poverenik.rs). Za ostvarivanje prava obrati se HR-u.</p>`;
  return `<p><b>Controller.</b> ${co}${where ? ` (restaurant ${where})` : ''}. For any question about your data, ask the group's HR.</p>
  <p><b>What we process.</b> Your name, date of birth, contact details, employment contract, job, pay, allowances, advances and loans, rota, hours worked and clock-ins (the time and only the distance from the restaurant, never where you are)${photo ? ', a photo at clock-in' : ''}, a profile photo if you add one, leave and absences with their decisions, payslips, starter and leaver checks, copies of your ID card or passport, work permit and bank account, CV and certificates, staff surveys (anonymous, with no name or time), your PIN (stored only encrypted) and a log of who opened your documents, doctor\'s notes and incident and audit photos and when, incident and repair reports with their photos, audit and fix photos, and the end-of-day notes.</p>
  <p><b>Health data.</b> Sick leave and doctor's notes, injuries at work, maternity leave and the child's date of birth, the health certificate and, for under-18s, the medical fitness certificate and parent's consent. If you ask for a religious holiday, its name shows your faith: it is used only to give you that paid day, and its name is read only by you, whoever decides the request and group HR; others see only “religious holiday”. We process them only where labour, health insurance and safety law require it (Article 17 of the Personal Data Protection Act). Doctor's-note photos and anything written about a sickness are read only by you and group HR. Managers and the GM see only the dates, the kind of absence and whether the doctor's note is in. Injury reports are read by whoever reported them, the GM and managers of that restaurant and group HR. Health certificates are seen by your managers and HR, and a shift lead, while clocked in, sees the expiry dates for the staff working that day. The owners see only the days of absence and that an injury was reported, with no documents or health details (an owner who is also group HR sees what group HR sees). Group HR checks and accepts doctor\'s notes. The end-of-day notes about the team and about incidents are read by the managers, shift leads and GM of that restaurant and group HR, not by the owners. For every incident the owners are told only the restaurant, the kind and how urgent it is, not the text. Changing a note after the day is closed needs a reason; the old text is kept and the GM and group HR can read it. What you write under “What is broken?” is read by the owners too. Do not write health details in notes. Notifications about sick and maternity leave do not say why.</p>
  <p><b>Legal basis.</b> The employment contract; legal duties (Labour Law, tax rules, record-keeping rules); legitimate interest for system security and the access log${photo ? ' and for the clock-in photo, as proof that the right person clocked in' : ''}; your consent to receive payslips in the app, which you can withdraw at any time (you then get them on paper).</p>
  <p><b>Who sees it.</b> You see your own record. Managers see the people in their restaurant. Pay is seen by the GM, HR, the owners and the group CEO. Colleagues see the rota, your name, department and job title. Documents and payslips are seen only by HR and you. Managers of the group's other restaurants can see your name and job when they look for cover. Clock-in photos are seen by the managers of your restaurant. A department lead sees their team's rota, hours, health and hygiene certificate dates, the dates of time off and their department's audits; a shift lead, while clocked in, opens today\'s labour inspection list for the staff working that day: the contract and registration (CROSO) dates, when the health certificate and work permit expire and, for under-18s, whether the required papers are in.</p>
  <p><b>Recipients.</b> The accounting firm or payroll provider that calculates pay, an external HR adviser, and public authorities where the law requires it. Processors on our behalf: Supabase (database and files, in the EU, Frankfurt), Cloudflare (delivers the app), Google Fonts (fonts) and, for phone notifications, your phone's push service (Apple or Google).</p>
  <p><b>How long.</b> Payroll and payslips: permanently, as the Accounting Act requires. Contracts, decisions and employment records: permanently, as the Act on Records in the Field of Labour requires. Hours and clock-ins: 5 years. The log of changes (pay, hours, rota, PIN): 5 years. Contact details, photos and ID copies: 1 year after you leave. Clock-in photos: 90 days. Audit photos: of items that passed 90 days, of failures and fixes 3 years. Incident and repair reports, text and photos: 5 years. End-of-day notes and their change history: 5 years. The log of opened photos: 5 years. After 10 years your name is removed from everything except the records kept permanently.</p>
  <p><b>Your rights.</b> Access and download your data (button below), correction, erasure, restriction, objection, portability, withdrawing consent without affecting what was done before, and a complaint to the Commissioner for Information of Public Importance and Personal Data Protection (www.poverenik.rs). Ask HR to use any of them.</p>`;
}
const PRIVACY_WORDING = 6;
async function showPrivacyFirst() {
  const pin = !hasManagerRole();
  const n = await q(sb.rpc('privacy_notice')).catch(() => null);
  view.className = 'narrowpage';
  view.innerHTML = `<h1>Obaveštenje o obradi podataka o ličnosti</h1>
    ${n?.seen_at ? `<div class="notice" role="status">${esc(trText('We updated how we explain your data. Please read it and confirm again.'))}</div>` : ''}
    <div lang="sr" data-raw>${privacyHtml(n, true)}</div>
    <details class="card fold" lang="en"><summary>${esc(trText('English translation'))}</summary><div data-raw>${privacyHtml(n, false)}</div></details>
    <form id="pv-f" class="card" style="margin-top:16px"><p style="margin-top:0"><b>${esc(trText('I have read how my data is used.'))}</b></p>
      ${pin ? `<label for="pv-pin">${esc(trText('Your PIN'))}</label><input id="pv-pin" type="password" inputmode="numeric" pattern="[0-9]{4,6}" maxlength="6" required autocomplete="off">` : ''}
      <p class="error" id="pv-m" role="alert"></p>
      <div class="row end"><button class="primary" type="submit">${esc(trText('Confirm'))}</button></div></form>`;
  $('#pv-f').onsubmit = async (e) => {
    e.preventDefault(); const b = $('#pv-f button[type=submit]'); b.disabled = true; $('#pv-m').textContent = '';
    try { if (!(await q(sb.rpc('confirm_privacy', { pin: pin ? $('#pv-pin').value.trim() : null, wording: PRIVACY_WORDING })))) throw new Error(trText('Wrong PIN.')); me.privacy_seen = true; render(); }
    catch (err) { $('#pv-m').textContent = plainError(err); b.disabled = false; }
  };
}
function downloadJson(data, name) {
  const url = URL.createObjectURL(new Blob([JSON.stringify(data, null, 2)], { type: 'application/json' }));
  const a = Object.assign(document.createElement('a'), { href: url, download: name });
  document.body.append(a); a.click(); a.remove(); setTimeout(() => URL.revokeObjectURL(url), 5000);
}
async function showPrivacy(signedIn = true) {
  view.className = 'narrowpage';
  const n = signedIn ? await q(sb.rpc('privacy_notice')).catch(() => null) : null;
  const sr = srLang();
  view.innerHTML = `<p class="eyebrow">${signedIn ? '' : '<a href="#/">Sign in</a>'}</p><h1>${esc(trText('Your data'))}</h1>
    <div lang="${sr ? 'sr' : 'en'}" data-raw>${privacyHtml(n, sr)}</div>
    ${signedIn ? `<div class="row" style="margin-top:16px"><button class="primary" id="mydata">${esc(trText('Download my data'))}</button></div><p class="error" id="md-m" role="alert"></p>
    <details class="card fold" id="dr-f" style="margin-top:16px"><summary>${esc(trText('Who opened my documents'))}</summary><div id="dr-l" class="muted">${esc(trText('Loading…'))}</div></details>
    ${me?.hr_role ? `<details class="card fold" id="po-f"><summary>${esc(trText('Who opened health, incident and audit photos'))}</summary><div id="po-l" class="muted">${esc(trText('Loading…'))}</div></details>` : ''}` : ''}`;
  if (!signedIn) return;
  if ($('#po-f')) $('#po-f').ontoggle = async () => {
    if (!$('#po-f').open || $('#po-f').dataset.done) return; $('#po-f').dataset.done = '1';
    const l = await q(sb.rpc('photo_open_log')).catch(() => null);
    const kind = { 'sick-notes': 'Doctor\'s note', 'issue-photos': 'Incident photo', 'audit-photos': 'Audit photo' };
    $('#po-l').innerHTML = !l ? esc(trText('Could not load the list.')) : !l.length ? esc(trText('No photo has been opened yet.'))
      : `<div class="list">${l.map((r) => `<div class="item"><div class="t"><b>${esc(trText(kind[r.kind] || r.kind))}${r.about ? ` · <span data-raw>${esc(r.about)}</span>` : ''}</b><span class="muted">${fullDate(belgradeTime(r.at).slice(0, 10))} ${belgradeTime(r.at).slice(11, 16)} · <span data-raw>${esc(r.by)}</span>${r.restaurant ? ` · <span data-raw>${esc(r.restaurant)}</span>` : ''}</span></div></div>`).join('')}</div>`;
  };
  $('#dr-f').ontoggle = async () => {
    if (!$('#dr-f').open || $('#dr-f').dataset.done) return; $('#dr-f').dataset.done = '1';
    const l = await q(sb.rpc('my_doc_reads')).catch(() => null);
    $('#dr-l').innerHTML = !l ? esc(trText('Could not load the list.')) : !l.length ? esc(trText('Nobody has opened your documents yet.'))
      : `<div class="list">${l.map((r) => `<div class="item"><div class="t"><b data-raw>${esc(['Doctor\'s note', 'Incident photo'].includes(r.title) ? trText(r.title) : r.title || '')}</b><span class="muted">${fullDate(String(r.opened_at).slice(0, 10))} ${String(new Date(r.opened_at).toTimeString()).slice(0, 5)} · <span data-raw>${esc(r.by_name || '')}</span>${r.as_hr ? ` (${esc(trText('HR'))})` : ''}</span></div></div>`).join('')}</div>`;
  };
  $('#mydata').onclick = async (e) => {
    e.target.disabled = true;
    try {
      const [data, more] = await Promise.all([q(sb.rpc('my_data')), q(sb.rpc('my_data_more'))]);
      const all = { ...(data || {}), ...(more || {}) };
      downloadJson(all, `my-data-${today()}.json`);
      e.target.disabled = false;
    } catch (err) { $('#md-m').textContent = plainError(err); e.target.disabled = false; }
  };
}

// ------------------------------------------------------------------ router
let rendering = null, renderAgain = false;
// A page with unsaved typing (End of day) sets leaveGuard; moving away asks first.
let leaveGuard = null, shownHash = location.hash, restoring = false;
window.addEventListener('beforeunload', (e) => { if (leaveGuard?.()) { e.preventDefault(); e.returnValue = ''; } });
function render() {
  document.body.classList.remove('evidprint');
  if (restoring) { restoring = false; return; }
  if (!rendering && leaveGuard?.('nav')) {
    if (!confirm(trText('Leave the page? What you typed is not saved yet.'))) {
      if (location.hash !== shownHash) { restoring = true; location.hash = shownHash; }
      return;
    }
  }
  if (!rendering) { leaveGuard = null; shownHash = location.hash; }
  if (rendering) { renderAgain = true; return rendering; }
  rendering = (async () => { do { renderAgain = false; await renderOnce(); } while (renderAgain); })()
    .finally(() => { rendering = null; });
  return rendering;
}

// ------------------------------------------------------------------ HR hub: one place for people, contracts, leave, pay items, payroll and exports
// GMs, group HR and owners see every tab; managers see People only. Every tab has the same restaurant and period filters.
// Five tabs (decision 3). Contracts and checks open from People; Pay items from Pay; Companies from Group set-up.
// Group HR is not a manager role but still gets the HR pages, for every restaurant.
const hrRestaurants = () => groupHrRestaurants();
// Only one level of sub-tabs anywhere: payroll has its three (Payroll, Pay items, Payslips).
const PAY_TABS = [['/hr/payroll', 'Payroll'], ['/hr/pay', 'Pay items'], ['/hr/payslips', 'Payslips']];
function payTabs(active, rid) {
  const cur = route().params; const keepP = ['p', 'f', 't'].filter((k) => cur.get(k)).map((k) => `&${k}=${encodeURIComponent(cur.get(k))}`).join('');
  const r = rid ? `?r=${encodeURIComponent(rid)}${keepP}` : keepP ? `?${keepP.slice(1)}` : '';
  return `<nav class="hrtabs" aria-label="Payroll">${PAY_TABS.filter(([h]) => h !== '/hr/payslips' || docsHr()).map(([h, t]) => `<a href="#${h}${r}"${h === active ? ' class="on" aria-current="page"' : ''}>${trText(t)}</a>`).join('')}</nav>`;
}
// Exports is one button on each page that has files (and one tile on More).
const exportsBtn = (rid) => `<a class="btn expbtn noprint" href="#/exports${rid ? '?r=' + encodeURIComponent(rid) : ''}">${trText('Exports')}</a>`;
// Serbian dates come out in Serbian directly, also inside names and titles that are never translated (fresh board L).
const fullDateEn = memo((s) => (s ? parseYmd(s).toLocaleDateString('en-GB', { day: 'numeric', month: 'short', year: 'numeric' }) : ''));
const fullDate = (s) => (!s ? '' : srLang() ? srDate(s) : fullDateEn(s));
const monthName = (s) => parseYmd(s).toLocaleDateString(srLang() ? 'sr-Latn-RS' : 'en-GB', { month: 'long', year: 'numeric' });
const monthStart = (s) => s.slice(0, 8) + '01';
const monthEnd = (s) => { const d = parseYmd(monthStart(s)); return ymd(new Date(d.getFullYear(), d.getMonth() + 1, 0)); };
const addMonths = (s, k) => { const d = parseYmd(monthStart(s)); return ymd(new Date(d.getFullYear(), d.getMonth() + k, 1)); };
const isYmd = (v) => /^\d{4}-\d{2}-\d{2}$/.test(v || '') && !Number.isNaN(parseYmd(v).getTime());
const n2 = (v) => (v == null ? '–' : (Math.round(Number(v) * 100) / 100).toLocaleString('en-GB', { maximumFractionDigits: 2 }));

// The period every tab understands: p = m (this month), pm (last month), q (this quarter), ytd (this year), c (from f to t).
const HR_PERIODS = [['y', 'Yesterday'], ['lw', 'Last week'], ['m', 'This month'], ['pm', 'Last month'], ['c', 'Pick dates']];
function hrPeriod(params, def = 'm') {
  const t0 = today();
  let p = HR_PERIODS.some(([k]) => k === params.get('p')) ? params.get('p') : def;
  let from, to;
  if (p === 'pm') { from = addMonths(t0, -1); to = monthEnd(from); }
  else if (p === 'y') { from = to = addDays(businessDay(), -1); }
  else if (p === 'lw') { from = addDays(monday(businessDay()), -7); to = addDays(from, 6); }
  else if (p === 'q') { const d = parseYmd(t0); from = ymd(new Date(d.getFullYear(), Math.floor(d.getMonth() / 3) * 3, 1)); to = monthEnd(addMonths(from, 2)); }
  else if (p === 'ytd') { from = t0.slice(0, 4) + '-01-01'; to = t0.slice(0, 4) + '-12-31'; }
  else if (p === 'c' && isYmd(params.get('f')) && isYmd(params.get('t')) && params.get('f') <= params.get('t')) { from = params.get('f'); to = params.get('t'); }
  else { if (p === 'c') p = 'm'; from = monthStart(t0); to = monthEnd(t0); }
  // At most a year in one go (the same cap as reporting), so a typo cannot ask for decades of rows.
  if (Math.round((parseYmd(to) - parseYmd(from)) / 864e5) > 365) to = addDays(from, 365);
  return { p, from, to, label: from === to ? fullDate(from) : `${fullDate(from)} – ${fullDate(to)}` };
}
// Which restaurants: one, or all you do HR for ('all' only when there is more than one).
function hrPick(params) {
  const mine = hrRestaurants();
  // the picker: group users see all until they pick one; others the restaurant named at the top
  const want = params.get('r') || (groupKind() ? localStorage.getItem('hub_r') || 'all' : currentRestaurant()?.id);
  const rsel = mine.some((r) => r.id === want) ? want : ((groupKind() || want === 'all') && mine.length > 1) ? 'all'
    : (mine.find((r) => r.id === me.restaurant_id) || mine[0])?.id;
  return { mine, rsel, chosen: mine.filter((r) => rsel === 'all' || r.id === rsel), rn: (id) => mine.find((r) => r.id === id)?.name || '' };
}
function hrFilters(path, pick, per, { periods = true } = {}) {
  const { mine, rsel } = pick;
  return `<div class="hrfilters">
    ${mine.length > 1 && !groupKind() ? `<div><label for="hf-r">Restaurant</label><select id="hf-r"><option value="all"${rsel === 'all' ? ' selected' : ''}>All restaurants</option>${mine.map((r) => `<option value="${r.id}"${r.id === rsel ? ' selected' : ''}>${esc(r.name)}</option>`).join('')}</select></div>` : ''}
    ${periods ? `<div><span class="lbl">Period</span><div class="seg" role="group" aria-label="Period">${HR_PERIODS.map(([k, t]) => `<button type="button" data-p="${k}" class="${per.p === k ? 'on' : ''}" aria-pressed="${per.p === k}">${t}</button>`).join('')}</div></div>
    <div class="hf-dates" ${per.p === 'c' ? '' : 'hidden'}><div><label for="hf-f">From</label><input type="date" id="hf-f" value="${per.from}"></div><div><label for="hf-t">To</label><input type="date" id="hf-t" value="${per.to}"></div><button type="button" id="hf-go">Show</button></div>` : ''}
  </div>${periods ? `<p class="muted hf-label">${per.label}</p>` : ''}`;
}
function bindHrFilters(path, pick, per, extra = '') {
  const url = (o) => { const r = o.r ?? pick.rsel, p = o.p ?? per.p;
    return `#${path}?r=${encodeURIComponent(r)}&p=${p}${p === 'c' ? `&f=${o.f ?? per.from}&t=${o.t ?? per.to}` : ''}${extra}`; };
  if ($('#hf-r')) $('#hf-r').onchange = (e) => go(url({ r: e.target.value }));
  view.querySelectorAll('.hrfilters .seg button').forEach((b) => { b.onclick = () => {
    if (b.dataset.p === 'c') { view.querySelector('.hf-dates').hidden = false; $('#hf-f').focus(); return; }
    go(url({ p: b.dataset.p }));
  }; });
  if ($('#hf-go')) $('#hf-go').onclick = () => {
    const f = $('#hf-f').value, t = $('#hf-t').value;
    if (!isYmd(f) || !isYmd(t) || f > t) { $('#hf-f').setAttribute('aria-invalid', 'true'); $('#hf-f').focus(); return; }
    go(url({ p: 'c', f, t }));
  };
}
// Every row of a query, 1000 at a time (the server's page size).
// Board 3: report() is read one restaurant at a time, so the API's 1,000-row cap never cuts a long period short.
// One cash rule everywhere (fresh board E): a difference counts when it is above group_settings.cash_tolerance.
let CASH_TOL = 300, cashTolP = null;
function loadCashTol() {
  if (!cashTolP) cashTolP = q(sb.from('group_settings').select('cash_tolerance')).then((r) => { CASH_TOL = Number(r?.[0]?.cash_tolerance ?? 300) || 300; }, () => { cashTolP = null; });
  return cashTolP;
}
const cashOff = (r) => Math.abs(Number(r.cash_diff) || 0) > CASH_TOL || Math.abs(Number(r.card_diff) || 0) > CASH_TOL || Math.abs(Number(r.pay_gap) || 0) > CASH_TOL;
// Fresh board M: at most 3 restaurants at a time (10 restaurants no longer fire 30 calls at once), each tried twice.
// A restaurant that still fails is listed in rows.failed and the others still show; only when all fail is it an error.
// Six months or a year at many restaurants is too much for one call: long periods are read a calendar month at a time,
// at most 3 calls at once across the page, with a line saying how far it is (board round 17).
const heavy = { run: 0, queue: [], done: 0, total: 0 };
function heavyCall(fn) {
  heavy.total += 1; loadNote();
  return new Promise((res, rej) => {
    const go1 = async () => {
      heavy.run += 1;
      try { res(await fn()); } catch (e) { rej(e); }
      heavy.run -= 1; heavy.done += 1; heavy.queue.shift()?.(); loadNote();
    };
    if (heavy.run < 3) go1(); else heavy.queue.push(go1);
  });
}
function loadNote() {
  let n = $('#loadnote');
  if (heavy.done >= heavy.total) { heavy.done = heavy.total = 0; n?.remove(); return; }
  if (heavy.total < 8) return;
  if (!n) { n = document.createElement('div'); n.id = 'loadnote'; n.className = 'loadnote'; n.setAttribute('role', 'status'); document.body.append(n); }
  n.textContent = trText('Loading figures: {x} of {n}').replace('{x}', heavy.done).replace('{n}', heavy.total);
}
function monthSpans(from, to) {
  if (Math.round((parseYmd(to) - parseYmd(from)) / 864e5) <= 62) return [[from, to]];
  const out = [];
  for (let a = from; a <= to; a = addDays(monthEnd(a), 1)) out.push([a, monthEnd(a) < to ? monthEnd(a) : to]);
  return out;
}
const twice = async (fn) => { try { return await fn(); } catch (_) { await new Promise((ok) => setTimeout(ok, 800)); return fn(); } };
// Labour by department for any period, the months added up (people: the most in any one month).
async function deptRows(d_from, d_to) {
  const parts = await Promise.all(monthSpans(d_from, d_to).map(([a, b]) => heavyCall(() => twice(async () => (await q(sb.rpc('labour_by_department', { d_from: a, d_to: b }))) || []))));
  if (parts.length === 1) return parts[0];
  const out = new Map();
  for (const x of parts.flat()) {
    const k = `${x.restaurant_id}|${x.department_id}|${x.department}`, o = out.get(k);
    if (!o) { out.set(k, { ...x }); continue; }
    o.people = Math.max(o.people, x.people);
    o.hours = Number(o.hours) + Number(x.hours); o.unconfirmed_hours = Number(o.unconfirmed_hours) + Number(x.unconfirmed_hours);
    if (x.labour_cost != null) o.labour_cost = Number(o.labour_cost || 0) + Number(x.labour_cost);
  }
  return [...out.values()].sort((a, b) => a.restaurant.localeCompare(b.restaurant) || (a.section || '~').localeCompare(b.section || '~') || (a.department || '').localeCompare(b.department || ''));
}
// A block whose figures did not load says so; it is never just left out.
const couldNot = (title) => `<h2>${trText(title)}</h2><div class="notice" role="alert">${trText('Could not load this.')} <button type="button" class="link" onclick="location.reload()">${trText('Try again')}</button></div>`;
async function reportRows(d_from, d_to, onlyIds = null) {
  await Promise.all([loadCashTol(), loadFirstCloses()]);
  const rs = (me?.restaurants || []).filter((r) => r.kind !== 'head_office' && (!onlyIds || onlyIds.includes(r.id)));
  const out = [], failed = [], spans = monthSpans(d_from, d_to);
  await Promise.all(rs.map(async (r) => {
    let lost = false;   // one month lost: the restaurant is left out and named, never shown short
    const parts = await Promise.all(spans.map(([a, b]) => heavyCall(async () => {
      if (lost) return [];
      try { return await twice(async () => (await q(sb.rpc('report', { d_from: a, d_to: b, only_rid: r.id }))) || []); }
      catch (_) { lost = true; return []; }
    })));
    if (lost) failed.push(r.name); else parts.forEach((x) => out.push(...x));
  }));
  if (rs.length && failed.length === rs.length) throw new Error(trText('The figures could not load. Try again in a minute.'));
  out.sort((a, b) => (a.restaurant || '').localeCompare(b.restaurant || '') || String(a.business_date).localeCompare(String(b.business_date)));
  for (const r of out) r.pre = notYet(r.restaurant_id, r.business_date);
  out.failed = failed;
  return out;
}
// The restaurants whose figures did not load, said once above the page (their numbers are missing, not zero).
function repFailNote(...lists) {
  const names = [...new Set(lists.flatMap((l) => l?.failed || []))];
  return names.length ? `<div class="notice" role="alert">${esc(trText('Could not load the figures for: {x}. The totals leave them out.').replace('{x}', names.join(', ')))} <button type="button" class="link" onclick="location.reload()">${esc(trText('Try again'))}</button></div>` : '';
}
async function allRows(make) {
  const out = [];
  for (let from = 0; ; from += 1000) { const page = (await q(make().range(from, from + 999))) || []; out.push(...page); if (page.length < 1000) break; }
  return out;
}
// A function that returns rows, read a page at a time: the server stops at 1,000 rows. Order by what makes a row unique.
const rpcAll = (name, args, ...by) => allRows(() => by.reduce((b, c) => b.order(c), sb.rpc(name, args)));
// Leave left for many people in one question per 500 people: { person_id: days }.
async function leaveLeftMany(pids, yr) {
  const out = {};
  for (let i = 0; i < pids.length; i += 500) {
    const args = { pids: pids.slice(i, i + 500) }; if (yr) args.yr = yr;
    ((await q(sb.rpc('leave_left_many', args))) || []).forEach((r) => { out[r.person_id] = r.days_left; });
  }
  return out;
}
// Big "in" lists split up so the address stays short.
async function inChunks(ids, make) {
  const out = [];
  for (let i = 0; i < ids.length; i += 150) out.push(...await allRows(() => make(ids.slice(i, i + 150))));
  return out;
}
function hrGuard() {
  if (hrRestaurants().length) return true;
  noAccessPage('The HR hub is for group HR, the CEO and owners.'); return false;
}
const hrHead = (title, path, pick) => `<p class="eyebrow">${pick.rsel === 'all' ? trText('All restaurants') : pick.rsel ? esc(pick.rn(pick.rsel)) : ''}</p>
  <div class="row titlerow"><h1>${title}</h1><span class="spacer"></span>${['/hr/leave', '/hr/checks'].includes(path) || PAY_TABS.some(([h]) => h === path) ? exportsBtn(pick.rsel) : ''}</div>${PAY_TABS.some(([h]) => h === path) ? payTabs(path, pick.rsel) : ''}`;
// Working days in a range (no weekends, no public holidays): how payroll counts leave and sickness.
// Working days in a range on the person's own working days (ISO 1 = Monday … 7 = Sunday; Monday to Friday if not set),
// leaving out public holidays. With week5 (annual leave, Art. 70) each week counts at most 5 days, scaled for a 6-day week.
function workDays(a, b, from, to, hol, wd, week5 = false) {
  const days = Array.isArray(wd) && wd.length ? wd.map(Number) : [1, 2, 3, 4, 5];
  const perWeek = {};
  for (let d = a < from ? from : a; d <= (b > to ? to : b); d = addDays(d, 1)) {
    const iso = parseYmd(d).getDay() || 7;
    if (days.includes(iso) && !hol.has(d)) { const wk = addDays(d, 1 - iso); perWeek[wk] = (perWeek[wk] || 0) + 1; }
  }
  return Object.values(perWeek).reduce((t, n) => t + (week5 ? Math.min(5, Math.round(n * 5 / days.length)) : n), 0);
}
async function holidaysFor(restaurants, from, to) {
  const countries = [...new Set(restaurants.map((r) => r.country || 'RS'))];
  const rows = await q(sb.from('public_holidays').select('country, day').in('country', countries).gte('day', from).lte('day', to)).catch(() => []);
  const by = {}; for (const c of countries) by[c] = new Set(rows.filter((x) => x.country === c).map((x) => x.day));
  return (rid) => by[restaurants.find((r) => r.id === rid)?.country || 'RS'] || new Set();
}

// ---- Access: presets per level (the Owner changes them) and extra access for one person at one restaurant
// Five fixed levels (board 3, decision 6); the others are gone.
const ACC_LEVELS = [['staff', 'Team'], ['manager', 'Manager'], ['gm', 'General manager'], ['group_hr', 'Group HR'], ['owner', 'Owner']];
const ACC_AREAS = [
  ['own', 'Own shifts, hours, leave', ''], ['rota_view', 'Team rota', 'Limited: published weeks'], ['rota_edit', 'Make the rota', 'Limited: own department'],
  ['hours', 'Confirm hours', 'Limited: view only'], ['end_of_day', 'End of day', 'Limited: view only'], ['sales', 'Sales and budgets', 'Limited: view, no changes'],
  ['labour', 'Labour cost', 'Limited: hours, no money'], ['pay', 'Pay rates', 'Limited: view only'], ['hr_records', 'HR records', 'Limited: basic details'],
  ['payroll', 'Payroll and pay items', 'Limited: view only'], ['control_centre', 'Restaurant reporting', 'Limited: basic report'],
  ['group', 'Group reporting', 'Limited: summary only'], ['access', 'Give access', 'Limited: levels below your own']];
const ACC_LV = ['No access', 'Limited', 'Full'];
// ---- Group set-up (simplify decision 1 + 3): who sees what (fixed, read only), acting managers and loans, companies.
async function showAccessSettings(params, slot) {
  const [presets, loans, companies] = await Promise.all([
    q(sb.rpc('access_matrix')).then((x) => x || []),
    q(sb.rpc('loans')).then((x) => x || []).catch(() => []),
    q(sb.from('companies').select('id, name, pib').order('name')).catch(() => []),
  ]);
  const lv = {}; for (const x of presets) lv[x.role + ':' + x.area] = x.level;
  const dot = (v) => `<i class="lvdot l${v}" aria-hidden="true"></i>`;
  const LEVELS = ACC_LEVELS;
  const today0 = today();
  slot.innerHTML = `
    <h2>${trText('Who sees what')}</h2>
    <p class="muted" style="margin-top:-8px">${trText('Five fixed levels. A shift lead is a team member with a tick: the whole day with their PIN, clocking people out and no-shows, no pay.')}</p>
    <div class="grid-wrap"><table class="board accm"><thead><tr><th>Area</th>${LEVELS.map(([, t]) => `<th class="c">${t}</th>`).join('')}</tr></thead>
    <tbody>${ACC_AREAS.filter(([a]) => a !== 'access').map(([a, t, d]) => `<tr><td>${t}${d ? `<small class="muted" style="display:block">${d}</small>` : ''}</td>${LEVELS.map(([r]) => {
      const v = lv[r + ':' + a] ?? 0;
      return `<td class="c"><span title="${ACC_LV[v]}">${dot(v)}<span class="sr-only">${ACC_LV[v]}</span></span></td>`; }).join('')}</tr>`).join('')}</tbody></table></div>
    <p class="muted lvkey">${dot(2)} Full ${dot(1)} Limited ${dot(0)} <span>No access</span></p>
    <h2>${trText('Acting managers and staff on loan')}</h2>
    <p class="muted" style="margin-top:-8px">${trText('A GM makes an acting manager or lends staff to another restaurant of the group, always with an end date. It ends by itself. Hours worked in another company\'s restaurant are recharged at month end.')}</p>
    ${loans.length ? `<div class="list">${loans.map((l) => `<a class="card item todo" href="#/person?id=${l.person_id}&section=pay"><div class="t"><b>${esc(l.full_name)}</b>
      <span class="muted">${l.role === 'manager' ? trText('Acting manager at {x}').replace('{x}', esc(l.restaurant)) : trText('From {a} to {b}').replace('{a}', esc(l.home)).replace('{b}', esc(l.restaurant))} · ${l.valid_from ? dayLabel(l.valid_from) + ' – ' : ''}${dayLabel(l.valid_until)}</span></div>
      <span class="pill ${l.valid_until < today0 ? '' : 'approved'}">${l.valid_until < today0 ? trText('Ended') : trText('Now')}</span><span class="chev">›</span></a>`).join('')}</div>`
      : `<div class="ok">${trText('Nobody is acting manager or on loan.')}</div>`}
`;
}

// ---- Settings: each Serbian labour-law rule the app checks, switched on or off by group HR (16 Dec 2026)
// Off means the app stops blocking or warning on that rule; the records are still kept. Every change is logged.
const lawOn = (k) => me?.law?.[k] !== false;
const LAW_GROUPS = [
  ['Working time', 'How long people can work.', [
    ['day', 'At most 12 hours on one day', 'The rota warns above 12 hours on one day.', 'Law'],
    ['week', '40-hour week and at most 8 hours overtime a week', 'The rota warns above 48 hours a week.', 'Law'],
    ['contract', 'Warn above the contracted hours (part-time)', 'The rota warns when a part-timer is planned above their contract.', 'Policy'],
    ['rest12', '12 hours rest between two working days', 'The rota warns when a shift starts less than 12 hours after the last.', 'Law'],
    ['rest36', 'Weekly rest of 24 + 12 hours in a row', 'The rota warns when someone has no 36 hours off in a row in the week.', 'Law'],
    ['notice', 'Publish the rota 5 days ahead', 'Warns on a week that starts in under 5 days and is not published.', 'Law'],
    ['max16', 'A shift can be at most 16 hours', 'Stops typing mistakes such as 08:00 to 08:00 the next day.', 'Policy']]],
  ['Young and protected workers', 'Under-18s and protected periods (pregnancy, new parents).', [
    ['u18night', 'Under 18: no work between 22:00 and 06:00', 'Hard stop on the rota, publishing and clock-in.', 'Law'],
    ['u18day', 'Under 18: at most 8 hours a day and 35 a week', 'Hard stop above 8 hours a day, warning above 35 a week.', 'Law'],
    ['protnight', 'Protected period: no night work, no overtime', 'Hard stop on night shifts, warning above 40 hours a week.', 'Law']]],
  ['Starting work', 'What must be in place before someone can be on the rota.', [
    ['croso', 'Contract signed and CROSO registration done', 'New starters cannot go on the rota until both are ticked. HR can allow it with a reason.', 'Law'],
    ['health', 'Health certificate for food handlers', 'Warns when the certificate is missing or expires.', 'Law'],
    ['safety', 'Safety at work training', 'Warns when the training is not recorded.', 'Law'],
    ['fixed', 'Fixed-term contract at most 24 months', 'Warns when a fixed-term contract runs past 24 months.', 'Law']]],
  ['Leave and absence', 'Annual leave, paid leave, sickness.', [
    ['al20', 'At least 20 days annual leave a year', 'A person\'s yearly leave cannot be set below 20 days.', 'Law'],
    ['al15', 'Ask for annual leave 15 days ahead', 'Staff cannot ask for leave that starts sooner; a manager can still record it.', 'Law'],
    ['alcap', 'Cannot take more leave than is left', 'A request over the balance is refused.', 'Policy'],
    ['paid5', 'Paid leave up to 5 working days a year, with a reason', 'Wedding, birth, death in the family (5), blood donation (2 each time).', 'Law'],
    ['sicknote', 'Doctor\'s note (doznaka) within 3 days', 'A sickness shows "no doctor\'s note" until it is ticked.', 'Law'],
    ['sick31', 'From day 31 of sickness the fund pays (RFZO)', 'Payroll splits company-paid and fund-paid days.', 'Law']]],
  ['Pay and deductions', 'What can be taken from pay.', [
    ['third', 'Deductions at most a third of monthly pay', 'Loans and deductions above a third of pay are refused.', 'Law'],
    ['disc20', 'Disciplinary deduction at most 20% for up to 3 months, with a written decision', 'Refused without the decision number and date.', 'Law'],
    ['nofines', 'No fines, only disciplinary deductions', 'A fine cannot be entered.', 'Law'],
    ['loanok', 'Loans paid back from pay only with the person\'s agreement', 'Needs the agreement ticked.', 'Law']]],
  ['Records and sign-off', 'Who confirms what, and when it is frozen.', [
    ['lock', 'Weeks lock themselves on payroll cut-off', 'Locked weeks change only after HR reopens them with a reason.', 'Policy'],
    ['above', 'Only someone ranked above confirms hours, pay and requests', 'Off: a colleague at the same level may decide too, never their own.', 'Policy'],
    ['keep', 'Keep leavers\' records, anonymise only after the legal period', 'Off: the owner can anonymise leavers sooner.', 'Law']]],
];
async function showLawSettings(params, slot) {
  const rows = await q(sb.from('law_switches').select('key, is_on, changed_by, changed_at, why'));
  const by = Object.fromEntries(rows.map((r) => [r.key, r]));
  const who = [...new Set(rows.map((r) => r.changed_by).filter(Boolean))];
  const names = who.length ? await q(sb.from('people').select('id, full_name').in('id', who)).catch(() => []) : [];
  const nm = (id) => names.find((x) => x.id === id)?.full_name || '';
  const canSwitch = !!me?.strong && (me.is_group_hr || me.is_owner);
  const offN = rows.filter((r) => !r.is_on).length;
  slot.innerHTML = `
    <h2>${trText('Serbian labour law')}</h2>
    <p class="muted" style="margin-top:-8px">${trText('Each rule the app checks, for every restaurant. Off means the app stops blocking or warning on that rule; the records are still kept. Every change is logged with who, when and why.')}</p>
    ${offN ? `<div class="notice" role="status">${trText('{n} of {t} rules are switched off.').replace('{n}', offN).replace('{t}', rows.length)}</div>` : `<div class="ok">${trText('All {t} rules are on.').replace('{t}', rows.length)}</div>`}
    ${canSwitch ? '' : `<p class="muted">${trText('Only group HR or an owner can switch a rule.')}</p>`}
    ${LAW_GROUPS.map(([g, d, list]) => `<h3 style="margin-top:24px">${trText(g)}</h3><p class="muted" style="margin:-6px 0 8px">${trText(d)}</p>
      <div class="list">${list.filter(([k]) => by[k]).map(([k, t, what, kind]) => { const r = by[k];
        return `<div class="card item"><div class="t"><b>${trText(t)}</b><span class="muted">${trText(what)} · ${trText(kind)}</span>
          ${r.changed_at ? `<span class="muted" style="font-size:13px">${r.is_on ? trText('Switched on') : trText('Switched off')} ${fullDate(String(r.changed_at).slice(0, 10))}${nm(r.changed_by) ? ` · ${esc(nm(r.changed_by))}` : ''}${r.why ? ` · ${esc(r.why)}` : ''}</span>` : ''}</div>
          <label class="check" style="margin:0"><input type="checkbox" role="switch" data-law="${k}"${r.is_on ? ' checked' : ''}${canSwitch ? '' : ' disabled'} aria-label="${esc(trText(t))}"> <span>${r.is_on ? trText('On') : trText('Off')}</span></label></div>`; }).join('')}</div>`).join('')}
    <p class="muted" style="margin-top:24px">${trText('Pay rates (night 26%, holiday 110%, overtime 26%, seniority 0.4% a year, sick pay 65%) are set in the rule pack, not switched here.')}</p>
    <p class="error" id="law-m" role="alert"></p>
    <h2 style="margin-top:28px">${trText('Religious holidays')}</h2>
    <p class="muted" style="margin-top:-8px">${trText('Paid days off by faith, outside the 5 personal days: one request per holiday. Muslim and Jewish dates follow the moon, so check them each year. Leave both dates empty for a day each person picks, such as the slava.')}</p>
    <div id="rhl" class="list"></div>
    ${canSwitch ? `<details class="card fold"><summary>${trText('Add a holiday')}</summary><form id="f-rhd"><div class="two"><div><label for="rhd-y">${trText('Year')}</label><input id="rhd-y" type="number" min="2025" max="2100" required value="${Number(today().slice(0, 4)) + 1}"></div><div></div></div>
      <div class="two"><div><label for="rhd-en">${trText('Name in English')}</label><input id="rhd-en" maxlength="80" required></div><div><label for="rhd-sr">${trText('Name in Serbian')}</label><input id="rhd-sr" maxlength="80" required></div></div>
      <div class="two"><div><label for="rhd-s">${trText('From')}</label><input id="rhd-s" type="date"></div><div><label for="rhd-e">${trText('To')}</label><input id="rhd-e" type="date"></div></div>
      <p class="error" id="rhd-m" role="alert"></p><div class="row end"><button type="submit" class="primary">${trText('Add')}</button></div></form></details>` : ''}
    <h2 style="margin-top:28px">${trText('Minimum wage')}</h2>
    <p class="muted" style="margin-top:-8px">${trText('Sick pay is never below the minimum wage (ZOR čl. 115). The government decision gives the NET hourly minimum. Ask the payroll provider for its GROSS equivalent and enter that, with the month it starts. A rate already set for a later month stays.')}</p>
    <div id="mw-now" class="muted"></div>
    ${canSwitch ? `<form id="f-mw" class="row" style="gap:8px;align-items:flex-end;flex-wrap:wrap"><div><label for="mw-a">${trText('RSD gross an hour')}</label><input id="mw-a" type="number" min="1" max="5000" step="0.01" required style="max-width:140px"></div>
      <div><label for="mw-m">${trText('From month')}</label><input id="mw-m" type="month" required value="${today().slice(0, 7)}"></div><button type="submit">${trText('Save')}</button></form>
      <p class="error" id="mw-msg" role="alert"></p>` : ''}
    ${me.is_owner ? `<h2 style="margin-top:28px">${trText('Leavers\' data')}</h2>
    <p class="muted" style="margin-top:-8px">${trText('One year after someone leaves, their contact details, photos, ID copies and sign-in are deleted. After 10 years their name goes too. This runs by itself on the 1st of each month.')}</p>
    <div id="lv-due" class="muted">${trText('Loading…')}</div><p class="error" id="lv-m" role="alert"></p>` : ''}`;
  if (me.is_owner) q(sb.rpc('leavers_due')).then((l) => { const el = $('#lv-due'); if (!el) return;
    el.innerHTML = !l?.length ? esc(trText('Nobody is due now.')) : `<div class="list">${l.map((x) => `<div class="card item"><div class="t"><b data-raw>${esc(x.full_name)}</b><span class="muted">${trText('Left')} ${fullDate(x.end_date)} · ${x.step === 'name' ? trText('name and details removed') : trText('contacts, photos and ID copies removed')}${x.files ? ` · ${x.files} ${trText('files')}` : ''}</span></div></div>`).join('')}</div>
      <div class="row" style="margin-top:8px"><button type="button" id="lv-run">${trText('Remove now')}</button></div>`;
    if ($('#lv-run')) $('#lv-run').onclick = async (e) => {
      if (!confirm(trText('Delete this data now? It cannot be undone.'))) return;
      e.target.disabled = true;
      try { await q(sb.rpc('run_leaver_cleanup')); sessionStorage.setItem('flash', trText('Leavers\' data removed.')); render(); }
      catch (err) { $('#lv-m').textContent = plainError(err); e.target.disabled = false; }
    };
  }).catch((err) => { const el = $('#lv-due'); if (el) el.textContent = plainError(err); });
  const drawHolidays = async (again) => {
    const list = (await loadHolidays(again)).filter((h) => h.year >= Number(today().slice(0, 4))), el = $('#rhl');
    if (!el) return;
    el.innerHTML = list.map((h) => `<div class="card item row"><div class="t"><b data-raw>${esc(srLang() ? h.name_sr : h.name_en)}</b><span class="muted">${esc(holidayDates(h))}</span></div>${canSwitch ? `<span class="spacer"></span><button type="button" class="link" data-rhx="${h.id}">${trText('Remove')}</button>` : ''}</div>`).join('') || `<div class="card">${trText('Nothing here yet.')}</div>`;
    el.querySelectorAll('[data-rhx]').forEach((b) => { b.onclick = async () => {
      if (!confirm(trText('Remove this holiday?'))) return;
      b.disabled = true;
      try { await q(sb.from('religious_holidays').delete().eq('id', b.dataset.rhx)); await drawHolidays(true); } catch (err) { fail(err); b.disabled = false; }
    }; });
  };
  drawHolidays(true);
  if ($('#f-rhd')) $('#f-rhd').onsubmit = async (e) => {
    e.preventDefault(); e.submitter.disabled = true; $('#rhd-m').textContent = '';
    try {
      const a = $('#rhd-s').value || null, z = $('#rhd-e').value || a;
      await q(sb.from('religious_holidays').insert({ year: Number($('#rhd-y').value), name_en: $('#rhd-en').value.trim(), name_sr: $('#rhd-sr').value.trim(), first_day: a, last_day: a ? z : null }));
      e.target.reset(); await drawHolidays(true);
    } catch (err) { $('#rhd-m').textContent = trText('Not saved. Check the year and the dates, and that the holiday is not on the list already.'); }
    e.submitter.disabled = false;
  };
  q(sb.rpc('min_wage_now')).then((r) => { const el = $('#mw-now'); if (el) el.textContent = (r?.amount ? `${trText('Now')}: ${rsd(r.amount)} RSD` : trText('Not set yet: the sick-pay floor is off.')) + (r?.later || []).map((x) => ` · ${trText('from')} ${fullDate(x.from)}: ${rsd(x.amount)} RSD`).join(''); }).catch(() => {});
  if ($('#f-mw')) $('#f-mw').onsubmit = async (ev) => {
    ev.preventDefault(); const b = ev.submitter; b.disabled = true; $('#mw-msg').textContent = '';
    try { await q(sb.rpc('set_min_wage', { amount: Number($('#mw-a').value), from_month: `${$('#mw-m').value}-01` })); render(); }
    catch (err) { $('#mw-msg').textContent = plainError(err); b.disabled = false; }
  };
  slot.querySelectorAll('[data-law]').forEach((b) => { b.onchange = () => {
    const k = b.dataset.law, on = b.checked;
    const save = async (why) => { await q(sb.rpc('set_law_switch', { k, v: on, reason: why || null }));
      if (me.law) me.law[k] = on; sessionStorage.setItem('flash', trText(on ? 'Rule switched on.' : 'Rule switched off.')); render(); };
    if (on) { b.disabled = true; save(null).catch((e) => { $('#law-m').textContent = plainError(e); b.checked = !on; b.disabled = false; }); }
    else { b.checked = true; askReason(trText('Switch this rule off'), trText('Why is it switched off? (e.g. the lawyer\'s advice)'), save); }
  }; });
}

// ---- Package X: system check, and the settings only the owners can fill
const canSystem = () => !!me?.strong && (isOwner() || !!me.is_ceo || !!me.is_group_hr);
const HEALTH_NAME = { push: 'Messages to phones', jobs: 'Automatic jobs', db_size: 'Database space', notifications: 'Unread notifications', closes: 'End-of-day closes', file_queue: 'Files waiting for deletion', migrations: 'Database version' };
async function showHealth() {
  if (!canSystem()) return noAccessPage('This page is for owners, the CEO and group HR.');
  view.className = 'narrowpage';
  const rows = (await q(sb.rpc('health_report'))) || [];
  const bad = rows.filter((c) => c.ok === false).length;
  view.innerHTML = `<p class="eyebrow">${trText('Settings')}</p><h1>${trText('System check')}</h1>
    <p class="muted">${trText('Checked at')} <span data-raw>${belgradeTime(new Date().toISOString()).slice(11, 16)}</span></p>
    ${bad ? `<div class="notice" role="status">${trText('Problems found: {n}').replace('{n}', bad)}</div>` : `<div class="ok">${trText('No problems found.')}</div>`}
    <div class="list">${rows.map((c) => `<div class="card item"><div class="t"><b>${trText(HEALTH_NAME[c.check] || c.check)}</b><span class="muted" data-raw>${esc(srLang() ? c.detail_sr : c.detail_en)}</span></div>
      <span class="pill ${c.ok === false ? 'declined' : c.ok ? 'approved' : 'pending'}">${trText(c.ok === false ? 'Problem' : c.ok ? 'OK' : 'Info')}</span></div>`).join('')}</div>`;
}
const COMPANY_FIELD = { pib: 'PIB', mb: 'MB', signatory: 'Who signs', court: 'Court city' };
// key: [what, why it matters, where to fix]
const SETUP_ITEMS = {
  company: ['Company details', 'Contracts, letters and payroll files need them.', () => '#/settings?g=companies'],
  min_wage: ['Minimum wage', 'Without it payroll cannot check pay against the legal minimum.', () => '#/settings?g=law'],
  critical_items_confirmed: ['Bottega to confirm the critical items (16-21 marked as a guess)', 'One No on a critical item fails the whole audit.', () => '#/audits'],
  privacy_text_checked: ['Privacy notice wording checked by Tamara', 'Staff confirm this text, so it must be right.', () => '#/privacy'],
  pro_plan_confirmed: ['Upgrade the database plan to Pro to switch on daily backups', 'Needed before real staff data.', null],
  staging_confirmed: ['A staging copy of the app', 'Changes are tried there first, never on real data.', null],
  storage_job_confirmed: ['File deletion job (Storage API)', 'Deleted photos and documents wait in a list until this job removes them from storage.', null],
  sifra: ['Payroll number (šifra) for everyone', 'Payroll cannot close while one is missing.', (r) => `#/people?r=${r.ref_id}&nosifra=1`],
  float: ['Standard float', 'End of day checks the cash against it.', (r) => `#/settings?r=${r.ref_id}`],
  location: ['Clock-in location', 'Staff can only clock in at the restaurant.', (r) => `#/settings?r=${r.ref_id}`],
};
const SETUP_MANUAL = ['critical_items_confirmed', 'privacy_text_checked', 'pro_plan_confirmed', 'staging_confirmed', 'storage_job_confirmed'];
async function showSetupSettings(params, slot) {
  const rows = ((await q(sb.rpc('setup_report'))) || []).filter((r) => SETUP_ITEMS[r.key]);
  const done = rows.filter((r) => r.done).length;
  slot.innerHTML = `
    <p class="lead">${trText('{n} of {t} done').replace('{n}', done).replace('{t}', rows.length)}</p>
    <div class="list">${rows.map((r) => { const [what, why, link] = SETUP_ITEMS[r.key];
      const extra = r.done ? (r.by_name ? `<span class="muted" style="font-size:13px"><span data-raw>${esc(r.by_name)}</span> · ${fullDate(belgradeTime(r.at).slice(0, 10))}</span>` : '')
        : r.key === 'company' ? `<span class="muted" style="font-size:13px">${trText('Missing')}: ${(r.missing || []).map((m) => trText(COMPANY_FIELD[m] || m)).join(', ')}</span>`
        : r.key === 'sifra' ? `<span class="muted" style="font-size:13px">${trText('People without a šifra: {n}').replace('{n}', r.n)}</span>` : '';
      return `<div class="card item"><div class="t"><b>${trText(what)}${r.name ? `: <span data-raw>${esc(r.name)}</span>` : ''}</b><span class="muted">${trText(why)}</span>${extra}</div>
        <span class="pill ${r.done ? 'approved' : 'pending'}">${trText(r.done ? 'Done' : 'Missing')}</span>
        ${link ? `<a class="link" href="${link(r)}">${trText('Open')}</a>` : ''}
        ${isOwner() && SETUP_MANUAL.includes(r.key) ? `<button type="button"${r.done ? ' class="link"' : ''} data-flag="${r.key}" data-done="${r.done ? '' : '1'}">${trText(r.done ? 'Undo' : 'Mark done')}</button>` : ''}</div>`; }).join('')}</div>
    <p class="error" id="su-m" role="alert"></p>`;
  slot.querySelectorAll('[data-flag]').forEach((b) => { b.onclick = async () => {
    b.disabled = true;
    try { await q(sb.rpc('set_setup_flag', { key: b.dataset.flag, done: !!b.dataset.done })); render(); }
    catch (e) { $('#su-m').textContent = plainError(e); b.disabled = false; }
  }; });
}

// ---- Contracts and checks: what HR must act on, soonest first
async function showHrChecks(params) {
  if (!hrGuard()) return;
  const pick = hrPick(params);
  const within = ['30', '60', '90', 'all'].includes(params.get('w')) ? params.get('w') : '60';
  const until = within === 'all' ? '9999-12-31' : addDays(today(), Number(within));
  const ids = pick.chosen.map((r) => r.id);
  const people = await allRows(() => sb.from('people').select('id, restaurant_id, full_name, department_id, job_title, start_date, end_date, contract_type, contract_end, probation_end, date_of_birth')
    .in('restaurant_id', ids).or(`end_date.is.null,end_date.gte.${addDays(today(), -60)}`).order('full_name'));
  const pids = people.map((p) => p.id);
  const [checks, rates] = await Promise.all([
    inChunks(pids, (c) => sb.from('person_checks').select('person_id, item, done_on, expires_on').in('person_id', c)).catch(() => []),
    inChunks(pids, (c) => sb.from('pay_rates').select('person_id').in('person_id', c)).catch(() => []),
  ]);
  const hasRate = new Set(rates.map((r) => r.person_id));
  const t = today();
  const rows = [];
  const add = (p, group, what, due, list = null) => rows.push({ p, group, what: list ? `Missing: ${list.join(', ')}` : what, list, due, days: due ? Math.round((parseYmd(due) - parseYmd(t)) / 864e5) : null });
  for (const p of people) {
    const current = !p.end_date || p.end_date >= t;
    const ck = (k) => checks.find((c) => c.person_id === p.id && c.item === k);
    if (current && p.contract_end && p.contract_end <= until) add(p, 'Contracts', p.contract_end < t ? 'Fixed-term contract has ended, still on the team' : 'Fixed-term contract ends', p.contract_end);
    if (current && p.probation_end && p.probation_end >= addDays(t, -7) && p.probation_end <= until) add(p, 'Contracts', 'Probation ends', p.probation_end);
    // Certificates and permits (HR phase 2): expired ones stay on the list until renewed.
    for (const [k, name, ahead] of [['health_check', 'Health certificate', 0], ['hygiene_minimum', 'Hygiene minimum', 0], ['work_permit', 'Work permit', 30]]) {
      const c = ck(k);
      if (!current || !c?.expires_on || (k !== 'work_permit' && !lawOn('health'))) continue;
      if (c.expires_on <= (until === '9999-12-31' ? until : addDays(until, ahead))) add(p, 'Certificates and permits', `${name} ${c.expires_on < t ? 'has expired' : 'expires'}`, c.expires_on);
    }
    const newish = current && (!p.start_date || p.start_date >= addDays(t, -90));
    if (current && lawOn('fixed') && p.contract_type === 'fixed_term' && p.start_date && p.contract_end && p.contract_end > plusMonths(p.start_date, 24)) add(p, 'Contracts', 'Fixed-term contract over 24 months', p.contract_end);
    if (current && isMinor(p.date_of_birth)) { const miss = CHECKS.minor.filter(([k]) => !ck(k)?.done_on).map(([, l]) => l);
      if (miss.length) add(p, 'Starters', '', p.start_date, miss); }
    if (newish) { const miss = CHECKS.start.filter(([k]) => !ck(k)?.done_on).map(([, l]) => l);
      if (miss.length) add(p, 'Starters', '', p.start_date, miss); }
    if (p.end_date && p.end_date <= until) { const miss = CHECKS.leave.filter(([k]) => !ck(k)?.done_on).map(([, l]) => l);
      if (miss.length) add(p, 'Leavers', '', p.end_date, miss); }
    if (current) { const gaps = [!p.start_date && 'Start date', !p.contract_type && 'Contract', !hasRate.has(p.id) && 'Pay rate', !p.date_of_birth && 'Date of birth', !p.job_title && 'Position'].filter(Boolean);
      if (gaps.length) add(p, 'Missing details', '', null, gaps); }
  }
  const groups = ['Contracts', 'Certificates and permits', 'Starters', 'Leavers', 'Missing details'];
  rows.sort((a, b) => (a.due || '9999').localeCompare(b.due || '9999') || a.p.full_name.localeCompare(b.p.full_name));
  const when = (r) => r.due == null ? '' : r.days === 0 ? 'Today' : r.days > 0 ? `In ${r.days} days` : `${-r.days} days ago`;
  view.innerHTML = `${hrHead('Contracts and checks', '/hr/checks', pick)}<p class="subtabs"><a href="#/people?r=${encodeURIComponent(pick.rsel || '')}">‹ ${trText('All people')}</a></p>
    ${hrFilters('/hr/checks', pick, null, { periods: false })}
    <div class="seg" role="group" aria-label="Looking ahead">${[['30', 'Next 30 days'], ['60', 'Next 60 days'], ['90', 'Next 90 days'], ['all', 'Everything']].map(([k, l]) => `<button type="button" data-w="${k}" class="${within === k ? 'on' : ''}" aria-pressed="${within === k}">${l}</button>`).join('')}</div>
    <div class="kpis" style="margin-top:20px">${groups.map((g) => `<div class="kpi"><span class="k">${g}</span><span class="v">${rows.filter((r) => r.group === g).length}</span></div>`).join('')}</div>
    ${rows.length ? groups.map((g) => { const rs = rows.filter((r) => r.group === g); return rs.length ? `<h2>${g} <span class="muted" style="font-weight:300">${rs.length}</span></h2>
      <div class="grid-wrap"><table class="board"><thead><tr><th>Name</th>${pick.rsel === 'all' ? '<th>Restaurant</th>' : ''}<th>What</th><th>Date</th><th>When</th></tr></thead><tbody>
      ${rs.map((r) => `<tr><td><a href="#/person?id=${r.p.id}&section=${r.group === 'Contracts' ? 'contract' : 'checks'}" data-raw>${esc(r.p.full_name)}</a></td>${pick.rsel === 'all' ? `<td>${esc(pick.rn(r.p.restaurant_id))}</td>` : ''}<td class="wrap">${r.list ? `Missing: ${r.list.map((x) => `<span>${esc(x)}</span>`).join(', ')}` : esc(r.what)}</td>
        <td>${fullDate(r.due)}</td><td class="${r.days != null && r.days < 0 ? 'bad' : r.days != null && r.days <= 14 ? 'warn' : ''}">${when(r)}</td></tr>`).join('')}</tbody></table></div>` : ''; }).join('')
    : '<div class="card"><p style="margin:0">Nothing to do in this window.</p></div>'}
    <div class="row noprint" style="margin-top:20px"><button id="hc-csv">Download this list (CSV)</button><button id="hc-print">${trText('Print the valid-until list')}</button></div>`;
  bindHrFilters('/hr/checks', pick, hrPeriod(params), `&w=${within}`);
  view.querySelectorAll('[data-w]').forEach((b) => { b.onclick = () => go(`#/hr/checks?r=${encodeURIComponent(pick.rsel)}&w=${b.dataset.w}`); });
  $('#hc-print').onclick = () => window.print();
  $('#hc-csv').onclick = () => downloadCsv(`hr-checks-${today()}.csv`, ['Group', 'Restaurant', 'Name', 'Position', 'What', 'Date'],
    rows.map((r) => [r.group, pick.rn(r.p.restaurant_id), r.p.full_name, r.p.job_title, r.what, r.due]));
}

// ---- Leave and absence over a period
async function showHrLeave(params) {
  if (!hrGuard()) return;
  const pick = hrPick(params), per = hrPeriod(params);
  const st = ['all', 'pending', 'approved', 'declined'].includes(params.get('s')) ? params.get('s') : 'all';
  const ids = pick.chosen.map((r) => r.id);
  const [people, reqs, holOf] = await Promise.all([
    allRows(() => sb.from('people').select('id, restaurant_id, full_name, department_id, job_title, start_date, end_date, annual_leave_days, work_days').in('restaurant_id', ids)
      .or(`end_date.is.null,end_date.gte.${per.from}`).order('full_name')),
    allRows(() => sb.from('requests').select('id, restaurant_id, person_id, kind, start_date, end_date, status, note, created_at').in('restaurant_id', ids)
      .neq('kind', 'swap').lte('start_date', per.to).gte('end_date', per.from).order('start_date')).then(withHealth),
    holidaysFor(pick.chosen, per.from, per.to),
  ]);
  const KINDS = ['annual_leave', 'paid_leave', 'sick', 'unpaid_leave', 'maternity', 'day_off'];
  const tally = {};
  for (const r of reqs.filter((x) => x.status === 'approved')) {
    const n = r.kind === 'day_off' ? Math.round((parseYmd(r.end_date < per.to ? r.end_date : per.to) - parseYmd(r.start_date > per.from ? r.start_date : per.from)) / 864e5) + 1
      : workDays(r.start_date, r.end_date, per.from, per.to, holOf(r.restaurant_id), people.find((p) => p.id === r.person_id)?.work_days, r.kind === 'annual_leave');
    tally[r.person_id] ??= {}; tally[r.person_id][r.kind] = (tally[r.person_id][r.kind] || 0) + n;
  }
  const pending = {}; reqs.filter((x) => x.status === 'pending').forEach((x) => { pending[x.person_id] = (pending[x.person_id] || 0) + 1; });
  const shown = people.filter((p) => tally[p.id] || pending[p.id]);
  const nameOf = (id) => people.find((p) => p.id === id)?.full_name || '';
  const list = reqs.filter((x) => st === 'all' || x.status === st);
  const tot = (k) => shown.reduce((a, p) => a + (tally[p.id]?.[k] || 0), 0);
  const yr = Number(per.to.slice(0, 4));
  view.innerHTML = `${hrHead('Leave and absence', '/hr/leave', pick)}
    ${hrFilters('/hr/leave', pick, per)}
    <div class="kpis">${[['Annual leave days', tot('annual_leave')], ['Paid leave days', tot('paid_leave')], ['Sick days', tot('sick')], ['Unpaid or maternity days', tot('unpaid_leave') + tot('maternity')], ['Waiting for an answer', reqs.filter((x) => x.status === 'pending').length]]
      .map(([k, v]) => `<div class="kpi"><span class="k">${k}</span><span class="v">${v}</span></div>`).join('')}</div>
    <p class="muted" style="font-size:13px">Approved days in this period. Leave, paid leave, sickness and unpaid days are each person's working days (no public holidays; a week of annual leave is 5 days), the way payroll counts them; days off are calendar days.</p>
    <h2>By person <span class="muted" style="font-weight:300">${shown.length}</span></h2>
    ${shown.length ? `<div class="grid-wrap"><table class="board"><thead><tr><th>Name</th>${pick.rsel === 'all' ? '<th>Restaurant</th>' : ''}<th class="n">Leave</th><th class="n">Paid leave</th><th class="n">Sick</th><th class="n">Unpaid</th><th class="n">Maternity</th><th class="n">Days off</th><th class="n">Waiting</th><th class="n">Leave left ${yr}</th></tr></thead><tbody>
      ${shown.map((p) => { const t = tally[p.id] || {}; return `<tr data-pid="${p.id}"><td><a href="#/person?id=${p.id}" data-raw>${esc(p.full_name)}</a></td>${pick.rsel === 'all' ? `<td>${esc(pick.rn(p.restaurant_id))}</td>` : ''}
        ${KINDS.map((k) => `<td class="n">${t[k] || ''}</td>`).join('')}<td class="n ${pending[p.id] ? 'warn' : ''}">${pending[p.id] || ''}</td><td class="n left">…</td></tr>`; }).join('')}</tbody></table></div>`
      : '<div class="card"><p style="margin:0">No approved leave, sickness or days off in this period.</p></div>'}
    <h2>Requests in this period <span class="muted" style="font-weight:300">${list.length}</span></h2>
    <div class="seg" role="group" aria-label="Status">${[['all', 'All'], ['pending', 'Waiting'], ['approved', 'Approved'], ['declined', 'Declined']].map(([k, l]) => `<button type="button" data-s="${k}" class="${st === k ? 'on' : ''}" aria-pressed="${st === k}">${l}</button>`).join('')}</div>
    ${list.length ? `<div class="grid-wrap" style="margin-top:12px"><table class="board"><thead><tr><th>Name</th><th>Type</th><th>From</th><th>To</th><th>Status</th><th>Note</th><th></th></tr></thead><tbody>
      ${list.map((r) => `<tr><td data-raw><a href="#/person?id=${r.person_id}">${esc(nameOf(r.person_id))}</a></td><td>${REQ_LABEL[r.kind] || esc(r.kind)}${r.kind === 'sick' && lawOn('sicknote') && r.doctor_note != null ? (r.doctor_note ? ' · note in' : r.note_waiting ? ` · <span class="warn">${trText('note to check')}</span>` : ' · <span class="warn">no doctor\'s note</span>') : ''}</td>
        <td>${fullDate(r.start_date)}</td><td>${fullDate(r.end_date)}</td><td><span class="pill ${r.status}">${({ pending: 'Waiting', approved: 'Approved', declined: 'Declined', cancelled: 'Cancelled' })[r.status] || esc(r.status)}</span></td><td class="wrap" data-raw>${esc(r.note || '')}</td>
        <td>${r.status === 'approved' && r.kind !== 'swap' && (r.kind !== 'maternity' || me.is_group_hr) && canCorrectAt(r.restaurant_id) ? `<button class="link" data-fix="${r.id}">${trText('Correct')}</button>` : r.status === 'pending' && r.kind !== 'swap' && me.strong && (me.is_group_hr || isOwner()) ? `<a href="#/person?id=${r.person_id}&section=leave">${trText('Approve late')}</a>` : ''}</td></tr>`).join('')}</tbody></table></div>`
      : '<p class="muted">None.</p>'}
    <div class="row" style="margin-top:20px"><button id="hl-csv1">Download totals by person (CSV)</button><button id="hl-csv2">Download requests (CSV)</button>
      ${reqs.some((x) => x.status === 'pending' && isManagerOf(x.restaurant_id)) ? '<a class="btn" href="#/requests">Answer waiting requests</a>' : ''}</div>`;
  bindHrFilters('/hr/leave', pick, per, `&s=${st}`);
  view.querySelectorAll('[data-fix]').forEach((b) => { b.onclick = () => { const r = list.find((x) => x.id === b.dataset.fix); if (r) correctSheet(r, nameOf(r.person_id)); }; });
  view.querySelectorAll('[data-s]').forEach((b) => { b.onclick = () => go(`#/hr/leave?r=${encodeURIComponent(pick.rsel)}&p=${per.p}${per.p === 'c' ? `&f=${per.from}&t=${per.to}` : ''}&s=${b.dataset.s}`); });
  const left = {};
  $('#hl-csv1').onclick = () => downloadCsv(`leave-${per.from}-${per.to}.csv`, ['Restaurant', 'Name', 'Position', 'Annual leave days', 'Paid leave days', 'Sick days', 'Unpaid days', 'Maternity days', 'Days off', 'Requests waiting', `Leave left ${yr}`],
    shown.map((p) => { const t = tally[p.id] || {}; return [pick.rn(p.restaurant_id), p.full_name, p.job_title, ...KINDS.map((k) => t[k] || 0), pending[p.id] || 0, left[p.id] ?? '']; }));
  $('#hl-csv2').onclick = () => downloadCsv(`leave-requests-${per.from}-${per.to}.csv`, ['Restaurant', 'Name', 'Type', 'From', 'To', 'Status', 'Doctor\'s note', 'Note', 'Asked on'],
    list.map((r) => [pick.rn(r.restaurant_id), nameOf(r.person_id), REQ_LABEL[r.kind] || r.kind, r.start_date, r.end_date, r.status, r.kind === 'sick' && r.doctor_note != null ? (r.doctor_note ? 'Yes' : 'No') : '', r.note, (r.created_at || '').slice(0, 10)]));
  // Leave left fills in after the page shows: one question for up to 500 people at a time.
  const fill = async () => {
    let failed = false;
    for (let i = 0; i < shown.length; i += 500) {
      const part = shown.slice(i, i + 500);
      let got = {}; try { got = await leaveLeftMany(part.map((p) => p.id), yr); } catch (err) { console.error(err); failed = true; }
      if (!view.isConnected || !view.querySelector('#hl-csv1')) return;
      part.forEach((p) => { const v = got[p.id]; left[p.id] = v == null || Number.isNaN(Number(v)) ? null : Number(v);
        const cell = view.querySelector(`tr[data-pid="${p.id}"] .left`); if (cell) cell.textContent = left[p.id] == null ? '–' : n2(left[p.id]); });
    }
    $('#hl-lefterr')?.remove();
    if (!failed) return;
    $('#hl-csv1').insertAdjacentHTML('afterend', `<div class="notice warn" id="hl-lefterr" role="alert">${esc(trText('Leave left could not load. It took too long or the connection dropped.'))} <button type="button" class="link" id="hl-retry">${esc(trText('Try again'))}</button></div>`);
    $('#hl-retry').onclick = (e) => { e.target.disabled = true; fill(); };
  };
  await fill();
}

// ---- Pay items: advances, loans, deductions and bonuses by date
async function showHrPay(params) {
  if (!hrGuard()) return;
  const pick = hrPick(params), per = hrPeriod(params);
  const st = ['all', 'pending', 'approved', 'rejected'].includes(params.get('s')) ? params.get('s') : 'all';
  const ids = pick.chosen.map((r) => r.id);
  const items = await allRows(() => sb.from('pay_changes').select('id, restaurant_id, person_id, kind, amount, monthly_installment, effective_date, note, status, requested_by, decided_by, decision_ref, consent, created_at')
    .in('restaurant_id', ids).neq('kind', 'rate_change').gte('effective_date', per.from).lte('effective_date', per.to).order('effective_date', { ascending: false }));
  const pids = [...new Set(items.flatMap((i) => [i.person_id, i.requested_by, i.decided_by]).filter(Boolean))];
  const names = await inChunks(pids, (c) => sb.from('people').select('id, full_name').in('id', c)).catch(() => []);
  const nameOf = (id) => names.find((p) => p.id === id)?.full_name || '';
  const list = items.filter((i) => st === 'all' || i.status === st);
  const kinds = [...new Set(items.map((i) => i.kind))];
  const groupHr = !!me.is_group_hr || isOwner();
  const canDecide = (i) => i.status === 'pending' && groupHr && i.person_id !== me.person_id && i.requested_by !== me.person_id;
  // Pay rates asked for by a GM wait here for group HR (decision 3).
  const rates = await q(sb.from('pay_rates').select('id, restaurant_id, person_id, effective_from, hourly_rate, monthly_gross, set_by, set_at').in('restaurant_id', ids).eq('status', 'pending').order('set_at')).catch(() => []);
  const rnames = rates.length ? await inChunks([...new Set(rates.flatMap((r) => [r.person_id, r.set_by]).filter(Boolean))], (c) => sb.from('people').select('id, full_name').in('id', c)).catch(() => []) : [];
  const rname = (id) => rnames.find((x) => x.id === id)?.full_name || nameOf(id);
  view.innerHTML = `${hrHead('Payroll', '/hr/pay', pick)}
    ${hrFilters('/hr/pay', pick, per)}
    <div class="kpis">${kinds.length ? kinds.map((k) => { const a = items.filter((i) => i.kind === k && i.status === 'approved');
      return `<div class="kpi"><span class="k">${PAY_KIND[k] || esc(k)}</span><span class="v">${rsd(sum(a, 'amount'))}</span><span class="d">${a.length} approved, RSD</span></div>`; }).join('')
      : '<div class="kpi"><span class="k">Pay items</span><span class="v">0</span></div>'}
      <div class="kpi"><span class="k">Waiting for approval</span><span class="v">${items.filter((i) => i.status === 'pending').length}</span></div></div>
    <div class="seg" role="group" aria-label="Status">${[['all', 'All'], ['pending', 'Waiting'], ['approved', 'Approved'], ['rejected', 'Declined']].map(([k, l]) => `<button type="button" data-s="${k}" class="${st === k ? 'on' : ''}" aria-pressed="${st === k}">${l}</button>`).join('')}</div>
    ${list.length ? `<div class="grid-wrap" style="margin-top:12px"><table class="board"><thead><tr><th>Date</th><th>Name</th>${pick.rsel === 'all' ? '<th>Restaurant</th>' : ''}<th>Type</th><th class="n">Amount, RSD</th><th class="n">Per month</th><th>Status</th><th>Asked by</th><th>Note</th><th></th></tr></thead><tbody>
      ${list.map((i) => `<tr><td>${fullDate(i.effective_date)}</td><td><a href="#/person?id=${i.person_id}&section=pay" data-raw>${esc(nameOf(i.person_id))}</a></td>${pick.rsel === 'all' ? `<td>${esc(pick.rn(i.restaurant_id))}</td>` : ''}
        <td>${PAY_KIND[i.kind] || esc(i.kind)}${i.decision_ref ? ` <span class="muted">${esc(i.decision_ref)}</span>` : ''}</td><td class="n">${rsd(i.amount)}</td><td class="n">${i.monthly_installment ? rsd(i.monthly_installment) : ''}</td>
        <td><span class="pill ${i.status === 'rejected' ? 'declined' : i.status}">${({ pending: 'Waiting', approved: 'Approved', rejected: 'Declined' })[i.status] || esc(i.status)}</span></td><td data-raw>${esc(nameOf(i.requested_by))}</td><td class="wrap" data-raw>${esc(i.note || '')}</td>
        <td>${canDecide(i) ? `<button class="small" data-ok="${i.id}">Approve</button> <button class="small" data-no="${i.id}">Decline</button>` : i.status === 'pending' ? '<span class="muted">Group HR approves</span>' : ''}</td></tr>`).join('')}</tbody></table></div>`
      : '<div class="card" style="margin-top:12px"><p style="margin:0">No pay items in this period. Add them on the person\'s page.</p></div>'}
    ${rates.length ? `<h2 style="margin-top:28px">${trText('Pay rates waiting for a second approval')}</h2><div class="list">${rates.map((r) => `<div class="card item"><div class="t">
      <b><a href="#/person?id=${r.person_id}&section=pay" data-raw>${esc(rname(r.person_id))}</a>: ${r.monthly_gross ? rsd(r.monthly_gross) + ' RSD a month' : rsd(r.hourly_rate) + ' RSD an hour'}</b>
      <span class="muted">${trText('From {d}.').replace('{d}', dayLabel(r.effective_from))} <span data-raw>${esc(trText('Asked by {x}').replace('{x}', rname(r.set_by) || trText('a manager')))}</span>${pick.rsel === 'all' ? ' · ' + esc(pick.rn(r.restaurant_id)) : ''}</span></div>
      ${groupHr && r.set_by !== me.person_id && r.person_id !== me.person_id ? `<button data-rno="${r.id}">Turn down</button><button class="primary" data-rok="${r.id}">Approve</button>` : r.set_by === me.person_id ? `<span class="pill pending">${trText('Another person approves')}</span>` : '<span class="pill pending">Waiting</span>'}</div>`).join('')}</div>` : ''}
    <p class="error" id="hp-m" role="alert"></p>
    <div class="row" style="margin-top:20px"><button id="hp-csv">Download pay items (CSV)</button></div>`;
  bindHrFilters('/hr/pay', pick, per, `&s=${st}`);
  view.querySelectorAll('[data-s]').forEach((b) => { b.onclick = () => go(`#/hr/pay?r=${encodeURIComponent(pick.rsel)}&p=${per.p}${per.p === 'c' ? `&f=${per.from}&t=${per.to}` : ''}&s=${b.dataset.s}`); });
  const decide = async (b, id, status) => {
    b.disabled = true; $('#hp-m').textContent = '';
    try {
      const done = await q(sb.from('pay_changes').update({ status, decided_by: me.person_id }).eq('id', id).eq('status', 'pending').select('id'));
      sessionStorage.setItem('flash', done.length ? (status === 'approved' ? 'Pay item approved.' : 'Pay item declined.') : 'Someone already answered this one.'); render();
    } catch (err) { $('#hp-m').textContent = plainError(err); b.disabled = false; }
  };
  view.querySelectorAll('[data-ok]').forEach((b) => { b.onclick = () => decide(b, b.dataset.ok, 'approved'); });
  view.querySelectorAll('[data-no]').forEach((b) => { b.onclick = () => decide(b, b.dataset.no, 'rejected'); });
  const decideRate = async (b, id, status) => {
    b.disabled = true; $('#hp-m').textContent = '';
    try {
      const rate = rates.find((x) => x.id === id);
      if (status === 'approved' && rate && !(await okMinimum(rate.person_id, rate.effective_from, rate.hourly_rate, rate.monthly_gross))) { b.disabled = false; return; }
      const done = await q(sb.from('pay_rates').update({ status }).eq('id', id).eq('status', 'pending').select('id'));
      sessionStorage.setItem('flash', done.length ? (status === 'approved' ? 'Rate approved.' : 'Rate turned down.') : 'Someone already answered this one.'); render();
    } catch (err) { $('#hp-m').textContent = plainError(err); b.disabled = false; }
  };
  view.querySelectorAll('[data-rok]').forEach((b) => { b.onclick = () => decideRate(b, b.dataset.rok, 'approved'); });
  view.querySelectorAll('[data-rno]').forEach((b) => { b.onclick = () => decideRate(b, b.dataset.rno, 'rejected'); });
  $('#hp-csv').onclick = () => downloadCsv(`pay-items-${per.from}-${per.to}.csv`, ['Restaurant', 'Name', 'Type', 'Date', 'Amount', 'Per month', 'Status', 'Decision number', 'Consent', 'Asked by', 'Approved or declined by', 'Note'],
    list.map((i) => [pick.rn(i.restaurant_id), nameOf(i.person_id), PAY_KIND[i.kind] || i.kind, i.effective_date, Number(i.amount), i.monthly_installment == null ? '' : Number(i.monthly_installment), ({ pending: 'Waiting', approved: 'Approved', rejected: 'Declined' })[i.status] || i.status,
      i.decision_ref, i.consent ? 'Yes' : '', nameOf(i.requested_by), nameOf(i.decided_by), i.note]));
}

// How much of a pay item falls in a month: bonuses once, the rest spread by the monthly amount from its first month.
// Money added to pay, paid once in the month it is dated (fresh board D: severance, unused leave and allowances apart).
const PLUS_KINDS = ['bonus', 'settlement', 'severance', 'unused_leave', 'allowance'];
function itemInMonth(i, m0) {
  const k = (parseYmd(m0).getFullYear() - parseYmd(i.effective_date).getFullYear()) * 12 + parseYmd(m0).getMonth() - parseYmd(i.effective_date).getMonth();
  const amt = Number(i.amount) || 0, per = Number(i.monthly_installment) || 0;
  if (k < 0) return 0;
  if (PLUS_KINDS.includes(i.kind) || !per || per >= amt) return k === 0 ? amt : 0;
  return Math.max(0, Math.min(per, amt - k * per));
}
// A person moved within the month has a row in each restaurant: a pay item goes on one of them only, the restaurant where it
// was entered when they have a row there, otherwise the one they are home in at the end.
function itemOnRow(item, homes, rid) {
  if (!homes || (homes.restaurants || []).length < 2) return true;
  return (homes.restaurants.includes(item.restaurant_id) ? item.restaurant_id : homes.home) === rid;
}
// What is left of an advance or loan after this month's part.
function owedAfter(i, m0) {
  if (i.kind !== 'advance' && i.kind !== 'loan') return 0;
  const k = (parseYmd(m0).getFullYear() - parseYmd(i.effective_date).getFullYear()) * 12 + parseYmd(m0).getMonth() - parseYmd(i.effective_date).getMonth();
  const amt = Number(i.amount) || 0, per = Number(i.monthly_installment) || 0;
  if (k < 0 || !per || per >= amt) return 0;
  return Math.max(0, amt - (k + 1) * per);
}
// The reason a sick day is paid as it is, in the words the accountant uses.
const SICK_CODE = { illness: 'Sickness up to 30 days', work_injury: 'Injury at work', fund: 'Sickness from day 31, paid by RFZO', pregnancy: 'Pregnancy maintenance',
  donation: 'Blood, tissue or organ donation', care: 'Care of a family member (check: RFZO from day 1)', restricted: 'Kind kept by group HR' };
async function payrollRows(restaurants, m0) {
  const m1 = monthEnd(m0);
  // Loans and advances are read until they are paid off (no 3-year window).
  const [items, closes, ...per] = await Promise.all([
    allRows(() => sb.from('pay_changes').select('person_id, restaurant_id, kind, amount, monthly_installment, effective_date, decided_at, allowance_type').in('restaurant_id', (me.restaurants || []).map((r) => r.id))
      .eq('status', 'approved').neq('kind', 'rate_change').lte('effective_date', m1).order('id')),
    // No silent fallback: a file without its bonuses or deductions must not go out.
    q(sb.from('payroll_closes').select('restaurant_id, closed_at').eq('month', m0)),
    ...restaurants.map((r) => Promise.all([q(sb.rpc('payroll_month', { rid: r.id, month: m0 })), q(sb.rpc('payroll_extras', { rid: r.id, p_month: m0 })),
      // fresh board P: one line per rate period; decision 7: sick spells without a doctor's note
      q(sb.rpc('payroll_rate_periods', { rid: r.id, p_month: m0 })).catch(() => []), q(sb.rpc('sick_notes_missing', { rid: r.id, p_month: m0 })).catch(() => []),
      q(sb.rpc('payroll_sick_spells', { rid: r.id, p_month: m0 }))])
      .then(([rows, ex, pp, sn, sp]) => (rows || []).map((x) => ({ ...(ex || []).find((e) => e.person_id === x.person_id), ...x, restaurant_id: r.id,
        spells: (sp || []).filter((z) => z.person_id === x.person_id),
        periods: (pp || []).filter((z) => z.person_id === x.person_id), notes_missing: Number((sn || []).find((z) => z.person_id === x.person_id)?.spells) || 0 })))),
  ]);
  // A closed month goes out as it was closed: šifra, maternity days and pay items saved with it (fresh board J).
  const frozen = {};
  await Promise.all(restaurants.filter((r) => closes.some((c) => c.restaurant_id === r.id))
    .map((r) => q(sb.rpc('payroll_frozen', { rid: r.id, p_month: m0 })).then((f) => { if (f) frozen[r.id] = f; })));
  const ids = [...new Set(per.flat().map((x) => x.person_id))];
  const nos = await inChunks(ids, (c) => sb.from('people').select('id, payroll_no').in('id', c).order('id'));
  // Maternity is a different code and benefit from unpaid leave: calendar days in the month and the birth date (round 12).
  const mat = ids.length ? await inChunks(ids, (c) => sb.from('requests').select('person_id, restaurant_id, start_date, end_date, child_birth_date').in('person_id', c)
    .eq('kind', 'maternity').eq('status', 'approved').lte('start_date', m1).gte('end_date', m0).order('id')).catch(() => []) : [];
  const calDays = (a, b) => Math.round((parseYmd(b) - parseYmd(a)) / 86400000) + 1;
  // No silent fallback: without this a moved person's bonus would be paid twice.
  const homes = {};
  if (ids.length) (await rpcAll('payroll_homes', { p_month: m0, p_people: ids }, 'person_id')).forEach((h) => { homes[h.person_id] = h; });
  return per.flat().map((x) => {
    const fz = frozen[x.restaurant_id], fp = fz && (fz.people || []).find((p) => p.id === x.person_id);
    if (fz) {
      x.payroll_no = fp?.payroll_no || null; x.maternity_days = Number(fp?.maternity_days) || 0; x.child_birth_date = fp?.child_birth_date || '';
    } else {
      x.payroll_no = nos.find((n) => n.id === x.person_id)?.payroll_no || null;
      const ms = mat.filter((r) => r.person_id === x.person_id && r.restaurant_id === x.restaurant_id);
      x.maternity_days = ms.reduce((a, r) => a + calDays(r.start_date > m0 ? r.start_date : m0, r.end_date < m1 ? r.end_date : m1), 0);
      x.child_birth_date = ms.map((r) => r.child_birth_date).filter(Boolean)[0] || '';
    }
    // Pay follows the person (one record, one employer): their items wherever they were asked for.
    // A closed month keeps the items it was sent with: anything decided after the close is not part of that file.
    const closedAt = closes.find((c) => c.restaurant_id === x.restaurant_id)?.closed_at;
    const all = fz ? (fz.items || []).filter((i) => i.person_id === x.person_id)
      : items.filter((i) => i.person_id === x.person_id && !(closedAt && i.decided_at && i.decided_at > closedAt));
    const mine = all.filter((i) => itemOnRow(i, homes[x.person_id], x.restaurant_id));
    // a leaver's unpaid advance or loan, on the row of their last restaurant
    const owed = x.end_date && x.end_date <= m1 && (!homes[x.person_id] || homes[x.person_id].restaurants.length < 2 || homes[x.person_id].home === x.restaurant_id)
      ? all.reduce((a, i) => a + owedAfter(i, m0), 0) : 0;
    // Gross pay = hours or salary + premiums + leave and sick pay (from the database) + bonuses; a settlement
    // (severance, payout on leaving) has its own column.
    const of = (k) => mine.filter((i) => i.kind === k).reduce((a, i) => a + itemInMonth(i, m0), 0);
    const bonus = of('bonus'), settle = of('settlement'), severance = of('severance'), unusedPay = of('unused_leave'), allowance = of('allowance');
    const minus = mine.filter((i) => !PLUS_KINDS.includes(i.kind)).reduce((a, i) => a + itemInMonth(i, m0), 0);
    // fresh board P3: one column per kind (each is taxed differently)
    const allowOf = (t) => mine.filter((i) => i.kind === 'allowance' && (i.allowance_type || 'other') === t).reduce((a, i) => a + itemInMonth(i, m0), 0);
    const parts = { advance: of('advance'), loan: of('loan'), fine: of('fine'), deduction: of('deduction'), meal: allowOf('meal'), transport: allowOf('transport'), allowOther: allowOf('other') };
    // Maternity work days come from the database; the rest of "unpaid or maternity" is unpaid leave.
    const matWork = Number(x.maternity_work_days) || 0, unpaidOnly = Math.max(0, (Number(x.unpaid_days) || 0) - matWork);
    return { ...x, ...parts, owed, bonus, settle, severance, unusedPay, allowance, minus, matWork, unpaidOnly, gross: (Number(x.cost) || 0) + bonus };
  });
}
// Payroll accountant's file (fresh board D): units in every header, the parts of hours as "of which", unpaid apart from
// maternity, public holidays not worked, leaving pay apart. No šifra = empty cell (the page refuses the final file).
const PAYROLL_HEAD = ['Month', 'Employer', 'Employer PIB', 'Payroll number (šifra)', 'Restaurant', 'Name', 'Contract type', 'Contract hours a week', 'Start date', 'Last day', 'Years of service',
  'Hourly rate, RSD', 'Monthly gross, RSD', 'Days worked', 'Hours worked', 'Of which night hours', 'Of which public holiday hours', 'Of which overtime hours', 'Of which hours above part-time contract', 'Hours not confirmed',
  'Public holiday not worked, days', 'Public holiday not worked, hours', 'Annual leave days (work days)', 'Paid leave days (work days)', 'Sick days (work days)', 'Sick days from day 31 (RFZO)', 'Of which injury at work',
  'Unpaid leave days (work days)', 'Maternity days (work days)', 'Maternity: calendar days', 'Child\'s birth date', 'Days over 12 h', 'Weeks over 48 h',
  'Bonuses, RSD', 'Meal allowance, RSD', 'Transport allowance, RSD', 'Other allowances, RSD', 'Settlements, RSD', 'Severance, RSD', 'Unused leave pay, RSD', 'Unused leave days at leaving',
  'Advance repaid this month, RSD', 'Loan repaid this month, RSD', 'Fines, RSD', 'Disciplinary deductions, RSD', 'Gross pay incl. bonuses (before contributions), RSD', 'Hours worked in another restaurant',
  'Rate period', 'Sick spells without doctor\'s note', 'Period hours', 'Period night hours', 'Period contract hours a week', 'Period public holiday hours', 'Period overtime hours', 'Period hours above part-time contract',
  'Sickness: reason', 'Sickness: from', 'Sickness: to', 'Sickness: paid by employer, %', 'Advance or loan still owed by a leaver, RSD', 'Warning'];
const payrollCsvRow = (m0, rn, x) => [m0.slice(0, 7), x.employer || '', x.employer_pib || '', x.payroll_no || '', rn(x.restaurant_id), x.full_name, CONTRACT_LABEL[x.contract_type] || (x.employment_type === 'casual' ? 'Casual' : 'Employee'), x.week_hours ?? '', x.start_date, x.end_date || '', x.seniority_years,
  x.hourly_rate, x.monthly_gross, x.days_worked ?? '', x.hours, x.night_hours, x.holiday_hours, x.overtime_hours, x.above_contract_hours || 0, x.unconfirmed_hours,
  x.holiday_off_days || 0, x.holiday_off_hours || 0, x.leave_days, x.paid_leave_days, x.sick_days, x.sick_fund_days || 0, x.injury_days || 0,
  x.unpaidOnly, x.matWork, x.maternity_days || 0, x.child_birth_date || '', x.long_days || 0, x.long_weeks || 0,
  Math.round(x.bonus), Math.round(x.meal || 0), Math.round(x.transport || 0), Math.round(x.allowOther || 0), Math.round(x.settle), Math.round(x.severance), Math.round(x.unusedPay), x.end_date ? (x.unused_leave_days ?? '') : '',
  Math.round(x.advance || 0), Math.round(x.loan || 0), Math.round(x.fine || 0), Math.round(x.deduction || 0), Math.round(x.gross), x.hours_elsewhere || 0, x.periods?.length > 1 ? trText('whole month') : '', x.notes_missing || 0, '', '', '', '', '', '',
  '', '', '', '', x.owed ? Math.round(x.owed) : '', x.owed ? trText('Leaver: take the rest of the advance or loan from the final pay') : ''];
// fresh board P2 (decision 3): a rate change mid-month adds one line per rate period after the person's month line,
// with the period's rate and hours in their own columns, so a column total never counts them twice; money stays on the month line.
const payrollCsvRows = (m0, rn, x) => {
  const main = payrollCsvRow(m0, rn, x);
  const H = PAYROLL_HEAD, at = (k) => H.indexOf(k);
  const sick = (x.spells || []).map((z) => H.map((k, i) => i < at('Contract type') ? main[i]
    : k === 'Sickness: reason' ? trText(SICK_CODE[z.code] || SICK_CODE.illness) : k === 'Sickness: from' ? z.d_from : k === 'Sickness: to' ? z.d_to
    : k === 'Sickness: paid by employer, %' ? Number(z.pct) : ''));
  if (!(x.periods?.length > 1)) return [main, ...sick];
  return [main, ...sick, ...x.periods.map((pp) => H.map((k, i) => i < at('Contract type') ? main[i]
    : k === 'Hourly rate, RSD' ? pp.hourly_rate ?? '' : k === 'Monthly gross, RSD' ? pp.monthly_gross ?? '' : k === 'Period hours' ? pp.hours
    : k === 'Period night hours' ? pp.night_hours : k === 'Period contract hours a week' ? pp.week_hours ?? ''
    : k === 'Period public holiday hours' ? pp.holiday_hours ?? '' : k === 'Period overtime hours' ? pp.overtime_hours ?? '' : k === 'Period hours above part-time contract' ? pp.above_contract_hours ?? '' : k === 'Rate period' ? `${srDateCsv(pp.period_from)}–${srDateCsv(pp.period_to)}` : ''))];
};
const srDateCsv = (d) => (d ? `${d.slice(8, 10)}.${d.slice(5, 7)}.${d.slice(0, 4)}.` : '');

// From payroll to the labour cost in Reports (fresh board E): the same parts the database adds up.
async function labourBridgeInto(el, restaurants, m0, payRows = []) {
  if (!el || !restaurants.length) return;
  const per = await Promise.all(restaurants.map((r) => q(sb.rpc('labour_bridge', { rid: r.id, p_month: m0 })).then((b) => ({ r, b })).catch(() => ({ r, b: null }))));
  const ok = per.filter((x) => x.b);
  if (!ok.length) { el.remove(); return; }
  // Starts from the gross pay on this page (fresh board J): pay in labour cost differs by hours not confirmed yet
  // (costed provisionally), cover worked elsewhere and items dated in other months.
  const grossOf = (rid) => payRows.filter((x) => x.restaurant_id === rid)
    .reduce((a, x) => a + (Number(x.gross) || 0) + (Number(x.allowance) || 0) + (Number(x.settle) || 0) + (Number(x.severance) || 0) + (Number(x.unusedPay) || 0), 0);
  const PAY = [['hours_pay', 'Hours worked, with premiums'], ['salaries', 'Salaries'], ['leave_sick_holiday', 'Leave, sick pay and holidays'], ['bonuses', 'Bonuses, allowances and leaving pay'],
    ['cover_credit', 'Cover at other restaurants (credited back)']];
  const payOf = (b) => PAY.reduce((a, [k]) => a + (Number(b[k]) || 0), 0);
  const row = (label, f, cls = '') => `<tr class="${cls}"><td>${label}</td>${ok.map((x) => `<td class="n">${f(x)}</td>`).join('')}</tr>`;
  el.innerHTML = `<h2 style="margin-top:28px">${trText('From payroll to labour cost')}</h2>
    <p class="muted" style="margin-top:0">${esc(trText('From the gross pay on this page to the labour cost of the whole month in Reports. Hours not yet confirmed are included, so it can still change.'))}</p>
    <div class="grid-wrap"><table class="board"><thead><tr><th></th>${ok.map(({ r }) => `<th class="n" data-raw>${esc(r.name)}</th>`).join('')}</tr></thead><tbody>
    ${row(`<b>${trText('Gross pay on this page (with bonuses, allowances and leaving pay)')}</b>`, ({ r }) => `<b>${rsd(grossOf(r.id))}</b>`)}
    ${row(trText('Hours not confirmed yet, cover and items of other months'), ({ r, b }) => rsd(payOf(b) - grossOf(r.id)))}
    ${row(`<b>${trText('Pay in labour cost')}</b>`, ({ b }) => `<b>${rsd(payOf(b))}</b>`)}
    ${PAY.map(([k, l]) => row(`<span class="muted" style="padding-left:14px">${trText(l)}</span>`, ({ b }) => `<span class="muted">${rsd(b[k] || 0)}</span>`)).join('')}
    ${row(trText('Employer contributions'), ({ b }) => rsd(b.contributions || 0))}
    ${row(trText('Agency hours'), ({ b }) => rsd(b.agency || 0))}
    ${row(trText('Other labour costs'), ({ b }) => rsd(b.other || 0))}
    ${row(`<b>${trText('Labour cost for the whole month')}</b>`, ({ b }) => `<b>${rsd(b.total || 0)}</b>`)}</tbody></table></div>
    <p class="muted" style="font-size:13px">${esc(trText('Reports divide the labour cost of a period, every day closed or not, by the sales of its closed days.'))}</p>`;
}

// Other labour costs (meal, transport, regres, agency invoices): one figure per restaurant and month, spread over the
// days of the month in labour %. HR or the owner sets it.
async function otherLabourInto(el, restaurants, m0, payRows = []) {
  if (!el) return;
  const can = isOwner() || !!me.is_group_hr;
  const have = await q(sb.from('other_labour_costs').select('restaurant_id, amount, note').eq('month', m0)).catch(() => []);
  // the same meal or transport money as a pay item and in this box would count twice in labour %
  const allowed = restaurants.filter((r) => Number(have.find((x) => x.restaurant_id === r.id)?.amount) > 0
    && payRows.some((x) => x.restaurant_id === r.id && Number(x.allowance) > 0));
  el.innerHTML = `<h2 style="margin-top:28px">${trText('Other labour costs')}</h2>
    <p class="muted" style="margin-top:0">${esc(trText('Staff costs not entered per person as pay items, for example agency invoices or a team event. Meal, transport and other allowances go on each person as pay items (agency hours are already counted). The amount is spread over the days of the month in labour %.'))}</p>
    ${allowed.length ? `<div class="notice warn">${trText('These restaurants also have allowances entered per person this month. Make sure the same costs are not in both places:')} <span data-raw>${allowed.map((r) => esc(r.name)).join(', ')}</span></div>` : ''}
    <div class="grid-wrap"><table class="board"><thead><tr><th>${trText('Restaurant')}</th><th class="n">${trText('Amount, RSD')}</th><th>${trText('Note')}</th>${can ? '<th></th>' : ''}</tr></thead><tbody>
    ${restaurants.map((r) => { const o = have.find((x) => x.restaurant_id === r.id); return `<tr data-r="${r.id}"><td data-raw>${esc(r.name)}</td>
      <td class="n">${can ? `<input type="number" min="0" step="1" class="ol-amt" value="${o ? Number(o.amount) : ''}" style="width:120px">` : rsd(o?.amount || 0)}</td>
      <td>${can ? `<input class="ol-note" maxlength="300" value="${esc(o?.note || '')}">` : esc(o?.note || '')}</td>
      ${can ? `<td><button class="ol-save">${trText('Save')}</button> <span class="ol-msg muted"></span></td>` : ''}</tr>`; }).join('')}</tbody></table></div>`;
  el.querySelectorAll('.ol-save').forEach((b) => { b.onclick = async () => {
    const tr = b.closest('tr'), msg = tr.querySelector('.ol-msg'); b.disabled = true; msg.textContent = '';
    try {
      await q(sb.rpc('set_other_labour_cost', { rid: tr.dataset.r, p_month: m0, p_amount: Number(tr.querySelector('.ol-amt').value || 0), p_note: tr.querySelector('.ol-note').value }));
      msg.textContent = trText('Saved');
    } catch (err) { msg.textContent = plainError(err); } finally { b.disabled = false; }
  }; });
}

// ---- Payroll: one month, ready for the accountant
async function showHrPayroll(params) {
  if (!hrGuard()) return;
  // Head office is not a restaurant: nobody there is paid through this file (round 12).
  const pick0 = hrPick(params), noHo = (r) => r.kind !== 'head_office';
  const pick = { ...pick0, mine: pick0.mine.filter(noHo), chosen: pick0.chosen.filter(noHo) };
  if (!pick.chosen.length && pick.mine.length) { view.innerHTML = `${hrHead('Payroll', '/hr/payroll', pick0)}<p class="notice">${esc(trText('Head office has no payroll here. Pick a restaurant at the top, or all restaurants.'))}</p>`; return; }
  // Payroll is done after the month ends, so last month opens first.
  const mParam = /^\d{4}-\d{2}$/.test(params.get('m') || '') ? params.get('m') + '-01' : addMonths(today(), -1);
  const m0 = mParam > monthStart(today()) ? monthStart(today()) : mParam;
  let adjErr = false;
  const adjP = Promise.all(pick.chosen.map((r) => q(sb.rpc('payroll_adjustments', { rid: r.id, month: m0 })).then((a) => (a || []).map((x) => ({ ...x, restaurant_id: r.id }))).catch(() => { adjErr = true; return []; }))).then((a) => a.flat());
  // Pay raises still waiting and rates under the legal minimum, listed before the month is closed and after.
  const warnP = Promise.all(pick.chosen.map((r) => q(sb.rpc('payroll_close_warnings', { rid: r.id, p_month: m0 })).then((w) => ({ r, w })).catch(() => ({ r, w: null }))));
  const [allPay, gs, closes, recharge] = await Promise.all([payrollRows(pick.chosen, m0), q(sb.from('group_settings').select('employer_contrib_pct, payroll_cutoff_day')).catch(() => []),
    q(sb.from('payroll_closes').select('restaurant_id, month, closed_at').eq('month', m0)).catch(() => []), q(sb.rpc('cover_recharge', { month: m0 })).then((x) => x || []).catch(() => [])]);
  const contrib = Number(gs?.[0]?.employer_contrib_pct ?? 15.15);
  // Decision 1: payroll is per employer. Pick one company to get its file.
  const employers = [...new Map(allPay.filter((x) => x.employer_id).map((x) => [x.employer_id, x.employer])).entries()];
  const emp = employers.some(([id]) => id === params.get('e')) ? params.get('e') : 'all';
  const rows = allPay.filter((x) => emp === 'all' || x.employer_id === emp);
  const groupHr = !!me.is_group_hr || isOwner();
  const closedHere = pick.chosen.filter((r) => closes.some((c) => c.restaurant_id === r.id));
  const openHere = pick.chosen.filter((r) => !closes.some((c) => c.restaurant_id === r.id));
  const find = params.get('q') || '';
  const paid = rows.filter((x) => Number(x.hours) || Number(x.monthly_gross) || Number(x.cost) || x.leave_days || x.sick_days);
  const gross = sum(rows, 'gross');
  const unconf = rows.filter((x) => Number(x.unconfirmed_hours) > 0);
  const noRate = rows.filter((x) => Number(x.hours) > 0 && x.hourly_rate == null && x.monthly_gross == null);
  const overLimit = rows.filter((x) => x.long_days || x.long_weeks);
  // The payroll provider matches people by šifra: the final file waits until everyone in it has one (fresh board D).
  // Everyone in the file, also people with no pay this month (maternity, RFZO, unpaid): the provider claims refunds for them.
  const noSifra = rows.filter((x) => !x.payroll_no);
  const prevM = addMonths(m0, -1), nextM = addMonths(m0, 1);
  const warns = await warnP;
  const ended = warns.flatMap((x) => (x.w?.contract_ended || []).map((p) => ({ ...p, rn: x.r.name, rid: x.r.id })));
  const endedTxt = (p) => trText('contract ended on {d}, no decision').replace('{d}', fullDate(p.ended))
    + (Number(p.hours_after) > 0 ? `; ${trText('worked after contract end: decide ({h} h, paid as worked hours)').replace('{h}', n2(p.hours_after))}` : '');
  const pendingRaise = warns.flatMap((x) => (x.w?.pending || []).map((p) => ({ ...p, rn: x.r.name, rid: x.r.id })));
  const belowMin = warns.flatMap((x) => (x.w?.below_min || []).map((p) => ({ ...p, rn: x.r.name, rid: x.r.id })));
  const rateTxt = (p) => (p.monthly_gross != null ? `${rsd(p.monthly_gross)} RSD ${trText('a month')}` : `${rsd(p.hourly_rate)} RSD ${trText('an hour')}`);
  view.innerHTML = `${hrHead('Payroll', '/hr/payroll', pick)}
    ${hrFilters('/hr/payroll', pick, null, { periods: false })}
    <div class="row weeknav" style="margin:16px 0"><button id="pm-prev" aria-label="Month before">‹</button><b style="min-width:180px;text-align:center">${monthName(m0)}</b>
      <button id="pm-next" aria-label="Next month" ${nextM > monthStart(today()) ? 'disabled' : ''}>›</button>
      <input type="month" id="pm-m" aria-label="Pick a month" value="${m0.slice(0, 7)}" max="${today().slice(0, 7)}" style="max-width:180px"></div>
    ${employers.length > 1 ? `<div class="hrfilters"><div><label for="pm-e">Employer</label><select id="pm-e"><option value="all">All employers</option>${employers.map(([id, n]) => `<option value="${id}" ${id === emp ? 'selected' : ''}>${esc(n)}</option>`).join('')}</select></div></div>` : ''}
    ${m0 === monthStart(today()) ? '<div class="notice">This month is not over yet: figures will still change.</div>' : ''}
    ${belowMin.length ? `<div class="notice warn">${trText('Pay below the minimum hourly wage:')} ${belowMin.map((p) => `<a href="#/person?id=${p.person_id}&section=pay" data-raw>${esc(p.name)}</a> (${rsd(p.rate)} / ${rsd(p.min)} RSD)`).join(', ')}</div>` : ''}
    ${ended.length ? `<div class="notice warn" id="pm-ended">${trText('Ended fixed-term contract: extend it or set the last day. No salary, leave, sickness or holiday pay is counted after the end date; hours worked after it are paid as worked hours.')} ${ended.map((p) => `<a href="#/person?id=${p.person_id}&section=contract" data-raw>${esc(p.name)}</a> (${endedTxt(p)})`).join(', ')}</div>` : ''}
    ${pendingRaise.length ? `<div class="notice warn">${trText('Pay rates for this month still waiting for approval:')} ${pendingRaise.map((p) => `<span data-raw>${esc(p.name)}</span> (${rateTxt(p)}, ${trText('from')} ${dayLabel(p.from)})`).join(', ')}. <a href="#/hr/pay?r=${encodeURIComponent(pick.rsel || '')}">${trText('Approve or turn down')}</a></div>` : ''}
    ${closedHere.length ? `<div class="notice"><span data-raw>${esc(trText('Payroll closed for {x} on {d}.').replace('{x}', closedHere.map((r) => r.name).join(', ')).replace('{d}', closes.filter((c) => closedHere.some((r) => r.id === c.restaurant_id)).map((c) => fullDate(c.closed_at.slice(0, 10)))[0]))}</span> <span>${trText('Weeks in this month can be reopened only by group HR; put later changes in next month as an adjustment.')}</span></div>` : ''}
    ${rows.some((x) => x.closed) ? '<div class="notice">Closed for payroll: these are the figures saved when the month was closed.</div>' : ''}
    ${unconf.length ? `<div class="notice warn">${unconf.length} ${unconf.length === 1 ? 'person has' : 'people have'} hours that are not confirmed yet (${n2(sum(unconf, 'unconfirmed_hours'))} h). They are left out of pay until the restaurant's manager confirms them: <span data-raw>${[...new Set(unconf.map((x) => x.restaurant_id))].map((id) => isManagerOf(id) ? `<a href="#/end?at=hours&r=${esc(id)}&d=${m0}">${esc(pick.rn(id))}, ${trText('End of day')}</a>` : `${esc(pick.rn(id))} (${trText('ask the GM')})`).join(' · ')}</span>.</div>` : ''}
    ${overLimit.length ? `<div class="notice warn">${trText('Over the legal limits (more than 12 h on a day or 48 h in a week):')} ${overLimit.map((x) => `<a href="#/person?id=${x.person_id}" data-raw>${esc(x.full_name)}</a>`).join(', ')}</div>` : ''}
    ${(() => { const ne = allPay.filter((x) => !x.employer_id); return ne.length ? `<div class="notice warn">${trText('No employer set, so they are in no payroll file:')} ${ne.map((x) => `<a href="#/person?id=${x.person_id}" data-raw>${esc(x.full_name)}</a>`).join(', ')}</div>` : ''; })()}
    ${noSifra.length ? `<div class="notice warn" id="pm-nosifra">${trText('No payroll number (šifra), so the file for the accountant cannot be downloaded yet:')} ${noSifra.map((x) => `<a href="#/person?id=${x.person_id}&section=pay" data-raw>${esc(x.full_name)}</a>${x.closed && docsHr() ? ` <button type="button" class="link pm-addno" data-p="${x.person_id}" data-r="${x.restaurant_id}">${trText('Add šifra to the closed month')}</button>` : ''}`).join(', ')}</div>` : ''}
    ${rows.some((x) => x.notes_missing) ? `<div class="notice warn">${trText('Doctor\'s note missing for paid sick days:')} ${rows.filter((x) => x.notes_missing).map((x) => `<a href="#/person?id=${x.person_id}&section=leave" data-raw>${esc(x.full_name)}</a>`).join(', ')}</div>` : ''}
    ${rows.some((x) => x.owed) ? `<div class="notice warn">${trText('Leaving with an advance or loan not fully repaid:')} ${rows.filter((x) => x.owed).map((x) => `<a href="#/person?id=${x.person_id}&section=pay" data-raw>${esc(x.full_name)}</a> (${rsd(x.owed)} RSD)`).join(', ')}</div>` : ''}
    ${noRate.length ? `<div class="notice warn">No pay rate for ${noRate.map((x) => `<a href="#/person?id=${x.person_id}&section=pay" data-raw>${esc(x.full_name)}</a>`).join(', ')}: their hours cost 0 until a rate is set.</div>` : ''}
    <div class="kpis">${[['People', paid.length, ''], ['Hours', n2(sum(rows, 'hours')), `${n2(sum(rows, 'overtime_hours'))} overtime, ${n2(sum(rows, 'night_hours'))} night`],
      ['Gross pay', rsd(gross), 'RSD incl. leave, sick pay and bonuses'], [`Employer contributions ${n2(contrib)}%`, rsd(gross * contrib / 100), 'RSD, estimate'],
      ['Bonuses', rsd(sum(rows, 'bonus')), 'RSD, in gross pay'], ['Allowances', rsd(sum(rows, 'allowance')), 'RSD, paid on top'], ['Leaving pay', rsd(sum(rows, 'settle') + sum(rows, 'severance') + sum(rows, 'unusedPay')), 'RSD, severance, unused leave and settlements'], ['Advances, loans and deductions', rsd(sum(rows, 'minus')), 'RSD, taken this month']]
      .map(([k, v, d]) => `<div class="kpi"><span class="k">${k}</span><span class="v">${v}</span>${d ? `<span class="d">${d}</span>` : ''}</div>`).join('')}</div>
    <div class="row" style="margin:20px 0 12px"><input id="pm-find" type="search" placeholder="Search by name" aria-label="Search by name" value="${esc(find)}" style="max-width:280px"><span class="spacer"></span>
      ${groupHr && openHere.length && m0 < monthStart(today()) ? '<button id="pm-close">Close this month for payroll</button>' : ''}
      ${employers.length > 1 && emp === 'all' ? `<span class="muted">${trText('Choose an employer to download: each company gets its own file.')}</span>`
        : openHere.length ? `<button id="pm-csv" title="${esc(trText('The month is still open: figures can change until it is closed.'))}">${trText('Download a preview (not for the provider)')}</button>`
        : noSifra.length ? `<button class="primary" id="pm-csv" disabled title="${esc(trText('Add the missing payroll numbers first.'))}">${trText('Download for the accountant (CSV)')}</button>`
        : '<button class="primary" id="pm-csv">Download for the accountant (CSV)</button>'}</div>
    <p class="error" id="pm-msg" role="alert"></p>
    ${rows.length ? `<div class="grid-wrap"><table class="board" id="pm-t"><thead><tr><th>Name</th>${pick.rsel === 'all' ? '<th>Restaurant</th>' : ''}<th>Contract</th><th class="n">Rate</th><th class="n">Hours</th><th class="n">Night</th><th class="n">Holiday</th><th class="n">Overtime</th>
      <th class="n">Elsewhere</th><th class="n">Not confirmed</th><th class="n">Leave</th><th class="n">Paid leave</th><th class="n">Sick</th><th class="n">Unpaid</th><th class="n">Bonuses</th><th class="n">Settlement</th><th class="n">Deducted</th><th class="n">Gross pay</th></tr></thead><tbody>
      ${rows.map((x) => `<tr data-name="${esc(fold(x.full_name))}"><td><a href="#/person?id=${x.person_id}" data-raw>${esc(x.full_name)}</a></td>${pick.rsel === 'all' ? `<td>${esc(pick.rn(x.restaurant_id))}</td>` : ''}
        <td>${x.employment_type === 'casual' ? 'Casual' : 'Employee'}</td><td class="n">${x.monthly_gross != null ? rsd(x.monthly_gross) + '/mo' : x.hourly_rate != null ? rsd(x.hourly_rate) + '/h' : '<span class="bad">None</span>'}</td>
        <td class="n">${n2(x.hours)}</td><td class="n">${Number(x.night_hours) ? n2(x.night_hours) : ''}</td><td class="n">${Number(x.holiday_hours) ? n2(x.holiday_hours) : ''}</td><td class="n">${Number(x.overtime_hours) ? n2(x.overtime_hours) : ''}</td>
        <td class="n">${Number(x.hours_elsewhere) ? n2(x.hours_elsewhere) : ''}</td><td class="n ${Number(x.unconfirmed_hours) ? 'warn' : ''}">${Number(x.unconfirmed_hours) ? n2(x.unconfirmed_hours) : ''}</td><td class="n">${x.leave_days || ''}</td><td class="n">${x.paid_leave_days || ''}</td><td class="n">${x.sick_days || ''}</td><td class="n">${x.unpaid_days || ''}</td>
        <td class="n">${x.bonus ? rsd(x.bonus) : ''}</td><td class="n">${x.settle ? rsd(x.settle) : ''}</td><td class="n">${x.minus ? rsd(x.minus) : ''}</td><td class="n"><b>${rsd(x.gross)}</b></td></tr>`).join('')}</tbody>
      <tfoot><tr><td><b>Total</b></td>${pick.rsel === 'all' ? '<td></td>' : ''}<td></td><td></td><td class="n"><b>${n2(sum(rows, 'hours'))}</b></td><td class="n">${n2(sum(rows, 'night_hours'))}</td><td class="n">${n2(sum(rows, 'holiday_hours'))}</td><td class="n">${n2(sum(rows, 'overtime_hours'))}</td>
        <td class="n">${n2(sum(rows, 'hours_elsewhere'))}</td><td class="n">${n2(sum(rows, 'unconfirmed_hours'))}</td><td class="n">${sum(rows, 'leave_days')}</td><td class="n">${sum(rows, 'paid_leave_days')}</td><td class="n">${sum(rows, 'sick_days')}</td><td class="n">${sum(rows, 'unpaid_days')}</td>
        <td class="n">${rsd(sum(rows, 'bonus'))}</td><td class="n">${rsd(sum(rows, 'settle'))}</td><td class="n">${rsd(sum(rows, 'minus'))}</td><td class="n"><b>${rsd(gross)}</b></td></tr></tfoot></table></div>`
      : '<div class="card"><p style="margin:0">Nobody to pay in this month.</p></div>'}
    <p class="muted" style="font-size:13px">Gross pay = hours × rate, or the monthly salary, plus night (26%), public holiday (110%) and overtime premiums, 0.4% a year of service, leave and paid leave at the average day, sick pay at 65% (employer pays the first 30 days), public holiday pay for hourly staff who were off, and bonuses. Settlements are shown separately. This is the input for the payroll provider, not a payslip: net pay and taxes are worked out by them. Each person is paid by their employer, including hours they worked in another restaurant ("Elsewhere").</p>
    <div id="pm-adj"></div>
    <div id="pm-other"></div><div id="pm-bridge"></div>
    <h2 style="margin-top:28px">Cover between restaurants</h2>
    ${recharge.length ? `<p class="muted" style="margin-top:0">Hours worked outside the home restaurant, costed at the person's own rate with premiums and employer contributions. The restaurant where they worked carries the cost; where the companies differ, the employer recharges it at month end.</p>
      <div class="grid-wrap"><table class="board"><thead><tr><th>Name</th><th>Employer</th><th>Worked at</th><th>Company there</th><th class="n">Hours</th><th class="n">Cost, RSD</th><th>Recharge</th></tr></thead><tbody>
      ${recharge.map((x) => `<tr><td data-raw>${esc(x.full_name)}</td><td data-raw>${esc(x.employer || '')}</td><td data-raw>${esc(x.host_restaurant)}</td><td data-raw>${esc(x.host_company || '')}</td><td class="n">${n2(x.hours)}</td><td class="n">${rsd(x.cost)}</td><td>${x.same_company ? '<span class="muted">Same company</span>' : 'Yes'}</td></tr>`).join('')}</tbody></table></div>
      <div class="row" style="margin-top:12px"><button id="pm-rcsv">Download cover recharge (CSV)</button></div>`
      : '<p class="muted">Nobody worked outside their home restaurant this month.</p>'}`;
  bindHrFilters('/hr/payroll', pick, hrPeriod(params), `&m=${m0.slice(0, 7)}`);
  const goM = (m) => go(`#/hr/payroll?r=${encodeURIComponent(pick.rsel)}&m=${m.slice(0, 7)}${emp !== 'all' ? '&e=' + emp : ''}`);
  if ($('#pm-e')) $('#pm-e').onchange = (e) => go(`#/hr/payroll?r=${encodeURIComponent(pick.rsel)}&m=${m0.slice(0, 7)}${e.target.value !== 'all' ? '&e=' + e.target.value : ''}`);
  if ($('#pm-close')) $('#pm-close').onclick = async (e) => {
    const here = (x) => openHere.some((r) => r.id === x.rid);
    const notes = [pendingRaise.filter(here).length ? `${trText('Still waiting for approval, not in this pay:')} ${pendingRaise.filter(here).map((p) => `${p.name} (${rateTxt(p)})`).join(', ')}. ${trText('It can be approved later as a correction.')}` : '',
      belowMin.filter(here).length ? `${trText('Pay below the minimum hourly wage:')} ${belowMin.filter(here).map((p) => `${p.name} (${rsd(p.rate)} / ${rsd(p.min)} RSD)`).join(', ')}` : '',
      ended.filter(here).length ? `${trText('Ended fixed-term contract, no decision:')} ${ended.filter(here).map((p) => `${p.name} (${fullDate(p.ended)})`).join(', ')}` : ''].filter(Boolean).join('\n');
    if (!confirm(`${notes ? notes + '\n\n' : ''}${trText('Close payroll for')} ${monthName(m0)}: ${openHere.map((r) => r.name).join(', ')}? ${trText('This cannot be undone.')}`)) return;
    const b = e.target; b.disabled = true; $('#pm-msg').textContent = '';
    try {
      for (const r of openHere) await q(sb.rpc('close_payroll_month', { rid: r.id, p_month: m0 }));
      sessionStorage.setItem('flash', `${monthName(m0)} is closed for payroll. GMs can no longer reopen its weeks.`); render();
    } catch (err) { $('#pm-msg').textContent = plainError(err); b.disabled = false; }
  };
  if ($('#pm-rcsv')) $('#pm-rcsv').onclick = () => downloadCsv(`cover-recharge-${m0.slice(0, 7)}.csv`, ['Month', 'Name', 'Home restaurant', 'Employer', 'Worked at', 'Company there', 'Same company', 'Hours', 'Cost RSD'],
    recharge.map((x) => [m0.slice(0, 7), x.full_name, x.home_restaurant, x.employer, x.host_restaurant, x.host_company, x.same_company ? 'Yes' : 'No', Number(x.hours), Number(x.cost)]));
  $('#pm-prev').onclick = () => goM(prevM);
  $('#pm-next').onclick = () => goM(nextM);
  $('#pm-m').onchange = (e) => { if (/^\d{4}-\d{2}$/.test(e.target.value)) goM(e.target.value + '-01'); };
  const filt = () => { const w = fold($('#pm-find').value).split(' ').filter(Boolean);
    view.querySelectorAll('#pm-t tbody tr').forEach((tr) => { tr.hidden = !w.every((x) => tr.dataset.name.includes(x)); }); };
  $('#pm-find').oninput = filt; if (find) filt();
  otherLabourInto($('#pm-other'), pick.chosen, m0, allPay);
  labourBridgeInto($('#pm-bridge'), pick.chosen, m0, allPay);
  // Corrections are per employer, like the main file: each company's file carries only its own people.
  const adj = (await adjP).filter((x) => emp === 'all' || x.employer_id === emp);
  if (adjErr && $('#pm-adj')) {
    $('#pm-adj').innerHTML = `<div class="notice warn" style="margin-top:20px">${trText('Corrections after last month’s close could not be loaded, so the file would go without them. Reload the page before you download.')}</div>`;
    if ($('#pm-csv')) $('#pm-csv').disabled = true;
  }
  if (adj.length && $('#pm-adj')) $('#pm-adj').innerHTML = `<h2 style="margin-top:28px">${trText('Corrections to closed months')}</h2>
    <p class="muted" style="margin-top:0">${esc(trText('Changes made after a month was closed for payroll. Each one is reported once, in its own file for the payroll provider, and stays with this month once it is closed.'))}</p>
    ${employers.length > 1 && emp === 'all' ? '' : `<div class="row" style="margin-bottom:10px"><button id="pm-adjcsv">${trText('Download corrections (CSV)')}</button></div>`}
    <div class="grid-wrap"><table class="board"><thead><tr><th>${trText('For month')}</th><th>Name</th><th class="n">Hours</th><th class="n">Night</th><th class="n">Holiday</th><th class="n">Overtime</th><th class="n">Leave</th><th class="n">Sick</th><th class="n">Unpaid</th><th class="n">Gross pay</th></tr></thead><tbody>
    ${adj.map((x) => `<tr><td>${monthName(x.for_month)}</td><td data-raw>${esc(x.full_name)}</td><td class="n">${n2(x.hours)}</td><td class="n">${n2(x.night_hours)}</td><td class="n">${n2(x.holiday_hours)}</td><td class="n">${n2(x.overtime_hours)}</td><td class="n">${x.leave_days + x.paid_leave_days}</td><td class="n">${x.sick_days}</td><td class="n">${x.unpaid_days}</td><td class="n">${rsd(x.cost)}</td></tr>`).join('')}</tbody></table></div>`;
  // Payroll numbers are read for everyone in the corrections, leavers included.
  const adjIds = [...new Set(adj.map((x) => x.person_id))];
  const adjNos = adjIds.length ? Object.fromEntries((await inChunks(adjIds, (c) => sb.from('people').select('id, payroll_no').in('id', c).order('id')).catch(() => [])).map((n) => [n.id, n.payroll_no || ''])) : {};
  // Maternity has its own code: calendar days in the corrected month and the birth date (round 13).
  const adjMat = adjIds.length ? await inChunks(adjIds, (c) => sb.from('requests').select('person_id, restaurant_id, start_date, end_date, child_birth_date').in('person_id', c)
    .eq('kind', 'maternity').eq('status', 'approved').order('id')).catch(() => []) : [];
  const matOf = (x) => {
    const a = x.for_month, b = ymd(new Date(parseYmd(a).getFullYear(), parseYmd(a).getMonth() + 1, 0));
    const ms = adjMat.filter((r) => r.person_id === x.person_id && r.restaurant_id === x.restaurant_id && r.start_date <= b && r.end_date >= a);
    return [ms.reduce((s, r) => s + Math.round((parseYmd(r.end_date < b ? r.end_date : b) - parseYmd(r.start_date > a ? r.start_date : a)) / 86400000) + 1, 0),
      ms.map((r) => r.child_birth_date).filter(Boolean)[0] || ''];
  };
  // Corrections stay a preview until this month is closed: after the close they are fixed and reported once (fresh board D).
  const adjOpen = adj.some((x) => !x.closed), adjNoSifra = adj.filter((x) => !adjNos[x.person_id]);
  if ($('#pm-adjcsv') && !adjOpen && adjNoSifra.length) { $('#pm-adjcsv').disabled = true; $('#pm-adjcsv').title = trText('Add the missing payroll numbers first.'); }
  if ($('#pm-adjcsv') && adjOpen) $('#pm-adjcsv').textContent = trText('Download a preview of the corrections (not for the provider)');
  // The sickness behind a changed day count: from, to, reason, employer %. A spell taken back is marked. No silent fallback.
  let spells = [];
  try { spells = (await Promise.all([...new Set(adj.map((x) => x.restaurant_id))].map((id) => rpcAll('payroll_adj_spells', { rid: id, p_month: m0 }, 'person_id', 'for_month', 'd_from', 'd_to', 'removed')
    .then((a) => a.map((z) => ({ ...z, restaurant_id: id })))))).flat(); }
  catch (e) { console.error(e); if ($('#pm-adjcsv')) { $('#pm-adjcsv').disabled = true; $('#pm-adj').insertAdjacentHTML('beforeend', `<div class="notice warn">${trText('Sickness dates for the corrections could not be loaded. Reload the page before you download.')}</div>`); } }
  const adjRows = () => adj.flatMap((x) => {
    const id = [m0.slice(0, 7), x.for_month.slice(0, 7), employers.find(([e]) => e === x.employer_id)?.[1] || '', adjNos[x.person_id] || '', pick.rn(x.restaurant_id), x.full_name];
    const main = [...id, x.hours, x.night_hours, x.holiday_hours, x.overtime_hours, x.leave_days, x.paid_leave_days, x.sick_days, x.sick_fund_days || 0, x.injury_days || 0, x.unpaid_days, ...matOf(x), Number(x.cost), '', '', '', ''];
    const sick = spells.filter((z) => z.person_id === x.person_id && z.restaurant_id === x.restaurant_id && z.for_month === x.for_month)
      .map((z) => [...id, ...Array(main.length - id.length - 4).fill(''), `${z.removed ? `${trText('Taken back')}: ` : ''}${trText(SICK_CODE[z.code] || SICK_CODE.illness)}`, z.d_from, z.d_to, Number(z.pct)]);
    return [main, ...sick];
  });
  if ($('#pm-adjcsv')) $('#pm-adjcsv').onclick = () => downloadCsv(`payroll-corrections-${adjOpen ? 'PREVIEW-' : ''}${m0.slice(0, 7)}.csv`,
    ['Reported in', 'For month', 'Employer', 'Payroll number (šifra)', 'Restaurant', 'Name', 'Hours worked', 'Of which night hours', 'Of which public holiday hours', 'Of which overtime hours', 'Annual leave days (work days)', 'Paid leave days (work days)', 'Sick days (work days)', 'Sick days from day 31 (RFZO)', 'Of which injury at work', 'Unpaid or maternity days (work days)', 'Maternity calendar days in that month (total, not a change)', 'Child\'s birth date', 'Gross cost (before contributions), RSD', 'Sickness: reason', 'Sickness: from', 'Sickness: to', 'Sickness: paid by employer, %'],
    adjRows());
  view.querySelectorAll('.pm-addno').forEach((b) => { b.onclick = () => {
    const box = document.createElement('span'); box.innerHTML = `<input class="pm-no" style="max-width:120px" placeholder="${trText('Šifra')}"> <button type="button" class="pm-nook">${trText('Save')}</button>`;
    b.replaceWith(box);
    box.querySelector('.pm-nook').onclick = async (e) => {
      e.target.disabled = true;
      try { await q(sb.rpc('add_closed_payroll_no', { rid: b.dataset.r, p_month: m0, pid: b.dataset.p, no: box.querySelector('.pm-no').value, why: null }));
        sessionStorage.setItem('flash', trText('Šifra added to the closed month. The change is logged.')); render(); }
      catch (err) { e.target.disabled = false; box.append(Object.assign(document.createElement('span'), { className: 'err', textContent: ' ' + plainError(err) })); }
    };
  }; });
  if ($('#pm-csv')) $('#pm-csv').onclick = () => downloadCsv(`payroll-${openHere.length ? 'PREVIEW-' : ''}${m0.slice(0, 7)}${emp !== 'all' ? '-' + fold(employers.find(([id]) => id === emp)?.[1] || '').replace(/[^a-z0-9]+/g, '-').replace(/^-|-$/g, '') : pick.rsel === 'all' ? '' : '-' + fold(pick.rn(pick.rsel)).replace(/[^a-z0-9]+/g, '-').replace(/^-|-$/g, '')}.csv`, PAYROLL_HEAD, rows.flatMap((x) => {
    const lines = payrollCsvRows(m0, pick.rn, x), e = ended.find((p) => p.person_id === x.person_id && p.rid === x.restaurant_id);
    if (e) lines[0][PAYROLL_HEAD.indexOf('Warning')] = [lines[0][PAYROLL_HEAD.indexOf('Warning')], endedTxt(e)].filter(Boolean).join('; ');
    return lines;
  }));
}

// ---- Payslips (HR phase 6): the payroll provider sends one PDF per person, named by the payroll number (šifra).
// Group HR checks the match, then publishes: in the app for people who agreed, on paper for the rest and for leavers.
const slipNo = (name) => (String(name).replace(/\.[^.]+$/, '').match(/[A-Za-z0-9-]+/) || [''])[0].toLowerCase();
const noKey = (v) => String(v || '').toLowerCase().replace(/^0+(?=.)/, '');
async function showHrPayslips(params) {
  if (!hrGuard()) return;
  const pick = hrPick(params);
  const head = `${hrHead('Payroll', '/hr/payslips', pick)}`;
  if (!docsHr()) { view.innerHTML = `${head}<div class="card"><p style="margin:0">${esc(trText('Only group HR publishes payslips, signed in with email and the second step.'))}</p></div>`; return; }
  const m0 = /^\d{4}-\d{2}$/.test(params.get('m') || '') ? params.get('m') + '-01' : addMonths(today(), -1);
  const cos = await q(sb.from('companies').select('id, name').order('name')).catch(() => []);
  const emp = cos.some((c) => c.id === params.get('e')) ? params.get('e') : cos[0]?.id;
  const [people, slips] = await Promise.all([
    emp ? allRows(() => sb.from('people').select('id, full_name, payroll_no, payslip_consent_at, end_date, agency, restaurant_id, docs_locked').eq('employer_id', emp).eq('is_system', false).order('full_name').order('id')).catch(() => []) : [],
    allRows(() => sb.from('hr_documents').select('*').eq('kind', 'payslip').eq('pay_month', m0).order('uploaded_at').order('id')).catch(() => []),
  ]);
  const inMonth = (x) => !x.agency && !isHeadOffice(x.restaurant_id) && (!x.end_date || x.end_date >= m0);   // head office: no payslips
  const noNo = people.filter((x) => inMonth(x) && !x.payroll_no);
  const nameOf = Object.fromEntries(people.map((x) => [x.id, x.full_name]));
  const mine = slips.filter((d) => nameOf[d.person_id]);
  const paper = mine.filter((d) => d.delivery === 'paper');
  const consented = people.filter((x) => inMonth(x) && x.payslip_consent_at).length;
  const locked = await q(sb.rpc('docs_locked_list')).then((r) => r || []).catch(() => []);
  view.innerHTML = `${head}
    ${locked.length ? `<div class="card" style="margin-bottom:18px"><b>${trText('People waiting for a code from HR')}</b>
      <p class="muted" style="margin:6px 0 10px">${esc(trText('Someone else set these people\'s PIN. Until they enter a code from you, they cannot confirm a close, a leave decision or extra hours, and their documents stay locked. Give each code in person after checking their ID.'))}</p>
      <div class="row" style="gap:8px;align-items:flex-end;margin-bottom:8px"><div><label for="mc-r">${trText('Restaurant')}</label><select id="mc-r">${[...new Set(locked.map((x) => x.restaurant_id))].map((id) => `<option value="${id}">${esc((me.restaurants || []).find((r) => r.id === id)?.name || '')} (${locked.filter((x) => x.restaurant_id === id).length})</option>`).join('')}</select></div>
        <button type="button" class="primary" id="mc-go">${trText('Make codes')}</button></div>
      <p class="muted" style="font-size:13px;margin:0 0 8px">${esc(trText('Makes a new code for everyone listed at that restaurant (earlier codes stop working). Valid 14 days. Print one slip per person before leaving this page. Do not give the sheet to a manager.'))}</p>
      <p class="error" id="mc-m" role="alert"></p><div id="mc-out"></div>
      <ul class="plain">${locked.map((x) => `<li data-p="${x.person_id}"><a href="#/person?id=${x.person_id}&section=documents">${esc(x.full_name)}</a> ${x.own_pin ? `<button class="dl-unlock">${trText('Make an unlock code')}</button>` : `<span class="muted">${trText('waiting for their own PIN')}</span>`} <span class="dl-msg" data-raw></span></li>`).join('')}</ul></div>` : ''}
    <p class="lead" style="max-width:64ch">${esc(trText('Ask the payroll provider for one PDF per person, with the payroll number (šifra) as the file name, e.g. 0042.pdf. Check the match below, then publish.'))}</p>
    <div class="hrfilters">
      ${cos.length > 1 ? `<div><label for="ps-e">${trText('Employer')}</label><select id="ps-e">${cos.map((c) => `<option value="${c.id}" ${c.id === emp ? 'selected' : ''}>${esc(c.name)}</option>`).join('')}</select></div>` : ''}
      <div><label for="ps-m">${trText('Month')}</label><input type="month" id="ps-m" value="${m0.slice(0, 7)}" max="${today().slice(0, 7)}"></div>
      <div><label for="ps-k">${trText('Kind')}</label><select id="ps-k">${Object.entries(SLIP_KIND).map(([k, t]) => `<option value="${k}">${esc(trText(t))}</option>`).join('')}</select></div>
    </div>
    <p class="muted" style="font-size:13px">${consented} ${trText('of')} ${people.filter(inMonth).length} ${trText('people agreed to payslips in the app; the others get paper.')}</p>
    ${noNo.length ? `<div class="notice warn">${noNo.length} ${trText('people have no payroll number yet, so their payslips cannot be matched')}: ${noNo.slice(0, 12).map((x) => `<a href="#/person?id=${x.id}&section=pay" data-raw>${esc(x.full_name)}</a>`).join(', ')}${noNo.length > 12 ? ' …' : ''}</div>` : ''}
    <div class="card"><label for="ps-f">${trText('Payslip PDFs (you can pick many at once)')}</label><input type="file" id="ps-f" accept="application/pdf,.pdf" multiple>
      <div id="ps-prev"></div><p class="error" id="ps-msg" role="alert"></p></div>
    <h2 style="margin-top:28px">${monthName(m0)}: ${mine.length} ${trText('payslips')}</h2>
    ${mine.length ? `<div class="grid-wrap"><table class="board"><thead><tr><th>${trText('Name')}</th><th>${trText('Kind')}</th><th>${trText('Delivery')}</th><th></th></tr></thead><tbody>
      ${mine.sort((a, b) => nameOf[a.person_id].localeCompare(nameOf[b.person_id])).map((d) => `<tr><td><a href="#/person?id=${d.person_id}" data-raw>${esc(nameOf[d.person_id])}</a></td><td>${esc(trText(SLIP_KIND[d.slip_kind] || ''))}</td>
        <td>${d.delivery === 'app' ? (d.received_at ? `${trText('In the app, opened')} ${fullDate(d.received_at.slice(0, 10))}` : trText('In the app, not opened yet')) : d.paper_given_at ? `${trText('On paper, handed over')} ${fullDate(d.paper_given_at.slice(0, 10))}` : `<span class="warn">${trText('On paper, to hand over')}</span>`}</td>
        <td class="noprint"><button type="button" class="link" data-open="${d.id}">${trText('Open')}</button>${d.delivery === 'paper' && !d.paper_given_at ? ` <button type="button" data-given="${d.id}">${trText('Handed over, signed')}</button>` : ''}</td></tr>`).join('')}</tbody></table></div>
      ${paper.some((d) => !d.paper_given_at) ? `<div class="row noprint" style="margin-top:12px"><button id="ps-print">${trText('Print the paper list to sign')}</button></div>` : ''}`
      : `<p class="muted">${trText('No payslips for this month yet.')}</p>`}
    <div id="ps-sign" class="printonly"></div>`;
  const goP = (m, e) => go(`#/hr/payslips?r=${encodeURIComponent(pick.rsel || '')}&m=${m}${e ? '&e=' + e : ''}`);
  $('#ps-m').onchange = (e) => { if (/^\d{4}-\d{2}$/.test(e.target.value)) goP(e.target.value, emp); };
  if ($('#mc-go')) $('#mc-go').onclick = async (ev) => {
    const b = ev.target, rid = $('#mc-r').value; $('#mc-m').textContent = '';
    if (!confirm(trText('Make new codes for everyone listed at this restaurant? Codes printed earlier stop working.'))) return;
    b.disabled = true;
    try {
      const codes = (await q(sb.rpc('hr_make_codes', { rid }))) || [];
      const place = (me.restaurants || []).find((r) => r.id === rid)?.name || '';
      // one slip each, to cut apart: the codes are never listed on the screen, so nobody sees a colleague's
      const slip = (c) => `<div class="slip" data-raw><b>${esc(c.full_name)}</b><span>${esc(place)}</span><span class="pinv">${esc(c.code)}</span>
        <span class="muted">Code from HR, valid 14 days. Sign in on your own phone, open My account and enter it. Keep it to yourself.</span>
        <span class="muted">Kod od HR-a, važi 14 dana. Prijavi se na svom telefonu, otvori Moj nalog i unesi ga. Nikome ga ne pokazuj.</span></div>`;
      const names = `<ul class="plain">${codes.map((c) => `<li data-raw>${esc(c.full_name)}</li>`).join('')}</ul>`;
      $('#mc-out').innerHTML = codes.length ? `<p id="mc-state" role="status">${esc(trText('Codes made. Print the slips, cut them apart and give each person only their own, after checking their ID.'))}</p>${names}<div class="row" style="margin:8px 0"><button type="button" id="mc-print">${trText('Print the slips')}</button></div>` : `<p class="muted">${trText('Nobody is waiting for a code here.')}</p>`;
      if (codes.length) $('#mc-print').onclick = () => {
        $('#ps-sign').innerHTML = `<div class="slips">${codes.map(slip).join('')}</div>`;
        document.body.classList.add('printing-only'); window.print(); setTimeout(() => { document.body.classList.remove('printing-only'); $('#ps-sign').innerHTML = ''; }, 500);
        $('#mc-state').textContent = trText('Printed. If a slip did not come out, print again before leaving this page.');
      };
    } catch (err) { $('#mc-m').textContent = plainError(err); }
    b.disabled = false;
  };
  view.querySelectorAll('.dl-unlock').forEach((b) => { b.onclick = async () => {
    const li = b.closest('li'), msg = li.querySelector('.dl-msg'); b.disabled = true; msg.textContent = '';
    try { const code = await q(sb.rpc('hr_unlock_documents', { pid: li.dataset.p })); msg.innerHTML = `<b>${trText('Code')}: ${esc(code)}</b> <span class="muted">${esc(trText('Give it in person after checking their ID. Valid 7 days.'))}</span>`; b.remove(); }
    catch (err) { msg.textContent = plainError(err); b.disabled = false; }
  }; });
  if ($('#ps-e')) $('#ps-e').onchange = (e) => goP(m0.slice(0, 7), e.target.value);
  view.querySelectorAll('[data-open]').forEach((b) => { b.onclick = () => openDoc(mine.find((d) => d.id === b.dataset.open)).catch(fail); });
  view.querySelectorAll('[data-given]').forEach((b) => { b.onclick = async () => { b.disabled = true; try { await q(sb.rpc('payslip_paper_given', { doc: b.dataset.given })); render(); } catch (err) { fail(err); b.disabled = false; } }; });
  if ($('#ps-print')) $('#ps-print').onclick = () => {
    $('#ps-sign').innerHTML = `<h2>${trText('Payslips handed over on paper')}: ${monthName(m0)}</h2><table class="board"><thead><tr><th>${trText('Name')}</th><th>${trText('Kind')}</th><th>${trText('Date')}</th><th>${trText('Signature')}</th></tr></thead><tbody>
      ${paper.filter((d) => !d.paper_given_at).map((d) => `<tr><td data-raw>${esc(nameOf[d.person_id])}</td><td>${esc(trText(SLIP_KIND[d.slip_kind] || ''))}</td><td style="min-width:90px"></td><td style="min-width:160px"></td></tr>`).join('')}</tbody></table>`;
    document.body.classList.add('printing-only'); window.print(); setTimeout(() => document.body.classList.remove('printing-only'), 500);
  };
  let plan = [];
  $('#ps-k').onchange = () => { if ($('#ps-f').files.length) $('#ps-f').onchange(); };
  $('#ps-f').onchange = () => {
    const files = [...$('#ps-f').files], kind = $('#ps-k').value;
    const byNo = new Map(people.filter((x) => x.payroll_no).map((x) => [noKey(x.payroll_no), x]));
    const seen = new Set();
    plan = files.map((f) => {
      const no = slipNo(f.name), x = byNo.get(noKey(no));
      let issue = !/\.pdf$/i.test(f.name) && f.type !== 'application/pdf' ? 'Not a PDF' : f.size > 10485760 ? 'Larger than 10 MB'
        : !x ? 'No one with this payroll number' : x.agency ? 'Agency staff: no payslips here' : seen.has(x.id) ? 'Second file for the same person'
        : kind !== 'correction' && slips.some((d) => d.person_id === x.id && d.slip_kind === kind) ? 'Already published for this month' : '';
      if (x && !issue) seen.add(x.id);
      const how = x && x.payslip_consent_at && !x.docs_locked && (!x.end_date || x.end_date >= today()) ? 'app' : 'paper';
      return { f, no, x, issue, how };
    });
    const ok = plan.filter((r) => !r.issue);
    $('#ps-prev').innerHTML = plan.length ? `<div class="grid-wrap" style="margin-top:12px"><table class="board"><thead><tr><th>${trText('File')}</th><th>${trText('Person')}</th><th>${trText('Delivery')}</th></tr></thead><tbody>
      ${plan.map((r) => `<tr><td data-raw>${esc(r.f.name)}</td><td>${r.x ? `<span data-raw>${esc(r.x.full_name)}</span>` : ''}${r.issue ? ` <span class="bad">${esc(trText(r.issue))}</span>` : ''}</td>
        <td>${r.issue ? '' : r.how === 'app' ? trText('In the app') : `<span class="warn">${trText(r.x.end_date && r.x.end_date < today() ? 'On paper (has left)' : r.x.docs_locked ? 'On paper (documents locked)' : 'On paper (not agreed)')}</span>`}</td></tr>`).join('')}</tbody></table></div>
      <div class="row end" style="margin-top:12px"><span class="muted">${ok.length} ${trText('of')} ${plan.length} ${trText('matched')}</span><button class="primary" id="ps-go" ${ok.length ? '' : 'disabled'}>${trText('Publish')} ${ok.length}</button></div>` : '';
    if ($('#ps-go')) $('#ps-go').onclick = async (e) => {
      const b = e.target; b.disabled = true; $('#ps-msg').textContent = '';
      const kind = $('#ps-k').value; let n = 0; const bad = [];
      // one failed file does not stop the others; a payslip already there counts as done
      for (const r of ok) {
        if (r.done) { n += 1; continue; }
        try {
          const path = `${r.x.id}/payslip-${Date.now()}${n}.pdf`;
          const { error } = await sb.storage.from('hr-docs').upload(path, r.f, { upsert: false, contentType: 'application/pdf' });
          if (error) throw new Error(error.message);
          await q(sb.rpc('add_payslip', { pid: r.x.id, p_month: m0, p_kind: kind, path, size_bytes: r.f.size }));
          r.done = true; n += 1; b.textContent = `${trText('Publishing')} ${n}/${ok.length}`;
        } catch (err) {
          if (err?.code === '23505') { r.done = true; n += 1; continue; }
          bad.push(`${r.f.name}: ${plainError(err)}`);
        }
      }
      if (!bad.length) { sessionStorage.setItem('flash', `${n} ${trText('payslips published')}`); render(); return; }
      $('#ps-msg').innerHTML = `${n} ${esc(trText('published'))}. ${esc(trText('Not published'))}:<br>${bad.map(esc).join('<br>')}`; b.disabled = false;
    };
  };
}

// ---- Companies: the employers (PIB, MB) and which restaurants belong to each. The owner opens new restaurants here.
// Owners: rename, address, opening and last day, logo and colours of one restaurant.
function restaurantForm(r) {
  if (!isOwner()) return '';
  const t = { ...LAF, ...(r.theme || {}) };
  const f = (name, label, v, extra = 'type="text" maxlength="80"') => `<div><label>${trText(label)}<input name="${name}" ${extra} value="${esc(v || '')}"></label></div>`;
  return `<details class="rsset"><summary>${trText('Restaurant name, dates and look')}</summary><form class="rsform" data-id="${r.id}">
    <div class="two">${f('name', 'Name', r.name, 'type="text" required maxlength="80"')}${f('location', 'Location', r.location)}</div>
    <div class="two">${f('slug', 'Web address name', r.slug, 'type="text" maxlength="32" pattern="[a-z0-9-]+"')}${f('opening', 'Opens on', r.opening_date, 'type="date"')}</div>
    <div class="two">${f('closing', 'Last day open (closing)', r.closed_on, 'type="date"')}<div><label>${trText('Logo (PNG or JPG)')}<input name="logo" type="file" accept="image/png,image/jpeg,image/webp"></label></div></div>
    <div class="two">${f('header', 'Header colour', t.header, 'type="color"')}${f('text', 'Header text colour', t.text, 'type="color"')}</div>
    <div class="two">${f('accent', 'Button colour', t.accent, 'type="color"')}<div><label>${trText('Header style')}<select name="tone"><option value="light"${t.tone === 'light' ? ' selected' : ''}>${trText('Light')}</option><option value="dark"${t.tone === 'dark' ? ' selected' : ''}>${trText('Dark')}</option></select></label></div></div>
    <p class="muted" style="font-size:13px">${trText('After the last day the restaurant leaves the sign-in screen. Its records stay.')}</p>
    <p class="error" role="alert"></p><div class="row end"><button type="submit">${trText('Save restaurant')}</button></div></form></details>`;
}
// A logo is kept with the restaurant as a small picture.
async function logoData(file) {
  const bmp = await createImageBitmap(file).catch(() => { throw new Error(trText('This file is not a photo the app can read. Take the photo with the camera.')); });
  for (const max of [360, 240, 160]) {
    const k = Math.min(1, max / Math.max(bmp.width, bmp.height));
    const cv = document.createElement('canvas'); cv.width = Math.max(1, Math.round(bmp.width * k)); cv.height = Math.max(1, Math.round(bmp.height * k));
    cv.getContext('2d').drawImage(bmp, 0, 0, cv.width, cv.height);
    const url = cv.toDataURL('image/png');
    if (url.length <= 90000) return url;
  }
  throw new Error(trText('That photo is too large. Take it again with the camera.'));
}
async function showCompanySettings(params, slot, restPage = false) {
  const groupHr = !!me.is_group_hr || isOwner();
  const [cos, rests, setup] = await Promise.all([q(sb.from('companies').select('*').order('name')).catch(() => []),
    q(sb.from('restaurants').select('id, name, code, company_id, kind, active, latitude, card_terminals, standard_float, slug, location, opening_date, closed_on, theme').order('name')).catch(() => []),
    q(sb.rpc('restaurant_setup')).catch(() => null)]);
  // Setup steps per restaurant, so a new one is never half-open without anyone noticing.
  const rids = rests.filter((r) => r.kind !== 'head_office').map((r) => r.id);
  const [gms, heads, buds] = rids.length ? await Promise.all([
    q(sb.from('role_assignments').select('restaurant_id, role').eq('role', 'gm').in('restaurant_id', rids)).catch(() => []),
    allRows(() => sb.from('people').select('restaurant_id').in('restaurant_id', rids).eq('off_rota', false).is('end_date', null).order('id')).catch(() => []),
    q(sb.from('restaurant_budgets').select('restaurant_id').eq('month', monthStart(today())).in('restaurant_id', rids)).catch(() => []),
  ]) : [[], [], []];
  const count = (t, n) => trText(t).replace('{n}', n);
  const more = (x) => [
    [x.company, 'Company PIB, MB and who signs', 'group HR, above'],
    [x.team > 0 && !x.no_pay, x.no_pay ? count('Pay rates: {n} missing', x.no_pay) : 'Pay rates', 'People, on each person'],
    [x.team > 0 && !x.no_contract, x.no_contract ? count('Contract and CROSO: {n} missing', x.no_contract) : 'Contract and CROSO', 'group HR, on each person'],
    [x.team > 0 && !x.no_pin, x.no_pin ? count('PINs: {n} missing', x.no_pin) : 'PINs', 'the GM, on each person'],
    [x.team > 0 && !x.no_dob, x.no_dob ? count('Dates of birth: {n} missing', x.no_dob) : 'Dates of birth', 'group HR, on each person or in the import'],
    [x.rota, 'First rota published', 'the GM, on Rota'],
    [x.closed, 'First close of the day', 'the GM, on End of day'],
  ];
  const steps = (r) => [
    [!!gms.some((g) => g.restaurant_id === r.id), 'A GM with access', 'group HR, on the person page'],
    [heads.filter((h) => h.restaurant_id === r.id).length > 0, `Team added (${heads.filter((h) => h.restaurant_id === r.id).length})`, 'People'],
    [r.latitude != null, 'Clock-in location', 'the GM, in Settings'],
    [(r.card_terminals || []).length > 0 && r.standard_float != null, 'Card terminals and float', 'the GM, in Settings'],
    [buds.some((b) => b.restaurant_id === r.id), 'Budget for this month', 'People, under Budgets'],
    ...(setup?.[r.id] ? more(setup[r.id]) : []),
  ];
  slot.innerHTML = `${restPage ? '' : `
    <p class="lead" style="max-width:62ch">Each person is employed by one company. Payroll, CROSO and the bureau file go by company; cover in another company's restaurant is recharged at month end.</p>
    <div class="list">${cos.map((c) => `<form class="card co" data-id="${c.id}">
      <div class="two"><div><label>Company name</label><input name="name" required maxlength="120" value="${esc(c.name)}" ${groupHr ? '' : 'disabled'}></div>
        <div><label>Address</label><input name="address" maxlength="200" value="${esc(c.address || '')}" ${groupHr ? '' : 'disabled'}></div></div>
      <div class="two"><div><label>PIB (9 digits)</label><input name="pib" inputmode="numeric" pattern="[0-9]{9}" maxlength="9" value="${esc(c.pib || '')}" ${groupHr ? '' : 'disabled'}></div>
        <div><label>MB (8 digits)</label><input name="mb" inputmode="numeric" pattern="[0-9]{8}" maxlength="8" value="${esc(c.mb || '')}" ${groupHr ? '' : 'disabled'}></div></div>
      <div class="two"><div><label>${trText('Signs for the company')}</label><input name="signatory_name" maxlength="120" placeholder="${esc(trText('Full name'))}" value="${esc(c.signatory_name || '')}" ${groupHr ? '' : 'disabled'}></div>
        <div><label>${trText('Their title')}</label><input name="signatory_title" maxlength="80" placeholder="${esc(trText('e.g. Director'))}" value="${esc(c.signatory_title || '')}" ${groupHr ? '' : 'disabled'}></div></div>
      <div class="two"><div><label>${trText('Court city (after "u", e.g. Beogradu)')}</label><input name="court_city" maxlength="60" value="${esc(c.court_city || 'Beogradu')}" ${groupHr ? '' : 'disabled'}></div><div></div></div>
      <p class="muted" style="font-size:13px;margin:6px 0 0">${trText('Signs leave decisions and other letters. Needs written authority from the company.')}</p>
      <p class="muted" style="font-size:13px;margin:6px 0 0">Restaurants: ${rests.filter((r) => r.company_id === c.id).map((r) => esc(r.name)).join(', ') || 'none'}</p>
      ${groupHr ? '<div class="row end"><button type="submit">Save</button></div>' : ''}</form>`).join('')}</div>
    ${groupHr ? `<details class="card fold" style="margin-top:16px"><summary>Add a company</summary><form id="co-new">
      <div class="two"><div><label for="cn-n">Company name</label><input id="cn-n" required maxlength="120"></div><div><label for="cn-p">PIB</label><input id="cn-p" inputmode="numeric" pattern="[0-9]{9}" maxlength="9"></div></div>
      <div class="row end"><button type="submit">Add</button></div></form></details>` : ''}`}
    ${!restPage ? '' : `${isOwner() ? `<p><button type="button" id="rs-open" class="primary">${trText('Open a new restaurant')}</button></p>` : ''}<div class="list">${rests.filter((r) => r.kind !== 'head_office').map((r) => { if (r.closed_on && r.closed_on < today()) return `<div class="card"><b data-raw>${esc(r.name)}</b> <span class="muted">${trText('Closed')} ${fullDate(r.closed_on)}</span>${restaurantForm(r)}</div>`;
      const st = steps(r); const left = st.filter((x) => !x[0]).length;
      return `<details class="card fold"${left ? ' open' : ''}><summary><b data-raw>${esc(r.name)}</b> <span class="muted">${left ? trText(left === 1 ? '1 setup step left' : '{n} setup steps left').replace('{n}', left) : 'Ready'}</span></summary>
        ${r.opening_date && r.opening_date > today() ? `<p class="muted">${trText('Opens on')} ${fullDate(r.opening_date)}</p>` : ''}
        <ul class="plain setup">${st.map(([ok, t, who]) => `<li class="${ok ? 'good' : 'warn'}">${ok ? '✓' : '○'} ${esc(trText(t))}${ok ? '' : ` <span class="muted">· ${esc(trText(who))}</span>`}</li>`).join('')}</ul>${restaurantForm(r)}</details>`; }).join('')}</div>
    ${isOwner() ? `<details class="card fold" style="margin-top:16px" id="rs-box"><summary>Open a restaurant</summary><form id="rs-new">
      <div class="two"><div><label for="rn-n">Name</label><input id="rn-n" required maxlength="80" placeholder="e.g. Miya, Galerija"></div><div><label for="rn-c">Short code</label><input id="rn-c" required maxlength="16" placeholder="e.g. MIYA-GAL" style="text-transform:uppercase"></div></div>
      <div class="two"><div><label for="rn-s">Address name (team.lafayette.rs/…)</label><input id="rn-s" maxlength="32" pattern="[a-z0-9-]+" placeholder="e.g. miya"></div><div><label for="rn-l">Location</label><input id="rn-l" maxlength="60" placeholder="e.g. Galerija, Belgrade"></div></div>
      <label for="rn-d">${trText('Opens on')}</label><input id="rn-d" type="date">
      <label for="rn-co">Company</label><select id="rn-co"><option value="">A new company with the restaurant's name</option>${cos.map((c) => `<option value="${c.id}">${esc(c.name)}</option>`).join('')}</select>
      <p class="muted" style="font-size:13px">The restaurant starts with Floor, Bar and Kitchen. Its setup steps then show above: a GM, the team, clock-in location, terminals and float, and a budget. Logo and colours are set on its card.</p>
      <div class="row end"><button type="submit" class="primary">Open restaurant</button></div></form></details>` : ''}`}
    <p class="error co-m" role="alert"></p>`;
  if ($('#rs-open')) $('#rs-open').onclick = () => { $('#rs-box').open = true; $('#rn-n').focus(); $('#rs-box').scrollIntoView(); };
  slot.querySelectorAll('form.co').forEach((f) => { f.onsubmit = async (e) => {
    e.preventDefault(); $('.co-m', slot).textContent = '';
    const v = (n) => f.elements[n].value.trim() || null;
    try { await q(sb.from('companies').update({ name: v('name'), address: v('address'), pib: v('pib'), mb: v('mb'), signatory_name: v('signatory_name'), signatory_title: v('signatory_title'), court_city: v('court_city') || 'Beogradu' }).eq('id', f.dataset.id));
      sessionStorage.setItem('flash', 'Company saved.'); render(); } catch (err) { $('.co-m', slot).textContent = plainError(err); }
  }; });
  slot.querySelectorAll('form.rsform').forEach((f) => { f.onsubmit = async (e) => {
    e.preventDefault(); const b = e.submitter, m = f.querySelector('.error'); m.textContent = ''; if (b) b.disabled = true;
    const r = rests.find((x) => x.id === f.dataset.id), v = (n) => f.elements[n].value.trim() || null;
    try {
      const theme = { ...(r.theme || {}), header: v('header'), text: v('text'), accent: v('accent'), tone: v('tone') };
      if (f.elements.logo.files[0]) theme.logo = await logoData(f.elements.logo.files[0]);
      const changed = ['header', 'text', 'accent', 'tone', 'logo'].some((k) => theme[k] !== (r.theme || {})[k] && !(!(r.theme || {})[k] && theme[k] === LAF[k]));
      await q(sb.rpc('set_restaurant', { p_rid: r.id, p_name: v('name'), p_slug: v('slug'), p_location: v('location'), p_opening: v('opening'), p_closing: v('closing'), p_theme: changed ? theme : null }));
      FIRST_CLOSE = null; doorList = null; await loadMe(); sessionStorage.setItem('flash', trText('Saved.')); render();
    } catch (err) { m.textContent = trText(plainError(err)); if (b) b.disabled = false; }
  }; });
  if ($('#co-new')) $('#co-new').onsubmit = async (e) => {
    e.preventDefault();
    try { await q(sb.from('companies').insert({ name: $('#cn-n').value.trim(), pib: $('#cn-p').value.trim() || null })); sessionStorage.setItem('flash', 'Company added.'); render(); }
    catch (err) { $('.co-m', slot).textContent = plainError(err); }
  };
  if ($('#rs-new')) $('#rs-new').onsubmit = async (e) => {
    e.preventDefault(); const b = e.submitter; if (b) b.disabled = true;
    try {
      await q(sb.rpc('add_restaurant', { p_name: $('#rn-n').value, p_code: $('#rn-c').value, p_slug: $('#rn-s').value, p_location: $('#rn-l').value, p_company: $('#rn-co').value || null, p_opening: $('#rn-d').value || null }));
      sessionStorage.setItem('flash', trText('{x} is open in the app. Its setup steps are below.').replace('{x}', $('#rn-n').value.trim())); me = null; doorList = null; render();
    } catch (err) { $('.co-m', slot).textContent = plainError(err); if (b) b.disabled = false; }
  };
}

// ---- Exports: every HR file for any period
// One Exports page for Reporting and HR (decision: one place for each file). Sections follow what you can see:
// Reporting files for the restaurants you report on, HR files for the ones you do HR for, payroll on the Payroll tab.
async function showExports(params) {
  const cc = ccRestaurants(), hr = hrRestaurants();
  const all = cc.concat(hr.filter((r) => !cc.some((x) => x.id === r.id)));
  if (!all.length) { noAccessPage('Exports are for reporting and HR.'); return; }
  const want = params.get('r') || (groupKind() ? localStorage.getItem('hub_r') : currentRestaurant()?.id);
  const rsel = all.some((r) => r.id === want) ? want : (all.length > 1 ? 'all' : all[0].id);
  const pick = { mine: all, rsel, chosen: all.filter((r) => rsel === 'all' || r.id === rsel), rn: (id) => all.find((r) => r.id === id)?.name || '' };
  const per = hrPeriod(params, 'pm');
  const repIds = pick.chosen.filter((r) => cc.some((x) => x.id === r.id)).map((r) => r.id);
  const hrIds = pick.chosen.filter((r) => hr.some((x) => x.id === r.id)).map((r) => r.id);
  const REPORTING = [
    ['daily', 'Daily figures', 'One row per restaurant per day: sales without VAT, budget, last year, covers, average spend, hours, labour cost and %, cash and card differences.'],
    ['takings', 'Daily takings', 'Everything from End of day: Z report, VAT, payments, terminals, float, paid-outs, tips, voids, comps, discounts, refunds.'],
    ['dept', 'Labour by department', 'Hours and labour cost by department, with employer contributions (up to 6 months at a time).'],
  ];
  const HR_FILES = [
    ['staff', 'Staff list', 'Everyone employed at any time in the period: position, department, contract, dates, contact details, leave days and pay rate.'],
    ['moves', 'Starters and leavers', 'People who started or left in the period, with their checklist.'],
    ['hours', 'Hours, shift by shift', 'Every worked shift: start, end, break, hours, night and holiday hours, confirmed or not, no-shows.'],
    ['leave', 'Leave and absence requests', 'Every request that touches the period, with its status.'],
    ['items', 'Pay items', 'Advances, loans, deductions and bonuses dated in the period.'],
    ['letters', 'Leave decisions for payroll', 'Every leave decision (Rešenje) issued in the period, by company, with its number and whether the person received it.'],
  ];
  const card = ([k, t, d]) => `<div class="card item"><div class="t"><b>${t}</b><span class="muted">${d}</span></div><button data-x="${k}">Download CSV</button></div>`;
  view.innerHTML = `<p class="eyebrow">${inGroup ? 'Lafayette Group · ' : ''}${esc(rsel === 'all' ? trText('All restaurants') : pick.rn(rsel))}</p><h1>Exports</h1>
    ${hrFilters('/exports', pick, per)}
    ${hrIds.length ? `<h2>${trText('For the accountant')}</h2><div class="list"><a class="card item todo" href="#/hr/payroll?r=${encodeURIComponent(rsel)}"><div class="t"><b>${trText('Payroll')}</b><span class="muted">${trText('The payroll file is on the Payroll tab, next to the month it belongs to.')}</span></div><span class="chev">›</span></a></div>` : ''}
    ${repIds.length ? `<h2>${trText('Reports')}</h2><div class="list">${REPORTING.map(card).join('')}</div>` : ''}
    ${hrIds.length ? `<h2>HR</h2><div class="list">${HR_FILES.map(card).join('')}</div>` : ''}
    <p class="error" id="hx-m" role="alert"></p>
    <p class="muted" style="font-size:13px">CSV files open in Excel and Google Sheets with Serbian letters intact.</p>`;
  bindHrFilters('/exports', pick, per);
  const ids = hrIds, tag = `${per.from}-${per.to}`;
  const rn = pick.rn;
  const peopleIn = async () => (await allRows(() => sb.from('people').select('*').in('restaurant_id', ids).or(`end_date.is.null,end_date.gte.${per.from}`).order('full_name')))
    .filter((p) => !p.start_date || p.start_date <= per.to);
  const deptNames = async () => { const d = await q(sb.from('departments').select('id, name').in('restaurant_id', ids)); return (id) => d.find((x) => x.id === id)?.name || ''; };
  const run = {
    async staff() {
      const [ps, dn] = await Promise.all([peopleIn(), deptNames()]);
      const rates = await inChunks(ps.map((p) => p.id), (c) => sb.from('pay_rates').select('person_id, effective_from, hourly_rate, monthly_gross').in('person_id', c).eq('status', 'approved').lte('effective_from', per.to).order('effective_from', { ascending: false }));
      const rate = (id) => rates.find((r) => r.person_id === id);
      downloadCsv(`staff-${tag}.csv`, ['Restaurant', 'Name', 'Department', 'Position', 'Contract', 'Employee or casual', 'Start date', 'End date', 'Probation ends', 'Contract ends', 'Date of birth', 'Email', 'Phone', 'Leave days a year', 'Hourly rate', 'Monthly gross', 'Rate from'],
        ps.map((p) => [pick.rn(p.restaurant_id), p.full_name, dn(p.department_id), p.job_title, CONTRACT_LABEL[p.contract_type] || p.contract_type, p.employment_type, p.start_date, p.end_date, p.probation_end, p.contract_end, p.date_of_birth,
          /@(pin\.lafayette\.rs|test\.bottega\.invalid)$/.test(p.email || '') ? '' : p.email, p.phone, p.annual_leave_days == null ? '' : Number(p.annual_leave_days),
          rate(p.id)?.hourly_rate == null ? '' : Number(rate(p.id).hourly_rate), rate(p.id)?.monthly_gross == null ? '' : Number(rate(p.id).monthly_gross), rate(p.id)?.effective_from]));
    },
    async moves() {
      const [ps, dn] = await Promise.all([peopleIn(), deptNames()]);
      const mv = ps.filter((p) => (p.start_date && p.start_date >= per.from && p.start_date <= per.to) || (p.end_date && p.end_date >= per.from && p.end_date <= per.to));
      const ck = await inChunks(mv.map((p) => p.id), (c) => sb.from('person_checks').select('person_id, item, done_on').in('person_id', c)).catch(() => []);
      const done = (id, k) => ck.find((c) => c.person_id === id && c.item === k)?.done_on || '';
      const items = CHECKS.start.concat(CHECKS.leave);
      downloadCsv(`starters-leavers-${tag}.csv`, ['Restaurant', 'Name', 'Department', 'Position', 'Started or left', 'Date', ...items.map(([, l]) => l)],
        mv.flatMap((p) => [p.start_date >= per.from && p.start_date <= per.to ? 'Started' : null, p.end_date && p.end_date >= per.from && p.end_date <= per.to ? 'Left' : null].filter(Boolean)
          .map((w) => [pick.rn(p.restaurant_id), p.full_name, dn(p.department_id), p.job_title, w, w === 'Started' ? p.start_date : p.end_date, ...items.map(([k]) => done(p.id, k))])));
    },
    async hours() {
      const [h, d] = await Promise.all([
        allRows(() => sb.from('hours').select('id, restaurant_id, person_id, work_date, start_at, end_at, break_min, source, confirmed_by, no_show, note').in('restaurant_id', ids).gte('work_date', per.from).lte('work_date', per.to).order('work_date').order('id')),
        allRows(() => sb.from('hours_detail').select('id, hours, night_hours, holiday_hours').in('restaurant_id', ids).gte('work_date', per.from).lte('work_date', per.to).order('id')),
      ]);
      const [ps, dn] = await Promise.all([inChunks([...new Set(h.map((x) => x.person_id))], (c) => sb.from('people').select('id, full_name, department_id, job_title').in('id', c)), deptNames()]);
      const pp = (id) => ps.find((p) => p.id === id) || {}, dd = (id) => d.find((x) => x.id === id) || {};
      const tm = (t) => (t ? String(t).slice(11, 16) : '');
      downloadCsv(`hours-${tag}.csv`, ['Restaurant', 'Date', 'Name', 'Department', 'Position', 'Start', 'End', 'Unpaid break, min', 'Hours', 'Night hours', 'Holiday hours', 'Confirmed', 'No-show', 'From', 'Note'],
        h.map((x) => [pick.rn(x.restaurant_id), x.work_date, pp(x.person_id).full_name, dn(pp(x.person_id).department_id), pp(x.person_id).job_title, tm(x.start_at), tm(x.end_at), x.break_min,
          dd(x.id).hours == null ? '' : Number(dd(x.id).hours), dd(x.id).night_hours == null ? '' : Number(dd(x.id).night_hours), dd(x.id).holiday_hours == null ? '' : Number(dd(x.id).holiday_hours),
          x.confirmed_by ? 'Yes' : 'No', x.no_show ? 'Yes' : '', x.source, x.note]));
    },
    async leave() {
      const rs = await withHealth(await allRows(() => sb.from('requests').select('id, restaurant_id, person_id, kind, start_date, end_date, status, note, decline_reason, created_at, decided_at').in('restaurant_id', ids).neq('kind', 'swap').lte('start_date', per.to).gte('end_date', per.from).order('start_date')));
      const ps = await inChunks([...new Set(rs.map((x) => x.person_id))], (c) => sb.from('people').select('id, full_name').in('id', c));
      const nm = (id) => ps.find((p) => p.id === id)?.full_name || '';
      downloadCsv(`leave-requests-${tag}.csv`, ['Restaurant', 'Name', 'Type', 'From', 'To', 'Status', 'Doctor\'s note', 'Note', 'Reason declined', 'Asked on', 'Answered on'],
        rs.map((r) => [pick.rn(r.restaurant_id), nm(r.person_id), REQ_LABEL[r.kind] || r.kind, r.start_date, r.end_date, r.status, r.kind === 'sick' && r.doctor_note != null ? (r.doctor_note ? 'Yes' : 'No') : '', r.note, r.decline_reason, (r.created_at || '').slice(0, 10), (r.decided_at || '').slice(0, 10)]));
    },
    async letters() {
      const ls = await allRows(() => sb.from('leave_letters').select('restaurant_id, number, version, issued_at, data, received_at, received_how, voided_at, void_reason').in('restaurant_id', ids).gte('issued_at', per.from).lte('issued_at', per.to + 'T23:59:59').order('issued_at').order('number'));
      const pt = { first: 'First part', second: 'Second part', whole: 'Whole' };
      downloadCsv(`leave-decisions-${tag}.csv`, ['Company', 'Restaurant', 'Number', 'Name', 'Position', 'From', 'To', 'Working days', 'Of which last year', 'Part', 'Approved by', 'Approved on', 'Received', 'Received how', 'Replaced'],
        ls.map((l) => { const d = l.data || {}; return [d.company?.name || '', pick.rn(l.restaurant_id), l.number, d.person, d.job_title, d.start, d.end, d.days, d.from_last_year || 0, pt[d.part] || '', d.approved_by, d.approved_on, (l.received_at || '').slice(0, 10), l.received_how || '', l.voided_at ? `${srDateCsv(l.voided_at.slice(0, 10))} ${srLabel(l.void_reason || '')}` : '']; }));
    },
    async items() {
      const it = await allRows(() => sb.from('pay_changes').select('restaurant_id, person_id, kind, amount, monthly_installment, effective_date, status, decision_ref, consent, note').in('restaurant_id', ids).neq('kind', 'rate_change').gte('effective_date', per.from).lte('effective_date', per.to).order('effective_date'));
      const ps = await inChunks([...new Set(it.map((x) => x.person_id))], (c) => sb.from('people').select('id, full_name').in('id', c));
      const nm = (id) => ps.find((p) => p.id === id)?.full_name || '';
      downloadCsv(`pay-items-${tag}.csv`, ['Restaurant', 'Name', 'Type', 'Date', 'Amount', 'Per month', 'Status', 'Decision number', 'Consent', 'Note'],
        it.map((i) => [pick.rn(i.restaurant_id), nm(i.person_id), PAY_KIND[i.kind] || i.kind, i.effective_date, Number(i.amount), i.monthly_installment == null ? '' : Number(i.monthly_installment), ({ pending: 'Waiting', approved: 'Approved', rejected: 'Declined' })[i.status] || i.status, i.decision_ref, i.consent ? 'Yes' : '', i.note]));
    },
    async daily() {
      let rows = await reportRows(per.from, per.to, repIds);
      if (rows.failed.length) rows = await reportRows(per.from, per.to, repIds);
      // a file that looks complete and is not would be added up as if it were: none at all instead
      if (rows.failed.length) throw new Error(trText('No file made: the figures for {x} did not load. Try again in a minute.').replace('{x}', rows.failed.join(', ')));
      downloadCsv(`daily-${tag}.csv`, ['Restaurant', 'Date', 'Closed', 'Sales without VAT', 'Budget', 'Last year', 'Covers', 'Average spend', 'Hours', 'Hours not confirmed', 'Labour cost', 'Labour %', 'Labour target %', 'Cash difference', 'Card difference', 'Tips'],
        rows.map((r) => [rn(r.restaurant_id), r.business_date, r.pre ? 'pre-opening' : r.closed ? 'yes' : 'no', r.net_sales, r.budget_sales, r.ly_sales, r.covers, r.avg_spend, r.hours, r.unconfirmed_hours, r.labour_cost, r.labour_pct, r.labour_target, r.cash_diff, r.card_diff, r.tips]));
    },
    async takings() {
      const rows = await allRows(() => sb.from('daily_closes').select('*').in('restaurant_id', repIds).gte('business_date', per.from).lte('business_date', per.to).order('business_date').order('id'));
      downloadCsv(`takings-${tag}.csv`, ['Restaurant', 'Date', 'Z report', 'Sales incl. VAT', 'VAT 20%', 'VAT 10%', 'Sales without VAT', 'Covers', 'Cash (POS)', 'Cards (POS)', 'Other payments', 'Other payments: what and reference',
        'Card terminals', 'Float', 'Paid-outs', 'Paid-out reason', 'Card tips paid in cash', 'Cash counted', 'Cash difference', 'Card difference', 'Sales minus payments', 'Why payments differ', 'Cash tips', 'Card tips', 'Voids', 'Comps', 'Discounts', 'Refunds'],
        rows.map((c) => [rn(c.restaurant_id), c.business_date, c.z_number, c.net_sales, c.vat_20, c.vat_10, c.sales_ex_vat, c.covers, c.cash_expected, c.card_payments, c.other_payments, c.other_payments_note, c.card_terminal,
          c.float_amount, c.paid_outs, c.paid_out_reason, c.tips_paid_cash, c.cash_counted, c.cash_diff, c.card_diff, c.pay_gap, c.pay_gap_reason, c.cash_tips, c.card_tips, c.voids, c.comps, c.discounts, c.refunds]));
    },
    async dept() {
      const rows = (await deptRows(per.from, per.to)).filter((x) => repIds.includes(x.restaurant_id));
      downloadCsv(`labour-by-department-${tag}.csv`, ['Restaurant', 'Department', 'Area', 'People', 'Hours confirmed', 'Hours not confirmed', 'Labour cost incl. contributions'],
        rows.map((x) => [x.restaurant, x.department || 'No department', x.section, x.people, Number(x.hours), Number(x.unconfirmed_hours), x.labour_cost == null ? '' : Number(x.labour_cost)]));
    },
  };
  view.querySelectorAll('[data-x]').forEach((b) => { b.onclick = async () => {
    const label = b.textContent; b.disabled = true; b.textContent = 'Preparing…'; $('#hx-m').textContent = '';
    try { await run[b.dataset.x](); } catch (err) { $('#hx-m').textContent = plainError(err); } finally { b.disabled = false; b.textContent = label; }
  }; });
}

// ------------------------------------------------------------------ control centre: tabs, smart filters, deeper reports
// Four tabs (decision 3). Ranking, Forecast and Team come back when restaurant 4-5 opens; their pages still answer old links.
const CC_TABS = [['/cc', 'Overview'], ['/cc/labour', 'Labour'], ['/cc/cash', 'Cash'], ['/cc/audits', 'Audits']];
// The same five periods everywhere (Reporting and HR): quarters and years go through Pick dates.
const CC_PERIODS = [['y', 'Yesterday'], ['lw', 'Last week'], ['mtd', 'This month'], ['lm', 'Last month'], ['c', 'Pick dates']];
const clamp = (v, a = 0, b = 100) => Math.max(a, Math.min(b, v));
const hoursBetween = (a, b) => (a && b ? (Date.parse(b.replace(' ', 'T')) - Date.parse(a.replace(' ', 'T'))) / 36e5 : 0);
const belgradeTime = (ts) => new Date(ts).toLocaleString('sv-SE', { timeZone: 'Europe/Belgrade' });
const WEEKDAYS = ['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday'];
const wdIndex = (s) => (parseYmd(s).getDay() + 6) % 7;

async function ccState(params) {
  const mine = ccRestaurants();
  // Decision 5: last week (Monday to Sunday) by default. The period and restaurant chosen last are remembered across both hubs.
  const saved = params.get('p') ? null : localStorage.getItem('hub_p');
  const p = CC_PERIODS.some(([k]) => k === (params.get('p') || saved)) ? (params.get('p') || saved) : 'lw';
  if (params.get('p') && params.get('p') !== 'c') localStorage.setItem('hub_p', params.get('p'));
  const wantR = params.get('r') || (params.has('r') ? null : groupKind() ? localStorage.getItem('hub_r') : currentRestaurant()?.id);
  const rsel = mine.some((r) => r.id === wantR) ? wantR : 'all';
  if (params.has('r')) localStorage.setItem('hub_r', params.get('r'));
  const vs = params.get('vs') === 'ly' ? 'ly' : 'prev';
  const [from, to, pFrom, pTo, label, vsLabel] = periodRange(p, params, vs);
  const chosen = mine.filter((r) => rsel === 'all' || r.id === rsel);
  const depts = chosen.length ? await q(sb.from('departments').select('id, restaurant_id, name, section').in('restaurant_id', chosen.map((r) => r.id)).order('sort_order')).catch(() => []) : [];
  const names = [...new Set(depts.map((d) => d.name))];
  const dept = names.some((n) => fold(n) === params.get('d')) ? params.get('d') : 'all';
  return { mine, p: p === 'c' && from === undefined ? 'lw' : p, rsel, vs, only: params.get('only') === '1', dept, depts, deptNames: names, from, to, pFrom, pTo, label, vsLabel, chosen,
    ids: chosen.map((r) => r.id), rn: (id) => mine.find((r) => r.id === id)?.name || '',
    deptOk: (deptId) => dept === 'all' || fold(depts.find((d) => d.id === deptId)?.name || '') === dept,
    seesPay: chosen.some((r) => isHrOf(r.id)) };
}
function ccHash(path, st, o = {}) {
  const x = { p: st.p, r: st.rsel, vs: st.vs, d: st.dept, only: st.only ? '1' : '', f: st.from, t: st.to, ...o };
  if (x.p !== 'c') { x.f = ''; x.t = ''; }
  const qs = Object.entries(x).filter(([k, v]) => v && !(k === 'vs' && v === 'prev') && !(k === 'd' && v === 'all') && !(k === 'r' && v === 'all'))
    .map(([k, v]) => `${k}=${encodeURIComponent(v)}`).join('&');
  return `#${path}${qs ? '?' + qs : ''}`;
}
const savedViews = () => { try { return JSON.parse(localStorage.getItem('cc_views') || '[]').filter((v) => v && typeof v.n === 'string' && /^#\/cc/.test(v.h)); } catch { return []; } };
const ccTabs = (path, st) => `<nav class="hrtabs" aria-label="Reports">${CC_TABS.map(([h, t]) => `<a href="${ccHash(h, st)}"${h === path ? ' class="on" aria-current="page"' : ''}>${trText(t)}</a>`).join('')}</nav>`;
function ccBar(path, st, { dept = false, only = true, compare = true } = {}) {
  const views = savedViews();
  return `${ccTabs(path, st)}
    <div class="ccbar">
      <div class="ccline"><div><label for="cb-p">Period</label><select id="cb-p">${CC_PERIODS.map(([k, t]) => `<option value="${k}"${st.p === k ? ' selected' : ''}>${t}</option>`).join('')}</select></div>
        ${st.mine.length > 1 && !groupKind() ? `<div><label for="cb-r">Restaurant</label><select id="cb-r"><option value="all">All restaurants</option>${st.mine.map((r) => `<option value="${r.id}"${r.id === st.rsel ? ' selected' : ''}>${esc(r.name)}</option>`).join('')}</select></div>` : ''}</div>
      <div class="hf-dates" ${st.p === 'c' ? '' : 'hidden'}><div><label for="cb-f">From</label><input type="date" id="cb-f" value="${st.from}" max="${today()}"></div><div><label for="cb-t">To</label><input type="date" id="cb-t" value="${st.to}" max="${today()}"></div><button type="button" id="cb-go">Show</button></div>
      <details class="morefilters"${st.vs !== 'prev' || st.dept !== 'all' || st.only ? ' open' : ''}><summary>More filters</summary><div class="ccsel">
        ${compare ? `<div><label for="cb-vs">Compare with</label><select id="cb-vs"><option value="prev">The period before</option><option value="ly"${st.vs === 'ly' ? ' selected' : ''}>Same time last year</option></select></div>` : ''}
        ${dept && st.deptNames.length ? `<div><label for="cb-d">Department</label><select id="cb-d"><option value="all">All departments</option>${st.deptNames.map((n) => `<option value="${esc(fold(n))}"${fold(n) === st.dept ? ' selected' : ''}>${esc(n)}</option>`).join('')}</select></div>` : ''}
        ${only ? `<label class="check"><input type="checkbox" id="cb-only"${st.only ? ' checked' : ''}> Only problems</label>` : ''}
      </div>
      <div class="views" aria-label="Saved views">${views.map((v, i) => `<span class="chip"><a href="${esc(v.h)}">${esc(v.n)}</a><button type="button" data-rmv="${i}" aria-label="Remove saved view ${esc(v.n)}">×</button></span>`).join('')}
        <button type="button" class="link" id="cb-save">Save this view</button>
        <span id="cb-savebox" hidden><input id="cb-name" maxlength="30" placeholder="Name, e.g. Kitchen last month" aria-label="Name for this view"><button type="button" id="cb-ok">Save</button></span></div></details>
    </div>
    <p class="muted" style="margin:6px 0 20px"><span>${trText(st.label)}</span>: <span>${dayLabel(st.from)}${st.from !== st.to ? ' – ' + dayLabel(st.to) : ''}.</span>${compare ? ` <span>${esc(comparedWith(st.vsLabel))}</span>` : ''}</p>`;
}
function bindCcBar(path, st) {
  $('#cb-p').onchange = (e) => {
    if (e.target.value === 'c') { view.querySelector('.ccbar .hf-dates').hidden = false; $('#cb-f').focus(); return; }
    go(ccHash(path, st, { p: e.target.value }));
  };
  if ($('#cb-go')) $('#cb-go').onclick = () => {
    const f = $('#cb-f').value, t = $('#cb-t').value;
    if (!isYmd(f) || !isYmd(t) || f > t) { $('#cb-f').setAttribute('aria-invalid', 'true'); $('#cb-f').focus(); return; }
    go(ccHash(path, st, { p: 'c', f, t }));
  };
  if ($('#cb-r')) $('#cb-r').onchange = (e) => go(ccHash(path, st, { r: e.target.value, d: 'all' }));
  if ($('#cb-vs')) $('#cb-vs').onchange = (e) => go(ccHash(path, st, { vs: e.target.value }));
  if ($('#cb-d')) $('#cb-d').onchange = (e) => go(ccHash(path, st, { d: e.target.value }));
  if ($('#cb-only')) $('#cb-only').onchange = (e) => go(ccHash(path, st, { only: e.target.checked ? '1' : '' }));
  $('#cb-save').onclick = () => { $('#cb-savebox').hidden = false; $('#cb-save').hidden = true; $('#cb-name').focus(); };
  const save = () => {
    const n = $('#cb-name').value.trim(); if (!n) { $('#cb-name').focus(); return; }
    const v = savedViews().filter((x) => x.n !== n); v.push({ n, h: ccHash(path, st) });
    localStorage.setItem('cc_views', JSON.stringify(v.slice(-8))); sessionStorage.setItem('flash', `View "${n}" saved. It is on this device only.`); render();
  };
  $('#cb-ok').onclick = save;
  $('#cb-name').onkeydown = (e) => { if (e.key === 'Enter') { e.preventDefault(); save(); } };
  view.querySelectorAll('[data-rmv]').forEach((b) => { b.onclick = () => { const v = savedViews(); v.splice(Number(b.dataset.rmv), 1); localStorage.setItem('cc_views', JSON.stringify(v)); render(); }; });
}
const ccHead = (st, title) => `<p class="eyebrow">${esc(st.rsel === 'all' ? (st.mine.length > 1 ? trText('All restaurants') : st.mine[0]?.name || '') : st.rn(st.rsel))}</p><div class="row titlerow"><h1>${title}</h1><span class="spacer"></span>${exportsBtn(st.rsel === 'all' ? '' : st.rsel)}</div>`;
// A part of a Reports page: closed until wanted, then loaded once into its own box. ?open=<key> opens it.
function ccSections(params, list) {
  view.insertAdjacentHTML('beforeend', list.map(([key, title]) => `<details class="card fold ccsec" data-sec="${key}"><summary>${esc(trText(title))}</summary><div class="secb"></div></details>`).join(''));
  for (const [key, , draw] of list) {
    const d = view.querySelector(`details[data-sec="${key}"]`), box = d.querySelector('.secb');
    const load = async () => {
      if (d.dataset.done) return; d.dataset.done = '1';
      box.innerHTML = `<p class="muted">${trText('Loading…')}</p>`;
      try { await draw(params, box); if (inGroup) tableDownloads(route().path); }
      catch (e) { console.error(e); box.innerHTML = `<p class="error" role="alert">${esc(plainError(e))}</p>`; }
    };
    d.addEventListener('toggle', () => { if (d.open) load(); });
    if (params.get('open') === key) { d.open = true; load().then(() => d.scrollIntoView({ block: 'start' })); }
  }
}
const flagCell = (bad, text) => `<td class="n ${bad ? 'bad' : ''}">${text}</td>`;
const scoreBar = (v) => v == null ? '–' : `<span class="dbar score"><i style="width:${clamp(v).toFixed(0)}%"></i></span> ${Math.round(v)}`;
async function ccPeople(ids) {
  return allRows(() => sb.from('people').select('id, restaurant_id, full_name, department_id, job_title, start_date, end_date, work_days').in('restaurant_id', ids).order('id'));
}

// ---- Weekly digest: last full week (Monday to Sunday) against the week before
function weeklyDigest(rows, st, seesPay) {
  const mon = addDays(monday(businessDay()), -7), sun = addDays(mon, 6);
  const wk = rows.filter((r) => r.business_date >= mon && r.business_date <= sun), before = rows.filter((r) => r.business_date < mon);
  if (!wk.length) return '';
  const pMon = addDays(mon, -7), mw = (x, y) => matchClosed(x, y.filter((r) => r.business_date >= pMon), mon, pMon);
  const a = totals(wk), b = totals(before), wm = mw(wk, before), d = delta(totals(wm.a).sales, totals(wm.b).sales);
  const lines = [];
  lines.push(`Sales ${rsd(a.sales)} RSD${d == null ? '' : `, ${d >= 0 ? 'up' : 'down'} ${Math.abs(d).toFixed(1)}% on the week before${wm.n < wm.of ? ` (${closedNote(wm)})` : ''}`}. ${rsd(a.covers)} covers, average spend ${rsd(a.avg)} RSD.`);
  if (st.chosen.length > 1) {
    const per = st.chosen.map((r) => { const x = mw(wk.filter((z) => z.restaurant_id === r.id), before.filter((z) => z.restaurant_id === r.id)); return { r, d: delta(totals(x.a).sales, totals(x.b).sales) }; }).filter((x) => x.d != null).sort((x, y) => y.d - x.d);
    if (per.length > 1) lines.push(`Best: ${esc(per[0].r.name)} (${per[0].d >= 0 ? '+' : ''}${per[0].d.toFixed(1)}%). Weakest: ${esc(per[per.length - 1].r.name)} (${per[per.length - 1].d >= 0 ? '+' : ''}${per[per.length - 1].d.toFixed(1)}%).`);
  }
  if (seesPay && a.labourPct != null) lines.push(`Labour ${pct(a.labourPct)} of sales (target ${LABOUR_TARGET}%)${b.labourPct != null ? Math.abs(a.labourPct - b.labourPct) < 0.05 ? ', the same as the week before' : `, ${a.labourPct > b.labourPct ? 'up' : 'down'} from ${pct(b.labourPct)} the week before` : ''}.`);
  const open = wk.filter((r) => !r.closed && !r.pre).length, cash = wk.filter((r) => Number(r.cash_diff) || Number(r.card_diff)).length, unc = sum(wk, 'unconfirmed_hours');
  const todo = [open && trText(open === 1 ? '1 day not closed' : '{n} days not closed').replace('{n}', open), cash && trText(cash === 1 ? '1 day with a cash or card difference' : '{n} days with a cash or card difference').replace('{n}', cash), unc > 0 && trText('{n} hours not confirmed').replace('{n}', n2(unc))].filter(Boolean);
  lines.push(todo.length ? `To look at: ${todo.join(', ')}.` : 'Every day closed, no cash or card differences, all hours confirmed.');
  const by = [0, 1, 2, 3, 4, 5, 6].map((i) => sum(wk.filter((r) => r.closed && wdIndex(r.business_date) === i), 'net_sales'));
  const top = by.indexOf(Math.max(...by));
  if (by[top] > 0) lines.push(`Busiest day ${WEEKDAYS[top]} with ${rsd(by[top])} RSD.`);
  return `<section class="digest"><div class="row"><h2 style="margin:0">Last week</h2><span class="muted">${dayLabel(mon)} – ${dayLabel(sun)}</span></div><ul>${lines.map((l) => `<li>${l}</li>`).join('')}</ul></section>`;
}

// ---- Ranking: one score per restaurant from four things a GM controls
async function showCCRank(params, slot) {
  const st = await ccState(params); if (!st.mine.length) return;
  await loadFirstCloses();
  const [rep, prev, closes, aud] = await Promise.all([
    reportRows(st.from, st.to, st.ids), reportRows(st.pFrom, st.pTo, st.ids),
    allRows(() => sb.from('daily_closes').select('restaurant_id, business_date, closed_at').in('restaurant_id', st.ids).gte('business_date', st.from).lte('business_date', st.to).order('business_date')),
    q(sb.rpc('audit_scores', { d_from: st.from, d_to: st.to })).catch(() => []),
  ]);
  const rows = st.chosen.map((r) => {
    const now = rep.filter((x) => x.restaurant_id === r.id), a = totals(now), b = totals(prev.filter((x) => x.restaurant_id === r.id));
    const cl = now.filter((x) => x.closed), due = now.filter((x) => x.business_date < businessDay() && sinceFirst(x)).length;
    const bud = sum(cl, 'budget_sales'), budPct = bud ? 100 * sum(cl, 'net_sales') / bud : null, growth = (() => { const x = matchClosed(now, prev.filter((z) => z.restaurant_id === r.id), st.from, st.pFrom); return delta(totals(x.a).sales, totals(x.b).sales); })();
    const tgt = now.find((x) => x.labour_target != null)?.labour_target ?? LABOUR_TARGET;
    const issues = cl.filter((x) => cashOff(x) || Number(x.signoffs_refused)).length;
    const onTime = closes.filter((c) => c.restaurant_id === r.id && sinceFirst(c) && c.closed_at && belgradeTime(c.closed_at) <= `${addDays(c.business_date, 1)} 11:00:00`).length;
    const s = { sales: budPct != null ? clamp(50 + (budPct - 100) * 5) : growth != null ? clamp(50 + growth * 5) : null,
      labour: a.labourPct != null ? clamp(100 - Math.max(0, a.labourPct - tgt) * 10) : null,
      cash: cl.length ? 100 * (1 - issues / cl.length) : null, time: due ? 100 * onTime / due : null };
    // HR phase 4: the average audit score in the period, when the restaurant does audits in the app.
    // fresh board I (owner decision 6): self-checks stay out of Ranking until independent audits start
    // a critical failure counts as 0 and audits with low coverage are left out (rank_score)
    const au = aud.filter((x) => x.restaurant_id === r.id && !x.self_check && x.rank_audits), auN = au.reduce((x, y) => x + y.rank_audits, 0);
    s.audit = auN ? au.reduce((x, y) => x + Number(y.rank_score) * y.rank_audits, 0) / auN : null;
    const auFail = aud.some((x) => x.restaurant_id === r.id && !x.self_check && x.crit_fails);
    const parts = Object.values(s).filter((v) => v != null);
    return { r, a, auFail, budPct, growth, tgt, issues, cl: cl.length, onTime, due, s, score: parts.length ? parts.reduce((x, y) => x + y, 0) / parts.length : null };
  }).sort((x, y) => (y.score ?? -1) - (x.score ?? -1));
  const shown = rows.filter((x) => !st.only || (x.score != null && x.score < 70));
  slot.innerHTML = `${repFailNote(rep, prev)}
    ${st.chosen.length < 2 ? '<div class="notice">Pick All restaurants to compare them. One restaurant is scored on its own here.</div>' : ''}
    ${shown.length ? `<div class="grid-wrap"><table class="board"><thead><tr><th class="n">#</th><th>Restaurant</th><th>Score</th><th class="n">Sales vs budget</th><th class="n">Labour vs target</th><th class="n">Cash right</th><th class="n">Closed by 11:00</th><th class="n">Audits</th><th class="n">Sales, RSD</th><th class="n">vs before</th></tr></thead><tbody>
      ${shown.map((x) => `<tr><td class="n">${rows.indexOf(x) + 1}</td><td><a href="${ccHash('/cc', st, { r: x.r.id })}">${esc(x.r.name)}</a></td><td class="${x.score != null && x.score < 70 ? 'bad' : ''}">${scoreBar(x.score)}</td>
        <td class="n ${x.budPct != null && x.budPct < 100 ? 'bad' : ''}">${x.budPct != null ? pct(x.budPct, 0) : x.growth != null ? `<span class="muted">no budget,</span> ${x.growth >= 0 ? '+' : ''}${x.growth.toFixed(1)}%` : '–'}</td>
        <td class="n ${x.a.labourPct != null && x.a.labourPct > x.tgt ? 'bad' : ''}">${x.a.labourPct != null ? `${pct(x.a.labourPct)} / ${x.tgt}%` : '–'}</td>
        <td class="n ${x.issues ? 'bad' : ''}">${x.cl ? `${x.cl - x.issues}/${x.cl}` : '–'}</td><td class="n ${x.due && x.onTime < x.due ? 'warn' : ''}">${x.due ? `${x.onTime}/${x.due}` : '–'}</td>
        <td class="n ${x.auFail || (x.s.audit != null && x.s.audit < 80) ? 'bad' : ''}">${x.s.audit != null ? pctTxt(x.s.audit) : '–'}${x.auFail ? ` <small>${trText('Failed - critical')}</small>` : ''}</td><td class="n">${rsd(x.a.sales)}</td><td class="n ${x.growth == null ? '' : x.growth >= 0 ? 'good' : 'bad'}">${x.growth == null ? '–' : (x.growth >= 0 ? '+' : '') + x.growth.toFixed(1) + '%'}</td></tr>`).join('')}</tbody></table></div>`
      : '<div class="ok">No restaurant scores under 70.</div>'}
    <p class="muted" style="font-size:13px">${trText("The score is the average of four parts, each out of 100 (five where the restaurant does audits in the app: the average audit score): sales against budget (100% of budget = 50, each point above or below moves it by 5; without a budget, growth on {x}), labour cost against the restaurant's target (10 off for each point over), days with the cash and cards right (within the cash tolerance), and days closed by 11:00 the next morning. Under 70 is flagged.").replace('{x}', trText(st.vsLabel))}${st.seesPay ? '' : ` ${trText('Labour cost is only in the score for those who see pay.')}`} ${trText('In the Audits column a critical failure counts as 0, and audits with low coverage are left out.')}</p>`;
}

// ---- Labour: rota against what was worked, overtime and premiums, people on duty by hour
async function showCCLabour(params) {
  const st = await ccState(params); if (!st.mine.length) { return noAccess(); }
  const span = (b) => b.in('restaurant_id', st.ids).gte('work_date', st.from).lte('work_date', st.to).order('id');
  const [shifts, hrs, hd, people, rep] = await Promise.all([
    allRows(() => span(sb.from('shifts').select('id, restaurant_id, person_id, department_id, work_date, start_at, end_at, break_min').eq('kind', 'work'))),
    allRows(() => span(sb.from('hours').select('id, restaurant_id, person_id, work_date, start_at, end_at, no_show'))),
    allRows(() => span(sb.from('hours_detail').select('id, restaurant_id, person_id, work_date, hours, night_hours, holiday_hours, confirmed_by'))),
    ccPeople(st.ids), reportRows(st.from, st.to, st.ids),
  ]);
  const pers = (id) => people.find((p) => p.id === id) || {};
  const deptOfShift = (s) => s.department_id || pers(s.person_id).department_id;
  const dName = (id) => st.depts.find((d) => d.id === id)?.name || 'No department';
  const sh = shifts.filter((s) => st.deptOk(deptOfShift(s))), hdF = hd.filter((h) => st.deptOk(pers(h.person_id).department_id)), hrF = hrs.filter((h) => st.deptOk(pers(h.person_id).department_id));
  // 1 rota against actual, per restaurant and department
  const key = (rid, did) => `${rid}|${did || ''}`, grp = {};
  const g = (rid, did) => (grp[key(rid, did)] ||= { rid, did, planned: 0, actual: 0, noShow: 0, unplanned: 0 });
  for (const s of sh) g(s.restaurant_id, deptOfShift(s)).planned += Math.max(0, hoursBetween(s.start_at, s.end_at) - (Number(s.break_min) || 0) / 60);
  for (const h of hdF) g(h.restaurant_id, pers(h.person_id).department_id).actual += Number(h.hours) || 0;
  const planned = new Set(sh.map((s) => `${s.person_id}|${s.work_date}`));
  for (const h of hrF) { const x = g(h.restaurant_id, pers(h.person_id).department_id); if (h.no_show) x.noShow++; else if (!planned.has(`${h.person_id}|${h.work_date}`)) x.unplanned++; }
  const rva = Object.values(grp).map((x) => ({ ...x, diff: x.actual - x.planned, dp: x.planned ? 100 * (x.actual - x.planned) / x.planned : null }))
    .sort((a, b) => st.rn(a.rid).localeCompare(st.rn(b.rid)) || dName(a.did).localeCompare(dName(b.did)));
  const rvaBad = (x) => (x.dp != null && Math.abs(x.dp) > 10) || x.noShow > 0;
  const rvaShown = rva.filter((x) => !st.only || rvaBad(x));
  // 2 overtime and premiums per person (overtime = over 40 h in a Monday-to-Sunday week, inside the period)
  const per = {};
  for (const h of hdF.filter((x) => x.confirmed_by)) {
    const x = (per[h.person_id] ||= { pid: h.person_id, rid: h.restaurant_id, hours: 0, night: 0, hol: 0, weeks: {} });
    x.hours += Number(h.hours) || 0; x.night += Number(h.night_hours) || 0; x.hol += Number(h.holiday_hours) || 0;
    const w = monday(h.work_date); x.weeks[w] = (x.weeks[w] || 0) + (Number(h.hours) || 0);
  }
  for (const x of Object.values(per)) x.ot = Object.values(x.weeks).reduce((a, v) => a + Math.max(0, v - 40), 0);
  // Hours only: the cost of these premiums is priced once, by the database, in labour and payroll (rate on the day, seniority, part-time rules).
  const prem = Object.values(per).filter((x) => x.ot + x.night + x.hol > 0 && (!st.only || x.ot > 0))
    .sort((a, b) => b.ot - a.ot || (b.ot + b.night + b.hol) - (a.ot + a.night + a.hol));
  const weeks = [...new Set(hdF.map((h) => monday(h.work_date)))].sort();
  const wkRows = weeks.map((w) => { const rs = hdF.filter((h) => monday(h.work_date) === w);
    const ot = Object.values(per).reduce((a, x) => a + Math.max(0, (x.weeks[w] || 0) - 40), 0);
    return { w, hours: sum(rs, 'hours'), night: sum(rs, 'night_hours'), hol: sum(rs, 'holiday_hours'), ot }; });
  // 3 people on duty by hour of the day, averaged per weekday
  const grid = WEEKDAYS.map(() => Array(24).fill(0)), nDays = Array(7).fill(0);
  for (let d = st.from; d <= st.to && d <= today(); d = addDays(d, 1)) nDays[wdIndex(d)]++;
  for (const h of hrF.filter((x) => !x.no_show && x.start_at && x.end_at)) {
    const base = Date.parse(h.work_date + 'T00:00:00'), s = (Date.parse(h.start_at.replace(' ', 'T')) - base) / 36e5, e = (Date.parse(h.end_at.replace(' ', 'T')) - base) / 36e5;
    for (let t = Math.floor(s); t < e && t < 36; t++) { const ov = Math.min(e, t + 1) - Math.max(s, t); if (ov > 0) grid[(wdIndex(h.work_date) + (t >= 24 ? 1 : 0)) % 7][t % 24] += ov; }
  }
  const avg = grid.map((row, i) => row.map((v) => (nDays[i] ? v / nDays[i] : 0)));
  const used = [...Array(24).keys()].filter((hh) => avg.some((row) => row[hh] >= 0.05));
  const hrsShown = used.length ? (() => { const order = [...Array(24).keys()].map((k) => (k + 6) % 24); return order.filter((k) => used.includes(k)); })() : [];
  const maxV = Math.max(0.1, ...avg.flat());
  const salesWd = [0, 1, 2, 3, 4, 5, 6].map((i) => { const c = rep.filter((r) => r.closed && wdIndex(r.business_date) === i); return c.length ? sum(c, 'net_sales') / c.length : null; });
  // Board r19: the first thing asked of this tab is labour % and what it costs, per restaurant.
  const costCards = rep.some((r) => r.labour_cost != null) ? `<h2>${trText('Labour cost by restaurant')}</h2><div class="kpis">${st.chosen.map((r) => {
    const rows = rep.filter((x) => x.restaurant_id === r.id), t = totals(rows), own = rows.find((x) => x.labour_target != null), target = own ? Number(own.labour_target) : LABOUR_TARGET;
    return `<div class="kpi labc"><span class="k" data-raw>${esc(r.name)}</span><span class="v ${t.labourPct > target ? 'warn' : ''}">${pct(t.labourPct)}</span>
      <span class="d"><span>${trText('Labour cost')}</span> ${t.cost == null ? '–' : rsd(t.cost)} RSD · <span>${trText('Target')}</span> ${target}%${t.provisional ? ` · <span>${trText('provisional')}</span>` : ''}</span></div>`; }).join('')}</div>` : '';
  view.innerHTML = `${ccHead(st, 'Labour')}${ccBar('/cc/labour', st, { dept: true, compare: false })}${repFailNote(rep)}${costCards}
    <h2>Rota against hours worked</h2>
    <p class="muted" style="margin-top:-8px">Planned = published and draft rota shifts, less unpaid breaks. Worked = hours from clock-in or End of day, confirmed or not. More than 10% either way, or any no-show, is flagged.</p>
    ${rvaShown.length ? `<div class="grid-wrap"><table class="board"><thead><tr>${st.chosen.length > 1 ? '<th>Restaurant</th>' : ''}<th>Department</th><th class="n">Planned h</th><th class="n">Worked h</th><th class="n">Difference</th><th class="n">No-shows</th><th class="n">Shifts not on the rota</th></tr></thead><tbody>
      ${rvaShown.map((x) => `<tr>${st.chosen.length > 1 ? `<td>${esc(st.rn(x.rid))}</td>` : ''}<td>${esc(dName(x.did))}</td><td class="n">${n2(x.planned)}</td><td class="n">${n2(x.actual)}</td>
        <td class="n ${x.dp != null && Math.abs(x.dp) > 10 ? 'bad' : ''}">${x.diff >= 0 ? '+' : '−'}${n2(Math.abs(x.diff))}${x.dp != null ? ` (${x.dp >= 0 ? '+' : '−'}${Math.abs(x.dp).toFixed(0)}%)` : ''}</td>
        <td class="n ${x.noShow ? 'bad' : ''}">${x.noShow || ''}</td><td class="n">${x.unplanned || ''}</td></tr>`).join('')}</tbody>
      <tfoot><tr>${st.chosen.length > 1 ? '<td></td>' : ''}<td><b>Total</b></td><td class="n"><b>${n2(sum(rvaShown, 'planned'))}</b></td><td class="n"><b>${n2(sum(rvaShown, 'actual'))}</b></td>
        <td class="n">${(() => { const d = sum(rvaShown, 'actual') - sum(rvaShown, 'planned'); return `${d >= 0 ? '+' : '−'}${n2(Math.abs(d))}`; })()}</td><td class="n">${sum(rvaShown, 'noShow') || ''}</td><td class="n">${sum(rvaShown, 'unplanned') || ''}</td></tr></tfoot></table></div>`
      : `<div class="${st.only ? 'ok' : 'card'}">${st.only ? 'Rota and hours worked match within 10% everywhere.' : 'No rota or hours in this period.'}</div>`}
    <h2>Overtime and premiums</h2>
    <p class="muted" style="margin-top:-8px">${trText('Overtime is over 40 hours in a Monday-to-Sunday week (weeks cut by the period count only their days inside it).')} ${trText('Confirmed hours only.')} ${trText('Their cost (night, holiday, overtime and part-time premiums at the rate on the day) is inside the labour figures and payroll.')}</p>
    ${prem.length ? `<div class="grid-wrap"><table class="board"><thead><tr><th>Name</th>${st.chosen.length > 1 ? '<th>Restaurant</th>' : ''}<th>Department</th><th class="n">Hours</th><th class="n">Overtime</th><th class="n">Night</th><th class="n">Holiday</th></tr></thead><tbody>
      ${prem.slice(0, 25).map((x) => `<tr><td data-raw>${esc(pers(x.pid).full_name || '')}</td>${st.chosen.length > 1 ? `<td>${esc(st.rn(x.rid))}</td>` : ''}<td>${esc(dName(pers(x.pid).department_id))}</td><td class="n">${n2(x.hours)}</td>
        <td class="n ${x.ot > 0 ? 'bad' : ''}">${x.ot ? n2(x.ot) : ''}</td><td class="n">${x.night ? n2(x.night) : ''}</td><td class="n">${x.hol ? n2(x.hol) : ''}</td></tr>`).join('')}</tbody></table></div>
      ${prem.length > 25 ? `<p class="muted">The 25 highest of ${prem.length}.</p>` : ''}`
      : `<div class="${st.only ? 'ok' : 'card'}">${st.only ? 'No overtime in this period.' : 'No overtime, night or holiday hours in this period.'}</div>`}
    ${wkRows.length > 1 ? `<h3>By week</h3><div class="grid-wrap"><table class="board"><thead><tr><th>Week of</th><th class="n">Hours</th><th class="n">Overtime</th><th class="n">Night</th><th class="n">Holiday</th></tr></thead><tbody>
      ${wkRows.map((w) => `<tr><td>${dayLabel(w.w)}</td><td class="n">${n2(w.hours)}</td><td class="n ${w.ot > 0 ? 'bad' : ''}">${n2(w.ot)}</td><td class="n">${n2(w.night)}</td><td class="n">${n2(w.hol)}</td></tr>`).join('')}</tbody></table></div>` : ''}
    <h2>People on duty by hour</h2>
    <p class="muted" style="margin-top:-8px">Average number of people working in each hour, by weekday, from the hours worked. Darker means more people. Hourly sales are added once the POS is connected; until then the last column shows the average sales for that weekday.</p>
    ${hrsShown.length ? `<div class="grid-wrap"><table class="board heat"><thead><tr><th>Day</th>${hrsShown.map((hh) => `<th class="n">${String(hh).padStart(2, '0')}</th>`).join('')}<th class="n">Avg sales, RSD</th></tr></thead><tbody>
      ${WEEKDAYS.map((d, i) => `<tr><td>${d}</td>${hrsShown.map((hh) => { const v = avg[i][hh];
        return `<td class="n" style="background:rgba(17,17,17,${(0.06 + 0.8 * v / maxV).toFixed(2)});color:${v / maxV > 0.55 ? '#fff' : 'inherit'}" title="${d} ${String(hh).padStart(2, '0')}:00 – ${v.toFixed(1)} people">${v >= 0.05 ? v.toFixed(1) : ''}</td>`; }).join('')}
        <td class="n">${salesWd[i] == null ? '–' : rsd(salesWd[i])}</td></tr>`).join('')}</tbody></table></div>` : '<div class="card">No hours worked in this period.</div>'}`;
  bindCcBar('/cc/labour', st);
  ccSections(params, [['team', 'Headcount and turnover', showCCTeam], ...(st.seesPay ? [['payroll', 'Payroll change', showCCPayroll]] : [])]);
}

// ---- Package W: month-end forecast. Pure (tests read it between the markers).
// rows: report rows of ONE restaurant from about 8 weeks before the month up to today. budget: the month's sales budget.
// A day's estimate = average of the last 4 closed days of the same weekday; with fewer than 3, budget / days in the month.
/* forecast:start */
function monthForecast(rows, budget, bd, since = () => true) {
  const m = bd.slice(0, 7), y = Number(bd.slice(0, 4)), mo = Number(bd.slice(5, 7));
  const dim = new Date(Date.UTC(y, mo, 0)).getUTCDate(), bud = Number(budget) > 0 ? Number(budget) : null;
  const wd = (d) => new Date(d + 'T12:00:00Z').getUTCDay();
  const past = rows.filter((r) => r.closed && r.business_date <= bd).sort((a, b) => b.business_date.localeCompare(a.business_date));
  const samples = [0, 1, 2, 3, 4, 5, 6].map((w) => past.filter((r) => wd(r.business_date) === w).slice(0, 4).map((r) => Number(r.net_sales) || 0));
  const closed = new Map(past.filter((r) => r.business_date.startsWith(m)).map((r) => [r.business_date, Number(r.net_sales) || 0]));
  let mtd = 0; for (const v of closed.values()) mtd += v;
  let rest = 0, unknown = false, remaining = 0, elapsed = 0, gapEst = 0, gaps = 0;
  for (let i = 1; i <= dim; i++) {
    const d = `${m}-${String(i).padStart(2, '0')}`;
    if (d < bd || closed.has(d)) elapsed++;
    if (closed.has(d)) continue;
    const s = samples[wd(d)];
    if (s.length >= 3 && s.every((v) => v === 0)) continue;   // a weekday the restaurant does not trade
    if (d >= bd) remaining++;
    const avg = s.length ? s.reduce((a, v) => a + v, 0) / s.length : null;
    const est = s.length >= 3 ? avg : bud != null ? bud / dim : avg;
    if (est == null) unknown = true; else rest += est;
    if (d < bd) { gaps++; gapEst += est || 0; }
  }
  const forecast = unknown ? null : mtd + rest;
  const reached = bud != null && mtd >= bud;
  // past days not closed yet are unknown, not zero: their estimate counts towards the budget (as in the forecast)
  const need = bud == null ? null : reached ? 0 : remaining && !(gaps && unknown) ? Math.max(0, bud - mtd - gapEst) / remaining : null;
  // labour: cost so far (every day since the first close) over closed sales, and the same daily cost for the whole month
  const cr = rows.filter((r) => r.business_date.startsWith(m) && r.business_date < bd && r.labour_cost != null && since(r));
  const cost = cr.length ? cr.reduce((a, r) => a + (Number(r.labour_cost) || 0), 0) : null;
  const costMonth = cost == null ? null : (cost / cr.length) * dim;
  return { mtd, budget: bud, forecast, pctBudget: bud != null && forecast != null ? (100 * forecast) / bud : null,
    reached, need, gaps, remaining, closedDays: closed.size, elapsed, cost, costMonth,
    labourPct: cost != null && mtd > 0 ? (100 * cost) / mtd : null,
    labourFc: costMonth != null && forecast > 0 ? (100 * costMonth) / forecast : null };
}
function forecastTotal(list) {
  const add = (l, k) => (l.length ? l.reduce((a, x) => a + x[k], 0) : null);
  const withFc = list.filter((x) => x.forecast != null), b = list.filter((x) => x.budget != null), bf = b.filter((x) => x.forecast != null);
  const c = list.filter((x) => x.cost != null), budget = add(b, 'budget'), needs = b.filter((x) => x.need != null);
  const cost = add(c, 'cost'), cMtd = add(c, 'mtd'), cFc = c.filter((x) => x.forecast != null);
  const fcBud = add(bf, 'budget'), fcSales = add(cFc, 'forecast');
  return { mtd: add(list, 'mtd') || 0, budget, forecast: add(withFc, 'forecast'),
    pctBudget: fcBud ? (100 * add(bf, 'forecast')) / fcBud : null,
    need: needs.length ? add(needs, 'need') : null, gaps: add(list, 'gaps') || 0, reached: b.length > 0 && b.every((x) => x.reached),
    closedDays: add(list, 'closedDays') || 0, elapsed: add(list, 'elapsed') || 0,
    labourPct: cost != null && cMtd > 0 ? (100 * cost) / cMtd : null,
    labourFc: fcSales > 0 ? (100 * add(cFc, 'costMonth')) / fcSales : null };
}
/* forecast:end */
async function loadMonthForecast(rs) {
  const bd = businessDay(), m0 = monthStart(bd);
  const [rows, budgets] = await Promise.all([
    reportRows(addDays(m0, -56), bd, rs.map((r) => r.id)),
    q(sb.from('restaurant_budgets').select('restaurant_id, sales_budget').eq('month', m0).in('restaurant_id', rs.map((r) => r.id))).catch(() => []),
  ]);
  const list = rs.filter((r) => !(rows.failed || []).includes(r.name)).map((r) => ({ r,
    ...monthForecast(rows.filter((x) => x.restaurant_id === r.id), (budgets || []).find((b) => b.restaurant_id === r.id)?.sales_budget, bd, sinceFirst) }));
  return { list, total: forecastTotal(list), rows, m0 };
}
const needTxt = (x) => x.reached ? trText('Budget reached') : x.need == null ? '–' : rsd(x.need) + (x.gaps ? ` (${trText('{n} days not closed yet').replace('{n}', x.gaps)})` : '');
const kpiBox = (k, v, d = '') => `<div class="kpi"><span class="k">${k}</span><span class="v">${v}</span>${d ? `<span class="d">${d}</span>` : ''}</div>`;
function forecastKpis(t, pay) {
  return `<div class="kpis">${kpiBox(trText('Sales so far, RSD'), rsd(t.mtd), t.budget ? trText('Budget {x} RSD').replace('{x}', rsd(t.budget)) : trText('No budget'))
    + kpiBox(trText('Forecast to month end, RSD'), rsd(t.forecast), t.pctBudget != null ? trText('{p}% of budget').replace('{p}', Math.round(t.pctBudget)) : '')
    + kpiBox(trText('Sales needed per day to hit budget, RSD'), needTxt(t))
    + (pay ? kpiBox(trText('Forecast labour'), pct(t.labourFc), t.labourPct != null ? trText('So far {p}').replace('{p}', pct(t.labourPct)) : '') : '')}</div>`;
}
const closedDaysNote = (t) => t.closedDays < t.elapsed
  ? `<p class="notice warn">${trText('{x} of {y} days closed. Days not closed are estimated in the forecast but not counted as sales so far.').replace('{x}', t.closedDays).replace('{y}', t.elapsed)}</p>` : '';
function forecastSection(mf) {
  const { list, total: t } = mf, pay = list.some((x) => x.cost != null);
  return `<h2>${esc(monthName(mf.m0))}: ${trText('where the month ends')}</h2>
    ${forecastKpis(t, pay)}${closedDaysNote(t)}
    <div class="grid-wrap sticky1"><table class="board"><thead><tr><th>Restaurant</th><th class="n">${trText('Sales so far, RSD')}</th><th class="n">${trText('Budget, RSD')}</th><th class="n">${trText('Forecast, RSD')}</th><th class="n">${trText('% of budget')}</th><th class="n">${trText('Needed per day, RSD')}</th><th class="n">${trText('Days closed')}</th>${pay ? `<th class="n">${trText('Labour so far')}</th><th class="n">${trText('Forecast labour')}</th>` : ''}</tr></thead><tbody>
    ${list.map((x) => `<tr><td>${esc(x.r.name)}</td><td class="n">${rsd(x.mtd)}</td><td class="n">${rsd(x.budget)}</td><td class="n">${rsd(x.forecast)}</td><td class="n ${x.pctBudget != null && x.pctBudget < 100 ? 'bad' : ''}">${pct(x.pctBudget, 0)}</td><td class="n">${needTxt(x)}</td><td class="n">${x.closedDays} / ${x.elapsed}</td>${pay ? `<td class="n">${pct(x.labourPct)}</td><td class="n">${pct(x.labourFc)}</td>` : ''}</tr>`).join('')}</tbody></table></div>
    <p class="muted" style="font-size:13px">${trText('Each day still to come is the average of the last 4 closed days of the same weekday, or the budget per day when there are fewer than 3. Labour is forecast at the daily cost so far.')}</p>`;
}

// ---- Forecast: how close the rota forecast was, and next week corrected for the usual miss
async function showCCForecast(params, slot) {
  const st = await ccState(params); if (!st.mine.length) return;
  const yd = addDays(businessDay(), -1), nextMon = addDays(monday(businessDay()), 7);
  const [mf, hist, recent, overrides] = await Promise.all([
    loadMonthForecast(st.chosen),
    reportRows(addDays(st.from, -28), st.to, st.ids),
    reportRows(addDays(yd, -55), yd, st.ids),
    q(sb.from('forecast_overrides').select('restaurant_id, day, sales, note').in('restaurant_id', st.ids).gte('day', nextMon).lte('day', addDays(nextMon, 6))).catch(() => []),
  ]);
  // Forecast = the average of the same weekday in the 4 weeks before, closed days only (the rota's forecast).
  const fcFrom = (rows, rid, d) => { const v = [7, 14, 21, 28].map((k) => rows.find((r) => r.restaurant_id === rid && r.business_date === addDays(d, -k) && r.closed)).filter(Boolean).map((r) => Number(r.net_sales));
    return v.length ? v.reduce((a, b) => a + b, 0) / v.length : null; };
  const comp = [];
  for (const r of st.chosen) for (let d = st.from; d <= st.to && d < businessDay(); d = addDays(d, 1)) {
    const act = hist.find((x) => x.restaurant_id === r.id && x.business_date === d && x.closed); const fc = fcFrom(hist, r.id, d);
    if (act && fc) comp.push({ rid: r.id, d, fc, act: Number(act.net_sales) });
  }
  const stats = (rs) => { const f = sum(rs, 'fc'), a = sum(rs, 'act');
    return { n: rs.length, f, a, diff: f ? 100 * (a - f) / f : null, mape: rs.length ? rs.reduce((x, r) => x + Math.abs(r.act - r.fc) / r.fc, 0) / rs.length * 100 : null }; };
  const perR = st.chosen.map((r) => ({ r, ...stats(comp.filter((c) => c.rid === r.id)) })).filter((x) => x.n);
  const allS = stats(comp);
  const days = [...new Set(comp.map((c) => c.d))].sort().map((d) => ({ d, fc: sum(comp.filter((c) => c.d === d), 'fc'), act: sum(comp.filter((c) => c.d === d), 'act') }));
  // Next week: same rule, then corrected by how far off the last 4 weeks were (at most ±25%).
  const next = st.chosen.map((r) => {
    const back = []; for (let d = addDays(yd, -27); d <= yd; d = addDays(d, 1)) { const a = recent.find((x) => x.restaurant_id === r.id && x.business_date === d && x.closed); const f = fcFrom(recent, r.id, d); if (a && f) back.push({ fc: f, act: Number(a.net_sales) }); }
    const bias = sum(back, 'fc') ? clamp((sum(back, 'act') - sum(back, 'fc')) / sum(back, 'fc'), -0.25, 0.25) : 0;
    const daysN = [0, 1, 2, 3, 4, 5, 6].map((i) => { const d = addDays(nextMon, i);
      const v = [1, 2, 3, 4, 5, 6, 7, 8].map((k) => addDays(d, -7 * k)).filter((x) => x <= yd)
        .map((x) => recent.find((y) => y.restaurant_id === r.id && y.closed && y.business_date === x)).filter(Boolean).slice(0, 4).map((x) => Number(x.net_sales));
      const base = v.length ? v.reduce((a, b) => a + b, 0) / v.length : null; const ov = overrides.find((o) => o.restaurant_id === r.id && o.day === d);
      return { d, base, corrected: ov?.sales != null ? Number(ov.sales) : base == null ? null : base * (1 + bias), override: ov }; });
    return { r, bias, back: back.length, days: daysN };
  });
  const W = Math.round(Math.max(300, Math.min(1200, view.clientWidth || 760))), H = 220, padL = 48, padB = 26, padT = 10;
  const chart = () => {
    if (days.length < 2) return '';
    const top = (() => { const m = Math.max(...days.map((x) => Math.max(x.fc, x.act)), 1); const s = niceStep(m / 4); return { s, t: Math.ceil(m / s) * s }; })();
    const x = (i) => padL + (W - padL - 10) * (i / (days.length - 1)), y = (v) => padT + (H - padT - padB) * (1 - v / top.t);
    const line = (k) => days.map((p, i) => `${i ? 'L' : 'M'}${x(i).toFixed(1)},${y(p[k]).toFixed(1)}`).join(' ');
    const every = Math.ceil(days.length / Math.max(4, Math.floor((W - padL) / 48)));
    return `<div class="legend"><span><i class="sw act"></i>Actual</span><span><i class="sw fc"></i>Forecast</span></div>
      <svg class="chart" viewBox="0 0 ${W} ${H}" width="${W}" height="${H}" role="img" aria-label="Actual sales against forecast by day">
      ${Array.from({ length: Math.round(top.t / top.s) + 1 }, (_, i) => i * top.s).map((v) => `<line x1="${padL}" x2="${W}" y1="${y(v)}" y2="${y(v)}" class="gl"/><text x="${padL - 8}" y="${y(v) + 4}" class="ax" text-anchor="end">${v >= 1e6 ? (v / 1e6).toFixed(1) + 'M' : Math.round(v / 1000) + 'k'}</text>`).join('')}
      <path d="${line('fc')}" class="ln fc"/><path d="${line('act')}" class="ln act"/>
      ${days.map((p, i) => `<g><circle cx="${x(i)}" cy="${y(p.act)}" r="4" class="pt"/><rect x="${x(i) - (W - padL) / days.length / 2}" y="${padT}" width="${(W - padL) / days.length}" height="${H - padT - padB}" class="hit"><title>${esc(trText(dayLabel(p.d)))}: ${trText('actual')} ${srNums(rsd(p.act))}, ${trText('forecast')} ${srNums(rsd(p.fc))} RSD</title></rect>
        ${i % every === 0 ? `<text x="${x(i)}" y="${H - 8}" class="ax" text-anchor="middle">${parseYmd(p.d).getDate()}</text>` : ''}</g>`).join('')}</svg>`;
  };
  const sign = (v, d = 1) => v == null ? '–' : `${v >= 0 ? '+' : '−'}${Math.abs(v).toFixed(d)}%`;
  slot.innerHTML = `${repFailNote(mf.rows, hist, recent)}
    ${forecastSection(mf)}
    <h2>${trText('How close the forecast was')}</h2>
    <p class="muted" style="margin-top:-8px">${trText('For the period chosen above.')}</p>
    <div class="kpis">${[['Days compared', allS.n || 0, ''], ['Actual against forecast', sign(allS.diff), allS.diff == null ? '' : allS.diff >= 0 ? 'Busier than forecast' : 'Quieter than forecast'],
      ['Typical miss per day', allS.mape == null ? '–' : pct(allS.mape, 0), 'Average size of the daily miss']].map(([k, v, d]) => `<div class="kpi"><span class="k">${k}</span><span class="v">${v}</span>${d ? `<span class="d">${d}</span>` : ''}</div>`).join('')}</div>
    <p class="muted" style="font-size:13px">The forecast for a day is the average sales of the same weekday in the 4 weeks before, the same rule the rota uses. Only closed days are compared.</p>
    ${chart()}
    ${perR.length > 1 || (perR.length && st.only) ? `<h2>By restaurant</h2><div class="grid-wrap"><table class="board"><thead><tr><th>Restaurant</th><th class="n">Days</th><th class="n">Forecast, RSD</th><th class="n">Actual, RSD</th><th class="n">Difference</th><th class="n">Typical miss</th></tr></thead><tbody>
      ${perR.filter((x) => !st.only || (x.mape != null && x.mape > 15)).map((x) => `<tr><td>${esc(x.r.name)}</td><td class="n">${x.n}</td><td class="n">${rsd(x.f)}</td><td class="n">${rsd(x.a)}</td><td class="n">${sign(x.diff)}</td><td class="n ${x.mape > 15 ? 'bad' : ''}">${pct(x.mape, 0)}</td></tr>`).join('')}</tbody></table></div>` : ''}
    <h2>Next week, corrected</h2>
    <p class="muted" style="margin-top:-8px">Week of ${dayLabel(nextMon)}. The usual forecast, moved by how far off it was over the last 4 weeks (at most 25%). A figure set by hand on the rota wins and is underlined.</p>
    <div class="grid-wrap"><table class="board"><thead><tr><th>Restaurant</th><th class="n">Correction</th>${next[0] ? next[0].days.map((x) => `<th class="n">${dayLabel(x.d)}</th>`).join('') : ''}<th class="n">Week</th></tr></thead><tbody>
      ${next.map((x) => `<tr><td>${esc(x.r.name)}</td><td class="n" title="${esc(trText('From {n} days').replace('{n}', x.back))}">${x.back ? sign(100 * x.bias) : '–'}</td>${x.days.map((d) => `<td class="n" title="${esc(trText('Usual forecast'))} ${srNums(rsd(d.base))}">${d.override ? `<u>${rsd(d.corrected)}</u>` : rsd(d.corrected)}</td>`).join('')}
        <td class="n"><b>${rsd(x.days.reduce((a, d) => a + (d.corrected || 0), 0))}</b></td></tr>`).join('')}</tbody></table></div>`;
}

// ---- Cash: differences by restaurant, by the person who closed, and by week
async function showCCCash(params) {
  const st = await ccState(params); if (!st.mine.length) { return noAccess(); }
  const [closes, gs] = await Promise.all([
    allRows(() => sb.from('daily_closes').select('id, restaurant_id, business_date, cash_diff, card_diff, pay_gap, pay_gap_reason, diff_reason, card_diff_reason, closed_by, paid_outs, paid_out_reason, paid_out_approver_id, tips_paid_cash, changed_after_close, original_cash_diff, original_sales, original_cash, original_card, net_sales, cash_counted, card_payments, edit_reason, edit_approver_id, other_payments, other_payments_note, late_reason, z_number, closed_all_day').in('restaurant_id', st.ids).gte('business_date', st.from).lte('business_date', st.to).order('business_date')),
    q(sb.from('group_settings').select('paid_out_limit, cash_tolerance')).catch(() => []),
  ]);
  const poLimit = Number(gs[0]?.paid_out_limit ?? 5000);
  const gapTol = Number(gs[0]?.cash_tolerance ?? 300);
  const isGap = (c) => Math.abs(Number(c.pay_gap) || 0) > gapTol;
  // Witnesses and approvers who have not confirmed, or said it was not them (panel round 1).
  const signs = await inChunks(closes.map((c) => c.id), (ch) => sb.from('close_signoffs').select('close_id, role, person_id, answer, note').in('close_id', ch).or('answer.is.null,answer.eq.no')).catch(() => []);
  const who = await inChunks([...new Set(closes.flatMap((c) => [c.closed_by, c.paid_out_approver_id, c.edit_approver_id]).concat(signs.map((x) => x.person_id)).filter(Boolean))], (c) => sb.from('people').select('id, full_name').in('id', c)).catch(() => []);
  const nm = (id) => who.find((p) => p.id === id)?.full_name || '–';
  const zOpen = (await Promise.all(st.ids.map((id) => q(sb.rpc('z_gaps', { rid: id, p_from: Z_SINCE, p_to: today() })).then((r) => (r || []).map((x) => ({ ...x, rid: id }))).catch(() => null)))).flatMap((x) => x || [null]);
  const zSaid = await q(sb.from('z_explained').select('restaurant_id, business_date, z_number, reason, explained_by').in('restaurant_id', st.ids).gte('business_date', st.from).lte('business_date', st.to)).catch(() => []);
  const zWho = await inChunks([...new Set((zSaid || []).map((x) => x.explained_by).filter(Boolean))], (c) => sb.from('people').select('id, full_name').in('id', c)).catch(() => []);
  const LIMIT = gapTol;   // the same cash tolerance as Today and Reporting (fresh board E)
  const isDiff = (c) => Math.abs(Number(c.cash_diff) || 0) > LIMIT || Math.abs(Number(c.card_diff) || 0) > LIMIT || isGap(c);
  const agg = (rs) => ({ n: rs.length, days: rs.filter(isDiff).length, net: sum(rs, 'cash_diff'), abs: rs.reduce((a, c) => a + Math.abs(Number(c.cash_diff) || 0), 0),
    card: rs.reduce((a, c) => a + Math.abs(Number(c.card_diff) || 0), 0) });
  const perR = st.chosen.map((r) => ({ r, ...agg(closes.filter((c) => c.restaurant_id === r.id)) })).filter((x) => x.n && (!st.only || x.days));
  const perP = [...new Set(closes.map((c) => `${c.restaurant_id}|${c.closed_by}`))].map((k) => { const [rid, pid] = k.split('|'); const rs = closes.filter((c) => c.restaurant_id === rid && c.closed_by === pid);
    const a = agg(rs); return { rid, pid, ...a, repeat: a.days >= 3 || (a.n >= 4 && a.days / a.n >= 0.3) }; }).filter((x) => !st.only || x.repeat).sort((a, b) => b.days - a.days || b.abs - a.abs);
  const weeks = [...new Set(closes.map((c) => monday(c.business_date)))].sort().map((w) => ({ w, ...agg(closes.filter((c) => monday(c.business_date) === w)) }));
  const maxW = Math.max(1, ...weeks.map((w) => w.abs + w.card));
  const list = closes.filter(isDiff).sort((a, b) => b.business_date.localeCompare(a.business_date));
  const sgn = (v) => `${v > 0 ? '+' : v < 0 ? '−' : ''}${rsd(Math.abs(v))}`;
  const t = agg(closes);
  view.innerHTML = `${ccHead(st, 'Cash and cards')}${ccBar('/cc/cash', st, { compare: false })}
    <div class="kpis">${[['Days closed', t.n, ''], ['Days with a difference', t.days, t.n ? `${Math.round(100 * t.days / t.n)}% of closes` : ''], ['Cash over and short', sgn(t.net), `RSD net; ${rsd(t.abs)} either way`], ['Card differences', rsd(t.card), 'RSD either way'],
      ['Paid-outs', rsd(sum(closes, 'paid_outs')), `RSD; ${closes.filter((c) => Number(c.paid_outs) > poLimit).length} over ${rsd(poLimit)}`], ['Card tips paid from the till', rsd(sum(closes, 'tips_paid_cash')), 'RSD']]
      .map(([k, v, d]) => `<div class="kpi"><span class="k">${k}</span><span class="v">${v}</span>${d ? `<span class="d">${d}</span>` : ''}</div>`).join('')}</div>
    <p class="muted" style="font-size:13px">${trText('A difference is {a} RSD or more in cash or on the card terminals against the POS, or payments more than {b} RSD away from the Z sales.').replace('{a}', rsd(LIMIT)).replace('{b}', rsd(gapTol))} ${trText('A closer is flagged with 3 or more such days, or a difference on 30% of their closes.')}</p>
    ${(() => { const lt = closes.filter((c) => c.late_reason).sort((a, b) => b.business_date.localeCompare(a.business_date));
      return lt.length ? `<h2>${trText('Closed late')} <span class="muted" style="font-weight:300">${lt.length}</span></h2><div class="grid-wrap"><table class="board"><thead><tr><th>${trText('Day')}</th>${st.chosen.length > 1 ? `<th>${trText('Restaurant')}</th>` : ''}<th>${trText('Closed by')}</th><th class="n">${trText('Sales incl. VAT')}</th><th>${trText('Why')}</th></tr></thead><tbody>
      ${lt.slice(0, 60).map((c) => `<tr><td><a href="#/end?r=${c.restaurant_id}&d=${c.business_date}&at=takings">${dayLabel(c.business_date)}</a></td>${st.chosen.length > 1 ? `<td>${esc(st.rn(c.restaurant_id))}</td>` : ''}<td data-raw>${esc(nm(c.closed_by))}</td><td class="n">${rsd(c.net_sales)}</td><td class="wrap" data-raw>${esc(c.late_reason)}</td></tr>`).join('')}</tbody></table></div>` : ''; })()}
    ${zSection(st, closes, zOpen, zSaid || [], (id) => zWho.find((p) => p.id === id)?.full_name || nm(id))}
    ${perR.length > 1 ? `<h2>By restaurant</h2><div class="grid-wrap"><table class="board"><thead><tr><th>Restaurant</th><th class="n">Closes</th><th class="n">Days with a difference</th><th class="n">Cash net, RSD</th><th class="n">Cash either way</th><th class="n">Cards either way</th></tr></thead><tbody>
      ${perR.map((x) => `<tr><td>${esc(x.r.name)}</td><td class="n">${x.n}</td><td class="n ${x.days ? 'bad' : ''}">${x.days}</td><td class="n">${sgn(x.net)}</td><td class="n">${rsd(x.abs)}</td><td class="n">${rsd(x.card)}</td></tr>`).join('')}</tbody></table></div>` : ''}
    <h2>By who closed</h2>
    ${perP.length ? `<div class="grid-wrap"><table class="board"><thead><tr><th>Name</th>${st.chosen.length > 1 ? '<th>Restaurant</th>' : ''}<th class="n">Closes</th><th class="n">Days with a difference</th><th class="n">Cash net, RSD</th><th class="n">Cash either way</th><th class="n">Cards either way</th><th></th></tr></thead><tbody>
      ${perP.map((x) => `<tr><td data-raw>${esc(nm(x.pid))}</td>${st.chosen.length > 1 ? `<td>${esc(st.rn(x.rid))}</td>` : ''}<td class="n">${x.n}</td><td class="n ${x.days ? 'bad' : ''}">${x.days}</td><td class="n">${sgn(x.net)}</td><td class="n">${rsd(x.abs)}</td><td class="n">${rsd(x.card)}</td>
        <td>${x.repeat ? '<span class="pill declined">Repeats</span>' : ''}</td></tr>`).join('')}</tbody></table></div>` : `<div class="${st.only ? 'ok' : 'card'}">${st.only ? 'Nobody has repeat differences.' : 'No closes in this period.'}</div>`}
    ${weeks.length > 1 ? `<h2>By week</h2><div class="grid-wrap"><table class="board"><thead><tr><th>Week of</th><th class="n">Closes</th><th class="n">Days with a difference</th><th class="n">Cash net</th><th>Cash and cards either way, RSD</th></tr></thead><tbody>
      ${weeks.map((w) => `<tr><td>${dayLabel(w.w)}</td><td class="n">${w.n}</td><td class="n ${w.days ? 'bad' : ''}">${w.days}</td><td class="n">${sgn(w.net)}</td><td><span class="dbar"><i style="width:${(100 * (w.abs + w.card) / maxW).toFixed(0)}%"></i></span> ${rsd(w.abs + w.card)}</td></tr>`).join('')}</tbody></table></div>` : ''}
    ${(() => { const big = closes.filter((c) => Number(c.paid_outs) > poLimit).sort((a, b) => b.business_date.localeCompare(a.business_date));
      return big.length ? `<h2>Paid-outs over ${rsd(poLimit)} RSD <span class="muted" style="font-weight:300">${big.length}</span></h2><div class="grid-wrap"><table class="board"><thead><tr><th>Day</th>${st.chosen.length > 1 ? '<th>Restaurant</th>' : ''}<th>Closed by</th><th>Approved by</th><th class="n">Paid out, RSD</th><th>What for</th></tr></thead><tbody>
      ${big.slice(0, 60).map((c) => `<tr><td><a href="#/end?r=${c.restaurant_id}&d=${c.business_date}&at=takings">${dayLabel(c.business_date)}</a></td>${st.chosen.length > 1 ? `<td>${esc(st.rn(c.restaurant_id))}</td>` : ''}<td data-raw>${esc(nm(c.closed_by))}</td><td data-raw>${c.paid_out_approver_id ? esc(nm(c.paid_out_approver_id)) : '<span class="warn">Nobody</span>'}</td><td class="n">${rsd(c.paid_outs)}</td><td class="wrap" data-raw>${esc(c.paid_out_reason || '')}</td></tr>`).join('')}</tbody></table></div>` : ''; })()}
    ${list.length ? `<h2>Every difference <span class="muted" style="font-weight:300">${list.length}</span></h2><div class="grid-wrap"><table class="board"><thead><tr><th>Day</th>${st.chosen.length > 1 ? '<th>Restaurant</th>' : ''}<th>Closed by</th><th class="n">Cash</th><th class="n">Cards</th><th class="n">${trText('Payments vs sales')}</th><th>Reason</th></tr></thead><tbody>
      ${list.slice(0, 60).map((c) => `<tr><td><a href="#/end?r=${c.restaurant_id}&d=${c.business_date}&at=takings">${dayLabel(c.business_date)}</a></td>${st.chosen.length > 1 ? `<td>${esc(st.rn(c.restaurant_id))}</td>` : ''}<td data-raw>${esc(nm(c.closed_by))}</td>
        <td class="n">${Number(c.cash_diff) ? sgn(Number(c.cash_diff)) : ''}</td><td class="n">${Number(c.card_diff) ? sgn(Number(c.card_diff)) : ''}</td><td class="n">${isGap(c) ? sgn(-Number(c.pay_gap)) : ''}</td><td class="wrap" data-raw>${esc([c.diff_reason, c.card_diff_reason, c.pay_gap_reason].filter(Boolean).join(' · '))}${c.changed_after_close ? ` <span class="pill pending">${trText('Changed after the close')}</span>` : ''}</td></tr>`).join('')}</tbody></table></div>` : ''}
    ${(() => { const op = closes.filter((c) => Number(c.other_payments) > 0).sort((a, b) => b.business_date.localeCompare(a.business_date));
      return op.length ? `<h2>${trText('Other payments')} <span class="muted" style="font-weight:300">${op.length} · ${rsd(sum(op, 'other_payments'))} RSD</span></h2>
      <p class="muted" style="margin-top:-8px">${trText('Transfers, vouchers and invoices counted as payment. Check each one against the bank or the voucher list.')}</p>
      <div class="grid-wrap"><table class="board"><thead><tr><th>${trText('Day')}</th>${st.chosen.length > 1 ? `<th>${trText('Restaurant')}</th>` : ''}<th>${trText('Closed by')}</th><th class="n">RSD</th><th>${trText('What and reference')}</th></tr></thead><tbody>
      ${op.slice(0, 60).map((c) => `<tr><td><a href="#/end?r=${c.restaurant_id}&d=${c.business_date}&at=takings">${dayLabel(c.business_date)}</a></td>${st.chosen.length > 1 ? `<td>${esc(st.rn(c.restaurant_id))}</td>` : ''}<td data-raw>${esc(nm(c.closed_by))}</td><td class="n">${rsd(c.other_payments)}</td><td class="wrap" data-raw>${c.other_payments_note ? esc(c.other_payments_note) : `<span class="warn">${trText('No note')}</span>`}</td></tr>`).join('')}</tbody></table></div>` : ''; })()}
    ${signs.length ? `<h2>${trText('Not confirmed by the people named')} <span class="muted" style="font-weight:300">${signs.length}</span></h2>
      <p class="muted" style="margin-top:-8px">${trText('Witnesses and approvers confirm a close with their own PIN. These are waiting, or the person said it was not them.')}</p>
      <div class="grid-wrap"><table class="board"><thead><tr><th>${trText('Day')}</th>${st.chosen.length > 1 ? `<th>${trText('Restaurant')}</th>` : ''}<th>${trText('Closed by')}</th><th>${trText('Named')}</th><th>${trText('As')}</th><th>${trText('Answer')}</th></tr></thead><tbody>
      ${signs.map((x) => ({ x, c: closes.find((c) => c.id === x.close_id) })).filter((o) => o.c).sort((a, b) => b.c.business_date.localeCompare(a.c.business_date)).slice(0, 60).map(({ x, c }) => `<tr><td><a href="#/end?r=${c.restaurant_id}&d=${c.business_date}&at=takings">${dayLabel(c.business_date)}</a></td>${st.chosen.length > 1 ? `<td>${esc(st.rn(c.restaurant_id))}</td>` : ''}<td data-raw>${esc(nm(c.closed_by))}</td><td data-raw>${esc(nm(x.person_id))}</td><td>${trText(SIGN_ROLE[x.role] || x.role)}</td>
        <td>${x.answer === 'no' ? `<span class="pill declined">${trText('not me')}</span> <span data-raw>${esc(x.note || '')}</span>` : `<span class="pill pending">${trText('Waiting')}</span>`}</td></tr>`).join('')}</tbody></table></div>` : ''}
    ${(() => { const ch = closes.filter((c) => c.changed_after_close).sort((a, b) => b.business_date.localeCompare(a.business_date));
      return ch.length ? `<h2>${trText('Changed after the close')} <span class="muted" style="font-weight:300">${ch.length}</span></h2>
      <p class="muted" style="margin-top:-8px">${trText('Figures changed after the day was saved. A second manager approved each change.')}</p>
      <div class="grid-wrap"><table class="board"><thead><tr><th>${trText('Day')}</th>${st.chosen.length > 1 ? `<th>${trText('Restaurant')}</th>` : ''}<th class="n">${trText('Sales before')}</th><th class="n">${trText('Sales now')}</th><th class="n">${trText('Cash counted before')}</th><th class="n">${trText('Cash counted now')}</th><th class="n">${trText('Cards before and now')}</th><th class="n">${trText('First cash difference')}</th><th class="n">${trText('Cash difference now')}</th><th>${trText('Why')}</th><th>${trText('Approved by')}</th></tr></thead><tbody>
      ${ch.slice(0, 60).map((c) => `<tr><td><a href="#/end?r=${c.restaurant_id}&d=${c.business_date}&at=takings">${dayLabel(c.business_date)}</a></td>${st.chosen.length > 1 ? `<td>${esc(st.rn(c.restaurant_id))}</td>` : ''}
        <td class="n">${c.original_sales == null ? '–' : rsd(c.original_sales)}</td><td class="n">${rsd(c.net_sales)}</td><td class="n">${c.original_cash == null ? '–' : rsd(c.original_cash)}</td><td class="n">${rsd(c.cash_counted)}</td><td class="n">${c.original_card == null ? '–' : `${rsd(c.original_card)} → ${rsd(c.card_payments)}`}</td><td class="n">${c.original_cash_diff == null ? '–' : sgn(Number(c.original_cash_diff))}</td><td class="n">${sgn(Number(c.cash_diff) || 0)}</td><td class="wrap" data-raw>${esc(c.edit_reason || '')}</td><td data-raw>${esc(c.edit_approver_id ? nm(c.edit_approver_id) : '')}</td></tr>`).join('')}</tbody></table></div>` : ''; })()}`;
  bindCcBar('/cc/cash', st);
  view.querySelectorAll('[data-zx]').forEach((b) => { b.onclick = async () => {
    const [rid, d] = b.dataset.zx.split('|');
    const why = prompt(trText('Why is the Z number for {d} missing or skipped? The line leaves Today.').replace('{d}', dayLabel(d)));
    if (!why?.trim()) return;
    b.disabled = true;
    try { await q(sb.rpc('explain_z', { rid, p_date: d, p_reason: why.trim() })); render(); } catch (err) { fail(err); b.disabled = false; }
  }; });
}
// Z numbers: what is still unexplained (from any time), then one line per day of the period.
const Z_SINCE = '2026-01-01';
const Z_PROBLEM = { missing: 'No Z number', repeat: 'Repeated', back: 'Lower than before', gap: 'Numbers skipped' };
function zSection(st, closes, open, said, nm) {
  const many = st.chosen.length > 1, rows = open.filter(Boolean).sort((a, b) => b.business_date.localeCompare(a.business_date));
  const days = closes.filter((c) => !c.closed_all_day).sort((a, b) => b.business_date.localeCompare(a.business_date));
  const end = (rid, d) => `<a href="#/end?r=${rid}&d=${d}&at=takings">${dayLabel(d)}</a>`;
  const head = `<th>${trText('Day')}</th>${many ? `<th>${trText('Restaurant')}</th>` : ''}<th>${trText('Z number')}</th>`;
  const state = (c) => { const x = said.find((y) => y.restaurant_id === c.restaurant_id && y.business_date === c.business_date && (y.z_number || '') === (c.z_number || ''));
    if (x) return `${trText('Explained')}: <span data-raw>${esc(x.reason)} (${esc(nm(x.explained_by))})</span>`;
    const g = rows.find((y) => y.rid === c.restaurant_id && y.business_date === c.business_date);
    return g ? `<span class="pill declined">${trText(Z_PROBLEM[g.problem] || g.problem)}</span>` : ''; };
  return `<h2 id="h-z">${trText('Z numbers')}</h2>
    ${open.includes(null) ? `<div class="notice" role="alert">${trText('The Z number check could not load. Try again in a minute.')}</div>` : ''}
    ${rows.length ? `<div class="grid-wrap"><table class="board"><thead><tr>${head}<th>${trText('Problem')}</th></tr></thead><tbody>
      ${rows.map((x) => `<tr><td>${end(x.rid, x.business_date)}</td>${many ? `<td>${esc(st.rn(x.rid))}</td>` : ''}<td data-raw>${esc(x.z_number || '–')}</td><td><span class="pill declined">${trText(Z_PROBLEM[x.problem] || x.problem)}</span><br>${isOwner() ? `<button type="button" data-zx="${x.rid}|${x.business_date}">${trText('Mark explained')}</button>` : `<span class="muted">${trText('An owner marks it explained')}</span>`}</td></tr>`).join('')}</tbody></table></div>` : ''}
    ${days.length ? `<details class="card fold"><summary>${trText('Z number per day')}</summary><div class="grid-wrap"><table class="board"><thead><tr>${head}<th></th></tr></thead><tbody>
      ${days.map((c) => `<tr><td>${end(c.restaurant_id, c.business_date)}</td>${many ? `<td>${esc(st.rn(c.restaurant_id))}</td>` : ''}<td data-raw>${esc(c.z_number || '–')}</td><td class="wrap">${state(c)}</td></tr>`).join('')}</tbody></table></div></details>` : ''}`;
}

// ---- Team: people coming and going, sickness and no-shows
// Package W: headcount, FTE and turnover today (server function: owners, group HR, HR records access).
async function headcountSection(ids) {
  const all = await q(sb.rpc('headcount_report')).catch(() => null);
  if (all == null) return `<div class="notice" role="alert">${trText('The headcount figures could not load. Try again in a minute.')}</div>`;
  const rows = all.filter((x) => !ids || ids.includes(x.restaurant_id));
  if (!rows.length) return '';
  const t = {}; for (const k of ['headcount', 'fte', 'starters_month', 'leavers_month', 'starters_year', 'leavers_year', 'avg_headcount']) t[k] = sum(rows, k);
  t.turnover_pct = t.avg_headcount > 0 ? (100 * t.leavers_year) / t.avg_headcount : null;
  const f1 = (v) => Number(v || 0).toFixed(1);
  const tr = (name, x, cls = '') => `<tr${cls}><td>${name}</td><td class="n">${x.headcount}</td><td class="n">${f1(x.fte)}</td><td class="n">${x.starters_month}</td><td class="n">${x.leavers_month}</td><td class="n">${x.starters_year}</td><td class="n">${x.leavers_year}</td><td class="n">${pct(x.turnover_pct == null ? null : Number(x.turnover_pct), 0)}</td></tr>`;
  return `<h2>${trText('Headcount today')}</h2>
    <p>${trText('{n} people, {f} full-time equivalents. In the last 12 months {s} started and {l} left.').replace('{n}', t.headcount).replace('{f}', f1(t.fte)).replace('{s}', t.starters_year).replace('{l}', t.leavers_year)}</p>
    <div class="grid-wrap sticky1"><table class="board"><thead><tr><th>Restaurant</th><th class="n">${trText('People')}</th><th class="n">${trText('FTE')}</th><th class="n">${trText('Started this month')}</th><th class="n">${trText('Left this month')}</th><th class="n">${trText('Started, 12 months')}</th><th class="n">${trText('Left, 12 months')}</th><th class="n">${trText('Turnover, 12 months')}</th></tr></thead><tbody>
    ${rows.map((x) => tr(esc(x.restaurant), x)).join('')}</tbody>${rows.length > 1 ? `<tfoot>${tr(trText('Total'), t, ' class="total"')}</tfoot>` : ''}</table></div>
    <p class="muted" style="font-size:13px">${trText('Agency staff and head office are left out. FTE: weekly contract hours divided by 40; casuals by hours worked in the last 4 weeks divided by 160. Turnover: people who left divided by the average headcount.')}</p>`;
}
async function showCCTeam(params, slot) {
  const box = slot || view;
  // group HR has no sales reporting: headcount only
  if (!ccRestaurants().length && groupHrRestaurants().length) {
    box.innerHTML = `${slot ? '' : `<h1>${trText('Headcount and turnover')}</h1>`}${await headcountSection(null)}`;
    return;
  }
  const st = await ccState(params); if (!st.mine.length) { return noAccess(); }
  const headP = headcountSection(st.ids);
  const [people, sick, hrs, holOf] = await Promise.all([
    ccPeople(st.ids),
    allRows(() => sb.from('requests').select('restaurant_id, person_id, start_date, end_date').in('restaurant_id', st.ids).eq('kind', 'sick').eq('status', 'approved').lte('start_date', st.to).gte('end_date', st.from).order('start_date')),
    allRows(() => sb.from('hours').select('restaurant_id, person_id, no_show').in('restaurant_id', st.ids).gte('work_date', st.from).lte('work_date', st.to).order('id')),
    holidaysFor(st.chosen, st.from, st.to),
  ]);
  const ok = (pid) => st.deptOk(people.find((p) => p.id === pid)?.department_id);
  const ps = people.filter((p) => st.deptOk(p.department_id));
  const len = Math.round((parseYmd(st.to) - parseYmd(st.from)) / 864e5) + 1;
  const on = (p, d) => (!p.start_date || p.start_date <= d) && (!p.end_date || p.end_date >= d);
  const rows = st.chosen.map((r) => {
    const mine = ps.filter((p) => p.restaurant_id === r.id);
    const atStart = mine.filter((p) => on(p, st.from)).length, atEnd = mine.filter((p) => on(p, st.to < today() ? st.to : today())).length;
    const starters = mine.filter((p) => p.start_date && p.start_date >= st.from && p.start_date <= st.to);
    const leavers = mine.filter((p) => p.end_date && p.end_date >= st.from && p.end_date <= st.to);
    const early = leavers.filter((p) => p.start_date && (parseYmd(p.end_date) - parseYmd(p.start_date)) / 864e5 < 90).length;
    const avgHc = (atStart + atEnd) / 2;
    const sd = sick.filter((s) => s.restaurant_id === r.id && ok(s.person_id)).reduce((a, s) => a + workDays(s.start_date, s.end_date, st.from, st.to, holOf(r.id), people.find((p) => p.id === s.person_id)?.work_days), 0);
    const hh = hrs.filter((h) => h.restaurant_id === r.id && ok(h.person_id)), worked = hh.filter((h) => !h.no_show).length, ns = hh.filter((h) => h.no_show).length;
    const turn = avgHc ? 100 * leavers.length / avgHc : null;
    return { r, atStart, atEnd, starters, leavers, early, turn, annual: turn == null ? null : turn * 365 / len, sd, worked, ns,
      sickPer: worked ? 100 * sd / worked : null, nsPer: hh.length ? 100 * ns / hh.length : null };
  });
  const bad = (x) => (x.annual != null && x.annual > 60) || (x.sickPer != null && x.sickPer > 5) || (x.nsPer != null && x.nsPer > 2) || x.early > 0;
  const shown = rows.filter((x) => !st.only || bad(x));
  const moves = ps.filter((p) => (p.start_date >= st.from && p.start_date <= st.to) || (p.end_date && p.end_date >= st.from && p.end_date <= st.to))
    .flatMap((p) => [p.start_date >= st.from && p.start_date <= st.to ? { p, w: 'Started', d: p.start_date } : null, p.end_date && p.end_date >= st.from && p.end_date <= st.to ? { p, w: 'Left', d: p.end_date } : null].filter(Boolean))
    .sort((a, b) => b.d.localeCompare(a.d));
  const months = (p) => p.start_date && p.end_date ? Math.max(0, Math.round((parseYmd(p.end_date) - parseYmd(p.start_date)) / 864e5 / 30.4)) : null;
  const dn = (id) => st.depts.find((d) => d.id === id)?.name || '';
  (slot || view).innerHTML = `${slot ? '' : ccHead(st, trText('Headcount and turnover'))}
    ${await headP}
    <h2>${trText('Coming and going in the period')}</h2>
    ${shown.length ? `<div class="grid-wrap"><table class="board"><thead><tr><th>Restaurant</th><th class="n">People at start</th><th class="n">At end</th><th class="n">Started</th><th class="n">Left</th><th class="n">Left within 90 days</th><th class="n">Turnover</th><th class="n">A year at this rate</th><th class="n">Sick days</th><th class="n">Sick days per 100 shifts</th><th class="n">No-shows per 100 shifts</th></tr></thead><tbody>
      ${shown.map((x) => `<tr><td>${esc(x.r.name)}</td><td class="n">${x.atStart}</td><td class="n">${x.atEnd}</td><td class="n">${x.starters.length || ''}</td><td class="n">${x.leavers.length || ''}</td><td class="n ${x.early ? 'bad' : ''}">${x.early || ''}</td>
        <td class="n">${pct(x.turn)}</td><td class="n ${x.annual > 60 ? 'bad' : ''}">${pct(x.annual, 0)}</td><td class="n">${x.sd || ''}</td><td class="n ${x.sickPer > 5 ? 'bad' : ''}">${x.sickPer == null ? '–' : x.sickPer.toFixed(1)}</td>
        <td class="n ${x.nsPer > 2 ? 'bad' : ''}">${x.nsPer == null ? '–' : x.nsPer.toFixed(1)}</td></tr>`).join('')}</tbody></table></div>`
      : '<div class="ok">No restaurant over the limits in this period.</div>'}
    <p class="muted" style="font-size:13px">Turnover = people who left ÷ average number of people. Flagged: over 60% a year, anyone leaving within 90 days of starting, more than 5 sick days or 2 no-shows per 100 shifts. Sick days are working days of approved sick leave.</p>
    <h2>Who started and who left <span class="muted" style="font-weight:300">${moves.length}</span></h2>
    ${moves.length ? `<div class="grid-wrap"><table class="board"><thead><tr><th>Date</th><th>Name</th>${st.chosen.length > 1 ? '<th>Restaurant</th>' : ''}<th>Department</th><th>Position</th><th></th><th class="n">Months worked</th></tr></thead><tbody>
      ${moves.map((m) => `<tr><td>${fullDate(m.d)}</td><td><a href="#/person?id=${m.p.id}" data-raw>${esc(m.p.full_name)}</a></td>${st.chosen.length > 1 ? `<td>${esc(st.rn(m.p.restaurant_id))}</td>` : ''}<td>${esc(dn(m.p.department_id))}</td><td>${esc(m.p.job_title || '')}</td>
        <td><span class="pill ${m.w === 'Left' ? 'declined' : 'approved'}">${m.w}</span></td><td class="n ${m.w === 'Left' && months(m.p) != null && months(m.p) < 3 ? 'bad' : ''}">${m.w === 'Left' && months(m.p) != null ? months(m.p) : ''}</td></tr>`).join('')}</tbody></table></div>` : '<p class="muted">Nobody started or left in this period.</p>'}`;
}

// ---- Package W: payroll change. A month against the month before and against the labour budget.
// Pay and names only where the person signed in sees pay (isHrOf), as on the Payroll page.
const payOf = (x) => (Number(x.gross) || 0) + (Number(x.allowance) || 0) + (Number(x.settle) || 0) + (Number(x.severance) || 0) + (Number(x.unusedPay) || 0);
async function showCCPayroll(params, slot) {
  const st = await ccState(params);
  const may = st.mine.filter((r) => isHrOf(r.id));
  if (!may.length) return slot ? undefined : noAccess();
  const rsel = may.some((r) => r.id === st.rsel) ? st.rsel : 'all';
  const rs = may.filter((r) => rsel === 'all' || r.id === rsel);
  const now0 = monthStart(businessDay());
  const asked = /^\d{4}-(0[1-9]|1[0-2])$/.test(params.get('m') || '') ? params.get('m') + '-01' : null;
  const m0 = asked && asked <= now0 ? asked : addMonths(businessDay(), -1), p0 = addMonths(m0, -1), ids = rs.map((r) => r.id);
  const failed = [];
  const [sales, budgets, gs, depts, ...per] = await Promise.all([
    reportRows(m0, monthEnd(m0) < businessDay() ? monthEnd(m0) : businessDay(), ids).catch(() => Object.assign([], { failed: rs.map((r) => r.name) })),
    q(sb.from('restaurant_budgets').select('restaurant_id, sales_budget, labour_target_pct').eq('month', m0).in('restaurant_id', ids)).catch(() => []),
    q(sb.from('group_settings').select('labour_target_pct')).catch(() => []),
    q(sb.from('departments').select('id, name').in('restaurant_id', ids)).catch(() => []),
    ...rs.map(async (r) => {
      try {
        const [now, prev, bridge, closed] = await Promise.all([payrollRows([r], m0), payrollRows([r], p0),
          q(sb.rpc('labour_bridge', { rid: r.id, p_month: m0 })).catch(() => null),
          q(sb.from('payroll_closes').select('month').eq('restaurant_id', r.id).eq('month', m0)).catch(() => [])]);
        return { r, now, prev, bridge, closed: (closed || []).length > 0 };
      } catch (e) { console.error(e); failed.push(r.name); return null; }
    }),
  ]);
  const got = per.filter(Boolean);
  const pids = [...new Set(got.flatMap((x) => x.now.concat(x.prev).map((y) => y.person_id)))];
  const people = pids.length ? await inChunks(pids, (c) => sb.from('people').select('id, full_name, department_id').in('id', c).order('id')).catch(() => []) : [];
  const person = (id) => people.find((p) => p.id === id);
  const dn = (id) => depts.find((d) => d.id === person(id)?.department_id)?.name || trText('No department');
  const list = got.map((x) => {
    const ch = {};
    for (const [k, rows] of [['a', x.prev], ['b', x.now]]) for (const y of rows) {
      const c = (ch[y.person_id] ||= { id: y.person_id, name: y.full_name || person(y.person_id)?.full_name || '', a: 0, b: 0 }); c[k] += payOf(y); }
    const all = Object.values(ch).map((c) => ({ ...c, d: c.b - c.a }));
    const bud = (budgets || []).find((b) => b.restaurant_id === x.r.id);
    const target = Number(bud?.labour_target_pct ?? gs?.[0]?.labour_target_pct ?? LABOUR_TARGET);
    const actual = sum(sales.filter((s) => s.restaurant_id === x.r.id && s.closed), 'net_sales');
    const fromBudget = Number(bud?.sales_budget) > 0;
    const base = fromBudget ? Number(bud.sales_budget) : actual;
    const depts2 = {};
    for (const c of all) { const d = (depts2[dn(c.id)] ||= { a: 0, b: 0 }); d.a += c.a; d.b += c.b; }
    return { ...x, pay: sum(all, 'b'), before: sum(all, 'a'), depts: Object.entries(depts2),
      movers: all.filter((c) => Math.round(c.d) !== 0).sort((a, b) => Math.abs(b.d) - Math.abs(a.d)).slice(0, 5),
      labour: x.bridge?.total != null ? Number(x.bridge.total) : null, budget: base > 0 ? (base * target) / 100 : null, fromBudget, target };
  });
  const signed = (v) => v == null ? '–' : `${Math.round(v) > 0 ? '+' : Math.round(v) < 0 ? '−' : ''}${rsd(Math.abs(v))}`;
  const change = (a, b) => `${signed(b - a)}${a > 0 ? ` (${b >= a ? '+' : '−'}${Math.abs((100 * (b - a)) / a).toFixed(1)}%)` : ''}`;
  const both = list.filter((x) => x.labour != null && x.budget != null);
  const T = { pay: sum(list, 'pay'), before: sum(list, 'before'), labour: sum(both, 'labour'), budget: sum(both, 'budget') };
  const basis = (x) => x.fromBudget ? trText('{p}% of budgeted sales').replace('{p}', x.target) : trText('{p}% of actual sales').replace('{p}', x.target);
  slot.innerHTML = `
    <div class="row" style="margin-bottom:16px;flex-wrap:wrap;align-items:flex-end"><div><label for="pv-m">${trText('Month')}</label><input type="month" id="pv-m" value="${m0.slice(0, 7)}" max="${now0.slice(0, 7)}"></div>
      ${may.length > 1 ? `<div><label for="pv-r">${trText('Restaurant')}</label><select id="pv-r"><option value="all">${trText('All restaurants')}</option>${may.map((r) => `<option value="${r.id}"${r.id === rsel ? ' selected' : ''}>${esc(r.name)}</option>`).join('')}</select></div>` : ''}</div>
    ${repFailNote(sales)}${failed.length ? `<div class="notice" role="alert">${esc(trText('Could not load the figures for: {x}. The totals leave them out.').replace('{x}', failed.join(', ')))}</div>` : ''}
    ${m0 === now0 ? `<p class="notice warn">${trText('This month is not finished: the figures will still change.')}</p>` : ''}
    <div class="kpis">${kpiBox(trText('Pay, RSD'), rsd(T.pay), esc(monthName(m0)))
      + kpiBox(trText('Change on the month before, RSD'), signed(T.pay - T.before), trText('{x}: {v} RSD').replace('{x}', esc(monthName(p0))).replace('{v}', rsd(T.before)))
      + (both.length ? kpiBox(trText('Labour cost against budget, RSD'), signed(T.labour - T.budget), trText('{c} cost, {b} budget').replace('{c}', rsd(T.labour)).replace('{b}', rsd(T.budget))) : '')}</div>
    <div class="grid-wrap sticky1"><table class="board"><thead><tr><th>${trText('Restaurant')}</th><th class="n">${trText('Pay, RSD')}</th><th class="n">${trText('Month before, RSD')}</th><th class="n">${trText('Difference')}</th><th class="n">${trText('Labour cost, RSD')}</th><th class="n">${trText('Labour budget, RSD')}</th><th class="n">${trText('Over or under')}</th><th></th></tr></thead><tbody>
      ${list.map((x) => `<tr><td>${esc(x.r.name)}</td><td class="n">${rsd(x.pay)}</td><td class="n">${rsd(x.before)}</td><td class="n">${change(x.before, x.pay)}</td><td class="n">${rsd(x.labour)}</td><td class="n" title="${esc(basis(x))}">${rsd(x.budget)}</td>
        <td class="n ${x.labour != null && x.budget != null && x.labour > x.budget ? 'bad' : ''}">${x.labour != null && x.budget != null ? signed(x.labour - x.budget) : '–'}</td><td>${x.closed ? `<span class="pill approved">${trText('Closed')}</span>` : `<span class="pill pending">${trText('Not closed')}</span>`}</td></tr>`).join('')}</tbody></table></div>
    <p class="muted" style="font-size:13px">${trText('Pay is gross pay, allowances and leaving pay. Labour cost also has employer contributions, agency and other labour costs. Labour budget is the labour target share of the sales budget, or of actual sales when there is no sales budget.')}</p>
    ${list.map((x) => `<h2>${esc(x.r.name)}: ${trText('biggest changes')}</h2>
      ${x.movers.length ? `<div class="grid-wrap"><table class="board"><thead><tr><th>${trText('Name')}</th><th>${trText('Department')}</th><th class="n">${trText('Month before, RSD')}</th><th class="n">${trText('Pay, RSD')}</th><th class="n">${trText('Difference')}</th></tr></thead><tbody>
        ${x.movers.map((c) => `<tr><td data-raw><a href="#/person?id=${c.id}">${esc(c.name)}</a></td><td>${esc(dn(c.id))}</td><td class="n">${rsd(c.a)}</td><td class="n">${rsd(c.b)}</td><td class="n">${signed(c.d)}</td></tr>`).join('')}</tbody></table></div>
        <div class="grid-wrap" style="margin-top:10px"><table class="board"><thead><tr><th>${trText('Department')}</th><th class="n">${trText('Month before, RSD')}</th><th class="n">${trText('Pay, RSD')}</th><th class="n">${trText('Difference')}</th></tr></thead><tbody>
        ${x.depts.map(([n, d]) => `<tr><td>${esc(n)}</td><td class="n">${rsd(d.a)}</td><td class="n">${rsd(d.b)}</td><td class="n">${change(d.a, d.b)}</td></tr>`).join('')}</tbody></table></div>`
        : `<div class="ok">${trText('No change in anyone\'s pay.')}</div>`}`).join('')}`;
  const nav = () => go(`#/cc/labour?open=payroll&m=${$('#pv-m').value}${$('#pv-r') ? '&r=' + $('#pv-r').value : ''}`);
  $('#pv-m').onchange = nav; if ($('#pv-r')) $('#pv-r').onchange = nav;
}

// ---- Restaurant settings, at restaurant level for the GM (decision 3): clock-in location, card terminals and the float.
// Budgets and labour targets stay with the group (HR › People).
async function showRestaurantSettings(params, slot) {
  const mine = (me?.restaurants || []).filter((r) => isHrOf(r.id));
  const want = oneRestaurant(mine.filter((r) => r.kind !== 'head_office'), params?.get('r'), 'Settings', slot);
  if (want === null) return;
  const rid = pageRestaurant(mine, want || currentRestaurant()?.id);
  if (!rid) return;
  const place = await q(sb.from('restaurants').select('id, name, latitude, clock_radius_m, clock_anywhere, card_terminals, standard_float, clock_photo').eq('id', rid)).then((r) => r[0] || null);
  if (!place) { slot.innerHTML = `<p class="muted">${trText('This restaurant is not available')}</p>`; return; }
  slot.innerHTML = `${placePick(mine.filter((r) => r.kind !== 'head_office').map((r) => [r.id, r.name]), rid, (id) => `#/settings?r=${id}`)}
    <p class="muted">${esc(place.name)}: what the GM sets for the restaurant. Budgets and labour targets are set by the group.</p>
    <details class="card fold"><summary>Clock-in location <span class="muted">${place.clock_anywhere ? 'Test mode: anywhere' : place.latitude != null ? `Set, ${place.clock_radius_m} m` : 'Not set'}</span></summary>
      <p class="muted">Stand inside ${esc(place.name)}, near the middle, and tap the button on your phone. Staff can then clock in within the radius.</p>
      ${place.clock_anywhere ? '<div class="notice">Test mode is on: staff can clock in from anywhere. It is switched off before the pilot.</div>' : ''}
      <label for="c-rad">Radius, metres</label><input id="c-rad" type="number" min="20" max="500" step="5" value="${place.clock_radius_m ?? 50}" style="max-width:160px">
      <div class="row" style="margin-top:12px"><button id="c-set">Save location from this phone</button></div><p class="error" id="c-smsg" role="alert"></p></details>
    <details class="card fold"><summary>${trText('Photo at clock-in')} <span class="muted">${trText(place.clock_photo ? 'On' : 'Not used')}</span></summary>
      <p class="muted">${trText('When on, staff take a selfie as they clock in. You see it on End of day before you confirm the hours. Photos are kept for checking hours only.')}</p>
      <label class="check"><input type="checkbox" id="cp-on" ${place.clock_photo ? 'checked' : ''}${isOwner() || me.is_group_hr ? '' : ' disabled'}> ${trText('Ask for a photo at clock-in')}</label>
      <p class="muted" style="font-size:13px">${trText('Only an owner or group HR switches this. When it goes on, the restaurant\'s staff read the data notice again and confirm it.')}</p>
      <p class="error" id="cp-msg" role="alert"></p></details>
      <details class="card fold"><summary>Card terminals <span class="muted">${(place.card_terminals || []).length ? esc(place.card_terminals.join(', ')) : 'One total'}</span></summary>
        <p class="muted">Name each terminal as it is labelled, one per line. End of day then asks for each batch total.</p>
        <label for="t-names">Terminals</label><textarea id="t-names" rows="3" placeholder="Bar&#10;Floor&#10;Terrace">${esc((place.card_terminals || []).join('\n'))}</textarea>
        <div class="row" style="margin-top:12px"><button id="t-save">Save terminals</button></div><p class="error" id="t-msg" role="alert"></p></details>
      <details class="card fold"><summary>Float <span class="muted">${place.standard_float != null ? rsd(place.standard_float) + ' RSD' : 'Not set'}</span></summary>
        <p class="muted">The cash left in the till every night. End of day fills it in, and asks for a reason when it is different.</p>
        <label for="f-std">Usual float, RSD</label><input id="f-std" inputmode="numeric" value="${place.standard_float != null ? Math.round(place.standard_float) : ''}" style="max-width:200px">
        <div class="row" style="margin-top:12px"><button id="f-save">Save float</button></div><p class="error" id="f-msg" role="alert"></p></details>`;
  if ($('#cp-on')) $('#cp-on').onchange = async (e) => {
    e.target.disabled = true;
    try { const on = await q(sb.rpc('set_clock_photo', { rid, on_off: e.target.checked }));
      sessionStorage.setItem('flash', trText(on ? 'Staff now take a photo at clock-in.' : 'No photo at clock-in.')); render(); }
    catch (err) { $('#cp-msg').textContent = plainError(err); e.target.checked = !e.target.checked; e.target.disabled = false; }
  };
  if ($('#t-save')) $('#t-save').onclick = async (e) => {
    e.target.disabled = true;
    try {
      const names = $('#t-names').value.split('\n').map((x) => x.trim()).filter(Boolean);
      await q(sb.rpc('set_card_terminals', { rid, names }));
      sessionStorage.setItem('flash', names.length ? `Card terminals saved: ${names.join(', ')}.` : 'Back to one card terminal total.'); render();
    } catch (err) { $('#t-msg').textContent = plainError(err); e.target.disabled = false; }
  };
  if ($('#f-save')) $('#f-save').onclick = async (e) => {
    e.target.disabled = true;
    try {
      const v = $('#f-std').value.trim() === '' ? null : parseMoney($('#f-std').value);
      if (v != null && !(v >= 0)) throw new Error('Check the amount.');
      await q(sb.rpc('set_standard_float', { rid, amount: v }));
      sessionStorage.setItem('flash', v == null ? 'No usual float set.' : `Usual float saved: ${rsd(v)} RSD.`); render();
    } catch (err) { $('#f-msg').textContent = plainError(err); e.target.disabled = false; }
  };
  if ($('#c-set')) $('#c-set').onclick = async (e) => {
    const b = e.target; b.disabled = true; $('#c-smsg').textContent = ''; b.textContent = 'Finding this phone…';
    try {
      const pos = await getPosition();
      await q(sb.rpc('set_restaurant_location', { rid, lat: pos.coords.latitude, lng: pos.coords.longitude, acc: pos.coords.accuracy,
        radius: Math.min(500, Math.max(20, parseInt($('#c-rad').value, 10) || 50)) }));
      sessionStorage.setItem('flash', `Location saved (accurate to about ${Math.round(pos.coords.accuracy)} m).`);
      render();
    } catch (err) { $('#c-smsg').textContent = plainError(err); b.disabled = false; b.textContent = 'Save location from this phone'; }
  };
}

// ------------------------------------------------------------------ Settings: one page, in groups, with a search box
// [group, its parts: [key for ?g=, heading or '', draw]]
function settingsGroups() {
  const hr = groupHrRestaurants().length > 0;
  const restaurant = (me.restaurants || []).some((r) => isHrOf(r.id));
  return [
    canSystem() ? ['setup', 'Settings only you can fill', [['setup', '', showSetupSettings]]] : null,
    restaurant ? ['restaurant', 'Restaurant', [['restaurant', '', showRestaurantSettings]]] : null,
    hr ? ['group', 'Group', [['companies', 'Companies', showCompanySettings], ['restaurants', 'Restaurants', (p, el) => showCompanySettings(p, el, true)]]] : null,
    hr ? ['law', 'Law', [['law', '', showLawSettings]]] : null,
    hr ? ['people', 'People', [['access', '', showAccessSettings]]] : null,
  ].filter(Boolean);
}
async function showSettings(params) {
  const groups = settingsGroups();
  if (!groups.length) return noAccessPage('Restaurant settings are for the GM, group HR and owners.');
  view.className = 'narrowpage';
  const want = params.get('g') || (params.get('r') ? 'restaurant' : '');
  const wanted = (key, parts) => want === key || parts.some(([k]) => k === want);
  const opened = JSON.parse(sessionStorage.getItem('set_open') || '[]');
  view.innerHTML = `<h1>${trText('Settings')}</h1>
    <input type="search" id="set-find" aria-label="${esc(trText('Search settings'))}" placeholder="${esc(trText('Search settings'))}">
    ${canSystem() ? `<p style="margin:10px 0 0"><a class="btn" href="#/health">${trText('System check')}</a></p>` : ''}
    ${groups.map(([key, name, parts]) => `<details class="card fold setgrp${key === 'setup' ? ' hl' : ''}" data-g="${key}"${groups.length === 1 || wanted(key, parts) || (!want && (opened.includes(key) || (key === 'setup' && isOwner()))) ? ' open' : ''}>
      <summary>${trText(name)}</summary>${parts.map(([k, head]) => `<div class="setpart" data-part="${k}">${head ? `<h2>${trText(head)}</h2>` : ''}<div class="setbody"><p class="muted">${trText('Loading…')}</p></div></div>`).join('')}</details>`).join('')}
    <p class="muted" id="set-none" hidden>${trText('Nothing matches.')}</p>`;
  const grp = [...view.querySelectorAll('details.setgrp')];
  grp.forEach((d) => d.addEventListener('toggle', () => { if (!$('#set-find')?.value) sessionStorage.setItem('set_open', JSON.stringify(grp.filter((x) => x.open).map((x) => x.dataset.g))); }));
  await Promise.all(groups.flatMap(([, , parts]) => parts.map(async ([k, , draw]) => {
    const box = view.querySelector(`[data-part="${k}"] .setbody`);
    try { await draw(params, box); }
    catch (e) { console.error(e); box.innerHTML = `<p class="error" role="alert">${esc(plainError(e))}</p>`; }
  })));
  if (!$('#set-find')) return;
  let before = null;
  $('#set-find').oninput = () => {
    const f = fold($('#set-find').value);
    if (f && !before) before = grp.map((d) => d.open);
    let any = false;
    grp.forEach((d, i) => {
      const inHead = f && fold(d.querySelector('summary').textContent).includes(f);
      let hit = !f || inHead;
      d.querySelectorAll('.setbody > *, .setbody .list > *').forEach((el) => {
        if (el.classList.contains('list')) return;
        const on = !f || inHead || fold(el.textContent).includes(f);
        el.classList.toggle('nomatch', !on);
        if (on && f) hit = true;
      });
      d.hidden = !hit; any = any || hit;
      d.open = f ? hit : before ? before[i] : d.open;
    });
    $('#set-none').hidden = any;
    if (!f) before = null;
  };
  const target = want && view.querySelector(`[data-part="${want}"]`);
  if (target && want !== 'restaurant') target.scrollIntoView({ block: 'start' });
}

// ------------------------------------------------------------------ restaurant level: help the team sign in and clock in
// Little to see here on purpose: names and positions, a new PIN when someone forgot theirs, and the way to fix clock times.
async function showStaffHelp() {
  const mine = managedRestaurants();
  const cur = currentRestaurant();
  const r = mine.find((x) => x.id === cur?.id) || mine[0];
  if (!r) { if (groupHrRestaurants().length) { location.replace('#/people'); return; } return noAccess(); }
  const [people, depts, pins] = await Promise.all([
    q(sb.from('people').select('id, full_name, department_id, job_title, user_id, end_date').eq('restaurant_id', r.id).order('full_name')),
    q(sb.from('departments').select('id, name').eq('restaurant_id', r.id).order('sort_order')),
    q(sb.rpc('pin_status', { rid: r.id })).catch(() => []),
  ]);
  const list = people.filter((p) => !p.end_date || p.end_date >= today());
  const hr = isHrOf(r.id);
  const pin = (id) => pins.find((x) => x.person_id === id);
  const dn = (id) => depts.find((d) => d.id === id)?.name || '';
  view.innerHTML = `<p class="eyebrow" data-raw>${esc(r.name)}</p><h1>Team</h1>
    <p class="lead">Help someone sign in or fix their clock times. Tap a name to open the person.</p>
    <div class="row" style="margin:12px 0 18px"><input id="find" type="search" aria-label="Search by name" placeholder="Search by name" style="max-width:320px"><span class="spacer"></span>
      <a class="btn" href="#/end?at=hours">Fix clock times</a>${hr ? `<button id="addst">${trText('Add a starter')}</button><a class="btn" href="#/settings">Settings</a>` : ''}</div>
    <div id="pinmsg" role="status"></div>
    <div class="grid-wrap"><table class="board" id="tl"><thead><tr><th>Name</th><th>Position</th><th>Sign-in</th><th></th></tr></thead><tbody>
    ${list.map((p) => { const s = pin(p.id); const can = hr || !p.user_id;
      return `<tr data-name="${esc(fold(p.full_name))}"><td data-raw><a class="plink" href="#/person?id=${p.id}">${esc(p.full_name)}</a></td><td data-raw>${esc(p.job_title || dn(p.department_id))}</td>
        <td>${s?.locked ? '<span class="bad">Locked after wrong PINs</span>' : s?.has_pin ? 'PIN set' : '<span class="warn">No PIN yet</span>'}</td>
        <td class="n">${can ? `<button class="link" data-pin="${p.id}" data-n="${esc(p.full_name)}">New PIN</button>` : '<span class="muted">Ask HR</span>'}</td></tr>`; }).join('')}
    </tbody></table></div>
    <p class="muted" style="font-size:13px">A new PIN works once: the person then chooses their own. If it is not used within 7 days it stops working.</p>`;
  if ($('#addst')) $('#addst').onclick = () => starterSheet(r, depts);
  $('#find').oninput = () => { const f = fold($('#find').value); view.querySelectorAll('#tl tbody tr').forEach((tr) => { tr.hidden = f && !tr.dataset.name.includes(f); }); };
  view.querySelectorAll('[data-pin]').forEach((b) => { b.onclick = async () => {
    const v = newPin(); b.disabled = true; const m = $('#pinmsg');
    try { await q(sb.rpc('set_pin', { pid: b.dataset.pin, pin: v }));
      m.className = 'ok'; m.innerHTML = `${esc(trText('New PIN for'))} <b data-raw>${esc(b.dataset.n)}</b>: <b data-raw>${esc(v)}</b>. ${esc(trText('Tell them now; it will not be shown again.'))}`;
    } catch (e) { m.className = 'error'; m.textContent = plainError(e); }
    b.disabled = false; window.scrollTo(0, 0); }; });
}

// Simplify: addresses that moved. Each returns [new path, extra query].
const OLD_ROUTES = {
  '/g': () => [homePath(), ''],
  '/inbox': () => ['/tasks', ''],
  '/cc/forecast': () => ['/cc', 'open=forecast'],
  '/cc/rank': () => ['/cc', 'open=rank'],
  '/cc/team': () => (ccRestaurants().length ? ['/cc/labour', 'open=team'] : null),   // group HR without reports keeps the headcount page
  '/cc/payroll': () => (ccRestaurants().length ? ['/cc/labour', 'open=payroll'] : null),
  '/hr/settings': () => ['/settings', 'g=law'],
  '/setup-left': () => ['/settings', 'g=setup'],
  '/hr/access': () => ['/settings', 'g=access'],
  '/hr/companies': () => ['/settings', 'g=companies'],
  '/hr/restaurants': () => ['/settings', 'g=restaurants'],
};
// Feels fast: after 250 ms without a page, dim the old one and show a thin bar, so nobody taps twice.
let slowTimer = null;
const keep = { path: null, y: 0, focus: null };
async function renderOnce() {
  pageLoading = true;
  clearTimeout(slowTimer); slowTimer = setTimeout(() => document.body.classList.add('loading'), 250);
  // The same page drawn again (after a save): keep the scroll position and the field in use.
  keep.path = lastHash; keep.y = window.scrollY; keep.focus = document.activeElement?.id || null;
  try {
    if (!sheet.hidden || sheet.innerHTML) { sheet.hidden = true; sheet.innerHTML = ''; }
    // R: a cold start with no signal gives up on the network after 5 s when this phone has a saved page to show.
    const coldCap = (p) => { const k = !me && staffCacheKey(); return k && localStorage.getItem(k)
      ? Promise.race([p, new Promise((_, no) => setTimeout(() => no(new Error('network: timed out')), window.__slowNet ? 500 : 5000))]) : p; };
    const { data: { session } } = await coldCap(sb.auth.getSession());
    const { path, params } = route();
    if (!session) {
      // Offline with the sign-in still saved: show what was saved, never a reload loop (fresh board L).
      const saved = (() => { try { return Object.keys(localStorage).some((k) => /^sb-.+-auth-token$/.test(k) && !!localStorage.getItem(k)); } catch (_) { return false; } })();
      if (saved && showCached(new Error('network: no connection'))) return;
      if (saved && !navigator.onLine) { view.innerHTML = `<div class="notice" role="status">${esc(trText('No connection. Check wifi or mobile data, then try again.'))} <button type="button" class="link" onclick="location.reload()">${esc(trText('Try again'))}</button></div>`; return; }
      me = null; signedOutPage(path, params); return;
    }
    // Signed in on a sign-in address (the door was still showing): start on Today.
    if (path === '/pick' || path === '/in' || path.startsWith('/login/')) { go('#/'); return; }
    document.body.classList.remove('doors');
    sessionStorage.removeItem('door_note');
    if (!me) await coldCap(loadMe());
    if (!me) { showNotOnList(session.user.email); return; }
    if (await idleExpired()) { await signOut(idleNote()); return; }
    if (hasManagerRole() && !me.strong) {
      // Managers finish the strong sign-in before anything else.
      setChrome(true); $('#more-btn').hidden = true;
      if (sessionMethods(session).includes('password') || sessionStorage.getItem('pw_set')) await showSecondStep();
      else showSetPassword(() => render());
      return;
    }
    if (hasManagerRole() && me.strong && session.user?.user_metadata?.temp_password && !sessionStorage.getItem('pw_set')) {
      // Signed in with a temporary password from HR: choose your own, once the 2-step code is done
      // (Supabase only lets a password change through after the second step when 2-step is on).
      setChrome(true); $('#more-btn').hidden = true;
      showSetPassword(() => { me = null; render(); });
      return;
    }
    // HR phase 2: the privacy sheet at first sign-in, confirmed once with a tap and the PIN.
    if (me.privacy_seen === false && path !== '/privacy') { setChrome(true); $('#more-btn').hidden = true; showPrivacyFirst(); return; }
    const back = sessionStorage.getItem('after_login');
    const backPid = sessionStorage.getItem('after_login_pid'); sessionStorage.removeItem('after_login_pid');
    if (back && backPid && backPid !== me.person_id) sessionStorage.removeItem('after_login');
    else if (back) { sessionStorage.removeItem('after_login'); if (path === '/' && back !== location.hash) { go(back); return; } }
    // Decision 9: owner, CEO and group HR open on the group page the first time, then wherever they were last.
    // Home is the first tab of this role: owners on group Today, group HR on People. #/ is then only "My shift",
    // for those of them who clock in.
    const firstTime = !sessionStorage.getItem('landed');
    sessionStorage.setItem('landed', '1');
    if (path === '/' && groupKind() && (firstTime || !hasOwnShifts())) { location.replace('#' + homePath()); return; }
    // Old addresses (bookmarks, links in messages) still land in the right place.
    const moved = OLD_ROUTES[path]?.();
    if (moved) { const [to, extra] = moved; const qs = [params.toString(), extra].filter(Boolean).join('&'); location.replace(`#${to}${qs ? '?' + qs : ''}`); return; }
    // Account pages (my details, security, your data) stay in the group frame for group users: the frame never flips.
    if (params.get('r')) syncPick(params.get('r'));
    inGroup = groupKind() || (GROUP_PATHS.test(path) && isGroupUser());
    document.body.classList.toggle('grp', inGroup);
    const cur = currentRestaurant();
    applyTheme(inGroup ? LAF : cur?.theme, inGroup ? 'Lafayette Group' : cur?.name);
    renderNav(path);
    view.className = '';
    if (path === '/endofday') { go(`#/end?${params.toString()}`); return; }
    if (path === '/close' || path === '/hours') { go(`#/end?${params.toString()}${path === '/hours' ? '&at=hours' : ''}`); return; }
    if (path === '/report') { go(ccRestaurants().length ? `#/cc${currentRestaurant() && !groupKind() ? '?r=' + currentRestaurant().id : ''}` : '#/'); return; }
    if (path === '/cc/export' || path === '/hr/export') { go(`#/exports${params.toString() ? '?' + params.toString() : ''}`); return; }
    const pages = { '/exports': showExports, '/staff': showStaffHelp, '/rota': showRota, '/leave': showLeave, '/requests': showRequests, '/end': showEnd, '/weekhours': showWeekHours,
      '/cc': showCC, '/g/today': showGroupToday, '/people': showPeople, '/person': showPerson, '/security': showSecurity, '/letter': showLetter, '/team': showTeamRota,
      '/hr/checks': showHrChecks, '/hr/forms': showHrForms, '/form': showForm, '/signoff': showSignoff, '/borrow': showBorrow, '/handhours': showHandHours, '/extra': showExtra, '/audits': showAudits, '/audit-templates': showAuditTemplates, '/cc/audits': showCCAudits, '/doc-dates': showDocDates, '/inspect': showInspect, '/survey': showSurvey, '/hr/surveys': showHrSurveys, '/cc/rank': showCCRank, '/cc/labour': showCCLabour, '/cc/forecast': showCCForecast, '/cc/cash': showCCCash, '/cc/team': showCCTeam, '/cc/payroll': showCCPayroll, '/hr/leave': showHrLeave, '/hr/pay': showHrPay, '/hr/payroll': showHrPayroll, '/hr/payslips': showHrPayslips, '/privacy': () => showPrivacy(true), '/me': showMe, '/myhours': showMyHours, '/settings': showSettings, '/more': showMore, '/tasks': showTasks, '/health': showHealth, '/checklists': showChecklists, '/checkhistory': showCheckHistory, '/issues': showIssues, '/lead': showLead };
    const isMgr = me.roles.some((r) => r.role !== 'staff');
    if (path !== '/' && !pages[path]) { notFoundPage(); afterPage(path); return; }
    await ((path === '/security' && !isMgr) || path === '/' ? showToday : pages[path])(params);
    if (route().path !== path) return;   // the page sent us elsewhere: that render shows the note
    if (path === '/end') alsoLogOffer();
    const flash = sessionStorage.getItem('flash');
    if (flash) { sessionStorage.removeItem('flash'); view.insertAdjacentHTML('afterbegin', `<div class="ok" role="status">${esc(flash)}</div>`); }
    afterPage(path);
    cachePage(path);
    helpCard(path);
    if (inGroup && GROUP_PATHS.test(path)) tableDownloads(path);
    renderPicker();
  } catch (e) { if (!showCached(e)) fail(e, true); }
  finally { pageLoading = false; clearTimeout(slowTimer); document.body.classList.remove('loading'); }
}
// Offline staff still see their last shifts and the team rota, marked with when they were saved.
const CACHE_PATHS = ['/', '/team', '/leave'];
// Fresh board G: on a cold start with no signal, "me" never loads; the last staff person on this phone is remembered
// (only an id, cleared on sign-out) so the saved shifts still show.
const staffCacheKey = () => { const pid = me ? (!hasManagerRole() ? me.person_id : null) : localStorage.getItem('last_staff_pid');
  return pid ? `cache:${pid}:${location.hash || '#/'}` : null; };
// First visit to a tab: three lines on what it is for and what to do first. Dismissed once per person and device.
const HELP = {
  '/': { mgr: ['What needs you at your restaurant today.', 'Start with the tasks near the top.', 'Close the day with the End of day button.'], staff: ['Your shift today and what waits for you.', 'Clock in here when you arrive.', 'Then look at your tasks.'] },
  '/g/today': ['Yesterday and what needs you, across your restaurants.', 'Start with any restaurant marked red.', 'Pick one restaurant at the top to see only that one.'],
  '/rota': ['Who works when.', 'Plan next week, then publish it.', 'Staff see the week only after you publish.'],
  '/team': ['Your shifts first, then the whole team.', 'Check this week and next.', 'To ask for a day off, open Me.'],
  '/tasks': ['Everything waiting for you, most urgent first.', 'Do the ones under Now first.', 'A task leaves the list once it is done.'],
  '/staff': ['Your people and how they sign in.', 'Tap a name to open the person.', 'Reset a PIN or fix clock times here.'],
  '/people': ['Everyone, with contract, pay and documents.', 'Tap a name to open the person.', 'Only problems are flagged.'],
  '/me': ['Your hours, leave, payslips and details.', 'Ask for days off here.', 'Check that your phone and email are right.'],
  '/cc': ['Sales, labour, cash and audits.', 'Start on Overview.', 'Use Exports to download the figures.'],
  '/hr/payroll': ['The monthly pay file.', 'Check the warnings first.', 'Pay items and payslips are next to it.'],
  '/more': ['Everything else you can open.', 'The tiles are grouped by job.', 'Sign out is at the bottom.'],
};
function helpCard(path) {
  if (!me?.person_id && !me?.full_name) return;
  if (!mainPages().some(([h]) => h === path)) return;
  const lines = Array.isArray(HELP[path]) ? HELP[path] : HELP[path]?.[roleKind() === 'mgr' ? 'mgr' : 'staff'];
  const key = `help:${me.person_id || me.full_name}:${path}`;
  if (!lines || localStorage.getItem(key)) return;
  const card = document.createElement('aside');
  card.className = 'card helpcard';
  card.setAttribute('aria-label', trText('How this page works'));
  card.innerHTML = `<div>${lines.map((l) => `<p>${esc(trText(l))}</p>`).join('')}</div><button type="button">${trText('Got it')}</button>`;
  card.querySelector('button').onclick = () => { localStorage.setItem(key, '1'); card.remove(); };
  let at = view.querySelector('h1');
  while (at && at.parentElement !== view) at = at.parentElement;
  if (at) at.after(card); else view.prepend(card);
}
function cachePage(path) {
  const k = staffCacheKey(); if (!k || !CACHE_PATHS.includes(path)) return;
  if (me) localStorage.setItem('last_staff_pid', me.person_id);
  try { localStorage.setItem(k, JSON.stringify({ at: nowBG().slice(11, 16), html: view.innerHTML })); } catch (e) { /* storage full: skip */ }
}
function showCached(err) {
  const k = staffCacheKey(); if (!k || !/fetch|network|load failed|timed out|abort/i.test(String(err?.message || err) + (err?.name || ''))) return false;
  let c = null; try { c = JSON.parse(localStorage.getItem(k) || 'null'); } catch (e) { c = null; }
  if (!c) return false;
  view.innerHTML = `<div class="notice" role="status">${esc(trText('No connection. This is what you saw as of {t}.').replace('{t}', c.at))} <button type="button" class="link" id="cache-retry">${esc(trText('Try again'))}</button></div>${c.html}`;
  view.querySelectorAll('button:not(#cache-retry), input, select, textarea').forEach((el) => { el.disabled = true; });
  $('#cache-retry').onclick = () => render();
  return true;
}

// One danger style for everything that removes, refuses or undoes (decision d1), set in one place.
const DANGER = '[data-dec], #clear, #n-del, #unlock, #unpublish, #me-rm, [data-nope], [data-cancel], #d-signout, .ns, #dr-x';
function markDanger(root) { root.querySelectorAll(DANGER).forEach((b) => { if (b.tagName === 'BUTTON') b.classList.add('danger'); }); }
new MutationObserver(() => markDanger(sheet)).observe(sheet, { childList: true });
// Each screen gets its own tab title, and screen readers start at its heading (not the whole page read out again).
let lastPath = null, lastHash = null;
function afterPage(path) {
  markDanger(view);
  view.querySelectorAll('.subtabs a.on').forEach((x) => x.setAttribute('aria-current', 'page'));
  const h1 = view.querySelector('h1');
  document.title = `${h1 ? h1.textContent.trim() + ' · ' : ''}${inGroup ? 'Lafayette Group' : currentRestaurant()?.name || 'Lafayette Group'}`;
  if (path !== lastPath) {
    window.scrollTo(0, 0);
    if (h1 && !sheet.contains(document.activeElement)) { h1.tabIndex = -1; h1.focus({ preventScroll: true }); }
  } else if (keep.path === location.hash) {
    // Saved and redrawn: stay where you were, on the field you were in.
    window.scrollTo(0, keep.y);
    const f = keep.focus && document.getElementById(keep.focus); if (f && view.contains(f)) f.focus({ preventScroll: true });
  }
  lastPath = path; lastHash = location.hash;
  // Phones: the tab strip scrolls; bring the open tab into sight.
  const on = view.querySelector('.hrtabs a.on'); const strip = on?.parentElement;
  if (on && strip.scrollWidth > strip.clientWidth) strip.scrollLeft += on.getBoundingClientRect().left - strip.getBoundingClientRect().left - (strip.clientWidth - on.offsetWidth) / 2;
}

// Kept on for the 30-minute sign-out only on a person's own phone (managers: a phone not marked as shared).
const personalPhone = () => ownPhone() || (hasManagerRole() && localStorage.getItem('my_phone') !== '0'
  && matchMedia('(pointer: coarse)').matches && Math.min(screen.width, screen.height) < 600);
async function signOut(reason = '') {
  if (!reason || !personalPhone()) await dropPush();
  localStorage.removeItem('last_staff_pid');
  // Signed out for being away: say why, and come back to the same page after signing in.
  if (reason) {
    sessionStorage.setItem('door_note', reason);
    if (location.hash && location.hash !== '#/' && location.hash !== '#') { sessionStorage.setItem('after_login', location.hash); if (me) sessionStorage.setItem('after_login_pid', me.person_id); }
  } else { sessionStorage.removeItem('after_login'); sessionStorage.removeItem('after_login_pid'); }
  // Only the same person comes back to the same restaurant and page.
  localStorage.removeItem('hub_p');
  // This device only: signing out the till tablet must not sign a manager out on their phone.
  try { await sb.auth.signOut({ scope: 'local' }); } catch (e) { console.error(e); }
  localStorage.removeItem('last_active');
  me = null; inGroup = false; $('#pickbar').hidden = true; sessionStorage.removeItem('pw_set'); sessionStorage.removeItem('landed'); sessionStorage.removeItem('totp_setup'); location.hash = ''; render();
}

// Shared restaurant devices: sign out after a quiet spell. The last activity is kept on the device,
// so closing and reopening the tab does not restart the clock.
const touch = () => localStorage.setItem('last_active', String(Date.now()));
let touched = 0;
['pointerdown', 'keydown', 'scroll'].forEach((ev) => window.addEventListener(ev, () => { const n = Date.now(); if (n - touched > 5000) { touched = n; touch(); } }, { passive: true }));
// Decision 1: a person's own phone stays signed in. Decision 2: never sign out while a form has unsaved figures.
const ownPhone = () => localStorage.getItem('my_phone') === '1' && localStorage.getItem('my_phone_pid') === me?.person_id;
async function idleExpired() {
  if (!me) return false;
  if (!hasManagerRole() && ownPhone()) return false;
  if (leaveGuard?.()) { touch(); return false; }
  const limit = idleMinutes() * 60e3;
  const last = Number(localStorage.getItem('last_active') || 0);
  // A sign-in newer than the last activity starts a fresh clock.
  const { data: { session } } = await sb.auth.getSession();
  const signedInAt = Date.parse(session?.user?.last_sign_in_at || '') || 0;
  if (!last || signedInAt > last) { touch(); return false; }
  return Date.now() - last > limit;
}
const idleMinutes = () => (hasManagerRole() ? 30 : 10);
const idleNote = () => trText('You were signed out after {n} minutes without use. Sign in to carry on where you were.').replace('{n}', String(idleMinutes()));
const idleCheck = async () => { if (await idleExpired()) signOut(idleNote()); };
setInterval(idleCheck, 30e3);
document.addEventListener('visibilitychange', () => { if (!document.hidden) idleCheck(); });

// Pop-up sheets behave as dialogs: the page behind is out of reach, focus goes in, and comes back on close.
let sheetReturn = null;
new MutationObserver(() => {
  const open = !sheet.hidden && sheet.firstElementChild;
  for (const el of [$('header.top'), view, $('#tabs'), $('footer.foot')]) if (el) el.inert = !!open;
  if (open) {
    if (!sheet.contains(document.activeElement)) {
      sheetReturn = sheetReturn || document.activeElement;
      const dlg = sheet.firstElementChild;
      dlg.setAttribute('aria-modal', 'true');
      if (!dlg.getAttribute('role')) dlg.setAttribute('role', 'dialog');
      const first = dlg.querySelector('input:not([type=hidden]):not([disabled]), select, textarea, button:not([disabled])');
      (first || dlg).focus?.();
    }
    sheet.querySelectorAll('.error:not([role])').forEach((e) => e.setAttribute('role', 'alert'));
  } else if (sheetReturn) {
    const back = sheetReturn; sheetReturn = null;
    if (back.isConnected) back.focus?.();
  }
}).observe(sheet, { attributes: true, attributeFilter: ['hidden'], childList: true });
$('#logo-img').onerror = () => { $('#logo-img').style.display = 'none'; const t = $('#logo-text'); t.hidden = false; t.style.cssText = 'display:flex;flex-direction:column;align-items:center'; };
if ($('#logo-img').complete && !$('#logo-img').naturalWidth) $('#logo-img').onerror();
document.addEventListener('keydown', (e) => { if (e.key === 'Escape') { if (!sheet.hidden) { sheet.hidden = true; sheet.innerHTML = ''; } } });
sb.auth.onAuthStateChange((event) => {
  if (event === 'SIGNED_IN' && !me) setTimeout(render, 0);
  if (event === 'SIGNED_OUT') { me = null; setTimeout(render, 0); }
});
window.addEventListener('hashchange', render);
render();
const APP_V = 100;   // raise with app_min_version() in the database when an old app would break
// Home screen app: works as an installed app, and opens with a clear message when there is no signal.
if ('serviceWorker' in navigator && !window.__MOCK_SB__ && location.protocol === 'https:') {
  navigator.serviceWorker.register('sw.js').catch((e) => console.error(e));
  // A new release: the new worker takes over, and the page reloads at the next move between pages (never in the middle
  // of a form), so nobody keeps running an old app against a newer database. It is also checked when the app comes back.
  let fresh = false;
  const hadController = !!navigator.serviceWorker.controller;
  navigator.serviceWorker.addEventListener('controllerchange', () => { if (hadController) fresh = true; });
  window.addEventListener('hashchange', () => { if (fresh) location.reload(); });
  document.addEventListener('visibilitychange', () => {
    if (document.visibilityState !== 'visible') return;
    if (fresh) { if (!leaveGuard?.()) location.reload(); return; }
    navigator.serviceWorker.getRegistration().then((r) => r?.update()).catch(() => {});
    checkAppVersion();
  });
  checkAppVersion();
}
// The database says which app version it needs; an older cached app fetches the new one and reloads (once a minute at most).
async function checkAppVersion() {
  try {
    const need = await q(sb.rpc('app_min_version'));
    if (!(Number(need) > APP_V)) return;
    const last = Number(sessionStorage.getItem('appv-reload') || 0);
    if (Date.now() - last < 60000) return;
    sessionStorage.setItem('appv-reload', String(Date.now()));
    const r = await navigator.serviceWorker.getRegistration(); await r?.update();
    for (const k of await caches.keys()) await caches.delete(k);
    location.reload();
  } catch { /* an older database has no version check yet */ }
}
window.addEventListener('offline', () => { if (!$('#offline')) document.body.insertAdjacentHTML('afterbegin', '<div id="offline" class="offline" role="status">You are offline. Clocking in and saving need a connection.</div>'); });
window.addEventListener('online', () => { $('#offline')?.remove(); });
