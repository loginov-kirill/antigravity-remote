import { describe, expect, it } from 'vitest';
import type { Project, Session } from '@pod/protocol';
import { buildActiveModel, buildSidebarModel, findBlankChat, fuzzyScore, seeAllToggle, STALE_AFTER_MS, type SidebarSettings } from './sessions.ts';

const project = (id: string, over: Partial<Project> = {}): Project => ({
  id,
  name: id,
  path: `/repo/${id}`,
  isGitRepo: true,
  defaultBranch: 'main',
  createdAt: 0,
  lastActivityAt: 0,
  collapsed: false,
  showAll: false,
  defaultModel: null,
  defaultEffort: null,
  defaultPermissionMode: null,
  isAutomation: false,
  isChats: false,
  setupScript: null,
  checkCommand: null,
  copyOnCreate: [],
  ...over,
});

let clock = 1000;
const session = (id: string, projectId: string, over: Partial<Session> = {}): Session => ({
  id,
  projectId,
  workspaceId: 'w',
  title: id,
  titleSource: 'auto',
  claudeSessionId: null,
  phase: 'idle',
  activity: null,
  subagentCount: 0,
  pendingRequestCount: 0,
  label: null,
  labelUpdatedAt: 0,
  pinned: false,
  archived: false,
  model: null,
  effort: null,
  permissionMode: 'default',
  origin: 'user',
  automationId: null,
  createdAt: clock,
  updatedAt: clock,
  lastStartedAt: clock++,
  completedAt: null,
  usage: { inputTokens: 0, outputTokens: 0, cacheReadTokens: 0, cacheCreationTokens: 0, costUsd: 0, turns: 0, contextFill: null },
  queue: [],
  lastAnswerPreview: null,
  lastError: null,
  transcriptLength: 0,
  ...over,
});

const settings: SidebarSettings = {
  sidebarSessionsPerProject: 2,
  sidebarGroupAutomations: true,
  sidebarSessionSort: 'recent',
  sidebarProjectSort: 'name',
};

describe('buildSidebarModel', () => {
  it('shows the newest two sessions and counts the rest as hidden', () => {
    const sessions = [session('a', 'p'), session('b', 'p'), session('c', 'p'), session('d', 'p')];
    const model = buildSidebarModel({ now: 0, projects: [project('p')], sessions, settings, selectedSessionId: null });
    expect(model.projects[0]!.visible.map((s) => s.id)).toEqual(['d', 'c']);
    expect(model.projects[0]!.hiddenCount).toBe(2);
  });

  it('never hides running, waiting, unread, failed, labeled or selected sessions', () => {
    const sessions = [
      session('run', 'p', { phase: 'running' }),
      session('wait', 'p', { phase: 'waiting' }),
      session('done', 'p', { phase: 'completed' }),
      session('fail', 'p', { phase: 'error' }),
      session('tag', 'p', { label: 'blue' }),
      session('sel', 'p'),
      session('old', 'p'),
      session('n1', 'p'),
      session('n2', 'p'),
    ];
    const model = buildSidebarModel({ now: 0, projects: [project('p')], sessions, settings, selectedSessionId: 'sel' });
    const visible = model.projects[0]!.visible.map((s) => s.id);
    expect(visible).toEqual(['n2', 'n1', 'sel', 'tag', 'fail', 'done', 'wait', 'run']);
    expect(model.projects[0]!.hiddenCount).toBe(1);
  });

  it('shows everything when "See all" is on', () => {
    const sessions = [session('a', 'p'), session('b', 'p'), session('c', 'p')];
    const model = buildSidebarModel({
      now: 0,
      projects: [project('p', { showAll: true })],
      sessions,
      settings,
      selectedSessionId: null,
    });
    expect(model.projects[0]!.visible).toHaveLength(3);
    expect(model.projects[0]!.hiddenCount).toBe(0);
  });

  it('moves pinned sessions to their own section and archived ones out of the way', () => {
    const sessions = [session('pin', 'p', { pinned: true }), session('arch', 'p', { archived: true }), session('x', 'p')];
    const model = buildSidebarModel({ now: 0, projects: [project('p')], sessions, settings, selectedSessionId: null });
    expect(model.pinned.map((s) => s.id)).toEqual(['pin']);
    expect(model.archived.map((s) => s.id)).toEqual(['arch']);
    expect(model.projects[0]!.sessions.map((s) => s.id)).toEqual(['x']);
  });

  it('groups automation sessions apart and counts the active ones', () => {
    const sessions = [
      session('mine', 'p'),
      session('auto1', 'p', { origin: 'automation', phase: 'running' }),
      session('auto2', 'bot', { origin: 'automation' }),
    ];
    const model = buildSidebarModel({
      now: 0,
      projects: [project('p'), project('bot', { isAutomation: true })],
      sessions,
      settings,
      selectedSessionId: null,
    });
    expect(model.projects.map((g) => g.project.id)).toEqual(['p']);
    expect(model.projects[0]!.sessions.map((s) => s.id)).toEqual(['mine']);
    expect(model.automations.map((g) => g.project.id)).toEqual(['bot', 'p']);
    expect(model.automationSessionCount).toBe(2);
    expect(model.automationActiveCount).toBe(1);
  });

  it('keeps automation sessions inline when grouping is off', () => {
    const sessions = [session('mine', 'p'), session('auto', 'p', { origin: 'automation' })];
    const model = buildSidebarModel({
      now: 0,
      projects: [project('p')],
      sessions,
      settings: { ...settings, sidebarGroupAutomations: false },
      selectedSessionId: null,
    });
    expect(model.automations).toHaveLength(0);
    expect(model.projects[0]!.sessions).toHaveLength(2);
  });

  it('lists a project with no sessions so one can be started in it', () => {
    const model = buildSidebarModel({ now: 0, projects: [project('empty')], sessions: [], settings, selectedSessionId: null });
    expect(model.projects).toHaveLength(1);
    expect(model.projects[0]!.sessions).toHaveLength(0);
  });
});

describe('stale sessions', () => {
  const now = 10 * STALE_AFTER_MS;
  const old = { updatedAt: now - STALE_AFTER_MS, lastStartedAt: now - STALE_AFTER_MS };
  const fresh = { updatedAt: now - STALE_AFTER_MS + 1, lastStartedAt: now - STALE_AFTER_MS + 1 };
  const build = (p: Project, sessions: Session[], over: Partial<Parameters<typeof buildSidebarModel>[0]> = {}) =>
    buildSidebarModel({ now, projects: [p], sessions, settings, selectedSessionId: null, ...over });

  it('hides a quiet session two days after its last activity', () => {
    const group = build(project('p'), [session('old', 'p', old), session('fresh', 'p', fresh)]).projects[0]!;
    expect(group.visible.map((s) => s.id)).toEqual(['fresh']);
    expect(seeAllToggle(group)).toEqual({ label: 'See all (2)', showAll: true });
  });

  it('keeps old sessions that have a status, a label, a pin or are open', () => {
    const model = build(
      project('p'),
      [
        session('fail', 'p', { ...old, phase: 'error' }),
        session('done', 'p', { ...old, phase: 'completed' }),
        session('wait', 'p', { ...old, phase: 'waiting' }),
        session('run', 'p', { ...old, phase: 'running' }),
        session('tag', 'p', { ...old, label: 'red' }),
        session('open', 'p', old),
        session('pin', 'p', { ...old, pinned: true }),
        session('quiet', 'p', old),
      ],
      { selectedSessionId: 'open' },
    );
    expect(model.projects[0]!.visible.map((s) => s.id).sort()).toEqual(['done', 'fail', 'open', 'run', 'tag', 'wait']);
    expect(model.pinned.map((s) => s.id)).toEqual(['pin']);
  });

  it('leaves only the header button when every session is stale, and shows them all behind it', () => {
    const sessions = [session('a', 'p', old), session('b', 'p', old)];
    const short = build(project('p'), sessions).quietProjects[0]!;
    expect(short.visible).toEqual([]);
    expect(seeAllToggle(short)).toEqual({ label: 'See all (2)', showAll: true });
    const full = build(project('p', { showAll: true }), sessions).quietProjects[0]!;
    expect(full.visible).toHaveLength(2);
    expect(seeAllToggle(full)).toEqual({ label: 'See less', showAll: false });
  });

  it('folds away projects with nothing to show, and keeps new, active and open ones', () => {
    const projects = [
      project('stale'),
      project('expanded', { showAll: true }),
      project('empty'),
      project('added', { createdAt: now - 1 }),
      project('active', { collapsed: true }),
      project('failed'),
      project('open'),
    ];
    const sessions = [
      session('a', 'stale', old),
      session('b', 'expanded', old),
      session('c', 'active', fresh),
      session('d', 'failed', { ...old, phase: 'error' }),
      session('e', 'open', old),
    ];
    const model = buildSidebarModel({ now, projects, sessions, settings, selectedSessionId: 'e' });
    expect(model.projects.map((g) => g.project.id)).toEqual(['active', 'added', 'failed', 'open']);
    expect(model.quietProjects.map((g) => g.project.id)).toEqual(['empty', 'expanded', 'stale']);
  });

  it('keeps the open chat and every chat that needs attention on screen under a collapsed folder', () => {
    const sessions = [
      session('quiet', 'p', fresh),
      session('labeled', 'p', { ...fresh, label: 'red' }),
      session('running', 'p', { ...fresh, phase: 'running' }),
      session('waiting', 'p', { ...fresh, phase: 'waiting' }),
      session('unread', 'p', { ...fresh, phase: 'completed' }),
      session('failed', 'p', { ...fresh, phase: 'error' }),
      session('open', 'p', fresh),
    ];
    for (const showAll of [false, true]) {
      const projects = [project('p', { collapsed: true, showAll })];
      const model = buildSidebarModel({ now, projects, sessions, settings, selectedSessionId: 'open' });
      expect(model.projects[0]!.visible.map((s) => s.id).sort()).toEqual(['failed', 'open', 'running', 'unread', 'waiting']);
    }
  });

  it('does not let a stale session take the place of a fresh one', () => {
    const sessions = [session('a', 'p', old), session('b', 'p', fresh), session('c', 'p', fresh)];
    const byTitle = { ...settings, sidebarSessionSort: 'name' as const };
    const group = build(project('p'), sessions, { settings: byTitle }).projects[0]!;
    expect(group.visible.map((s) => s.id)).toEqual(['b', 'c']);
  });

  it('applies the age rule to chats, without a row limit and with their own switch', () => {
    // The daemon stores the chats project with `showAll` on, which must not count here.
    const home = project('chats', { isChats: true, showAll: true });
    const sessions = [
      session('old', 'chats', old),
      ...['c1', 'c2', 'c3'].map((id) => session(id, 'chats', fresh)),
    ];
    const chats = build(home, sessions).chats!;
    expect(chats.visible.map((s) => s.id).sort()).toEqual(['c1', 'c2', 'c3']);
    expect(seeAllToggle(chats)).toEqual({ label: 'See all (4)', showAll: true });
    expect(build(home, sessions, { showAllChats: true }).chats!.visible).toHaveLength(4);
  });
});

describe('sidebar sorting', () => {
  const sessions = [
    session('carol', 'p', { createdAt: 500, lastStartedAt: 3000 }),
    session('alice', 'p', { createdAt: 900, lastStartedAt: 1000, phase: 'waiting' }),
    session('bob', 'p', { createdAt: 100, lastStartedAt: 2000 }),
  ];
  const order = (sort: SidebarSettings['sidebarSessionSort']) =>
    buildSidebarModel({
      now: 0,
      projects: [project('p', { showAll: true })],
      sessions,
      settings: { ...settings, sidebarSessionSort: sort },
      selectedSessionId: null,
    }).projects[0]!.sessions.map((s) => s.id);

  it('orders sessions by the last run, creation, name or status', () => {
    expect(order('recent')).toEqual(['carol', 'bob', 'alice']);
    expect(order('created')).toEqual(['alice', 'carol', 'bob']);
    expect(order('name')).toEqual(['alice', 'bob', 'carol']);
    // Waiting outranks every idle session, whatever its timestamps say.
    expect(order('status')).toEqual(['alice', 'carol', 'bob']);
  });

  it('applies the session order to the pinned and archived sections too', () => {
    const model = buildSidebarModel({
      now: 0,
      projects: [project('p')],
      sessions: [
        session('zoe', 'p', { pinned: true }),
        session('adam', 'p', { pinned: true }),
        session('zack', 'p', { archived: true }),
        session('ann', 'p', { archived: true }),
      ],
      settings: { ...settings, sidebarSessionSort: 'name' },
      selectedSessionId: null,
    });
    expect(model.pinned.map((s) => s.id)).toEqual(['adam', 'zoe']);
    expect(model.archived.map((s) => s.id)).toEqual(['ann', 'zack']);
  });

  const projects = [project('zebra'), project('apple'), project('mango')];
  const projectOrder = (sort: SidebarSettings['sidebarProjectSort']) =>
    buildSidebarModel({
      now: 0,
      projects,
      sessions: [
        session('z', 'zebra', { lastStartedAt: 5000 }),
        session('a', 'apple', { lastStartedAt: 1000 }),
        session('m', 'mango', { lastStartedAt: 3000, phase: 'running' }),
      ],
      settings: { ...settings, sidebarProjectSort: sort },
      selectedSessionId: null,
    }).projects.map((group) => group.project.id);

  it('orders projects by name, by newest session or by live count', () => {
    expect(projectOrder('name')).toEqual(['apple', 'mango', 'zebra']);
    expect(projectOrder('recent')).toEqual(['zebra', 'mango', 'apple']);
    expect(projectOrder('active')).toEqual(['mango', 'zebra', 'apple']);
  });

  it('lists the chats project flat, and never as a folder', () => {
    const model = buildSidebarModel({
      now: 0,
      projects: [project('p'), project('chats', { isChats: true })],
      sessions: [
        session('work', 'p', { updatedAt: 5 }),
        session('chat-old', 'chats', { updatedAt: 1 }),
        session('chat-new', 'chats', { updatedAt: 9 }),
        session('chat-pinned', 'chats', { pinned: true, updatedAt: 2 }),
        session('chat-gone', 'chats', { archived: true, updatedAt: 3 }),
      ],
      settings,
      selectedSessionId: null,
    });
    expect(model.chats?.visible.map((entry) => entry.id)).toEqual(['chat-new', 'chat-old']);
    expect(model.projects.map((group) => group.project.id)).toEqual(['p']);
    expect(model.pinned.map((entry) => entry.id)).toEqual(['chat-pinned']);
    expect(model.archived.map((entry) => entry.id)).toEqual(['chat-gone']);
  });

  it('reports the newest run of a group, 0 when it is empty', () => {
    const model = buildSidebarModel({
      now: 0,
      projects: [project('p'), project('empty')],
      sessions: [session('old', 'p', { lastStartedAt: 10 }), session('new', 'p', { lastStartedAt: 40 })],
      settings: { ...settings, sidebarSessionSort: 'name' },
      selectedSessionId: null,
    });
    const groups = Object.fromEntries(model.projects.map((group) => [group.project.id, group.lastStartedAt]));
    expect(groups).toEqual({ p: 40, empty: 0 });
  });

  it('filters sessions by engine across projects, pins and active lists', () => {
    const sessions = [
      session('cc-1', 'p', { engine: 'claude', phase: 'running' }),
      session('ag-1', 'p', { engine: 'antigravity', phase: 'running' }),
      session('ag-pin', 'p', { engine: 'antigravity', pinned: true }),
    ];
    const agOnly = buildSidebarModel({
      now: 0,
      projects: [project('p')],
      sessions,
      settings,
      selectedSessionId: null,
      engineFilter: 'antigravity',
    });
    expect(agOnly.pinned.map((s) => s.id)).toEqual(['ag-pin']);
    expect(agOnly.projects[0]?.sessions.map((s) => s.id)).toEqual(['ag-1']);

    const ccActive = buildActiveModel(sessions, 40, 'claude');
    expect(ccActive.active.map((s) => s.id)).toEqual(['cc-1']);
  });
});

describe('buildActiveModel', () => {
  it('orders waiting, failed, then running, and splits unread from recent', () => {
    const sessions = [
      session('idle', 'p'),
      session('run', 'p', { phase: 'running' }),
      session('fail', 'p', { phase: 'error' }),
      session('wait', 'p', { phase: 'waiting' }),
      session('done', 'p', { phase: 'completed' }),
      session('gone', 'p', { archived: true }),
    ];
    const model = buildActiveModel(sessions);
    expect(model.active.map((s) => s.id)).toEqual(['wait', 'fail', 'run']);
    expect(model.completed.map((s) => s.id)).toEqual(['done']);
    expect(model.recent.map((s) => s.id)).toEqual(['idle']);
  });
});

describe('fuzzyScore', () => {
  it('prefers direct matches and rejects non-matches', () => {
    expect(fuzzyScore('side', 'Sidebar labels')!).toBeGreaterThan(fuzzyScore('sbl', 'Sidebar labels')!);
    expect(fuzzyScore('zzz', 'Sidebar labels')).toBeNull();
    expect(fuzzyScore('', 'anything')).toBe(0);
  });
});

describe('findBlankChat', () => {
  const projects = [project('p'), project('chats', { isChats: true })];

  it('returns the newest chat nothing was sent in', () => {
    const list = [
      session('old', 'chats', { createdAt: 1 }),
      session('new', 'chats', { createdAt: 3 }),
      session('mid', 'chats', { createdAt: 2 }),
    ];
    expect(findBlankChat(projects, list)?.id).toBe('new');
    expect(findBlankChat(projects, list, (id) => id === 'new')?.id).toBe('mid');
  });

  it('leaves alone chats that are used, kept by the user or live elsewhere', () => {
    const list = [
      session('project', 'p'),
      session('talked', 'chats', { transcriptLength: 2 }),
      session('resumed', 'chats', { claudeSessionId: 'c' }),
      session('running', 'chats', { phase: 'running' }),
      session('renamed', 'chats', { titleSource: 'user' }),
      session('pinned', 'chats', { pinned: true }),
      session('labelled', 'chats', { label: 'red' }),
      session('archived', 'chats', { archived: true }),
      session('foreign', 'chats', { engine: 'antigravity' }),
    ];
    expect(findBlankChat(projects, list)).toBeNull();
    expect(findBlankChat([project('p')], [session('a', 'p')])).toBeNull();
  });
});
