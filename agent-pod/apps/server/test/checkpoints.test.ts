import fs from 'node:fs';
import path from 'node:path';
import type { Checkpoint, Project, RestoreCheckpointResult, Session, Workspace } from '@pod/protocol';
import { afterEach, describe, expect, it } from 'vitest';
import { createCheckpointsModule, turnLabel, turnStarting } from '../src/modules/checkpoints/index.ts';
import { createGitModule } from '../src/modules/git/index.ts';
import { createTempRepo, createTestApp, type TestApp } from './helpers.ts';

let app: TestApp | null = null;
const tempDirs: string[] = [];

afterEach(async () => {
  await app?.close();
  app = null;
  for (const dir of tempDirs.splice(0)) fs.rmSync(dir, { recursive: true, force: true });
});

const write = (dir: string, name: string, content: string) => {
  fs.mkdirSync(path.dirname(path.join(dir, name)), { recursive: true });
  fs.writeFileSync(path.join(dir, name), content);
};
const read = (dir: string, name: string) => fs.readFileSync(path.join(dir, name), 'utf8');
const exists = (dir: string, name: string) => fs.existsSync(path.join(dir, name));

interface Fixture {
  t: TestApp;
  dir: string;
  session: Session;
}

async function boot(): Promise<Fixture> {
  const dir = await createTempRepo({ 'README.md': '# test\n', 'src/a.ts': 'const a = 1;\n' });
  tempDirs.push(dir);
  const t = await createTestApp([createGitModule({ gh: 'pod-no-gh', liveIntervalMs: null }), createCheckpointsModule()]);
  app = t;
  const project: Project = {
    id: 'prj_1',
    name: 'app',
    path: dir,
    isGitRepo: true,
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
  const workspace: Workspace = {
    id: 'wsp_1',
    projectId: project.id,
    name: 'main',
    kind: 'main',
    path: dir,
    branch: 'main',
    baseBranch: null,
    createdAt: 1,
    archivedAt: null,
    git: null,
    setup: { state: 'none' },
  };
  const session: Session = {
    id: 'ses_1',
    projectId: project.id,
    workspaceId: workspace.id,
    title: 'Test session',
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
    createdAt: 1,
    updatedAt: 1,
    completedAt: null,
    usage: {
      inputTokens: 0,
      outputTokens: 0,
      cacheReadTokens: 0,
      cacheCreationTokens: 0,
      costUsd: 0,
      turns: 2,
      contextFill: null,
    },
    queue: [],
    lastAnswerPreview: null,
    lastError: null,
    transcriptLength: 0,
  };
  t.ctx.db.projects.upsert(project);
  t.ctx.db.workspaces.upsert(workspace);
  t.ctx.db.sessions.upsert(session);
  return { t, dir, session };
}

const take = (t: TestApp, sessionId: string, label?: string) =>
  t.call<Checkpoint | null>('POST', `/api/sessions/${sessionId}/checkpoints`, label ? { label } : {});

describe('when a checkpoint is taken', () => {
  it('is taken as a turn starts, never twice for the same one', () => {
    expect(turnStarting('idle', 'running')).toBe(true);
    expect(turnStarting(undefined, 'running')).toBe(true);
    expect(turnStarting('running', 'running')).toBe(false);
    expect(turnStarting('running', 'completed')).toBe(false);
    expect(turnLabel(2)).toBe('Before turn 3');
  });
});

describe('checkpoints of a session', () => {
  it('keeps nothing while the tree is clean', async () => {
    const { t, session } = await boot();
    expect((await take(t, session.id)).body).toBeNull();
    expect((await t.call<Checkpoint[]>('GET', `/api/sessions/${session.id}/checkpoints`)).body).toEqual([]);
  });

  it('stores the changed files and puts them back', async () => {
    const { t, dir, session } = await boot();
    write(dir, 'src/a.ts', 'const a = 2;\n');
    write(dir, 'new.txt', 'fresh\n');
    fs.rmSync(path.join(dir, 'README.md'));

    const taken = (await take(t, session.id, 'Before the fix')).body;
    expect(taken).toMatchObject({ label: 'Before the fix', sessionId: session.id, restoredAt: null });
    expect(taken?.fileCount).toBe(3);

    // The agent works on: one file edited again, one more created, the edited one kept.
    write(dir, 'src/a.ts', 'const a = 3;\n');
    write(dir, 'extra.txt', 'junk\n');
    write(dir, 'README.md', '# back by accident\n');

    const result = (await t.call<RestoreCheckpointResult>('POST', `/api/checkpoints/${taken?.id}/restore`)).body;
    expect(read(dir, 'src/a.ts')).toBe('const a = 2;\n');
    expect(read(dir, 'new.txt')).toBe('fresh\n');
    // It was deleted when the checkpoint was taken, so it is deleted again.
    expect(exists(dir, 'README.md')).toBe(false);
    // A file the agent created afterwards is gone.
    expect(exists(dir, 'extra.txt')).toBe(false);
    expect(result.restored).toBe(2);
    expect(result.removed).toBeGreaterThanOrEqual(2);
    expect(result.headMoved).toBe(false);
    expect(result.checkpoint.restoredAt).not.toBeNull();
  });

  it('puts a file the agent changed after the checkpoint back to the last commit', async () => {
    const { t, dir, session } = await boot();
    write(dir, 'new.txt', 'only this\n');
    const taken = (await take(t, session.id)).body;
    expect(taken?.fileCount).toBe(1);

    // A tracked file the checkpoint knows nothing about: it was clean then.
    write(dir, 'src/a.ts', 'const a = 99;\n');
    const result = (await t.call<RestoreCheckpointResult>('POST', `/api/checkpoints/${taken?.id}/restore`)).body;
    expect(read(dir, 'src/a.ts')).toBe('const a = 1;\n');
    expect(result.reverted).toBe(1);
  });

  it('lists newest first, removes one, and 404s for an id it does not know', async () => {
    const { t, dir, session } = await boot();
    write(dir, 'one.txt', '1\n');
    const first = (await take(t, session.id, 'First')).body;
    write(dir, 'two.txt', '2\n');
    const second = (await take(t, session.id, 'Second')).body;

    const list = (await t.call<Checkpoint[]>('GET', `/api/sessions/${session.id}/checkpoints`)).body;
    expect(list.map((one) => one.label)).toEqual(['Second', 'First']);
    expect(list[0]?.id).toBe(second?.id);

    expect((await t.call('DELETE', `/api/checkpoints/${first?.id}`)).status).toBe(200);
    expect((await t.call<Checkpoint[]>('GET', `/api/sessions/${session.id}/checkpoints`)).body).toHaveLength(1);
    expect((await t.call('POST', '/api/checkpoints/cpt_nope/restore')).status).toBe(404);
    expect((await t.call('GET', '/api/sessions/ses_nope/checkpoints')).status).toBe(404);
  });

  it('takes one by itself when a turn starts', async () => {
    const { t, dir, session } = await boot();
    write(dir, 'src/a.ts', 'const a = 7;\n');
    t.ctx.db.sessions.update(session.id, { phase: 'running' });
    for (let tries = 0; tries < 100; tries += 1) {
      const list = (await t.call<Checkpoint[]>('GET', `/api/sessions/${session.id}/checkpoints`)).body;
      if (list.length > 0) {
        expect(list[0]?.label).toBe('Before turn 3');
        return;
      }
      await new Promise((resolve) => setTimeout(resolve, 25));
    }
    throw new Error('No checkpoint was taken for the turn');
  });
});
