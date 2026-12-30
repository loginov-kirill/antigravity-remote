import { useState } from 'react';
import {
  BarChart3,
  CalendarClock,
  FolderPlus,
  Inbox,
  LayoutGrid,
  Orbit,
  PanelLeftClose,
  Plus,
  Search,
  Settings,
  Smartphone,
  SquarePen,
} from 'lucide-react';
import { ENGINE_FILTERS } from '@pod/protocol';
import { EngineMark } from '../../components/EngineMark.tsx';
import type { MenuEntry } from '../../components/Menu.tsx';
import { hotkeyLabel } from '../../lib/hooks.ts';
import { useData } from '../../state/store.ts';
import { ui, useUi } from '../../state/ui.ts';
import { SidebarMenu, type MenuOpen } from './SidebarMenu.tsx';
import { SortMenu } from './SortMenu.tsx';

const VIEW_NAMES = { automations: 'Automations', analytics: 'Analytics', inbox: 'Inbox' } as const;
const VIEW_ICONS = { automations: CalendarClock, analytics: BarChart3, inbox: Inbox } as const;

/** Host pill, the collapsed navigation, search, the collapse button and the "New session" row. */
export function SidebarTop() {
  const online = useData((s) => s.connection === 'online');
  const hostName = useData((s) => s.host?.name);
  const antigravityFound = useData((s) => Boolean(s.host?.antigravity?.found));
  const waiting = useData((s) => s.requests.length);
  const view = useUi((s) => s.view);
  const engineFilter = useUi((s) => s.engineFilter);
  const [menu, setMenu] = useState<MenuOpen<HTMLElement> | null>(null);

  const newSession = () => ui().openDialog({ kind: 'new-session' });

  const items: MenuEntry[] = [
    { label: 'New session', icon: <SquarePen />, hint: hotkeyLabel('mod+n'), onSelect: newSession },
    ...(antigravityFound
      ? [
          {
            label: 'New Antigravity session',
            icon: <Orbit />,
            onSelect: () => ui().openDialog({ kind: 'new-session', engine: 'antigravity' }),
          } satisfies MenuEntry,
        ]
      : []),
    { label: 'Add project', icon: <FolderPlus />, onSelect: () => ui().openDialog({ kind: 'add-project' }) },
    { type: 'separator' },
    {
      label: waiting ? `Inbox (${waiting})` : 'Inbox',
      icon: <Inbox />,
      hint: hotkeyLabel('mod+i'),
      checked: view === 'inbox',
      onSelect: () => ui().setView('inbox'),
    },
    {
      label: 'Automations',
      icon: <CalendarClock />,
      checked: view === 'automations',
      onSelect: () => ui().setView('automations'),
    },
    {
      label: 'Analytics',
      icon: <BarChart3 />,
      checked: view === 'analytics',
      onSelect: () => ui().setView('analytics'),
    },
    { type: 'separator' },
    { label: 'Pair a phone', icon: <Smartphone />, onSelect: () => ui().openDialog({ kind: 'pairing' }) },
    {
      label: 'Settings',
      icon: <Settings />,
      hint: hotkeyLabel('mod+,'),
      onSelect: () => ui().openDialog({ kind: 'settings' }),
    },
  ];

  const ViewIcon = view === 'session' ? BarChart3 : VIEW_ICONS[view];

  return (
    <>
      <div className="sb-top drag-region">
        <div className="sb-top-host">
          <button
            type="button"
            className="sb-host"
            title={online ? 'Connected. Pair another device' : 'Reconnecting'}
            onClick={() => ui().openDialog({ kind: 'pairing' })}
          >
            <span className="sb-host-dot" data-phase={online ? 'completed' : 'waiting'} />
            <span className="truncate">{hostName || 'This computer'}</span>
          </button>
        </div>
        <button
          type="button"
          className={`icon-btn${view === 'session' ? '' : ' active'}`}
          title="Menu"
          aria-label="Menu"
          aria-haspopup="menu"
          aria-expanded={menu !== null}
          onClick={(event) => {
            const anchor = event.currentTarget;
            // A click with no pointer detail came from Enter or Space.
            const viaKeyboard = event.detail === 0;
            setMenu((open) => (open ? null : { anchor, viaKeyboard }));
          }}
        >
          <LayoutGrid size={15} />
        </button>
        <button
          type="button"
          className="icon-btn"
          title={`Search (${hotkeyLabel('mod+k')})`}
          aria-label="Search"
          onClick={() => ui().openDialog({ kind: 'palette' })}
        >
          <Search size={15} />
        </button>
        <SortMenu />
        <button
          type="button"
          className="icon-btn"
          title={`Hide sidebar (${hotkeyLabel('mod+b')})`}
          aria-label="Hide sidebar"
          onClick={() => ui().toggleSidebar()}
        >
          <PanelLeftClose size={15} />
        </button>
      </div>

      <button type="button" className="sb-new" onClick={newSession}>
        <Plus size={14} />
        <span className="truncate">New session</span>
        <span className="sb-new-hint">{hotkeyLabel('mod+n')}</span>
      </button>

      {antigravityFound ? (
        <div className="sb-engines" role="group" aria-label="Filter by agent">
          {ENGINE_FILTERS.map((item) => (
            <button
              key={item.id}
              type="button"
              className={engineFilter === item.id ? 'sb-engine-btn active' : 'sb-engine-btn'}
              aria-pressed={engineFilter === item.id}
              onClick={() => ui().setEngineFilter(item.id)}
            >
              {item.id === 'all' ? null : <EngineMark engine={item.id} size={11} decorative />}
              <span>{item.label}</span>
            </button>
          ))}
        </div>
      ) : null}

      {waiting > 0 && view !== 'inbox' ? (
        <button type="button" className="sb-inbox" onClick={() => ui().setView('inbox')}>
          <Inbox size={13} />
          <span className="truncate">
            {waiting} {waiting === 1 ? 'request waits' : 'requests wait'} for you
          </span>
          <span className="sb-new-hint">{hotkeyLabel('mod+i')}</span>
        </button>
      ) : null}

      {view === 'session' ? null : (
        <div className="sb-view">
          <ViewIcon size={13} />
          <span className="truncate">{VIEW_NAMES[view]}</span>
          <button type="button" className="sb-see-all" onClick={() => ui().setView('session')}>
            Back to sessions
          </button>
        </div>
      )}

      {menu ? (
        <SidebarMenu
          anchor={menu.anchor}
          onClose={() => setMenu(null)}
          items={items}
          placement="bottom-start"
          viaKeyboard={menu.viaKeyboard}
          returnFocus={menu.anchor}
        />
      ) : null}
    </>
  );
}
