// Copy protection, step 1 (Belgrade back office on Cloudflare Pages).
// The app's own code (app.js) goes only to signed-in people. Everyone else gets the sign-in page (door.js) and nothing more.
// The page sends its Supabase sign-in as the lg_at cookie (same site only); we ask Supabase whether it is still good.
// _routes.json sends only /app.js here, so every other file is served as before, with no extra work.
// The publishable key is public by design; access to data is still decided by the database's rules.
const SUPABASE_URL = 'https://ojdgaybgykunyxogmqoj.supabase.co';
const SUPABASE_KEY = 'sb_publishable_c1k0Lp460AfQok_JM9xDiA_LeLphrQZ';
const PROTECTED = new Set(['/app.js']);

function cookie(req, name) {
  const raw = req.headers.get('Cookie') || '';
  for (const part of raw.split(';')) {
    const i = part.indexOf('=');
    if (i > 0 && part.slice(0, i).trim() === name) return part.slice(i + 1).trim();
  }
  return '';
}
async function sha256(s) {
  const d = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(s));
  return [...new Uint8Array(d)].map((b) => b.toString(16).padStart(2, '0')).join('');
}
// A sign-in Supabase accepted is remembered for 5 minutes (by its fingerprint, never the token itself).
async function signedIn(token, ctx) {
  if (!/^[\w-]+\.[\w-]+\.[\w-]+$/.test(token) || token.length > 4096) return false;
  const key = new Request('https://auth-check.invalid/' + (await sha256(token)));
  const cache = caches.default;
  if (await cache.match(key)) return true;
  let ok = false;
  try {
    const r = await fetch(SUPABASE_URL + '/auth/v1/user', { headers: { apikey: SUPABASE_KEY, Authorization: 'Bearer ' + token } });
    ok = r.ok;
  } catch (_) { ok = false; }
  if (ok) ctx.waitUntil(cache.put(key, new Response('1', { headers: { 'Cache-Control': 'max-age=300' } })));
  return ok;
}
const deny = () => new Response('// Sign in first.\n', {
  status: 401,
  headers: { 'Content-Type': 'text/javascript; charset=utf-8', 'Cache-Control': 'no-store', 'X-Robots-Tag': 'noindex' },
});

export async function onRequest(ctx) {
  const url = new URL(ctx.request.url);
  if (!PROTECTED.has(url.pathname)) return ctx.next();
  if (!(await signedIn(cookie(ctx.request, 'lg_at'), ctx))) return deny();
  const res = await ctx.next();
  const out = new Response(res.body, res);
  out.headers.set('Cache-Control', 'private, no-cache');
  out.headers.append('Vary', 'Cookie');
  return out;
}
