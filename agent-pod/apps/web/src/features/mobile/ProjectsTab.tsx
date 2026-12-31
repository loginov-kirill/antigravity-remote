import { memo, useMemo, useState, type ReactNode } from 'react';
import { Archive, ChevronRight, Folder, FolderPlus, MessageSquare, Pin, Plus, SlidersHorizontal, Zap } from 'lucide-react';
import type { Id, Session } from '@pod/protocol';
import { guard, newChat, updateProject } from '../../lib/actions.ts';
import { api } from '../../lib/api.ts';
import { useNow } from '../../lib/hooks.ts';
import { buildSidebarModel, isUserProject, seeAllToggle, type ProjectGroup } from '../../lib/sessions.ts';
import { data, useData } from '../../state/store.ts';
import { ui, useUi } from '../../state/ui.ts';
import type { TabProps } from './ActiveTab.tsx';
import { rowTime, topPhase } from './lists.ts';
import { useStoredFlag } from './navigation.ts';
import { SessionRow } from './SessionRow.tsx';

export interface ProjectsTabProps extends TabProps {
  onManageAutomations(): void;
}

/** Open or close "Automations". The setting follows the user to every device. */
async function setAutomationsExpanded(expanded: boolean): Promise<void> {
  const before = data().settings;
  if (before.automationsExpanded === expanded) return;
  data().applyEvent({ type: 'settings', settings: { ...before, automationsExpanded: expanded } });
  const result = await guard(api.settings.update({ automationsExpanded: expanded }));
  // On success the daemon broadcasts the new settings, so only a failure needs handling here.
  if (!result) data().applyEvent({ type: 'settings', settings: { ...data().settings, automationsExpanded: before.automationsExpanded } });
}

interface GroupHeadProps {
  open: boolean;
  /** Left out by a section that is always open, which then shows no chevron. */
  onToggle?(): void;
  icon: ReactNode;
  name: string;
  badge?: ReactNode;
  /** Total on the right. Left out when the name already carries it. */
  count?: number;
  /** The "See all" button, before the count. */
  leading?: ReactNode;
  /** Controls after the count: the add button. */
  trailing?: ReactNode;
  /** Section headers are a step bolder than project folders. */
  section?: boolean;
  nested?: boolean;
}

function GroupHead({ open, onToggle, icon, name, badge, count, leading, trailing, section, nested }: GroupHeadProps) {
  return (
    <div className={`m-group-head${section ? ' m-group-section' : ''}${nested ? ' m-group-nested' : ''}`}>
      {onToggle ? (
        <button type="button" className="m-group-toggle" aria-expanded={open} onClick={onToggle}>
          <ChevronRight className={`m-chevron${open ? ' m-chevron-open' : ''}`} size={15} aria-hidden="true" />
          {icon}
          <span className="m-group-name truncate">{name}</span>
          {badge}
        </button>
      ) : (
        <div className="m-group-toggle m-group-static">
          {icon}
          <span className="m-group-name truncate">{name}</span>
          {badge}
        </div>
      )}
      {leading}
      {count === undefined ? null : (
        <span className="m-group-count" aria-label={`${count} sessions`}>
          {count}
        </span>
      )}
      {trailing}
    </div>
  );
}

function LiveBadge({ group }: { group: ProjectGroup }) {
  if (group.liveCount <= 0) return null;
  const phase = topPhase(group.sessions);
  return (
    <span className="tint-pill m-live" data-phase={phase === 'waiting' || phase === 'error' ? phase : 'running'}>
      {group.liveCount}
    </span>
  );
}

/** Pinned sessions, every project as a folder, automations, archive and "Add project". */
export const ProjectsTab = memo(function ProjectsTab({ onOpen, onMenu, onManageAutomations }: ProjectsTabProps) {
  const sessions = useData((s) => s.sessions);
  const projects = useData((s) => s.projects);
  const perProject = useData((s) => s.settings.sidebarSessionsPerProject);
  const groupAutomations = useData((s) => s.settings.sidebarGroupAutomations);
  const sessionSort = useData((s) => s.settings.sidebarSessionSort);
  const projectSort = useData((s) => s.settings.sidebarProjectSort);
  const automationsOpen = useData((s) => s.settings.automationsExpanded);
  const selectedSessionId = useUi((s) => s.selectedSessionId);
  const engineFilter = useUi((s) => s.engineFilter);
  const now = useNow();
  const [pinnedCollapsed, setPinnedCollapsed] = useStoredFlag('pod.mobile.pinnedCollapsed', false);
  const [showAllChats, setShowAllChats] = useStoredFlag('pod.mobile.allChats', false);
  const [quietOpen, setQuietOpen] = useStoredFlag('pod.mobile.quietOpen', false);
  const [archivedOpen, setArchivedOpen] = useState(false);

  const model = useMemo(
    () =>
      buildSidebarModel({
        projects: Object.values(projects),
        sessions: Object.values(sessions),
        settings: {
          sidebarSessionsPerProject: perProject,
          sidebarGroupAutomations: groupAutomations,
          sidebarSessionSort: sessionSort,
          sidebarProjectSort: projectSort,
        },
        selectedSessionId,
        engineFilter,
        now,
        showAllChats,
      }),
    [
      projects,
      sessions,
      perProject,
      groupAutomations,
      sessionSort,
      projectSort,
      selectedSessionId,
      engineFilter,
      now,
      showAllChats,
    ],
  );

  // Under the "Chats" heading the project name would only repeat the heading.
  const rows = (list: Session[], nested = true, hideProject = false) =>
    list.map((session) => (
      <SessionRow
        key={session.id}
        session={session}
        projectName={hideProject ? '' : (projects[session.projectId]?.name ?? '')}
        time={rowTime(session, now)}
        nested={nested}
        onOpen={onOpen}
        onMenu={onMenu}
      />
    ));

  const folders = (groups: ProjectGroup[], nested = false) =>
    groups.map((group) => {
      const { project } = group;
      const open = !project.collapsed;
      const toggle = open ? seeAllToggle(group) : null;
      return (
        <div key={project.id} className="m-group">
          <GroupHead
            open={open}
            onToggle={() => void updateProject(project.id, { collapsed: open })}
            icon={<Folder className="m-folder" data-phase={topPhase(group.sessions)} size={16} aria-hidden="true" />}
            name={project.name}
            badge={<LiveBadge group={group} />}
            // "See all (N)" already states the total.
            count={toggle?.showAll ? undefined : group.sessions.length}
            nested={nested}
            leading={
              toggle ? (
                <button
                  type="button"
                  className="m-see-all"
                  onClick={() => void updateProject(project.id, { showAll: toggle.showAll })}
                >
                  {toggle.label}
                </button>
              ) : null
            }
            trailing={
              <button
                type="button"
                className="icon-btn m-group-add"
                aria-label={`New session in ${project.name}`}
                onClick={() => ui().openDialog({ kind: 'new-session', projectId: project.id })}
              >
                <Plus size={17} />
              </button>
            }
          />
          {rows(group.visible)}
          {open && !group.sessions.length ? <p className="m-quiet m-quiet-nested">No sessions yet</p> : null}
        </div>
      );
    });

  const chatsToggle = model.chats ? seeAllToggle(model.chats) : null;
  const pinnedLive = model.pinned.filter((s) => s.phase === 'running' || s.phase === 'waiting').length;

  return (
    <>
      {model.pinned.length ? (
        <div className="m-group">
          <GroupHead
            section
            open={!pinnedCollapsed}
            onToggle={() => setPinnedCollapsed(!pinnedCollapsed)}
            icon={<Pin className="m-pin" size={15} aria-hidden="true" />}
            name="Pinned"
            badge={
              pinnedLive > 0 ? (
                <span className="tint-pill m-live" data-phase={topPhase(model.pinned) === 'waiting' ? 'waiting' : 'running'}>
                  {pinnedLive}
                </span>
              ) : null
            }
            count={model.pinned.length}
          />
          {pinnedCollapsed ? null : rows(model.pinned)}
        </div>
      ) : null}

      {model.projects.length ? (
        folders(model.projects)
      ) : !Object.values(projects).some(isUserProject) ? (
        <p className="m-quiet m-quiet-block">No projects yet. Add a folder or a git repository to run sessions in it.</p>
      ) : null}

      {model.quietProjects.length ? (
        <div className="m-group">
          <GroupHead
            section
            open={quietOpen}
            onToggle={() => setQuietOpen(!quietOpen)}
            icon={<Folder className="m-folder" size={15} aria-hidden="true" />}
            name="Quiet projects"
            count={model.quietProjects.length}
          />
          {quietOpen ? folders(model.quietProjects, true) : null}
        </div>
      ) : null}

      <div className="m-group">
        <GroupHead
          section
          open={automationsOpen}
          onToggle={() => void setAutomationsExpanded(!automationsOpen)}
          icon={<Zap className="m-auto-icon" size={15} aria-hidden="true" />}
          name={`Automations (${model.automationSessionCount})`}
          badge={
            model.automationActiveCount > 0 ? (
              <span className="tint-pill m-auto-active">{model.automationActiveCount} active</span>
            ) : null
          }
        />
        {automationsOpen ? (
          <>
            <button type="button" className="m-link-row" onClick={onManageAutomations}>
              <SlidersHorizontal size={15} aria-hidden="true" />
              <span className="truncate">Manage automations</span>
              <ChevronRight className="m-link-chevron" size={16} aria-hidden="true" />
            </button>
            {folders(model.automations, true)}
          </>
        ) : null}
      </div>

      <div className="m-group">
        <GroupHead
          section
          open
          icon={<MessageSquare className="m-chats-icon" size={15} aria-hidden="true" />}
          name="Chats"
          count={chatsToggle?.showAll ? undefined : model.chats?.sessions.length || undefined}
          leading={
            chatsToggle ? (
              <button type="button" className="m-see-all" onClick={() => setShowAllChats(chatsToggle.showAll)}>
                {chatsToggle.label}
              </button>
            ) : null
          }
          trailing={
            <button type="button" className="icon-btn m-group-add" aria-label="New chat" onClick={() => void newChat()}>
              <Plus size={17} />
            </button>
          }
        />
        {model.chats?.sessions.length ? rows(model.chats.visible, false, true) : <p className="m-quiet m-quiet-nested">No chats yet</p>}
      </div>

      {model.archived.length ? (
        <div className="m-group">
          <GroupHead
            section
            open={archivedOpen}
            onToggle={() => setArchivedOpen(!archivedOpen)}
            icon={<Archive className="m-archive-icon" size={15} aria-hidden="true" />}
            name="Archived"
            count={model.archived.length}
          />
          {archivedOpen ? rows(model.archived) : null}
        </div>
      ) : null}

      <button type="button" className="m-link-row m-add-project" onClick={() => ui().openDialog({ kind: 'add-project' })}>
        <FolderPlus size={16} aria-hidden="true" />
        <span className="truncate">Add project</span>
      </button>
    </>
  );
});
