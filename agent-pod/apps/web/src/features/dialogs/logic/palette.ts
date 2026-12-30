import { phaseRank, type FileEntry, type Id, type Project, type SearchHit, type Session } from '@pod/protocol';
import { fuzzyScore } from '../../../lib/sessions.ts';

/**
 * Ranking and grouping of the command palette, kept free of React so the
 * order people see is covered by tests.
 */

export type PaletteActionId =
  | 'new-session'
  | 'add-project'
  | 'new-worktree'
  | 'compare-runs'
  | 'settings'
  | 'pair'
  | 'toggle-theme'
  | 'toggle-sidebar'
  | 'open-review'
  | 'open-files'
  | 'open-terminal'
  | 'open-preview'
  | 'open-setup'
  | 'automations'
  | 'analytics'
  | 'inbox'
  | 'mark-all-read';

export interface PaletteAction {
  id: PaletteActionId;
  label: string;
  /** Muted text on the right of the row. */
  detail?: string;
  /** Extra words the action answers to, beyond its label. */
  keywords?: string;
}

export interface ActionContext {
  /** Project a new worktree would belong to, when it is a git repository. */
  worktreeProjectName: string | null;
  hasSelectedSession: boolean;
  theme: 'dark' | 'light';
  /**
   * False on the phone layout. It has no sidebar, and it keeps its panels and
   * the automations screen in local state the palette cannot reach, so the
   * actions that would do nothing there are left out.
   */
  desktopLayout: boolean;
  unreadCount: number;
  /** Requests waiting for an answer, across every session. */
  waitingCount: number;
}

export function availableActions(ctx: ActionContext): PaletteAction[] {
  const actions: PaletteAction[] = [
    { id: 'new-session', label: 'New session', keywords: 'start chat prompt create' },
    { id: 'add-project', label: 'Add project', keywords: 'folder repository open' },
  ];
  if (ctx.worktreeProjectName) {
    actions.push(
      { id: 'new-worktree', label: 'New worktree', detail: ctx.worktreeProjectName, keywords: 'branch workspace' },
      {
        id: 'compare-runs',
        label: 'Compare runs',
        detail: ctx.worktreeProjectName,
        keywords: 'a/b models side by side variants race',
      },
    );
  }
  actions.push(
    { id: 'settings', label: 'Settings', keywords: 'preferences options' },
    { id: 'pair', label: 'Pair a phone', keywords: 'qr remote tailscale device link' },
    {
      id: 'toggle-theme',
      label: 'Toggle theme',
      detail: ctx.theme === 'dark' ? 'Switch to light' : 'Switch to dark',
      keywords: 'dark light appearance',
    },
  );
  if (ctx.desktopLayout) actions.push({ id: 'toggle-sidebar', label: 'Toggle sidebar', keywords: 'hide show collapse' });
  if (ctx.desktopLayout && ctx.hasSelectedSession) {
    actions.push(
      { id: 'open-review', label: 'Open review', keywords: 'diff changes git commit' },
      { id: 'open-files', label: 'Open files', keywords: 'browse tree editor' },
      { id: 'open-terminal', label: 'Open terminal', keywords: 'shell console' },
      { id: 'open-preview', label: 'Open preview', keywords: 'browser port localhost' },
      { id: 'open-setup', label: 'Open setup', keywords: 'skills mcp plugins hooks agents extensions memory' },
    );
  }
  if (ctx.desktopLayout) actions.push({ id: 'automations', label: 'Automations', keywords: 'schedule scheduled cron' });
  actions.push(
    {
      id: 'inbox',
      label: 'Inbox',
      detail: ctx.waitingCount > 0 ? `${ctx.waitingCount} waiting` : 'Nothing waiting',
      keywords: 'waiting requests permission question plan approve answer',
    },
    { id: 'analytics', label: 'Analytics', keywords: 'usage cost tokens stats' },
    {
      id: 'mark-all-read',
      label: 'Mark all read',
      detail: ctx.unreadCount > 0 ? `${ctx.unreadCount} unread` : 'Nothing unread',
      keywords: 'unread done completed',
    },
  );
  return actions;
}

export type PaletteItem =
  | { kind: 'session'; key: string; session: Session; projectName: string }
  | { kind: 'action'; key: string; action: PaletteAction }
  | { kind: 'file'; key: string; workspaceId: Id; path: string; name: string; dir: string }
  | { kind: 'hit'; key: string; hit: SearchHit; projectName: string };

export type PaletteGroupId = 'attention' | 'recent' | 'sessions' | 'actions' | 'files' | 'hits';

/** Conversations are searched from this many characters on: shorter words match everything. */
export const SEARCH_MIN_LENGTH = 3;

/** What to send to the conversation search, or null when the query is too short or asks for files. */
export function conversationSearchText(raw: string): string | null {
  const query = parseQuery(raw);
  if (query.mode !== 'all') return null;
  return query.text.length >= SEARCH_MIN_LENGTH ? query.text : null;
}

export interface PaletteGroup {
  id: PaletteGroupId;
  title: string;
  items: PaletteItem[];
}

export interface ParsedQuery {
  /** `files`: the query started with "@" and only files are searched. */
  mode: 'all' | 'files';
  text: string;
}

export function parseQuery(raw: string): ParsedQuery {
  const trimmed = raw.trim();
  if (trimmed.startsWith('@')) return { mode: 'files', text: trimmed.slice(1).trim() };
  return { mode: 'all', text: trimmed };
}

/**
 * What to send to the file search, or null when files are not searched: an
 * "@" query always searches, a plain one only from two characters on, and
 * neither does without a session whose workspace could be searched.
 */
export function fileSearchText(raw: string, hasSelectedSession: boolean): string | null {
  if (!hasSelectedSession) return null;
  const query = parseQuery(raw);
  if (query.mode === 'files') return query.text || null;
  return query.text.length >= 2 ? query.text : null;
}

/** Waiting on the user, failed, or finished and not opened yet. */
export function needsAttention(session: Session): boolean {
  return session.phase === 'waiting' || session.phase === 'error' || session.phase === 'completed';
}

const byRecency = (a: Session, b: Session) => b.updatedAt - a.updatedAt || b.createdAt - a.createdAt;

function sessionItem(session: Session, projects: Record<Id, Project>): PaletteItem {
  return {
    kind: 'session',
    key: `s:${session.id}`,
    session,
    projectName: projects[session.projectId]?.name ?? '',
  };
}

/** A project-name hit counts, but a title hit of the same quality wins. */
const PROJECT_MATCH_PENALTY = 120;
const ARCHIVED_PENALTY = 60;
/** What a hit on an action's keywords is worth: above any loose match, below a direct one. */
const KEYWORD_SCORE = 200;

export function scoreSession(query: string, session: Session, projectName: string): number | null {
  const title = fuzzyScore(query, session.title);
  const project = projectName ? fuzzyScore(query, projectName) : null;
  let best: number | null = title;
  if (project !== null && (best === null || project - PROJECT_MATCH_PENALTY > best)) {
    best = project - PROJECT_MATCH_PENALTY;
  }
  // Letters scattered across a long title score below zero. Such a row is noise, not a find.
  if (best === null || best < 0) return null;
  return session.archived ? best - ARCHIVED_PENALTY : best;
}

interface Scored<T> {
  value: T;
  score: number;
}

function scoreSessions(query: string, sessions: readonly Session[], projects: Record<Id, Project>): Scored<Session>[] {
  const scored: Scored<Session>[] = [];
  for (const session of sessions) {
    const score = scoreSession(query, session, projects[session.projectId]?.name ?? '');
    if (score !== null) scored.push({ value: session, score });
  }
  return scored.sort(
    (a, b) => b.score - a.score || phaseRank(a.value.phase) - phaseRank(b.value.phase) || byRecency(a.value, b.value),
  );
}

export function rankSessions(
  query: string,
  sessions: readonly Session[],
  projects: Record<Id, Project>,
  limit = 10,
): Session[] {
  return scoreSessions(query, sessions, projects)
    .slice(0, limit)
    .map((entry) => entry.value);
}

export function scoreAction(query: string, action: PaletteAction): number | null {
  const label = fuzzyScore(query, action.label);
  // Keywords count only as direct hits: a loose subsequence over a word list matches almost anything.
  const needle = query.trim().toLowerCase();
  const keyword = needle && action.keywords?.toLowerCase().includes(needle) ? KEYWORD_SCORE : null;
  if (label !== null && label < 0 && keyword === null) return null;
  if (label === null) return keyword;
  return keyword === null ? label : Math.max(label, keyword);
}

function scoreActions(query: string, actions: readonly PaletteAction[]): Scored<PaletteAction>[] {
  const scored: (Scored<PaletteAction> & { index: number })[] = [];
  actions.forEach((action, index) => {
    const score = scoreAction(query, action);
    if (score !== null) scored.push({ value: action, score, index });
  });
  // Hits of the same quality keep the fixed menu order. Without the rounding, the
  // length of a label would decide between "Open review" and "Open files".
  const bucket = (score: number) => Math.round(score / 10);
  return scored.sort((a, b) => bucket(b.score) - bucket(a.score) || a.index - b.index);
}

export function rankActions(query: string, actions: readonly PaletteAction[]): PaletteAction[] {
  return scoreActions(query, actions).map((entry) => entry.value);
}

export interface PaletteInput {
  query: string;
  sessions: readonly Session[];
  projects: Record<Id, Project>;
  actions: readonly PaletteAction[];
  /** Results of the file search for the current query, already ranked by the daemon. */
  files: readonly FileEntry[];
  /** Workspace the files belong to. Null when no session is selected. */
  fileWorkspaceId: Id | null;
  /** Passages of conversations that matched the query, from the daemon. */
  hits?: readonly SearchHit[];
  recentLimit?: number;
  sessionLimit?: number;
  fileLimit?: number;
}

function hitItems(input: PaletteInput): PaletteItem[] {
  return (input.hits ?? []).map((hit) => ({
    kind: 'hit',
    key: `h:${hit.sessionId}:${hit.itemId}`,
    hit,
    projectName: input.projects[hit.projectId]?.name ?? '',
  }));
}

function fileItems(input: PaletteInput): PaletteItem[] {
  const workspaceId = input.fileWorkspaceId;
  if (!workspaceId) return [];
  const items: PaletteItem[] = [];
  for (const file of input.files) {
    if (file.type === 'dir') continue;
    const slash = file.path.lastIndexOf('/');
    items.push({
      kind: 'file',
      key: `f:${file.path}`,
      workspaceId,
      path: file.path,
      name: file.name || file.path.slice(slash + 1),
      dir: slash === -1 ? '' : file.path.slice(0, slash),
    });
    if (items.length >= (input.fileLimit ?? 20)) break;
  }
  return items;
}

/**
 * The palette content for a query.
 * Empty query: what needs attention, then recent sessions, then every action.
 * Typed query: matching sessions and matching actions (the kind with the best hit first), then files.
 * "@" query: files only.
 */
export function buildPaletteGroups(input: PaletteInput): PaletteGroup[] {
  const query = parseQuery(input.query);
  const groups: PaletteGroup[] = [];
  const push = (id: PaletteGroupId, title: string, items: PaletteItem[]) => {
    if (items.length) groups.push({ id, title, items });
  };

  if (query.mode === 'files') {
    push('files', 'Files', fileItems(input));
    return groups;
  }

  if (!query.text) {
    const open = input.sessions.filter((session) => !session.archived);
    const attention = open
      .filter(needsAttention)
      .sort((a, b) => phaseRank(a.phase) - phaseRank(b.phase) || byRecency(a, b));
    const recent = open
      .filter((session) => !needsAttention(session))
      .sort(byRecency)
      .slice(0, input.recentLimit ?? 7);
    push('attention', 'Needs attention', attention.map((session) => sessionItem(session, input.projects)));
    push('recent', 'Recent', recent.map((session) => sessionItem(session, input.projects)));
    push(
      'actions',
      'Actions',
      input.actions.map((action): PaletteItem => ({ kind: 'action', key: `a:${action.id}`, action })),
    );
    return groups;
  }

  const sessions = scoreSessions(query.text, input.sessions, input.projects).slice(0, input.sessionLimit ?? 10);
  const actions = scoreActions(query.text, input.actions);
  const sessionItems = sessions.map((entry) => sessionItem(entry.value, input.projects));
  const actionItems = actions.map((entry): PaletteItem => ({ kind: 'action', key: `a:${entry.value.id}`, action: entry.value }));
  // Whichever kind holds the best hit goes first, so "sett" opens Settings and not a loosely matching session.
  const actionsFirst = (actions[0]?.score ?? Number.NEGATIVE_INFINITY) > (sessions[0]?.score ?? Number.NEGATIVE_INFINITY);
  if (actionsFirst) {
    push('actions', 'Actions', actionItems);
    push('sessions', 'Sessions', sessionItems);
  } else {
    push('sessions', 'Sessions', sessionItems);
    push('actions', 'Actions', actionItems);
  }
  push('files', 'Files', fileItems(input));
  push('hits', 'In conversations', hitItems(input));
  return groups;
}

export function flattenGroups(groups: readonly PaletteGroup[]): PaletteItem[] {
  return groups.flatMap((group) => group.items);
}

/** Index after moving by `delta` in a list of `count` rows, wrapping at both ends. */
export function moveIndex(current: number, delta: number, count: number): number {
  if (count <= 0) return 0;
  return (((current + delta) % count) + count) % count;
}
