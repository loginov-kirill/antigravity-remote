import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';

interface TokenFile {
  token: string;
  rotatedAt: number;
}

/**
 * The pairing token: 32 random bytes, hex encoded, stored with 0600
 * permissions. Every API call and every WebSocket must present it, loopback
 * included, so a web page open in the local browser cannot drive the daemon.
 */
export class Auth {
  private current: TokenFile;
  private readonly file: string;
  private readonly rotateListeners = new Set<() => void>();

  constructor(dataDir: string) {
    this.file = path.join(dataDir, 'token.json');
    this.current = this.load();
  }

  private load(): TokenFile {
    try {
      const parsed = JSON.parse(fs.readFileSync(this.file, 'utf8')) as Partial<TokenFile>;
      if (typeof parsed.token === 'string' && /^[a-f0-9]{64}$/.test(parsed.token)) {
        return { token: parsed.token, rotatedAt: Number(parsed.rotatedAt) || Date.now() };
      }
    } catch {
      // Missing or unreadable: mint a new one below.
    }
    return this.write(Auth.mint());
  }

  private static mint(): string {
    // randomBytes throws when the CSPRNG is unavailable; we never fall back to a weaker source.
    return crypto.randomBytes(32).toString('hex');
  }

  private write(token: string): TokenFile {
    const value: TokenFile = { token, rotatedAt: Date.now() };
    fs.mkdirSync(path.dirname(this.file), { recursive: true, mode: 0o700 });
    const tmp = `${this.file}.${process.pid}.tmp`;
    fs.writeFileSync(tmp, JSON.stringify(value), { mode: 0o600 });
    fs.renameSync(tmp, this.file);
    fs.chmodSync(this.file, 0o600);
    return value;
  }

  get token(): string {
    return this.current.token;
  }

  get rotatedAt(): number {
    return this.current.rotatedAt;
  }

  /** Short, non-secret fingerprint for display. */
  get preview(): string {
    return `${this.current.token.slice(0, 4)}...${this.current.token.slice(-4)}`;
  }

  /**
   * Invalidates every paired device. Listeners drop the connections that were
   * opened with the old token, so rotation takes effect at once and not at
   * the next reconnect.
   */
  rotate(): void {
    this.current = this.write(Auth.mint());
    for (const listener of this.rotateListeners) {
      try {
        listener();
      } catch {
        // One failing listener must not keep the others from running.
      }
    }
  }

  onRotate(listener: () => void): () => void {
    this.rotateListeners.add(listener);
    return () => this.rotateListeners.delete(listener);
  }

  verify(candidate: string | null | undefined): boolean {
    if (!candidate) return false;
    const a = Buffer.from(candidate);
    const b = Buffer.from(this.current.token);
    if (a.length !== b.length) return false;
    return crypto.timingSafeEqual(a, b);
  }

  /** Pull a bearer token out of an Authorization header value. */
  static fromHeader(header: string | undefined): string | null {
    if (!header) return null;
    const match = /^Bearer\s+(\S+)$/i.exec(header.trim());
    return match?.[1] ?? null;
  }
}
