import { describe, expect, it } from 'vitest';
import type { SessionTodo } from '@pod/protocol';
import { compactTodos, progressLabel, showTodos, todoProgress } from './todos.ts';

const todo = (content: string, status: SessionTodo['status'], activeForm: string | null = null): SessionTodo => ({
  content,
  status,
  activeForm,
});

const list: SessionTodo[] = [
  todo('Read the code', 'completed', 'Reading the code'),
  todo('Fix the bug', 'in_progress', 'Fixing the bug'),
  todo('Run the tests', 'pending', 'Running the tests'),
  todo('Write it up', 'pending'),
];

describe('todoProgress', () => {
  it('counts the finished items and names the active one in its present-tense form', () => {
    expect(todoProgress(list)).toEqual({ total: 4, done: 1, active: 'Fixing the bug', ratio: 0.25 });
    expect(todoProgress([todo('Only one', 'in_progress')])?.active).toBe('Only one');
    expect(todoProgress([])).toBeNull();
    expect(todoProgress(undefined)).toBeNull();
  });

  it('labels the progress long and short', () => {
    const progress = todoProgress(list)!;
    expect(progressLabel(progress)).toBe('1 of 4');
    expect(progressLabel(progress, true)).toBe('1/4');
  });
});

describe('showTodos', () => {
  it('shows an unfinished list whatever the phase, and a finished one only while live', () => {
    expect(showTodos({ todos: list, phase: 'idle' })).toBe(true);
    const done = list.map((entry) => ({ ...entry, status: 'completed' as const }));
    expect(showTodos({ todos: done, phase: 'running' })).toBe(true);
    expect(showTodos({ todos: done, phase: 'waiting' })).toBe(true);
    expect(showTodos({ todos: done, phase: 'idle' })).toBe(false);
    expect(showTodos({ todos: done, phase: 'completed' })).toBe(false);
    expect(showTodos({ todos: [], phase: 'running' })).toBe(false);
    expect(showTodos({ phase: 'running' })).toBe(false);
  });
});

describe('compactTodos', () => {
  it('puts the work in progress first, then what is left, then what is done, and counts the rest', () => {
    const { rows, hidden } = compactTodos(list, 3);
    expect(rows.map((entry) => entry.content)).toEqual(['Fix the bug', 'Run the tests', 'Write it up']);
    expect(hidden).toBe(1);
    expect(compactTodos(list, 10)).toEqual({ rows: [list[1], list[2], list[3], list[0]], hidden: 0 });
  });
});
