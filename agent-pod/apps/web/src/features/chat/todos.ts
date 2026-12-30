import type { Session, SessionTodo } from '@pod/protocol';

/** Pure helpers for the agent's own checklist, shared by the top bar, the live card and the phone. */

export interface TodoProgress {
  total: number;
  done: number;
  /** The item the agent is on right now, in its present-tense form when it has one. */
  active: string | null;
  /** 0..1 */
  ratio: number;
}

export function todoProgress(todos: readonly SessionTodo[] | undefined): TodoProgress | null {
  if (!todos || todos.length === 0) return null;
  const done = todos.filter((todo) => todo.status === 'completed').length;
  const current = todos.find((todo) => todo.status === 'in_progress');
  return {
    total: todos.length,
    done,
    active: current ? current.activeForm || current.content : null,
    ratio: done / todos.length,
  };
}

/**
 * Whether the checklist is worth a place on screen. A list the agent finished
 * stays while the turn runs and disappears once the session rests, so an old
 * list does not hang over the next conversation.
 */
export function showTodos(session: Pick<Session, 'todos' | 'phase'>): boolean {
  const progress = todoProgress(session.todos);
  if (!progress) return false;
  if (progress.done < progress.total) return true;
  return session.phase === 'running' || session.phase === 'waiting';
}

/** "3 of 7" for a pill, "3/7" where space is short. */
export function progressLabel(progress: TodoProgress, short = false): string {
  return short ? `${progress.done}/${progress.total}` : `${progress.done} of ${progress.total}`;
}

/**
 * The rows a compact view shows: everything in progress, then the pending
 * ones, then the finished ones, cut to `limit` with the number left over.
 */
export function compactTodos(todos: readonly SessionTodo[], limit: number): { rows: SessionTodo[]; hidden: number } {
  const order = (todo: SessionTodo) => (todo.status === 'in_progress' ? 0 : todo.status === 'pending' ? 1 : 2);
  const rows = [...todos].sort((a, b) => order(a) - order(b) || todos.indexOf(a) - todos.indexOf(b));
  return { rows: rows.slice(0, limit), hidden: Math.max(0, rows.length - limit) };
}
