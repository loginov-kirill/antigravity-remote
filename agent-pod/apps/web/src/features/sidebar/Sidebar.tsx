import { Resizer } from '../../components/Resizer.tsx';
import { ui, useUi } from '../../state/ui.ts';
import { SessionList } from './SessionList.tsx';
import { SidebarDock } from './SidebarDock.tsx';
import { SidebarTop } from './SidebarTop.tsx';
import './sidebar.css';

const DEFAULT_WIDTH = 272;

/** The desktop sidebar: host and navigation on top, the session list, a status dock below. */
export function Sidebar() {
  const collapsed = useUi((s) => s.sidebarCollapsed);
  const width = useUi((s) => s.sidebarWidth);

  // Collapsed means gone: the workbench shows its own button to bring the sidebar back.
  if (collapsed) return null;

  return (
    <aside className="sb" style={{ width }} aria-label="Sidebar">
      <SidebarTop />
      <SessionList />
      <SidebarDock />
      <Resizer
        edge="right"
        width={width}
        onResize={(next) => ui().setSidebarWidth(next)}
        onDoubleClick={() => ui().setSidebarWidth(DEFAULT_WIDTH)}
      />
    </aside>
  );
}
