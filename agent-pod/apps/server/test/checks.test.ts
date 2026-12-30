import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import type { Project, Session, Workspace } from '@pod/protocol';
import { afterEach, describe, expect, it } from 'vitest';
import { createChecksModule, turnJustFinished } from '../src/modules/checks/index.ts';
import { createTestApp, type TestApp } from './helpers.ts';

describe('when a check runs', () => {
  it('runs on the step from working to finished, and never twice for one turn', () => {
    expect(turnJustFinished('running', 'completed')).toBe(true);
    expect(turnJustFinished('running', 'idle')).toBe(true);
    expect(turnJustFinished('running', 'error')).toBe(false);
    expect(turnJustFinished('running', 'waiting')).toBe(false);
    expect(turnJustFinished('completed', 'completed')).toBe(false);
    expect(turnJustFinished('idle', 'completed')).toBe(false);
    expect(turnJustFinished(undefined, 'completed')).toBe(false);
  });
});

describe('the check command of a project', () => {
  let app: TestApp | null = null;
  let dir = '';

  afterEach(async () => {
    await app?.close();
    app = null;
    if (dir) fs.rmSync(dir, { recursive: true, force: true });
    dir = '';
  });

  async function boot(checkCommand: string | null): Promise<{ t: TestApp; session: Session }> {
    dir = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'pod-check-')));
    const t = await createTestApp([createChecksModule()]);
    app = t;
    const now = Date.now();
    const project: Project = {
      id: 'prj_1',
      name: 'app',
      path: dir,
      isGitRepo: false,
      defaultBranch: null,
      createdAt: now,
      lastActivityAt: now,
      collapsed: false,
      showAll: false,
      defaultModel: null,
      defaultEffort: null,
      defaultPermissionMode: null,
      isAutomation: false,
      isChats: false,
      setupScript: null,
      checkCommand,
      copyOnCreate: [],
    };
    const workspace: Workspace = {
      id: 'wsp_1',
      projectId: project.id,
      name: 'main',
      kind: 'main',
      path: dir,
      branch: null,
      baseBranch: null,
      createdAt: now,
      archivedAt: null,
      git: null,
      setup: { state: 'none' },
    };
    const session: Session = {
      id: 'ses_1',
      projectId: project.id,
      workspaceId: workspace.id,
      title: 'Work',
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
      model: null,
      effort: null,
      permissionMode: 'default',
      origin: 'user',
      automationId: null,
      createdAt: now,
      updatedAt: now,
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
    };
    t.ctx.db.projects.upsert(project);
    t.ctx.db.workspaces.upsert(workspace);
    // Inserting the session while it is working makes the module note that phase,
    // so the step to "completed" below is a finished turn.
    t.ctx.db.sessions.upsert(session);
    return { t, session };
  }

  const waitForCheck = async (t: TestApp, id: string, state: 'passed' | 'failed'): Promise<Session> => {
    for (let tries = 0; tries < 200; tries += 1) {
      const session = t.ctx.db.sessions.require(id);
      if (session.check?.state === state) return session;
      await new Promise((resolve) => setTimeout(resolve, 25));
    }
    throw new Error(`The check never reached "${state}"`);
  };

  it('runs when a turn finishes and records the output', async () => {
    const { t, session } = await boot('echo all good');
    t.ctx.db.sessions.update(session.id, { phase: 'completed' });
    const done = await waitForCheck(t, session.id, 'passed');
    expect(done.check).toMatchObject({ command: 'echo all good', state: 'passed', exitCode: 0 });
    expect(done.check?.output).toContain('all good');
    expect(done.check?.finishedAt).toBeGreaterThanOrEqual(done.check?.startedAt ?? 0);
  });

  it('records a failure with the exit code', async () => {
    const { t, session } = await boot('echo boom >&2; exit 3');
    t.ctx.db.sessions.update(session.id, { phase: 'completed' });
    const done = await waitForCheck(t, session.id, 'failed');
    expect(done.check).toMatchObject({ state: 'failed', exitCode: 3 });
    expect(done.check?.output).toContain('boom');
    expect(done.check?.output).toContain('exited with code 3');
  });

  it('does nothing for a project without a check command', async () => {
    const { t, session } = await boot(null);
    t.ctx.db.sessions.update(session.id, { phase: 'completed' });
    await new Promise((resolve) => setTimeout(resolve, 120));
    expect(t.ctx.db.sessions.require(session.id).check).toBeUndefined();
    expect((await t.call('POST', `/api/sessions/${session.id}/check`)).status).toBe(400);
  });

  it('runs on request, and 404s for a session that is gone', async () => {
    const { t, session } = await boot('echo manual');
    const res = await t.call<Session>('POST', `/api/sessions/${session.id}/check`);
    expect(res.status).toBe(200);
    const done = await waitForCheck(t, session.id, 'passed');
    expect(done.check?.output).toContain('manual');
    expect((await t.call('POST', '/api/sessions/ses_nope/check')).status).toBe(404);
  });

  it('does not run after a failed turn', async () => {
    const { t, session } = await boot('echo should not run');
    t.ctx.db.sessions.update(session.id, { phase: 'error' });
    await new Promise((resolve) => setTimeout(resolve, 120));
    expect(t.ctx.db.sessions.require(session.id).check).toBeUndefined();
  });
});
