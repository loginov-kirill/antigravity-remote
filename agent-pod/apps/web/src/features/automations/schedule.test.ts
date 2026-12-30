import { describe, expect, it } from 'vitest';
import {
  describeWeekdays,
  draftFromSchedule,
  formatClock,
  groupAutomations,
  intervalToMinutes,
  intervalToWords,
  minutesToInterval,
  nextRunText,
  normalizeWeekdays,
  parseClock,
  promptPreview,
  relativeFuture,
  runCountText,
  sameWeekdays,
  scheduleFromDraft,
  scheduleToWords,
  toggleWeekday,
  validateAutomation,
  REMOVED_PROJECT,
  type ScheduleDraft,
} from './schedule.ts';
import type { Automation } from '@pod/protocol';

const MIN = 60_000;
const HOUR = 60 * MIN;

describe('scheduleToWords', () => {
  it('names a manual schedule', () => {
    expect(scheduleToWords({ type: 'manual' })).toBe('Manual');
  });

  it('reads intervals in the largest unit that fits', () => {
    expect(scheduleToWords({ type: 'interval', everyMinutes: 5 })).toBe('Every 5 minutes');
    expect(scheduleToWords({ type: 'interval', everyMinutes: 60 })).toBe('Every hour');
    expect(scheduleToWords({ type: 'interval', everyMinutes: 120 })).toBe('Every 2 hours');
    expect(scheduleToWords({ type: 'interval', everyMinutes: 90 })).toBe('Every 1h 30m');
    expect(scheduleToWords({ type: 'interval', everyMinutes: 1440 })).toBe('Every day');
    expect(scheduleToWords({ type: 'interval', everyMinutes: 2880 })).toBe('Every 2 days');
  });

  it('reads a daily schedule with its days', () => {
    expect(scheduleToWords({ type: 'daily', hour: 9, minute: 0, weekdays: [1, 2, 3, 4, 5] })).toBe(
      'Daily at 09:00 · Mon to Fri',
    );
    expect(scheduleToWords({ type: 'daily', hour: 18, minute: 5, weekdays: [0, 1, 2, 3, 4, 5, 6] })).toBe(
      'Daily at 18:05',
    );
    expect(scheduleToWords({ type: 'daily', hour: 7, minute: 30, weekdays: [0, 6] })).toBe('Daily at 07:30 · Weekends');
    expect(scheduleToWords({ type: 'daily', hour: 7, minute: 30, weekdays: [5, 1, 3] })).toBe(
      'Daily at 07:30 · Mon, Wed, Fri',
    );
  });
});

describe('intervalToWords', () => {
  it('never reads zero', () => {
    expect(intervalToWords(0)).toBe('Every minute');
  });
});

describe('describeWeekdays', () => {
  it('returns null for every day', () => {
    expect(describeWeekdays([0, 1, 2, 3, 4, 5, 6])).toBeNull();
  });

  it('collapses a run of three or more days in Monday-first order', () => {
    expect(describeWeekdays([2, 3, 4])).toBe('Tue to Thu');
    // Friday, Saturday, Sunday are neighbors when the week starts on Monday.
    expect(describeWeekdays([0, 5, 6])).toBe('Fri to Sun');
  });

  it('lists short or broken sets', () => {
    expect(describeWeekdays([1, 2])).toBe('Mon, Tue');
    expect(describeWeekdays([0, 1])).toBe('Mon, Sun');
    expect(describeWeekdays([])).toBe('No days');
  });
});

describe('weekday sets', () => {
  it('normalizes to sorted unique valid days', () => {
    expect(normalizeWeekdays([5, 1, 1, 9, -1, 2.5, 0])).toEqual([0, 1, 5]);
  });

  it('toggles a day on and off', () => {
    expect(toggleWeekday([1, 2], 0)).toEqual([0, 1, 2]);
    expect(toggleWeekday([0, 1, 2], 1)).toEqual([0, 2]);
    expect(toggleWeekday([3], 3)).toEqual([]);
  });

  it('compares sets without regard to order', () => {
    expect(sameWeekdays([5, 4, 3, 2, 1], [1, 2, 3, 4, 5])).toBe(true);
    expect(sameWeekdays([1, 2], [1, 3])).toBe(false);
  });
});

describe('clock text', () => {
  it('pads to two digits', () => {
    expect(formatClock(9, 5)).toBe('09:05');
  });

  it('parses the shapes a time field produces', () => {
    expect(parseClock('09:05')).toEqual({ hour: 9, minute: 5 });
    expect(parseClock('9:05')).toEqual({ hour: 9, minute: 5 });
    expect(parseClock('23:59:00')).toEqual({ hour: 23, minute: 59 });
  });

  it('rejects anything that is not a time of day', () => {
    expect(parseClock('')).toBeNull();
    expect(parseClock('24:00')).toBeNull();
    expect(parseClock('12:60')).toBeNull();
    expect(parseClock('noon')).toBeNull();
  });
});

describe('interval conversions', () => {
  it('converts hours to minutes', () => {
    expect(intervalToMinutes(2, 'hours')).toBe(120);
    expect(intervalToMinutes(45, 'minutes')).toBe(45);
  });

  it('shows whole hours as hours and the rest as minutes', () => {
    expect(minutesToInterval(120)).toEqual({ amount: 2, unit: 'hours' });
    expect(minutesToInterval(60)).toEqual({ amount: 1, unit: 'hours' });
    expect(minutesToInterval(90)).toEqual({ amount: 90, unit: 'minutes' });
    expect(minutesToInterval(30)).toEqual({ amount: 30, unit: 'minutes' });
  });

  it('round-trips through the editor', () => {
    for (const everyMinutes of [5, 30, 60, 90, 120, 1440]) {
      const result = scheduleFromDraft(draftFromSchedule({ type: 'interval', everyMinutes }));
      expect(result).toEqual({ ok: true, schedule: { type: 'interval', everyMinutes } });
    }
  });
});

describe('scheduleFromDraft', () => {
  const draft = (over: Partial<ScheduleDraft>): ScheduleDraft => ({ ...draftFromSchedule(null), ...over });

  it('starts a new automation on weekday mornings', () => {
    expect(scheduleFromDraft(draftFromSchedule(null))).toEqual({
      ok: true,
      schedule: { type: 'daily', hour: 9, minute: 0, weekdays: [1, 2, 3, 4, 5] },
    });
  });

  it('builds a manual schedule whatever the other fields hold', () => {
    expect(scheduleFromDraft(draft({ type: 'manual', amount: 'x', weekdays: [] }))).toEqual({
      ok: true,
      schedule: { type: 'manual' },
    });
  });

  it('enforces the five minute minimum', () => {
    expect(scheduleFromDraft(draft({ type: 'interval', amount: '4', unit: 'minutes' }))).toMatchObject({
      ok: false,
      field: 'interval',
    });
    expect(scheduleFromDraft(draft({ type: 'interval', amount: '5', unit: 'minutes' }))).toEqual({
      ok: true,
      schedule: { type: 'interval', everyMinutes: 5 },
    });
  });

  it('rejects intervals that are not whole numbers or run past a week', () => {
    for (const amount of ['', 'abc', '1.5', '-3']) {
      expect(scheduleFromDraft(draft({ type: 'interval', amount, unit: 'hours' }))).toMatchObject({
        ok: false,
        field: 'interval',
      });
    }
    expect(scheduleFromDraft(draft({ type: 'interval', amount: '169', unit: 'hours' }))).toMatchObject({ ok: false });
    expect(scheduleFromDraft(draft({ type: 'interval', amount: '168', unit: 'hours' }))).toMatchObject({ ok: true });
  });

  it('needs a time and at least one day for a daily schedule', () => {
    expect(scheduleFromDraft(draft({ type: 'daily', time: '' }))).toMatchObject({ ok: false, field: 'time' });
    expect(scheduleFromDraft(draft({ type: 'daily', weekdays: [] }))).toMatchObject({ ok: false, field: 'weekdays' });
  });

  it('stores weekdays sorted and without repeats', () => {
    expect(scheduleFromDraft(draft({ type: 'daily', time: '18:30', weekdays: [5, 0, 5, 2] }))).toEqual({
      ok: true,
      schedule: { type: 'daily', hour: 18, minute: 30, weekdays: [0, 2, 5] },
    });
  });

  it('round-trips a daily schedule', () => {
    const schedule = { type: 'daily', hour: 6, minute: 45, weekdays: [0, 6] } as const;
    expect(scheduleFromDraft(draftFromSchedule({ ...schedule, weekdays: [...schedule.weekdays] }))).toEqual({
      ok: true,
      schedule: { ...schedule, weekdays: [0, 6] },
    });
  });
});

describe('validateAutomation', () => {
  const valid = { projectId: 'p', name: 'Nightly check', prompt: 'Check the dependencies', schedule: draftFromSchedule(null) };

  it('accepts a complete draft', () => {
    expect(validateAutomation(valid)).toEqual({});
  });

  it('reports every missing field at once', () => {
    const errors = validateAutomation({
      projectId: null,
      name: '  ',
      prompt: '\n',
      schedule: { ...draftFromSchedule(null), weekdays: [] },
    });
    expect(Object.keys(errors).sort()).toEqual(['name', 'project', 'prompt', 'weekdays']);
  });

  it('limits the name length', () => {
    expect(validateAutomation({ ...valid, name: 'x'.repeat(81) }).name).toBeDefined();
    expect(validateAutomation({ ...valid, name: 'x'.repeat(80) }).name).toBeUndefined();
  });
});

describe('relativeFuture', () => {
  const now = 1_000_000_000;

  it('reads minutes, hours and days', () => {
    expect(relativeFuture(now + 35 * MIN, now)).toBe('in 35m');
    expect(relativeFuture(now + 2 * HOUR + 5 * MIN, now)).toBe('in 2h 5m');
    expect(relativeFuture(now + 2 * HOUR, now)).toBe('in 2h');
    expect(relativeFuture(now + 9 * HOUR + 20 * MIN, now)).toBe('in 9h');
    expect(relativeFuture(now + 3 * 24 * HOUR + HOUR, now)).toBe('in 3d');
  });

  it('reads anything due or overdue as now', () => {
    expect(relativeFuture(now + 20_000, now)).toBe('now');
    expect(relativeFuture(now - HOUR, now)).toBe('now');
  });
});

describe('nextRunText', () => {
  const now = 5_000_000;
  const interval = { type: 'interval', everyMinutes: 60 } as const;

  it('says paused when the automation is off', () => {
    expect(nextRunText({ enabled: false, schedule: interval, nextRunAt: now + HOUR }, now)).toBe('Paused');
  });

  it('gives the next run as a relative time', () => {
    expect(nextRunText({ enabled: true, schedule: interval, nextRunAt: now + 35 * MIN }, now)).toBe('Next run in 35m');
  });

  it('flags a run that is due', () => {
    expect(nextRunText({ enabled: true, schedule: interval, nextRunAt: now - MIN }, now)).toBe('Due now');
  });

  it('handles schedules that never fire by themselves', () => {
    expect(nextRunText({ enabled: true, schedule: { type: 'manual' }, nextRunAt: null }, now)).toBe('On demand');
    expect(nextRunText({ enabled: true, schedule: interval, nextRunAt: null }, now)).toBe('Not scheduled');
  });
});

describe('card texts', () => {
  it('counts runs', () => {
    expect(runCountText(0)).toBe('Never run');
    expect(runCountText(1)).toBe('1 run');
    expect(runCountText(12)).toBe('12 runs');
  });

  it('previews the first line that has text', () => {
    expect(promptPreview('\n\n  Check open pull requests  \nand summarize')).toBe('Check open pull requests');
    expect(promptPreview('   ')).toBe('');
  });
});

describe('groupAutomations', () => {
  const automation = (id: string, projectId: string, name: string, createdAt = 0): Automation => ({
    id,
    projectId,
    name,
    prompt: 'Do the thing',
    schedule: { type: 'manual' },
    enabled: true,
    useWorktree: false,
    model: null,
    effort: null,
    permissionMode: 'acceptEdits',
    createdAt,
    lastRunAt: null,
    nextRunAt: null,
    lastSessionId: null,
    runCount: 0,
  });
  const projects = { web: { name: 'web' }, api: { name: 'API' } };

  it('is empty for no automations', () => {
    expect(groupAutomations([], projects)).toEqual([]);
  });

  it('groups by project, with projects and automations in name order', () => {
    const groups = groupAutomations(
      [automation('1', 'web', 'nightly check'), automation('2', 'api', 'Summary'), automation('3', 'web', 'Cleanup')],
      projects,
    );
    expect(groups.map((g) => g.name)).toEqual(['API', 'web']);
    expect(groups[1]?.automations.map((a) => a.name)).toEqual(['Cleanup', 'nightly check']);
    expect(groups.every((g) => !g.missing)).toBe(true);
  });

  it('keeps the older automation first when two share a name', () => {
    const groups = groupAutomations([automation('new', 'web', 'Check', 20), automation('old', 'web', 'check', 10)], projects);
    expect(groups[0]?.automations.map((a) => a.id)).toEqual(['old', 'new']);
  });

  it('puts automations of a removed project last', () => {
    const groups = groupAutomations([automation('1', 'gone', 'Orphan'), automation('2', 'web', 'Check')], projects);
    expect(groups.map((g) => g.name)).toEqual(['web', REMOVED_PROJECT]);
    expect(groups[1]?.missing).toBe(true);
  });
});
