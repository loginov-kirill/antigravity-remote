import type {
  DiffHunk,
  DiffLine,
  DiffScope,
  FileChange,
  FileChangeStatus,
  GitStatus,
  ReviewNote,
} from '@pod/protocol';

/** Pure logic of the review panel. Nothing here touches React, the DOM or the network. */

// ---------------------------------------------------------------------------
// Changes: grouping, sorting, selection
// ---------------------------------------------------------------------------

export const STATUS_LETTER: Record<FileChangeStatus, string> = {
  modified: 'M',
  added: 'A',
  deleted: 'D',
  renamed: 'R',
  untracked: 'U',
  conflicted: '!',
};

export const STATUS_WORD: Record<FileChangeStatus, string> = {
  modified: 'Modified',
  added: 'Added',
  deleted: 'Deleted',
  renamed: 'Renamed',
  untracked: 'Untracked',
  conflicted: 'Conflicted',
};

/** Conflicts come first because nothing can be committed until they are resolved, then by path. */
export function compareChanges(a: FileChange, b: FileChange): number {
  const conflictA = a.status === 'conflicted' ? 0 : 1;
  const conflictB = b.status === 'conflicted' ? 0 : 1;
  if (conflictA !== conflictB) return conflictA - conflictB;
  const pathA = a.path.toLowerCase();
  const pathB = b.path.toLowerCase();
  if (pathA !== pathB) return pathA < pathB ? -1 : 1;
  if (a.path !== b.path) return a.path < b.path ? -1 : 1;
  return 0;
}

/** Sorted, one row per path: a path listed twice would give two rows that select and act as one. */
export function sortChanges(changes: readonly FileChange[]): FileChange[] {
  const seen = new Set<string>();
  const unique: FileChange[] = [];
  for (const change of changes) {
    if (seen.has(change.path)) continue;
    seen.add(change.path);
    unique.push(change);
  }
  return unique.sort(compareChanges);
}

export interface ChangeGroups {
  staged: FileChange[];
  unstaged: FileChange[];
}

/** Split working tree changes into the index and the rest. A partly staged file appears in both. */
export function groupChanges(changes: readonly FileChange[]): ChangeGroups {
  const staged: FileChange[] = [];
  const unstaged: FileChange[] = [];
  for (const change of changes) (change.staged ? staged : unstaged).push(change);
  return { staged: sortChanges(staged), unstaged: sortChanges(unstaged) };
}

export interface ScopeLists {
  working: FileChange[];
  staged: FileChange[];
  branch: FileChange[];
}

export function scopeLists(status: GitStatus): ScopeLists {
  const groups = groupChanges(status.changes);
  return { working: groups.unstaged, staged: groups.staged, branch: sortChanges(status.branchChanges) };
}

/** Scope shown when a workspace is opened for the first time: wherever there is something to read. */
export function defaultScope(lists: ScopeLists): DiffScope {
  if (lists.working.length) return 'working';
  if (lists.staged.length) return 'staged';
  return 'working';
}

/**
 * Paths to hand to git for a set of changes. A staged rename is two index
 * entries, so unstaging needs the old path as well or the deletion stays staged.
 */
export function pathsOf(changes: readonly FileChange[], withOldPaths = false): string[] {
  const paths = new Set<string>();
  for (const change of changes) {
    paths.add(change.path);
    if (withOldPaths && change.oldPath) paths.add(change.oldPath);
  }
  return [...paths];
}

/**
 * The file to show. Keeps the wanted one while it is listed. When it left the
 * list (staged, discarded, committed) the file that took its place is next,
 * so reviewing top to bottom does not jump back to the first file.
 */
export function pickSelection(paths: readonly string[], wanted: string | null | undefined, lastIndex = 0): string | null {
  if (!paths.length) return null;
  if (wanted && paths.includes(wanted)) return wanted;
  const at = Math.min(Math.max(0, lastIndex), paths.length - 1);
  return paths[at] ?? null;
}

/** Scope other than the current one that lists `path`, for selections made outside the panel. */
export function scopeHolding(lists: ScopeLists, path: string, current: DiffScope): DiffScope | null {
  const order: DiffScope[] = ['working', 'staged', 'branch'];
  for (const scope of order) {
    if (scope !== current && lists[scope].some((change) => change.path === path)) return scope;
  }
  return null;
}

export interface NavItem {
  scope: DiffScope;
  path: string;
}

/** Rows in the order they are drawn, for keyboard navigation across the groups. */
export function navOrder(lists: ScopeLists, scope: DiffScope): NavItem[] {
  if (scope === 'branch') return lists.branch.map((change) => ({ scope: 'branch', path: change.path }));
  return [
    ...lists.staged.map((change): NavItem => ({ scope: 'staged', path: change.path })),
    ...lists.working.map((change): NavItem => ({ scope: 'working', path: change.path })),
  ];
}

export function stepNav(items: readonly NavItem[], current: NavItem | null, delta: number): NavItem | null {
  if (!items.length) return null;
  const at = current ? items.findIndex((item) => item.scope === current.scope && item.path === current.path) : -1;
  if (at === -1) return items[delta < 0 ? items.length - 1 : 0] ?? null;
  const next = Math.min(items.length - 1, Math.max(0, at + delta));
  return items[next] ?? null;
}

// ---------------------------------------------------------------------------
// Paths
// ---------------------------------------------------------------------------

export interface PathParts {
  /** Folder part with its trailing slash, or an empty string. */
  dir: string;
  name: string;
}

const DOTS = '...';
export const MIN_PATH_CHARS = 8;
/** Advance width of the 12px mono face the list uses. */
export const PATH_CHAR_PX = 7.2;

/** "src/app/main.ts" gives "src/app/" and "main.ts". An untracked folder ("src/new/") keeps its slash on the name. */
export function splitPath(path: string): PathParts {
  const body = path.length > 1 && path.endsWith('/') ? path.slice(0, -1) : path;
  const at = body.lastIndexOf('/');
  return { dir: path.slice(0, at + 1), name: path.slice(at + 1) };
}

/** Shorten in the middle and keep a short extension, since it tells what kind of file it is. */
export function truncateMiddle(text: string, maxChars: number): string {
  if (text.length <= maxChars) return text;
  const keep = maxChars - DOTS.length;
  if (keep < 2) return text.slice(0, Math.max(1, maxChars));
  const dot = text.lastIndexOf('.');
  const extension = dot > 0 ? text.length - dot : 0;
  const tail = Math.min(Math.max(extension, Math.floor(keep / 3)), Math.floor(keep / 2));
  return text.slice(0, keep - tail) + DOTS + text.slice(text.length - tail);
}

function fitDir(dir: string, room: number): string {
  if (dir.length <= room) return dir;
  const prefix = `${DOTS}/`;
  if (room < prefix.length) return '';
  const segments = dir.split('/').filter(Boolean);
  let tail = '';
  // The folders closest to the file say the most, so they are the last to go.
  for (let i = segments.length - 1; i >= 1; i--) {
    const next = `${segments[i]}/${tail}`;
    if (prefix.length + next.length > room) break;
    tail = next;
  }
  return prefix + tail;
}

/**
 * Fit a path into `maxChars` of a mono face. The folder part gives way first:
 * leading folders collapse into ".../", then the folder disappears, and only
 * then is the file name itself shortened.
 */
export function fitPath(path: string, maxChars: number): PathParts {
  const { dir, name } = splitPath(path);
  // Written as a comparison so a width that could not be measured (NaN) lands on the floor too.
  const budget = maxChars > MIN_PATH_CHARS ? Math.floor(maxChars) : MIN_PATH_CHARS;
  if (dir.length + name.length <= budget) return { dir, name };
  if (name.length <= budget) return { dir: fitDir(dir, budget - name.length), name };
  return { dir: '', name: truncateMiddle(name, budget) };
}

/** Characters left for the path in a row `columns` characters wide. Unmeasured rows are left to CSS. */
export function pathBudget(columns: number, reservedPx: number): number {
  if (!(columns > 0)) return 400;
  return Math.max(MIN_PATH_CHARS, columns - Math.ceil(reservedPx / PATH_CHAR_PX));
}

export interface RowActions {
  stage: boolean;
  unstage: boolean;
  discard: boolean;
  open: boolean;
}

/**
 * What a row offers. Committed branch work has nothing to stage or discard,
 * staged changes are unstaged before they can be thrown away, and a deleted
 * file has nothing to open.
 */
export function rowActions(change: Pick<FileChange, 'status'>, scope: DiffScope): RowActions {
  const open = change.status !== 'deleted';
  if (scope === 'branch') return { stage: false, unstage: false, discard: false, open };
  if (scope === 'staged') return { stage: false, unstage: true, discard: false, open };
  return { stage: true, unstage: false, discard: true, open };
}

/** "+12" and "-3" as shown at the end of a row. Zero counts are left out. */
export function statParts(change: Pick<FileChange, 'insertions' | 'deletions' | 'binary'>): {
  added: string | null;
  removed: string | null;
  binary: boolean;
} {
  if (change.binary) return { added: null, removed: null, binary: true };
  return {
    added: change.insertions > 0 ? `+${change.insertions}` : null,
    removed: change.deletions > 0 ? `-${change.deletions}` : null,
    binary: false,
  };
}

// ---------------------------------------------------------------------------
// Diff lines and review notes
// ---------------------------------------------------------------------------

export interface LineAnchor {
  side: ReviewNote['side'];
  line: number;
}

/**
 * Where a note on this line is pinned. Removed lines only exist in the old
 * file, so they use the old number. Added and context lines use the new one.
 */
export function lineAnchor(line: DiffLine): LineAnchor | null {
  const side = line.kind === 'del' ? 'old' : 'new';
  const no = side === 'old' ? line.oldNo : line.newNo;
  if (no === null || no === undefined) return null;
  return { side, line: no };
}

export function anchorKey(anchor: LineAnchor): string {
  return `${anchor.side}:${anchor.line}`;
}

export function noteForLine(path: string, line: DiffLine, text: string): ReviewNote | null {
  const note = text.trim();
  const anchor = lineAnchor(line);
  if (!note || !anchor) return null;
  return { path, line: anchor.line, side: anchor.side, lineText: line.text, note };
}

export interface IndexedNote {
  /** Position in the workspace note list, which is what removal goes by. */
  index: number;
  note: ReviewNote;
}

/** Notes of one file, keyed by the line they are pinned to. */
export function notesByAnchor(notes: readonly ReviewNote[] | undefined, path: string): Map<string, IndexedNote[]> {
  const map = new Map<string, IndexedNote[]>();
  if (!notes) return map;
  notes.forEach((note, index) => {
    if (note.path !== path) return;
    const key = anchorKey(note);
    const list = map.get(key);
    if (list) list.push({ index, note });
    else map.set(key, [{ index, note }]);
  });
  return map;
}

/** Notes whose line is not part of the diff any more. They are still sent, so they must stay visible. */
export function detachedNotes(byAnchor: ReadonlyMap<string, IndexedNote[]>, hunks: readonly DiffHunk[]): IndexedNote[] {
  if (!byAnchor.size) return [];
  const present = new Set<string>();
  for (const hunk of hunks) {
    for (const line of hunk.lines) {
      const anchor = lineAnchor(line);
      if (anchor) present.add(anchorKey(anchor));
    }
  }
  const detached: IndexedNote[] = [];
  for (const [key, list] of byAnchor) {
    if (!present.has(key)) detached.push(...list);
  }
  return detached.sort((a, b) => a.index - b.index);
}

export function countNotes(notes: readonly ReviewNote[] | undefined, path: string): number {
  if (!notes) return 0;
  let count = 0;
  for (const note of notes) if (note.path === path) count++;
  return count;
}

// ---------------------------------------------------------------------------
// Diff size
// ---------------------------------------------------------------------------

export const FIRST_LINES = 400;
export const MORE_LINES = 1200;
/** Lines past the cap that are shown anyway, so "Show more" never reveals just a handful. */
export const LINES_SLACK = 80;
/** Above this many lines per-line highlighting costs more than it gives. */
export const HIGHLIGHT_MAX_LINES = 3000;
export const HIGHLIGHT_MAX_LINE_CHARS = 500;

export function countLines(hunks: readonly DiffHunk[]): number {
  let total = 0;
  for (const hunk of hunks) total += hunk.lines.length;
  return total;
}

export interface CappedHunks {
  hunks: DiffHunk[];
  shown: number;
  total: number;
}

/** The first `limit` lines of a diff. Whole hunks keep their identity so their rows are not rendered again. */
export function capHunks(hunks: DiffHunk[], limit: number, slack = LINES_SLACK): CappedHunks {
  const total = countLines(hunks);
  if (total <= limit + slack) return { hunks, shown: total, total };
  const out: DiffHunk[] = [];
  let left = limit;
  for (const hunk of hunks) {
    if (left <= 0) break;
    if (hunk.lines.length <= left) {
      out.push(hunk);
      left -= hunk.lines.length;
    } else {
      out.push({ header: hunk.header, lines: hunk.lines.slice(0, left) });
      left = 0;
    }
  }
  return { hunks: out, shown: limit, total };
}

/** Digits the widest line number needs, so both gutters line up. */
export function gutterDigits(hunks: readonly DiffHunk[]): number {
  let max = 0;
  for (const hunk of hunks) {
    for (const line of hunk.lines) {
      if (line.oldNo !== null && line.oldNo > max) max = line.oldNo;
      if (line.newNo !== null && line.newNo > max) max = line.newNo;
    }
  }
  return Math.max(2, String(max).length);
}

export function canHighlight(hunks: readonly DiffHunk[]): boolean {
  return countLines(hunks) <= HIGHLIGHT_MAX_LINES;
}

// ---------------------------------------------------------------------------
// Commit message, sync, pull request
// ---------------------------------------------------------------------------

export const SUBJECT_LIMIT = 72;

export interface SubjectInfo {
  subject: string;
  length: number;
  /** True once the first line is longer than git tools show without cutting it. */
  over: boolean;
  overBy: number;
}

export function subjectInfo(message: string, limit = SUBJECT_LIMIT): SubjectInfo {
  const firstBreak = message.indexOf('\n');
  const subject = (firstBreak === -1 ? message : message.slice(0, firstBreak)).trimEnd();
  const length = [...subject].length;
  return { subject, length, over: length > limit, overBy: Math.max(0, length - limit) };
}

export interface CommitPlan {
  label: 'Commit' | 'Commit all';
  /** Stage everything first: nothing is staged, so a plain commit would be empty. */
  all: boolean;
  /** Something exists to commit. */
  possible: boolean;
}

export function commitPlan(changes: readonly FileChange[]): CommitPlan {
  const staged = changes.some((change) => change.staged);
  if (staged) return { label: 'Commit', all: false, possible: true };
  return { label: 'Commit all', all: true, possible: changes.length > 0 };
}

export interface SyncPlan {
  /** No upstream yet: the first push publishes the branch. */
  publish: boolean;
  canPush: boolean;
  canPull: boolean;
  canCreatePr: boolean;
}

export function syncPlan(status: GitStatus): SyncPlan {
  const onBranch = Boolean(status.branch);
  const publish = onBranch && !status.upstream;
  return {
    publish,
    canPush: onBranch && (publish || status.ahead > 0),
    canPull: onBranch && Boolean(status.upstream) && status.behind > 0,
    // The protocol has no "commits ahead of base" counter. Files changed against the base stand in for it.
    canCreatePr:
      onBranch &&
      !status.pullRequest &&
      Boolean(status.baseBranch) &&
      status.branch !== status.baseBranch &&
      status.branchChanges.length > 0,
  };
}

export function shortHash(hash: string): string {
  return hash.slice(0, 7);
}

/** One line a toast can carry: what happened and where to find it. */
export function prToastText(pr: NonNullable<GitStatus['pullRequest']>): string {
  return `Pull request #${pr.number} opened: ${pr.url}`;
}

export type PrTone = 'open' | 'draft' | 'merged' | 'closed';

export function prTone(state: string): PrTone {
  const value = state.toLowerCase();
  if (value.includes('draft')) return 'draft';
  if (value.includes('merged')) return 'merged';
  if (value.includes('closed')) return 'closed';
  return 'open';
}

export function plural(count: number, word: string): string {
  return `${count} ${word}${count === 1 ? '' : 's'}`;
}
