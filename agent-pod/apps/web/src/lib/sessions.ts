import {
  phaseRank,
  type EngineFilter,
  type EpochMs,
  type Id,
  type Project,
  type ProjectSort,
  type Session,
  type SessionSort,
  type Settings,
} from '@pod/protocol';

/**
 * Pure list logic shared by the desktop sidebar and the phone lists, so both
 * always agree on what is visible, in which order and under which heading.
 */

export interface ProjectGroup {
  project: Project;
  /** Every session of the group, in the chosen session order. */
  sessions: Session[];
  /**
   * The rows on screen: the short list, or `sessions` when "See all" is on.
   * A collapsed folder keeps only the rows `showsWhenCollapsed` names.
   */
  visible: Session[];
  hiddenCount: number;
  /** How many rows the collapsed list has, whether or not "See all" is on. */
  shortCount: number;
  /** Sessions that are running or waiting. */
  liveCount: number;
  /** Start of the newest run in the group, whatever the order. 0 when it has no sessions. */
  lastStartedAt: EpochMs;
}

export interface SidebarModel {
  pinned: Session[];
  /** Chats started without a project, listed flat at the bottom with no folder. Null before the first one. */
  chats: ProjectGroup | null;
  projects: ProjectGroup[];
  /** Projects whose short list is empty, folded away under "Quiet projects". */
  quietProjects: ProjectGroup[];
  /** Projects that hold automation-created sessions, shown under "Automations". */
  automations: ProjectGroup[];
  automationSessionCount: number;
  automationActiveCount: number;
  archived: Session[];
}

const compareText = (a: string, b: string) => a.localeCompare(b, undefined, { sensitivity: 'base' });

const byName = (a: Project, b: Project) => compareText(a.name, b.name);

/**
 * When a run was last launched in a session. `updatedAt` moves on every tool
 * call, which made running rows and their projects trade places every second,
 * so the recency orders use the start of the last run instead: it is fixed for
 * as long as the agent works.
 */
export const runStartedAt = (session: Session): EpochMs =>
  session.lastStartedAt ?? session.turnStartedAt ?? session.createdAt;

const byRun = (a: Session, b: Session) => runStartedAt(b) - runStartedAt(a) || b.createdAt - a.createdAt;

/**
 * The session orders offered in the sidebar. Each falls back to the last run,
 * so rows never shuffle between renders when the first key ties.
 */
const SESSION_ORDER: Record<SessionSort, (a: Session, b: Session) => number> = {
  recent: byRun,
  created: (a, b) => b.createdAt - a.createdAt || byRun(a, b),
  name: (a, b) => compareText(a.title, b.title) || byRun(a, b),
  status: (a, b) => phaseRank(a.phase) - phaseRank(b.phase) || byRun(a, b),
};

/** The project orders. All fall back to the name, which is unique enough to be stable. */
const PROJECT_ORDER: Record<ProjectSort, (a: ProjectGroup, b: ProjectGroup) => number> = {
  name: (a, b) => byName(a.project, b.project),
  recent: (a, b) => b.lastStartedAt - a.lastStartedAt || byName(a.project, b.project),
  active: (a, b) =>
    b.liveCount - a.liveCount || b.lastStartedAt - a.lastStartedAt || byName(a.project, b.project),
};

/**
 * A folder the user added. The built-in home of project-less chats is not one:
 * it never appears in a project picker or in the "no projects yet" counting.
 */
export function isUserProject(project: Project): boolean {
  return !project.isChats;
}

/**
 * The newest chat nothing was ever sent in. "New chat" opens it again instead
 * of stacking up empty rows. A chat the user renamed, pinned or labelled is
 * theirs to keep, and `isBusy` leaves out the ones with an unsent draft or a
 * first message still on its way.
 */
export function findBlankChat(
  projects: Project[],
  sessions: Session[],
  isBusy: (id: Id) => boolean = () => false,
): Session | null {
  const chatsProjectId = projects.find((project) => project.isChats)?.id;
  if (!chatsProjectId) return null;
  let newest: Session | null = null;
  for (const session of sessions) {
    if (
      session.projectId !== chatsProjectId ||
      (session.engine ?? 'claude') !== 'claude' ||
      session.origin !== 'user' ||
      session.titleSource !== 'auto' ||
      session.phase !== 'idle' ||
      session.claudeSessionId !== null ||
      session.transcriptLength > 0 ||
      session.queue.length > 0 ||
      session.label !== null ||
      session.pinned ||
      session.archived ||
      isBusy(session.id)
    ) {
      continue;
    }
    if (!newest || session.createdAt > newest.createdAt) newest = session;
  }
  return newest;
}

/** A session the collapsed list must never hide. */
export function mustShow(session: Session, selectedSessionId: Id | null): boolean {
  return (
    session.phase === 'running' ||
    session.phase === 'waiting' ||
    session.phase === 'completed' ||
    session.phase === 'error' ||
    session.label !== null ||
    session.id === selectedSessionId
  );
}

/**
 * A session that stays on screen under a collapsed folder: the open one, and
 * any that is working, waiting, failed or finished unread. Without this a chat
 * started in a collapsed folder is nowhere in the list. Labels do not count:
 * they can stay for weeks, and the folder was collapsed to put those rows away.
 */
export function showsWhenCollapsed(session: Session, selectedSessionId: Id | null): boolean {
  return session.phase !== 'idle' || session.id === selectedSessionId;
}

/** A quiet session leaves the collapsed list this long after its last activity. */
export const STALE_AFTER_MS = 2 * 24 * 60 * 60 * 1000;

/** Quiet for two days or more, by the same timestamp the row shows, so "2d" and older are out. */
export function isStale(session: Session, now: EpochMs): boolean {
  return now - session.updatedAt >= STALE_AFTER_MS;
}

/**
 * A project with nothing to show in the short list: no sessions, or only stale
 * ones. A folder added in the last two days stays, so it can get its first session.
 */
export function isQuietProject(group: ProjectGroup, now: EpochMs): boolean {
  return group.shortCount === 0 && now - group.project.createdAt >= STALE_AFTER_MS;
}

interface GroupRules {
  limit: number;
  selectedSessionId: Id | null;
  order: (a: Session, b: Session) => number;
  now: EpochMs;
}

function buildGroup(project: Project, sessions: Session[], rules: GroupRules): ProjectGroup {
  const { limit, selectedSessionId, order, now } = rules;
  const sorted = [...sessions].sort(order);
  // Stale rows go first, so they never use up a place a fresh one could take.
  const short = sorted
    .filter((session) => !isStale(session, now) || mustShow(session, selectedSessionId))
    .filter((session, index) => index < limit || mustShow(session, selectedSessionId));
  const open = project.showAll ? sorted : short;
  const visible = project.collapsed ? sorted.filter((session) => showsWhenCollapsed(session, selectedSessionId)) : open;
  return {
    project,
    sessions: sorted,
    visible,
    hiddenCount: sorted.length - visible.length,
    shortCount: short.length,
    liveCount: sorted.filter((s) => s.phase === 'running' || s.phase === 'waiting').length,
    lastStartedAt: sorted.reduce((newest, session) => Math.max(newest, runStartedAt(session)), 0),
  };
}

export interface SeeAllToggle {
  label: string;
  /** The value `project.showAll` takes when the button is pressed. */
  showAll: boolean;
}

/**
 * The "See all (N)" / "See less" button of a group, where N is the total.
 * Null when the full list and the short list are the same, so the button
 * would do nothing.
 */
export function seeAllToggle(group: ProjectGroup): SeeAllToggle | null {
  if (group.shortCount === group.sessions.length) return null;
  return group.project.showAll
    ? { label: 'See less', showAll: false }
    : { label: `See all (${group.sessions.length})`, showAll: true };
}

/** The part of the settings the lists read. */
export type SidebarSettings = Pick<
  Settings,
  'sidebarSessionsPerProject' | 'sidebarGroupAutomations' | 'sidebarSessionSort' | 'sidebarProjectSort'
>;

/** Whether a session belongs to the active engine filter. */
export function matchesEngine(session: Pick<Session, 'engine'>, filter: EngineFilter = 'all'): boolean {
  if (filter === 'all') return true;
  return (session.engine ?? 'claude') === filter;
}

export function buildSidebarModel(input: {
  projects: Project[];
  sessions: Session[];
  settings: SidebarSettings;
  selectedSessionId: Id | null;
  now: EpochMs;
  engineFilter?: EngineFilter;
  /** "See all" of the chats section. The device keeps it: the chats project is stored with `showAll` on. */
  showAllChats?: boolean;
}): SidebarModel {
  const { projects, sessions, settings, selectedSessionId, now, engineFilter = 'all', showAllChats = false } = input;
  const filteredSessions = engineFilter === 'all' ? sessions : sessions.filter((s) => matchesEngine(s, engineFilter));
  const limit = Math.max(1, settings.sidebarSessionsPerProject);
  const sessionOrder = SESSION_ORDER[settings.sidebarSessionSort];
  const projectOrder = PROJECT_ORDER[settings.sidebarProjectSort];
  const rules: GroupRules = { limit, selectedSessionId, order: sessionOrder, now };

  const chatsProject = projects.find((project) => project.isChats) ?? null;
  const archived: Session[] = [];
  const pinned: Session[] = [];
  const chats: Session[] = [];
  const regular = new Map<Id, Session[]>();
  const automated = new Map<Id, Session[]>();

  for (const session of filteredSessions) {
    if (session.archived) {
      archived.push(session);
      continue;
    }
    if (session.pinned) {
      pinned.push(session);
      continue;
    }
    if (session.projectId === chatsProject?.id) {
      chats.push(session);
      continue;
    }
    const bucket = settings.sidebarGroupAutomations && session.origin === 'automation' ? automated : regular;
    const list = bucket.get(session.projectId);
    if (list) list.push(session);
    else bucket.set(session.projectId, [session]);
  }

  const projectGroups: ProjectGroup[] = [];
  const automationGroups: ProjectGroup[] = [];

  for (const project of projects) {
    if (project.isChats) continue;
    const own = regular.get(project.id) ?? [];
    const auto = automated.get(project.id) ?? [];
    if (auto.length) automationGroups.push(buildGroup(project, auto, rules));
    // A project that only ever ran automations lives under "Automations" alone.
    const automationOnly = settings.sidebarGroupAutomations && own.length === 0 && (auto.length > 0 || project.isAutomation);
    if (!automationOnly) projectGroups.push(buildGroup(project, own, rules));
    else if (!auto.length) automationGroups.push(buildGroup(project, [], rules));
  }

  projectGroups.sort(projectOrder);
  automationGroups.sort(projectOrder);

  let automationSessionCount = 0;
  let automationActiveCount = 0;
  for (const group of automationGroups) {
    automationSessionCount += group.sessions.length;
    automationActiveCount += group.liveCount;
  }

  return {
    pinned: pinned.sort(sessionOrder),
    // Chats have no row limit, only the age rule, and no folder to collapse.
    chats: chatsProject
      ? buildGroup({ ...chatsProject, showAll: showAllChats, collapsed: false }, chats, { ...rules, limit: Number.POSITIVE_INFINITY })
      : null,
    projects: projectGroups.filter((group) => !isQuietProject(group, now)),
    quietProjects: projectGroups.filter((group) => isQuietProject(group, now)),
    automations: automationGroups,
    automationSessionCount,
    automationActiveCount,
    archived: archived.sort(sessionOrder),
  };
}

export interface ActiveModel {
  /** Waiting and failed first, then running. */
  active: Session[];
  /** Finished turns nobody has opened yet. */
  completed: Session[];
  /** Everything else, newest first. */
  recent: Session[];
}

export function buildActiveModel(sessions: Session[], recentLimit = 40, engineFilter: EngineFilter = 'all'): ActiveModel {
  const active: Session[] = [];
  const completed: Session[] = [];
  const recent: Session[] = [];
  for (const session of sessions) {
    if (session.archived || !matchesEngine(session, engineFilter)) continue;
    if (session.phase === 'waiting' || session.phase === 'error' || session.phase === 'running') active.push(session);
    else if (session.phase === 'completed') completed.push(session);
    else recent.push(session);
  }
  active.sort((a, b) => phaseRank(a.phase) - phaseRank(b.phase) || byRun(a, b));
  completed.sort((a, b) => (b.completedAt ?? b.updatedAt) - (a.completedAt ?? a.updatedAt));
  recent.sort(byRun);
  return { active, completed, recent: recent.slice(0, recentLimit) };
}

/** The second line of a two-line row: what the agent is doing, or how it ended. */
export function sessionStatusText(session: Session): string {
  switch (session.phase) {
    case 'running':
      return session.activity || 'Working';
    case 'waiting':
      return session.pendingRequestCount > 1 ? `${session.pendingRequestCount} requests waiting` : 'Waiting for reply';
    case 'completed':
      return 'Done';
    case 'error':
      return session.lastError || 'Failed';
    default:
      return session.lastAnswerPreview || '';
  }
}

/** Case-insensitive subsequence match with a score. Higher is better, null means no match. */
export function fuzzyScore(query: string, text: string): number | null {
  const q = query.trim().toLowerCase();
  if (!q) return 0;
  const t = text.toLowerCase();
  const direct = t.indexOf(q);
  if (direct !== -1) return 1000 - direct - (t.length - q.length) * 0.1;
  let score = 0;
  let from = 0;
  let streak = 0;
  for (const ch of q) {
    const at = t.indexOf(ch, from);
    if (at === -1) return null;
    streak = at === from ? streak + 1 : 0;
    score += 10 + streak * 5 - (at - from);
    from = at + 1;
  }
  return score;
}
