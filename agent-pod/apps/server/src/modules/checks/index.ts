import { API_PREFIX, type Id, type Session, type SessionCheck, type SessionPhase } from '@pod/protocol';
import type { AppContext, PodModule } from '../../core/context.ts';
import { createLogger } from '../../core/log.ts';
import { badRequest, errorMessage } from '../../util/errors.ts';
import { run } from '../../util/exec.ts';

const log = createLogger('checks');

/** A test run can be slow; this only catches a hung command. */
const CHECK_TIMEOUT_MS = 15 * 60_000;
const CHECK_LOG_CHARS = 4000;

interface IdParams {
  id: string;
}

function tail(text: string, max: number): string {
  return text.length > max ? text.slice(-max) : text;
}

/**
 * True when a turn just ended well. The check runs on the step from working to
 * finished, so one turn means one run, and a failed turn means none: there is
 * nothing to tell about a project the agent never got to touch.
 */
export function turnJustFinished(before: SessionPhase | undefined, after: SessionPhase): boolean {
  if (before !== 'running') return false;
  return after === 'completed' || after === 'idle';
}

/**
 * The project's check command, run in the session's workspace after every
 * finished turn. A green or red dot on the session says whether the agent left
 * the project working, without opening a terminal.
 */
export function createChecksModule(): PodModule {
  /** Checks in flight, each with the handle that ends it. */
  const running = new Map<Id, AbortController>();
  const lastPhase = new Map<Id, SessionPhase>();
  let stopped = false;
  let unsubscribe: (() => void) | null = null;

  const commandFor = (ctx: AppContext, session: Session): string | null => {
    const project = ctx.db.projects.get(session.projectId);
    return project?.checkCommand?.trim() || null;
  };

  const save = (ctx: AppContext, sessionId: Id, check: SessionCheck): void => {
    if (stopped || !ctx.db.sessions.get(sessionId)) return;
    ctx.db.sessions.update(sessionId, { check });
  };

  const runCheck = async (ctx: AppContext, session: Session, command: string): Promise<void> => {
    const workspace = ctx.db.workspaces.get(session.workspaceId);
    if (!workspace) return;

    running.get(session.id)?.abort();
    const controller = new AbortController();
    running.set(session.id, controller);

    const startedAt = Date.now();
    save(ctx, session.id, { command, state: 'running', exitCode: null, output: '', startedAt, finishedAt: null });

    let state: SessionCheck['state'] = 'failed';
    let exitCode: number | null = null;
    let output: string;
    try {
      // A login shell, so version managers and PATH additions from the user's profile apply.
      const res = await run(ctx.env.SHELL ?? '/bin/zsh', ['-lc', command], {
        cwd: workspace.path,
        env: { ...ctx.env, POD_WORKSPACE_PATH: workspace.path, POD_WORKSPACE_NAME: workspace.name },
        timeoutMs: CHECK_TIMEOUT_MS,
        signal: controller.signal,
        group: true,
      });
      exitCode = res.code;
      output = [res.stdout, res.stderr].filter((part) => part.trim()).join('\n');
      if (res.code === 0) state = 'passed';
      else if (res.code === 124) output += '\nThe check was stopped: it ran too long or printed too much.';
      else output += `\nThe check exited with code ${res.code}.`;
    } catch (err) {
      output = errorMessage(err);
    } finally {
      if (running.get(session.id) === controller) running.delete(session.id);
    }

    // A check that was replaced by a newer run, or aborted on shutdown, keeps quiet.
    if (controller.signal.aborted) return;
    save(ctx, session.id, {
      command,
      state,
      exitCode,
      output: tail(output.trim(), CHECK_LOG_CHARS),
      startedAt,
      finishedAt: Date.now(),
    });
  };

  const start = (ctx: AppContext, session: Session, command: string): void => {
    void runCheck(ctx, session, command).catch((err) => log.warn(`Check bookkeeping failed for ${session.id}`, err));
  };

  return {
    name: 'checks',

    register(app, ctx) {
      app.post<{ Params: IdParams }>(`${API_PREFIX}/sessions/:id/check`, async (req): Promise<Session> => {
        const session = ctx.db.sessions.require(req.params.id);
        const command = commandFor(ctx, session);
        if (!command) throw badRequest('This project has no check command', 'no_check_command');
        start(ctx, session, command);
        return ctx.db.sessions.require(session.id);
      });
    },

    start(ctx) {
      for (const session of ctx.db.sessions.all()) lastPhase.set(session.id, session.phase);
      unsubscribe = ctx.bus.on((event) => {
        if (event.type === 'session.remove') {
          running.get(event.id)?.abort();
          running.delete(event.id);
          lastPhase.delete(event.id);
          return;
        }
        if (event.type !== 'session.upsert') return;
        const session = event.session;
        const before = lastPhase.get(session.id);
        lastPhase.set(session.id, session.phase);
        // A new turn makes the previous answer stale: stop a check still running for it.
        if (session.phase === 'running' && before !== 'running') {
          running.get(session.id)?.abort();
          running.delete(session.id);
          return;
        }
        if (!turnJustFinished(before, session.phase)) return;
        const command = commandFor(ctx, session);
        if (command) start(ctx, session, command);
      });
    },

    stop() {
      stopped = true;
      unsubscribe?.();
      unsubscribe = null;
      for (const controller of running.values()) controller.abort();
      running.clear();
    },
  };
}

export const checksModule: PodModule = createChecksModule();
