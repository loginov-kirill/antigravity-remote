import { memo, useMemo, useState } from 'react';
import { ArrowRight, CircleAlert, Inbox, RotateCcw } from 'lucide-react';
import { relativeTime, type Id, type PendingRequest, type Session } from '@pod/protocol';
import { PhaseIndicator } from '../../components/PhaseIndicator.tsx';
import { guard } from '../../lib/actions.ts';
import { api } from '../../lib/api.ts';
import { hotkeyLabel, useNow } from '../../lib/hooks.ts';
import { useData } from '../../state/store.ts';
import { RequestCard } from '../chat/RequestCards.tsx';
import './inbox.css';

export interface InboxListProps {
  onOpen(id: Id): void;
  /** Render nothing at all when there is nothing to show, for a list that sits inside another. */
  hideEmpty?: boolean;
  /** Leave the hints that only make sense with a keyboard out. */
  phone?: boolean;
}

const byRecency = (a: Session, b: Session) => b.updatedAt - a.updatedAt;

function WaitingFor({ since }: { since: number }) {
  const now = useNow(15_000);
  const text = relativeTime(since, now);
  return <span className="ib-item-time">{text === 'now' ? 'just now' : `for ${text}`}</span>;
}

interface ItemProps {
  request: PendingRequest;
  session: Session;
  onOpen(id: Id): void;
}

/** One waiting request with the session it belongs to over it, and the card itself under that. */
const InboxItem = memo(function InboxItem({ request, session, onOpen }: ItemProps) {
  const projectName = useData((s) => s.projects[session.projectId]?.name ?? '');
  const branch = useData((s) => {
    const workspace = s.workspaces[session.workspaceId];
    return workspace?.git?.branch ?? workspace?.branch ?? null;
  });
  return (
    <section className="ib-item" data-label={session.label ?? undefined} aria-label={session.title}>
      <header className="ib-item-head">
        <PhaseIndicator phase="waiting" size={7} />
        <button type="button" className="ib-item-title truncate" onClick={() => onOpen(session.id)}>
          {session.title || 'Untitled session'}
        </button>
        <span className="ib-item-meta truncate">
          {projectName}
          {branch ? <span className="mono"> · {branch}</span> : null}
        </span>
        <WaitingFor since={request.createdAt} />
        <button type="button" className="btn ghost sm ib-open" onClick={() => onOpen(session.id)}>
          Open
          <ArrowRight size={12} aria-hidden="true" />
        </button>
      </header>
      <RequestCard request={request} index={0} total={1} />
    </section>
  );
});

/** A session whose last turn failed: the error and a way to run the message again. */
const FailedRow = memo(function FailedRow({ session, onOpen }: { session: Session; onOpen(id: Id): void }) {
  const projectName = useData((s) => s.projects[session.projectId]?.name ?? '');
  const [busy, setBusy] = useState(false);
  const retry = async () => {
    setBusy(true);
    await guard(api.sessions.retry(session.id), 'Could not retry');
    setBusy(false);
  };
  return (
    <div className="ib-failed-row" data-label={session.label ?? undefined}>
      <CircleAlert size={14} className="ib-failed-icon" aria-hidden="true" />
      <div className="ib-failed-text">
        <button type="button" className="ib-item-title truncate" onClick={() => onOpen(session.id)}>
          {session.title || 'Untitled session'}
        </button>
        <div className="ib-failed-error">
          {projectName ? <span className="ib-item-meta">{projectName} · </span> : null}
          {session.lastError ?? 'The last turn failed'}
        </div>
      </div>
      <button type="button" className="btn sec sm" disabled={busy} onClick={() => void retry()}>
        {busy ? <span className="spinner" aria-hidden="true" /> : <RotateCcw size={12} aria-hidden="true" />}
        Retry
      </button>
      <button type="button" className="btn ghost sm ib-open" onClick={() => onOpen(session.id)}>
        Open
        <ArrowRight size={12} aria-hidden="true" />
      </button>
    </div>
  );
});

/**
 * Everything that waits for the user, across every session: permission
 * prompts, questions and plans as cards to answer in place, then the sessions
 * whose last turn failed. Oldest first, so nothing starves at the bottom.
 */
export function InboxList({ onOpen, hideEmpty, phone }: InboxListProps) {
  const requests = useData((s) => s.requests);
  const sessions = useData((s) => s.sessions);
  const ordered = useMemo(
    () =>
      [...requests]
        .sort((a, b) => a.createdAt - b.createdAt)
        .map((request) => ({ request, session: sessions[request.sessionId] }))
        .filter((entry): entry is { request: PendingRequest; session: Session } => entry.session !== undefined && !entry.session.archived),
    [requests, sessions],
  );
  const failed = useMemo(
    () => Object.values(sessions).filter((session) => session.phase === 'error' && !session.archived).sort(byRecency),
    [sessions],
  );

  if (!ordered.length && !failed.length) {
    if (hideEmpty) return null;
    return (
      <div className="ib-empty">
        <Inbox className="ib-empty-icon" aria-hidden="true" />
        <div className="ib-empty-title">Nothing is waiting for you</div>
        <p className="ib-empty-text">
          Permission prompts, questions and plans from every session land here, so they can be answered without opening
          each conversation.
          {phone ? null : (
            <>
              {' '}
              <span className="kbd">{hotkeyLabel('mod+.')}</span> jumps to the next waiting session from anywhere.
            </>
          )}
        </p>
      </div>
    );
  }

  return (
    <div className="ib-list">
      {ordered.map(({ request, session }) => (
        <InboxItem key={request.id} request={request} session={session} onOpen={onOpen} />
      ))}
      {failed.length ? (
        <section className="ib-failed" aria-label="Failed turns">
          <h2 className="ib-section-title">
            Failed turns <span className="count">{failed.length}</span>
          </h2>
          {failed.map((session) => (
            <FailedRow key={session.id} session={session} onOpen={onOpen} />
          ))}
        </section>
      ) : null}
    </div>
  );
}
