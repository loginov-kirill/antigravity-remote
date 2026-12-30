import { API_PREFIX, type ComparisonResult, type ComparisonVariant, type Session } from '@pod/protocol';
import { z } from 'zod';
import type { AppContext, PodModule } from '../../core/context.ts';
import { badRequest } from '../../util/errors.ts';
import { newId } from '../../util/ids.ts';

const EFFORT_IDS = ['low', 'medium', 'high', 'xhigh', 'max'] as const;
const PERMISSION_MODE_IDS = ['default', 'acceptEdits', 'plan', 'auto', 'dontAsk', 'bypassPermissions'] as const;

const variantSchema = z.strictObject({
  model: z.string().trim().min(1).max(200).nullable().optional(),
  effort: z.enum(EFFORT_IDS).nullable().optional(),
  permissionMode: z.enum(PERMISSION_MODE_IDS).optional(),
  title: z.string().trim().max(200).optional(),
});

export const createComparisonSchema = z.strictObject({
  projectId: z.string().min(1).max(100),
  prompt: z.string().trim().min(1).max(100_000),
  variants: z.array(variantSchema).min(2).max(4),
  baseBranch: z.string().trim().min(1).max(250).optional(),
});

/** "Opus · high", or the title the client asked for. */
export function variantTitle(variant: ComparisonVariant, index: number): string {
  if (variant.title?.trim()) return variant.title.trim().slice(0, 200);
  const parts = [variant.model?.trim() || 'default'];
  if (variant.effort) parts.push(variant.effort);
  return `${String.fromCharCode(65 + index)} · ${parts.join(' · ')}`;
}

/** Folder and branch suffix of one run, kept short and distinct. */
export function variantWorkspaceName(comparisonId: string, index: number): string {
  const tag = comparisonId.replace(/^cmp_/, '').slice(0, 6);
  return `cmp-${tag}-${String.fromCharCode(97 + index)}`;
}

/**
 * Comparisons: the same prompt started several times, each run in its own
 * worktree, so two models (or two efforts) can be judged on the same task
 * without stepping on each other.
 */
export function createComparisonsModule(): PodModule {
  return {
    name: 'comparisons',

    register(app, ctx: AppContext) {
      app.post(`${API_PREFIX}/comparisons`, async (req): Promise<ComparisonResult> => {
        const parsed = createComparisonSchema.safeParse(req.body ?? {});
        if (!parsed.success) {
          const issue = parsed.error.issues[0];
          const where = issue && issue.path.length > 0 ? `${issue.path.join('.')}: ` : '';
          throw badRequest(`${where}${issue?.message ?? 'Invalid request'}`);
        }
        const body = parsed.data;
        const project = ctx.db.projects.require(body.projectId);
        if (!project.isGitRepo) {
          throw badRequest('A comparison needs a git repository: each run gets its own worktree', 'not_a_repo');
        }

        const comparisonId = newId('cmp');
        const sessions: Session[] = [];
        // One after another: two worktrees of the same repository must not be created at once.
        for (const [index, variant] of body.variants.entries()) {
          const created = await ctx.services.sessions.create({
            projectId: project.id,
            newWorktree: {
              name: variantWorkspaceName(comparisonId, index),
              ...(body.baseBranch ? { baseBranch: body.baseBranch } : {}),
            },
            prompt: body.prompt,
            title: variantTitle(variant, index),
            ...(variant.model !== undefined ? { model: variant.model } : {}),
            ...(variant.effort !== undefined ? { effort: variant.effort } : {}),
            ...(variant.permissionMode ? { permissionMode: variant.permissionMode } : {}),
          });
          sessions.push(ctx.db.sessions.update(created.id, { comparisonId }));
        }
        return { comparisonId, sessions };
      });
    },
  };
}

export const comparisonsModule: PodModule = createComparisonsModule();
