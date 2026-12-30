import { useEffect, useRef, type MouseEvent, type ReactNode } from 'react';
import { createPortal } from 'react-dom';

export interface SheetProps {
  /** Name of the sheet for screen readers. */
  label: string;
  onClose(): void;
  children: ReactNode;
}

const FOCUSABLE = 'button:not(:disabled), [href], input:not(:disabled), select:not(:disabled), textarea:not(:disabled), [tabindex]:not([tabindex="-1"])';

/**
 * A panel that slides up from the bottom edge: the phone's menu surface.
 * Closes on a press outside and on Escape, and keeps the focus inside.
 */
export function Sheet({ label, onClose, children }: SheetProps) {
  const panel = useRef<HTMLDivElement>(null);
  const onCloseRef = useRef(onClose);
  onCloseRef.current = onClose;
  // A sheet opened by a long press appears under a finger that is still down. The click
  // the browser sends when that finger lifts did not start here and must not count.
  const pressedInside = useRef(false);

  useEffect(() => {
    const previous = document.activeElement as HTMLElement | null;
    panel.current?.focus({ preventScroll: true });
    const onKey = (event: KeyboardEvent) => {
      if (event.key === 'Escape') {
        event.stopPropagation();
        onCloseRef.current();
        return;
      }
      if (event.key !== 'Tab' || !panel.current) return;
      // Keep the focus inside while the sheet is open.
      const items = [...panel.current.querySelectorAll<HTMLElement>(FOCUSABLE)];
      const first = items[0];
      const last = items[items.length - 1];
      if (!first || !last) {
        event.preventDefault();
        return;
      }
      const current = document.activeElement;
      if (event.shiftKey && (current === first || current === panel.current)) {
        event.preventDefault();
        last.focus();
      } else if (!event.shiftKey && current === last) {
        event.preventDefault();
        first.focus();
      }
    };
    document.addEventListener('keydown', onKey, true);
    return () => {
      document.removeEventListener('keydown', onKey, true);
      previous?.focus?.({ preventScroll: true });
    };
  }, []);

  const guardClick = (event: MouseEvent) => {
    // Keyboard activation reports no click count and never comes from a stray finger.
    if (event.detail !== 0 && !pressedInside.current) {
      event.preventDefault();
      event.stopPropagation();
    }
  };

  return createPortal(
    <div
      className="m-sheet-layer"
      onPointerDownCapture={() => {
        pressedInside.current = true;
      }}
      onClickCapture={guardClick}
    >
      <div className="m-sheet-backdrop" onClick={onClose} />
      <div ref={panel} className="m-sheet" role="dialog" aria-modal="true" aria-label={label} tabIndex={-1}>
        <div className="m-sheet-grip" aria-hidden="true" />
        {children}
      </div>
    </div>,
    document.body,
  );
}
