import { useCallback, useLayoutEffect, useState, type KeyboardEvent, type ReactNode, type RefObject } from 'react';

export interface VirtualListProps<T> {
  items: readonly T[];
  rowHeight: number;
  /** The scrolling element, owned by the caller so it can scroll rows into view. */
  scrollRef: RefObject<HTMLDivElement | null>;
  className?: string;
  label: string;
  renderRow(item: T, index: number): ReactNode;
  onKeyDown?(event: KeyboardEvent<HTMLDivElement>): void;
}

/** Rows drawn above and below the visible window, so keyboard focus can step to a neighbour. */
const OVERSCAN = 8;

/**
 * A fixed-row-height list that only mounts the rows on screen. An opened
 * dependency folder can hold thousands of entries.
 */
export function VirtualList<T>({ items, rowHeight, scrollRef, className, label, renderRow, onKeyDown }: VirtualListProps<T>) {
  const [view, setView] = useState({ first: 0, count: 40 });

  const measure = useCallback(() => {
    const node = scrollRef.current;
    if (!node) return;
    const first = Math.floor(node.scrollTop / rowHeight);
    const count = Math.ceil(node.clientHeight / rowHeight) + 1;
    setView((current) => (current.first === first && current.count === count ? current : { first, count }));
  }, [scrollRef, rowHeight]);

  useLayoutEffect(() => {
    measure();
    const node = scrollRef.current;
    if (!node) return;
    const observer = new ResizeObserver(measure);
    observer.observe(node);
    return () => observer.disconnect();
  }, [measure, scrollRef]);

  const start = Math.max(0, Math.min(view.first, items.length) - OVERSCAN);
  const end = Math.min(items.length, view.first + view.count + OVERSCAN);
  const rows: ReactNode[] = [];
  for (let index = start; index < end; index++) {
    const item = items[index];
    if (item !== undefined) rows.push(renderRow(item, index));
  }

  return (
    <div ref={scrollRef} className={className} role="group" aria-label={label} onScroll={measure} onKeyDown={onKeyDown}>
      <div style={{ position: 'relative', height: items.length * rowHeight }}>
        <div style={{ position: 'absolute', top: start * rowHeight, left: 0, right: 0 }}>{rows}</div>
      </div>
    </div>
  );
}
