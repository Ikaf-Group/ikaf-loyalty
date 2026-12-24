// network first: balances must always be live. The cache only lets the app open offline.
const C = 'loyalty-v24';
self.addEventListener('install', e => { self.skipWaiting(); });
self.addEventListener('activate', e => {
  e.waitUntil(caches.keys().then(ks => Promise.all(ks.filter(k => k !== C).map(k => caches.delete(k)))).then(() => self.clients.claim()));
});
self.addEventListener('fetch', e => {
  const u = new URL(e.request.url);
  if (e.request.method !== 'GET' || u.origin !== location.origin) return;   // never touch API calls
  e.respondWith(fetch(e.request, { cache: 'no-cache' }).then(r => {
    if (r.ok) { const cl = r.clone(); caches.open(C).then(c => c.put(e.request, cl)); }
    return r;
  }).catch(() => caches.match(e.request)));
});

// ---------- offers as push notifications ----------
const prefLang = () => caches.open('prefs').then(c => c.match('/lang')).then(r => r ? r.text() : 'ar').catch(() => 'ar');
self.addEventListener('push', e => {
  let d = {};
  try { d = e.data ? e.data.json() : {}; } catch (_) { d = { ar: { title: 'ادلاست', body: e.data ? e.data.text() : '' } }; }
  e.waitUntil(prefLang().then(lang => {
    const m = (lang === 'en' ? d.en : d.ar) || d.ar || d.en || { title: 'ADDLAST', body: '' };
    return self.registration.showNotification(m.title || 'ADDLAST', {
      body: m.body || '', tag: d.tag || 'offer', image: d.image || undefined,
      icon: 'icons/icon-192.png', badge: 'icons/icon-192.png', dir: lang === 'en' ? 'ltr' : 'rtl', lang,
      data: { url: d.url || './?view=offers' }
    });
  }));
});
self.addEventListener('notificationclick', e => {
  e.notification.close();
  const url = (e.notification.data && e.notification.data.url) || './?view=offers';
  e.waitUntil(self.clients.matchAll({ type: 'window', includeUncontrolled: true }).then(list => {
    for (const w of list) { if ('focus' in w) { w.navigate(url).catch(() => {}); return w.focus(); } }
    return self.clients.openWindow(url);
  }));
});
