import { useCallback, useEffect, useRef, useState, type RefObject } from 'react';
import { depthOf } from './lists.ts';

/** Screens stack in this order. Each one that opens adds one browser history entry. */
export const AUTOMATIONS_DEPTH = 1;
export const SESSION_DEPTH = 2;

function currentDepth(): number {
  return depthOf(window.history.state);
}

/**
 * Tie a screen to the browser's back button and back gesture. While the
 * screen is open there is a history entry for it, so going back closes the
 * screen instead of leaving the app. Returns the function that closes the
 * screen from inside (a back chevron), which goes through history as well so
 * the two never disagree.
 */
export function useBackEntry(depth: number, open: boolean, onBack: () => void): () => void {
  const onBackRef = useRef(onBack);
  onBackRef.current = onBack;
  // `history.back()` lands later. A second press in between must not step back twice and leave the app.
  const leaving = useRef(false);

  useEffect(() => {
    leaving.current = false;
    if (!open) return;
    // An entry at this depth can already exist: after a reload, or when one session replaces another.
    if (currentDepth() < depth) {
      const state = typeof window.history.state === 'object' && window.history.state !== null ? window.history.state : {};
      window.history.pushState({ ...state, podDepth: depth }, '');
    }
    const onPop = () => {
      leaving.current = false;
      if (currentDepth() < depth) onBackRef.current();
    };
    window.addEventListener('popstate', onPop);
    return () => window.removeEventListener('popstate', onPop);
  }, [open, depth]);

  return useCallback(() => {
    if (leaving.current) return;
    if (currentDepth() >= depth) {
      leaving.current = true;
      window.history.back();
    } else {
      onBackRef.current();
    }
  }, [depth]);
}

/** Step out of a screen's history entry after the screen closed by itself. */
export function dropBackEntry(depth: number): void {
  if (currentDepth() >= depth) window.history.back();
}

/** A boolean kept in localStorage, for layout state that belongs to this browser only. */
export function useStoredFlag(key: string, initial: boolean): [boolean, (next: boolean) => void] {
  const [value, setValue] = useState(() => {
    try {
      const raw = localStorage.getItem(key);
      return raw === null ? initial : raw === '1';
    } catch {
      return initial;
    }
  });
  const set = useCallback(
    (next: boolean) => {
      setValue(next);
      try {
        localStorage.setItem(key, next ? '1' : '0');
      } catch {
        // Private mode: the choice lasts until the page reloads.
      }
    },
    [key],
  );
  return [value, set];
}

/** A keyboard is assumed when this much of the page is covered. Browser toolbars are smaller. */
const KEYBOARD_MIN_HEIGHT = 120;

/**
 * Only a field being typed into can have raised a keyboard. A preview iframe counts: what holds
 * the focus inside it cannot be read, and nothing else in there raises the keys.
 */
function isTyping(node: Element | null): boolean {
  return node instanceof HTMLElement && node.matches('input, textarea, select, iframe, [contenteditable="true"]');
}

/**
 * Keep the phone shell on the part of the page the reader can actually see.
 *
 * Two things move it. An on-screen keyboard: iOS does not resize the page for
 * it, it slides the page up instead, which pushes the top bar off screen and
 * leaves the composer behind the keys. And the page height itself: in a home
 * screen app iOS reports a dvh that leaves the status bar strip out, so
 * `100dvh` ends short of the screen and the app sits above a band of empty
 * background. Measuring the visible area answers both, and the measurement is
 * repeated whenever focus or the viewport moves, so nothing stays stale after
 * the keyboard closes.
 */
export function useKeyboardViewport(ref: RefObject<HTMLElement | null>): void {
  useEffect(() => {
    const viewport = window.visualViewport;
    // On the root element, so the sheets and dialogs, which render outside the shell, can follow as well.
    const node = document.documentElement;
    if (!viewport || !ref.current) return;
    const clear = () => {
      node.removeAttribute('data-m-keyboard');
      node.style.removeProperty('--m-visible-height');
      node.style.removeProperty('--m-visible-top');
    };
    const apply = () => {
      // Pinch zoom shrinks the visible area too, and then its size says nothing about the page.
      if (Math.abs(viewport.scale - 1) >= 0.01) {
        clear();
        return;
      }
      node.style.setProperty('--m-visible-height', `${Math.round(viewport.height)}px`);
      node.style.setProperty('--m-visible-top', `${Math.round(viewport.offsetTop)}px`);
      const covered = node.clientHeight - viewport.height;
      // A toolbar sliding away covers less, and nothing is covered at all with no field in use.
      if (covered > KEYBOARD_MIN_HEIGHT && isTyping(document.activeElement)) node.setAttribute('data-m-keyboard', '');
      else node.removeAttribute('data-m-keyboard');
    };
    // The keyboard finishes opening or closing after the focus moves, so measure again once it has.
    let settle = 0;
    const applySoon = () => {
      apply();
      window.clearTimeout(settle);
      settle = window.setTimeout(apply, 350);
    };
    apply();
    viewport.addEventListener('resize', apply);
    viewport.addEventListener('scroll', apply);
    window.addEventListener('orientationchange', applySoon);
    document.addEventListener('focusin', applySoon);
    document.addEventListener('focusout', applySoon);
    return () => {
      window.clearTimeout(settle);
      viewport.removeEventListener('resize', apply);
      viewport.removeEventListener('scroll', apply);
      window.removeEventListener('orientationchange', applySoon);
      document.removeEventListener('focusin', applySoon);
      document.removeEventListener('focusout', applySoon);
      clear();
    };
  }, [ref]);
}
