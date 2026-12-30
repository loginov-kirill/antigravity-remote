import { useCallback, useEffect, useLayoutEffect, useRef, useState, type RefObject } from 'react';
import { ArrowUp } from 'lucide-react';
import type { Id } from '@pod/protocol';
import { hotkeyLabel, useHotkey, useMediaQuery } from '../../lib/hooks.ts';
import { ui } from '../../state/ui.ts';
import { newId } from './ids.ts';
import { isOutOfView, placeBox } from './quote.ts';
import { endEdges, isControl, markQuote, readSelection, unmarkQuote, type QuoteTarget } from './quoteDom.ts';
import './quote.css';

export interface QuoteBoxProps {
  sessionId: Id;
  /** The conversation view. Selections outside it are not ours, and the box is positioned inside it. */
  rootRef: RefObject<HTMLDivElement | null>;
  scrollRef: RefObject<HTMLDivElement | null>;
  /** Everything under the transcript. The box stays above it. */
  footerRef: RefObject<HTMLDivElement | null>;
}

/** Focuses the box from the keyboard while text in a reply is selected. */
export const QUOTE_HOTKEY = 'mod+shift+m';

/** Wait this long after the selection last moved before reacting to it. */
const SETTLE_MS = 140;
/** On touch the handles are dragged with no event to mark the end, so a longer quiet time stands in for it. */
const SETTLE_TOUCH_MS = 500;
const FIELD_MAX_HEIGHT = 132;
const GAP = 8;
const TOUCH_GAP = 18;

function sameRange(a: Range, b: Range): boolean {
  try {
    return a.compareBoundaryPoints(Range.START_TO_START, b) === 0 && a.compareBoundaryPoints(Range.END_TO_END, b) === 0;
  } catch {
    // Ranges from different documents cannot be compared, and are never the same.
    return false;
  }
}

const keyOf = (target: QuoteTarget) => `${target.itemId}\n${target.quote}`;

/**
 * "Comment on selection". Selecting text inside one reply brings up a small
 * box under the selection. It never takes focus by itself, so copying and
 * extending the selection keep working. What is added there goes out with the
 * next message.
 */
export function QuoteBox({ sessionId, rootRef, scrollRef, footerRef }: QuoteBoxProps) {
  const coarse = useMediaQuery('(pointer: coarse)');
  const [target, setTarget] = useState<QuoteTarget | null>(null);
  const [text, setText] = useState('');

  const boxRef = useRef<HTMLDivElement>(null);
  const fieldRef = useRef<HTMLTextAreaElement>(null);
  // Mirrors for the document listeners, which outlive a render.
  const targetRef = useRef(target);
  targetRef.current = target;
  const textRef = useRef(text);
  textRef.current = text;
  const coarseRef = useRef(coarse);
  coarseRef.current = coarse;

  const pointerDown = useRef(false);
  const touch = useRef(false);
  // The last press landed on a control: whatever is selected was not selected by it.
  const suppress = useRef(false);
  // Closed with Escape: this exact selection stays closed.
  const dismissed = useRef<string | null>(null);
  const focusWanted = useRef(false);
  const timer = useRef<number | undefined>(undefined);
  const frame = useRef<number | undefined>(undefined);

  const close = useCallback(() => {
    unmarkQuote();
    setTarget(null);
    setText('');
  }, []);

  const insideBox = () => {
    const box = boxRef.current;
    return Boolean(box && box.contains(document.activeElement));
  };

  const evaluate = useCallback(() => {
    const root = rootRef.current;
    if (!root || pointerDown.current) return;
    // The selection now belongs to the comment field.
    if (insideBox()) return;
    const found = readSelection(root);
    if (!found) {
      dismissed.current = null;
      if (targetRef.current) close();
      return;
    }
    const key = keyOf(found);
    if (dismissed.current !== key) dismissed.current = null;
    if (suppress.current || dismissed.current === key) return;
    const current = targetRef.current;
    if (current && keyOf(current) === key) return;
    setText('');
    setTarget(found);
  }, [rootRef, close]);

  const schedule = useCallback(
    (delay: number) => {
      window.clearTimeout(timer.current);
      timer.current = window.setTimeout(evaluate, delay);
    },
    [evaluate],
  );

  // ---- Placement --------------------------------------------------------

  const position = useCallback(() => {
    const box = boxRef.current;
    const root = rootRef.current;
    const current = targetRef.current;
    if (!box || !root || !current) return;
    const anchor = endEdges(current.range);
    // Asked for from the keyboard, being typed in, or holding text: then it stays, wherever the selection went.
    const busy = focusWanted.current || insideBox() || textRef.current.length > 0;
    if (!anchor) {
      // The reply was redrawn under the selection. A comment being typed stays where it is.
      if (!busy) close();
      return;
    }
    const rootRect = root.getBoundingClientRect();
    const top = scrollRef.current?.getBoundingClientRect().top ?? rootRect.top;
    const bottom = footerRef.current?.getBoundingClientRect().top ?? rootRect.bottom;
    const bounds = { left: rootRect.left, right: rootRect.right, top: top + 4, bottom: bottom - 6 };
    if (isOutOfView(anchor, bounds) && !busy) {
      // Scrolled away with the selection. It comes back with it, as long as the selection lives.
      box.style.visibility = 'hidden';
      return;
    }
    const placed = placeBox(anchor, { width: box.offsetWidth, height: box.offsetHeight }, bounds, {
      // On touch the system menu sits above the selection, so the box keeps below it,
      // and far enough down to clear the knob of the selection handle.
      flip: !coarseRef.current,
      gap: coarseRef.current ? TOUCH_GAP : GAP,
    });
    box.style.left = `${Math.round(placed.left - rootRect.left)}px`;
    box.style.top = `${Math.round(placed.top - rootRect.top)}px`;
    box.dataset.placement = placed.placement;
    box.style.visibility = 'visible';
  }, [rootRef, scrollRef, footerRef, close]);

  const positionSoon = useCallback(() => {
    if (frame.current !== undefined) return;
    frame.current = requestAnimationFrame(() => {
      frame.current = undefined;
      position();
    });
  }, [position]);

  useLayoutEffect(() => {
    const field = fieldRef.current;
    if (field) {
      field.style.height = 'auto';
      field.style.height = `${Math.min(field.scrollHeight, FIELD_MAX_HEIGHT)}px`;
      field.style.overflowY = field.scrollHeight > FIELD_MAX_HEIGHT ? 'auto' : 'hidden';
    }
    position();
    if (target && focusWanted.current) {
      focusWanted.current = false;
      fieldRef.current?.focus({ preventScroll: true });
    }
    // The focus event is the usual trigger. A window in the background does not send it.
    if (target && insideBox()) markQuote(target.range);
  }, [target, text, position]);

  // ---- Watching the selection -------------------------------------------

  useEffect(() => {
    const onSelection = () => {
      // Dragging a selection handle on a phone: get out of the finger's way now, come back when it rests.
      const current = targetRef.current;
      if (touch.current && current && !insideBox()) {
        const selection = document.getSelection();
        const live = selection && selection.rangeCount > 0 ? selection.getRangeAt(0) : null;
        if (live && !live.collapsed && !sameRange(live, current.range)) close();
      }
      schedule(touch.current ? SETTLE_TOUCH_MS : SETTLE_MS);
    };

    const onPointerDown = (event: PointerEvent) => {
      pointerDown.current = true;
      touch.current = event.pointerType === 'touch';
      const box = boxRef.current;
      if (box && event.target instanceof Node && box.contains(event.target)) return;
      // A right click on the selection is for its menu (Copy), and leaves the box alone.
      if (event.pointerType === 'mouse' && event.button !== 0) return;
      suppress.current = isControl(event.target);
      // A press elsewhere closes the box. A new selection made by this press opens it again on release.
      if (targetRef.current) close();
    };
    const onPointerUp = () => {
      pointerDown.current = false;
      schedule(touch.current ? SETTLE_TOUCH_MS : 30);
    };
    const onWindowBlur = () => {
      pointerDown.current = false;
    };

    const onKeyDown = (event: KeyboardEvent) => {
      // A selection made from the keyboard is always deliberate.
      suppress.current = false;
      const current = targetRef.current;
      if (!current || insideBox()) return;
      if (event.key === 'Escape') {
        dismissed.current = keyOf(current);
        close();
        return;
      }
      if (event.key === 'Tab' && !event.shiftKey && !event.metaKey && !event.ctrlKey && !event.altKey) {
        // After a mouse selection focus rests on the page, or on a focusable block around
        // the text (a plan scrolls, so it takes focus). From there the box is the next stop.
        const active = document.activeElement;
        if (!active || active === document.body || active.contains(current.range.commonAncestorContainer)) {
          event.preventDefault();
          fieldRef.current?.focus({ preventScroll: true });
        }
      }
    };

    const root = rootRef.current;
    const viewport = window.visualViewport;
    document.addEventListener('selectionchange', onSelection);
    document.addEventListener('pointerdown', onPointerDown, true);
    document.addEventListener('pointerup', onPointerUp, true);
    document.addEventListener('pointercancel', onPointerUp, true);
    document.addEventListener('keydown', onKeyDown);
    window.addEventListener('blur', onWindowBlur);
    window.addEventListener('resize', positionSoon);
    viewport?.addEventListener('resize', positionSoon);
    // Capture, so the scroll of the transcript and of a plan inside it are both seen.
    root?.addEventListener('scroll', positionSoon, { capture: true, passive: true });
    return () => {
      document.removeEventListener('selectionchange', onSelection);
      document.removeEventListener('pointerdown', onPointerDown, true);
      document.removeEventListener('pointerup', onPointerUp, true);
      document.removeEventListener('pointercancel', onPointerUp, true);
      document.removeEventListener('keydown', onKeyDown);
      window.removeEventListener('blur', onWindowBlur);
      window.removeEventListener('resize', positionSoon);
      viewport?.removeEventListener('resize', positionSoon);
      root?.removeEventListener('scroll', positionSoon, { capture: true });
      window.clearTimeout(timer.current);
      if (frame.current !== undefined) cancelAnimationFrame(frame.current);
      frame.current = undefined;
      unmarkQuote();
    };
  }, [rootRef, schedule, positionSoon, close]);

  useHotkey(QUOTE_HOTKEY, (event) => {
    const root = rootRef.current;
    if (!root || insideBox()) return;
    const found = readSelection(root);
    const current = targetRef.current;
    if (!found && !current) return;
    event.preventDefault();
    dismissed.current = null;
    suppress.current = false;
    if (found && (!current || keyOf(current) !== keyOf(found))) {
      focusWanted.current = true;
      setText('');
      setTarget(found);
      return;
    }
    fieldRef.current?.focus({ preventScroll: true });
  });

  // ---- The box ----------------------------------------------------------

  const add = () => {
    const current = targetRef.current;
    if (!current) return;
    ui().addQuoteNote(sessionId, {
      id: newId('quote'),
      itemId: current.itemId,
      quote: current.quote,
      comment: textRef.current.trim(),
      createdAt: Date.now(),
    });
    document.getSelection()?.removeAllRanges();
    close();
  };

  if (!target) return null;
  const hasComment = text.trim().length > 0;
  return (
    <div
      ref={boxRef}
      className="chat-quote-box"
      role="group"
      aria-label="Comment on selection"
      style={{ visibility: 'hidden' }}
      onMouseDown={(event) => {
        // Only the field may take focus: a press on the rest must leave the selection alone.
        if (!(event.target instanceof HTMLTextAreaElement)) event.preventDefault();
      }}
    >
      <textarea
        ref={fieldRef}
        className="chat-quote-field"
        rows={1}
        value={text}
        placeholder="Comment on selection"
        aria-label="Comment on selection"
        title={`Comment on selection (${hotkeyLabel(QUOTE_HOTKEY)})`}
        enterKeyHint="done"
        onChange={(event) => setText(event.target.value)}
        onFocus={() => markQuote(target.range)}
        onKeyDown={(event) => {
          // Enter that confirms an IME candidate is not an add.
          if (event.nativeEvent.isComposing || event.keyCode === 229) return;
          if (event.key === 'Escape') {
            event.preventDefault();
            event.stopPropagation();
            close();
            return;
          }
          if (event.key === 'Enter' && !event.shiftKey) {
            event.preventDefault();
            add();
          }
        }}
      />
      {coarse ? null : <span className="chat-quote-hint">Enter to add</span>}
      <button
        type="button"
        className="chat-quote-add"
        aria-label={hasComment ? 'Add comment' : 'Add quote without a comment'}
        title={hasComment ? 'Add comment' : 'Add as a quote'}
        onClick={add}
      >
        <ArrowUp size={15} strokeWidth={2.4} />
      </button>
    </div>
  );
}
