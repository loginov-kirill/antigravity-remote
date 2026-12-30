/**
 * Long press as a small state machine, kept free of the DOM so it can be
 * tested. `useLongPress` feeds it pointer events and runs the effects.
 *
 * A press becomes long when the finger rests for `delayMs` without moving
 * more than `tolerancePx` and without the list scrolling. The click that the
 * browser sends when the finger lifts afterwards is swallowed, so a long
 * press never also opens the row.
 */

export interface LongPressConfig {
  /** How long the finger must rest before the press counts as long. */
  delayMs: number;
  /** Movement beyond this distance means the user is scrolling or dragging. */
  tolerancePx: number;
  /** How long after a long press ends a click still belongs to it. */
  suppressMs: number;
}

export const LONG_PRESS: LongPressConfig = { delayMs: 450, tolerancePx: 10, suppressMs: 700 };

export interface LongPressState {
  phase: 'idle' | 'pressing' | 'fired';
  /** Where the press started. */
  x: number;
  y: number;
  /** Clicks up to this time are the tail of a long press. */
  suppressUntil: number;
}

export const LONG_PRESS_IDLE: LongPressState = { phase: 'idle', x: 0, y: 0, suppressUntil: 0 };

export type LongPressEvent =
  /** `primary` is false for a second finger or a non-primary mouse button. */
  | { type: 'down'; x: number; y: number; primary?: boolean }
  | { type: 'move'; x: number; y: number }
  /** The delay timer ran out. */
  | { type: 'timer'; at: number }
  | { type: 'up'; at: number }
  /** The browser took the pointer away (it started scrolling) or the pointer left the row. */
  | { type: 'cancel'; at: number }
  | { type: 'scroll' }
  | { type: 'click'; at: number };

export type LongPressEffect = 'start-timer' | 'clear-timer' | 'fire' | 'suppress-click' | null;

export interface LongPressStep {
  state: LongPressState;
  effect: LongPressEffect;
}

const stay = (state: LongPressState): LongPressStep => ({ state, effect: null });

export function longPressStep(
  state: LongPressState,
  event: LongPressEvent,
  config: LongPressConfig = LONG_PRESS,
): LongPressStep {
  switch (event.type) {
    case 'down':
      if (event.primary === false) return stay(state);
      return { state: { phase: 'pressing', x: event.x, y: event.y, suppressUntil: 0 }, effect: 'start-timer' };

    case 'move': {
      if (state.phase !== 'pressing') return stay(state);
      const moved = Math.hypot(event.x - state.x, event.y - state.y);
      if (moved <= config.tolerancePx) return stay(state);
      return { state: { ...state, phase: 'idle' }, effect: 'clear-timer' };
    }

    case 'scroll':
      if (state.phase !== 'pressing') return stay(state);
      return { state: { ...state, phase: 'idle' }, effect: 'clear-timer' };

    case 'timer':
      if (state.phase !== 'pressing') return stay(state);
      // The window opens now in case the release is never reported, and is extended when it is.
      return { state: { ...state, phase: 'fired', suppressUntil: event.at + config.suppressMs }, effect: 'fire' };

    case 'up':
      if (state.phase === 'pressing') return { state: { ...state, phase: 'idle' }, effect: 'clear-timer' };
      if (state.phase === 'fired') {
        return { state: { ...state, phase: 'idle', suppressUntil: event.at + config.suppressMs }, effect: null };
      }
      return stay(state);

    case 'cancel':
      if (state.phase === 'pressing') return { state: { ...state, phase: 'idle' }, effect: 'clear-timer' };
      if (state.phase === 'fired') {
        return { state: { ...state, phase: 'idle', suppressUntil: event.at + config.suppressMs }, effect: null };
      }
      return stay(state);

    case 'click':
      // While the finger is still down after a long press, any click is part of it.
      if (state.phase === 'fired') return { state, effect: 'suppress-click' };
      if (event.at <= state.suppressUntil) return { state: { ...state, suppressUntil: 0 }, effect: 'suppress-click' };
      return stay(state);
  }
}
