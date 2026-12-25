// The lock on private messages (v201). Everything here runs on the person's own phone; the server only ever gets locked text.
//
// Each phone makes two key pairs once: one to receive (ECDH P-256) and one to sign (ECDSA P-256). The private halves are made
// non-extractable and stay in this browser's own storage: no code, ours included, can copy them out. The server keeps the public halves.
// A message: a fresh AES-256-GCM key locks the text; that key is wrapped once for every phone of the two people, with a key agreed
// between a throw-away ECDH pair and that phone (HKDF-SHA-256). The sender's phone signs the result, so nobody else can write in
// their name, and the message's id, conversation and sender are bound into the lock, so it cannot be moved somewhere else.
// Not as strong as WhatsApp in one way: keys do not change with every message, so a stolen, unlocked phone opens its old messages too.
const C = crypto.subtle, te = new TextEncoder(), td = new TextDecoder();
const EC = { name: 'ECDH', namedCurve: 'P-256' }, SG = { name: 'ECDSA', namedCurve: 'P-256' }, SGN = { name: 'ECDSA', hash: 'SHA-256' };
export const b64 = (b) => { let s = ''; for (const x of new Uint8Array(b)) s += String.fromCharCode(x); return btoa(s); };
export const un64 = (s) => Uint8Array.from(atob(s), (c) => c.charCodeAt(0));
const head = (m) => te.encode(['lafayette-dm-1', m.id, m.pair, m.by, m.device].join('|'));
const signed = (m) => te.encode(['lafayette-dm-1', m.id, m.pair, m.by, m.device, m.eph, m.iv, m.cipher].join('|'));
async function wrapKey(priv, pub, id, device) {
  const bits = await C.deriveBits({ name: 'ECDH', public: pub }, priv, 256);
  const base = await C.importKey('raw', bits, 'HKDF', false, ['deriveKey']);
  return C.deriveKey({ name: 'HKDF', hash: 'SHA-256', salt: new Uint8Array(32), info: te.encode(`lafayette-dm-1|wrap|${id}|${device}`) }, base, { name: 'AES-GCM', length: 256 }, false, ['encrypt', 'decrypt']);
}
export async function newDevice() {
  const box = await C.generateKey(EC, false, ['deriveBits']), sign = await C.generateKey(SG, false, ['sign', 'verify']);
  return { id: crypto.randomUUID(), boxPriv: box.privateKey, signPriv: sign.privateKey, box: b64(await C.exportKey('spki', box.publicKey)), sign: b64(await C.exportKey('spki', sign.publicKey)) };
}
// m: { id, pair, by }, dev: this phone, to: the phones of both people [{ id, box }]
// files: what lockFile() gave for each photo or file; their keys travel only inside the locked message.
export async function lock(m, text, dev, to, files) {
  const raw = crypto.getRandomValues(new Uint8Array(32)), iv = crypto.getRandomValues(new Uint8Array(12));
  const eph = await C.generateKey(EC, false, ['deriveBits']);
  const out = { id: m.id, pair: m.pair, by: m.by, device: dev.id, eph: b64(await C.exportKey('spki', eph.publicKey)), iv: b64(iv), keys: {} };
  const key = await C.importKey('raw', raw, 'AES-GCM', false, ['encrypt']);
  out.cipher = b64(await C.encrypt({ name: 'AES-GCM', iv, additionalData: head(out) }, key, te.encode(JSON.stringify(files?.length ? { t: text, f: files } : { t: text }))));
  for (const d of to) {
    const w = await wrapKey(eph.privateKey, await C.importKey('spki', un64(d.box), EC, false, []), m.id, d.id), wi = crypto.getRandomValues(new Uint8Array(12));
    out.keys[d.id] = `${b64(wi)}.${b64(await C.encrypt({ name: 'AES-GCM', iv: wi }, w, raw))}`;
  }
  out.sig = b64(await C.sign(SGN, dev.signPriv, signed(out)));
  return out;
}
// Opens a message with any of this browser's keys. Returns { text } or { why: 'other' (locked for another phone) | 'bad' (changed on the way or not from this person) }.
export async function unlock(m, mine, from) {
  if (!from || from.person !== m.by) return { why: 'bad' };
  try {
    const ok = await C.verify(SGN, await C.importKey('spki', un64(from.sign), SG, false, ['verify']), un64(m.sig), signed(m));
    if (!ok) return { why: 'bad' };
    const dev = mine.find((d) => m.keys?.[d.id]); if (!dev) return { why: 'other' };
    const [wi, wk] = m.keys[dev.id].split('.');
    const w = await wrapKey(dev.boxPriv, await C.importKey('spki', un64(m.eph), EC, false, []), m.id, dev.id);
    const raw = await C.decrypt({ name: 'AES-GCM', iv: un64(wi) }, w, un64(wk));
    const key = await C.importKey('raw', raw, 'AES-GCM', false, ['decrypt']);
    const o = JSON.parse(td.decode(await C.decrypt({ name: 'AES-GCM', iv: un64(m.iv), additionalData: head(m) }, key, un64(m.cipher))));
    return { text: String(o.t), files: Array.isArray(o.f) ? o.f.filter((f) => typeof f?.p === 'string' && f.p.startsWith(m.by + '/')).slice(0, 6) : [] };
  } catch (e) { return { why: 'bad' }; }
}
// A photo or file: locked with a key of its own, bound to its place on the server. The server gets only the locked bytes.
const place = (path) => te.encode('lafayette-dm-file-1|' + path);
export async function lockFile(bytes, path) {
  const raw = crypto.getRandomValues(new Uint8Array(32)), iv = crypto.getRandomValues(new Uint8Array(12));
  const key = await C.importKey('raw', raw, 'AES-GCM', false, ['encrypt']);
  return { k: b64(raw), i: b64(iv), bytes: await C.encrypt({ name: 'AES-GCM', iv, additionalData: place(path) }, key, bytes) };
}
export async function openFile(bytes, f) {
  const key = await C.importKey('raw', un64(f.k), 'AES-GCM', false, ['decrypt']);
  return C.decrypt({ name: 'AES-GCM', iv: un64(f.i), additionalData: place(f.p) }, key, bytes);
}
export const print = async (d) => b64(await C.digest('SHA-256', te.encode(`${d.box}|${d.sign}`)));
// The same 30 digits on both phones when nobody stands in between. Read them out to each other, in person or on a call.
export async function safetyCode(devs) {
  const l = devs.map((d) => `${d.person}|${d.box}|${d.sign}`).sort().join('\n');
  const h = new Uint8Array(await C.digest('SHA-512', te.encode('lafayette-dm-code-1\n' + l)));
  return Array.from({ length: 6 }, (_, i) => String(((h[i * 5] * 2 ** 32) + (h[i * 5 + 1] * 2 ** 24) + (h[i * 5 + 2] * 2 ** 16) + (h[i * 5 + 3] * 2 ** 8) + h[i * 5 + 4]) % 100000).padStart(5, '0')).join(' ');
}
// This browser's own small store: the keys of this phone, and the phones of others seen so far.
const db = () => new Promise((ok, no) => { const r = indexedDB.open('lafayette-dm', 1); r.onupgradeneeded = () => r.result.createObjectStore('k'); r.onsuccess = () => ok(r.result); r.onerror = () => no(r.error); r.onblocked = () => no(new Error('blocked')); });
const run = async (mode, f) => { const d = await db(); try { return await new Promise((ok, no) => { const t = d.transaction('k', mode), r = f(t.objectStore('k')); t.oncomplete = () => ok(r.result); t.onerror = t.onabort = () => no(t.error); }); } finally { d.close(); } };
export const load = (k) => run('readonly', (s) => s.get(k));
export const save = (k, v) => run('readwrite', (s) => s.put(v, k));
