import { memo, useLayoutEffect, useMemo, useRef, useState } from 'react';
import { Check, CircleAlert, File as FileIcon, FilePen, GitBranch, Image as ImageIcon, RotateCcw, X } from 'lucide-react';
import type { AssistantItem, Attachment, Id, NoticeItem, ResultItem, Session, UserItem } from '@pod/protocol';
import { guard } from '../../lib/actions.ts';
import { api } from '../../lib/api.ts';
import { baseName, formatBytes } from '../../lib/format.ts';
import { useData, useProject, useWorkspace } from '../../state/store.ts';
import { ui } from '../../state/ui.ts';
import { handoffSession } from '../antigravity/actions.ts';
import { useAttachmentPicture } from './attachments.ts';
import { CopyButton } from './CopyButton.tsx';
import { resultLine, workspaceLabel } from './format.ts';
import type { TurnFileChange } from './grouping.ts';
import { Markdown } from './Markdown.tsx';
import { parseQuotedMessage } from './quote.ts';
import './quote.css';

export function AttachmentPreview({ sessionId, attachment }: { sessionId: Id; attachment: Attachment }) {
  const picture = useAttachmentPicture(sessionId, attachment);
  if (attachment.kind === 'image' && picture.src) {
    return <img className="chat-thumb" src={picture.src} alt={attachment.name} title={attachment.name} />;
  }
  // The bytes are on their way: hold the space instead of flashing a chip first.
  if (attachment.kind === 'image' && !picture.failed) {
    return (
      <span className="chat-thumb is-loading" title={attachment.name}>
        <ImageIcon size={16} aria-hidden="true" />
      </span>
    );
  }
  const Icon = attachment.kind === 'image' ? ImageIcon : FileIcon;
  return (
    <span className="chat-file-chip" title={attachment.name}>
      <Icon size={13} aria-hidden="true" />
      <span className="truncate">{attachment.name}</span>
      {attachment.size > 0 ? <span className="chat-file-size">{formatBytes(attachment.size)}</span> : null}
    </span>
  );
}

/** Keep in step with the clamp height of `.chat-user-text.is-clamped`. */
const USER_CLAMP_LINES = 12;

export const UserMessage = memo(function UserMessage({ item, sessionId }: { item: UserItem; sessionId: Id }) {
  const textRef = useRef<HTMLDivElement>(null);
  const [expanded, setExpanded] = useState(false);
  const [overflows, setOverflows] = useState(false);
  // Quotes sent along with comments read as quotes again. Anything else stays the exact text.
  const parts = useMemo(() => parseQuotedMessage(item.text), [item.text]);

  useLayoutEffect(() => {
    const node = textRef.current;
    if (!node || expanded) return;
    const style = getComputedStyle(node);
    const line = Number.parseFloat(style.lineHeight) || Number.parseFloat(style.fontSize) * 1.5;
    // Cutting is for long messages. Hiding the last line or two of a medium one only costs a press.
    setOverflows(node.scrollHeight > line * (USER_CLAMP_LINES + 3));
  }, [item.text, expanded]);

  if (!item.text && !item.attachments.length) return null;
  return (
    <div className="chat-user">
      {item.attachments.length ? (
        <div className="chat-attachments">
          {item.attachments.map((attachment) => (
            <AttachmentPreview key={attachment.id} sessionId={sessionId} attachment={attachment} />
          ))}
        </div>
      ) : null}
      {item.text ? (
        <div className="chat-user-bubble" title={new Date(item.ts).toLocaleString()}>
          <div ref={textRef} className={`chat-user-text${overflows && !expanded ? ' is-clamped' : ''}`}>
            {parts
              ? parts.map((part, index) =>
                  part.kind === 'quote' ? (
                    <blockquote key={index} className="chat-user-quote">
                      {part.text}
                    </blockquote>
                  ) : (
                    <div key={index} className="chat-user-part">
                      {part.text}
                    </div>
                  ),
                )
              : item.text}
          </div>
          {overflows ? (
            <button type="button" className="chat-user-more" onClick={() => setExpanded((value) => !value)}>
              {expanded ? 'Show less' : 'Show more'}
            </button>
          ) : null}
        </div>
      ) : null}
      {item.text ? (
        <div className="chat-msg-actions">
          <CopyButton label="Copy message" getText={() => item.text} />
        </div>
      ) : null}
    </div>
  );
});

export interface AssistantMessageProps {
  item: AssistantItem;
  sessionId: Id;
  /** The session is running: only then does a streaming item show its caret. */
  live: boolean;
  /** List checkboxes are on in the settings. */
  selectable: boolean;
}

export const AssistantMessage = memo(function AssistantMessage({ item, sessionId, live, selectable }: AssistantMessageProps) {
  const select = useMemo(
    () => (selectable ? { sessionId, itemId: item.id } : null),
    [selectable, sessionId, item.id],
  );
  const streaming = item.streaming && live;
  if (!streaming && !item.text.trim()) return null;
  return (
    <div className="chat-assistant">
      <Markdown text={item.text} streaming={streaming} selectable={select} quoteId={item.id} />
      {streaming ? null : (
        <div className="chat-msg-actions">
          <CopyButton label="Copy answer" getText={() => item.text} />
        </div>
      )}
    </div>
  );
});

export interface ErrorCardProps {
  sessionId: Id;
  text: string;
  /** Only the failure of the current turn can be retried. */
  canRetry: boolean;
}

export function ErrorCard({ sessionId, text, canRetry }: ErrorCardProps) {
  const [busy, setBusy] = useState(false);
  const engine = useData((s) => s.sessions[sessionId]?.engine ?? 'claude');
  const antigravityFound = useData((s) => Boolean(s.host?.antigravity?.found));
  const otherEngine = engine === 'antigravity' ? 'claude' : antigravityFound ? 'antigravity' : null;
  const retry = async () => {
    setBusy(true);
    await guard(api.sessions.retry(sessionId), 'Could not retry');
    setBusy(false);
  };
  const handoff = async () => {
    if (!otherEngine) return;
    setBusy(true);
    await handoffSession(sessionId, otherEngine);
    setBusy(false);
  };
  return (
    <div className="chat-error">
      <div className="chat-error-head">
        <CircleAlert size={14} aria-hidden="true" />
        <span>Turn failed</span>
      </div>
      <div className="chat-error-text">{text}</div>
      <div className="chat-error-actions">
        <CopyButton className="btn sm ghost" label="Copy error" text="Copy error" size={12} getText={() => text} />
        {otherEngine ? (
          <button type="button" className="btn sm sec" disabled={busy} onClick={() => void handoff()}>
            {otherEngine === 'antigravity' ? 'Continue in Antigravity' : 'Continue in Claude Code'}
          </button>
        ) : null}
        {canRetry ? (
          <button type="button" className="btn sm" disabled={busy} onClick={() => void retry()}>
            <RotateCcw size={12} />
            Retry
          </button>
        ) : null}
      </div>
    </div>
  );
}

export const NoticeLine = memo(function NoticeLine({
  item,
  sessionId,
  canRetry,
}: {
  item: NoticeItem;
  sessionId: Id;
  canRetry: boolean;
}) {
  if (item.level === 'error') return <ErrorCard sessionId={sessionId} text={item.text} canRetry={canRetry} />;
  return (
    <div className="chat-notice" data-level={item.level}>
      {item.text}
    </div>
  );
});

const FILE_CHIP_LIMIT = 8;

export interface ResultLineProps {
  item: ResultItem;
  /** Files the turn changed, for the chips under the line. */
  files?: readonly TurnFileChange[];
  /** Workspace the files live in. Null when the review panel cannot show them (phone, workspace gone). */
  workspaceId: Id | null;
}

/** The files a turn touched, each a chip that opens its diff. */
const TurnFiles = memo(function TurnFiles({ files, workspaceId }: { files: readonly TurnFileChange[]; workspaceId: Id | null }) {
  const [all, setAll] = useState(false);
  const shown = all ? files : files.slice(0, FILE_CHIP_LIMIT);
  const hidden = files.length - shown.length;
  const open = (path: string) => {
    if (!workspaceId) return;
    const u = ui();
    u.setReviewFile(workspaceId, path);
    u.openRight('review');
  };
  return (
    <div className="chat-result-files" role="list" aria-label="Files changed in this turn">
      {shown.map((file) => {
        const content = (
          <>
            <FilePen size={11} aria-hidden="true" />
            <span className="chat-file-name truncate">{baseName(file.path)}</span>
            {file.insertions > 0 ? <span className="chat-file-add">+{file.insertions}</span> : null}
            {file.deletions > 0 ? <span className="chat-file-del">-{file.deletions}</span> : null}
          </>
        );
        const title = `${file.path}${file.failed ? ' (the last edit failed)' : ''}`;
        return workspaceId ? (
          <button
            key={file.path}
            type="button"
            role="listitem"
            className="chat-file"
            data-failed={file.failed || undefined}
            title={`${title}. Open the diff`}
            onClick={() => open(file.path)}
          >
            {content}
          </button>
        ) : (
          <span key={file.path} role="listitem" className="chat-file" data-failed={file.failed || undefined} title={title}>
            {content}
          </span>
        );
      })}
      {hidden > 0 ? (
        <button type="button" className="chat-file chat-file-more" onClick={() => setAll(true)}>
          +{hidden} more
        </button>
      ) : null}
    </div>
  );
});

export const ResultLine = memo(function ResultLine({ item, files, workspaceId }: ResultLineProps) {
  return (
    <div className="chat-result" data-ok={item.ok}>
      <div className="chat-result-line">
        {item.ok ? <Check size={12} aria-hidden="true" /> : <X size={12} aria-hidden="true" />}
        <span>{resultLine(item)}</span>
        {files?.length ? (
          <span className="chat-result-count">
            {files.length} {files.length === 1 ? 'file' : 'files'} changed
          </span>
        ) : null}
      </div>
      {!item.ok && item.errors.length ? (
        <ul className="chat-result-errors">
          {item.errors.map((error, index) => (
            <li key={index}>{error}</li>
          ))}
        </ul>
      ) : null}
      {files?.length ? <TurnFiles files={files} workspaceId={workspaceId} /> : null}
    </div>
  );
});

const SUGGESTIONS = [
  'Explain how this project is organized',
  'Find the riskiest part of the code and say why',
  'Review my uncommitted changes',
];

/** What a conversation shows before its first message. */
export function EmptyConversation({ session, onPick }: { session: Session; onPick(text: string): void }) {
  const project = useProject(session.projectId);
  const workspace = useWorkspace(session.workspaceId);
  const where = workspaceLabel(workspace);
  return (
    <div className="chat-empty">
      <div className="chat-empty-title">{project?.name ?? 'New session'}</div>
      {where ? (
        <div className="chat-empty-where">
          <GitBranch size={12} aria-hidden="true" />
          <span className="truncate">{where}</span>
        </div>
      ) : null}
      <div className="chat-empty-list">
        {SUGGESTIONS.map((text) => (
          <button key={text} type="button" className="chat-empty-item" onClick={() => onPick(text)}>
            {text}
          </button>
        ))}
      </div>
      <div className="chat-empty-hint">
        <span className="kbd">/</span> lists commands <span aria-hidden="true">·</span> <span className="kbd">@</span>{' '}
        mentions a file
      </div>
    </div>
  );
}
