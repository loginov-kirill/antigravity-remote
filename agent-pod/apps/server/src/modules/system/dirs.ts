import type { Dirent } from 'node:fs';
import fs from 'node:fs/promises';
import path from 'node:path';
import { HttpError, badRequest, forbidden, notFound } from '../../util/errors.ts';
import { resolveInside } from '../../util/paths.ts';

export interface DirEntry {
  name: string;
  path: string;
  isGitRepo: boolean;
}

export interface DirListing {
  path: string;
  parent: string | null;
  dirs: DirEntry[];
}

/** A folder with more children than this is not something to pick a project from. */
const MAX_ENTRIES = 5000;

function compareNames(a: string, b: string): number {
  const la = a.toLowerCase();
  const lb = b.toLowerCase();
  if (la !== lb) return la < lb ? -1 : 1;
  return a < b ? -1 : a > b ? 1 : 0;
}

async function exists(p: string): Promise<boolean> {
  try {
    await fs.lstat(p);
    return true;
  } catch {
    return false;
  }
}

/** `resolveInside` takes a path relative to its root, so absolute input is rebased first. */
async function resolveInHome(home: string, target: string): Promise<string> {
  const relative = path.isAbsolute(target) ? path.relative(home, target) : target;
  try {
    return await resolveInside(home, relative);
  } catch (err) {
    if (err instanceof HttpError && err.status === 403) {
      throw forbidden('Only folders inside your home directory can be browsed', 'path_outside_home');
    }
    throw err;
  }
}

/**
 * One level of the folder browser behind "Add project". It is confined to
 * the home directory, symlinks included, so a paired device can pick a
 * project folder without getting a view of the whole disk.
 */
export async function listDirs(homeDir: string, requested: string | undefined): Promise<DirListing> {
  const home = await fs.realpath(homeDir);
  let target = (requested ?? '').trim();
  if (target.includes('\0')) throw badRequest('Invalid path');
  if (target === '' || target === '~') target = home;
  else if (target.startsWith('~/')) target = path.join(home, target.slice(2));

  const real = await resolveInHome(home, target);

  let entries: Dirent[];
  try {
    entries = await fs.readdir(real, { withFileTypes: true });
  } catch (err) {
    const code = (err as NodeJS.ErrnoException).code;
    if (code === 'ENOENT') throw notFound('Folder');
    if (code === 'ENOTDIR') throw badRequest('Not a folder', 'not_a_directory');
    if (code === 'EACCES' || code === 'EPERM') throw forbidden('This folder cannot be read', 'not_readable');
    throw err;
  }

  const visible = entries.filter((entry) => !entry.name.startsWith('.')).slice(0, MAX_ENTRIES);
  const checked = await Promise.all(
    visible.map(async (entry): Promise<DirEntry | null> => {
      const full = path.join(real, entry.name);
      try {
        if (entry.isSymbolicLink()) {
          // A link is only offered when following it stays inside home.
          const linkTarget = await resolveInHome(home, full);
          if (!(await fs.stat(linkTarget)).isDirectory()) return null;
        } else if (!entry.isDirectory()) {
          return null;
        }
        await fs.access(full, fs.constants.R_OK | fs.constants.X_OK);
      } catch {
        return null; // Unreadable, dangling or pointing outside: leave it out.
      }
      return { name: entry.name, path: full, isGitRepo: await exists(path.join(full, '.git')) };
    }),
  );

  const dirs = checked
    .filter((entry): entry is DirEntry => entry !== null)
    .sort((a, b) => Number(b.isGitRepo) - Number(a.isGitRepo) || compareNames(a.name, b.name));

  return { path: real, parent: real === home ? null : path.dirname(real), dirs };
}
