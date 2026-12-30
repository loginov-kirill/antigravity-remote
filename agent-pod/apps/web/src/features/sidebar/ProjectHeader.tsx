import { memo, useState } from 'react';
import { ChevronRight, Columns3, Download, GitBranch, MoreHorizontal, Orbit, Plus, Settings, SquarePen } from 'lucide-react';
import type { Id } from '@pod/protocol';
import type { MenuEntry } from '../../components/Menu.tsx';
import { updateProject } from '../../lib/actions.ts';
import { useData } from '../../state/store.ts';
import { ui } from '../../state/ui.ts';
import { SidebarMenu, type MenuOpen } from './SidebarMenu.tsx';

export interface ProjectHeaderProps {
  projectId: Id;
  name: string;
  collapsed: boolean;
  /** Running and waiting sessions, shown as a small count while the project is collapsed. */
  liveCount: number;
  /** "See all (N)" or "See less". Null when nothing is or would be hidden. */
  seeAllLabel: string | null;
  /** What `showAll` becomes when the inline button is pressed. */
  seeAllNext: boolean;
}

/** The 25px line above a project's sessions. Props are primitives so it only renders when they change. */
export const ProjectHeader = memo(function ProjectHeader({
  projectId,
  name,
  collapsed,
  liveCount,
  seeAllLabel,
  seeAllNext,
}: ProjectHeaderProps) {
  const [menu, setMenu] = useState<MenuOpen<HTMLElement> | null>(null);
  const antigravityFound = useData((s) => Boolean(s.host?.antigravity?.found));

  const items: MenuEntry[] = [
    {
      label: 'New session',
      icon: <SquarePen />,
      onSelect: () => ui().openDialog({ kind: 'new-session', projectId }),
    },
    ...(antigravityFound
      ? [
          {
            label: 'New Antigravity session',
            icon: <Orbit />,
            onSelect: () => ui().openDialog({ kind: 'new-session', projectId, engine: 'antigravity' }),
          } satisfies MenuEntry,
        ]
      : []),
    {
      label: 'New worktree',
      icon: <GitBranch />,
      onSelect: () => ui().openDialog({ kind: 'new-workspace', projectId }),
    },
    {
      label: 'Compare runs',
      icon: <Columns3 />,
      hint: 'One prompt, several models',
      onSelect: () => ui().openDialog({ kind: 'compare', projectId }),
    },
    {
      label: 'Import Claude Code sessions',
      icon: <Download />,
      onSelect: () => ui().openDialog({ kind: 'import-sessions', projectId }),
    },
    { type: 'separator' },
    {
      label: 'Project settings',
      icon: <Settings />,
      onSelect: () => ui().openDialog({ kind: 'project-settings', projectId }),
    },
  ];

  return (
    <div className="sb-proj" data-open={menu ? '' : undefined}>
      <button
        type="button"
        className="sb-proj-toggle"
        aria-expanded={!collapsed}
        title={name}
        onClick={() => void updateProject(projectId, { collapsed: !collapsed })}
      >
        <ChevronRight size={12} className="sb-chev" />
        <span className="sb-proj-name truncate">{name}</span>
        {collapsed && liveCount > 0 ? (
          <span
            className="tint-pill sb-pill sb-pill-live"
            role="img"
            aria-label={liveCount === 1 ? '1 live session' : `${liveCount} live sessions`}
            title={liveCount === 1 ? '1 live session' : `${liveCount} live sessions`}
          >
            {liveCount}
          </span>
        ) : null}
      </button>
      <button
        type="button"
        className="sb-proj-act"
        title="New session"
        aria-label={`New session in ${name}`}
        onClick={() => ui().openDialog({ kind: 'new-session', projectId })}
      >
        <Plus size={14} />
      </button>
      <button
        type="button"
        className="sb-proj-act"
        title="Project actions"
        aria-label={`Actions for ${name}`}
        aria-haspopup="menu"
        aria-expanded={menu !== null}
        onClick={(event) => {
          const anchor = event.currentTarget;
          // A click with no pointer detail came from Enter or Space.
          const viaKeyboard = event.detail === 0;
          setMenu((open) => (open ? null : { anchor, viaKeyboard }));
        }}
      >
        <MoreHorizontal size={14} />
      </button>
      {seeAllLabel && !collapsed ? (
        <button
          type="button"
          className="sb-see-all"
          onClick={() => void updateProject(projectId, { showAll: seeAllNext })}
        >
          {seeAllLabel}
        </button>
      ) : null}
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
    </div>
  );
});
