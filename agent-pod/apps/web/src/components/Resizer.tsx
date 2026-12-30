import { useRef } from 'react';

export interface ResizerProps {
  /** Which edge of the panel the handle sits on. */
  edge: 'left' | 'right';
  width: number;
  onResize(width: number): void;
  onDoubleClick?(): void;
}

/** A thin drag handle that resizes a side panel. */
export function Resizer({ edge, width, onResize, onDoubleClick }: ResizerProps) {
  const start = useRef<{ x: number; width: number } | null>(null);
  return (
    <div
      className={`resizer resizer-${edge}`}
      role="separator"
      aria-orientation="vertical"
      onDoubleClick={onDoubleClick}
      onPointerDown={(event) => {
        event.preventDefault();
        start.current = { x: event.clientX, width };
        event.currentTarget.setPointerCapture(event.pointerId);
        document.body.classList.add('is-resizing');
      }}
      onPointerMove={(event) => {
        if (!start.current) return;
        const delta = event.clientX - start.current.x;
        onResize(start.current.width + (edge === 'right' ? delta : -delta));
      }}
      onPointerUp={(event) => {
        start.current = null;
        event.currentTarget.releasePointerCapture(event.pointerId);
        document.body.classList.remove('is-resizing');
      }}
      onPointerCancel={() => {
        start.current = null;
        document.body.classList.remove('is-resizing');
      }}
    />
  );
}
