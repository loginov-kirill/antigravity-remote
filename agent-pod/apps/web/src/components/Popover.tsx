import { useEffect, useLayoutEffect, useRef, useState, type ReactNode } from 'react';
import { createPortal } from 'react-dom';

export type Placement = 'bottom-start' | 'bottom-end' | 'top-start' | 'top-end' | 'right-start' | 'left-start';

export interface PopoverProps {
  /** Element or point the popover is attached to. Null hides it. */
  anchor: HTMLElement | { x: number; y: number } | null;
  open: boolean;
  onClose(): void;
  placement?: Placement;
  offset?: number;
  className?: string;
  /** Minimum width matches the anchor, for select-like menus. */
  matchWidth?: boolean;
  children: ReactNode;
}

const MARGIN = 8;

function anchorRect(anchor: HTMLElement | { x: number; y: number }): DOMRect {
  if (anchor instanceof HTMLElement) return anchor.getBoundingClientRect();
  return new DOMRect(anchor.x, anchor.y, 0, 0);
}

/**
 * A floating panel rendered at the end of <body>. It flips and shifts to
 * stay inside the viewport and closes on an outside press or Escape.
 */
export function Popover({
  anchor,
  open,
  onClose,
  placement = 'bottom-start',
  offset = 6,
  className,
  matchWidth,
  children,
}: PopoverProps) {
  const ref = useRef<HTMLDivElement>(null);
  const [style, setStyle] = useState<React.CSSProperties>({ visibility: 'hidden', left: 0, top: 0 });
  const onCloseRef = useRef(onClose);
  onCloseRef.current = onClose;

  useLayoutEffect(() => {
    if (!open || !anchor || !ref.current) return;
    const place = () => {
      const node = ref.current;
      if (!node) return;
      const a = anchorRect(anchor);
      const w = node.offsetWidth;
      const h = node.offsetHeight;
      const vw = window.innerWidth;
      const vh = window.innerHeight;
      let left = 0;
      let top = 0;
      const [side, align] = placement.split('-') as ['bottom' | 'top' | 'right' | 'left', 'start' | 'end'];
      if (side === 'bottom' || side === 'top') {
        left = align === 'start' ? a.left : a.right - w;
        top = side === 'bottom' ? a.bottom + offset : a.top - h - offset;
        // Flip when there is no room on the preferred side and more on the other.
        if (side === 'bottom' && top + h > vh - MARGIN && a.top - h - offset >= MARGIN) top = a.top - h - offset;
        if (side === 'top' && top < MARGIN && a.bottom + offset + h <= vh - MARGIN) top = a.bottom + offset;
      } else {
        top = a.top;
        left = side === 'right' ? a.right + offset : a.left - w - offset;
        if (side === 'right' && left + w > vw - MARGIN) left = a.left - w - offset;
        if (side === 'left' && left < MARGIN) left = a.right + offset;
      }
      left = Math.min(Math.max(MARGIN, left), Math.max(MARGIN, vw - w - MARGIN));
      top = Math.min(Math.max(MARGIN, top), Math.max(MARGIN, vh - h - MARGIN));
      setStyle({
        left,
        top,
        visibility: 'visible',
        minWidth: matchWidth ? a.width : undefined,
        maxHeight: vh - MARGIN * 2,
      });
    };
    place();
    window.addEventListener('resize', place);
    window.addEventListener('scroll', place, true);
    return () => {
      window.removeEventListener('resize', place);
      window.removeEventListener('scroll', place, true);
    };
  }, [open, anchor, placement, offset, matchWidth, children]);

  useEffect(() => {
    if (!open) return;
    const onPointer = (event: PointerEvent) => {
      const target = event.target as Node;
      if (ref.current?.contains(target)) return;
      // Pressing the anchor again is handled by the anchor's own click handler.
      if (anchor instanceof HTMLElement && anchor.contains(target)) return;
      onCloseRef.current();
    };
    const onKey = (event: KeyboardEvent) => {
      if (event.key === 'Escape') {
        event.stopPropagation();
        onCloseRef.current();
      }
    };
    document.addEventListener('pointerdown', onPointer, true);
    document.addEventListener('keydown', onKey, true);
    return () => {
      document.removeEventListener('pointerdown', onPointer, true);
      document.removeEventListener('keydown', onKey, true);
    };
  }, [open, anchor]);

  if (!open || !anchor) return null;
  return createPortal(
    <div ref={ref} className={`popover ${className ?? ''}`} style={{ ...style, overflowY: 'auto' }} role="dialog">
      {children}
    </div>,
    document.body,
  );
}
