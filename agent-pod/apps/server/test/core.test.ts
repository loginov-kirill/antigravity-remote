import { afterEach, describe, expect, it } from 'vitest';
import { scrubHostSession } from '../src/core/shell-env.ts';
import { createTestApp, type TestApp } from './helpers.ts';

let t: TestApp | null = null;
afterEach(async () => {
  await t?.close();
  t = null;
});

describe('http guards', () => {
  it('answers ping without a token and reports that auth is required', async () => {
    t = await createTestApp();
    const res = await t.app.inject({ method: 'GET', url: '/api/ping', headers: { host: '127.0.0.1' } });
    expect(res.statusCode).toBe(200);
    expect(res.json()).toMatchObject({ ok: true, requiresAuth: true });
  });

  it('rejects API calls without the pairing token, loopback included', async () => {
    t = await createTestApp();
    const res = await t.app.inject({ method: 'GET', url: '/api/state', headers: { host: '127.0.0.1' } });
    expect(res.statusCode).toBe(401);
  });

  it('rejects a wrong token', async () => {
    t = await createTestApp();
    const res = await t.app.inject({
      method: 'GET',
      url: '/api/state',
      headers: { host: '127.0.0.1', authorization: `Bearer ${'0'.repeat(64)}` },
    });
    expect(res.statusCode).toBe(401);
  });

  it('refuses a Host header it does not serve (DNS rebinding)', async () => {
    t = await createTestApp();
    const res = await t.app.inject({ method: 'GET', url: '/api/ping', headers: { host: 'evil.example' } });
    expect(res.statusCode).toBe(403);
  });

  it('refuses a foreign browser Origin even with a valid token', async () => {
    t = await createTestApp();
    const res = await t.app.inject({
      method: 'GET',
      url: '/api/state',
      headers: { host: '127.0.0.1', origin: 'https://evil.example', authorization: `Bearer ${t.ctx.auth.token}` },
    });
    expect(res.statusCode).toBe(403);
  });

  it('serves the snapshot to a paired client', async () => {
    t = await createTestApp();
    const res = await t.call<{ settings: { theme: string }; projects: unknown[] }>('GET', '/api/state');
    expect(res.status).toBe(200);
    expect(res.body.settings.theme).toBe('dark');
    expect(res.body.projects).toEqual([]);
  });

  it('sends a content security policy that keeps remote images and scripts out', async () => {
    t = await createTestApp();
    const res = await t.app.inject({ method: 'GET', url: '/api/ping', headers: { host: '127.0.0.1:7717' } });
    const policy = String(res.headers['content-security-policy']);
    expect(policy).toContain("script-src 'self'");
    expect(policy).toContain("img-src 'self' data: blob:");
    expect(policy).toContain("connect-src 'self' ws://127.0.0.1:7717 wss://127.0.0.1:7717");
    expect(policy).toContain("frame-ancestors 'none'");
    expect(res.headers['x-content-type-options']).toBe('nosniff');
    expect(res.headers['x-frame-options']).toBe('DENY');
  });

  it('accepts a POST that is labelled JSON but carries no body', async () => {
    t = await createTestApp([
      {
        name: 'probe',
        register(app) {
          app.post('/api/probe', async (req) => ({ body: req.body ?? null }));
        },
      },
    ]);
    const res = await t.app.inject({
      method: 'POST',
      url: '/api/probe',
      headers: { host: '127.0.0.1', authorization: `Bearer ${t.ctx.auth.token}`, 'content-type': 'application/json' },
    });
    expect(res.statusCode).toBe(200);
    expect(res.json()).toEqual({ body: null });
  });

  it('invalidates the old token after rotation', async () => {
    t = await createTestApp();
    const old = t.ctx.auth.token;
    t.ctx.auth.rotate();
    expect(t.ctx.auth.verify(old)).toBe(false);
    expect(t.ctx.auth.verify(t.ctx.auth.token)).toBe(true);
  });
});

describe('scrubHostSession', () => {
  it('drops variables inherited from a parent Claude Code session', () => {
    const clean = scrubHostSession({
      CLAUDECODE: '1',
      CLAUDE_CODE_ENTRYPOINT: 'sdk',
      ANTHROPIC_BASE_URL: 'http://localhost:1',
      PATH: '/usr/bin',
    });
    expect(clean).toEqual({ PATH: '/usr/bin' });
  });

  it('keeps the environment untouched outside a Claude Code session', () => {
    const env = { ANTHROPIC_API_KEY: 'user-set', PATH: '/usr/bin' };
    expect(scrubHostSession(env)).toEqual(env);
  });
});
