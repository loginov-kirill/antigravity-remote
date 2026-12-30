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
