import { describe, expect, it } from 'vitest';
import type { Project, Session, Workspace } from '@pod/protocol';
import {
  branchChoices,
  buildCreateSessionBody,
  buildWorktreeBody,
  defaultRunTarget,
  pickInitialProject,
  resolveRunTarget,
  sessionOptionDefaults,
  splitWorkspaces,
  type NewSessionForm,
} from './newSession.ts';

const project = (id: string, name: string, over: Partial<Project> = {}) =>
  ({ id, name, isGitRepo: true, defaultModel: null, defaultEffort: null, defaultPermissionMode: null, ...over }) as Project;

const workspace = (id: string, projectId: string, over: Partial<Workspace> = {}) =>
  ({ id, projectId, name: id, kind: 'worktree', branch: `pod/${id}`, createdAt: 0, archivedAt: null, ...over }) as Workspace;

const projects = { p1: project('p1', 'zeta'), p2: project('p2', 'Alpha'), p3: project('p3', 'beta') };
const workspaces = {
  m1: workspace('m1', 'p1', { kind: 'main', name: 'main' }),
  w1: workspace('w1', 'p1', { createdAt: 10 }),
  w2: workspace('w2', 'p1', { createdAt: 20 }),
  gone: workspace('gone', 'p1', { createdAt: 30, archivedAt: 5 }),
  w3: workspace('w3', 'p3'),
};
const sessions = { s1: { id: 's1', projectId: 'p3' } as Session };

describe('pickInitialProject', () => {
  const base = { projects, workspaces, sessions, selectedSessionId: null };

  it('uses the requested project when it exists', () => {
    expect(pickInitialProject({ ...base, requestedProjectId: 'p1', selectedSessionId: 's1' })).toBe('p1');
  });

  it('falls back to the project of the requested workspace', () => {
    expect(pickInitialProject({ ...base, requestedProjectId: 'missing', requestedWorkspaceId: 'w3' })).toBe('p3');
  });

  it('then the project of the session on screen', () => {
    expect(pickInitialProject({ ...base, selectedSessionId: 's1' })).toBe('p3');
  });

  it('then the first project by name, ignoring case', () => {
    expect(pickInitialProject(base)).toBe('p2');
    expect(pickInitialProject({ ...base, selectedSessionId: 'unknown' })).toBe('p2');
  });

  it('is null without projects', () => {
    expect(pickInitialProject({ ...base, projects: {} })).toBeNull();
  });
});

describe('splitWorkspaces', () => {
  it('separates the main checkout from live worktrees, newest first', () => {
    const split = splitWorkspaces(workspaces, 'p1');
    expect(split.main?.id).toBe('m1');
    expect(split.worktrees.map((w) => w.id)).toEqual(['w2', 'w1']);
  });

  it('is empty for an unknown project', () => {
    expect(splitWorkspaces(workspaces, null)).toEqual({ main: null, worktrees: [] });
    expect(splitWorkspaces(workspaces, 'p2')).toEqual({ main: null, worktrees: [] });
  });
});

describe('run target', () => {
  it('follows the worktree default only for git projects', () => {
    expect(defaultRunTarget(project('p', 'x'), { worktreeByDefault: true })).toBe('new');
    expect(defaultRunTarget(project('p', 'x'), { worktreeByDefault: false })).toBe('main');
    expect(defaultRunTarget(project('p', 'x', { isGitRepo: false }), { worktreeByDefault: true })).toBe('main');
    expect(defaultRunTarget(undefined, { worktreeByDefault: true })).toBe('main');
  });

  it('honors a requested workspace', () => {
    const settings = { worktreeByDefault: true };
    expect(defaultRunTarget(project('p', 'x'), settings, { kind: 'main', archivedAt: null })).toBe('main');
    expect(defaultRunTarget(project('p', 'x'), settings, { kind: 'worktree', archivedAt: null })).toBe('existing');
    expect(defaultRunTarget(project('p', 'x'), settings, { kind: 'worktree', archivedAt: 1 })).toBe('new');
  });

  it('falls back when the choice is no longer possible', () => {
    expect(resolveRunTarget('new', false, 0)).toBe('main');
    expect(resolveRunTarget('existing', true, 0)).toBe('main');
    expect(resolveRunTarget('existing', true, 2)).toBe('existing');
    expect(resolveRunTarget('new', true, 0)).toBe('new');
  });
});

describe('sessionOptionDefaults', () => {
  const settings = { defaultModel: 'sonnet', defaultEffort: 'medium' as const, defaultPermissionMode: 'acceptEdits' as const };

  it('prefers what the project remembers, field by field', () => {
    expect(sessionOptionDefaults(project('p', 'x', { defaultModel: 'opus' }), settings)).toEqual({
      model: 'opus',
      effort: 'medium',
      permissionMode: 'acceptEdits',
    });
    expect(
      sessionOptionDefaults(project('p', 'x', { defaultEffort: 'high', defaultPermissionMode: 'plan' }), settings),
    ).toEqual({ model: 'sonnet', effort: 'high', permissionMode: 'plan' });
  });

  it('uses the settings without a project', () => {
    expect(sessionOptionDefaults(undefined, settings)).toEqual({
      model: 'sonnet',
      effort: 'medium',
      permissionMode: 'acceptEdits',
    });
  });
});

describe('buildCreateSessionBody', () => {
  const form: NewSessionForm = {
    projectId: 'p1',
    target: 'main',
    mainWorkspaceId: 'm1',
    existingWorkspaceId: 'w1',
    worktreeName: '',
    baseBranch: null,
    prompt: '  Fix the flaky test  ',
    model: 'opus',
    effort: 'high',
    permissionMode: 'default',
  };

  it('runs in the main checkout', () => {
    expect(buildCreateSessionBody(form)).toEqual({
      projectId: 'p1',
      workspaceId: 'm1',
      prompt: 'Fix the flaky test',
      model: 'opus',
      effort: 'high',
      permissionMode: 'default',
    });
  });

  it('leaves the workspace to the daemon when the main one is not known yet', () => {
    const body = buildCreateSessionBody({ ...form, mainWorkspaceId: null });
    expect(body).not.toHaveProperty('workspaceId');
    expect(body).not.toHaveProperty('newWorktree');
  });

  it('runs in an existing worktree', () => {
    expect(buildCreateSessionBody({ ...form, target: 'existing' })).toMatchObject({ workspaceId: 'w1' });
  });

  it('asks for a fresh worktree, with details only when given', () => {
    const plain = buildCreateSessionBody({ ...form, target: 'new' });
    expect(plain.newWorktree).toBe(true);
    expect(plain).not.toHaveProperty('workspaceId');
    expect(buildCreateSessionBody({ ...form, target: 'new', worktreeName: ' login-fix ', baseBranch: 'develop' }).newWorktree).toEqual({
      name: 'login-fix',
      baseBranch: 'develop',
    });
  });

  it('omits an empty prompt so the session opens empty', () => {
    expect(buildCreateSessionBody({ ...form, prompt: '  \n ' })).not.toHaveProperty('prompt');
  });

  it('passes null options through as "use the default"', () => {
    expect(buildCreateSessionBody({ ...form, model: null, effort: null })).toMatchObject({ model: null, effort: null });
  });
});

describe('buildWorktreeBody and branchChoices', () => {
  it('collapses to true without a name or base', () => {
    expect(buildWorktreeBody('  ', null)).toBe(true);
    expect(buildWorktreeBody('x', null)).toEqual({ name: 'x' });
    expect(buildWorktreeBody('', 'main')).toEqual({ baseBranch: 'main' });
  });

  it('lists preferred branches first without duplicates', () => {
    expect(branchChoices(['dev', 'main', 'feature/a'], ['main', null, 'dev'])).toEqual(['main', 'dev', 'feature/a']);
    expect(branchChoices([], [null, undefined])).toEqual([]);
  });
});
