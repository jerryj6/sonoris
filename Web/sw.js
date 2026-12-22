const CACHE='sonoris-shell-v2';
const PUBLIC=['/sw.js','/icon-192.png','/icon-512.png','/icon-maskable-512.png','/manifest.webmanifest','/apple-touch-icon.png','/favicon.png','/favicon.ico'];

self.addEventListener('install',e=>{
  e.waitUntil(caches.open(CACHE).then(c=>c.addAll(PUBLIC)).then(()=>self.skipWaiting()));
});
self.addEventListener('activate',e=>{
  e.waitUntil(caches.keys().then(ks=>Promise.all(ks.filter(k=>k!==CACHE).map(k=>caches.delete(k)))).then(()=>self.clients.claim()));
});
self.addEventListener('fetch',e=>{
  const u=new URL(e.request.url);
  if(!PUBLIC.includes(u.pathname))return;
  e.respondWith(caches.match(e.request).then(h=>fetch(e.request).then(r=>{
    if(r.ok){const c=r.clone();caches.open(CACHE).then(cc=>cc.put(e.request,c));}
    return r;
  }).catch(()=>h)));
});
