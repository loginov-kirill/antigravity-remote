import type { PushDevice } from '@pod/protocol';
import { api } from './api.ts';
import { isIos, isStandalone } from './token.ts';

/**
 * Web Push for a paired phone. The browser subscribes through its own push
 * service, the daemon keeps the subscription and sends to it when a session
 * needs attention. The service worker in public/sw.js shows the result.
 */

// Defined with the token rules, which turn on the same difference between platforms.
export { isIos };

export function pushSupported(): boolean {
  return (
    typeof window !== 'undefined' &&
    'serviceWorker' in navigator &&
    'PushManager' in window &&
    typeof Notification !== 'undefined' &&
    window.isSecureContext
  );
}

/** iPhones and iPads deliver pushes to home screen apps only. */
export function pushNeedsHomeScreen(): boolean {
  return isIos() && !isStandalone();
}

/** A name for this device, with nothing personal in it. */
export function deviceLabel(): string {
  const ua = typeof navigator === 'undefined' ? '' : navigator.userAgent;
  if (/iPad/.test(ua) || (navigator.platform === 'MacIntel' && navigator.maxTouchPoints > 1)) return 'iPad';
  if (/iPhone|iPod/.test(ua)) return 'iPhone';
  if (/Android/.test(ua)) return /Mobile/.test(ua) ? 'Android phone' : 'Android tablet';
  if (/Mac/.test(ua)) return 'Mac browser';
  if (/Windows/.test(ua)) return 'Windows browser';
  if (/Linux/.test(ua)) return 'Linux browser';
  return 'Browser';
}

/** The VAPID key as `pushManager.subscribe` wants it. */
export function urlBase64ToUint8Array(base64: string): Uint8Array<ArrayBuffer> {
  const padding = '='.repeat((4 - (base64.length % 4)) % 4);
  const normalized = (base64 + padding).replace(/-/g, '+').replace(/_/g, '/');
  const raw = atob(normalized);
  const bytes = new Uint8Array(new ArrayBuffer(raw.length));
  for (let i = 0; i < raw.length; i++) bytes[i] = raw.charCodeAt(i);
  return bytes;
}

/**
 * Put the service worker in place without asking the user for anything. Chrome
 * offers to install a page only once one is registered, and that offer has to
 * be there before the user goes looking for it.
 */
export async function ensureServiceWorker(): Promise<void> {
  if (!pushSupported()) return;
  try {
    await navigator.serviceWorker.register('/sw.js', { scope: '/' });
  } catch {
    // Turning on push registers it again, and reports the failure then.
  }
}

async function registration(): Promise<ServiceWorkerRegistration> {
  await navigator.serviceWorker.register('/sw.js', { scope: '/' });
  return navigator.serviceWorker.ready;
}

/** The subscription this browser holds, if it ever subscribed. */
export async function currentPushSubscription(): Promise<PushSubscription | null> {
  if (!pushSupported()) return null;
  try {
    const existing = await navigator.serviceWorker.getRegistration('/');
    if (!existing) return null;
    return await existing.pushManager.getSubscription();
  } catch {
    return null;
  }
}

export type EnableResult = { ok: true; device: PushDevice } | { ok: false; reason: 'denied' | 'unsupported' | 'failed'; detail?: string };

/** Ask for permission, subscribe through the browser and register the subscription with the daemon. */
export async function enablePush(): Promise<EnableResult> {
  if (!pushSupported()) return { ok: false, reason: 'unsupported' };
  const permission = Notification.permission === 'granted' ? 'granted' : await Notification.requestPermission();
  if (permission !== 'granted') return { ok: false, reason: 'denied' };
  try {
    const info = await api.push.info();
    const reg = await registration();
    const subscription =
      (await reg.pushManager.getSubscription()) ??
      (await reg.pushManager.subscribe({
        userVisibleOnly: true,
        applicationServerKey: urlBase64ToUint8Array(info.publicKey),
      }));
    const json = subscription.toJSON();
    const keys = json.keys;
    if (!json.endpoint || !keys?.p256dh || !keys.auth) throw new Error('The browser handed out an incomplete subscription');
    const device = await api.push.subscribe({
      endpoint: json.endpoint,
      keys: { p256dh: keys.p256dh, auth: keys.auth },
      label: deviceLabel(),
    });
    return { ok: true, device };
  } catch (err) {
    return { ok: false, reason: 'failed', detail: err instanceof Error ? err.message : String(err) };
  }
}

/** Drop the browser subscription and tell the daemon to forget it. */
export async function disablePush(): Promise<void> {
  const subscription = await currentPushSubscription();
  if (!subscription) return;
  const endpoint = subscription.endpoint;
  try {
    await subscription.unsubscribe();
  } catch {
    // The daemon side still has to go.
  }
  try {
    await api.push.unsubscribe(endpoint);
  } catch {
    // Already forgotten, or offline: the next push to it fails and removes it.
  }
}

/** Messages from the service worker: a tapped notification names the session to show. */
export function listenForNotificationTaps(onSelect: (sessionId: string) => void): () => void {
  if (typeof navigator === 'undefined' || !('serviceWorker' in navigator)) return () => {};
  const onMessage = (event: MessageEvent) => {
    const message = event.data as { type?: string; sessionId?: string } | null;
    if (message?.type === 'pod:select-session' && typeof message.sessionId === 'string') onSelect(message.sessionId);
  };
  navigator.serviceWorker.addEventListener('message', onMessage);
  return () => navigator.serviceWorker.removeEventListener('message', onMessage);
}
