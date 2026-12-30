import fs from 'node:fs';
import path from 'node:path';
import { afterEach, describe, expect, it } from 'vitest';
import type { Analytics, Project, Session } from '@pod/protocol';
import type { UsageEntry } from '../src/core/usage-log.ts';
import { buildAnalytics, clampDays, localDateKey, rangeStart } from '../src/modules/analytics/compute.ts';
import { createAnalyticsModule } from '../src/modules/analytics/index.ts';
import { createTestApp, type TestApp } from './helpers.ts';

// Everything is built from local calendar fields, so the expectations hold in any time zone.
const at = (day: number, hour = 12, minute = 0) => new Date(2026, 2, day, hour, minute).getTime();
const NOW = at(10, 15);

let t: TestApp | null = null;
afterEach(async () => {
  await t?.close();
  t = null;
});

function project(id: string, name: string): Project {
  return {
    id,
    name,
    path: `/work/${name}`,
    isGitRepo: true,
    defaultBranch: 'main',
    createdAt: at(1),
    lastActivityAt: at(1),
    collapsed: false,
    showAll: false,
    defaultModel: null,
    defaultEffort: null,
    defaultPermissionMode: null,
    isAutomation: false,
    isChats: false,
    setupScript: null,
    checkCommand: null,
    copyOnCreate: [],
  };
}

function session(id: string, projectId: string, title: string, patch: Partial<Session> = {}): Session {
  return {
    id,
    projectId,
    workspaceId: `wsp_${projectId}`,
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
    createdAt: at(1),
    updatedAt: at(10),
    completedAt: null,
    usage: {
      inputTokens: 0,
      outputTokens: 0,
      cacheReadTokens: 0,
      cacheCreationTokens: 0,
      costUsd: 0,
      turns: 0,
      contextFill: null,
    },
    queue: [],
    lastAnswerPreview: null,
    lastError: null,
    transcriptLength: 0,
    ...patch,
  };
}

function usage(ts: number, sessionId: string, projectId: string, patch: Partial<UsageEntry> = {}): UsageEntry {
  return {
    ts,
    sessionId,
    projectId,
    model: 'claude-opus-5-6',
    inputTokens: 100,
    outputTokens: 50,
    cacheReadTokens: 1000,
    cacheCreationTokens: 200,
    costUsd: 0.25,
    turns: 3,
    durationMs: 60_000,
    ...patch,
  };
}

const PROJECTS = [project('prj_web', 'web'), project('prj_api', 'api')];
const SESSIONS = [
  session('ses_a', 'prj_web', 'Fix the login form'),
  session('ses_b', 'prj_web', 'Add dark mode'),
  session('ses_c', 'prj_api', 'Speed up the queue'),
  session('ses_idle', 'prj_api', 'Typed but never finished'),
];

const LEDGER: UsageEntry[] = [
  // Today.
  usage(at(10, 9, 30), 'ses_a', 'prj_web'),
  usage(at(10, 9, 45), 'ses_a', 'prj_web', { turns: 2, costUsd: 0.1 }),
  usage(at(10, 14, 5), 'ses_c', 'prj_api', { model: 'claude-sonnet-5-6', turns: 5, costUsd: 1.5, outputTokens: 400 }),
  // Two days ago.
  usage(at(8, 23, 10), 'ses_b', 'prj_web', { model: null, turns: 1, costUsd: 0.05 }),
  // A session that was deleted afterwards. It still cost money.
  usage(at(8, 9, 0), 'ses_deleted', 'prj_gone', { turns: 4, costUsd: 2 }),
  // First day of a 14 day range.
  usage(at(-3, 0, 0), 'ses_b', 'prj_web', { turns: 7, costUsd: 0.5 }),
  // One minute before the range starts.
  usage(at(-4, 23, 59), 'ses_b', 'prj_web', { turns: 100, costUsd: 100 }),
  // A clock that ran ahead.
  usage(at(11, 9, 0), 'ses_a', 'prj_web', { turns: 100, costUsd: 100 }),
];

const USER_MESSAGES = new Map<string, number[]>([
  ['ses_a', [at(10, 9, 0), at(10, 9, 40)]],
  ['ses_c', [at(10, 14, 0), at(9, 22, 0)]],
  ['ses_b', [at(8, 23, 0), at(-10, 8, 0)]],
  ['ses_idle', [at(7, 11, 0)]],
  ['ses_deleted', [at(8, 8, 55)]],
]);

function build(rangeDays = 14): Analytics {
  return buildAnalytics({
    now: NOW,
    rangeDays,
    usage: LEDGER,
    sessions: SESSIONS,
    projects: PROJECTS,
    userMessages: USER_MESSAGES,
  });
}

describe('analytics helpers', () => {
  it('clamps the range', () => {
    expect(clampDays(undefined)).toBe(14);
    expect(clampDays('abc')).toBe(14);
    expect(clampDays('')).toBe(14);
    expect(clampDays('7')).toBe(7);
    expect(clampDays('0')).toBe(1);
    expect(clampDays('-5')).toBe(1);
    expect(clampDays('500')).toBe(90);
    expect(clampDays('30.9')).toBe(30);
  });

  it('starts the range at local midnight', () => {
    expect(rangeStart(NOW, 1)).toBe(at(10, 0, 0));
    expect(rangeStart(NOW, 14)).toBe(at(-3, 0, 0));
    expect(localDateKey(at(10, 23, 59))).toBe('2026-03-10');
    expect(localDateKey(at(-3, 0, 0))).toBe('2026-02-25');
  });
});

describe('buildAnalytics', () => {
  it('lists every local date in the range, zero filled, ending today', () => {
    const a = build();
    expect(a.rangeDays).toBe(14);
    expect(a.days).toHaveLength(14);
    expect(a.days[0]!.date).toBe('2026-02-25');
    expect(a.days[13]!.date).toBe('2026-03-10');
    const dates = a.days.map((d) => d.date);
    expect(new Set(dates).size).toBe(14);
    expect([...dates].sort()).toEqual(dates);
    expect(a.days.find((d) => d.date === '2026-03-05')).toEqual({
      date: '2026-03-05',
      sessions: 0,
      turns: 0,
      userMessages: 0,
      inputTokens: 0,
      outputTokens: 0,
      cacheReadTokens: 0,
      costUsd: 0,
    });
  });

  it('fills the day buckets from the ledger and the user messages', () => {
    const byDate = new Map(build().days.map((d) => [d.date, d]));
    expect(byDate.get('2026-03-10')).toEqual({
      date: '2026-03-10',
      sessions: 2,
      turns: 10,
      userMessages: 3,
      inputTokens: 300,
      outputTokens: 500,
      cacheReadTokens: 3000,
      costUsd: 1.85,
    });
    // Only a message that day: still an active session, no turns.
    expect(byDate.get('2026-03-09')).toMatchObject({ sessions: 1, turns: 0, userMessages: 1, costUsd: 0 });
    // The deleted session keeps its turns and cost, but its messages are gone with its transcript.
    expect(byDate.get('2026-03-08')).toMatchObject({ sessions: 2, turns: 5, userMessages: 1, costUsd: 2.05 });
    expect(byDate.get('2026-03-07')).toMatchObject({ sessions: 1, turns: 0, userMessages: 1 });
    expect(byDate.get('2026-02-25')).toMatchObject({ sessions: 1, turns: 7, userMessages: 0, costUsd: 0.5 });
  });

  it('groups by project, with a placeholder name for a removed one', () => {
    expect(build().byProject).toEqual([
      { projectId: 'prj_gone', name: 'Removed project', sessions: 1, turns: 4, costUsd: 2, tokens: 1350 },
      { projectId: 'prj_api', name: 'api', sessions: 2, turns: 5, costUsd: 1.5, tokens: 1700 },
      { projectId: 'prj_web', name: 'web', sessions: 2, turns: 13, costUsd: 0.9, tokens: 5400 },
    ]);
  });

  it('groups by model and by local hour', () => {
    const a = build();
    expect(a.byModel).toEqual([
      { model: 'claude-opus-5-6', turns: 16, costUsd: 2.85, tokens: 5400 },
      { model: 'claude-sonnet-5-6', turns: 5, costUsd: 1.5, tokens: 1700 },
      { model: 'unknown', turns: 1, costUsd: 0.05, tokens: 1350 },
    ]);
    expect(a.byHour).toHaveLength(24);
    const expected = new Array<number>(24).fill(0);
    expected[0] = 7;
    expected[9] = 3 + 2 + 4;
    expected[14] = 5;
    expected[23] = 1;
    expect(a.byHour).toEqual(expected);
  });

  it('adds up totals that agree with the day list', () => {
    const a = build();
    expect(a.totals).toEqual({ sessions: 5, turns: 22, costUsd: 4.4, tokens: 8450, activeDays: 5 });
    expect(a.days.reduce((sum, d) => sum + d.turns, 0)).toBe(a.totals.turns);
    expect(a.byHour.reduce((sum, n) => sum + n, 0)).toBe(a.totals.turns);
    expect(a.byProject.reduce((sum, p) => sum + p.turns, 0)).toBe(a.totals.turns);
    expect(a.byProject.reduce((sum, p) => sum + p.sessions, 0)).toBe(a.totals.sessions);
  });

  it('ranks sessions by cost and leaves deleted ones out', () => {
    expect(build().topSessions).toEqual([
      { sessionId: 'ses_c', title: 'Speed up the queue', projectName: 'api', turns: 5, costUsd: 1.5 },
      { sessionId: 'ses_b', title: 'Add dark mode', projectName: 'web', turns: 8, costUsd: 0.55 },
      { sessionId: 'ses_a', title: 'Fix the login form', projectName: 'web', turns: 5, costUsd: 0.35 },
    ]);
  });

  it('keeps at most eight top sessions', () => {
    const sessions = Array.from({ length: 12 }, (_, i) => session(`ses_${i}`, 'prj_web', `Session ${i}`));
    const ledger = sessions.map((s, i) => usage(at(10, 10), s.id, 'prj_web', { costUsd: i + 1 }));
    const a = buildAnalytics({
      now: NOW,
      rangeDays: 7,
      usage: ledger,
      sessions,
      projects: PROJECTS,
      userMessages: new Map(),
    });
    expect(a.topSessions).toHaveLength(8);
    expect(a.topSessions[0]!.sessionId).toBe('ses_11');
    expect(a.topSessions[7]!.sessionId).toBe('ses_4');
  });

  it('narrows to a single day', () => {
    const a = build(1);
    expect(a.days.map((d) => d.date)).toEqual(['2026-03-10']);
    expect(a.totals).toEqual({ sessions: 2, turns: 10, costUsd: 1.85, tokens: 4400, activeDays: 1 });
  });

  it('tolerates damaged ledger lines', () => {
    const broken = { ts: at(10, 10), sessionId: 'ses_a', projectId: 'prj_web', model: null } as unknown as UsageEntry;
    const a = buildAnalytics({
      now: NOW,
      rangeDays: 3,
      usage: [broken, { ...usage(0, 'ses_a', 'prj_web'), ts: Number.NaN }],
      sessions: SESSIONS,
      projects: PROJECTS,
      userMessages: new Map(),
    });
    expect(a.totals).toEqual({ sessions: 1, turns: 0, costUsd: 0, tokens: 0, activeDays: 1 });
  });
});

describe('GET /api/analytics', () => {
  async function boot(): Promise<TestApp> {
    const app = await createTestApp([createAnalyticsModule({ now: () => NOW })]);
    t = app;
    for (const p of PROJECTS) app.ctx.db.projects.upsert(p);
    for (const s of SESSIONS) app.ctx.db.sessions.upsert(s);
    fs.writeFileSync(path.join(app.dataDir, 'usage.jsonl'), `${LEDGER.map((e) => JSON.stringify(e)).join('\n')}\n`);
    return app;
  }

  /** Appends user messages and bumps the session record the way the claude module does. */
  function say(app: TestApp, sessionId: string, stamps: number[]): void {
    for (const ts of stamps) {
      app.ctx.db.transcripts.append(sessionId, {
        id: `itm_${sessionId}_${ts}`,
        kind: 'user',
        ts,
        text: 'hello',
        attachments: [],
      });
    }
    app.ctx.db.sessions.update(sessionId, { transcriptLength: app.ctx.db.transcripts.length(sessionId) });
  }

  it('builds the same numbers from the ledger file, the records and the transcripts', async () => {
    const app = await boot();
    for (const [sessionId, stamps] of USER_MESSAGES) {
      if (sessionId !== 'ses_deleted') say(app, sessionId, stamps);
    }
    // Not typed by the user: an assistant reply and a prompt written by the agent for a subagent.
    app.ctx.db.transcripts.append(
      'ses_a',
      { id: 'itm_reply', kind: 'assistant', ts: at(10, 9, 1), text: 'done', streaming: false },
      { id: 'itm_sub', kind: 'user', ts: at(10, 9, 2), text: 'explore', attachments: [], parentToolUseId: 'toolu_1' },
    );
    app.ctx.db.sessions.update('ses_a', { transcriptLength: app.ctx.db.transcripts.length('ses_a') });

    const res = await app.call<Analytics>('GET', '/api/analytics');
    expect(res.status).toBe(200);
    expect(res.body).toEqual(build(14));
  });

  it('defaults to 14 days and clamps the query', async () => {
    const app = await boot();
    expect((await app.call<Analytics>('GET', '/api/analytics')).body.rangeDays).toBe(14);
    expect((await app.call<Analytics>('GET', '/api/analytics?days=7')).body.days).toHaveLength(7);
    expect((await app.call<Analytics>('GET', '/api/analytics?days=0')).body.rangeDays).toBe(1);
    expect((await app.call<Analytics>('GET', '/api/analytics?days=1000')).body.days).toHaveLength(90);
    expect((await app.call<Analytics>('GET', '/api/analytics?days=soon')).body.rangeDays).toBe(14);
  });

  it('answers with zeros when there is no ledger yet', async () => {
    const app = await createTestApp([createAnalyticsModule({ now: () => NOW })]);
    t = app;
    const res = await app.call<Analytics>('GET', '/api/analytics?days=3');
    expect(res.status).toBe(200);
    expect(res.body.totals).toEqual({ sessions: 0, turns: 0, costUsd: 0, tokens: 0, activeDays: 0 });
    expect(res.body.days.map((d) => d.date)).toEqual(['2026-03-08', '2026-03-09', '2026-03-10']);
    expect(res.body.byProject).toEqual([]);
    expect(res.body.topSessions).toEqual([]);
  });

  it('re-reads a transcript only after the session record moved on', async () => {
    const app = await boot();
    say(app, 'ses_a', [at(10, 9, 0)]);
    const today = async () => (await app.call<Analytics>('GET', '/api/analytics?days=1')).body.days[0]!.userMessages;
    expect(await today()).toBe(1);

    // New items without a record update are not looked at: the count comes from the cache.
    app.ctx.db.transcripts.append('ses_a', { id: 'itm_late', kind: 'user', ts: at(10, 10, 0), text: 'more', attachments: [] });
    expect(await today()).toBe(1);

    app.ctx.db.sessions.update('ses_a', { transcriptLength: app.ctx.db.transcripts.length('ses_a') });
    expect(await today()).toBe(2);
  });
});
