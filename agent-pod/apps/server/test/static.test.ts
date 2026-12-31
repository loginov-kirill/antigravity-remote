import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { afterEach, describe, expect, it } from 'vitest';
import { createTestApp, type TestApp } from './helpers.ts';

let t: TestApp | null = null;
let dist: string | null = null;

afterEach(async () => {
  await t?.close();
  t = null;
  if (dist) fs.rmSync(dist, { recursive: true, force: true });
  dist = null;
});

async function boot(): Promise<TestApp> {
  dist = fs.mkdtempSync(path.join(os.tmpdir(), 'pod-dist-'));
  fs.mkdirSync(path.join(dist, 'assets'));
  fs.writeFileSync(path.join(dist, 'index.html'), '<!doctype html><title>Pod</title>');
  fs.writeFileSync(path.join(dist, 'assets', 'index-old.js'), 'console.log("old")');
  t = await createTestApp([], { webDist: dist });
  return t;
}

const get = (app: TestApp, url: string) => app.app.inject({ method: 'GET', url, headers: { host: '127.0.0.1' } });

describe('serving the web app', () => {
  it('serves the page and its files without a token', async () => {
    const app = await boot();
    const page = await get(app, '/');
    expect(page.statusCode).toBe(200);
    expect(page.headers['content-type']).toContain('text/html');
    expect(page.headers['cache-control']).toBe('no-cache');
    const script = await get(app, '/assets/index-old.js');
    expect(script.statusCode).toBe(200);
    expect(script.headers['content-type']).toContain('javascript');
    expect(script.headers['cache-control']).toContain('immutable');
  });

  it('serves the web manifest, without which no browser offers to install the app', async () => {
    const app = await boot();
    fs.writeFileSync(path.join(dist!, 'manifest.webmanifest'), '{"name":"Pod"}');
    const manifest = await get(app, '/manifest.webmanifest');
    expect(manifest.statusCode).toBe(200);
    expect(manifest.headers['content-type']).toContain('manifest');
  });

  it('serves a file written after startup, as a rebuild does', async () => {
    const app = await boot();
    fs.writeFileSync(path.join(dist!, 'assets', 'index-new.js'), 'console.log("new")');
    const script = await get(app, '/assets/index-new.js');
    expect(script.statusCode).toBe(200);
    expect(script.body).toContain('new');
  });

  it('answers a missing file with 404, never with the page', async () => {
    const app = await boot();
    for (const url of ['/assets/index-gone.js', '/missing.css', '/favicon.ico']) {
      const res = await get(app, url);
      expect(res.statusCode, url).toBe(404);
      expect(String(res.headers['content-type']), url).not.toContain('text/html');
    }
  });

  it('falls back to the page for client-side routes only', async () => {
    const app = await boot();
    const route = await get(app, '/sessions/abc');
    expect(route.statusCode).toBe(200);
    expect(route.headers['content-type']).toContain('text/html');
    const api = await get(app, '/api/nope');
    expect(api.statusCode).toBe(401);
  });

  it('does not serve files outside the web folder', async () => {
    const app = await boot();
    const res = await get(app, '/assets/..%2f..%2f..%2fetc%2fpasswd');
    expect(res.statusCode).not.toBe(200);
  });
});
