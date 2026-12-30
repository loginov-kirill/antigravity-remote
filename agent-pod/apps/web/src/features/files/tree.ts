import type { FileEntry } from '@pod/protocol';

/**
 * The lazily loaded file tree as plain data. A folder's children are fetched
 * the first time it is opened, so the model is a map of listings plus the set
 * of open folders, and the rows on screen are derived from the two.
 */
export interface TreeState {
  /** Children by folder path. The workspace root is the empty string. */
  listings: Readonly<Record<string, readonly FileEntry[]>>;
  expanded: ReadonlySet<string>;
  /** Folders with a listing request in flight. */
  loading: ReadonlySet<string>;
}

export const ROOT_DIR = '';

export const EMPTY_TREE: TreeState = { listings: {}, expanded: new Set(), loading: new Set() };

export type TreeRow =
  | { kind: 'entry'; key: string; entry: FileEntry; depth: number; expanded: boolean; loading: boolean }
  | { kind: 'note'; key: string; depth: number; text: string };

const collator = new Intl.Collator('en', { numeric: true, sensitivity: 'base' });

/** Folders first, then names the way a file manager orders them ("file2" before "file10"). */
export function sortEntries(entries: readonly FileEntry[]): FileEntry[] {
  return [...entries].sort((a, b) => {
    const aDir = a.type === 'dir' ? 0 : 1;
    const bDir = b.type === 'dir' ? 0 : 1;
    return aDir - bDir || collator.compare(a.name, b.name) || (a.name < b.name ? -1 : a.name > b.name ? 1 : 0);
  });
}

function withMember(set: ReadonlySet<string>, value: string, present: boolean): ReadonlySet<string> {
  if (set.has(value) === present) return set;
  const next = new Set(set);
  if (present) next.add(value);
  else next.delete(value);
  return next;
}

function sameEntries(a: readonly FileEntry[], b: readonly FileEntry[]): boolean {
  if (a.length !== b.length) return false;
  return a.every((entry, index) => {
    const other = b[index];
    return (
      other !== undefined &&
      entry.path === other.path &&
      entry.name === other.name &&
      entry.type === other.type &&
      entry.size === other.size &&
      entry.ignored === other.ignored
    );
  });
}

/**
 * Store the children of a folder. Also ends its loading state. A refresh that
 * brings back the same children keeps the old array, so no row re-renders.
 */
export function insertListing(state: TreeState, dir: string, entries: readonly FileEntry[]): TreeState {
  const sorted = sortEntries(entries);
  const previous = state.listings[dir];
  const unchanged = previous !== undefined && sameEntries(previous, sorted);
  const loading = withMember(state.loading, dir, false);
  if (unchanged && loading === state.loading) return state;
  return {
    listings: unchanged ? state.listings : { ...state.listings, [dir]: sorted },
    expanded: state.expanded,
    loading,
  };
}

export function setLoading(state: TreeState, dir: string, loading: boolean): TreeState {
  const next = withMember(state.loading, dir, loading);
  return next === state.loading ? state : { ...state, loading: next };
}

export function setExpanded(state: TreeState, dir: string, expanded: boolean): TreeState {
  if (dir === ROOT_DIR) return state;
  const next = withMember(state.expanded, dir, expanded);
  return next === state.expanded ? state : { ...state, expanded: next };
}

/** Open a closed folder, close an open one. */
export function toggleDir(state: TreeState, dir: string): TreeState {
  return setExpanded(state, dir, !state.expanded.has(dir));
}

/** "a/b/c.ts" gives ["a", "a/b"]. */
export function ancestorDirs(path: string): string[] {
  const parts = path.split('/').filter(Boolean);
  const dirs: string[] = [];
  for (let i = 1; i < parts.length; i++) dirs.push(parts.slice(0, i).join('/'));
  return dirs;
}

/** Open every folder above a path, so the entry itself becomes a visible row. */
export function revealPath(state: TreeState, path: string): TreeState {
  let next = state;
  for (const dir of ancestorDirs(path)) next = setExpanded(next, dir, true);
  return next;
}

/**
 * Folders whose children are on screen: the root and every open folder whose
 * ancestors are all open too. These are the ones worth loading and refreshing.
 */
export function visibleDirs(state: TreeState): string[] {
  const dirs = [ROOT_DIR];
  for (const dir of state.expanded) {
    if (ancestorDirs(dir).every((ancestor) => state.expanded.has(ancestor))) dirs.push(dir);
  }
  return dirs;
}

/** Visible folders that still need their first listing. */
export function missingListings(state: TreeState): string[] {
  return visibleDirs(state).filter((dir) => !(dir in state.listings) && !state.loading.has(dir));
}

/** The rows to draw, top to bottom, with their indent level. */
export function flattenTree(state: TreeState): TreeRow[] {
  const rows: TreeRow[] = [];
  const walk = (dir: string, depth: number) => {
    const entries = state.listings[dir];
    if (!entries) {
      if (state.loading.has(dir)) rows.push({ kind: 'note', key: `${dir}\u0000loading`, depth, text: 'Loading...' });
      return;
    }
    if (entries.length === 0 && dir !== ROOT_DIR) {
      rows.push({ kind: 'note', key: `${dir}\u0000empty`, depth, text: 'Empty folder' });
      return;
    }
    for (const entry of entries) {
      const isDir = entry.type === 'dir';
      const expanded = isDir && state.expanded.has(entry.path);
      rows.push({
        kind: 'entry',
        key: entry.path,
        entry,
        depth,
        expanded,
        loading: isDir && state.loading.has(entry.path),
      });
      if (expanded) walk(entry.path, depth + 1);
    }
  };
  walk(ROOT_DIR, 0);
  return rows;
}

/** Split "src/lib/api.ts" into the folder part ("src/lib/") and the name ("api.ts"). */
export function splitPath(path: string): { dir: string; name: string } {
  const at = path.lastIndexOf('/');
  return at === -1 ? { dir: '', name: path } : { dir: path.slice(0, at + 1), name: path.slice(at + 1) };
}
