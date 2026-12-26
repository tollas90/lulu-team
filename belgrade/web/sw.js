// Offline shell (board 3, decision 15): the app's own files open at once from the phone's copy and are refreshed in the
// background (stale-while-revalidate), so weak wifi never shows a white screen. A new version of this file brings a fresh copy.
// Data (Supabase) is never cached: clock-ins, closes and hours always need the server.
// app.js is not in the install list: the server gives it only to signed-in people, so it is kept once it has loaded.
const CACHE = 'team-shell-v259';
const SHELL = ['/', '/index.html', '/door.js', '/vendor/supabase-js-2.120.0.js', '/i18n.js', '/privacy.js', '/style.css', '/config.js', '/manifest.json', '/icons/icon-192.png', '/icons/badge-96.png', '/logos/lafayette.png', '/logos/bottega.png', '/logos/miya.png'];
self.addEventListener('install', (e) => { e.waitUntil(caches.open(CACHE).then((c) => c.addAll(SHELL.map((u) => new Request(u, { cache: 'reload' })))).then(() => self.skipWaiting())); });
self.addEventListener('activate', (e) => {
  // R: app.js is not in the install list (sign-in needed), so the last copy kept moves to the new cache before the old
  // caches go: otherwise the first offline open after a release has no app at all.
  e.waitUntil(caches.keys().then(async (ks) => {
    const now = await caches.open(CACHE);
    // Only from v99 on: an app.js of v98 does not run on the pages of this release.
    for (const k of ks.filter((x) => x !== CACHE && !(Number(x.replace('team-shell-v', '')) < 99))) {
      const old = await caches.open(k);
      for (const r of await old.keys()) {
        if (new URL(r.url).pathname === '/app.js' && !(await now.match(r, { ignoreSearch: true }))) { const res = await old.match(r); if (res) await now.put(r, res); }
      }
    }
    await Promise.all(ks.filter((k) => k !== CACHE).map((k) => caches.delete(k)));
  }).then(() => self.clients.claim()));
});
self.addEventListener('fetch', (e) => {
  const req = e.request;
  if (req.method !== 'GET') return;
  const url = new URL(req.url);
  const own = url.origin === self.location.origin;
  const lib = url.hostname === 'fonts.googleapis.com' || url.hostname === 'fonts.gstatic.com';
  if (!own && !lib) return;
  if (own && url.pathname.startsWith('/welcome')) return;   // a new person's private page: never kept on the phone
  const fresh = fetch(req).then((res) => {
    if (res.ok && (own || res.type === 'cors')) { const copy = res.clone(); caches.open(CACHE).then((c) => c.put(req, copy)); }
    return res;
  });
  // Fresh board M: an own file asked with ?v=N (or ?try=N) must be that exact copy, never last release's.
  // Only with no network at all does the last copy kept stand in for it.
  const exact = own && !!url.search && req.mode !== 'navigate';
  // Board r5: the app itself comes from the network first, so a reload after a release runs the new one. After 4 s, or
  // with no network, the copy kept on the phone opens instead (and the fetch still refreshes it).
  if (own && url.pathname === '/app.js') {
    const kept = () => caches.match(req, { ignoreSearch: true });
    e.waitUntil(fresh.catch(() => {}));
    e.respondWith(new Promise((done, fail) => {
      const t = setTimeout(() => kept().then((hit) => { if (hit) done(hit); }), 4000);
      fresh.then((res) => (res.ok ? res : kept().then((hit) => hit || res)), (err) => kept().then((hit) => { if (hit) return hit; throw err; }))
        .then((res) => { clearTimeout(t); done(res); }, (err) => { clearTimeout(t); fail(err); });
    }));
    return;
  }
  e.respondWith(caches.match(req, { ignoreSearch: own && !exact }).then((hit) => {
    if (hit) { e.waitUntil(fresh.catch(() => {})); return hit; }
    return fresh.catch(() => (req.mode === 'navigate' ? caches.match('/index.html')
      : own ? caches.match(req, { ignoreSearch: true }).then((r) => r || Response.error()) : Response.error()));
  }));
});

// Web push: a short message (rota published, shift changed, request decided). Tapping it opens the page it is about.
self.addEventListener('push', (e) => {
  let d = {};
  try { d = e.data ? e.data.json() : {}; } catch (_) { d = { title: 'Lafayette', body: e.data ? e.data.text() : '' }; }
  // One line on the phone per conversation, and it rings and buzzes again for every new message.
  const tag = d.tag || (String(d.url || '').startsWith('#/messages?') ? d.url : undefined);
  e.waitUntil(self.registration.showNotification(d.title || 'Lafayette', {
    body: d.body || '', icon: '/icons/icon-192.png', badge: '/icons/badge-96.png', tag, renotify: !!tag, silent: false, vibrate: [200, 100, 200], data: { url: d.url || '#/' },
  }));
});
self.addEventListener('notificationclick', (e) => {
  e.notification.close();
  const hash = String(e.notification.data?.url || '#/');
  const target = new URL('/' + (hash.startsWith('#/') ? hash : '#/'), self.location.origin).href;
  e.waitUntil(self.clients.matchAll({ type: 'window', includeUncontrolled: true }).then((cs) => {
    const c = cs.find((x) => new URL(x.url).origin === self.location.origin);
    if (c) { c.navigate(target).catch(() => {}); return c.focus(); }
    return self.clients.openWindow(target);
  }));
});
