import fs from 'node:fs';
import path from 'node:path';
import type { EpochMs, Id, PushDevice, PushSubscriptionBody } from '@pod/protocol';
import { newId } from '../../util/ids.ts';

/** A subscription as the browser handed it out, plus what the settings show about it. */
export interface StoredSubscription {
  id: Id;
  endpoint: string;
  keys: { p256dh: string; auth: string };
  label: string;
  createdAt: EpochMs;
  lastSentAt: EpochMs | null;
}

interface SubscriptionsFile {
  version: 1;
  subscriptions: StoredSubscription[];
}

export interface VapidKeys {
  publicKey: string;
  privateKey: string;
}

export function serviceOf(endpoint: string): string {
  try {
    return new URL(endpoint).host;
  } catch {
    return 'unknown';
  }
}

export function toDevice(subscription: StoredSubscription): PushDevice {
  return {
    id: subscription.id,
    label: subscription.label,
    service: serviceOf(subscription.endpoint),
    createdAt: subscription.createdAt,
    lastSentAt: subscription.lastSentAt,
  };
}

/**
 * The VAPID key pair and the list of subscribed devices, both kept in files
 * of the data directory. The private key never leaves this machine and the
 * subscriptions are only ever used to send to the devices that made them.
 */
export class PushStore {
  private readonly keysFile: string;
  private readonly subsFile: string;
  private subscriptions: StoredSubscription[] = [];
  private keys: VapidKeys | null = null;

  constructor(
    dataDir: string,
    private readonly generateKeys: () => VapidKeys,
  ) {
    this.keysFile = path.join(dataDir, 'push-keys.json');
    this.subsFile = path.join(dataDir, 'push-subscriptions.json');
    this.load();
  }

  private load(): void {
    try {
      const parsed = JSON.parse(fs.readFileSync(this.subsFile, 'utf8')) as Partial<SubscriptionsFile>;
      this.subscriptions = Array.isArray(parsed.subscriptions) ? parsed.subscriptions : [];
    } catch {
      this.subscriptions = [];
    }
    try {
      const parsed = JSON.parse(fs.readFileSync(this.keysFile, 'utf8')) as Partial<VapidKeys>;
      if (parsed.publicKey && parsed.privateKey) this.keys = { publicKey: parsed.publicKey, privateKey: parsed.privateKey };
    } catch {
      this.keys = null;
    }
  }

  private save(): void {
    const file: SubscriptionsFile = { version: 1, subscriptions: this.subscriptions };
    fs.writeFileSync(this.subsFile, JSON.stringify(file, null, 2), { mode: 0o600 });
  }

  /** The key pair, made on first use. */
  vapid(): VapidKeys {
    if (this.keys) return this.keys;
    this.keys = this.generateKeys();
    fs.writeFileSync(this.keysFile, JSON.stringify(this.keys, null, 2), { mode: 0o600 });
    return this.keys;
  }

  all(): StoredSubscription[] {
    return this.subscriptions;
  }

  devices(): PushDevice[] {
    return this.subscriptions.map(toDevice);
  }

  /** Add a subscription. The same endpoint subscribing again keeps its record and gets the new keys. */
  add(body: PushSubscriptionBody, now: EpochMs = Date.now()): StoredSubscription {
    const label = (body.label ?? '').trim().slice(0, 80) || 'A device';
    const existing = this.subscriptions.find((entry) => entry.endpoint === body.endpoint);
    if (existing) {
      existing.keys = { ...body.keys };
      if (body.label) existing.label = label;
      this.save();
      return existing;
    }
    const created: StoredSubscription = {
      id: newId('dev'),
      endpoint: body.endpoint,
      keys: { ...body.keys },
      label,
      createdAt: now,
      lastSentAt: null,
    };
    this.subscriptions.push(created);
    this.save();
    return created;
  }

  /** Forget an endpoint. Returns false when it was not known. */
  remove(endpoint: string): boolean {
    const before = this.subscriptions.length;
    this.subscriptions = this.subscriptions.filter((entry) => entry.endpoint !== endpoint);
    if (this.subscriptions.length === before) return false;
    this.save();
    return true;
  }

  markSent(id: Id, now: EpochMs = Date.now()): void {
    const entry = this.subscriptions.find((subscription) => subscription.id === id);
    if (!entry) return;
    entry.lastSentAt = now;
    this.save();
  }
}
