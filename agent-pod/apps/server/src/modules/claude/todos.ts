import type { SessionTodo, SessionTodoStatus } from '@pod/protocol';
import { asRecord, asString, clip } from './text.ts';

const MAX_TODOS = 40;
const TEXT_LIMIT = 200;
const STATUSES = new Set<string>(['pending', 'in_progress', 'completed']);

/**
 * The task list out of a TodoWrite call. The agent sends the whole list on
 * every call, so the result replaces what the session had. Anything that is
 * not a list of tasks reads as an empty list.
 */
export function parseTodos(input: unknown): SessionTodo[] {
  const raw = asRecord(input).todos;
  if (!Array.isArray(raw)) return [];
  const todos: SessionTodo[] = [];
  for (const entry of raw) {
    const todo = asRecord(entry);
    const content = asString(todo.content)?.trim();
    if (!content) continue;
    const status = asString(todo.status) ?? '';
    const activeForm = asString(todo.activeForm)?.trim();
    todos.push({
      content: clip(content, TEXT_LIMIT),
      status: STATUSES.has(status) ? (status as SessionTodoStatus) : 'pending',
      activeForm: activeForm ? clip(activeForm, TEXT_LIMIT) : null,
    });
    if (todos.length >= MAX_TODOS) break;
  }
  return todos;
}

/** True when the two lists would look the same to a reader. */
export function sameTodos(a: readonly SessionTodo[] | undefined, b: readonly SessionTodo[]): boolean {
  if (!a || a.length !== b.length) return false;
  return a.every((todo, index) => {
    const other = b[index];
    return (
      other !== undefined &&
      todo.content === other.content &&
      todo.status === other.status &&
      todo.activeForm === other.activeForm
    );
  });
}
