import type { Id, SearchHit, Session, TranscriptItem } from '@pod/protocol';

/** Pure matching for the search across conversations, kept free of the store so tests can feed it items. */

const BEFORE = 60;
const AFTER = 100;
const MAX_HITS_PER_SESSION = 3;

export interface SessionMeta {
  sessionId: Id;
  projectId: Id;
  sessionTitle: string;
}

/**
 * The text around a match, on one line. Newlines turn into spaces one for
 * one, so the position of the match inside the snippet stays exact.
 */
export function snippetAround(text: string, index: number, length: number): { snippet: string; matchAt: number } {
  const start = Math.max(0, index - BEFORE);
  const end = Math.min(text.length, index + length + AFTER);
  let snippet = text.slice(start, end).replace(/[\r\n\t]/g, ' ');
  let matchAt = index - start;
  if (start > 0) {
    snippet = `...${snippet.replace(/^\s+/, (spaces) => spaces)}`;
    matchAt += 3;
  }
  if (end < text.length) snippet = `${snippet}...`;
  return { snippet, matchAt };
}

/** Every passage of one conversation that contains the query, newest first, at most a few. */
export function findHits(items: readonly TranscriptItem[], query: string, meta: SessionMeta): SearchHit[] {
  const needle = query.toLowerCase();
  if (!needle) return [];
  const hits: SearchHit[] = [];
  for (let at = items.length - 1; at >= 0 && hits.length < MAX_HITS_PER_SESSION; at--) {
    const item = items[at];
    if (!item || (item.kind !== 'user' && item.kind !== 'assistant') || item.parentToolUseId) continue;
    const index = item.text.toLowerCase().indexOf(needle);
    if (index === -1) continue;
    const { snippet, matchAt } = snippetAround(item.text, index, needle.length);
    hits.push({
      sessionId: meta.sessionId,
      projectId: meta.projectId,
      sessionTitle: meta.sessionTitle,
      itemId: item.id,
      seq: item.seq,
      ts: item.ts,
      role: item.kind,
      snippet,
      matchAt,
      matchLength: needle.length,
    });
  }
  return hits;
}

/** Sessions in the order they are searched: the ones touched most recently first. */
export function searchOrder(sessions: readonly Session[]): Session[] {
  return [...sessions].sort((a, b) => b.updatedAt - a.updatedAt || b.createdAt - a.createdAt);
}
