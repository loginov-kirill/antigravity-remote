import { create } from 'zustand';
import {
  isLive,
  type Attachment,
  type CreateSessionBody,
  type Id,
  type LabelColorId,
  type ReviewNote,
  type Session,
  type UpdateProjectBody,
  type UpdateSessionBody,
} from '@pod/protocol';
import { data, useData } from '../state/store.ts';
import { ui } from '../state/ui.ts';
import { api, describeError } from './api.ts';
import { findBlankChat } from './sessions.ts';

/**
 * Shared user actions. Features call these instead of the API directly, so
 * optimistic updates, error toasts and navigation behave the same everywhere.
 */

/** Await a promise and turn a failure into a toast. Returns undefined on failure. */
export async function guard<T>(promise: Promise<T>, what?: string): Promise<T | undefined> {
  try {
    return await promise;
  } catch (err) {
    data().toast('error', what ? `${what}: ${describeError(err)}` : describeError(err));
    return undefined;
  }
}

/** Open a session in the main area. Opening a finished session clears its unread cue. */
export function selectSession(id: Id | null): void {
  const u = ui();
  u.setSelectedSession(id);
  if (!id) return;
  u.setView('session');
  u.setMobileScreen('session');
  u.setSidebarDrawer(false);
  const session = data().sessions[id];
  if (session?.phase === 'completed') void markRead(id);
}

export async function markRead(id: Id): Promise<void> {
  const session = data().sessions[id];
  if (!session || session.phase !== 'completed') return;
  data().mergeSession({ ...session, phase: 'idle' });
  await guard(api.sessions.read(id));
}

export async function markAllRead(): Promise<void> {
  const state = data();
  for (const session of Object.values(state.sessions)) {
    if (session.phase === 'completed') state.mergeSession({ ...session, phase: 'idle' });
  }
  await guard(api.sessions.readAll());
}

async function updateSession(id: Id, body: UpdateSessionBody, optimistic: Partial<Session>): Promise<void> {
  const before = data().sessions[id];
  if (!before) return;
  data().mergeSession({ ...before, ...optimistic });
  const result = await guard(api.sessions.update(id, body));
  if (result) data().mergeSession(result);
  else if (data().sessions[id]) data().mergeSession(before);
}

/**
 * Set or clear a session label. One label per session. The timestamp makes
 * the write last-write-wins across devices, clears included.
 */
export function setLabel(id: Id, label: LabelColorId | null): Promise<void> {
  const labelUpdatedAt = Date.now();
  return updateSession(id, { label, labelUpdatedAt }, { label, labelUpdatedAt });
}

export function togglePin(id: Id): Promise<void> {
  const pinned = !data().sessions[id]?.pinned;
  return updateSession(id, { pinned }, { pinned });
}

export function renameSession(id: Id, title: string): Promise<void> {
  const clean = title.trim();
  if (!clean) return Promise.resolve();
  return updateSession(id, { title: clean }, { title: clean, titleSource: 'user' });
}

export function setArchived(id: Id, archived: boolean): Promise<void> {
  if (archived && ui().selectedSessionId === id) ui().setSelectedSession(null);
  return updateSession(id, { archived }, { archived });
}

/** Model, effort and permission mode. The server also remembers them for the project. */
export function setSessionOptions(
  id: Id,
  options: Pick<UpdateSessionBody, 'model' | 'effort' | 'permissionMode'>,
): Promise<void> {
  return updateSession(id, options, options as Partial<Session>);
}

export async function deleteSession(id: Id): Promise<void> {
  if (ui().selectedSessionId === id) ui().setSelectedSession(null);
  await guard(api.sessions.remove(id), 'Could not delete the session');
}

/** Create a session and open it. Returns the session, or undefined when it failed. */
export async function createSession(body: CreateSessionBody): Promise<Session | undefined> {
  const session = await guard(api.sessions.create(body), 'Could not start the session');
  if (!session) return undefined;
  data().mergeSession(session);
  openNewSession(session);
  return session;
}

/** Open a session that was just created, and its folder when that is collapsed, so the new row is in the list. */
export function openNewSession(session: Session): void {
  const project = data().projects[session.projectId];
  if (project?.collapsed && !project.isChats) void updateProject(project.id, { collapsed: false });
  selectSession(session.id);
}

let startingChat: Promise<Session | undefined> | null = null;

/**
 * Start a chat that belongs to no project. The daemon keeps these together, outside every folder.
 * An empty chat that is already there is opened again, and clicks made while one is being created
 * share it, so pressing the button repeatedly never leaves more than one empty chat.
 */
export function newChat(): Promise<Session | undefined> {
  if (startingChat) return startingChat;
  const { projects, sessions } = data();
  const blank = findBlankChat(
    Object.values(projects),
    Object.values(sessions),
    (id) => Boolean(ui().drafts[id]?.trim()) || Boolean(usePendingSends.getState().bySession[id]),
  );
  if (blank) {
    selectSession(blank.id);
    return Promise.resolve(blank);
  }
  startingChat = createSession({}).finally(() => {
    startingChat = null;
  });
  return startingChat;
}

export interface SendOptions {
  attachments?: Attachment[];
  /** `now` folds the message into the running turn instead of queueing it. */
  delivery?: 'queue' | 'now';
  reviewNotes?: ReviewNote[];
}

export interface PendingSend {
  id: Id;
  text: string;
  attachments: Attachment[];
  startedAt: number;
}

interface PendingSendsState {
  bySession: Record<Id, PendingSend>;
  set(sessionId: Id, pending: PendingSend): void;
  clear(sessionId: Id, id?: Id): void;
}

let pendingSeq = 0;

export const usePendingSends = create<PendingSendsState>((set) => ({
  bySession: {},
  set: (sessionId, pending) => set((s) => ({ bySession: { ...s.bySession, [sessionId]: pending } })),
  clear: (sessionId, id) =>
    set((s) => {
      const current = s.bySession[sessionId];
      if (!current || (id && current.id !== id)) return s;
      const bySession = { ...s.bySession };
      delete bySession[sessionId];
      return { bySession };
    }),
}));

export function usePendingSend(sessionId: Id): PendingSend | null {
  return usePendingSends((s) => s.bySession[sessionId] ?? null);
}

export async function sendMessage(sessionId: Id, text: string, options: SendOptions = {}): Promise<boolean> {
  const before = data().sessions[sessionId];
  const willQueue = Boolean(before && isLive(before.phase) && options.delivery !== 'now');
  let optimisticId: Id | null = null;
  const startedAt = Date.now();
  if (!willQueue) {
    optimisticId = `optimistic_${++pendingSeq}`;
    usePendingSends.getState().set(sessionId, {
      id: optimisticId,
      text: text || (options.reviewNotes?.length ? `${options.reviewNotes.length} review note(s)` : ''),
      attachments: options.attachments ? [...options.attachments] : [],
      startedAt,
    });
  }
  const result = await guard(
    api.sessions.send(sessionId, {
      text,
      attachments: options.attachments,
      delivery: options.delivery,
      reviewNotes: options.reviewNotes,
    }),
    'Message not sent',
  );
  if (!result || result.queued) {
    if (optimisticId) usePendingSends.getState().clear(sessionId, optimisticId);
    return Boolean(result);
  }
  const current = data().sessions[sessionId];
  if (current && !isLive(current.phase)) {
    data().mergeSession({
      ...current,
      phase: 'running',
      activity: current.activity || 'Thinking',
      turnStartedAt: current.turnStartedAt ?? startedAt,
      lastError: null,
    });
  }
  if (optimisticId) {
    const idToClear = optimisticId;
    const hasArrived = () =>
      (data().transcripts[sessionId]?.items ?? []).some(
        (item) =>
          item.kind === 'user' &&
          (item.text.trim() !== '' || item.attachments.length > 0) &&
          item.ts >= startedAt - 2_000,
      );
    if (hasArrived()) usePendingSends.getState().clear(sessionId, idToClear);
    else window.setTimeout(() => usePendingSends.getState().clear(sessionId, idToClear), 1_500);
  }
  return true;
}

export async function retrySession(sessionId: Id): Promise<boolean> {
  const before = data().sessions[sessionId];
  const now = Date.now();
  if (before) {
    data().mergeSession({
      ...before,
      phase: 'running',
      activity: 'Thinking',
      turnStartedAt: now,
      lastStartedAt: now,
      lastError: null,
    });
  }
  const result = await guard(api.sessions.retry(sessionId), 'Could not retry');
  if (!result && before && data().sessions[sessionId]?.phase === 'running') {
    data().mergeSession(before);
    return false;
  }
  return true;
}

export async function interruptSession(sessionId: Id): Promise<void> {
  await guard(api.sessions.interrupt(sessionId), 'Could not stop the agent');
}

/** Ask the agent to compact the conversation. Queued like any message while a turn runs. */
export async function compactSession(sessionId: Id): Promise<void> {
  const sent = await sendMessage(sessionId, '/compact');
  const engine = data().sessions[sessionId]?.engine;
  if (sent) data().toast('info', `Asked ${engine === 'antigravity' ? 'Antigravity' : 'Claude Code'} to compact the conversation`);
}

/** Run the project's check command for this session now, without waiting for a turn to end. */
export async function runCheck(sessionId: Id): Promise<void> {
  const session = await guard(api.sessions.check(sessionId), 'Could not start the check');
  if (session) data().mergeSession(session);
}

/** Ask a throwaway Claude Code prompt to look over the diff of this session's workspace. */
export async function askForReview(sessionId: Id): Promise<void> {
  const session = await guard(api.sessions.review(sessionId), 'Could not start the review');
  if (session) data().mergeSession(session);
}

/** Download the conversation as a Markdown file. */
export async function exportSession(sessionId: Id): Promise<void> {
  const session = data().sessions[sessionId];
  const markdown = await guard(api.sessions.exportMarkdown(sessionId), 'Could not export the conversation');
  if (markdown === undefined) return;
  const slug =
    (session?.title ?? 'session')
      .toLowerCase()
      .replace(/[^a-z0-9]+/g, '-')
      .replace(/^-+|-+$/g, '')
      .slice(0, 60) || 'session';
  const blob = new Blob([markdown], { type: 'text/markdown;charset=utf-8' });
  const url = URL.createObjectURL(blob);
  const link = document.createElement('a');
  link.href = url;
  link.download = `${slug}.md`;
  document.body.appendChild(link);
  link.click();
  link.remove();
  // The browser has taken the file by now; the address only has to outlive the click.
  window.setTimeout(() => URL.revokeObjectURL(url), 10_000);
  data().toast('success', 'Conversation exported');
}

/**
 * Open the session that has been waiting for a reply the longest, skipping the
 * one on screen, so repeated presses walk through everything that is blocked.
 */
export function jumpToNextWaiting(): boolean {
  const state = data();
  const current = ui().selectedSessionId;
  const waiting = Object.values(state.sessions)
    .filter((session) => !session.archived && (session.phase === 'waiting' || session.phase === 'error'))
    .sort((a, b) => (a.phase === b.phase ? a.updatedAt - b.updatedAt : a.phase === 'waiting' ? -1 : 1));
  if (!waiting.length) {
    state.toast('info', 'Nothing is waiting for you');
    return false;
  }
  const at = waiting.findIndex((session) => session.id === current);
  const next = waiting[(at + 1) % waiting.length];
  if (!next) return false;
  selectSession(next.id);
  return true;
}

export async function updateProject(id: Id, body: UpdateProjectBody): Promise<void> {
  const before = data().projects[id];
  if (before) useData.setState((s) => ({ projects: { ...s.projects, [id]: { ...before, ...body } } }));
  const result = await guard(api.projects.update(id, body));
  if (result) useData.setState((s) => ({ projects: { ...s.projects, [id]: result } }));
  else if (before) useData.setState((s) => ({ projects: { ...s.projects, [id]: before } }));
}

// ---------------------------------------------------------------------------
// Transcript loading
// ---------------------------------------------------------------------------

const inFlight = new Set<Id>();

/** Fetch the newest page of a transcript. Safe to call repeatedly. */
export async function loadTranscript(sessionId: Id): Promise<void> {
  if (inFlight.has(sessionId)) return;
  inFlight.add(sessionId);
  data().setTranscriptLoading(sessionId, true);
  try {
    const page = await api.sessions.transcript(sessionId, { limit: 400 });
    data().applyTranscriptPage(page, 'replace');
  } catch (err) {
    data().setTranscriptLoading(sessionId, false);
    data().toast('error', `Could not load the conversation: ${describeError(err)}`);
  } finally {
    inFlight.delete(sessionId);
  }
}

/** Fetch the page before the oldest loaded item. */
export async function loadOlderTranscript(sessionId: Id): Promise<void> {
  const current = data().transcripts[sessionId];
  const first = current?.items[0];
  if (!current?.hasMoreBefore || !first || inFlight.has(sessionId)) return;
  inFlight.add(sessionId);
  try {
    const page = await api.sessions.transcript(sessionId, { before: first.seq, limit: 300 });
    data().applyTranscriptPage(page, 'prepend');
  } catch (err) {
    data().toast('error', describeError(err));
  } finally {
    inFlight.delete(sessionId);
  }
}
