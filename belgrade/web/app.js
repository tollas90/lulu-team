// Belgrade group back office.
// Staff: name + PIN; my schedule, days off and leave.
// Managers: email + strong password + 2-step; Close the day, hours, rota, requests, people and access, control centre.
// Everything a person can see or change is decided by the database's access rules;
// these pages only show what the database returns.
import { SUPABASE_URL, SUPABASE_KEY } from './config.js';

// Pinned to an exact version so a new release can never change sign-in without us testing it first.
let lib = null;
try { lib = window.__MOCK_SB__ ? null : await import('https://cdn.jsdelivr.net/npm/@supabase/supabase-js@2.120.0/+esm'); }
catch (e) {
  document.querySelector('#view').innerHTML = '<div class="narrow" style="margin-top:4vh"><h1>No connection</h1><p class="lead">The page could not load. Check the wifi, then <a href="">try again</a>.</p></div>';
  throw e;
}
const sb = window.__MOCK_SB__ || lib
  .createClient(SUPABASE_URL, SUPABASE_KEY, { auth: { persistSession: true, detectSessionInUrl: true, experimental: { passkey: true } } });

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
const isManagerOf = (rid) => !!me?.strong && me.roles.some((r) => MANAGER_ROLES.includes(r.role) && (r.restaurant_id === null || r.restaurant_id === rid));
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
  const [path, query] = (location.hash.slice(1) || '/').split('?');
  return { path, params: new URLSearchParams(query || '') };
}
function go(hash) { if (location.hash === hash) render(); else location.hash = hash; }

// ------------------------------------------------------------------ sign-in (signed out)
// Two doors, as in LULU: staff with name + PIN, managers with email + strong password + a second step.
const LOCK_ICON = '<svg viewBox="0 0 24 24"><rect x="5" y="11" width="14" height="9.5"/><path d="M8 11V8a4 4 0 0 1 8 0v3"/></svg>';
const PERSON_ICON = '<svg viewBox="0 0 24 24"><circle cx="12" cy="8.5" r="3.8"/><path d="M4.5 20.5c1.2-3.6 4-5.5 7.5-5.5s6.3 1.9 7.5 5.5"/></svg>';

function signedOutPage(path) {
  setChrome(false);
  view.className = 'narrowpage';
  if (path === '/login/staff') return showStaffLogin();
  if (path === '/login/manager') return showManagerLogin();
  view.innerHTML = `<div class="narrow" style="margin-top:4vh">
    <p class="eyebrow">Team</p>
    <h1>How would you like to sign in?</h1>
    <p class="lead">Are you on the team, or a manager?</p>
    <div class="tiles">
      <a class="tile" href="#/login/staff"><span class="ic">${PERSON_ICON}</span>
        <span class="t"><b>Staff</b><span>My schedule, days off and leave</span></span><span class="badge">Name + PIN</span></a>
      <a class="tile" href="#/login/manager"><span class="ic">${ICON.grid}</span>
        <span class="t"><b>Manager</b><span>Close the day, hours, rota, HR and the control centre</span></span><span class="badge">Email + password + 2-step</span></a>
    </div></div>`;
}

async function showStaffLogin() {
  view.innerHTML = `<div class="narrow" style="margin-top:4vh">
    <p class="eyebrow">Staff</p><h1>Sign in</h1>
    <p class="lead">Your full name as your manager wrote it, and your PIN.</p>
    <form id="f-pin" autocomplete="off">
      <div id="rwrap"><label for="rest">Restaurant</label><select id="rest" required></select></div>
      <label for="uname">Full name</label><input id="uname" autocomplete="name" autocapitalize="words" required minlength="3">
      <label for="upin">PIN</label><input id="upin" type="password" inputmode="numeric" pattern="[0-9]{4,6}" maxlength="6" required autocomplete="off">
      <p class="error" id="msg" role="alert"></p>
      <button class="primary" type="submit" style="width:100%">Sign in</button>
    </form>
    <p style="margin-top:24px"><a href="#/">‹ Back</a> · <span class="muted">Forgot your PIN? Your manager can reset it.</span></p></div>`;
  const sel = $('#rest');
  let list = [];
  try { list = await q(sb.rpc('login_restaurants')); } catch (e) { console.error(e); }
  const saved = localStorage.getItem('restaurant');
  sel.innerHTML = list.map((r) => `<option value="${esc(r.code)}" ${r.code === saved ? 'selected' : ''}>${esc(r.name)}</option>`).join('');
  if (list.length === 1) $('#rwrap').hidden = true;
  localStorage.removeItem('staff_name');
  $('#uname').focus();
  $('#f-pin').onsubmit = async (e) => {
    e.preventDefault();
    const btn = e.target.querySelector('button'); btn.disabled = true; $('#msg').textContent = '';
    try {
      const body = { restaurant: sel.value, name: $('#uname').value.trim(), pin: $('#upin').value.trim() };
      const { data, error } = await sb.functions.invoke('staff-login', { body });
      let msg = data?.error;
      if (error) { try { msg = (await error.context.json()).error; } catch { msg = msg || 'Sign-in is not working right now. Try again.'; } }
      if (msg || !data?.token_hash) throw new Error(msg || 'Sign-in failed. Try again.');
      const v = await sb.auth.verifyOtp({ token_hash: data.token_hash, type: 'email' });
      if (v.error) throw v.error;
      localStorage.setItem('restaurant', sel.value);
      me = null; go('#/');
    } catch (err) { $('#msg').textContent = err.message; $('#upin').value = ''; btn.disabled = false; }
  };
}

const passkeysOn = () => typeof sb.auth.signInWithPasskey === 'function';

function showManagerLogin(note = '') {
  view.innerHTML = `<div class="narrow" style="margin-top:4vh">
    <p class="eyebrow">Manager</p><h1>Sign in</h1>
    <p class="lead">Email and password, then a code from your authenticator app.</p>
    ${note ? `<div class="ok">${note}</div>` : ''}
    <form id="f-pw">
      <label for="em">Email</label><input id="em" type="email" autocomplete="username" required value="${esc(localStorage.getItem('mgr_email') || '')}">
      <label for="pw">Password</label><input id="pw" type="password" autocomplete="current-password" required>
      <p class="error" id="msg" role="alert"></p>
      <button class="primary" type="submit" style="width:100%">Sign in</button>
    </form>
    ${passkeysOn() ? '<button id="pk" style="width:100%;margin-top:10px">Sign in with a passkey</button>' : ''}
    <p style="margin-top:24px"><button class="link" id="firsttime">First time, or forgot your password?</button></p>
    <p><a href="#/">‹ Back</a></p></div>`;
  const em = $('#em');
  (em.value ? $('#pw') : em).focus();
  $('#f-pw').onsubmit = async (e) => {
    e.preventDefault();
    const btn = e.target.querySelector('button'); btn.disabled = true; $('#msg').textContent = '';
    const { error } = await sb.auth.signInWithPassword({ email: em.value.trim(), password: $('#pw').value });
    if (error) { $('#msg').textContent = 'Email or password is wrong.'; btn.disabled = false; return; }
    localStorage.setItem('mgr_email', em.value.trim());
    me = null; go('#/');
  };
  if ($('#pk')) $('#pk').onclick = async () => {
    const { error } = await sb.auth.signInWithPasskey();
    if (error) { $('#msg').textContent = 'No passkey sign-in: ' + error.message; return; }
    me = null; go('#/');
  };
  $('#firsttime').onclick = async () => {
    const email = em.value.trim();
    if (!email || !em.checkValidity()) { $('#msg').textContent = 'Enter your email first.'; em.focus(); return; }
    const { error } = await sb.auth.signInWithOtp({ email, options: { emailRedirectTo: location.origin + location.pathname } });
    if (error) { $('#msg').textContent = error.message; return; }
    localStorage.setItem('mgr_email', email);
    showManagerLogin(`We emailed a link to <b>${esc(email)}</b>. Open it on this device to set your password.`);
  };
}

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
    const { error } = await sb.auth.updateUser({ password: pw });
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
      <p class="lead">Open your authenticator app and type the 6-digit code for Bottega team.</p>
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
    en = await sb.auth.mfa.enroll({ factorType: 'totp', friendlyName: 'Bottega team ' + new Date().toISOString().slice(0, 16) });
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
  view.innerHTML = `<p class="eyebrow">My account</p><h1>Sign-in and security</h1>
    <div class="list">
      <div class="card item"><div class="t"><b>Password</b><span class="muted">At least 12 characters with upper and lower case, a number and a symbol.</span></div>
        <button id="chpw">Change</button></div>
      <div class="card item"><div class="t"><b>2-step code</b><span class="muted">${totp.length ? 'On: ' + totp.map((f) => esc(f.friendly_name || 'authenticator app')).join(', ') : 'Off'}</span></div>
        <span class="pill ${totp.length ? 'approved' : 'pending'}">${totp.length ? 'On' : 'Off'}</span></div>
      ${passkeysOn() ? `<div class="card item"><div class="t"><b>Passkey</b><span class="muted">Sign in with Face ID, Touch ID or Windows Hello instead of password and code.</span></div>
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
  await sb.rpc('link_me');
  me = await q(sb.rpc('whoami'));
  return me;
}

function showNotOnList(email) {
  setChrome(false); $('#signout').hidden = false;
  view.innerHTML = `<div class="narrow"><p class="eyebrow">Team</p><h1>Not on the staff list yet</h1>
    <p>You signed in as <b>${esc(email)}</b>, but no staff record uses this email.
    Ask your manager to add it, then sign in again.</p></div>`;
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
};
// [hash, title, description, icon, ready]
const STAFF_PAGES = [
  ['/schedule', 'My schedule', 'This week and next, once your manager publishes', 'cal', true],
  ['/leave', 'Days off and leave', 'Ask for a day off or annual leave, see what is left', 'leave', true],
  ['/clock', 'Clock in', 'Start and end your shift on your phone, at the restaurant', 'clock', true],
  ['/documents', 'Documents', 'Contract, payslips and certificates', 'doc', false],
];
const TONIGHT_PAGES = [
  ['/close', 'Close the day', 'Takings, covers and the cash count at the end of the night', 'moon', true],
  ['/hours', 'Hours', 'Check and confirm who worked and how long', 'clock', true],
];
const TEAM_PAGES = [
  ['/rota', 'Rota', 'Plan, publish and lock the week', 'grid', true],
  ['/requests', 'Requests', 'Approve or decline days off and leave', 'check', true],
  ['/people', 'People and access', 'HR records, roles and PINs', 'people', true],
];
const CC_PAGES = [['/cc', 'Control centre', 'Revenue, labour and alerts for every restaurant', 'chart', true]];
const pagesFor = () => managedRestaurants().length
  ? { staff: STAFF_PAGES.filter((p) => me.restaurant_id && p[4]), tonight: TONIGHT_PAGES, team: TEAM_PAGES, cc: CC_PAGES }
  : { staff: STAFF_PAGES, tonight: [], team: [], cc: [] };

function setChrome(signedIn) {
  $('#burger').hidden = !signedIn;
  $('#signout').hidden = !signedIn;
  if (!signedIn) closeDrawer();
}
function renderNav(path) {
  setChrome(true);
  const g = pagesFor();
  const link = ([h, t, , , ready]) => ready ? `<a href="#${h}" class="${path === h ? 'on' : ''}">${t}</a>` : '';
  const group = (title, list) => list.length ? `<div class="group">${title}</div>${list.map(link).join('')}` : '';
  $('#drawer').innerHTML = `<nav aria-label="Menu"><button class="close" aria-label="Close menu">×</button>
    <a href="#/" class="${path === '/' ? 'on' : ''}">Home</a>
    ${group('Control centre', g.cc)}${group('Tonight', g.tonight)}${group('Team', g.team)}${group('My work', g.staff)}
    <div class="group">${esc(me.full_name)}</div>
    ${me.strong ? '<a href="#/security">Sign-in and security</a>' : ''}
    <button class="dl" id="d-signout">Sign out</button></nav>`;
  const d = $('#drawer');
  d.onclick = (e) => { if (e.target === d || e.target.closest('a') || e.target.closest('.close')) closeDrawer(); };
  $('#d-signout').onclick = () => signOut();
}
function openDrawer() { $('#drawer').hidden = false; $('#drawer .close')?.focus(); }
function closeDrawer() { const d = $('#drawer'); if (d) d.hidden = true; }

function tiles(list, counts = {}) {
  return `<div class="tiles">${list.map(([h, t, desc, ic, ready]) => {
    const badge = !ready ? '<span class="badge">Coming next</span>'
      : counts[h] ? `<span class="badge dark">${counts[h]}</span>` : '';
    const inner = `<span class="ic">${ICON[ic]}</span><span class="t"><b>${t}</b><span>${desc}</span></span>${badge}`;
    return ready ? `<a class="tile" href="#${h}">${inner}</a>` : `<div class="tile soon" aria-disabled="true">${inner}</div>`;
  }).join('')}</div>`;
}


// ------------------------------------------------------------------ clock in and out
const timeBG = (iso) => new Date(iso).toLocaleTimeString('en-GB', { hour: '2-digit', minute: '2-digit', timeZone: 'Europe/Belgrade' });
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

async function showClock(params) {
  const st = await q(sb.rpc('clock_status'));
  const places = st.restaurants || [];
  if (!places.length) { go('#/'); return; }
  const open = st.open;
  const rid = open?.restaurant_id || (places.some((r) => r.id === params.get('r')) ? params.get('r')
    : (places.find((r) => r.id === me.restaurant_id) || places[0]).id);
  const place = places.find((r) => r.id === rid) || places[0];
  const canSet = isHrOf(rid);
  view.className = 'narrowpage';
  view.innerHTML = `<div class="narrow"><p class="eyebrow">My work</p><h1>${open ? 'You are clocked in' : 'Clock in'}</h1>
    <p class="lead">${open ? `Since ${timeBG(open.in_at)} at ${esc(open.restaurant)}.` : place.anywhere ? `Test mode: you can clock in from anywhere for ${esc(place.name)}.` : `You need to be within ${place.radius} m of ${esc(place.name)}. Your phone shares its location once, only to check that.`}</p>
    ${!open && places.length > 1 ? `<label for="c-r">Restaurant</label><select id="c-r">${places.map((r) => `<option value="${r.id}" ${r.id === rid ? 'selected' : ''}>${esc(r.name)}</option>`).join('')}</select>` : ''}
    ${place.located || place.anywhere ? `<button class="primary block" id="c-go" style="width:100%;padding:22px;font-size:15px;margin-top:16px">${open ? 'Clock out' : 'Clock in'}</button>`
      : `<div class="notice">The restaurant's location is not set yet. ${canSet ? 'Set it below while you are inside.' : 'Ask your GM to set it.'}</div>`}
    <p class="error" id="c-msg" role="alert"></p><div id="c-ok" role="status"></div>
    ${st.today.length ? `<h2>Today</h2><div class="list">${st.today.map((t) => `<div class="item"><span class="t">${timeBG(t.in_at)} – ${t.out_at ? timeBG(t.out_at) : 'now'}</span></div>`).join('')}</div>` : ''}
    <p class="muted" style="font-size:13px;margin-top:24px">The time comes from our server, not your phone. Only your distance from the restaurant is kept, never where you are. Your manager checks and confirms your hours.</p>
    ${canSet ? `<h2>Restaurant location (GM)</h2><p class="muted" style="font-size:13px">Stand inside ${esc(place.name)}, near the middle, and tap the button. Staff can then clock in within the radius.</p>
      <label for="c-rad">Radius, metres</label><input id="c-rad" type="number" min="20" max="500" step="5" value="${place.radius}">
      <button id="c-set" style="margin-top:12px">Save location from this phone</button><p class="error" id="c-smsg" role="alert"></p>` : ''}</div>`;
  if ($('#c-r')) $('#c-r').onchange = (e) => go(`#/clock?r=${e.target.value}`);
  if ($('#c-go')) $('#c-go').onclick = async (e) => {
    const b = e.target; b.disabled = true; $('#c-msg').textContent = ''; b.textContent = 'Checking your location…';
    try {
      let c = { latitude: null, longitude: null, accuracy: null };
      try { c = (await getPosition()).coords; } catch (geoErr) { if (!place.anywhere) throw geoErr; }
      const r = await q(sb.rpc('clock', { rid, act: open ? 'out' : 'in', lat: c.latitude, lng: c.longitude, acc: c.accuracy }));
      const msg = {
        too_far: `You are about ${r.distance_m} m away. Clocking works within ${r.radius_m} m of the restaurant.`,
        weak_signal: `Your location is too rough right now (about ${r.accuracy_m} m). Step near a window or the entrance and try again.`,
        already_in: `You are already clocked in since ${r.in_at ? timeBG(r.in_at) : 'earlier'}.`,
        not_in: 'You are not clocked in.',
      }[r.status];
      if (msg) throw new Error(msg);
      sessionStorage.setItem('flash', r.status === 'in' ? `Clocked in at ${timeBG(r.at)}. Have a good shift.` : `Clocked out at ${timeBG(r.at)}: ${r.hours} hours. Your manager will confirm them.`);
      render();
    } catch (err) { $('#c-msg').textContent = err.message; b.disabled = false; b.textContent = open ? 'Clock out' : 'Clock in'; }
  };
  if ($('#c-set')) $('#c-set').onclick = async (e) => {
    const b = e.target; b.disabled = true; $('#c-smsg').textContent = '';
    try {
      const pos = await getPosition();
      await q(sb.rpc('set_restaurant_location', { rid, lat: pos.coords.latitude, lng: pos.coords.longitude, acc: pos.coords.accuracy,
        radius: Math.min(500, Math.max(20, parseInt($('#c-rad').value || '50', 10))) }));
      sessionStorage.setItem('flash', `Location saved (accurate to about ${Math.round(pos.coords.accuracy)} m).`);
      render();
    } catch (err) { $('#c-smsg').textContent = err.message; b.disabled = false; }
  };
}

// ------------------------------------------------------------------ my schedule
async function showSchedule() {
  const start = monday(today()), end = addDays(start, 13);
  const shifts = await q(sb.from('shifts').select('work_date, kind, start_at, end_at, break_min, note')
    .eq('person_id', me.person_id).gte('work_date', start).lte('work_date', end).order('work_date'));
  const published = new Set((await q(sb.from('rota_weeks').select('week_start, status')
    .eq('restaurant_id', me.restaurant_id).gte('week_start', start).lte('week_start', end)))
    .filter((w) => w.status !== 'draft').map((w) => w.week_start));
  let dayNotes = [];
  try { dayNotes = await q(sb.from('rota_notes').select('day, kind, title, detail, department_id').eq('restaurant_id', me.restaurant_id)
    .gte('day', start).lte('day', end).order('created_at')); } catch { /* notes are extra */ }
  const myDept = (await q(sb.from('people').select('department_id').eq('id', me.person_id)))[0]?.department_id;
  const notesFor = (d) => dayNotes.filter((n) => n.day === d && (!n.department_id || n.department_id === myDept))
    .map((n) => `<div class="daynote"><b>${esc(n.title)}</b>${n.detail ? ` <span class="muted">${esc(n.detail)}</span>` : ''}</div>`).join('');
  const byDay = Object.groupBy ? Object.groupBy(shifts, (s) => s.work_date) : shifts.reduce((a, s) => ((a[s.work_date] ||= []).push(s), a), {});
  const week = (from) => Array.from({ length: 7 }, (_, i) => addDays(from, i)).map((d) => {
    const list = byDay[d] || [];
    const txt = list.length ? list.map(shiftText).join(', ')
      : `<span class="muted">${published.has(from) ? 'No shift' : 'Not published yet'}</span>`;
    return `<div class="card day ${d === today() ? 'today' : ''}"><span>${dayLabel(d)}</span><span>${txt}</span>${notesFor(d)}</div>`;
  }).join('');
  const total = shifts.reduce((a, s) => a + shiftHours(s), 0);
  view.innerHTML = `<p class="eyebrow">My schedule</p><h1>Hello, ${esc(me.full_name.split(' ')[0])}</h1>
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
  if (!mine.length) { go('#/'); return; }
  const rid = params.get('r') && mine.some((r) => r.id === params.get('r')) ? params.get('r') : mine[0].id;
  const week = monday(params.get('w') || addDays(today(), 7));
  const end = addDays(week, 6);
  const days = Array.from({ length: 7 }, (_, i) => addDays(week, i));

  const [depts, people, weeks, shifts, warnings, notes, plan, asks] = await Promise.all([
    q(sb.from('departments').select('id, name, section, sort_order').eq('restaurant_id', rid).order('sort_order')),
    q(sb.from('people').select('id, full_name, department_id, end_date').eq('restaurant_id', rid).order('full_name')),
    q(sb.from('rota_weeks').select('id, status, published_at').eq('restaurant_id', rid).eq('week_start', week)),
    q(sb.from('shifts').select('id, person_id, work_date, kind, start_at, end_at, break_min').eq('restaurant_id', rid)
      .gte('work_date', week).lte('work_date', end)),
    q(sb.rpc('rota_warnings', { rid, week })),
    q(sb.from('rota_notes').select('id, day, kind, title, detail, department_id').eq('restaurant_id', rid).gte('day', week).lte('day', end).order('created_at')),
    q(sb.rpc('rota_plan', { rid, week })),
    q(sb.from('requests').select('person_id, kind, start_date, end_date, status').eq('restaurant_id', rid)
      .in('kind', ['day_off', 'annual_leave']).in('status', ['approved', 'pending']).lte('start_date', end).gte('end_date', week)),
  ]);
  const wk = weeks[0];
  const status = wk?.status || 'none';
  const readOnly = status === 'locked' || status === 'none';
  const active = people.filter((p) => !p.end_date || p.end_date >= week);
  const cellOf = (pid, d) => shifts.filter((s) => s.person_id === pid && s.work_date === d);
  const askTag = (pid, d) => {
    const a = asks.find((x) => x.person_id === pid && d >= x.start_date && d <= x.end_date);
    if (!a) return '';
    const what = a.kind === 'annual_leave' ? 'leave' : 'day off';
    return a.status === 'approved' ? `<span class="ask ok">Approved ${what}</span>` : `<span class="ask">Asked: ${what}</span>`;
  };
  const NOTE_KIND = { event: 'Event', vip: 'VIP', delivery: 'Delivery', maintenance: 'Maintenance', training: 'Training', info: 'Info' };
  const notesRow = `<tr class="notes"><td class="name">Notes for the team</td>${days.map((day) => `<td>${notes.filter((n) => n.day === day).map((n) =>
      `<button type="button" class="note k-${n.kind}" data-note="${n.id}" title="${esc(n.detail || '')}"><b>${NOTE_KIND[n.kind]}</b> ${esc(n.title)}</button>`).join('')}
      <button type="button" class="link addnote" data-d="${day}" aria-label="Add a note for ${dayLabel(day)}">+ Note</button></td>`).join('')}<td></td></tr>`;
  const seesPay = plan.some((x) => x.planned_cost != null);
  const target = Number(plan[0]?.target_pct ?? LABOUR_TARGET);
  const deptHeads = (day, section) => new Set(shifts.filter((s) => s.work_date === day && s.kind === 'work'
      && (depts.find((dp) => dp.id === (s.department_id || people.find((pp) => pp.id === s.person_id)?.department_id))?.section || 'FOH') === section).map((s) => s.person_id)).size;
  const planRows = plan.length ? `<tfoot>
    <tr><td class="name">Forecast sales</td>${plan.map((x) => `<td class="n">${x.forecast_sales != null ? rsd(x.forecast_sales) : '–'}</td>`).join('')}<td class="n">${rsd(plan.reduce((a, x) => a + Number(x.forecast_sales || 0), 0))}</td></tr>
    <tr><td class="name">Forecast covers</td>${plan.map((x) => `<td class="n">${x.forecast_covers != null ? rsd(x.forecast_covers) : '–'}</td>`).join('')}<td></td></tr>
    <tr><td class="name">People on (FOH / BOH)</td>${days.map((day) => `<td class="n">${deptHeads(day, 'FOH')} / ${deptHeads(day, 'BOH')}</td>`).join('')}<td></td></tr>
    <tr><td class="name">Planned hours</td>${plan.map((x) => `<td class="n">${Number(x.planned_hours).toFixed(1)}</td>`).join('')}<td class="n">${plan.reduce((a, x) => a + Number(x.planned_hours), 0).toFixed(1)}</td></tr>
    <tr><td class="name">Sales per planned hour</td>${plan.map((x) => `<td class="n">${x.forecast_sales && Number(x.planned_hours) ? rsd(x.forecast_sales / x.planned_hours) : '–'}</td>`).join('')}<td></td></tr>
    ${seesPay ? `<tr><td class="name">Planned labour %</td>${plan.map((x) => `<td class="n ${x.planned_pct != null && Number(x.planned_pct) > target ? 'bad' : ''}">${x.planned_pct != null ? pct(Number(x.planned_pct)) : '–'}</td>`).join('')}<td class="n">${(() => {
      const fs = plan.reduce((a, x) => a + Number(x.forecast_sales || 0), 0), pc = plan.reduce((a, x) => a + Number(x.planned_cost || 0), 0);
      return fs ? pct(100 * pc / fs) : '–'; })()}</td></tr>` : ''}
  </tfoot>` : '';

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
        days.map((day) => `<td class="cell ${readOnly ? 'ro' : ''}" data-p="${p.id}" data-d="${day}" data-dept="${d.id || ''}">${cellOf(p.id, day).map(shiftText).join('')}${askTag(p.id, day)}${!cellOf(p.id, day).length && !askTag(p.id, day) ? '&nbsp;' : ''}</td>`).join('') +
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
    <p class="eyebrow">Manager</p>
    <div class="row weekbar"><h1 style="margin:0">Rota</h1>${restaurantPicker ? `<div style="min-width:200px">${restaurantPicker}</div>` : ''}<span class="spacer"></span>
      <button class="icon" id="prev" aria-label="Previous week">‹</button>
      <strong>${dayLabel(week)} – ${dayLabel(end)}</strong>
      <button class="icon" id="next" aria-label="Next week">›</button></div>
    <div class="row" style="margin:16px 0">
      <span class="pill ${status}">${{ none: 'Not started', draft: 'Draft: staff cannot see it', published: 'Published', locked: 'Locked' }[status]}</span>
      <span class="spacer"></span>${actions}</div>
    ${warnings.length ? `<div class="notice"><strong>Labour rule warnings</strong><ul>${warnings.map((w) =>
      `<li>${w.full_name ? esc(w.full_name) + ': ' : ''}${w.work_date && w.full_name ? dayLabel(w.work_date) + ', ' : ''}${esc(w.warning)}</li>`).join('')}</ul></div>` : ''}
    ${status === 'none' ? '<p class="muted">Start the week to plan shifts. Staff see it only after you publish.</p>' : ''}
    <div class="grid-wrap"><table class="rota"><thead><tr><th>Name</th>${days.map((d) => `<th>${dayLabel(d)}</th>`).join('')}<th>Week</th></tr></thead>
    <tbody>${notesRow}${rows || '<tr><td colspan="9" class="muted">No staff yet. Add people to this restaurant first.</td></tr>'}</tbody>${planRows}</table></div>
    ${plan.length ? `<p class="muted" style="font-size:13px">Forecast: average of the same weekday over the last 4 weeks of Close the day.${seesPay ? ` Planned labour includes salaries and employer contributions; target ${target}%.` : ''}</p>` : ''}`;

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
    const rowsToAdd = prev.filter((s) => s.kind === 'work' && active.some((p) => p.id === s.person_id && (!p.end_date || p.end_date >= addDays(s.work_date, 7)))
        && !cellOf(s.person_id, addDays(s.work_date, 7)).length
        && !asks.some((a) => a.status === 'approved' && a.person_id === s.person_id && addDays(s.work_date, 7) >= a.start_date && addDays(s.work_date, 7) <= a.end_date))
      .map((s) => ({ ...s, restaurant_id: rid, work_date: addDays(s.work_date, 7), start_at: plus7(s.start_at), end_at: plus7(s.end_at) }));
    if (rowsToAdd.length) await q(sb.from('shifts').insert(rowsToAdd));
  });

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
    if (n) $('#n-del', sheet).onclick = async (e) => { e.target.disabled = true; try { await q(sb.from('rota_notes').delete().eq('id', n.id)); close(); nav(week); } catch (err) { $('#n-m', sheet).textContent = err.message; e.target.disabled = false; } };
    $('form', sheet).onsubmit = async (e) => {
      e.preventDefault(); e.submitter.disabled = true;
      const row = { kind: $('#n-k', sheet).value, title: $('#n-t', sheet).value.trim(), detail: $('#n-d', sheet).value.trim() || null, department_id: $('#n-dep', sheet).value || null };
      try {
        if (n) await q(sb.from('rota_notes').update(row).eq('id', n.id));
        else await q(sb.from('rota_notes').insert({ ...row, restaurant_id: rid, day }));
        close(); nav(week);
      } catch (err) { $('#n-m', sheet).textContent = err.message; e.submitter.disabled = false; }
    };
  };
  view.querySelectorAll('button.addnote').forEach((b) => { b.onclick = () => editNote(b.dataset.d, null); });
  view.querySelectorAll('button.note').forEach((b) => { b.onclick = () => { const n = notes.find((x) => x.id === b.dataset.note); editNote(n.day, n); }; });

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
      <label for="b">Unpaid break (minutes)</label><p class="muted" style="font-size:13px;margin:0 0 6px">Leave at 0. The legal break is paid working time.</p><input id="b" type="number" min="0" step="5" value="${existing?.break_min ?? 0}">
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
  let busy = false;
  const run = async (fn) => {
    if (busy) return; busy = true;
    sheet.querySelectorAll('button').forEach((b) => { b.disabled = true; });
    try { await fn(); close(); after(); }
    catch (e) { $('#emsg', sheet).textContent = e.message; sheet.querySelectorAll('button').forEach((b) => { b.disabled = false; }); busy = false; }
  };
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

// ------------------------------------------------------------------ home
async function showHub() {
  view.className = 'narrowpage';
  const g = pagesFor();
  const counts = {};
  const managed = managedRestaurants();
  if (managed.length) {
    const ids = managed.map((r) => r.id);
    const [{ count: reqs }, closes] = await Promise.all([
      sb.from('requests').select('id', { count: 'exact', head: true }).in('restaurant_id', ids).eq('status', 'pending').neq('person_id', me.person_id),
      sb.from('daily_closes').select('restaurant_id').in('restaurant_id', ids).eq('business_date', addDays(today(), -1)),
    ]);
    if (reqs) counts['/requests'] = `${reqs} waiting`;
    const missing = ids.length - (closes.data || []).length;
    if (missing > 0) counts['/close'] = ids.length > 1 ? `${missing} not closed` : 'Yesterday open';
  }
  const where = me.restaurants.find((r) => r.id === me.restaurant_id)?.name || (managed.length > 1 ? 'All restaurants' : '');
  view.innerHTML = `<p class="eyebrow">${esc(where)}</p>
    <h1>Hello, ${esc(me.full_name.split(' ')[0])}</h1>
    <p class="lead">Pick what you are here to do.</p>
    ${managed.length ? `${tiles(g.cc)}<h2>Tonight</h2>${tiles(g.tonight, counts)}<h2>Team</h2>${tiles(g.team, counts)}
      ${g.staff.length ? `<h2>My work</h2>${tiles(g.staff)}` : ''}` : tiles(g.staff)}`;
}

// ------------------------------------------------------------------ numbers
const rsd = (n) => n == null ? '–' : Math.round(n).toLocaleString('en-GB');
const pct = (n, d = 1) => n == null || !isFinite(n) ? '–' : n.toFixed(d) + '%';
const delta = (now, before) => before ? ((now - before) / before) * 100 : null;
const sum = (rows, k) => rows.reduce((a, r) => a + (Number(r[k]) || 0), 0);
let LABOUR_TARGET = 28;   // % of net sales; the group setting from the report replaces it

function totals(rows) {
  const sales = sum(rows, 'net_sales'), covers = sum(rows, 'covers'), hours = sum(rows, 'hours');
  // Labour % and sales per hour only use days that have both a Close the day and confirmed hours.
  const both = rows.filter((r) => r.closed && Number(r.hours) > 0);
  const bSales = sum(both, 'net_sales'), bHours = sum(both, 'hours');
  const costRows = both.filter((r) => r.labour_cost != null);
  const cost = costRows.length ? sum(costRows, 'labour_cost') : null;
  return { sales, covers, hours, cost,
    avg: covers ? sales / covers : null,
    labourPct: cost != null && bSales ? (100 * cost) / bSales : null,
    splh: bHours ? bSales / bHours : null,
    incomplete: rows.filter((r) => r.business_date < today() && r.closed !== Number(r.hours) > 0).length,
    unconfirmed: sum(rows, 'unconfirmed_hours'),
    noRate: Math.max(0, ...rows.map((r) => Number(r.missing_rates) || 0)),
    cash: sum(rows, 'cash_diff'),
    voids: sum(rows, 'voids_comps'),
    missing: rows.filter((r) => !r.closed && r.business_date < today()).length };
}

// ------------------------------------------------------------------ control centre
function periodRange(p) {
  const y = addDays(today(), -1);
  if (p === 'y') return [y, y, addDays(y, -7), addDays(y, -7), 'Yesterday', 'same day last week'];
  if (p === 'mtd') {
    const first = today().slice(0, 8) + '01';
    const from = first > y ? addDays(first, -1).slice(0, 8) + '01' : first;
    const to = first > y ? y : y;
    const prevFrom = ymd(new Date(parseYmd(from).getFullYear(), parseYmd(from).getMonth() - 1, 1));
    const days = Math.round((parseYmd(to) - parseYmd(from)) / 864e5);
    const prevEnd = addDays(from, -1);
    const pTo = addDays(prevFrom, days) > prevEnd ? prevEnd : addDays(prevFrom, days);
    return [from, to, prevFrom, pTo, first > y ? 'Last month' : 'Month to date', 'same days last month'];
  }
  const n = p === '30' ? 30 : 7;
  return [addDays(y, -(n - 1)), y, addDays(y, -(2 * n - 1)), addDays(y, -n), `Last ${n} days`, `the ${n} days before`];
}

async function showCC(params) {
  const mine = managedRestaurants();
  if (!mine.length) { go('#/'); return; }
  const p = ['y', '7', '30', 'mtd'].includes(params.get('p')) ? params.get('p') : '7';
  const rsel = mine.some((r) => r.id === params.get('r')) ? params.get('r') : 'all';
  const [from, to, pFrom, pTo, label, vsLabel] = periodRange(p);
  const [allNow, allPrev, pending] = await Promise.all([
    q(sb.rpc('report', { d_from: from, d_to: to })),
    q(sb.rpc('report', { d_from: pFrom, d_to: pTo })),
    q(sb.from('requests').select('restaurant_id').in('restaurant_id', mine.map((r) => r.id)).eq('status', 'pending')),
  ]);
  const pick = (rows) => rsel === 'all' ? rows : rows.filter((r) => r.restaurant_id === rsel);
  const now = pick(allNow), prev = pick(allPrev);
  if (allNow.length && allNow[0].labour_target != null) LABOUR_TARGET = Number(allNow[0].labour_target);
  const t = totals(now), tp = totals(prev);
  const seesPay = now.some((r) => r.labour_cost != null);

  // one number per tile, the change against the period before underneath
  const kpi = (title, value, d, better = 'up', note = '') => {
    const flat = d != null && Math.abs(d) < 0.05;
    const cls = d == null || flat ? '' : (d >= 0) === (better === 'up') ? 'good' : 'bad';
    const arrow = flat ? '=' : d >= 0 ? '▲' : '▼';
    return `<div class="kpi"><span class="k">${title}</span><span class="v">${value}</span>
      <span class="d ${cls}">${d == null ? note || '&nbsp;' : `${arrow} ${Math.abs(d).toFixed(1)}% vs ${vsLabel}`}</span></div>`;
  };
  const kpis = [
    kpi('Net sales, RSD', rsd(t.sales), delta(t.sales, tp.sales)),
    kpi('Covers', rsd(t.covers), delta(t.covers, tp.covers)),
    kpi('Average spend, RSD', rsd(t.avg), delta(t.avg, tp.avg)),
    seesPay ? kpi('Labour cost', pct(t.labourPct), t.labourPct != null && tp.labourPct != null ? t.labourPct - tp.labourPct : null, 'down', `Target ${LABOUR_TARGET}%`)
      .replace(/% vs/, ' pts vs') : kpi('Labour hours', rsd(t.hours), delta(t.hours, tp.hours), 'down'),
    kpi('Sales per labour hour', rsd(t.splh), delta(t.splh, tp.splh)),
  ].join('');

  // daily sales, all chosen restaurants together
  const byDay = {};
  for (const r of now) {
    const d = (byDay[r.business_date] ||= { date: r.business_date, sales: 0, closed: 0, n: 0, cost: 0, hasCost: false, hours: 0 });
    d.sales += Number(r.net_sales) || 0; d.n += 1; d.closed += r.closed ? 1 : 0; d.hours += Number(r.hours) || 0;
    if (r.labour_cost != null) { d.cost += Number(r.labour_cost); d.hasCost = true; }
  }
  const days = Object.values(byDay).sort((a, b) => a.date.localeCompare(b.date));

  // mother board: one row per restaurant
  const boardRows = mine.filter((r) => rsel === 'all' || r.id === rsel).map((r) => {
    const a = totals(allNow.filter((x) => x.restaurant_id === r.id));
    const b = totals(allPrev.filter((x) => x.restaurant_id === r.id));
    return { r, a, d: delta(a.sales, b.sales) };
  }).sort((x, y) => y.a.sales - x.a.sales);

  const restOptions = mine.length > 1
    ? `<select id="cc-r"><option value="all">All restaurants</option>${mine.map((r) => `<option value="${r.id}" ${r.id === rsel ? 'selected' : ''}>${esc(r.name)}</option>`).join('')}</select>` : '';
  view.innerHTML = `<p class="eyebrow">Control centre</p>
    <div class="row"><h1 style="margin:0">${esc(rsel === 'all' ? (mine.length > 1 ? 'All restaurants' : mine[0].name) : mine.find((r) => r.id === rsel)?.name)}</h1><span class="spacer"></span>
      ${restOptions ? `<div style="min-width:220px">${restOptions}</div>` : ''}</div>
    <div class="seg" role="group" aria-label="Period">${[['y', 'Yesterday'], ['7', '7 days'], ['30', '30 days'], ['mtd', 'Month to date']]
      .map(([k, txt]) => `<button data-p="${k}" class="${k === p ? 'on' : ''}" aria-pressed="${k === p}">${txt}</button>`).join('')}</div>
    <p class="muted" style="margin:6px 0 20px">${label}: ${dayLabel(from)}${from !== to ? ' – ' + dayLabel(to) : ''}. From Close the day and confirmed hours${seesPay ? `; labour cost includes salaries, night, holiday and overtime premiums and employer contributions` : ``}.</p>
    <div class="kpis">${kpis}</div>
    <h2>What needs a look</h2>
    <div class="list" id="insights">${insights(now, prev, t, tp, mine, pending, seesPay).map((i) =>
      `<div class="insight lv-${i.level}"><span class="tag">${i.tag}</span><span>${i.text}</span></div>`).join('') || '<div class="ok">Nothing unusual in this period.</div>'}</div>
    ${days.length > 1 ? `<div class="row" style="margin-top:32px"><h2 style="margin:0">Net sales by day</h2><span class="spacer"></span>
      <button class="link" id="tbl">Show as table</button></div>
      <div id="chart">${salesChart(days)}</div><div id="daytable" hidden>${dayTable(days, seesPay)}</div>` : ''}
    ${mine.length > 1 || true ? `<h2>Restaurants</h2>
    <div class="grid-wrap"><table class="board"><thead><tr><th>Restaurant</th><th class="n">Net sales</th><th class="n">vs before</th><th class="n">Covers</th>
      <th class="n">Avg spend</th>${seesPay ? '<th class="n">Labour</th>' : ''}<th class="n">Sales / hour</th><th class="n">Not closed</th><th class="n">Cash diff</th></tr></thead>
      <tbody>${boardRows.map(({ r, a, d }) => `<tr><td><a href="#/cc?p=${esc(p)}&r=${esc(r.id)}">${esc(r.name)}</a></td><td class="n">${rsd(a.sales)}</td>
        <td class="n ${d == null || Math.abs(d) < 0.05 ? '' : d > 0 ? 'good' : 'bad'}">${d == null ? '–' : Math.abs(d) < 0.05 ? '0.0%' : (d > 0 ? '+' : '') + d.toFixed(1) + '%'}</td><td class="n">${rsd(a.covers)}</td>
        <td class="n">${rsd(a.avg)}</td>${seesPay ? `<td class="n ${a.labourPct > LABOUR_TARGET ? 'bad' : ''}">${pct(a.labourPct)}</td>` : ''}
        <td class="n">${rsd(a.splh)}</td><td class="n ${a.missing ? 'bad' : ''}">${a.missing || ''}</td><td class="n ${a.cash ? 'bad' : ''}">${a.cash ? rsd(a.cash) : ''}</td></tr>`).join('')}</tbody></table></div>` : ''}`;

  view.querySelectorAll('.seg button').forEach((b) => { b.onclick = () => go(`#/cc?p=${b.dataset.p}&r=${rsel}`); });
  if ($('#cc-r')) $('#cc-r').onchange = (e) => go(`#/cc?p=${p}&r=${e.target.value}`);
  if ($('#tbl')) $('#tbl').onclick = (e) => {
    const show = $('#daytable').hidden; $('#daytable').hidden = !show; $('#chart').hidden = show;
    e.target.textContent = show ? 'Show as chart' : 'Show as table';
  };
}

// Plain-language findings, worst first.
function insights(now, prev, t, tp, mine, pending, seesPay) {
  const out = [];
  const name = (id) => mine.length > 1 ? esc(mine.find((r) => r.id === id)?.name || '') + ': ' : '';
  const missing = now.filter((r) => !r.closed && r.business_date < today());
  if (missing.length) out.push({ level: 'bad', tag: 'Not closed', text: missing.length <= 4
    ? missing.map((r) => name(r.restaurant_id) + dayLabel(r.business_date)).join(', ') + ' has no Close the day yet.'
    : `${missing.length} days have no Close the day yet.` });
  for (const r of now.filter((x) => Number(x.cash_diff))) {
    out.push({ level: 'bad', tag: 'Cash', text: `${name(r.restaurant_id)}${dayLabel(r.business_date)}: ${Number(r.cash_diff) > 0 ? '+' : ''}${rsd(r.cash_diff)} RSD. ${esc(r.diff_reason || '')}` });
  }
  if (seesPay) {
    if (t.noRate) out.push({ level: 'bad', tag: 'Pay', text: `${t.noRate} ${t.noRate > 1 ? 'people have' : 'person has'} hours but no pay rate, so labour cost is too low. Add it in People and access.` });
    const high = now.filter((r) => r.labour_pct != null && Number(r.labour_pct) > LABOUR_TARGET);
    if (high.length) out.push({ level: 'warn', tag: 'Labour', text: `Labour cost above the ${LABOUR_TARGET}% target on ${high.length} day${high.length > 1 ? 's' : ''}: ` +
      high.slice(0, 4).map((r) => `${name(r.restaurant_id)}${dayLabel(r.business_date)} ${pct(Number(r.labour_pct))}`).join(', ') + '.' });
  }
  if (t.unconfirmed > 0) out.push({ level: 'warn', tag: 'Hours', text: `${t.unconfirmed.toFixed(1)} hours are not confirmed yet and are left out of labour cost. <a href="#/hours">Confirm hours</a>` });
  const dSales = delta(t.sales, tp.sales);
  if (dSales != null && Math.abs(dSales) >= 5) out.push({ level: dSales < 0 ? 'warn' : 'good', tag: 'Sales',
    text: `Net sales ${dSales < 0 ? 'down' : 'up'} ${Math.abs(dSales).toFixed(1)}% on the period before (${rsd(t.sales)} against ${rsd(tp.sales)} RSD).` });
  const dAvg = delta(t.avg, tp.avg), dCov = delta(t.covers, tp.covers);
  if (dAvg != null && dCov != null && Math.sign(dAvg) !== Math.sign(dCov) && Math.abs(dAvg) >= 3) out.push({ level: 'info', tag: 'Spend',
    text: `Covers ${dCov >= 0 ? 'up' : 'down'} ${Math.abs(dCov).toFixed(0)}% but average spend ${dAvg >= 0 ? 'up' : 'down'} ${Math.abs(dAvg).toFixed(0)}%: worth a look at upselling.` });
  if (t.sales && t.voids / t.sales > 0.02) out.push({ level: 'warn', tag: 'Voids', text: `Voids and comps are ${pct(100 * t.voids / t.sales)} of sales (keep under 2%).` });
  const dSplh = delta(t.splh, tp.splh);
  if (dSplh != null && dSplh <= -8) out.push({ level: 'warn', tag: 'Rota', text: `Sales per labour hour fell ${Math.abs(dSplh).toFixed(0)}%: more hours for less business. Check the rota against covers.` });
  const wk = {};
  for (const r of now.filter((x) => x.closed)) { const k = parseYmd(r.business_date).getDay(); (wk[k] ||= []).push(Number(r.net_sales)); }
  const avgs = Object.entries(wk).map(([k, v]) => [Number(k), v.reduce((a, b) => a + b, 0) / v.length]).sort((a, b) => b[1] - a[1]);
  if (avgs.length >= 5) {
    const dn = (k) => ['Sunday', 'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday'][k];
    out.push({ level: 'info', tag: 'Pattern', text: `Busiest day ${dn(avgs[0][0])} (${rsd(avgs[0][1])} RSD on average), quietest ${dn(avgs[avgs.length - 1][0])} (${rsd(avgs[avgs.length - 1][1])}).` });
  }
  if (pending.length) out.push({ level: 'info', tag: 'Team', text: `${pending.length} day-off and leave request${pending.length > 1 ? 's' : ''} waiting. <a href="#/requests">Open requests</a>` });
  const order = { bad: 0, warn: 1, good: 2, info: 3 };
  return out.sort((a, b) => order[a.level] - order[b.level]);
}

// One series, so no legend. Each bar has a hover tooltip; a table view sits beside it.
function salesChart(days) {
  const W = 760, H = 220, padL = 56, padB = 26, padT = 10;
  const max = Math.max(...days.map((d) => d.sales), 1);
  const step = niceStep(max / 4), top = Math.ceil(max / step) * step;
  const bw = (W - padL) / days.length, gap = Math.max(2, bw * 0.25);
  const y = (v) => padT + (H - padT - padB) * (1 - v / top);
  const grid = Array.from({ length: Math.round(top / step) + 1 }, (_, i) => i * step).map((v) =>
    `<line x1="${padL}" x2="${W}" y1="${y(v)}" y2="${y(v)}" class="gl"/><text x="${padL - 8}" y="${y(v) + 4}" class="ax" text-anchor="end">${v >= 1e6 ? (v / 1e6).toFixed(1) + 'M' : Math.round(v / 1000) + 'k'}</text>`).join('');
  const every = Math.ceil(days.length / 10);
  const bars = days.map((d, i) => {
    const x = padL + i * bw + gap / 2, w = bw - gap, h = Math.max(0, y(0) - y(d.sales));
    const r = Math.min(4, w / 2, h);
    const path = h ? `M${x},${y(0)} V${y(d.sales) + r} Q${x},${y(d.sales)} ${x + r},${y(d.sales)} H${x + w - r} Q${x + w},${y(d.sales)} ${x + w},${y(d.sales) + r} V${y(0)} Z` : '';
    const tip = `${dayLabel(d.date)}: ${rsd(d.sales)} RSD${d.closed < d.n ? ` (${d.n - d.closed} not closed)` : ''}${d.hasCost && d.sales ? `, labour ${pct(100 * d.cost / d.sales)}` : ''}`;
    return `<g class="bar${d.closed < d.n ? ' open' : ''}"><rect x="${padL + i * bw}" y="${padT}" width="${bw}" height="${H - padT - padB}" class="hit"><title>${tip}</title></rect>
      ${path ? `<path d="${path}"><title>${tip}</title></path>` : `<text x="${x + w / 2}" y="${y(0) - 6}" class="ax" text-anchor="middle">–</text>`}
      ${i % every === 0 ? `<text x="${x + w / 2}" y="${H - 8}" class="ax" text-anchor="middle">${parseYmd(d.date).getDate()}</text>` : ''}</g>`;
  }).join('');
  return `<svg class="chart" viewBox="0 0 ${W} ${H}" role="img" aria-label="Net sales by day">${grid}<line x1="${padL}" x2="${W}" y1="${y(0)}" y2="${y(0)}" class="base"/>${bars}</svg>`;
}
function niceStep(raw) { const p = 10 ** Math.floor(Math.log10(raw || 1)); return [1, 2, 2.5, 5, 10].map((m) => m * p).find((s) => s >= raw); }
function dayTable(days, seesPay) {
  return `<div class="grid-wrap"><table class="board"><thead><tr><th>Day</th><th class="n">Net sales, RSD</th><th class="n">Labour hours</th>${seesPay ? '<th class="n">Labour</th>' : ''}<th class="n">Closed</th></tr></thead>
    <tbody>${days.map((d) => `<tr><td>${dayLabel(d.date)}</td><td class="n">${rsd(d.sales)}</td><td class="n">${rsd(d.hours)}</td>
      ${seesPay ? `<td class="n">${d.hasCost && d.sales ? pct(100 * d.cost / d.sales) : '–'}</td>` : ''}<td class="n">${d.closed}/${d.n}</td></tr>`).join('')}</tbody></table></div>`;
}

// ------------------------------------------------------------------ Close the day
const businessDay = () => (new Date().getHours() < 6 ? addDays(today(), -1) : today());

async function showClose(params) {
  const mine = managedRestaurants();
  if (!mine.length) { go('#/'); return; }
  view.className = 'narrowpage';
  const rid = mine.some((r) => r.id === params.get('r')) ? params.get('r') : (mine.find((r) => r.id === me.restaurant_id) || mine[0]).id;
  const day = params.get('d') || businessDay();
  const [existing, people, recent] = await Promise.all([
    q(sb.from('daily_closes').select('*').eq('restaurant_id', rid).eq('business_date', day)),
    q(sb.from('people').select('id, full_name').eq('restaurant_id', rid).is('end_date', null).order('full_name')),
    q(sb.from('daily_closes').select('business_date, net_sales, covers, cash_diff, closed_by').eq('restaurant_id', rid).order('business_date', { ascending: false }).limit(7)),
  ]);
  const c = existing[0] || {};
  const nameOf = (id) => people.find((p) => p.id === id)?.full_name || '';
  const num = (id, label, v, hint = '') => `<div><label for="${id}">${label}</label><input id="${id}" type="number" inputmode="decimal" min="0" step="any" value="${v ?? ''}" ${hint}></div>`;
  view.innerHTML = `<p class="eyebrow">Tonight</p><h1>Close the day</h1>
    <p class="lead">${existing.length ? `Closed by ${esc(nameOf(c.closed_by) || 'a manager')}. You can correct it.` : 'Copy the figures from the POS end-of-day report, then count the cash.'}</p>
    <form id="f-close" class="card">
      <div class="two">
        ${mine.length > 1 ? `<div><label for="c-r">Restaurant</label><select id="c-r">${mine.map((r) => `<option value="${r.id}" ${r.id === rid ? 'selected' : ''}>${esc(r.name)}</option>`).join('')}</select></div>` : ''}
        <div><label for="c-d">Business day</label><input id="c-d" type="date" value="${day}" max="${today()}" required></div>
      </div>
      <h2>Sales</h2>
      <div class="two">${num('c-sales', 'Net sales, RSD', c.net_sales, 'required')}${num('c-covers', 'Covers', c.covers, 'step="1" required')}</div>
      <div class="two">${num('c-voids', 'Voids', c.voids ?? 0)}${num('c-comps', 'Comps', c.comps ?? 0)}</div>
      <div class="two">${num('c-disc', 'Discounts', c.discounts ?? 0)}${num('c-ref', 'Refunds', c.refunds ?? 0)}</div>
      <h2>Cash</h2>
      <div class="two">${num('c-exp', 'Cash expected (POS)', c.cash_expected, 'required')}${num('c-cnt', 'Cash counted', c.cash_counted, 'required')}</div>
      <div id="diffbox" class="notice" hidden>
        <strong id="difftxt"></strong>
        <label for="c-why">Reason for the difference</label><input id="c-why" value="${esc(c.diff_reason || '')}">
        <label for="c-wit">Witness (counted with you)</label><select id="c-wit"><option value="">Choose…</option>
          ${people.filter((p) => p.id !== me.person_id).map((p) => `<option value="${p.id}" ${p.id === c.witness_id ? 'selected' : ''}>${esc(p.full_name)}</option>`).join('')}</select>
      </div>
      <label for="c-notes">Notes for the GM (optional)</label><textarea id="c-notes" rows="3">${esc(c.notes || '')}</textarea>
      <p class="error" id="msg" role="alert"></p>
      <div class="row end"><button class="primary" type="submit">${existing.length ? 'Save changes' : 'Close the day'}</button></div>
    </form>
    <h2>Last closes</h2>
    <div class="list">${recent.length ? recent.map((r) => `<a class="card item" style="text-decoration:none" href="#/close?r=${rid}&d=${r.business_date}">
      <div class="t"><b>${dayLabel(r.business_date)}</b><span class="muted">${rsd(r.net_sales)} RSD · ${r.covers} covers · ${esc(nameOf(r.closed_by))}</span></div>
      ${Number(r.cash_diff) ? `<span class="pill declined">Cash ${rsd(r.cash_diff)}</span>` : '<span class="pill approved">Cash OK</span>'}</a>`).join('') : '<p class="muted">No closes yet.</p>'}</div>`;

  const val = (id) => Number($(id).value || 0);
  const upd = () => {
    const d = val('#c-cnt') - val('#c-exp');
    const show = $('#c-cnt').value !== '' && $('#c-exp').value !== '' && Math.abs(d) >= 0.005;
    $('#diffbox').hidden = !show;
    $('#difftxt').textContent = show ? `Cash is ${d > 0 ? 'over' : 'short'} by ${rsd(Math.abs(d))} RSD. Give a reason and a witness.` : '';
  };
  $('#c-exp').oninput = upd; $('#c-cnt').oninput = upd; upd();
  const reload = () => go(`#/close?r=${$('#c-r')?.value || rid}&d=${$('#c-d').value}`);
  $('#c-d').onchange = reload; if ($('#c-r')) $('#c-r').onchange = reload;
  $('#f-close').onsubmit = async (e) => {
    e.preventDefault();
    const btn = e.target.querySelector('button[type=submit]'); btn.disabled = true; $('#msg').textContent = '';
    try {
      const diff = !$('#diffbox').hidden;
      if (diff && (!$('#c-why').value.trim() || !$('#c-wit').value)) throw new Error('A cash difference needs a reason and a witness.');
      const row = { restaurant_id: rid, business_date: $('#c-d').value, net_sales: val('#c-sales'), covers: Math.round(val('#c-covers')),
        voids: val('#c-voids'), comps: val('#c-comps'), discounts: val('#c-disc'), refunds: val('#c-ref'),
        cash_expected: val('#c-exp'), cash_counted: val('#c-cnt'),
        diff_reason: diff ? $('#c-why').value.trim() : null, witness_id: diff ? $('#c-wit').value : null,
        notes: $('#c-notes').value.trim() || null };
      if (existing.length) await q(sb.from('daily_closes').update(row).eq('id', c.id));
      else await q(sb.from('daily_closes').insert({ ...row, closed_by: me.person_id }));
      view.insertAdjacentHTML('afterbegin', '<div class="ok">Saved. The control centre has the new figures.</div>');
      setTimeout(reload, 900);
    } catch (err) { $('#msg').textContent = err.message; btn.disabled = false; }
  };
}

// ------------------------------------------------------------------ hours (managers)
async function showHours(params) {
  const mine = managedRestaurants();
  if (!mine.length) { go('#/'); return; }
  const rid = mine.some((r) => r.id === params.get('r')) ? params.get('r') : (mine.find((r) => r.id === me.restaurant_id) || mine[0]).id;
  const day = params.get('d') || addDays(today(), -1);
  const [hours, shifts, people] = await Promise.all([
    q(sb.from('hours').select('id, person_id, start_at, end_at, break_min, source, confirmed_by, no_show, note').eq('restaurant_id', rid).eq('work_date', day)),
    q(sb.from('shifts').select('person_id, start_at, end_at, break_min, kind').eq('restaurant_id', rid).eq('work_date', day)),
    q(sb.from('people').select('id, full_name, department_id, end_date').eq('restaurant_id', rid).order('full_name')),
  ]);
  const hrsOf = (h) => (h.no_show ? 0 : ((new Date(h.end_at) - new Date(h.start_at)) / 6e4 - h.break_min) / 60);
  const nameOf = (id) => people.find((p) => p.id === id)?.full_name || '';
  const rows = hours.slice().sort((a, b) => nameOf(a.person_id).localeCompare(nameOf(b.person_id)));
  const planned = shifts.filter((s) => s.kind === 'work');
  const notIn = planned.filter((s) => !hours.some((h) => h.person_id === s.person_id));
  const total = rows.reduce((a, h) => a + hrsOf(h), 0);
  const addable = people.filter((p) => (!p.end_date || p.end_date >= day) && !hours.some((h) => h.person_id === p.id));
  const noShows = rows.filter((h) => h.no_show).length;
  const unconfirmed = rows.filter((h) => !h.confirmed_by).length;
  view.className = '';
  view.innerHTML = `<p class="eyebrow">Tonight</p>
    <div class="row weekbar"><h1 style="margin:0">Hours</h1>
      ${mine.length > 1 ? `<div style="min-width:200px"><select id="h-r">${mine.map((r) => `<option value="${r.id}" ${r.id === rid ? 'selected' : ''}>${esc(r.name)}</option>`).join('')}</select></div>` : ''}
      <span class="spacer"></span>
      <button class="icon" id="prev" aria-label="Previous day">‹</button><strong>${dayLabel(day)}</strong>
      <button class="icon" id="next" aria-label="Next day" ${day >= today() ? 'disabled' : ''}>›</button></div>
    <p class="lead" style="margin-top:10px">${rows.length - noShows} ${rows.length - noShows === 1 ? 'person' : 'people'}, ${total.toFixed(1)} hours${noShows ? `, ${noShows} no-show${noShows > 1 ? 's' : ''}` : ''}. ${unconfirmed ? `<b>${unconfirmed} not confirmed yet.</b>` : rows.length ? 'All confirmed.' : ''}</p>
    ${notIn.length ? `<div class="notice">${notIn.length} ${notIn.length === 1 ? 'person was' : 'people were'} on the rota but ${notIn.length === 1 ? 'has' : 'have'} no hours yet. <button id="fill" style="margin-left:8px">Fill from the rota</button></div>` : ''}
    <div class="grid-wrap"><table class="board hours"><thead><tr><th>Name</th><th>Rota</th><th>Start</th><th>End</th><th class="n">Unpaid break, min</th><th class="n">Hours</th><th></th><th></th></tr></thead>
    <tbody>${rows.map((h) => {
      const s = planned.find((x) => x.person_id === h.person_id);
      const who = esc(nameOf(h.person_id)), dis = h.no_show ? 'disabled' : '';
      return `<tr data-id="${h.id}" data-noshow="${h.no_show ? 1 : ''}"><td>${who}${h.source === 'clock' ? ' <span class="pill">Clocked</span>' : ''}${h.no_show ? `<br><span class="pill declined">No-show</span> <span class="muted" style="font-size:13px">${esc(h.note || '')}</span>` : ''}</td>
        <td class="muted">${s ? `${hhmm(s.start_at)}–${hhmm(s.end_at)}` : 'Not on rota'}</td>
        <td><input type="time" class="hs" value="${hhmm(h.start_at)}" aria-label="${who} start" ${dis}></td>
        <td><input type="time" class="he" value="${hhmm(h.end_at)}" aria-label="${who} end" ${dis}></td>
        <td class="n"><input type="number" class="hb" min="0" step="5" value="${h.break_min}" style="max-width:90px" aria-label="${who} unpaid break" ${dis}></td>
        <td class="n">${hrsOf(h).toFixed(2)}</td><td>${h.confirmed_by ? '<span class="pill approved">Confirmed</span>' : '<span class="pill pending">To check</span>'}</td>
        <td><button class="link ns" type="button">${h.no_show ? 'Undo no-show' : 'No-show'}</button></td></tr>`;
    }).join('') || '<tr><td colspan="8" class="muted">No hours for this day.</td></tr>'}</tbody></table></div>
    ${addable.length ? `<form id="f-add" class="row" style="margin-top:16px;gap:8px;flex-wrap:wrap;align-items:flex-end">
      <div style="flex:2 1 200px"><label for="a-p">Add someone who worked</label><select id="a-p" required><option value="">Pick a person</option>
        ${addable.map((p) => `<option value="${p.id}">${esc(p.full_name)}</option>`).join('')}</select></div>
      <div style="flex:1 1 100px"><label for="a-s">Start</label><input id="a-s" type="time" required></div>
      <div style="flex:1 1 100px"><label for="a-e">End</label><input id="a-e" type="time" required></div>
      <div><button type="submit">Add</button></div></form>` : ''}
    <p class="error" id="msg"></p>
    ${rows.length ? '<div class="row end" style="margin-top:12px"><button class="primary" id="confirm">Save and confirm all</button></div>' : ''}`;
  const nav = (d, r = rid) => go(`#/hours?r=${r}&d=${d}`);
  $('#prev').onclick = () => nav(addDays(day, -1));
  $('#next').onclick = () => nav(addDays(day, 1));
  if ($('#h-r')) $('#h-r').onchange = (e) => nav(day, e.target.value);
  view.querySelectorAll('button.ns').forEach((b) => { b.onclick = () => {
    const tr = b.closest('tr'), h = rows.find((x) => x.id === tr.dataset.id);
    if (h.no_show) { q(sb.from('hours').update({ no_show: false, note: null }).eq('id', h.id)).then(() => nav(day), (err) => { $('#msg').textContent = err.message; }); return; }
    sheet.innerHTML = `<form class="card" role="dialog" aria-modal="true" aria-label="Mark as no-show"><h2 style="margin-top:0">No-show: ${esc(nameOf(h.person_id))}</h2>
      <p class="muted">They will count 0 hours for ${dayLabel(day)}. The reason is kept.</p>
      <label for="ns-r">Reason</label><input id="ns-r" required placeholder="e.g. did not come, no call">
      <p class="error" id="ns-m" role="alert"></p>
      <div class="row end" style="margin-top:12px"><button type="button" id="ns-c">Cancel</button><button class="primary" type="submit">Mark no-show</button></div></form>`;
    sheet.hidden = false; $('#ns-r', sheet).focus();
    const close = () => { sheet.hidden = true; sheet.innerHTML = ''; b.focus(); };
    $('#ns-c', sheet).onclick = close;
    $('form', sheet).onsubmit = async (e) => {
      e.preventDefault(); e.submitter.disabled = true;
      try { await q(sb.from('hours').update({ no_show: true, note: $('#ns-r', sheet).value.trim() }).eq('id', h.id)); close(); nav(day); }
      catch (err) { $('#ns-m', sheet).textContent = err.message; e.submitter.disabled = false; }
    };
  }; });
  if ($('#f-add')) $('#f-add').onsubmit = async (e) => {
    e.preventDefault(); e.submitter.disabled = true; $('#msg').textContent = '';
    const s = $('#a-s').value, en = $('#a-e').value;
    try {
      await q(sb.from('hours').insert({ restaurant_id: rid, person_id: $('#a-p').value, work_date: day, start_at: `${day}T${s}:00`,
        end_at: `${en <= s ? addDays(day, 1) : day}T${en}:00`, break_min: 0, source: 'changed' }));
      nav(day);
    } catch (err) { $('#msg').textContent = err.message; e.submitter.disabled = false; }
  };
  if ($('#fill')) $('#fill').onclick = async (e) => { e.target.disabled = true; try { await q(sb.rpc('hours_from_rota', { rid, d: day })); nav(day); } catch (err) { fail(err); } };
  if ($('#confirm')) $('#confirm').onclick = async (e) => {
    e.target.disabled = true; $('#msg').textContent = '';
    try {
      let skippedOwn = false;
      for (const tr of view.querySelectorAll('tr[data-id]')) {
        const s = tr.querySelector('.hs').value, en = tr.querySelector('.he').value;
        if (rows.find((h) => h.id === tr.dataset.id)?.person_id === me.person_id) { skippedOwn = true; continue; }
        if (tr.dataset.noshow) {
          await q(sb.from('hours').update({ confirmed_by: me.person_id, confirmed_at: new Date().toISOString() }).eq('id', tr.dataset.id));
          continue;
        }
        if (!s || !en) throw new Error(`Enter a start and end for ${tr.cells[0].textContent}`);
        const orig = rows.find((h) => h.id === tr.dataset.id);
        const start_at = `${day}T${s}:00`, end_at = `${en <= s ? addDays(day, 1) : day}T${en}:00`;
        const changed = hhmm(orig.start_at) !== s || hhmm(orig.end_at) !== en || orig.break_min !== Number(tr.querySelector('.hb').value);
        await q(sb.from('hours').update({ start_at, end_at, break_min: Math.max(0, Number(tr.querySelector('.hb').value) || 0),
          source: changed ? 'changed' : orig.source, confirmed_by: me.person_id, confirmed_at: new Date().toISOString() }).eq('id', orig.id));
      }
      if (skippedOwn) sessionStorage.setItem('flash', 'Saved. Your own hours wait for another manager to confirm.');
      nav(day);
    } catch (err) { $('#msg').textContent = err.message; e.target.disabled = false; nav(day); }
  };
}

// ------------------------------------------------------------------ people and access (HR)
const ROLE_LABEL = { staff: 'Staff', manager: 'Manager', gm: 'GM', area_manager: 'Area manager', group_hr: 'Group HR', owner: 'Owner' };
const isHrOf = (rid) => me?.strong && me.roles.some((r) => ['gm', 'group_hr', 'owner'].includes(r.role) && (r.restaurant_id === null || r.restaurant_id === rid));
const isOwner = () => me?.strong && me.roles.some((r) => r.role === 'owner');

async function showPeople(params) {
  const mine = managedRestaurants();
  if (!mine.length) { go('#/'); return; }
  const rid = mine.some((r) => r.id === params.get('r')) ? params.get('r') : (mine.find((r) => r.id === me.restaurant_id) || mine[0]).id;
  const [people, depts, pins, roles] = await Promise.all([
    q(sb.from('people').select('id, full_name, department_id, email, phone, employment_type, start_date, end_date').eq('restaurant_id', rid).order('full_name')),
    q(sb.from('departments').select('id, name, section').eq('restaurant_id', rid).order('sort_order')),
    q(sb.rpc('pin_status', { rid })),
    isHrOf(rid) ? q(sb.from('role_assignments').select('person_id, role')) : Promise.resolve([]),
  ]);
  const showLeft = params.get('left') === '1';
  const list = people.filter((p) => showLeft ? p.end_date && p.end_date < today() : !p.end_date || p.end_date >= today());
  const pin = (id) => pins.find((x) => x.person_id === id);
  const rolesOf = (id) => roles.filter((r) => r.person_id === id && r.role !== 'staff').map((r) => ROLE_LABEL[r.role]);
  view.className = '';
  view.innerHTML = `<p class="eyebrow">Team</p>
    <div class="row"><h1 style="margin:0">People and access</h1>
      ${mine.length > 1 ? `<div style="min-width:200px"><select id="p-r">${mine.map((r) => `<option value="${r.id}" ${r.id === rid ? 'selected' : ''}>${esc(r.name)}</option>`).join('')}</select></div>` : ''}
      <span class="spacer"></span><button class="primary" id="add">Add a person</button></div>
    <div class="row" style="margin:16px 0"><input id="find" placeholder="Search by name" style="max-width:320px"><span class="spacer"></span>
      <button class="link" id="left">${showLeft ? 'Show current team' : 'Show people who left'}</button></div>
    <p class="muted">${list.length} people. Staff sign in with their name and a PIN; managers with email, password and a 2-step code.</p>
    ${depts.concat([{ id: null, name: 'No department' }]).map((d) => {
      const ps = list.filter((p) => (p.department_id || null) === d.id);
      return ps.length ? `<h2>${esc(d.name)} <span class="muted" style="font-weight:300">${ps.length}</span></h2><div class="list">${ps.map((p) => {
        const pi = pin(p.id), rl = rolesOf(p.id);
        return `<a class="card item person" href="#/person?id=${p.id}" data-name="${esc(p.full_name.toLowerCase())}" style="text-decoration:none">
          <div class="t"><b>${esc(p.full_name)}</b><span class="muted">${p.employment_type === 'casual' ? 'Casual' : 'Employee'}${p.start_date ? ' since ' + parseYmd(p.start_date).toLocaleDateString('en-GB', { month: 'short', year: 'numeric' }) : ''}</span></div>
          ${rl.map((r) => `<span class="pill">${r}</span>`).join('')}
          ${rl.length ? '<span class="pill">Email sign-in</span>' : pi?.locked ? '<span class="pill declined">PIN locked</span>' : pi?.has_pin ? '<span class="pill approved">PIN set</span>' : '<span class="pill pending">No PIN</span>'}</a>`;
      }).join('')}</div>` : '';
    }).join('')}`;
  if ($('#p-r')) $('#p-r').onchange = (e) => go(`#/people?r=${e.target.value}`);
  $('#left').onclick = () => go(`#/people?r=${rid}${showLeft ? '' : '&left=1'}`);
  $('#add').onclick = () => go(`#/person?new=1&r=${rid}`);
  $('#find').oninput = (e) => { const t = e.target.value.trim().toLowerCase();
    view.querySelectorAll('.person').forEach((a) => { a.hidden = t && !a.dataset.name.includes(t); }); };
}

async function showPerson(params) {
  const isNew = params.get('new') === '1';
  let p = { restaurant_id: params.get('r'), employment_type: 'employee' };
  if (!isNew) {
    const rows = await q(sb.from('people').select('*').eq('id', params.get('id')));
    if (!rows.length) { go('#/people'); return; }
    p = rows[0];
  }
  const rid = p.restaurant_id;
  if (!isManagerOf(rid)) { go('#/'); return; }
  const hr = isHrOf(rid);
  const [depts, roles, pins, rates] = await Promise.all([
    q(sb.from('departments').select('id, name').eq('restaurant_id', rid).order('sort_order')),
    !isNew && hr ? q(sb.from('role_assignments').select('id, role, restaurant_id').eq('person_id', p.id)) : Promise.resolve([]),
    !isNew ? q(sb.rpc('pin_status', { rid })) : Promise.resolve([]),
    !isNew && hr ? q(sb.from('pay_rates').select('*').eq('person_id', p.id).order('effective_from', { ascending: false })) : Promise.resolve([]),
  ]);
  const pin = pins.find((x) => x.person_id === p.id);
  const above = roles.filter((r) => r.role !== 'staff');
  const rate = rates[0];
  const grantable = isOwner() ? ['manager', 'gm', 'area_manager', 'group_hr', 'owner'] : ['manager', 'gm'];
  view.className = 'narrowpage';
  view.innerHTML = `<p class="eyebrow"><a href="#/people?r=${rid}">People and access</a></p>
    <h1>${isNew ? 'Add a person' : esc(p.full_name)}</h1>
    <form id="f-p" class="card">
      <label for="pn">Full name</label><input id="pn" required value="${esc(p.full_name || '')}">
      <p class="muted" style="font-size:13px;margin:4px 0 0">Staff type this name to sign in, so write it as they will.</p>
      <div class="two"><div><label for="pd">Department</label><select id="pd"><option value="">None</option>${depts.map((d) => `<option value="${d.id}" ${d.id === p.department_id ? 'selected' : ''}>${esc(d.name)}</option>`).join('')}</select></div>
        <div><label for="pt">Contract</label><select id="pt"><option value="employee">Employee</option><option value="casual" ${p.employment_type === 'casual' ? 'selected' : ''}>Casual</option></select></div></div>
      <div class="two"><div><label for="pe">Email</label><input id="pe" type="email" value="${esc(p.email || '')}"></div>
        <div><label for="pp">Phone</label><input id="pp" type="tel" value="${esc(p.phone || '')}"></div></div>
      <div class="two"><div><label for="ps">Start date</label><input id="ps" type="date" value="${p.start_date || ''}"></div>
        <div><label for="pl">Leave days a year</label><input id="pl" type="number" min="0" step="0.5" placeholder="Legal minimum" value="${p.annual_leave_days ?? ''}"></div></div>
      <label for="px">Last day (when someone leaves)</label><input id="px" type="date" value="${p.end_date || ''}">
      <p class="error" id="msg"></p>
      <div class="row end"><button class="primary" type="submit">${isNew ? 'Add' : 'Save'}</button></div>
    </form>
    ${isNew ? '' : `
    <h2>Sign-in</h2>
    <div class="card">${above.length ? `<p>Signs in as a manager with <b>${esc(p.email || 'no email yet')}</b>, a strong password and a 2-step code. ${p.email ? '' : '<span class="error">Add an email above first.</span>'}</p>
      <p class="muted" style="font-size:13px">First time: on the manager sign-in page they enter this email and choose "First time, or forgot your password?".</p>`
      : `<p>${pin?.locked ? '<span class="pill declined">Locked after 5 wrong PINs</span> Setting a new PIN unlocks it.' : pin?.has_pin ? `PIN set ${new Date(pin.set_at).toLocaleDateString('en-GB')}.` : 'No PIN yet: this person cannot sign in.'}</p>
      <form id="f-pin" class="row"><input id="newpin" inputmode="numeric" pattern="[0-9]{4,6}" maxlength="6" placeholder="4 to 6 digits" style="max-width:180px" required>
        <button type="button" id="gen">Make one up</button><button class="primary" type="submit">${pin?.has_pin ? 'Reset PIN' : 'Set PIN'}</button></form>
      <p class="muted" style="font-size:13px">Tell the person their PIN face to face. It is stored scrambled, so nobody can look it up later.</p>`}
      <p class="error" id="pinmsg"></p></div>
    ${hr ? `<h2>Access</h2><div class="card">
      <p class="muted" style="margin-top:0">Everyone is staff. A role above staff opens manager pages for this restaurant (or all, for group roles).</p>
      ${grantable.map((r) => { const has = roles.find((x) => x.role === r);
        return `<label class="check"><input type="checkbox" data-role="${r}" ${has ? 'checked' : ''}> ${ROLE_LABEL[r]}${['area_manager', 'group_hr', 'owner'].includes(r) ? ' <span class="muted">(every restaurant)</span>' : ''}</label>`; }).join('')}
      ${roles.filter((x) => x.role !== 'staff' && !grantable.includes(x.role)).map((x) => `<p class="muted">${ROLE_LABEL[x.role]}: only the owner can change this.</p>`).join('')}
      <p class="error" id="rmsg"></p></div>
    <h2>Pay</h2><div class="card">
      <p>${rate ? `${rate.monthly_gross ? rsd(rate.monthly_gross) + ' RSD a month gross, ' : ''}${rsd(rate.hourly_rate)} RSD an hour, from ${dayLabel(rate.effective_from)}.` : 'No pay rate yet.'}</p>
      <form id="f-rate"><div class="two"><div><label for="rh">New hourly rate, RSD</label><input id="rh" type="number" min="0" step="1" required></div>
        <div><label for="rf">From</label><input id="rf" type="date" value="${today()}" required></div></div>
        <div class="row end" style="margin-top:12px"><button type="submit">Save rate</button></div></form>
      <p class="error" id="paymsg"></p></div>` : '<p class="muted">Roles and pay are set by the GM or HR.</p>'}`}`;

  $('#f-p').onsubmit = async (e) => {
    e.preventDefault();
    const btn = e.target.querySelector('button'); btn.disabled = true; $('#msg').textContent = '';
    const row = { full_name: $('#pn').value.trim().replace(/\s+/g, ' '), department_id: $('#pd').value || null, employment_type: $('#pt').value,
      email: $('#pe').value.trim() || null, phone: $('#pp').value.trim() || null, start_date: $('#ps').value || null,
      annual_leave_days: $('#pl').value === '' ? null : Number($('#pl').value), end_date: $('#px').value || null };
    try {
      if (isNew) {
        const [made] = await q(sb.from('people').insert({ ...row, restaurant_id: rid }).select('id'));
        if (hr) await q(sb.from('role_assignments').insert({ person_id: made.id, role: 'staff', restaurant_id: rid }));
        go(`#/person?id=${made.id}`);
      } else { await q(sb.from('people').update(row).eq('id', p.id)); go(`#/person?id=${p.id}`); render(); }
    } catch (err) { $('#msg').textContent = err.message; btn.disabled = false; }
  };
  if ($('#gen')) $('#gen').onclick = () => {
    let v; do { v = String(Math.floor(1000 + Math.random() * 9000)); } while (/^(\d)\1+$/.test(v) || '0123456789'.includes(v) || '9876543210'.includes(v));
    $('#newpin').value = v;
  };
  if ($('#f-pin')) $('#f-pin').onsubmit = async (e) => {
    e.preventDefault();
    try { await q(sb.rpc('set_pin', { pid: p.id, pin: $('#newpin').value.trim() })); $('#pinmsg').outerHTML = `<div class="ok">PIN saved: <b>${esc($('#newpin').value)}</b>. Tell ${esc(p.full_name.split(' ')[0])} now; it will not be shown again.</div>`; $('#newpin').value = ''; }
    catch (err) { $('#pinmsg').textContent = err.message; }
  };
  view.querySelectorAll('[data-role]').forEach((cb) => { cb.onchange = async () => {
    const role = cb.dataset.role, group = ['area_manager', 'group_hr', 'owner'].includes(role);
    $('#rmsg').textContent = '';
    if (cb.checked && !p.email) { $('#rmsg').textContent = 'Add an email first: managers sign in with email.'; cb.checked = false; return; }
    try {
      if (cb.checked) await q(sb.from('role_assignments').insert({ person_id: p.id, role, restaurant_id: group ? null : rid }));
      else {
        let del = sb.from('role_assignments').delete().eq('person_id', p.id).eq('role', role);
        del = group ? del.is('restaurant_id', null) : del.eq('restaurant_id', rid);
        await q(del);
      }
      render();
    } catch (err) { $('#rmsg').textContent = err.message; cb.checked = !cb.checked; }
  }; });
  if ($('#f-rate')) $('#f-rate').onsubmit = async (e) => {
    e.preventDefault();
    try { await q(sb.from('pay_rates').upsert({ restaurant_id: rid, person_id: p.id, effective_from: $('#rf').value, hourly_rate: Number($('#rh').value) }, { onConflict: 'person_id,effective_from' })); render(); }
    catch (err) { $('#paymsg').textContent = err.message; }
  };
}


// ------------------------------------------------------------------ days off and leave (staff)
const REQ_LABEL = { day_off: 'Day off', annual_leave: 'Annual leave', swap: 'Shift swap' };
const range = (r) => r.start_date === r.end_date ? dayLabel(r.start_date) : `${dayLabel(r.start_date)} – ${dayLabel(r.end_date)}`;

async function showLeave() {
  view.className = 'narrowpage';
  const yr = new Date().getFullYear();
  const [left, mine] = await Promise.all([
    q(sb.rpc('leave_left', { pid: me.person_id, yr })),
    q(sb.from('requests').select('id, kind, start_date, end_date, note, status, decline_reason, created_at')
      .eq('person_id', me.person_id).order('start_date', { ascending: false }).limit(30)),
  ]);
  const t = today();
  view.innerHTML = `<p class="eyebrow">My work</p><h1>Days off and leave</h1>
    <p class="lead">Your manager sees your request straight away and decides here.</p>
    <div class="card stat"><span class="n">${left ?? '–'}</span><span>annual leave days left in ${yr}</span></div>
    <h2>New request</h2>
    <form id="f-req" class="card">
      <div class="kinds" id="rk">
        <button type="button" data-k="day_off" class="on">Day off</button>
        <button type="button" data-k="annual_leave">Annual leave</button>
      </div>
      <div class="two"><div><label for="rs">From</label><input id="rs" type="date" min="${t}" value="${addDays(t, 7)}" required></div>
      <div><label for="re">To</label><input id="re" type="date" min="${t}" value="${addDays(t, 7)}" required></div></div>
      <label for="rn">Note for your manager (optional)</label><input id="rn" maxlength="200">
      <p class="error" id="rmsg"></p>
      <div class="row end"><button class="primary" type="submit">Send request</button></div>
    </form>
    <h2>My requests</h2>
    <div class="list">${mine.length ? mine.map((r) => `<div class="card item">
      <div class="t"><b>${REQ_LABEL[r.kind]} · ${range(r)}</b>
        <span class="muted">${r.note ? esc(r.note) : ''}${r.status === 'declined' ? `Reason: ${esc(r.decline_reason)}` : ''}</span></div>
      <span class="pill ${r.status}">${r.status}</span>
      ${r.status === 'pending' ? `<button class="link" data-cancel="${r.id}">Cancel</button>` : ''}</div>`).join('')
      : '<p class="muted">No requests yet.</p>'}</div>`;

  let kind = 'day_off';
  view.querySelectorAll('#rk button').forEach((b) => { b.onclick = () => {
    kind = b.dataset.k; view.querySelectorAll('#rk button').forEach((x) => x.classList.toggle('on', x === b)); }; });
  $('#rs').onchange = () => { if ($('#re').value < $('#rs').value) $('#re').value = $('#rs').value; };
  $('#f-req').onsubmit = async (e) => {
    e.preventDefault();
    const btn = e.target.querySelector('button[type=submit]'); btn.disabled = true;
    try {
      if ($('#re').value < $('#rs').value) throw new Error('The end date is before the start date');
      await q(sb.from('requests').insert({ restaurant_id: me.restaurant_id, person_id: me.person_id, kind,
        start_date: $('#rs').value, end_date: $('#re').value, note: $('#rn').value.trim() || null }));
      render();
    } catch (err) { $('#rmsg').textContent = err.message; btn.disabled = false; }
  };
  view.querySelectorAll('[data-cancel]').forEach((b) => { b.onclick = async () => {
    b.disabled = true;
    try { await q(sb.rpc('cancel_request', { req: b.dataset.cancel })); render(); } catch (err) { fail(err); b.disabled = false; }
  }; });
}

// ------------------------------------------------------------------ requests (managers)
async function showRequests(params) {
  const mine = managedRestaurants();
  if (!mine.length) { go('#/'); return; }
  view.className = 'narrowpage';
  const showAll = params.get('all') === '1';
  let query = sb.from('requests').select('id, restaurant_id, person_id, kind, start_date, end_date, note, status, decline_reason, swap_agreed_at, created_at')
    .in('restaurant_id', mine.map((r) => r.id)).neq('person_id', me.person_id);
  query = showAll ? query.order('created_at', { ascending: false }).limit(50) : query.eq('status', 'pending').order('start_date');
  const reqs = await q(query);
  const pids = [...new Set(reqs.map((r) => r.person_id))];
  const people = pids.length ? await q(sb.from('people').select('id, full_name').in('id', pids)) : [];
  const nameOf = (id) => people.find((p) => p.id === id)?.full_name || 'Someone';
  const left = {};
  await Promise.all(pids.map(async (pid) => { left[pid] = await q(sb.rpc('leave_left', { pid })); }));
  const rname = (id) => mine.length > 1 ? ` · ${esc(mine.find((r) => r.id === id)?.name || '')}` : '';

  view.innerHTML = `<p class="eyebrow">Manager</p><div class="row"><h1 style="margin:0">Requests</h1><span class="spacer"></span>
      <button class="link" id="toggle">${showAll ? 'Show waiting only' : 'Show recent decisions'}</button></div>
    <p class="lead" style="margin-top:8px">${showAll ? 'The last 50 requests.' : 'Days off and leave waiting for you.'}</p>
    <div class="list">${reqs.length ? reqs.map((r) => `<div class="card item">
      <div class="t"><b>${esc(nameOf(r.person_id))}${rname(r.restaurant_id)}</b>
        <span>${REQ_LABEL[r.kind]} · ${range(r)}</span>
        <span class="muted">${r.kind === 'annual_leave' ? `${left[r.person_id] ?? '–'} days left this year. ` : ''}${r.note ? esc(r.note) : ''}${r.status === 'declined' ? `Reason: ${esc(r.decline_reason)}` : ''}</span></div>
      ${r.status === 'pending' ? `<button data-dec="${r.id}">Decline</button><button class="primary" data-ok="${r.id}">Approve</button>`
        : `<span class="pill ${r.status}">${r.status}</span>`}</div>`).join('')
      : `<div class="ok">${showAll ? 'No requests yet.' : 'Nothing waiting. All requests are decided.'}</div>`}</div>`;

  $('#toggle').onclick = () => go(showAll ? '#/requests' : '#/requests?all=1');
  const decide = async (id, patch, b) => {
    b.disabled = true;
    try { await q(sb.from('requests').update({ ...patch, decided_by: me.person_id, decided_at: new Date().toISOString() }).eq('id', id)); render(); }
    catch (err) { fail(err); b.disabled = false; }
  };
  view.querySelectorAll('[data-ok]').forEach((b) => { b.onclick = () => decide(b.dataset.ok, { status: 'approved' }, b); });
  view.querySelectorAll('[data-dec]').forEach((b) => { b.onclick = () => {
    sheet.innerHTML = `<form class="card" role="dialog" aria-label="Decline request"><h2 style="margin-top:0">Decline request</h2>
      <label for="why">Reason the person will see</label><input id="why" required maxlength="200">
      <div class="row end" style="margin-top:16px"><button class="link" type="button" id="no">Back</button><button class="primary" type="submit">Decline</button></div></form>`;
    sheet.hidden = false; $('#why', sheet).focus();
    const close = () => { sheet.hidden = true; sheet.innerHTML = ''; };
    $('#no', sheet).onclick = close;
    sheet.onclick = (e) => { if (e.target === sheet) close(); };
    $('form', sheet).onsubmit = async (e) => { e.preventDefault(); const why = $('#why', sheet).value.trim(); if (!why) return; close();
      await decide(b.dataset.dec, { status: 'declined', decline_reason: why }, b); };
  }; });
}


// ------------------------------------------------------------------ router
let rendering = null, renderAgain = false;
function render() {
  if (rendering) { renderAgain = true; return rendering; }
  rendering = (async () => { do { renderAgain = false; await renderOnce(); } while (renderAgain); })()
    .finally(() => { rendering = null; });
  return rendering;
}

async function renderOnce() {
  try {
    closeDrawer();
    const { data: { session } } = await sb.auth.getSession();
    const { path, params } = route();
    if (!session) { me = null; signedOutPage(path); return; }
    if (!me) await loadMe();
    if (!me) { showNotOnList(session.user.email); return; }
    if (hasManagerRole() && !me.strong) {
      // Managers finish the strong sign-in before anything else.
      setChrome(true); $('#burger').hidden = true;
      if (sessionMethods(session).includes('password') || sessionStorage.getItem('pw_set')) await showSecondStep();
      else showSetPassword(() => render());
      return;
    }
    renderNav(path);
    view.className = '';
    const pages = { '/rota': showRota, '/schedule': showSchedule, '/clock': showClock, '/leave': showLeave, '/requests': showRequests,
      '/cc': showCC, '/close': showClose, '/hours': showHours, '/people': showPeople, '/person': showPerson, '/security': showSecurity };
    await (pages[path] || showHub)(params);
    const flash = sessionStorage.getItem('flash');
    if (flash) { sessionStorage.removeItem('flash'); view.insertAdjacentHTML('afterbegin', `<div class="ok" role="status">${esc(flash)}</div>`); }
    window.scrollTo(0, 0);
  } catch (e) { fail(e); }
}

async function signOut() {
  closeDrawer();
  try { const { error } = await sb.auth.signOut(); if (error) throw error; }
  catch { await sb.auth.signOut({ scope: 'local' }); }
  me = null; sessionStorage.removeItem('pw_set'); sessionStorage.removeItem('totp_setup'); location.hash = ''; render();
}

// Shared restaurant devices: sign out after a quiet spell.
let lastActive = Date.now();
['pointerdown', 'keydown', 'scroll'].forEach((ev) => window.addEventListener(ev, () => { lastActive = Date.now(); }, { passive: true }));
setInterval(() => {
  if (!me) return;
  const limit = (hasManagerRole() ? 30 : 10) * 60e3;
  if (Date.now() - lastActive > limit) { lastActive = Date.now(); signOut(); }
}, 30e3);
$('#signout').onclick = signOut;
$('#burger').onclick = openDrawer;
$('#logo-img').onerror = () => { $('#logo-img').style.display = 'none'; const t = $('#logo-text'); t.hidden = false; t.style.cssText = 'display:flex;flex-direction:column;align-items:center'; };
if ($('#logo-img').complete && !$('#logo-img').naturalWidth) $('#logo-img').onerror();
document.addEventListener('keydown', (e) => { if (e.key === 'Escape') { closeDrawer(); if (!sheet.hidden) { sheet.hidden = true; sheet.innerHTML = ''; } } });
sb.auth.onAuthStateChange((event) => {
  if (event === 'SIGNED_IN' && !me) setTimeout(render, 0);
  if (event === 'SIGNED_OUT') { me = null; setTimeout(render, 0); }
});
window.addEventListener('hashchange', render);
render();
