import fs from 'node:fs';
import path from 'node:path';
import { afterEach, describe, expect, it } from 'vitest';
import type { SearchResponse, Session, TranscriptItem } from '@pod/protocol';
import { createSearchModule } from '../src/modules/search/index.ts';
import { findHits, snippetAround } from '../src/modules/search/search.ts';
import { createTestApp, type TestApp } from './helpers.ts';

let app: TestApp | null = null;
let counter = 0;

afterEach(async () => {
  await app?.close();
  app = null;
});

function addSession(t: TestApp, title: string, updatedAt: number): Session {
  return t.ctx.db.sessions.upsert({
    id: `ses_search${++counter}`,
    projectId: 'prj_1',
    workspaceId: 'wsp_1',
    title,
    titleSource: 'auto',
    claudeSessionId: null,
    phase: 'idle',
    activity: null,
    subagentCount: 0,
    pendingRequestCount: 0,
    label: null,
    labelUpdatedAt: 0,
    pinned: false,
    archived: false,
    model: null,
    effort: null,
    permissionMode: 'default',
    origin: 'user',
    automationId: null,
    createdAt: 1,
    updatedAt,
    completedAt: null,
    turnStartedAt: null,
    usage: { inputTokens: 0, outputTokens: 0, cacheReadTokens: 0, cacheCreationTokens: 0, costUsd: 0, turns: 0, contextFill: null },
    queue: [],
    lastAnswerPreview: null,
    lastError: null,
    transcriptLength: 0,
    todos: [],
  });
}

const user = (id: string, text: string, ts = 1) => ({ id, ts, kind: 'user' as const, text, attachments: [] });
const answer = (id: string, text: string, ts = 2, parent?: string) => ({
  id,
  ts,
  kind: 'assistant' as const,
  text,
  streaming: false,
  ...(parent ? { parentToolUseId: parent } : {}),
});

describe('search across conversations', () => {
  it('finds passages in what the user and the agent wrote, newest sessions first', async () => {
    const t = await createTestApp([createSearchModule()]);
    app = t;
    const older = addSession(t, 'Older chat', 10);
    const newer = addSession(t, 'Newer chat', 20);
    t.ctx.db.transcripts.append(older.id, user('o1', 'Please fix the login bug'), answer('o2', 'Nothing about that here'));
    t.ctx.db.transcripts.append(
      newer.id,
      user('n1', 'How does Login work?'),
      answer('n2', 'The LOGIN flow lives in auth.ts', 3),
      answer('n3', 'login inside a subagent', 4, 'tu_1'),
      { id: 'n4', ts: 5, kind: 'tool' as const, toolUseId: 'tu_1', name: 'Grep', summary: 'Search for login', input: {}, status: 'done' as const, result: 'login login', resultTruncated: false, elapsedMs: 1, diff: null },
    );

    const res = await t.call<SearchResponse>('GET', '/api/search?q=login');
    expect(res.status).toBe(200);
    expect(res.body.query).toBe('login');
    expect(res.body.truncated).toBe(false);
    // Newest session first, and inside it the newest passage first. Subagent text and tool output do not count.
    expect(res.body.hits.map((hit) => hit.itemId)).toEqual(['n2', 'n1', 'o1']);
    const first = res.body.hits[0]!;
    expect(first).toMatchObject({ sessionId: newer.id, sessionTitle: 'Newer chat', role: 'assistant', seq: 2 });
    expect(first.snippet.slice(first.matchAt, first.matchAt + first.matchLength)).toBe('LOGIN');
  });

  it('answers nothing for a short query and says when the list was cut', async () => {
    const t = await createTestApp([createSearchModule()]);
    app = t;
    const session = addSession(t, 'Chat', 1);
    t.ctx.db.transcripts.append(session.id, user('a', 'alpha one'), user('b', 'alpha two'), user('c', 'alpha three'));
    expect((await t.call<SearchResponse>('GET', '/api/search?q=a')).body.hits).toEqual([]);
    const cut = await t.call<SearchResponse>('GET', '/api/search?q=alpha&limit=2');
    expect(cut.body.hits).toHaveLength(2);
    expect(cut.body.truncated).toBe(true);
  });

  it('reads a transcript nobody had open from disk without keeping it', async () => {
    const t = await createTestApp([createSearchModule()]);
    app = t;
    const session = addSession(t, 'Chat', 1);
    t.ctx.db.transcripts.append(session.id, user('a', 'needle'));
    t.ctx.db.transcripts.evict(session.id);
    // The store writes in the background: from here on every read goes to disk, so wait for the line to land.
    const deadline = Date.now() + 3000;
    while (t.ctx.db.transcripts.read(session.id).length === 0 && Date.now() < deadline) {
      await new Promise((resolve) => setTimeout(resolve, 5));
    }
    expect(fs.existsSync(path.join(t.dataDir, 'transcripts', `${session.id}.jsonl`))).toBe(true);
    expect((await t.call<SearchResponse>('GET', '/api/search?q=needle')).body.hits).toHaveLength(1);
    expect(t.ctx.db.transcripts.read(session.id)).toHaveLength(1);
  });
});

describe('findHits and snippets', () => {
  const meta = { sessionId: 's', projectId: 'p', sessionTitle: 'T' };

  it('caps the passages per conversation and skips other kinds of items', () => {
    const items = [
      user('u1', 'needle one'),
      user('u2', 'needle two'),
      user('u3', 'needle three'),
      user('u4', 'needle four'),
      { id: 't', ts: 1, kind: 'thinking', text: 'needle thought', streaming: false },
    ] as unknown as TranscriptItem[];
    const hits = findHits(items.map((item, index) => ({ ...item, seq: index + 1 })) as TranscriptItem[], 'NEEDLE', meta);
    expect(hits.map((hit) => hit.itemId)).toEqual(['u4', 'u3', 'u2']);
    expect(findHits(items as TranscriptItem[], '', meta)).toEqual([]);
  });

  it('cuts a snippet around the match and keeps the match position exact', () => {
    const text = `${'x'.repeat(100)}\nTHE match here\n${'y'.repeat(200)}`;
    const index = text.indexOf('match');
    const { snippet, matchAt } = snippetAround(text, index, 5);
    expect(snippet.startsWith('...')).toBe(true);
    expect(snippet.endsWith('...')).toBe(true);
    expect(snippet).not.toContain('\n');
    expect(snippet.slice(matchAt, matchAt + 5)).toBe('match');
    const short = snippetAround('a match b', 2, 5);
    expect(short).toEqual({ snippet: 'a match b', matchAt: 2 });
  });
});
