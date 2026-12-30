import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import type { Automation, Project, ServerEvent, Session, Workspace } from '@pod/protocol';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { GitService, SessionService, TerminalService } from '../src/core/context.ts';
import { projectsModule } from '../src/modules/projects/index.ts';
import { run } from '../src/util/exec.ts';
import { createTempRepo, createTestApp, type TestApp } from './helpers.ts';

interface Harness {
  t: TestApp;
  /** Where worktrees are created in this test. */
  worktreeRoot: string;
  shutdown: ReturnType<typeof vi.fn>;
  closeForWorkspace: ReturnType<typeof vi.fn>;
  refreshSummary: ReturnType<typeof vi.fn>;
  events: ServerEvent[];
}

interface ApiErrorBody {
  error: { code: string; message: string };
}

const tempDirs: string[] = [];
let harness: Harness | null = null;

function tempDir(prefix: string): string {
  const dir = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), prefix)));
  tempDirs.push(dir);
  return dir;
}

async function tempRepo(files?: Record<string, string>): Promise<string> {
  const dir = await createTempRepo(files);
  tempDirs.push(dir);
  return dir;
}

/** The real module on the real HTTP stack, with small fakes for the sibling services. */
async function boot(opts: { fakes?: boolean } = {}): Promise<Harness> {
  const t = await createTestApp([projectsModule]);
  const worktreeRoot = tempDir('pod-worktrees-');
  t.ctx.db.updateSettings({ worktreeRoot });

  // Setup scripts run through a login shell: keep the developer's own profile out of the tests.
  t.ctx.env.SHELL = '/bin/sh';
  t.ctx.env.HOME = tempDir('pod-home-');

  const shutdown = vi.fn(async (_sessionId: string) => {});
  const closeForWorkspace = vi.fn((_workspaceId: string) => {});
  const refreshSummary = vi.fn(async (_workspaceId: string) => {});
  if (opts.fakes !== false) {
    t.ctx.services.sessions = { shutdown } as unknown as SessionService;
    t.ctx.services.terminals = { list: () => [], closeForWorkspace } as TerminalService;
    t.ctx.services.git = { refreshSummary } as unknown as GitService;
  }

  const events: ServerEvent[] = [];
  t.ctx.bus.on((event) => events.push(event));

  harness = { t, worktreeRoot, shutdown, closeForWorkspace, refreshSummary, events };
  return harness;
}

afterEach(async () => {
  await harness?.t.close();
  harness = null;
  for (const dir of tempDirs.splice(0)) fs.rmSync(dir, { recursive: true, force: true });
});

async function sh(cwd: string, args: string[], env?: NodeJS.ProcessEnv): Promise<string> {
  const res = await run('git', args, { cwd, env: env ?? process.env });
  if (res.code !== 0) throw new Error(`git ${args.join(' ')} failed: ${res.stderr}`);
  return res.stdout.trim();
}

async function addProject(h: Harness, dir: string, name?: string): Promise<Project> {
  const res = await h.t.call<Project>('POST', '/api/projects', name ? { path: dir, name } : { path: dir });
  expect(res.status).toBe(200);
  return res.body;
}

async function createWorkspace(h: Harness, projectId: string, body: object = {}): Promise<Workspace> {
  const res = await h.t.call<Workspace>('POST', `/api/projects/${projectId}/workspaces`, body);
  expect(res.status).toBe(200);
  return res.body;
}

function mainOf(h: Harness, projectId: string): Workspace {
  const main = h.t.ctx.db.workspaces.find((w) => w.projectId === projectId && w.kind === 'main');
  if (!main) throw new Error('main workspace missing');
  return main;
}

async function waitFor<T>(read: () => T | undefined | null | false, timeoutMs = 10_000): Promise<T> {
  const deadline = Date.now() + timeoutMs;
  for (;;) {
    const value = read();
    if (value) return value;
    if (Date.now() > deadline) throw new Error('Timed out waiting for a condition');
    await new Promise((resolve) => setTimeout(resolve, 25));
  }
}

function makeSession(projectId: string, workspaceId: string, id: string): Session {
  return {
    id,
    projectId,
    workspaceId,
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
      turns: 0,
      contextFill: null,
    },
    queue: [],
    lastAnswerPreview: null,
    lastError: null,
    transcriptLength: 0,
  };
}

/** A session with one stored transcript item. Resolves once the transcript file is on disk. */
async function seedSession(h: Harness, projectId: string, workspaceId: string, id: string): Promise<string> {
  h.t.ctx.db.sessions.upsert(makeSession(projectId, workspaceId, id));
  h.t.ctx.db.transcripts.append(id, { id: `itm_${id}`, ts: 1, kind: 'user', text: 'hello', attachments: [] });
  const file = path.join(h.t.dataDir, 'transcripts', `${id}.jsonl`);
  await waitFor(() => fs.existsSync(file));
  return file;
}

function makeAutomation(projectId: string, id: string, lastSessionId: string | null = null): Automation {
  return {
    id,
    projectId,
    name: 'Nightly check',
    prompt: 'Run the checks',
    schedule: { type: 'manual' },
    enabled: true,
    useWorktree: false,
    model: null,
    effort: null,
    permissionMode: 'default',
    createdAt: 1,
    lastRunAt: null,
    nextRunAt: null,
    lastSessionId,
    runCount: 0,
  };
}

describe('projects', () => {
  it('keeps one chats project for sessions that belong to no folder', async () => {
    const h = await boot();

    const chats = await h.t.ctx.services.worktrees.ensureChatsProject();
    expect(chats).toMatchObject({ name: 'Chats', path: os.homedir(), isChats: true, isGitRepo: false });
    expect(mainOf(h, chats.id).path).toBe(os.homedir());

    // Asked for twice, created once.
    expect((await h.t.ctx.services.worktrees.ensureChatsProject()).id).toBe(chats.id);
    expect(h.t.ctx.db.projects.filter((p) => p.isChats)).toHaveLength(1);

    // Adding the home folder by hand is still a project of its own.
    const added = await addProject(h, os.homedir());
    expect(added.id).not.toBe(chats.id);
    expect(added.isChats).toBe(false);
  });

  it('adds a git repository with its main workspace', async () => {
    const h = await boot();
    const repo = await tempRepo();

    const project = await addProject(h, repo);

    expect(project).toMatchObject({
      name: path.basename(repo),
      path: repo,
      isGitRepo: true,
      defaultBranch: 'main',
      collapsed: false,
      showAll: false,
      defaultModel: null,
      defaultEffort: null,
      defaultPermissionMode: null,
      isAutomation: false,
      isChats: false,
      setupScript: null,
      copyOnCreate: [],
    });
    expect(project.id).toMatch(/^prj_/);
    expect(project.lastActivityAt).toBe(project.createdAt);

    const main = mainOf(h, project.id);
    expect(main).toMatchObject({
      name: 'main',
      kind: 'main',
      path: repo,
      branch: 'main',
      baseBranch: null,
      archivedAt: null,
      git: null,
      setup: { state: 'none' },
    });
    expect(h.refreshSummary).toHaveBeenCalledWith(main.id);
    expect(h.events.map((e) => e.type)).toEqual(expect.arrayContaining(['project.upsert', 'workspace.upsert']));
  });

  it('resolves symlinks and returns the existing project when the same folder is added twice', async () => {
    const h = await boot();
    const repo = await tempRepo();
    const link = path.join(tempDir('pod-links-'), 'alias');
    fs.symlinkSync(repo, link);

    const first = await addProject(h, link, 'Custom name');
    const second = await addProject(h, `${repo}/`);

    expect(first.path).toBe(repo);
    expect(first.name).toBe('Custom name');
    expect(second.id).toBe(first.id);
    expect(second.name).toBe('Custom name');
    expect(h.t.ctx.db.projects.all()).toHaveLength(1);
    expect(h.t.ctx.db.workspaces.all()).toHaveLength(1);
  });

  it('accepts a plain folder and a subfolder of a repository as non-git projects', async () => {
    const h = await boot();
    const plain = tempDir('pod-plain-');
    const repo = await tempRepo({ 'packages/app/index.js': 'export {};\n' });

    const folder = await addProject(h, plain);
    const sub = await addProject(h, path.join(repo, 'packages/app'));

    expect(folder).toMatchObject({ isGitRepo: false, defaultBranch: null });
    expect(sub).toMatchObject({ isGitRepo: false, defaultBranch: null, name: 'app' });
    expect(mainOf(h, folder.id)).toMatchObject({ path: plain, branch: null });

    const branches = await h.t.call('GET', `/api/projects/${folder.id}/branches`);
    expect(branches.body).toEqual({ current: null, branches: [] });

    const refused = await h.t.call<ApiErrorBody>('POST', `/api/projects/${folder.id}/workspaces`, {});
    expect(refused.status).toBe(409);
    expect(refused.body.error.code).toBe('not_a_git_repo');
  });

  it('rejects paths that are missing, relative or not a folder', async () => {
    const h = await boot();
    const repo = await tempRepo();

    const missing = await h.t.call<ApiErrorBody>('POST', '/api/projects', { path: path.join(repo, 'nope') });
    const relative = await h.t.call<ApiErrorBody>('POST', '/api/projects', { path: 'some/folder' });
    const file = await h.t.call<ApiErrorBody>('POST', '/api/projects', { path: path.join(repo, 'README.md') });
    const empty = await h.t.call<ApiErrorBody>('POST', '/api/projects', {});

    expect([missing.status, relative.status, file.status, empty.status]).toEqual([400, 400, 400, 400]);
    expect(missing.body.error.code).toBe('path_not_found');
    expect(relative.body.error.code).toBe('invalid_path');
    expect(file.body.error.code).toBe('not_a_directory');
    expect(h.t.ctx.db.projects.all()).toHaveLength(0);
  });

  it('updates the editable fields and validates them', async () => {
    const h = await boot();
    const project = await addProject(h, await tempRepo());
    const url = `/api/projects/${project.id}`;

    const ok = await h.t.call<Project>('PATCH', url, {
      name: '  Renamed  ',
      collapsed: true,
      showAll: true,
      defaultModel: 'opus',
      defaultEffort: 'high',
      defaultPermissionMode: 'acceptEdits',
      setupScript: '  npm install  ',
      checkCommand: '  npm test  ',
      copyOnCreate: ['.env', './config/local/', '.env'],
    });
    expect(ok.status).toBe(200);
    expect(ok.body).toMatchObject({
      name: 'Renamed',
      collapsed: true,
      showAll: true,
      defaultModel: 'opus',
      defaultEffort: 'high',
      defaultPermissionMode: 'acceptEdits',
      setupScript: 'npm install',
      checkCommand: 'npm test',
      copyOnCreate: ['.env', 'config/local'],
    });

    const cleared = await h.t.call<Project>('PATCH', url, {
      setupScript: '   ',
      checkCommand: '  ',
      defaultModel: null,
    });
    expect(cleared.body).toMatchObject({ setupScript: null, checkCommand: null, defaultModel: null, name: 'Renamed' });

    // Saved prompts: a new one gets an id, an existing one keeps the one it has.
    const saved = await h.t.call<Project>('PATCH', url, {
      promptTemplates: [{ name: '  Review  ', text: '  Review the diff  ' }],
    });
    const first = saved.body.promptTemplates?.[0];
    expect(first).toMatchObject({ name: 'Review', text: 'Review the diff' });
    expect(first?.id).toMatch(/^tpl_/);
    const again = await h.t.call<Project>('PATCH', url, {
      promptTemplates: [{ id: first?.id, name: 'Review', text: 'Review the diff again' }],
    });
    expect(again.body.promptTemplates).toEqual([{ id: first?.id, name: 'Review', text: 'Review the diff again' }]);
    expect((await h.t.call('PATCH', url, { promptTemplates: [{ name: '', text: 'x' }] })).status).toBe(400);

    for (const bad of [
      { copyOnCreate: ['../secrets'] },
      { copyOnCreate: ['config/../../secrets'] },
      { copyOnCreate: ['/etc/hosts'] },
      { copyOnCreate: ['.git/config'] },
      { defaultEffort: 'extreme' },
      { defaultPermissionMode: 'yolo' },
      { name: '' },
      { path: '/somewhere/else' },
      { isAutomation: true },
    ]) {
      const res = await h.t.call<ApiErrorBody>('PATCH', url, bad);
      expect(res.status, JSON.stringify(bad)).toBe(400);
    }
    expect(h.t.ctx.db.projects.require(project.id).copyOnCreate).toEqual(['.env', 'config/local']);

    const unknown = await h.t.call('PATCH', '/api/projects/prj_missing', { name: 'x' });
    expect(unknown.status).toBe(404);
  });

  it('lists local branches first, then remote branches without a local copy', async () => {
    const h = await boot();
    const upstream = await tempRepo();
    await sh(upstream, ['branch', 'remote-only']);
    await sh(upstream, ['branch', 'shared']);

    const clone = path.join(tempDir('pod-clone-'), 'clone');
    await sh(path.dirname(clone), ['clone', upstream, clone]);
    await sh(clone, ['config', 'user.email', 'test@example.com']);
    await sh(clone, ['config', 'user.name', 'Pod Test']);
    await sh(clone, ['config', 'commit.gpgsign', 'false']);
    await sh(clone, ['branch', 'shared', 'origin/shared']);
    await sh(clone, ['checkout', '-b', 'local-only']);
    fs.writeFileSync(path.join(clone, 'new.txt'), 'new\n');
    await sh(clone, ['add', '-A']);
    const tomorrow = new Date(Date.now() + 86_400_000).toISOString();
    await sh(clone, ['commit', '-m', 'newer work'], { ...process.env, GIT_COMMITTER_DATE: tomorrow });

    const project = await addProject(h, clone);
    // origin/HEAD wins over the branch that happens to be checked out.
    expect(project.defaultBranch).toBe('main');

    const res = await h.t.call<{ current: string; branches: string[] }>('GET', `/api/projects/${project.id}/branches`);
    expect(res.status).toBe(200);
    expect(res.body.current).toBe('local-only');
    expect(res.body.branches[0]).toBe('local-only');
    expect([...res.body.branches.slice(0, 3)].sort()).toEqual(['local-only', 'main', 'shared']);
    expect(res.body.branches.slice(3)).toEqual(['origin/remote-only']);
  });

  it('forgets a project without touching anything on disk', async () => {
    const h = await boot();
    const repo = await tempRepo();
    const project = await addProject(h, repo);
    const other = await addProject(h, await tempRepo());
    const workspace = await createWorkspace(h, project.id, { name: 'keep-me' });
    const main = mainOf(h, project.id);

    const transcriptA = await seedSession(h, project.id, main.id, 'ses_a');
    const transcriptB = await seedSession(h, project.id, workspace.id, 'ses_b');
    const transcriptOther = await seedSession(h, other.id, mainOf(h, other.id).id, 'ses_other');
    h.t.ctx.db.automations.upsert(makeAutomation(project.id, 'aut_a', 'ses_a'));
    h.t.ctx.db.automations.upsert(makeAutomation(other.id, 'aut_other'));

    const res = await h.t.call('DELETE', `/api/projects/${project.id}`);
    expect(res.status).toBe(200);
    expect(res.body).toEqual({ ok: true });

    expect(h.shutdown.mock.calls.map((c) => c[0]).sort()).toEqual(['ses_a', 'ses_b']);
    expect(h.closeForWorkspace.mock.calls.map((c) => c[0]).sort()).toEqual([main.id, workspace.id].sort());

    const db = h.t.ctx.db;
    expect(db.projects.all().map((p) => p.id)).toEqual([other.id]);
    expect(db.workspaces.filter((w) => w.projectId === project.id)).toEqual([]);
    expect(db.sessions.all().map((s) => s.id)).toEqual(['ses_other']);
    expect(db.automations.all().map((a) => a.id)).toEqual(['aut_other']);
    expect(fs.existsSync(transcriptA)).toBe(false);
    expect(fs.existsSync(transcriptB)).toBe(false);
    expect(fs.existsSync(transcriptOther)).toBe(true);
    expect(h.events.map((e) => e.type)).toEqual(expect.arrayContaining(['project.remove', 'workspace.remove']));

    // The repository, the worktree and its branch are all still there.
    expect(fs.existsSync(path.join(repo, 'README.md'))).toBe(true);
    expect(fs.existsSync(path.join(workspace.path, 'README.md'))).toBe(true);
    expect(await sh(repo, ['worktree', 'list'])).toContain(workspace.path);
    expect(await sh(repo, ['branch', '--list', 'pod/keep-me'])).toContain('pod/keep-me');

    const again = await h.t.call('DELETE', `/api/projects/${project.id}`);
    expect(again.status).toBe(404);
  });
});

describe('worktrees', () => {
  it('creates a worktree on a new branch cut from the default branch', async () => {
    const h = await boot();
    const repo = await tempRepo();
    const project = await addProject(h, repo, 'My App');

    const workspace = await createWorkspace(h, project.id, { name: 'Feature One!' });

    expect(workspace).toMatchObject({
      projectId: project.id,
      name: 'feature-one',
      kind: 'worktree',
      path: path.join(h.worktreeRoot, 'my-app', 'feature-one'),
      branch: 'pod/feature-one',
      baseBranch: 'main',
      archivedAt: null,
      git: null,
      setup: { state: 'none' },
    });
    expect(workspace.id).toMatch(/^wsp_/);
    expect(fs.existsSync(path.join(workspace.path, 'README.md'))).toBe(true);
    expect(await sh(workspace.path, ['branch', '--show-current'])).toBe('pod/feature-one');
    expect(await sh(workspace.path, ['rev-parse', 'HEAD'])).toBe(await sh(repo, ['rev-parse', 'main']));
    expect(h.t.ctx.db.workspaces.get(workspace.id)).toEqual(workspace);
    expect(h.refreshSummary).toHaveBeenCalledWith(workspace.id);
  });

  it('generates a two-word name and honors the branch prefix and base branch', async () => {
    const h = await boot();
    const repo = await tempRepo();
    await sh(repo, ['checkout', '-b', 'develop']);
    fs.writeFileSync(path.join(repo, 'develop.txt'), 'develop\n');
    await sh(repo, ['add', '-A']);
    await sh(repo, ['commit', '-m', 'develop work']);
    await sh(repo, ['checkout', 'main']);
    const project = await addProject(h, repo);
    h.t.ctx.db.updateSettings({ branchPrefix: 'agent/' });

    const workspace = await createWorkspace(h, project.id, { baseBranch: 'develop' });

    expect(workspace.name).toMatch(/^[a-z]+-[a-z]+$/);
    expect(workspace.branch).toBe(`agent/${workspace.name}`);
    expect(workspace.baseBranch).toBe('develop');
    expect(path.basename(workspace.path)).toBe(workspace.name);
    expect(fs.existsSync(path.join(workspace.path, 'develop.txt'))).toBe(true);
  });

  it('checks out an existing branch without creating a new one', async () => {
    const h = await boot();
    const repo = await tempRepo();
    await sh(repo, ['branch', 'existing']);
    const project = await addProject(h, repo);

    const workspace = await createWorkspace(h, project.id, { existingBranch: 'existing', name: 'review' });

    expect(workspace).toMatchObject({ name: 'review', branch: 'existing', baseBranch: 'main' });
    expect(await sh(workspace.path, ['branch', '--show-current'])).toBe('existing');
    expect(await sh(repo, ['branch', '--list', 'pod/*'])).toBe('');
  });

  it('turns a remote-only branch into a local tracking branch', async () => {
    const h = await boot();
    const upstream = await tempRepo();
    await sh(upstream, ['branch', 'remote-only']);
    const clone = path.join(tempDir('pod-clone-'), 'clone');
    await sh(path.dirname(clone), ['clone', upstream, clone]);
    const project = await addProject(h, clone);

    const workspace = await createWorkspace(h, project.id, { existingBranch: 'origin/remote-only' });

    expect(workspace.branch).toBe('remote-only');
    expect(await sh(workspace.path, ['branch', '--show-current'])).toBe('remote-only');
    expect(await sh(workspace.path, ['rev-parse', '--abbrev-ref', 'remote-only@{upstream}'])).toBe('origin/remote-only');
  });

  it('makes colliding names unique inside the project', async () => {
    const h = await boot();
    const repo = await tempRepo();
    const project = await addProject(h, repo);
    // A leftover branch from earlier work also counts as taken.
    await sh(repo, ['branch', 'pod/dup-3']);

    const first = await createWorkspace(h, project.id, { name: 'dup' });
    const second = await createWorkspace(h, project.id, { name: 'dup' });
    const [third, fourth] = await Promise.all([
      createWorkspace(h, project.id, { name: 'dup' }),
      createWorkspace(h, project.id, { name: 'main' }),
    ]);

    expect([first.name, second.name, third.name, fourth.name]).toEqual(['dup', 'dup-2', 'dup-4', 'main-2']);
    expect([first.branch, second.branch, third.branch]).toEqual(['pod/dup', 'pod/dup-2', 'pod/dup-4']);
    expect(new Set([first.path, second.path, third.path, fourth.path]).size).toBe(4);
  });

  it('reports git failures as a conflict with the message from git', async () => {
    const h = await boot();
    const repo = await tempRepo();
    const project = await addProject(h, repo);
    const url = `/api/projects/${project.id}/workspaces`;

    // "main" is checked out in the main workspace, so git refuses a second checkout.
    const busy = await h.t.call<ApiErrorBody>('POST', url, { existingBranch: 'main' });
    expect(busy.status).toBe(409);
    expect(busy.body.error.code).toBe('git_failed');
    expect(busy.body.error.message).toMatch(/main/);

    const noBase = await h.t.call<ApiErrorBody>('POST', url, { baseBranch: 'does-not-exist' });
    expect(noBase.status).toBe(409);
    expect(noBase.body.error.message).toMatch(/does-not-exist/);

    const option = await h.t.call<ApiErrorBody>('POST', url, { baseBranch: '--detach' });
    expect(option.status).toBe(400);

    const unknown = await h.t.call('POST', '/api/projects/prj_missing/workspaces', {});
    expect(unknown.status).toBe(404);

    expect(h.t.ctx.db.workspaces.filter((w) => w.kind === 'worktree')).toEqual([]);
    expect(fs.readdirSync(path.join(h.worktreeRoot, path.basename(repo).toLowerCase()))).toEqual([]);
  });

  it('copies the copy-on-create entries from the main checkout', async () => {
    const h = await boot();
    const repo = await tempRepo({ 'README.md': '# committed\n' });
    const outside = tempDir('pod-outside-');
    fs.writeFileSync(path.join(outside, 'secret.txt'), 'outside\n');

    fs.writeFileSync(path.join(repo, '.env'), 'TOKEN=local\n');
    fs.mkdirSync(path.join(repo, 'config/local'), { recursive: true });
    fs.writeFileSync(path.join(repo, 'config/local/settings.json'), '{"a":1}\n');
    fs.writeFileSync(path.join(repo, 'README.md'), '# edited locally\n');
    fs.symlinkSync(path.join(outside, 'secret.txt'), path.join(repo, 'escape.txt'));

    const project = await addProject(h, repo);
    const patched = await h.t.call('PATCH', `/api/projects/${project.id}`, {
      copyOnCreate: ['.env', 'config/local', 'missing.txt', 'README.md', 'escape.txt'],
    });
    expect(patched.status).toBe(200);

    const workspace = await createWorkspace(h, project.id, { name: 'copy' });

    expect(fs.readFileSync(path.join(workspace.path, '.env'), 'utf8')).toBe('TOKEN=local\n');
    expect(fs.readFileSync(path.join(workspace.path, 'config/local/settings.json'), 'utf8')).toBe('{"a":1}\n');
    expect(fs.existsSync(path.join(workspace.path, 'missing.txt'))).toBe(false);
    // A tracked file keeps its committed content: local edits do not leak into the worktree.
    expect(fs.readFileSync(path.join(workspace.path, 'README.md'), 'utf8')).toBe('# committed\n');
    // A link that leaves the checkout is refused.
    expect(fs.existsSync(path.join(workspace.path, 'escape.txt'))).toBe(false);
    expect(h.events.find((e) => e.type === 'toast')).toMatchObject({ level: 'warn' });
  });

  it('runs the setup script in the background and records success', async () => {
    const h = await boot();
    const project = await addProject(h, await tempRepo());
    await h.t.call('PATCH', `/api/projects/${project.id}`, {
      setupScript: 'sleep 0.4; echo "hello from $POD_WORKSPACE_NAME"; pwd > setup-ran.txt',
    });

    const workspace = await createWorkspace(h, project.id, { name: 'with-setup' });
    // The call came back while the script was still sleeping.
    expect(workspace.setup).toEqual({ state: 'running' });
    expect(fs.existsSync(path.join(workspace.path, 'setup-ran.txt'))).toBe(false);

    const done = await waitFor(() => {
      const current = h.t.ctx.db.workspaces.get(workspace.id);
      return current && current.setup.state !== 'running' ? current : null;
    });
    expect(done.setup.state).toBe('done');
    expect(done.setup.log).toContain('hello from with-setup');
    expect(fs.readFileSync(path.join(workspace.path, 'setup-ran.txt'), 'utf8').trim()).toBe(workspace.path);
  });

  it('records a failing setup script with the end of its output', async () => {
    const h = await boot();
    const project = await addProject(h, await tempRepo());
    await h.t.call('PATCH', `/api/projects/${project.id}`, {
      setupScript: 'i=0; while [ $i -lt 2000 ]; do echo "line $i"; i=$((i+1)); done; echo boom >&2; exit 3',
    });

    const workspace = await createWorkspace(h, project.id);
    const done = await waitFor(() => {
      const current = h.t.ctx.db.workspaces.get(workspace.id);
      return current && current.setup.state !== 'running' ? current : null;
    });

    expect(done.setup.state).toBe('failed');
    expect(done.setup.log).toContain('boom');
    expect(done.setup.log).toContain('exited with code 3');
    expect(done.setup.log).not.toContain('line 0\n');
    expect(done.setup.log?.length).toBeLessThanOrEqual(4000);
    // A failed setup does not undo the worktree.
    expect(fs.existsSync(path.join(workspace.path, 'README.md'))).toBe(true);
  });

  it('drops the result of a setup script that outlives the daemon', async () => {
    const h = await boot();
    const project = await addProject(h, await tempRepo());
    await h.t.call('PATCH', `/api/projects/${project.id}`, { setupScript: 'sleep 1; echo late' });
    const workspace = await createWorkspace(h, project.id, { name: 'late' });
    expect(workspace.setup.state).toBe('running');

    const { dataDir, ctx } = h.t;
    await h.t.close();
    harness = null;
    await new Promise((resolve) => setTimeout(resolve, 1600));

    // Nothing was written after shutdown: the record still says running for the next start to fix.
    expect(ctx.db.workspaces.require(workspace.id).setup).toEqual({ state: 'running' });
    expect(fs.existsSync(dataDir)).toBe(false);
  });

  it('refuses to remove a dirty worktree, then removes it when forced', async () => {
    const h = await boot();
    const repo = await tempRepo();
    const project = await addProject(h, repo);
    const workspace = await createWorkspace(h, project.id, { name: 'dirty' });
    const transcript = await seedSession(h, project.id, workspace.id, 'ses_dirty');
    await seedSession(h, project.id, mainOf(h, project.id).id, 'ses_main');
    h.t.ctx.db.automations.upsert(makeAutomation(project.id, 'aut_a', 'ses_dirty'));
    fs.writeFileSync(path.join(workspace.path, 'scratch.txt'), 'not committed\n');
    const url = `/api/workspaces/${workspace.id}`;

    const refused = await h.t.call<ApiErrorBody>('DELETE', url);
    expect(refused.status).toBe(409);
    expect(refused.body.error.code).toBe('worktree_dirty');
    expect(fs.existsSync(path.join(workspace.path, 'scratch.txt'))).toBe(true);
    expect(h.t.ctx.db.workspaces.get(workspace.id)).toBeDefined();
    // Nothing was stopped for a removal that did not happen.
    expect(h.shutdown).not.toHaveBeenCalled();
    expect(h.closeForWorkspace).not.toHaveBeenCalled();

    const forced = await h.t.call('DELETE', url, { force: true, deleteBranch: true });
    expect(forced.status).toBe(200);
    expect(forced.body).toEqual({ ok: true });

    expect(fs.existsSync(workspace.path)).toBe(false);
    expect(h.t.ctx.db.workspaces.get(workspace.id)).toBeUndefined();
    expect(h.shutdown.mock.calls.map((c) => c[0])).toEqual(['ses_dirty']);
    expect(h.closeForWorkspace.mock.calls.map((c) => c[0])).toEqual([workspace.id]);
    expect(h.t.ctx.db.sessions.all().map((s) => s.id)).toEqual(['ses_main']);
    expect(fs.existsSync(transcript)).toBe(false);
    expect(h.t.ctx.db.automations.require('aut_a').lastSessionId).toBeNull();
    expect(await sh(repo, ['branch', '--list', 'pod/dirty'])).toBe('');
    expect(await sh(repo, ['worktree', 'list'])).not.toContain(workspace.path);
    expect(h.events).toContainEqual({ type: 'workspace.remove', id: workspace.id });

    const gone = await h.t.call('DELETE', url);
    expect(gone.status).toBe(404);
  });

  it('removes a clean worktree and keeps an unmerged branch unless forced', async () => {
    const h = await boot();
    const repo = await tempRepo();
    const project = await addProject(h, repo);

    const merged = await createWorkspace(h, project.id, { name: 'merged' });
    const keptBranch = await createWorkspace(h, project.id, { name: 'kept' });
    const unmerged = await createWorkspace(h, project.id, { name: 'unmerged' });
    fs.writeFileSync(path.join(unmerged.path, 'work.txt'), 'work\n');
    await sh(unmerged.path, ['add', '-A']);
    await sh(unmerged.path, ['commit', '-m', 'unmerged work']);

    expect((await h.t.call('DELETE', `/api/workspaces/${merged.id}`, { deleteBranch: true })).status).toBe(200);
    expect((await h.t.call('DELETE', `/api/workspaces/${keptBranch.id}`)).status).toBe(200);
    expect((await h.t.call('DELETE', `/api/workspaces/${unmerged.id}`, { deleteBranch: true })).status).toBe(200);

    for (const workspace of [merged, keptBranch, unmerged]) expect(fs.existsSync(workspace.path)).toBe(false);
    const branches = await sh(repo, ['branch', '--list', 'pod/*']);
    expect(branches).not.toContain('pod/merged');
    expect(branches).toContain('pod/kept');
    // Safe delete refused: the commits are not anywhere else, and the user is told.
    expect(branches).toContain('pod/unmerged');
    const toast = h.events.find((e) => e.type === 'toast');
    expect(toast).toMatchObject({ level: 'warn' });
    expect(JSON.stringify(toast)).toContain('pod/unmerged');
  });

  it('protects the main workspace', async () => {
    const h = await boot();
    const repo = await tempRepo();
    const project = await addProject(h, repo);
    const main = mainOf(h, project.id);

    const res = await h.t.call<ApiErrorBody>('DELETE', `/api/workspaces/${main.id}`, { force: true });

    expect(res.status).toBe(409);
    expect(res.body.error.code).toBe('main_workspace');
    expect(h.t.ctx.db.workspaces.get(main.id)).toBeDefined();
    expect(fs.existsSync(path.join(repo, 'README.md'))).toBe(true);
    expect(h.shutdown).not.toHaveBeenCalled();
  });

  it('exposes the worktree service to other modules', async () => {
    const h = await boot();
    const project = await addProject(h, await tempRepo());
    const { worktrees } = h.t.ctx.services;
    const main = mainOf(h, project.id);

    // A lost main record is recreated once, even when several callers ask at the same time.
    h.t.ctx.db.workspaces.remove(main.id);
    const [a, b] = await Promise.all([
      worktrees.ensureMainWorkspace(project.id),
      worktrees.ensureMainWorkspace(project.id),
    ]);
    expect(a.id).toBe(b.id);
    expect(a).toMatchObject({ kind: 'main', branch: 'main' });
    expect(h.t.ctx.db.workspaces.filter((w) => w.kind === 'main')).toHaveLength(1);

    const workspace = await worktrees.createWorkspace(project.id, {});
    expect(fs.existsSync(workspace.path)).toBe(true);
    await worktrees.removeWorkspace(workspace.id);
    expect(fs.existsSync(workspace.path)).toBe(false);
    await expect(worktrees.ensureMainWorkspace('prj_missing')).rejects.toMatchObject({ status: 404 });
  });

  it('works while the sibling modules are still placeholders', async () => {
    const h = await boot({ fakes: false });
    const repo = await tempRepo();
    const project = await addProject(h, repo);
    const workspace = await createWorkspace(h, project.id, { name: 'solo' });
    await seedSession(h, project.id, workspace.id, 'ses_solo');

    const removed = await h.t.call('DELETE', `/api/workspaces/${workspace.id}`);
    expect(removed.status).toBe(200);
    expect(fs.existsSync(workspace.path)).toBe(false);
    expect(h.t.ctx.db.sessions.all()).toEqual([]);

    const deleted = await h.t.call('DELETE', `/api/projects/${project.id}`);
    expect(deleted.status).toBe(200);
    expect(fs.existsSync(repo)).toBe(true);
  });
});

describe('reconcile on start', () => {
  it('archives a worktree whose folder vanished and keeps the record', async () => {
    const h = await boot();
    const repo = await tempRepo();
    const project = await addProject(h, repo);
    const vanished = await createWorkspace(h, project.id, { name: 'vanished' });
    const alive = await createWorkspace(h, project.id, { name: 'alive' });
    fs.rmSync(vanished.path, { recursive: true, force: true });
    h.refreshSummary.mockClear();

    await projectsModule.start?.(h.t.ctx);

    const record = h.t.ctx.db.workspaces.require(vanished.id);
    expect(record.archivedAt).toEqual(expect.any(Number));
    expect(h.t.ctx.db.workspaces.require(alive.id).archivedAt).toBeNull();
    expect(mainOf(h, project.id).archivedAt).toBeNull();
    await waitFor(() => h.refreshSummary.mock.calls.length >= 2);
    const refreshed = h.refreshSummary.mock.calls.map((c) => c[0]);
    expect(refreshed).toEqual(expect.arrayContaining([alive.id, mainOf(h, project.id).id]));
    expect(refreshed).not.toContain(vanished.id);

    // The name can be used again, and the archived record can still be removed.
    const reused = await createWorkspace(h, project.id, { name: 'vanished' });
    expect(reused.name).toBe('vanished-2');
    expect((await h.t.call('DELETE', `/api/workspaces/${vanished.id}`)).status).toBe(200);
    expect(h.t.ctx.db.workspaces.get(vanished.id)).toBeUndefined();
  });

  it('restores main workspaces and refreshes what git reports', async () => {
    const h = await boot();
    const repo = await tempRepo();
    const plain = tempDir('pod-plain-');
    const project = await addProject(h, repo);
    const folder = await addProject(h, plain);
    const former = await addProject(h, await tempRepo());
    const workspace = await createWorkspace(h, project.id, { name: 'stuck' });

    // What a restart can find: a lost main record, a switched branch, a folder that
    // became a repository, one that stopped being one, and a setup script that died
    // with the old process.
    h.t.ctx.db.workspaces.remove(mainOf(h, project.id).id);
    await sh(repo, ['checkout', '-b', 'release']);
    await sh(plain, ['init', '-b', 'trunk']);
    fs.rmSync(path.join(former.path, '.git'), { recursive: true, force: true });
    h.t.ctx.db.workspaces.update(workspace.id, { setup: { state: 'running' } });

    await projectsModule.start?.(h.t.ctx);

    expect(mainOf(h, project.id)).toMatchObject({ branch: 'release', path: repo });
    expect(h.t.ctx.db.projects.require(folder.id)).toMatchObject({ isGitRepo: true, defaultBranch: 'trunk' });
    expect(mainOf(h, folder.id).branch).toBe('trunk');
    expect(h.t.ctx.db.projects.require(former.id)).toMatchObject({ isGitRepo: false, defaultBranch: null });
    expect(mainOf(h, former.id).branch).toBeNull();
    const stuck = h.t.ctx.db.workspaces.require(workspace.id);
    expect(stuck.setup.state).toBe('failed');
    expect(stuck.setup.log).toMatch(/restarted/);
    expect(stuck.archivedAt).toBeNull();
  });
});
