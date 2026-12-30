import type { DiffHunk, DiffLine } from '@pod/protocol';

export interface ParsedDiffFile {
  oldPath: string | null;
  newPath: string | null;
  hunks: DiffHunk[];
}

export interface ParsedDiff {
  files: ParsedDiffFile[];
  insertions: number;
  deletions: number;
  /** Largest line number that appears, for sizing the gutter. */
  maxLineNo: number;
}

const HUNK_HEADER = /^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@/;
const FILE_HEADER = /^(diff --git |index |--- |\+\+\+ |\\)/;
// A changed line, as opposed to a "--- " or "+++ " file header.
const CHANGED_LINE = /^[+-](?![+-]{2} )/;

function cleanPath(raw: string): string | null {
  // "--- a/src/app.ts\t2024-01-01 ..." carries a timestamp after a tab.
  const path = raw.split('\t')[0]!.trim();
  if (!path || path === '/dev/null') return null;
  return path.replace(/^[ab]\//, '');
}

/**
 * Parse a unified diff string into files, hunks and numbered lines. Tolerant
 * of what tools really emit: git headers, bare "---/+++" headers, hunks with
 * no file header at all, and a patch body with no hunk header.
 */
export function parseUnifiedDiff(diff: string): ParsedDiff {
  const lines = diff.replace(/\r\n/g, '\n').split('\n');
  if (lines[lines.length - 1] === '') lines.pop();

  const files: ParsedDiffFile[] = [];
  const cur: { file: ParsedDiffFile | null; hunk: DiffHunk | null } = { file: null, hunk: null };
  let oldNo = 0;
  let newNo = 0;
  // Lines the current hunk header still promises. While any are left, a line
  // is content even when it looks like a header ("--- x" can be a removed line).
  let oldLeft = 0;
  let newLeft = 0;
  let insertions = 0;
  let deletions = 0;
  let maxLineNo = 0;

  const startFile = (): ParsedDiffFile => {
    const file: ParsedDiffFile = { oldPath: null, newPath: null, hunks: [] };
    files.push(file);
    cur.file = file;
    cur.hunk = null;
    return file;
  };

  const startHunk = (header: string): void => {
    const hunk: DiffHunk = { header, lines: [] };
    (cur.file ?? startFile()).hunks.push(hunk);
    cur.hunk = hunk;
  };

  const push = (kind: DiffLine['kind'], text: string): void => {
    if (!cur.hunk) return;
    cur.hunk.lines.push({
      kind,
      oldNo: kind === 'add' ? null : oldNo,
      newNo: kind === 'del' ? null : newNo,
      text,
    });
    if (kind !== 'add') {
      maxLineNo = Math.max(maxLineNo, oldNo);
      oldNo += 1;
      oldLeft -= 1;
    }
    if (kind !== 'del') {
      maxLineNo = Math.max(maxLineNo, newNo);
      newNo += 1;
      newLeft -= 1;
    }
    if (kind === 'add') insertions += 1;
    if (kind === 'del') deletions += 1;
  };

  const content = (line: string): boolean => {
    const mark = line[0];
    if (mark === '+') push('add', line.slice(1));
    else if (mark === '-') push('del', line.slice(1));
    // Some tools strip the single space of an empty context line.
    else if (mark === ' ' || mark === undefined) push('context', line.slice(1));
    else return false;
    return true;
  };

  for (const line of lines) {
    // "\ No newline at end of file" describes the line above it.
    if (line.startsWith('\\')) continue;

    if (cur.hunk && (oldLeft > 0 || newLeft > 0) && content(line)) continue;

    const header = HUNK_HEADER.exec(line);
    if (header) {
      startHunk(line);
      oldNo = Number(header[1]);
      newNo = Number(header[3]);
      oldLeft = header[2] === undefined ? 1 : Number(header[2]);
      newLeft = header[4] === undefined ? 1 : Number(header[4]);
      continue;
    }
    if (line.startsWith('diff --git ')) {
      const file = startFile();
      const paths = /^diff --git a\/(.+) b\/(.+)$/.exec(line);
      if (paths) {
        file.oldPath = paths[1]!;
        file.newPath = paths[2]!;
      }
      continue;
    }
    if (line.startsWith('--- ')) {
      const file = !cur.file || cur.file.hunks.length ? startFile() : cur.file;
      file.oldPath = cleanPath(line.slice(4));
      continue;
    }
    if (line.startsWith('+++ ')) {
      const file = cur.file ?? startFile();
      const path = cleanPath(line.slice(4));
      // A deleted file has no new side: keep the name the git header gave.
      if (path || !file.oldPath) file.newPath = path;
      continue;
    }
    if (line.startsWith('rename from ') && cur.file) {
      cur.file.oldPath = line.slice('rename from '.length).trim();
      continue;
    }
    if (line.startsWith('rename to ') && cur.file) {
      cur.file.newPath = line.slice('rename to '.length).trim();
      continue;
    }
    // A hunk whose header undercounted: keep reading its lines.
    if (cur.hunk && /^[ +-]/.test(line)) content(line);
  }

  // No hunk header anywhere: treat a bare +/- body as one hunk from line 1.
  if (!files.some((f) => f.hunks.length) && lines.some((l) => CHANGED_LINE.test(l))) {
    startHunk('');
    oldNo = 1;
    newNo = 1;
    for (const line of lines) {
      if (!FILE_HEADER.test(line)) content(line);
    }
  }

  return { files: files.filter((f) => f.hunks.length), insertions, deletions, maxLineNo };
}

/** The path a file should be shown under. */
export function diffFilePath(file: ParsedDiffFile): string | null {
  return file.newPath ?? file.oldPath;
}
