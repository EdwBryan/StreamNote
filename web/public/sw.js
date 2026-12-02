// Recibe los avisos de Web Push y los muestra, aunque la pestaña esté cerrada
self.addEventListener('push', (event) => {
  const data = event.data ? event.data.json() : {};
  event.waitUntil(
    self.registration.showNotification(data.title ?? 'StreamNote', { body: data.body ?? '', data: { link: data.link ?? '/' } }),
  );
});

// Al tocar el aviso, abre la página del aviso
self.addEventListener('notificationclick', (event) => {
  event.notification.close();
  event.waitUntil(clients.openWindow(event.notification.data.link));
});
