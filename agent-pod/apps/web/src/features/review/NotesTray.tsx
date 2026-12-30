import { useEffect, useRef, useState } from 'react';
import { ChevronDown, ChevronRight, MessageSquareText, Send, X } from 'lucide-react';
import type { Id, ReviewNote } from '@pod/protocol';
import { sendMessage } from '../../lib/actions.ts';
import { data } from '../../state/store.ts';
import { ui } from '../../state/ui.ts';
import { ConfirmButton } from './ConfirmButton.tsx';
import { plural } from './logic.ts';

export interface NotesTrayProps {
  workspaceId: Id;
  sessionId: Id | null;
  notes: readonly ReviewNote[];
  /** Show the file a note belongs to. */
  onJump(path: string): void;
}

const SEND_TEXT = 'Please address these review notes.';

/** Pending review notes of the workspace: count, the list on demand, and the way to send them to the agent. */
export function NotesTray({ workspaceId, sessionId, notes, onJump }: NotesTrayProps) {
  const [open, setOpen] = useState(false);
  const [sending, setSending] = useState(false);
  const alive = useRef(true);
  useEffect(() => {
    alive.current = true;
    return () => {
      alive.current = false;
    };
  }, []);

  if (!notes.length) return null;

  const send = async () => {
    if (!sessionId || sending) return;
    const sent = notes;
    setSending(true);
    const ok = await sendMessage(sessionId, SEND_TEXT, { reviewNotes: [...sent] });
    if (alive.current) setSending(false);
    if (!ok) return;
    // The chat composer attaches pending notes to the next message as well, so the ones that
    // went out leave right away. A note written while the request was under way stays.
    const now = ui().reviewNotes[workspaceId] ?? [];
    if (now.length === sent.length && now.every((note, index) => note === sent[index])) {
      ui().clearReviewNotes(workspaceId);
    } else {
      for (let index = now.length - 1; index >= 0; index--) {
        const note = now[index];
        if (note && sent.includes(note)) ui().removeReviewNote(workspaceId, index);
      }
    }
    data().toast('success', `Sent ${plural(sent.length, 'note')} to the agent`);
  };

  return (
    <div className="rv-tray">
      <div className="rv-tray-bar">
        <button type="button" className="rv-tray-count" aria-expanded={open} onClick={() => setOpen((value) => !value)}>
          <MessageSquareText size={13} aria-hidden="true" />
          {plural(notes.length, 'note')}
          {open ? <ChevronDown size={12} aria-hidden="true" /> : <ChevronRight size={12} aria-hidden="true" />}
        </button>
        {sessionId ? null : <span className="rv-tray-hint">Open a session to send them</span>}
        <span className="rv-space" />
        <ConfirmButton
          className="btn ghost sm"
          confirmClassName="btn danger sm"
          confirmLabel="Clear?"
          label="Clear all notes"
          disabled={sending}
          onConfirm={() => ui().clearReviewNotes(workspaceId)}
        >
          Clear
        </ConfirmButton>
        <button
          type="button"
          className="btn sm rv-send"
          disabled={!sessionId || sending}
          title={sessionId ? 'Send these notes to the agent of this session' : 'No session is open, so there is no agent to send to'}
          onClick={() => void send()}
        >
          {sending ? <span className="spinner" aria-hidden="true" /> : <Send size={12} aria-hidden="true" />}
          Send to agent
        </button>
      </div>
      {open ? (
        <ul className="rv-tray-list">
          {notes.map((note, index) => (
            <li key={index} className="rv-tray-item">
              <button type="button" className="rv-tray-jump" title={`Show ${note.path}`} onClick={() => onJump(note.path)}>
                <span className="rv-tray-where">
                  {note.path.slice(note.path.lastIndexOf('/') + 1)}:{note.line}
                </span>
                <span className="rv-tray-text">{note.note}</span>
              </button>
              <button
                type="button"
                className="icon-btn sm"
                aria-label="Remove note"
                title="Remove note"
                onClick={() => ui().removeReviewNote(workspaceId, index)}
              >
                <X size={13} aria-hidden="true" />
              </button>
            </li>
          ))}
        </ul>
      ) : null}
    </div>
  );
}
