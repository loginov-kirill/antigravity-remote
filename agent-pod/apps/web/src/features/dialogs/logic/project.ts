import type { Project, UpdateProjectBody } from '@pod/protocol';

/**
 * A copy-on-create entry in canonical form ("config/local"), or null when it
 * is not a plain relative path inside the checkout. Mirrors the daemon, so a
 * bad line is pointed out before saving instead of failing the whole save.
 */
export function normalizeCopyPath(input: string): string | null {
  const raw = input.trim();
  if (!raw || raw.includes('\0')) return null;
  if (raw.startsWith('/') || raw === '~' || raw.startsWith('~/')) return null;
  const parts = raw.split('/').filter((part) => part !== '' && part !== '.');
  if (parts.length === 0 || parts.includes('..') || parts[0] === '.git') return null;
  return parts.join('/');
}

export interface CopyListResult {
  /** Normalized, de-duplicated entries in the order they were typed. */
  paths: string[];
  /** Lines that are not relative paths inside the project, as typed. */
  invalid: string[];
}

/** One relative path per line. Blank lines are ignored. */
export function parseCopyList(text: string): CopyListResult {
  const paths: string[] = [];
  const invalid: string[] = [];
  for (const line of text.split(/\r?\n/)) {
    const trimmed = line.trim();
    if (!trimmed) continue;
    const normalized = normalizeCopyPath(trimmed);
    if (!normalized) invalid.push(trimmed);
    else if (!paths.includes(normalized)) paths.push(normalized);
  }
  return { paths, invalid };
}

export function formatCopyList(paths: readonly string[]): string {
  return paths.join('\n');
}

export interface ProjectDraft {
  name: string;
  setupScript: string;
  /** Command run in the workspace after every finished turn. Empty turns it off. */
  checkCommand: string;
  copyOnCreate: string;
}

export function draftFromProject(
  project: Pick<Project, 'name' | 'setupScript' | 'checkCommand' | 'copyOnCreate'>,
): ProjectDraft {
  return {
    name: project.name,
    setupScript: project.setupScript ?? '',
    checkCommand: project.checkCommand ?? '',
    copyOnCreate: formatCopyList(project.copyOnCreate),
  };
}

export type ProjectPatchResult =
  | { ok: true; patch: UpdateProjectBody | null }
  | { ok: false; field: keyof ProjectDraft; error: string };

function sameList(a: readonly string[], b: readonly string[]): boolean {
  return a.length === b.length && a.every((value, index) => value === b[index]);
}

/** The fields of the form that differ from the saved project. Null patch: nothing to save. */
export function projectPatch(
  project: Pick<Project, 'name' | 'setupScript' | 'checkCommand' | 'copyOnCreate'>,
  draft: ProjectDraft,
): ProjectPatchResult {
  const patch: UpdateProjectBody = {};

  const name = draft.name.trim();
  if (!name) return { ok: false, field: 'name', error: 'A project needs a name.' };
  if (name.length > 120) return { ok: false, field: 'name', error: 'Keep the name under 120 characters.' };
  if (name !== project.name) patch.name = name;

  const script = draft.setupScript.trim() || null;
  if (script !== (project.setupScript?.trim() || null)) patch.setupScript = script;

  const check = draft.checkCommand.trim() || null;
  if (check && check.length > 4000) {
    return { ok: false, field: 'checkCommand', error: 'Keep the check command under 4000 characters.' };
  }
  if (check !== (project.checkCommand?.trim() || null)) patch.checkCommand = check;

  const copy = parseCopyList(draft.copyOnCreate);
  if (copy.invalid.length) {
    const first = copy.invalid[0] ?? '';
    const more = copy.invalid.length > 1 ? ` (and ${copy.invalid.length - 1} more)` : '';
    return {
      ok: false,
      field: 'copyOnCreate',
      error: `Not a relative path inside the project: ${first}${more}`,
    };
  }
  if (copy.paths.length > 200) {
    return { ok: false, field: 'copyOnCreate', error: 'At most 200 paths can be copied.' };
  }
  if (!sameList(copy.paths, project.copyOnCreate)) patch.copyOnCreate = copy.paths;

  return { ok: true, patch: Object.keys(patch).length ? patch : null };
}

/** Last segment of a folder path, used as the default project name. */
export function folderName(path: string): string {
  const parts = path.trim().split('/').filter(Boolean);
  return parts[parts.length - 1] ?? '';
}

export interface Crumb {
  label: string;
  path: string;
}

/**
 * Breadcrumb of an absolute folder path. The home directory collapses to
 * "~" so the trail stays short and shows nothing above what can be browsed.
 */
export function breadcrumb(path: string, home: string | null): Crumb[] {
  const clean = path.replace(/\/+$/, '') || '/';
  const root = home ? home.replace(/\/+$/, '') : null;
  if (root && (clean === root || clean.startsWith(`${root}/`))) {
    const crumbs: Crumb[] = [{ label: '~', path: root }];
    let at = root;
    for (const part of clean.slice(root.length).split('/').filter(Boolean)) {
      at = `${at}/${part}`;
      crumbs.push({ label: part, path: at });
    }
    return crumbs;
  }
  const crumbs: Crumb[] = [{ label: '/', path: '/' }];
  let at = '';
  for (const part of clean.split('/').filter(Boolean)) {
    at = `${at}/${part}`;
    crumbs.push({ label: part, path: at });
  }
  return crumbs;
}
