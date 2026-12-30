import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { forbidden } from './errors.ts';

export function expandHome(p: string): string {
  if (p === '~') return os.homedir();
  if (p.startsWith('~/')) return path.join(os.homedir(), p.slice(2));
  return p;
}

async function realOrSelf(p: string): Promise<string> {
  try {
    return await fs.realpath(p);
  } catch {
    // The leaf may not exist yet (a file about to be created): resolve the parent.
    const parent = path.dirname(p);
    if (parent === p) return p;
    return path.join(await realOrSelf(parent), path.basename(p));
  }
}

/**
 * Resolve `relative` inside `root` and prove the result cannot escape it,
 * symlinks included. Throws 403 otherwise. Returns the absolute path.
 */
export async function resolveInside(root: string, relative: string): Promise<string> {
  const rootReal = await realOrSelf(path.resolve(root));
  const candidate = path.resolve(rootReal, relative.replace(/^\/+/, ''));
  const real = await realOrSelf(candidate);
  const withSep = rootReal.endsWith(path.sep) ? rootReal : rootReal + path.sep;
  if (real !== rootReal && !real.startsWith(withSep)) {
    throw forbidden('Path escapes the workspace', 'path_outside_workspace');
  }
  return real;
}

/** POSIX-style relative path from root, for sending to clients. */
export function toRelative(root: string, absolute: string): string {
  return path.relative(root, absolute).split(path.sep).join('/');
}
