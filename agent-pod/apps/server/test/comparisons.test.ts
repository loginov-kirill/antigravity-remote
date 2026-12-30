import fs from 'node:fs';
import type { ComparisonResult, CreateSessionBody, Project, Session } from '@pod/protocol';
import { afterEach, describe, expect, it, vi } from 'vitest';
import {
  createComparisonsModule,
  variantTitle,
  variantWorkspaceName,
} from '../src/modules/comparisons/index.ts';
import { createTempRepo, createTestApp, type TestApp } from './helpers.ts';

let app: TestApp | null = null;
const tempDirs: string[] = [];

afterEach(async () => {
  await app?.close();
  app = null;
  for (const dir of tempDirs.splice(0)) fs.rmSync(dir, { recursive: true, force: true });
});

describe('the name of a run', () => {
  it('reads as the model and the effort, unless a title was given', () => {
    expect(variantTitle({ model: 'opus', effort: 'high' }, 0)).toBe('A · opus · high');
    expect(variantTitle({ model: null }, 1)).toBe('B · default');
    expect(variantTitle({ model: 'sonnet', title: '  Cheaper run ' }, 2)).toBe('Cheaper run');
  });

  it('gives each run its own short worktree name', () => {
    expect(variantWorkspaceName('cmp_abcdef123456', 0)).toBe('cmp-abcdef-a');
    expect(variantWorkspaceName('cmp_abcdef123456', 1)).toBe('cmp-abcdef-b');
  });
});

async function boot(isGitRepo = true): Promise<{ t: TestApp; project: Project; created: CreateSessionBody[] }> {
  const dir = await createTempRepo();
  tempDirs.push(dir);
  const t = await createTestApp([createComparisonsModule()]);
  app = t;
  const project: Project = {
    id: 'prj_1',
    name: 'app',
    path: dir,
    isGitRepo,
    defaultBranch: 'main',
    createdAt: 1,
    lastActivityAt: 1,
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
  t.ctx.db.projects.upsert(project);

  const created: CreateSessionBody[] = [];
  let counter = 0;
  t.ctx.services.sessions = {
    ...t.ctx.services.sessions,
    create: vi.fn(async (body: CreateSessionBody) => {
      created.push(body);
      const id = `ses_${++counter}`;
      const session = {
        id,
        projectId: project.id,
        workspaceId: `wsp_${counter}`,
        title: body.title ?? 'Session',
        titleSource: 'auto',
        claudeSessionId: null,
        phase: 'running',
        activity: null,
        subagentCount: 0,
        pendingRequestCount: 0,
        label: null,
        labelUpdatedAt: 0,
        pinned: false,
        archived: false,
        model: body.model ?? null,
        effort: body.effort ?? null,
        permissionMode: body.permissionMode ?? 'default',
        origin: 'user',
        automationId: null,
        createdAt: 1,
        updatedAt: 1,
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
      } satisfies Session;
      return t.ctx.db.sessions.upsert(session);
    }),
  };
  return { t, project, created };
}

describe('starting a comparison', () => {
  it('runs the prompt once per variant, each in its own worktree', async () => {
    const { t, project, created } = await boot();
    const res = await t.call<ComparisonResult>('POST', '/api/comparisons', {
      projectId: project.id,
      prompt: '  Add a cache  ',
      variants: [
        { model: 'opus', effort: 'high' },
        { model: 'sonnet', title: 'Cheap run' },
      ],
    });

    expect(res.status).toBe(200);
    expect(res.body.comparisonId).toMatch(/^cmp_/);
    expect(res.body.sessions).toHaveLength(2);
    expect(res.body.sessions.map((session) => session.title)).toEqual(['A · opus · high', 'Cheap run']);
    // Every session of the group carries the same id, so the clients can group them.
    expect(new Set(res.body.sessions.map((session) => session.comparisonId))).toEqual(
      new Set([res.body.comparisonId]),
    );
    expect(created).toHaveLength(2);
    expect(created[0]).toMatchObject({ prompt: 'Add a cache', model: 'opus', effort: 'high' });
    expect(created[1]).toMatchObject({ model: 'sonnet' });
    const names = created.map((body) =>
      typeof body.newWorktree === 'object' ? body.newWorktree.name : null,
    );
    expect(new Set(names).size).toBe(2);
  });

  it('refuses a folder that is not a repository, and a bad request', async () => {
    const { t, project } = await boot(false);
    const notRepo = await t.call('POST', '/api/comparisons', {
      projectId: project.id,
      prompt: 'Try it',
      variants: [{ model: 'opus' }, { model: 'sonnet' }],
    });
    expect(notRepo.status).toBe(400);

    for (const bad of [
      { projectId: project.id, prompt: 'x', variants: [{ model: 'opus' }] },
      { projectId: project.id, prompt: '', variants: [{ model: 'a' }, { model: 'b' }] },
      { projectId: project.id, prompt: 'x', variants: [{ model: 'a' }, { nonsense: true }] },
    ]) {
      expect((await t.call('POST', '/api/comparisons', bad)).status).toBe(400);
    }
    expect(
      (
        await t.call('POST', '/api/comparisons', {
          projectId: 'prj_nope',
          prompt: 'x',
          variants: [{ model: 'a' }, { model: 'b' }],
        })
      ).status,
    ).toBe(404);
  });
});
