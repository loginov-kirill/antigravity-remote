import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type {
  ApiError,
  CommitInfo,
  FileChange,
  FileDiff,
  GitStatus,
  Project,
  ServerEvent,
  Session,
  Workspace,
} from '@pod/protocol';
import type { SessionService } from '../src/core/context.ts';
import { createGitModule, type GitOptions } from '../src/modules/git/index.ts';
import type { GitManager } from '../src/modules/git/service.ts';
import { run } from '../src/util/exec.ts';
import { createTempRepo, createTestApp, type TestApp } from './helpers.ts';

// Keep the developer's own git configuration (hooks, signing, aliases) out of
// these repositories. Each test file runs in its own worker, so this stays local.
process.env.GIT_CONFIG_GLOBAL = os.devNull;
process.env.GIT_CONFIG_NOSYSTEM = '1';
process.env.GIT_AUTHOR_NAME = 'Pod Test';
process.env.GIT_AUTHOR_EMAIL = 'test@example.com';
process.env.GIT_COMMITTER_NAME = 'Pod Test';
process.env.GIT_COMMITTER_EMAIL = 'test@example.com';

vi.setConfig({ testTimeout: 30_000 });

/** A path where no program lives, so the module behaves as if gh were not installed. */
const NO_GH = path.join(os.tmpdir(), 'pod-test-no-such-gh');

let app: TestApp | null = null;
const tempDirs: string[] = [];
let counter = 0;

afterEach(async () => {
  await app?.close();
  app = null;
  for (const dir of tempDirs.splice(0)) fs.rmSync(dir, { recursive: true, force: true });
});

function tempDir(prefix = 'pod-git-'): string {
  const dir = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), prefix)));
  tempDirs.push(dir);
  return dir;
}

async function sh(cwd: string, ...args: string[]): Promise<string> {
  const res = await run('git', args, { cwd });
  if (res.code !== 0) throw new Error(`git ${args.join(' ')} failed: ${res.stderr}`);
  return res.stdout;
}

function write(dir: string, name: string, content: string | Buffer): void {
  fs.mkdirSync(path.dirname(path.join(dir, name)), { recursive: true });
  fs.writeFileSync(path.join(dir, name), content);
}

const read = (dir: string, name: string) => fs.readFileSync(path.join(dir, name), 'utf8');
const exists = (dir: string, name: string) => fs.existsSync(path.join(dir, name));

function addProject(t: TestApp, dir: string, patch: Partial<Project> = {}): Project {
  return t.ctx.db.projects.upsert({
    id: `prj_test${++counter}`,
    name: path.basename(dir),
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
    ...patch,
  });
}

function addWorkspace(t: TestApp, project: Project, dir: string, patch: Partial<Workspace> = {}): Workspace {
  return t.ctx.db.workspaces.upsert({
    id: `wsp_test${++counter}`,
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
    ...patch,
  });
}

function addSession(t: TestApp, workspace: Workspace, phase: Session['phase']): Session {
  return t.ctx.db.sessions.upsert({
    id: `ses_test${++counter}`,
    projectId: workspace.projectId,
    workspaceId: workspace.id,
    title: 'Test session',
    titleSource: 'auto',
    claudeSessionId: null,
    phase,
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
  });
}

interface Fixture {
  t: TestApp;
  dir: string;
  project: Project;
  ws: Workspace;
  api<T = GitStatus>(method: string, suffix: string, body?: unknown): Promise<{ status: number; body: T }>;
}

function apiFor(t: TestApp, ws: Workspace): Fixture['api'] {
  return (method, suffix, body) => t.call(method, `/api/workspaces/${ws.id}/git/${suffix}`, body);
}

/** A repository with one commit, a running test app, and a main workspace pointing at it. */
async function boot(files?: Record<string, string>, options: GitOptions = {}): Promise<Fixture> {
  const dir = await createTempRepo(files);
  tempDirs.push(dir);
  const t = await createTestApp([createGitModule({ gh: NO_GH, liveIntervalMs: null, ...options })]);
  app = t;
  const project = addProject(t, dir);
  const ws = addWorkspace(t, project, dir);
  return { t, dir, project, ws, api: apiFor(t, ws) };
}

/** A bare repository wired up as `origin`, with `main` already pushed. */
async function addOrigin(dir: string): Promise<string> {
  const bare = path.join(tempDir('pod-origin-'), 'origin.git');
  await sh(path.dirname(bare), 'init', '--bare', '-b', 'main', bare);
  await sh(dir, 'remote', 'add', 'origin', bare);
  await sh(dir, 'push', '-u', 'origin', 'main');
  return bare;
}

/** A second checkout of the same origin, to play the part of a teammate. */
async function cloneOf(bare: string): Promise<string> {
  const other = path.join(tempDir('pod-clone-'), 'clone');
  await sh(path.dirname(other), 'clone', bare, other);
  return other;
}

/**
 * A small stand-in for the GitHub CLI. It keeps its state in files next to
 * itself: `pr.json` is the pull request of the current branch, `logged-out`
 * makes it behave as if nobody had signed in, `slow` makes a lookup hang.
 */
const CREATED_PR = '{"number":7,"url":"https://example.com/pull/7","state":"OPEN","title":"From the test"}';

function fakeGh(): { bin: string; dir: string } {
  const dir = tempDir('pod-gh-');
  const bin = path.join(dir, 'gh');
  fs.writeFileSync(
    bin,
    [
      '#!/bin/sh',
      'dir="$(dirname "$0")"',
      'printf \'%s\\n\' "$1 $2" >> "$dir/calls.log"',
      'case "$1 $2" in',
      '  "auth status")',
      '    if [ -f "$dir/logged-out" ]; then',
      '      echo "You are not logged into any GitHub hosts. To log in, run: gh auth login" >&2',
      '      exit 1',
      '    fi',
      '    exit 0 ;;',
      '  "pr view")',
      '    if [ -f "$dir/slow" ]; then echo $$ > "$dir/pid"; exec sleep 30; fi',
      '    if [ ! -f "$dir/pr.json" ]; then echo "no pull requests found" >&2; exit 1; fi',
      '    cat "$dir/pr.json" ;;',
      '  "pr create")',
      '    for arg in "$@"; do printf \'%s\\n\' "$arg" >> "$dir/create-args.log"; done',
      `    printf '%s' '${CREATED_PR}' > "$dir/pr.json"`,
      '    echo "https://example.com/pull/7" ;;',
      '  *) exit 2 ;;',
      'esac',
      '',
    ].join('\n'),
    { mode: 0o755 },
  );
  return { bin, dir };
}

function alive(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
}

const change = (status: GitStatus, file: string, staged: boolean): FileChange | undefined =>
  status.changes.find((c) => c.path === file && c.staged === staged);

const fileDiff = (diffs: FileDiff[], file: string): FileDiff | undefined => diffs.find((d) => d.path === file);

describe('git status', () => {
  it('lists modified, added, deleted, renamed and untracked files with their line counts', async () => {
    const { dir, api } = await boot({
      'mod.txt': 'a\nb\nc\n',
      'del.txt': 'x\n',
      'ren.txt': 'one\ntwo\nthree\nfour\nfive\n',
      'dir with space/file name.txt': 's\n',
      'юникод.txt': 'u\n',
    });
    write(dir, 'mod.txt', 'a\nB\nc\nd\n');
    fs.rmSync(path.join(dir, 'del.txt'));
    await sh(dir, 'mv', 'ren.txt', 'renamed.txt');
    write(dir, 'added.txt', 'new\n');
    await sh(dir, 'add', 'added.txt');
    write(dir, 'untracked file.txt', 'one\ntwo\nthree');
    write(dir, 'newdir/deep.txt', 'n\n');
    write(dir, 'dir with space/file name.txt', 's\ns2\n');
    write(dir, 'юникод.txt', 'u\nu2\n');
    write(dir, 'bin.dat', Buffer.from([0, 1, 2, 3, 0, 255]));

    const res = await api('GET', 'status');
    expect(res.status).toBe(200);
    const status = res.body;

    expect(change(status, 'mod.txt', false)).toEqual({
      path: 'mod.txt',
      oldPath: null,
      status: 'modified',
      staged: false,
      insertions: 2,
      deletions: 1,
      binary: false,
    });
    expect(change(status, 'del.txt', false)).toMatchObject({ status: 'deleted', insertions: 0, deletions: 1 });
    expect(change(status, 'renamed.txt', true)).toMatchObject({ status: 'renamed', oldPath: 'ren.txt' });
    expect(change(status, 'ren.txt', true)).toBeUndefined();
    expect(change(status, 'added.txt', true)).toMatchObject({ status: 'added', insertions: 1, deletions: 0 });
    expect(change(status, 'untracked file.txt', false)).toMatchObject({ status: 'untracked', insertions: 3 });
    expect(change(status, 'newdir/deep.txt', false)).toMatchObject({ status: 'untracked', insertions: 1 });
    expect(change(status, 'dir with space/file name.txt', false)).toMatchObject({ status: 'modified', insertions: 1 });
    expect(change(status, 'юникод.txt', false)).toMatchObject({ status: 'modified', insertions: 1 });
    expect(change(status, 'bin.dat', false)).toMatchObject({ status: 'untracked', binary: true, insertions: 0 });
    expect(status.changes).toHaveLength(9);

    expect(status).toMatchObject({
      branch: 'main',
      baseBranch: 'main',
      upstream: null,
      ahead: 0,
      behind: 0,
      branchChanges: [],
      pullRequest: null,
    });
    expect(status.lastCommit).toMatchObject({ subject: 'init', author: 'Pod Test' });
    expect(status.lastCommit?.hash).toMatch(/^[0-9a-f]{40}$/);
    expect(status.lastCommit?.ts).toBeGreaterThan(1_600_000_000_000);
  });

  it('reports a file that is staged and then edited again as two entries', async () => {
    const { dir, api } = await boot({ 'both.txt': 'both\n' });
    write(dir, 'both.txt', 'both1\n');
    await sh(dir, 'add', 'both.txt');
    write(dir, 'both.txt', 'both2\nmore\n');

    const { body } = await api('GET', 'status');
    expect(body.changes).toHaveLength(2);
    expect(change(body, 'both.txt', true)).toMatchObject({ status: 'modified', insertions: 1, deletions: 1 });
    expect(change(body, 'both.txt', false)).toMatchObject({ status: 'modified', insertions: 2, deletions: 1 });
  });

  it('marks a changed binary file that git tracks', async () => {
    const { dir, api } = await boot();
    write(dir, 'logo.bin', Buffer.from([0, 1, 2, 3]));
    await sh(dir, 'add', '-A');
    await sh(dir, 'commit', '-m', 'add binary');
    write(dir, 'logo.bin', Buffer.from([0, 9, 9, 9, 9]));

    const { body } = await api('GET', 'status');
    expect(change(body, 'logo.bin', false)).toMatchObject({ status: 'modified', binary: true, insertions: 0 });
  });

  it('shows merge conflicts once, as conflicted', async () => {
    const { dir, api } = await boot({ 'f.txt': 'l1\nl2\nl3\n' });
    await sh(dir, 'checkout', '-b', 'feat');
    write(dir, 'f.txt', 'l1\nfeat\nl3\n');
    await sh(dir, 'commit', '-am', 'feat');
    await sh(dir, 'checkout', 'main');
    write(dir, 'f.txt', 'l1\nmain\nl3\n');
    await sh(dir, 'commit', '-am', 'main');
    const merge = await run('git', ['merge', 'feat'], { cwd: dir });
    expect(merge.code).not.toBe(0);

    const { body } = await api('GET', 'status');
    expect(body.changes).toHaveLength(1);
    expect(body.changes[0]).toMatchObject({ path: 'f.txt', status: 'conflicted', staged: false });

    const diff = await api<FileDiff[]>('GET', 'diff?scope=working');
    const file = fileDiff(diff.body, 'f.txt');
    expect(file?.status).toBe('conflicted');
    // Read against "ours": the line we had stays as context, the markers are additions.
    const lines = file?.hunks[0]?.lines ?? [];
    expect(lines.find((l) => l.text === 'main')).toMatchObject({ kind: 'context', oldNo: 2 });
    expect(lines.find((l) => l.text.startsWith('<<<<<<<'))).toMatchObject({ kind: 'add', oldNo: null });
    expect(lines.find((l) => l.text === 'feat')).toMatchObject({ kind: 'add' });

    const discarded = await api('POST', 'discard', { paths: ['f.txt'] });
    expect(discarded.status).toBe(200);
    expect(discarded.body.changes).toEqual([]);
    expect(read(dir, 'f.txt')).toBe('l1\nmain\nl3\n');
  });

  it('works in a repository that has no commit yet', async () => {
    const dir = tempDir('pod-unborn-');
    await sh(dir, 'init', '-b', 'main');
    write(dir, 'a.txt', 'a\n');
    write(dir, 'b.txt', 'b\n');
    await sh(dir, 'add', 'a.txt');
    const t = await createTestApp([createGitModule({ gh: NO_GH, liveIntervalMs: null })]);
    app = t;
    const ws = addWorkspace(t, addProject(t, dir), dir);
    const api = apiFor(t, ws);

    const first = await api('GET', 'status');
    expect(first.body).toMatchObject({ branch: 'main', lastCommit: null, branchChanges: [] });
    expect(change(first.body, 'a.txt', true)).toMatchObject({ status: 'added', insertions: 1 });
    expect(change(first.body, 'b.txt', false)).toMatchObject({ status: 'untracked' });
    expect((await api<CommitInfo[]>('GET', 'log')).body).toEqual([]);

    const branchDiff = await api<FileDiff[]>('GET', 'diff?scope=branch');
    expect(branchDiff.body.map((d) => d.path)).toEqual(['a.txt', 'b.txt']);

    const unstaged = await api('POST', 'unstage', { paths: ['a.txt'] });
    expect(change(unstaged.body, 'a.txt', false)).toMatchObject({ status: 'untracked' });

    const committed = await api('POST', 'commit', { message: 'first commit', all: true });
    expect(committed.status).toBe(200);
    expect(committed.body.changes).toEqual([]);
    expect(committed.body.lastCommit?.subject).toBe('first commit');
  });

  it('keeps paths relative to a workspace that is a subfolder of its repository', async () => {
    const dir = await createTempRepo({ 'README.md': '# test\n', 'sub/in.txt': 'in\n', 'out.txt': 'out\n' });
    tempDirs.push(dir);
    const t = await createTestApp([createGitModule({ gh: NO_GH, liveIntervalMs: null })]);
    app = t;
    const sub = path.join(dir, 'sub');
    const ws = addWorkspace(t, addProject(t, sub), sub);
    const api = apiFor(t, ws);
    write(dir, 'sub/in.txt', 'in\nmore\n');
    write(dir, 'sub/new.txt', 'new\n');
    write(dir, 'out.txt', 'changed outside\n');

    const { body } = await api('GET', 'status');
    expect(body.changes.map((c) => c.path).sort()).toEqual(['in.txt', 'new.txt']);
    expect(change(body, 'in.txt', false)).toMatchObject({ status: 'modified', insertions: 1 });

    const diff = await api<FileDiff[]>('GET', 'diff?scope=working');
    expect(diff.body.map((d) => d.path)).toEqual(['in.txt', 'new.txt']);

    const staged = await api('POST', 'stage', { paths: ['in.txt'] });
    expect(change(staged.body, 'in.txt', true)).toMatchObject({ status: 'modified' });
    expect(await sh(dir, 'diff', '--cached', '--name-only')).toBe('sub/in.txt\n');
  });
});

describe('git diff', () => {
  it('parses hunks with old and new line numbers', async () => {
    const { dir, api } = await boot({ 'mod.txt': 'a\nb\nc\n' });
    write(dir, 'mod.txt', 'a\nB\nc\nd\n');

    const res = await api<FileDiff[]>('GET', 'diff?scope=working');
    expect(res.status).toBe(200);
    expect(res.body).toHaveLength(1);
    expect(res.body[0]).toMatchObject({
      path: 'mod.txt',
      oldPath: null,
      status: 'modified',
      binary: false,
      tooLarge: false,
      insertions: 2,
      deletions: 1,
    });
    expect(res.body[0]?.hunks).toEqual([
      {
        header: '@@ -1,3 +1,4 @@',
        lines: [
          { kind: 'context', oldNo: 1, newNo: 1, text: 'a' },
          { kind: 'del', oldNo: 2, newNo: null, text: 'b' },
          { kind: 'add', oldNo: null, newNo: 2, text: 'B' },
          { kind: 'context', oldNo: 3, newNo: 3, text: 'c' },
          { kind: 'add', oldNo: null, newNo: 4, text: 'd' },
        ],
      },
    ]);
  });

  it('numbers lines correctly in a hunk far from the top of the file', async () => {
    const original = Array.from({ length: 40 }, (_, i) => `line ${i + 1}`);
    const { dir, api } = await boot({ 'long.txt': `${original.join('\n')}\n` });
    const edited = [...original];
    edited[29] = 'line thirty';
    write(dir, 'long.txt', `${edited.join('\n')}\n`);

    const { body } = await api<FileDiff[]>('GET', 'diff');
    const lines = body[0]?.hunks[0]?.lines ?? [];
    expect(lines.find((l) => l.kind === 'del')).toEqual({ kind: 'del', oldNo: 30, newNo: null, text: 'line 30' });
    expect(lines.find((l) => l.kind === 'add')).toEqual({ kind: 'add', oldNo: null, newNo: 30, text: 'line thirty' });
    expect(lines[0]).toEqual({ kind: 'context', oldNo: 27, newNo: 27, text: 'line 27' });
  });

  it('renders an untracked file as all added, and flags binaries', async () => {
    const { dir, api } = await boot();
    write(dir, 'notes/new file.txt', 'first\nsecond\nthird');
    write(dir, 'image.bin', Buffer.from([137, 80, 78, 71, 0, 0, 1]));
    write(dir, 'empty.txt', '');

    const { body } = await api<FileDiff[]>('GET', 'diff?scope=working');
    expect(body.map((d) => d.path)).toEqual(['empty.txt', 'image.bin', 'notes/new file.txt']);

    const text = fileDiff(body, 'notes/new file.txt');
    expect(text).toMatchObject({ status: 'untracked', binary: false, insertions: 3, deletions: 0 });
    expect(text?.hunks).toEqual([
      {
        header: '@@ -0,0 +1,3 @@',
        lines: [
          { kind: 'add', oldNo: null, newNo: 1, text: 'first' },
          { kind: 'add', oldNo: null, newNo: 2, text: 'second' },
          { kind: 'add', oldNo: null, newNo: 3, text: 'third' },
        ],
      },
    ]);
    expect(fileDiff(body, 'image.bin')).toMatchObject({ status: 'untracked', binary: true, hunks: [] });
    expect(fileDiff(body, 'empty.txt')).toMatchObject({ status: 'untracked', binary: false, hunks: [] });

    // Untracked files are not part of the index.
    expect((await api<FileDiff[]>('GET', 'diff?scope=staged')).body).toEqual([]);
  });

  it('marks a tracked binary file and gives it no hunks', async () => {
    const { dir, api } = await boot();
    write(dir, 'logo.bin', Buffer.from([0, 1, 2, 3]));
    await sh(dir, 'add', '-A');
    await sh(dir, 'commit', '-m', 'add binary');
    write(dir, 'logo.bin', Buffer.from([0, 9, 9, 9, 9]));

    const { body } = await api<FileDiff[]>('GET', 'diff?scope=working');
    expect(body).toEqual([
      {
        path: 'logo.bin',
        oldPath: null,
        status: 'modified',
        binary: true,
        tooLarge: false,
        insertions: 0,
        deletions: 0,
        hunks: [],
      },
    ]);
  });

  it('shows a staged rename with its old path, also when asked for by path', async () => {
    const { dir, api } = await boot({ 'ren.txt': 'one\ntwo\nthree\nfour\nfive\n', 'other.txt': 'o\n' });
    await sh(dir, 'mv', 'ren.txt', 'new name.txt');
    write(dir, 'new name.txt', 'one\ntwo\nthree\nfour\nfive\nsix\n');
    await sh(dir, 'add', '-A');
    write(dir, 'other.txt', 'o\nchanged\n');
    await sh(dir, 'add', '-A');

    const all = await api<FileDiff[]>('GET', 'diff?scope=staged');
    expect(all.body.map((d) => d.path)).toEqual(['new name.txt', 'other.txt']);
    expect(fileDiff(all.body, 'new name.txt')).toMatchObject({
      status: 'renamed',
      oldPath: 'ren.txt',
      insertions: 1,
      deletions: 0,
    });

    const one = await api<FileDiff[]>('GET', `diff?scope=staged&path=${encodeURIComponent('new name.txt')}`);
    expect(one.body).toHaveLength(1);
    expect(one.body[0]).toMatchObject({ path: 'new name.txt', status: 'renamed', oldPath: 'ren.txt', insertions: 1 });
    expect(one.body[0]?.hunks[0]?.lines.at(-1)).toEqual({ kind: 'add', oldNo: null, newNo: 6, text: 'six' });
  });

  it('handles added, deleted and oddly named files', async () => {
    const { dir, api } = await boot({ 'gone.txt': 'bye\n', 'dir with space/юникод file.txt': 'u\n' });
    fs.rmSync(path.join(dir, 'gone.txt'));
    write(dir, 'dir with space/юникод file.txt', 'u\nv\n');
    write(dir, 'quo"te.txt', 'q\n');
    await sh(dir, 'add', '-A');

    const { body } = await api<FileDiff[]>('GET', 'diff?scope=staged');
    expect(body.map((d) => [d.path, d.status])).toEqual([
      ['dir with space/юникод file.txt', 'modified'],
      ['gone.txt', 'deleted'],
      ['quo"te.txt', 'added'],
    ]);
    expect(fileDiff(body, 'gone.txt')?.hunks[0]?.lines).toEqual([{ kind: 'del', oldNo: 1, newNo: null, text: 'bye' }]);
  });

  it('leaves the hunks out of a file that is too large', async () => {
    const { dir, api } = await boot({ 'big.txt': 'start\n' });
    write(dir, 'big.txt', `${Array.from({ length: 6000 }, (_, i) => `row ${i}`).join('\n')}\n`);
    write(dir, 'huge-new.txt', 'x'.repeat(500_000));
    write(dir, 'small.txt', 'fine\n');

    const { body } = await api<FileDiff[]>('GET', 'diff?scope=working');
    expect(fileDiff(body, 'big.txt')).toMatchObject({ tooLarge: true, hunks: [], insertions: 6000, deletions: 1 });
    expect(fileDiff(body, 'huge-new.txt')).toMatchObject({ tooLarge: true, hunks: [], insertions: 1 });
    expect(fileDiff(body, 'small.txt')).toMatchObject({ tooLarge: false, insertions: 1 });
  });

  it('lists files without content when the whole patch does not fit in memory', async () => {
    const { dir, api } = await boot({ 'a.txt': 'a\n', 'b.txt': 'b\n' }, { diffBufferBytes: 2_000 });
    write(dir, 'a.txt', `${'changed line\n'.repeat(400)}`);
    write(dir, 'b.txt', 'b2\n');

    const { body } = await api<FileDiff[]>('GET', 'diff?scope=working');
    expect(body).toEqual([
      {
        path: 'a.txt',
        oldPath: null,
        status: 'modified',
        binary: false,
        tooLarge: true,
        insertions: 400,
        deletions: 1,
        hunks: [],
      },
      {
        path: 'b.txt',
        oldPath: null,
        status: 'modified',
        binary: false,
        tooLarge: true,
        insertions: 1,
        deletions: 1,
        hunks: [],
      },
    ]);
  });

  it('rejects an unknown scope', async () => {
    const { api } = await boot();
    const res = await api<ApiError>('GET', 'diff?scope=everything');
    expect(res.status).toBe(400);
  });
});

describe('stage, unstage and discard', () => {
  it('stages and unstages the listed paths only', async () => {
    const { dir, api } = await boot({ 'a.txt': 'a\n', 'b.txt': 'b\n', 'gone.txt': 'g\n' });
    write(dir, 'a.txt', 'a2\n');
    write(dir, 'b.txt', 'b2\n');
    fs.rmSync(path.join(dir, 'gone.txt'));
    write(dir, 'new file.txt', 'n\n');
    write(dir, '[id].tsx', 'bracket\n');
    write(dir, 'i.tsx', 'not a match\n');

    const staged = await api('POST', 'stage', { paths: ['a.txt', 'gone.txt', 'new file.txt', '[id].tsx'] });
    expect(staged.status).toBe(200);
    expect(change(staged.body, 'a.txt', true)).toMatchObject({ status: 'modified' });
    expect(change(staged.body, 'gone.txt', true)).toMatchObject({ status: 'deleted' });
    expect(change(staged.body, 'new file.txt', true)).toMatchObject({ status: 'added' });
    expect(change(staged.body, '[id].tsx', true)).toMatchObject({ status: 'added' });
    // A path is taken literally, never as a pattern.
    expect(change(staged.body, 'i.tsx', false)).toMatchObject({ status: 'untracked' });
    expect(change(staged.body, 'b.txt', true)).toBeUndefined();
    expect(change(staged.body, 'b.txt', false)).toMatchObject({ status: 'modified' });

    const unstaged = await api('POST', 'unstage', { paths: ['a.txt', 'new file.txt'] });
    expect(unstaged.status).toBe(200);
    expect(change(unstaged.body, 'a.txt', true)).toBeUndefined();
    expect(change(unstaged.body, 'a.txt', false)).toMatchObject({ status: 'modified' });
    expect(change(unstaged.body, 'new file.txt', false)).toMatchObject({ status: 'untracked' });
    expect(change(unstaged.body, 'gone.txt', true)).toMatchObject({ status: 'deleted' });
  });

  it('unstages both sides of a rename when given the new name', async () => {
    const { dir, api } = await boot({ 'old.txt': 'one\ntwo\nthree\n' });
    await sh(dir, 'mv', 'old.txt', 'new.txt');

    const { body } = await api('POST', 'unstage', { paths: ['new.txt'] });
    expect(body.changes.filter((c) => c.staged)).toEqual([]);
    expect(change(body, 'old.txt', false)).toMatchObject({ status: 'deleted' });
    expect(change(body, 'new.txt', false)).toMatchObject({ status: 'untracked' });
  });

  it('discards tracked changes back to HEAD', async () => {
    const { dir, api } = await boot({ 'a.txt': 'a\n', 'gone.txt': 'g\n', 'keep.txt': 'k\n', 'both.txt': 'b\n' });
    write(dir, 'a.txt', 'changed\n');
    fs.rmSync(path.join(dir, 'gone.txt'));
    write(dir, 'keep.txt', 'my edit stays\n');
    write(dir, 'both.txt', 'staged\n');
    await sh(dir, 'add', 'both.txt');
    write(dir, 'both.txt', 'staged and edited\n');

    const res = await api('POST', 'discard', { paths: ['a.txt', 'gone.txt', 'both.txt'] });
    expect(res.status).toBe(200);
    expect(read(dir, 'a.txt')).toBe('a\n');
    expect(read(dir, 'gone.txt')).toBe('g\n');
    expect(read(dir, 'both.txt')).toBe('b\n');
    expect(read(dir, 'keep.txt')).toBe('my edit stays\n');
    expect(res.body.changes.map((c) => c.path)).toEqual(['keep.txt']);
  });

  it('deletes only the untracked files that were listed', async () => {
    const { dir, api } = await boot({ '.gitignore': 'ignored.log\n' });
    write(dir, 'scratch.txt', 's\n');
    write(dir, 'keep me.txt', 'k\n');
    write(dir, 'newdir/deep/file.txt', 'd\n');
    write(dir, 'ignored.log', 'never listed, never touched\n');

    const res = await api('POST', 'discard', { paths: ['scratch.txt', 'newdir/deep/file.txt', 'ignored.log'] });
    expect(res.status).toBe(200);
    expect(exists(dir, 'scratch.txt')).toBe(false);
    expect(exists(dir, 'newdir')).toBe(false);
    expect(exists(dir, 'keep me.txt')).toBe(true);
    expect(exists(dir, 'ignored.log')).toBe(true);
    expect(res.body.changes.map((c) => c.path)).toEqual(['keep me.txt']);
  });

  it('discards a staged new file and undoes a staged rename', async () => {
    const { dir, api } = await boot({ 'old.txt': 'one\ntwo\nthree\n' });
    write(dir, 'brand new.txt', 'n\n');
    await sh(dir, 'add', 'brand new.txt');
    await sh(dir, 'mv', 'old.txt', 'moved.txt');

    const res = await api('POST', 'discard', { paths: ['brand new.txt', 'moved.txt'] });
    expect(res.status).toBe(200);
    expect(res.body.changes).toEqual([]);
    expect(exists(dir, 'brand new.txt')).toBe(false);
    expect(exists(dir, 'moved.txt')).toBe(false);
    expect(read(dir, 'old.txt')).toBe('one\ntwo\nthree\n');
  });

  it('discards a staged deletion and a staged file that is already gone from disk', async () => {
    const { dir, api } = await boot({ 'tracked.txt': 't\n' });
    await sh(dir, 'rm', 'tracked.txt');
    write(dir, 'short lived.txt', 's\n');
    await sh(dir, 'add', 'short lived.txt');
    fs.rmSync(path.join(dir, 'short lived.txt'));

    const res = await api('POST', 'discard', { paths: ['tracked.txt', 'short lived.txt'] });
    expect(res.status).toBe(200);
    expect(res.body.changes).toEqual([]);
    expect(read(dir, 'tracked.txt')).toBe('t\n');
    expect(exists(dir, 'short lived.txt')).toBe(false);
  });

  it('keeps an unlisted file that took the old name of a rename', async () => {
    const { dir, api } = await boot({ 'old.txt': 'one\ntwo\nthree\n' });
    await sh(dir, 'mv', 'old.txt', 'new.txt');
    write(dir, 'old.txt', 'a different file now\n');

    const res = await api('POST', 'discard', { paths: ['new.txt'] });
    expect(res.status).toBe(200);
    expect(exists(dir, 'new.txt')).toBe(false);
    expect(read(dir, 'old.txt')).toBe('a different file now\n');
    expect(res.body.changes).toEqual([expect.objectContaining({ path: 'old.txt', status: 'modified', staged: false })]);
  });

  it('discards everything under a listed folder and nothing beside it', async () => {
    const { dir, api } = await boot({ 'src/a.txt': 'a\n', 'src/b.txt': 'b\n', 'top.txt': 't\n' });
    write(dir, 'src/a.txt', 'a2\n');
    write(dir, 'src/new.txt', 'n\n');
    write(dir, 'top.txt', 't2\n');
    write(dir, 'src-other.txt', 'same prefix, different folder\n');

    const res = await api('POST', 'discard', { paths: ['src'] });
    expect(read(dir, 'src/a.txt')).toBe('a\n');
    expect(exists(dir, 'src/new.txt')).toBe(false);
    expect(read(dir, 'top.txt')).toBe('t2\n');
    expect(res.body.changes.map((c) => c.path).sort()).toEqual(['src-other.txt', 'top.txt']);
  });

  it('waits out an index lock held by someone else for a moment', async () => {
    const { dir, api } = await boot({ 'a.txt': 'a\n' });
    write(dir, 'a.txt', 'a2\n');
    const lock = path.join(dir, '.git/index.lock');
    fs.writeFileSync(lock, '');
    setTimeout(() => fs.rmSync(lock, { force: true }), 120);

    const res = await api('POST', 'stage', { paths: ['a.txt'] });
    expect(res.status).toBe(200);
    expect(change(res.body, 'a.txt', true)).toMatchObject({ status: 'modified' });
  });

  it('answers 409 with what git said when the index stays locked', async () => {
    const { dir, api } = await boot({ 'a.txt': 'a\n' });
    write(dir, 'a.txt', 'a2\n');
    fs.writeFileSync(path.join(dir, '.git/index.lock'), '');

    const res = await api<ApiError>('POST', 'stage', { paths: ['a.txt'] });
    expect(res.status).toBe(409);
    expect(res.body.error.message).toContain('index.lock');
  });

  it('refuses a body without paths', async () => {
    const { api } = await boot();
    expect((await api<ApiError>('POST', 'stage', {})).status).toBe(400);
    expect((await api<ApiError>('POST', 'discard', { paths: [] })).status).toBe(400);
    expect((await api<ApiError>('POST', 'discard', { paths: ['.'] })).status).toBe(400);
  });
});

describe('paths outside the workspace', () => {
  it('rejects a path that climbs out', async () => {
    const { dir, api } = await boot();
    const outside = path.join(path.dirname(dir), `outside-${path.basename(dir)}.txt`);
    fs.writeFileSync(outside, 'not yours\n');
    tempDirs.push(outside);
    const escape = `../${path.basename(outside)}`;

    for (const action of ['stage', 'unstage', 'discard']) {
      const res = await api<ApiError>('POST', action, { paths: ['README.md', escape] });
      expect(res.status).toBe(403);
      expect(res.body.error.code).toBe('path_outside_workspace');
    }
    const diff = await api<ApiError>('GET', `diff?path=${encodeURIComponent(escape)}`);
    expect(diff.status).toBe(403);
    expect(fs.readFileSync(outside, 'utf8')).toBe('not yours\n');
  });

  it('rejects a path that leaves through a symlinked folder', async () => {
    const { dir, api } = await boot();
    const elsewhere = tempDir('pod-elsewhere-');
    fs.writeFileSync(path.join(elsewhere, 'secret.txt'), 'secret\n');
    fs.symlinkSync(elsewhere, path.join(dir, 'link'));

    const res = await api<ApiError>('POST', 'discard', { paths: ['link/secret.txt'] });
    expect(res.status).toBe(403);
    expect(fs.existsSync(path.join(elsewhere, 'secret.txt'))).toBe(true);

    // The link itself is an ordinary untracked entry: discarding it removes the link, not its target.
    const link = await api('POST', 'discard', { paths: ['link'] });
    expect(link.status).toBe(200);
    expect(fs.existsSync(path.join(dir, 'link'))).toBe(false);
    expect(fs.existsSync(path.join(elsewhere, 'secret.txt'))).toBe(true);
  });
});

describe('commit and log', () => {
  it('commits what is staged, passes the message through untouched and lists it in the log', async () => {
    const { dir, api } = await boot({ 'a.txt': 'a\n', 'b.txt': 'b\n' });
    write(dir, 'a.txt', 'a2\n');
    write(dir, 'b.txt', 'b2\n');
    await sh(dir, 'add', 'a.txt');
    const message = 'feat(app): change a\n\n#42 is why.\nSecond body line.';

    const res = await api('POST', 'commit', { message });
    expect(res.status).toBe(200);
    expect(res.body.lastCommit?.subject).toBe('feat(app): change a');
    // b.txt was not staged, so it is still a pending change.
    expect(res.body.changes.map((c) => c.path)).toEqual(['b.txt']);
    expect((await sh(dir, 'log', '-1', '--format=%B')).trim()).toBe(message);

    const log = await api<CommitInfo[]>('GET', 'log');
    expect(log.status).toBe(200);
    expect(log.body.map((c) => c.subject)).toEqual(['feat(app): change a', 'init']);
    expect(log.body[0]).toMatchObject({ author: 'Pod Test', hash: res.body.lastCommit?.hash });
    expect(log.body[0]?.ts).toBeGreaterThan(1_600_000_000_000);

    expect((await api<CommitInfo[]>('GET', 'log?limit=1')).body).toHaveLength(1);
    expect((await api<CommitInfo[]>('GET', 'log?limit=nonsense')).body).toHaveLength(2);
  });

  it('stages everything first when asked to', async () => {
    const { dir, api } = await boot({ 'a.txt': 'a\n' });
    write(dir, 'a.txt', 'a2\n');
    write(dir, 'new.txt', 'n\n');

    const res = await api('POST', 'commit', { message: 'chore: all of it', all: true });
    expect(res.status).toBe(200);
    expect(res.body.changes).toEqual([]);
    expect(await sh(dir, 'show', '--name-only', '--format=', 'HEAD')).toBe('a.txt\nnew.txt\n');
  });

  it('refuses an empty message and an empty index with 409', async () => {
    const { dir, api } = await boot({ 'a.txt': 'a\n' });
    write(dir, 'a.txt', 'a2\n');

    const nothing = await api<ApiError>('POST', 'commit', { message: 'chore: nothing staged' });
    expect(nothing.status).toBe(409);
    expect(nothing.body.error.code).toBe('nothing_staged');

    await sh(dir, 'add', 'a.txt');
    const empty = await api<ApiError>('POST', 'commit', { message: '  \n ' });
    expect(empty.status).toBe(409);
    expect(empty.body.error.code).toBe('empty_message');

    expect((await api<ApiError>('POST', 'commit', {})).status).toBe(400);
    expect((await sh(dir, 'log', '--format=%s')).trim()).toBe('init');
  });

  it('reports what a failing commit hook said', async () => {
    const { dir, api } = await boot({ 'a.txt': 'a\n' });
    fs.writeFileSync(path.join(dir, '.git/hooks/pre-commit'), '#!/bin/sh\necho "lint says no" >&2\nexit 1\n', {
      mode: 0o755,
    });
    write(dir, 'a.txt', 'a2\n');

    const res = await api<ApiError>('POST', 'commit', { message: 'feat: blocked', all: true });
    expect(res.status).toBe(409);
    expect(res.body.error.message).toContain('lint says no');
  });
});

describe('remotes', () => {
  it('counts ahead and behind, pushes and pulls', async () => {
    const { dir, api } = await boot({ 'a.txt': 'a\n' });
    const bare = await addOrigin(dir);

    write(dir, 'a.txt', 'a2\n');
    await sh(dir, 'commit', '-am', 'local change');
    const ahead = await api('GET', 'status');
    expect(ahead.body).toMatchObject({ upstream: 'origin/main', ahead: 1, behind: 0 });

    const pushed = await api('POST', 'push');
    expect(pushed.status).toBe(200);
    expect(pushed.body).toMatchObject({ ahead: 0, behind: 0 });
    expect((await sh(bare, 'log', '-1', '--format=%s', 'main')).trim()).toBe('local change');

    const other = await cloneOf(bare);
    write(other, 'teammate.txt', 't\n');
    await sh(other, 'add', '-A');
    await sh(other, 'commit', '-m', 'from a teammate');
    await sh(other, 'push');
    await sh(dir, 'fetch');
    expect((await api('GET', 'status')).body).toMatchObject({ ahead: 0, behind: 1 });

    const pulled = await api('POST', 'pull');
    expect(pulled.status).toBe(200);
    expect(pulled.body).toMatchObject({ ahead: 0, behind: 0 });
    expect(pulled.body.lastCommit?.subject).toBe('from a teammate');
    expect(exists(dir, 'teammate.txt')).toBe(true);
  });

  it('publishes a branch that has no upstream yet', async () => {
    const { dir, api } = await boot({ 'a.txt': 'a\n' });
    const bare = await addOrigin(dir);
    await sh(dir, 'checkout', '-b', 'pod/feature');
    write(dir, 'a.txt', 'feature\n');
    await sh(dir, 'commit', '-am', 'feature work');
    expect((await api('GET', 'status')).body).toMatchObject({ branch: 'pod/feature', upstream: null });

    const res = await api('POST', 'push');
    expect(res.status).toBe(200);
    expect(res.body).toMatchObject({ upstream: 'origin/pod/feature', ahead: 0 });
    expect((await sh(bare, 'log', '-1', '--format=%s', 'pod/feature')).trim()).toBe('feature work');
  });

  it('publishes a branch under its own name when it tracks the branch it was cut from', async () => {
    const { dir, api } = await boot({ 'a.txt': 'a\n' });
    const bare = await addOrigin(dir);
    await sh(dir, 'checkout', '-b', 'pod/topic', '--track', 'origin/main');
    write(dir, 'a.txt', 'topic\n');
    await sh(dir, 'commit', '-am', 'topic work');
    expect((await api('GET', 'status')).body).toMatchObject({ upstream: 'origin/main', ahead: 1 });

    const res = await api('POST', 'push');
    expect(res.status).toBe(200);
    expect(res.body.upstream).toBe('origin/pod/topic');
    expect((await sh(bare, 'log', '-1', '--format=%s', 'main')).trim()).toBe('init');
    expect((await sh(bare, 'log', '-1', '--format=%s', 'pod/topic')).trim()).toBe('topic work');
  });

  it('publishes again when the upstream branch was deleted on the remote', async () => {
    const { dir, api } = await boot({ 'a.txt': 'a\n' });
    const bare = await addOrigin(dir);
    await sh(dir, 'checkout', '-b', 'pod/merged');
    await sh(dir, 'push', '-u', 'origin', 'pod/merged');
    await sh(bare, 'branch', '-D', 'pod/merged');
    await sh(dir, 'fetch', '--prune');
    write(dir, 'a.txt', 'more work\n');
    await sh(dir, 'commit', '-am', 'more work');

    const before = await api('GET', 'status');
    expect(before.body).toMatchObject({ upstream: null, ahead: 0 });
    const res = await api('POST', 'push');
    expect(res.status).toBe(200);
    expect(res.body).toMatchObject({ upstream: 'origin/pod/merged', ahead: 0 });
    expect((await sh(bare, 'log', '-1', '--format=%s', 'pod/merged')).trim()).toBe('more work');
  });

  it('answers 409 with what git said when a push or pull cannot go through', async () => {
    const { dir, api } = await boot({ 'a.txt': 'a\n' });
    const bare = await addOrigin(dir);
    const other = await cloneOf(bare);
    write(other, 'a.txt', 'theirs\n');
    await sh(other, 'commit', '-am', 'theirs');
    await sh(other, 'push');
    write(dir, 'a.txt', 'mine\n');
    await sh(dir, 'commit', '-am', 'mine');

    const push = await api<ApiError>('POST', 'push');
    expect(push.status).toBe(409);
    expect(push.body.error.code).toBe('push_failed');
    expect(push.body.error.message).toMatch(/rejected|failed to push/);

    const pull = await api<ApiError>('POST', 'pull');
    expect(pull.status).toBe(409);
    expect(pull.body.error.code).toBe('pull_failed');
    expect((await sh(dir, 'log', '-1', '--format=%s')).trim()).toBe('mine');
  });

  it('commits and pushes in one call', async () => {
    const { dir, api } = await boot({ 'a.txt': 'a\n' });
    const bare = await addOrigin(dir);
    write(dir, 'a.txt', 'a2\n');

    const res = await api('POST', 'commit', { message: 'feat: ship it', all: true, push: true });
    expect(res.status).toBe(200);
    expect(res.body).toMatchObject({ ahead: 0, changes: [] });
    expect((await sh(bare, 'log', '-1', '--format=%s', 'main')).trim()).toBe('feat: ship it');
  });

  it('refuses to push without a remote', async () => {
    const { api } = await boot();
    const res = await api<ApiError>('POST', 'push');
    expect(res.status).toBe(409);
    expect(res.body.error.code).toBe('no_remote');
  });
});

describe('branch scope', () => {
  it('shows everything done on a worktree branch since it left the base branch', async () => {
    const { t, dir, project } = await boot({ 'README.md': '# test\n', 'base.txt': 'base\n' });
    const tree = path.join(tempDir('pod-worktree-'), 'feature');
    await sh(dir, 'worktree', 'add', '-b', 'pod/feature', tree, 'main');
    const ws = addWorkspace(t, project, tree, {
      name: 'feature',
      kind: 'worktree',
      branch: 'pod/feature',
      baseBranch: 'main',
    });
    const api = apiFor(t, ws);

    // The base branch moves on after the worktree was cut. None of this belongs to the branch.
    write(dir, 'base.txt', 'base moved on\n');
    await sh(dir, 'commit', '-am', 'main moves on');

    write(tree, 'README.md', '# test\ncommitted on the branch\n');
    write(tree, 'committed.txt', 'c1\nc2\n');
    await sh(tree, 'add', '-A');
    await sh(tree, 'commit', '-m', 'branch work');
    write(tree, 'README.md', '# test\ncommitted on the branch\nnot committed yet\n');
    write(tree, 'untracked.txt', 'u\n');

    const status = await api('GET', 'status');
    expect(status.body).toMatchObject({ branch: 'pod/feature', baseBranch: 'main' });
    expect(status.body.branchChanges).toEqual([
      {
        path: 'README.md',
        oldPath: null,
        status: 'modified',
        staged: false,
        insertions: 1,
        deletions: 0,
        binary: false,
      },
      {
        path: 'committed.txt',
        oldPath: null,
        status: 'added',
        staged: false,
        insertions: 2,
        deletions: 0,
        binary: false,
      },
    ]);
    expect(status.body.changes.map((c) => c.path)).toEqual(['README.md', 'untracked.txt']);

    const diff = await api<FileDiff[]>('GET', 'diff?scope=branch');
    expect(diff.body.map((d) => [d.path, d.status])).toEqual([
      ['README.md', 'modified'],
      ['committed.txt', 'added'],
      ['untracked.txt', 'untracked'],
    ]);
    // Committed and uncommitted edits of the same file arrive as one diff.
    expect(fileDiff(diff.body, 'README.md')).toMatchObject({ insertions: 2, deletions: 0 });

    // The working scope only has what is not committed.
    const working = await api<FileDiff[]>('GET', 'diff?scope=working');
    expect(fileDiff(working.body, 'README.md')).toMatchObject({ insertions: 1 });
    expect(fileDiff(working.body, 'committed.txt')).toBeUndefined();
  });

  it('measures from the nearest fork point when the local base is behind its remote copy', async () => {
    const { t, dir, project } = await boot({ 'a.txt': 'a\n' });
    const bare = await addOrigin(dir);
    const other = await cloneOf(bare);
    write(other, 'teammate.txt', 't\n');
    await sh(other, 'add', '-A');
    await sh(other, 'commit', '-m', 'from a teammate');
    await sh(other, 'push');
    await sh(dir, 'fetch');

    // Cut from origin/main, which is one commit ahead of the local main.
    const tree = path.join(tempDir('pod-worktree-'), 'ahead');
    await sh(dir, 'worktree', 'add', '--no-track', '-b', 'pod/ahead', tree, 'origin/main');
    write(tree, 'work.txt', 'w\n');
    await sh(tree, 'add', '-A');
    await sh(tree, 'commit', '-m', 'branch work');

    for (const baseBranch of ['main', 'origin/main']) {
      const ws = addWorkspace(t, project, tree, { kind: 'worktree', branch: 'pod/ahead', baseBranch });
      const api = apiFor(t, ws);
      const status = await api('GET', 'status');
      expect(status.body.baseBranch).toBe(baseBranch);
      expect(status.body.branchChanges.map((c) => c.path)).toEqual(['work.txt']);
      const diff = await api<FileDiff[]>('GET', 'diff?scope=branch');
      expect(diff.body.map((d) => d.path)).toEqual(['work.txt']);
    }
  });

  it('has no branch changes on the base branch itself', async () => {
    const { dir, api } = await boot({ 'a.txt': 'a\n' });
    write(dir, 'a.txt', 'a2\n');
    await sh(dir, 'commit', '-am', 'on main');
    write(dir, 'a.txt', 'a3\n');

    expect((await api('GET', 'status')).body.branchChanges).toEqual([]);
    const diff = await api<FileDiff[]>('GET', 'diff?scope=branch');
    expect(diff.body.map((d) => d.path)).toEqual(['a.txt']);
    expect(diff.body[0]).toMatchObject({ insertions: 1, deletions: 1 });
  });

  it('falls back to the project default branch when the workspace has no base branch', async () => {
    const { dir, api } = await boot({ 'a.txt': 'a\n' });
    await sh(dir, 'checkout', '-b', 'side');
    write(dir, 'a.txt', 'side\n');
    await sh(dir, 'commit', '-am', 'side work');

    const { body } = await api('GET', 'status');
    expect(body.baseBranch).toBe('main');
    expect(body.branchChanges.map((c) => c.path)).toEqual(['a.txt']);
  });
});

describe('a workspace that is not a git repository', () => {
  it('answers reads with empty results and mutations with 409', async () => {
    const dir = tempDir('pod-plain-');
    write(dir, 'notes.txt', 'plain folder\n');
    const t = await createTestApp([createGitModule({ gh: NO_GH, liveIntervalMs: null })]);
    app = t;
    const project = addProject(t, dir, { isGitRepo: false, defaultBranch: null });
    const ws = addWorkspace(t, project, dir, { branch: null });
    const api = apiFor(t, ws);

    const status = await api('GET', 'status');
    expect(status.status).toBe(200);
    expect(status.body).toEqual({
      workspaceId: ws.id,
      branch: null,
      baseBranch: null,
      upstream: null,
      ahead: 0,
      behind: 0,
      changes: [],
      branchChanges: [],
      lastCommit: null,
      pullRequest: null,
      baseAhead: 0,
      baseBehind: 0,
    });
    expect((await api<FileDiff[]>('GET', 'diff?scope=branch')).body).toEqual([]);
    expect((await api<CommitInfo[]>('GET', 'log')).body).toEqual([]);

    const posts: [string, unknown][] = [
      ['stage', { paths: ['notes.txt'] }],
      ['unstage', { paths: ['notes.txt'] }],
      ['discard', { paths: ['notes.txt'] }],
      ['commit', { message: 'feat: nope' }],
      ['push', undefined],
      ['pull', undefined],
      ['pr', { title: 'Nope', body: '' }],
      ['suggest-commit', undefined],
    ];
    for (const [action, body] of posts) {
      const res = await api<ApiError>('POST', action, body);
      expect([action, res.status]).toEqual([action, 409]);
      expect(res.body.error.code).toBe('not_a_git_repo');
    }
    expect(read(dir, 'notes.txt')).toBe('plain folder\n');

    await t.ctx.services.git.refreshSummary(ws.id);
    expect(t.ctx.db.workspaces.require(ws.id).git).toBeNull();
  });

  it('answers 404 for an unknown workspace', async () => {
    const { t } = await boot();
    expect((await t.call('GET', '/api/workspaces/wsp_missing/git/status')).status).toBe(404);
    expect((await t.call('POST', '/api/workspaces/wsp_missing/git/push')).status).toBe(404);
  });
});

describe('refreshSummary', () => {
  it('updates the workspace record and announces the change once', async () => {
    const { t, dir, ws } = await boot({ 'a.txt': 'one\ntwo\n' });
    const events: ServerEvent[] = [];
    t.ctx.bus.on((event) => events.push(event));
    const count = (type: ServerEvent['type']) => events.filter((e) => e.type === type).length;
    const git = t.ctx.services.git;

    write(dir, 'a.txt', 'one\nTWO\nthree\n');
    write(dir, 'new.txt', 'n\n');

    // Three callers at the same moment share the work.
    await Promise.all([git.refreshSummary(ws.id), git.refreshSummary(ws.id), git.refreshSummary(ws.id)]);
    const summary = t.ctx.db.workspaces.require(ws.id).git;
    expect(summary).toMatchObject({
      branch: 'main',
      ahead: 0,
      behind: 0,
      changedFiles: 2,
      insertions: 3,
      deletions: 1,
      hasUpstream: false,
    });
    expect(summary?.updatedAt).toBeGreaterThan(0);
    expect(count('git.changed')).toBe(1);
    expect(count('workspace.upsert')).toBe(1);
    expect(events.find((e) => e.type === 'git.changed')).toEqual({ type: 'git.changed', workspaceId: ws.id });

    // Nothing changed: no new record, no new event.
    await git.refreshSummary(ws.id);
    await git.refreshSummary(ws.id);
    expect(count('git.changed')).toBe(1);
    expect(count('workspace.upsert')).toBe(1);
    expect(t.ctx.db.workspaces.require(ws.id).git).toBe(summary);

    // Same line counts, different content: the record stays, open diff views are still told.
    write(dir, 'a.txt', 'one\nTWO again\nthree\n');
    await git.refreshSummary(ws.id);
    expect(count('git.changed')).toBe(2);
    expect(count('workspace.upsert')).toBe(1);

    write(dir, 'more.txt', 'm\n');
    await git.refreshSummary(ws.id);
    expect(t.ctx.db.workspaces.require(ws.id).git).toMatchObject({ changedFiles: 3, insertions: 4 });
    expect(count('git.changed')).toBe(3);
    expect(count('workspace.upsert')).toBe(2);
  });

  it('runs after every mutating route', async () => {
    const { t, dir, ws, api } = await boot({ 'a.txt': 'a\n' });
    write(dir, 'a.txt', 'a2\n');
    await t.ctx.services.git.refreshSummary(ws.id);
    const events: ServerEvent[] = [];
    t.ctx.bus.on((event) => events.push(event));

    await api('POST', 'stage', { paths: ['a.txt'] });
    expect(events.filter((e) => e.type === 'git.changed')).toHaveLength(1);

    await api('POST', 'commit', { message: 'feat: a' });
    expect(t.ctx.db.workspaces.require(ws.id).git).toMatchObject({ changedFiles: 0, insertions: 0, deletions: 0 });
    expect(events.filter((e) => e.type === 'git.changed')).toHaveLength(2);
  });

  it('ignores a workspace that no longer exists', async () => {
    const { t } = await boot();
    await expect(t.ctx.services.git.refreshSummary('wsp_gone')).resolves.toBeUndefined();
  });
});

describe('the poller', () => {
  it('refreshes live workspaces often and the rest on the slow pass', async () => {
    const { t, dir, project, ws } = await boot({ 'a.txt': 'a\n' });
    const otherDir = await createTempRepo({ 'b.txt': 'b\n' });
    tempDirs.push(otherDir);
    const idle = addWorkspace(t, project, otherDir, { name: 'idle' });
    const archived = addWorkspace(t, project, otherDir, { name: 'archived', archivedAt: 5 });
    const manager = t.ctx.services.git as GitManager;
    const summaryOf = (w: Workspace) => t.ctx.db.workspaces.require(w.id).git;

    // The first pass is a full one: every workspace that is not archived.
    await manager.pollOnce();
    expect(summaryOf(ws)).toMatchObject({ changedFiles: 0 });
    expect(summaryOf(idle)).toMatchObject({ changedFiles: 0 });
    expect(summaryOf(archived)).toBeNull();

    const session = addSession(t, ws, 'running');
    write(dir, 'a.txt', 'a2\n');
    write(otherDir, 'b.txt', 'b2\n');
    await manager.pollOnce();
    expect(summaryOf(ws)).toMatchObject({ changedFiles: 1 });
    expect(summaryOf(idle)).toMatchObject({ changedFiles: 0 });

    // The turn ends. Its last edits are still picked up by the next pass, then polling stops.
    t.ctx.db.sessions.update(session.id, { phase: 'completed' });
    write(dir, 'second.txt', 's\n');
    await manager.pollOnce();
    expect(summaryOf(ws)).toMatchObject({ changedFiles: 2 });
    write(dir, 'third.txt', 't\n');
    await manager.pollOnce();
    expect(summaryOf(ws)).toMatchObject({ changedFiles: 2 });
  });

  it('runs on a timer after start and goes quiet after stop', async () => {
    const { t, dir, ws } = await boot({ 'a.txt': 'a\n' }, { liveIntervalMs: 20, fullIntervalMs: 0 });
    const summary = () => t.ctx.db.workspaces.require(ws.id).git;
    await vi.waitFor(() => expect(summary()).toMatchObject({ changedFiles: 0 }), { timeout: 10_000 });

    write(dir, 'a.txt', 'a2\n');
    await vi.waitFor(() => expect(summary()).toMatchObject({ changedFiles: 1 }), { timeout: 10_000 });

    await (t.ctx.services.git as GitManager).stop();
    write(dir, 'new.txt', 'n\n');
    await new Promise((resolve) => setTimeout(resolve, 200));
    expect(summary()).toMatchObject({ changedFiles: 1 });
  });
});

describe('suggest-commit', () => {
  it('asks for a message about the staged change and cleans up the answer', async () => {
    const { t, dir, api } = await boot({ 'src/greet.ts': 'export const hi = 1;\n' });
    write(dir, 'src/greet.ts', 'export const hi = 2;\n');
    await sh(dir, 'add', '-A');
    write(dir, 'unstaged-only.txt', 'should not be described\n');
    const asked: { cwd: string; prompt: string }[] = [];
    t.ctx.services.sessions = {
      oneShot: async (opts: { cwd: string; prompt: string }) => {
        asked.push(opts);
        return [
          '```',
          'feat(greet): bump the greeting.',
          '',
          'The old value was wrong.',
          '',
          'Co-authored-by: Somebody <somebody@example.com>',
          '```',
        ].join('\n');
      },
    } as unknown as SessionService;

    const res = await api<{ message: string }>('POST', 'suggest-commit');
    expect(res.status).toBe(200);
    expect(res.body).toEqual({ message: 'feat(greet): bump the greeting\n\nThe old value was wrong.' });
    expect(asked).toHaveLength(1);
    expect(asked[0]?.cwd).toBe(dir);
    expect(asked[0]?.prompt).toContain('M src/greet.ts (+1 -1)');
    expect(asked[0]?.prompt).toContain('+export const hi = 2;');
    expect(asked[0]?.prompt).not.toContain('unstaged-only.txt');
  });

  it('describes the working tree when nothing is staged', async () => {
    const { t, dir, api } = await boot({ 'a.txt': 'a\n' });
    write(dir, 'a.txt', 'a2\n');
    write(dir, 'fresh.txt', 'f\n');
    let prompt = '';
    t.ctx.services.sessions = {
      oneShot: async (opts: { prompt: string }) => {
        prompt = opts.prompt;
        return 'fix: adjust a';
      },
    } as unknown as SessionService;

    const res = await api<{ message: string }>('POST', 'suggest-commit');
    expect(res.body).toEqual({ message: 'fix: adjust a' });
    expect(prompt).toContain('M a.txt (+1 -1)');
    expect(prompt).toContain('A fresh.txt (+1 -0)');
  });

  it('falls back to a message built from the file names when the model call fails', async () => {
    const { t, dir, api } = await boot({ 'a.txt': 'a\n' });
    write(dir, 'a.txt', 'a2\n');
    t.ctx.services.sessions = {
      oneShot: async () => {
        throw new Error('no model today');
      },
    } as unknown as SessionService;

    const failed = await api<{ message: string }>('POST', 'suggest-commit');
    expect(failed.status).toBe(200);
    expect(failed.body).toEqual({ message: 'chore: update a.txt' });

    // The same happens when the answer is useless.
    t.ctx.services.sessions = { oneShot: async () => '   ' } as unknown as SessionService;
    expect((await api<{ message: string }>('POST', 'suggest-commit')).body).toEqual({ message: 'chore: update a.txt' });
  });

  it('falls back when no session service is registered at all', async () => {
    const { dir, api } = await boot({ 'docs/guide.md': 'g\n' });
    write(dir, 'docs/guide.md', 'g2\n');
    write(dir, 'docs/intro.md', 'i\n');

    const res = await api<{ message: string }>('POST', 'suggest-commit');
    expect(res.body).toEqual({ message: 'docs: update guide.md and intro.md' });
  });

  it('answers 409 when there is nothing to describe', async () => {
    const { api } = await boot();
    const res = await api<ApiError>('POST', 'suggest-commit');
    expect(res.status).toBe(409);
    expect(res.body.error.code).toBe('nothing_to_commit');
  });
});

describe('pull requests', () => {
  it('leaves the pull request empty when gh is missing, without failing the status', async () => {
    const { dir, api } = await boot({ 'a.txt': 'a\n' });
    await addOrigin(dir);
    const res = await api('GET', 'status');
    expect(res.status).toBe(200);
    expect(res.body.pullRequest).toBeNull();
  });

  it('reads the pull request of the current branch and caches it', async () => {
    const gh = fakeGh();
    const { dir, api } = await boot({ 'a.txt': 'a\n' }, { gh: gh.bin });
    await addOrigin(dir);

    expect((await api('GET', 'status')).body.pullRequest).toBeNull();
    fs.writeFileSync(
      path.join(gh.dir, 'pr.json'),
      '{"number":12,"url":"https://example.com/pull/12","state":"OPEN","title":"Add things"}',
    );
    // Still the cached answer: gh is not asked again within the cache window.
    expect((await api('GET', 'status')).body.pullRequest).toBeNull();
    expect(read(gh.dir, 'calls.log')).toBe('pr view\n');
  });

  it('serves a stale answer at once and announces the fresh one', async () => {
    const gh = fakeGh();
    const { t, dir, ws, api } = await boot({ 'a.txt': 'a\n' }, { gh: gh.bin, prCacheMs: 0 });
    await addOrigin(dir);
    const events: ServerEvent[] = [];
    t.ctx.bus.on((event) => events.push(event));

    expect((await api('GET', 'status')).body.pullRequest).toBeNull();
    fs.writeFileSync(
      path.join(gh.dir, 'pr.json'),
      '{"number":12,"url":"https://example.com/pull/12","state":"OPEN","title":"Add things"}',
    );
    expect((await api('GET', 'status')).body.pullRequest).toBeNull();
    await vi.waitFor(() => expect(events).toContainEqual({ type: 'git.changed', workspaceId: ws.id }));
    expect((await api('GET', 'status')).body.pullRequest).toEqual({
      checks: { state: 'none', total: 0, passed: 0, failed: 0, pending: 0 },
      number: 12,
      url: 'https://example.com/pull/12',
      state: 'OPEN',
      title: 'Add things',
    });
  });

  it('ends a lookup that is still running when the module stops', async () => {
    const gh = fakeGh();
    fs.writeFileSync(path.join(gh.dir, 'slow'), '');
    const { t, dir, api } = await boot({ 'a.txt': 'a\n' }, { gh: gh.bin, ghTimeoutMs: 60_000 });
    await addOrigin(dir);

    const started = Date.now();
    const pending = api('GET', 'status');
    await vi.waitFor(() => expect(exists(gh.dir, 'pid')).toBe(true), { timeout: 10_000 });
    const pid = Number(read(gh.dir, 'pid'));
    expect(alive(pid)).toBe(true);

    await (t.ctx.services.git as GitManager).stop();
    const res = await pending;
    expect(res.status).toBe(200);
    expect(res.body.pullRequest).toBeNull();
    expect(Date.now() - started).toBeLessThan(15_000);
    await vi.waitFor(() => expect(alive(pid)).toBe(false));
  });

  it('pushes the branch, creates the pull request and returns it in the status', async () => {
    const gh = fakeGh();
    const { dir, api } = await boot({ 'a.txt': 'a\n' }, { gh: gh.bin });
    const bare = await addOrigin(dir);
    await sh(dir, 'checkout', '-b', 'pod/feature');
    write(dir, 'a.txt', 'feature\n');
    await sh(dir, 'commit', '-am', 'feature work');
    expect((await api('GET', 'status')).body.pullRequest).toBeNull();

    const title = '-starts with a dash; has $(shell) `chars`';
    const body = 'First line.\n\n- a bullet with "quotes"\n';
    const res = await api('POST', 'pr', { title, body, draft: true, base: 'origin/main' });
    expect(res.status).toBe(200);
    expect(res.body.pullRequest).toEqual({
      checks: { state: 'none', total: 0, passed: 0, failed: 0, pending: 0 },
      number: 7,
      url: 'https://example.com/pull/7',
      state: 'OPEN',
      title: 'From the test',
    });
    expect(res.body.upstream).toBe('origin/pod/feature');
    expect((await sh(bare, 'log', '-1', '--format=%s', 'pod/feature')).trim()).toBe('feature work');
    // Every value reaches gh as one argument, exactly as sent.
    expect(read(gh.dir, 'create-args.log')).toBe(
      ['pr', 'create', `--title=${title}`, `--body=${body}`, '--draft', '--base=main', ''].join('\n'),
    );
  });

  it('answers 409 with a clear message when gh is missing or signed out, before pushing anything', async () => {
    const { dir, api } = await boot({ 'a.txt': 'a\n' });
    const bare = await addOrigin(dir);
    await sh(dir, 'checkout', '-b', 'pod/feature');
    write(dir, 'a.txt', 'feature\n');
    await sh(dir, 'commit', '-am', 'feature work');

    const missing = await api<ApiError>('POST', 'pr', { title: 'Feature', body: '' });
    expect(missing.status).toBe(409);
    expect(missing.body.error.code).toBe('gh_missing');
    expect(missing.body.error.message).toContain('not installed');
    expect((await sh(bare, 'branch', '--list')).trim()).toBe('* main');
    await app?.close();
    app = null;

    const gh = fakeGh();
    fs.writeFileSync(path.join(gh.dir, 'logged-out'), '');
    const t = await createTestApp([createGitModule({ gh: gh.bin, liveIntervalMs: null })]);
    app = t;
    const ws = addWorkspace(t, addProject(t, dir), dir, { branch: 'pod/feature' });
    const signedOut = await apiFor(t, ws)<ApiError>('POST', 'pr', { title: 'Feature', body: '' });
    expect(signedOut.status).toBe(409);
    expect(signedOut.body.error.code).toBe('gh_not_authenticated');
    expect(signedOut.body.error.message).toContain('gh auth login');
    expect((await sh(bare, 'branch', '--list')).trim()).toBe('* main');

    expect((await apiFor(t, ws)<ApiError>('POST', 'pr', { body: 'no title' })).status).toBe(400);
  });
});

describe('finishing a worktree branch', () => {
  /** A repository with a worktree on "pod/feature" cut from main, both registered as workspaces. */
  async function withWorktree() {
    const f = await boot({ 'a.txt': 'a\n' });
    const treeDir = path.join(tempDir('pod-tree-'), 'feature');
    await sh(f.dir, 'worktree', 'add', '-b', 'pod/feature', treeDir, 'main');
    const tree = addWorkspace(f.t, f.project, treeDir, { name: 'feature', kind: 'worktree', branch: 'pod/feature', baseBranch: 'main' });
    return { ...f, treeDir, tree, treeApi: apiFor(f.t, tree) };
  }

  async function commit(dir: string, name: string, content: string, message: string): Promise<void> {
    write(dir, name, content);
    await sh(dir, 'add', '-A');
    await sh(dir, 'commit', '-m', message);
  }

  it('counts the commits on each side of the base branch', async () => {
    const f = await withWorktree();
    expect((await f.treeApi('GET', 'status')).body).toMatchObject({ baseAhead: 0, baseBehind: 0 });
    await commit(f.treeDir, 'b.txt', 'b\n', 'feature 1');
    await commit(f.treeDir, 'c.txt', 'c\n', 'feature 2');
    await commit(f.dir, 'd.txt', 'd\n', 'main moved');
    expect((await f.treeApi('GET', 'status')).body).toMatchObject({ baseAhead: 2, baseBehind: 1 });
    // The base branch itself is never ahead of or behind itself.
    expect((await f.api('GET', 'status')).body).toMatchObject({ baseAhead: 0, baseBehind: 0 });
  });

  it('rebases onto the newest base, and refuses while the tree has changes', async () => {
    const f = await withWorktree();
    await commit(f.treeDir, 'b.txt', 'b\n', 'feature 1');
    await commit(f.dir, 'd.txt', 'd\n', 'main moved');

    write(f.treeDir, 'a.txt', 'dirty\n');
    const dirty = await f.treeApi<ApiError>('POST', 'rebase');
    expect(dirty.status).toBe(409);
    expect(dirty.body.error.code).toBe('worktree_dirty');
    await sh(f.treeDir, 'checkout', '--', 'a.txt');

    const rebased = await f.treeApi('POST', 'rebase');
    expect(rebased.status).toBe(200);
    expect(rebased.body).toMatchObject({ branch: 'pod/feature', baseAhead: 1, baseBehind: 0 });
    expect(exists(f.treeDir, 'd.txt')).toBe(true);
    expect((await sh(f.treeDir, 'log', '--format=%s', '-n2')).trim().split('\n')).toEqual(['feature 1', 'main moved']);

    // The main checkout cannot be rebased onto itself.
    expect((await f.api<ApiError>('POST', 'rebase')).body.error.code).toBe('on_base_branch');
  });

  it('undoes a rebase that runs into conflicts', async () => {
    const f = await withWorktree();
    await commit(f.treeDir, 'a.txt', 'feature\n', 'feature 1');
    await commit(f.dir, 'a.txt', 'main\n', 'main moved');
    const res = await f.treeApi<ApiError>('POST', 'rebase');
    expect(res.status).toBe(409);
    expect(res.body.error.code).toBe('rebase_conflict');
    expect(read(f.treeDir, 'a.txt')).toBe('feature\n');
    expect((await sh(f.treeDir, 'status', '--porcelain')).trim()).toBe('');
  });

  it('merges into the base where it is checked out, with a merge commit or squashed', async () => {
    const f = await withWorktree();
    expect((await f.treeApi<ApiError>('POST', 'merge-into-base', {})).body.error.code).toBe('nothing_to_merge');

    await commit(f.treeDir, 'b.txt', 'b\n', 'feature 1');
    const merged = await f.treeApi('POST', 'merge-into-base', {});
    expect(merged.status).toBe(200);
    expect(merged.body).toMatchObject({ baseAhead: 0 });
    expect((await sh(f.dir, 'log', '--format=%s', '-n1')).trim()).toBe("Merge branch 'pod/feature' into main");
    expect(exists(f.dir, 'b.txt')).toBe(true);

    await commit(f.treeDir, 'c.txt', 'c\n', 'feature 2');
    await commit(f.treeDir, 'c.txt', 'cc\n', 'feature 3');
    const squashed = await f.treeApi('POST', 'merge-into-base', { strategy: 'squash', message: 'Feature, squashed' });
    expect(squashed.status).toBe(200);
    expect((await sh(f.dir, 'log', '--format=%s', '-n1')).trim()).toBe('Feature, squashed');
    expect(read(f.dir, 'c.txt')).toBe('cc\n');
    expect((await sh(f.dir, 'status', '--porcelain')).trim()).toBe('');
  });

  it('fast-forwards only when the base has not moved, and keeps a dirty base alone', async () => {
    const f = await withWorktree();
    await commit(f.treeDir, 'b.txt', 'b\n', 'feature 1');
    await commit(f.dir, 'd.txt', 'd\n', 'main moved');
    const behind = await f.treeApi<ApiError>('POST', 'merge-into-base', { strategy: 'ff' });
    expect(behind.status).toBe(409);
    expect(behind.body.error.code).toBe('not_fast_forward');

    write(f.dir, 'a.txt', 'uncommitted\n');
    const dirtyBase = await f.treeApi<ApiError>('POST', 'merge-into-base', {});
    expect(dirtyBase.status).toBe(409);
    expect(dirtyBase.body.error.code).toBe('base_dirty');
    await sh(f.dir, 'checkout', '--', 'a.txt');

    expect((await f.treeApi('POST', 'rebase')).status).toBe(200);
    const ff = await f.treeApi('POST', 'merge-into-base', { strategy: 'ff' });
    expect(ff.status).toBe(200);
    expect((await sh(f.dir, 'log', '--format=%s', '-n1')).trim()).toBe('feature 1');
    expect((await sh(f.dir, 'rev-parse', 'main')).trim()).toBe((await sh(f.treeDir, 'rev-parse', 'pod/feature')).trim());
  });

  it('undoes a merge that runs into conflicts', async () => {
    const f = await withWorktree();
    await commit(f.treeDir, 'a.txt', 'feature\n', 'feature 1');
    await commit(f.dir, 'a.txt', 'main\n', 'main moved');
    const res = await f.treeApi<ApiError>('POST', 'merge-into-base', {});
    expect(res.status).toBe(409);
    expect(res.body.error.code).toBe('merge_conflict');
    expect(read(f.dir, 'a.txt')).toBe('main\n');
    expect((await sh(f.dir, 'status', '--porcelain')).trim()).toBe('');
  });
});
