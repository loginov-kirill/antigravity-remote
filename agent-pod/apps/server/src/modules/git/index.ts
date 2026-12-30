import { z } from 'zod';
import { API_PREFIX } from '@pod/protocol';
import type { PodModule } from '../../core/context.ts';
import { badRequest } from '../../util/errors.ts';
import { GitManager, type GitOptions } from './service.ts';

export type { GitOptions } from './service.ts';

const emptyToUndefined = (value: unknown) => (value === '' ? undefined : value);

const diffQuery = z.object({
  scope: z.preprocess(emptyToUndefined, z.enum(['working', 'staged', 'branch']).default('working')),
  path: z.preprocess(emptyToUndefined, z.string().max(4096).optional()),
});

const pathsBody = z.object({
  paths: z.array(z.string().min(1).max(4096)).min(1).max(5000),
});

const commitBody = z.object({
  message: z.string().max(100_000),
  all: z.boolean().optional(),
  push: z.boolean().optional(),
});

const mergeIntoBaseBody = z.object({
  strategy: z.enum(['ff', 'merge', 'squash']).optional(),
  message: z.string().max(10_000).optional(),
});

const pullRequestBody = z.object({
  title: z.string().trim().min(1).max(256),
  body: z.string().max(65_536).default(''),
  draft: z.boolean().optional(),
  // A branch name: no spaces, and nothing that could read as an option.
  base: z
    .string()
    .trim()
    .max(255)
    .regex(/^[^\s-]\S*$/, 'must be a branch name')
    .optional(),
});

function parse<T>(schema: z.ZodType<T>, value: unknown): T {
  const result = schema.safeParse(value ?? {});
  if (result.success) return result.data;
  const issue = result.error.issues[0];
  const where = issue?.path.join('.');
  throw badRequest(where ? `${where}: ${issue?.message}` : (issue?.message ?? 'Invalid request'));
}

/** Default 30, never more than 200. Anything unreadable falls back to the default. */
function parseLimit(raw: unknown): number {
  const value = Number(raw);
  if (!Number.isFinite(value) || value < 1) return 30;
  return Math.min(200, Math.floor(value));
}

interface WorkspaceRoute {
  Params: { id: string };
  Querystring: Record<string, string | undefined>;
}

/**
 * Git status, diffs and the review actions for a workspace. Options exist so
 * tests can swap the GitHub CLI and drive the poller by hand.
 */
export function createGitModule(options: GitOptions = {}): PodModule {
  let manager: GitManager | null = null;

  return {
    name: 'git',

    register(app, ctx) {
      const service = new GitManager(ctx, options);
      manager = service;
      ctx.services.git = service;

      const base = `${API_PREFIX}/workspaces/:id/git`;

      app.get<WorkspaceRoute>(`${base}/status`, (req) => service.status(req.params.id));

      app.get<WorkspaceRoute>(`${base}/diff`, (req) => {
        const query = parse(diffQuery, req.query);
        return service.diff(req.params.id, query.scope, query.path);
      });

      app.get<WorkspaceRoute>(`${base}/log`, (req) => service.log(req.params.id, parseLimit(req.query.limit)));

      app.post<WorkspaceRoute>(`${base}/stage`, (req) =>
        service.stage(req.params.id, parse(pathsBody, req.body).paths),
      );

      app.post<WorkspaceRoute>(`${base}/unstage`, (req) =>
        service.unstage(req.params.id, parse(pathsBody, req.body).paths),
      );

      app.post<WorkspaceRoute>(`${base}/discard`, (req) =>
        service.discard(req.params.id, parse(pathsBody, req.body).paths),
      );

      app.post<WorkspaceRoute>(`${base}/commit`, (req) => service.commit(req.params.id, parse(commitBody, req.body)));

      app.post<WorkspaceRoute>(`${base}/push`, (req) => service.push(req.params.id));

      app.post<WorkspaceRoute>(`${base}/pull`, (req) => service.pull(req.params.id));

      app.post<WorkspaceRoute>(`${base}/pr`, (req) =>
        service.createPullRequest(req.params.id, parse(pullRequestBody, req.body)),
      );

      app.post<WorkspaceRoute>(`${base}/suggest-commit`, (req) => service.suggestCommit(req.params.id));

      app.post<WorkspaceRoute>(`${base}/rebase`, (req) => service.rebase(req.params.id));

      app.post<WorkspaceRoute>(`${base}/merge-into-base`, (req) =>
        service.mergeIntoBase(req.params.id, parse(mergeIntoBaseBody, req.body)),
      );
    },

    start() {
      manager?.start();
    },

    async stop() {
      await manager?.stop();
    },
  };
}

export const gitModule: PodModule = createGitModule();
