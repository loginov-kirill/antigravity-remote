import { describe, expect, it } from 'vitest';
import {
  cleanSuggestedMessage,
  describeChange,
  fallbackCommitMessage,
} from '../src/modules/git/commit-message.ts';
import { addedFileDiff, parseUnifiedDiff, unquotePath } from '../src/modules/git/diff-parser.ts';
import { numstatByPath, parseNameStatusZ, parseNumstatZ, parseStatusV2 } from '../src/modules/git/porcelain.ts';
import { rollupChecks } from '../src/modules/git/service.ts';

const ZERO = '0'.repeat(40);
const OID = 'a'.repeat(40);

describe('parseStatusV2', () => {
  it('reads the branch header', () => {
    const out = [
      `# branch.oid ${OID}`,
      '# branch.head pod/feature',
      '# branch.upstream origin/pod/feature',
      '# branch.ab +3 -2',
      '',
    ].join('\0');
    expect(parseStatusV2(out).header).toEqual({
      oid: OID,
      branch: 'pod/feature',
      upstream: 'origin/pod/feature',
      ahead: 3,
      behind: 2,
    });
  });

  it('treats an upstream that is gone as no upstream', () => {
    const out = [`# branch.oid ${OID}`, '# branch.head topic', '# branch.upstream origin/topic', ''].join('\0');
    expect(parseStatusV2(out).header).toMatchObject({ branch: 'topic', upstream: null, ahead: 0, behind: 0 });
  });

  it('knows a detached HEAD and a repository without commits', () => {
    const detached = parseStatusV2(`# branch.oid ${OID}\0# branch.head (detached)\0`).header;
    expect(detached).toMatchObject({ branch: null, oid: OID });
    const unborn = parseStatusV2('# branch.oid (initial)\0# branch.head main\0').header;
    expect(unborn).toMatchObject({ branch: 'main', oid: null });
  });

  it('keeps spaces in paths and pairs a rename with its source', () => {
    const out = [
      `1 .M N... 100644 100644 100644 ${OID} ${OID} dir with space/file name.txt`,
      `1 A. N... 000000 100644 100644 ${ZERO} ${OID} added.txt`,
      `2 RM N... 100644 100644 100644 ${OID} ${OID} R85 new name.txt`,
      'old name.txt',
      `u UU N... 100644 100644 100644 100644 ${OID} ${OID} ${OID} conflict.txt`,
      `u DU N... 100644 000000 100644 100644 ${OID} ${ZERO} ${OID} deleted by us.txt`,
      '? brand new.txt',
      '',
    ].join('\0');
    expect(parseStatusV2(out).entries).toEqual([
      { path: 'dir with space/file name.txt', oldPath: null, index: null, worktree: 'modified', inHead: true },
      { path: 'added.txt', oldPath: null, index: 'added', worktree: null, inHead: false },
      { path: 'new name.txt', oldPath: 'old name.txt', index: 'renamed', worktree: 'modified', inHead: false },
      { path: 'conflict.txt', oldPath: null, index: null, worktree: 'conflicted', inHead: true },
      { path: 'deleted by us.txt', oldPath: null, index: null, worktree: 'conflicted', inHead: false },
      { path: 'brand new.txt', oldPath: null, index: null, worktree: 'untracked', inHead: false },
    ]);
  });
});

describe('numstat and name-status', () => {
  it('parses plain, binary and renamed rows, tabs in names included', () => {
    const records = ['2\t1\tmod.txt', '-\t-\tlogo.png', '1\t0\t', 'old.txt', 'new.txt', '4\t0\twith\ttab.txt', ''];
    const out = records.join('\0');
    expect(parseNumstatZ(out)).toEqual([
      { path: 'mod.txt', oldPath: null, insertions: 2, deletions: 1, binary: false },
      { path: 'logo.png', oldPath: null, insertions: 0, deletions: 0, binary: true },
      { path: 'new.txt', oldPath: 'old.txt', insertions: 1, deletions: 0, binary: false },
      { path: 'with\ttab.txt', oldPath: null, insertions: 4, deletions: 0, binary: false },
    ]);
  });

  it('adds up the two rows git prints for an unmerged path', () => {
    const rows = parseNumstatZ(['0\t0\tf.txt', '6\t0\tf.txt', ''].join('\0'));
    expect(numstatByPath(rows).get('f.txt')).toMatchObject({ insertions: 6, deletions: 0 });
  });

  it('parses name-status records', () => {
    const out = ['A', 'added.txt', 'M', 'mod file.txt', 'D', 'gone.txt', 'R085', 'old.txt', 'new.txt', ''].join('\0');
    expect(parseNameStatusZ(out)).toEqual([
      { path: 'added.txt', oldPath: null, status: 'added' },
      { path: 'mod file.txt', oldPath: null, status: 'modified' },
      { path: 'gone.txt', oldPath: null, status: 'deleted' },
      { path: 'new.txt', oldPath: 'old.txt', status: 'renamed' },
    ]);
  });
});

describe('unquotePath', () => {
  it('undoes escapes and octal bytes', () => {
    expect(unquotePath('"we\\"ird\\ttab.txt"')).toBe('we"ird\ttab.txt');
    expect(unquotePath('"\\321\\216\\320\\275.txt"')).toBe('юн.txt');
    expect(unquotePath('"back\\\\slash"')).toBe('back\\slash');
    expect(unquotePath('"mixed юн\\n"')).toBe('mixed юн\n');
    expect(unquotePath('plain.txt')).toBe('plain.txt');
  });
});

describe('parseUnifiedDiff', () => {
  it('returns nothing for an empty diff', () => {
    expect(parseUnifiedDiff('')).toEqual([]);
  });

  it('reads quoted names, names with spaces and names that look like prefixes', () => {
    const text = [
      'diff --git "a/we\\"ird\\ttab.txt" "b/we\\"ird\\ttab.txt"',
      'new file mode 100644',
      'index 0000000..bca70f3',
      '--- /dev/null',
      '+++ "b/we\\"ird\\ttab.txt"',
      '@@ -0,0 +1 @@',
      '+q',
      'diff --git a/dir with space/file name.txt b/dir with space/file name.txt',
      'index b478595..9434c9a 100644',
      '--- a/dir with space/file name.txt\t',
      '+++ b/dir with space/file name.txt\t',
      '@@ -1 +1,2 @@',
      ' s',
      '+s2',
      'diff --git a/b/x b/y.bin b/b/x b/y.bin',
      'index 1111111..2222222 100644',
      'Binary files a/b/x b/y.bin and b/b/x b/y.bin differ',
      '',
    ].join('\n');
    const files = parseUnifiedDiff(text);
    expect(files.map((f) => [f.path, f.status, f.binary])).toEqual([
      ['we"ird\ttab.txt', 'added', false],
      ['dir with space/file name.txt', 'modified', false],
      ['b/x b/y.bin', 'modified', true],
    ]);
    expect(files[1]?.hunks[0]?.lines).toEqual([
      { kind: 'context', oldNo: 1, newNo: 1, text: 's' },
      { kind: 'add', oldNo: null, newNo: 2, text: 's2' },
    ]);
  });

  it('does not mistake removed or added text for a file header', () => {
    const text = [
      'diff --git a/notes.md b/notes.md',
      'index 1111111..2222222 100644',
      '--- a/notes.md',
      '+++ b/notes.md',
      '@@ -1,4 +1,4 @@ heading text',
      ' intro',
      '--- a/looks-like-a-header',
      '+++ b/looks-like-a-header',
      ' ',
      '-diff --git a/x b/x',
      '+@@ -1 +1 @@',
      '\\ No newline at end of file',
      '',
    ].join('\n');
    const files = parseUnifiedDiff(text);
    expect(files).toHaveLength(1);
    expect(files[0]).toMatchObject({ path: 'notes.md', insertions: 2, deletions: 2 });
    expect(files[0]?.hunks[0]?.header).toBe('@@ -1,4 +1,4 @@ heading text');
    expect(files[0]?.hunks[0]?.lines).toEqual([
      { kind: 'context', oldNo: 1, newNo: 1, text: 'intro' },
      { kind: 'del', oldNo: 2, newNo: null, text: '-- a/looks-like-a-header' },
      { kind: 'add', oldNo: null, newNo: 2, text: '++ b/looks-like-a-header' },
      { kind: 'context', oldNo: 3, newNo: 3, text: '' },
      { kind: 'del', oldNo: 4, newNo: null, text: 'diff --git a/x b/x' },
      { kind: 'add', oldNo: null, newNo: 4, text: '@@ -1 +1 @@' },
    ]);
  });

  it('keeps several hunks apart, each with its own numbering', () => {
    const text = [
      'diff --git a/f.txt b/f.txt',
      'index 1111111..2222222 100644',
      '--- a/f.txt',
      '+++ b/f.txt',
      '@@ -2,2 +2,3 @@',
      ' two',
      '+two and a half',
      ' three',
      '@@ -40,2 +41 @@ function tail() {',
      '-forty',
      ' forty-one',
      '',
    ].join('\n');
    const [file] = parseUnifiedDiff(text);
    expect(file?.hunks).toHaveLength(2);
    expect(file?.hunks[1]?.lines).toEqual([
      { kind: 'del', oldNo: 40, newNo: null, text: 'forty' },
      { kind: 'context', oldNo: 41, newNo: 41, text: 'forty-one' },
    ]);
  });

  it('reports deletions, pure renames and mode changes', () => {
    const text = [
      'diff --git a/gone.txt b/gone.txt',
      'deleted file mode 100644',
      'index 587be6b..0000000',
      '--- a/gone.txt',
      '+++ /dev/null',
      '@@ -1 +0,0 @@',
      '-x',
      'diff --git a/old name.txt b/new name.txt',
      'similarity index 100%',
      'rename from old name.txt',
      'rename to new name.txt',
      'diff --git a/run.sh b/run.sh',
      'old mode 100644',
      'new mode 100755',
      '',
    ].join('\n');
    expect(parseUnifiedDiff(text).map((f) => [f.path, f.oldPath, f.status, f.hunks.length])).toEqual([
      ['gone.txt', null, 'deleted', 1],
      ['new name.txt', 'old name.txt', 'renamed', 0],
      ['run.sh', null, 'modified', 0],
    ]);
  });

  it('reads a conflicted file against our side', () => {
    const text = [
      'diff --cc f.txt',
      'index 8ba843d,da911e4..0000000',
      '--- a/f.txt',
      '+++ b/f.txt',
      '@@@ -1,3 -1,3 +1,7 @@@',
      '  l1',
      '++<<<<<<< HEAD',
      ' +main',
      '++=======',
      '+ feat',
      '++>>>>>>> feat',
      ' -theirs only',
      '- ours only',
      '  l3',
      '* Unmerged path other.txt',
      '',
    ].join('\n');
    const files = parseUnifiedDiff(text);
    expect(files.map((f) => [f.path, f.status])).toEqual([
      ['f.txt', 'conflicted'],
      ['other.txt', 'conflicted'],
    ]);
    expect(files[0]?.hunks[0]?.lines).toEqual([
      { kind: 'context', oldNo: 1, newNo: 1, text: 'l1' },
      { kind: 'add', oldNo: null, newNo: 2, text: '<<<<<<< HEAD' },
      { kind: 'context', oldNo: 2, newNo: 3, text: 'main' },
      { kind: 'add', oldNo: null, newNo: 4, text: '=======' },
      { kind: 'add', oldNo: null, newNo: 5, text: 'feat' },
      { kind: 'add', oldNo: null, newNo: 6, text: '>>>>>>> feat' },
      { kind: 'del', oldNo: 3, newNo: null, text: 'ours only' },
      { kind: 'context', oldNo: 4, newNo: 7, text: 'l3' },
    ]);
  });

  it('drops the hunks of a file over the limits but still counts its lines', () => {
    const body = Array.from({ length: 30 }, (_, i) => `+line ${i}`);
    const section = (name: string) => [
      `diff --git a/${name} b/${name}`,
      'new file mode 100644',
      'index 0000000..1111111',
      '--- /dev/null',
      `+++ b/${name}`,
      '@@ -0,0 +1,30 @@',
      ...body,
    ];
    const text = `${[...section('one.txt'), ...section('two.txt')].join('\n')}\n`;

    const byLines = parseUnifiedDiff(text, { maxFileBytes: 1_000_000, maxFileLines: 20, maxTotalBytes: 1_000_000 });
    expect(byLines.map((f) => [f.tooLarge, f.hunks.length, f.insertions])).toEqual([
      [true, 0, 30],
      [true, 0, 30],
    ]);

    const byBytes = parseUnifiedDiff(text, { maxFileBytes: 100, maxFileLines: 1_000, maxTotalBytes: 1_000_000 });
    expect(byBytes.every((f) => f.tooLarge && f.hunks.length === 0)).toBe(true);

    // The response budget lets the first file through and cuts the second.
    const byBudget = parseUnifiedDiff(text, { maxFileBytes: 1_000_000, maxFileLines: 1_000, maxTotalBytes: 500 });
    expect(byBudget.map((f) => [f.path, f.tooLarge, f.hunks.length])).toEqual([
      ['one.txt', false, 1],
      ['two.txt', true, 0],
    ]);
  });
});

describe('addedFileDiff', () => {
  it('numbers every line and copes with a missing final newline', () => {
    expect(addedFileDiff('a.txt', Buffer.from('one\ntwo\n')).hunks[0]?.lines).toHaveLength(2);
    expect(addedFileDiff('a.txt', Buffer.from('one\ntwo')).insertions).toBe(2);
    expect(addedFileDiff('a.txt', Buffer.from('')).hunks).toEqual([]);
    expect(addedFileDiff('a.bin', Buffer.from([1, 0, 2]))).toMatchObject({ binary: true, hunks: [] });
    expect(addedFileDiff('big.txt', null)).toMatchObject({ tooLarge: true, hunks: [] });
  });
});

describe('commit message helpers', () => {
  it('cleans up a model answer', () => {
    expect(cleanSuggestedMessage('fix: handle empty input')).toBe('fix: handle empty input');
    expect(cleanSuggestedMessage('"fix: handle empty input."')).toBe('fix: handle empty input');
    expect(cleanSuggestedMessage('Commit message: fix: handle empty input\n')).toBe('fix: handle empty input');
    const chatty = 'Here you go:\n```text\nfeat: add x\n\nWhy.\n```\nHope it fits.';
    expect(cleanSuggestedMessage(chatty)).toBe('feat: add x\n\nWhy.');
    expect(cleanSuggestedMessage('feat: add x\n\n\nBody line.\n\nSigned-off-by: A <a@example.com>\n')).toBe(
      'feat: add x\n\nBody line.',
    );
    expect(cleanSuggestedMessage('  \n ')).toBe('');
  });

  it('builds the same fallback for the same files', () => {
    expect(fallbackCommitMessage([{ path: 'src/a.ts', status: 'modified' }])).toBe('chore: update src/a.ts');
    expect(fallbackCommitMessage([{ path: 'src/new.ts', status: 'untracked' }])).toBe('chore: add src/new.ts');
    expect(fallbackCommitMessage([{ path: 'old.ts', status: 'deleted' }])).toBe('chore: remove old.ts');
    expect(
      fallbackCommitMessage([
        { path: 'src/b.ts', status: 'modified' },
        { path: 'src/a.ts', status: 'added' },
      ]),
    ).toBe('chore: update a.ts and b.ts');
    expect(
      fallbackCommitMessage([
        { path: 'test/a.test.ts', status: 'added' },
        { path: 'test/b.test.ts', status: 'added' },
        { path: 'test/c.test.ts', status: 'added' },
      ]),
    ).toBe('test: add a.test.ts, b.test.ts and c.test.ts');
    expect(
      fallbackCommitMessage(
        ['a', 'b', 'c', 'd'].map((n) => ({ path: `apps/server/src/${n}.ts`, status: 'modified' as const })),
      ),
    ).toBe('chore: update 4 files in apps/server/src');
    expect(fallbackCommitMessage([])).toBe('chore: update files');
  });

  it('caps the description of a large change', () => {
    const big = addedFileDiff('big.txt', Buffer.from(`${'a fairly long line of text\n'.repeat(2000)}`));
    const small = addedFileDiff('small.txt', Buffer.from('tiny\n'));
    const text = describeChange([big, small]);
    expect(text.length).toBeLessThan(6_000);
    expect(text).toContain('A big.txt (+2000 -0)');
    expect(text).toContain('(rest of this file left out)');
    // A huge file does not push the small one out.
    expect(text).toContain('+tiny');
  });
});

describe('the check rollup of a pull request', () => {
  it('is "none" when the pull request has no checks', () => {
    expect(rollupChecks(undefined)).toEqual({ state: 'none', total: 0, passed: 0, failed: 0, pending: 0 });
    expect(rollupChecks([])).toMatchObject({ state: 'none' });
  });

  it('counts check runs and commit statuses together', () => {
    const rollup = [
      { __typename: 'CheckRun', name: 'build', status: 'COMPLETED', conclusion: 'SUCCESS' },
      { __typename: 'CheckRun', name: 'lint', status: 'COMPLETED', conclusion: 'SKIPPED' },
      { __typename: 'StatusContext', context: 'ci/deploy', state: 'SUCCESS' },
    ];
    expect(rollupChecks(rollup)).toEqual({ state: 'passing', total: 3, passed: 3, failed: 0, pending: 0 });
  });

  it('is pending while a run is going and failing as soon as one fails', () => {
    const running = [
      { __typename: 'CheckRun', name: 'build', status: 'IN_PROGRESS', conclusion: '' },
      { __typename: 'CheckRun', name: 'test', status: 'COMPLETED', conclusion: 'SUCCESS' },
    ];
    expect(rollupChecks(running)).toEqual({ state: 'pending', total: 2, passed: 1, failed: 0, pending: 1 });

    const broken = [
      { __typename: 'CheckRun', name: 'build', status: 'COMPLETED', conclusion: 'FAILURE' },
      { __typename: 'CheckRun', name: 'test', status: 'QUEUED', conclusion: '' },
    ];
    expect(rollupChecks(broken)).toMatchObject({ state: 'failing', failed: 1, pending: 1 });
  });

  it('treats an outcome it does not know as still running', () => {
    expect(rollupChecks([{ status: 'COMPLETED', conclusion: 'SOMETHING_NEW' }])).toMatchObject({
      state: 'pending',
      pending: 1,
    });
  });
});
