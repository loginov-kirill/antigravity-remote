import os from 'node:os';
import path from 'node:path';
import type { AppContext, PodModule } from '../../core/context.ts';
import { CdpBridge } from './bridge.ts';
import { AntigravityManager, type AntigravityDeps } from './manager.ts';
import { antigravityPaths } from './paths.ts';
import { registerRoutes } from './routes.ts';

// One manager per running app, so tests that boot several apps in a row do not share state.
const managers = new WeakMap<AppContext, AntigravityManager>();

/**
 * Build the module. Tests pass a fake bridge and a throwaway data folder
 * through `overrides`; the app itself reads the user's Antigravity folder and
 * drives the running desktop app.
 */
export function createAntigravityModule(overrides: Partial<AntigravityDeps> = {}): PodModule {
  return {
    name: 'antigravity',

    register(app, ctx) {
      const home = os.homedir();
      const paths = overrides.paths ?? antigravityPaths(home);
      const configDir = overrides.configDir ?? path.join(home, '.gemini', 'config');
      const deps: AntigravityDeps = {
        paths,
        configDir,
        bridge:
          overrides.bridge ??
          new CdpBridge({
            portFiles: paths.devToolsPortFiles,
            configFile: path.join(configDir, 'config.json'),
            env: ctx.env,
            ...(overrides.paths ? {} : { homeDir: home }),
          }),
        ...overrides,
      };
      const manager = new AntigravityManager(ctx, deps);
      managers.set(ctx, manager);

      // Plain functions rather than the instance, so callers may pass the methods around freely.
      ctx.services.antigravity = {
        info: () => manager.info(),
        pendingRequests: () => manager.pendingRequests(),
        create: (body) => manager.create(body),
        send: (sessionId, body) => manager.send(sessionId, body),
        interrupt: (sessionId) => manager.interrupt(sessionId),
        retry: (sessionId) => manager.retry(sessionId),
        update: (sessionId, body) => manager.update(sessionId, body),
        remove: (sessionId) => manager.remove(sessionId),
        markRead: (sessionId) => manager.markRead(sessionId),
        markAllRead: () => manager.markAllRead(),
        sendQueuedNow: (sessionId, messageId) => manager.sendQueuedNow(sessionId, messageId),
        answerRequest: (sessionId, requestId, response) => manager.answerRequest(sessionId, requestId, response),
        transcript: (sessionId, opts) => manager.transcript(sessionId, opts),
        attachment: (sessionId, attachmentId) => manager.attachment(sessionId, attachmentId),
      };

      registerRoutes(app, manager);
      manager.recover();
    },

    start(ctx) {
      managers.get(ctx)?.start();
    },

    stop(ctx) {
      managers.get(ctx)?.stop();
    },
  };
}

/** The manager behind a running app. For tests that need to look inside. */
export function managerOf(ctx: AppContext): AntigravityManager | undefined {
  return managers.get(ctx);
}

/** Conversations of the Antigravity desktop app, mirrored as sessions and steered through the app. */
export const antigravityModule: PodModule = createAntigravityModule();
