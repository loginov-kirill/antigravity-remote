import { useEffect, useMemo, useRef, useState } from 'react';
import type { KeyboardEvent as ReactKeyboardEvent, ReactNode } from 'react';
import { ChevronRight, FolderPlus, Plus, SlidersHorizontal } from 'lucide-react';
import { isLive, type Id, type Session } from '@pod/protocol';
import { newChat } from '../../lib/actions.ts';
import { useNow } from '../../lib/hooks.ts';
import { buildSidebarModel, seeAllToggle, type ProjectGroup } from '../../lib/sessions.ts';
import { useData } from '../../state/store.ts';
import { ui, useUi } from '../../state/ui.ts';
import { rowAfterMove, tabStopRow, visibleRowOrder, type RowMove } from './helpers.ts';
import { NowContext, setAutomationsExpanded, useStoredFlag } from './hooks.ts';
import { ProjectHeader } from './ProjectHeader.tsx';
import { SessionRow } from './SessionRow.tsx';

const PINNED_COLLAPSED_KEY = 'pod.sidebar.pinnedCollapsed';
const QUIET_EXPANDED_KEY = 'pod.sidebar.quietExpanded';
const ALL_CHATS_KEY = 'pod.sidebar.allChats';

const MOVES: Record<string, RowMove> = { ArrowDown: 'down', ArrowUp: 'up', Home: 'first', End: 'last' };

const rowSelector = (id: Id) => `[data-sb-row="${CSS.escape(id)}"]`;

function Section({
  label,
  open,
  onToggle,
  badge,
  children,
}: {
  label: string;
  open: boolean;
  onToggle(): void;
  badge?: ReactNode;
  children: ReactNode;
}) {
  return (
    <section className="sb-sec">
      <button type="button" className="sb-section" aria-expanded={open} onClick={onToggle}>
        <ChevronRight size={11} className="sb-chev" />
        <span className="truncate">{label}</span>
        {badge}
      </button>
      {open ? children : null}
    </section>
  );
}

function LiveCount({ count }: { count: number }) {
  const text = count === 1 ? '1 live session' : `${count} live sessions`;
  return (
    <span className="tint-pill sb-pill sb-pill-live" role="img" aria-label={text} title={text}>
      {count}
    </span>
  );
}

/** The scrolling part of the sidebar: pinned, projects, automations, archived. */
export function SessionList() {
  const projects = useData((s) => s.projects);
  const sessions = useData((s) => s.sessions);
  const settings = useData((s) => s.settings);
  const selectedSessionId = useUi((s) => s.selectedSessionId);
  const engineFilter = useUi((s) => s.engineFilter);
  // While Automations or Analytics fills the main area, no session is the one on screen.
  const sessionOnScreen = useUi((s) => s.view === 'session');
  const now = useNow();

  const [pinnedCollapsed, setPinnedCollapsed] = useStoredFlag(PINNED_COLLAPSED_KEY, false);
  const [showAllChats, setShowAllChats] = useStoredFlag(ALL_CHATS_KEY, false);
  const [quietExpanded, setQuietExpanded] = useStoredFlag(QUIET_EXPANDED_KEY, false);
  const [archivedExpanded, setArchivedExpanded] = useState(false);
  const automationsExpanded = settings.automationsExpanded;

  const listRef = useRef<HTMLElement>(null);

  const model = useMemo(
    () =>
      buildSidebarModel({
        projects: Object.values(projects),
        sessions: Object.values(sessions),
        settings,
        selectedSessionId,
        engineFilter,
        now,
        showAllChats,
      }),
    [projects, sessions, settings, selectedSessionId, engineFilter, now, showAllChats],
  );

  const order = useMemo(
    () => visibleRowOrder(model, { pinnedCollapsed, quietExpanded, automationsExpanded, archivedExpanded }),
    [model, pinnedCollapsed, quietExpanded, automationsExpanded, archivedExpanded],
  );
  const tabStop = tabStopRow(order, selectedSessionId);
  // A session opened from somewhere else (the palette, a notification, another
  // device's deep link) should not stay scrolled out of sight. Only this list
  // moves: scrollIntoView would also shift any clipped ancestor.
  useEffect(() => {
    const list = listRef.current;
    if (!list || !selectedSessionId) return;
    const row = list.querySelector<HTMLElement>(rowSelector(selectedSessionId))?.closest<HTMLElement>('.sb-row');
    if (!row) return;
    const frame = list.getBoundingClientRect();
    const box = row.getBoundingClientRect();
    if (box.top < frame.top) list.scrollTop -= frame.top - box.top + 6;
    else if (box.bottom > frame.bottom) list.scrollTop += box.bottom - frame.bottom + 6;
  }, [selectedSessionId]);

  const onKeyDown = (event: ReactKeyboardEvent<HTMLElement>) => {
    const move = MOVES[event.key];
    if (!move || event.altKey || event.ctrlKey || event.metaKey || event.shiftKey) return;
    // Only when a row itself has focus: not its rename field, not an open menu.
    const current = (event.target as HTMLElement).dataset.sbRow;
    if (!current) return;
    event.preventDefault();
    const next = rowAfterMove(order, current, move);
    if (next) listRef.current?.querySelector<HTMLElement>(rowSelector(next))?.focus();
  };

  const rows = (list: Session[]) =>
    list.map((session) => (
      <SessionRow
        key={session.id}
        id={session.id}
        selected={sessionOnScreen && session.id === selectedSessionId}
        tabStop={session.id === tabStop}
      />
    ));

  const groups = (list: ProjectGroup[]) =>
    list.map((entry) => {
      const { project } = entry;
      const toggle = seeAllToggle(entry);
      return (
        <div className="sb-group" key={project.id} role="group" aria-label={project.name}>
          <ProjectHeader
            projectId={project.id}
            name={project.name}
            collapsed={project.collapsed}
            liveCount={entry.liveCount}
            seeAllLabel={toggle?.label ?? null}
            seeAllNext={toggle?.showAll ?? false}
          />
          {project.collapsed ? null : entry.sessions.length ? (
            rows(entry.visible)
          ) : (
            <div className="sb-none">No sessions</div>
          )}
        </div>
      );
    });

  const chatsToggle = model.chats ? seeAllToggle(model.chats) : null;
  // The chats project is not a folder the user added, so it does not count here.
  const hasProjects = model.projects.length + model.quietProjects.length > 0;
  const pinnedLive = pinnedCollapsed ? model.pinned.filter((session) => isLive(session.phase)).length : 0;

  return (
    <nav className="sb-list" ref={listRef} aria-label="Sessions" onKeyDown={onKeyDown}>
      <NowContext.Provider value={now}>
        {model.pinned.length ? (
          <Section
            label="Pinned"
            open={!pinnedCollapsed}
            onToggle={() => setPinnedCollapsed(!pinnedCollapsed)}
            badge={pinnedLive > 0 ? <LiveCount count={pinnedLive} /> : null}
          >
            {rows(model.pinned)}
          </Section>
        ) : null}

        {hasProjects ? (
          groups(model.projects)
        ) : (
          <div className="empty-state sb-empty">
            <FolderPlus />
            <div>No projects yet. Add a folder or a git repository to run sessions in it.</div>
            <button type="button" className="btn sm" onClick={() => ui().openDialog({ kind: 'add-project' })}>
              Add project
            </button>
          </div>
        )}

        {model.quietProjects.length ? (
          <Section
            label={`Quiet projects (${model.quietProjects.length})`}
            open={quietExpanded}
            onToggle={() => setQuietExpanded(!quietExpanded)}
          >
            {groups(model.quietProjects)}
          </Section>
        ) : null}

        {model.automations.length ? (
          <Section
            label={`Automations (${model.automationSessionCount})`}
            open={automationsExpanded}
            onToggle={() => void setAutomationsExpanded(!automationsExpanded)}
            badge={
              model.automationActiveCount > 0 ? (
                <span className="sb-active-pill">{model.automationActiveCount} active</span>
              ) : null
            }
          >
            {groups(model.automations)}
            <button type="button" className="sb-link-row" onClick={() => ui().setView('automations')}>
              <SlidersHorizontal size={12} />
              Manage automations
            </button>
          </Section>
        ) : null}

        <section className="sb-sec">
          <div className="sb-section sb-chats-head">
            <span className="truncate">Chats</span>
            <button type="button" className="sb-proj-act" title="New chat" aria-label="New chat" onClick={() => void newChat()}>
              <Plus size={14} />
            </button>
            {chatsToggle ? (
              <button type="button" className="sb-see-all" onClick={() => setShowAllChats(chatsToggle.showAll)}>
                {chatsToggle.label}
              </button>
            ) : null}
          </div>
          {model.chats?.sessions.length ? rows(model.chats.visible) : <div className="sb-none">No chats yet</div>}
        </section>

        {model.archived.length ? (
          <Section
            label={`Archived (${model.archived.length})`}
            open={archivedExpanded}
            onToggle={() => setArchivedExpanded(!archivedExpanded)}
          >
            {rows(model.archived)}
          </Section>
        ) : null}
      </NowContext.Provider>
    </nav>
  );
}
