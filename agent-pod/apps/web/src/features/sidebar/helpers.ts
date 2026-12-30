import type { Id, RateLimitInfo, RemoteAccessInfo } from '@pod/protocol';
import { mustShow, type ProjectGroup, type SidebarModel } from '../../lib/sessions.ts';

/** Which collapsible parts of the list are open. Project headers carry their own flag. */
export interface SectionState {
  pinnedCollapsed: boolean;
  automationsExpanded: boolean;
  archivedExpanded: boolean;
}

/** Ids of the session rows on screen, top to bottom. The arrow keys walk this order. */
export function visibleRowOrder(model: SidebarModel, state: SectionState): Id[] {
  const order: Id[] = [];
  const pushGroups = (groups: ProjectGroup[]) => {
    for (const group of groups) {
      if (group.project.collapsed) continue;
      for (const session of group.visible) order.push(session.id);
    }
  };
  if (!state.pinnedCollapsed) for (const session of model.pinned) order.push(session.id);
  pushGroups(model.projects);
  if (state.automationsExpanded) pushGroups(model.automations);
  for (const session of model.chats) order.push(session.id);
  if (state.archivedExpanded) for (const session of model.archived) order.push(session.id);
  return order;
}

export type RowMove = 'up' | 'down' | 'first' | 'last';

/**
 * The row an arrow key lands on. Stops at both ends instead of wrapping,
 * and returns null when there is nowhere to go.
 */
export function rowAfterMove(order: readonly Id[], current: Id | null, move: RowMove): Id | null {
  if (!order.length) return null;
  const first = order[0] ?? null;
  const last = order[order.length - 1] ?? null;
  if (move === 'first') return first === current ? null : first;
  if (move === 'last') return last === current ? null : last;
  const at = current === null ? -1 : order.indexOf(current);
  // The focused row can leave the list while it has focus (archived elsewhere).
  if (at === -1) return move === 'down' ? first : last;
  return order[at + (move === 'down' ? 1 : -1)] ?? null;
}

/** The row Tab lands on: the open session when it is on screen, the first row otherwise. */
export function tabStopRow(order: readonly Id[], selectedSessionId: Id | null): Id | null {
  if (selectedSessionId && order.includes(selectedSessionId)) return selectedSessionId;
  return order[0] ?? null;
}

export interface SeeAllToggle {
  label: string;
  /** The value `project.showAll` takes when the button is pressed. */
  showAll: boolean;
}

/**
 * The inline header button of a project. Null when the full list and the
 * short list are the same, so the button would do nothing.
 */
export function seeAllToggle(
  group: ProjectGroup,
  sessionsPerProject: number,
  selectedSessionId: Id | null,
): SeeAllToggle | null {
  if (!group.project.showAll) {
    return group.hiddenCount > 0 ? { label: `See all (${group.sessions.length})`, showAll: true } : null;
  }
  const limit = Math.max(1, sessionsPerProject);
  const wouldHide = group.sessions.some((session, index) => index >= limit && !mustShow(session, selectedSessionId));
  return wouldHide ? { label: 'See less', showAll: false } : null;
}

export type UsageTone = 'normal' | 'warn' | 'full';

export interface UsageMeter {
  /** "5h" for the session window, "Week" for the seven-day one, "Usage" for a lone total. */
  label: string;
  /** What the label stands for, spelled out for the tooltip. */
  hint: string;
  /** 0..100, whole number. */
  percent: number;
  tone: UsageTone;
  /** "resets in 2h 5m", or null when the reset time is unknown or already passed. */
  resets: string | null;
}

/** "resets in 12m", "resets in 2h 5m", "resets in 3d 4h". Rounds up so it never reads "0m". */
export function resetsIn(resetsAt: number | null | undefined, now: number): string | null {
  if (resetsAt === null || resetsAt === undefined || !Number.isFinite(resetsAt)) return null;
  const minutes = Math.ceil((resetsAt - now) / 60_000);
  if (minutes <= 0) return null;
  if (minutes < 60) return `resets in ${minutes}m`;
  const hours = Math.floor(minutes / 60);
  const restMinutes = minutes % 60;
  if (hours < 24) return restMinutes ? `resets in ${hours}h ${restMinutes}m` : `resets in ${hours}h`;
  const days = Math.floor(hours / 24);
  const restHours = hours % 24;
  return restHours ? `resets in ${days}d ${restHours}h` : `resets in ${days}d`;
}

function meterOf(label: string, hint: string, utilization: number, rejected: boolean, resetsAt: number | null, now: number): UsageMeter {
  const ratio = Math.min(1, Math.max(0, utilization));
  const tone: UsageTone = rejected ? 'full' : ratio > 0.8 ? 'warn' : 'normal';
  return { label, hint, percent: Math.round(ratio * 100), tone, resets: resetsIn(resetsAt, now) };
}

const WINDOWS = [
  { key: 'fiveHour', label: '5h', hint: 'Five-hour session limit' },
  { key: 'sevenDay', label: 'Week', hint: 'Seven-day limit' },
] as const;

/** The window a reported limit type belongs to. Opus and overage caps are weekly too. */
function blockedWindow(limitType: string | null): 'fiveHour' | 'sevenDay' | null {
  if (limitType === 'five_hour') return 'fiveHour';
  if (limitType && limitType.startsWith('seven_day')) return 'sevenDay';
  return null;
}

/**
 * The usage meters in the dock: the five-hour session window and the week,
 * as far as Claude Code reports them. Older versions report one number with
 * no window attached, which becomes a single "Usage" meter. Empty when
 * nothing has been reported yet.
 */
export function usageMeters(rateLimit: RateLimitInfo | null | undefined, now: number): UsageMeter[] {
  if (!rateLimit) return [];
  const rejected = rateLimit.status === 'rejected';
  const blocked = blockedWindow(rateLimit.limitType);
  const meters: UsageMeter[] = [];
  for (const { key, label, hint } of WINDOWS) {
    const window = rateLimit[key];
    if (!window || !Number.isFinite(window.utilization)) continue;
    // A refusal names one window; without a name it colors whichever is full.
    const stops = rejected && (blocked === null ? window.utilization >= 1 : blocked === key);
    meters.push(meterOf(label, hint, window.utilization, stops, window.resetsAt ?? rateLimit.resetsAt, now));
  }
  if (meters.length > 0) return meters;
  const { utilization } = rateLimit;
  if (utilization === null || utilization === undefined || !Number.isFinite(utilization)) return [];
  return [meterOf('Usage', 'Usage limit', utilization, rejected, rateLimit.resetsAt, now)];
}

export interface RemoteAccessLabel {
  /** True when another device can reach this host. */
  on: boolean;
  text: string;
}

/**
 * Read from the addresses the daemon actually serves, not from the setting:
 * Tailscale can be installed while remote access is still off.
 */
export function remoteAccessLabel(
  remote: Pick<RemoteAccessInfo, 'enabled' | 'urls'> | null | undefined,
  platform?: string | null,
): RemoteAccessLabel {
  if (remote?.enabled) {
    if (remote.urls.some((entry) => entry.kind === 'tailscale')) return { on: true, text: 'Tailscale on' };
    if (remote.urls.some((entry) => entry.kind === 'lan')) return { on: true, text: 'LAN on' };
  }
  return { on: false, text: platform && platform !== 'darwin' ? 'This computer only' : 'This Mac only' };
}
