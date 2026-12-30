import fsp from 'node:fs/promises';
import path from 'node:path';
import type { FileEntry, Id } from '@pod/protocol';
import { git } from '../../util/exec.ts';
import { resolveInside } from '../../util/paths.ts';

/** Folders a plain directory walk never enters: generated, vendored or huge. */
const HEAVY_DIRS = new Set([
  '.git',
  '.hg',
  '.svn',
  'node_modules',
  'bower_components',
  'dist',
  'build',
  'out',
  'target',
  'coverage',
  '.next',
  '.nuxt',
  '.turbo',
  '.cache',
  '.parcel-cache',
  '.venv',
  'venv',
  '__pycache__',
  '.gradle',
  '.idea',
  'Pods',
  'DerivedData',
]);

const WALK_MAX_ENTRIES = 20_000;
const WALK_MAX_DEPTH = 16;
/** How many files get a stat call when the query is empty. */
const RECENT_MAX_STAT = 20_000;
const RECENT_KEEP = 200;
const STAT_CONCURRENCY = 64;
const CACHE_TTL_MS = 5000;

export const SEARCH_DEFAULT_LIMIT = 50;
export const SEARCH_MAX_LIMIT = 200;

function isSubsequence(needle: string, haystack: string): boolean {
  let at = 0;
  for (let i = 0; i < haystack.length && at < needle.length; i++) {
    if (haystack.charCodeAt(i) === needle.charCodeAt(at)) at++;
  }
  return at === needle.length;
}

/**
 * Match quality of a lowercased path against a lowercased query, lower is
 * better, -1 for no match:
 *   0 the base name is exactly the query
 *   1 the base name starts with it
 *   2 the base name contains it
 *   3 the path contains it
 *   4 its letters appear in the path in order
 * Tiers 2 to 4 are all subsequence matches; splitting them keeps a file
 * that visibly contains the query above one that only matches scattered
 * letters.
 */
export function matchTier(lowerPath: string, query: string): number {
  const slash = lowerPath.lastIndexOf('/');
  const base = slash === -1 ? lowerPath : lowerPath.slice(slash + 1);
  if (base === query) return 0;
  if (base.startsWith(query)) return 1;
  if (base.includes(query)) return 2;
  if (lowerPath.includes(query)) return 3;
  return isSubsequence(query, lowerPath) ? 4 : -1;
}

export function normalizeQuery(raw: string): string {
  return raw.trim().toLowerCase().replace(/\\/g, '/').replace(/^\.\//, '');
}

/** Every path that matches, best first. Within a tier shorter paths win, then the alphabet. */
export function rankFiles(files: readonly string[], rawQuery: string): string[] {
  const query = normalizeQuery(rawQuery);
  if (!query) return [];
  const hits: { file: string; tier: number }[] = [];
  for (const file of files) {
    const tier = matchTier(file.toLowerCase(), query);
    if (tier !== -1) hits.push({ file, tier });
  }
  hits.sort(
    (a, b) =>
      a.tier - b.tier || a.file.length - b.file.length || (a.file < b.file ? -1 : a.file > b.file ? 1 : 0),
  );
  return hits.map((hit) => hit.file);
}

/** Breadth first, so a capped walk keeps the shallow files a user is most likely to want. */
async function walk(root: string): Promise<string[]> {
  const files: string[] = [];
  const queue: { abs: string; rel: string; depth: number }[] = [{ abs: root, rel: '', depth: 0 }];
  for (let head = 0; head < queue.length && files.length < WALK_MAX_ENTRIES; head++) {
    const dir = queue[head]!;
    let dirents;
    try {
      dirents = await fsp.readdir(dir.abs, { withFileTypes: true });
    } catch {
      continue; // Unreadable folder: skip it.
    }
    dirents.sort((a, b) => (a.name < b.name ? -1 : a.name > b.name ? 1 : 0));
    for (const d of dirents) {
      const rel = dir.rel ? `${dir.rel}/${d.name}` : d.name;
      if (d.isDirectory()) {
        if (!HEAVY_DIRS.has(d.name) && dir.depth < WALK_MAX_DEPTH) {
          queue.push({ abs: path.join(dir.abs, d.name), rel, depth: dir.depth + 1 });
        }
      } else if (d.isFile() || d.isSymbolicLink()) {
        // Links are listed but never entered, so the walk cannot leave the workspace.
        files.push(rel);
        if (files.length >= WALK_MAX_ENTRIES) break;
      }
    }
  }
  return files;
}

async function listFiles(root: string, env: NodeJS.ProcessEnv): Promise<string[]> {
  try {
    const res = await git(root, ['ls-files', '--cached', '--others', '--exclude-standard', '-z'], {
      env,
      timeoutMs: 15_000,
      maxBufferBytes: 64 * 1024 * 1024,
    });
    // An unmerged path is printed once per stage: keep one.
    if (res.code === 0) return [...new Set(res.stdout.split('\0').filter(Boolean))];
  } catch {
    // git is not installed: fall through to the walk.
  }
  return walk(root);
}

async function statEntry(root: string, relative: string): Promise<{ entry: FileEntry; mtimeMs: number } | null> {
  try {
    const st = await fsp.lstat(path.join(root, relative));
    const type: FileEntry['type'] = st.isSymbolicLink() ? 'symlink' : st.isDirectory() ? 'dir' : 'file';
    return {
      entry: {
        name: path.posix.basename(relative),
        path: relative,
        type,
        size: type === 'file' ? st.size : 0,
        // Both sources already leave ignored files out.
        ignored: false,
      },
      mtimeMs: st.mtimeMs,
    };
  } catch {
    return null; // Still in the index but gone from disk.
  }
}

async function mapLimited<T, R>(items: readonly T[], limit: number, fn: (item: T) => Promise<R>): Promise<R[]> {
  const results = new Array<R>(items.length);
  let next = 0;
  const worker = async () => {
    while (next < items.length) {
      const index = next++;
      results[index] = await fn(items[index]!);
    }
  };
  await Promise.all(Array.from({ length: Math.min(limit, items.length) }, worker));
  return results;
}

interface Snapshot {
  at: number;
  root: string;
  files: Promise<string[]>;
  recent: Promise<FileEntry[]> | null;
}

/**
 * File-name search for the @-mention picker and quick open. The list of
 * candidate files is rebuilt at most every few seconds per workspace,
 * because both pickers fire a request per keystroke.
 */
export class FileIndex {
  private readonly snapshots = new Map<Id, Snapshot>();

  constructor(private readonly env: NodeJS.ProcessEnv) {}

  clear(): void {
    this.snapshots.clear();
  }

  private snapshot(workspaceId: Id, root: string): Snapshot {
    const now = Date.now();
    const cached = this.snapshots.get(workspaceId);
    if (cached && cached.root === root && now - cached.at < CACHE_TTL_MS) return cached;
    // Drop what other workspaces left behind, so closed ones do not pin their lists.
    for (const [id, snap] of this.snapshots) {
      if (now - snap.at >= CACHE_TTL_MS) this.snapshots.delete(id);
    }
    const fresh: Snapshot = { at: now, root, files: listFiles(root, this.env), recent: null };
    fresh.files.catch(() => {
      if (this.snapshots.get(workspaceId) === fresh) this.snapshots.delete(workspaceId);
    });
    this.snapshots.set(workspaceId, fresh);
    return fresh;
  }

  async search(workspaceId: Id, workspaceRoot: string, query: string, limit: number): Promise<FileEntry[]> {
    const root = await resolveInside(workspaceRoot, '');
    const snap = this.snapshot(workspaceId, root);
    const files = await snap.files;

    if (!normalizeQuery(query)) {
      snap.recent ??= this.recent(root, files);
      return (await snap.recent).slice(0, limit);
    }

    // Stat only as many candidates as it takes to fill the page.
    const ranked = rankFiles(files, query);
    const results: FileEntry[] = [];
    for (let at = 0; at < ranked.length && results.length < limit; ) {
      const chunk = ranked.slice(at, at + (limit - results.length));
      at += chunk.length;
      for (const found of await Promise.all(chunk.map((rel) => statEntry(root, rel)))) {
        if (found) results.push(found.entry);
      }
    }
    return results;
  }

  /** Most recently modified regular files, newest first. */
  private async recent(root: string, files: string[]): Promise<FileEntry[]> {
    const stats = await mapLimited(files.slice(0, RECENT_MAX_STAT), STAT_CONCURRENCY, (rel) => statEntry(root, rel));
    return stats
      .filter((s): s is NonNullable<typeof s> => s !== null && s.entry.type === 'file')
      .sort((a, b) => b.mtimeMs - a.mtimeMs || (a.entry.path < b.entry.path ? -1 : 1))
      .slice(0, RECENT_KEEP)
      .map((s) => s.entry);
  }
}
