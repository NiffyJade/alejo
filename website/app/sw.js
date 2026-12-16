/* Alejo dashboard: shows push notifications and opens the right page when one is tapped. It caches nothing. */
self.addEventListener('install', () => self.skipWaiting());
self.addEventListener('activate', (e) => e.waitUntil(self.clients.claim()));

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
    // no tab open: the sign-in is per tab, so ask for it first and go on to the page afterwards
    await self.clients.openWindow('/app/login.html?next=' + encodeURIComponent(url));
  })());
});
