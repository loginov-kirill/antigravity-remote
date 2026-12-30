import { Check, Copy } from 'lucide-react';
import { useCopy } from './clipboard.ts';

export interface CopyButtonProps {
  /** Read lazily on press, so callers can take the text straight from the DOM. */
  getText(): string;
  /** Accessible name, e.g. "Copy code". */
  label: string;
  /** Visible text next to the icon. Icon only when omitted. */
  text?: string;
  className?: string;
  size?: number;
}

/** A copy control that shows a check for a moment after it worked. */
export function CopyButton({ getText, label, text, className, size = 13 }: CopyButtonProps) {
  const [copied, copy] = useCopy();
  return (
    <button
      type="button"
      className={className ?? 'chat-copy'}
      aria-label={copied ? 'Copied' : label}
      title={copied ? 'Copied' : label}
      data-copied={copied || undefined}
      onClick={() => copy(getText())}
    >
      {copied ? <Check size={size} /> : <Copy size={size} />}
      {text ? <span>{copied ? 'Copied' : text}</span> : null}
    </button>
  );
}
