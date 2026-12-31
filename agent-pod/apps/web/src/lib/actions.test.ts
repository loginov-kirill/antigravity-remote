import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { Project, Session } from '@pod/protocol';

const create = vi.hoisted(() => vi.fn());
const update = vi.hoisted(() => vi.fn());
vi.mock('./api.ts', () => ({ api: { sessions: { create }, projects: { update } }, describeError: String }));

import { data, useData } from '../state/store.ts';
import { ui } from '../state/ui.ts';
import { createSession, newChat } from './actions.ts';

const blank = (id: string, over: Partial<Session> = {}) =>
  ({
    id,
    projectId: 'chats',
    origin: 'user',
    titleSource: 'auto',
    phase: 'idle',
    claudeSessionId: null,
    transcriptLength: 0,
    queue: [],
    label: null,
    pinned: false,
    archived: false,
    createdAt: 1,
    ...over,
  }) as Session;

describe('newChat', () => {
  beforeEach(() => {
    let made = 0;
    create.mockReset();
    create.mockImplementation(async () => blank(`made-${++made}`, { createdAt: 10 + made }));
    useData.setState({ projects: { chats: { id: 'chats', isChats: true } as Project }, sessions: {} });
  });
  afterEach(() => {
    ui().setDraft('made-1', '');
    vi.unstubAllGlobals();
  });

  it('creates one chat however many times the button is pressed', async () => {
    await Promise.all([newChat(), newChat(), newChat()]);
    await newChat();
    expect(create).toHaveBeenCalledTimes(1);
    expect(Object.keys(data().sessions)).toEqual(['made-1']);
    expect(ui().selectedSessionId).toBe('made-1');
  });

  it('creates another one when the empty chat holds an unsent draft', async () => {
    await newChat();
    ui().setDraft('made-1', 'half a thought');
    expect((await newChat())?.id).toBe('made-2');
  });

  it('can be used again after a failure', async () => {
    // The error toast schedules its own dismissal on the window.
    vi.stubGlobal('window', { setTimeout: vi.fn() });
    create.mockRejectedValueOnce(new Error('offline'));
    expect(await newChat()).toBeUndefined();
    expect((await newChat())?.id).toBe('made-1');
  });
});

describe('createSession', () => {
  const folder = (collapsed: boolean) => ({ id: 'p', isChats: false, collapsed }) as Project;

  beforeEach(() => {
    create.mockReset();
    create.mockResolvedValue(blank('new', { projectId: 'p', engine: 'antigravity' }));
    update.mockReset();
    update.mockImplementation(async (_id: string, body: Partial<Project>) => ({ ...folder(true), ...body }));
  });

  it('opens a collapsed folder, so the new chat is in the list', async () => {
    useData.setState({ projects: { p: folder(true) }, sessions: {} });
    await createSession({ projectId: 'p' });
    expect(update).toHaveBeenCalledWith('p', { collapsed: false });
    expect(data().projects.p?.collapsed).toBe(false);
    expect(ui().selectedSessionId).toBe('new');
  });

  it('leaves an open folder alone', async () => {
    useData.setState({ projects: { p: folder(false) }, sessions: {} });
    await createSession({ projectId: 'p' });
    expect(update).not.toHaveBeenCalled();
  });
});
