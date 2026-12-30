import { describe, expect, it } from 'vitest';
import type { FileEntry, Project, SearchHit, Session, SessionPhase } from '@pod/protocol';
import {
  availableActions,
  buildPaletteGroups,
  conversationSearchText,
  fileSearchText,
  flattenGroups,
  moveIndex,
  needsAttention,
  parseQuery,
  rankActions,
  rankSessions,
  scoreSession,
  type ActionContext,
  type PaletteItem,
} from './palette.ts';

function project(id: string, name: string): Project {
  return {
    id,
    name,
    path: `/work/${name}`,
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
  };
}

function session(id: string, title: string, over: Partial<Session> = {}): Session {
  return {
    id,
    projectId: 'p1',
    workspaceId: 'w1',
    title,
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
    createdAt: 0,
    updatedAt: 0,
    completedAt: null,
    usage: {
      inputTokens: 0,
      outputTokens: 0,
      cacheReadTokens: 0,
      cacheCreationTokens: 0,
      costUsd: 0,
      turns: 0,
      contextFill: null,
    },
    queue: [],
    lastAnswerPreview: null,
    lastError: null,
    transcriptLength: 0,
    ...over,
  };
}

const projects = { p1: project('p1', 'storefront'), p2: project('p2', 'billing-api') };

const ctx: ActionContext = {
  worktreeProjectName: 'storefront',
  hasSelectedSession: true,
  theme: 'dark',
  desktopLayout: true,
  unreadCount: 2,
  waitingCount: 0,
};
const actions = availableActions(ctx);

const titles = (items: PaletteItem[]) =>
  items.map((item) =>
    item.kind === 'session'
      ? item.session.title
      : item.kind === 'action'
        ? item.action.label
        : item.kind === 'hit'
          ? item.hit.snippet
          : item.path,
  );

function file(path: string, type: FileEntry['type'] = 'file'): FileEntry {
  return { name: path.split('/').pop() ?? path, path, type, size: 1, ignored: false };
}

describe('parseQuery and fileSearchText', () => {
  it('treats a leading @ as a file query', () => {
    expect(parseQuery('  @src/app ')).toEqual({ mode: 'files', text: 'src/app' });
    expect(parseQuery(' fix login ')).toEqual({ mode: 'all', text: 'fix login' });
    expect(parseQuery('')).toEqual({ mode: 'all', text: '' });
  });

  it('searches files for @ queries and for plain queries from two characters', () => {
    expect(fileSearchText('@app', true)).toBe('app');
    expect(fileSearchText('@', true)).toBeNull();
    expect(fileSearchText('a', true)).toBeNull();
    expect(fileSearchText('ap', true)).toBe('ap');
    expect(fileSearchText(' ap ', true)).toBe('ap');
  });

  it('never searches files without a selected session', () => {
    expect(fileSearchText('@app', false)).toBeNull();
    expect(fileSearchText('application', false)).toBeNull();
  });
});

describe('availableActions', () => {
  it('lists everything when a session and a git project are in focus', () => {
    expect(actions.map((a) => a.id)).toEqual([
      'new-session',
      'add-project',
      'new-worktree',
      'compare-runs',
      'settings',
      'pair',
      'toggle-theme',
      'toggle-sidebar',
      'open-review',
      'open-files',
      'open-terminal',
      'open-preview',
      'open-setup',
      'automations',
      'inbox',
      'analytics',
      'mark-all-read',
    ]);
  });

  it('drops what cannot work in the current context', () => {
    const ids = availableActions({
      worktreeProjectName: null,
      hasSelectedSession: false,
      theme: 'light',
      desktopLayout: true,
      unreadCount: 0,
      waitingCount: 0,
    }).map((a) => a.id);
    expect(ids).toEqual([
      'new-session',
      'add-project',
      'settings',
      'pair',
      'toggle-theme',
      'toggle-sidebar',
      'automations',
      'inbox',
      'analytics',
      'mark-all-read',
    ]);
  });

  it('leaves out on a phone what only the desktop layout can show', () => {
    const ids = availableActions({ ...ctx, desktopLayout: false }).map((a) => a.id);
    expect(ids).toEqual([
      'new-session',
      'add-project',
      'new-worktree',
      'compare-runs',
      'settings',
      'pair',
      'toggle-theme',
      'inbox',
      'analytics',
      'mark-all-read',
    ]);
  });

  it('describes the theme switch and the unread count', () => {
    const find = (id: string, list = actions) => list.find((a) => a.id === id);
    expect(find('toggle-theme')?.detail).toBe('Switch to light');
    expect(find('mark-all-read')?.detail).toBe('2 unread');
    expect(find('new-worktree')?.detail).toBe('storefront');
    const light = availableActions({ ...ctx, theme: 'light', unreadCount: 0 });
    expect(find('toggle-theme', light)?.detail).toBe('Switch to dark');
    expect(find('mark-all-read', light)?.detail).toBe('Nothing unread');
  });
});

describe('needsAttention', () => {
  it('is true for waiting, failed and unread sessions only', () => {
    const phases: SessionPhase[] = ['idle', 'running', 'waiting', 'completed', 'error'];
    expect(phases.filter((phase) => needsAttention(session('s', 't', { phase })))).toEqual(['waiting', 'completed', 'error']);
  });
});

describe('empty query', () => {
  const sessions = [
    session('idle-old', 'Old idle', { updatedAt: 10 }),
    session('done', 'Unread result', { phase: 'completed', updatedAt: 50 }),
    session('run', 'Running now', { phase: 'running', updatedAt: 40 }),
    session('fail', 'Failed build', { phase: 'error', updatedAt: 20 }),
    session('wait-old', 'Waiting first', { phase: 'waiting', updatedAt: 5 }),
    session('wait-new', 'Waiting second', { phase: 'waiting', updatedAt: 30 }),
    session('gone', 'Archived waiting', { phase: 'waiting', archived: true, updatedAt: 99 }),
    session('idle-new', 'New idle', { updatedAt: 60 }),
  ];

  const groups = buildPaletteGroups({ query: '', sessions, projects, actions, files: [], fileWorkspaceId: 'w1' });

  it('puts attention first, then recent, then actions', () => {
    expect(groups.map((g) => g.id)).toEqual(['attention', 'recent', 'actions']);
    expect(groups.map((g) => g.title)).toEqual(['Needs attention', 'Recent', 'Actions']);
  });

  it('orders attention as waiting, failed, unread, newest first inside a phase', () => {
    expect(titles(groups[0]!.items)).toEqual(['Waiting second', 'Waiting first', 'Failed build', 'Unread result']);
  });

  it('lists the rest by recency and leaves archived sessions out', () => {
    expect(titles(groups[1]!.items)).toEqual(['New idle', 'Running now', 'Old idle']);
  });

  it('shows every action in its fixed order', () => {
    expect(groups[2]!.items).toHaveLength(actions.length);
    expect(titles(groups[2]!.items)[0]).toBe('New session');
  });

  it('caps the recent list', () => {
    const many = Array.from({ length: 20 }, (_, i) => session(`s${i}`, `Session ${i}`, { updatedAt: i }));
    const capped = buildPaletteGroups({ query: '', sessions: many, projects, actions, files: [], fileWorkspaceId: null, recentLimit: 5 });
    expect(capped[0]!.id).toBe('recent');
    expect(titles(capped[0]!.items)).toEqual(['Session 19', 'Session 18', 'Session 17', 'Session 16', 'Session 15']);
  });

  it('omits empty groups', () => {
    const none = buildPaletteGroups({ query: '', sessions: [], projects, actions: [], files: [], fileWorkspaceId: null });
    expect(none).toEqual([]);
  });

  it('carries the project name on session rows', () => {
    const first = groups[0]!.items[0]!;
    expect(first.kind === 'session' && first.projectName).toBe('storefront');
  });
});

describe('typed query', () => {
  const sessions = [
    session('a', 'Fix checkout rounding', { updatedAt: 10 }),
    session('b', 'Checkout page redesign', { updatedAt: 20 }),
    session('c', 'Refactor invoices', { projectId: 'p2', updatedAt: 30 }),
    session('d', 'Checkout legacy cleanup', { archived: true, updatedAt: 40 }),
    session('e', 'Unrelated work', { updatedAt: 50 }),
  ];

  it('ranks title hits by position and keeps archived matches last', () => {
    expect(rankSessions('checkout', sessions, projects).map((s) => s.id)).toEqual(['b', 'a', 'd']);
  });

  it('matches the project name, below a title hit', () => {
    expect(rankSessions('billing', sessions, projects).map((s) => s.id)).toEqual(['c']);
    const titled = [...sessions, session('f', 'Billing export', { updatedAt: 1 })];
    expect(rankSessions('billing', titled, projects).map((s) => s.id)).toEqual(['f', 'c']);
  });

  it('breaks score ties by attention, then recency', () => {
    const tied = [
      session('idle', 'Deploy', { updatedAt: 90 }),
      session('wait', 'Deploy', { phase: 'waiting', updatedAt: 10 }),
      session('newer', 'Deploy', { updatedAt: 95 }),
    ];
    expect(rankSessions('deploy', tied, projects).map((s) => s.id)).toEqual(['wait', 'newer', 'idle']);
  });

  it('drops scattered-letter matches', () => {
    const noisy = session('n', 'A very long title where letters sit far apart from each other, bit by bit, x');
    expect(scoreSession('abx', noisy, '')).toBeNull();
    expect(scoreSession('long title', noisy, '')).not.toBeNull();
  });

  it('respects the limit', () => {
    const many = Array.from({ length: 30 }, (_, i) => session(`s${i}`, `Deploy ${i}`, { updatedAt: i }));
    expect(rankSessions('deploy', many, projects)).toHaveLength(10);
    expect(rankSessions('deploy', many, projects, 3)).toHaveLength(3);
  });

  it('filters actions by name and by keyword', () => {
    expect(rankActions('sett', actions).map((a) => a.id)).toEqual(['settings']);
    expect(rankActions('open', actions).map((a) => a.id)).toEqual([
      'open-review',
      'open-files',
      'open-terminal',
      'open-preview',
      'open-setup',
      'add-project',
      'compare-runs',
    ]);
    expect(rankActions('qr', actions).map((a) => a.id)).toEqual(['pair']);
    expect(rankActions('zzzz', actions)).toEqual([]);
  });

  it('leads with the group that holds the best hit', () => {
    const settingsQuery = buildPaletteGroups({
      query: 'sett',
      sessions: [session('x', 'Reset the test fixtures')],
      projects,
      actions,
      files: [],
      fileWorkspaceId: 'w1',
    });
    expect(settingsQuery.map((g) => g.id)).toEqual(['actions', 'sessions']);

    const sessionQuery = buildPaletteGroups({ query: 'checkout', sessions, projects, actions, files: [], fileWorkspaceId: 'w1' });
    expect(sessionQuery.map((g) => g.id)).toEqual(['sessions']);
  });

  it('appends files after sessions and actions, skipping folders', () => {
    const groups = buildPaletteGroups({
      query: 'checkout',
      sessions,
      projects,
      actions,
      files: [file('src/checkout'), file('src/checkout/total.ts'), file('checkout.md')].map((f, i) =>
        i === 0 ? { ...f, type: 'dir' as const } : f,
      ),
      fileWorkspaceId: 'w9',
    });
    expect(groups.map((g) => g.id)).toEqual(['sessions', 'files']);
    expect(groups[1]!.items).toEqual([
      { kind: 'file', key: 'f:src/checkout/total.ts', workspaceId: 'w9', path: 'src/checkout/total.ts', name: 'total.ts', dir: 'src/checkout' },
      { kind: 'file', key: 'f:checkout.md', workspaceId: 'w9', path: 'checkout.md', name: 'checkout.md', dir: '' },
    ]);
  });

  it('shows no files without a workspace', () => {
    const groups = buildPaletteGroups({
      query: 'checkout',
      sessions: [],
      projects,
      actions: [],
      files: [file('checkout.md')],
      fileWorkspaceId: null,
    });
    expect(groups).toEqual([]);
  });
});

describe('@ query', () => {
  it('shows files only, capped', () => {
    const files = Array.from({ length: 30 }, (_, i) => file(`src/file-${i}.ts`));
    const groups = buildPaletteGroups({
      query: '@file',
      sessions: [session('a', 'file handling')],
      projects,
      actions,
      files,
      fileWorkspaceId: 'w1',
    });
    expect(groups.map((g) => g.id)).toEqual(['files']);
    expect(groups[0]!.items).toHaveLength(20);
  });

  it('is empty until results arrive', () => {
    expect(buildPaletteGroups({ query: '@', sessions: [], projects, actions, files: [], fileWorkspaceId: 'w1' })).toEqual([]);
  });
});

describe('flattenGroups and moveIndex', () => {
  it('flattens in display order with unique keys', () => {
    const groups = buildPaletteGroups({
      query: '',
      sessions: [session('a', 'One', { phase: 'waiting' }), session('b', 'Two')],
      projects,
      actions,
      files: [],
      fileWorkspaceId: null,
    });
    const flat = flattenGroups(groups);
    expect(titles(flat).slice(0, 3)).toEqual(['One', 'Two', 'New session']);
    expect(new Set(flat.map((item) => item.key)).size).toBe(flat.length);
  });

  it('wraps at both ends and survives an empty list', () => {
    expect(moveIndex(0, 1, 3)).toBe(1);
    expect(moveIndex(2, 1, 3)).toBe(0);
    expect(moveIndex(0, -1, 3)).toBe(2);
    expect(moveIndex(5, 1, 0)).toBe(0);
  });
});

describe('search across conversations', () => {
  it('asks from three characters on, and never for a file query', () => {
    expect(conversationSearchText('lo')).toBeNull();
    expect(conversationSearchText(' login ')).toBe('login');
    expect(conversationSearchText('@login')).toBeNull();
  });

  it('lists the passages found as the last group, with the project name of each', () => {
    const hit: SearchHit = {
      sessionId: 's1',
      projectId: 'p2',
      sessionTitle: 'Fix login',
      itemId: 'i1',
      seq: 3,
      ts: 10,
      role: 'assistant',
      snippet: 'The login bug is in auth.ts',
      matchAt: 4,
      matchLength: 5,
    };
    const groups = buildPaletteGroups({
      query: 'login',
      sessions: [session('s1', 'Fix login')],
      projects,
      actions,
      files: [],
      fileWorkspaceId: null,
      hits: [hit],
    });
    expect(groups.map((g) => g.id)).toEqual(['sessions', 'hits']);
    expect(groups[1]!.title).toBe('In conversations');
    expect(groups[1]!.items[0]).toMatchObject({ kind: 'hit', projectName: 'billing-api', key: 'h:s1:i1' });
  });
});
