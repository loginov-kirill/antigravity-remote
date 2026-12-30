import { describe, expect, it } from 'vitest';
import { diffFilePath, parseUnifiedDiff } from './diff.ts';

describe('parseUnifiedDiff', () => {
  it('parses a git diff with numbered lines', () => {
    const diff = [
      'diff --git a/src/app.ts b/src/app.ts',
      'index 1111111..2222222 100644',
      '--- a/src/app.ts',
      '+++ b/src/app.ts',
      '@@ -10,4 +10,5 @@ function main() {',
      ' const a = 1;',
      '-const b = 2;',
      '+const b = 3;',
      '+const c = 4;',
      ' return a;',
      ' }',
      '',
    ].join('\n');
    const parsed = parseUnifiedDiff(diff);
    expect(parsed.files).toHaveLength(1);
    const file = parsed.files[0]!;
    expect(diffFilePath(file)).toBe('src/app.ts');
    expect(file.hunks).toHaveLength(1);
    expect(file.hunks[0]!.header).toBe('@@ -10,4 +10,5 @@ function main() {');
    expect(file.hunks[0]!.lines).toEqual([
      { kind: 'context', oldNo: 10, newNo: 10, text: 'const a = 1;' },
      { kind: 'del', oldNo: 11, newNo: null, text: 'const b = 2;' },
      { kind: 'add', oldNo: null, newNo: 11, text: 'const b = 3;' },
      { kind: 'add', oldNo: null, newNo: 12, text: 'const c = 4;' },
      { kind: 'context', oldNo: 12, newNo: 13, text: 'return a;' },
      { kind: 'context', oldNo: 13, newNo: 14, text: '}' },
    ]);
    expect(parsed.insertions).toBe(2);
    expect(parsed.deletions).toBe(1);
    expect(parsed.maxLineNo).toBe(14);
  });

  it('parses several hunks and several files', () => {
    const diff = [
      '--- a/one.txt',
      '+++ b/one.txt',
      '@@ -1,2 +1,2 @@',
      '-old',
      '+new',
      ' same',
      '@@ -20 +20 @@',
      '-x',
      '+y',
      '--- a/two.txt',
      '+++ b/two.txt',
      '@@ -5,1 +5,2 @@',
      ' keep',
      '+added',
    ].join('\n');
    const parsed = parseUnifiedDiff(diff);
    expect(parsed.files.map(diffFilePath)).toEqual(['one.txt', 'two.txt']);
    expect(parsed.files[0]!.hunks).toHaveLength(2);
    expect(parsed.files[0]!.hunks[1]!.lines).toEqual([
      { kind: 'del', oldNo: 20, newNo: null, text: 'x' },
      { kind: 'add', oldNo: null, newNo: 20, text: 'y' },
    ]);
    expect(parsed.files[1]!.hunks[0]!.lines[1]).toEqual({ kind: 'add', oldNo: null, newNo: 6, text: 'added' });
    expect(parsed.insertions).toBe(3);
    expect(parsed.deletions).toBe(2);
  });

  it('keeps removed and added lines that look like file headers', () => {
    const diff = ['--- a/notes.md', '+++ b/notes.md', '@@ -1,2 +1,2 @@', '--- old rule', '+++ new rule', ' text'].join('\n');
    const parsed = parseUnifiedDiff(diff);
    expect(parsed.files).toHaveLength(1);
    expect(parsed.files[0]!.hunks[0]!.lines).toEqual([
      { kind: 'del', oldNo: 1, newNo: null, text: '-- old rule' },
      { kind: 'add', oldNo: null, newNo: 1, text: '++ new rule' },
      { kind: 'context', oldNo: 2, newNo: 2, text: 'text' },
    ]);
  });

  it('handles new and deleted files', () => {
    const created = parseUnifiedDiff(['--- /dev/null', '+++ b/new.ts', '@@ -0,0 +1,2 @@', '+one', '+two'].join('\n'));
    expect(created.files[0]!.oldPath).toBeNull();
    expect(diffFilePath(created.files[0]!)).toBe('new.ts');
    expect(created.files[0]!.hunks[0]!.lines.map((l) => l.newNo)).toEqual([1, 2]);

    const removed = parseUnifiedDiff(
      ['diff --git a/gone.ts b/gone.ts', 'deleted file mode 100644', '--- a/gone.ts', '+++ /dev/null', '@@ -1,1 +0,0 @@', '-bye'].join('\n'),
    );
    expect(diffFilePath(removed.files[0]!)).toBe('gone.ts');
    expect(removed.deletions).toBe(1);
  });

  it('skips the no-newline marker and accepts CRLF and stripped empty context lines', () => {
    const diff = '@@ -1,3 +1,3 @@\r\n a\r\n\r\n-b\r\n\\ No newline at end of file\r\n+c\r\n';
    const parsed = parseUnifiedDiff(diff);
    expect(parsed.files).toHaveLength(1);
    expect(diffFilePath(parsed.files[0]!)).toBeNull();
    expect(parsed.files[0]!.hunks[0]!.lines).toEqual([
      { kind: 'context', oldNo: 1, newNo: 1, text: 'a' },
      { kind: 'context', oldNo: 2, newNo: 2, text: '' },
      { kind: 'del', oldNo: 3, newNo: null, text: 'b' },
      { kind: 'add', oldNo: null, newNo: 3, text: 'c' },
    ]);
  });

  it('reads on when a hunk header undercounts', () => {
    const parsed = parseUnifiedDiff(['@@ -1,1 +1,1 @@', '-a', '+b', '+extra', ' tail'].join('\n'));
    expect(parsed.files[0]!.hunks[0]!.lines.map((l) => l.kind)).toEqual(['del', 'add', 'add', 'context']);
    expect(parsed.insertions).toBe(2);
  });

  it('reads renames and timestamps in headers', () => {
    const parsed = parseUnifiedDiff(
      [
        'diff --git a/old/name.ts b/new/name.ts',
        'similarity index 90%',
        'rename from old/name.ts',
        'rename to new/name.ts',
        '--- a/old/name.ts\t2024-01-01 10:00:00',
        '+++ b/new/name.ts\t2024-01-02 10:00:00',
        '@@ -1 +1 @@',
        '-a',
        '+b',
      ].join('\n'),
    );
    expect(parsed.files[0]).toMatchObject({ oldPath: 'old/name.ts', newPath: 'new/name.ts' });
  });

  it('treats a body without hunk headers as one hunk from line 1', () => {
    const parsed = parseUnifiedDiff(['--- a/x.txt', '+++ b/x.txt', ' keep', '-drop', '+add'].join('\n'));
    expect(diffFilePath(parsed.files[0]!)).toBe('x.txt');
    expect(parsed.files[0]!.hunks[0]!.lines).toEqual([
      { kind: 'context', oldNo: 1, newNo: 1, text: 'keep' },
      { kind: 'del', oldNo: 2, newNo: null, text: 'drop' },
      { kind: 'add', oldNo: null, newNo: 2, text: 'add' },
    ]);
  });

  it('returns no files for text that is not a diff', () => {
    expect(parseUnifiedDiff('').files).toEqual([]);
    expect(parseUnifiedDiff('Binary files a/x.png and b/x.png differ').files).toEqual([]);
    expect(parseUnifiedDiff('just some words\nand more').files).toEqual([]);
  });
});
