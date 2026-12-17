// 오프라인용 서비스 워커: 앱 파일을 기기에 저장해 두고, 인터넷이 없을 때 저장본으로 실행합니다.
// 앱을 고친 뒤 다시 올릴 때는 아래 버전 숫자를 하나 올려 주세요.
const CACHE = 'interval-timer-v1';
const FILES = ['./', './index.html', './manifest.webmanifest', './icon-180.png', './icon-192.png', './icon-512.png'];

self.addEventListener('install', e => {
  e.waitUntil(caches.open(CACHE).then(c => c.addAll(FILES)).then(() => self.skipWaiting()));
});

self.addEventListener('activate', e => {
  e.waitUntil(
    caches.keys()
      .then(keys => Promise.all(keys.filter(k => k !== CACHE).map(k => caches.delete(k))))
      .then(() => self.clients.claim())
  );
});

// 저장본으로 바로 열고(인터넷이 느려도 기다리지 않음), 인터넷이 되면 뒤에서 새 버전을 받아 둡니다.
self.addEventListener('fetch', e => {
  if (e.request.method !== 'GET' || new URL(e.request.url).origin !== location.origin) return;
  e.respondWith(
    caches.open(CACHE).then(async c => {
      const hit = await c.match(e.request, { ignoreSearch: true });
      const net = fetch(e.request)
        .then(res => { if (res.ok) c.put(e.request, res.clone()); return res; })
        .catch(() => null);
      if (hit) { e.waitUntil(net); return hit; }
      return (await net) || (await c.match('./index.html')) || Response.error();
    })
  );
});
