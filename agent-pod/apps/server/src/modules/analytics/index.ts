import { API_PREFIX, type Analytics, type EpochMs, type Id, type Session } from '@pod/protocol';
import type { AppContext, PodModule } from '../../core/context.ts';
import { readUsage } from '../../core/usage-log.ts';
import { buildAnalytics, clampDays, rangeStart } from './compute.ts';

export interface AnalyticsModuleOptions {
  /** Clock override, so tests get a stable "today". */
  now?: () => EpochMs;
}

interface CachedStamps {
  /** Changes whenever the session's transcript may have grown. */
  version: string;
  stamps: EpochMs[];
}

function firstString(value: unknown): string | undefined {
  if (typeof value === 'string') return value;
  if (Array.isArray(value) && typeof value[0] === 'string') return value[0];
  return undefined;
}

export function createAnalyticsModule(options: AnalyticsModuleOptions = {}): PodModule {
  const now = options.now ?? Date.now;
  // Reading a transcript means loading the whole conversation, so the few
  // numbers needed from it are remembered until the session moves on.
  const stampCache = new Map<Id, CachedStamps>();

  function userMessageStamps(ctx: AppContext, session: Session): EpochMs[] {
    // `updatedAt` is part of the key in case `transcriptLength` lags behind the stored items.
    const version = `${session.transcriptLength}:${session.updatedAt}`;
    const cached = stampCache.get(session.id);
    if (cached && cached.version === version) return cached.stamps;
    let stamps: EpochMs[] = [];
    try {
      stamps = ctx.db.transcripts
        .all(session.id)
        // A "user" item inside a subagent is the agent's own prompt, not something the user typed.
        .filter((item) => item.kind === 'user' && !item.parentToolUseId)
        .map((item) => item.ts);
    } catch {
      // An unreadable transcript only costs this session's message count.
    }
    stampCache.set(session.id, { version, stamps });
    return stamps;
  }

  function compute(ctx: AppContext, rangeDays: number): Analytics {
    const at = now();
    const since = rangeStart(at, rangeDays);
    const usage = readUsage(ctx.config.dataDir, since);
    const sessions = ctx.db.sessions.all();

    const live = new Set(sessions.map((s) => s.id));
    for (const id of stampCache.keys()) {
      if (!live.has(id)) stampCache.delete(id);
    }

    const billed = new Set(usage.map((entry) => entry.sessionId));
    const userMessages = new Map<Id, EpochMs[]>();
    for (const session of sessions) {
      const touched = Math.max(session.createdAt, session.updatedAt, session.completedAt ?? 0) >= since;
      if (!touched && !billed.has(session.id)) continue;
      const stamps = userMessageStamps(ctx, session);
      if (stamps.length > 0) userMessages.set(session.id, stamps);
    }

    return buildAnalytics({
      now: at,
      rangeDays,
      usage,
      sessions,
      projects: ctx.db.projects.all(),
      userMessages,
    });
  }

  return {
    name: 'analytics',

    register(app, ctx) {
      app.get(`${API_PREFIX}/analytics`, async (req): Promise<Analytics> => {
        const query = req.query as Record<string, unknown>;
        return compute(ctx, clampDays(firstString(query.days)));
      });
    },

    stop() {
      stampCache.clear();
    },
  };
}

export const analyticsModule: PodModule = createAnalyticsModule();
