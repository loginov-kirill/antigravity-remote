import type {
  Attachment,
  CreateSessionBody,
  CreateWorkspaceBody,
  Effort,
  Id,
  PermissionMode,
  Project,
  Session,
  SessionEngine,
  Settings,
  Workspace,
} from '@pod/protocol';
import { isUserProject } from '../../../lib/sessions.ts';

/** Where a new session runs. */
export type RunTarget = 'main' | 'new' | 'existing';

export function sortProjects(projects: readonly Project[]): Project[] {
  return [...projects].sort((a, b) => a.name.localeCompare(b.name, undefined, { sensitivity: 'base' }));
}

/**
 * The project the dialog opens on: the one it was asked for, else the one
 * the requested workspace belongs to, else the project of the session on
 * screen, else the first in the list.
 */
export function pickInitialProject(input: {
  requestedProjectId?: Id;
  requestedWorkspaceId?: Id;
  selectedSessionId: Id | null;
  projects: Record<Id, Project>;
  workspaces: Record<Id, Workspace>;
  sessions: Record<Id, Session>;
}): Id | null {
  const { projects } = input;
  const candidates = [
    input.requestedProjectId,
    input.requestedWorkspaceId ? input.workspaces[input.requestedWorkspaceId]?.projectId : undefined,
    input.selectedSessionId ? input.sessions[input.selectedSessionId]?.projectId : undefined,
  ];
  for (const id of candidates) {
    const project = id ? projects[id] : undefined;
    // A chat belongs to no folder, so it cannot suggest one either.
    if (project && isUserProject(project)) return project.id;
  }
  return sortProjects(Object.values(projects).filter(isUserProject))[0]?.id ?? null;
}

export interface ProjectWorkspaces {
  main: Workspace | null;
  /** Worktrees whose folder still exists, newest first. */
  worktrees: Workspace[];
}

export function splitWorkspaces(workspaces: Record<Id, Workspace>, projectId: Id | null | undefined): ProjectWorkspaces {
  let main: Workspace | null = null;
  const worktrees: Workspace[] = [];
  if (!projectId) return { main, worktrees };
  for (const workspace of Object.values(workspaces)) {
    if (workspace.projectId !== projectId) continue;
    if (workspace.kind === 'main') main = workspace;
    else if (workspace.archivedAt === null) worktrees.push(workspace);
  }
  worktrees.sort((a, b) => b.createdAt - a.createdAt || a.name.localeCompare(b.name));
  return { main, worktrees };
}

/** The target preselected for a project, honoring "fresh worktree by default" where git allows it. */
export function defaultRunTarget(
  project: Pick<Project, 'isGitRepo'> | undefined,
  settings: Pick<Settings, 'worktreeByDefault'>,
  requestedWorkspace?: Pick<Workspace, 'kind' | 'archivedAt'> | null,
): RunTarget {
  if (requestedWorkspace) {
    if (requestedWorkspace.kind === 'main') return 'main';
    if (requestedWorkspace.archivedAt === null) return 'existing';
  }
  return project?.isGitRepo && settings.worktreeByDefault ? 'new' : 'main';
}

/** A target can stop being valid when the project changes; fall back instead of sending nonsense. */
export function resolveRunTarget(target: RunTarget, isGitRepo: boolean, worktreeCount: number): RunTarget {
  if (target === 'new' && !isGitRepo) return 'main';
  if (target === 'existing' && worktreeCount === 0) return 'main';
  return target;
}

export interface SessionOptions {
  model: string | null;
  effort: Effort | null;
  permissionMode: PermissionMode;
}

/** What the project remembers from the last manual choice, else the global defaults. */
export function sessionOptionDefaults(
  project: Pick<Project, 'defaultModel' | 'defaultEffort' | 'defaultPermissionMode'> | undefined,
  settings: Pick<Settings, 'defaultModel' | 'defaultEffort' | 'defaultPermissionMode'>,
): SessionOptions {
  return {
    model: project?.defaultModel ?? settings.defaultModel,
    effort: project?.defaultEffort ?? settings.defaultEffort,
    permissionMode: project?.defaultPermissionMode ?? settings.defaultPermissionMode,
  };
}

export interface NewSessionForm extends SessionOptions {
  /** Which program runs the session. Default Claude Code. */
  engine?: SessionEngine;
  projectId: Id;
  target: RunTarget;
  mainWorkspaceId: Id | null;
  existingWorkspaceId: Id | null;
  worktreeName: string;
  baseBranch: string | null;
  prompt: string;
  /** Images and files picked for the first message. */
  attachments?: readonly Attachment[];
}

export function buildWorktreeBody(name: string, baseBranch: string | null): CreateWorkspaceBody | true {
  const body: CreateWorkspaceBody = {};
  const cleanName = name.trim();
  if (cleanName) body.name = cleanName;
  if (baseBranch) body.baseBranch = baseBranch;
  return Object.keys(body).length ? body : true;
}

export function buildCreateSessionBody(form: NewSessionForm): CreateSessionBody {
  if (form.engine === 'antigravity') {
    // The app works in the project folder it has open: no worktrees, no permission modes.
    const body: CreateSessionBody = { engine: 'antigravity', projectId: form.projectId, model: form.model, effort: form.effort };
    if (form.mainWorkspaceId) body.workspaceId = form.mainWorkspaceId;
    const prompt = form.prompt.trim();
    if (prompt) body.prompt = prompt;
    if (form.attachments?.length) body.attachments = [...form.attachments];
    return body;
  }
  const body: CreateSessionBody = {
    projectId: form.projectId,
    model: form.model,
    effort: form.effort,
    permissionMode: form.permissionMode,
  };
  if (form.target === 'new') body.newWorktree = buildWorktreeBody(form.worktreeName, form.baseBranch);
  else if (form.target === 'existing' && form.existingWorkspaceId) body.workspaceId = form.existingWorkspaceId;
  // With neither field the daemon runs the session in the main checkout.
  else if (form.mainWorkspaceId) body.workspaceId = form.mainWorkspaceId;
  const prompt = form.prompt.trim();
  if (prompt) body.prompt = prompt;
  if (form.attachments?.length) body.attachments = [...form.attachments];
  return body;
}

/** Branch choices for a base branch select: the default branch first, no duplicates. */
export function branchChoices(branches: readonly string[], preferred: readonly (string | null | undefined)[]): string[] {
  const out: string[] = [];
  for (const name of [...preferred, ...branches]) {
    if (name && !out.includes(name)) out.push(name);
  }
  return out;
}
