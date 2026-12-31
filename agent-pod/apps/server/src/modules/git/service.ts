import { createHash } from 'node:crypto';
import fs from 'node:fs/promises';
import path from 'node:path';
import {
  isLive,
  type CommitBody,
  type CommitInfo,
  type CreatePullRequestBody,
  type DiffScope,
  type FileChange,
  type FileDiff,
  type GitStatus,
  type PullRequestChecks,
  type Id,
  type MergeIntoBaseBody,
  type Workspace,
  type WorkspaceGitSummary,
  PRODUCT_NAME,
} from '@pod/protocol';
import type { AppContext, GitService } from '../../core/context.ts';
import { createLogger } from '../../core/log.ts';
import { HttpError, badRequest, conflict } from '../../util/errors.ts';
import { git, run, type RunOptions, type RunResult } from '../../util/exec.ts';
import { resolveInside } from '../../util/paths.ts';
import { buildCommitPrompt, cleanSuggestedMessage, fallbackCommitMessage } from './commit-message.ts';
import {
  DEFAULT_DIFF_LIMITS,
  addedFileDiff,
  looksBinary,
  parseUnifiedDiff,
  type DiffBudget,
  type DiffLimits,
} from './diff-parser.ts';
import {
  numstatByPath,
  parseNameStatusZ,
  parseNumstatZ,
  parseStatusV2,
  type BranchHeader,
  type StatusEntry,
} from './porcelain.ts';

const log = createLogger('git');

const READ_TIMEOUT_MS = 20_000;
const WRITE_TIMEOUT_MS = 60_000;
/** Commit hooks, pushes and pulls can take a while on a real project. */
const SLOW_TIMEOUT_MS = 120_000;
const SUGGEST_TIMEOUT_MS = 45_000;
const REPO_CACHE_MS = 15_000;
const DIFF_BUFFER_BYTES = 96 * 1024 * 1024;
/** Paths per git invocation, to stay far below the argument length limit. */
const PATH_BATCH = 200;
const MAX_COUNTED_UNTRACKED = 300;
const MAX_COUNT_BYTES = 8 * 1024 * 1024;
const MAX_READ_UNTRACKED = 500;
const MAX_LISTED_UNTRACKED = 2_000;
const MAX_STAMPED_FILES = 300;
const EMPTY_TREE = '4b825dc642cb6eb9a060e54bf8d69288fbee4904';

/** The model only needs the gist of a change, so its view of the diff is much smaller. */
const SUGGEST_LIMITS: DiffLimits = { maxFileBytes: 60_000, maxFileLines: 1_500, maxTotalBytes: 400_000 };

type PullRequest = NonNullable<GitStatus['pullRequest']>;
type SummaryCore = Omit<WorkspaceGitSummary, 'updatedAt'>;

export interface GitOptions {
  /** Program used as the GitHub CLI. Tests point this at a stand-in. */
  gh?: string;
  /** Milliseconds between polls of workspaces with a live session. Null turns the poller off. */
  liveIntervalMs?: number | null;
  /** Milliseconds between polls of every workspace that is not archived. */
  fullIntervalMs?: number;
  /** How long a pull request lookup is reused. */
  prCacheMs?: number;
  ghTimeoutMs?: number;
  /** Largest patch read into memory. Beyond it files are listed without content. */
  diffBufferBytes?: number;
}

interface Repo {
  workspace: Workspace;
  cwd: string;
  /** Where the workspace sits inside its repository: "" at the root, else "some/dir/". */
  prefix: string;
}

interface WorkingState {
  header: BranchHeader;
  entries: StatusEntry[];
  changes: FileChange[];
}

interface PullRequestSlot {
  branch: string;
  at: number;
  value: PullRequest | null;
  loaded: boolean;
  pending: Promise<PullRequest | null> | null;
}

interface RefreshSlot {
  running: Promise<void>;
  trailing: Promise<void> | null;
}

const sleep = (ms: number) => new Promise<void>((resolve) => setTimeout(resolve, ms));

function chunk<T>(items: T[], size: number): T[][] {
  const out: T[][] = [];
  for (let i = 0; i < items.length; i += size) out.push(items.slice(i, i + size));
  return out;
}

async function mapLimit<T, R>(items: T[], limit: number, fn: (item: T) => Promise<R>): Promise<R[]> {
  const results = new Array<R>(items.length);
  let next = 0;
  const worker = async () => {
    while (next < items.length) {
      const index = next++;
      results[index] = await fn(items[index] as T);
    }
  };
  await Promise.all(Array.from({ length: Math.min(limit, items.length) }, worker));
  return results;
}

/** True when `candidate` is `target` itself or lies inside the folder `target`. */
const covers = (target: string, candidate: string) => candidate === target || candidate.startsWith(`${target}/`);

/**
 * What a failed command said, fit for an error message: no advice lines and
 * no credentials that a remote URL may carry.
 */
function failureText(res: RunResult, fallback: string): string {
  if (res.code === 124) return `${fallback}: it took too long and was stopped`;
  if (res.code === 130) return `${fallback}: it was stopped because ${PRODUCT_NAME} is shutting down`;
  const raw = res.stderr.trim() || res.stdout.trim();
  if (!raw) return fallback;
  const text = raw
    .split('\n')
    .filter((line) => line.trim() !== '' && !line.startsWith('hint:'))
    .join('\n')
    .replace(/(\w+:\/\/)[^/\s@]+@/g, '$1')
    .trim();
  if (!text) return fallback;
  // Hooks can be chatty and the reason usually comes last.
  return text.length > 1500 ? `...${text.slice(-1500)}` : text;
}

function emptyStatus(workspaceId: Id): GitStatus {
  return {
    workspaceId,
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
  };
}

/** Paths and branches of every checkout of a repository, from `git worktree list --porcelain`. */
export function parseWorktreeList(output: string): { path: string; branch: string | null }[] {
  const checkouts: { path: string; branch: string | null }[] = [];
  for (const block of output.split(/\n\n+/)) {
    let dir: string | null = null;
    let branch: string | null = null;
    for (const line of block.split('\n')) {
      if (line.startsWith('worktree ')) dir = line.slice('worktree '.length);
      else if (line.startsWith('branch refs/heads/')) branch = line.slice('branch refs/heads/'.length);
    }
    if (dir) checkouts.push({ path: dir, branch });
  }
  return checkouts;
}

/** True when the working tree or the index holds changes a merge or rebase would trample. */
function hasTrackedChanges(entries: StatusEntry[]): boolean {
  return entries.some((entry) => entry.index !== null || (entry.worktree !== null && entry.worktree !== 'untracked'));
}

/**
 * The branch has a remote counterpart of its own. A worktree branch cut from
 * "origin/main" tracks that instead, and must be published under its own name
 * rather than pushed into the branch it started from.
 */
function tracksOwnBranch(header: BranchHeader): boolean {
  if (!header.branch || !header.upstream) return false;
  return header.upstream.slice(header.upstream.indexOf('/') + 1) === header.branch;
}

function sameSummary(a: WorkspaceGitSummary | null, b: SummaryCore | null): boolean {
  if (!a || !b) return !a && !b;
  return (
    a.branch === b.branch &&
    a.ahead === b.ahead &&
    a.behind === b.behind &&
    a.changedFiles === b.changedFiles &&
    a.insertions === b.insertions &&
    a.deletions === b.deletions &&
    a.hasUpstream === b.hasUpstream
  );
}

function samePullRequest(a: PullRequest | null, b: PullRequest | null): boolean {
  if (!a || !b) return !a && !b;
  if (a.number !== b.number || a.state !== b.state || a.title !== b.title || a.url !== b.url) return false;
  return sameChecks(a.checks, b.checks);
}

function sameChecks(a: PullRequestChecks | null, b: PullRequestChecks | null): boolean {
  if (!a || !b) return !a && !b;
  return a.state === b.state && a.total === b.total && a.passed === b.passed && a.failed === b.failed;
}

/**
 * The check rollup of a pull request, counted by outcome. A run that is still
 * going keeps the whole rollup pending; one failure makes it failing, which is
 * what the finish row needs to say before a merge.
 */
export function rollupChecks(rollup: unknown): PullRequestChecks {
  const empty: PullRequestChecks = { state: 'none', total: 0, passed: 0, failed: 0, pending: 0 };
  if (!Array.isArray(rollup) || rollup.length === 0) return empty;
  let passed = 0;
  let failed = 0;
  let pending = 0;
  let total = 0;
  for (const raw of rollup) {
    const entry = (raw ?? {}) as Record<string, unknown>;
    const status = String(entry.status ?? '').toUpperCase();
    const outcome = String(entry.conclusion ?? entry.state ?? '').toUpperCase();
    total += 1;
    if (status && status !== 'COMPLETED' && !outcome) {
      pending += 1;
      continue;
    }
    switch (outcome) {
      case 'SUCCESS':
      case 'NEUTRAL':
      case 'SKIPPED':
        passed += 1;
        break;
      case 'FAILURE':
      case 'TIMED_OUT':
      case 'CANCELLED':
      case 'ACTION_REQUIRED':
      case 'STARTUP_FAILURE':
      case 'STALE':
      case 'ERROR':
        failed += 1;
        break;
      case 'PENDING':
      case 'EXPECTED':
      case '':
        pending += 1;
        break;
      default:
        pending += 1;
    }
  }
  const state: PullRequestChecks['state'] = failed > 0 ? 'failing' : pending > 0 ? 'pending' : 'passing';
  return { state, total, passed, failed, pending };
}

/** Keep entries that belong to a workspace living in a subfolder, with paths relative to it. */
function scopeEntries(entries: StatusEntry[], prefix: string): StatusEntry[] {
  if (!prefix) return entries;
  const scoped: StatusEntry[] = [];
  for (const entry of entries) {
    if (!entry.path.startsWith(prefix)) continue;
    const inside = entry.oldPath?.startsWith(prefix) ?? false;
    const renamedFromOutside = entry.oldPath !== null && !inside;
    scoped.push({
      ...entry,
      path: entry.path.slice(prefix.length),
      oldPath: entry.oldPath && inside ? entry.oldPath.slice(prefix.length) : null,
      // A file moved in from outside the folder is simply new from in here.
      index: renamedFromOutside && entry.index === 'renamed' ? 'added' : entry.index,
      worktree: renamedFromOutside && entry.worktree === 'renamed' ? 'added' : entry.worktree,
    });
  }
  return scoped;
}

/**
 * Check a path sent by a client and return it relative to the workspace,
 * with forward slashes. Throws 403 when it leads outside.
 */
export async function clientPath(root: string, input: string): Promise<string> {
  if (input.includes('\0')) throw badRequest('Invalid path');
  let relative = path.normalize(input.replace(/^\/+/, ''));
  while (relative.length > 1 && (relative.endsWith('/') || relative.endsWith(path.sep))) {
    relative = relative.slice(0, -1);
  }
  if (relative === '' || relative === '.' || relative === '/') {
    throw badRequest('A path inside the workspace is required');
  }
  try {
    await resolveInside(root, relative);
  } catch (err) {
    // Git and unlink act on a symlink itself, never on what it points at. A
    // link whose target lies elsewhere is therefore fine to stage or discard,
    // as long as the folder that holds it is inside the workspace.
    const isLink = await fs.lstat(path.join(root, relative)).then(
      (stat) => stat.isSymbolicLink(),
      () => false,
    );
    if (!isLink) throw err;
    await resolveInside(root, path.dirname(relative));
  }
  return relative.split(path.sep).join('/');
}

export class GitManager implements GitService {
  private readonly gh: string;
  private readonly liveIntervalMs: number | null;
  private readonly fullIntervalMs: number;
  private readonly prCacheMs: number;
  private readonly ghTimeoutMs: number;
  private readonly diffBufferBytes: number;

  private readonly repoCache = new Map<string, { at: number; prefix: string }>();
  private readonly lineCache = new Map<string, { size: number; mtimeMs: number; lines: number; binary: boolean }>();
  private readonly prCache = new Map<Id, PullRequestSlot>();
  private readonly refreshes = new Map<Id, RefreshSlot>();
  /** Fingerprint of what the last refresh saw, to notice edits the summary numbers hide. */
  private readonly signatures = new Map<Id, string>();
  private readonly locks = new Map<Id, Promise<void>>();

  /** Ends every program this module has running when the daemon stops. */
  private abort = new AbortController();
  private timer: NodeJS.Timeout | null = null;
  private polling: Promise<void> | null = null;
  private stopped = true;
  private lastFullPollAt = 0;
  private liveBefore = new Set<Id>();
  private unsubscribe: (() => void) | null = null;

  constructor(
    private readonly ctx: AppContext,
    opts: GitOptions = {},
  ) {
    this.gh = opts.gh ?? 'gh';
    this.liveIntervalMs = opts.liveIntervalMs === undefined ? 4_000 : opts.liveIntervalMs;
    this.fullIntervalMs = opts.fullIntervalMs ?? 60_000;
    this.prCacheMs = opts.prCacheMs ?? 60_000;
    this.ghTimeoutMs = opts.ghTimeoutMs ?? 5_000;
    this.diffBufferBytes = opts.diffBufferBytes ?? DIFF_BUFFER_BYTES;
  }

  // -------------------------------------------------------------------------
  // Lifecycle and the poller
  // -------------------------------------------------------------------------

  start(): void {
    if (!this.stopped) return;
    this.stopped = false;
    this.unsubscribe = this.ctx.bus.on((event) => {
      if (event.type !== 'workspace.remove') return;
      this.prCache.delete(event.id);
      this.signatures.delete(event.id);
    });
    this.schedule();
  }

  async stop(): Promise<void> {
    this.stopped = true;
    if (this.timer) clearTimeout(this.timer);
    this.timer = null;
    this.unsubscribe?.();
    this.unsubscribe = null;
    // Ends git and gh wherever they are. A fresh controller keeps requests
    // that still arrive during shutdown from failing before they start.
    this.abort.abort();
    this.abort = new AbortController();
    // The poll in flight ends quickly now that its programs are gone.
    if (this.polling) await Promise.race([this.polling, sleep(3_000)]);
  }

  /** The next poll is only scheduled once the previous one is done, so polls cannot overlap. */
  private schedule(): void {
    if (this.stopped || this.liveIntervalMs === null) return;
    this.timer = setTimeout(() => {
      this.timer = null;
      this.polling = this.pollOnce()
        .catch((err) => log.warn('Git poll failed', err))
        .finally(() => {
          this.polling = null;
          this.schedule();
        });
    }, this.liveIntervalMs);
    this.timer.unref();
  }

  /** One pass of the poller. Public so tests can drive it without timers. */
  async pollOnce(): Promise<void> {
    const now = Date.now();
    const live = new Set<Id>();
    for (const session of this.ctx.db.sessions.all()) {
      if (isLive(session.phase)) live.add(session.workspaceId);
    }

    let ids: Id[];
    if (now - this.lastFullPollAt >= this.fullIntervalMs) {
      this.lastFullPollAt = now;
      ids = this.ctx.db.workspaces.filter((w) => w.archivedAt === null).map((w) => w.id);
    } else {
      // A workspace whose session just finished gets one more look, or its
      // final state would wait for the next full pass.
      ids = [...new Set([...live, ...this.liveBefore])].filter((id) => {
        const workspace = this.ctx.db.workspaces.get(id);
        return workspace !== undefined && workspace.archivedAt === null;
      });
    }
    this.liveBefore = live;
    await mapLimit(ids, 3, (id) => this.refreshSummary(id));
  }

  // -------------------------------------------------------------------------
  // Running git
  // -------------------------------------------------------------------------

  private exec(repo: Repo, args: string[], opts: RunOptions = {}): Promise<RunResult> {
    return git(repo.cwd, ['-c', 'core.quotePath=false', ...args], {
      timeoutMs: READ_TIMEOUT_MS,
      ...opts,
      env: this.ctx.env,
      signal: this.abort.signal,
    });
  }

  /** Run a git command that changes something. Failure becomes a 409 with git's own words. */
  private async change(repo: Repo, args: string[], opts: RunOptions = {}, code = 'git_failed'): Promise<RunResult> {
    const verb = args.find((arg) => !arg.startsWith('-')) ?? 'command';
    for (let attempt = 0; ; attempt++) {
      const res = await this.exec(repo, args, { timeoutMs: WRITE_TIMEOUT_MS, ...opts });
      if (res.code === 0) return res;
      // An agent working in the same checkout may hold the index for a moment.
      if (attempt < 3 && res.stderr.includes('index.lock')) {
        await sleep(150 * (attempt + 1));
        continue;
      }
      throw conflict(failureText(res, `git ${verb} failed`), code);
    }
  }

  private async openRepo(workspace: Workspace): Promise<Repo | null> {
    const cwd = workspace.path;
    // Checked every time: a removed worktree must not be answered from the cache.
    const isDir = await fs.stat(cwd).then(
      (stat) => stat.isDirectory(),
      () => false,
    );
    if (!isDir) return null;
    const cached = this.repoCache.get(cwd);
    if (cached && Date.now() - cached.at < REPO_CACHE_MS) return { workspace, cwd, prefix: cached.prefix };
    const res = await git(cwd, ['rev-parse', '--is-inside-work-tree', '--show-prefix'], {
      env: this.ctx.env,
      timeoutMs: READ_TIMEOUT_MS,
      signal: this.abort.signal,
    });
    const [inside, prefix = ''] = res.stdout.split('\n');
    if (res.code !== 0 || inside?.trim() !== 'true') return null;
    this.repoCache.set(cwd, { at: Date.now(), prefix });
    return { workspace, cwd, prefix };
  }

  private async requireRepo(workspaceId: Id): Promise<Repo> {
    const repo = await this.openRepo(this.ctx.db.workspaces.require(workspaceId));
    if (!repo) throw conflict('This workspace is not a git repository', 'not_a_git_repo');
    return repo;
  }

  private baseBranch(workspace: Workspace): string | null {
    return workspace.baseBranch ?? this.ctx.db.projects.get(workspace.projectId)?.defaultBranch ?? null;
  }

  /** One mutation at a time per workspace, so parallel requests do not fight over the index. */
  private locked(workspaceId: Id, work: () => Promise<void>): Promise<void> {
    const previous = this.locks.get(workspaceId) ?? Promise.resolve();
    const result = previous.then(work);
    const tail = result.catch(() => {});
    this.locks.set(workspaceId, tail);
    void tail.then(() => {
      if (this.locks.get(workspaceId) === tail) this.locks.delete(workspaceId);
    });
    return result;
  }

  private async mutation(workspaceId: Id, work: (repo: Repo) => Promise<void>): Promise<GitStatus> {
    const repo = await this.requireRepo(workspaceId);
    try {
      await this.locked(workspaceId, () => work(repo));
    } finally {
      // Also after a failure: a command can change things and still fail
      // (a partial stage, a commit whose push was rejected).
      await this.refreshSummary(workspaceId);
    }
    return this.status(workspaceId);
  }

  // -------------------------------------------------------------------------
  // Reading state
  // -------------------------------------------------------------------------

  private async readEntries(repo: Repo): Promise<{ header: BranchHeader; entries: StatusEntry[] }> {
    const scope = repo.prefix ? ['--', '.'] : [];
    const res = await this.exec(repo, [
      'status',
      '--porcelain=v2',
      '-z',
      '--branch',
      '--untracked-files=all',
      ...scope,
    ]);
    if (res.code !== 0) {
      this.repoCache.delete(repo.cwd);
      throw new HttpError(500, 'git_failed', failureText(res, 'git status failed'));
    }
    const parsed = parseStatusV2(res.stdout);
    return { header: parsed.header, entries: scopeEntries(parsed.entries, repo.prefix) };
  }

  /** Line count and binary flag of a file on disk, remembered until the file changes. */
  private async countLines(absolute: string): Promise<{ lines: number; binary: boolean }> {
    try {
      const stat = await fs.lstat(absolute);
      if (stat.isSymbolicLink()) return { lines: 1, binary: false };
      if (!stat.isFile()) return { lines: 0, binary: false };
      const cached = this.lineCache.get(absolute);
      if (cached && cached.size === stat.size && cached.mtimeMs === stat.mtimeMs) return cached;

      let lines = 0;
      let binary = false;
      if (stat.size > MAX_COUNT_BYTES) {
        // Too big to count on every change: only find out whether it is binary.
        const handle = await fs.open(absolute, 'r');
        try {
          const sample = Buffer.alloc(8000);
          const { bytesRead } = await handle.read(sample, 0, sample.length, 0);
          binary = looksBinary(sample.subarray(0, bytesRead));
        } finally {
          await handle.close();
        }
      } else {
        const content = await fs.readFile(absolute);
        binary = looksBinary(content);
        if (!binary && content.length > 0) {
          for (let at = content.indexOf(10); at !== -1; at = content.indexOf(10, at + 1)) lines++;
          if (content[content.length - 1] !== 10) lines++;
        }
      }
      if (this.lineCache.size > 4_000) this.lineCache.clear();
      this.lineCache.set(absolute, { size: stat.size, mtimeMs: stat.mtimeMs, lines, binary });
      return { lines, binary };
    } catch {
      return { lines: 0, binary: false };
    }
  }

  /** Index and working tree changes with their line counts. */
  private async readWorkingState(repo: Repo): Promise<WorkingState> {
    const relative = repo.prefix ? ['--relative'] : [];
    const [status, unstagedRes, stagedRes] = await Promise.all([
      this.readEntries(repo),
      this.exec(repo, ['diff', '--numstat', '-z', '-M', ...relative]),
      this.exec(repo, ['diff', '--cached', '--numstat', '-z', '-M', ...relative]),
    ]);
    const staged = numstatByPath(parseNumstatZ(stagedRes.stdout));
    const unstaged = numstatByPath(parseNumstatZ(unstagedRes.stdout));

    const untrackedPaths = status.entries
      .filter((entry) => entry.worktree === 'untracked')
      .slice(0, MAX_COUNTED_UNTRACKED)
      .map((entry) => entry.path);
    const counted = await mapLimit(untrackedPaths, 16, (rel) => this.countLines(path.join(repo.cwd, rel)));
    const untracked = new Map(untrackedPaths.map((rel, index) => [rel, counted[index]]));

    const changes: FileChange[] = [];
    for (const entry of status.entries) {
      if (entry.index) {
        const stat = staged.get(entry.path);
        changes.push({
          path: entry.path,
          oldPath: entry.index === 'renamed' ? entry.oldPath : null,
          status: entry.index,
          staged: true,
          insertions: stat?.insertions ?? 0,
          deletions: stat?.deletions ?? 0,
          binary: stat?.binary ?? false,
        });
      }
      if (entry.worktree === 'untracked') {
        const stat = untracked.get(entry.path);
        changes.push({
          path: entry.path,
          oldPath: null,
          status: 'untracked',
          staged: false,
          insertions: stat?.lines ?? 0,
          deletions: 0,
          binary: stat?.binary ?? false,
        });
      } else if (entry.worktree) {
        const stat = unstaged.get(entry.path);
        changes.push({
          path: entry.path,
          oldPath: entry.worktree === 'renamed' ? entry.oldPath : null,
          status: entry.worktree,
          staged: false,
          insertions: stat?.insertions ?? 0,
          deletions: stat?.deletions ?? 0,
          binary: stat?.binary ?? false,
        });
      }
    }
    return { header: status.header, entries: status.entries, changes };
  }

  private async lastCommit(repo: Repo): Promise<GitStatus['lastCommit']> {
    const res = await this.exec(repo, ['log', '-1', '--no-show-signature', '--format=%H%x1f%s%x1f%an%x1f%at']);
    if (res.code !== 0) return null;
    const [hash, subject, author, seconds] = res.stdout.trim().split('\x1f');
    if (!hash) return null;
    return { hash, subject: subject ?? '', author: author ?? '', ts: Number(seconds ?? 0) * 1000 };
  }

  /** The refs a base branch name may stand for, local first. */
  private baseCandidates(base: string): string[] {
    return [`refs/heads/${base}`, `refs/remotes/origin/${base}`, `refs/remotes/${base}`];
  }

  /** The refs of the base branch that exist in this repository, local first. */
  private async baseRefs(repo: Repo, base: string | null): Promise<string[]> {
    if (!base || base.startsWith('-')) return [];
    const candidates = this.baseCandidates(base);
    const listed = await this.exec(repo, ['for-each-ref', '--format=%(refname)', ...candidates]);
    if (listed.code !== 0) return [];
    const found = new Set(listed.stdout.split('\n'));
    return candidates.filter((ref) => found.has(ref));
  }

  /** Commits only on this branch and commits only on its base, against the nearest copy of the base. */
  private async baseCounts(repo: Repo, base: string | null): Promise<{ ahead: number; behind: number }> {
    const none = { ahead: 0, behind: 0 };
    const [ref] = await this.baseRefs(repo, base);
    if (!ref) return none;
    const res = await this.exec(repo, ['rev-list', '--left-right', '--count', `${ref}...HEAD`]);
    if (res.code !== 0) return none;
    const [behind, ahead] = res.stdout.trim().split(/\s+/).map(Number);
    return { ahead: ahead || 0, behind: behind || 0 };
  }

  /** Commit where the current branch left its base branch, or null when that cannot be told. */
  private async mergeBase(repo: Repo, base: string | null): Promise<string | null> {
    if (!base || base.startsWith('-')) return null;
    const candidates = this.baseCandidates(base);
    const listed = await this.exec(repo, ['for-each-ref', '--format=%(refname)', ...candidates]);
    const refs = listed.stdout.split('\n').filter((ref) => candidates.includes(ref));
    if (listed.code !== 0 || refs.length === 0) return null;
    // The local base and its remote copy often differ (one of them is behind),
    // and the branch may have been cut from either. Given both, git answers
    // with the fork point nearest to HEAD, so commits that only the other one
    // lacks are not mistaken for work done on this branch.
    const res = await this.exec(repo, ['merge-base', 'HEAD', ...refs]);
    const oid = res.stdout.trim();
    return res.code === 0 && oid ? oid : null;
  }

  /** Files changed by the commits between `from` and HEAD. */
  private async committedChanges(repo: Repo, from: string): Promise<FileChange[]> {
    const relative = repo.prefix ? ['--relative'] : [];
    const [names, stats] = await Promise.all([
      this.exec(repo, ['diff', '--name-status', '-z', '-M', ...relative, from, 'HEAD', '--']),
      this.exec(repo, ['diff', '--numstat', '-z', '-M', ...relative, from, 'HEAD', '--']),
    ]);
    if (names.code !== 0) return [];
    const byPath = numstatByPath(parseNumstatZ(stats.stdout));
    return parseNameStatusZ(names.stdout).map((entry) => {
      const stat = byPath.get(entry.path);
      return {
        path: entry.path,
        oldPath: entry.oldPath,
        status: entry.status,
        staged: false,
        insertions: stat?.insertions ?? 0,
        deletions: stat?.deletions ?? 0,
        binary: stat?.binary ?? false,
      };
    });
  }

  async status(workspaceId: Id): Promise<GitStatus> {
    const workspace = this.ctx.db.workspaces.require(workspaceId);
    const repo = await this.openRepo(workspace);
    if (!repo) return emptyStatus(workspaceId);

    const baseBranch = this.baseBranch(workspace);
    const [state, lastCommit, mergeBase, baseCounts] = await Promise.all([
      this.readWorkingState(repo),
      this.lastCommit(repo),
      this.mergeBase(repo, baseBranch),
      this.baseCounts(repo, baseBranch),
    ]);
    // On the base branch itself the merge base is HEAD, and nothing is ahead of it.
    const onBase = !mergeBase || mergeBase === state.header.oid;
    const [branchChanges, pullRequest] = await Promise.all([
      onBase ? Promise.resolve<FileChange[]>([]) : this.committedChanges(repo, mergeBase),
      this.pullRequestFor(repo, state.header.branch),
    ]);

    return {
      workspaceId,
      branch: state.header.branch,
      baseBranch,
      upstream: state.header.upstream,
      ahead: state.header.ahead,
      behind: state.header.behind,
      changes: state.changes,
      branchChanges,
      lastCommit,
      pullRequest,
      baseAhead: baseCounts.ahead,
      baseBehind: baseCounts.behind,
    };
  }

  async log(workspaceId: Id, limit: number): Promise<CommitInfo[]> {
    const repo = await this.openRepo(this.ctx.db.workspaces.require(workspaceId));
    if (!repo) return [];
    const count = Math.min(200, Math.max(1, Math.floor(limit)));
    const res = await this.exec(repo, [
      'log',
      `-n${count}`,
      '--no-show-signature',
      '--format=%H%x1f%s%x1f%an%x1f%at%x1e',
    ]);
    // A repository without commits makes git fail here: that is an empty history.
    if (res.code !== 0) return [];
    const commits: CommitInfo[] = [];
    for (const record of res.stdout.split('\x1e')) {
      const [hash, subject, author, seconds] = record.trim().split('\x1f');
      if (hash) commits.push({ hash, subject: subject ?? '', author: author ?? '', ts: Number(seconds ?? 0) * 1000 });
    }
    return commits;
  }

  // -------------------------------------------------------------------------
  // Diffs
  // -------------------------------------------------------------------------

  /** Arguments that pick the two sides of a diff for a scope. */
  private async diffTarget(repo: Repo, scope: DiffScope): Promise<string[]> {
    if (scope === 'working') return [];
    if (scope === 'staged') return ['--cached'];
    const base = await this.mergeBase(repo, this.baseBranch(repo.workspace));
    if (base) return [base];
    const head = await this.exec(repo, ['rev-parse', '--verify', '--quiet', 'HEAD^{commit}']);
    if (head.code === 0 && head.stdout.trim()) return [head.stdout.trim()];
    // No commit yet: compare with the empty tree, so every file shows as added.
    const empty = await this.exec(repo, ['hash-object', '-t', 'tree', '--stdin'], { input: '' });
    return [empty.stdout.trim() || EMPTY_TREE];
  }

  private async trackedDiffs(
    repo: Repo,
    target: string[],
    pathspecs: string[],
    limits: DiffLimits,
    budget: DiffBudget,
  ): Promise<FileDiff[]> {
    const relative = repo.prefix ? ['--relative'] : [];
    const literal = pathspecs.length > 0 ? ['--literal-pathspecs'] : [];
    const started = Date.now();
    const res = await this.exec(
      repo,
      [
        ...literal,
        'diff',
        '--no-color',
        '--no-ext-diff',
        '--no-textconv',
        '-M',
        '-U3',
        // Explicit prefixes: user configuration can change or drop them.
        '--src-prefix=a/',
        '--dst-prefix=b/',
        '--submodule=short',
        ...relative,
        ...target,
        '--',
        ...pathspecs,
      ],
      { maxBufferBytes: this.diffBufferBytes },
    );
    if (res.code === 0) return parseUnifiedDiff(res.stdout, limits, budget);
    // The runner answers 124 both for a timeout and for more output than the
    // buffer holds. Only the second one comes back early.
    const overflowed = res.code === 124 && Date.now() - started < READ_TIMEOUT_MS - 2_000;
    if (!overflowed) throw new HttpError(500, 'git_failed', failureText(res, 'git diff failed'));

    // The patch does not fit in memory. List the files without their content.
    const [names, stats] = await Promise.all([
      this.exec(repo, [...literal, 'diff', '--name-status', '-z', '-M', ...relative, ...target, '--', ...pathspecs]),
      this.exec(repo, [...literal, 'diff', '--numstat', '-z', '-M', ...relative, ...target, '--', ...pathspecs]),
    ]);
    const byPath = numstatByPath(parseNumstatZ(stats.stdout));
    return parseNameStatusZ(names.stdout).map((entry) => {
      const stat = byPath.get(entry.path);
      return {
        path: entry.path,
        oldPath: entry.oldPath,
        status: entry.status,
        binary: stat?.binary ?? false,
        tooLarge: !(stat?.binary ?? false),
        insertions: stat?.insertions ?? 0,
        deletions: stat?.deletions ?? 0,
        hunks: [],
      };
    });
  }

  /** Files git does not track yet, shown as if every line had been added. */
  private async untrackedDiffs(
    repo: Repo,
    only: string | null,
    limits: DiffLimits,
    budget: DiffBudget,
  ): Promise<FileDiff[]> {
    const args = ['ls-files', '--others', '--exclude-standard', '-z'];
    const res = await this.exec(repo, only ? ['--literal-pathspecs', ...args, '--', only] : args);
    if (res.code !== 0) return [];
    // A trailing slash marks a nested repository, which has no content of its own to show.
    const paths = res.stdout.split('\0').filter((rel) => rel && !rel.endsWith('/'));

    const files: FileDiff[] = [];
    for (const [index, rel] of paths.slice(0, MAX_LISTED_UNTRACKED).entries()) {
      if (index >= MAX_READ_UNTRACKED) {
        files.push(addedFileDiff(rel, null, limits, budget));
        continue;
      }
      files.push(await this.untrackedDiff(repo, rel, limits, budget));
    }
    return files;
  }

  private async untrackedDiff(repo: Repo, rel: string, limits: DiffLimits, budget: DiffBudget): Promise<FileDiff> {
    const absolute = path.join(repo.cwd, rel);
    try {
      const stat = await fs.lstat(absolute);
      // Like git, show a link as its target text instead of following it.
      if (stat.isSymbolicLink()) return addedFileDiff(rel, Buffer.from(await fs.readlink(absolute)), limits, budget);
      if (!stat.isFile()) return addedFileDiff(rel, Buffer.alloc(0), limits, budget);
      if (stat.size > limits.maxFileBytes || budget.used + stat.size > limits.maxTotalBytes) {
        const counted = await this.countLines(absolute);
        const file = addedFileDiff(rel, null, limits, budget);
        file.binary = counted.binary;
        file.tooLarge = !counted.binary;
        file.insertions = counted.lines;
        return file;
      }
      return addedFileDiff(rel, await fs.readFile(absolute), limits, budget);
    } catch {
      // Gone between the listing and the read.
      return addedFileDiff(rel, Buffer.alloc(0), limits, budget);
    }
  }

  private async collectDiff(
    repo: Repo,
    scope: DiffScope,
    only: string | null,
    limits: DiffLimits,
  ): Promise<FileDiff[]> {
    const target = await this.diffTarget(repo, scope);
    const budget: DiffBudget = { used: 0 };
    const pathspecs: string[] = [];
    if (only) {
      pathspecs.push(only);
      // A rename is only recognised when git sees both of its paths, so the
      // old name has to be asked for along with the new one.
      const relative = repo.prefix ? ['--relative'] : [];
      const names = await this.exec(repo, ['diff', '--name-status', '-z', '-M', ...relative, ...target, '--']);
      const source = parseNameStatusZ(names.stdout).find((entry) => entry.path === only)?.oldPath;
      if (source) pathspecs.push(source);
    }

    let files = await this.trackedDiffs(repo, target, pathspecs, limits, budget);
    if (only) files = files.filter((file) => covers(only, file.path));
    if (scope !== 'staged') files = files.concat(await this.untrackedDiffs(repo, only, limits, budget));
    return files.sort((a, b) => (a.path < b.path ? -1 : a.path > b.path ? 1 : 0));
  }

  async diff(workspaceId: Id, scope: DiffScope, requestedPath?: string): Promise<FileDiff[]> {
    const repo = await this.openRepo(this.ctx.db.workspaces.require(workspaceId));
    if (!repo) return [];
    const only = requestedPath ? await clientPath(repo.cwd, requestedPath) : null;
    return this.collectDiff(repo, scope, only, DEFAULT_DIFF_LIMITS);
  }

  // -------------------------------------------------------------------------
  // Review actions
  // -------------------------------------------------------------------------

  private clientPaths(repo: Repo, paths: string[]): Promise<string[]> {
    return Promise.all(paths.map((input) => clientPath(repo.cwd, input))).then((all) => [...new Set(all)]);
  }

  async stage(workspaceId: Id, paths: string[]): Promise<GitStatus> {
    return this.mutation(workspaceId, async (repo) => {
      const targets = await this.clientPaths(repo, paths);
      for (const batch of chunk(targets, PATH_BATCH)) {
        // -A so that a deleted file is staged as a deletion.
        await this.change(repo, ['--literal-pathspecs', 'add', '-A', '--', ...batch]);
      }
    });
  }

  async unstage(workspaceId: Id, paths: string[]): Promise<GitStatus> {
    return this.mutation(workspaceId, async (repo) => {
      const targets = new Set(await this.clientPaths(repo, paths));
      const { entries } = await this.readEntries(repo);
      for (const entry of entries) {
        // Unstaging only the new name of a rename would leave the old one staged as deleted.
        if (entry.index === 'renamed' && entry.oldPath && [...targets].some((t) => covers(t, entry.path))) {
          targets.add(entry.oldPath);
        }
      }
      for (const batch of chunk([...targets], PATH_BATCH)) {
        // Works before the first commit too, unlike "restore --staged".
        await this.change(repo, ['--literal-pathspecs', 'reset', '-q', '--', ...batch]);
      }
    });
  }

  async discard(workspaceId: Id, paths: string[]): Promise<GitStatus> {
    return this.mutation(workspaceId, async (repo) => {
      const targets = await this.clientPaths(repo, paths);
      const { entries } = await this.readEntries(repo);

      // Everything is decided per changed path that git itself reported, so
      // nothing outside the listed paths can be touched.
      const restore = new Set<string>();
      const unstageOnly = new Set<string>();
      const remove = new Set<string>();
      const untracked = new Set<string>();
      const untrackedNow = new Set(entries.filter((e) => e.worktree === 'untracked').map((e) => e.path));
      for (const entry of entries) {
        if (!targets.some((target) => covers(target, entry.path))) continue;
        if (entry.worktree === 'untracked') {
          if (!entry.path.endsWith('/')) untracked.add(entry.path);
          continue;
        }
        if (entry.inHead) restore.add(entry.path);
        else remove.add(entry.path);
        if (entry.oldPath) {
          // Undoing a rename brings the old name back. If a new, untracked file
          // took that name in the meantime it was not listed, so it keeps its
          // content and only the index goes back.
          if (untrackedNow.has(entry.oldPath)) unstageOnly.add(entry.oldPath);
          else restore.add(entry.oldPath);
        }
      }

      for (const batch of chunk([...restore], PATH_BATCH)) {
        await this.change(repo, ['--literal-pathspecs', 'checkout', '-q', 'HEAD', '--', ...batch]);
      }
      for (const batch of chunk([...unstageOnly], PATH_BATCH)) {
        await this.change(repo, ['--literal-pathspecs', 'reset', '-q', '--', ...batch]);
      }
      // Paths HEAD does not have (staged additions, the new name of a rename) go away entirely.
      for (const batch of chunk([...remove], PATH_BATCH)) {
        await this.change(repo, ['--literal-pathspecs', 'rm', '-f', '-q', '--ignore-unmatch', '--', ...batch]);
      }
      for (const rel of untracked) await this.deleteUntracked(repo, rel);
    });
  }

  private async deleteUntracked(repo: Repo, rel: string): Promise<void> {
    await clientPath(repo.cwd, rel);
    const absolute = path.join(repo.cwd, rel);
    try {
      await fs.rm(absolute, { force: true });
    } catch {
      throw conflict(`Could not delete ${rel}`, 'delete_failed');
    }
    // Tidy up folders the file leaves empty. rmdir refuses anything that still has content.
    let dir = path.dirname(absolute);
    while (dir !== repo.cwd && dir.startsWith(repo.cwd + path.sep)) {
      try {
        await fs.rmdir(dir);
      } catch {
        break;
      }
      dir = path.dirname(dir);
    }
  }

  async commit(workspaceId: Id, body: CommitBody): Promise<GitStatus> {
    // Checked before anything is staged, so a refused commit leaves the index alone.
    if (!body.message.trim()) throw conflict('The commit message is empty', 'empty_message');
    return this.mutation(workspaceId, async (repo) => {
      if (body.all) await this.change(repo, ['add', '-A', '--', '.']);
      const staged = await this.exec(repo, ['diff', '--cached', '--quiet']);
      if (staged.code === 0) {
        // Concluding a merge is a commit even when its result equals HEAD.
        const merging = await this.exec(repo, ['rev-parse', '--verify', '--quiet', 'MERGE_HEAD']);
        if (merging.code !== 0) throw conflict('Nothing is staged to commit', 'nothing_staged');
      }
      // The message travels on stdin exactly as written: no trailer, no sign-off.
      await this.change(repo, ['commit', '-q', '-F', '-'], {
        input: body.message,
        timeoutMs: SLOW_TIMEOUT_MS,
        // Hooks start programs of their own, which must not outlive a stopped commit.
        group: true,
      });
      if (body.push) {
        try {
          await this.pushBranch(repo, (await this.readEntries(repo)).header);
        } catch (err) {
          if (err instanceof HttpError) {
            throw conflict(`The commit was created, but the push failed: ${err.message}`, 'push_failed');
          }
          throw err;
        }
      }
    });
  }

  private async remotes(repo: Repo): Promise<string[]> {
    const res = await this.exec(repo, ['remote']);
    return res.code === 0 ? res.stdout.split('\n').filter(Boolean) : [];
  }

  private async defaultRemote(repo: Repo): Promise<string | null> {
    const remotes = await this.remotes(repo);
    if (remotes.includes('origin')) return 'origin';
    return remotes.length === 1 ? (remotes[0] ?? null) : null;
  }

  private async pushBranch(repo: Repo, header: BranchHeader): Promise<void> {
    if (!header.branch) throw conflict('Check out a branch before pushing', 'detached_head');
    let args = ['push'];
    if (!tracksOwnBranch(header)) {
      const remote = await this.defaultRemote(repo);
      if (!remote) throw conflict('This repository has no remote named origin to push to', 'no_remote');
      args = ['push', '-u', remote, header.branch];
    }
    // Its own process group: the transport (ssh, a credential helper) ends with it.
    await this.change(repo, args, { timeoutMs: SLOW_TIMEOUT_MS, group: true }, 'push_failed');
  }

  async push(workspaceId: Id): Promise<GitStatus> {
    return this.mutation(workspaceId, async (repo) => {
      await this.pushBranch(repo, (await this.readEntries(repo)).header);
    });
  }

  async pull(workspaceId: Id): Promise<GitStatus> {
    return this.mutation(workspaceId, async (repo) => {
      await this.change(repo, ['pull', '--ff-only'], { timeoutMs: SLOW_TIMEOUT_MS, group: true }, 'pull_failed');
    });
  }

  // -------------------------------------------------------------------------
  // Finishing a branch: update from the base, merge into the base
  // -------------------------------------------------------------------------

  /** The base branch under its local name: "origin/main" becomes "main". */
  private async localBaseName(repo: Repo, base: string): Promise<string> {
    const slash = base.indexOf('/');
    if (slash === -1) return base;
    const remotes = await this.remotes(repo);
    return remotes.includes(base.slice(0, slash)) ? base.slice(slash + 1) : base;
  }

  /** What has to hold before a branch can be rebased or merged. Returns the branch and its base. */
  private async finishPreflight(repo: Repo, verb: string): Promise<{ branch: string; base: string; local: string }> {
    const { header, entries } = await this.readEntries(repo);
    if (!header.branch) throw conflict(`Check out a branch before ${verb}`, 'detached_head');
    const base = this.baseBranch(repo.workspace);
    if (!base) throw conflict('This workspace has no base branch', 'no_base_branch');
    const local = await this.localBaseName(repo, base);
    if (header.branch === local) throw conflict(`This is the ${local} branch itself`, 'on_base_branch');
    if (hasTrackedChanges(entries)) {
      throw conflict('Commit or discard the changes in the working tree first', 'worktree_dirty');
    }
    return { branch: header.branch, base, local };
  }

  /** Put the commits of this branch on top of the newest base. Conflicts undo the rebase and are reported. */
  async rebase(workspaceId: Id): Promise<GitStatus> {
    return this.mutation(workspaceId, async (repo) => {
      const { base, local } = await this.finishPreflight(repo, 'updating it');
      const [ref] = await this.baseRefs(repo, base);
      if (!ref) throw conflict(`The base branch ${local} does not exist in this repository`, 'no_base_branch');
      const res = await this.exec(repo, ['rebase', ref], { timeoutMs: SLOW_TIMEOUT_MS, group: true });
      if (res.code === 0) return;
      await this.exec(repo, ['rebase', '--abort'], { timeoutMs: WRITE_TIMEOUT_MS });
      const said = failureText(res, 'git rebase failed');
      // git names the conflicting files on stdout and the failed commit on stderr; either tells the story.
      if (/conflict/i.test(res.stdout + res.stderr)) {
        throw conflict(
          `The rebase ran into conflicts and was undone. Ask the agent to merge ${local} and resolve them.`,
          'rebase_conflict',
        );
      }
      throw conflict(said, 'rebase_failed');
    });
  }

  /** Folder where a branch is checked out, from the repository's own list of checkouts. */
  private async checkoutOf(repo: Repo, branch: string): Promise<string | null> {
    const res = await this.exec(repo, ['worktree', 'list', '--porcelain']);
    if (res.code !== 0) return null;
    const found = parseWorktreeList(res.stdout).find((entry) => entry.branch === branch);
    return found?.path ?? null;
  }

  /**
   * Bring the work of this branch into its base branch. The merge happens in
   * the folder where the base is checked out (usually the project itself),
   * which has to be clean. A base that is checked out nowhere can only be
   * fast-forwarded.
   */
  async mergeIntoBase(workspaceId: Id, body: MergeIntoBaseBody): Promise<GitStatus> {
    const strategy = body.strategy ?? 'merge';
    return this.mutation(workspaceId, async (repo) => {
      const { branch, base, local } = await this.finishPreflight(repo, 'merging it');
      const refs = await this.baseRefs(repo, base);
      if (!refs.includes(`refs/heads/${local}`)) {
        throw conflict(`${local} exists only on the remote here. Open a pull request instead.`, 'base_remote_only');
      }
      const counts = await this.baseCounts(repo, local);
      if (counts.ahead === 0) throw conflict(`${local} already has everything from ${branch}`, 'nothing_to_merge');
      if (strategy === 'ff' && counts.behind > 0) {
        throw conflict(`${local} has moved on. Update from ${local} first, or merge with a merge commit.`, 'not_fast_forward');
      }

      const message =
        body.message?.trim() || (strategy === 'squash' ? `Squash branch '${branch}' into ${local}` : `Merge branch '${branch}' into ${local}`);
      const checkout = await this.checkoutOf(repo, local);
      if (!checkout) {
        if (strategy !== 'ff') {
          throw conflict(`${local} is not checked out in any folder, so only a fast-forward is possible`, 'base_not_checked_out');
        }
        // Moves the ref without a working tree. Refuses anything but a fast-forward on its own.
        await this.change(repo, ['fetch', '.', `${branch}:${local}`], {}, 'merge_failed');
        return;
      }

      const target: Repo = { workspace: repo.workspace, cwd: checkout, prefix: '' };
      const targetWorkspace = this.ctx.db.workspaces.find((candidate) => candidate.path === checkout);
      const merge = async () => {
        const state = await this.readEntries(target);
        if (state.header.branch !== local) throw conflict(`${local} is no longer checked out where it was`, 'base_moved');
        if (hasTrackedChanges(state.entries)) {
          throw conflict(`The folder where ${local} is checked out has uncommitted changes. Commit or discard them first.`, 'base_dirty');
        }
        const args =
          strategy === 'ff'
            ? ['merge', '--ff-only', branch]
            : strategy === 'squash'
              ? ['merge', '--squash', branch]
              : ['merge', '--no-ff', '-m', message, branch];
        const res = await this.exec(target, args, { timeoutMs: SLOW_TIMEOUT_MS, group: true });
        if (res.code !== 0) {
          // A merge commit in progress aborts; a squash that stopped halfway only has index changes to drop.
          await this.exec(target, ['merge', '--abort']);
          await this.exec(target, ['reset', '--merge']);
          const said = failureText(res, 'git merge failed');
          if (/conflict/i.test(res.stdout + res.stderr)) {
            throw conflict(`The merge ran into conflicts and was undone. Update from ${local} first and resolve them there.`, 'merge_conflict');
          }
          throw conflict(said, 'merge_failed');
        }
        if (strategy === 'squash') {
          await this.change(target, ['commit', '-q', '-F', '-'], { input: message, timeoutMs: SLOW_TIMEOUT_MS, group: true });
        }
      };
      // The base checkout is usually a workspace of its own: hold its lock too, so nothing else writes there meanwhile.
      if (targetWorkspace && targetWorkspace.id !== workspaceId) await this.locked(targetWorkspace.id, merge);
      else await merge();
      if (targetWorkspace && targetWorkspace.id !== workspaceId) void this.refreshSummary(targetWorkspace.id);
    });
  }

  // -------------------------------------------------------------------------
  // GitHub (through the gh CLI)
  // -------------------------------------------------------------------------

  private ghRun(repo: Repo, args: string[], timeoutMs: number): Promise<RunResult> {
    return run(this.gh, args, {
      cwd: repo.cwd,
      env: { ...this.ctx.env, GH_PROMPT_DISABLED: '1', GH_NO_UPDATE_NOTIFIER: '1' },
      timeoutMs,
      signal: this.abort.signal,
      group: true,
    });
  }

  /** Never throws: any trouble with gh simply means "no pull request known". */
  private async lookupPullRequest(repo: Repo): Promise<PullRequest | null> {
    try {
      // Without a remote there is nowhere a pull request could live, so gh is not even asked.
      if ((await this.remotes(repo)).length === 0) return null;
      const res = await this.ghRun(
        repo,
        ['pr', 'view', '--json', 'number,url,state,title,statusCheckRollup'],
        this.ghTimeoutMs,
      );
      if (res.code !== 0) return null;
      const data = JSON.parse(res.stdout) as Partial<PullRequest> & { statusCheckRollup?: unknown };
      if (typeof data.number !== 'number' || typeof data.url !== 'string') return null;
      return {
        number: data.number,
        url: data.url,
        state: String(data.state ?? ''),
        title: String(data.title ?? ''),
        checks: rollupChecks(data.statusCheckRollup),
      };
    } catch {
      return null;
    }
  }

  private pullRequestFor(repo: Repo, branch: string | null, force = false): Promise<PullRequest | null> {
    if (!branch) return Promise.resolve(null);
    const id = repo.workspace.id;
    let slot = this.prCache.get(id);
    if (!slot || slot.branch !== branch) {
      slot = { branch, at: 0, value: null, loaded: false, pending: null };
      this.prCache.set(id, slot);
    }
    const entry = slot;
    if (!force && entry.loaded && Date.now() - entry.at < this.prCacheMs) return Promise.resolve(entry.value);
    if (!force && entry.pending) return entry.loaded ? Promise.resolve(entry.value) : entry.pending;

    const stale = entry.loaded ? entry.value : undefined;
    const pending: Promise<PullRequest | null> = this.lookupPullRequest(repo).then((value) => {
      // A newer lookup took over while this one was on its way.
      if (entry.pending !== pending) return value;
      entry.pending = null;
      entry.value = value;
      entry.at = Date.now();
      entry.loaded = true;
      return value;
    });
    entry.pending = pending;
    if (force || stale === undefined) return pending;

    // An old answer now beats a fresh one in a second. The lookup finishes in
    // the background and tells clients when the answer turned out different.
    void pending.then((value) => {
      if (this.stopped || this.prCache.get(id) !== entry || samePullRequest(stale, value)) return;
      this.ctx.bus.publish({ type: 'git.changed', workspaceId: id });
    });
    return Promise.resolve(stale);
  }

  async createPullRequest(workspaceId: Id, body: CreatePullRequestBody): Promise<GitStatus> {
    const notSignedIn = 'The GitHub CLI is not signed in. Run "gh auth login" in a terminal, then try again.';
    return this.mutation(workspaceId, async (repo) => {
      const { header } = await this.readEntries(repo);
      if (!header.branch) throw conflict('Check out a branch before opening a pull request', 'detached_head');

      // Asked before pushing, so a machine without gh does not publish a branch for nothing.
      let auth: RunResult;
      try {
        auth = await this.ghRun(repo, ['auth', 'status'], 15_000);
      } catch {
        throw conflict(
          `The GitHub CLI (gh) is not installed. Install it and run "gh auth login" to open pull requests from ${PRODUCT_NAME}.`,
          'gh_missing',
        );
      }
      if (auth.code !== 0 && /not logged in/i.test(auth.stdout + auth.stderr)) {
        throw conflict(notSignedIn, 'gh_not_authenticated');
      }

      if (!tracksOwnBranch(header) || header.ahead > 0) await this.pushBranch(repo, header);

      const args = ['pr', 'create', `--title=${body.title}`, `--body=${body.body}`];
      if (body.draft) args.push('--draft');
      if (body.base) {
        // A workspace's base branch may be recorded as "origin/main". GitHub wants the bare name.
        const remote = (await this.remotes(repo)).find((name) => body.base?.startsWith(`${name}/`));
        args.push(`--base=${remote ? body.base.slice(remote.length + 1) : body.base}`);
      }
      const res = await this.ghRun(repo, args, WRITE_TIMEOUT_MS);
      if (res.code !== 0) {
        const said = failureText(res, 'gh pr create failed');
        if (/gh auth login|not logged in/i.test(said)) throw conflict(notSignedIn, 'gh_not_authenticated');
        throw conflict(said, 'gh_failed');
      }

      await this.pullRequestFor(repo, header.branch, true);
      // A pull request is not part of the workspace summary, so the refresh alone would not announce it.
      this.ctx.bus.publish({ type: 'git.changed', workspaceId });
    });
  }

  // -------------------------------------------------------------------------
  // Commit message suggestion
  // -------------------------------------------------------------------------

  async suggestCommit(workspaceId: Id): Promise<{ message: string }> {
    const repo = await this.requireRepo(workspaceId);
    let files = await this.collectDiff(repo, 'staged', null, SUGGEST_LIMITS);
    if (files.length === 0) files = await this.collectDiff(repo, 'working', null, SUGGEST_LIMITS);
    if (files.length === 0) throw conflict('There are no changes to describe', 'nothing_to_commit');

    const fallback = fallbackCommitMessage(files);
    try {
      const answer = await this.ctx.services.sessions.oneShot({
        cwd: repo.cwd,
        prompt: buildCommitPrompt(files),
        timeoutMs: SUGGEST_TIMEOUT_MS,
      });
      return { message: cleanSuggestedMessage(String(answer ?? '')) || fallback };
    } catch (err) {
      log.debug('Commit message suggestion failed, falling back to file names', err);
      return { message: fallback };
    }
  }

  // -------------------------------------------------------------------------
  // Workspace summary
  // -------------------------------------------------------------------------

  /**
   * Safe to call as often as anyone likes: while one refresh runs, every
   * further call for the same workspace shares a single follow-up run.
   */
  refreshSummary(workspaceId: Id): Promise<void> {
    const slot = this.refreshes.get(workspaceId);
    if (!slot) return this.startRefresh(workspaceId);
    // The running refresh may already have read git, so it cannot stand in for a call made now.
    slot.trailing ??= slot.running.then(() => this.refreshSummary(workspaceId));
    return slot.trailing;
  }

  private startRefresh(workspaceId: Id): Promise<void> {
    const slot: RefreshSlot = { running: Promise.resolve(), trailing: null };
    slot.running = this.computeSummary(workspaceId)
      .catch((err) => log.debug(`Git summary refresh failed for ${workspaceId}`, err))
      .finally(() => {
        if (this.refreshes.get(workspaceId) === slot) this.refreshes.delete(workspaceId);
      });
    this.refreshes.set(workspaceId, slot);
    return slot.running;
  }

  private async computeSummary(workspaceId: Id): Promise<void> {
    const workspace = this.ctx.db.workspaces.get(workspaceId);
    if (!workspace) return;
    const repo = await this.openRepo(workspace);

    let next: SummaryCore | null = null;
    let signature = 'none';
    if (repo) {
      const state = await this.readWorkingState(repo);
      const paths = [...new Set(state.changes.map((change) => change.path))];
      next = {
        branch: state.header.branch,
        ahead: state.header.ahead,
        behind: state.header.behind,
        changedFiles: paths.length,
        insertions: state.changes.reduce((sum, change) => sum + change.insertions, 0),
        deletions: state.changes.reduce((sum, change) => sum + change.deletions, 0),
        hasUpstream: state.header.upstream !== null,
      };
      // Size and time of each changed file: an edit that keeps the line
      // counts the same still has to reach an open diff view.
      const stamps = await mapLimit(paths.slice(0, MAX_STAMPED_FILES), 16, (rel) =>
        fs.lstat(path.join(repo.cwd, rel)).then(
          (stat) => `${stat.size}:${Math.round(stat.mtimeMs)}`,
          () => '-',
        ),
      );
      signature = createHash('sha1')
        .update(JSON.stringify([state.header, state.changes, stamps]))
        .digest('hex');
    }

    // Read again: the record may have changed, or gone, while git was running.
    const current = this.ctx.db.workspaces.get(workspaceId);
    if (!current) return;
    const previous = this.signatures.get(workspaceId);
    this.signatures.set(workspaceId, signature);

    const recordChanged = !sameSummary(current.git, next);
    if (recordChanged) {
      this.ctx.db.workspaces.update(workspaceId, { git: next ? { ...next, updatedAt: Date.now() } : null });
    }
    if (recordChanged || (previous !== undefined && previous !== signature)) {
      this.ctx.bus.publish({ type: 'git.changed', workspaceId });
    }
  }
}
