/* SIMGate service worker — Web Push for incoming calls / test notifications.
 *
 * The device (simgated) sends an aes128gcm-encrypted payload directly to the
 * browser push service (web.push.apple.com for Safari / home-screen web apps);
 * this worker shows it and focuses / opens the console when tapped.
 */
'use strict';

self.addEventListener('install', () => self.skipWaiting());
self.addEventListener('activate', (e) => e.waitUntil(self.clients.claim()));

self.addEventListener('push', (e) => {
  let d = {};
  try { d = e.data ? e.data.json() : {}; } catch (_) {
    d = { title: 'SIMGate', body: e.data ? e.data.text() : '' };
  }
  const title = d.title || 'SIMGate';
  const opts = {
    body: d.body || '',
    tag: d.tag || undefined,
    renotify: !!d.tag,
    icon: 'icon.svg',
    badge: 'icon.svg',
    data: { url: d.url || './', call: d.call || '' },
    requireInteraction: d.type === 'call',
  };
  e.waitUntil(self.registration.showNotification(title, opts));
});

self.addEventListener('notificationclick', (e) => {
  e.notification.close();
  const rel = (e.notification.data && e.notification.data.url) || './';
  const target = new URL(rel, self.registration.scope).href;
  e.waitUntil(
    self.clients.matchAll({ type: 'window', includeUncontrolled: true }).then((list) => {
      for (const c of list) {
        if (c.url.startsWith(self.registration.scope) && 'focus' in c) {
          try { c.postMessage({ type: 'push-click', url: target }); } catch (_) {}
          return c.focus();
        }
      }
      return self.clients.openWindow ? self.clients.openWindow(target) : null;
    })
  );
});
