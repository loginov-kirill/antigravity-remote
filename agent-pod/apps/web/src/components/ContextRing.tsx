import clsx from 'clsx';
import './context-ring.css';

const RADIUS = 5;
const LENGTH = 2 * Math.PI * RADIUS;

/** Above this the ring and the number turn the waiting color. */
export const CONTEXT_HIGH = 0.8;

export function contextPercent(fill: number): number {
  return Math.round(Math.min(1, Math.max(0, fill)) * 100);
}

export interface ContextRingProps {
  /** 0..1, or null when Claude Code has not reported it. Renders nothing then. */
  fill: number | null | undefined;
  /** Show the percentage next to the ring at all times, not only when it runs high. */
  always?: boolean;
  className?: string;
}

/** How full the context window is, as a small ring. Deliberately quiet until it matters. */
export function ContextRing({ fill, always, className }: ContextRingProps) {
  if (fill === null || fill === undefined || !Number.isFinite(fill)) return null;
  const percent = contextPercent(fill);
  const high = fill > CONTEXT_HIGH;
  return (
    <span className={clsx('ctx-ring', high && 'ctx-ring-high', className)} title={`Context window ${percent}% full`}>
      <svg width="14" height="14" viewBox="0 0 14 14" role="img" aria-label={`Context ${percent}% full`}>
        <circle className="ctx-ring-track" cx="7" cy="7" r={RADIUS} />
        <circle
          className="ctx-ring-fill"
          cx="7"
          cy="7"
          r={RADIUS}
          strokeDasharray={`${(percent / 100) * LENGTH} ${LENGTH}`}
          transform="rotate(-90 7 7)"
        />
      </svg>
      {high || always ? <span className="mono ctx-ring-text">{percent}%</span> : null}
    </span>
  );
}
