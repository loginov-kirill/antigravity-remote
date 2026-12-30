import { memo, useState, type RefObject } from 'react';
import { CornerDownLeft, ListPlus, Undo2, X } from 'lucide-react';
import type { Id, QueuedMessage } from '@pod/protocol';
import { guard } from '../../lib/actions.ts';
import { api } from '../../lib/api.ts';
import { data } from '../../state/store.ts';
import { ui } from '../../state/ui.ts';
import { usePendingAttachments } from './attachments.ts';
import { CopyButton } from './CopyButton.tsx';
import { appendToDraft, formatSelectedItems } from './selection.ts';
import { EMPTY_SELECTION, useListSelection } from './selectionStore.ts';

type InputRef = RefObject<HTMLTextAreaElement | null>;

/** Focus the composer with the caret after the text that was just put there. */
function focusAtEnd(inputRef: InputRef): void {
  // The draft reaches the textarea on the next render.
  requestAnimationFrame(() => {
    const node = inputRef.current;
    if (!node) return;
    node.focus();
    node.setSelectionRange(node.value.length, node.value.length);
  });
}

const QueuedCard = memo(function QueuedCard({
  sessionId,
  message,
  inputRef,
}: {
  sessionId: Id;
  message: QueuedMessage;
  inputRef: InputRef;
}) {
  const [busy, setBusy] = useState(false);

  const sendNow = async () => {
    setBusy(true);
    const session = await guard(api.sessions.sendQueuedNow(sessionId, message.id), 'Could not send the message');
    if (session) data().mergeSession(session);
    else setBusy(false);
  };

  const giveBack = async () => {
    setBusy(true);
    const session = await guard(api.sessions.removeQueued(sessionId, message.id), 'Could not return the message');
    if (!session) {
      setBusy(false);
      return;
    }
    data().mergeSession(session);
    ui().setDraft(sessionId, appendToDraft(ui().drafts[sessionId] ?? '', message.text));
    // Only files that still carry their bytes can be sent again.
    const files = message.attachments.filter((attachment) => attachment.data);
    if (files.length) usePendingAttachments.getState().add(sessionId, files);
    focusAtEnd(inputRef);
  };

  const fileCount = message.attachments.length;
  return (
    <div className="chat-queued" aria-busy={busy}>
      <span className="chat-queued-label">Queued</span>
      <span className="chat-queued-text">
        {message.text || 'Attachments only'}
        {fileCount ? (
          <span className="chat-queued-files">
            {' '}
            · {fileCount} {fileCount === 1 ? 'file' : 'files'}
          </span>
        ) : null}
      </span>
      <button type="button" className="chat-queued-btn" disabled={busy} onClick={() => void sendNow()}>
        <CornerDownLeft size={12} aria-hidden="true" />
        Send now
      </button>
      <button type="button" className="chat-queued-btn" disabled={busy} onClick={() => void giveBack()}>
        <Undo2 size={12} aria-hidden="true" />
        Return
      </button>
    </div>
  );
});

/** Messages waiting for the running turn to end. */
export const QueuedList = memo(function QueuedList({
  sessionId,
  queue,
  inputRef,
}: {
  sessionId: Id;
  queue: readonly QueuedMessage[];
  inputRef: InputRef;
}) {
  if (!queue.length) return null;
  return (
    <div className="chat-queue">
      {queue.map((message) => (
        <QueuedCard key={message.id} sessionId={sessionId} message={message} inputRef={inputRef} />
      ))}
    </div>
  );
});

/** Shown while list items are ticked: what to do with them. */
export const SelectionTray = memo(function SelectionTray({ sessionId, inputRef }: { sessionId: Id; inputRef: InputRef }) {
  const items = useListSelection((s) => s.bySession[sessionId] ?? EMPTY_SELECTION);
  if (!items.length) return null;

  const insert = () => {
    ui().setDraft(sessionId, appendToDraft(ui().drafts[sessionId] ?? '', formatSelectedItems(items)));
    // The items now live in the draft, so the boxes are released.
    useListSelection.getState().clear(sessionId);
    focusAtEnd(inputRef);
  };

  return (
    <div className="chat-tray" role="group" aria-label="Selected list items">
      <span className="chat-tray-count">
        <span className="chat-tray-num">{items.length}</span>
        selected
      </span>
      <span className="chat-tray-space" />
      <button type="button" className="chat-tray-btn is-accent" onClick={insert}>
        <ListPlus size={12} aria-hidden="true" />
        Insert
      </button>
      <CopyButton
        className="chat-tray-btn"
        label="Copy the selected items"
        text="Copy"
        size={12}
        getText={() => formatSelectedItems(items)}
      />
      <button
        type="button"
        className="chat-tray-btn"
        onClick={() => useListSelection.getState().clear(sessionId)}
      >
        <X size={12} aria-hidden="true" />
        Clear
      </button>
    </div>
  );
});
