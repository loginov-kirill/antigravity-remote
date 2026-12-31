// The cockpit's service worker. It exists for one thing: showing push notifications
// while the page is closed, and bringing the right session up when one is
// tapped. Nothing is cached here; the page always comes from the daemon.

// Mirrors PRODUCT_NAME in @pod/protocol, which this file cannot import.
var PRODUCT_NAME = 'Agentwhistle';

self.addEventListener('install', function () {
  self.skipWaiting();
});

self.addEventListener('activate', function (event) {
  event.waitUntil(self.clients.claim());
});

// Nothing is served from here: the listener exists because a browser counts a
// page as installable only when its service worker handles fetch at all.
self.addEventListener('fetch', function () {});

self.addEventListener('push', function (event) {
  var data = {};
  try {
    data = event.data ? event.data.json() : {};
  } catch (error) {
    data = { title: PRODUCT_NAME, body: event.data ? event.data.text() : '' };
  }
  var title = data.title || PRODUCT_NAME;
  var options = {
    body: data.body || '',
    icon: '/apple-touch-icon.png',
    badge: '/apple-touch-icon.png',
    data: { sessionId: data.sessionId || null },
  };
  // One notification per session: a newer one replaces the older.
  if (data.tag) {
    options.tag = data.tag;
    options.renotify = true;
  }
  event.waitUntil(self.registration.showNotification(title, options));
});

self.addEventListener('notificationclick', function (event) {
  event.notification.close();
  var sessionId = event.notification.data && event.notification.data.sessionId;
  event.waitUntil(
    self.clients.matchAll({ type: 'window', includeUncontrolled: true }).then(function (clients) {
      var client = clients[0];
      if (client) {
        return client.focus().then(function () {
          if (sessionId) client.postMessage({ type: 'pod:select-session', sessionId: sessionId });
        });
      }
      // No window is open. The app keeps its pairing in storage, so a plain address is enough.
      var url = sessionId ? '/?session=' + encodeURIComponent(sessionId) : '/';
      return self.clients.openWindow(url);
    }),
  );
});
