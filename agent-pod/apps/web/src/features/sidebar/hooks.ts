import { createContext, useCallback, useLayoutEffect, useRef, useState } from 'react';
import type { Settings } from '@pod/protocol';
import { MENU_ITEM_SELECTOR } from '../../components/Menu.tsx';
import { api } from '../../lib/api.ts';
import { guard } from '../../lib/actions.ts';
import { data, useData } from '../../state/store.ts';

/**
 * One clock for the whole list. Only the small time label of a row reads it,
 * so a tick repaints those labels and nothing else.
 */
export const NowContext = createContext(0);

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

/**
 * Write one sidebar setting. The store changes first so the control answers at
 * once, and a refusal puts the old value back. These settings follow the user
 * to every device, which is why they live on the daemon and not in this browser.
 */
export async function setSidebarSetting<K extends keyof Settings>(key: K, value: Settings[K]): Promise<void> {
  const before = data().settings[key];
  if (before === value) return;
  useData.setState((s) => ({ settings: { ...s.settings, [key]: value } }));
  const result = await guard(api.settings.update({ [key]: value } as Partial<Settings>));
  // On success the daemon broadcasts the new settings, so only a failure needs handling here.
  if (!result) useData.setState((s) => ({ settings: { ...s.settings, [key]: before } }));
}

/** Open or close the "Automations" section. */
export function setAutomationsExpanded(expanded: boolean): Promise<void> {
  return setSidebarSetting('automationsExpanded', expanded);
}

/** The items of whichever menu is open. It is rendered at the end of <body>, not inside the sidebar. */
function menuItems(): HTMLElement[] {
  const menu = document.querySelector('.popover [role="menu"]');
  return menu ? [...menu.querySelectorAll<HTMLElement>(MENU_ITEM_SELECTOR)] : [];
}

/**
 * Keyboard support for a menu while it is mounted. The shared Menu renders
 * plain buttons at the end of <body>, far from the control that opened it in
 * tab order, so this moves focus in, walks the items with the arrow keys,
 * closes on Tab and hands focus back to the opener when the menu goes away.
 */
export function useMenuKeys(focusFirst: boolean, returnFocus: HTMLElement | null, onClose: () => void): void {
  const onCloseRef = useRef(onClose);
  onCloseRef.current = onClose;

  // A layout effect, so the keys are caught from the very first frame of the menu.
  useLayoutEffect(() => {
    // The popover is still hidden while it measures itself: focus it one frame later.
    const frame = focusFirst ? requestAnimationFrame(() => menuItems()[0]?.focus()) : 0;
    const onKey = (event: KeyboardEvent) => {
      const { key } = event;
      if (key === 'Tab') {
        event.preventDefault();
        onCloseRef.current();
        return;
      }
      if (key !== 'ArrowDown' && key !== 'ArrowUp' && key !== 'Home' && key !== 'End') return;
      // The arrows belong to the menu now, not to the list underneath.
      event.preventDefault();
      event.stopPropagation();
      const list = menuItems();
      const at = list.indexOf(document.activeElement as HTMLElement);
      let next = 0;
      if (key === 'End') next = list.length - 1;
      else if (key === 'ArrowDown') next = at === -1 ? 0 : (at + 1) % list.length;
      else if (key === 'ArrowUp') next = at <= 0 ? list.length - 1 : at - 1;
      list[next]?.focus();
    };
    document.addEventListener('keydown', onKey, true);
    return () => {
      cancelAnimationFrame(frame);
      document.removeEventListener('keydown', onKey, true);
      // Focus sits on an item that is about to disappear, or is already lost. Whatever
      // takes focus on purpose afterwards (a rename field, a dialog) still wins.
      const active = document.activeElement;
      const lost = !active || active === document.body || active.closest('.popover [role="menu"]') !== null;
      if (lost && returnFocus?.isConnected) returnFocus.focus({ preventScroll: true });
    };
  }, [focusFirst, returnFocus]);
}
