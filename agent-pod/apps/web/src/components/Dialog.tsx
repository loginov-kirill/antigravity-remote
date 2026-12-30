import { useEffect, useRef, useState, type ReactNode } from 'react';
import { createPortal } from 'react-dom';
import { X } from 'lucide-react';

/** True when a drag carries files rather than text. */
function dragHasFiles(transfer: DataTransfer | null): boolean {
  return Boolean(transfer && Array.from(transfer.types).includes('Files'));
}

export interface DialogProps {
  title: ReactNode;
  onClose(): void;
  children: ReactNode;
  footer?: ReactNode;
  /** Max width in pixels. Default 520. */
  width?: number;
  /** Extra controls on the right of the title. */
  headerExtra?: ReactNode;
  /** Remove the body padding, for dialogs that manage their own layout. */
  flush?: boolean;
  className?: string;
  /** Files dropped anywhere on the body. Without it a drop is ignored as usual. */
  onDropFiles?(files: File[]): void;
}

/**
 * Modal dialog. Full screen on phones. Escape and a press on the backdrop
 * close it. Focus moves to the first field marked `data-autofocus`, or the
 * first input.
 */
export function Dialog({
  title,
  onClose,
  children,
  footer,
  width = 520,
  headerExtra,
  flush,
  className,
  onDropFiles,
}: DialogProps) {
  const ref = useRef<HTMLDivElement>(null);
  const onCloseRef = useRef(onClose);
  onCloseRef.current = onClose;
  // Counted, because dragging over a child fires leave on the parent.
  const dragDepth = useRef(0);
  const [dropping, setDropping] = useState(false);

  useEffect(() => {
    const previous = document.activeElement as HTMLElement | null;
    const node = ref.current;
    const target =
      node?.querySelector<HTMLElement>('[data-autofocus]') ??
      node?.querySelector<HTMLElement>('input:not([type=hidden]), textarea, select');
    (target ?? node)?.focus();
    const onKey = (event: KeyboardEvent) => {
      if (event.key === 'Escape' && !event.defaultPrevented) {
        event.stopPropagation();
        onCloseRef.current();
      }
    };
    document.addEventListener('keydown', onKey);
    return () => {
      document.removeEventListener('keydown', onKey);
      previous?.focus?.();
    };
  }, []);

  return createPortal(
    <div
      className="dialog-backdrop"
      onPointerDown={(event) => {
        if (event.target === event.currentTarget) onClose();
      }}
    >
      <div
        ref={ref}
        className={`dialog ${className ?? ''}`}
        style={{ maxWidth: width }}
        role="dialog"
        aria-modal="true"
        tabIndex={-1}
      >
        <div className="dialog-head">
          <div className="dialog-title truncate">{title}</div>
          <div style={{ display: 'flex', alignItems: 'center', gap: 4 }}>
            {headerExtra}
            <button type="button" className="icon-btn" onClick={onClose} aria-label="Close">
              <X size={16} />
            </button>
          </div>
        </div>
        <div
          className={`dialog-body${dropping ? ' is-dropping' : ''}`}
          style={flush ? { padding: 0, gap: 0 } : undefined}
          onDragEnter={
            onDropFiles
              ? (event) => {
                  if (!dragHasFiles(event.dataTransfer)) return;
                  dragDepth.current += 1;
                  setDropping(true);
                }
              : undefined
          }
          onDragOver={
            onDropFiles
              ? (event) => {
                  if (dragHasFiles(event.dataTransfer)) event.preventDefault();
                }
              : undefined
          }
          onDragLeave={
            onDropFiles
              ? () => {
                  dragDepth.current = Math.max(0, dragDepth.current - 1);
                  if (dragDepth.current === 0) setDropping(false);
                }
              : undefined
          }
          onDrop={
            onDropFiles
              ? (event) => {
                  dragDepth.current = 0;
                  setDropping(false);
                  if (!dragHasFiles(event.dataTransfer)) return;
                  event.preventDefault();
                  const files = Array.from(event.dataTransfer.files);
                  if (files.length) onDropFiles(files);
                }
              : undefined
          }
        >
          {children}
        </div>
        {footer ? <div className="dialog-foot">{footer}</div> : null}
      </div>
    </div>,
    document.body,
  );
}
