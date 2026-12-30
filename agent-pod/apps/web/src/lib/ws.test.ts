import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { PingResponse } from '@pod/protocol';

const pingMock = vi.fn<() => Promise<PingResponse>>();
vi.mock('./api.ts', () => ({ api: { ping: () => pingMock() } }));

const TOKEN = 'a'.repeat(64);

/** The sockets the code under test opened, newest last. */
let sockets: FakeSocket[] = [];

class FakeSocket {
  static readonly CONNECTING = 0;
  static readonly OPEN = 1;
  static readonly CLOSING = 2;
  static readonly CLOSED = 3;
  readyState = 0;
  sent: string[] = [];
  onopen: (() => void) | null = null;
  onmessage: ((message: { data: string }) => void) | null = null;
  onclose: ((event: { code: number }) => void) | null = null;
  onerror: (() => void) | null = null;

  constructor(readonly url: string) {
    sockets.push(this);
  }

  send(data: string): void {
    this.sent.push(data);
  }

  close(code = 1006): void {
    if (this.readyState === FakeSocket.CLOSED) return;
    this.readyState = FakeSocket.CLOSED;
    this.onclose?.({ code });
  }

  /** The daemon accepted the socket and sent its snapshot. */
  accept(): void {
    this.readyState = FakeSocket.OPEN;
    this.onopen?.();
    this.onmessage?.({
      data: JSON.stringify({
        seq: 1,
        event: {
          type: 'hello',
          snapshot: {
            host: {},
            settings: {},
            projects: [],
            workspaces: [],
            sessions: [],
            requests: [],
            automations: [],
            terminals: [],
            account: null,
            eventSeq: 1,
          },
        },
      }),
    });
  }

  /** The daemon refused the token. */
  refuse(): void {
    this.readyState = FakeSocket.OPEN;
    this.onopen?.();
    this.close(4401);
  }
}

let visibility = 'visible';

function browser(): void {
  sockets = [];
  visibility = 'visible';
  const store = new Map<string, string>([['pod.token', TOKEN]]);
  vi.stubGlobal('localStorage', {
    getItem: (key: string) => store.get(key) ?? null,
    setItem: (key: string, value: string) => void store.set(key, value),
    removeItem: (key: string) => void store.delete(key),
  });
  vi.stubGlobal('WebSocket', FakeSocket);
  vi.stubGlobal('document', {
    get visibilityState() {
      return visibility;
    },
    addEventListener: () => {},
    removeEventListener: () => {},
  });
  vi.stubGlobal('window', {
    location: { protocol: 'http:', host: '127.0.0.1:7717' },
    addEventListener: () => {},
    removeEventListener: () => {},
    setTimeout: globalThis.setTimeout.bind(globalThis),
    clearTimeout: globalThis.clearTimeout.bind(globalThis),
    setInterval: globalThis.setInterval.bind(globalThis),
    clearInterval: globalThis.clearInterval.bind(globalThis),
  });
}

/** Let the pending ping promise settle, then run the timers it scheduled. */
async function settle(ms: number): Promise<void> {
  await vi.advanceTimersByTimeAsync(ms);
}

describe('the events socket', () => {
  beforeEach(() => {
    vi.useFakeTimers();
    browser();
    pingMock.mockReset();
  });

  afterEach(async () => {
    const { events } = await import('./ws.ts');
    events.stop();
    vi.useRealTimers();
    vi.unstubAllGlobals();
    vi.resetModules();
  });

  it('keeps reconnecting after the daemon goes away', async () => {
    const { events } = await import('./ws.ts');
    const { useData } = await import('../state/store.ts');
    events.start();
    sockets[0]!.accept();
    expect(useData.getState().connection).toBe('online');

    sockets[0]!.close();
    expect(useData.getState().connection).toBe('offline');
    await settle(5_000);
    expect(sockets.length).toBeGreaterThan(1);

    // Still nothing there: it tries again and again, it does not settle for offline.
    const before = sockets.length;
    sockets[before - 1]!.close();
    await settle(30_000);
    expect(sockets.length).toBeGreaterThan(before);

    sockets[sockets.length - 1]!.accept();
    expect(useData.getState().connection).toBe('online');
  });

  it('reopens a socket that went silent while the browser still calls it open', async () => {
    const { events } = await import('./ws.ts');
    events.start();
    const first = sockets[0]!;
    first.accept();

    // Pings keep going out, but nothing comes back: the network died under it.
    await settle(45_000);
    expect(sockets).toHaveLength(1);
    expect(first.sent.filter((frame) => frame.includes('"ping"')).length).toBeGreaterThan(1);

    await settle(15_000);
    expect(first.readyState).toBe(FakeSocket.CLOSED);
    expect(sockets.length).toBeGreaterThan(1);
  });

  it('retries a refusal the HTTP API says is wrong instead of asking to pair again', async () => {
    pingMock.mockResolvedValue({ requiresAuth: false } as PingResponse);
    const { events } = await import('./ws.ts');
    const { useData } = await import('../state/store.ts');
    events.start();
    sockets[0]!.refuse();

    await settle(5_000);
    expect(useData.getState().connection).not.toBe('unauthorized');
    expect(sockets.length).toBeGreaterThan(1);
    sockets[sockets.length - 1]!.accept();
    expect(useData.getState().connection).toBe('online');
  });

  it('asks to pair again only when the daemon confirms the token is gone', async () => {
    pingMock.mockResolvedValue({ requiresAuth: true } as PingResponse);
    const { events } = await import('./ws.ts');
    const { useData } = await import('../state/store.ts');
    events.start();
    sockets[0]!.refuse();

    await settle(1_000);
    expect(useData.getState().connection).toBe('unauthorized');
    expect(sockets).toHaveLength(1);
  });

  it('treats a refusal during an outage as an outage', async () => {
    pingMock.mockRejectedValue(new Error('unreachable'));
    const { events } = await import('./ws.ts');
    const { useData } = await import('../state/store.ts');
    events.start();
    sockets[0]!.refuse();

    await settle(5_000);
    // Unreachable says nothing about the token, so the device stays paired and keeps knocking.
    expect(useData.getState().connection).not.toBe('unauthorized');
    expect(sockets.length).toBeGreaterThan(1);
  });

  it('replays transcript subscriptions on every new socket', async () => {
    const { events } = await import('./ws.ts');
    events.start();
    sockets[0]!.accept();
    const release = events.subscribe('ses_a');
    expect(sockets[0]!.sent.some((frame) => frame.includes('ses_a'))).toBe(true);

    sockets[0]!.close();
    await settle(5_000);
    const next = sockets[sockets.length - 1]!;
    next.accept();
    expect(next.sent.filter((frame) => frame.includes('"subscribe"') && frame.includes('ses_a'))).toHaveLength(1);

    release();
    expect(next.sent.some((frame) => frame.includes('"unsubscribe"'))).toBe(true);
  });
});
