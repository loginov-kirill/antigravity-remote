import fs from 'node:fs';
import net from 'node:net';
import os from 'node:os';
import { run } from '../util/exec.ts';
import { createLogger } from './log.ts';

const log = createLogger('net');

export interface TailscaleInfo {
  detected: boolean;
  ip: string | null;
  dnsName: string | null;
}

/** An HTTPS front end `tailscale serve` runs in front of the daemon. */
export interface TailscaleServeInfo {
  /** The name the certificate is issued for, e.g. "macbook.tailnet-name.ts.net". */
  host: string;
  /** The port the front end listens on, 443 unless it was set up by hand. */
  port: number;
}

function isCgnat(ip: string): boolean {
  // Tailscale hands out addresses from 100.64.0.0/10.
  const parts = ip.split('.').map(Number);
  return parts.length === 4 && parts[0] === 100 && parts[1]! >= 64 && parts[1]! <= 127;
}

function isPrivateLan(ip: string): boolean {
  const [a, b] = ip.split('.').map(Number) as [number, number];
  return a === 10 || (a === 172 && b >= 16 && b <= 31) || (a === 192 && b === 168);
}

export function findTailscaleIp(): string | null {
  for (const [name, addrs] of Object.entries(os.networkInterfaces())) {
    if (!/^(utun|tailscale|ts)/.test(name)) continue;
    for (const addr of addrs ?? []) {
      if (addr.family === 'IPv4' && !addr.internal && isCgnat(addr.address)) return addr.address;
    }
  }
  return null;
}

export function findLanIp(): string | null {
  for (const [name, addrs] of Object.entries(os.networkInterfaces())) {
    if (/^(utun|tailscale|ts|lo|bridge|awdl|llw)/.test(name)) continue;
    for (const addr of addrs ?? []) {
      if (addr.family === 'IPv4' && !addr.internal && isPrivateLan(addr.address)) return addr.address;
    }
  }
  return null;
}

const TAILSCALE_BINARIES = [
  'tailscale',
  '/Applications/Tailscale.app/Contents/MacOS/Tailscale',
  '/usr/local/bin/tailscale',
  '/opt/homebrew/bin/tailscale',
];

let dnsCache: { at: number; name: string | null } | null = null;

/** MagicDNS name of this machine, e.g. "macbook.tailnet-name.ts.net". Best effort. */
export async function findTailscaleDnsName(): Promise<string | null> {
  if (dnsCache && Date.now() - dnsCache.at < 5 * 60_000) return dnsCache.name;
  let name: string | null = null;
  for (const bin of TAILSCALE_BINARIES) {
    if (bin.startsWith('/') && !fs.existsSync(bin)) continue;
    try {
      const res = await run(bin, ['status', '--json', '--peers=false'], { timeoutMs: 2500 });
      if (res.code !== 0) continue;
      const parsed = JSON.parse(res.stdout) as { Self?: { DNSName?: string } };
      const dns = parsed.Self?.DNSName?.replace(/\.$/, '');
      if (dns) {
        name = dns;
        break;
      }
    } catch {
      // Not installed here or not running: try the next location.
    }
  }
  dnsCache = { at: Date.now(), name };
  return name;
}

/** `tailscale serve status --json`, only the parts this file reads. */
interface ServeConfig {
  TCP?: Record<string, { HTTPS?: boolean } | null>;
  Web?: Record<string, { Handlers?: Record<string, { Proxy?: string } | null> } | null>;
  /** The configs of `tailscale serve` runs that stay in the foreground. */
  Foreground?: Record<string, ServeConfig | null>;
}

/** True when a serve handler sends its traffic to the daemon on this machine. */
function proxiesTo(proxy: string | undefined, targetPort: number): boolean {
  if (!proxy) return false;
  // Tailscale stores a full URL, but accepts a bare port and keeps it as typed.
  if (/^\d+$/.test(proxy)) return Number(proxy) === targetPort;
  try {
    const url = new URL(/^[a-z][a-z0-9+.-]*:\/\//i.test(proxy) ? proxy : `http://${proxy}`);
    const port = url.port ? Number(url.port) : url.protocol === 'https:' ? 443 : 80;
    const host = url.hostname.replace(/^\[|\]$/g, '');
    return port === targetPort && (host === '127.0.0.1' || host === 'localhost' || host === '::1');
  } catch {
    return false;
  }
}

function serveFrontEnd(config: ServeConfig, targetPort: number): TailscaleServeInfo | null {
  for (const [hostPort, web] of Object.entries(config.Web ?? {})) {
    const colon = hostPort.lastIndexOf(':');
    const host = colon === -1 ? hostPort : hostPort.slice(0, colon);
    const port = colon === -1 ? 443 : Number(hostPort.slice(colon + 1));
    if (!host || !Number.isInteger(port)) continue;
    // Plain HTTP over Tailscale is no more of a secure context than the forwarder is.
    if (config.TCP?.[String(port)]?.HTTPS !== true) continue;
    const handlers = Object.values(web?.Handlers ?? {});
    if (handlers.some((handler) => proxiesTo(handler?.Proxy, targetPort))) return { host, port };
  }
  for (const nested of Object.values(config.Foreground ?? {})) {
    const found = nested ? serveFrontEnd(nested, targetPort) : null;
    if (found) return found;
  }
  return null;
}

/** Reads one `tailscale serve status --json` document. Null when it says nothing useful. */
export function parseServeStatus(json: string, targetPort: number): TailscaleServeInfo | null {
  try {
    const parsed = JSON.parse(json) as ServeConfig | null;
    if (!parsed || typeof parsed !== 'object') return null;
    return serveFrontEnd(parsed, targetPort);
  } catch {
    return null;
  }
}

// Shorter than the DNS name cache: a name is settled, while serve is something
// the user turns on and then waits to see in the pairing links.
const SERVE_CACHE_MS = 30_000;
let serveCache: { at: number; port: number; info: TailscaleServeInfo | null } | null = null;

/** The HTTPS front end in front of the daemon, if `tailscale serve` is running one. Best effort. */
export async function findTailscaleServe(targetPort: number): Promise<TailscaleServeInfo | null> {
  if (serveCache && serveCache.port === targetPort && Date.now() - serveCache.at < SERVE_CACHE_MS) return serveCache.info;
  let info: TailscaleServeInfo | null = null;
  for (const bin of TAILSCALE_BINARIES) {
    if (bin.startsWith('/') && !fs.existsSync(bin)) continue;
    try {
      const res = await run(bin, ['serve', 'status', '--json'], { timeoutMs: 2500 });
      if (res.code !== 0) continue;
      info = parseServeStatus(res.stdout, targetPort);
      if (info) break;
    } catch {
      // Not installed here or not running: try the next location.
    }
  }
  serveCache = { at: Date.now(), port: targetPort, info };
  return info;
}

export async function detectTailscale(): Promise<TailscaleInfo> {
  const ip = findTailscaleIp();
  if (!ip) return { detected: false, ip: null, dnsName: null };
  return { detected: true, ip, dnsName: await findTailscaleDnsName() };
}

/**
 * Exposes the loopback-only daemon on one extra local address by piping TCP
 * to 127.0.0.1. The daemon itself never binds a routable interface, and the
 * extra address can come and go (Tailscale connects late, the setting is
 * toggled) without restarting the HTTP server.
 */
export class Forwarder {
  private server: net.Server | null = null;
  private boundTo: string | null = null;

  constructor(
    private readonly targetPort: number,
    private readonly label: string,
  ) {}

  get address(): string | null {
    return this.boundTo;
  }

  async set(address: string | null): Promise<void> {
    if (address === this.boundTo) return;
    await this.stop();
    if (!address) return;
    await new Promise<void>((resolve) => {
      const server = net.createServer((socket) => {
        const upstream = net.connect(this.targetPort, '127.0.0.1');
        socket.pipe(upstream).pipe(socket);
        const close = () => {
          socket.destroy();
          upstream.destroy();
        };
        socket.on('error', close);
        upstream.on('error', close);
      });
      server.once('error', (err) => {
        log.warn(`${this.label}: cannot listen on ${address}:${this.targetPort}: ${err.message}`);
        resolve();
      });
      server.listen(this.targetPort, address, () => {
        this.server = server;
        this.boundTo = address;
        log.info(`${this.label}: listening on ${address}:${this.targetPort}`);
        resolve();
      });
    });
  }

  async stop(): Promise<void> {
    const server = this.server;
    this.server = null;
    this.boundTo = null;
    if (!server) return;
    await new Promise<void>((resolve) => server.close(() => resolve()));
  }
}
