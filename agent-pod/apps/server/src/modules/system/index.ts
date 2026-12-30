import os from 'node:os';
import { API_PREFIX, type ListeningPort, type PairingInfo, type Settings } from '@pod/protocol';
import type { PodModule } from '../../core/context.ts';
import { createLogger } from '../../core/log.ts';
import { run } from '../../util/exec.ts';
import { listDirs, type DirListing } from './dirs.ts';
import { buildPairingInfo } from './pairing.ts';
import { PortScanner, type LsofRunner } from './ports.ts';
import { parseSettingsPatch } from './settings.ts';

const log = createLogger('system');

export interface SystemModuleOptions {
  /** Root of the folder browser. Defaults to the user's home directory. */
  homeDir?: string;
  /** Replaces the real lsof call. Used by tests. */
  lsof?: LsofRunner;
}

function firstString(value: unknown): string | undefined {
  if (typeof value === 'string') return value;
  if (Array.isArray(value) && typeof value[0] === 'string') return value[0];
  return undefined;
}

export function createSystemModule(options: SystemModuleOptions = {}): PodModule {
  let ports: PortScanner | null = null;

  return {
    name: 'system',

    register(app, ctx) {
      const homeDir = options.homeDir ?? os.homedir();
      const lsof: LsofRunner =
        options.lsof ?? (async (args) => (await run('lsof', args, { env: ctx.env, timeoutMs: 4000 })).stdout);
      const scanner = new PortScanner({
        lsof,
        ownPort: () => ctx.config.port,
        workspaces: () => ctx.db.workspaces.all(),
      });
      ports = scanner;

      app.get(`${API_PREFIX}/settings`, async (): Promise<Settings> => ctx.db.settings);

      app.patch(`${API_PREFIX}/settings`, async (req): Promise<Settings> => {
        const patch = parseSettingsPatch(req.body, ctx.db.settings);
        if (Object.keys(patch).length > 0) ctx.db.updateSettings(patch);
        try {
          // Awaited so the answer already reflects a remote access switch.
          await ctx.network.refresh();
        } catch (err) {
          log.warn('Network refresh after a settings change failed', err);
        }
        return ctx.db.settings;
      });

      app.get(`${API_PREFIX}/pairing`, async (_req, reply): Promise<PairingInfo> => {
        // The body holds the token: keep it out of any cache.
        void reply.header('Cache-Control', 'no-store');
        return buildPairingInfo(ctx);
      });

      app.post(`${API_PREFIX}/pairing/rotate`, async (_req, reply): Promise<PairingInfo> => {
        ctx.auth.rotate();
        log.info('Pairing token rotated. Paired devices have to pair again.');
        void reply.header('Cache-Control', 'no-store');
        return buildPairingInfo(ctx);
      });

      app.get(`${API_PREFIX}/ports`, async (): Promise<ListeningPort[]> => scanner.list());

      app.get(`${API_PREFIX}/fs/dirs`, async (req): Promise<DirListing> => {
        const query = req.query as Record<string, unknown>;
        return listDirs(homeDir, firstString(query.path));
      });
    },

    stop() {
      ports?.clear();
      ports = null;
    },
  };
}

export const systemModule: PodModule = createSystemModule();
