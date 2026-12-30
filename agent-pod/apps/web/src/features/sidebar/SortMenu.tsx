import { useState, type ReactNode } from 'react';
import { Activity, ArrowDownAZ, ArrowDownUp, CalendarPlus, History, Zap } from 'lucide-react';
import { PROJECT_SORTS, SESSION_SORTS, type ProjectSort, type SessionSort } from '@pod/protocol';
import type { MenuEntry } from '../../components/Menu.tsx';
import { useData } from '../../state/store.ts';
import { setSidebarSetting } from './hooks.ts';
import { SidebarMenu, type MenuOpen } from './SidebarMenu.tsx';

/** An icon per option, so the current choice reads at a glance in the menu. */
const SESSION_ICONS: Record<SessionSort, ReactNode> = {
  recent: <History />,
  created: <CalendarPlus />,
  name: <ArrowDownAZ />,
  status: <Activity />,
};

const PROJECT_ICONS: Record<ProjectSort, ReactNode> = {
  name: <ArrowDownAZ />,
  recent: <History />,
  active: <Zap />,
};

/** The sort control of the sidebar toolbar: session order, then project order. */
export function SortMenu() {
  const sessionSort = useData((s) => s.settings.sidebarSessionSort);
  const projectSort = useData((s) => s.settings.sidebarProjectSort);
  const [menu, setMenu] = useState<MenuOpen<HTMLElement> | null>(null);

  const items: MenuEntry[] = [
    { type: 'label', label: 'Sort sessions' },
    ...SESSION_SORTS.map(
      (option): MenuEntry => ({
        label: option.label,
        icon: SESSION_ICONS[option.id],
        checked: option.id === sessionSort,
        onSelect: () => void setSidebarSetting('sidebarSessionSort', option.id),
      }),
    ),
    { type: 'separator' },
    { type: 'label', label: 'Sort projects' },
    ...PROJECT_SORTS.map(
      (option): MenuEntry => ({
        label: option.label,
        icon: PROJECT_ICONS[option.id],
        checked: option.id === projectSort,
        onSelect: () => void setSidebarSetting('sidebarProjectSort', option.id),
      }),
    ),
  ];

  return (
    <>
      <button
        type="button"
        className="icon-btn"
        title="Sort the list"
        aria-label="Sort the list"
        aria-haspopup="menu"
        aria-expanded={menu !== null}
        onClick={(event) => {
          const anchor = event.currentTarget;
          // A click with no pointer detail came from Enter or Space.
          const viaKeyboard = event.detail === 0;
          setMenu((open) => (open ? null : { anchor, viaKeyboard }));
        }}
      >
        <ArrowDownUp size={15} />
      </button>
      {menu ? (
        <SidebarMenu
          anchor={menu.anchor}
          onClose={() => setMenu(null)}
          items={items}
          placement="bottom-end"
          viaKeyboard={menu.viaKeyboard}
          returnFocus={menu.anchor}
        />
      ) : null}
    </>
  );
}
