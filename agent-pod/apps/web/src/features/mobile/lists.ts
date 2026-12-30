import { phaseRank, relativeTime, type EpochMs, type Session, type SessionPhase } from '@pod/protocol';

/** Pure helpers for the phone lists. */

/** The most urgent phase among sessions: waiting, failed, running, unread, then idle. */
export function topPhase(sessions: readonly Session[]): SessionPhase {
  let best: SessionPhase = 'idle';
  for (const session of sessions) {
    if (phaseRank(session.phase) < phaseRank(best)) best = session.phase;
  }
  return best;
}

/** The time a row shows: when the turn finished for unread results, the last change otherwise. */
export function rowTime(session: Session, now: EpochMs): string {
  const at = session.phase === 'completed' ? (session.completedAt ?? session.updatedAt) : session.updatedAt;
  return relativeTime(at, now);
}

export interface TabCounts {
  /** Running, waiting or failed. */
  active: number;
  /** Of those, the ones that need the user: waiting or failed. */
  attention: number;
  /** Finished and not opened yet. */
  unread: number;
}

/** The numbers on the "Active" tab of the switch. Archived sessions do not count. */
export function tabCounts(sessions: Iterable<Session>): TabCounts {
  const counts: TabCounts = { active: 0, attention: 0, unread: 0 };
  for (const session of sessions) {
    if (session.archived) continue;
    if (session.phase === 'running') counts.active += 1;
    else if (session.phase === 'waiting' || session.phase === 'error') {
      counts.active += 1;
      counts.attention += 1;
    } else if (session.phase === 'completed') counts.unread += 1;
  }
  return counts;
}

/** Depth of the phone's own screens in the browser history, read from an entry's state. */
export function depthOf(state: unknown): number {
  if (typeof state !== 'object' || state === null) return 0;
  const depth = (state as { podDepth?: unknown }).podDepth;
  return typeof depth === 'number' && Number.isFinite(depth) ? depth : 0;
}
