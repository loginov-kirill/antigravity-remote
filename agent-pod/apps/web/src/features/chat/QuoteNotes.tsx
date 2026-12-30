import { memo, useEffect, useRef, useState } from 'react';
import { MessageSquareQuote, X } from 'lucide-react';
import type { Id } from '@pod/protocol';
import { Popover } from '../../components/Popover.tsx';
import { ui, type QuoteNote } from '../../state/ui.ts';
import { commentCountLabel } from './quote.ts';
import { revealQuoteSource } from './quoteDom.ts';
import './quote.css';

export const EMPTY_QUOTE_NOTES: readonly QuoteNote[] = [];

const DISARM_MS = 4000;

/**
 * The comments waiting to go out with the next message, as one chip in the
 * composer. Pressing it lists them: each can be removed, and pressing one
 * shows the reply it was made on.
 */
export const QuoteNotesChip = memo(function QuoteNotesChip({ sessionId, notes }: { sessionId: Id; notes: readonly QuoteNote[] }) {
  const [open, setOpen] = useState(false);
  // "Clear all" asks once before it acts.
  const [armed, setArmed] = useState(false);
  const anchor = useRef<HTMLButtonElement>(null);

  useEffect(() => {
    if (!armed) return;
    const timer = window.setTimeout(() => setArmed(false), DISARM_MS);
    return () => window.clearTimeout(timer);
  }, [armed]);

  const close = () => {
    setOpen(false);
    setArmed(false);
  };

  const reveal = (note: QuoteNote) => {
    const root = anchor.current?.closest('.chat-root') ?? document;
    revealQuoteSource(root, note.itemId, note.quote);
    close();
  };

  return (
    <>
      <button
        ref={anchor}
        type="button"
        className="chat-attach is-notes chat-quote-chip"
        aria-haspopup="dialog"
        aria-expanded={open}
        title="Comments that go out with the next message"
        onClick={() => (open ? close() : setOpen(true))}
      >
        <MessageSquareQuote size={13} aria-hidden="true" />
        <span className="truncate">{commentCountLabel(notes.length)}</span>
      </button>
      <Popover anchor={anchor.current} open={open} onClose={close} placement="top-start" className="chat-quotes">
        <div className="chat-quotes-head">
          <span className="chat-quotes-title">Goes out with the next message</span>
          <button
            type="button"
            className="chat-quotes-clear"
            data-armed={armed || undefined}
            onBlur={() => setArmed(false)}
            onClick={() => {
              if (!armed) {
                setArmed(true);
                return;
              }
              ui().clearQuoteNotes(sessionId);
              close();
            }}
          >
            {armed ? 'Press again to clear' : 'Clear all'}
          </button>
        </div>
        <ul className="chat-quotes-list">
          {notes.map((note) => (
            <li key={note.id} className="chat-quotes-item">
              <button type="button" className="chat-quotes-open" title="Show the reply" onClick={() => reveal(note)}>
                <span className="chat-quotes-quote">{note.quote}</span>
                {note.comment ? <span className="chat-quotes-comment">{note.comment}</span> : null}
              </button>
              <button
                type="button"
                className="chat-quotes-x"
                aria-label={note.comment ? 'Remove comment' : 'Remove quote'}
                onClick={() => ui().removeQuoteNote(sessionId, note.id)}
              >
                <X size={13} />
              </button>
            </li>
          ))}
        </ul>
      </Popover>
    </>
  );
});
