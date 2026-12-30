import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';

/** One project of the Antigravity app, as its config file describes it. */
export interface AgProject {
  id: string;
  name: string;
  /** Folders the project works in, as plain paths. */
  folders: string[];
  archived: boolean;
  /** A folder opened on its own, not a project the user made. */
  workspaceOnly: boolean;
  /** Runs on a schedule as a sidecar. Pod lists its conversations under Automations. */
  automation: boolean;
}

/** Project ids the app uses for conversations that belong to no project of the user. */
export const NO_PROJECT_IDS = new Set(['', 'outside-of-project', 'default-cli-project', 'Global']);

function folderOf(uri: unknown): string | null {
  if (typeof uri !== 'string' || !uri) return null;
  if (uri.startsWith('file://')) {
    try {
      return decodeURIComponent(uri.slice('file://'.length)).replace(/\/+$/, '');
    } catch {
      return uri.slice('file://'.length);
    }
  }
  return uri.startsWith('/') ? uri.replace(/\/+$/, '') : null;
}

function readJson(file: string): Record<string, unknown> | null {
  try {
    const value = JSON.parse(fs.readFileSync(file, 'utf8')) as unknown;
    return value && typeof value === 'object' ? (value as Record<string, unknown>) : null;
  } catch {
    return null;
  }
}

/** The ids of projects that `config.json` binds to a scheduled sidecar. */
export function readSidecarProjectIds(configFile: string): Set<string> {
  const ids = new Set<string>();
  const config = readJson(configFile);
  const sidecars = config?.sidecars;
  if (!sidecars || typeof sidecars !== 'object') return ids;
  for (const entry of Object.values(sidecars as Record<string, unknown>)) {
    const id = (entry as Record<string, unknown> | null)?.projectId;
    if (typeof id === 'string' && id) ids.add(id);
  }
  return ids;
}

/**
 * Read `~/.gemini/config/projects/*.json`. Each file is one project of the
 * app: its name and the folders it opens. Sidecar projects are marked so
 * their conversations group under Automations in Pod.
 */
export function readProjects(projectsDir: string, sidecarIds: Set<string>): Map<string, AgProject> {
  const projects = new Map<string, AgProject>();
  let names: string[];
  try {
    names = fs.readdirSync(projectsDir).filter((name) => name.endsWith('.json'));
  } catch {
    return projects;
  }
  for (const name of names) {
    const raw = readJson(path.join(projectsDir, name));
    if (!raw) continue;
    const id = typeof raw.id === 'string' && raw.id ? raw.id : name.slice(0, -'.json'.length);
    const resources = ((raw.projectResources as Record<string, unknown> | undefined)?.resources ?? []) as unknown[];
    const folders: string[] = [];
    for (const resource of resources) {
      const record = (resource ?? {}) as Record<string, unknown>;
      const folder = folderOf((record.gitFolder as Record<string, unknown> | undefined)?.folderUri ?? record.folderUri);
      if (folder && !folders.includes(folder)) folders.push(folder);
    }
    const label = typeof raw.name === 'string' ? raw.name.trim() : '';
    const settings = (raw.settings ?? {}) as Record<string, unknown>;
    const turbo = settings.artifactReviewMode === 'ARTIFACT_REVIEW_MODE_TURBO';
    const workspaceOnly = raw.isWorkspaceOnly === true;
    projects.set(id, {
      id,
      name: label || (folders[0] ? path.basename(folders[0]) : id),
      folders,
      archived: raw.archived === true,
      workspaceOnly,
      // A sidecar binding is the sure sign. Turbo review on a project the user did not open as a folder is the usual shape of one too.
      automation: !NO_PROJECT_IDS.has(id) && (sidecarIds.has(id) || label.includes('/') || (!('isWorkspaceOnly' in raw) && turbo)),
    });
  }
  return projects;
}

/** The project of the app to start a conversation in for a folder: a live project of the user's, newest config first. */
export function projectForFolder(projects: Map<string, AgProject>, folder: string): AgProject | null {
  let found: AgProject | null = null;
  for (const project of projects.values()) {
    if (project.archived || project.automation || !project.folders.includes(folder)) continue;
    if (!found || (!project.workspaceOnly && found.workspaceOnly)) found = project;
  }
  return found;
}

/**
 * Register a folder as an Antigravity user project in `~/.gemini/config/projects/<uuid>.json`
 * when the folder has not been opened in Antigravity yet, so starting a session in Pod works
 * without manual setup.
 */
export function registerAntigravityProject(opts: {
  projectsDir: string;
  name: string;
  folder: string;
  isGitRepo: boolean;
  defaultBranch: string | null;
}): AgProject {
  const id = crypto.randomUUID();
  const folderUri = `file://${encodeURI(opts.folder)}`;
  const resource = opts.isGitRepo
    ? { gitFolder: { folderUri, ...(opts.defaultBranch ? { defaultBranch: opts.defaultBranch } : {}) } }
    : { folderUri };
  const record = {
    id,
    name: opts.name,
    projectResources: { resources: [resource] },
    permissionGrants: { v2Migrated: true },
    settings: {},
    isWorkspaceOnly: false,
  };
  fs.mkdirSync(opts.projectsDir, { recursive: true });
  fs.writeFileSync(path.join(opts.projectsDir, `${id}.json`), `${JSON.stringify(record, null, 2)}\n`, 'utf8');
  return {
    id,
    name: opts.name,
    folders: [opts.folder],
    archived: false,
    workspaceOnly: false,
    automation: false,
  };
}
