import type { DiffHunk, DiffLine, FileChangeStatus, FileDiff } from '@pod/protocol';

export interface DiffLimits {
  /** A single file whose patch is longer than this is listed without hunks. */
  maxFileBytes: number;
  maxFileLines: number;
  /**
   * Budget for one whole response. Files past it are listed without hunks, so
   * a giant branch diff cannot flood a phone; they can still be asked for one
   * at a time.
   */
  maxTotalBytes: number;
}

export const DEFAULT_DIFF_LIMITS: DiffLimits = {
  maxFileBytes: 400_000,
  maxFileLines: 5_000,
  maxTotalBytes: 8_000_000,
};

/** Running total of the patch text already accepted into a response. */
export interface DiffBudget {
  used: number;
}

const SECTION_START = /^(diff --git |diff --cc |diff --combined |\* Unmerged path )/;

/**
 * Undo git's C-style quoting of a path ("a\tb", "\321\216"). Octal escapes
 * are raw bytes, so the whole name is rebuilt as bytes and decoded once.
 */
export function unquotePath(quoted: string): string {
  if (quoted.length < 2 || quoted[0] !== '"' || quoted[quoted.length - 1] !== '"') return quoted;
  const body = quoted.slice(1, -1);
  const bytes: number[] = [];
  const simple: Record<string, number> = { a: 7, b: 8, t: 9, n: 10, v: 11, f: 12, r: 13, '"': 34, '\\': 92 };
  let i = 0;
  while (i < body.length) {
    const ch = body[i] ?? '';
    if (ch !== '\\') {
      const point = body.codePointAt(i) ?? 0;
      const literal = String.fromCodePoint(point);
      for (const byte of Buffer.from(literal, 'utf8')) bytes.push(byte);
      i += literal.length;
      continue;
    }
    const next = body[i + 1] ?? '';
    const octal = /^[0-7]{1,3}/.exec(body.slice(i + 1, i + 4));
    if (octal) {
      bytes.push(Number.parseInt(octal[0], 8) & 0xff);
      i += 1 + octal[0].length;
    } else if (next in simple) {
      bytes.push(simple[next] ?? 0);
      i += 2;
    } else {
      bytes.push(92);
      i += 1;
    }
  }
  return Buffer.from(bytes).toString('utf8');
}

/** Read one path token that may be quoted. Returns the token and what follows it. */
function takeToken(text: string): { token: string; rest: string } {
  if (text[0] !== '"') return { token: text, rest: '' };
  let i = 1;
  while (i < text.length) {
    if (text[i] === '\\') i += 2;
    else if (text[i] === '"') break;
    else i += 1;
  }
  return { token: unquotePath(text.slice(0, i + 1)), rest: text.slice(i + 1) };
}

const stripPrefix = (name: string) => (/^[ab]\//.test(name) ? name.slice(2) : name);

/** The name on a "--- a/x" or "+++ b/x" line, or null for /dev/null. */
function markerPath(raw: string): string | null {
  let name = raw;
  if (name.startsWith('"')) name = takeToken(name).token;
  // Git appends a tab after a name with spaces so that patch(1) can find its end.
  else if (name.endsWith('\t')) name = name.slice(0, -1);
  if (name === '/dev/null') return null;
  return stripPrefix(name);
}

/**
 * Paths from "diff --git a/X b/Y". Only relied on when no other header line
 * names the file (binary files, mode changes, empty files), and in all of
 * those X equals Y, which makes the split unambiguous even with spaces.
 */
function headerPaths(rest: string): { oldPath: string | null; newPath: string | null } {
  if (rest.startsWith('"')) {
    const first = takeToken(rest);
    const second = takeToken(first.rest.trimStart());
    return { oldPath: stripPrefix(first.token), newPath: stripPrefix(second.token) };
  }
  const quotedAt = rest.indexOf(' "');
  if (quotedAt !== -1 && rest.endsWith('"')) {
    return {
      oldPath: stripPrefix(rest.slice(0, quotedAt)),
      newPath: stripPrefix(unquotePath(rest.slice(quotedAt + 1))),
    };
  }
  const middle = (rest.length - 1) / 2;
  if (Number.isInteger(middle) && rest[middle] === ' ') {
    const left = rest.slice(0, middle);
    const right = rest.slice(middle + 1);
    if (left.slice(2) === right.slice(2)) return { oldPath: stripPrefix(left), newPath: stripPrefix(right) };
  }
  const split = rest.indexOf(' b/');
  if (split !== -1) return { oldPath: stripPrefix(rest.slice(0, split)), newPath: rest.slice(split + 3) };
  return { oldPath: null, newPath: null };
}

interface HunkState {
  hunk: DiffHunk;
  oldNo: number;
  newNo: number;
  /** Number of parents in a combined ("diff --cc") hunk, 1 for a normal one. */
  parents: number;
}

function openHunk(header: string): HunkState | null {
  const plain = /^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@/.exec(header);
  if (plain) {
    return { hunk: { header, lines: [] }, oldNo: Number(plain[1]), newNo: Number(plain[2]), parents: 1 };
  }
  const combined = /^(@{3,}) (.+?) @{3,}/.exec(header);
  if (!combined) return null;
  const ranges = (combined[2] ?? '').split(' ');
  const oldRange = ranges.find((r) => r.startsWith('-'));
  const newRange = ranges.find((r) => r.startsWith('+'));
  return {
    hunk: { header, lines: [] },
    oldNo: Number.parseInt((oldRange ?? '-1').slice(1), 10) || 1,
    newNo: Number.parseInt((newRange ?? '+1').slice(1), 10) || 1,
    parents: (combined[1] ?? '@@@').length - 1,
  };
}

/**
 * Classify one body line. A combined hunk carries one marker column per
 * parent; it is read relative to the first parent ("ours"), which turns a
 * conflicted file into an ordinary diff against HEAD.
 */
function readLine(state: HunkState, raw: string): DiffLine | 'skip' | 'end' {
  if (raw.startsWith('\\')) return 'skip'; // "\ No newline at end of file"
  let marker: string;
  let text: string;
  if (state.parents === 1) {
    marker = raw[0] ?? ' ';
    text = raw.slice(1);
    if (marker !== ' ' && marker !== '+' && marker !== '-') return 'end';
  } else {
    const columns = raw.slice(0, state.parents);
    if (!/^[ +-]*$/.test(columns)) return 'end';
    text = raw.slice(state.parents);
    const ours = columns[0] ?? ' ';
    if (ours === '-') marker = '-';
    // Removed relative to another parent only: neither in "ours" nor in the result.
    else if (columns.includes('-')) return 'skip';
    else marker = ours === '+' ? '+' : ' ';
  }
  if (marker === '+') return { kind: 'add', oldNo: null, newNo: state.newNo++, text };
  if (marker === '-') return { kind: 'del', oldNo: state.oldNo++, newNo: null, text };
  return { kind: 'context', oldNo: state.oldNo++, newNo: state.newNo++, text };
}

function parseSection(lines: string[], start: number, end: number, limits: DiffLimits, budget: DiffBudget): FileDiff {
  const first = lines[start] ?? '';
  const file: FileDiff = {
    path: '',
    oldPath: null,
    status: 'modified',
    binary: false,
    tooLarge: false,
    insertions: 0,
    deletions: 0,
    hunks: [],
  };

  if (first.startsWith('* Unmerged path ')) {
    file.path = first.slice('* Unmerged path '.length);
    file.status = 'conflicted';
    return file;
  }

  let status: FileChangeStatus = 'modified';
  let headerOld: string | null = null;
  let headerNew: string | null = null;
  const combined = !first.startsWith('diff --git ');
  if (combined) {
    headerNew = takeToken(first.replace(/^diff --(cc|combined) /, '')).token;
    headerOld = headerNew;
  } else {
    ({ oldPath: headerOld, newPath: headerNew } = headerPaths(first.slice('diff --git '.length)));
  }

  let size = 0;
  for (let i = start; i < end; i++) size += (lines[i] ?? '').length + 1;
  const tooLarge =
    size > limits.maxFileBytes || end - start > limits.maxFileLines || budget.used + size > limits.maxTotalBytes;
  if (!tooLarge) budget.used += size;

  let renameFrom: string | null = null;
  let renameTo: string | null = null;
  let markerOld: string | null | undefined;
  let markerNew: string | null | undefined;

  let i = start + 1;
  for (; i < end; i++) {
    const line = lines[i] ?? '';
    if (line.startsWith('@@')) break;
    if (line.startsWith('new file mode')) status = 'added';
    else if (line.startsWith('deleted file mode')) status = 'deleted';
    else if (line.startsWith('rename from ')) renameFrom = takeToken(line.slice('rename from '.length)).token;
    else if (line.startsWith('rename to ')) renameTo = takeToken(line.slice('rename to '.length)).token;
    else if (line.startsWith('copy to ')) status = 'added';
    else if (line.startsWith('Binary files ') || line.startsWith('GIT binary patch')) file.binary = true;
    else if (line.startsWith('--- ')) markerOld = markerPath(line.slice(4));
    else if (line.startsWith('+++ ')) markerNew = markerPath(line.slice(4));
  }

  let state: HunkState | null = null;
  for (; i < end; i++) {
    const line = lines[i] ?? '';
    if (line.startsWith('@@')) {
      state = openHunk(line);
      if (state && !tooLarge) file.hunks.push(state.hunk);
      continue;
    }
    if (!state) continue;
    const parsed = readLine(state, line);
    if (parsed === 'skip') continue;
    if (parsed === 'end') {
      state = null;
      continue;
    }
    if (parsed.kind === 'add') file.insertions += 1;
    else if (parsed.kind === 'del') file.deletions += 1;
    if (!tooLarge) state.hunk.lines.push(parsed);
  }

  // A conflict stays a conflict, whatever the mode lines of its sides say.
  if (combined) status = 'conflicted';
  if (renameFrom !== null && renameTo !== null && !combined) {
    status = 'renamed';
    file.path = renameTo;
    file.oldPath = renameFrom;
  } else if (status === 'deleted') {
    file.path = markerOld ?? headerOld ?? headerNew ?? '';
  } else {
    file.path = markerNew ?? headerNew ?? markerOld ?? headerOld ?? '';
  }
  file.status = status;
  file.tooLarge = tooLarge;
  return file;
}

/**
 * Parse the output of `git diff` (unified patches, with the a/ and b/
 * prefixes) into one entry per file. Body lines always start with a marker
 * column, so a line that starts with "diff --" can only be a file header.
 */
export function parseUnifiedDiff(
  text: string,
  limits: DiffLimits = DEFAULT_DIFF_LIMITS,
  budget: DiffBudget = { used: 0 },
): FileDiff[] {
  if (!text) return [];
  const lines = text.split('\n');
  if (lines[lines.length - 1] === '') lines.pop();

  const starts: number[] = [];
  for (let i = 0; i < lines.length; i++) {
    if (SECTION_START.test(lines[i] ?? '')) starts.push(i);
  }

  const files: FileDiff[] = [];
  for (let s = 0; s < starts.length; s++) {
    const start = starts[s] ?? 0;
    const end = starts[s + 1] ?? lines.length;
    const file = parseSection(lines, start, end, limits, budget);
    if (file.path) files.push(file);
  }
  return files;
}

/** Git's own heuristic: a NUL byte in the first 8000 bytes means binary. */
export function looksBinary(sample: Buffer): boolean {
  return sample.subarray(0, 8000).includes(0);
}

/** Lines of a text file the way a diff counts them: a missing final newline still ends a line. */
export function splitLines(text: string): string[] {
  if (text === '') return [];
  const lines = text.split('\n');
  if (lines[lines.length - 1] === '') lines.pop();
  return lines;
}

/** Render a file that git does not track yet as a diff in which every line is new. */
export function addedFileDiff(
  path: string,
  content: Buffer | null,
  limits: DiffLimits = DEFAULT_DIFF_LIMITS,
  budget: DiffBudget = { used: 0 },
): FileDiff {
  const file: FileDiff = {
    path,
    oldPath: null,
    status: 'untracked',
    binary: false,
    tooLarge: false,
    insertions: 0,
    deletions: 0,
    hunks: [],
  };
  // No content means the caller already decided the file is too big to read.
  if (content === null) {
    file.tooLarge = true;
    return file;
  }
  if (looksBinary(content)) {
    file.binary = true;
    return file;
  }
  const lines = splitLines(content.toString('utf8'));
  file.insertions = lines.length;
  if (
    content.length > limits.maxFileBytes ||
    lines.length > limits.maxFileLines ||
    budget.used + content.length > limits.maxTotalBytes
  ) {
    file.tooLarge = true;
    return file;
  }
  budget.used += content.length;
  if (lines.length > 0) {
    file.hunks.push({
      header: `@@ -0,0 +1,${lines.length} @@`,
      lines: lines.map((text, index) => ({ kind: 'add', oldNo: null, newNo: index + 1, text })),
    });
  }
  return file;
}
