/* Alejo dashboard: shows push notifications, opens the right page when one is tapped, and says so when there is no internet.
   It caches nothing. */
self.addEventListener('install', () => self.skipWaiting());
self.addEventListener('activate', (e) => e.waitUntil(self.clients.claim()));

// a page that cannot be fetched is answered with this; it reloads by itself when the connection is back
const OFFLINE = '<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">'
  + '<title>No internet · Alejo</title><style>body{margin:0;min-height:100svh;display:grid;place-content:center;justify-items:center;gap:12px;padding:24px;'
  + 'background:#f3f5fa;color:#14172b;font:16px/1.5 system-ui,sans-serif;text-align:center}h1{margin:0;font-size:24px}p{margin:0;max-width:30ch}'
  + 'button{height:44px;padding:0 24px;border:0;border-radius:999px;background:#14172b;color:#fff;font:600 16px system-ui,sans-serif}</style>'
  + '<h1>No internet</h1><p>Alejo needs a connection to show your hotel. This page opens again when you are back online.</p>'
  + '<button onclick="location.reload()">Try again</button><script>addEventListener("online",()=>location.reload())</script></html>';
self.addEventListener('fetch', (e) => {
  if (e.request.mode !== 'navigate') return;                     // only whole pages; data and files are left alone
  e.respondWith(fetch(e.request).catch(() => new Response(OFFLINE, { status: 503, headers: { 'content-type': 'text/html; charset=utf-8' } })));
});

self.addEventListener('push', (e) => {
  let d = {};
  try { d = e.data.json(); } catch (x) { /* an empty push still has to show something */ }
  e.waitUntil(self.registration.showNotification(d.title || 'Alejo', {
    body: d.body || '', tag: d.tag || undefined, renotify: !!d.tag,
    icon: '/app/icon-192.png', data: { url: d.url || '/app/index.html' },
  }));
});

self.addEventListener('notificationclick', (e) => {
  e.notification.close();
  const url = (e.notification.data && e.notification.data.url) || '/app/index.html';
  e.waitUntil((async () => {
    const open = (await self.clients.matchAll({ type: 'window', includeUncontrolled: true }))
      .find((c) => /\/app(\/|$)/.test(new URL(c.url).pathname) && !/\/login(\.html)?$/.test(new URL(c.url).pathname));
    if (open) {                                                  // that tab is signed in: take it to the page
      await open.focus();
      try { await open.navigate(url); } catch (x) { /* focused is enough */ }
      return;
    }
    // no tab open: go by way of the sign-in page, which sends someone still signed in straight on (in a browser the sign-in is per tab)
    await self.clients.openWindow('/app/login.html?next=' + encodeURIComponent(url));
  })());
});
