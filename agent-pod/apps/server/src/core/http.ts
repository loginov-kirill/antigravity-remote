import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import fastifyStatic from '@fastify/static';
import fastifyWebsocket from '@fastify/websocket';
import Fastify, { type FastifyInstance, type FastifyRequest } from 'fastify';
import type { WebSocket } from 'ws';
import {
  API_PREFIX,
  PROTOCOL_VERSION,
  WS_EVENTS_PATH,
  type ApiError,
  type ClientEvent,
  type HostInfo,
  type PingResponse,
  type ServerFrame,
  type Snapshot,
  PRODUCT_NAME,
} from '@pod/protocol';
import { HttpError, errorMessage } from '../util/errors.ts';
import { run } from '../util/exec.ts';
import { Auth } from './auth.ts';
import type { BusClient } from './bus.ts';
import type { AppContext } from './context.ts';
import { createLogger } from './log.ts';

const log = createLogger('http');

let claudeCache: { at: number; value: HostInfo['claude'] } | null = null;

/**
 * Whether Claude Code has something to authenticate with. `claude --version`
 * succeeds on a signed-out install, so without this the setup checklist tells
 * people the prerequisite is met and their first session then dies.
 *
 * Three places a login can live, and on macOS it is the Keychain rather than
 * the credentials file, so checking only the file reports every signed-in Mac
 * user as signed out. Returns null when none of the probes can tell.
 */
async function detectClaudeLogin(env: NodeJS.ProcessEnv): Promise<boolean | null> {
  if (env.ANTHROPIC_API_KEY || env.CLAUDE_CODE_OAUTH_TOKEN) return true;
  const home = env.HOME ?? os.homedir();
  try {
    if (home && fs.existsSync(path.join(home, '.claude', '.credentials.json'))) return true;
  } catch {
    // An unreadable home folder tells us nothing either way.
  }
  if (process.platform !== 'darwin') return false;
  try {
    // Reads only the item's metadata, so it neither unlocks the Keychain nor
    // shows the "wants to access" prompt.
    const found = await run('/usr/bin/security', ['find-generic-password', '-s', 'Claude Code-credentials'], {
      env,
      timeoutMs: 4000,
    });
    return found.code === 0;
  } catch {
    return null;
  }
}

/** Locate the user's installed Claude Code CLI and read its version. */
export async function detectClaude(env: NodeJS.ProcessEnv): Promise<HostInfo['claude']> {
  const maxAge = claudeCache?.value.found ? 60_000 : 5_000;
  if (claudeCache && Date.now() - claudeCache.at < maxAge) return claudeCache.value;
  let value: HostInfo['claude'] = { found: false, path: null, version: null, signedIn: null };
  const explicit = env.POD_CLAUDE_PATH;
  try {
    let found: string | null = explicit && fs.existsSync(explicit) ? explicit : null;
    if (!found) {
      const which = await run('/usr/bin/which', ['claude'], { env, timeoutMs: 4000 });
      found = which.code === 0 ? which.stdout.trim().split('\n')[0] || null : null;
    }
    if (found) {
      const ver = await run(found, ['--version'], { env, timeoutMs: 8000 });
      value = {
        found: true,
        path: found,
        version: ver.code === 0 ? ver.stdout.trim().split(' ')[0] || null : null,
        signedIn: await detectClaudeLogin(env),
      };
    }
  } catch (err) {
    log.warn('Claude Code detection failed', err);
  }
  claudeCache = { at: Date.now(), value };
  return value;
}

export async function buildHostInfo(ctx: AppContext): Promise<HostInfo> {
  const host: HostInfo = {
    name: ctx.config.hostName,
    platform: process.platform,
    podVersion: ctx.config.version,
    protocolVersion: PROTOCOL_VERSION,
    claude: await detectClaude(ctx.env),
    remote: ctx.network.info(),
  };
  try {
    host.antigravity = ctx.services.antigravity.info();
  } catch {
    // The module is not part of this app.
  }
  return host;
}

export async function buildSnapshot(ctx: AppContext): Promise<Snapshot> {
  const safe = <T>(fn: () => T, fallback: T): T => {
    try {
      return fn();
    } catch {
      return fallback;
    }
  };
  return {
    host: await buildHostInfo(ctx),
    settings: ctx.db.settings,
    projects: ctx.db.projects.all(),
    workspaces: ctx.db.workspaces.all(),
    sessions: ctx.db.sessions.all(),
    requests: [...safe(() => ctx.services.sessions.pendingRequests(), []), ...safe(() => ctx.services.antigravity.pendingRequests(), [])],
    automations: ctx.db.automations.all(),
    terminals: safe(() => ctx.services.terminals.list(), []),
    account: safe(() => ctx.services.sessions.account(), null),
    eventSeq: ctx.bus.currentSeq,
  };
}

/** How long a fresh socket has to send its `auth` frame. */
export const AUTH_WINDOW_MS = 15_000;
/** How often the daemon pings a connected client. */
const HEARTBEAT_INTERVAL_MS = 30_000;

/**
 * Keep a socket honest. The daemon pings at the protocol level and a peer that
 * misses two pings in a row is dropped: a laptop that slept or a phone that
 * changed network leaves a socket that looks open to both sides but carries
 * nothing, and the client reopens as soon as its own watchdog notices.
 * Returns the stop function for the close handler.
 */
export function keepAlive(socket: WebSocket, intervalMs = HEARTBEAT_INTERVAL_MS): () => void {
  let missed = 0;
  const onPong = () => {
    missed = 0;
  };
  socket.on('pong', onPong);
  // Anything the peer sends proves it is there, pongs included.
  socket.on('message', onPong);
  const timer = setInterval(() => {
    if (missed >= 2) {
      socket.terminate();
      return;
    }
    missed += 1;
    try {
      socket.ping();
    } catch {
      socket.terminate();
    }
  }, intervalMs);
  // A heartbeat must never be the reason the daemon stays alive.
  timer.unref?.();
  return () => {
    clearInterval(timer);
    socket.off('pong', onPong);
    socket.off('message', onPong);
  };
}

/**
 * Wait for the first frame of a WebSocket and check that it is a valid
 * `auth` frame. Resolves false (and closes the socket with 4401) otherwise.
 * Browsers cannot set headers on a WebSocket, and a token in the URL would
 * end up in logs, so the token travels in the first message instead.
 */
export function authenticateSocket(socket: WebSocket, auth: Auth, timeoutMs = AUTH_WINDOW_MS): Promise<boolean> {
  return new Promise((resolve) => {
    const timer = setTimeout(() => finish(false), timeoutMs);
    const finish = (ok: boolean) => {
      clearTimeout(timer);
      socket.off('message', onMessage);
      socket.off('close', onClose);
      if (!ok) socket.close(4401, 'unauthorized');
      resolve(ok);
    };
    const onClose = () => finish(false);
    const onMessage = (raw: Buffer) => {
      try {
        const frame = JSON.parse(raw.toString('utf8')) as { type?: string; token?: string };
        finish(frame.type === 'auth' && auth.verify(frame.token));
      } catch {
        finish(false);
      }
    };
    socket.once('message', onMessage);
    socket.once('close', onClose);
  });
}

function isPublicPath(url: string): boolean {
  const pathOnly = url.split('?')[0] ?? '';
  return pathOnly === `${API_PREFIX}/ping`;
}

/**
 * Scripts, styles, fonts and images come from the daemon itself. Sockets go
 * back to the same host. Frames stay open to http and https because the
 * preview panel shows the user's own dev servers on other ports.
 */
export function contentSecurityPolicy(host: string | undefined): string {
  // The Host header passed the allowlist before this runs. Keep only what a host may contain.
  const safeHost = host && /^[A-Za-z0-9.\-:[\]]+$/.test(host) ? host : null;
  const sockets = safeHost ? ` ws://${safeHost} wss://${safeHost}` : '';
  return [
    "default-src 'self'",
    "script-src 'self'",
    "style-src 'self' 'unsafe-inline'",
    "img-src 'self' data: blob:",
    "font-src 'self' data:",
    `connect-src 'self'${sockets}`,
    "worker-src 'self' blob:",
    'frame-src http: https:',
    "object-src 'none'",
    "base-uri 'none'",
    "form-action 'none'",
    "frame-ancestors 'none'",
  ].join('; ');
}

export async function createHttpServer(ctx: AppContext): Promise<FastifyInstance> {
  const app = Fastify({
    logger: false,
    bodyLimit: 48 * 1024 * 1024, // image attachments travel as base64
    forceCloseConnections: true,
  });

  await app.register(fastifyWebsocket, { options: { maxPayload: 48 * 1024 * 1024 } });

  // Guard 1: the request must be addressed to a host we actually serve.
  // Guard 2: a browser Origin, when present, must be one of those hosts too.
  // Guard 3: every API route except ping needs the pairing token.
  app.addHook('onRequest', async (req: FastifyRequest) => {
    // A client that labels an empty request as JSON would be refused by the
    // body parser. Routes such as push or interrupt take no body, so treat
    // "JSON with nothing in it" as "no body".
    const length = req.headers['content-length'];
    if ((length === undefined || length === '0') && req.headers['transfer-encoding'] === undefined) {
      delete req.headers['content-type'];
    }
    if (!ctx.network.isAllowedHost(req.headers.host)) {
      throw new HttpError(403, 'host_not_allowed', `This address is not enabled for ${PRODUCT_NAME}`);
    }
    if (!ctx.network.isAllowedOrigin(req.headers.origin)) {
      throw new HttpError(403, 'origin_not_allowed', 'Cross-origin requests are not allowed');
    }
    const url = req.raw.url ?? '';
    if (url.startsWith(`${API_PREFIX}/`) && !isPublicPath(url)) {
      if (!ctx.auth.verify(Auth.fromHeader(req.headers.authorization))) {
        throw new HttpError(401, 'unauthorized', 'Pairing token required');
      }
    }
  });

  // Headers for everything the daemon serves. The policy matters most for the
  // conversation view: agent output is untrusted text, and without it a reply
  // could make the page fetch a remote image and leak data in the address.
  app.addHook('onSend', async (req, reply, payload) => {
    reply.header('X-Content-Type-Options', 'nosniff');
    reply.header('Referrer-Policy', 'no-referrer');
    reply.header('X-Frame-Options', 'DENY');
    reply.header('Cross-Origin-Opener-Policy', 'same-origin');
    reply.header('Content-Security-Policy', contentSecurityPolicy(req.headers.host));
    return payload;
  });

  app.setErrorHandler((err, _req, reply) => {
    const status = err instanceof HttpError ? err.status : ((err as { statusCode?: number }).statusCode ?? 500);
    const code =
      err instanceof HttpError ? err.code : status === 400 ? 'bad_request' : status === 404 ? 'not_found' : 'internal';
    if (status >= 500) log.error('Request failed', err);
    const body: ApiError = { error: { code, message: errorMessage(err) } };
    void reply.status(status).send(body);
  });

  app.setNotFoundHandler((req, reply) => {
    const url = req.raw.url ?? '';
    // Client-side routes fall back to the app shell; unknown API paths stay 404.
    // A missing file must stay a 404: answering a script or style request with
    // the page would only produce a confusing blank screen.
    const pathname = url.split('?')[0] ?? '';
    const looksLikeFile = pathname.startsWith('/assets/') || /\.[A-Za-z0-9]{1,8}$/.test(pathname);
    if (
      ctx.config.webDist &&
      req.method === 'GET' &&
      !looksLikeFile &&
      !url.startsWith(API_PREFIX) &&
      !url.startsWith('/ws/')
    ) {
      return reply
        .type('text/html')
        .header('Cache-Control', 'no-cache')
        .send(fs.readFileSync(path.join(ctx.config.webDist, 'index.html')));
    }
    const body: ApiError = { error: { code: 'not_found', message: 'Not found' } };
    return reply.status(404).send(body);
  });

  app.get(`${API_PREFIX}/ping`, async (req): Promise<PingResponse> => {
    return {
      ok: true,
      name: 'agent-pod',
      podVersion: ctx.config.version,
      protocolVersion: PROTOCOL_VERSION,
      requiresAuth: !ctx.auth.verify(Auth.fromHeader(req.headers.authorization)),
      hostName: ctx.config.hostName,
    };
  });

  app.get(`${API_PREFIX}/state`, async () => buildSnapshot(ctx));

  // A rotated token must cut off sockets that were opened with the old one.
  const offRotate = ctx.auth.onRotate(() => ctx.bus.closeAll(4401, 'token rotated'));
  app.addHook('onClose', async () => {
    offRotate();
  });

  app.get(WS_EVENTS_PATH, { websocket: true }, (socket: WebSocket) => {
    const stopHeartbeat = keepAlive(socket);
    const client: BusClient = {
      id: Math.random().toString(36).slice(2),
      subscriptions: new Set(),
      send: (frame: ServerFrame) => {
        if (socket.readyState === socket.OPEN) socket.send(JSON.stringify(frame));
      },
      close: (code, reason) => socket.close(code, reason),
    };
    let authed = false;
    // Wide enough for a phone on a slow network to get its first frame through:
    // a client that is refused here reconnects, which costs more than waiting.
    const authTimer = setTimeout(() => {
      if (!authed) socket.close(4401, 'unauthorized');
    }, AUTH_WINDOW_MS);

    // One listener from the first frame on. Clients send `subscribe` right
    // behind `auth`, and several frames can arrive in the same tick, so a
    // listener attached only after the auth check would miss them.
    socket.on('message', (raw: Buffer) => {
      let event: ClientEvent;
      try {
        event = JSON.parse(raw.toString('utf8')) as ClientEvent;
      } catch {
        if (!authed) socket.close(4401, 'unauthorized');
        return;
      }
      if (!authed) {
        if (event.type !== 'auth' || !ctx.auth.verify(event.token)) {
          socket.close(4401, 'unauthorized');
          return;
        }
        authed = true;
        clearTimeout(authTimer);
        void (async () => {
          // Snapshot first, then join the broadcast, so no event is missed or duplicated.
          const snapshot = await buildSnapshot(ctx);
          if (socket.readyState !== socket.OPEN) return;
          client.send({ seq: snapshot.eventSeq, event: { type: 'hello', snapshot } });
          ctx.bus.addClient(client);
        })();
        return;
      }
      if (event.type === 'subscribe') client.subscriptions.add(event.sessionId);
      else if (event.type === 'unsubscribe') client.subscriptions.delete(event.sessionId);
      else if (event.type === 'ping') client.send({ seq: ctx.bus.currentSeq, event: { type: 'pong' } });
    });
    const drop = () => {
      clearTimeout(authTimer);
      stopHeartbeat();
      ctx.bus.removeClient(client);
    };
    socket.on('close', drop);
    socket.on('error', drop);
  });

  if (ctx.config.webDist) {
    await app.register(fastifyStatic, {
      root: ctx.config.webDist,
      // Look files up per request, so a rebuilt web app is served without a daemon restart.
      wildcard: true,
      // The cache header is set below, per file.
      cacheControl: false,
      setHeaders: (res, filePath) => {
        // Hashed assets are immutable; the shell must always be fresh.
        res.setHeader(
          'Cache-Control',
          filePath.includes(`${path.sep}assets${path.sep}`) ? 'public, max-age=31536000, immutable' : 'no-cache',
        );
      },
    });
  } else {
    app.get('/', async (_req, reply) =>
      reply
        .type('text/plain')
        .send(`${PRODUCT_NAME} daemon is running. The web app is not built yet: run "npm run build" or use "npm run dev".`),
    );
  }

  return app;
}
