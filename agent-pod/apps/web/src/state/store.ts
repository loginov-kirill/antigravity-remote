import { useMemo } from 'react';
import { create } from 'zustand';
import type {
  AccountInfo,
  Automation,
  HostInfo,
  Id,
  PendingRequest,
  Project,
  ServerEvent,
  Session,
  Settings,
  Snapshot,
  TerminalInfo,
  TranscriptItem,
  TranscriptPage,
  Workspace,
} from '@pod/protocol';
import { DEFAULT_SETTINGS } from '@pod/protocol';
import { editedPathOf, withEdit } from '../lib/edits.ts';
import { useUi } from './ui.ts';

export type Connection = 'connecting' | 'online' | 'offline' | 'unauthorized';

export interface TranscriptState {
  items: TranscriptItem[];
  /** True once the first page has been fetched. */
  loaded: boolean;
  loading: boolean;
  hasMoreBefore: boolean;
}

export interface Toast {
  id: number;
  level: 'info' | 'success' | 'warn' | 'error';
  text: string;
}

const EMPTY_TRANSCRIPT: TranscriptState = { items: [], loaded: false, loading: false, hasMoreBefore: false };

export interface DataState {
  connection: Connection;
  /** True after the first snapshot arrived. */
  ready: boolean;
  host: HostInfo | null;
  settings: Settings;
  projects: Record<Id, Project>;
  workspaces: Record<Id, Workspace>;
  sessions: Record<Id, Session>;
  requests: PendingRequest[];
  automations: Record<Id, Automation>;
  terminals: Record<Id, TerminalInfo>;
  account: AccountInfo | null;
  transcripts: Record<Id, TranscriptState>;
  /** Bumped whenever git state of a workspace changed; use as a refetch key. */
  gitRevision: Record<Id, number>;
  /** Files an agent edited a moment ago, by workspace and path with the time of the edit, for the glow in the file tree. */
  recentEdits: Record<Id, Record<string, number>>;
  toasts: Toast[];

  setConnection(connection: Connection): void;
  applySnapshot(snapshot: Snapshot): void;
  applyEvent(event: ServerEvent): void;
  applyTranscriptPage(page: TranscriptPage, mode: 'replace' | 'prepend'): void;
  setTranscriptLoading(sessionId: Id, loading: boolean): void;
  /** Optimistically merge a server response without waiting for the event. */
  mergeSession(session: Session): void;
  toast(level: Toast['level'], text: string): void;
  dismissToast(id: number): void;
}

function byId<T extends { id: Id }>(items: T[]): Record<Id, T> {
  const map: Record<Id, T> = {};
  for (const item of items) map[item.id] = item;
  return map;
}

/**
 * A daemon older than this client knows nothing about the newest settings and
 * leaves them out. Filling the gaps here keeps every reader from guarding
 * against a field that is missing rather than wrong.
 */
function withSettingDefaults(settings: Settings): Settings {
  return { ...DEFAULT_SETTINGS, ...settings, notifyOn: { ...DEFAULT_SETTINGS.notifyOn, ...settings.notifyOn } };
}

function without<T>(map: Record<Id, T>, id: Id): Record<Id, T> {
  if (!(id in map)) return map;
  const next = { ...map };
  delete next[id];
  return next;
}

let toastSeq = 0;

export const useData = create<DataState>((set, get) => ({
  connection: 'connecting',
  ready: false,
  host: null,
  settings: DEFAULT_SETTINGS,
  projects: {},
  workspaces: {},
  sessions: {},
  requests: [],
  automations: {},
  terminals: {},
  account: null,
  transcripts: {},
  gitRevision: {},
  recentEdits: {},
  toasts: [],

  setConnection: (connection) => set({ connection }),

  applySnapshot: (snapshot) =>
    set({
      ready: true,
      connection: 'online',
      host: snapshot.host,
      settings: withSettingDefaults(snapshot.settings),
      projects: byId(snapshot.projects),
      workspaces: byId(snapshot.workspaces),
      sessions: byId(snapshot.sessions),
      requests: snapshot.requests,
      automations: byId(snapshot.automations),
      terminals: byId(snapshot.terminals),
      account: snapshot.account,
    }),

  applyEvent: (event) => {
    switch (event.type) {
      case 'hello':
        get().applySnapshot(event.snapshot);
        return;
      case 'pong':
        return;
      case 'project.upsert':
        set((s) => ({ projects: { ...s.projects, [event.project.id]: event.project } }));
        return;
      case 'project.remove':
        set((s) => ({ projects: without(s.projects, event.id) }));
        return;
      case 'workspace.upsert':
        set((s) => ({ workspaces: { ...s.workspaces, [event.workspace.id]: event.workspace } }));
        return;
      case 'workspace.remove':
        set((s) => ({ workspaces: without(s.workspaces, event.id) }));
        return;
      case 'session.upsert':
        set((s) => ({ sessions: { ...s.sessions, [event.session.id]: event.session } }));
        return;
      case 'session.remove':
        set((s) => ({
          sessions: without(s.sessions, event.id),
          transcripts: without(s.transcripts, event.id),
          requests: s.requests.filter((r) => r.sessionId !== event.id),
        }));
        // What was typed or quoted for a session that is gone would only sit in local storage.
        useUi.getState().setDraft(event.id, '');
        useUi.getState().clearQuoteNotes(event.id);
        return;
      case 'transcript.append':
        // Streamed text is buffered until the next frame. Apply it first, so events
        // reach the transcript in the order the server sent them.
        flushDeltas();
        set((s) => {
          const current = s.transcripts[event.sessionId];
          // Before the first page loads, appended items would leave a gap. Skip them:
          // the page fetch returns everything.
          if (!current?.loaded) return s;
          const known = new Set(current.items.map((i) => i.id));
          const fresh = event.items.filter((i) => !known.has(i.id));
          if (!fresh.length) return s;
          const next: Partial<DataState> = {
            transcripts: { ...s.transcripts, [event.sessionId]: { ...current, items: [...current.items, ...fresh] } },
          };
          // An edit that just started lights its file up in the tree for a while.
          const workspaceId = s.sessions[event.sessionId]?.workspaceId;
          if (workspaceId) {
            let edits = s.recentEdits[workspaceId];
            for (const item of fresh) {
              const path = item.kind === 'tool' ? editedPathOf(item) : null;
              if (path) edits = withEdit(edits ?? {}, path, Date.now());
            }
            if (edits && edits !== s.recentEdits[workspaceId]) next.recentEdits = { ...s.recentEdits, [workspaceId]: edits };
          }
          return next;
        });
        return;
      case 'transcript.patch':
        // Same ordering rule: the final text of a reply arrives as a patch, and buffered
        // deltas applied after it would repeat the tail of the reply.
        flushDeltas();
        set((s) => {
          const current = s.transcripts[event.sessionId];
          if (!current?.loaded) return s;
          const at = current.items.findIndex((i) => i.id === event.id);
          if (at === -1) return s;
          const items = current.items.slice();
          items[at] = { ...items[at], ...event.patch } as TranscriptItem;
          return { transcripts: { ...s.transcripts, [event.sessionId]: { ...current, items } } };
        });
        return;
      case 'transcript.delta':
        queueDelta(event.sessionId, event.id, event.text, event.offset);
        return;
      case 'request.open':
        set((s) => ({ requests: [...s.requests.filter((r) => r.id !== event.request.id), event.request] }));
        return;
      case 'request.close':
        set((s) => ({ requests: s.requests.filter((r) => r.id !== event.id) }));
        return;
      case 'automation.upsert':
        set((s) => ({ automations: { ...s.automations, [event.automation.id]: event.automation } }));
        return;
      case 'automation.remove':
        set((s) => ({ automations: without(s.automations, event.id) }));
        return;
      case 'terminal.upsert':
        set((s) => ({ terminals: { ...s.terminals, [event.terminal.id]: event.terminal } }));
        return;
      case 'terminal.remove':
        set((s) => ({ terminals: without(s.terminals, event.id) }));
        return;
      case 'git.changed':
        set((s) => ({
          gitRevision: { ...s.gitRevision, [event.workspaceId]: (s.gitRevision[event.workspaceId] ?? 0) + 1 },
        }));
        return;
      case 'settings':
        set({ settings: withSettingDefaults(event.settings) });
        return;
      case 'host':
        set({ host: event.host });
        return;
      case 'account':
        set({ account: event.account });
        return;
      case 'toast':
        get().toast(event.level, event.text);
        return;
    }
  },

  applyTranscriptPage: (page, mode) => {
    // Buffered text belongs to the items as they were before this page.
    flushDeltas();
    set((s) => {
      const current = s.transcripts[page.sessionId] ?? EMPTY_TRANSCRIPT;
      let items: TranscriptItem[];
      if (mode === 'prepend') {
        const known = new Set(current.items.map((i) => i.id));
        items = [...page.items.filter((i) => !known.has(i.id)), ...current.items];
      } else {
        // Keep anything that streamed in while the page was in flight.
        const fetched = new Set(page.items.map((i) => i.id));
        const lastFetchedSeq = page.items[page.items.length - 1]?.seq ?? 0;
        const tail = current.items.filter((i) => !fetched.has(i.id) && i.seq > lastFetchedSeq);
        items = [...page.items, ...tail];
      }
      return {
        transcripts: {
          ...s.transcripts,
          [page.sessionId]: { items, loaded: true, loading: false, hasMoreBefore: page.hasMoreBefore },
        },
      };
    });
  },

  setTranscriptLoading: (sessionId, loading) =>
    set((s) => ({
      transcripts: { ...s.transcripts, [sessionId]: { ...(s.transcripts[sessionId] ?? EMPTY_TRANSCRIPT), loading } },
    })),

  mergeSession: (session) => set((s) => ({ sessions: { ...s.sessions, [session.id]: session } })),

  toast: (level, text) => {
    const id = ++toastSeq;
    set((s) => ({ toasts: [...s.toasts.slice(-3), { id, level, text }] }));
    window.setTimeout(() => get().dismissToast(id), level === 'error' ? 6000 : 3200);
  },

  dismissToast: (id) => set((s) => ({ toasts: s.toasts.filter((t) => t.id !== id) })),
}));

// ---------------------------------------------------------------------------
// Streamed text arrives as many tiny deltas. Applying each one would rebuild
// the transcript array dozens of times per second, so they are coalesced and
// flushed once per animation frame.
// ---------------------------------------------------------------------------

interface PendingDelta {
  sessionId: Id;
  id: Id;
  text: string;
  /** Length of the item's text before the first buffered piece, when the server said so. */
  offset: number | undefined;
}

const pendingDeltas = new Map<string, PendingDelta>();
let flushScheduled = false;

function queueDelta(sessionId: Id, id: Id, text: string, offset: number | undefined): void {
  const key = `${sessionId}\u0000${id}`;
  const existing = pendingDeltas.get(key);
  // Pieces of one item arrive in order, so the first offset covers the whole buffer.
  if (existing) existing.text += text;
  else pendingDeltas.set(key, { sessionId, id, text, offset });
  if (flushScheduled) return;
  flushScheduled = true;
  const schedule = typeof requestAnimationFrame === 'function' ? requestAnimationFrame : (fn: () => void) => setTimeout(fn, 16);
  schedule(flushDeltas);
}

/**
 * The part of a buffered piece the item does not have yet. A transcript page
 * fetched mid-reply already holds the text streamed so far, and the same text
 * may still be waiting in the buffer.
 */
export function unseenDeltaText(current: string, text: string, offset: number | undefined): string {
  if (offset === undefined || current.length <= offset) return text;
  return text.slice(current.length - offset);
}

function flushDeltas(): void {
  flushScheduled = false;
  if (!pendingDeltas.size) return;
  const batch = [...pendingDeltas.values()];
  pendingDeltas.clear();
  useData.setState((s) => {
    const transcripts = { ...s.transcripts };
    for (const delta of batch) {
      const current = transcripts[delta.sessionId];
      if (!current?.loaded) continue;
      const at = current.items.findIndex((i) => i.id === delta.id);
      if (at === -1) continue;
      const item = current.items[at];
      if (!item || (item.kind !== 'assistant' && item.kind !== 'thinking')) continue;
      const fresh = unseenDeltaText(item.text, delta.text, delta.offset);
      if (!fresh) continue;
      const items = current.items.slice();
      items[at] = { ...item, text: item.text + fresh };
      transcripts[delta.sessionId] = { ...current, items };
    }
    return { transcripts };
  });
}

// ---------------------------------------------------------------------------
// Selectors. Components should prefer these over reaching into the maps.
// ---------------------------------------------------------------------------

export function useSession(id: Id | null | undefined): Session | undefined {
  return useData((s) => (id ? s.sessions[id] : undefined));
}

export function useWorkspace(id: Id | null | undefined): Workspace | undefined {
  return useData((s) => (id ? s.workspaces[id] : undefined));
}

export function useProject(id: Id | null | undefined): Project | undefined {
  return useData((s) => (id ? s.projects[id] : undefined));
}

export function useTranscript(sessionId: Id | null | undefined): TranscriptState {
  return useData((s) => (sessionId ? (s.transcripts[sessionId] ?? EMPTY_TRANSCRIPT) : EMPTY_TRANSCRIPT));
}

const NO_REQUESTS: PendingRequest[] = [];

/** Requests waiting on the user for one session. The array is stable until the list changes. */
export function useSessionRequests(sessionId: Id | null | undefined): PendingRequest[] {
  const requests = useData((s) => s.requests);
  return useMemo(() => {
    if (!sessionId) return NO_REQUESTS;
    const own = requests.filter((r) => r.sessionId === sessionId);
    return own.length ? own : NO_REQUESTS;
  }, [requests, sessionId]);
}

/** Non-reactive read, for event handlers. */
export const data = () => useData.getState();
