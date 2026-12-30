import { clsx } from 'clsx';
import { Orbit } from 'lucide-react';
import type { SessionEngine } from '@pod/protocol';
import './engine-mark.css';

/** The Claude Code mascot, drawn on a 24-unit grid like the lucide icons around it. */
export function ClaudeCodeIcon({ size = 12 }: { size?: number }) {
  return (
    <svg width={size} height={size} viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
      <path d="M21 10.5h3v3h-3v3h-1.5v3H18v-3h-1.5v3H15v-3H9v3H7.5v-3H6v3H4.5v-3H3v-3H0v-3h3v-6h18Zm-15 0h1.5v-3H6Zm10.5 0H18v-3h-1.5z" />
    </svg>
  );
}

export interface EngineMarkProps {
  /** Absent on sessions written before other engines existed: Claude Code. */
  engine?: SessionEngine;
  size?: number;
  className?: string;
  /** Set where the agent's name is already written next to the mark. */
  decorative?: boolean;
}

/** Which agent a conversation belongs to: the Claude Code mascot or the Antigravity orbit. */
export function EngineMark({ engine = 'claude', size = 12, className, decorative }: EngineMarkProps) {
  const name = engine === 'antigravity' ? 'Antigravity' : 'Claude Code';
  const label = decorative ? { 'aria-hidden': true } : { role: 'img', 'aria-label': name, title: name };
  return (
    <span className={clsx('engine-mark', className)} data-engine={engine} {...label}>
      {engine === 'antigravity' ? <Orbit size={size} aria-hidden="true" /> : <ClaudeCodeIcon size={size} />}
    </span>
  );
}
