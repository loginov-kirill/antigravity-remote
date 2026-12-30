import { describe, expect, it } from 'vitest';
import type { Project, Session } from '@pod/protocol';
import { buildSidebarModel, type SidebarSettings } from '../../lib/sessions.ts';
import { depthOf, rowTime, seeAllToggle, tabCounts, topPhase } from './lists.ts';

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
const session = (id: string, over: Partial<Session> = {}): Session => ({
  id,
  projectId: 'p',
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
  updatedAt: clock++,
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

function groupOf(p: Project, sessions: Session[], selectedSessionId: string | null = null) {
  return buildSidebarModel({ projects: [p], sessions, settings, selectedSessionId }).projects[0]!;
}

describe('seeAllToggle', () => {
  const four = () => [session('a'), session('b'), session('c'), session('d')];

  it('offers "See all" with the total when sessions are hidden', () => {
    expect(seeAllToggle(groupOf(project('p'), four()), 2, null)).toEqual({ label: 'See all (4)', showAll: true });
  });

  it('offers nothing when the short list already shows everything', () => {
    expect(seeAllToggle(groupOf(project('p'), [session('a'), session('b')]), 2, null)).toBeNull();
  });

  it('offers "See less" only when collapsing would hide something', () => {
    const open = project('p', { showAll: true });
    expect(seeAllToggle(groupOf(open, four()), 2, null)).toEqual({ label: 'See less', showAll: false });
    expect(seeAllToggle(groupOf(open, [session('a'), session('b')]), 2, null)).toBeNull();
  });

  it('does not offer "See less" when every extra session must stay visible anyway', () => {
    const open = project('p', { showAll: true });
    const kept = [session('a', { label: 'red' }), session('b', { phase: 'running' }), session('c'), session('d')];
    expect(seeAllToggle(groupOf(open, kept), 2, null)).toBeNull();
  });

  it('treats the selected session as one that stays', () => {
    const open = project('p', { showAll: true });
    const sessions = [session('old'), session('n1'), session('n2')];
    expect(seeAllToggle(groupOf(open, sessions, 'old'), 2, 'old')).toBeNull();
    expect(seeAllToggle(groupOf(open, sessions), 2, null)).toEqual({ label: 'See less', showAll: false });
  });
});

describe('topPhase', () => {
  it('is idle for an empty or quiet group', () => {
    expect(topPhase([])).toBe('idle');
    expect(topPhase([session('a'), session('b')])).toBe('idle');
  });

  it('picks the phase that needs attention first', () => {
    expect(topPhase([session('a', { phase: 'completed' }), session('b', { phase: 'running' })])).toBe('running');
    expect(topPhase([session('a', { phase: 'running' }), session('b', { phase: 'error' })])).toBe('error');
    expect(topPhase([session('a', { phase: 'error' }), session('b', { phase: 'waiting' })])).toBe('waiting');
  });
});

describe('rowTime', () => {
  const now = 10 * 60 * 60 * 1000;

  it('counts from the last change', () => {
    expect(rowTime(session('a', { updatedAt: now - 5 * 60_000 }), now)).toBe('5m');
  });

  it('counts unread results from the moment the turn finished', () => {
    const done = session('a', { phase: 'completed', updatedAt: now - 60_000, completedAt: now - 3 * 60 * 60_000 });
    expect(rowTime(done, now)).toBe('3h');
    expect(rowTime({ ...done, completedAt: null }, now)).toBe('1m');
  });
});

describe('tabCounts', () => {
  it('counts active, attention and unread, and leaves archived sessions out', () => {
    const counts = tabCounts([
      session('run', { phase: 'running' }),
      session('wait', { phase: 'waiting' }),
      session('fail', { phase: 'error' }),
      session('done', { phase: 'completed' }),
      session('idle'),
      session('gone', { phase: 'waiting', archived: true }),
    ]);
    expect(counts).toEqual({ active: 3, attention: 2, unread: 1 });
  });

  it('is all zero for no sessions', () => {
    expect(tabCounts([])).toEqual({ active: 0, attention: 0, unread: 0 });
  });
});

describe('depthOf', () => {
  it('reads the depth stored on a history entry', () => {
    expect(depthOf({ podDepth: 2 })).toBe(2);
  });

  it('is zero for entries the phone layout did not create', () => {
    expect(depthOf(null)).toBe(0);
    expect(depthOf(undefined)).toBe(0);
    expect(depthOf('x')).toBe(0);
    expect(depthOf({ other: 1 })).toBe(0);
    expect(depthOf({ podDepth: 'deep' })).toBe(0);
    expect(depthOf({ podDepth: Number.NaN })).toBe(0);
  });
});
