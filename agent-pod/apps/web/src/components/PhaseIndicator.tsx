import type { SessionPhase } from '@pod/protocol';

export interface PhaseIndicatorProps {
  phase: SessionPhase;
  /** Diameter in pixels. Default 8. */
  size?: number;
  className?: string;
}

const LABELS: Record<SessionPhase, string> = {
  idle: 'Idle',
  running: 'Working',
  waiting: 'Waiting for reply',
  completed: 'Done, not opened yet',
  error: 'Failed',
};

/**
 * The status mark used in every list: a spinner while the agent works, a
 * pulsing amber dot when it waits for the user, a green dot for unread
 * results, red for failures and a quiet gray dot otherwise.
 */
export function PhaseIndicator({ phase, size = 8, className }: PhaseIndicatorProps) {
  if (phase === 'running') {
    return (
      <span
        className={`spinner ${className ?? ''}`}
        data-phase={phase}
        style={{ width: size + 3, height: size + 3, color: 'var(--phase-c)' }}
        role="img"
        aria-label={LABELS[phase]}
      />
    );
  }
  return (
    <span
      className={`dot${phase === 'waiting' ? ' pulse' : ''} ${className ?? ''}`}
      data-phase={phase}
      style={{
        width: size,
        height: size,
        opacity: phase === 'idle' ? 0.55 : 1,
        boxShadow: phase === 'idle' ? undefined : '0 0 6px color-mix(in srgb, var(--phase-c) 55%, transparent)',
      }}
      role="img"
      aria-label={LABELS[phase]}
    />
  );
}

export function phaseLabel(phase: SessionPhase): string {
  return LABELS[phase];
}
