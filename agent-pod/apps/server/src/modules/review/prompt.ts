import type { FileDiff, ReviewNote } from '@pod/protocol';

/** Characters of diff the prompt may carry. Beyond this the tail is dropped. */
export const MAX_DIFF_CHARS = 120_000;
const MAX_NOTES = 12;

/** The added and context lines of a file, keyed by their new line number. */
function newLines(file: FileDiff): Map<number, string> {
  const lines = new Map<number, string>();
  for (const hunk of file.hunks) {
    for (const line of hunk.lines) {
      if (line.newNo !== null) lines.set(line.newNo, line.text);
    }
  }
  return lines;
}

/** The diff as text the model can read: one block per file, line numbers on the left. */
export function diffForPrompt(files: readonly FileDiff[], max = MAX_DIFF_CHARS): { text: string; clipped: boolean } {
  const parts: string[] = [];
  let used = 0;
  let clipped = false;
  for (const file of files) {
    if (file.binary || file.tooLarge) continue;
    const head = `--- ${file.path} (${file.status}, +${file.insertions} -${file.deletions})`;
    const body: string[] = [head];
    for (const hunk of file.hunks) {
      for (const line of hunk.lines) {
        const mark = line.kind === 'add' ? '+' : line.kind === 'del' ? '-' : ' ';
        const number = line.newNo ?? line.oldNo ?? '';
        body.push(`${String(number).padStart(5)} ${mark}${line.text}`);
      }
    }
    const block = `${body.join('\n')}\n`;
    if (used + block.length > max) {
      clipped = true;
      break;
    }
    parts.push(block);
    used += block.length;
  }
  return { text: parts.join('\n'), clipped };
}

export function buildPrompt(diff: string, clipped: boolean): string {
  return [
    'Review this diff the way a careful colleague would, and report only real problems:',
    'bugs, broken edge cases, missing error handling, security mistakes, dead or duplicated code.',
    'Skip style opinions, praise and anything you are not sure about.',
    '',
    'Answer with JSON only, no prose and no code fences:',
    '{"summary": "<one sentence about the change, or an empty string>",',
    ' "findings": [{"path": "<file path exactly as in the diff>", "line": <line number on the left>, "note": "<what is wrong, one or two sentences>"}]}',
    `At most ${MAX_NOTES} findings. An empty findings array is the right answer when the diff looks fine.`,
    clipped ? 'The diff below was cut short, so judge only what is here.' : '',
    '',
    diff,
  ]
    .filter((part) => part !== '')
    .join('\n');
}

interface ParsedReview {
  summary: string;
  notes: ReviewNote[];
}

function jsonBody(answer: string): unknown {
  const text = answer.trim().replace(/^```(?:json)?\s*/i, '').replace(/```$/, '').trim();
  try {
    return JSON.parse(text);
  } catch {
    // A model that wrapped the object in a sentence: take the outermost braces.
    const start = text.indexOf('{');
    const end = text.lastIndexOf('}');
    if (start === -1 || end <= start) return null;
    try {
      return JSON.parse(text.slice(start, end + 1));
    } catch {
      return null;
    }
  }
}

/**
 * Turn the model's answer into review notes, dropping anything that does not
 * point at a line of the diff. Nothing reaches the review panel unchecked.
 */
export function parseReview(answer: string, files: readonly FileDiff[]): ParsedReview {
  const parsed = jsonBody(answer) as { summary?: unknown; findings?: unknown } | null;
  if (!parsed || typeof parsed !== 'object') return { summary: '', notes: [] };
  const byPath = new Map(files.map((file) => [file.path, newLines(file)]));
  const notes: ReviewNote[] = [];
  const findings = Array.isArray(parsed.findings) ? parsed.findings : [];

  for (const raw of findings) {
    if (notes.length >= MAX_NOTES) break;
    const finding = (raw ?? {}) as Record<string, unknown>;
    const path = typeof finding.path === 'string' ? finding.path : '';
    const note = typeof finding.note === 'string' ? finding.note.trim() : '';
    const line = Number(finding.line);
    const lines = byPath.get(path);
    if (!path || !note || !lines || !Number.isFinite(line)) continue;
    const at = Math.max(1, Math.floor(line));
    const lineText = lines.get(at);
    if (lineText === undefined) continue;
    if (notes.some((one) => one.path === path && one.line === at)) continue;
    notes.push({ path, line: at, side: 'new', lineText, note: note.slice(0, 2000) });
  }

  const summary = typeof parsed.summary === 'string' ? parsed.summary.trim().slice(0, 500) : '';
  return { summary, notes };
}
