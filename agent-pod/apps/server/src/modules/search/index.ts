import { API_PREFIX, type SearchHit, type SearchResponse } from '@pod/protocol';
import type { PodModule } from '../../core/context.ts';
import { findHits, searchOrder } from './search.ts';

const DEFAULT_LIMIT = 30;
const MAX_LIMIT = 100;
const MIN_QUERY = 2;
const MAX_QUERY = 200;

function firstString(value: unknown): string | undefined {
  if (typeof value === 'string') return value;
  if (Array.isArray(value) && typeof value[0] === 'string') return value[0];
  return undefined;
}

function clampLimit(raw: unknown): number {
  const value = Number(firstString(raw));
  if (!Number.isFinite(value) || value < 1) return DEFAULT_LIMIT;
  return Math.min(MAX_LIMIT, Math.floor(value));
}

/**
 * Full-text search over every conversation Pod keeps. Plain substring
 * matching over the messages, newest sessions first, so "where did we talk
 * about X" is answered without a search index.
 */
export function createSearchModule(): PodModule {
  return {
    name: 'search',

    register(app, ctx) {
      app.get(`${API_PREFIX}/search`, async (req): Promise<SearchResponse> => {
        const raw = req.query as Record<string, unknown>;
        const query = (firstString(raw.q) ?? '').trim().slice(0, MAX_QUERY);
        const limit = clampLimit(raw.limit);
        if (query.length < MIN_QUERY) return { query, hits: [], truncated: false };

        const hits: SearchHit[] = [];
        let truncated = false;
        for (const session of searchOrder(ctx.db.sessions.all())) {
          const found = findHits(ctx.db.transcripts.read(session.id), query, {
            sessionId: session.id,
            projectId: session.projectId,
            sessionTitle: session.title,
          });
          for (const hit of found) {
            if (hits.length >= limit) {
              truncated = true;
              break;
            }
            hits.push(hit);
          }
          if (truncated) break;
        }
        return { query, hits, truncated };
      });
    },
  };
}

export const searchModule: PodModule = createSearchModule();
