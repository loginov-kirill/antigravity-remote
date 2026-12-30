import type { AntigravityClientInfo } from '@pod/protocol';
import WebSocket from 'ws';
import { createLogger } from '../../core/log.ts';
import { discoverProfiles, liveProfilePorts, readPortFile, type ProfileDiscoveryOptions } from './profiles.ts';

const log = createLogger('antigravity-cdp');

const HTTP_TIMEOUT_MS = 2_500;
const COMMAND_TIMEOUT_MS = 8_000;
const CONNECT_TIMEOUT_MS = 4_000;
const MAX_STICKY_BINDINGS = 400;

export interface CdpTarget {
  id: string;
  type: string;
  title: string;
  url: string;
  webSocketDebuggerUrl: string;
  profileId?: string;
  port?: number;
}

export interface WindowRouteHint {
  conversationId?: string | null;
  projectId?: string | null;
}

/** The DevTools port of the first readable port file. Null when not running. */
export function readDevToolsPort(portFiles: string[]): number | null {
  for (const file of portFiles) {
    const port = readPortFile(file);
    if (port) return port;
  }
  return null;
}

/** A page of the app: a loopback address served by its own language server, not a plugin frame. */
export function isAppPage(target: Pick<CdpTarget, 'type' | 'url'>): boolean {
  if (target.type !== 'page') return false;
  if (target.url.startsWith('devtools://') || target.url.startsWith('plugin://')) return false;
  try {
    const url = new URL(target.url);
    return (url.protocol === 'https:' || url.protocol === 'http:') && (url.hostname === '127.0.0.1' || url.hostname === 'localhost');
  } catch {
    return false;
  }
}

/** Prefer the page that shows a conversation, then the one that names the app. */
export function pickAppPage(targets: CdpTarget[]): CdpTarget | null {
  const pages = targets.filter(isAppPage);
  return (
    pages.find((t) => /^\/c\//.test(new URL(t.url).pathname)) ??
    pages.find((t) => /antigravity/i.test(t.title)) ??
    pages[0] ??
    null
  );
}

export async function listTargets(port: number): Promise<CdpTarget[]> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), HTTP_TIMEOUT_MS);
  try {
    const res = await fetch(`http://127.0.0.1:${port}/json`, { signal: controller.signal });
    if (!res.ok) return [];
    const list = (await res.json()) as unknown;
    if (!Array.isArray(list)) return [];
    return list
      .filter((t): t is CdpTarget => Boolean(t && typeof t === 'object' && typeof (t as CdpTarget).webSocketDebuggerUrl === 'string'))
      .map((t) => ({
        id: t.id ?? '',
        type: t.type ?? '',
        title: t.title ?? '',
        url: t.url ?? '',
        webSocketDebuggerUrl: t.webSocketDebuggerUrl,
        port,
      }));
  } catch (err) {
    log.debug('DevTools target list failed', err);
    return [];
  } finally {
    clearTimeout(timer);
  }
}

interface Waiter {
  resolve(value: unknown): void;
  reject(err: Error): void;
  timer: NodeJS.Timeout;
}

/**
 * One connection to a page of the app. Opened for one action and closed
 * right after: a connection kept open across the app's own reloads only
 * ever looked alive.
 */
export class CdpSession {
  private nextId = 1;
  private readonly waiters = new Map<number, Waiter>();
  private closed = false;

  private constructor(private readonly socket: WebSocket) {
    socket.on('message', (raw: Buffer) => {
      let frame: { id?: number; result?: unknown; error?: { message?: string } };
      try {
        frame = JSON.parse(raw.toString('utf8')) as typeof frame;
      } catch {
        return;
      }
      if (typeof frame.id !== 'number') return;
      const waiter = this.waiters.get(frame.id);
      if (!waiter) return;
      this.waiters.delete(frame.id);
      clearTimeout(waiter.timer);
      if (frame.error) waiter.reject(new Error(frame.error.message ?? 'DevTools command failed'));
      else waiter.resolve(frame.result);
    });
    const fail = (reason: string) => {
      this.closed = true;
      for (const [id, waiter] of this.waiters) {
        this.waiters.delete(id);
        clearTimeout(waiter.timer);
        waiter.reject(new Error(reason));
      }
    };
    socket.on('close', () => fail('The connection to the app closed'));
    socket.on('error', (err: Error) => fail(err.message));
  }

  static connect(url: string): Promise<CdpSession> {
    return new Promise((resolve, reject) => {
      const socket = new WebSocket(url, { perMessageDeflate: false, maxPayload: 64 * 1024 * 1024 });
      const timer = setTimeout(() => {
        socket.terminate();
        reject(new Error('Could not connect to the app window in time'));
      }, CONNECT_TIMEOUT_MS);
      socket.once('open', () => {
        clearTimeout(timer);
        resolve(new CdpSession(socket));
      });
      socket.once('error', (err: Error) => {
        clearTimeout(timer);
        reject(err);
      });
    });
  }

  send<T = unknown>(method: string, params: Record<string, unknown> = {}, timeoutMs = COMMAND_TIMEOUT_MS): Promise<T> {
    if (this.closed) return Promise.reject(new Error('The connection to the app closed'));
    const id = this.nextId++;
    return new Promise<T>((resolve, reject) => {
      const timer = setTimeout(() => {
        this.waiters.delete(id);
        reject(new Error(`${method} did not finish in time`));
      }, timeoutMs);
      this.waiters.set(id, { resolve: resolve as (value: unknown) => void, reject, timer });
      this.socket.send(JSON.stringify({ id, method, params }), (err) => {
        if (!err) return;
        this.waiters.delete(id);
        clearTimeout(timer);
        reject(err);
      });
    });
  }

  /** Run JavaScript in the page and return its value. Promises are awaited. */
  async evaluate<T = unknown>(expression: string, timeoutMs = COMMAND_TIMEOUT_MS): Promise<T> {
    const result = await this.send<{
      result?: { value?: unknown; type?: string };
      exceptionDetails?: { text?: string; exception?: { description?: string } };
    }>('Runtime.evaluate', { expression, returnByValue: true, awaitPromise: true }, timeoutMs);
    if (result.exceptionDetails) {
      throw new Error(result.exceptionDetails.exception?.description ?? result.exceptionDetails.text ?? 'Script failed in the app window');
    }
    return result.result?.value as T;
  }

  close(): void {
    this.closed = true;
    try {
      this.socket.close();
    } catch {
      // Already closed.
    }
  }
}

/**
 * Multi-client window locator. Enumerates every live Antigravity profile on
 * this Mac, skips stale DevToolsActivePort files from closed profiles, and
 * scores windows per conversation so multi-account setups never hijack the
 * wrong window.
 */
export class CdpLocator {
  private readonly stickyProfileByChat = new Map<string, string>();
  private readonly discoveryOpts: ProfileDiscoveryOptions;

  constructor(portFiles: string[], homeDir?: string) {
    this.discoveryOpts = { portFiles, ...(homeDir ? { homeDir } : {}) };
  }

  clients(): AntigravityClientInfo[] {
    return discoverProfiles(this.discoveryOpts).map((profile) => ({
      id: profile.id,
      label: profile.label,
      running: profile.runningPid !== null || (profile.devToolsPort !== null && profile.runningPid === null && !profile.userDataDir.includes('Application Support')),
      account: profile.account,
    }));
  }

  ports(): { profileId: string; isPrimary: boolean; port: number }[] {
    const profiles = discoverProfiles(this.discoveryOpts);
    return liveProfilePorts(profiles).map(({ profile, port }) => ({
      profileId: profile.id,
      isPrimary: profile.isPrimary,
      port,
    }));
  }

  port(): number | null {
    return this.ports()[0]?.port ?? null;
  }

  private bindChat(conversationId: string, profileId: string): void {
    if (!conversationId || !profileId) return;
    this.stickyProfileByChat.set(conversationId, profileId);
    if (this.stickyProfileByChat.size > MAX_STICKY_BINDINGS) {
      const oldest = this.stickyProfileByChat.keys().next().value;
      if (oldest) this.stickyProfileByChat.delete(oldest);
    }
  }

  async rankedPages(hint: WindowRouteHint = {}): Promise<CdpTarget[]> {
    const endpoints = this.ports();
    if (!endpoints.length) return [];
    const lists = await Promise.all(
      endpoints.map(async (ep) => {
        const targets = await listTargets(ep.port);
        return targets
          .filter(isAppPage)
          .map((target) => ({ ...target, profileId: ep.profileId, port: ep.port, isPrimary: ep.isPrimary }));
      }),
    );
    const all = lists.flat();
    if (!all.length) return [];

    const convId = hint.conversationId?.trim() ?? '';
    const section = hint.projectId?.trim() ?? '';
    if (convId) {
      const owner = all.find((page) => page.url.includes(`/c/${convId}`) && page.profileId);
      if (owner?.profileId) this.bindChat(convId, owner.profileId);
    }
    const sticky = convId ? this.stickyProfileByChat.get(convId) : undefined;

    const score = (page: CdpTarget & { isPrimary: boolean }): number => {
      let value = 0;
      if (convId && page.url.includes(convId)) value += 10_000;
      if (section && section !== 'outside-of-project' && page.url.includes(section)) value += 5_000;
      if (sticky && page.profileId === sticky) value += 2_000;
      try {
        if (/^\/c\//.test(new URL(page.url).pathname)) value += 50;
      } catch {
        // Ignore malformed URL.
      }
      if (/antigravity/i.test(page.title)) value += 20;
      if (page.isPrimary) value += 10;
      return value;
    };

    return all
      .map((page, index) => ({ page, score: score(page), index }))
      .sort((a, b) => b.score - a.score || a.index - b.index)
      .map((entry) => entry.page);
  }

  async page(hint: WindowRouteHint = {}): Promise<CdpTarget | null> {
    const pages = await this.rankedPages(hint);
    return pages[0] ?? null;
  }

  /** The origins of all live app pages across all running profiles. */
  async pageOrigins(): Promise<string[]> {
    const origins: string[] = [];
    for (const target of await this.rankedPages()) {
      const url = new URL(target.url);
      const origin = `${url.protocol}//${url.hostname}:${url.port}`;
      if (!origins.includes(origin)) origins.push(origin);
    }
    return origins;
  }

  /** Open a connection to the best-ranked app window for this conversation/project. */
  async connect(hint: WindowRouteHint = {}): Promise<CdpSession> {
    if (!this.ports().length) throw new Error('Antigravity is not running');
    const pages = await this.rankedPages(hint);
    if (!pages.length) throw new Error('No Antigravity window is open');
    let lastError: Error | null = null;
    for (const page of pages) {
      try {
        const session = await CdpSession.connect(page.webSocketDebuggerUrl);
        if (hint.conversationId && page.profileId) {
          this.bindChat(hint.conversationId, page.profileId);
        }
        return session;
      } catch (err) {
        lastError = err instanceof Error ? err : new Error(String(err));
      }
    }
    throw lastError ?? new Error('Could not connect to any Antigravity window');
  }
}

/** A string as a JavaScript literal, for building expressions. */
export function jsString(value: string): string {
  return JSON.stringify(value);
}
