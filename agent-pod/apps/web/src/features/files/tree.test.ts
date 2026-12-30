import { describe, expect, it } from 'vitest';
import type { FileEntry } from '@pod/protocol';
import {
  EMPTY_TREE,
  ROOT_DIR,
  ancestorDirs,
  flattenTree,
  insertListing,
  missingListings,
  revealPath,
  setExpanded,
  setLoading,
  sortEntries,
  splitPath,
  toggleDir,
  visibleDirs,
  type TreeRow,
} from './tree.ts';

function entry(path: string, type: FileEntry['type'] = 'file', ignored = false): FileEntry {
  return { name: path.split('/').pop() ?? path, path, type, size: type === 'dir' ? 0 : 10, ignored };
}

/** "depth:name" per row, with a marker for open folders and for notes. */
function shape(rows: TreeRow[]): string[] {
  return rows.map((row) =>
    row.kind === 'note' ? `${row.depth}:(${row.text})` : `${row.depth}:${row.entry.name}${row.expanded ? '/' : ''}`,
  );
}

const root = [entry('README.md'), entry('src', 'dir'), entry('node_modules', 'dir', true), entry('package.json')];

describe('sortEntries', () => {
  it('puts folders first and orders names like a file manager', () => {
    const sorted = sortEntries([entry('file10.ts'), entry('b', 'dir'), entry('file2.ts'), entry('A', 'dir')]);
    expect(sorted.map((e) => e.name)).toEqual(['A', 'b', 'file2.ts', 'file10.ts']);
  });

  it('does not change the array it was given', () => {
    const input = [entry('b'), entry('a')];
    sortEntries(input);
    expect(input.map((e) => e.name)).toEqual(['b', 'a']);
  });
});

describe('insertListing', () => {
  it('stores a sorted listing and ends the loading state of that folder', () => {
    const loading = setLoading(EMPTY_TREE, ROOT_DIR, true);
    const next = insertListing(loading, ROOT_DIR, root);
    expect(next.listings[ROOT_DIR]?.map((e) => e.name)).toEqual(['node_modules', 'src', 'package.json', 'README.md']);
    expect(next.loading.has(ROOT_DIR)).toBe(false);
  });

  it('keeps other listings untouched when a nested folder arrives', () => {
    const withRoot = insertListing(EMPTY_TREE, ROOT_DIR, root);
    const next = insertListing(withRoot, 'src', [entry('src/main.ts')]);
    expect(next.listings[ROOT_DIR]).toBe(withRoot.listings[ROOT_DIR]);
    expect(next.listings.src?.map((e) => e.path)).toEqual(['src/main.ts']);
  });

  it('returns the same state when a refresh brings back identical children', () => {
    const first = insertListing(EMPTY_TREE, ROOT_DIR, root);
    expect(insertListing(first, ROOT_DIR, [...root].reverse())).toBe(first);
  });

  it('replaces the listing when an entry changed', () => {
    const first = insertListing(EMPTY_TREE, ROOT_DIR, root);
    const next = insertListing(first, ROOT_DIR, [...root, entry('new.txt')]);
    expect(next).not.toBe(first);
    expect(next.listings[ROOT_DIR]).toHaveLength(5);
  });

  it('does not mutate the previous state', () => {
    const before = insertListing(EMPTY_TREE, ROOT_DIR, root);
    insertListing(before, 'src', [entry('src/a.ts')]);
    expect(Object.keys(before.listings)).toEqual([ROOT_DIR]);
    expect(Object.keys(EMPTY_TREE.listings)).toEqual([]);
  });
});

describe('toggleDir', () => {
  it('opens a closed folder and closes an open one', () => {
    const open = toggleDir(EMPTY_TREE, 'src');
    expect(open.expanded.has('src')).toBe(true);
    expect(toggleDir(open, 'src').expanded.has('src')).toBe(false);
    expect(EMPTY_TREE.expanded.size).toBe(0);
  });

  it('never collapses the root', () => {
    expect(toggleDir(EMPTY_TREE, ROOT_DIR)).toBe(EMPTY_TREE);
  });

  it('returns the same state when nothing changes', () => {
    const open = setExpanded(EMPTY_TREE, 'src', true);
    expect(setExpanded(open, 'src', true)).toBe(open);
  });
});

describe('flattenTree', () => {
  it('shows only the root while every folder is closed', () => {
    const tree = insertListing(EMPTY_TREE, ROOT_DIR, root);
    expect(shape(flattenTree(tree))).toEqual(['0:node_modules', '0:src', '0:package.json', '0:README.md']);
  });

  it('nests the children of an open folder under it', () => {
    let tree = insertListing(EMPTY_TREE, ROOT_DIR, root);
    tree = insertListing(tree, 'src', [entry('src/lib', 'dir'), entry('src/main.ts')]);
    tree = insertListing(tree, 'src/lib', [entry('src/lib/api.ts')]);
    tree = toggleDir(toggleDir(tree, 'src'), 'src/lib');
    expect(shape(flattenTree(tree))).toEqual([
      '0:node_modules',
      '0:src/',
      '1:lib/',
      '2:api.ts',
      '1:main.ts',
      '0:package.json',
      '0:README.md',
    ]);
  });

  it('hides a nested open folder while its parent is closed, and brings it back', () => {
    let tree = insertListing(EMPTY_TREE, ROOT_DIR, root);
    tree = insertListing(tree, 'src', [entry('src/lib', 'dir')]);
    tree = insertListing(tree, 'src/lib', [entry('src/lib/api.ts')]);
    tree = toggleDir(tree, 'src/lib');
    expect(shape(flattenTree(tree))).not.toContain('2:api.ts');
    tree = toggleDir(tree, 'src');
    expect(shape(flattenTree(tree))).toContain('2:api.ts');
  });

  it('marks a folder that is open but still loading', () => {
    let tree = insertListing(EMPTY_TREE, ROOT_DIR, root);
    tree = setLoading(toggleDir(tree, 'src'), 'src', true);
    const rows = flattenTree(tree);
    const src = rows.find((row) => row.kind === 'entry' && row.entry.path === 'src');
    expect(src).toMatchObject({ expanded: true, loading: true });
    expect(shape(rows)).toContain('1:(Loading...)');
  });

  it('says so when an open folder is empty', () => {
    let tree = insertListing(EMPTY_TREE, ROOT_DIR, root);
    tree = toggleDir(insertListing(tree, 'src', []), 'src');
    expect(shape(flattenTree(tree))).toEqual([
      '0:node_modules',
      '0:src/',
      '1:(Empty folder)',
      '0:package.json',
      '0:README.md',
    ]);
  });

  it('carries the ignored flag through to the rows', () => {
    const tree = insertListing(EMPTY_TREE, ROOT_DIR, root);
    const ignored = flattenTree(tree).filter((row) => row.kind === 'entry' && row.entry.ignored);
    expect(shape(ignored)).toEqual(['0:node_modules']);
  });

  it('gives every row a unique key', () => {
    let tree = insertListing(EMPTY_TREE, ROOT_DIR, root);
    tree = toggleDir(insertListing(tree, 'src', []), 'src');
    tree = setLoading(toggleDir(tree, 'node_modules'), 'node_modules', true);
    const keys = flattenTree(tree).map((row) => row.key);
    expect(new Set(keys).size).toBe(keys.length);
  });

  it('shows a loading line for the root before its first listing', () => {
    expect(shape(flattenTree(setLoading(EMPTY_TREE, ROOT_DIR, true)))).toEqual(['0:(Loading...)']);
    expect(flattenTree(EMPTY_TREE)).toEqual([]);
  });
});

describe('loading bookkeeping', () => {
  it('asks for the root first, then for folders that were opened', () => {
    expect(missingListings(EMPTY_TREE)).toEqual([ROOT_DIR]);
    const tree = toggleDir(insertListing(EMPTY_TREE, ROOT_DIR, root), 'src');
    expect(missingListings(tree)).toEqual(['src']);
    expect(missingListings(setLoading(tree, 'src', true))).toEqual([]);
    expect(missingListings(insertListing(tree, 'src', []))).toEqual([]);
  });

  it('ignores an open folder whose parent is closed', () => {
    const tree = toggleDir(insertListing(EMPTY_TREE, ROOT_DIR, root), 'src/lib');
    expect(visibleDirs(tree)).toEqual([ROOT_DIR]);
    expect(visibleDirs(toggleDir(tree, 'src')).sort()).toEqual([ROOT_DIR, 'src', 'src/lib']);
  });
});

describe('paths', () => {
  it('lists the folders above a path', () => {
    expect(ancestorDirs('src/lib/api.ts')).toEqual(['src', 'src/lib']);
    expect(ancestorDirs('README.md')).toEqual([]);
  });

  it('opens every folder above a revealed file', () => {
    const tree = revealPath(EMPTY_TREE, 'src/lib/api.ts');
    expect([...tree.expanded].sort()).toEqual(['src', 'src/lib']);
    expect(revealPath(EMPTY_TREE, 'README.md')).toBe(EMPTY_TREE);
  });

  it('splits a path into folder and name', () => {
    expect(splitPath('src/lib/api.ts')).toEqual({ dir: 'src/lib/', name: 'api.ts' });
    expect(splitPath('README.md')).toEqual({ dir: '', name: 'README.md' });
  });
});
