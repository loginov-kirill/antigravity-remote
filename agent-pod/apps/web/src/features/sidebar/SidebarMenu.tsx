import { Menu, type MenuProps } from '../../components/Menu.tsx';
import { useMenuKeys } from './hooks.ts';

export interface SidebarMenuProps extends Omit<MenuProps, 'open'> {
  /** Opened from the keyboard: focus starts on the first item. */
  viaKeyboard?: boolean;
  /** Gets focus back when the menu closes without sending it anywhere else. */
  returnFocus?: HTMLElement | null;
}

/** The shared Menu plus arrow keys. Mount it only while it is open. */
export function SidebarMenu({ viaKeyboard = false, returnFocus = null, ...menu }: SidebarMenuProps) {
  useMenuKeys(viaKeyboard, returnFocus, menu.onClose);
  return <Menu open {...menu} />;
}

/** Where a menu opened and how, as kept in component state. */
export interface MenuOpen<A> {
  anchor: A;
  viaKeyboard: boolean;
}
