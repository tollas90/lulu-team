// Offline shell: pages and the app's own files come from the network first, from the last copy when there is no signal.
// Data (Supabase) is never cached: clock-ins, closes and hours always need the server.
const CACHE = 'team-shell-v9';
const SHELL = ['/', '/index.html', '/app.js', '/i18n.js', '/style.css', '/config.js', '/manifest.json', '/icons/icon-192.png', '/logos/lafayette.png', '/logos/bottega.png', '/logos/miya.png'];
self.addEventListener('install', (e) => { e.waitUntil(caches.open(CACHE).then((c) => c.addAll(SHELL)).then(() => self.skipWaiting())); });
self.addEventListener('activate', (e) => {
  e.waitUntil(caches.keys().then((ks) => Promise.all(ks.filter((k) => k !== CACHE).map((k) => caches.delete(k)))).then(() => self.clients.claim()));
});
self.addEventListener('fetch', (e) => {
  const req = e.request;
  if (req.method !== 'GET') return;
  const url = new URL(req.url);
  const own = url.origin === self.location.origin;
  const lib = url.hostname === 'cdn.jsdelivr.net' || url.hostname === 'fonts.googleapis.com' || url.hostname === 'fonts.gstatic.com';
  if (!own && !lib) return;
  e.respondWith(fetch(req).then((res) => {
    if (res.ok && (own || res.type === 'cors')) { const copy = res.clone(); caches.open(CACHE).then((c) => c.put(req, copy)); }
    return res;
  }).catch(() => caches.match(req, { ignoreSearch: own }).then((hit) => hit || (req.mode === 'navigate' ? caches.match('/index.html') : Response.error()))));
});
