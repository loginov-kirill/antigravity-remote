import { describe, expect, it } from 'vitest';
import {
  LONG_PRESS,
  LONG_PRESS_IDLE,
  longPressStep,
  type LongPressEffect,
  type LongPressEvent,
  type LongPressState,
} from './longPress.ts';

/** Feed a sequence of events and collect the effects that were asked for. */
function run(events: LongPressEvent[], start: LongPressState = LONG_PRESS_IDLE) {
  let state = start;
  const effects: LongPressEffect[] = [];
  for (const event of events) {
    const step = longPressStep(state, event);
    state = step.state;
    effects.push(step.effect);
  }
  return { state, effects };
}

const down: LongPressEvent = { type: 'down', x: 100, y: 200 };

describe('longPressStep', () => {
  it('treats a quick press and release as a plain tap', () => {
    const { state, effects } = run([down, { type: 'up', at: 120 }, { type: 'click', at: 121 }]);
    expect(effects).toEqual(['start-timer', 'clear-timer', null]);
    expect(state.phase).toBe('idle');
  });

  it('fires once the timer runs out and swallows the click that follows', () => {
    const { state, effects } = run([
      down,
      { type: 'timer', at: 450 },
      { type: 'up', at: 900 },
      { type: 'click', at: 905 },
    ]);
    expect(effects).toEqual(['start-timer', 'fire', null, 'suppress-click']);
    expect(state.phase).toBe('idle');
  });

  it('swallows only one click', () => {
    const { effects } = run([
      down,
      { type: 'timer', at: 450 },
      { type: 'up', at: 900 },
      { type: 'click', at: 905 },
      { type: 'click', at: 910 },
    ]);
    expect(effects.slice(-2)).toEqual(['suppress-click', null]);
  });

  it('lets a later, unrelated click through when no click followed the long press', () => {
    const { effects } = run([
      down,
      { type: 'timer', at: 450 },
      { type: 'up', at: 900 },
      { type: 'click', at: 900 + LONG_PRESS.suppressMs + 1 },
    ]);
    expect(effects.at(-1)).toBeNull();
  });

  it('keeps swallowing clicks while the finger is still down', () => {
    const { effects, state } = run([down, { type: 'timer', at: 450 }, { type: 'click', at: 5000 }]);
    expect(effects.at(-1)).toBe('suppress-click');
    expect(state.phase).toBe('fired');
  });

  it('ignores small jitter under the finger', () => {
    const { state, effects } = run([down, { type: 'move', x: 104, y: 206 }, { type: 'timer', at: 450 }]);
    expect(effects).toEqual(['start-timer', null, 'fire']);
    expect(state.phase).toBe('fired');
  });

  it('cancels when the finger moves past the tolerance', () => {
    const { state, effects } = run([down, { type: 'move', x: 100, y: 215 }, { type: 'timer', at: 450 }]);
    expect(effects).toEqual(['start-timer', 'clear-timer', null]);
    expect(state.phase).toBe('idle');
  });

  it('measures movement as a distance, not per axis', () => {
    // 8 across and 8 down is more than 10 away.
    const { effects } = run([down, { type: 'move', x: 108, y: 208 }]);
    expect(effects.at(-1)).toBe('clear-timer');
  });

  it('cancels when the list scrolls or the browser takes the pointer', () => {
    expect(run([down, { type: 'scroll' }]).effects).toEqual(['start-timer', 'clear-timer']);
    expect(run([down, { type: 'cancel', at: 80 }]).effects).toEqual(['start-timer', 'clear-timer']);
  });

  it('does not swallow the click of a press that was cancelled', () => {
    const { effects } = run([down, { type: 'scroll' }, { type: 'up', at: 300 }, { type: 'click', at: 301 }]);
    expect(effects.slice(-2)).toEqual([null, null]);
  });

  it('opens the suppress window even when the release is reported as a cancel', () => {
    const { effects } = run([down, { type: 'timer', at: 450 }, { type: 'cancel', at: 800 }, { type: 'click', at: 805 }]);
    expect(effects.at(-1)).toBe('suppress-click');
  });

  it('ignores a second finger or another mouse button', () => {
    const { state, effects } = run([{ type: 'down', x: 1, y: 1, primary: false }]);
    expect(effects).toEqual([null]);
    expect(state).toBe(LONG_PRESS_IDLE);
  });

  it('ignores stray events when nothing is pressed', () => {
    const { state, effects } = run([
      { type: 'move', x: 5, y: 5 },
      { type: 'scroll' },
      { type: 'timer', at: 10 },
      { type: 'up', at: 20 },
      { type: 'cancel', at: 30 },
      { type: 'click', at: 40 },
    ]);
    expect(effects.every((effect) => effect === null)).toBe(true);
    expect(state).toBe(LONG_PRESS_IDLE);
  });

  it('starts over cleanly on a new press', () => {
    const { state, effects } = run([down, { type: 'timer', at: 450 }, { type: 'up', at: 500 }, { ...down, x: 10, y: 10 }]);
    expect(effects.at(-1)).toBe('start-timer');
    expect(state).toEqual({ phase: 'pressing', x: 10, y: 10, suppressUntil: 0 });
  });

  it('honors a custom configuration', () => {
    const config = { delayMs: 300, tolerancePx: 2, suppressMs: 100 };
    const pressed = longPressStep(LONG_PRESS_IDLE, down, config).state;
    expect(longPressStep(pressed, { type: 'move', x: 103, y: 200 }, config).effect).toBe('clear-timer');
    const fired = longPressStep(pressed, { type: 'timer', at: 300 }, config).state;
    expect(fired.suppressUntil).toBe(400);
  });
});
