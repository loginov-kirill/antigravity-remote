import path from 'node:path';
import { z } from 'zod';
import { PROJECT_SORTS, SESSION_SORTS, type Settings } from '@pod/protocol';
import { badRequest } from '../../util/errors.ts';

/**
 * A branch prefix is glued in front of a generated slug, so it has to keep
 * the whole name a valid ref. This is a deliberately narrow subset of
 * `git check-ref-format`: plain characters only, nothing git could read as
 * an option, a revision range or a lock file. Empty means "no prefix".
 */
export function isSafeBranchPrefix(prefix: string): boolean {
  if (prefix === '') return true;
  if (prefix.length > 64) return false;
  if (!/^[A-Za-z0-9._/-]+$/.test(prefix)) return false;
  if (/^[-/.]/.test(prefix)) return false;
  if (prefix.includes('..') || prefix.includes('//')) return false;
  // No path component may start with a dot or end with ".lock".
  if (prefix.includes('/.') || prefix.includes('.lock/')) return false;
  return true;
}

function isWebhookUrl(value: string): boolean {
  if (value === '') return true;
  if (value.length > 2048 || /\s/.test(value)) return false;
  // The URL parser accepts "http:host" without slashes; a webhook must be a full address.
  if (!/^https?:\/\//i.test(value)) return false;
  try {
    return new URL(value).hostname !== '';
  } catch {
    return false;
  }
}

function isRootedPath(value: string): boolean {
  // A relative root would silently depend on the folder the daemon was started from.
  return value === '~' || value.startsWith('~/') || path.isAbsolute(value);
}

const effort = z.enum(['low', 'medium', 'high', 'xhigh', 'max']);
const permissionMode = z.enum(['default', 'acceptEdits', 'plan', 'auto', 'dontAsk', 'bypassPermissions']);

/** Built from the protocol lists, so a new sort option never needs a second spelling here. */
function sortIds<T extends string>(options: readonly { id: T }[]): [T, ...T[]] {
  return options.map((option) => option.id) as [T, ...T[]];
}

/**
 * Typed against `Settings` so that a field added to the protocol fails the
 * build here until it gets a validator.
 */
const shape: { [K in keyof Settings]-?: z.ZodType } = {
  theme: z.enum(['dark', 'light', 'system']),
  remoteAccess: z.boolean(),
  lanAccess: z.boolean(),
  sidebarSessionsPerProject: z.number().int().min(1).max(20),
  sidebarSessionSort: z.enum(sortIds(SESSION_SORTS)),
  sidebarProjectSort: z.enum(sortIds(PROJECT_SORTS)),
  sidebarCompact: z.boolean(),
  sidebarGroupAutomations: z.boolean(),
  automationsExpanded: z.boolean(),
  listCheckboxes: z.boolean(),
  defaultModel: z.string().trim().min(1).max(200).nullable(),
  defaultEffort: effort.nullable(),
  defaultPermissionMode: permissionMode,
  worktreeByDefault: z.boolean(),
  worktreeRoot: z
    .string()
    .trim()
    .min(1, 'must not be empty')
    .max(1024)
    .refine((value) => !value.includes('\0') && isRootedPath(value), 'must be an absolute path or start with ~/'),
  branchPrefix: z.string().refine(isSafeBranchPrefix, 'must be a safe git branch prefix such as "pod/"'),
  notifyWebhookUrl: z.string().refine(isWebhookUrl, 'must be empty or an http(s) URL'),
  notifyOn: z
    .strictObject({
      waiting: z.boolean(),
      completed: z.boolean(),
      error: z.boolean(),
    })
    .partial(),
  desktopNotifications: z.boolean(),
  antigravityMirror: z.boolean(),
};

const patchSchema = z.strictObject(shape).partial();

/**
 * Validate a PATCH body. Unknown keys are rejected rather than dropped, so a
 * client typo never looks like a successful save. Returns only the fields
 * that were sent, ready for `db.updateSettings`.
 */
export function parseSettingsPatch(body: unknown, current: Settings): Partial<Settings> {
  const parsed = patchSchema.safeParse(body);
  if (!parsed.success) {
    const detail = parsed.error.issues
      .slice(0, 5)
      .map((issue) => (issue.path.length ? `${issue.path.join('.')}: ${issue.message}` : issue.message))
      .join(', ');
    throw badRequest(`Invalid settings. ${detail}`, 'invalid_settings');
  }
  const patch: Record<string, unknown> = {};
  for (const [key, value] of Object.entries(parsed.data)) {
    if (value !== undefined) patch[key] = value;
  }
  if (patch.notifyOn) {
    const sent = patch.notifyOn as Partial<Settings['notifyOn']>;
    const merged: Settings['notifyOn'] = { ...current.notifyOn };
    for (const key of ['waiting', 'completed', 'error'] as const) {
      const flag = sent[key];
      if (flag !== undefined) merged[key] = flag;
    }
    patch.notifyOn = merged;
  }
  return patch as Partial<Settings>;
}
