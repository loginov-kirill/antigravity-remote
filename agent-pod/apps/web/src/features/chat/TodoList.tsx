import { Check, Circle } from 'lucide-react';
import type { SessionTodo } from '@pod/protocol';
import { compactTodos } from './todos.ts';
import './todos.css';

export interface TodoListProps {
  todos: readonly SessionTodo[];
  /** Show the few rows that matter (in progress first) and count the rest. */
  limit?: number;
  className?: string;
}

function Mark({ status }: { status: SessionTodo['status'] }) {
  if (status === 'completed') return <Check size={12} strokeWidth={2.6} className="todo-mark todo-mark-done" aria-label="Done" />;
  if (status === 'in_progress') return <span className="spinner todo-mark todo-mark-active" role="img" aria-label="In progress" />;
  return <Circle size={11} className="todo-mark todo-mark-pending" aria-label="Pending" />;
}

/** The agent's own checklist: what is done, what it is on, what is still to come. */
export function TodoList({ todos, limit, className }: TodoListProps) {
  const { rows, hidden } = limit ? compactTodos(todos, limit) : { rows: [...todos], hidden: 0 };
  return (
    <ul className={`todo-list${className ? ` ${className}` : ''}`} aria-label="Task list">
      {rows.map((todo, index) => (
        <li key={`${index}:${todo.content}`} className="todo-row" data-status={todo.status}>
          <Mark status={todo.status} />
          <span className="todo-text">{todo.status === 'in_progress' && todo.activeForm ? todo.activeForm : todo.content}</span>
        </li>
      ))}
      {hidden > 0 ? <li className="todo-more">{hidden} more</li> : null}
    </ul>
  );
}
