import { useEffect, useRef, type KeyboardEvent, type ReactNode } from 'react';
import { Check } from 'lucide-react';
import { Popover, type Placement } from './Popover.tsx';

export type MenuEntry =
  | {
      type?: 'item';
      label: string;
      icon?: ReactNode;
      hint?: string;
      danger?: boolean;
      disabled?: boolean;
      /** One choice out of a group: the item carries a check mark while it is the current one. */
      checked?: boolean;
      /** Keep the menu open after this item runs, e.g. for a "press again to confirm" step. */
      keepOpen?: boolean;
      onSelect(): void;
    }
  | { type: 'separator' }
  | { type: 'label'; label: string };

/** Every item the arrow keys walk: the plain ones and the radio choices, enabled only. */
export const MENU_ITEM_SELECTOR = '[role="menuitem"]:not(:disabled), [role="menuitemradio"]:not(:disabled)';

export interface MenuProps {
  anchor: HTMLElement | { x: number; y: number } | null;
  open: boolean;
  onClose(): void;
  items: MenuEntry[];
  placement?: Placement;
  minWidth?: number;
}

/**
 * A popover with a plain list of actions. Also used for context menus (pass
 * a point as the anchor). Arrow keys, Home and End move between items, Tab
 * closes, and focus returns to whatever had it before the menu opened.
 */
export function Menu({ anchor, open, onClose, items, placement = 'bottom-start', minWidth = 204 }: MenuProps) {
  const listRef = useRef<HTMLDivElement>(null);

  useEffect(() => {
    if (!open) return;
    const previous = document.activeElement as HTMLElement | null;
    // The popover positions itself in a layout effect; focus once it is on screen.
    const frame = requestAnimationFrame(() => {
      listRef.current?.querySelector<HTMLElement>(MENU_ITEM_SELECTOR)?.focus({ preventScroll: true });
    });
    return () => {
      cancelAnimationFrame(frame);
      if (previous?.isConnected) previous.focus({ preventScroll: true });
    };
  }, [open]);

  const onKeyDown = (event: KeyboardEvent<HTMLDivElement>) => {
    const nodes = [...(listRef.current?.querySelectorAll<HTMLElement>(MENU_ITEM_SELECTOR) ?? [])];
    if (!nodes.length) return;
    const at = nodes.indexOf(document.activeElement as HTMLElement);
    let next: number | null = null;
    if (event.key === 'ArrowDown') next = at < 0 ? 0 : (at + 1) % nodes.length;
    else if (event.key === 'ArrowUp') next = at < 0 ? nodes.length - 1 : (at - 1 + nodes.length) % nodes.length;
    else if (event.key === 'Home') next = 0;
    else if (event.key === 'End') next = nodes.length - 1;
    else if (event.key === 'Tab') {
      event.preventDefault();
      onClose();
      return;
    }
    if (next === null) return;
    event.preventDefault();
    nodes[next]?.focus({ preventScroll: true });
  };

  return (
    <Popover anchor={anchor} open={open} onClose={onClose} placement={placement}>
      <div ref={listRef} role="menu" style={{ minWidth }} onKeyDown={onKeyDown}>
        {items.map((entry, index) => {
          if (entry.type === 'separator') return <div key={index} className="menu-sep" role="separator" />;
          if (entry.type === 'label') {
            return (
              <div key={index} className="menu-label">
                {entry.label}
              </div>
            );
          }
          // An item that belongs to a group of choices says so, and shows which one is on.
          const choice = entry.checked !== undefined;
          return (
            <button
              key={index}
              type="button"
              role={choice ? 'menuitemradio' : 'menuitem'}
              aria-checked={choice ? entry.checked : undefined}
              className={`menu-item${entry.danger ? ' danger' : ''}${entry.checked ? ' selected' : ''}`}
              disabled={entry.disabled}
              style={entry.disabled ? { opacity: 0.45, pointerEvents: 'none' } : undefined}
              onClick={() => {
                if (!entry.keepOpen) onClose();
                entry.onSelect();
              }}
            >
              {entry.icon}
              <span className="truncate">{entry.label}</span>
              {entry.hint ? <span className="menu-hint">{entry.hint}</span> : null}
              {entry.checked ? <Check className="menu-check" /> : null}
            </button>
          );
        })}
      </div>
    </Popover>
  );
}
