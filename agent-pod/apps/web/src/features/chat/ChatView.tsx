import { memo, useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from 'react';
import { ArrowDown, Paperclip } from 'lucide-react';
import { isLive, type Id, type Session, type SessionPhase, type SessionTodo, type TranscriptItem, type UserItem } from '@pod/protocol';
import { loadOlderTranscript, markRead, usePendingSend } from '../../lib/actions.ts';
import { useIsMobile, useLiveTranscript } from '../../lib/hooks.ts';
import { data, useData, useSession, useSessionRequests } from '../../state/store.ts';
import { ui, useUi } from '../../state/ui.ts';
import { useNarrow } from '../workbench/dom.ts';
import { ActivityGroup, LiveThinkingCard } from './ActivityGroup.tsx';
import { attachFiles, carriesFiles } from './attachments.ts';
import { Composer } from './Composer.tsx';
import { QuoteBox } from './QuoteBox.tsx';
import { QueuedList, SelectionTray } from './ComposerExtras.tsx';
import {
  groupTranscript,
  needsTrailingThinkingCard,
  reconcileBlocks,
  retryTargetId,
  turnFileChanges,
  type Block,
  type TurnFileChange,
} from './grouping.ts';
import { AssistantMessage, EmptyConversation, ErrorCard, NoticeLine, ResultLine, UserMessage } from './Messages.tsx';
import { Minimap } from './Minimap.tsx';
import { RequestCards } from './RequestCards.tsx';
import './chat.css';

/** Narrower than this the minimap would crowd the text, so it stays away. */
const MINIMAP_FROM = 560;
/** Older pages fetched while looking for one message, before giving up. */
const JUMP_PAGE_LIMIT = 12;

/** Closer than this to the end counts as reading the latest message. */
const STICK_DISTANCE = 48;
/** Scrolling up by more than this lets go of the bottom. */
const RELEASE_DISTANCE = 24;
/** Older messages are fetched when this close to the top. */
const LOAD_OLDER_DISTANCE = 260;

/** Group the transcript and keep the identity of every block that did not change. */
function useBlocks(items: TranscriptItem[], live: boolean): Block[] {
  const previous = useRef<Block[]>([]);
  return useMemo(() => {
    const next = reconcileBlocks(previous.current, groupTranscript(items, live));
    previous.current = next;
    return next;
  }, [items, live]);
}

interface BlockViewProps {
  block: Block;
  sessionId: Id;
  phase: SessionPhase;
  isLast: boolean;
  /** Only the last block gets the session's activity line. */
  activity: string | null;
  /** The agent's checklist, for the live card of the last block. */
  todos: readonly SessionTodo[] | null;
  selectable: boolean;
  canRetry: boolean;
  /** Files a result block's turn changed. */
  files: readonly TurnFileChange[] | undefined;
  /** Where the review panel can show those files, or null when it cannot. */
  reviewWorkspaceId: Id | null;
  /** An item inside this activity block that a search hit points at. */
  revealId: Id | null;
}

const BlockView = memo(function BlockView({
  block,
  sessionId,
  phase,
  isLast,
  activity,
  todos,
  selectable,
  canRetry,
  files,
  reviewWorkspaceId,
  revealId,
}: BlockViewProps) {
  switch (block.kind) {
    case 'user':
      return <UserMessage item={block.item} sessionId={sessionId} />;
    case 'assistant':
      return <AssistantMessage item={block.item} sessionId={sessionId} live={isLive(phase)} selectable={selectable} />;
    case 'activity':
      return <ActivityGroup block={block} phase={phase} isLast={isLast} activity={activity} todos={todos} revealId={revealId} />;
    case 'notice':
      return <NoticeLine item={block.item} sessionId={sessionId} canRetry={canRetry} />;
    case 'result':
      return <ResultLine item={block.item} files={files} workspaceId={reviewWorkspaceId} />;
  }
});

/** The transcript item a block stands for, so a search hit can find it on screen. Steps of a group carry their own. */
function anchorItemId(block: Block): Id | undefined {
  return block.kind === 'activity' ? undefined : block.item.id;
}

function holds(block: Block, itemId: Id | null): boolean {
  return itemId !== null && block.kind === 'activity' && block.items.some((item) => item.id === itemId);
}

function ChatBody({ session }: { session: Session }) {
  const sessionId = session.id;
  const transcript = useLiveTranscript(sessionId);
  const requests = useSessionRequests(sessionId);
  const selectable = useData((s) => s.settings.listCheckboxes);
  const hasWorkspace = useData((s) => Boolean(s.workspaces[session.workspaceId]));
  const isMobile = useIsMobile();
  // The phone keeps its panels in local state the chips cannot reach, so there they only inform.
  const reviewWorkspaceId = !isMobile && hasWorkspace ? session.workspaceId : null;

  const rootRef = useRef<HTMLDivElement>(null);
  const scrollRef = useRef<HTMLDivElement>(null);
  const columnRef = useRef<HTMLDivElement>(null);
  const footerRef = useRef<HTMLDivElement>(null);
  const inputRef = useRef<HTMLTextAreaElement>(null);
  // True while the view follows new content. A ref, because scroll handlers read it between renders.
  const stuck = useRef(true);
  const lastTop = useRef(0);
  const lastHeight = useRef(0);
  const loadingOlder = useRef(false);
  const dragDepth = useRef(0);

  const [away, setAway] = useState(false);
  const [fetchingOlder, setFetchingOlder] = useState(false);
  const [dragging, setDragging] = useState(false);

  const blocks = useBlocks(transcript.items, isLive(session.phase));
  const retryId = useMemo(() => retryTargetId(transcript.items), [transcript.items]);
  const filesByResult = useMemo(() => turnFileChanges(transcript.items), [transcript.items]);
  const narrow = useNarrow(rootRef, MINIMAP_FROM);
  const phase = session.phase;
  const failed = phase === 'error';
  const todos = session.todos && session.todos.length ? session.todos : null;

  const pendingSend = usePendingSend(sessionId);
  const pendingDelivered = useMemo(
    () =>
      pendingSend
        ? transcript.items.some(
            (item) =>
              item.kind === 'user' &&
              (item.text.trim() !== '' || item.attachments.length > 0) &&
              item.ts >= pendingSend.startedAt - 2_000,
          )
        : false,
    [pendingSend, transcript.items],
  );
  const activePendingSend = pendingSend && !pendingDelivered ? pendingSend : null;
  const optimisticUserItem = useMemo<UserItem | null>(
    () =>
      activePendingSend
        ? {
            id: activePendingSend.id,
            seq: 0,
            ts: activePendingSend.startedAt,
            kind: 'user',
            text: activePendingSend.text,
            attachments: activePendingSend.attachments,
          }
        : null,
    [activePendingSend],
  );
  const showTrailingThinking =
    (transcript.loaded || optimisticUserItem !== null) &&
    needsTrailingThinkingCard(blocks, phase, optimisticUserItem !== null);

  // ---- Scrolling --------------------------------------------------------

  const scrollToBottom = useCallback((smooth: boolean) => {
    const node = scrollRef.current;
    if (!node) return;
    stuck.current = true;
    setAway(false);
    node.scrollTo({ top: node.scrollHeight, behavior: smooth ? 'smooth' : 'auto' });
  }, []);

  const loadOlderIfNear = useCallback(() => {
    const node = scrollRef.current;
    const state = data().transcripts[sessionId];
    if (!node || loadingOlder.current || !state?.loaded || !state.hasMoreBefore) return;
    if (node.scrollTop > LOAD_OLDER_DISTANCE) return;
    loadingOlder.current = true;
    setFetchingOlder(true);
    void loadOlderTranscript(sessionId).finally(() => {
      loadingOlder.current = false;
      setFetchingOlder(false);
    });
  }, [sessionId]);

  const onScroll = () => {
    const node = scrollRef.current;
    if (!node) return;
    const distance = node.scrollHeight - node.scrollTop - node.clientHeight;
    const movedUp = node.scrollTop < lastTop.current - 1;
    lastTop.current = node.scrollTop;
    if (movedUp && distance > RELEASE_DISTANCE) stuck.current = false;
    else if (distance <= STICK_DISTANCE) stuck.current = true;
    setAway(!stuck.current);
    loadOlderIfNear();
  };

  // Follow anything that changes the height: streamed text, images that
  // finish loading, cards that open, the keyboard resizing the page.
  useLayoutEffect(() => {
    const node = scrollRef.current;
    const column = columnRef.current;
    if (!node || !column) return;
    const follow = () => {
      if (stuck.current) node.scrollTop = node.scrollHeight;
      lastHeight.current = node.scrollHeight;
      lastTop.current = node.scrollTop;
    };
    follow();
    if (typeof ResizeObserver === 'undefined') return;
    const observer = new ResizeObserver(follow);
    observer.observe(column);
    observer.observe(node);
    return () => observer.disconnect();
  }, []);

  // Runs before paint on every transcript change. While following, the view is
  // pinned here and not only by the observer, so the check for older messages
  // below never sees a stale position. When older items were inserted above,
  // what the reader sees stays where it was.
  const firstId = transcript.items[0]?.id ?? null;
  const previousFirstId = useRef(firstId);
  useLayoutEffect(() => {
    const node = scrollRef.current;
    if (!node) return;
    if (stuck.current) {
      node.scrollTop = node.scrollHeight;
    } else if (previousFirstId.current !== null && firstId !== previousFirstId.current) {
      const grown = node.scrollHeight - lastHeight.current;
      if (grown > 0) node.scrollTop += grown;
    }
    previousFirstId.current = firstId;
    lastHeight.current = node.scrollHeight;
    lastTop.current = node.scrollTop;
  }, [transcript.items, firstId, requests.length, optimisticUserItem?.id, showTrailingThinking]);

  // A first page shorter than the screen never scrolls, so ask from here too.
  useEffect(() => {
    loadOlderIfNear();
  }, [loadOlderIfNear, transcript.items, transcript.hasMoreBefore, transcript.loaded]);

  // ---- Jumping to one message (search hits) ------------------------------

  const jumpTo = useUi((s) => s.jumpTo);
  const jumpPages = useRef(0);
  // An item folded into a group: the group opens first, then the effect below finds its row.
  const [revealId, setRevealId] = useState<Id | null>(null);
  useEffect(() => {
    if (!jumpTo || jumpTo.sessionId !== sessionId || !transcript.loaded) return;
    const node = scrollRef.current;
    const column = columnRef.current;
    if (!node || !column) return;
    const holder = blocks.find((block) => holds(block, jumpTo.itemId));
    if (holder && revealId !== jumpTo.itemId) {
      setRevealId(jumpTo.itemId);
      return;
    }
    const target =
      column.querySelector<HTMLElement>(`[data-item-id="${CSS.escape(jumpTo.itemId)}"]`) ??
      (holder ? column.querySelector<HTMLElement>(`[data-block-key="${CSS.escape(holder.key)}"]`) : null);
    if (target) {
      jumpPages.current = 0;
      stuck.current = false;
      setAway(true);
      const top = target.getBoundingClientRect().top - node.getBoundingClientRect().top + node.scrollTop;
      node.scrollTo({ top: Math.max(0, top - 24) });
      target.classList.add('chat-block-flash');
      const timer = window.setTimeout(() => target.classList.remove('chat-block-flash'), 1800);
      ui().clearJump();
      setRevealId(null);
      return () => window.clearTimeout(timer);
    }
    // The message is in an older page. Fetch pages until it is on screen, within reason.
    if (transcript.hasMoreBefore && jumpPages.current < JUMP_PAGE_LIMIT) {
      if (loadingOlder.current) return;
      jumpPages.current += 1;
      loadingOlder.current = true;
      void loadOlderTranscript(sessionId).finally(() => {
        loadingOlder.current = false;
      });
      return;
    }
    jumpPages.current = 0;
    ui().clearJump();
    data().toast('info', 'That message is no longer in this conversation');
  }, [jumpTo, sessionId, transcript.loaded, transcript.items, transcript.hasMoreBefore, blocks, revealId]);

  // ---- Read state -------------------------------------------------------

  // A conversation that is on screen when its turn ends is read already.
  useEffect(() => {
    const check = () => {
      if (phase !== 'completed' || document.visibilityState !== 'visible') return;
      // The host may keep this view mounted while it is hidden.
      if (rootRef.current && rootRef.current.offsetParent === null) return;
      void markRead(sessionId);
    };
    check();
    document.addEventListener('visibilitychange', check);
    return () => document.removeEventListener('visibilitychange', check);
  }, [sessionId, phase]);

  // ---- Files dropped on the conversation --------------------------------

  const onDragEnter = (event: React.DragEvent) => {
    if (!carriesFiles(event.dataTransfer)) return;
    dragDepth.current += 1;
    setDragging(true);
  };
  const onDragLeave = (event: React.DragEvent) => {
    if (!carriesFiles(event.dataTransfer)) return;
    dragDepth.current = Math.max(0, dragDepth.current - 1);
    if (!dragDepth.current) setDragging(false);
  };
  const onDrop = (event: React.DragEvent) => {
    if (!carriesFiles(event.dataTransfer)) return;
    event.preventDefault();
    dragDepth.current = 0;
    setDragging(false);
    void attachFiles(sessionId, Array.from(event.dataTransfer.files));
    inputRef.current?.focus();
  };

  const onSend = useCallback(() => scrollToBottom(false), [scrollToBottom]);
  const pickSuggestion = useCallback(
    (text: string) => {
      ui().setDraft(sessionId, text);
      inputRef.current?.focus();
    },
    [sessionId],
  );

  const lastIndex = blocks.length - 1;
  const lastBlock = blocks[lastIndex];
  const lastBlockTs = lastBlock ? (lastBlock.kind === 'activity' ? (lastBlock.items[0]?.ts ?? 0) : lastBlock.item.ts) : 0;
  const thinkingSince = activePendingSend?.startedAt ?? session.turnStartedAt ?? (lastBlockTs || session.updatedAt);
  const empty = transcript.loaded && !blocks.length && !optimisticUserItem && !showTrailingThinking && !requests.length && !failed;

  return (
    <div
      ref={rootRef}
      className="chat-root"
      data-minimap={!narrow && blocks.length ? '' : undefined}
      onDragEnter={onDragEnter}
      onDragLeave={onDragLeave}
      onDragOver={(event) => {
        if (carriesFiles(event.dataTransfer)) event.preventDefault();
      }}
      onDrop={onDrop}
    >
      <div ref={scrollRef} className="chat-scroll" onScroll={onScroll}>
        <div ref={columnRef} className="chat-col">
          {!transcript.loaded ? (
            <div className="chat-loading">
              <span className="spinner" aria-hidden="true" />
              Loading conversation
            </div>
          ) : null}
          {empty ? <EmptyConversation session={session} onPick={pickSuggestion} /> : null}
          {blocks.map((block, index) => {
            const isTrailingBlock = !optimisticUserItem && index === lastIndex;
            return (
              <div key={block.key} className="chat-block" data-block-key={block.key} data-item-id={anchorItemId(block)}>
                <BlockView
                  block={block}
                  sessionId={sessionId}
                  phase={phase}
                  isLast={isTrailingBlock}
                  activity={isTrailingBlock ? session.activity : null}
                  todos={isTrailingBlock ? todos : null}
                  selectable={selectable}
                  canRetry={failed && block.key === retryId}
                  files={block.kind === 'result' ? filesByResult.get(block.item.id) : undefined}
                  reviewWorkspaceId={reviewWorkspaceId}
                  revealId={holds(block, revealId) ? revealId : null}
                />
              </div>
            );
          })}
          {optimisticUserItem ? (
            <div key={optimisticUserItem.id} className="chat-block" data-block-key={optimisticUserItem.id}>
              <UserMessage item={optimisticUserItem} sessionId={sessionId} />
            </div>
          ) : null}
          {showTrailingThinking ? (
            <div key="__live_thinking__" className="chat-block" data-block-key="__live_thinking__">
              <LiveThinkingCard
                activity={phase === 'running' ? session.activity : 'Thinking'}
                since={thinkingSince}
                todos={todos}
              />
            </div>
          ) : null}
          {failed && transcript.loaded && !retryId ? (
            <ErrorCard sessionId={sessionId} text={session.lastError ?? 'The last turn failed.'} canRetry />
          ) : null}
          <RequestCards requests={requests} />
        </div>
      </div>
      {!narrow ? <Minimap blocks={blocks} requests={requests} scrollRef={scrollRef} columnRef={columnRef} /> : null}

      {fetchingOlder ? (
        <div className="chat-older" role="status">
          <span className="spinner" aria-hidden="true" />
          Loading earlier messages
        </div>
      ) : null}

      <div ref={footerRef} className="chat-footer">
        <div className="chat-footer-col">
          {away ? (
            <button
              type="button"
              className="chat-jump"
              data-waiting={requests.length ? '' : undefined}
              onClick={() => scrollToBottom(true)}
            >
              <ArrowDown size={13} aria-hidden="true" />
              Jump to latest
            </button>
          ) : null}
          <QueuedList sessionId={sessionId} queue={session.queue} inputRef={inputRef} />
          <SelectionTray sessionId={sessionId} inputRef={inputRef} />
          <Composer session={session} inputRef={inputRef} onSend={onSend} />
        </div>
      </div>

      <QuoteBox sessionId={sessionId} rootRef={rootRef} scrollRef={scrollRef} footerRef={footerRef} />

      {dragging ? (
        <div className="chat-drop" aria-hidden="true">
          <div className="chat-drop-card">
            <Paperclip size={16} />
            Drop to attach
          </div>
        </div>
      ) : null}
    </div>
  );
}

/**
 * One conversation: the transcript, the cards that wait on the user and the
 * composer. Fills its parent. Each session gets a fresh instance, so opening
 * another one starts at the bottom with clean local state.
 */
export function ChatView(props: { sessionId: Id }) {
  const session = useSession(props.sessionId);
  if (!session) return <div className="empty-state">This session is no longer available</div>;
  return <ChatBody key={session.id} session={session} />;
}
