import { memo, useState } from 'react';
import { ChevronDown, ChevronRight, ScanEye, TriangleAlert } from 'lucide-react';
import type { Id, ReviewNote, SessionReview } from '@pod/protocol';
import { askForReview } from '../../lib/actions.ts';
import { useData } from '../../state/store.ts';
import { ui, useUi } from '../../state/ui.ts';

interface Props {
  sessionId: Id | null;
  workspaceId: Id;
  /** Opens the file a finding points at. */
  onJump(path: string): void;
}

function sameNote(a: ReviewNote, b: ReviewNote): boolean {
  return a.path === b.path && a.line === b.line && a.note === b.note;
}

/**
 * Findings from the diff review, each one a review note waiting to be taken.
 * Taking one puts it in the tray with the notes written by hand, so it travels
 * to the agent the same way.
 */
export const AutoReview = memo(function AutoReview({ sessionId, workspaceId, onJump }: Props) {
  const review: SessionReview | null | undefined = useData((s) => (sessionId ? s.sessions[sessionId]?.review : null));
  const pending = useUi((s) => s.reviewNotes[workspaceId]);
  const [open, setOpen] = useState(true);
  const [busy, setBusy] = useState(false);

  const ask = async () => {
    if (!sessionId || busy) return;
    setBusy(true);
    await askForReview(sessionId);
    setBusy(false);
    setOpen(true);
  };

  if (!review) {
    if (!sessionId) return null;
    return (
      <div className="rv-auto">
        <button type="button" className="btn ghost sm rv-auto-ask" disabled={busy} onClick={() => void ask()}>
          {busy ? <span className="spinner" aria-hidden="true" /> : <ScanEye size={12} aria-hidden="true" />}
          Review the diff with Claude
        </button>
      </div>
    );
  }

  const running = review.state === 'running';
  const taken = (note: ReviewNote) => (pending ?? []).some((one) => sameNote(one, note));

  return (
    <section className="rv-auto">
      <div className="rv-auto-head">
        <button
          type="button"
          className="rv-auto-toggle"
          aria-expanded={open}
          onClick={() => setOpen((value) => !value)}
        >
          {open ? <ChevronDown size={12} aria-hidden="true" /> : <ChevronRight size={12} aria-hidden="true" />}
          <ScanEye size={12} aria-hidden="true" />
          <span>Claude on this diff</span>
          {running ? (
            <span className="spinner" aria-hidden="true" />
          ) : (
            <span className="count">{review.notes.length}</span>
          )}
        </button>
        <button type="button" className="btn ghost sm" disabled={busy || running} onClick={() => void ask()}>
          {running ? 'Reading...' : 'Again'}
        </button>
      </div>

      {open ? (
        <div className="rv-auto-body">
          {review.state === 'failed' ? (
            <p className="rv-auto-error">
              <TriangleAlert size={12} aria-hidden="true" /> {review.error ?? 'The review failed'}
            </p>
          ) : null}
          {review.summary ? <p className="rv-auto-summary">{review.summary}</p> : null}
          {review.state === 'done' && review.notes.length === 0 && !review.summary ? (
            <p className="rv-auto-summary">Nothing worth flagging.</p>
          ) : null}
          <ul className="rv-auto-list">
            {review.notes.map((note) => (
              <li key={`${note.path}:${note.line}`} className="rv-auto-item">
                <button type="button" className="rv-auto-where mono truncate" onClick={() => onJump(note.path)}>
                  {note.path}:{note.line}
                </button>
                <p className="rv-auto-note">{note.note}</p>
                <button
                  type="button"
                  className="btn sec sm"
                  disabled={taken(note)}
                  onClick={() => ui().addReviewNote(workspaceId, note)}
                >
                  {taken(note) ? 'In notes' : 'Add to notes'}
                </button>
              </li>
            ))}
          </ul>
          {review.notes.length > 1 ? (
            <button
              type="button"
              className="btn ghost sm"
              onClick={() => {
                for (const note of review.notes) if (!taken(note)) ui().addReviewNote(workspaceId, note);
              }}
            >
              Add all to notes
            </button>
          ) : null}
        </div>
      ) : null}
    </section>
  );
});
