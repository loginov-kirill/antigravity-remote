import webpush from 'web-push';
import { z } from 'zod';
import { API_PREFIX, PRODUCT_NAME, type PushDevice, type PushInfo } from '@pod/protocol';
import type { AppContext, PodModule, PushMessage, PushService } from '../../core/context.ts';
import { createLogger } from '../../core/log.ts';
import { badRequest, notFound } from '../../util/errors.ts';
import { PushStore, toDevice, type VapidKeys } from './store.ts';

const log = createLogger('push');

/** How long a push service keeps a message for a device that is offline. */
const TTL_SECONDS = 600;
const SEND_TIMEOUT_MS = 8_000;
/** VAPID wants a contact for the sender. Pod has none, so it names itself. */
const VAPID_SUBJECT = 'mailto:pod@localhost';

const subscriptionSchema = z.strictObject({
  endpoint: z
    .string()
    .url()
    .max(4096)
    .refine((value) => value.startsWith('https://'), 'must be an https address'),
  keys: z.strictObject({
    p256dh: z.string().min(1).max(512),
    auth: z.string().min(1).max(512),
  }),
  label: z.string().max(80).optional(),
});

const endpointSchema = z.object({ endpoint: z.string().min(1).max(4096) });

function parse<T>(schema: z.ZodType<T>, value: unknown): T {
  const result = schema.safeParse(value ?? {});
  if (result.success) return result.data;
  const issue = result.error.issues[0];
  const where = issue?.path.join('.');
  throw badRequest(where ? `${where}: ${issue?.message}` : (issue?.message ?? 'Invalid request'));
}

export interface PushSender {
  (subscription: { endpoint: string; keys: { p256dh: string; auth: string } }, payload: string, keys: VapidKeys): Promise<void>;
}

/** A failure the push service reports for a device that is gone for good. */
function isGone(err: unknown): boolean {
  const status = (err as { statusCode?: number }).statusCode;
  return status === 404 || status === 410;
}

const realSender: PushSender = async (subscription, payload, keys) => {
  await webpush.sendNotification(subscription, payload, {
    TTL: TTL_SECONDS,
    urgency: 'high',
    timeout: SEND_TIMEOUT_MS,
    vapidDetails: { subject: VAPID_SUBJECT, publicKey: keys.publicKey, privateKey: keys.privateKey },
  });
};

export interface PushModuleOptions {
  /** Replaces the Web Push request itself. Tests count calls with it. */
  send?: PushSender;
  generateKeys?: () => VapidKeys;
}

/**
 * Web Push to paired phones. The browser subscribes through its push service
 * (Apple's or Google's), the daemon keeps the subscription and sends to it
 * when a session needs attention. The payload is encrypted for that one
 * device by the Web Push protocol, so the push service only relays bytes.
 */
export function createPushModule(options: PushModuleOptions = {}): PodModule {
  const send = options.send ?? realSender;
  const generateKeys = options.generateKeys ?? (() => webpush.generateVAPIDKeys());

  return {
    name: 'push',

    register(app, ctx: AppContext) {
      const store = new PushStore(ctx.config.dataDir, generateKeys);

      const service: PushService = {
        deviceCount: () => store.all().length,
        async send(message: PushMessage) {
          const targets = store.all();
          if (targets.length === 0) return;
          const payload = JSON.stringify({
            title: message.title,
            body: message.body,
            sessionId: message.sessionId,
            tag: message.tag,
          });
          const keys = store.vapid();
          await Promise.all(
            targets.map(async (subscription) => {
              try {
                await send({ endpoint: subscription.endpoint, keys: subscription.keys }, payload, keys);
                store.markSent(subscription.id);
              } catch (err) {
                if (isGone(err)) {
                  log.info(`A device unsubscribed from push notifications, forgetting it`);
                  store.remove(subscription.endpoint);
                  return;
                }
                // The endpoint names the device; only the kind of trouble is logged.
                const status = (err as { statusCode?: number }).statusCode;
                log.debug(`Push to a device failed${status ? ` with status ${status}` : ''}`);
              }
            }),
          );
        },
      };
      ctx.services.push = service;

      app.get(`${API_PREFIX}/push`, async (): Promise<PushInfo> => ({
        publicKey: store.vapid().publicKey,
        devices: store.devices(),
      }));

      app.post(`${API_PREFIX}/push/subscriptions`, async (req): Promise<PushDevice> => {
        const body = parse(subscriptionSchema, req.body);
        const stored = store.add(body);
        log.info(`A device subscribed to push notifications (${store.all().length} in total)`);
        return toDevice(stored);
      });

      app.delete(`${API_PREFIX}/push/subscriptions`, async (req): Promise<{ ok: true }> => {
        const { endpoint } = parse(endpointSchema, req.body);
        if (!store.remove(endpoint)) throw notFound('Subscription');
        return { ok: true };
      });

      app.post(`${API_PREFIX}/push/test`, async (): Promise<{ ok: true }> => {
        if (store.all().length === 0) throw badRequest('No device is subscribed yet', 'no_devices');
        await service.send({
          title: PRODUCT_NAME,
          body: 'Push notifications are on for this device.',
          sessionId: '',
          tag: 'pod-test',
        });
        return { ok: true };
      });
    },
  };
}

export const pushModule: PodModule = createPushModule();
