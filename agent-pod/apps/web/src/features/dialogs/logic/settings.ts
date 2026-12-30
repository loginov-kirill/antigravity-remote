import type { Effort, Settings } from '@pod/protocol';

/**
 * Pure builders for settings patches. Each returns exactly what is sent to
 * PATCH /api/settings, or null when there is nothing to save, so the dialog
 * never writes a no-op or a value the daemon would refuse.
 */

export type SettingsPatch = Partial<Settings>;

export const SESSIONS_PER_PROJECT_MIN = 1;
export const SESSIONS_PER_PROJECT_MAX = 10;

export function clampSessionsPerProject(value: number): number {
  if (!Number.isFinite(value)) return SESSIONS_PER_PROJECT_MIN;
  return Math.min(SESSIONS_PER_PROJECT_MAX, Math.max(SESSIONS_PER_PROJECT_MIN, Math.round(value)));
}

export function sessionsPerProjectPatch(current: number, next: number): SettingsPatch | null {
  const clamped = clampSessionsPerProject(next);
  return clamped === current ? null : { sidebarSessionsPerProject: clamped };
}

type BooleanKey = {
  [K in keyof Settings]: Settings[K] extends boolean ? K : never;
}[keyof Settings];

export function togglePatch(settings: Settings, key: BooleanKey, value: boolean): SettingsPatch | null {
  return settings[key] === value ? null : { [key]: value };
}

export type NotifyEvent = keyof Settings['notifyOn'];

/** The daemon merges `notifyOn`, but the whole object is sent so the optimistic state is complete. */
export function notifyOnPatch(current: Settings['notifyOn'], event: NotifyEvent, value: boolean): SettingsPatch | null {
  if (current[event] === value) return null;
  return { notifyOn: { ...current, [event]: value } };
}

export function modelDefaultsPatch(
  settings: Pick<Settings, 'defaultModel' | 'defaultEffort'>,
  next: { model: string | null; effort: Effort | null },
): SettingsPatch | null {
  const patch: SettingsPatch = {};
  if (next.model !== settings.defaultModel) patch.defaultModel = next.model;
  if (next.effort !== settings.defaultEffort) patch.defaultEffort = next.effort;
  return Object.keys(patch).length ? patch : null;
}

export type TextSettingKey = 'worktreeRoot' | 'branchPrefix' | 'notifyWebhookUrl';

export type TextSettingResult =
  | { ok: true; patch: SettingsPatch | null; value: string }
  | { ok: false; error: string };

function isRootedPath(value: string): boolean {
  return value === '~' || value.startsWith('~/') || value.startsWith('/');
}

/** Mirrors the daemon's rule: the prefix is glued in front of a slug and must keep the ref valid. */
export function isSafeBranchPrefix(prefix: string): boolean {
  if (prefix === '') return true;
  if (prefix.length > 64) return false;
  if (!/^[A-Za-z0-9._/-]+$/.test(prefix)) return false;
  if (/^[-/.]/.test(prefix)) return false;
  if (prefix.includes('..') || prefix.includes('//')) return false;
  if (prefix.includes('/.') || prefix.includes('.lock/')) return false;
  return true;
}

export function isWebhookUrl(value: string): boolean {
  if (value === '') return true;
  if (value.length > 2048 || /\s/.test(value)) return false;
  if (!/^https?:\/\//i.test(value)) return false;
  try {
    return new URL(value).hostname !== '';
  } catch {
    return false;
  }
}

/**
 * Validate a typed text setting and build its patch. `patch` is null when
 * the cleaned value equals what is already saved.
 */
export function textSettingPatch(key: TextSettingKey, draft: string, settings: Settings): TextSettingResult {
  const value = draft.trim();
  switch (key) {
    case 'worktreeRoot':
      if (!value) return { ok: false, error: 'Enter a folder for new worktrees.' };
      if (value.length > 1024 || !isRootedPath(value)) {
        return { ok: false, error: 'Use an absolute path, or one that starts with ~/' };
      }
      break;
    case 'branchPrefix':
      if (!isSafeBranchPrefix(value)) {
        return { ok: false, error: 'Use letters, digits, dots, dashes and slashes, for example pod/' };
      }
      break;
    case 'notifyWebhookUrl':
      if (!isWebhookUrl(value)) return { ok: false, error: 'Enter an http or https address, or leave it empty.' };
      break;
  }
  return { ok: true, value, patch: settings[key] === value ? null : { [key]: value } };
}

/** The settings as they will look once the daemon accepts the patch. */
export function applySettingsPatch(settings: Settings, patch: SettingsPatch): Settings {
  return { ...settings, ...patch };
}

/**
 * Undo a refused patch. Only fields that still hold the optimistic value are
 * restored, so a newer change to the same field (from this or another
 * device) is not overwritten.
 */
export function revertSettingsPatch(current: Settings, before: Settings, patch: SettingsPatch): Settings {
  const next: Record<string, unknown> = { ...current };
  const live = current as unknown as Record<string, unknown>;
  const old = before as unknown as Record<string, unknown>;
  let changed = false;
  for (const [key, optimistic] of Object.entries(patch)) {
    if (!sameValue(live[key], optimistic)) continue;
    next[key] = old[key];
    changed = true;
  }
  return changed ? (next as unknown as Settings) : current;
}

function sameValue(a: unknown, b: unknown): boolean {
  if (Object.is(a, b)) return true;
  if (typeof a !== 'object' || typeof b !== 'object' || a === null || b === null) return false;
  const left = a as Record<string, unknown>;
  const right = b as Record<string, unknown>;
  const keys = Object.keys(left);
  return keys.length === Object.keys(right).length && keys.every((key) => Object.is(left[key], right[key]));
}
