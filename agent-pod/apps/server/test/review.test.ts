import type { FileDiff } from '@pod/protocol';
import { describe, expect, it } from 'vitest';
import { buildPrompt, diffForPrompt, parseReview } from '../src/modules/review/prompt.ts';
import { turnFinished } from '../src/modules/review/index.ts';

function fileDiff(path: string, lines: { no: number; text: string; kind?: 'add' | 'context' }[]): FileDiff {
  return {
    path,
    oldPath: null,
    status: 'modified',
    binary: false,
    tooLarge: false,
    insertions: lines.length,
    deletions: 0,
    hunks: [
      {
        header: `@@ -1,1 +1,${lines.length} @@`,
        lines: lines.map((line) => ({ kind: line.kind ?? 'add', oldNo: null, newNo: line.no, text: line.text })),
      },
    ],
  };
}

const FILES = [
  fileDiff('src/a.ts', [
    { no: 10, text: 'const value = input!;' },
    { no: 11, text: 'return value.trim();' },
  ]),
  fileDiff('src/b.ts', [{ no: 3, text: 'export const b = 1;' }]),
];

describe('the diff handed to the model', () => {
  it('numbers the lines and marks what changed', () => {
    const { text, clipped } = diffForPrompt(FILES);
    expect(clipped).toBe(false);
    expect(text).toContain('--- src/a.ts (modified, +2 -0)');
    expect(text).toContain('   10 +const value = input!;');
  });

  it('stops at the size limit instead of sending a huge prompt', () => {
    const { text, clipped } = diffForPrompt(FILES, 60);
    expect(clipped).toBe(true);
    expect(text.length).toBeLessThanOrEqual(60);
  });

  it('leaves out binary and oversized files', () => {
    const binary: FileDiff = { ...fileDiff('logo.png', []), binary: true };
    expect(diffForPrompt([binary]).text).toBe('');
  });

  it('asks for JSON and says when the diff was cut', () => {
    expect(buildPrompt('diff', false)).toContain('Answer with JSON only');
    expect(buildPrompt('diff', true)).toContain('cut short');
  });
});

describe('reading the answer', () => {
  it('keeps findings that point at a real line', () => {
    const answer = JSON.stringify({
      summary: 'Adds a helper.',
      findings: [{ path: 'src/a.ts', line: 10, note: 'The non-null assertion hides an empty input.' }],
    });
    expect(parseReview(answer, FILES)).toEqual({
      summary: 'Adds a helper.',
      notes: [
        {
          path: 'src/a.ts',
          line: 10,
          side: 'new',
          lineText: 'const value = input!;',
          note: 'The non-null assertion hides an empty input.',
        },
      ],
    });
  });

  it('drops a finding on a file or a line the diff does not have', () => {
    const answer = JSON.stringify({
      findings: [
        { path: 'src/zzz.ts', line: 1, note: 'nope' },
        { path: 'src/a.ts', line: 900, note: 'nope' },
        { path: 'src/a.ts', line: 11, note: '' },
      ],
    });
    expect(parseReview(answer, FILES).notes).toEqual([]);
  });

  it('keeps one note per line', () => {
    const answer = JSON.stringify({
      findings: [
        { path: 'src/a.ts', line: 10, note: 'first' },
        { path: 'src/a.ts', line: 10, note: 'second' },
      ],
    });
    expect(parseReview(answer, FILES).notes).toHaveLength(1);
  });

  it('survives code fences and surrounding prose', () => {
    const fenced = '```json\n{"summary":"ok","findings":[]}\n```';
    expect(parseReview(fenced, FILES)).toEqual({ summary: 'ok', notes: [] });
    const chatty = 'Here you go: {"summary":"ok","findings":[]} hope that helps';
    expect(parseReview(chatty, FILES).summary).toBe('ok');
  });

  it('is empty when the answer is not JSON at all', () => {
    expect(parseReview('I could not review this.', FILES)).toEqual({ summary: '', notes: [] });
  });
});

describe('when an automatic review runs', () => {
  it('runs on a finished turn only', () => {
    expect(turnFinished('running', 'completed')).toBe(true);
    expect(turnFinished('running', 'idle')).toBe(true);
    expect(turnFinished('running', 'error')).toBe(false);
    expect(turnFinished('idle', 'completed')).toBe(false);
  });
});
