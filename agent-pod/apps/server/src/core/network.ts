import type { RemoteAccessInfo } from '@pod/protocol';
import type { Config } from './config.ts';
import type { Db } from './db.ts';
import { createLogger } from './log.ts';
import { detectTailscale, findLanIp, Forwarder, type TailscaleInfo } from './net.ts';

const log = createLogger('network');

/**
 * Owns which addresses reach the daemon. The HTTP server itself only ever
 * binds 127.0.0.1; Tailscale and LAN exposure are opt-in forwarders that
 * follow the settings and the addresses the machine currently has.
 */
export class Network {
  private tailscale: TailscaleInfo = { detected: false, ip: null, dnsName: null };
  private lanIp: string | null = null;
  private readonly tsForwarder: Forwarder;
  private readonly lanForwarder: Forwarder;
  private timer: NodeJS.Timeout | null = null;
  private readonly extraHosts: string[];

  constructor(
    private readonly config: Config,
    private readonly db: Db,
    private readonly onChange: () => void,
  ) {
    this.tsForwarder = new Forwarder(config.port, 'tailscale');
    this.lanForwarder = new Forwarder(config.port, 'lan');
    this.extraHosts = (process.env.POD_ALLOWED_HOSTS ?? '')
      .split(',')
      .map((h) => h.trim().toLowerCase())
      .filter(Boolean);
  }

  async start(): Promise<void> {
    await this.refresh();
    // Tailscale often connects after login; keep following it.
    this.timer = setInterval(() => void this.refresh(), 20_000);
    this.timer.unref();
  }

  async stop(): Promise<void> {
    if (this.timer) clearInterval(this.timer);
    await Promise.all([this.tsForwarder.stop(), this.lanForwarder.stop()]);
  }

  /** Re-read interfaces and settings, then reconcile the forwarders. */
  async refresh(): Promise<void> {
    const before = JSON.stringify(this.info());
    try {
      this.tailscale = await detectTailscale();
      this.lanIp = findLanIp();
      const { remoteAccess, lanAccess } = this.db.settings;
      await this.tsForwarder.set(remoteAccess ? this.tailscale.ip : null);
      await this.lanForwarder.set(lanAccess ? this.lanIp : null);
    } catch (err) {
      log.warn('Network refresh failed', err);
    }
    if (JSON.stringify(this.info()) !== before) this.onChange();
  }

  info(): RemoteAccessInfo {
    const port = this.config.port;
    const urls: RemoteAccessInfo['urls'] = [{ kind: 'local', url: `http://127.0.0.1:${port}` }];
    if (this.tsForwarder.address) {
      if (this.tailscale.dnsName) urls.push({ kind: 'tailscale', url: `http://${this.tailscale.dnsName}:${port}` });
      urls.push({ kind: 'tailscale', url: `http://${this.tsForwarder.address}:${port}` });
    }
    if (this.lanForwarder.address) {
      urls.push({ kind: 'lan', url: `http://${this.lanForwarder.address}:${port}` });
    }
    return {
      enabled: Boolean(this.tsForwarder.address || this.lanForwarder.address),
      port,
      urls,
      tailscale: this.tailscale,
    };
  }

  /**
   * Hostnames a request may be addressed to. This is the DNS-rebinding
   * defence: a page on evil.example that resolves to 127.0.0.1 still sends
   * `Host: evil.example` and is refused. It is not authentication.
   */
  isAllowedHost(hostHeader: string | undefined): boolean {
    if (!hostHeader) return false;
    const host = hostHeader.trim().toLowerCase().replace(/:\d+$/, '').replace(/^\[|\]$/g, '');
    if (host === '127.0.0.1' || host === 'localhost' || host === '::1') return true;
    if (this.tsForwarder.address) {
      if (host === this.tsForwarder.address) return true;
      if (this.tailscale.dnsName && host === this.tailscale.dnsName.toLowerCase()) return true;
      // Short MagicDNS name, e.g. "macbook".
      if (this.tailscale.dnsName && host === this.tailscale.dnsName.split('.')[0]?.toLowerCase()) return true;
    }
    if (this.lanForwarder.address && host === this.lanForwarder.address) return true;
    return this.extraHosts.includes(host);
  }

  /** Same rule applied to an Origin header, which carries a scheme. */
  isAllowedOrigin(origin: string | undefined): boolean {
    if (!origin) return true; // Non-browser clients send no Origin.
    try {
      return this.isAllowedHost(new URL(origin).host);
    } catch {
      return false;
    }
  }
}
