import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { PRODUCT_NAME, type CreateWorkspaceBody, type Id, type Project, type RemoveWorkspaceBody, type Session, type Workspace } from '@pod/protocol';
import type { AppContext, WorktreeService } from '../../core/context.ts';
import { createLogger } from '../../core/log.ts';
import { badRequest, conflict, errorMessage } from '../../util/errors.ts';
import { run } from '../../util/exec.ts';
import { newId, slugify } from '../../util/ids.ts';
import { expandHome, resolveInside } from '../../util/paths.ts';
import { randomWorkspaceName } from './names.ts';
import { Repo, gitMessage, isDirectory, pathExists } from './repo.ts';
import {
  createProjectSchema,
  createWorkspaceSchema,
  normalizeCopyList,
  normalizeCopyPath,
  parseBody,
  removeWorkspaceSchema,
  updateProjectSchema,
} from './schemas.ts';

const log = createLogger('projects');

/** Dependency installs on a cold cache take a while; this only catches a hung script. */
const SETUP_TIMEOUT_MS = 30 * 60_000;
const SETUP_LOG_CHARS = 4000;
/** Checking out a large repository (or its LFS files) is slow but finite. */
const WORKTREE_TIMEOUT_MS = 5 * 60_000;
const RECONCILE_BATCH = 6;
/** Shown wherever a chat without a project still needs a name, e.g. the inbox. */
const CHATS_PROJECT_NAME = 'Chats';
const INTERRUPTED_NOTE = `Interrupted because ${PRODUCT_NAME} restarted before the setup script finished.`;

function tail(text: string, max: number): string {
  return text.length > max ? text.slice(-max) : text;
}

/** Runs tasks that share a key one after another, in arrival order. */
class KeyedQueue {
  private readonly tails = new Map<string, Promise<void>>();

  run<T>(key: string, task: () => Promise<T>): Promise<T> {
    const previous = this.tails.get(key) ?? Promise.resolve();
    const result = previous.then(task);
    const settled = result.then(
      () => undefined,
      () => undefined,
    );
    this.tails.set(key, settled);
    void settled.then(() => {
      if (this.tails.get(key) === settled) this.tails.delete(key);
    });
    return result;
  }
}

/**
 * Projects and their workspaces. Git is the source of truth for what a
 * worktree contains; this class only decides names and paths, records the
 * result and cleans up records. It never deletes user files itself: the only
 * thing that removes a folder is `git worktree remove`, which refuses to
 * throw away uncommitted work unless told to.
 */
export class ProjectsService implements WorktreeService {
  private readonly repo: Repo;
  /** Per-project queue: name picking and git worktree commands must not interleave. */
  private readonly queue = new KeyedQueue();
  private readonly mainInFlight = new Map<Id, Promise<Workspace>>();
  /** Workspaces whose setup script was started by this process and has not finished. */
  /** Setup scripts in flight, each with the handle that ends it. */
  private readonly runningSetups = new Map<Id, AbortController>();
  private stopped = false;

  constructor(private readonly ctx: AppContext) {
    this.repo = new Repo(ctx.env);
  }

  // -------------------------------------------------------------------------
  // Projects
  // -------------------------------------------------------------------------

  async addProject(input: unknown): Promise<Project> {
    const body = parseBody(createProjectSchema, input);
    const dir = await this.resolveProjectDir(body.path);

    // Two quick clicks on "Add" must not register the same folder twice.
    return this.queue.run(`path:${dir}`, async () => {
      // The chats project shares the home folder, but it is not a folder the user added.
      const existing = this.ctx.db.projects.find((p) => p.path === dir && !p.isChats);
      if (existing) return existing;

      const isGitRepo = await this.repo.isRepoRoot(dir);
      const now = Date.now();
      const project: Project = {
        id: newId('prj'),
        name: body.name || path.basename(dir) || dir,
        path: dir,
        isGitRepo,
        defaultBranch: isGitRepo ? await this.repo.defaultBranch(dir) : null,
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
        checkCommand: null,
        copyOnCreate: [],
      };
      this.ctx.db.projects.upsert(project);
      const main = await this.ensureMainWorkspace(project.id);
      this.refreshSummaries([main.id]);
      return project;
    });
  }

  /** The project of a folder, added when Pod does not know it yet. */
  async ensureProject(dir: string): Promise<Project> {
    const existing = this.ctx.db.projects.find((p) => p.path === dir && !p.isChats);
    return existing ?? this.addProject({ path: dir });
  }

  /**
   * The home of chats started without a project. It is a normal project
   * record pointing at the home folder, so sessions, transcripts and the
   * files panel all keep working, but no part of the interface offers it as
   * a folder to run work in.
   */
  async ensureChatsProject(): Promise<Project> {
    const existing = this.ctx.db.projects.find((p) => p.isChats);
    if (existing) return existing;

    return this.queue.run('chats', async () => {
      const again = this.ctx.db.projects.find((p) => p.isChats);
      if (again) return again;
      const now = Date.now();
      const project: Project = {
        id: newId('prj'),
        name: CHATS_PROJECT_NAME,
        path: os.homedir(),
        isGitRepo: false,
        defaultBranch: null,
        createdAt: now,
        lastActivityAt: now,
        collapsed: false,
        showAll: true,
        defaultModel: null,
        defaultEffort: null,
        defaultPermissionMode: null,
        isAutomation: false,
        isChats: true,
        setupScript: null,
        checkCommand: null,
        copyOnCreate: [],
      };
      this.ctx.db.projects.upsert(project);
      await this.ensureMainWorkspace(project.id);
      return project;
    });
  }

  updateProject(id: Id, input: unknown): Project {
    const project = this.ctx.db.projects.require(id);
    const body = parseBody(updateProjectSchema, input);

    const patch: Partial<Project> = {};
    if (body.name !== undefined) patch.name = body.name;
    if (body.collapsed !== undefined) patch.collapsed = body.collapsed;
    if (body.showAll !== undefined) patch.showAll = body.showAll;
    if (body.defaultModel !== undefined) patch.defaultModel = body.defaultModel;
    if (body.defaultEffort !== undefined) patch.defaultEffort = body.defaultEffort;
    if (body.defaultPermissionMode !== undefined) patch.defaultPermissionMode = body.defaultPermissionMode;
    if (body.defaultAntigravityModel !== undefined) patch.defaultAntigravityModel = body.defaultAntigravityModel;
    if (body.defaultAntigravityEffort !== undefined) patch.defaultAntigravityEffort = body.defaultAntigravityEffort;
    if (body.setupScript !== undefined) patch.setupScript = body.setupScript?.trim() || null;
    if (body.checkCommand !== undefined) patch.checkCommand = body.checkCommand?.trim() || null;
    if (body.copyOnCreate !== undefined) patch.copyOnCreate = normalizeCopyList(body.copyOnCreate);
    if (body.reviewAfterTurn !== undefined) patch.reviewAfterTurn = body.reviewAfterTurn;
    if (body.promptTemplates !== undefined) {
      patch.promptTemplates = body.promptTemplates.map((template) => ({
        id: template.id || newId('tpl'),
        name: template.name,
        text: template.text,
      }));
    }

    if (Object.keys(patch).length === 0) return project;
    return this.ctx.db.projects.update(id, patch);
  }

  /** Forget a project and everything Pod recorded about it. Nothing on disk is touched. */
  async deleteProject(id: Id): Promise<void> {
    this.ctx.db.projects.require(id);
    await this.queue.run(id, async () => {
      if (!this.ctx.db.projects.get(id)) return;
      const workspaces = this.ctx.db.workspaces.filter((w) => w.projectId === id);
      const sessions = this.ctx.db.sessions.filter((s) => s.projectId === id);

      await this.stopSessions(sessions);
      for (const workspace of workspaces) this.closeTerminals(workspace.id);

      // The project's automations go next, so there is no point in detaching them first.
      await this.forgetSessions(sessions, { detachAutomations: false });
      for (const automation of this.ctx.db.automations.filter((a) => a.projectId === id)) {
        this.ctx.db.automations.remove(automation.id);
      }
      for (const workspace of workspaces) this.ctx.db.workspaces.remove(workspace.id);
      this.ctx.db.projects.remove(id);
    });
  }

  async listBranches(id: Id): Promise<{ current: string | null; branches: string[] }> {
    const project = this.ctx.db.projects.require(id);
    if (!project.isGitRepo) return { current: null, branches: [] };
    return this.repo.listBranches(project.path);
  }

  // -------------------------------------------------------------------------
  // Workspaces
  // -------------------------------------------------------------------------

  async ensureMainWorkspace(projectId: Id): Promise<Workspace> {
    const project = this.ctx.db.projects.require(projectId);
    const existing = this.findMain(projectId);
    if (existing) return existing;

    // Callers race here when a project is opened from two places at once. Everything up
    // to this point runs without yielding, so the second caller always finds the first.
    const pending = this.mainInFlight.get(projectId);
    if (pending) return pending;

    const created = (async () => {
      const branch = project.isGitRepo ? await this.repo.currentBranch(project.path) : null;
      const again = this.findMain(projectId);
      if (again) return again;
      return this.ctx.db.workspaces.upsert({
        id: newId('wsp'),
        projectId,
        name: 'main',
        kind: 'main',
        path: project.path,
        branch,
        baseBranch: null,
        createdAt: Date.now(),
        archivedAt: null,
        git: null,
        setup: { state: 'none' },
      });
    })().finally(() => this.mainInFlight.delete(projectId));
    this.mainInFlight.set(projectId, created);
    return created;
  }

  async createWorkspace(projectId: Id, input: CreateWorkspaceBody): Promise<Workspace> {
    const body = parseBody(createWorkspaceSchema, input);
    this.ctx.db.projects.require(projectId);

    return this.queue.run(projectId, async () => {
      const project = this.ctx.db.projects.require(projectId);
      if (!project.isGitRepo) {
        throw conflict('Worktrees need a git repository, and this project is a plain folder', 'not_a_git_repo');
      }
      if (!(await isDirectory(project.path))) {
        throw conflict('The project folder no longer exists', 'project_missing');
      }

      const settings = this.ctx.db.settings;
      const root = expandHome(settings.worktreeRoot.trim());
      if (!path.isAbsolute(root)) {
        throw conflict('The worktree folder in Settings must be an absolute path', 'invalid_worktree_root');
      }
      const parent = path.join(root, slugify(project.name, 'project'));
      await fs.mkdir(parent, { recursive: true });
      const parentReal = await fs.realpath(parent);

      // A folder deleted by hand leaves a stale registration that would block reusing its name.
      await this.repo.exec(project.path, ['worktree', 'prune']);

      const name = await this.pickName(project, body.name, parentReal, !body.existingBranch);
      const target = path.join(parentReal, name);

      let args: string[];
      let branch: string | null;
      let baseBranch: string | null;

      if (body.existingBranch) {
        const checkout = await this.resolveExistingBranch(project.path, body.existingBranch);
        // "origin/-x" passes the body check but would hand git an option once the remote is stripped.
        if (checkout.branch.startsWith('-')) throw badRequest('existingBranch: must not start with a dash');
        args = checkout.track
          ? ['worktree', 'add', '--track', '-b', checkout.branch, target, checkout.track]
          : ['worktree', 'add', target, checkout.branch];
        branch = checkout.branch;
        // The base of somebody else's branch is a guess: the default branch, unless it is that branch.
        const base = body.baseBranch ?? project.defaultBranch;
        baseBranch = null;
        if (base && base !== checkout.branch) {
          baseBranch = (await this.resolveStartPoint(project.path, base)) ?? base;
        }
      } else {
        branch = `${settings.branchPrefix}${name}`;
        let startPoint = 'HEAD';
        baseBranch = null;
        if (body.baseBranch) {
          // An explicit base that git cannot find should fail loudly, with git's words.
          startPoint = (await this.resolveStartPoint(project.path, body.baseBranch)) ?? body.baseBranch;
          baseBranch = startPoint;
        } else if (project.defaultBranch) {
          const resolved = await this.resolveStartPoint(project.path, project.defaultBranch);
          if (resolved) {
            startPoint = resolved;
            baseBranch = resolved;
          }
        }
        if (startPoint === 'HEAD') baseBranch = await this.repo.currentBranch(project.path);
        // Without --no-track a branch cut from origin/main would claim origin/main as its
        // upstream, and the UI would show unpublished work as already pushed.
        args = ['worktree', 'add', '--no-track', '-b', branch, target, startPoint];
      }

      const added = await this.repo.exec(project.path, args, WORKTREE_TIMEOUT_MS);
      if (added.code !== 0) throw conflict(gitMessage(added), 'git_failed');

      const workspacePath = await fs.realpath(target);
      await this.copyIntoWorktree(project, workspacePath);

      const script = project.setupScript?.trim() || null;
      const workspace = this.ctx.db.workspaces.upsert({
        id: newId('wsp'),
        projectId,
        name,
        kind: 'worktree',
        path: workspacePath,
        // Ask git what was really checked out: an "existing branch" may have been a tag or a commit.
        branch: (await this.repo.currentBranch(workspacePath)) ?? (body.existingBranch ? null : branch),
        baseBranch,
        createdAt: Date.now(),
        archivedAt: null,
        git: null,
        setup: { state: script ? 'running' : 'none' },
      });

      if (script) this.startSetup(workspace, project, script);
      this.refreshSummaries([workspace.id]);
      return workspace;
    });
  }

  async removeWorkspace(workspaceId: Id, input?: RemoveWorkspaceBody): Promise<void> {
    const body = parseBody(removeWorkspaceSchema, input);
    const force = body.force === true;
    const { projectId } = this.ctx.db.workspaces.require(workspaceId);

    await this.queue.run(projectId, async () => {
      const workspace = this.ctx.db.workspaces.require(workspaceId);
      if (workspace.kind === 'main') {
        throw conflict('The main workspace is the project itself and cannot be removed', 'main_workspace');
      }
      const project = this.ctx.db.projects.get(workspace.projectId);
      const repoPath = project && (await isDirectory(project.path)) ? project.path : null;
      const folderExists = await isDirectory(workspace.path);

      // Check before stopping anything: a refusal should leave the agents in the worktree running.
      if (folderExists && !force) {
        const status = await this.repo.exec(workspace.path, ['status', '--porcelain']);
        if (status.code === 0 && status.stdout.trim()) {
          throw conflict('This worktree has uncommitted changes. Remove it with force to discard them.', 'worktree_dirty');
        }
      }

      const sessions = this.ctx.db.sessions.filter((s) => s.workspaceId === workspace.id);
      await this.stopSessions(sessions);
      this.closeTerminals(workspace.id);

      if (folderExists && repoPath) {
        // A setup script still writing into the folder would fight the removal.
        this.runningSetups.get(workspace.id)?.abort();
        const args = ['worktree', 'remove', ...(force ? ['--force'] : []), workspace.path];
        const removed = await this.repo.exec(repoPath, args, WORKTREE_TIMEOUT_MS);
        if (removed.code !== 0) {
          const message = gitMessage(removed);
          if (/modified or untracked files/i.test(message)) throw conflict(message, 'worktree_dirty');
          // Git no longer knows the folder as a worktree: only our record is left to clean up.
          if (!/is not a working tree/i.test(message)) throw conflict(message, 'git_failed');
        }
      } else if (folderExists) {
        log.warn(`Repository of workspace ${workspace.name} is gone, leaving its folder in place`);
      }

      if (body.deleteBranch && workspace.branch && repoPath) {
        await this.deleteBranch(repoPath, workspace.branch, force, project?.defaultBranch ?? null);
      }

      await this.forgetSessions(sessions);
      this.ctx.db.workspaces.remove(workspace.id);
      if (repoPath) await this.repo.exec(repoPath, ['worktree', 'prune']);
    });
  }

  // -------------------------------------------------------------------------
  // Lifecycle
  // -------------------------------------------------------------------------

  /** Bring the records back in line with the disk after a restart. */
  async start(): Promise<void> {
    this.stopped = false;
    const projects = this.ctx.db.projects.all();
    const refresh: Id[] = [];
    // A few projects at a time: quick with a long project list, without a burst of git processes.
    for (let at = 0; at < projects.length; at += RECONCILE_BATCH) {
      const batch = projects.slice(at, at + RECONCILE_BATCH).map(async (project) => {
        try {
          return await this.queue.run(project.id, () => this.reconcileProject(project.id));
        } catch (err) {
          log.warn(`Could not reconcile project ${project.name}`, err);
          return [];
        }
      });
      for (const ids of await Promise.all(batch)) refresh.push(...ids);
    }
    this.refreshSummaries(refresh);
  }

  /**
   * Ends every setup script still running, together with whatever it started
   * (an install can have many children). Their results are dropped, and the
   * next start marks those workspaces as interrupted.
   */
  stop(): void {
    this.stopped = true;
    for (const controller of this.runningSetups.values()) controller.abort();
    this.runningSetups.clear();
  }

  private async reconcileProject(projectId: Id): Promise<Id[]> {
    let project = this.ctx.db.projects.get(projectId);
    if (!project) return [];

    // A missing folder (unplugged drive, moved repository) tells us nothing new about the project.
    const folderExists = await isDirectory(project.path);
    if (folderExists) {
      const patch: Partial<Project> = {};
      const isGitRepo = await this.repo.isRepoRoot(project.path);
      if (isGitRepo !== project.isGitRepo) patch.isGitRepo = isGitRepo;
      if (isGitRepo && !project.defaultBranch) {
        const detected = await this.repo.defaultBranch(project.path);
        if (detected) patch.defaultBranch = detected;
      } else if (!isGitRepo && project.defaultBranch) {
        patch.defaultBranch = null;
      }
      if (Object.keys(patch).length > 0) project = this.ctx.db.projects.update(projectId, patch);
    }

    const main = await this.ensureMainWorkspace(projectId);
    if (folderExists) {
      const branch = project.isGitRepo ? await this.repo.currentBranch(project.path) : null;
      if (branch !== main.branch) this.ctx.db.workspaces.update(main.id, { branch });
    }

    const live: Id[] = [];
    for (const workspace of this.ctx.db.workspaces.filter((w) => w.projectId === projectId)) {
      const patch: Partial<Workspace> = {};
      if (workspace.kind === 'worktree' && workspace.archivedAt === null && !(await isDirectory(workspace.path))) {
        // Keep the record: its sessions are still worth reading after the folder is gone.
        patch.archivedAt = Date.now();
      }
      if (workspace.setup.state === 'running' && !this.runningSetups.has(workspace.id)) {
        const previous = workspace.setup.log ? `${workspace.setup.log}\n` : '';
        patch.setup = { state: 'failed', log: tail(`${previous}${INTERRUPTED_NOTE}`, SETUP_LOG_CHARS) };
      }
      if (Object.keys(patch).length > 0) this.ctx.db.workspaces.update(workspace.id, patch);
      if (workspace.archivedAt === null && patch.archivedAt === undefined) live.push(workspace.id);
    }
    return live;
  }

  // -------------------------------------------------------------------------
  // Helpers
  // -------------------------------------------------------------------------

  private findMain(projectId: Id): Workspace | undefined {
    return this.ctx.db.workspaces.find((w) => w.projectId === projectId && w.kind === 'main');
  }

  private async resolveProjectDir(input: string): Promise<string> {
    const expanded = expandHome(input);
    if (!path.isAbsolute(expanded)) throw badRequest('The project path must be absolute', 'invalid_path');
    let real: string;
    try {
      real = await fs.realpath(path.resolve(expanded));
    } catch {
      throw badRequest('That folder does not exist', 'path_not_found');
    }
    if (!(await isDirectory(real))) throw badRequest('That path is a file, not a folder', 'not_a_directory');
    return real;
  }

  /** A free folder and branch name: the requested one with a counter, or a fresh random one. */
  private async pickName(
    project: Project,
    requested: string | undefined,
    parent: string,
    needsNewBranch: boolean,
  ): Promise<string> {
    const taken = new Set(this.ctx.db.workspaces.filter((w) => w.projectId === project.id).map((w) => w.name));
    const prefix = this.ctx.db.settings.branchPrefix;
    const isFree = async (name: string): Promise<boolean> => {
      if (taken.has(name)) return false;
      if (await pathExists(path.join(parent, name))) return false;
      return !(needsNewBranch && (await this.repo.branchExists(project.path, `${prefix}${name}`)));
    };
    const numbered = async (base: string): Promise<string | null> => {
      for (let n = 1; n <= 200; n++) {
        const candidate = n === 1 ? base : `${base}-${n}`;
        if (await isFree(candidate)) return candidate;
      }
      return null;
    };

    if (requested) {
      const name = await numbered(slugify(requested));
      if (name) return name;
    } else {
      for (let attempt = 0; attempt < 20; attempt++) {
        const candidate = randomWorkspaceName();
        if (await isFree(candidate)) return candidate;
      }
      const name = await numbered(randomWorkspaceName());
      if (name) return name;
    }
    throw conflict('Could not find a free name for the worktree, please choose another one', 'name_taken');
  }

  /**
   * The ref to branch from: a local branch when there is one, otherwise the
   * remote copy ("develop" -> "origin/develop"). Null when git knows neither.
   */
  private async resolveStartPoint(repoPath: string, name: string): Promise<string | null> {
    if (await this.repo.branchExists(repoPath, name)) return name;
    if (await this.repo.remoteBranchExists(repoPath, name)) return name;
    if (await this.repo.remoteBranchExists(repoPath, `origin/${name}`)) return `origin/${name}`;
    return null;
  }

  /**
   * How to check out a branch the user picked. A remote-only pick gets a local
   * tracking branch; checking out "origin/x" directly would leave the worktree
   * on a detached HEAD.
   */
  private async resolveExistingBranch(repoPath: string, name: string): Promise<{ branch: string; track: string | null }> {
    if (await this.repo.branchExists(repoPath, name)) return { branch: name, track: null };

    let remoteBranch: string | null = null;
    let local = name;
    if (await this.repo.remoteBranchExists(repoPath, name)) {
      remoteBranch = name;
      local = this.repo.stripRemote(name, await this.repo.remotes(repoPath));
    } else if (await this.repo.remoteBranchExists(repoPath, `origin/${name}`)) {
      remoteBranch = `origin/${name}`;
    }
    if (!remoteBranch) return { branch: name, track: null };
    if (await this.repo.branchExists(repoPath, local)) return { branch: local, track: null };
    return { branch: local, track: remoteBranch };
  }

  /**
   * Bring untracked essentials (.env files, local config) from the main
   * checkout into a fresh worktree. Existing files are left alone so a tracked
   * file never arrives modified. A failed entry is reported, not fatal: the
   * worktree itself is already usable.
   */
  private async copyIntoWorktree(project: Project, workspacePath: string): Promise<void> {
    const failed: string[] = [];
    for (const raw of project.copyOnCreate) {
      const entry = normalizeCopyPath(raw);
      if (!entry) continue;
      try {
        const source = await resolveInside(project.path, entry);
        if (!(await pathExists(source))) continue;
        const destination = await resolveInside(workspacePath, entry);
        await fs.mkdir(path.dirname(destination), { recursive: true });
        await fs.cp(source, destination, {
          recursive: true,
          force: false,
          errorOnExist: false,
          verbatimSymlinks: true,
          // Copy-on-write where the filesystem offers it: instant, and no extra disk used.
          mode: fs.constants.COPYFILE_FICLONE,
        });
      } catch (err) {
        failed.push(entry);
        log.warn(`Could not copy ${entry} into the new worktree`, errorMessage(err));
      }
    }
    if (failed.length > 0) {
      this.ctx.bus.publish({
        type: 'toast',
        level: 'warn',
        text: `Could not copy ${failed.join(', ')} into the new worktree`,
      });
    }
  }

  private startSetup(workspace: Workspace, project: Project, script: string): void {
    const controller = new AbortController();
    this.runningSetups.set(workspace.id, controller);
    void this.runSetup(workspace, project, script, controller.signal)
      .catch((err) => log.warn(`Setup script bookkeeping failed for ${workspace.name}`, err))
      .finally(() => {
        if (this.runningSetups.get(workspace.id) === controller) this.runningSetups.delete(workspace.id);
      });
  }

  private async runSetup(workspace: Workspace, project: Project, script: string, signal: AbortSignal): Promise<void> {
    let state: 'done' | 'failed' = 'failed';
    let output: string;
    try {
      // A login shell, so version managers and PATH additions from the user's profile apply.
      const res = await run(this.ctx.env.SHELL ?? '/bin/zsh', ['-lc', script], {
        cwd: workspace.path,
        env: {
          ...this.ctx.env,
          POD_PROJECT_PATH: project.path,
          POD_WORKSPACE_PATH: workspace.path,
          POD_WORKSPACE_NAME: workspace.name,
        },
        timeoutMs: SETUP_TIMEOUT_MS,
        signal,
        group: true,
      });
      output = [res.stdout, res.stderr].filter((part) => part.trim()).join('\n');
      if (res.code === 0) state = 'done';
      else if (res.code === 124) output += '\nThe setup script was stopped: it ran too long or printed too much.';
      else output += `\nThe setup script exited with code ${res.code}.`;
    } catch (err) {
      output = errorMessage(err);
    }

    // After shutdown the data directory may already be gone; the next start records the interruption.
    if (this.stopped || !this.ctx.db.workspaces.get(workspace.id)) return;
    this.ctx.db.workspaces.update(workspace.id, { setup: { state, log: tail(output.trim(), SETUP_LOG_CHARS) } });
    this.refreshSummaries([workspace.id]);
  }

  private async deleteBranch(repoPath: string, branch: string, force: boolean, defaultBranch: string | null): Promise<void> {
    let problem: string | null = null;
    if (branch === defaultBranch) {
      problem = 'it is the default branch of the project';
    } else {
      const res = await this.repo.exec(repoPath, ['branch', force ? '-D' : '-d', '--', branch]);
      if (res.code !== 0) problem = gitMessage(res);
    }
    if (problem) {
      // The worktree is already gone, so this cannot fail the request: tell the user instead.
      this.ctx.bus.publish({
        type: 'toast',
        level: 'warn',
        text: `Worktree removed, but branch ${branch} was kept: ${problem}`,
      });
    }
  }

  private async stopSessions(sessions: Session[]): Promise<void> {
    for (const session of sessions) {
      try {
        await this.ctx.services.sessions.shutdown(session.id);
      } catch (err) {
        log.warn(`Could not stop session ${session.id}`, errorMessage(err));
      }
    }
  }

  private closeTerminals(workspaceId: Id): void {
    try {
      this.ctx.services.terminals.closeForWorkspace(workspaceId);
    } catch (err) {
      log.warn(`Could not close terminals of workspace ${workspaceId}`, errorMessage(err));
    }
  }

  /** Drop session records and their transcripts, and anything that still points at them. */
  private async forgetSessions(sessions: Session[], opts = { detachAutomations: true }): Promise<void> {
    const gone = new Set<Id>();
    for (const session of sessions) {
      try {
        await this.ctx.db.transcripts.remove(session.id);
      } catch (err) {
        log.warn(`Could not remove the transcript of session ${session.id}`, errorMessage(err));
      }
      this.ctx.db.sessions.remove(session.id);
      gone.add(session.id);
    }
    if (!opts.detachAutomations) return;
    for (const automation of this.ctx.db.automations.all()) {
      if (automation.lastSessionId && gone.has(automation.lastSessionId)) {
        this.ctx.db.automations.update(automation.id, { lastSessionId: null });
      }
    }
  }

  /** Ask the git module for fresh summaries, one at a time and without holding anyone up. */
  private refreshSummaries(workspaceIds: Id[]): void {
    void (async () => {
      for (const id of workspaceIds) {
        if (this.stopped) return;
        try {
          await this.ctx.services.git.refreshSummary(id);
        } catch (err) {
          // The git module may not be registered yet; the summary is a nicety.
          log.debug(`Git summary refresh skipped for ${id}`, errorMessage(err));
        }
      }
    })();
  }
}
