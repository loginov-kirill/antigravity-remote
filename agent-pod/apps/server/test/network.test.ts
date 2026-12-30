import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { afterEach, describe, expect, it } from 'vitest';
import { Bus } from '../src/core/bus.ts';
import type { Config } from '../src/core/config.ts';
import { Db } from '../src/core/db.ts';
import { contentSecurityPolicy } from '../src/core/http.ts';
import { parseServeStatus, type TailscaleServeInfo } from '../src/core/net.ts';
import { Network } from '../src/core/network.ts';

const HOST = 'pod-host.tailnet.example';
const dirs: string[] = [];

afterEach(() => {
  for (const dir of dirs.splice(0)) fs.rmSync(dir, { recursive: true, force: true });
});

/** A Network whose Tailscale serve probe answers with whatever the test wants. */
function network(serve: TailscaleServeInfo | null): Network {
  const dataDir = fs.mkdtempSync(path.join(os.tmpdir(), 'pod-net-'));
  dirs.push(dataDir);
  const config: Config = {
    dataDir,
    port: 7717,
    webDist: null,
    dev: true,
    version: '0.0.0-test',
    hostName: 'test-host',
  };
  const bus = new Bus();
  return new Network(config, new Db(dataDir, bus), () => {}, async () => serve);
}

/** What `tailscale serve status --json` prints for an https front end on 443. */
function serveStatus(proxy: string, https = true): string {
  return JSON.stringify({
    TCP: { '443': { HTTPS: https } },
    Web: { [`${HOST}:443`]: { Handlers: { '/': { Proxy: proxy } } } },
  });
}

describe('tailscale serve status', () => {
  it('finds the front end that proxies to the daemon', () => {
    expect(parseServeStatus(serveStatus('http://127.0.0.1:7717'), 7717)).toEqual({ host: HOST, port: 443 });
    expect(parseServeStatus(serveStatus('http://localhost:7717'), 7717)).toEqual({ host: HOST, port: 443 });
    expect(parseServeStatus(serveStatus('7717'), 7717)).toEqual({ host: HOST, port: 443 });
  });

  it('ignores a front end for something else on this machine', () => {
    expect(parseServeStatus(serveStatus('http://127.0.0.1:3000'), 7717)).toBeNull();
    expect(parseServeStatus(serveStatus('http://192.0.2.10:7717'), 7717)).toBeNull();
  });

  it('ignores a plain http front end, which is no secure context either', () => {
    expect(parseServeStatus(serveStatus('http://127.0.0.1:7717', false), 7717)).toBeNull();
  });

  it('reads a front end from a serve that runs in the foreground', () => {
    const json = JSON.stringify({ Foreground: { 'sess-1': JSON.parse(serveStatus('http://127.0.0.1:7717')) } });
    expect(parseServeStatus(json, 7717)).toEqual({ host: HOST, port: 443 });
  });

  it('keeps a port other than 443', () => {
    const json = JSON.stringify({
      TCP: { '8443': { HTTPS: true } },
      Web: { [`${HOST}:8443`]: { Handlers: { '/': { Proxy: 'http://127.0.0.1:7717' } } } },
    });
    expect(parseServeStatus(json, 7717)).toEqual({ host: HOST, port: 8443 });
  });

  it('survives nothing being served, a failed command and broken output', () => {
    expect(parseServeStatus('{}', 7717)).toBeNull();
    expect(parseServeStatus('', 7717)).toBeNull();
    expect(parseServeStatus('null', 7717)).toBeNull();
    expect(parseServeStatus('Tailscale is not running', 7717)).toBeNull();
    expect(parseServeStatus('{"Web":{"":null},"TCP":null}', 7717)).toBeNull();
  });
});

describe('addresses the daemon answers to', () => {
  it('offers the https address first, so a phone pairs on the installable one', async () => {
    const net = network({ host: HOST, port: 443 });
    await net.refresh();
    const info = net.info();
    expect(info.urls[0]).toEqual({ kind: 'tailscale', url: `https://${HOST}` });
    expect(info.urls.map((entry) => entry.url)).toContain('http://127.0.0.1:7717');
    expect(info.enabled).toBe(true);
  });

  it('keeps a serve port other than 443 in the address', async () => {
    const net = network({ host: HOST, port: 8443 });
    await net.refresh();
    expect(net.info().urls[0]?.url).toBe(`https://${HOST}:8443`);
  });

  it('offers no https address while nothing is served', async () => {
    const net = network(null);
    await net.refresh();
    expect(net.info().urls.some((entry) => entry.url.startsWith('https://'))).toBe(false);
  });

  it('accepts the served name as a Host and as an Origin, and nothing else', async () => {
    const net = network({ host: HOST, port: 443 });
    await net.refresh();
    expect(net.isAllowedHost(HOST)).toBe(true);
    expect(net.isAllowedHost(`${HOST}:443`)).toBe(true);
    expect(net.isAllowedOrigin(`https://${HOST}`)).toBe(true);
    expect(net.isAllowedOrigin(`http://${HOST}:7717`)).toBe(true);
    expect(net.isAllowedHost('evil.example')).toBe(false);
    expect(net.isAllowedOrigin('https://evil.example')).toBe(false);
  });

  it('refuses the served name once serve is gone', async () => {
    const net = network(null);
    await net.refresh();
    expect(net.isAllowedHost(HOST)).toBe(false);
  });

  it('lets the page talk to the daemon over a secure socket on that name', () => {
    const policy = contentSecurityPolicy(HOST);
    expect(policy).toContain(`connect-src 'self' ws://${HOST} wss://${HOST}`);
  });
});
