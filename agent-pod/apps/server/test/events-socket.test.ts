import type { AddressInfo } from 'node:net';
import { afterEach, describe, expect, it } from 'vitest';
import WebSocket from 'ws';
import type { ServerFrame } from '@pod/protocol';
import { keepAlive } from '../src/core/http.ts';
import { createTestApp, type TestApp } from './helpers.ts';

let t: TestApp | null = null;
afterEach(async () => {
  await t?.close();
  t = null;
});

async function listen(app: TestApp): Promise<string> {
  await app.app.listen({ port: 0, host: '127.0.0.1' });
  const { port } = app.app.server.address() as AddressInfo;
  return `ws://127.0.0.1:${port}/ws/events`;
}

function collect(socket: WebSocket): ServerFrame[] {
  const frames: ServerFrame[] = [];
  socket.on('message', (raw) => frames.push(JSON.parse(String(raw)) as ServerFrame));
  return frames;
}

const until = async (check: () => boolean, ms = 2000) => {
  const start = Date.now();
  while (!check()) {
    if (Date.now() - start > ms) throw new Error('timed out');
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
};

describe('/ws/events', () => {
  it('sends hello after a valid auth frame and honours a subscribe sent in the same tick', async () => {
    t = await createTestApp();
    const socket = new WebSocket(await listen(t));
    const frames = collect(socket);
    await new Promise((resolve) => socket.once('open', resolve));
    socket.send(JSON.stringify({ type: 'auth', token: t.ctx.auth.token, protocolVersion: 1 }));
    socket.send(JSON.stringify({ type: 'subscribe', sessionId: 'ses_a' }));
    await until(() => frames.some((f) => f.event.type === 'hello'));

    t.ctx.bus.publish({ type: 'transcript.delta', sessionId: 'ses_a', id: 'itm_1', text: 'hi' });
    t.ctx.bus.publish({ type: 'transcript.delta', sessionId: 'ses_b', id: 'itm_2', text: 'no' });
    t.ctx.bus.publish({ type: 'toast', level: 'info', text: 'end' });
    await until(() => frames.some((f) => f.event.type === 'toast'));

    const deltas = frames.filter((f) => f.event.type === 'transcript.delta');
    expect(deltas).toHaveLength(1);
    expect(deltas[0]!.event).toMatchObject({ sessionId: 'ses_a', text: 'hi' });
    socket.close();
  });

  it('closes with 4401 on a wrong token and never sends data', async () => {
    t = await createTestApp();
    const socket = new WebSocket(await listen(t));
    const frames = collect(socket);
    await new Promise((resolve) => socket.once('open', resolve));
    socket.send(JSON.stringify({ type: 'auth', token: 'f'.repeat(64), protocolVersion: 1 }));
    const code = await new Promise<number>((resolve) => socket.once('close', resolve));
    expect(code).toBe(4401);
    expect(frames).toHaveLength(0);
  });

  it('closes with 4401 when the first frame is not auth', async () => {
    t = await createTestApp();
    const socket = new WebSocket(await listen(t));
    await new Promise((resolve) => socket.once('open', resolve));
    socket.send(JSON.stringify({ type: 'subscribe', sessionId: 'ses_a' }));
    const code = await new Promise<number>((resolve) => socket.once('close', resolve));
    expect(code).toBe(4401);
  });

  it('cuts off sockets opened with the old token when the token is rotated', async () => {
    t = await createTestApp();
    const socket = new WebSocket(await listen(t));
    const frames = collect(socket);
    await new Promise((resolve) => socket.once('open', resolve));
    socket.send(JSON.stringify({ type: 'auth', token: t.ctx.auth.token, protocolVersion: 1 }));
    await until(() => frames.some((f) => f.event.type === 'hello'));
    const closed = new Promise<number>((resolve) => socket.once('close', resolve));
    t.ctx.auth.rotate();
    expect(await closed).toBe(4401);
    expect(t.ctx.bus.clientCount).toBe(0);
  });

  it('refuses the upgrade from a foreign origin', async () => {
    t = await createTestApp();
    const socket = new WebSocket(await listen(t), { headers: { origin: 'https://evil.example' } });
    const outcome = await new Promise<string>((resolve) => {
      socket.once('open', () => resolve('open'));
      socket.once('error', () => resolve('refused'));
    });
    expect(outcome).toBe('refused');
  });
});

describe('keepAlive', () => {
  /** The parts of a ws socket the heartbeat touches. */
  function fakeSocket() {
    const listeners = new Map<string, ((...args: unknown[]) => void)[]>();
    return {
      pings: 0,
      terminated: false,
      ping(): void {
        this.pings += 1;
      },
      terminate(): void {
        this.terminated = true;
      },
      on(event: string, listener: (...args: unknown[]) => void) {
        listeners.set(event, [...(listeners.get(event) ?? []), listener]);
        return this;
      },
      off(event: string, listener: (...args: unknown[]) => void) {
        listeners.set(event, (listeners.get(event) ?? []).filter((item) => item !== listener));
        return this;
      },
      emit(event: string): void {
        for (const listener of listeners.get(event) ?? []) listener();
      },
      listenerCount(event: string): number {
        return (listeners.get(event) ?? []).length;
      },
    };
  }

  it('terminates a peer that answers nothing and spares one that answers', async () => {
    const dead = fakeSocket();
    const alive = fakeSocket();
    const stopDead = keepAlive(dead as unknown as WebSocket, 5);
    const stopAlive = keepAlive(alive as unknown as WebSocket, 5);
    const pong = setInterval(() => alive.emit('pong'), 5);

    await until(() => dead.terminated, 1000);
    expect(dead.pings).toBeGreaterThan(0);
    expect(alive.terminated).toBe(false);

    clearInterval(pong);
    stopDead();
    stopAlive();
    // Stopping leaves nothing behind that could fire later.
    expect(alive.listenerCount('pong')).toBe(0);
    expect(alive.listenerCount('message')).toBe(0);
  });

  it('counts any frame from the peer as a sign of life', async () => {
    const socket = fakeSocket();
    const stop = keepAlive(socket as unknown as WebSocket, 5);
    const traffic = setInterval(() => socket.emit('message'), 5);
    await new Promise((resolve) => setTimeout(resolve, 60));
    expect(socket.terminated).toBe(false);
    clearInterval(traffic);
    stop();
  });
});
