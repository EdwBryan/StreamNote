import { api } from './api';
import { base64UrlABytes } from './vapid';

/** Pide permiso, suscribe el navegador y guarda la suscripción. Devuelve false si el usuario no aceptó. */
export async function activarAvisos(): Promise<boolean> {
  if (!('serviceWorker' in navigator) || !('PushManager' in window)) throw new Error('Este navegador no permite avisos');
  if ((await Notification.requestPermission()) !== 'granted') return false;
  const reg = await navigator.serviceWorker.register('/sw.js');
  const { publicKey } = await api<{ publicKey: string }>('GET', '/push/key');
  const bytes = base64UrlABytes(publicKey);
  // Copia a un ArrayBuffer propio: PushManager no acepta SharedArrayBuffer.
  const applicationServerKey = new Uint8Array(bytes.byteLength);
  applicationServerKey.set(bytes);
  const sub = await reg.pushManager.subscribe({ userVisibleOnly: true, applicationServerKey });
  await api('POST', '/push/subscriptions', sub.toJSON());
  return true;
}
