import { describe, expect, it } from 'vitest';
import type { DiffHunk, DiffLine, FileChange, GitStatus, ReviewNote } from '@pod/protocol';
import {
  anchorKey,
  capHunks,
  commitPlan,
  countLines,
  countNotes,
  defaultScope,
  detachedNotes,
  fitPath,
  groupChanges,
  gutterDigits,
  lineAnchor,
  navOrder,
  noteForLine,
  notesByAnchor,
  pathBudget,
  pathsOf,
  pickSelection,
  plural,
  prToastText,
  prTone,
  rowActions,
  scopeHolding,
  scopeLists,
  shortHash,
  sortChanges,
  splitPath,
  statParts,
  stepNav,
  subjectInfo,
  syncPlan,
  truncateMiddle,
} from './logic.ts';

const change = (path: string, over: Partial<FileChange> = {}): FileChange => ({
  path,
  oldPath: null,
  status: 'modified',
  staged: false,
  insertions: 1,
  deletions: 0,
  binary: false,
  ...over,
});

const status = (over: Partial<GitStatus> = {}): GitStatus => ({
  workspaceId: 'w',
  branch: 'pod/feature',
  baseBranch: 'main',
  upstream: 'origin/pod/feature',
  ahead: 0,
  behind: 0,
  changes: [],
  branchChanges: [],
  lastCommit: null,
  pullRequest: null,
  baseAhead: 0,
  baseBehind: 0,
  ...over,
});

const line = (kind: DiffLine['kind'], oldNo: number | null, newNo: number | null, text = 'x'): DiffLine => ({
  kind,
  oldNo,
  newNo,
  text,
});

const hunk = (count: number, start = 1): DiffHunk => ({
  header: `@@ -${start},${count} +${start},${count} @@`,
  lines: Array.from({ length: count }, (_, i) => line('context', start + i, start + i, `line ${start + i}`)),
});

describe('grouping and sorting changes', () => {
  it('sorts by path without regard to case and puts conflicts first', () => {
    const sorted = sortChanges([
      change('src/b.ts'),
      change('README.md'),
      change('src/A.ts'),
      change('z/conflict.ts', { status: 'conflicted' }),
    ]);
    expect(sorted.map((c) => c.path)).toEqual(['z/conflict.ts', 'README.md', 'src/A.ts', 'src/b.ts']);
  });

  it('is stable for paths that differ only by case and leaves the input alone', () => {
    const input = [change('b.ts'), change('B.ts'), change('a.ts')];
    expect(sortChanges(input).map((c) => c.path)).toEqual(['a.ts', 'B.ts', 'b.ts']);
    expect(input.map((c) => c.path)).toEqual(['b.ts', 'B.ts', 'a.ts']);
  });

  it('splits staged from unstaged and keeps a partly staged file in both groups', () => {
    const groups = groupChanges([
      change('b.ts'),
      change('a.ts', { staged: true }),
      change('a.ts'),
      change('new.ts', { status: 'untracked' }),
      change('c.ts', { staged: true, status: 'added' }),
    ]);
    expect(groups.staged.map((c) => c.path)).toEqual(['a.ts', 'c.ts']);
    expect(groups.unstaged.map((c) => c.path)).toEqual(['a.ts', 'b.ts', 'new.ts']);
  });

  it('lists a path once per group even when the status repeats it', () => {
    const groups = groupChanges([
      change('a.ts', { staged: true, insertions: 3 }),
      change('a.ts', { staged: true, insertions: 9 }),
      change('a.ts'),
    ]);
    expect(groups.staged).toHaveLength(1);
    expect(groups.staged[0]?.insertions).toBe(3);
    expect(groups.unstaged.map((c) => c.path)).toEqual(['a.ts']);
    expect(sortChanges([change('b.ts'), change('b.ts')])).toHaveLength(1);
  });

  it('builds one sorted list per scope', () => {
    const lists = scopeLists(
      status({
        changes: [change('b.ts'), change('a.ts', { staged: true })],
        branchChanges: [change('z.ts'), change('a.ts')],
      }),
    );
    expect(lists.working.map((c) => c.path)).toEqual(['b.ts']);
    expect(lists.staged.map((c) => c.path)).toEqual(['a.ts']);
    expect(lists.branch.map((c) => c.path)).toEqual(['a.ts', 'z.ts']);
  });

  it('starts on the scope that has something to read', () => {
    expect(defaultScope(scopeLists(status({ changes: [change('a.ts')] })))).toBe('working');
    expect(defaultScope(scopeLists(status({ changes: [change('a.ts', { staged: true })] })))).toBe('staged');
    expect(defaultScope(scopeLists(status({ branchChanges: [change('a.ts')] })))).toBe('working');
  });

  it('adds the old path of a rename only when asked, without duplicates', () => {
    const renamed = change('new/name.ts', { status: 'renamed', oldPath: 'old/name.ts', staged: true });
    expect(pathsOf([renamed, change('a.ts')])).toEqual(['new/name.ts', 'a.ts']);
    expect(pathsOf([renamed, change('old/name.ts')], true)).toEqual(['new/name.ts', 'old/name.ts']);
  });

  it('offers the row actions that fit the scope and the status', () => {
    expect(rowActions(change('a.ts'), 'working')).toEqual({ stage: true, unstage: false, discard: true, open: true });
    expect(rowActions(change('a.ts'), 'staged')).toEqual({ stage: false, unstage: true, discard: false, open: true });
    expect(rowActions(change('a.ts'), 'branch')).toEqual({ stage: false, unstage: false, discard: false, open: true });
    expect(rowActions(change('a.ts', { status: 'deleted' }), 'working').open).toBe(false);
  });
});

describe('selection', () => {
  const paths = ['a.ts', 'b.ts', 'c.ts'];

  it('keeps the wanted file while it is listed and defaults to the first one', () => {
    expect(pickSelection(paths, 'b.ts')).toBe('b.ts');
    expect(pickSelection(paths, null)).toBe('a.ts');
    expect(pickSelection(paths, undefined)).toBe('a.ts');
    expect(pickSelection([], 'a.ts')).toBeNull();
  });

  it('moves to the file that took the place of one that left the list', () => {
    // "b.ts" was at index 1 and got staged: "c.ts" slides into its place.
    expect(pickSelection(['a.ts', 'c.ts'], 'b.ts', 1)).toBe('c.ts');
    // The last file left: fall back to the new last one.
    expect(pickSelection(['a.ts', 'b.ts'], 'c.ts', 2)).toBe('b.ts');
    expect(pickSelection(paths, 'gone.ts', -4)).toBe('a.ts');
  });

  it('finds the other scope that lists a file', () => {
    const lists = scopeLists(
      status({ changes: [change('a.ts'), change('s.ts', { staged: true })], branchChanges: [change('old.ts')] }),
    );
    expect(scopeHolding(lists, 's.ts', 'working')).toBe('staged');
    expect(scopeHolding(lists, 'old.ts', 'working')).toBe('branch');
    expect(scopeHolding(lists, 'a.ts', 'working')).toBeNull();
    expect(scopeHolding(lists, 'nowhere.ts', 'staged')).toBeNull();
  });

  it('walks the rows in drawing order across the staged and working groups', () => {
    const lists = scopeLists(
      status({
        changes: [change('w1.ts'), change('s1.ts', { staged: true }), change('w2.ts')],
        branchChanges: [change('b1.ts')],
      }),
    );
    const order = navOrder(lists, 'working');
    expect(order).toEqual([
      { scope: 'staged', path: 's1.ts' },
      { scope: 'working', path: 'w1.ts' },
      { scope: 'working', path: 'w2.ts' },
    ]);
    expect(navOrder(lists, 'staged')).toEqual(order);
    expect(navOrder(lists, 'branch')).toEqual([{ scope: 'branch', path: 'b1.ts' }]);

    expect(stepNav(order, { scope: 'staged', path: 's1.ts' }, 1)).toEqual({ scope: 'working', path: 'w1.ts' });
    expect(stepNav(order, { scope: 'working', path: 'w1.ts' }, -1)).toEqual({ scope: 'staged', path: 's1.ts' });
    // Both ends hold their place.
    expect(stepNav(order, { scope: 'working', path: 'w2.ts' }, 1)).toEqual({ scope: 'working', path: 'w2.ts' });
    expect(stepNav(order, { scope: 'staged', path: 's1.ts' }, -1)).toEqual({ scope: 'staged', path: 's1.ts' });
    // Without a current row, down starts at the top and up at the bottom.
    expect(stepNav(order, null, 1)).toEqual({ scope: 'staged', path: 's1.ts' });
    expect(stepNav(order, null, -1)).toEqual({ scope: 'working', path: 'w2.ts' });
    expect(stepNav([], null, 1)).toBeNull();
  });
});

describe('splitting a path', () => {
  it('separates the folder, with its slash, from the file name', () => {
    expect(splitPath('src/features/review/ReviewPanel.tsx')).toEqual({
      dir: 'src/features/review/',
      name: 'ReviewPanel.tsx',
    });
    expect(splitPath('README.md')).toEqual({ dir: '', name: 'README.md' });
    expect(splitPath('.github/workflows/ci.yml')).toEqual({ dir: '.github/workflows/', name: 'ci.yml' });
  });

  it('treats an untracked folder as the name', () => {
    expect(splitPath('src/new/')).toEqual({ dir: 'src/', name: 'new/' });
    expect(splitPath('new/')).toEqual({ dir: '', name: 'new/' });
  });

  it('leaves a path that fits alone', () => {
    expect(fitPath('src/app/main.ts', 15)).toEqual({ dir: 'src/app/', name: 'main.ts' });
    expect(fitPath('src/app/main.ts', 80)).toEqual({ dir: 'src/app/', name: 'main.ts' });
  });

  it('drops leading folders first and keeps the ones next to the file', () => {
    const path = 'apps/web/src/features/review/ReviewPanel.tsx';
    expect(fitPath(path, 30)).toEqual({ dir: '.../review/', name: 'ReviewPanel.tsx' });
    expect(fitPath(path, 40)).toEqual({ dir: '.../src/features/review/', name: 'ReviewPanel.tsx' });
    // Not even the nearest folder fits: only the marker stays.
    expect(fitPath(path, 20)).toEqual({ dir: '.../', name: 'ReviewPanel.tsx' });
  });

  it('gives up the folder entirely before touching the name', () => {
    const path = 'apps/web/src/features/review/ReviewPanel.tsx';
    expect(fitPath(path, 17)).toEqual({ dir: '', name: 'ReviewPanel.tsx' });
    expect(fitPath(path, 15)).toEqual({ dir: '', name: 'ReviewPanel.tsx' });
  });

  it('shortens the name in the middle only when it alone is too long, keeping the extension', () => {
    const fitted = fitPath('src/ReviewPanelContainer.test.tsx', 20);
    expect(fitted.dir).toBe('');
    expect(fitted.name).toBe('ReviewPanelC...t.tsx');
    expect(fitted.name).toHaveLength(20);
  });

  it('never returns more characters than the budget', () => {
    const paths = [
      'a/b/c/d/e/f/g/h/file.ts',
      'averyveryverylongfoldername/x.ts',
      'short.ts',
      'deep/er/AnExtremelyLongComponentNameThatGoesOnAndOn.module.css',
    ];
    for (const path of paths) {
      for (let budget = 8; budget <= 70; budget++) {
        const { dir, name } = fitPath(path, budget);
        expect(dir.length + name.length).toBeLessThanOrEqual(budget);
        expect(name.length).toBeGreaterThan(0);
      }
    }
  });

  it('has a floor so a tiny or unmeasured row still shows something', () => {
    expect(fitPath('src/main.ts', 0)).toEqual({ dir: '', name: 'main.ts' });
    expect(fitPath('src/main.ts', Number.NaN)).toEqual({ dir: '', name: 'main.ts' });
  });

  it('truncates in the middle', () => {
    expect(truncateMiddle('short', 10)).toBe('short');
    expect(truncateMiddle('abcdefghijklmnop', 9)).toBe('abcd...op');
    expect(truncateMiddle('Makefile.production', 12)).toHaveLength(12);
  });

  it('turns a measured width into a character budget', () => {
    // 40 columns of 7.2px, 72px taken by the badge and counts: 10 columns reserved.
    expect(pathBudget(40, 72)).toBe(30);
    expect(pathBudget(10, 500)).toBe(8);
    // Not measured yet: do not cut anything in code, CSS handles the overflow.
    expect(pathBudget(0, 72)).toBeGreaterThan(200);
  });

  it('formats the counts of a row', () => {
    expect(statParts({ insertions: 12, deletions: 3, binary: false })).toEqual({ added: '+12', removed: '-3', binary: false });
    expect(statParts({ insertions: 0, deletions: 7, binary: false })).toEqual({ added: null, removed: '-7', binary: false });
    expect(statParts({ insertions: 5, deletions: 5, binary: true })).toEqual({ added: null, removed: null, binary: true });
  });
});

describe('mapping a diff line to a review note', () => {
  it('pins added and context lines to the new file', () => {
    expect(noteForLine('a.ts', line('add', null, 12, 'const x = 1;'), 'Why 1?')).toEqual<ReviewNote>({
      path: 'a.ts',
      line: 12,
      side: 'new',
      lineText: 'const x = 1;',
      note: 'Why 1?',
    });
    expect(noteForLine('a.ts', line('context', 40, 42, 'return x;'), 'Check this')).toMatchObject({
      line: 42,
      side: 'new',
    });
  });

  it('pins removed lines to the old file', () => {
    expect(noteForLine('a.ts', line('del', 7, null, 'legacy();'), 'Still needed')).toEqual<ReviewNote>({
      path: 'a.ts',
      line: 7,
      side: 'old',
      lineText: 'legacy();',
      note: 'Still needed',
    });
  });

  it('trims the note, keeps the line text as it is and refuses an empty note', () => {
    expect(noteForLine('a.ts', line('add', null, 3, '  indented  '), '  fix this \n')).toMatchObject({
      note: 'fix this',
      lineText: '  indented  ',
    });
    expect(noteForLine('a.ts', line('add', null, 3), '   ')).toBeNull();
  });

  it('refuses a line without a number on its side', () => {
    expect(lineAnchor(line('add', 4, null))).toBeNull();
    expect(lineAnchor(line('del', null, 4))).toBeNull();
    expect(noteForLine('a.ts', line('del', null, 4), 'note')).toBeNull();
  });

  it('gives each side its own key so line 5 old and line 5 new do not collide', () => {
    const removed = lineAnchor(line('del', 5, null));
    const added = lineAnchor(line('add', null, 5));
    expect(removed && anchorKey(removed)).toBe('old:5');
    expect(added && anchorKey(added)).toBe('new:5');
  });

  const notes: ReviewNote[] = [
    { path: 'a.ts', line: 2, side: 'new', lineText: 'two', note: 'first' },
    { path: 'b.ts', line: 2, side: 'new', lineText: 'two', note: 'other file' },
    { path: 'a.ts', line: 2, side: 'new', lineText: 'two', note: 'second' },
    { path: 'a.ts', line: 90, side: 'old', lineText: 'gone', note: 'detached' },
  ];

  it('indexes the notes of one file by line and remembers their position in the full list', () => {
    const map = notesByAnchor(notes, 'a.ts');
    expect(map.get('new:2')?.map((n) => [n.index, n.note.note])).toEqual([
      [0, 'first'],
      [2, 'second'],
    ]);
    expect(map.get('old:90')?.[0]?.index).toBe(3);
    expect(notesByAnchor(undefined, 'a.ts').size).toBe(0);
    expect(countNotes(notes, 'a.ts')).toBe(3);
    expect(countNotes(notes, 'c.ts')).toBe(0);
    expect(countNotes(undefined, 'a.ts')).toBe(0);
  });

  it('lists notes whose line is no longer in the diff', () => {
    const hunks: DiffHunk[] = [{ header: '@@', lines: [line('context', 1, 1), line('add', null, 2), line('del', 2, null)] }];
    const detached = detachedNotes(notesByAnchor(notes, 'a.ts'), hunks);
    expect(detached.map((n) => n.note.note)).toEqual(['detached']);
    expect(detachedNotes(notesByAnchor(notes, 'b.ts'), hunks)).toEqual([]);
    expect(detachedNotes(new Map(), hunks)).toEqual([]);
  });
});

describe('long diffs', () => {
  it('returns the same array when everything fits, slack included', () => {
    const hunks = [hunk(300), hunk(150, 500)];
    expect(capHunks(hunks, 400, 80).hunks).toBe(hunks);
    expect(capHunks(hunks, 400, 80)).toMatchObject({ shown: 450, total: 450 });
  });

  it('cuts at the limit, keeps whole hunks by identity and slices the last one', () => {
    const first = hunk(300);
    const second = hunk(300, 1000);
    const third = hunk(300, 2000);
    const capped = capHunks([first, second, third], 400, 80);
    expect(capped.total).toBe(900);
    expect(capped.shown).toBe(400);
    expect(capped.hunks).toHaveLength(2);
    expect(capped.hunks[0]).toBe(first);
    expect(capped.hunks[1]?.header).toBe(second.header);
    expect(capped.hunks[1]?.lines).toHaveLength(100);
    expect(countLines(capped.hunks)).toBe(400);
  });

  it('does not emit an empty hunk when the limit falls on a hunk boundary', () => {
    const capped = capHunks([hunk(400), hunk(400, 1000)], 400, 0);
    expect(capped.hunks).toHaveLength(1);
    expect(capped.shown).toBe(400);
  });

  it('sizes the gutter for the widest line number', () => {
    expect(gutterDigits([])).toBe(2);
    expect(gutterDigits([hunk(5)])).toBe(2);
    expect(gutterDigits([hunk(5, 998)])).toBe(4);
    expect(gutterDigits([{ header: '@@', lines: [line('del', 12345, null)] }])).toBe(5);
  });
});

describe('commit subject marker', () => {
  it('measures only the first line', () => {
    const info = subjectInfo('Add review panel\n\nA long body line that goes far beyond seventy-two characters for sure, really.');
    expect(info).toEqual({ subject: 'Add review panel', length: 16, over: false, overBy: 0 });
  });

  it('stays quiet at exactly 72 characters and marks the 73rd', () => {
    expect(subjectInfo('x'.repeat(72))).toMatchObject({ length: 72, over: false, overBy: 0 });
    expect(subjectInfo('x'.repeat(73))).toMatchObject({ length: 73, over: true, overBy: 1 });
    expect(subjectInfo(`${'x'.repeat(90)}\nbody`)).toMatchObject({ length: 90, over: true, overBy: 18 });
  });

  it('ignores trailing spaces and handles an empty message', () => {
    expect(subjectInfo('Fix typo   ')).toMatchObject({ subject: 'Fix typo', length: 8 });
    expect(subjectInfo('')).toEqual({ subject: '', length: 0, over: false, overBy: 0 });
    expect(subjectInfo('\nbody only')).toMatchObject({ length: 0, over: false });
  });

  it('counts characters, not UTF-16 units', () => {
    expect(subjectInfo('\u{1F600}'.repeat(72)).over).toBe(false);
  });

  it('accepts another limit', () => {
    expect(subjectInfo('x'.repeat(51), 50)).toMatchObject({ over: true, overBy: 1 });
  });
});

describe('commit and sync plans', () => {
  it('commits the index when something is staged and everything otherwise', () => {
    expect(commitPlan([change('a.ts', { staged: true }), change('b.ts')])).toEqual({
      label: 'Commit',
      all: false,
      possible: true,
    });
    expect(commitPlan([change('b.ts')])).toEqual({ label: 'Commit all', all: true, possible: true });
    expect(commitPlan([])).toEqual({ label: 'Commit all', all: true, possible: false });
  });

  it('publishes a branch without upstream and pushes only when ahead', () => {
    expect(syncPlan(status({ upstream: null }))).toMatchObject({ publish: true, canPush: true, canPull: false });
    expect(syncPlan(status({ ahead: 2 }))).toMatchObject({ publish: false, canPush: true });
    expect(syncPlan(status())).toMatchObject({ publish: false, canPush: false, canPull: false });
    expect(syncPlan(status({ behind: 3 }))).toMatchObject({ canPull: true });
  });

  it('offers a pull request only for branch work without one', () => {
    const withWork = { branchChanges: [change('a.ts')] };
    expect(syncPlan(status(withWork)).canCreatePr).toBe(true);
    expect(syncPlan(status()).canCreatePr).toBe(false);
    expect(syncPlan(status({ ...withWork, baseBranch: null })).canCreatePr).toBe(false);
    expect(syncPlan(status({ ...withWork, branch: 'main' })).canCreatePr).toBe(false);
    expect(
      syncPlan(status({ ...withWork, pullRequest: { number: 4, url: 'https://example.com/pr/4', state: 'OPEN', title: 't', checks: null } }))
        .canCreatePr,
    ).toBe(false);
  });

  it('does nothing on a detached head', () => {
    expect(syncPlan(status({ branch: null, upstream: null, branchChanges: [change('a.ts')] }))).toEqual({
      publish: false,
      canPush: false,
      canPull: false,
      canCreatePr: false,
    });
  });

  it('formats the small labels', () => {
    expect(shortHash('0123456789abcdef')).toBe('0123456');
    expect(plural(1, 'note')).toBe('1 note');
    expect(plural(3, 'note')).toBe('3 notes');
    expect(prTone('OPEN')).toBe('open');
    expect(prTone('draft')).toBe('draft');
    expect(prTone('MERGED')).toBe('merged');
    expect(prTone('Closed')).toBe('closed');
    expect(prToastText({ number: 12, url: 'https://example.com/pr/12', state: 'OPEN', title: 't', checks: null })).toBe(
      'Pull request #12 opened: https://example.com/pr/12',
    );
  });
});
