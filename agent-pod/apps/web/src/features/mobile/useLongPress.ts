import { useEffect, useRef, type KeyboardEvent, type MouseEvent, type PointerEvent } from 'react';
import { LONG_PRESS, LONG_PRESS_IDLE, longPressStep, type LongPressEffect, type LongPressEvent } from './longPress.ts';

export interface LongPressHandlers {
  ref(node: HTMLElement | null): void;
  onPointerDown(event: PointerEvent): void;
  onPointerMove(event: PointerEvent): void;
  onPointerUp(event: PointerEvent): void;
  onPointerCancel(event: PointerEvent): void;
  onPointerLeave(event: PointerEvent): void;
  onClick(event: MouseEvent): void;
  onContextMenu(event: MouseEvent): void;
  onKeyDown(event: KeyboardEvent): void;
}

interface Callbacks {
  onTap(): void;
  onLongPress(): void;
}

interface Controller {
  handlers: LongPressHandlers;
  dispose(): void;
}

/** Wires the state machine to one element: timers, the scroll listener and the DOM events. */
function createController(callbacks: () => Callbacks): Controller {
  let state = LONG_PRESS_IDLE;
  let timer: number | undefined;
  let node: HTMLElement | null = null;

  const onScroll = () => {
    dispatch({ type: 'scroll' });
  };
  // Scroll events do not bubble, so the capture phase is the only place to hear the list move.
  const watchScroll = (on: boolean) => {
    if (on) window.addEventListener('scroll', onScroll, true);
    else window.removeEventListener('scroll', onScroll, true);
  };

  function dispatch(event: LongPressEvent): LongPressEffect {
    const step = longPressStep(state, event);
    state = step.state;
    if (step.effect === 'start-timer') {
      window.clearTimeout(timer);
      timer = window.setTimeout(() => dispatch({ type: 'timer', at: Date.now() }), LONG_PRESS.delayMs);
      watchScroll(true);
    } else if (step.effect === 'clear-timer') {
      window.clearTimeout(timer);
      watchScroll(false);
    } else if (step.effect === 'fire') {
      watchScroll(false);
      callbacks().onLongPress();
    }
    return step.effect;
  }

  // Without this the browser may follow a long touch with a click on whatever is under
  // the finger by then, which is the action sheet that just opened.
  const onTouchEnd = (event: TouchEvent) => {
    if ((state.phase === 'fired' || Date.now() <= state.suppressUntil) && event.cancelable) event.preventDefault();
  };

  const handlers: LongPressHandlers = {
    ref(next) {
      node?.removeEventListener('touchend', onTouchEnd);
      node = next;
      // React attaches touch listeners as passive, and a passive listener cannot cancel the click.
      next?.addEventListener('touchend', onTouchEnd, { passive: false });
    },
    onPointerDown(event) {
      dispatch({ type: 'down', x: event.clientX, y: event.clientY, primary: event.isPrimary && event.button === 0 });
    },
    onPointerMove(event) {
      if (state.phase === 'pressing') dispatch({ type: 'move', x: event.clientX, y: event.clientY });
    },
    onPointerUp() {
      dispatch({ type: 'up', at: Date.now() });
    },
    onPointerCancel() {
      dispatch({ type: 'cancel', at: Date.now() });
    },
    onPointerLeave() {
      dispatch({ type: 'cancel', at: Date.now() });
    },
    onClick(event) {
      if (dispatch({ type: 'click', at: Date.now() }) === 'suppress-click') {
        event.preventDefault();
        event.stopPropagation();
        return;
      }
      callbacks().onTap();
    },
    onContextMenu(event) {
      // Android reports a long touch this way, a mouse its right button. Never show the browser menu.
      event.preventDefault();
      if (state.phase === 'pressing') dispatch({ type: 'timer', at: Date.now() });
      else if (state.phase === 'idle' && Date.now() > state.suppressUntil) callbacks().onLongPress();
    },
    onKeyDown(event) {
      if (event.key === 'ContextMenu' || (event.key === 'F10' && event.shiftKey)) {
        event.preventDefault();
        callbacks().onLongPress();
      }
    },
  };

  return {
    handlers,
    dispose() {
      window.clearTimeout(timer);
      watchScroll(false);
      state = LONG_PRESS_IDLE;
    },
  };
}

/**
 * Tap and long press for one element. A long press, a right click and the
 * context-menu key all call `onLongPress`; a plain tap calls `onTap`.
 * Spread the result on a button. The handlers keep their identity for the
 * life of the component.
 */
export function useLongPress(onTap: () => void, onLongPress: () => void): LongPressHandlers {
  const callbacks = useRef<Callbacks>({ onTap, onLongPress });
  callbacks.current = { onTap, onLongPress };
  const controller = useRef<Controller | null>(null);
  controller.current ??= createController(() => callbacks.current);

  useEffect(() => {
    const current = controller.current;
    return () => current?.dispose();
  }, []);

  return controller.current.handlers;
}
