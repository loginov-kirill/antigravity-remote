import type { FastifyInstance } from 'fastify';
import { z } from 'zod';
import {
  API_PREFIX,
  EFFORTS,
  type Automation,
  type AutomationSchedule,
  type EpochMs,
  type PermissionMode,
  type Session,
} from '@pod/protocol';
import type { AppContext, PodModule } from '../../core/context.ts';
import { badRequest } from '../../util/errors.ts';
import { newId } from '../../util/ids.ts';
import { Notifier, type NotifierOptions } from './notify.ts';
import { computeNextRunAt, sameSchedule } from './schedule.ts';
import { AutomationScheduler, type SchedulerOptions } from './scheduler.ts';

const PERMISSION_MODE_IDS = [
  'default',
  'acceptEdits',
  'plan',
  'auto',
  'dontAsk',
  'bypassPermissions',
] as const satisfies readonly PermissionMode[];

const scheduleSchema = z.discriminatedUnion('type', [
  z.object({ type: z.literal('interval'), everyMinutes: z.number().int().min(5).max(10080) }),
  z.object({
    type: z.literal('daily'),
    hour: z.number().int().min(0).max(23),
    minute: z.number().int().min(0).max(59),
    // Stored sorted and without repeats, so two equal schedules always look the same.
    weekdays: z
      .array(z.number().int().min(0).max(6))
      .min(1)
      .transform((days) => [...new Set(days)].sort((a, b) => a - b)),
  }),
  z.object({ type: z.literal('manual') }),
]);

const fields = {
  name: z.string().trim().min(1).max(80),
  prompt: z
    .string()
    .max(200_000)
    .refine((text) => text.trim().length > 0, 'Prompt must not be empty'),
  schedule: scheduleSchema,
  useWorktree: z.boolean(),
  model: z.string().trim().min(1).max(200).nullable(),
  effort: z.enum(EFFORTS).nullable(),
  permissionMode: z.enum(PERMISSION_MODE_IDS),
  enabled: z.boolean(),
};

// Only the fields that have no sensible default are required. The rest fall back to what a
// hand-started session would get, which keeps a plain curl call short.
const createSchema = z.object({
  projectId: z.string().min(1),
  name: fields.name,
  prompt: fields.prompt,
  schedule: fields.schedule,
  useWorktree: fields.useWorktree.optional(),
  model: fields.model.optional(),
  effort: fields.effort.optional(),
  permissionMode: fields.permissionMode.optional(),
  enabled: fields.enabled.optional(),
});

const updateSchema = z.object(fields).partial();

function parseBody<T>(schema: z.ZodType<T>, body: unknown): T {
  const result = schema.safeParse(body ?? {});
  if (result.success) return result.data;
  const details = result.error.issues
    .slice(0, 5)
    .map((issue) => (issue.path.length > 0 ? `${issue.path.join('.')}: ${issue.message}` : issue.message))
    .join(', ');
  throw badRequest(`Invalid automation: ${details}`, 'invalid_body');
}

function assertWorktreeAllowed(ctx: AppContext, projectId: string, useWorktree: boolean): void {
  // Caught here rather than at run time, where it would only surface as a failed run on every slot.
  if (useWorktree && ctx.db.projects.get(projectId)?.isGitRepo === false) {
    throw badRequest('A fresh worktree per run needs a project that is a git repository', 'not_a_git_repo');
  }
}

export interface AutomationsModuleOptions {
  /** Clock for the scheduler and the schedule math. Tests pass a fake one. The notifier keeps its own. */
  now?: () => EpochMs;
  scheduler?: Omit<SchedulerOptions, 'now'>;
  /** False turns outgoing notifications off altogether. */
  notify?: NotifierOptions | false;
}

interface Runtime {
  scheduler: AutomationScheduler;
  notifier: Notifier | null;
}

export type AutomationsModule = PodModule & {
  /** The live scheduler and notifier of a registered context, for tests and diagnostics. */
  runtime(ctx: AppContext): Runtime;
};

export function createAutomationsModule(options: AutomationsModuleOptions = {}): AutomationsModule {
  const now = options.now ?? Date.now;
  // Keyed by context, so the same module object can serve several apps in one process (tests do this).
  const runtimes = new WeakMap<AppContext, Runtime>();

  const runtime = (ctx: AppContext): Runtime => {
    const found = runtimes.get(ctx);
    if (!found) throw new Error('The automations module is not registered for this context');
    return found;
  };

  return {
    name: 'automations',
    runtime,

    register(app: FastifyInstance, ctx: AppContext) {
      const scheduler = new AutomationScheduler(ctx, { ...options.scheduler, now });
      const notifier = options.notify === false ? null : new Notifier(ctx, options.notify ?? {});
      runtimes.set(ctx, { scheduler, notifier });
      const base = `${API_PREFIX}/automations`;

      app.get(base, async (): Promise<Automation[]> => {
        return ctx.db.automations.all().sort((a, b) => a.createdAt - b.createdAt);
      });

      app.post(base, async (req): Promise<Automation> => {
        const body = parseBody(createSchema, req.body);
        if (!ctx.db.projects.get(body.projectId)) throw badRequest('Project not found', 'project_not_found');
        const useWorktree = body.useWorktree ?? false;
        assertWorktreeAllowed(ctx, body.projectId, useWorktree);

        const createdAt = now();
        const enabled = body.enabled ?? true;
        const schedule: AutomationSchedule = body.schedule;
        return ctx.db.automations.upsert({
          id: newId('aut'),
          projectId: body.projectId,
          name: body.name,
          prompt: body.prompt,
          schedule,
          enabled,
          useWorktree,
          model: body.model ?? null,
          effort: body.effort ?? null,
          permissionMode: body.permissionMode ?? ctx.db.settings.defaultPermissionMode,
          createdAt,
          lastRunAt: null,
          nextRunAt: computeNextRunAt({ schedule, enabled, lastRunAt: null }, createdAt),
          lastSessionId: null,
          runCount: 0,
        });
      });

      app.patch(`${base}/:id`, async (req): Promise<Automation> => {
        const current = ctx.db.automations.require((req.params as { id: string }).id);
        const raw = (req.body ?? {}) as { projectId?: unknown };
        if (raw.projectId !== undefined && raw.projectId !== current.projectId) {
          throw badRequest('An automation cannot be moved to another project', 'project_is_fixed');
        }
        const body = parseBody(updateSchema, req.body);
        const next: Automation = { ...current };
        if (body.name !== undefined) next.name = body.name;
        if (body.prompt !== undefined) next.prompt = body.prompt;
        if (body.schedule !== undefined) next.schedule = body.schedule;
        if (body.useWorktree !== undefined) next.useWorktree = body.useWorktree;
        if (body.model !== undefined) next.model = body.model;
        if (body.effort !== undefined) next.effort = body.effort;
        if (body.permissionMode !== undefined) next.permissionMode = body.permissionMode;
        if (body.enabled !== undefined) next.enabled = body.enabled;
        if (next.useWorktree && !current.useWorktree) assertWorktreeAllowed(ctx, next.projectId, true);

        // The slot only moves when the timing itself changed; renaming must not push a due run away.
        if (next.enabled !== current.enabled || !sameSchedule(next.schedule, current.schedule)) {
          next.nextRunAt = computeNextRunAt(next, now());
        }
        return ctx.db.automations.upsert(next);
      });

      app.delete(`${base}/:id`, async (req): Promise<{ ok: true }> => {
        const { id } = req.params as { id: string };
        ctx.db.automations.require(id);
        ctx.db.automations.remove(id);
        return { ok: true };
      });

      app.post(`${base}/:id/run`, async (req): Promise<Session> => {
        return scheduler.runNow((req.params as { id: string }).id);
      });
    },

    start(ctx: AppContext) {
      const { scheduler, notifier } = runtime(ctx);
      scheduler.start();
      notifier?.start();
    },

    stop(ctx: AppContext) {
      const found = runtimes.get(ctx);
      found?.scheduler.stop();
      found?.notifier?.stop();
    },
  };
}

export const automationsModule: AutomationsModule = createAutomationsModule();
