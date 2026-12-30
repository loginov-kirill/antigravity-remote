import { memo, useCallback, useEffect, useMemo, useRef, useState, type KeyboardEvent } from 'react';
import clsx from 'clsx';
import { ChevronRight, File, FileSymlink, Folder, RefreshCw, Search, X } from 'lucide-react';
import type { FileEntry, Id } from '@pod/protocol';
import { api, describeError } from '../../lib/api.ts';
import { folderFreshness, freshness, type Freshness } from '../../lib/edits.ts';
import { useGitRevision, useMediaQuery, useNow } from '../../lib/hooks.ts';
import { data, useData } from '../../state/store.ts';
import { VirtualList } from './VirtualList.tsx';
import {
  EMPTY_TREE,
  ROOT_DIR,
  flattenTree,
  insertListing,
  missingListings,
  revealPath,
  setExpanded,
  setLoading,
  splitPath,
  toggleDir,
  visibleDirs,
  type TreeRow,
  type TreeState,
} from './tree.ts';

export interface FileTreeProps {
  workspaceId: Id;
  /** The file shown in the viewer, highlighted in the tree. */
  selectedPath: string | null;
  onOpen(path: string): void;
}

type ListRow = TreeRow | { kind: 'result'; key: string; entry: FileEntry };

/** Open folders and their listings per workspace, for as long as the page lives. */
const treeCache = new Map<Id, TreeState>();
// The filter text, kept the same way: in a narrow panel the tree unmounts while a file is open.
const queryCache = new Map<Id, string>();

const SEARCH_DEBOUNCE_MS = 180;
const ROW_HEIGHT = 24;
const ROW_HEIGHT_TOUCH = 38;
const INDENT_PX = 12;

interface RowProps {
  row: ListRow;
  index: number;
  height: number;
  selected: boolean;
  /** The agent edited this file (or something in this folder) a moment ago. */
  fresh: Freshness;
  onActivate(row: ListRow): void;
}

const Row = memo(function Row({ row, index, height, selected, fresh, onActivate }: RowProps) {
  if (row.kind === 'note') {
    return (
      <div className="files-row files-row-note" style={{ height, paddingLeft: 27 + row.depth * INDENT_PX }}>
        {row.text}
      </div>
    );
  }
  const { entry } = row;
  const isDir = entry.type === 'dir';
  const depth = row.kind === 'entry' ? row.depth : 0;
  const expanded = row.kind === 'entry' && row.expanded;
  const loading = row.kind === 'entry' && row.loading;
  let icon;
  if (row.kind === 'entry' && isDir) {
    icon = loading ? (
      <span className="spinner files-row-spinner" />
    ) : (
      <ChevronRight size={13} className={clsx('files-chevron', expanded && 'files-chevron-open')} aria-hidden="true" />
    );
  } else if (isDir) {
    icon = <Folder size={13} className="files-row-icon" aria-hidden="true" />;
  } else if (entry.type === 'symlink') {
    icon = <FileSymlink size={13} className="files-row-icon" aria-hidden="true" />;
  } else {
    icon = <File size={13} className="files-row-icon" aria-hidden="true" />;
  }
  return (
    <button
      type="button"
      data-index={index}
      className={clsx(
        'files-row',
        isDir && 'files-row-dir',
        selected && 'files-row-selected',
        entry.ignored && 'files-row-ignored',
        fresh && `files-row-${fresh}`,
      )}
      style={{ height, paddingLeft: 8 + depth * INDENT_PX }}
      title={`${entry.path}${entry.ignored ? ' (ignored by git)' : ''}${fresh ? ' (edited by the agent just now)' : ''}`}
      aria-expanded={row.kind === 'entry' && isDir ? expanded : undefined}
      aria-current={selected ? 'true' : undefined}
      onClick={() => onActivate(row)}
    >
      {icon}
      <span className="files-row-name truncate">{entry.name}</span>
      {row.kind === 'result' ? <span className="files-row-where truncate">{splitPath(entry.path).dir}</span> : null}
      {fresh ? <span className="files-row-fresh" role="img" aria-label="Edited just now" /> : null}
    </button>
  );
});

/** The left column of the Files panel: a filter box over a lazily loaded tree. */
export const FileTree = memo(function FileTree({ workspaceId, selectedPath, onOpen }: FileTreeProps) {
  const [tree, setTree] = useState<TreeState>(() => {
    const cached = treeCache.get(workspaceId);
    // Requests of the previous mount are gone, so nothing is loading anymore.
    return cached ? { ...cached, loading: new Set<string>() } : EMPTY_TREE;
  });
  const [rootError, setRootError] = useState<string | null>(null);
  const [query, setQuery] = useState(() => queryCache.get(workspaceId) ?? '');
  const [results, setResults] = useState<FileEntry[] | null>(null);
  const [searching, setSearching] = useState(false);
  const [refreshing, setRefreshing] = useState(false);
  const revision = useGitRevision(workspaceId);
  const touch = useMediaQuery('(pointer: coarse)');
  const rowHeight = touch ? ROW_HEIGHT_TOUCH : ROW_HEIGHT;
  // Files the agent just edited glow for a while, so the tick keeps them fading on time.
  const edits = useData((s) => s.recentEdits[workspaceId]);
  const now = useNow(5_000);
  const freshnessOf = (row: ListRow): Freshness => {
    if (row.kind === 'note' || !edits) return null;
    if (row.entry.type === 'dir') return folderFreshness(edits, row.entry.path, now);
    return freshness(edits[row.entry.path], now);
  };
  const scrollRef = useRef<HTMLDivElement>(null);
  const alive = useRef(true);
  const treeRef = useRef(tree);
  treeRef.current = tree;

  useEffect(() => {
    alive.current = true;
    return () => {
      alive.current = false;
    };
  }, []);

  useEffect(() => {
    treeCache.set(workspaceId, tree);
  }, [workspaceId, tree]);

  useEffect(() => {
    queryCache.set(workspaceId, query);
  }, [workspaceId, query]);

  // First listing of every folder that is open but not loaded yet: the root,
  // a folder that was just opened, or the folders above a revealed file.
  useEffect(() => {
    if (rootError) return;
    const missing = missingListings(tree);
    if (!missing.length) return;
    setTree((current) => missing.reduce((state, dir) => setLoading(state, dir, true), current));
    for (const dir of missing) {
      api.files.list(workspaceId, dir).then(
        (entries) => {
          if (alive.current) setTree((current) => insertListing(current, dir, entries));
        },
        (err: unknown) => {
          if (!alive.current) return;
          if (dir === ROOT_DIR) {
            setRootError(describeError(err));
            setTree((current) => setLoading(current, dir, false));
            return;
          }
          // Close the folder again, otherwise this effect would retry forever.
          setTree((current) => setExpanded(setLoading(current, dir, false), dir, false));
          data().toast('error', `Could not open ${dir}: ${describeError(err)}`);
        },
      );
    }
  }, [tree, workspaceId, rootError]);

  /** Re-read every folder on screen without touching what is open. */
  const refresh = useCallback(async () => {
    const state = treeRef.current;
    const dirs = visibleDirs(state).filter((dir) => dir in state.listings);
    if (!dirs.length) return;
    await Promise.all(
      dirs.map((dir) =>
        api.files.list(workspaceId, dir).then(
          (entries) => {
            if (alive.current) setTree((current) => insertListing(current, dir, entries));
          },
          () => {
            // A folder that vanished disappears with its parent's listing.
          },
        ),
      ),
    );
  }, [workspaceId]);

  // On mount the cached listings may be stale, and after that the agent keeps changing files.
  useEffect(() => {
    void refresh();
  }, [revision, refresh]);

  useEffect(() => {
    if (selectedPath) setTree((current) => revealPath(current, selectedPath));
  }, [selectedPath]);

  useEffect(() => {
    const q = query.trim();
    if (!q) {
      setResults(null);
      setSearching(false);
      return;
    }
    let cancelled = false;
    setSearching(true);
    const timer = window.setTimeout(() => {
      api.files.search(workspaceId, q).then(
        (entries) => {
          if (cancelled) return;
          setResults(entries);
          setSearching(false);
        },
        (err: unknown) => {
          if (cancelled) return;
          setResults([]);
          setSearching(false);
          data().toast('error', `Search failed: ${describeError(err)}`);
        },
      );
    }, SEARCH_DEBOUNCE_MS);
    return () => {
      cancelled = true;
      window.clearTimeout(timer);
    };
  }, [query, workspaceId]);

  const filtering = query.trim().length > 0;
  const rows = useMemo<ListRow[]>(() => {
    if (filtering) return (results ?? []).map((entry) => ({ kind: 'result', key: entry.path, entry }));
    return flattenTree(tree);
  }, [filtering, results, tree]);
  const rowsRef = useRef(rows);
  rowsRef.current = rows;

  const activate = useCallback(
    (row: ListRow) => {
      if (row.kind === 'note') return;
      const { entry } = row;
      if (entry.type !== 'dir') {
        onOpen(entry.path);
        return;
      }
      if (row.kind === 'result') {
        // A folder found by the filter: go back to the tree with it opened.
        setQuery('');
        setTree((current) => setExpanded(revealPath(current, entry.path), entry.path, true));
        return;
      }
      setTree((current) => toggleDir(current, entry.path));
    },
    [onOpen],
  );

  const focusRow = (index: number) => {
    const node = scrollRef.current;
    if (!node) return;
    const top = index * rowHeight;
    if (top < node.scrollTop) node.scrollTop = top;
    else if (top + rowHeight > node.scrollTop + node.clientHeight) node.scrollTop = top + rowHeight - node.clientHeight;
    // The row may only be mounted after the scroll position changed.
    requestAnimationFrame(() => node.querySelector<HTMLElement>(`[data-index="${index}"]`)?.focus());
  };

  const onKeyDown = (event: KeyboardEvent<HTMLDivElement>) => {
    const origin = (event.target as HTMLElement).closest<HTMLElement>('[data-index]');
    if (!origin) return;
    const index = Number(origin.dataset.index);
    const row = rowsRef.current[index];
    if (!row) return;
    const step = (direction: 1 | -1) => {
      let next = index + direction;
      // Skip the "Loading..." and "Empty folder" lines, which cannot take focus.
      while (rowsRef.current[next]?.kind === 'note') next += direction;
      if (next < 0 || next >= rowsRef.current.length) return;
      event.preventDefault();
      focusRow(next);
    };
    if (event.key === 'ArrowDown') step(1);
    else if (event.key === 'ArrowUp') step(-1);
    else if (row.kind === 'entry' && row.entry.type === 'dir') {
      if ((event.key === 'ArrowRight' && !row.expanded) || (event.key === 'ArrowLeft' && row.expanded)) {
        event.preventDefault();
        activate(row);
      }
    }
  };

  const onRefresh = async () => {
    if (rootError) {
      setRootError(null);
      return;
    }
    setRefreshing(true);
    await refresh();
    if (alive.current) setRefreshing(false);
  };

  let notice: string | null = null;
  if (filtering) {
    if (results === null) notice = 'Searching...';
    else if (results.length === 0) notice = searching ? 'Searching...' : 'No files match';
  } else if (!rootError && tree.listings[ROOT_DIR]?.length === 0) {
    notice = 'This folder is empty';
  }

  return (
    <div className="files-tree">
      <div className="files-filter">
        <Search size={13} className="files-filter-icon" aria-hidden="true" />
        <input
          className="files-filter-input"
          type="text"
          inputMode="search"
          enterKeyHint="search"
          value={query}
          placeholder="Filter files..."
          aria-label="Filter files"
          spellCheck={false}
          autoCapitalize="off"
          autoCorrect="off"
          onChange={(event) => setQuery(event.target.value)}
          onKeyDown={(event) => {
            if (event.key === 'Escape' && query) {
              event.stopPropagation();
              setQuery('');
            } else if (event.key === 'ArrowDown' && rows.length) {
              event.preventDefault();
              focusRow(0);
            }
          }}
        />
        {searching ? <span className="spinner files-filter-spinner" /> : null}
        {query ? (
          <button type="button" className="icon-btn sm" aria-label="Clear filter" onClick={() => setQuery('')}>
            <X size={13} />
          </button>
        ) : (
          <button
            type="button"
            className="icon-btn sm"
            aria-label="Refresh files"
            title="Refresh"
            disabled={refreshing}
            onClick={() => void onRefresh()}
          >
            <RefreshCw size={13} className={clsx(refreshing && 'files-spin')} />
          </button>
        )}
      </div>
      {rootError && !filtering ? (
        <div className="empty-state files-tree-state">
          <div>Could not list the files</div>
          <div className="files-muted">{rootError}</div>
          <button type="button" className="btn sm sec" onClick={() => setRootError(null)}>
            Retry
          </button>
        </div>
      ) : notice ? (
        <div className="files-tree-note" role="status">
          {notice}
        </div>
      ) : (
        <VirtualList
          items={rows}
          rowHeight={rowHeight}
          scrollRef={scrollRef}
          className="files-list"
          label={filtering ? 'Matching files' : 'Files'}
          onKeyDown={onKeyDown}
          renderRow={(row, index) => (
            <Row
              key={row.key}
              row={row}
              index={index}
              height={rowHeight}
              selected={row.kind !== 'note' && row.entry.path === selectedPath}
              fresh={freshnessOf(row)}
              onActivate={activate}
            />
          )}
        />
      )}
    </div>
  );
});
