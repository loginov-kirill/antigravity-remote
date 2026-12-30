import type { FileChangeStatus } from '@pod/protocol';

/** One path from `git status`, with the index side and the working tree side kept apart. */
export interface StatusEntry {
  path: string;
  /** Source of a rename, otherwise null. */
  oldPath: string | null;
  /** Staged change (HEAD against the index), null when there is none. */
  index: FileChangeStatus | null;
  /** Unstaged change (index against the working tree), null when there is none. */
  worktree: FileChangeStatus | null;
  /** False when HEAD has no such path, so discarding it means removing it. */
  inHead: boolean;
}

export interface BranchHeader {
  /** Commit HEAD points at, null before the first commit. */
  oid: string | null;
  /** Null when HEAD is detached. */
  branch: string | null;
  /** Null also when the configured upstream no longer exists on the remote. */
  upstream: string | null;
  ahead: number;
  behind: number;
}

export interface ParsedStatus {
  header: BranchHeader;
  entries: StatusEntry[];
}

export interface Numstat {
  path: string;
  oldPath: string | null;
  insertions: number;
  deletions: number;
  binary: boolean;
}

export interface NameStatus {
  path: string;
  oldPath: string | null;
  status: FileChangeStatus;
}

function letterStatus(letter: string | undefined): FileChangeStatus | null {
  switch (letter) {
    case 'M':
    case 'T':
      return 'modified';
    case 'A':
    case 'C':
      return 'added';
    case 'D':
      return 'deleted';
    case 'R':
      return 'renamed';
    case 'U':
      return 'conflicted';
    default:
      return null;
  }
}

/**
 * Split off the first `count` space-separated fields. The remainder is the
 * path, which may itself contain spaces, so it must not be split further.
 */
function leadingFields(record: string, count: number): { fields: string[]; rest: string } {
  const fields: string[] = [];
  let at = 0;
  for (let i = 0; i < count; i++) {
    const next = record.indexOf(' ', at);
    if (next === -1) return { fields, rest: '' };
    fields.push(record.slice(at, next));
    at = next + 1;
  }
  return { fields, rest: record.slice(at) };
}

const isZeroOid = (oid: string | undefined) => !oid || /^0+$/.test(oid);

/** Parse `git status --porcelain=v2 -z --branch`. */
export function parseStatusV2(out: string): ParsedStatus {
  const header: BranchHeader = { oid: null, branch: null, upstream: null, ahead: 0, behind: 0 };
  const entries: StatusEntry[] = [];
  const records = out.split('\0');
  let sawCounts = false;

  for (let i = 0; i < records.length; i++) {
    const record = records[i] ?? '';
    if (!record) continue;
    const kind = record[0];

    if (kind === '#') {
      const [, key, ...rest] = record.split(' ');
      const value = rest.join(' ');
      if (key === 'branch.oid') header.oid = value === '(initial)' ? null : value;
      else if (key === 'branch.head') header.branch = value === '(detached)' ? null : value;
      else if (key === 'branch.upstream') header.upstream = value || null;
      else if (key === 'branch.ab') {
        const match = /^\+(\d+) -(\d+)$/.exec(value);
        if (match) {
          sawCounts = true;
          header.ahead = Number(match[1]);
          header.behind = Number(match[2]);
        }
      }
      continue;
    }

    if (kind === '?') {
      entries.push({ path: record.slice(2), oldPath: null, index: null, worktree: 'untracked', inHead: false });
      continue;
    }

    if (kind === '1') {
      // 1 XY sub mH mI mW hH hI path
      const { fields, rest } = leadingFields(record, 8);
      const xy = fields[1] ?? '..';
      entries.push({
        path: rest,
        oldPath: null,
        index: letterStatus(xy[0]),
        worktree: letterStatus(xy[1]),
        inHead: !isZeroOid(fields[6]),
      });
      continue;
    }

    if (kind === '2') {
      // 2 XY sub mH mI mW hH hI Xscore path NUL origPath
      const { fields, rest } = leadingFields(record, 9);
      const xy = fields[1] ?? '..';
      const origPath = records[++i] ?? '';
      const renamed = xy[0] === 'R' || xy[1] === 'R';
      entries.push({
        path: rest,
        oldPath: renamed && origPath ? origPath : null,
        index: letterStatus(xy[0]),
        worktree: letterStatus(xy[1]),
        // The HEAD object listed here belongs to the original path, not to this one.
        inHead: false,
      });
      continue;
    }

    if (kind === 'u') {
      // u XY sub m1 m2 m3 mW h1 h2 h3 path. Stage 2 is "ours", which is what HEAD has.
      const { fields, rest } = leadingFields(record, 10);
      entries.push({ path: rest, oldPath: null, index: null, worktree: 'conflicted', inHead: !isZeroOid(fields[8]) });
    }
    // "!" (ignored) records are never requested.
  }

  // Git leaves the ahead/behind line out when the upstream branch is gone
  // (deleted after a merge, say). Pushing then means publishing again, which
  // is exactly what having no upstream means to the rest of the module.
  if (!sawCounts) header.upstream = null;
  return { header, entries };
}

/** Parse `git diff --numstat -z`. A rename spreads over three records. */
export function parseNumstatZ(out: string): Numstat[] {
  const result: Numstat[] = [];
  const records = out.split('\0');
  for (let i = 0; i < records.length; i++) {
    const match = /^(-|\d+)\t(-|\d+)\t([\s\S]*)$/.exec(records[i] ?? '');
    if (!match) continue;
    const binary = match[1] === '-' || match[2] === '-';
    let path = match[3] ?? '';
    let oldPath: string | null = null;
    if (path === '') {
      oldPath = records[++i] ?? '';
      path = records[++i] ?? '';
    }
    if (!path) continue;
    result.push({
      path,
      oldPath,
      insertions: binary ? 0 : Number(match[1]),
      deletions: binary ? 0 : Number(match[2]),
      binary,
    });
  }
  return result;
}

/** Parse `git diff --name-status -z`. */
export function parseNameStatusZ(out: string): NameStatus[] {
  const result: NameStatus[] = [];
  const records = out.split('\0');
  for (let i = 0; i < records.length; i++) {
    const code = records[i] ?? '';
    if (!code) continue;
    const letter = code[0];
    if (letter === 'R' || letter === 'C') {
      const from = records[++i] ?? '';
      const to = records[++i] ?? '';
      // A copy leaves its source alone, so from the reader's side it is just a new file.
      if (to && letter === 'R') result.push({ path: to, oldPath: from, status: 'renamed' });
      else if (to) result.push({ path: to, oldPath: null, status: 'added' });
      continue;
    }
    const path = records[++i] ?? '';
    if (path) result.push({ path, oldPath: null, status: letterStatus(letter) ?? 'modified' });
  }
  return result;
}

/**
 * Index numstat rows by path. An unmerged path is reported twice (once per
 * side), so rows for the same path are added together.
 */
export function numstatByPath(rows: Numstat[]): Map<string, Numstat> {
  const map = new Map<string, Numstat>();
  for (const row of rows) {
    const seen = map.get(row.path);
    if (!seen) {
      map.set(row.path, { ...row });
      continue;
    }
    seen.insertions += row.insertions;
    seen.deletions += row.deletions;
    seen.binary = seen.binary || row.binary;
  }
  return map;
}
