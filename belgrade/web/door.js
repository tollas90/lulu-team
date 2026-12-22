// The door: the only code a visitor who is not signed in gets (copy protection, step 1).
// It signs people in (team: name + PIN; managers: email + password or passkey), then loads the app itself (app.js),
// which the server hands out only with a valid sign-in (functions/_middleware.js checks the lg_at cookie).
// The sign-in screens live here only; app.js reloads into this page when someone signs out.
import { SUPABASE_URL, SUPABASE_KEY } from './config.js';
import { startI18n, tr as trText } from './i18n.js';
startI18n();

const $ = (s, el = document) => el.querySelector(s);
const view = $('#view');
const noConnection = () => { view.innerHTML = '<div class="narrow" style="margin-top:4vh"><h1>No connection</h1><p class="lead">The page could not load. Check the wifi, then <a href="">try again</a>.</p></div>'; };

// Pinned to an exact version so a new release can never change sign-in without us testing it first.
let lib = null;
try { lib = window.__MOCK_SB__ ? null : await import('/vendor/supabase-js-2.120.0.js'); }
catch (e) { noConnection(); throw e; }
// On poor mall wifi a request that hangs would block every later screen: give up after 15 seconds.
function timedFetch(url, opts = {}) {
  const t = AbortSignal.timeout ? AbortSignal.timeout(15000) : null;
  const signal = !t ? opts.signal : !opts.signal ? t : AbortSignal.any ? AbortSignal.any([opts.signal, t]) : opts.signal;
  return fetch(url, { ...opts, signal });
}
// One sign-in client for the whole page: app.js uses this one (window.__SB__), so they never fight over the session.
const sb = window.__MOCK_SB__ || lib
  .createClient(SUPABASE_URL, SUPABASE_KEY, { auth: { persistSession: true, detectSessionInUrl: true, experimental: { passkey: true } },
    global: { fetch: timedFetch } });
window.__SB__ = sb;

let me = null;   // nobody is signed in on these pages (the copied screens clear it after signing in)
const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
function plainError(err) {
  const m = String(err?.message || err || '');
  if (err?.name === 'TimeoutError' || err?.name === 'AbortError' || /Failed to fetch|NetworkError|Load failed|timed out|aborted/i.test(m)) {
    return navigator.onLine === false ? 'You are offline. Check the wifi or mobile data, then try again.' : 'The connection is slow. Check the wifi, then try again.';
  }
  return m;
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
function go(hash) { if (appLoading || location.hash !== hash) location.hash = hash; else draw(); }
function setChrome() {
  $('#more-btn').hidden = true; $('#tabs').hidden = true;
  document.body.classList.remove('has-tabs');
}
function draw() { const { path, params } = route(); signedOutPage(path, params); }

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

// ------------------------------------------------------------------ sign-in (signed out)
function signedOutPage(path, params) {
  setChrome(false);
  // A link to a page (e.g. from a message) opens that page after sign-in.
  if (!['/', '/pick', '/in', '/login/staff', '/login/manager', '/privacy'].includes(path)) { sessionStorage.setItem('after_login', location.hash); const lp = localStorage.getItem('last_pid'); if (lp) sessionStorage.setItem('after_login_pid', lp); }
  applyTheme(LAF);
  if (path === '/privacy') { document.body.classList.remove('doors'); view.className = 'narrowpage'; return showPrivacy(false); }
  document.body.classList.add('doors');
  view.className = 'doors';
  if (path === '/pick') { sessionStorage.setItem('door_pick', '1'); return showDoor1(); }
  if (path === '/in') return showDoor2(params);
  if (path === '/login/staff') return showStaffLogin(params);
  if (path === '/login/manager') return showManagerLogin('', params);
  return showDoor1();
}
// The Lafayette frame around every door: small logo on top, the halves, a quiet footer.
function doorFrame(inner, { back = '', step = '', backLabel = 'Back' } = {}) {
  const lang = localStorage.getItem('lang') || 'sr';
  view.innerHTML = `<div class="nd"><div class="ndh"><img src="/logos/lafayette.png" alt="Lafayette Group"></div>
    ${doorNote()}<div class="ndm">${inner}</div>
    <div class="ndf">${back ? `<a class="ndback" href="${back}"><span aria-hidden="true">← </span>${trText(backLabel)}</a>` : '<a class="ndback" href="#/privacy">Your data</a>'}<span class="ndstep" data-raw>${step}</span>
      <div class="ndlang" role="group" aria-label="Language / Jezik" data-raw>${[['en', 'EN'], ['sr', 'SR']].map(([k, t]) => `<button type="button" data-lang="${k}" class="${lang === k ? 'on' : ''}" aria-pressed="${lang === k}">${t}</button>`).join('<span>·</span>')}</div></div></div>`;
  view.querySelectorAll('.ndlang button').forEach((b) => { b.onclick = () => { if (b.classList.contains('on')) return; localStorage.setItem('lang', b.dataset.lang); location.reload(); }; });
}
// Why the person is back at the doors (signed out after a quiet spell), shown until they sign in.
function doorNote() {
  const n = sessionStorage.getItem('door_note');
  return n ? `<p class="ndnote" role="status">${esc(n)}</p>` : '';
}
// A restaurant's half: its own colour, logo and where it is.
function restHalf(r, href = '') {
  const t = { ...LAF, ...(r.theme || {}) };
  const inner = `<img src="${esc(t.logo)}" alt="${esc(r.name)}" class="hlogo ${t.tone}"><span class="loc" style="color:${esc(t.text)}" data-raw>${esc(r.location || '')}</span>`;
  return href ? `<a class="half rh ${t.tone}" href="${href}" style="background:${esc(t.header)}">${inner}</a>`
    : `<div class="half rh ${t.tone}" style="background:${esc(t.header)}">${inner}</div>`;
}
const GROUP_DOOR = { code: 'group', name: 'Lafayette Group', location: 'Group reporting and HR', theme: { logo: '/logos/lafayette.png', header: '#fbfaf7', text: '#8a8b86', accent: '#1f2421', tone: 'light' } };
async function doorRestaurant(code) {
  if (code === 'group') return GROUP_DOOR;
  const list = await doors();
  return list.find((r) => r.code === code) || null;
}
async function showDoor1() {
  // Someone's own phone opens straight on their PIN screen (one tap back to the doors).
  if (localStorage.getItem('my_phone') === '1' && localStorage.getItem('staff_name') && localStorage.getItem('restaurant') && !sessionStorage.getItem('doors_seen')) {
    sessionStorage.setItem('doors_seen', '1'); go(`#/login/staff?r=${encodeURIComponent(localStorage.getItem('restaurant'))}`); return;
  }
  sessionStorage.setItem('doors_seen', '1');
  let list = [];
  try { list = await doors(); } catch (e) { doorFrame(`<p class="error">${esc(plainError(e))}</p>`); return; }
  // Opened from a restaurant's own address or QR code, or only one restaurant: straight to its door.
  const slug = localStorage.getItem('door_slug');
  const direct = (slug && list.find((r) => r.slug === slug)) || (list.length === 1 ? list[0] : null);
  if (direct && !sessionStorage.getItem('door_pick')) { go(`#/in?r=${encodeURIComponent(direct.code)}`); return; }
  sessionStorage.removeItem('door_pick');
  // The restaurant this phone used last comes first.
  const last = localStorage.getItem('restaurant');
  const sorted = [...list].sort((a, b) => (b.code === last) - (a.code === last));
  const group = '<a class="ndgrp" href="#/login/manager?r=group"><span class="word" data-raw>Lafayette Group</span><span class="sub">Owners and HR</span><span aria-hidden="true">›</span></a>';
  if (sorted.length <= 4) {
    doorFrame(`<p class="ask">Where do you work?</p><div class="sp n${Math.min(sorted.length, 4)}">${sorted.map((r) => restHalf(r, `#/in?r=${encodeURIComponent(r.code)}`)).join('')}</div>${group}`, { step: '1 / 3' });
    return;
  }
  // Five or more: a searchable list (logo, name, where), last used first.
  const item = (r) => { const t = { ...LAF, ...(r.theme || {}) };
    return `<a class="rli" href="#/in?r=${encodeURIComponent(r.code)}" data-q="${esc((r.name + ' ' + (r.location || '')).toLowerCase())}">
      <span class="rlogo ${t.tone}" style="background:${esc(t.header)}"><img src="${esc(t.logo)}" alt=""></span>
      <span class="t" data-raw><b>${esc(r.name)}</b><span class="muted">${esc(r.location || '')}</span></span><span class="chev">›</span></a>`; };
  doorFrame(`<p class="ask">Where do you work?</p><div class="rlist"><label for="rl-q" class="sr">Find your restaurant</label><input id="rl-q" type="search" placeholder="Find your restaurant" autocomplete="off">
      <div class="rlitems">${sorted.map(item).join('')}</div><p class="muted rlnone" hidden>No restaurant with that name.</p></div>${group}`, { step: '1 / 3' });
  const box = $('#rl-q');
  box.oninput = () => { const v = box.value.trim().toLowerCase(); let n = 0;
    view.querySelectorAll('.rli').forEach((a) => { const hit = !v || a.dataset.q.includes(v); a.hidden = !hit; n += hit; });
    $('.rlnone').hidden = n > 0; };
}
// Door 2: inside the restaurant's own colours. One big PIN button for the team, a smaller one for managers.
async function showDoor2(params) {
  const code = params?.get('r') || '';
  let r = null;
  try { r = await doorRestaurant(code); } catch (e) { console.error(e); }
  if (!r || r.code === 'group') { sessionStorage.setItem('door_pick', '1'); go('#/'); return; }
  const t = { ...LAF, ...(r.theme || {}) };
  const many = (doorList || []).length > 1;
  doorFrame(`<div class="rdoor ${t.tone}" style="background:${esc(t.header)};color:${esc(t.text)}">
      <img src="${esc(t.logo)}" alt="${esc(r.name)}" class="hlogo ${t.tone}"><span class="loc" data-raw>${esc(r.location || '')}</span>
      <span class="spacer"></span>
      <a class="rbig" href="#/login/staff?r=${encodeURIComponent(r.code)}">Sign in with PIN</a>
      <a class="rsmall" href="#/login/manager?r=${encodeURIComponent(r.code)}">Manager</a></div>`,
    many ? { back: '#/pick', step: '2 / 3', backLabel: 'Other restaurant' } : { step: '2 / 3' });
}
// Door 3: the restaurant's half and the same sign-in half for every restaurant.
function door3(r, form) {
  const t = { ...LAF, ...(r.theme || {}) };
  doorFrame(`<div class="sp">${restHalf(r)}<div class="half si" style="--accent:${esc(readableOnWhite(t.accent))}"><div class="in">${form}</div></div></div>`,
    { back: r.code === 'group' ? '#/pick' : '#/in?r=' + encodeURIComponent(r.code), step: '3 / 3', backLabel: 'Back' });
}

async function showStaffLogin(params) {
  const code = params?.get('r') || localStorage.getItem('restaurant') || '';
  let r = null;
  try { r = await doorRestaurant(code); } catch (e) { console.error(e); }
  if (!r || r.code === 'group') { sessionStorage.setItem('door_pick', '1'); go('#/'); return; }
  door3(r, `<p class="ey">Team sign-in</p>
    <form id="f-pin" autocomplete="off">
      <div id="rwrap" hidden><select id="rest"><option value="${esc(r.code)}">${esc(r.name)}</option></select></div>
      <label for="uname">Full name</label><input id="uname" autocomplete="name" autocapitalize="words" required minlength="3" placeholder="e.g. Ana Petrović">
      <label for="upin">PIN</label><input id="upin" type="password" inputmode="numeric" pattern="[0-9]{4,6}" maxlength="6" required autocomplete="off">
      <div id="npwrap" hidden>
        <div class="ok" role="status">Your PIN was set by your manager and works only once. Choose your own 6-digit PIN now. Keep it to yourself.</div>
        <label for="npin">New PIN (6 digits)</label><input id="npin" type="password" inputmode="numeric" pattern="[0-9]{6}" maxlength="6" autocomplete="off">
        <label for="npin2">New PIN again</label><input id="npin2" type="password" inputmode="numeric" pattern="[0-9]{6}" maxlength="6" autocomplete="off">
      </div>
      <label class="check" for="mine"><input type="checkbox" id="mine"> <span>This is my own phone<span class="muted"> · stay signed in. Untick on a shared tablet.</span></span></label>
      <p class="error" id="msg" role="alert"></p>
      <button class="primary go" type="submit">Sign in</button>
    </form>
    <p class="hint">Forgot your PIN? Your manager can give you a new one.</p>`);
  const sel = $('#rest');
  // On a shared tablet nothing is remembered; on someone's own phone the name is filled in.
  const own = localStorage.getItem('my_phone') === '1';
  if (own && localStorage.getItem('staff_name')) { $('#uname').value = localStorage.getItem('staff_name'); $('#mine').checked = true; $('#upin').focus();
    $('#uname').addEventListener('input', () => { if ($('#uname').value.trim() !== localStorage.getItem('staff_name')) $('#mine').checked = false; }); }
  else {
    localStorage.removeItem('staff_name'); $('#uname').focus();
    // Asked once: on a phone it starts ticked, unless this device was marked as shared before.
    $('#mine').checked = localStorage.getItem('my_phone') !== '0' && matchMedia('(pointer: coarse)').matches && Math.min(screen.width, screen.height) < 600;
  }
  $('#f-pin').onsubmit = async (e) => {
    e.preventDefault();
    const btn = e.target.querySelector('button'); btn.disabled = true; $('#msg').textContent = '';
    try {
      const body = { restaurant: sel.value, name: $('#uname').value.trim(), pin: $('#upin').value.trim() };
      if (!$('#npwrap').hidden) {
        const n1 = $('#npin').value.trim();
        if (!/^\d{6}$/.test(n1)) throw new Error('Your new PIN must be 6 digits.');
        if (n1 !== $('#npin2').value.trim()) throw new Error('The two new PINs are not the same.');
        body.new_pin = n1;
      }
      const { data, error } = await sb.functions.invoke('staff-login', { body });
      let msg = data?.error;
      if (error) { try { msg = (await error.context.json()).error; } catch { msg = msg || 'Sign-in is not working right now. Try again.'; } }
      if (data?.status === 'choose_pin') {
        $('#npwrap').hidden = false; $('#npin').required = $('#npin2').required = true;
        $('#uname').readOnly = true; $('#upin').readOnly = true;
        btn.textContent = trText('Save my PIN and sign in'); btn.disabled = false; $('#npin').focus();
        return;
      }
      if (msg || !data?.token_hash) throw new Error(msg || 'Sign-in failed. Try again.');
      const v = await sb.auth.verifyOtp({ token_hash: data.token_hash, type: 'email' });
      if (v.error) throw v.error;
      localStorage.setItem('restaurant', sel.value);
      localStorage.removeItem('my_phone_pid');
      if ($('#mine').checked) { localStorage.setItem('my_phone', '1'); localStorage.setItem('staff_name', body.name); }
      else { localStorage.setItem('my_phone', '0'); localStorage.removeItem('staff_name'); }
      me = null; go('#/');
    } catch (err) {
      const m = plainError(err);
      if (!$('#npwrap').hidden && !/new PIN|6 digits|easy to guess|not the same/i.test(m)) {
        // The new PIN may already be saved (e.g. the connection dropped after it): start again from a plain sign-in.
        $('#npwrap').hidden = true; $('#npin').required = $('#npin2').required = false; $('#npin').value = ''; $('#npin2').value = '';
        $('#uname').readOnly = false; $('#upin').readOnly = false; $('#upin').value = ''; btn.textContent = trText('Sign in');
        $('#msg').textContent = trText(m) + ' ' + trText('If you already chose a new PIN, sign in with it.');
        $('#upin').focus();
      } else {
        $('#msg').textContent = trText(m);
        if ($('#npwrap').hidden) $('#upin').value = ''; else { $('#npin').value = ''; $('#npin2').value = ''; }
      }
      btn.disabled = false;
    }
  };
}


const passkeysOn = () => typeof sb.auth.signInWithPasskey === 'function';

async function showManagerLogin(note = '', params = null) {
  const code = params?.get('r') || 'group';
  let r = null;
  try { r = await doorRestaurant(code); } catch (e) { console.error(e); }
  if (!r) { sessionStorage.setItem('door_pick', '1'); go('#/'); return; }
  door3(r, `<p class="ey">${r.code === 'group' ? 'Lafayette Group sign-in' : 'Manager sign-in'}</p>
    ${note ? `<div class="ok">${note}</div>` : ''}
    <form id="f-pw">
      <label for="em">Email</label><input id="em" type="email" autocomplete="username" required value="${esc(localStorage.getItem('mgr_email') || '')}">
      <label for="pw">Password</label><input id="pw" type="password" autocomplete="current-password" required>
      <p class="error" id="msg" role="alert"></p>
      <button class="primary go" type="submit">Sign in</button>
    </form>
    ${passkeysOn() ? '<button id="pk" class="go2">Sign in with a passkey</button>' : ''}
    <p class="hint">Then a code from your authenticator app. First time, or forgot your password? Ask HR for a temporary password.</p>`);
  const where = () => { if (r.code === 'group') sessionStorage.setItem('after_login', '#/g'); else localStorage.setItem('restaurant', r.code); };
  const em = $('#em');
  (em.value ? $('#pw') : em).focus();
  $('#f-pw').onsubmit = async (e) => {
    e.preventDefault();
    const btn = e.target.querySelector('button'); btn.disabled = true; $('#msg').textContent = '';
    const { error } = await sb.auth.signInWithPassword({ email: em.value.trim(), password: $('#pw').value });
    if (error) { $('#msg').textContent = 'Email or password is wrong.'; btn.disabled = false; return; }
    localStorage.setItem('mgr_email', em.value.trim());
    where(); me = null; go('#/');
  };
  if ($('#pk')) $('#pk').onclick = async () => {
    const { error } = await sb.auth.signInWithPasskey();
    if (error) { $('#msg').textContent = 'No passkey sign-in: ' + error.message; return; }
    where(); me = null; go('#/');
  };
}


// ------------------------------------------------------------------ privacy notice and my data
// Same text as the app's privacy page (wording 2), without the employer's name: that is filled in after sign-in.
function privacyCo(n, sr) {
  const c = n?.company;
  if (!c?.name) return sr ? 'poslodavac naveden u tvom ugovoru o radu' : 'the employer named in your employment contract';
  return `${esc(c.name)}${c.address ? `, ${esc(c.address)}` : ''}${c.pib ? `, PIB ${esc(c.pib)}` : ''}${c.mb ? `, MB ${esc(c.mb)}` : ''}`;
}
function privacyHtml(n, sr) {
  const co = privacyCo(n, sr), photo = !!n?.clock_photo, where = n?.restaurant ? esc(n.restaurant) : '';
  if (sr) return `<p><b>Rukovalac.</b> ${co}${where ? ` (restoran ${where})` : ''}. Za sva pitanja o svojim podacima obrati se HR-u grupe.</p>
  <p><b>Koje podatke obrađujemo.</b> Ime i prezime, datum rođenja, kontakt podatke, ugovor o radu, radno mesto, zaradu, dodatke, akontacije i zajmove, raspored, odrađene sate i prijave na posao (vreme i samo udaljenost od restorana, nikada gde se nalazite)${photo ? ', fotografiju pri prijavi na posao' : ''}, profilnu fotografiju ako je dodaš, odmore i odsustva sa rešenjima, obračune zarade, provere pri zaposlenju i odlasku, kopije lične karte ili pasoša, radne dozvole i bankovnog računa, CV i sertifikate, ankete zaposlenih (anonimno, bez imena i vremena), tvoj PIN (samo šifrovan) i evidenciju ko je i kada otvorio tvoja dokumenta.</p>
  <p><b>Podaci o zdravlju.</b> Bolovanje i doznake, povrede na radu, porodiljsko odsustvo i datum rođenja deteta, sanitarna knjižica i, za mlađe od 18 godina, lekarsko uverenje i saglasnost roditelja. Obrađujemo ih samo kada to zahteva zakon o radu, zdravstvenom osiguranju i bezbednosti na radu (član 17. Zakona o zaštiti podataka o ličnosti). Vide ih samo tvoji menadžeri, u meri potrebnoj za raspored, i HR; vlasnici vide samo dane odsustva, bez dokumenata i zdravstvenih detalja. Obaveštenja o bolovanju i porodiljskom ne navode razlog.</p>
  <p><b>Pravni osnov.</b> Izvršenje ugovora o radu; zakonske obaveze (Zakon o radu, poreski propisi, propisi o evidencijama); legitimni interes za bezbednost sistema i evidenciju pristupa${photo ? ' i za fotografiju pri prijavi, kao dokaz da se prijavila prava osoba' : ''}; tvoj pristanak za prijem obračuna zarade u aplikaciji, koji možeš povući u svakom trenutku (tada ih dobijaš na papiru).</p>
  <p><b>Ko vidi podatke.</b> Ti vidiš svoje podatke. Menadžeri vide zaposlene u svom restoranu. Zaradu vide generalni menadžer, HR, vlasnici i izvršni direktor grupe. Kolege vide raspored smena, tvoje ime, odeljenje i radno mesto. Dokumente i platne listiće vide samo HR i ti. Menadžeri drugih restorana grupe mogu videti tvoje ime i radno mesto kada traže ispomoć.</p>
  <p><b>Primaoci.</b> Knjigovodstvena agencija ili obračunska služba koja obračunava zarade, spoljni savetnik za ljudske resurse i državni organi kada to zakon zahteva. Obrađivači u naše ime: Supabase (baza podataka i fajlovi, u EU, Frankfurt), Cloudflare (dostavljanje aplikacije), Google Fonts (slova).</p>
  <p><b>Koliko dugo.</b> Obračuni zarade i platni listići: trajno, kako nalaže Zakon o računovodstvu. Ugovori, rešenja i evidencije o zaposlenima: trajno, kako nalaže Zakon o evidencijama u oblasti rada. Sati i prijave na posao: 5 godina. Evidencija izmena (zarada, sati, raspored, PIN): 5 godina. Kontakt podaci, fotografije i kopije ličnih dokumenata: 1 godinu posle odlaska. Fotografije pri prijavi: 90 dana. Posle 10 godina tvoje ime se uklanja iz svega osim dokumenata koji se čuvaju trajno.</p>
  <p><b>Tvoja prava.</b> Pristup i preuzimanje podataka (dugme ispod), ispravka, brisanje, ograničenje obrade, prigovor, prenosivost, povlačenje pristanka bez uticaja na raniju obradu, i pritužba Povereniku za informacije od javnog značaja i zaštitu podataka o ličnosti (www.poverenik.rs). Za ostvarivanje prava obrati se HR-u.</p>`;
  return `<p><b>Controller.</b> ${co}${where ? ` (restaurant ${where})` : ''}. For any question about your data, ask the group's HR.</p>
  <p><b>What we process.</b> Your name, date of birth, contact details, employment contract, job, pay, allowances, advances and loans, rota, hours worked and clock-ins (the time and only the distance from the restaurant, never where you are)${photo ? ', a photo at clock-in' : ''}, a profile photo if you add one, leave and absences with their decisions, payslips, starter and leaver checks, copies of your ID card or passport, work permit and bank account, CV and certificates, staff surveys (anonymous, with no name or time), your PIN (stored only encrypted) and a log of who opened your documents and when.</p>
  <p><b>Health data.</b> Sick leave and doctor's notes, injuries at work, maternity leave and the child's date of birth, the health certificate and, for under-18s, the medical fitness certificate and parent's consent. We process them only where labour, health insurance and safety law require it (Article 17 of the Personal Data Protection Act). Only your managers, as far as the rota needs, and HR see them; the owners see only the days of absence, with no documents or health details. Notifications about sick and maternity leave do not say why.</p>
  <p><b>Legal basis.</b> The employment contract; legal duties (Labour Law, tax rules, record-keeping rules); legitimate interest for system security and the access log${photo ? ' and for the clock-in photo, as proof that the right person clocked in' : ''}; your consent to receive payslips in the app, which you can withdraw at any time (you then get them on paper).</p>
  <p><b>Who sees it.</b> You see your own record. Managers see the people in their restaurant. Pay is seen by the GM, HR, the owners and the group CEO. Colleagues see the rota, your name, department and job title. Documents and payslips are seen only by HR and you. Managers of the group's other restaurants can see your name and job when they look for cover.</p>
  <p><b>Recipients.</b> The accounting firm or payroll provider that calculates pay, an external HR adviser, and public authorities where the law requires it. Processors on our behalf: Supabase (database and files, in the EU, Frankfurt), Cloudflare (delivers the app), Google Fonts (fonts).</p>
  <p><b>How long.</b> Payroll and payslips: permanently, as the Accounting Act requires. Contracts, decisions and employment records: permanently, as the Act on Records in the Field of Labour requires. Hours and clock-ins: 5 years. The log of changes (pay, hours, rota, PIN): 5 years. Contact details, photos and ID copies: 1 year after you leave. Clock-in photos: 90 days. After 10 years your name is removed from everything except the records kept permanently.</p>
  <p><b>Your rights.</b> Access and download your data (button below), correction, erasure, restriction, objection, portability, withdrawing consent without affecting what was done before, and a complaint to the Commissioner for Information of Public Importance and Personal Data Protection (www.poverenik.rs). Ask HR to use any of them.</p>`;
}
function showPrivacy() {
  const sr = (localStorage.getItem('lang') || 'sr') === 'sr';
  view.className = 'narrowpage';
  view.innerHTML = `<p class="eyebrow"><a href="#/">${sr ? 'Prijava' : 'Sign in'}</a></p><h1>${sr ? 'Tvoji podaci' : 'Your data'}</h1><div lang="${sr ? 'sr' : 'en'}" data-raw>${privacyHtml(null, sr).replace(/ \((dugme ispod|button below)\)/, '')}</div>`;
}

// ------------------------------------------------------------------ the app itself, for signed-in people
// The sign-in travels to our own server as a short-lived cookie (same site only, never to anyone else),
// so the server can check it before handing out app.js. It follows every token refresh.
const COOKIE = 'lg_at';
function keepCookie(session) {
  const tok = session?.access_token;
  if (!tok) { document.cookie = `${COOKIE}=; Path=/; Max-Age=0; Secure; SameSite=Strict`; return; }
  const left = Math.max(60, Math.min(86400, (session.expires_at || 0) - Math.floor(Date.now() / 1000)));
  document.cookie = `${COOKIE}=${tok}; Path=/; Max-Age=${left}; Secure; SameSite=Strict`;
}
let appLoading = null, tries = 0;
function openApp() {
  if (appLoading) return appLoading;
  window.removeEventListener('hashchange', draw);
  // A module that failed once stays failed in this page: a second try asks for a fresh address.
  appLoading = import(tries++ ? `./app.js?try=${tries}` : './app.js').catch(async (e) => {
    console.error(e);
    let status = 0;
    try { status = (await fetch('/app.js', { method: 'HEAD', cache: 'no-store' })).status; } catch (_) { /* offline */ }
    // Refused by our server: sign out only when Supabase also says the sign-in has ended (a fault on our side never signs anyone out).
    let ended = false;
    if (status === 401 || status === 403) { try { const u = await sb.auth.getUser(); ended = u.error ? [400, 401, 403].includes(u.error.status) : !u.data?.user; } catch (_) { ended = false; } }
    if (ended) {
      // The sign-in has ended or was withdrawn: back to the door.
      await sb.auth.signOut({ scope: 'local' }).catch(() => {});
      keepCookie(null);
      appLoading = null;
      window.addEventListener('hashchange', draw);
      draw();
    } else { appLoading = null; noConnection(); }
  });
  return appLoading;
}

// Weak signal with a saved sign-in: wait at most 5 s, then open the app, which shows the saved shifts (board r4).
let saved0 = false;
try { saved0 = Object.keys(localStorage).some((k) => /^sb-.+-auth-token$/.test(k) && !!localStorage.getItem(k)); } catch (_) { /* storage blocked */ }
const got = sb.auth.getSession();
const first = saved0 ? await Promise.race([got, new Promise((ok) => setTimeout(() => ok(null), 5000))]) : await got;
if (!first) window.__slowNet = true;
const session = first?.data?.session || null;
if (first) keepCookie(session);
sb.auth.onAuthStateChange((event, s) => {
  if (event === 'SIGNED_OUT') { keepCookie(null); return; }
  if (s) keepCookie(s);
  if (event === 'SIGNED_IN' && s && !appLoading) openApp();
});
// No session but the saved sign-in is still on the phone: the token refresh failed for lack of signal (an ended
// sign-in is removed by Supabase). Open the app so it can show the saved shifts (fresh board L).
const savedSignIn = () => { try { return Object.keys(localStorage).some((k) => /^sb-.+-auth-token$/.test(k) && !!localStorage.getItem(k)); } catch (_) { return false; } };
// once a minute at most, so a sign-in that ended for another reason can never loop
const savedTried = Date.now() - Number(sessionStorage.getItem('saved_try') || 0) < 60000;
if (session || !first) openApp();
else if (savedSignIn() && !savedTried) { sessionStorage.setItem('saved_try', String(Date.now())); openApp(); }
else { window.addEventListener('hashchange', draw); draw(); }
