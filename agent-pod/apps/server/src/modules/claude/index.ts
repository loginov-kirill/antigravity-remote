import os from 'node:os';
import type { AppContext, PodModule } from '../../core/context.ts';
import { detectClaude } from '../../core/http.ts';
import { SessionManager } from './manager.ts';
import { registerRoutes } from './routes.ts';
import { realSdk } from './sdk.ts';
import type { ClaudeDeps } from './types.ts';

/** A process with nothing to do is closed after this long and resumed on the next message. */
const IDLE_CLOSE_MS = 15 * 60_000;

// One manager per running app, so tests that boot several apps in a row do not share state.
const managers = new WeakMap<AppContext, SessionManager>();

/**
 * Build the module. Tests pass a scripted SDK through `overrides`; the app
 * itself uses the installed Claude Code through the Agent SDK.
 */
export function createClaudeModule(overrides: Partial<ClaudeDeps> = {}): PodModule {
  return {
    name: 'claude',

    register(app, ctx) {
      const deps: ClaudeDeps = {
        sdk: realSdk,
        detectClaude,
        idleMs: IDLE_CLOSE_MS,
        homeDir: os.homedir(),
        ...overrides,
      };
      const manager = new SessionManager(ctx, deps);
      managers.set(ctx, manager);

      // Plain functions rather than the instance, so callers may pass the methods around freely.
      ctx.services.sessions = {
        create: (body, opts) => manager.create(body, opts),
        send: (sessionId, body) => manager.send(sessionId, body),
        interrupt: (sessionId) => manager.interrupt(sessionId),
        shutdown: (sessionId) => manager.shutdown(sessionId),
        pendingRequests: () => manager.pendingRequests(),
        account: () => manager.account(),
        oneShot: (opts) => manager.oneShot(opts),
      };

      registerRoutes(app, manager, ctx);

      // Before the server listens: nothing from the previous run may look alive to the first client.
      manager.recover();
    },

    start(ctx) {
      managers.get(ctx)?.start();
    },

    async stop(ctx) {
      await managers.get(ctx)?.stop();
    },
  };
}

/** The manager behind a running app. For tests that need to look inside. */
export function managerOf(ctx: AppContext): SessionManager | undefined {
  return managers.get(ctx);
}

/** Claude Code sessions: the real CLI, driven through the Agent SDK. */
export const claudeModule: PodModule = createClaudeModule();
