const CACHE = "mymusic-v19";
const ASSETS = [
  "./", "./index.html", "./manifest.webmanifest", "./icon.svg", "./rescue.html",
  "https://cdnjs.cloudflare.com/ajax/libs/dexie/4.0.8/dexie.min.js",
  "https://cdn.jsdelivr.net/npm/jsmediatags@3.9.7/dist/jsmediatags.min.js",
  "https://cdn.jsdelivr.net/npm/embla-carousel@8.6.0/embla-carousel.umd.js",
  "https://cdnjs.cloudflare.com/ajax/libs/Sortable/1.15.7/Sortable.min.js",
  "https://cdn.jsdelivr.net/npm/fuse.js@7.5.0/dist/fuse.min.js",
  "https://cdn.jsdelivr.net/npm/animejs@4.4.1/dist/bundles/anime.umd.min.js",
  "https://unpkg.com/colorthief@3.5.0/dist/umd/color-thief.global.js",
  "https://cdnjs.cloudflare.com/ajax/libs/jszip/3.10.1/jszip.min.js"
];
self.addEventListener("install", e => {
  e.waitUntil(caches.open(CACHE)
    .then(c => Promise.allSettled(ASSETS.map(u => c.add(u))))
    .then(() => self.skipWaiting()));
});
self.addEventListener("activate", e => {
  e.waitUntil(caches.keys()
    .then(keys => Promise.all(keys.filter(k => k !== CACHE).map(k => caches.delete(k))))
    .then(() => self.clients.claim()));
});
self.addEventListener("fetch", e => {
  if (e.request.method !== "GET") return;
  // PCサーバー等の外部取得（曲ファイル）はキャッシュしない（容量の二重消費防止）
  const url = new URL(e.request.url);
  if (url.origin !== self.location.origin && !ASSETS.includes(e.request.url)) return;
  e.respondWith(
    caches.match(e.request).then(hit => hit || fetch(e.request).then(res => {
      const copy = res.clone();
      caches.open(CACHE).then(c => c.put(e.request, copy)).catch(() => {});
      return res;
    }).catch(() => caches.match("./index.html")))
  );
});
