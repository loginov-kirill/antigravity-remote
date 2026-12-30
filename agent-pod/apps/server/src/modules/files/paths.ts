import path from 'node:path';
import { badRequest } from '../../util/errors.ts';
import { resolveInside, toRelative } from '../../util/paths.ts';

export interface Located {
  /** Resolved workspace root. */
  root: string;
  /** Resolved absolute path, proven to be inside the root. */
  abs: string;
  /** `abs` relative to the root. This is where the bytes really live. */
  realRel: string;
  /** The path as the client spelled it, normalized, without following links. */
  logicalRel: string;
}

/** Every client path enters the module here, so nothing skips `resolveInside`. */
export async function locate(workspaceRoot: string, clientPath: string): Promise<Located> {
  // Node rejects NUL in paths with a generic error; answer with a clear 400 instead.
  if (clientPath.includes('\0')) throw badRequest('Invalid path');
  const root = await resolveInside(workspaceRoot, '');
  const abs = await resolveInside(workspaceRoot, clientPath);
  const logical = path.resolve(root, clientPath.replace(/^\/+/, ''));
  return { root, abs, realRel: toRelative(root, abs), logicalRel: toRelative(root, logical) };
}

/**
 * True when a relative path names `.git` or something inside it. The
 * comparison ignores case because the default macOS volume does too, so
 * `.GIT/config` is the same file there.
 */
export function touchesGitDir(relative: string): boolean {
  return relative.split('/').some((segment) => segment.toLowerCase() === '.git');
}

export function compareNames(a: string, b: string): number {
  const la = a.toLowerCase();
  const lb = b.toLowerCase();
  if (la !== lb) return la < lb ? -1 : 1;
  return a < b ? -1 : a > b ? 1 : 0;
}

export function errnoCode(err: unknown): string | undefined {
  return (err as NodeJS.ErrnoException | null)?.code;
}
