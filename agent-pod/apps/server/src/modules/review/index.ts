import {
  API_PREFIX,
  type DiffScope,
  type Id,
  type Session,
  type SessionPhase,
  type SessionReview,
} from '@pod/protocol';
import type { AppContext, PodModule } from '../../core/context.ts';
import { createLogger } from '../../core/log.ts';
import { badRequest, errorMessage } from '../../util/errors.ts';
import { buildPrompt, diffForPrompt, parseReview } from './prompt.ts';

const log = createLogger('review');

const REVIEW_TIMEOUT_MS = 3 * 60_000;

interface IdParams {
  id: string;
}

/** A turn ended well: there may be something to look at. */
export function turnFinished(before: SessionPhase | undefined, after: SessionPhase): boolean {
  return before === 'running' && (after === 'completed' || after === 'idle');
}

/**
 * A second opinion on the diff: a throwaway prompt with no tools reads the
 * change and answers with line notes, which land in the review panel next to
 * the ones written by hand.
 */
export function createReviewModule(): PodModule {
  const running = new Set<Id>();
  const lastPhase = new Map<Id, SessionPhase>();
  let unsubscribe: (() => void) | null = null;
  let stopped = false;

  const save = (ctx: AppContext, sessionId: Id, review: SessionReview): void => {
    if (stopped || !ctx.db.sessions.get(sessionId)) return;
    ctx.db.sessions.update(sessionId, { review });
  };

  /** The scope with something in it: committed branch work, else the working tree. */
  const pickScope = async (ctx: AppContext, workspaceId: Id): Promise<DiffScope> => {
    const status = await ctx.services.git.status(workspaceId);
    return status.changes.length > 0 ? 'working' : 'branch';
  };

  const review = async (ctx: AppContext, session: Session): Promise<void> => {
    if (running.has(session.id)) return;
    running.add(session.id);
    const createdAt = Date.now();
    save(ctx, session.id, { state: 'running', createdAt, finishedAt: null, summary: '', notes: [], error: null });

    try {
      const workspace = ctx.db.workspaces.get(session.workspaceId);
      if (!workspace) throw new Error('The workspace of this session is gone');
      const scope = await pickScope(ctx, workspace.id);
      const files = await ctx.services.git.diff(workspace.id, scope);
      const { text, clipped } = diffForPrompt(files);
      if (!text.trim()) {
        save(ctx, session.id, {
          state: 'done',
          createdAt,
          finishedAt: Date.now(),
          summary: 'Nothing to review: no changed lines in this workspace.',
          notes: [],
          error: null,
        });
        return;
      }
      const answer = await ctx.services.sessions.oneShot({
        cwd: workspace.path,
        prompt: buildPrompt(text, clipped),
        timeoutMs: REVIEW_TIMEOUT_MS,
      });
      const { summary, notes } = parseReview(answer, files);
      save(ctx, session.id, { state: 'done', createdAt, finishedAt: Date.now(), summary, notes, error: null });
    } catch (err) {
      save(ctx, session.id, {
        state: 'failed',
        createdAt,
        finishedAt: Date.now(),
        summary: '',
        notes: [],
        error: errorMessage(err),
      });
    } finally {
      running.delete(session.id);
    }
  };

  return {
    name: 'review',

    register(app, ctx) {
      app.post<{ Params: IdParams }>(`${API_PREFIX}/sessions/:id/review`, async (req): Promise<Session> => {
        const session = ctx.db.sessions.require(req.params.id);
        if (!ctx.db.workspaces.get(session.workspaceId)) {
          throw badRequest('The workspace of this session is gone', 'workspace_missing');
        }
        void review(ctx, session).catch((err) => log.warn(`Review bookkeeping failed for ${session.id}`, err));
        return ctx.db.sessions.require(session.id);
      });
    },

    start(ctx) {
      for (const session of ctx.db.sessions.all()) lastPhase.set(session.id, session.phase);
      unsubscribe = ctx.bus.on((event) => {
        if (event.type === 'session.remove') {
          lastPhase.delete(event.id);
          return;
        }
        if (event.type !== 'session.upsert') return;
        const session = event.session;
        const before = lastPhase.get(session.id);
        lastPhase.set(session.id, session.phase);
        if (!turnFinished(before, session.phase)) return;
        if (ctx.db.projects.get(session.projectId)?.reviewAfterTurn !== true) return;
        void review(ctx, session).catch((err) => log.warn(`Review after the turn failed for ${session.id}`, err));
      });
    },

    stop() {
      stopped = true;
      unsubscribe?.();
      unsubscribe = null;
      lastPhase.clear();
    },
  };
}

export const reviewModule: PodModule = createReviewModule();
