import type { Analytics, AnalyticsDay, EpochMs, Id, Project, Session } from '@pod/protocol';
import type { UsageEntry } from '../../core/usage-log.ts';

export const DEFAULT_RANGE_DAYS = 14;
export const MAX_RANGE_DAYS = 90;
const TOP_SESSIONS = 8;
const REMOVED_PROJECT = 'Removed project';
const UNKNOWN_MODEL = 'unknown';

export function clampDays(raw: unknown): number {
  const parsed = typeof raw === 'number' ? raw : Number.parseInt(String(raw ?? ''), 10);
  if (!Number.isFinite(parsed)) return DEFAULT_RANGE_DAYS;
  return Math.min(Math.max(Math.trunc(parsed), 1), MAX_RANGE_DAYS);
}

/** Local calendar date, YYYY-MM-DD. */
export function localDateKey(ts: EpochMs): string {
  const d = new Date(ts);
  const month = String(d.getMonth() + 1).padStart(2, '0');
  const day = String(d.getDate()).padStart(2, '0');
  return `${d.getFullYear()}-${month}-${day}`;
}

/**
 * Local midnight of the first day in a range of `days` ending today. Built
 * from calendar fields rather than by subtracting 24 hour blocks, which
 * would drift across a daylight saving change.
 */
export function rangeStart(now: EpochMs, days: number): EpochMs {
  const today = new Date(now);
  return new Date(today.getFullYear(), today.getMonth(), today.getDate() - (days - 1)).getTime();
}

function num(value: unknown): number {
  return typeof value === 'number' && Number.isFinite(value) ? value : 0;
}

/** Sums of small floats pick up noise in the last digits; a millionth of a dollar is plenty. */
function money(value: number): number {
  return Math.round(value * 1e6) / 1e6;
}

function tokensOf(entry: UsageEntry): number {
  return (
    num(entry.inputTokens) + num(entry.outputTokens) + num(entry.cacheReadTokens) + num(entry.cacheCreationTokens)
  );
}

export interface AnalyticsInput {
  now: EpochMs;
  rangeDays: number;
  /** Ledger entries. Anything outside the range is ignored. */
  usage: UsageEntry[];
  sessions: Session[];
  projects: Project[];
  /** Timestamps of the messages the user typed, per session. */
  userMessages: Map<Id, EpochMs[]>;
}

interface Bucket {
  sessions: Set<Id>;
  turns: number;
  costUsd: number;
  tokens: number;
}

const emptyBucket = (): Bucket => ({ sessions: new Set(), turns: 0, costUsd: 0, tokens: 0 });

/** Plain code point order: the same on every machine, unlike a locale compare. */
const byText = (a: string, b: string): number => (a < b ? -1 : a > b ? 1 : 0);

function bucketOf<K>(map: Map<K, Bucket>, key: K): Bucket {
  let bucket = map.get(key);
  if (!bucket) {
    bucket = emptyBucket();
    map.set(key, bucket);
  }
  return bucket;
}

/**
 * Pure aggregation, so tests can pin the clock and the inputs. Cost figures
 * are Claude Code's own client-side estimates and are only ever added up.
 */
export function buildAnalytics(input: AnalyticsInput): Analytics {
  const { now, rangeDays } = input;
  const today = new Date(now);

  const days: AnalyticsDay[] = [];
  const dayByKey = new Map<string, AnalyticsDay>();
  const daySessions = new Map<string, Set<Id>>();
  for (let i = rangeDays - 1; i >= 0; i--) {
    const date = localDateKey(new Date(today.getFullYear(), today.getMonth(), today.getDate() - i).getTime());
    const day: AnalyticsDay = {
      date,
      sessions: 0,
      turns: 0,
      userMessages: 0,
      inputTokens: 0,
      outputTokens: 0,
      cacheReadTokens: 0,
      costUsd: 0,
    };
    days.push(day);
    dayByKey.set(date, day);
    daySessions.set(date, new Set());
  }

  const sessionById = new Map(input.sessions.map((s) => [s.id, s]));
  const projectById = new Map(input.projects.map((p) => [p.id, p]));

  const byProject = new Map<Id, Bucket>();
  const byModel = new Map<string, Bucket>();
  const bySession = new Map<Id, Bucket>();
  const byHour = new Array<number>(24).fill(0);
  const total = emptyBucket();

  for (const entry of input.usage) {
    const ts = num(entry.ts);
    // A date outside the list (older than the range, or a clock that ran ahead) is not counted anywhere.
    const day = ts > 0 && ts <= now ? dayByKey.get(localDateKey(ts)) : undefined;
    if (!day) continue;

    const turns = num(entry.turns);
    const cost = num(entry.costUsd);
    const tokens = tokensOf(entry);

    day.turns += turns;
    day.inputTokens += num(entry.inputTokens);
    day.outputTokens += num(entry.outputTokens);
    day.cacheReadTokens += num(entry.cacheReadTokens);
    day.costUsd += cost;
    daySessions.get(day.date)?.add(entry.sessionId);

    byHour[new Date(ts).getHours()]! += turns;

    for (const bucket of [
      total,
      bucketOf(byProject, entry.projectId),
      bucketOf(byModel, entry.model || UNKNOWN_MODEL),
      bucketOf(bySession, entry.sessionId),
    ]) {
      bucket.sessions.add(entry.sessionId);
      bucket.turns += turns;
      bucket.costUsd += cost;
      bucket.tokens += tokens;
    }
  }

  // A message the user typed counts as activity even when its run never
  // finished, for example because it was interrupted or is still going.
  for (const [sessionId, stamps] of input.userMessages) {
    const session = sessionById.get(sessionId);
    if (!session) continue;
    for (const ts of stamps) {
      const day = ts <= now ? dayByKey.get(localDateKey(ts)) : undefined;
      if (!day) continue;
      day.userMessages += 1;
      daySessions.get(day.date)?.add(sessionId);
      total.sessions.add(sessionId);
      bucketOf(byProject, session.projectId).sessions.add(sessionId);
    }
  }

  let activeDays = 0;
  for (const day of days) {
    day.sessions = daySessions.get(day.date)?.size ?? 0;
    day.costUsd = money(day.costUsd);
    if (day.sessions > 0) activeDays += 1;
  }

  const byCost = <T extends { costUsd: number; turns: number }>(a: T, b: T) =>
    b.costUsd - a.costUsd || b.turns - a.turns;

  return {
    rangeDays,
    days,
    byProject: [...byProject]
      .map(([projectId, b]) => ({
        projectId,
        name: projectById.get(projectId)?.name ?? REMOVED_PROJECT,
        sessions: b.sessions.size,
        turns: b.turns,
        costUsd: money(b.costUsd),
        tokens: b.tokens,
      }))
      .sort((a, b) => byCost(a, b) || byText(a.name, b.name)),
    byModel: [...byModel]
      .map(([model, b]) => ({ model, turns: b.turns, costUsd: money(b.costUsd), tokens: b.tokens }))
      .sort((a, b) => byCost(a, b) || byText(a.model, b.model)),
    byHour,
    totals: {
      sessions: total.sessions.size,
      turns: total.turns,
      costUsd: money(total.costUsd),
      tokens: total.tokens,
      activeDays,
    },
    topSessions: [...bySession]
      // The ledger outlives a deleted session, but there is nothing left to open.
      .filter(([sessionId]) => sessionById.has(sessionId))
      .map(([sessionId, b]) => {
        const session = sessionById.get(sessionId)!;
        return {
          sessionId,
          title: session.title,
          projectName: projectById.get(session.projectId)?.name ?? REMOVED_PROJECT,
          turns: b.turns,
          costUsd: money(b.costUsd),
        };
      })
      .sort((a, b) => byCost(a, b) || byText(a.title, b.title))
      .slice(0, TOP_SESSIONS),
  };
}
