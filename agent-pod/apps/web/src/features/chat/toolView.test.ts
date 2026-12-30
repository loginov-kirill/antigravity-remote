import { describe, expect, it } from 'vitest';
import { contextFillLabel, firstLine, formatElapsed, resultLine, textTail, workspaceLabel } from './format.ts';
import { toolInputView } from './toolView.ts';

describe('toolInputView', () => {
  it('shows the command of a shell call', () => {
    expect(toolInputView('Bash', { command: 'npm test', description: 'Run the tests', timeout: 1000 }, null)).toEqual({
      kind: 'command',
      command: 'npm test',
      note: 'Run the tests',
    });
  });

  it('recognizes a shell-shaped input under another tool name', () => {
    expect(toolInputView('mcp__shell__run', { command: 'ls' }, null)).toEqual({ kind: 'command', command: 'ls', note: null });
    expect(toolInputView('Deploy', { command: 'up', target: 'prod' }, null).kind).toBe('fields');
  });

  it('prefers the diff for edits', () => {
    const diff = '@@ -1 +1 @@\n-a\n+b';
    expect(toolInputView('Edit', { file_path: '/repo/src/a.ts', old_string: 'a', new_string: 'b' }, diff)).toEqual({
      kind: 'diff',
      path: '/repo/src/a.ts',
      diff,
    });
  });

  it('falls back to fields for an edit without a diff', () => {
    const view = toolInputView('Write', { file_path: 'a.txt', content: 'line one\nline two' }, '  ');
    expect(view).toEqual({
      kind: 'fields',
      fields: [
        { key: 'file_path', value: 'a.txt', block: false, truncated: false },
        { key: 'content', value: 'line one\nline two', block: true, truncated: false },
      ],
    });
  });

  it('shows the path and range of a read', () => {
    expect(toolInputView('Read', { file_path: 'src/app.ts' }, null)).toEqual({ kind: 'path', path: 'src/app.ts', detail: null });
    expect(toolInputView('Read', { file_path: 'a', offset: 10, limit: 50 }, null)).toMatchObject({ detail: 'lines 10 to 59' });
    expect(toolInputView('Read', { file_path: 'a', limit: 5 }, null)).toMatchObject({ detail: 'first 5 lines' });
    expect(toolInputView('Read', { file_path: 'a', offset: 7 }, null)).toMatchObject({ detail: 'from line 7' });
  });

  it('lists other inputs as key / value pairs', () => {
    const view = toolInputView('Grep', { pattern: 'TODO', glob: '*.ts', '-n': true, head_limit: 20, path: undefined, extra: null }, null);
    expect(view).toEqual({
      kind: 'fields',
      fields: [
        { key: 'pattern', value: 'TODO', block: false, truncated: false },
        { key: 'glob', value: '*.ts', block: false, truncated: false },
        { key: '-n', value: 'true', block: false, truncated: false },
        { key: 'head_limit', value: '20', block: false, truncated: false },
      ],
    });
  });

  it('prints nested values as JSON and cuts very long ones', () => {
    const view = toolInputView('TodoWrite', { todos: [{ content: 'a', status: 'pending' }], note: 'x'.repeat(5000) }, null);
    if (view.kind !== 'fields') throw new Error('expected fields');
    expect(view.fields[0]).toMatchObject({ key: 'todos', block: true });
    expect(view.fields[0]!.value).toContain('"status": "pending"');
    expect(view.fields[1]).toMatchObject({ truncated: true });
    expect(view.fields[1]!.value).toHaveLength(4000);
  });

  it('copes with inputs that are not objects', () => {
    expect(toolInputView('X', null, null)).toEqual({ kind: 'none' });
    expect(toolInputView('X', {}, null)).toEqual({ kind: 'none' });
    expect(toolInputView('X', 'raw text', null)).toEqual({
      kind: 'fields',
      fields: [{ key: 'input', value: 'raw text', block: false, truncated: false }],
    });
  });
});

describe('format helpers', () => {
  it('formats step times', () => {
    expect(formatElapsed(0)).toBe('0ms');
    expect(formatElapsed(420)).toBe('420ms');
    expect(formatElapsed(1500)).toBe('2s');
    expect(formatElapsed(72_000)).toBe('1m 12s');
  });

  it('builds the turn footer and labels the cost as an estimate', () => {
    expect(resultLine({ ok: true, durationMs: 72_000, numTurns: 5, costUsd: 0.04 })).toBe('Done · 1m 12s · 5 turns · est. $0.04');
    expect(resultLine({ ok: true, durationMs: 3000, numTurns: 1, costUsd: 0 })).toBe('Done · 3s · 1 turn');
    expect(resultLine({ ok: false, durationMs: 0, numTurns: 0, costUsd: 0.001 })).toBe('Failed · est. <$0.01');
  });

  it('labels the context fill and flags it above 80 percent', () => {
    expect(contextFillLabel(0.62)).toEqual({ text: 'Context 62%', high: false });
    expect(contextFillLabel(0.8)).toEqual({ text: 'Context 80%', high: false });
    expect(contextFillLabel(0.81)).toEqual({ text: 'Context 81%', high: true });
    expect(contextFillLabel(1.4)).toEqual({ text: 'Context 100%', high: true });
    expect(contextFillLabel(null)).toBeNull();
    expect(contextFillLabel(undefined)).toBeNull();
  });

  it('names the place a session runs in', () => {
    expect(workspaceLabel({ name: 'main', kind: 'main', branch: 'develop' })).toBe('develop');
    expect(workspaceLabel({ name: 'main', kind: 'main', branch: null })).toBe('Main checkout');
    expect(workspaceLabel({ name: 'fix-login', kind: 'worktree', branch: 'pod/fix-login' })).toBe('fix-login · pod/fix-login');
    expect(workspaceLabel({ name: 'fix-login', kind: 'worktree', branch: 'fix-login' })).toBe('fix-login');
    expect(workspaceLabel(undefined)).toBeNull();
  });

  it('takes the first non-empty line and shortens it', () => {
    expect(firstLine('\n\n  Read the config  \nthen more')).toBe('Read the config');
    expect(firstLine('x'.repeat(200), 20)).toBe(`${'x'.repeat(17)}...`);
    expect(firstLine('')).toBe('');
  });

  it('keeps the end of a long text from a line start', () => {
    expect(textTail('short text\n')).toBe('short text');
    const long = `${'a'.repeat(50)}\n${'b'.repeat(30)}\nlast line`;
    expect(textTail(long, 45)).toBe(`${'b'.repeat(30)}\nlast line`);
  });
});
