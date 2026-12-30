import path from 'node:path';
import { z } from 'zod';
import type {
  CreateProjectBody,
  CreateWorkspaceBody,
  RemoveWorkspaceBody,
  UpdateProjectBody,
} from '@pod/protocol';
import { badRequest } from '../../util/errors.ts';

const EFFORT_IDS = ['low', 'medium', 'high', 'xhigh', 'max'] as const;
const PERMISSION_MODE_IDS = ['default', 'acceptEdits', 'plan', 'auto', 'dontAsk', 'bypassPermissions'] as const;

/**
 * Branch names end up as git arguments. A leading dash would be read as an
 * option, so it is refused here; everything else is left for git to judge so
 * its own message reaches the user.
 */
const refName = z
  .string()
  .trim()
  .min(1)
  .max(250)
  .refine((value) => !value.startsWith('-'), 'must not start with a dash')
  .refine((value) => !/[\s\u0000-\u001f\u007f]/.test(value), 'must not contain spaces or control characters');

export const createProjectSchema = z.strictObject({
  path: z.string().trim().min(1).max(4096),
  name: z.string().trim().max(120).optional(),
});

export const updateProjectSchema = z
  .strictObject({
    name: z.string().trim().min(1).max(120),
    collapsed: z.boolean(),
    showAll: z.boolean(),
    defaultModel: z.string().trim().min(1).max(200).nullable(),
    defaultEffort: z.enum(EFFORT_IDS).nullable(),
    defaultPermissionMode: z.enum(PERMISSION_MODE_IDS).nullable(),
    defaultAntigravityModel: z.string().trim().min(1).max(200).nullable(),
    defaultAntigravityEffort: z.enum(EFFORT_IDS).nullable(),
    setupScript: z.string().max(20_000).nullable(),
    checkCommand: z.string().max(4_000).nullable(),
    copyOnCreate: z.array(z.string().max(1024)).max(200),
    promptTemplates: z
      .array(
        z
          .strictObject({
            // A new template arrives without one; the daemon assigns it.
            id: z.string().max(100).optional(),
            name: z.string().trim().min(1).max(80),
            text: z.string().trim().min(1).max(20_000),
          })
          .transform((template) => ({ id: template.id ?? '', name: template.name, text: template.text })),
      )
      .max(50),
    reviewAfterTurn: z.boolean(),
  })
  .partial();

export const createWorkspaceSchema = z.strictObject({
  name: z.string().trim().max(120).optional(),
  baseBranch: refName.optional(),
  existingBranch: refName.optional(),
});

export const removeWorkspaceSchema = z.strictObject({
  deleteBranch: z.boolean().optional(),
  force: z.boolean().optional(),
});

// Compile-time proof that the schemas still describe the protocol bodies.
type Assignable<T, _U extends T> = true;
export type SchemaChecks = [
  Assignable<CreateProjectBody, z.infer<typeof createProjectSchema>>,
  Assignable<UpdateProjectBody, z.infer<typeof updateProjectSchema>>,
  Assignable<CreateWorkspaceBody, z.infer<typeof createWorkspaceSchema>>,
  Assignable<RemoveWorkspaceBody, z.infer<typeof removeWorkspaceSchema>>,
];

/** Validate a request body, turning the first problem into a 400. */
export function parseBody<S extends z.ZodType>(schema: S, value: unknown): z.infer<S> {
  const result = schema.safeParse(value ?? {});
  if (result.success) return result.data;
  const issue = result.error.issues[0];
  const where = issue && issue.path.length > 0 ? `${issue.path.join('.')}: ` : '';
  throw badRequest(`${where}${issue?.message ?? 'Invalid request body'}`);
}

/**
 * A copy-on-create entry in canonical form ("config/local"), or null when it
 * is not a plain relative path inside the checkout. The repository's own
 * `.git` is never a valid entry: a worktree has its own.
 */
export function normalizeCopyPath(input: string): string | null {
  const raw = input.trim();
  if (!raw || raw.includes('\0')) return null;
  if (path.isAbsolute(raw) || raw === '~' || raw.startsWith('~/')) return null;
  const parts = raw.split('/').filter((part) => part !== '' && part !== '.');
  if (parts.length === 0 || parts.includes('..') || parts[0] === '.git') return null;
  return parts.join('/');
}

/** Normalize and de-duplicate a copy-on-create list, refusing unsafe entries. */
export function normalizeCopyList(entries: string[]): string[] {
  const out: string[] = [];
  for (const entry of entries) {
    const normalized = normalizeCopyPath(entry);
    if (!normalized) {
      throw badRequest(
        `copyOnCreate entries must be relative paths inside the project without "..": "${entry}"`,
        'invalid_copy_path',
      );
    }
    if (!out.includes(normalized)) out.push(normalized);
  }
  return out;
}
