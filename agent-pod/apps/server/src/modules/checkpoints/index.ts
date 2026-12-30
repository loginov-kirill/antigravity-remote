import {
  API_PREFIX,
  type Checkpoint,
  type Id,
  type RestoreCheckpointResult,
  type SessionPhase,
} from '@pod/protocol';
import type { AppContext, PodModule } from '../../core/context.ts';
import { createLogger } from '../../core/log.ts';
import { CheckpointService } from './service.ts';

const log = createLogger('checkpoints');

interface IdParams {
  id: string;
}

/** Label of the checkpoint taken automatically before a turn. */
export function turnLabel(turns: number): string {
  return `Before turn ${turns + 1}`;
}

/** A turn is starting: the files are about to change. */
export function turnStarting(before: SessionPhase | undefined, after: SessionPhase): boolean {
  return after === 'running' && before !== 'running';
}

/**
 * Checkpoints: a copy of the changed files before every turn, and a way to put
 * them back. Nothing here touches commits.
 */
export function createCheckpointsModule(): PodModule {
  let service: CheckpointService | null = null;
  const lastPhase = new Map<Id, SessionPhase>();
  let unsubscribe: (() => void) | null = null;

  const need = (): CheckpointService => {
    if (!service) throw new Error('The checkpoints module is not registered');
    return service;
  };

  return {
    name: 'checkpoints',

    register(app, ctx: AppContext) {
      service = new CheckpointService(ctx);
      const sessions = `${API_PREFIX}/sessions`;

      app.get<{ Params: IdParams }>(`${sessions}/:id/checkpoints`, async (req): Promise<Checkpoint[]> => {
        return need().list(req.params.id);
      });

      app.post<{ Params: IdParams }>(`${sessions}/:id/checkpoints`, async (req): Promise<Checkpoint | null> => {
        const body = (req.body ?? {}) as { label?: unknown };
        const label = typeof body.label === 'string' && body.label.trim() ? body.label.trim().slice(0, 120) : 'Saved by hand';
        return need().capture(req.params.id, label);
      });

      app.post<{ Params: IdParams }>(
        `${API_PREFIX}/checkpoints/:id/restore`,
        async (req): Promise<RestoreCheckpointResult> => need().restore(req.params.id),
      );

      app.delete<{ Params: IdParams }>(`${API_PREFIX}/checkpoints/:id`, async (req): Promise<{ ok: true }> => {
        await need().remove(req.params.id);
        return { ok: true };
      });
    },

    start(ctx) {
      const instance = need();
      for (const session of ctx.db.sessions.all()) lastPhase.set(session.id, session.phase);
      void instance.prune().catch((err) => log.debug('Could not prune old checkpoints', err));

      unsubscribe = ctx.bus.on((event) => {
        if (event.type === 'session.remove') {
          lastPhase.delete(event.id);
          instance.forget(event.id);
          return;
        }
        if (event.type !== 'session.upsert') return;
        const session = event.session;
        const before = lastPhase.get(session.id);
        lastPhase.set(session.id, session.phase);
        if (!turnStarting(before, session.phase)) return;
        void instance
          .capture(session.id, turnLabel(session.usage.turns))
          .catch((err) => log.warn(`Could not take a checkpoint for ${session.id}`, err));
      });
    },

    stop() {
      unsubscribe?.();
      unsubscribe = null;
      lastPhase.clear();
    },
  };
}

export const checkpointsModule: PodModule = createCheckpointsModule();
