import { useEffect, useState, type ReactNode } from 'react';

export interface ConfirmButtonProps {
  className?: string;
  /** Class used while the button asks, in place of `className`. */
  confirmClassName?: string;
  /** Text the button turns into after the first press, e.g. "Discard?". */
  confirmLabel: string;
  label: string;
  title?: string;
  disabled?: boolean;
  onConfirm(): void;
  /** Lets the owner keep hover-only controls on screen while the question stands. */
  onArmedChange?(armed: boolean): void;
  children: ReactNode;
}

const DISARM_MS = 4000;

/**
 * A button that asks in place: the first press turns it into the question,
 * the second one acts. It steps back on its own when focus leaves or after a
 * few seconds, so a stray tap never destroys work.
 */
export function ConfirmButton({
  className,
  confirmClassName,
  confirmLabel,
  label,
  title,
  disabled,
  onConfirm,
  onArmedChange,
  children,
}: ConfirmButtonProps) {
  const [armed, setArmed] = useState(false);

  useEffect(() => {
    onArmedChange?.(armed);
    if (!armed) return;
    const timer = window.setTimeout(() => setArmed(false), DISARM_MS);
    return () => window.clearTimeout(timer);
    // The callback is a notification only. Its identity must not re-arm the timer.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [armed]);

  return (
    <button
      type="button"
      className={armed ? (confirmClassName ?? className) : className}
      aria-label={armed ? `${confirmLabel} Press again to confirm` : label}
      title={armed ? 'Press again to confirm' : (title ?? label)}
      disabled={disabled}
      onBlur={() => setArmed(false)}
      onClick={(event) => {
        event.stopPropagation();
        if (!armed) {
          setArmed(true);
          return;
        }
        setArmed(false);
        onConfirm();
      }}
    >
      {armed ? confirmLabel : children}
    </button>
  );
}
