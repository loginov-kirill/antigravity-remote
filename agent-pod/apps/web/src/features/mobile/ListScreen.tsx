import { memo, useMemo } from 'react';
import { ChevronDown, Search, SquarePen } from 'lucide-react';
import { ENGINE_FILTERS, PRODUCT_NAME, type Id } from '@pod/protocol';
import { AnalyticsScreen } from '../analytics/AnalyticsScreen.tsx';
import { EngineMark } from '../../components/EngineMark.tsx';
import { matchesEngine } from '../../lib/sessions.ts';
import { useData } from '../../state/store.ts';
import { ui, useUi, type MobileTab } from '../../state/ui.ts';
import { ActiveTab } from './ActiveTab.tsx';
import { tabCounts } from './lists.ts';
import { ProjectsTab } from './ProjectsTab.tsx';

export interface ListScreenProps {
  onOpen(id: Id): void;
  onMenu(id: Id): void;
  onHost(): void;
  onManageAutomations(): void;
}

const TABS: readonly { id: MobileTab; label: string }[] = [
  { id: 'active', label: 'Active' },
  { id: 'projects', label: 'Projects' },
  { id: 'analytics', label: 'Analytics' },
];

/** The phone's home: the host pill, the three-way switch and the list under it. */
export const ListScreen = memo(function ListScreen({ onOpen, onMenu, onHost, onManageAutomations }: ListScreenProps) {
  const tab = useUi((s) => s.mobileTab);
  const engineFilter = useUi((s) => s.engineFilter);
  const hostName = useData((s) => s.host?.name ?? PRODUCT_NAME);
  const online = useData((s) => s.connection === 'online');
  const antigravityFound = useData((s) => Boolean(s.host?.antigravity?.found));
  const sessions = useData((s) => s.sessions);
  const counts = useMemo(
    () => tabCounts(Object.values(sessions).filter((s) => matchesEngine(s, engineFilter))),
    [sessions, engineFilter],
  );

  return (
    <>
      <header className="m-head">
        <button type="button" className="m-host" aria-haspopup="dialog" onClick={onHost}>
          <span className={`m-host-dot${online ? ' m-host-dot-on' : ''}`} role="img" aria-label={online ? 'Online' : 'Offline'} />
          <span className="m-host-name truncate">{hostName}</span>
          <ChevronDown size={14} aria-hidden="true" />
        </button>
        <div className="m-head-actions">
          <button type="button" className="icon-btn m-head-btn" aria-label="Search" onClick={() => ui().openDialog({ kind: 'palette' })}>
            <Search size={18} />
          </button>
          <button
            type="button"
            className="icon-btn m-head-btn"
            aria-label="New session"
            onClick={() => ui().openDialog({ kind: 'new-session' })}
          >
            <SquarePen size={18} />
          </button>
        </div>
      </header>

      <div className="m-switch">
        <div className="segmented m-seg" role="tablist" aria-label="Lists">
          {TABS.map((item) => (
            <button
              key={item.id}
              type="button"
              role="tab"
              id={`m-tab-${item.id}`}
              aria-selected={tab === item.id}
              aria-controls="m-tabpanel"
              className={tab === item.id ? 'active' : undefined}
              onClick={() => ui().setMobileTab(item.id)}
            >
              {item.label}
              {item.id === 'active' && counts.active > 0 ? (
                <span
                  className="tint-pill m-seg-count"
                  data-phase={counts.attention > 0 ? 'waiting' : 'running'}
                  aria-label={`${counts.active} active`}
                >
                  {counts.active}
                </span>
              ) : null}
              {item.id === 'active' && counts.unread > 0 ? (
                <span className="tint-pill m-seg-count" data-phase="completed" aria-label={`${counts.unread} unread`}>
                  {counts.unread}
                </span>
              ) : null}
            </button>
          ))}
        </div>
      </div>

      {antigravityFound && tab !== 'analytics' ? (
        <div className="m-engines" role="group" aria-label="Filter by agent">
          {ENGINE_FILTERS.map((item) => (
            <button
              key={item.id}
              type="button"
              className={engineFilter === item.id ? 'm-engine-pill active' : 'm-engine-pill'}
              aria-pressed={engineFilter === item.id}
              onClick={() => ui().setEngineFilter(item.id)}
            >
              {item.id === 'all' ? null : <EngineMark engine={item.id} decorative />}
              {item.label}
            </button>
          ))}
        </div>
      ) : null}

      {tab === 'analytics' ? (
        <div className="m-fill" id="m-tabpanel" role="tabpanel" aria-labelledby="m-tab-analytics">
          <AnalyticsScreen variant="phone" />
        </div>
      ) : (
        // Keyed, so each list starts at its own top instead of inheriting the other one's scroll offset.
        <div key={tab} className="m-scroll" id="m-tabpanel" role="tabpanel" aria-labelledby={`m-tab-${tab}`}>
          {tab === 'active' ? (
            <ActiveTab onOpen={onOpen} onMenu={onMenu} />
          ) : (
            <ProjectsTab onOpen={onOpen} onMenu={onMenu} onManageAutomations={onManageAutomations} />
          )}
        </div>
      )}
    </>
  );
});
