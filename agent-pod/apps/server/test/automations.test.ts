import path from 'node:path';
import { afterAll, afterEach, beforeAll, describe, expect, it } from 'vitest';
import type {
  Automation,
  AutomationSchedule,
  CreateSessionBody,
  Project,
  ServerEvent,
  Session,
} from '@pod/protocol';
import type { CreateSessionOptions, SessionService } from '../src/core/context.ts';
import { createAutomationsModule, type AutomationsModule } from '../src/modules/automations/index.ts';
import {
  computeNextRunAt,
  formatRunTitle,
  nextSlotAfter,
  sameSchedule,
} from '../src/modules/automations/schedule.ts';
import { AutomationScheduler } from '../src/modules/automations/scheduler.ts';
import { conflict } from '../src/util/errors.ts';
import { createTestApp, type TestApp } from './helpers.ts';

const MIN = 60_000;
const HOUR = 60 * MIN;
const DAY = 24 * HOUR;
const ALL_DAYS = [0, 1, 2, 3, 4, 5, 6];

/** A local wall-clock instant in whatever zone the process runs in. */
const local = (year: number, month: number, day: number, hour = 0, minute = 0) =>
  new Date(year, month, day, hour, minute, 0, 0).getTime();

const daily = (hour: number, minute: number, weekdays: number[] = ALL_DAYS): AutomationSchedule => ({
  type: 'daily',
  hour,
  minute,
  weekdays,
});

const every = (everyMinutes: number): AutomationSchedule => ({ type: 'interval', everyMinutes });

const nextRun = (schedule: AutomationSchedule, now: number, lastRunAt: number | null = null) =>
  computeNextRunAt({ schedule, enabled: true, lastRunAt }, now);

/** Local calendar fields of an instant, for assertions that do not depend on the zone offset. */
const wall = (ts: number | null) => {
  if (ts === null) throw new Error('expected a time');
  const d = new Date(ts);
  return { month: d.getMonth(), date: d.getDate(), day: d.getDay(), hour: d.getHours(), minute: d.getMinutes() };
};

// 2026-06-10 is a Wednesday.
const WED_8AM = local(2026, 5, 10, 8, 0);

describe('schedule math', () => {
  it('counts an interval from now when the automation has never run', () => {
    expect(nextRun(every(30), WED_8AM)).toBe(WED_8AM + 30 * MIN);
  });

  it('counts an interval from the last run', () => {
    const lastRunAt = WED_8AM - 10 * MIN;
    expect(nextRun(every(30), WED_8AM, lastRunAt)).toBe(lastRunAt + 30 * MIN);
  });

  it('leaves an overdue interval in the past, so it is due exactly once', () => {
    const lastRunAt = WED_8AM - 5 * HOUR;
    const next = nextRun(every(30), WED_8AM, lastRunAt);
    expect(next).toBe(lastRunAt + 30 * MIN);
    expect(next).toBeLessThan(WED_8AM);
  });

  it('picks a daily time later today', () => {
    expect(wall(nextRun(daily(9, 30), WED_8AM))).toMatchObject({ month: 5, date: 10, hour: 9, minute: 30 });
  });

  it('moves to tomorrow when the daily time has already passed', () => {
    const now = local(2026, 5, 10, 9, 31);
    expect(wall(nextRun(daily(9, 30), now))).toMatchObject({ month: 5, date: 11, hour: 9, minute: 30 });
  });

  it('treats the exact slot as passed, so a run at the slot does not repeat', () => {
    const now = local(2026, 5, 10, 9, 30);
    expect(wall(nextRun(daily(9, 30), now))).toMatchObject({ date: 11, hour: 9, minute: 30 });
  });

  it('ignores the last run for daily schedules', () => {
    const lastRunAt = WED_8AM - 3 * DAY;
    expect(nextRun(daily(9, 30), WED_8AM, lastRunAt)).toBe(nextRun(daily(9, 30), WED_8AM));
  });

  it('only fires on allowed weekdays', () => {
    // Monday only: the next Monday is June 15.
    expect(wall(nextRun(daily(9, 30, [1]), WED_8AM))).toMatchObject({ date: 15, day: 1, hour: 9, minute: 30 });
    // Wednesday only, time still ahead: today.
    expect(wall(nextRun(daily(9, 30, [3]), WED_8AM))).toMatchObject({ date: 10, day: 3 });
    // Wednesday only, time passed: a full week later.
    expect(wall(nextRun(daily(7, 0, [3]), WED_8AM))).toMatchObject({ date: 17, day: 3, hour: 7, minute: 0 });
    // Weekend only: Saturday comes first.
    expect(wall(nextRun(daily(9, 30, [0, 6]), WED_8AM))).toMatchObject({ date: 13, day: 6 });
    // Sunday is 0.
    expect(wall(nextRun(daily(9, 30, [0]), WED_8AM))).toMatchObject({ date: 14, day: 0 });
  });

  it('rolls over month and year ends', () => {
    const now = local(2026, 11, 31, 23, 0);
    const next = nextRun(daily(8, 0), now);
    expect(wall(next)).toMatchObject({ month: 0, date: 1, hour: 8, minute: 0 });
    expect(new Date(next ?? 0).getFullYear()).toBe(2027);
  });

  it('never schedules manual or disabled automations', () => {
    expect(nextRun({ type: 'manual' }, WED_8AM)).toBeNull();
    expect(computeNextRunAt({ schedule: every(30), enabled: false, lastRunAt: null }, WED_8AM)).toBeNull();
    expect(computeNextRunAt({ schedule: daily(9, 30), enabled: false, lastRunAt: null }, WED_8AM)).toBeNull();
  });

  it('never schedules a daily automation that has no weekday left', () => {
    expect(nextRun(daily(9, 30, []), WED_8AM)).toBeNull();
  });

  it('gives the slot strictly after a point in time', () => {
    expect(nextSlotAfter(every(15), WED_8AM)).toBe(WED_8AM + 15 * MIN);
    expect(nextSlotAfter({ type: 'manual' }, WED_8AM)).toBeNull();
    expect(wall(nextSlotAfter(daily(8, 0), WED_8AM))).toMatchObject({ date: 11, hour: 8, minute: 0 });
  });

  it('compares schedules without caring about weekday order', () => {
    expect(sameSchedule(daily(9, 30, [1, 3]), daily(9, 30, [3, 1]))).toBe(true);
    expect(sameSchedule(daily(9, 30, [1, 3]), daily(9, 31, [1, 3]))).toBe(false);
    expect(sameSchedule(daily(9, 30, [1, 3]), daily(9, 30, [1]))).toBe(false);
    expect(sameSchedule(every(30), every(30))).toBe(true);
    expect(sameSchedule(every(30), every(31))).toBe(false);
    expect(sameSchedule(every(30), { type: 'manual' })).toBe(false);
    expect(sameSchedule({ type: 'manual' }, { type: 'manual' })).toBe(true);
  });

  it('titles a run with the name and a short local date and time', () => {
    expect(formatRunTitle('Nightly triage', local(2026, 11, 3, 7, 5))).toBe('Nightly triage, Dec 3 07:05');
  });
});

describe('schedule math across daylight-saving changes', () => {
  // The machine running the tests may sit in a zone without daylight saving, so this block moves
  // the process to one that has it. In this zone clocks go forward on 2026-03-08 (02:00 becomes
  // 03:00) and back on 2026-11-01 (02:00 becomes 01:00).
  const originalZone = process.env.TZ;
  beforeAll(() => {
    process.env.TZ = 'America/New_York';
  });
  afterAll(() => {
    if (originalZone === undefined) delete process.env.TZ;
    else process.env.TZ = originalZone;
  });

  it('runs in a zone that really changes its offset', () => {
    expect(new Date(2026, 0, 15, 12).getTimezoneOffset()).not.toBe(new Date(2026, 6, 15, 12).getTimezoneOffset());
  });

  it('keeps the wall-clock time when clocks go forward', () => {
    const now = local(2026, 2, 7, 10, 0);
    const next = nextRun(daily(9, 0), now);
    expect(wall(next)).toMatchObject({ month: 2, date: 8, hour: 9, minute: 0 });
    // The night is one hour short, so the same wall-clock gap is 22 real hours, not 23.
    expect((next ?? 0) - now).toBe(22 * HOUR);

    const dayAfter = nextRun(daily(9, 0), next ?? 0);
    expect(wall(dayAfter)).toMatchObject({ month: 2, date: 9, hour: 9, minute: 0 });
    expect((dayAfter ?? 0) - (next ?? 0)).toBe(24 * HOUR);
  });

  it('runs once, at the shifted time, when the wall-clock time is skipped', () => {
    const now = local(2026, 2, 7, 10, 0);
    const next = nextRun(daily(2, 30), now);
    expect(wall(next)).toMatchObject({ month: 2, date: 8, hour: 3, minute: 30 });
    expect(wall(nextRun(daily(2, 30), next ?? 0))).toMatchObject({ month: 2, date: 9, hour: 2, minute: 30 });
  });

  it('keeps the wall-clock time when clocks go back', () => {
    const now = local(2026, 9, 31, 10, 0);
    const next = nextRun(daily(9, 0), now);
    expect(wall(next)).toMatchObject({ month: 10, date: 1, hour: 9, minute: 0 });
    // The night is one hour long, so the gap is 24 real hours for 23 wall-clock hours.
    expect((next ?? 0) - now).toBe(24 * HOUR);
  });

  it('runs once when the wall-clock time happens twice', () => {
    const now = local(2026, 9, 31, 10, 0);
    const first = nextRun(daily(1, 30), now);
    expect(wall(first)).toMatchObject({ month: 10, date: 1, hour: 1, minute: 30 });

    // One real hour later the clock shows 01:30 again. That second pass must not be a new slot.
    const secondPass = (first ?? 0) + HOUR;
    expect(wall(secondPass)).toMatchObject({ date: 1, hour: 1, minute: 30 });
    const afterFirst = nextRun(daily(1, 30), first ?? 0);
    expect(wall(afterFirst)).toMatchObject({ month: 10, date: 2, hour: 1, minute: 30 });
    expect(nextRun(daily(1, 30), secondPass)).toBe(afterFirst);
    expect((afterFirst ?? 0) - (first ?? 0)).toBe(25 * HOUR);
  });

  it('only fires on allowed weekdays around a change', () => {
    // 2026-03-08 is a Sunday. Sunday only, at a time inside the skipped hour.
    const now = local(2026, 2, 5, 12, 0);
    expect(wall(nextRun(daily(2, 15, [0]), now))).toMatchObject({ month: 2, date: 8, day: 0, hour: 3, minute: 15 });
  });
});

// ---------------------------------------------------------------------------
// Scheduler and routes
// ---------------------------------------------------------------------------

interface CreateCall {
  body: CreateSessionBody;
  opts: CreateSessionOptions | undefined;
}

interface Harness {
  t: TestApp;
  mod: AutomationsModule;
  scheduler: AutomationScheduler;
  clock: { t: number };
  project: Project;
  calls: CreateCall[];
  events: ServerEvent[];
  toasts: () => string[];
  /** Return an error to make the next matching session start fail. */
  failure: { check: ((body: CreateSessionBody) => Error | null) | null };
  /** Return a promise to hold a matching session start until it resolves. */
  gate: { hold: ((body: CreateSessionBody) => Promise<void> | null) | null };
  create: (body?: Record<string, unknown>) => Promise<Automation>;
  stored: (id: string) => Automation;
}

let sessionCounter = 0;

function makeSession(overrides: Partial<Session> = {}): Session {
  sessionCounter += 1;
  return {
    id: `ses_test${sessionCounter}`,
    projectId: 'prj_test',
    workspaceId: 'wsp_test',
    title: 'Test session',
    titleSource: 'auto',
    claudeSessionId: null,
    phase: 'running',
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
    createdAt: 0,
    updatedAt: 0,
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
    ...overrides,
  };
}

function makeProject(dataDir: string, overrides: Partial<Project> = {}): Project {
  return {
    id: 'prj_test',
    name: 'demo',
    path: path.join(dataDir, 'repo'),
    isGitRepo: true,
    defaultBranch: 'main',
    createdAt: 0,
    lastActivityAt: 0,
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
    ...overrides,
  };
}

let harness: Harness | null = null;
afterEach(async () => {
  await harness?.t.close();
  harness = null;
});

async function setup(options: { tickMs?: number | null; realClock?: boolean } = {}): Promise<Harness> {
  const clock = { t: WED_8AM };
  const mod = createAutomationsModule({
    now: options.realClock ? undefined : () => clock.t,
    scheduler: { tickMs: options.tickMs ?? null },
    notify: false,
  });
  const t = await createTestApp([mod]);
  const project = t.ctx.db.projects.upsert(makeProject(t.dataDir));
  const calls: CreateCall[] = [];
  const failure: Harness['failure'] = { check: null };
  const gate: Harness['gate'] = { hold: null };

  // A stand-in for the claude module: records the request and stores a running session.
  const fake: Pick<SessionService, 'create'> = {
    async create(body, opts) {
      calls.push({ body, opts });
      await gate.hold?.(body);
      const error = failure.check?.(body);
      if (error) throw error;
      return t.ctx.db.sessions.upsert(
        makeSession({
          projectId: body.projectId,
          title: body.title ?? 'Untitled',
          origin: opts?.origin ?? 'user',
          automationId: opts?.automationId ?? null,
          permissionMode: body.permissionMode ?? 'default',
        }),
      );
    },
  };
  t.ctx.services.sessions = fake as SessionService;

  const events: ServerEvent[] = [];
  t.ctx.bus.on((event) => events.push(event));

  const h: Harness = {
    t,
    mod,
    scheduler: mod.runtime(t.ctx).scheduler,
    clock,
    project,
    calls,
    events,
    toasts: () => events.flatMap((e) => (e.type === 'toast' && e.level === 'error' ? [e.text] : [])),
    failure,
    gate,
    async create(body = {}) {
      const res = await t.call<Automation>('POST', '/api/automations', {
        projectId: project.id,
        name: 'Nightly triage',
        prompt: 'Look at new issues and label them.',
        schedule: every(5),
        useWorktree: false,
        model: null,
        effort: null,
        permissionMode: 'acceptEdits',
        ...body,
      });
      expect(res.status).toBe(200);
      return res.body;
    },
    stored: (id) => t.ctx.db.automations.require(id),
  };
  harness = h;
  return h;
}

describe('automation routes', () => {
  it('creates an automation with the documented starting state', async () => {
    const h = await setup();
    const created = await h.create();
    expect(created).toMatchObject({
      projectId: h.project.id,
      name: 'Nightly triage',
      prompt: 'Look at new issues and label them.',
      schedule: { type: 'interval', everyMinutes: 5 },
      enabled: true,
      useWorktree: false,
      model: null,
      effort: null,
      permissionMode: 'acceptEdits',
      createdAt: h.clock.t,
      lastRunAt: null,
      lastSessionId: null,
      runCount: 0,
      nextRunAt: h.clock.t + 5 * MIN,
    });
    expect(created.id).toMatch(/^aut_/);
    expect(h.events.some((e) => e.type === 'automation.upsert' && e.automation.id === created.id)).toBe(true);

    const list = await h.t.call<Automation[]>('GET', '/api/automations');
    expect(list.status).toBe(200);
    expect(list.body.map((a) => a.id)).toEqual([created.id]);
  });

  it('respects enabled: false and manual schedules on create', async () => {
    const h = await setup();
    expect((await h.create({ enabled: false })).nextRunAt).toBeNull();
    expect((await h.create({ schedule: { type: 'manual' } })).nextRunAt).toBeNull();
    const dailyOne = await h.create({ schedule: daily(9, 30, [3, 1, 3]) });
    expect(dailyOne.schedule).toEqual({ type: 'daily', hour: 9, minute: 30, weekdays: [1, 3] });
    expect(wall(dailyOne.nextRunAt)).toMatchObject({ date: 10, hour: 9, minute: 30 });
  });

  it('fills optional fields with defaults', async () => {
    const h = await setup();
    const res = await h.t.call<Automation>('POST', '/api/automations', {
      projectId: h.project.id,
      name: '  Short  ',
      prompt: 'Do the thing.',
      schedule: { type: 'manual', leftover: true },
    });
    expect(res.status).toBe(200);
    expect(res.body).toMatchObject({
      name: 'Short',
      enabled: true,
      useWorktree: false,
      model: null,
      effort: null,
      permissionMode: 'default',
      schedule: { type: 'manual' },
    });
    expect(Object.keys(res.body.schedule)).toEqual(['type']);
  });

  it('rejects invalid bodies', async () => {
    const h = await setup();
    const base = {
      projectId: h.project.id,
      name: 'Valid',
      prompt: 'Valid prompt',
      schedule: every(5),
      useWorktree: false,
      model: null,
      effort: null,
      permissionMode: 'default',
    };
    const bad: Record<string, unknown>[] = [
      { ...base, name: '' },
      { ...base, name: '   ' },
      { ...base, name: 'x'.repeat(81) },
      { ...base, prompt: '' },
      { ...base, prompt: '  \n ' },
      { ...base, schedule: every(4) },
      { ...base, schedule: every(10081) },
      { ...base, schedule: every(7.5) },
      { ...base, schedule: daily(24, 0) },
      { ...base, schedule: daily(-1, 0) },
      { ...base, schedule: daily(9, 60) },
      { ...base, schedule: daily(9, 0, []) },
      { ...base, schedule: daily(9, 0, [7]) },
      { ...base, schedule: daily(9, 0, [1.5]) },
      { ...base, schedule: { type: 'hourly' } },
      { ...base, schedule: { type: 'daily', hour: 9 } },
      { ...base, schedule: undefined },
      { ...base, effort: 'extreme' },
      { ...base, permissionMode: 'yolo' },
      { ...base, useWorktree: 'yes' },
      { ...base, enabled: 'true' },
    ];
    for (const body of bad) {
      const res = await h.t.call<{ error: { code: string; message: string } }>('POST', '/api/automations', body);
      expect(res.status, JSON.stringify(body)).toBe(400);
      expect(res.body.error.code).toBe('invalid_body');
    }
    // The boundaries themselves are fine.
    expect((await h.t.call('POST', '/api/automations', { ...base, name: 'x'.repeat(80) })).status).toBe(200);
    expect((await h.t.call('POST', '/api/automations', { ...base, schedule: every(10080) })).status).toBe(200);
    expect((await h.t.call('POST', '/api/automations', { ...base, schedule: daily(23, 59, [0, 6]) })).status).toBe(200);

    const unknownProject = await h.t.call<{ error: { code: string } }>('POST', '/api/automations', {
      ...base,
      projectId: 'prj_missing',
    });
    expect(unknownProject.status).toBe(400);
    expect(unknownProject.body.error.code).toBe('project_not_found');
  });

  it('refuses a worktree per run for a project that is not a git repository', async () => {
    const h = await setup();
    h.t.ctx.db.projects.update(h.project.id, { isGitRepo: false });
    const res = await h.t.call<{ error: { code: string } }>('POST', '/api/automations', {
      projectId: h.project.id,
      name: 'Needs git',
      prompt: 'Work in a worktree.',
      schedule: { type: 'manual' },
      useWorktree: true,
    });
    expect(res.status).toBe(400);
    expect(res.body.error.code).toBe('not_a_git_repo');
  });

  it('recomputes the next run only when the schedule or the enabled flag changes', async () => {
    const h = await setup();
    const created = await h.create();
    h.clock.t += 2 * MIN;

    const renamed = await h.t.call<Automation>('PATCH', `/api/automations/${created.id}`, {
      name: 'Renamed',
      prompt: 'A new prompt.',
      model: 'opus',
      effort: 'high',
      permissionMode: 'plan',
      useWorktree: true,
    });
    expect(renamed.status).toBe(200);
    expect(renamed.body).toMatchObject({
      name: 'Renamed',
      prompt: 'A new prompt.',
      model: 'opus',
      effort: 'high',
      permissionMode: 'plan',
      useWorktree: true,
      nextRunAt: created.nextRunAt,
    });

    const sameAgain = await h.t.call<Automation>('PATCH', `/api/automations/${created.id}`, { schedule: every(5) });
    expect(sameAgain.body.nextRunAt).toBe(created.nextRunAt);

    const rescheduled = await h.t.call<Automation>('PATCH', `/api/automations/${created.id}`, { schedule: every(60) });
    expect(rescheduled.body.schedule).toEqual({ type: 'interval', everyMinutes: 60 });
    expect(rescheduled.body.nextRunAt).toBe(h.clock.t + 60 * MIN);

    const toDaily = await h.t.call<Automation>('PATCH', `/api/automations/${created.id}`, { schedule: daily(7, 0) });
    expect(wall(toDaily.body.nextRunAt)).toMatchObject({ date: 11, hour: 7, minute: 0 });

    const disabled = await h.t.call<Automation>('PATCH', `/api/automations/${created.id}`, { enabled: false });
    expect(disabled.body).toMatchObject({ enabled: false, nextRunAt: null });

    const enabled = await h.t.call<Automation>('PATCH', `/api/automations/${created.id}`, { enabled: true });
    expect(enabled.body.enabled).toBe(true);
    expect(wall(enabled.body.nextRunAt)).toMatchObject({ date: 11, hour: 7, minute: 0 });

    const manual = await h.t.call<Automation>('PATCH', `/api/automations/${created.id}`, {
      schedule: { type: 'manual' },
    });
    expect(manual.body.nextRunAt).toBeNull();
  });

  it('rejects invalid updates and unknown ids', async () => {
    const h = await setup();
    const created = await h.create();
    const url = `/api/automations/${created.id}`;
    expect((await h.t.call('PATCH', url, { name: '' })).status).toBe(400);
    expect((await h.t.call('PATCH', url, { prompt: ' ' })).status).toBe(400);
    expect((await h.t.call('PATCH', url, { schedule: every(1) })).status).toBe(400);
    expect((await h.t.call('PATCH', url, { projectId: 'prj_other' })).status).toBe(400);
    expect((await h.t.call('PATCH', url, { projectId: h.project.id, name: 'Same project' })).status).toBe(200);
    expect((await h.t.call('PATCH', '/api/automations/aut_missing', { name: 'x' })).status).toBe(404);
    expect((await h.t.call('DELETE', '/api/automations/aut_missing')).status).toBe(404);
    expect((await h.t.call('POST', '/api/automations/aut_missing/run')).status).toBe(404);
    // Nothing above changed the stored record beyond the one valid rename.
    expect(h.stored(created.id)).toMatchObject({ name: 'Same project', prompt: created.prompt });
  });

  it('deletes an automation', async () => {
    const h = await setup();
    const created = await h.create();
    const res = await h.t.call('DELETE', `/api/automations/${created.id}`);
    expect(res).toEqual({ status: 200, body: { ok: true } });
    expect(h.t.ctx.db.automations.get(created.id)).toBeUndefined();
    expect(h.events.some((e) => e.type === 'automation.remove' && e.id === created.id)).toBe(true);
    expect((await h.t.call<Automation[]>('GET', '/api/automations')).body).toEqual([]);
  });

  it('requires the pairing token', async () => {
    const h = await setup();
    const res = await h.t.app.inject({ method: 'GET', url: '/api/automations', headers: { host: '127.0.0.1' } });
    expect(res.statusCode).toBe(401);
  });
});

describe('automation scheduler', () => {
  it('runs a due automation once and books the run', async () => {
    const h = await setup();
    const created = await h.create({ useWorktree: true, model: 'opus', effort: 'high' });

    await h.scheduler.tick();
    expect(h.calls).toHaveLength(0);

    h.clock.t += 5 * MIN;
    await h.scheduler.tick();
    expect(h.calls).toHaveLength(1);
    const call = h.calls[0];
    expect(call?.body).toEqual({
      projectId: h.project.id,
      prompt: 'Look at new issues and label them.',
      title: formatRunTitle('Nightly triage', h.clock.t),
      model: 'opus',
      effort: 'high',
      permissionMode: 'acceptEdits',
      newWorktree: true,
    });
    expect(call?.opts).toEqual({ origin: 'automation', automationId: created.id });

    const session = h.t.ctx.db.sessions.all()[0];
    expect(session).toMatchObject({ origin: 'automation', automationId: created.id });
    expect(h.stored(created.id)).toMatchObject({
      lastRunAt: h.clock.t,
      lastSessionId: session?.id,
      runCount: 1,
      nextRunAt: h.clock.t + 5 * MIN,
    });

    await h.scheduler.tick();
    h.clock.t += 4 * MIN;
    await h.scheduler.tick();
    expect(h.calls).toHaveLength(1);
  });

  it('runs in the main checkout unless a worktree is asked for', async () => {
    const h = await setup();
    await h.create({ useWorktree: false });
    h.clock.t += 5 * MIN;
    await h.scheduler.tick();
    expect(h.calls[0]?.body.newWorktree).toBeUndefined();
    expect(h.calls[0]?.body.workspaceId).toBeUndefined();
  });

  it('skips the slot while the previous session is still running or waiting', async () => {
    const h = await setup();
    const created = await h.create();
    h.clock.t += 5 * MIN;
    await h.scheduler.tick();
    expect(h.calls).toHaveLength(1);
    const sessionId = h.stored(created.id).lastSessionId ?? '';
    const firstRunAt = h.clock.t;

    // Still running when the next slot comes: no new session, the slot moves on.
    h.clock.t += 5 * MIN;
    await h.scheduler.tick();
    expect(h.calls).toHaveLength(1);
    expect(h.stored(created.id)).toMatchObject({
      runCount: 1,
      lastRunAt: firstRunAt,
      lastSessionId: sessionId,
      nextRunAt: h.clock.t + 5 * MIN,
    });

    // Blocked on the user counts as busy too.
    h.t.ctx.db.sessions.update(sessionId, { phase: 'waiting' });
    h.clock.t += 5 * MIN;
    await h.scheduler.tick();
    expect(h.calls).toHaveLength(1);
    expect(h.stored(created.id).nextRunAt).toBe(h.clock.t + 5 * MIN);

    // Once it has finished, the next slot runs again, and only once however long the wait was.
    h.t.ctx.db.sessions.update(sessionId, { phase: 'completed' });
    h.clock.t += 5 * MIN;
    await h.scheduler.tick();
    expect(h.calls).toHaveLength(2);
    expect(h.stored(created.id)).toMatchObject({ runCount: 2, lastRunAt: h.clock.t });
  });

  it('runs again when the last session no longer exists', async () => {
    const h = await setup();
    const created = await h.create();
    h.clock.t += 5 * MIN;
    await h.scheduler.tick();
    h.t.ctx.db.sessions.remove(h.stored(created.id).lastSessionId ?? '');
    h.clock.t += 5 * MIN;
    await h.scheduler.tick();
    expect(h.calls).toHaveLength(2);
  });

  it('catches up once after downtime, not once per missed slot', async () => {
    const h = await setup();
    const interval = await h.create({ name: 'Every five minutes' });
    const everyDay = await h.create({ name: 'Every morning', schedule: daily(9, 0) });
    expect(wall(everyDay.nextRunAt)).toMatchObject({ date: 10, hour: 9 });

    // The daemon was down for three days. A new scheduler over the same stored state is a restart.
    h.clock.t = local(2026, 5, 13, 12, 0);
    const restarted = new AutomationScheduler(h.t.ctx, { now: () => h.clock.t, tickMs: null });
    await restarted.tick();
    expect(h.calls.map((c) => c.opts?.automationId).sort()).toEqual([interval.id, everyDay.id].sort());
    expect(h.stored(interval.id)).toMatchObject({ runCount: 1, nextRunAt: h.clock.t + 5 * MIN });
    expect(h.stored(everyDay.id).runCount).toBe(1);
    expect(wall(h.stored(everyDay.id).nextRunAt)).toMatchObject({ date: 14, hour: 9, minute: 0 });

    for (const session of h.t.ctx.db.sessions.all()) h.t.ctx.db.sessions.update(session.id, { phase: 'idle' });
    await restarted.tick();
    await restarted.tick();
    expect(h.calls).toHaveLength(2);
  });

  it('never fires disabled or manual automations', async () => {
    const h = await setup();
    const manual = await h.create({ name: 'Manual', schedule: { type: 'manual' } });
    const disabled = await h.create({ name: 'Disabled', enabled: false });
    const disabledLater = await h.create({ name: 'Disabled later' });
    await h.t.call('PATCH', `/api/automations/${disabledLater.id}`, { enabled: false });

    for (let i = 0; i < 5; i++) {
      h.clock.t += 2 * DAY;
      await h.scheduler.tick();
    }
    expect(h.calls).toHaveLength(0);
    for (const id of [manual.id, disabled.id, disabledLater.id]) {
      expect(h.stored(id)).toMatchObject({ runCount: 0, nextRunAt: null, lastRunAt: null });
    }
  });

  it('gives a slot to an enabled automation that was stored without one', async () => {
    const h = await setup();
    const created = await h.create();
    h.t.ctx.db.automations.update(created.id, { nextRunAt: null });
    await h.scheduler.tick();
    expect(h.calls).toHaveLength(0);
    expect(h.stored(created.id).nextRunAt).toBe(h.clock.t + 5 * MIN);
  });

  it('runs a manual automation on request and returns the session', async () => {
    const h = await setup();
    const created = await h.create({ name: 'On demand', schedule: { type: 'manual' } });
    h.clock.t += 90 * MIN;

    const res = await h.t.call<Session>('POST', `/api/automations/${created.id}/run`);
    expect(res.status).toBe(200);
    expect(res.body).toMatchObject({ origin: 'automation', automationId: created.id });
    expect(res.body.title).toBe(formatRunTitle('On demand', h.clock.t));
    expect(h.calls).toHaveLength(1);
    expect(h.calls[0]?.opts).toEqual({ origin: 'automation', automationId: created.id });
    expect(h.stored(created.id)).toMatchObject({
      lastRunAt: h.clock.t,
      lastSessionId: res.body.id,
      runCount: 1,
      nextRunAt: null,
    });
  });

  it('runs on request even when disabled or while the last session is busy', async () => {
    const h = await setup();
    const created = await h.create({ enabled: false });
    expect((await h.t.call('POST', `/api/automations/${created.id}/run`)).status).toBe(200);
    expect((await h.t.call('POST', `/api/automations/${created.id}/run`)).status).toBe(200);
    expect(h.calls).toHaveLength(2);
    expect(h.stored(created.id)).toMatchObject({ runCount: 2, nextRunAt: null, enabled: false });
  });

  it('restarts the interval after a run on request', async () => {
    const h = await setup();
    const created = await h.create({ schedule: every(60) });
    h.clock.t += 50 * MIN;
    await h.t.call('POST', `/api/automations/${created.id}/run`);
    expect(h.stored(created.id).nextRunAt).toBe(h.clock.t + 60 * MIN);
  });

  it('reports a failed start with a toast and keeps going', async () => {
    const h = await setup();
    const broken = await h.create({ name: 'Broken' });
    const healthy = await h.create({ name: 'Healthy' });
    h.failure.check = (body) => (body.title?.startsWith('Broken') ? new Error('claude is not installed') : null);

    h.clock.t += 5 * MIN;
    await h.scheduler.tick();
    expect(h.toasts()).toEqual(['Automation "Broken" could not start: claude is not installed']);
    expect(h.stored(healthy.id)).toMatchObject({ runCount: 1, lastRunAt: h.clock.t });
    // The failed one waits for its next slot instead of retrying, and toasting, on every tick.
    expect(h.stored(broken.id)).toMatchObject({
      runCount: 0,
      lastRunAt: null,
      lastSessionId: null,
      nextRunAt: h.clock.t + 5 * MIN,
    });
    await h.scheduler.tick();
    expect(h.toasts()).toHaveLength(1);

    // The scheduler is still alive: once the cause is gone the next slot runs.
    h.failure.check = null;
    for (const session of h.t.ctx.db.sessions.all()) h.t.ctx.db.sessions.update(session.id, { phase: 'idle' });
    h.clock.t += 5 * MIN;
    await h.scheduler.tick();
    expect(h.stored(broken.id).runCount).toBe(1);
    expect(h.stored(healthy.id).runCount).toBe(2);
    expect(h.toasts()).toHaveLength(1);
  });

  it('survives a session service that is not there at all', async () => {
    const h = await setup();
    const created = await h.create();
    // What the registry hands out before the claude module has registered.
    h.t.ctx.services.sessions = new Proxy(
      {},
      {
        get() {
          throw new Error('Service "sessions" is not registered');
        },
      },
    ) as SessionService;
    h.clock.t += 5 * MIN;
    await expect(h.scheduler.tick()).resolves.toBeUndefined();
    expect(h.toasts()).toEqual(['Automation "Nightly triage" could not start: Service "sessions" is not registered']);
    expect(h.stored(created.id).runCount).toBe(0);
  });

  it('answers a failed run on request with an error and no toast', async () => {
    const h = await setup();
    const created = await h.create({ schedule: { type: 'manual' } });

    h.failure.check = () => new Error('spawn failed');
    const plain = await h.t.call<{ error: { code: string; message: string } }>(
      'POST',
      `/api/automations/${created.id}/run`,
    );
    expect(plain.status).toBe(500);
    expect(plain.body.error).toEqual({
      code: 'automation_start_failed',
      message: 'Automation could not start: spawn failed',
    });

    // An error the session service already shaped for HTTP passes through untouched.
    h.failure.check = () => conflict('Workspace is busy', 'workspace_busy');
    const shaped = await h.t.call<{ error: { code: string } }>('POST', `/api/automations/${created.id}/run`);
    expect(shaped.status).toBe(409);
    expect(shaped.body.error.code).toBe('workspace_busy');

    expect(h.toasts()).toEqual([]);
    expect(h.stored(created.id)).toMatchObject({ runCount: 0, lastRunAt: null, lastSessionId: null });
  });

  it('removes automations whose project is gone', async () => {
    const h = await setup();
    const other = h.t.ctx.db.projects.upsert(makeProject(h.t.dataDir, { id: 'prj_other', name: 'other' }));
    const kept = await h.create({ name: 'Kept' });
    const orphan = await h.create({ name: 'Orphan', projectId: other.id });

    h.t.ctx.db.projects.remove(other.id);
    const run = await h.t.call('POST', `/api/automations/${orphan.id}/run`);
    expect(run.status).toBe(404);

    h.clock.t += 5 * MIN;
    await h.scheduler.tick();
    expect(h.t.ctx.db.automations.get(orphan.id)).toBeUndefined();
    expect(h.events.some((e) => e.type === 'automation.remove' && e.id === orphan.id)).toBe(true);
    expect(h.t.ctx.db.automations.get(kept.id)).toBeDefined();
    // Only the surviving automation started a session.
    expect(h.calls.map((c) => c.opts?.automationId)).toEqual([kept.id]);
  });

  it('starts due automations one at a time, the most overdue first', async () => {
    const h = await setup();
    // Created in this order, but due at +30, +20 and +10 minutes.
    const dueLast = await h.create({ name: 'Every thirty', schedule: every(30) });
    const dueSecond = await h.create({ name: 'Every twenty', schedule: every(20) });
    const dueFirst = await h.create({ name: 'Every ten', schedule: every(10) });
    let active = 0;
    let peak = 0;
    h.gate.hold = async () => {
      active += 1;
      peak = Math.max(peak, active);
      await new Promise((resolve) => setTimeout(resolve, 5));
      active -= 1;
    };
    h.clock.t += 60 * MIN;
    await h.scheduler.tick();
    expect(h.calls.map((c) => c.opts?.automationId)).toEqual([dueFirst.id, dueSecond.id, dueLast.id]);
    expect(peak).toBe(1);
  });

  it('does not overlap itself or start the same automation twice', async () => {
    const h = await setup();
    const first = await h.create({ name: 'First' });
    const second = await h.create({ name: 'Second' });
    let release: () => void = () => {};
    const gate = new Promise<void>((resolve) => {
      release = resolve;
    });
    h.gate.hold = () => gate;

    h.clock.t += 5 * MIN;
    const running = h.scheduler.tick();
    // Returns at once and starts nothing: the first pass is still waiting for a session to start.
    await h.scheduler.tick();
    await h.scheduler.tick();
    expect(h.calls.map((c) => c.opts?.automationId)).toEqual([first.id]);

    // A run on request for the same automation is refused while it is starting.
    const manual = await h.t.call<{ error: { code: string } }>('POST', `/api/automations/${first.id}/run`);
    expect(manual.status).toBe(409);
    expect(manual.body.error.code).toBe('automation_starting');

    release();
    await running;
    expect(h.calls.map((c) => c.opts?.automationId)).toEqual([first.id, second.id]);
    expect(h.stored(first.id).runCount).toBe(1);
    expect(h.stored(second.id).runCount).toBe(1);
  });

  it('moves on when a session start hangs, without starting it twice', async () => {
    const h = await setup();
    const impatient = new AutomationScheduler(h.t.ctx, { now: () => h.clock.t, tickMs: null, startWaitMs: 20 });
    const stuck = await h.create({ name: 'Stuck' });
    const other = await h.create({ name: 'Other' });
    let release: () => void = () => {};
    const gate = new Promise<void>((resolve) => {
      release = resolve;
    });
    h.gate.hold = (body) => (body.title?.startsWith('Stuck') ? gate : null);

    h.clock.t += 5 * MIN;
    await impatient.tick(); // Gives up waiting for the first start after 20 ms and carries on.
    expect(h.calls.map((c) => c.opts?.automationId)).toEqual([stuck.id, other.id]);
    expect(h.stored(other.id).runCount).toBe(1);
    expect(h.stored(stuck.id).runCount).toBe(0);

    // Later passes leave the stuck one alone and keep serving the rest.
    h.t.ctx.db.sessions.update(h.stored(other.id).lastSessionId ?? '', { phase: 'idle' });
    h.clock.t += 5 * MIN;
    await impatient.tick();
    expect(h.calls.map((c) => c.opts?.automationId)).toEqual([stuck.id, other.id, other.id]);

    // The slow start is not lost: its run is booked when it finally settles.
    release();
    await new Promise((resolve) => setTimeout(resolve, 10));
    expect(h.stored(stuck.id)).toMatchObject({ runCount: 1, lastRunAt: h.clock.t });
    expect(h.stored(stuck.id).lastSessionId).toMatch(/^ses_/);
  });

  it('starts nothing more once it has been stopped', async () => {
    const h = await setup();
    const first = await h.create({ name: 'First' });
    await h.create({ name: 'Second' });
    let release: () => void = () => {};
    const gate = new Promise<void>((resolve) => {
      release = resolve;
    });
    h.gate.hold = (body) => (body.title?.startsWith('First') ? gate : null);

    h.clock.t += 5 * MIN;
    const running = h.scheduler.tick();
    h.scheduler.stop();
    await running; // Does not wait for the held start: shutdown must not hang on it.
    expect(h.calls.map((c) => c.opts?.automationId)).toEqual([first.id]);

    await h.scheduler.tick();
    expect(h.calls).toHaveLength(1);
    release();
    await new Promise((resolve) => setTimeout(resolve, 10));
    expect(h.calls).toHaveLength(1);
  });

  it('keeps the run when the automation is edited while its session starts', async () => {
    const h = await setup();
    const created = await h.create();
    let release: () => void = () => {};
    const gate = new Promise<void>((resolve) => {
      release = resolve;
    });
    h.gate.hold = () => gate;
    h.clock.t += 5 * MIN;
    const tick = h.scheduler.tick();
    await h.t.call('PATCH', `/api/automations/${created.id}`, { name: 'Edited meanwhile', schedule: every(30) });
    release();
    await tick;
    expect(h.stored(created.id)).toMatchObject({
      name: 'Edited meanwhile',
      runCount: 1,
      nextRunAt: h.clock.t + 30 * MIN,
    });
  });

  it('ticks on a timer after start and stops ticking after stop', async () => {
    const h = await setup({ tickMs: 10, realClock: true });
    const created = await h.create();
    const waitFor = async (check: () => boolean) => {
      const deadline = Date.now() + 3000;
      while (!check() && Date.now() < deadline) await new Promise((resolve) => setTimeout(resolve, 5));
    };

    h.t.ctx.db.automations.update(created.id, { nextRunAt: Date.now() - 1 });
    await waitFor(() => h.calls.length === 1);
    expect(h.calls).toHaveLength(1);
    await waitFor(() => h.stored(created.id).runCount === 1);

    await h.mod.stop?.(h.t.ctx);
    h.t.ctx.db.sessions.update(h.stored(created.id).lastSessionId ?? '', { phase: 'idle' });
    h.t.ctx.db.automations.update(created.id, { nextRunAt: Date.now() - 1 });
    await new Promise((resolve) => setTimeout(resolve, 80));
    expect(h.calls).toHaveLength(1);
  });
});
