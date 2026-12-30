import { memo, useCallback, useEffect, useId, useLayoutEffect, useMemo, useRef, useState, type RefObject } from 'react';
import { ArrowUp, File as FileIcon, Folder, MessageSquareText, Plus, Square, X } from 'lucide-react';
import { isLive, type Attachment, type FileEntry, type Session, type SlashCommandInfo } from '@pod/protocol';
import { ModelPicker } from '../../components/ModelPicker.tsx';
import { PermissionPicker } from '../../components/PermissionPicker.tsx';
import { interruptSession, sendMessage, setSessionOptions, usePendingSend } from '../../lib/actions.ts';
import { api } from '../../lib/api.ts';
import { hotkeyLabel, useAsync, useMediaQuery } from '../../lib/hooks.ts';
import { ui, useUi } from '../../state/ui.ts';
import { attachFiles, carriesFiles, EMPTY_ATTACHMENTS, usePendingAttachments } from './attachments.ts';
import { EMPTY_COMMANDS, loadCommands } from './commands.ts';
import { contextFillLabel } from './format.ts';
import { MicButton } from './MicButton.tsx';
import { buildMessageText } from './quote.ts';
import { EMPTY_QUOTE_NOTES, QuoteNotesChip } from './QuoteNotes.tsx';
import { TemplateButton } from './TemplateButton.tsx';
import { applyToken, detectToken, filterCommands, pendingArgumentHint, type ComposerToken } from './tokens.ts';
import './composer.css';

export interface ComposerProps {
  session: Session;
  /** The textarea, shared so other parts of the view can focus it. */
  inputRef: RefObject<HTMLTextAreaElement | null>;
  /** Called as soon as a message leaves the composer. */
  onSend(): void;
}

const MAX_LINES = 10;

// Opening a session with the mouse puts the caret in the composer. Opening it
// with the keyboard leaves focus where the reader is navigating.
let lastInputWasPointer = true;
let trackingInput = false;
function trackInputKind(): void {
  if (trackingInput) return;
  trackingInput = true;
  document.addEventListener('pointerdown', () => (lastInputWasPointer = true), true);
  document.addEventListener('keydown', () => (lastInputWasPointer = false), true);
}

/** Identifies the completion list a token opens, so a closed one stays closed until the token changes. */
function listKeyOf(token: ComposerToken | null, forceSlash: boolean): string | null {
  if (token?.kind === 'slash') return `slash:${token.query}`;
  if (forceSlash) return 'slash:all';
  if (token?.kind === 'mention') return `mention:${token.start}:${token.query}`;
  return null;
}

function keepFocus(event: React.MouseEvent): void {
  // The textarea must stay focused while a completion is picked.
  event.preventDefault();
}

function AttachmentChip({ attachment, onRemove }: { attachment: Attachment; onRemove(): void }) {
  return (
    <span className="chat-attach" title={attachment.name}>
      {attachment.kind === 'image' && attachment.data ? (
        <img className="chat-attach-thumb" src={`data:${attachment.mediaType};base64,${attachment.data}`} alt="" />
      ) : (
        <FileIcon size={13} aria-hidden="true" />
      )}
      <span className="truncate">{attachment.name}</span>
      <button type="button" className="chat-attach-x" aria-label={`Remove ${attachment.name}`} onClick={onRemove}>
        <X size={12} />
      </button>
    </span>
  );
}

/**
 * The floating composer: draft, attachments, the command and file lists, the
 * model and permission pills, and the send controls. The draft lives in the
 * ui store, so it survives switching sessions and other features can add to it.
 */
export const Composer = memo(function Composer({ session, inputRef, onSend }: ComposerProps) {
  const sessionId = session.id;
  const workspaceId = session.workspaceId;
  const draft = useUi((s) => s.drafts[sessionId] ?? '');
  const notes = useUi((s) => s.reviewNotes[workspaceId]);
  const quotes = useUi((s) => s.quoteNotes[sessionId] ?? EMPTY_QUOTE_NOTES);
  const attachments = usePendingAttachments((s) => s.bySession[sessionId] ?? EMPTY_ATTACHMENTS);
  const coarse = useMediaQuery('(pointer: coarse)');
  // Which program answers: its commands and models differ, and only Claude Code has permission modes.
  const engine = session.engine ?? 'claude';
  const commandsLoad = useAsync(() => loadCommands(workspaceId, engine), [workspaceId, engine]);
  const commands = commandsLoad.data ?? EMPTY_COMMANDS;

  const [caret, setCaret] = useState(() => draft.length);
  const [forceSlash, setForceSlash] = useState(false);
  // A draft restored from an earlier visit must not open a list by itself: lists answer typing.
  const [dismissed, setDismissed] = useState<string | null>(() => listKeyOf(detectToken(draft, draft.length), false));
  const [active, setActive] = useState(0);
  const [notesOff, setNotesOff] = useState(false);
  const [found, setFound] = useState<{ query: string; files: FileEntry[]; failed: boolean } | null>(null);
  const [stopping, setStopping] = useState(false);
  // Review notes and comments ride along with one message. While that one travels they are spoken for.
  const [carrying, setCarrying] = useState(false);

  const rootRef = useRef<HTMLDivElement>(null);
  const listRef = useRef<HTMLDivElement>(null);
  const fileInput = useRef<HTMLInputElement>(null);
  const pendingCaret = useRef<number | null>(null);
  const listId = useId();

  const live = isLive(session.phase);
  const noteCount = notes?.length ?? 0;
  const notesAttached = noteCount > 0 && !notesOff;
  const sendNotes = notesAttached && !carrying;
  const sendQuotes = carrying ? EMPTY_QUOTE_NOTES : quotes;
  const canSend = draft.trim().length > 0 || attachments.length > 0 || sendNotes || sendQuotes.length > 0;

  // ---- Completion lists -------------------------------------------------

  const token = useMemo(() => detectToken(draft, Math.min(caret, draft.length)), [draft, caret]);
  const slashToken = token?.kind === 'slash' ? token : null;
  const mentionToken = token?.kind === 'mention' ? token : null;
  const listKey = listKeyOf(token, forceSlash);
  const listKind = listKey === null || listKey === dismissed ? null : listKey.startsWith('slash') ? 'slash' : 'mention';
  const slashQuery = slashToken?.query ?? '';
  const mentionQuery = listKind === 'mention' ? (mentionToken?.query ?? '') : null;

  const slashItems = useMemo(
    () => (listKind === 'slash' ? filterCommands(commands, slashQuery) : []),
    [listKind, commands, slashQuery],
  );
  // Results of the previous keystroke stay up while the next search runs.
  const mentionItems = listKind === 'mention' && mentionQuery && found ? found.files : [];
  const count = listKind === 'slash' ? slashItems.length : mentionItems.length;
  const activeIndex = count ? Math.min(active, count - 1) : -1;

  useEffect(() => setActive(0), [listKey]);

  useEffect(() => {
    if (activeIndex >= 0) listRef.current?.querySelector('[data-active]')?.scrollIntoView({ block: 'nearest' });
  }, [activeIndex, listKey]);

  // File search runs a moment after the last keystroke. A stale answer is dropped.
  useEffect(() => {
    if (mentionQuery === null) setFound(null);
    if (!mentionQuery) return;
    let cancelled = false;
    const timer = window.setTimeout(() => {
      api.files.search(workspaceId, mentionQuery, 20).then(
        (files) => {
          if (!cancelled) setFound({ query: mentionQuery, files, failed: false });
        },
        () => {
          if (!cancelled) setFound({ query: mentionQuery, files: [], failed: true });
        },
      );
    }, 140);
    return () => {
      cancelled = true;
      window.clearTimeout(timer);
    };
  }, [mentionQuery, workspaceId]);

  const closeList = useCallback(() => {
    setDismissed(listKey);
    setForceSlash(false);
  }, [listKey]);

  useEffect(() => {
    if (!listKind) return;
    const onPointer = (event: PointerEvent) => {
      if (!rootRef.current?.contains(event.target as Node)) closeList();
    };
    document.addEventListener('pointerdown', onPointer, true);
    return () => document.removeEventListener('pointerdown', onPointer, true);
  }, [listKind, closeList]);

  const complete = (target: Pick<ComposerToken, 'start' | 'end'>, insert: string) => {
    const next = applyToken(draft, target, insert);
    pendingCaret.current = next.caret;
    ui().setDraft(sessionId, next.text);
    setCaret(next.caret);
    setForceSlash(false);
    inputRef.current?.focus();
  };
  // Picked from the button with other text already typed: the command goes in front.
  const chooseCommand = (command: SlashCommandInfo) => complete(slashToken ?? { start: 0, end: 0 }, `/${command.name} `);
  const chooseFile = (entry: FileEntry) => {
    if (mentionToken) complete(mentionToken, `@${entry.path} `);
  };
  const chooseActive = () => {
    if (listKind === 'slash') {
      const command = slashItems[activeIndex];
      if (command) chooseCommand(command);
    } else {
      const entry = mentionItems[activeIndex];
      if (entry) chooseFile(entry);
    }
  };

  const onSlashButton = () => {
    if (listKind === 'slash') {
      closeList();
      return;
    }
    setDismissed(null);
    if (draft) {
      setForceSlash(true);
    } else {
      pendingCaret.current = 1;
      ui().setDraft(sessionId, '/');
      setCaret(1);
    }
    inputRef.current?.focus();
  };

  // ---- Textarea ---------------------------------------------------------

  const resize = useCallback(() => {
    const node = inputRef.current;
    if (!node) return;
    node.style.height = 'auto';
    const style = getComputedStyle(node);
    const line = Number.parseFloat(style.lineHeight) || 21;
    const padding = Number.parseFloat(style.paddingTop) + Number.parseFloat(style.paddingBottom);
    const max = Math.round(line * MAX_LINES + padding);
    const wanted = node.scrollHeight;
    node.style.height = `${Math.min(wanted, max)}px`;
    node.style.overflowY = wanted > max ? 'auto' : 'hidden';
  }, [inputRef]);

  useLayoutEffect(() => {
    resize();
    const node = inputRef.current;
    if (node && pendingCaret.current !== null) {
      node.setSelectionRange(pendingCaret.current, pendingCaret.current);
      pendingCaret.current = null;
    }
  }, [draft, resize, inputRef]);

  // Wrapping changes with the width, so the height has to follow it.
  useEffect(() => {
    const node = rootRef.current;
    if (!node || typeof ResizeObserver === 'undefined') return;
    let width = node.clientWidth;
    const observer = new ResizeObserver(() => {
      if (node.clientWidth === width) return;
      width = node.clientWidth;
      resize();
    });
    observer.observe(node);
    return () => observer.disconnect();
  }, [resize]);

  useEffect(() => {
    trackInputKind();
    if (coarse || !lastInputWasPointer || ui().dialog) return;
    const focused = document.activeElement;
    if (focused instanceof HTMLElement && focused.matches('input, textarea, select, [contenteditable="true"]')) return;
    inputRef.current?.focus({ preventScroll: true });
    // Only when a session is opened.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);

  useEffect(() => {
    if (!noteCount) setNotesOff(false);
  }, [noteCount]);

  useEffect(() => setStopping(false), [session.phase]);

  // ---- Sending ----------------------------------------------------------

  const send = async (delivery?: 'now') => {
    const text = draft.trim();
    const files = [...attachments];
    const reviewNotes = sendNotes && notes ? notes : [];
    const comments = [...sendQuotes];
    if (!text && !files.length && !reviewNotes.length && !comments.length) return;
    const extras = reviewNotes.length > 0 || comments.length > 0;

    // Cleared right away, so the next message can be typed while this one travels.
    ui().setDraft(sessionId, '');
    usePendingAttachments.getState().clear(sessionId);
    setForceSlash(false);
    setDismissed(null);
    if (extras) setCarrying(true);
    onSend();

    // Comments on selected text go in front of what was typed.
    const sent = await sendMessage(sessionId, buildMessageText(comments, text), {
      attachments: files.length ? files : undefined,
      delivery,
      reviewNotes: reviewNotes.length ? reviewNotes : undefined,
    });
    if (extras) setCarrying(false);
    if (sent) {
      // Only what went out is dropped: a comment added in the meantime waits for the next message.
      if (reviewNotes.length) ui().clearReviewNotes(workspaceId);
      for (const comment of comments) ui().removeQuoteNote(sessionId, comment.id);
      return;
    }
    // Not sent: give everything back, ahead of whatever was typed meanwhile. Notes and comments never left.
    const typed = ui().drafts[sessionId] ?? '';
    ui().setDraft(sessionId, typed && text ? `${text}\n${typed}` : text || typed);
    if (files.length) usePendingAttachments.getState().add(sessionId, files);
  };

  const onKeyDown = (event: React.KeyboardEvent<HTMLTextAreaElement>) => {
    // Enter that confirms an IME candidate is not a send.
    if (event.nativeEvent.isComposing || event.keyCode === 229) return;

    if (listKind) {
      if (event.key === 'Escape') {
        event.preventDefault();
        event.stopPropagation();
        closeList();
        return;
      }
      if (count) {
        if (event.key === 'ArrowDown' || event.key === 'ArrowUp') {
          event.preventDefault();
          const step = event.key === 'ArrowDown' ? 1 : -1;
          setActive((Math.max(activeIndex, 0) + step + count) % count);
          return;
        }
        if ((event.key === 'Enter' || event.key === 'Tab') && !event.shiftKey) {
          event.preventDefault();
          chooseActive();
          return;
        }
      }
    }

    if (event.key !== 'Enter' || event.shiftKey || event.altKey) return;
    if (event.metaKey || event.ctrlKey) {
      event.preventDefault();
      void send(live ? 'now' : undefined);
      return;
    }
    // On a touch keyboard Enter makes a new line and the button sends.
    if (coarse) return;
    event.preventDefault();
    void send();
  };

  const onPaste = (event: React.ClipboardEvent<HTMLTextAreaElement>) => {
    if (!carriesFiles(event.clipboardData) || !event.clipboardData.files.length) return;
    event.preventDefault();
    void attachFiles(sessionId, Array.from(event.clipboardData.files));
  };

  const pendingSend = usePendingSend(sessionId);
  const hint = pendingArgumentHint(draft, commands);
  const context = contextFillLabel(session.usage.contextFill);
  const activity = session.phase === 'running' ? (session.activity || 'Thinking') : pendingSend ? 'Thinking' : null;
  const optionId = (index: number) => `${listId}-option-${index}`;

  return (
    <div className="chat-composer-wrap" ref={rootRef}>
      {listKind ? (
        <div
          ref={listRef}
          id={listId}
          className="chat-suggest"
          role="listbox"
          aria-label={listKind === 'slash' ? 'Commands' : 'Files'}
        >
          {listKind === 'slash'
            ? slashItems.map((command, index) => (
                <button
                  key={command.name}
                  id={optionId(index)}
                  type="button"
                  role="option"
                  tabIndex={-1}
                  aria-selected={index === activeIndex}
                  data-active={index === activeIndex || undefined}
                  className={`menu-item chat-suggest-item${index === activeIndex ? ' selected' : ''}`}
                  onMouseDown={keepFocus}
                  onClick={() => chooseCommand(command)}
                >
                  <span className="chat-suggest-name">/{command.name}</span>
                  {command.argumentHint ? <span className="chat-suggest-arg">{command.argumentHint}</span> : null}
                  <span className="chat-suggest-desc truncate">{command.description}</span>
                </button>
              ))
            : mentionItems.map((entry, index) => (
                <button
                  key={entry.path}
                  id={optionId(index)}
                  type="button"
                  role="option"
                  tabIndex={-1}
                  aria-selected={index === activeIndex}
                  data-active={index === activeIndex || undefined}
                  className={`menu-item chat-suggest-item${index === activeIndex ? ' selected' : ''}`}
                  onMouseDown={keepFocus}
                  onClick={() => chooseFile(entry)}
                >
                  {entry.type === 'dir' ? <Folder aria-hidden="true" /> : <FileIcon aria-hidden="true" />}
                  <span className="chat-suggest-name">{entry.name}</span>
                  <span className="chat-suggest-desc truncate">{entry.path}</span>
                </button>
              ))}
          {count ? null : (
            <div className="chat-suggest-empty">
              {listKind === 'slash' ? (
                commandsLoad.loading ? (
                  'Loading commands...'
                ) : commandsLoad.error ? (
                  <>
                    Could not load commands{' '}
                    <button type="button" className="chat-suggest-retry" onMouseDown={keepFocus} onClick={commandsLoad.reload}>
                      Try again
                    </button>
                  </>
                ) : (
                  'No matching command'
                )
              ) : !mentionQuery ? (
                'Type a file name'
              ) : !found || found.query !== mentionQuery ? (
                'Searching...'
              ) : found.failed ? (
                'File search failed'
              ) : (
                'No matching file'
              )}
            </div>
          )}
        </div>
      ) : null}

      <div className="chat-composer" data-live={live || undefined}>
        {noteCount || attachments.length || quotes.length ? (
          <div className="chat-composer-chips">
            {quotes.length ? <QuoteNotesChip sessionId={sessionId} notes={quotes} /> : null}
            {noteCount ? (
              notesAttached ? (
                <span className="chat-attach is-notes">
                  <MessageSquareText size={13} aria-hidden="true" />
                  <span className="truncate">
                    {noteCount} review {noteCount === 1 ? 'note' : 'notes'} attached
                  </span>
                  <button
                    type="button"
                    className="chat-attach-x"
                    aria-label="Do not send the review notes with this message"
                    title="Leave them out of this message. The notes stay in the review."
                    onClick={() => setNotesOff(true)}
                  >
                    <X size={12} />
                  </button>
                </span>
              ) : (
                <button type="button" className="chat-attach is-off" onClick={() => setNotesOff(false)}>
                  <MessageSquareText size={13} aria-hidden="true" />
                  <span className="truncate">
                    {noteCount} review {noteCount === 1 ? 'note' : 'notes'} left out
                  </span>
                  <span className="chat-attach-action">Attach</span>
                </button>
              )
            ) : null}
            {attachments.map((attachment) => (
              <AttachmentChip
                key={attachment.id}
                attachment={attachment}
                onRemove={() => usePendingAttachments.getState().remove(sessionId, attachment.id)}
              />
            ))}
          </div>
        ) : null}

        <div className="chat-composer-input">
          <textarea
            ref={inputRef}
            rows={1}
            value={draft}
            placeholder="Ask anything or /command..."
            aria-label="Message"
            aria-autocomplete="list"
            aria-controls={listKind ? listId : undefined}
            aria-activedescendant={listKind && activeIndex >= 0 ? optionId(activeIndex) : undefined}
            aria-describedby={hint ? `${listId}-hint` : undefined}
            enterKeyHint={coarse ? 'enter' : 'send'}
            onChange={(event) => {
              ui().setDraft(sessionId, event.target.value);
              setCaret(event.target.selectionStart);
              if (forceSlash) setForceSlash(false);
            }}
            onSelect={(event) => setCaret(event.currentTarget.selectionStart)}
            onKeyDown={onKeyDown}
            onPaste={onPaste}
            onBlur={() => {
              if (listKind) closeList();
            }}
          />
          {hint ? (
            <div className="chat-composer-ghost" aria-hidden="true">
              <span>{draft}</span>
              {hint}
            </div>
          ) : null}
          {hint ? (
            <span className="sr-only" id={`${listId}-hint`}>
              Arguments: {hint}
            </span>
          ) : null}
        </div>

        <div className="chat-composer-tools">
          <button
            type="button"
            className="chat-round"
            aria-label="Attach images or files"
            title="Attach images or files"
            onClick={() => fileInput.current?.click()}
          >
            <Plus size={15} />
          </button>
          <MicButton sessionId={sessionId} />
          <TemplateButton
            sessionId={sessionId}
            projectId={session.projectId}
            onInserted={() => inputRef.current?.focus()}
          />
          <button
            type="button"
            className="chat-round"
            aria-label="Commands"
            title="Commands"
            aria-expanded={listKind === 'slash'}
            onMouseDown={keepFocus}
            onClick={onSlashButton}
          >
            <span className="chat-round-slash" aria-hidden="true">
              /
            </span>
          </button>
          <ModelPicker
            engine={engine}
            model={session.model}
            effort={session.effort}
            onChange={(next) => void setSessionOptions(sessionId, next)}
          />
          {engine === 'claude' ? (
            <PermissionPicker
              mode={session.permissionMode}
              onChange={(mode) => void setSessionOptions(sessionId, { permissionMode: mode })}
            />
          ) : null}
        </div>

        {live && !canSend ? null : (
          <div className="chat-composer-actions">
            {live ? (
              <button
                type="button"
                className="chat-now"
                title={`Stop this turn and send now (${hotkeyLabel('mod+Enter')})`}
                onClick={() => void send('now')}
              >
                Now
              </button>
            ) : null}
            <button
              type="button"
              className="chat-send"
              disabled={!canSend}
              aria-label={live ? 'Queue message' : 'Send message'}
              title={live ? 'Queue for when this turn ends' : 'Send'}
              onClick={() => void send()}
            >
              <ArrowUp size={16} strokeWidth={2.4} />
            </button>
          </div>
        )}

        {live ? (
          <button
            type="button"
            className="chat-stop"
            disabled={stopping}
            aria-label="Stop the agent"
            title="Stop"
            onClick={() => {
              setStopping(true);
              void interruptSession(sessionId).finally(() => setStopping(false));
            }}
          >
            <Square size={10} fill="currentColor" />
          </button>
        ) : null}

        <input
          ref={fileInput}
          type="file"
          multiple
          hidden
          tabIndex={-1}
          onChange={(event) => {
            const files = Array.from(event.target.files ?? []);
            // Reset, so picking the same file twice in a row still fires.
            event.target.value = '';
            if (files.length) void attachFiles(sessionId, files);
            inputRef.current?.focus();
          }}
        />
      </div>

      {activity || context ? (
        <div className="chat-status">
          {activity ? (
            <span className="chat-status-activity">
              <span className="spinner chat-status-spinner" aria-hidden="true" />
              <span className="truncate">{activity}</span>
            </span>
          ) : (
            <span />
          )}
          {context ? (
            <span className="chat-status-context" data-high={context.high || undefined}>
              {context.text}
            </span>
          ) : null}
        </div>
      ) : null}
    </div>
  );
});
