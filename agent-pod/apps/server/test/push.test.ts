import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { afterEach, describe, expect, it } from 'vitest';
import { PRODUCT_NAME, type ApiError, type PushDevice, type PushInfo } from '@pod/protocol';
import { createPushModule, type PushSender } from '../src/modules/push/index.ts';
import { PushStore } from '../src/modules/push/store.ts';
import { createTestApp, type TestApp } from './helpers.ts';

let app: TestApp | null = null;
const tempDirs: string[] = [];

afterEach(async () => {
  await app?.close();
  app = null;
  for (const dir of tempDirs.splice(0)) fs.rmSync(dir, { recursive: true, force: true });
});

const keys = () => ({ publicKey: 'public-key', privateKey: 'private-key' });

interface Sent {
  endpoint: string;
  payload: unknown;
}

/** A push service that accepts everything except endpoints that contain "gone", which it reports as 410. */
function fakeSender(sent: Sent[]): PushSender {
  return async (subscription, payload) => {
    if (subscription.endpoint.includes('gone')) {
      const err = new Error('Gone') as Error & { statusCode: number };
      err.statusCode = 410;
      throw err;
    }
    sent.push({ endpoint: subscription.endpoint, payload: JSON.parse(payload) as unknown });
  };
}

async function boot(): Promise<{ t: TestApp; sent: Sent[] }> {
  const sent: Sent[] = [];
  const t = await createTestApp([createPushModule({ send: fakeSender(sent), generateKeys: keys })]);
  app = t;
  return { t, sent };
}

const subscription = (endpoint: string, label?: string) => ({
  endpoint,
  keys: { p256dh: 'p256dh-key', auth: 'auth-secret' },
  ...(label ? { label } : {}),
});

describe('push notifications', () => {
  it('hands out the public key and keeps one record per endpoint', async () => {
    const { t } = await boot();
    const info = await t.call<PushInfo>('GET', '/api/push');
    expect(info.status).toBe(200);
    expect(info.body).toEqual({ publicKey: 'public-key', devices: [] });

    const added = await t.call<PushDevice>('POST', '/api/push/subscriptions', subscription('https://push.example.com/abc', 'iPhone'));
    expect(added.status).toBe(200);
    expect(added.body).toMatchObject({ label: 'iPhone', service: 'push.example.com', lastSentAt: null });
    expect(added.body.id).toMatch(/^dev_/);

    // The same browser subscribing again keeps its record.
    const again = await t.call<PushDevice>('POST', '/api/push/subscriptions', subscription('https://push.example.com/abc'));
    expect(again.body.id).toBe(added.body.id);
    expect((await t.call<PushInfo>('GET', '/api/push')).body.devices).toHaveLength(1);
    expect(t.ctx.services.push.deviceCount()).toBe(1);

    const removed = await t.call('DELETE', '/api/push/subscriptions', { endpoint: 'https://push.example.com/abc' });
    expect(removed.status).toBe(200);
    expect((await t.call<ApiError>('DELETE', '/api/push/subscriptions', { endpoint: 'https://push.example.com/abc' })).status).toBe(404);
    expect(t.ctx.services.push.deviceCount()).toBe(0);
  });

  it('refuses subscriptions that are not https or miss their keys', async () => {
    const { t } = await boot();
    expect((await t.call<ApiError>('POST', '/api/push/subscriptions', subscription('http://push.example.com/abc'))).status).toBe(400);
    const noKeys = await t.call<ApiError>('POST', '/api/push/subscriptions', { endpoint: 'https://push.example.com/abc', keys: { p256dh: 'x' } });
    expect(noKeys.status).toBe(400);
    expect((await t.call<ApiError>('POST', '/api/push/test')).status).toBe(400);
  });

  it('sends to every device and forgets the ones the service reports gone', async () => {
    const { t, sent } = await boot();
    await t.call('POST', '/api/push/subscriptions', subscription('https://push.example.com/alive', 'Phone'));
    await t.call('POST', '/api/push/subscriptions', subscription('https://push.example.com/gone', 'Old phone'));

    await t.ctx.services.push.send({ title: 'Waiting for reply: Pod', body: 'Session: Allow npm test?', sessionId: 'ses_1', tag: 'pod-ses_1' });
    expect(sent).toHaveLength(1);
    expect(sent[0]).toMatchObject({
      endpoint: 'https://push.example.com/alive',
      payload: { title: 'Waiting for reply: Pod', body: 'Session: Allow npm test?', sessionId: 'ses_1', tag: 'pod-ses_1' },
    });

    const devices = (await t.call<PushInfo>('GET', '/api/push')).body.devices;
    expect(devices.map((device) => device.label)).toEqual(['Phone']);
    expect(devices[0]!.lastSentAt).toBeGreaterThan(0);

    const test = await t.call('POST', '/api/push/test');
    expect(test.status).toBe(200);
    expect(sent).toHaveLength(2);
    expect(sent[1]!.payload).toMatchObject({ title: PRODUCT_NAME, tag: 'pod-test' });
  });

  it('takes an Android subscription, which goes through Google rather than Apple', async () => {
    const { t, sent } = await boot();
    const endpoint = 'https://fcm.googleapis.com/fcm/send/dEadBeef:APA91bH-example';
    const added = await t.call<PushDevice>('POST', '/api/push/subscriptions', subscription(endpoint, 'Android phone'));
    expect(added.status).toBe(200);
    expect(added.body).toMatchObject({ label: 'Android phone', service: 'fcm.googleapis.com' });

    await t.ctx.services.push.send({ title: 'Waiting for reply: Pod', body: 'Session: Allow npm test?', sessionId: 'ses_2', tag: 'pod-ses_2' });
    expect(sent).toHaveLength(1);
    expect(sent[0]!.endpoint).toBe(endpoint);
  });

  it('keeps keys and subscriptions on disk, readable only by the owner', () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'pod-push-'));
    tempDirs.push(dir);
    let generated = 0;
    const generate = () => {
      generated += 1;
      return keys();
    };
    const first = new PushStore(dir, generate);
    expect(first.vapid()).toEqual(keys());
    first.add(subscription('https://push.example.com/one', 'Tablet'));

    const second = new PushStore(dir, generate);
    expect(second.vapid()).toEqual(keys());
    expect(generated).toBe(1);
    expect(second.all().map((entry) => entry.label)).toEqual(['Tablet']);
    for (const name of ['push-keys.json', 'push-subscriptions.json']) {
      expect(fs.statSync(path.join(dir, name)).mode & 0o777).toBe(0o600);
    }
  });
});
