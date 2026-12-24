const SHELL_CACHE = 'sonoris-shell-v11';
const ART_CACHE = 'sonoris-art-v1';
const PUBLIC = ['/sw.js', '/icon-192.png', '/icon-512.png', '/icon-maskable-512.png', '/manifest.webmanifest', '/apple-touch-icon.png', '/favicon.png', '/favicon.ico'];

self.addEventListener('install', e => {
  e.waitUntil(caches.open(SHELL_CACHE).then(c => c.addAll(['/manifest.webmanifest', '/apple-touch-icon.png', '/favicon.ico'])).then(() => self.skipWaiting()));
});

self.addEventListener('activate', e => {
  e.waitUntil(
    caches.keys().then(ks => Promise.all(ks.filter(k => k !== SHELL_CACHE && k !== ART_CACHE).map(k => caches.delete(k))))
      .then(() => self.clients.claim())
  );
});

self.addEventListener('fetch', e => {
  if (e.request.method !== 'GET') return;
  const u = new URL(e.request.url);
  if (u.origin !== self.location.origin) return;

  // Immutable artwork: cache-first (0 ms repeat load over WAN)
  if (u.pathname === '/art') {
    const key = new Request(`${u.origin}/art?pl=${u.searchParams.get('pl') || ''}&id=${u.searchParams.get('id') || ''}&w=${u.searchParams.get('w') || '300'}`);
    e.respondWith(caches.open(ART_CACHE).then(async c => {
      const hit = await c.match(key);
      if (hit) return hit;
      const res = await fetch(e.request);
      if (res.ok) {
        c.put(key, res.clone());
        c.keys().then(ks => { if (ks.length > 220) ks.slice(0, ks.length - 180).forEach(k => c.delete(k)); });
      }
      return res;
    }));
    return;
  }

  // App shell (/): stale-while-revalidate for instant 0 ms PWA open
  if (u.pathname === '/' || u.pathname === '/index.html') {
    const shellKey = new Request(`${u.origin}/`);
    e.respondWith(caches.open(SHELL_CACHE).then(async c => {
      const hit = await c.match(shellKey);
      const net = fetch(e.request).then(r => { if (r.ok) c.put(shellKey, r.clone()); return r; }).catch(() => hit);
      return hit || net;
    }));
    return;
  }

  if (!PUBLIC.includes(u.pathname)) return;
  e.respondWith(caches.open(SHELL_CACHE).then(async c => {
    const hit = await c.match(e.request);
    const net = fetch(e.request).then(r => { if (r.ok) c.put(e.request, r.clone()); return r; }).catch(() => hit);
    return hit || net;
  }));
});
