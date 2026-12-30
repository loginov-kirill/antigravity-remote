import type { Dirent } from 'node:fs';
import fsp from 'node:fs/promises';
import path from 'node:path';
import type { FileEntry } from '@pod/protocol';
import { badRequest, forbidden, notFound } from '../../util/errors.ts';
import { git } from '../../util/exec.ts';
import { resolveInside } from '../../util/paths.ts';
import { compareNames, errnoCode, locate, touchesGitDir } from './paths.ts';

/**
 * Which of `names` (direct children of `dir`) git ignores. Runs from the
 * listed folder itself, so a nested repository or submodule is judged by its
 * own rules. Outside a repository nothing is ignored.
 */
async function ignoredNames(dir: string, names: string[], env: NodeJS.ProcessEnv): Promise<Set<string>> {
  if (names.length === 0) return new Set();
  try {
    // The "./" keeps a name such as ":!notes" from being read as pathspec
    // magic, which would abort the whole batch. git echoes it back as sent.
    const res = await git(dir, ['check-ignore', '--stdin', '-z'], {
      env,
      input: names.map((name) => `./${name}\0`).join(''),
      timeoutMs: 10_000,
    });
    // Exit 1 means "none of them". Anything above is a git error, most often "not a repository".
    if (res.code !== 0) return new Set();
    return new Set(
      res.stdout
        .split('\0')
        .filter(Boolean)
        .map((entry) => entry.replace(/^\.\//, '')),
    );
  } catch {
    return new Set(); // git is not installed: nothing can be ignored.
  }
}

/** Size of the file a link points at, when that file is inside the workspace. */
async function linkTargetSize(root: string, relative: string): Promise<number> {
  try {
    const target = await resolveInside(root, relative);
    const st = await fsp.stat(target);
    return st.isFile() ? st.size : 0;
  } catch {
    return 0; // Dangling or pointing outside: report the link, reveal nothing about the target.
  }
}

/** One directory level: folders first, then files, case-insensitive. */
export async function listDirectory(workspaceRoot: string, dir: string, env: NodeJS.ProcessEnv): Promise<FileEntry[]> {
  const at = await locate(workspaceRoot, dir);
  if (touchesGitDir(at.realRel) || touchesGitDir(at.logicalRel)) {
    throw forbidden('The .git folder is not listed', 'git_dir_hidden');
  }

  let dirents: Dirent[];
  try {
    dirents = await fsp.readdir(at.abs, { withFileTypes: true });
  } catch (err) {
    const code = errnoCode(err);
    if (code === 'ENOENT') throw notFound('Folder');
    if (code === 'ENOTDIR') throw badRequest('Not a folder', 'not_a_directory');
    if (code === 'EACCES' || code === 'EPERM') throw forbidden('This folder cannot be read', 'not_readable');
    throw err;
  }

  const visible = dirents.filter((d) => d.name !== '.git');
  const [built, ignored] = await Promise.all([
    Promise.all(
      visible.map(async (d): Promise<FileEntry | null> => {
        // Paths are reported by real location so they match what git prints for the same file.
        const relative = at.realRel ? `${at.realRel}/${d.name}` : d.name;
        const base = { name: d.name, path: relative, ignored: false };
        if (d.isSymbolicLink()) return { ...base, type: 'symlink', size: await linkTargetSize(at.root, relative) };
        if (d.isDirectory()) return { ...base, type: 'dir', size: 0 };
        if (!d.isFile()) return null; // Sockets, pipes and devices have nothing to show.
        try {
          return { ...base, type: 'file', size: (await fsp.lstat(path.join(at.abs, d.name))).size };
        } catch {
          return null; // Deleted while we were listing.
        }
      }),
    ),
    ignoredNames(
      at.abs,
      visible.map((d) => d.name),
      env,
    ),
  ]);

  return built
    .filter((entry): entry is FileEntry => entry !== null)
    .map((entry) => (ignored.has(entry.name) ? { ...entry, ignored: true } : entry))
    .sort((a, b) => Number(b.type === 'dir') - Number(a.type === 'dir') || compareNames(a.name, b.name));
}
