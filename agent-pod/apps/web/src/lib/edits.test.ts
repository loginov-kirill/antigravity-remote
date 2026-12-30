import { describe, expect, it } from 'vitest';
import {
  countDiffLines,
  editedPathOf,
  folderFreshness,
  freshness,
  HOT_EDIT_MS,
  RECENT_EDIT_MS,
  withEdit,
} from './edits.ts';

const tool = (name: string, summary: string) => ({ kind: 'tool' as const, name, summary });

describe('editedPathOf', () => {
  it('reads the workspace path out of an edit summary', () => {
    expect(editedPathOf(tool('Edit', 'Edit src/app.ts'))).toBe('src/app.ts');
    expect(editedPathOf(tool('Write', 'Write README.md'))).toBe('README.md');
    expect(editedPathOf(tool('MultiEdit', 'Edit ./src/b.ts'))).toBe('src/b.ts');
    expect(editedPathOf(tool('NotebookEdit', 'Edit notebook notes/a.ipynb'))).toBe('notes/a.ipynb');
  });

  it('ignores tools that do not change files, and files outside the workspace', () => {
    expect(editedPathOf(tool('Read', 'Read src/app.ts'))).toBeNull();
    expect(editedPathOf(tool('Bash', 'Run npm test'))).toBeNull();
    expect(editedPathOf(tool('Edit', 'Edit ~/notes.md'))).toBeNull();
    expect(editedPathOf(tool('Write', 'Write /etc/hosts'))).toBeNull();
    expect(editedPathOf(tool('Edit', 'Edit ../other/file.ts'))).toBeNull();
    expect(editedPathOf(tool('Edit', 'Edit a file'))).toBe('a file');
    expect(editedPathOf({ kind: 'user' as never, name: 'Edit', summary: 'Edit x' })).toBeNull();
  });
});

describe('countDiffLines', () => {
  it('counts added and removed lines, not the file headers', () => {
    const diff = ['--- a/x.ts', '+++ b/x.ts', '@@ -1,2 +1,3 @@', ' same', '-old', '+new', '+more'].join('\n');
    expect(countDiffLines(diff)).toEqual({ insertions: 2, deletions: 1 });
    expect(countDiffLines(null)).toEqual({ insertions: 0, deletions: 0 });
  });
});

describe('freshness', () => {
  it('is hot right after an edit, warm for a while, then gone', () => {
    const now = 100_000;
    expect(freshness(undefined, now)).toBeNull();
    expect(freshness(now - 1_000, now)).toBe('hot');
    expect(freshness(now - HOT_EDIT_MS - 1, now)).toBe('warm');
    expect(freshness(now - RECENT_EDIT_MS, now)).toBeNull();
    // A clock that is slightly ahead on another device still reads as fresh.
    expect(freshness(now + 500, now)).toBe('hot');
  });

  it('records an edit and drops the stale ones', () => {
    const now = 500_000;
    const edits = withEdit({ 'old.ts': now - RECENT_EDIT_MS - 1, 'kept.ts': now - 1_000 }, 'new.ts', now);
    expect(Object.keys(edits).sort()).toEqual(['kept.ts', 'new.ts']);
    expect(edits['new.ts']).toBe(now);
  });

  it('gives a folder the freshness of its newest file', () => {
    const now = 900_000;
    const edits = { 'src/a.ts': now - 60_000, 'src/deep/b.ts': now - 2_000, 'other.ts': now };
    expect(folderFreshness(edits, 'src', now)).toBe('hot');
    expect(folderFreshness(edits, 'src/deep', now)).toBe('hot');
    expect(folderFreshness({ 'src/a.ts': now - 60_000 }, 'src', now)).toBe('warm');
    expect(folderFreshness(edits, 'docs', now)).toBeNull();
    // "src2" is not inside "src".
    expect(folderFreshness({ 'src2/a.ts': now }, 'src', now)).toBeNull();
    expect(folderFreshness(undefined, 'src', now)).toBeNull();
  });
});
