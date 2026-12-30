import { useCallback, useEffect, useRef, useState, useSyncExternalStore } from 'react';
import type { Id } from '@pod/protocol';
import { useData, useTranscript, type TranscriptState } from '../state/store.ts';
import { loadTranscript } from './actions.ts';
import { describeError } from './api.ts';
import { events } from './ws.ts';

/** Below this width the app switches to the phone layout. */
export const MOBILE_QUERY = '(max-width: 860px)';

export function useMediaQuery(query: string): boolean {
  const subscribe = useCallback(
    (onChange: () => void) => {
      const media = window.matchMedia(query);
      media.addEventListener('change', onChange);
      return () => media.removeEventListener('change', onChange);
    },
    [query],
  );
  return useSyncExternalStore(subscribe, () => window.matchMedia(query).matches);
}

export function useIsMobile(): boolean {
  return useMediaQuery(MOBILE_QUERY);
}

/** A timestamp that ticks, so relative times ("5m") stay fresh. */
export function useNow(intervalMs = 30_000): number {
  const [now, setNow] = useState(() => Date.now());
  useEffect(() => {
    const timer = window.setInterval(() => setNow(Date.now()), intervalMs);
    return () => window.clearInterval(timer);
  }, [intervalMs]);
  return now;
}

export interface AsyncState<T> {
  data: T | undefined;
  error: string | null;
  loading: boolean;
  reload(): void;
}

/**
 * Run an async loader and keep its latest result. Reloads when `deps`
 * change. A slower earlier call never overwrites a newer one. The previous
 * data stays visible while a reload is in flight.
 */
export function useAsync<T>(loader: () => Promise<T>, deps: readonly unknown[]): AsyncState<T> {
  const [state, setState] = useState<{ data: T | undefined; error: string | null; loading: boolean }>({
    data: undefined,
    error: null,
    loading: true,
  });
  const [tick, setTick] = useState(0);
  const loaderRef = useRef(loader);
  loaderRef.current = loader;

  useEffect(() => {
    let cancelled = false;
    setState((s) => ({ ...s, loading: true }));
    loaderRef
      .current()
      .then((result) => {
        if (!cancelled) setState({ data: result, error: null, loading: false });
      })
      .catch((err: unknown) => {
        if (!cancelled) setState((s) => ({ data: s.data, error: describeError(err), loading: false }));
      });
    return () => {
      cancelled = true;
    };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [...deps, tick]);

  const reload = useCallback(() => setTick((t) => t + 1), []);
  return { ...state, reload };
}

/**
 * Keep a session's transcript loaded and live: subscribes to its frames,
 * fetches the newest page, and refetches after a reconnect.
 */
export function useLiveTranscript(sessionId: Id | null | undefined): TranscriptState {
  const transcript = useTranscript(sessionId);
  const connection = useData((s) => s.connection);
  useEffect(() => {
    if (!sessionId || connection !== 'online') return;
    const unsubscribe = events.subscribe(sessionId);
    void loadTranscript(sessionId);
    return unsubscribe;
  }, [sessionId, connection]);
  return transcript;
}

/** Git state of a workspace changed: use the returned number as a reload dependency. */
export function useGitRevision(workspaceId: Id | null | undefined): number {
  return useData((s) => (workspaceId ? (s.gitRevision[workspaceId] ?? 0) : 0));
}

const isMac = typeof navigator !== 'undefined' && /Mac|iPhone|iPad/.test(navigator.platform);

/** "mod+k", "mod+shift+p", "escape". `mod` is Cmd on Apple devices and Ctrl elsewhere. */
export function matchesHotkey(event: KeyboardEvent, combo: string): boolean {
  const parts = combo.toLowerCase().split('+');
  const key = parts[parts.length - 1];
  const wantMod = parts.includes('mod');
  const wantShift = parts.includes('shift');
  const wantAlt = parts.includes('alt');
  const mod = isMac ? event.metaKey : event.ctrlKey;
  if (wantMod !== mod) return false;
  if (wantShift !== event.shiftKey) return false;
  if (wantAlt !== event.altKey) return false;
  return event.key.toLowerCase() === key;
}

export function useHotkey(combo: string, handler: (event: KeyboardEvent) => void, enabled = true): void {
  const handlerRef = useRef(handler);
  handlerRef.current = handler;
  useEffect(() => {
    if (!enabled) return;
    const onKey = (event: KeyboardEvent) => {
      if (matchesHotkey(event, combo)) handlerRef.current(event);
    };
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  }, [combo, enabled]);
}

/** Label for a shortcut hint, e.g. "⌘K" on a Mac and "Ctrl+K" elsewhere. */
export function hotkeyLabel(combo: string): string {
  return combo
    .split('+')
    .map((part) => {
      const p = part.toLowerCase();
      if (p === 'mod') return isMac ? '\u2318' : 'Ctrl+';
      if (p === 'shift') return isMac ? '\u21E7' : 'Shift+';
      if (p === 'alt') return isMac ? '\u2325' : 'Alt+';
      return part.length === 1 ? part.toUpperCase() : part;
    })
    .join('');
}

/** True when the app runs inside the native desktop shell. */
export function isDesktopShell(): boolean {
  return document.documentElement.classList.contains('pod-desktop');
}
