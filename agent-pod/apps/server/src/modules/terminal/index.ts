import type { FastifyInstance, FastifyRequest } from 'fastify';
import type { WebSocket } from 'ws';
import { z } from 'zod';
import { API_PREFIX, WS_TERMINAL_PATH, type TerminalClientFrame, type TerminalInfo } from '@pod/protocol';
import type { AppContext, PodModule } from '../../core/context.ts';
import { authenticateSocket, keepAlive } from '../../core/http.ts';
import { createLogger } from '../../core/log.ts';
import { badRequest, notFound } from '../../util/errors.ts';
import { TerminalManager } from './manager.ts';

const log = createLogger('terminal');

/** Keystrokes and pastes are small. Anything larger than this is not terminal input. */
const MAX_CLIENT_FRAME_BYTES = 1024 * 1024;
/** Frames a client may send ahead of the handshake result. */
const MAX_HELD_FRAMES = 16;

const createTerminalBody = z.object({
  cols: z.number(),
  rows: z.number(),
  kind: z.enum(['shell', 'claude']).nullish(),
  sessionId: z.string().min(1).max(200).nullish(),
});

// The module object is shared, the state is not: tests boot several apps in one process.
const managers = new WeakMap<AppContext, TerminalManager>();

function parseClientFrame(raw: Buffer): TerminalClientFrame | null {
  if (raw.length > MAX_CLIENT_FRAME_BYTES) return null;
  let value: unknown;
  try {
    value = JSON.parse(raw.toString('utf8'));
  } catch {
    return null;
  }
  if (!value || typeof value !== 'object') return null;
  const frame = value as Record<string, unknown>;
  if (frame.type === 'input' && typeof frame.data === 'string') {
    return { type: 'input', data: frame.data };
  }
  if (
    frame.type === 'resize' &&
    typeof frame.cols === 'number' &&
    typeof frame.rows === 'number' &&
    Number.isFinite(frame.cols) &&
    Number.isFinite(frame.rows)
  ) {
    return { type: 'resize', cols: frame.cols, rows: frame.rows };
  }
  return null;
}

function serveSocket(socket: WebSocket, id: string, manager: TerminalManager, ctx: AppContext): void {
  // ws can deliver several frames in one tick, before the handshake promise
  // has resolved. Frames that follow the auth frame are held until then,
  // otherwise the first resize or keystrokes of a quick client would be lost.
  const held: Buffer[] = [];
  let onFrame: ((raw: Buffer) => void) | null = null;
  let sawAuthFrame = false;
  const stopHeartbeat = keepAlive(socket);
  socket.on('close', stopHeartbeat);
  socket.on('message', (raw: Buffer) => {
    if (!sawAuthFrame) {
      // The first frame belongs to authenticateSocket.
      sawAuthFrame = true;
      return;
    }
    if (onFrame) onFrame(raw);
    else if (held.length < MAX_HELD_FRAMES && raw.length <= MAX_CLIENT_FRAME_BYTES) held.push(raw);
  });
  socket.on('error', (err) => log.debug('Terminal socket error', err));

  void authenticateSocket(socket, ctx.auth).then((ok) => {
    if (!ok || socket.readyState !== socket.OPEN) return;
    const terminal = manager.get(id);
    if (!terminal) {
      socket.close(4404, 'terminal not found');
      return;
    }
    // Detaching is all a disconnect does. The process keeps running for the
    // other clients, or for this one when it comes back.
    socket.on('close', terminal.attach(socket));
    onFrame = (raw) => {
      const frame = parseClientFrame(raw);
      if (!frame) return;
      if (frame.type === 'input') terminal.write(frame.data);
      else if (frame.type === 'resize') manager.resize(terminal, frame.cols, frame.rows);
    };
    for (const raw of held.splice(0)) onFrame(raw);
  });
}

function registerRoutes(app: FastifyInstance, ctx: AppContext, manager: TerminalManager): void {
  app.get(`${API_PREFIX}/terminals`, async (): Promise<TerminalInfo[]> => manager.list());

  app.post(`${API_PREFIX}/workspaces/:id/terminals`, async (req): Promise<TerminalInfo> => {
    const { id } = req.params as { id: string };
    const workspace = ctx.db.workspaces.require(id);
    const parsed = createTerminalBody.safeParse(req.body);
    if (!parsed.success) {
      const detail = parsed.error.issues
        .map((issue) => `${issue.path.join('.') || 'body'}: ${issue.message}`)
        .join(', ');
      throw badRequest(`Invalid terminal request (${detail})`);
    }
    const { cols, rows, kind, sessionId } = parsed.data;
    return manager.create(workspace, {
      cols,
      rows,
      ...(kind ? { kind } : {}),
      ...(sessionId ? { sessionId } : {}),
    });
  });

  app.delete(`${API_PREFIX}/terminals/:id`, async (req): Promise<{ ok: true }> => {
    const { id } = req.params as { id: string };
    if (!manager.remove(id)) throw notFound('Terminal');
    return { ok: true };
  });

  // The token is only ever read from the first frame. Nothing here looks at the query string.
  app.get(`${WS_TERMINAL_PATH}/:id`, { websocket: true }, (socket: WebSocket, req: FastifyRequest) => {
    const { id } = req.params as { id?: string };
    serveSocket(socket, id ?? '', manager, ctx);
  });
}

export const terminalModule: PodModule = {
  name: 'terminal',

  register(app, ctx) {
    const manager = new TerminalManager(ctx);
    managers.set(ctx, manager);
    ctx.services.terminals = {
      list: () => manager.list(),
      closeForWorkspace: (workspaceId) => manager.closeForWorkspace(workspaceId),
    };
    registerRoutes(app, ctx, manager);
  },

  start(ctx) {
    managers.get(ctx)?.start();
  },

  async stop(ctx) {
    await managers.get(ctx)?.stop();
  },
};
