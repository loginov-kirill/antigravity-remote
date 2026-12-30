import { memo } from 'react';
import { Check, Orbit, Pin } from 'lucide-react';
import type { Id, Session } from '@pod/protocol';
import { PhaseIndicator } from '../../components/PhaseIndicator.tsx';
import { sessionStatusText } from '../../lib/sessions.ts';
import { useLongPress } from './useLongPress.ts';

export interface SessionRowProps {
  session: Session;
  projectName: string;
  /** Relative time, already formatted, so a tick of the clock only re-renders rows whose text changed. */
  time: string;
  /** Rows inside a folder sit one step to the right. */
  nested?: boolean;
  onOpen(id: Id): void;
  onMenu(id: Id): void;
}

/**
 * The two-line row of the phone lists. A tap opens the session, a long press
 * (or a right click) opens its actions.
 */
export const SessionRow = memo(function SessionRow({ session, projectName, time, nested, onOpen, onMenu }: SessionRowProps) {
  const press = useLongPress(
    () => onOpen(session.id),
    () => onMenu(session.id),
  );
  const { phase } = session;
  const unread = phase === 'completed';
  const waiting = phase === 'waiting';
  const status = sessionStatusText(session);

  return (
    <button
      type="button"
      className={`m-row${nested ? ' m-row-nested' : ''}${unread ? ' m-row-unread' : ''}`}
      data-phase={phase}
      data-label={session.label ?? undefined}
      {...press}
    >
      <span className="m-row-mark">
        <PhaseIndicator phase={phase} size={7} />
      </span>
      <span className="m-row-main">
        <span className="m-row-title">
          {session.label ? <i className="m-row-label" aria-hidden="true" /> : null}
          {session.pinned ? <Pin className="m-row-pin" size={12} aria-label="Pinned" /> : null}
          {session.engine === 'antigravity' ? <Orbit className="m-row-engine" size={12} aria-label="Antigravity" /> : null}
          <span className="truncate">{session.title || 'Untitled session'}</span>
        </span>
        <span className="m-row-sub">
          <span className="m-row-project truncate">{projectName}</span>
          {unread ? (
            <span className="m-row-done">
              Done
              <Check size={11} strokeWidth={2.6} aria-hidden="true" />
            </span>
          ) : status ? (
            <span className="m-row-status truncate">{status}</span>
          ) : null}
          {session.subagentCount > 0 ? (
            <span className="tint-pill m-row-agents" title="Subagents at work">
              +{session.subagentCount}
            </span>
          ) : null}
        </span>
      </span>
      {waiting ? (
        <span className="tint-pill m-row-wait">Waiting for reply</span>
      ) : (
        <span className="m-row-time">{time}</span>
      )}
    </button>
  );
});
