import { asRecord, asString } from './text.ts';
import { displayPath } from './tool-summary.ts';

type Op = { kind: 'eq' | 'del' | 'add'; line: string };

/** Beyond this many cells the line matcher falls back to "replace everything". */
const LCS_CELL_LIMIT = 1_500_000;
const DIFF_CHAR_LIMIT = 120_000;

function splitLines(text: string): string[] {
  if (text === '') return [];
  const lines = text.split('\n');
  if (lines[lines.length - 1] === '') lines.pop();
  return lines.map((line) => (line.endsWith('\r') ? line.slice(0, -1) : line));
}

/** Longest-common-subsequence line diff, with shared head and tail peeled off first. */
function diffLines(a: string[], b: string[]): Op[] {
  let start = 0;
  while (start < a.length && start < b.length && a[start] === b[start]) start++;
  let endA = a.length;
  let endB = b.length;
  while (endA > start && endB > start && a[endA - 1] === b[endB - 1]) {
    endA--;
    endB--;
  }
  const ops: Op[] = [];
  for (let i = 0; i < start; i++) ops.push({ kind: 'eq', line: a[i] as string });

  const midA = a.slice(start, endA);
  const midB = b.slice(start, endB);
  const n = midA.length;
  const m = midB.length;
  if (n === 0 || m === 0 || n * m > LCS_CELL_LIMIT) {
    for (const line of midA) ops.push({ kind: 'del', line });
    for (const line of midB) ops.push({ kind: 'add', line });
  } else {
    const width = m + 1;
    const table = new Uint32Array((n + 1) * width);
    for (let i = n - 1; i >= 0; i--) {
      for (let j = m - 1; j >= 0; j--) {
        table[i * width + j] =
          midA[i] === midB[j]
            ? (table[(i + 1) * width + j + 1] as number) + 1
            : Math.max(table[(i + 1) * width + j] as number, table[i * width + j + 1] as number);
      }
    }
    let i = 0;
    let j = 0;
    while (i < n && j < m) {
      if (midA[i] === midB[j]) {
        ops.push({ kind: 'eq', line: midA[i] as string });
        i++;
        j++;
      } else if ((table[(i + 1) * width + j] as number) >= (table[i * width + j + 1] as number)) {
        ops.push({ kind: 'del', line: midA[i] as string });
        i++;
      } else {
        ops.push({ kind: 'add', line: midB[j] as string });
        j++;
      }
    }
    while (i < n) ops.push({ kind: 'del', line: midA[i++] as string });
    while (j < m) ops.push({ kind: 'add', line: midB[j++] as string });
  }

  for (let i = endA; i < a.length; i++) ops.push({ kind: 'eq', line: a[i] as string });
  return ops;
}

/** Workspace-relative paths get the usual a/ and b/ prefixes; anything else is shown as it is. */
function side(prefix: string, shown: string): string {
  return shown.startsWith('/') || shown.startsWith('~') ? shown : `${prefix}/${shown}`;
}

function header(oldPath: string | null, newPath: string | null): string[] {
  return [
    oldPath ? `--- ${side('a', oldPath)}` : '--- /dev/null',
    newPath ? `+++ ${side('b', newPath)}` : '+++ /dev/null',
  ];
}

function range(start: number, count: number): string {
  // Unified diff convention: an empty range points at the line before it.
  if (count === 0) return `${Math.max(0, start - 1)},0`;
  return count === 1 ? `${start}` : `${start},${count}`;
}

/** Hunks only, no file header. `oldStart` and `newStart` are the line numbers of the first line. */
function hunksFor(oldText: string, newText: string, context: number, oldStart: number, newStart: number): string[] {
  const ops = diffLines(splitLines(oldText), splitLines(newText));
  const changed: number[] = [];
  ops.forEach((op, index) => {
    if (op.kind !== 'eq') changed.push(index);
  });
  if (changed.length === 0) return [];

  // Group changes whose context windows touch into one hunk.
  const groups: Array<[number, number]> = [];
  let from = Math.max(0, (changed[0] as number) - context);
  let to = Math.min(ops.length - 1, (changed[0] as number) + context);
  for (const index of changed.slice(1)) {
    if (index - context <= to + 1) {
      to = Math.min(ops.length - 1, index + context);
    } else {
      groups.push([from, to]);
      from = Math.max(0, index - context);
      to = Math.min(ops.length - 1, index + context);
    }
  }
  groups.push([from, to]);

  const out: string[] = [];
  let oldNo = oldStart;
  let newNo = newStart;
  let cursor = 0;
  for (const [start, end] of groups) {
    for (; cursor < start; cursor++) {
      const op = ops[cursor] as Op;
      if (op.kind !== 'add') oldNo++;
      if (op.kind !== 'del') newNo++;
    }
    const body: string[] = [];
    const hunkOld = oldNo;
    const hunkNew = newNo;
    let oldCount = 0;
    let newCount = 0;
    for (; cursor <= end; cursor++) {
      const op = ops[cursor] as Op;
      if (op.kind === 'eq') {
        body.push(` ${op.line}`);
        oldCount++;
        newCount++;
      } else if (op.kind === 'del') {
        body.push(`-${op.line}`);
        oldCount++;
      } else {
        body.push(`+${op.line}`);
        newCount++;
      }
    }
    oldNo += oldCount;
    newNo += newCount;
    out.push(`@@ -${range(hunkOld, oldCount)} +${range(hunkNew, newCount)} @@`, ...body);
  }
  return out;
}

function finish(lines: string[]): string {
  const text = `${lines.join('\n')}\n`;
  if (text.length <= DIFF_CHAR_LIMIT) return text;
  const cut = text.slice(0, DIFF_CHAR_LIMIT);
  return `${cut.slice(0, cut.lastIndexOf('\n') + 1)}\\ Diff shortened: ${text.length - DIFF_CHAR_LIMIT} more characters\n`;
}

export interface UnifiedDiffOptions {
  /** Null marks a file that does not exist on that side. */
  oldPath: string | null;
  newPath: string | null;
  context?: number;
  oldStart?: number;
  newStart?: number;
}

/** A unified diff of two texts, or null when they are identical. */
export function unifiedDiff(oldText: string, newText: string, opts: UnifiedDiffOptions): string | null {
  const hunks = hunksFor(oldText, newText, opts.context ?? 3, opts.oldStart ?? 1, opts.newStart ?? 1);
  if (hunks.length === 0) return null;
  return finish([...header(opts.oldPath, opts.newPath), ...hunks]);
}

/**
 * A preview diff built from a tool input alone, before the tool has run.
 * Edit inputs carry only the replaced snippet, so line numbers start at 1;
 * `diffFromStructuredPatch` replaces the preview with real numbers afterwards.
 */
export function toolDiff(name: string, rawInput: unknown, cwd: string): string | null {
  const input = asRecord(rawInput);
  switch (name) {
    case 'Edit': {
      const file = asString(input.file_path);
      const oldString = asString(input.old_string);
      const newString = asString(input.new_string);
      if (!file || oldString === null || newString === null) return null;
      const shown = displayPath(file, cwd);
      return unifiedDiff(oldString, newString, { oldPath: shown, newPath: shown });
    }
    case 'MultiEdit': {
      const file = asString(input.file_path);
      if (!file || !Array.isArray(input.edits)) return null;
      const shown = displayPath(file, cwd);
      const hunks: string[] = [];
      for (const raw of input.edits) {
        const edit = asRecord(raw);
        const oldString = asString(edit.old_string);
        const newString = asString(edit.new_string);
        if (oldString === null || newString === null) continue;
        hunks.push(...hunksFor(oldString, newString, 3, 1, 1));
      }
      if (hunks.length === 0) return null;
      return finish([...header(shown, shown), ...hunks]);
    }
    case 'Write': {
      const file = asString(input.file_path);
      const content = asString(input.content);
      if (!file || content === null) return null;
      // Whether the file already exists is not known from the input; the tool result settles it.
      return unifiedDiff('', content, { oldPath: null, newPath: displayPath(file, cwd) }) ??
        finish([...header(null, displayPath(file, cwd))]);
    }
    case 'NotebookEdit': {
      const file = asString(input.notebook_path);
      const source = asString(input.new_source);
      if (!file || source === null) return null;
      const shown = displayPath(file, cwd);
      if (asString(input.edit_mode) === 'delete') return null;
      // The cell being replaced is not part of the input, so only the new source can be shown.
      return unifiedDiff('', source, { oldPath: shown, newPath: shown });
    }
    default:
      return null;
  }
}

interface PatchHunk {
  oldStart: number;
  oldLines: number;
  newStart: number;
  newLines: number;
  lines: string[];
}

function isPatchHunk(value: unknown): value is PatchHunk {
  const hunk = asRecord(value);
  return (
    typeof hunk.oldStart === 'number' &&
    typeof hunk.oldLines === 'number' &&
    typeof hunk.newStart === 'number' &&
    typeof hunk.newLines === 'number' &&
    Array.isArray(hunk.lines) &&
    hunk.lines.every((line) => typeof line === 'string')
  );
}

/**
 * The diff Claude Code itself computed for an Edit or Write, taken from the
 * structured tool result. Unlike the preview it has the real line numbers.
 */
export function diffFromStructuredPatch(filePath: string, rawResult: unknown, cwd: string): string | null {
  const result = asRecord(rawResult);
  const patch = result.structuredPatch;
  if (!Array.isArray(patch) || patch.length === 0 || !patch.every(isPatchHunk)) return null;
  const shown = displayPath(asString(result.filePath) ?? filePath, cwd);
  const created = result.type === 'create';
  const lines = header(created ? null : shown, shown);
  for (const hunk of patch) {
    lines.push(`@@ -${range(hunk.oldStart, hunk.oldLines)} +${range(hunk.newStart, hunk.newLines)} @@`);
    for (const line of hunk.lines) lines.push(line.startsWith('\\') ? line : line.replace(/\r$/, ''));
  }
  return finish(lines);
}
