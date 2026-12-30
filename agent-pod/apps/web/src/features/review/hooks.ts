import { useCallback, useEffect, useLayoutEffect, useRef, useState, type RefObject } from 'react';
import type { DiffScope, FileDiff, GitStatus, Id } from '@pod/protocol';
import { guard } from '../../lib/actions.ts';
import { api, describeError } from '../../lib/api.ts';
import { useGitRevision } from '../../lib/hooks.ts';
import { useData } from '../../state/store.ts';

export interface GitStatusState {
  status: GitStatus | null;
  error: string | null;
  loading: boolean;
  /** Grows every time fresh status arrives. Diffs and the log reload on it. */
  rev: number;
  reload(): void;
  /** Take the status an action returned, without another round trip. */
  apply(status: GitStatus): void;
}

/**
 * Status of one workspace, kept fresh. The owner must remount this hook when
 * the workspace changes (a `key` does it), so no state leaks between workspaces.
 */
export function useGitStatus(workspaceId: Id): GitStatusState {
  const revision = useGitRevision(workspaceId);
  const connection = useData((s) => s.connection);
  const [state, setState] = useState<{ status: GitStatus | null; error: string | null; loading: boolean; rev: number }>({
    status: null,
    error: null,
    loading: true,
    rev: 0,
  });
  const alive = useRef(true);
  const inFlight = useRef(false);
  const queued = useRef(false);

  const load = useCallback(async () => {
    // One request at a time. A change that lands meanwhile triggers exactly one more.
    if (inFlight.current) {
      queued.current = true;
      return;
    }
    inFlight.current = true;
    setState((s) => (s.loading ? s : { ...s, loading: true }));
    do {
      queued.current = false;
      try {
        const status = await api.git.status(workspaceId);
        if (alive.current) setState((s) => ({ status, error: null, loading: true, rev: s.rev + 1 }));
      } catch (err) {
        // Shown in the panel with a retry button. Background reloads must not stack toasts.
        if (alive.current) setState((s) => ({ ...s, error: describeError(err) }));
      }
    } while (queued.current && alive.current);
    inFlight.current = false;
    if (alive.current) setState((s) => ({ ...s, loading: false }));
  }, [workspaceId]);

  useEffect(() => {
    alive.current = true;
    void load();
    return () => {
      alive.current = false;
    };
  }, [load]);

  // An agent writes files in bursts and every write bumps the revision: wait for the burst to settle.
  const seenRevision = useRef(revision);
  useEffect(() => {
    if (seenRevision.current === revision) return;
    const timer = window.setTimeout(() => {
      seenRevision.current = revision;
      void load();
    }, 280);
    return () => window.clearTimeout(timer);
  }, [revision, load]);

  // Events are missed while the socket is down, so the state may be stale after a reconnect.
  const seenConnection = useRef(connection);
  useEffect(() => {
    const before = seenConnection.current;
    seenConnection.current = connection;
    if (connection === 'online' && before !== 'online') void load();
  }, [connection, load]);

  const apply = useCallback((status: GitStatus) => {
    // A status request already under way may have been answered before this action ran.
    if (inFlight.current) queued.current = true;
    setState((s) => ({ ...s, status, error: null, rev: s.rev + 1 }));
  }, []);

  const reload = useCallback(() => void load(), [load]);

  return { ...state, reload, apply };
}

export interface FileDiffState {
  /** `undefined` while nothing is loaded yet, `null` when the server has no diff for the file in this scope. */
  diff: FileDiff | null | undefined;
  error: string | null;
  loading: boolean;
  retry(): void;
}

const DIFF_CACHE_SIZE = 60;

/**
 * Diff of one file, cached per scope, path and status revision. While a newer
 * revision loads, the previous diff of the same file stays on screen so the
 * reader keeps their place.
 */
export function useFileDiff(workspaceId: Id, scope: DiffScope, path: string | null, rev: number): FileDiffState {
  const cache = useRef(new Map<string, FileDiff | null>());
  const [state, setState] = useState<{ target: string; diff: FileDiff | null | undefined; error: string | null; loading: boolean }>({
    target: '',
    diff: undefined,
    error: null,
    loading: false,
  });
  const [attempt, setAttempt] = useState(0);
  const target = path ? `${scope}\u0000${path}` : '';

  useEffect(() => {
    if (!path) return;
    const key = `${target}\u0000${rev}`;
    const hit = cache.current.get(key);
    if (hit !== undefined) {
      setState({ target, diff: hit, error: null, loading: false });
      return;
    }
    let cancelled = false;
    setState((s) =>
      s.target === target ? { ...s, loading: true, error: null } : { target, diff: undefined, error: null, loading: true },
    );
    api.git
      .diff(workspaceId, scope, path)
      .then((files) => {
        const diff = files.find((file) => file.path === path) ?? files[0] ?? null;
        const store = cache.current;
        store.set(key, diff);
        if (store.size > DIFF_CACHE_SIZE) {
          const oldest = store.keys().next();
          if (!oldest.done) store.delete(oldest.value);
        }
        if (!cancelled) setState({ target, diff, error: null, loading: false });
      })
      .catch((err: unknown) => {
        if (cancelled) return;
        setState((s) => ({
          target,
          diff: s.target === target ? s.diff : undefined,
          error: describeError(err),
          loading: false,
        }));
      });
    return () => {
      cancelled = true;
    };
  }, [workspaceId, scope, path, target, rev, attempt]);

  const retry = useCallback(() => setAttempt((n) => n + 1), []);

  // Right after the selection changes the state still describes the previous file.
  if (!path || state.target !== target) return { diff: undefined, error: null, loading: Boolean(path), retry };
  return { diff: state.diff, error: state.error, loading: state.loading, retry };
}

export interface Busy {
  busy: ReadonlySet<string>;
  /**
   * Run one user action. It is ignored while the same action is already
   * running, and a failure becomes a toast with the server's own wording.
   */
  run<T>(key: string, action: () => Promise<T>): Promise<T | undefined>;
}

const NOTHING_BUSY: ReadonlySet<string> = new Set();

export function useBusy(): Busy {
  const [busy, setBusy] = useState<ReadonlySet<string>>(NOTHING_BUSY);
  const running = useRef(new Set<string>());
  const alive = useRef(true);
  useEffect(() => {
    alive.current = true;
    return () => {
      alive.current = false;
    };
  }, []);

  const run = useCallback(async <T,>(key: string, action: () => Promise<T>): Promise<T | undefined> => {
    if (running.current.has(key)) return undefined;
    running.current.add(key);
    setBusy(new Set(running.current));
    try {
      return await guard(action());
    } finally {
      running.current.delete(key);
      if (alive.current) setBusy(running.current.size ? new Set(running.current) : NOTHING_BUSY);
    }
  }, []);

  return { busy, run };
}

/**
 * Width of an element in whole character columns of `charPx`. Counting in
 * columns means a drag resize re-renders the rows every few pixels, not on each one.
 */
export function useColumns(ref: RefObject<HTMLElement | null>, charPx: number): number {
  const [columns, setColumns] = useState(0);
  useLayoutEffect(() => {
    const node = ref.current;
    if (!node) return;
    const measure = (width: number) => setColumns(Math.floor(width / charPx));
    // The content box, like the observer reports it, so the first value is not a few columns too wide.
    const style = getComputedStyle(node);
    measure(node.clientWidth - (parseFloat(style.paddingLeft) || 0) - (parseFloat(style.paddingRight) || 0));
    if (typeof ResizeObserver === 'undefined') return;
    const observer = new ResizeObserver((entries) => {
      const entry = entries[entries.length - 1];
      if (entry) measure(entry.contentRect.width);
    });
    observer.observe(node);
    return () => observer.disconnect();
  }, [ref, charPx]);
  return columns;
}
