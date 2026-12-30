import { memo, useCallback, useEffect, useMemo, useRef, useState, type RefObject } from 'react';
import type { PendingRequest } from '@pod/protocol';
import type { Block } from './grouping.ts';
import { buildTicks, MIN_BLOCKS, requestTick, viewportOf, type BlockBox, type Viewport } from './minimap.ts';
import './minimap.css';

export interface MinimapProps {
  blocks: readonly Block[];
  requests: readonly PendingRequest[];
  /** The element that scrolls. */
  scrollRef: RefObject<HTMLDivElement | null>;
  /** The column the blocks are laid out in, each one carrying `data-block-key`. */
  columnRef: RefObject<HTMLDivElement | null>;
}

const LABELS: Record<string, string> = {
  user: 'Your message',
  assistant: 'Answer',
  activity: 'Work',
  error: 'Error',
  request: 'Waiting for your reply',
};

/**
 * A thin strip along the right edge of the conversation: one mark per
 * message, red where something failed, amber at the bottom while the agent
 * waits. The lit part is what is on screen. A press scrolls there.
 */
export const Minimap = memo(function Minimap({ blocks, requests, scrollRef, columnRef }: MinimapProps) {
  const [boxes, setBoxes] = useState<Map<string, BlockBox>>(() => new Map());
  const [scrollHeight, setScrollHeight] = useState(0);
  const [viewport, setViewport] = useState<Viewport>({ at: 0, size: 1 });
  const frame = useRef(0);

  // Measured positions: the blocks have very different heights, so index order would mislead.
  const measure = useCallback(() => {
    const node = scrollRef.current;
    const column = columnRef.current;
    if (!node || !column) return;
    const next = new Map<string, BlockBox>();
    // Positions against the top of the scrolled content, whatever the current scroll offset.
    const origin = node.getBoundingClientRect().top - node.scrollTop;
    for (const element of column.querySelectorAll<HTMLElement>('[data-block-key]')) {
      const key = element.dataset.blockKey;
      if (!key) continue;
      const rect = element.getBoundingClientRect();
      next.set(key, { key, top: rect.top - origin, height: rect.height });
    }
    setBoxes(next);
    setScrollHeight(node.scrollHeight);
    setViewport(viewportOf(node.scrollTop, node.clientHeight, node.scrollHeight));
  }, [scrollRef, columnRef]);

  useEffect(() => {
    measure();
  }, [measure, blocks, requests.length]);

  useEffect(() => {
    const node = scrollRef.current;
    const column = columnRef.current;
    if (!node || !column) return;
    const schedule = () => {
      if (frame.current) return;
      frame.current = requestAnimationFrame(() => {
        frame.current = 0;
        measure();
      });
    };
    node.addEventListener('scroll', schedule, { passive: true });
    const observer = typeof ResizeObserver === 'undefined' ? null : new ResizeObserver(schedule);
    observer?.observe(column);
    observer?.observe(node);
    return () => {
      node.removeEventListener('scroll', schedule);
      observer?.disconnect();
      if (frame.current) cancelAnimationFrame(frame.current);
      frame.current = 0;
    };
  }, [measure, scrollRef, columnRef]);

  const ticks = useMemo(() => {
    const list = buildTicks(blocks, boxes, scrollHeight);
    const waiting = requestTick(requests);
    return waiting ? [...list, waiting] : list;
  }, [blocks, boxes, scrollHeight, requests]);

  if (blocks.length < MIN_BLOCKS || viewport.size >= 1) return null;

  const jump = (key: string) => {
    const node = scrollRef.current;
    if (!node) return;
    if (key === 'requests') {
      node.scrollTo({ top: node.scrollHeight, behavior: 'smooth' });
      return;
    }
    const box = boxes.get(key);
    if (!box) return;
    node.scrollTo({ top: Math.max(0, box.top - 16), behavior: 'smooth' });
  };

  return (
    <div className="chat-minimap" aria-label="Conversation overview">
      <div
        className="chat-minimap-view"
        style={{ top: `${viewport.at * 100}%`, height: `${Math.max(1.5, viewport.size * 100)}%` }}
        aria-hidden="true"
      />
      {ticks.map((tick) => (
        <button
          key={tick.key}
          type="button"
          className="chat-minimap-tick"
          data-mark={tick.mark}
          style={{ top: `${tick.at * 100}%`, height: `${tick.size * 100}%` }}
          title={LABELS[tick.mark]}
          aria-label={LABELS[tick.mark]}
          tabIndex={-1}
          onClick={() => jump(tick.key)}
        />
      ))}
    </div>
  );
});
