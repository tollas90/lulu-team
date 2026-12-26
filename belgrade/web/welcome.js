// The welcome pack: a new person fills in their details and photographs their papers from a private link, before they have an
// account. Its own small page: nothing of the app is loaded here. The link's secret stays in the address after # and in memory;
// answers live on the server only. The code is kept for this tab, because a phone may reload the page when the camera opens.
import { SUPABASE_URL, SUPABASE_KEY } from './config.js';

const $ = (id) => document.getElementById(id), view = $('view');
const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
const token = /^#[0-9a-f]{64}$/.test(location.hash) ? location.hash.slice(1) : '';
const mem = { get: (k) => { try { return sessionStorage.getItem(k) || ''; } catch { return ''; } }, set: (k, v) => { try { if (v) sessionStorage.setItem(k, v); else sessionStorage.removeItem(k); } catch { /* private window */ } } };
let code = mem.get('w-code'), sr = mem.get('w-lang') ? mem.get('w-lang') === 'sr' : !/^en/i.test(navigator.language || ''), W = null, step = Number(mem.get('w-step')) || 0, A = {}, busy = false;

const T = {
  code: ['Upišite kod', 'Enter your code'], codehow: ['Kod od 4 cifre dobili ste u posebnoj poruci.', 'You got the 4-digit code in a separate message.'], open: ['Otvori', 'Open'],
  wrong: ['Kod nije tačan. Proverite poruku.', 'The code is not right. Check the message.'], locked: ['Previše pokušaja. Pokušajte ponovo za 15 minuta.', 'Too many tries. Try again in 15 minutes.'],
  gone: ['Ovaj link više ne važi', 'This link no longer works'], gonehow: ['Zamolite HR da vam pošalje novi link.', 'Ask HR to send you a new link.'],
  net: ['Nema veze. Pokušajte ponovo.', 'No connection. Try again.'],
  hi: ['Dobro došli, {n}!', 'Welcome, {n}!'], in: ['{r}, {j}. Vaš prvi dan je {d}.', '{r}, {j}. Your first day is {d}.'], need: ['Treba nam oko 10 minuta. Možete stati i nastaviti kasnije sa istim linkom.', 'This takes about 10 minutes. You can stop and continue later with the same link.'],
  have: ['Pripremite: {x} i broj računa.', 'Have ready: {x} and your bank account number.'], start: ['Počnite', 'Start'], next: ['Dalje', 'Next'], back: ['Nazad', 'Back'],
  s1: ['O vama', 'About you'], s2: ['Hitan slučaj, plata i uniforma', 'Emergency, pay and uniform'], s3: ['Vaši papiri', 'Your papers'], s4: ['Provera', 'Check'],
  full_name: ['Ime i prezime, kao u dokumentu', 'Full name, as in your document'], date_of_birth: ['Datum rođenja (dan.mesec.godina)', 'Date of birth (day.month.year)'], id_number: ['JMBG (13 cifara)', 'Personal ID number, JMBG (13 digits)'], pass_number: ['Broj pasoša', 'Passport number'],
  address: ['Adresa stanovanja', 'Home address'], emergency_name: ['Koga da pozovemo u hitnom slučaju', 'Who do we call in an emergency'], emergency_phone: ['Telefon te osobe', 'Their phone number'], bank_account: ['Broj računa za platu', 'Bank account for your salary'],
  shirt: ['Veličina majice', 'Shirt size'], shoe: ['Broj cipela', 'Shoe size'],
  how: ['Slikajte svaki papir na ravnoj podlozi. Sve četiri ivice treba da se vide.', 'Photograph each paper on a flat surface. All four edges should show.'],
  photo: ['Slikaj', 'Photo'], change: ['Promeni', 'Change'], up: ['Šalje se…', 'Sending…'], saved: ['Sačuvano', 'Saved'], later: ['Možete i kasnije', 'Can also come later'], opt: ['Ako imate', 'If you have one'],
  again: ['HR moli za novu, jasniju sliku', 'HR asks for a new, clearer photo'], ask: ['HR traži ovaj podatak', 'HR asks for this'], fix: ['HR moli da proverite ovaj podatak', 'HR asks you to check this'],
  id_front: ['Lična karta, prednja strana', 'ID card, front'], id_back: ['Lična karta, zadnja strana', 'ID card, back'], passport: ['Pasoš', 'Passport'], permit: ['Dozvola za boravak i rad', 'Residence and work permit'], health: ['Sanitarna knjižica', 'Health certificate'], diploma: ['Diploma', 'Diploma'],
  idcard: ['ličnu kartu', 'ID card'], h2: ['sanitarnu knjižicu', 'health certificate'], p2: ['pasoš', 'passport'], p3: ['dozvolu', 'permit'],
  all: ['Sve je spremno za slanje.', 'Everything is ready to send.'], mis: ['Još nedostaje:', 'Still missing:'], ml: ['Možete poslati i sada, a papire dodati kasnije preko istog linka.', 'You can send it now and add papers later with the same link.'],
  who: ['Ove podatke vidi samo HR Lafayette grupe. Koriste se za ugovor, prijavu i platu. Ako ne počnete da radite, brišemo ih 30 dana posle dogovorenog prvog dana.', 'Only the HR of Lafayette Group sees this. It is used for your contract, registration and salary. If you do not start, we delete it 30 days after the agreed first day.'],
  send: ['Pošalji HR-u', 'Send to HR'], ty: ['Hvala, {n}.', 'Thank you, {n}.'], chk: ['HR proverava podatke i javiće vam se.', 'HR is checking your details and will let you know.'], add: ['Dodajte kad budete imali:', 'Add when you have it:'],
  set: ['Sve je spremno, {n}.', 'You are all set, {n}.'], d1: ['Prvi dan', 'Your first day'], come: ['Dođite u {t}.', 'Come at {t}.'], meet: ['{b} će vas dočekati i biti uz vas prve nedelje.', '{b} will meet you and be with you for the first week.'],
  bring: ['Ponesite originale papira. Ugovor se potpisuje pre prve smene.', 'Bring the original papers. The contract is signed before the first shift.'],
  e_req: ['Popunite ovo polje', 'Fill this in'], e_date: ['Upišite datum ovako: 14.05.1998', 'Write the date like this: 14.05.1998'], e_id: ['JMBG ima 13 cifara. Proverite broj.', 'The number has 13 digits. Check it.'], e_bank: ['Proverite broj računa. Ima 18 cifara, na primer 160-0000000000000-00', 'Check the account number. It has 18 digits, for example 160-0000000000000-00'],
  badfile: ['Ovo nije slika ni PDF. Pokušajte ponovo.', 'This is not a photo or a PDF. Try again.'], big: ['Datoteka je prevelika.', 'The file is too large.'],
};
const first = () => (W?.name || '').split(' ')[0];
const day = (d) => { const [y, m, x] = d.split('-').map(Number); return new Date(y, m - 1, x).toLocaleDateString(sr ? 'sr-Latn-RS' : 'en-GB', { weekday: 'long', day: 'numeric', month: 'long' }); };
const JOBS = { waiter: 'konobar', cook: 'kuvar', bartender: 'šanker', hostess: 'hostesa', host: 'domaćin' };
const t = (k) => T[k][sr ? 0 : 1].replace('{n}', first()).replace('{r}', W?.restaurant || '').replace('{j}', (sr && JOBS[(W?.job || '').toLowerCase()]) || W?.job || '').replace('{d}', W?.first_day ? day(W.first_day) : '').replace('{t}', W?.arrive || '').replace('{b}', W?.buddy || '');
const P1 = ['full_name', 'date_of_birth', 'id_number', 'address'], P2 = ['emergency_name', 'emergency_phone', 'bank_account', 'shirt', 'shoe'];
const nameOf = (k) => t(k === 'id_number' && W.abroad ? 'pass_number' : k).replace(/ \(.*\)$/, '').replace(/, (kao u dokumentu|as in your document)$/, '');

async function call(what, data) {
  const c = new AbortController(), tm = setTimeout(() => c.abort(), what === 'file' ? 90e3 : 20e3);
  try {
    const r = await fetch(`${SUPABASE_URL}/functions/v1/welcome-pack`, { method: 'POST', signal: c.signal, headers: { 'Content-Type': 'application/json', apikey: SUPABASE_KEY }, body: JSON.stringify({ token, code, what, data }) });
    const j = await r.json();
    return j.status ? j : { status: 'error' };
  } catch { return { status: 'error' }; } finally { clearTimeout(tm); }
}
const LIVE = ['sent', 'filled', 'accepted'];
function take(r) { W = r; if (r.status === 'sent') A = { full_name: r.name, ...r.answers, ...A }; }
const dateIn = (v) => { const m = /^\s*(\d{1,2})[.\/\- ]+(\d{1,2})[.\/\- ]+(\d{4})\.?\s*$/.exec(v || ''); if (!m) return ''; const d = new Date(Date.UTC(+m[3], m[2] - 1, +m[1])); return d.getUTCDate() === +m[1] && d.getUTCMonth() === m[2] - 1 ? d.toISOString().slice(0, 10) : ''; };
const dateOut = (v) => (/^\d{4}-\d\d-\d\d$/.test(v || '') ? v.split('-').reverse().join('.') : v || '');
// JMBG: 13 digits with a control digit. A Serbian account: bank (3), number (up to 13), control (2), checked with modulo 97.
const jmbg = (v) => { const d = v.replace(/\D/g, ''); if (d.length !== 13) return ''; const n = [...d].map(Number); let s = 0; for (let i = 0; i < 6; i++) s += (7 - i) * (n[i] + n[i + 6]); const c = 11 - (s % 11); return (c > 9 ? 0 : c) === n[12] ? d : ''; };
function account(v) {
  const p = v.trim().split(/[-\s]+/); let d = v.replace(/\D/g, '');
  if (p.length === 3 && p[0].length === 3 && p[2].length === 2) d = p[0] + p[1].padStart(13, '0') + p[2];
  if (d.length !== 18) return '';
  return 98n - (BigInt(d.slice(0, 16) + '00') % 97n) === BigInt(d.slice(16)) ? `${d.slice(0, 3)}-${d.slice(3, 16)}-${d.slice(16)}` : '';
}

function bar() { const on = W?.status === 'sent' && step > 0; $('bar').hidden = !on; $('bar').firstElementChild.style.width = `${step * 25}%`; }
const head = (k) => `<h1 tabindex="-1">${esc(t(k))}</h1>`;
const field = (k, o = '') => `<label for="f-${k}">${esc(t(k === 'id_number' && W.abroad ? 'pass_number' : k))}<input id="f-${k}" data-k="${k}" value="${esc(k === 'date_of_birth' ? dateOut(A[k]) : A[k])}" autocomplete="off" ${o}>${W.redo?.includes(k) ? `<span class="bad">${esc(t(A[k] ? 'fix' : 'ask'))}</span>` : ''}<span class="bad" id="e-${k}" role="alert" hidden></span></label>`;
const paper = (s) => { const has = W.docs.includes(s), redo = W.redo.includes(s);
  return `<div class="row"><span><b>${esc(t(s))}</b>${redo ? `<small class="bad">${esc(t('again'))}</small>` : has ? `<small class="ok">${esc(t('saved'))}</small>` : `<small>${esc(t(s === 'diploma' ? 'opt' : 'later'))}</small>`}<small class="bad" id="e-${s}" role="alert" hidden></small></span>
    <span class="pick">${esc(t(has && !redo ? 'change' : 'photo'))}<input type="file" accept="image/*,application/pdf" data-slot="${s}" aria-label="${esc(t(s))}"></span></div>`; };

function draw(focus) {
  document.documentElement.lang = sr ? 'sr-Latn' : 'en'; $('lang').textContent = sr ? 'English' : 'Srpski'; $('place').textContent = W?.restaurant || 'Lafayette Group'; bar();
  const logo = W && /bottega|miya/i.test(W.restaurant) ? `<img class="logo" alt="${esc(W.restaurant)}" src="/logos/${/miya/i.test(W.restaurant) ? 'miya' : 'bottega'}.png">` : '';
  if (!token || W?.status === 'gone') view.innerHTML = head('gone') + `<p>${esc(t('gonehow'))}</p>`;
  else if (!W) view.innerHTML = `${head('code')}<p>${esc(t('codehow'))}</p><form id="cf" style="display:grid;gap:14px"><input class="code" id="cd" inputmode="numeric" maxlength="4" autocomplete="one-time-code" aria-label="${esc(t('code'))}"><button class="go">${esc(t('open'))}</button><p class="bad" id="msg" role="alert"></p></form>`;
  else if (W.status === 'accepted') view.innerHTML = `${logo}${head('set')}<div class="list">${[`<b>${esc(t('d1'))}</b><br>${esc(day(W.first_day))}`, esc(t('come')), W.buddy ? esc(t('meet')) : '', esc(t('bring'))].filter(Boolean).map((x) => `<p class="row" style="min-height:0;display:block">${x}</p>`).join('')}</div>`;
  else if (W.status === 'filled') { const left = W.slots.filter((s) => !W.docs.includes(s));
    view.innerHTML = `${logo}${head('ty')}<p>${esc(t('chk'))}</p>${left.length ? `<p><b>${esc(t('add'))}</b></p><div class="list">${left.map(paper).join('')}</div>` : ''}`; } else {
    const miss = W.missing.filter((k) => k !== 'diploma' || W.redo.includes(k)).map(nameOf);
    view.innerHTML = [
      () => `${logo}${head('hi')}<p>${esc(t('in'))}</p><p>${esc(t('need'))}</p><p class="note">${esc(t('have').replace('{x}', (W.abroad ? ['p2', 'p3', 'h2'] : ['idcard', 'h2']).map((k) => t(k)).join(', ')))}</p>`,
      () => head('s1') + field('full_name', 'maxlength="80" autocapitalize="words"') + field('date_of_birth', 'inputmode="decimal" maxlength="11" placeholder="14.05.1998"') + field('id_number', W.abroad ? 'maxlength="20"' : 'inputmode="numeric" maxlength="16"') + field('address', 'maxlength="160"'),
      () => head('s2') + field('emergency_name', 'maxlength="80" autocapitalize="words"') + field('emergency_phone', 'type="tel" maxlength="30"') + field('bank_account', 'maxlength="40" inputmode="text"') + `<div class="two">${field('shirt', 'maxlength="10" placeholder="M"')}${field('shoe', 'maxlength="10" inputmode="decimal" placeholder="42"')}</div>`,
      () => `${head('s3')}<p class="muted">${esc(t('how'))}</p><div class="list">${W.slots.map(paper).join('')}</div>`,
      () => `${head('s4')}${miss.length ? `<p><b>${esc(t('mis'))}</b> ${esc(miss.join(', '))}</p><p>${esc(t('ml'))}</p>` : `<p class="ok">${esc(t('all'))}</p>`}<p class="note">${esc(t('who'))}</p>`,
    ][step]() + `<p class="bad" id="msg" role="alert"></p><div class="btns">${step ? `<button type="button" id="back">${esc(t('back'))}</button>` : ''}<button type="button" class="go" id="next">${esc(t(step === 0 ? 'start' : step === 4 ? 'send' : 'next'))}</button></div>`;
  }
  wire(); if (focus) { scrollTo(0, 0); view.querySelector('h1')?.focus({ preventScroll: true }); }
}
const go = (n) => { step = n; mem.set('w-step', String(n)); draw(true); };
const problem = (r) => { if (['gone', 'wrong', 'locked'].includes(r.status)) { W = r.status === 'gone' ? r : null; code = ''; mem.set('w-code', ''); draw(); if (r.status !== 'gone') $('msg').textContent = t(r.status); } else if ($('msg')) $('msg').textContent = t('net'); };
function keep() { view.querySelectorAll('[data-k]').forEach((i) => { A[i.dataset.k] = i.dataset.k === 'date_of_birth' ? dateIn(i.value) || i.value.trim() : i.value.trim(); }); }
// Only what is written wrong stops the person; something left empty can come later, except who they are.
function errors() {
  let bad = null;
  view.querySelectorAll('[data-k]').forEach((i) => { const k = i.dataset.k, v = i.value.trim(); let e = '';
    if (!v && P1.includes(k)) e = 'e_req';
    else if (v && k === 'date_of_birth' && !dateIn(v)) e = 'e_date';
    else if (v && k === 'id_number' && !W.abroad) { if (jmbg(v)) A[k] = jmbg(v); else e = 'e_id'; }
    else if (v && k === 'bank_account') { if (account(v)) A[k] = account(v); else if (!/^[A-Z]{2}\d{2}/i.test(v)) e = 'e_bank'; }
    i.classList.toggle('no', !!e); $(`e-${k}`).hidden = !e; $(`e-${k}`).textContent = e ? t(e) : ''; if (e && !bad) bad = i; });
  bad?.focus(); return !!bad;
}
async function next() {
  if (busy) return; keep();
  if (step === 0) return go(1);
  if (step < 3 && errors()) return;
  const b = $('next'); busy = true; b.disabled = true;
  try {
    if (step < 3) {
      const r = await call('save', Object.fromEntries((step === 1 ? P1 : P2).map((k) => [k, A[k] || ''])));
      if (r.status === 'bad') { const e = $('e-date_of_birth'); if (e) { e.hidden = false; e.textContent = t('e_date'); } return; }
      if (!LIVE.includes(r.status)) return problem(r);
      take(r); busy = false; if (r.status !== 'sent') { mem.set('w-step', ''); step = 0; draw(true); return; } go(step + 1);
    } else if (step === 3) { busy = false; go(4); } else {
      const r = await call('send');
      if (r.status === 'bad') { busy = false; go(1); errors(); return; }
      if (!LIVE.includes(r.status)) return problem(r);
      W = r; A = {}; mem.set('w-step', ''); step = 0; draw(true);
    }
  } finally { busy = false; if ($('next')) $('next').disabled = false; }
}
async function shrink(file) {
  const bmp = await createImageBitmap(file, { imageOrientation: 'from-image' }), k = Math.min(1, 2000 / Math.max(bmp.width, bmp.height)), c = document.createElement('canvas');
  c.width = Math.round(bmp.width * k); c.height = Math.round(bmp.height * k); const x = c.getContext('2d'); x.fillStyle = '#fff'; x.fillRect(0, 0, c.width, c.height); x.drawImage(bmp, 0, 0, c.width, c.height); bmp.close?.();
  return new Promise((ok, no) => c.toBlob((b) => (b ? ok(b) : no(new Error('photo'))), 'image/jpeg', 0.85));
}
const b64 = (blob) => new Promise((ok, no) => { const r = new FileReader(); r.onload = () => ok(String(r.result).split(',')[1]); r.onerror = no; r.readAsDataURL(blob); });
async function photo(i) {
  const f = i.files[0], s = i.dataset.slot, e = $(`e-${s}`); if (!f || busy) return;
  busy = true; e.hidden = true; const p = i.parentElement; p.firstChild.textContent = t('up'); if ($('next')) $('next').disabled = true;
  let r;
  try { const pdf = f.type === 'application/pdf' || /\.pdf$/i.test(f.name), blob = pdf ? f : await shrink(f); r = blob.size > 6e6 ? { status: 'big' } : await call('file', { slot: s, b64: await b64(blob) }); } catch { r = { status: 'badfile' }; }
  busy = false;
  if (LIVE.includes(r.status)) { take(r); draw(); return; }
  if (['gone', 'wrong', 'locked'].includes(r.status)) return problem(r);
  draw(); const n = $(`e-${s}`); n.hidden = false; n.textContent = t(['badfile', 'big'].includes(r.status) ? r.status : 'net');
}
function wire() {
  if ($('next')) $('next').onclick = next;
  if ($('back')) $('back').onclick = () => { keep(); if (!busy) go(step - 1); };
  view.querySelectorAll('[data-slot]').forEach((i) => { i.onchange = () => photo(i); });
  if ($('cf')) { $('cd').focus(); $('cf').onsubmit = async (e) => { e.preventDefault(); const b = $('cf').querySelector('button'); code = $('cd').value.trim(); if (!/^\d{4}$/.test(code)) { $('msg').textContent = t('wrong'); return; } b.disabled = true; await enter(); if ($('cf')) b.disabled = false; }; }
}
async function enter() {
  const r = await call('open');
  if (!LIVE.includes(r.status)) return problem(r);
  mem.set('w-code', code); take(r); if (r.status !== 'sent') step = 0;
  else if (r.redo?.length) step = r.redo.some((k) => P1.includes(k)) ? 1 : r.redo.some((k) => P2.includes(k)) ? 2 : 3;   // HR asked for something: straight there
  draw(true);
}
$('lang').onclick = () => { if (busy) return; keep(); sr = !sr; mem.set('w-lang', sr ? 'sr' : 'en'); draw(); };
addEventListener('hashchange', () => location.reload());
draw(); if (token && code) enter();
