import type { Automation, AutomationSchedule, EpochMs } from '@pod/protocol';

/**
 * Pure schedule logic for the automations screen and its editor: turning a
 * schedule into words, converting between the stored shape and what the form
 * fields hold, and validating a draft before it is saved.
 */

/** The daemon rejects anything outside this range. */
export const MIN_INTERVAL_MINUTES = 5;
export const MAX_INTERVAL_MINUTES = 7 * 24 * 60;
export const MAX_NAME_LENGTH = 80;

/** Weekday numbers follow `Date.getDay()`: 0 is Sunday. */
export const EVERY_DAY: readonly number[] = [0, 1, 2, 3, 4, 5, 6];
export const WEEKDAYS: readonly number[] = [1, 2, 3, 4, 5];

/** Chips in the order people read a week: Monday first. */
export const DAY_CHIPS: readonly { day: number; short: string; long: string }[] = [
  { day: 1, short: 'Mon', long: 'Monday' },
  { day: 2, short: 'Tue', long: 'Tuesday' },
  { day: 3, short: 'Wed', long: 'Wednesday' },
  { day: 4, short: 'Thu', long: 'Thursday' },
  { day: 5, short: 'Fri', long: 'Friday' },
  { day: 6, short: 'Sat', long: 'Saturday' },
  { day: 0, short: 'Sun', long: 'Sunday' },
];

const two = (n: number) => String(n).padStart(2, '0');

/** Valid weekday numbers only, without repeats, ascending (the shape the daemon stores). */
export function normalizeWeekdays(days: readonly number[]): number[] {
  return [...new Set(days.filter((d) => Number.isInteger(d) && d >= 0 && d <= 6))].sort((a, b) => a - b);
}

export function toggleWeekday(days: readonly number[], day: number): number[] {
  return days.includes(day) ? normalizeWeekdays(days.filter((d) => d !== day)) : normalizeWeekdays([...days, day]);
}

export function sameWeekdays(a: readonly number[], b: readonly number[]): boolean {
  return normalizeWeekdays(a).join(',') === normalizeWeekdays(b).join(',');
}

/**
 * A set of weekdays in words. Null means every day, which needs no qualifier.
 * "Mon to Fri", "Weekends", "Tue to Thu", "Mon, Wed, Fri".
 */
export function describeWeekdays(days: readonly number[]): string | null {
  const set = new Set(normalizeWeekdays(days));
  if (set.size === 7) return null;
  if (set.size === 0) return 'No days';
  if (sameWeekdays(days, WEEKDAYS)) return 'Mon to Fri';
  if (sameWeekdays(days, [0, 6])) return 'Weekends';
  const picked = DAY_CHIPS.filter((chip) => set.has(chip.day));
  const positions = picked.map((chip) => DAY_CHIPS.indexOf(chip));
  const first = positions[0] ?? 0;
  const contiguous = positions.every((position, index) => position === first + index);
  if (contiguous && picked.length >= 3) return `${picked[0]!.short} to ${picked[picked.length - 1]!.short}`;
  return picked.map((chip) => chip.short).join(', ');
}

/** "09:05" */
export function formatClock(hour: number, minute: number): string {
  return `${two(hour)}:${two(minute)}`;
}

/** Reads "9:05", "09:05" and "09:05:00". Null when it is not a time of day. */
export function parseClock(text: string): { hour: number; minute: number } | null {
  const match = /^(\d{1,2}):(\d{2})(?::\d{2})?$/.exec(text.trim());
  if (!match) return null;
  const hour = Number(match[1]);
  const minute = Number(match[2]);
  if (hour > 23 || minute > 59) return null;
  return { hour, minute };
}

/** "Every 30 minutes", "Every hour", "Every 2 hours", "Every 1h 30m", "Every day". */
export function intervalToWords(everyMinutes: number): string {
  const minutes = Math.max(1, Math.round(everyMinutes));
  if (minutes % 1440 === 0) return minutes === 1440 ? 'Every day' : `Every ${minutes / 1440} days`;
  if (minutes % 60 === 0) return minutes === 60 ? 'Every hour' : `Every ${minutes / 60} hours`;
  if (minutes > 60) return `Every ${Math.floor(minutes / 60)}h ${minutes % 60}m`;
  return minutes === 1 ? 'Every minute' : `Every ${minutes} minutes`;
}

/** "Every 2 hours", "Daily at 09:00 · Mon to Fri", "Manual". */
export function scheduleToWords(schedule: AutomationSchedule): string {
  if (schedule.type === 'manual') return 'Manual';
  if (schedule.type === 'interval') return intervalToWords(schedule.everyMinutes);
  const days = describeWeekdays(schedule.weekdays);
  const at = `Daily at ${formatClock(schedule.hour, schedule.minute)}`;
  return days ? `${at} · ${days}` : at;
}

// ---------------------------------------------------------------------------
// Interval field: a number plus a unit
// ---------------------------------------------------------------------------

export type IntervalUnit = 'minutes' | 'hours';

export function intervalToMinutes(amount: number, unit: IntervalUnit): number {
  return Math.round(amount * (unit === 'hours' ? 60 : 1));
}

/** Whole hours read as hours, everything else as minutes. */
export function minutesToInterval(everyMinutes: number): { amount: number; unit: IntervalUnit } {
  if (everyMinutes >= 60 && everyMinutes % 60 === 0) return { amount: everyMinutes / 60, unit: 'hours' };
  return { amount: everyMinutes, unit: 'minutes' };
}

// ---------------------------------------------------------------------------
// The schedule editor's form state
// ---------------------------------------------------------------------------

export interface ScheduleDraft {
  type: AutomationSchedule['type'];
  /** Raw text of the interval number, so a half-typed value is not lost. */
  amount: string;
  unit: IntervalUnit;
  /** "HH:MM", the value of a time field. */
  time: string;
  weekdays: number[];
}

export const DEFAULT_SCHEDULE_DRAFT: ScheduleDraft = {
  type: 'daily',
  amount: '2',
  unit: 'hours',
  time: '09:00',
  weekdays: [...WEEKDAYS],
};

/** Fill the editor from a stored schedule. Fields of the other schedule types keep their defaults. */
export function draftFromSchedule(schedule: AutomationSchedule | null | undefined): ScheduleDraft {
  if (!schedule) return { ...DEFAULT_SCHEDULE_DRAFT, weekdays: [...DEFAULT_SCHEDULE_DRAFT.weekdays] };
  const draft: ScheduleDraft = { ...DEFAULT_SCHEDULE_DRAFT, weekdays: [...DEFAULT_SCHEDULE_DRAFT.weekdays], type: schedule.type };
  if (schedule.type === 'interval') {
    const { amount, unit } = minutesToInterval(schedule.everyMinutes);
    draft.amount = String(amount);
    draft.unit = unit;
  } else if (schedule.type === 'daily') {
    draft.time = formatClock(schedule.hour, schedule.minute);
    draft.weekdays = normalizeWeekdays(schedule.weekdays);
  }
  return draft;
}

export type ScheduleField = 'interval' | 'time' | 'weekdays';

export type ScheduleResult =
  | { ok: true; schedule: AutomationSchedule }
  | { ok: false; field: ScheduleField; message: string };

/** Turn the editor state into a schedule, or say which field is wrong. */
export function scheduleFromDraft(draft: ScheduleDraft): ScheduleResult {
  if (draft.type === 'manual') return { ok: true, schedule: { type: 'manual' } };

  if (draft.type === 'interval') {
    const text = draft.amount.trim();
    if (!/^\d+$/.test(text)) return { ok: false, field: 'interval', message: 'Enter a whole number' };
    const everyMinutes = intervalToMinutes(Number(text), draft.unit);
    if (everyMinutes < MIN_INTERVAL_MINUTES) {
      return { ok: false, field: 'interval', message: `The shortest interval is ${MIN_INTERVAL_MINUTES} minutes` };
    }
    if (everyMinutes > MAX_INTERVAL_MINUTES) {
      return { ok: false, field: 'interval', message: 'The longest interval is 7 days' };
    }
    return { ok: true, schedule: { type: 'interval', everyMinutes } };
  }

  const clock = parseClock(draft.time);
  if (!clock) return { ok: false, field: 'time', message: 'Pick a time of day' };
  const weekdays = normalizeWeekdays(draft.weekdays);
  if (!weekdays.length) return { ok: false, field: 'weekdays', message: 'Pick at least one day' };
  return { ok: true, schedule: { type: 'daily', hour: clock.hour, minute: clock.minute, weekdays } };
}

// ---------------------------------------------------------------------------
// The whole form
// ---------------------------------------------------------------------------

export interface AutomationDraft {
  projectId: string | null;
  name: string;
  prompt: string;
  schedule: ScheduleDraft;
}

export type AutomationField = 'project' | 'name' | 'prompt' | ScheduleField;
export type AutomationErrors = Partial<Record<AutomationField, string>>;

/** Everything wrong with a draft, by field. An empty object means it can be saved. */
export function validateAutomation(draft: AutomationDraft): AutomationErrors {
  const errors: AutomationErrors = {};
  if (!draft.projectId) errors.project = 'Choose a project';
  const name = draft.name.trim();
  if (!name) errors.name = 'Give it a name';
  else if (name.length > MAX_NAME_LENGTH) errors.name = `Keep the name under ${MAX_NAME_LENGTH} characters`;
  if (!draft.prompt.trim()) errors.prompt = 'Write the prompt the session starts with';
  const schedule = scheduleFromDraft(draft.schedule);
  if (!schedule.ok) errors[schedule.field] = schedule.message;
  return errors;
}

// ---------------------------------------------------------------------------
// Card texts
// ---------------------------------------------------------------------------

/** "in 35m", "in 2h 5m", "in 9h", "in 3d". Times that already passed read "now". */
export function relativeFuture(ts: EpochMs, now: EpochMs = Date.now()): string {
  const minutes = Math.round((ts - now) / 60_000);
  if (minutes <= 0) return 'now';
  if (minutes < 60) return `in ${minutes}m`;
  const hours = Math.floor(minutes / 60);
  if (hours < 24) {
    const rest = minutes % 60;
    // Past a few hours the minutes are noise.
    return rest && hours < 6 ? `in ${hours}h ${rest}m` : `in ${hours}h`;
  }
  return `in ${Math.floor(hours / 24)}d`;
}

/** When an automation fires next, in the words the card shows. */
export function nextRunText(
  automation: Pick<Automation, 'enabled' | 'schedule' | 'nextRunAt'>,
  now: EpochMs = Date.now(),
): string {
  if (!automation.enabled) return 'Paused';
  if (automation.schedule.type === 'manual') return 'On demand';
  if (automation.nextRunAt === null) return 'Not scheduled';
  const when = relativeFuture(automation.nextRunAt, now);
  return when === 'now' ? 'Due now' : `Next run ${when}`;
}

/** "Never run", "1 run", "12 runs". */
export function runCountText(count: number): string {
  if (count <= 0) return 'Never run';
  return count === 1 ? '1 run' : `${count} runs`;
}

/** The first line of a prompt that has any text, for the one-line preview. */
export function promptPreview(prompt: string): string {
  for (const line of prompt.split('\n')) {
    const clean = line.trim();
    if (clean) return clean;
  }
  return '';
}

// ---------------------------------------------------------------------------
// Grouping
// ---------------------------------------------------------------------------

export interface AutomationGroup {
  projectId: string;
  /** Project name, or a stand-in when the project was removed. */
  name: string;
  missing: boolean;
  automations: Automation[];
}

export const REMOVED_PROJECT = 'Removed project';

/** Automations by project: projects by name, removed ones last, automations by name inside. */
export function groupAutomations(
  automations: readonly Automation[],
  projects: Readonly<Record<string, { name: string } | undefined>>,
): AutomationGroup[] {
  const groups = new Map<string, AutomationGroup>();
  for (const automation of automations) {
    let group = groups.get(automation.projectId);
    if (!group) {
      const project = projects[automation.projectId];
      group = { projectId: automation.projectId, name: project?.name ?? REMOVED_PROJECT, missing: !project, automations: [] };
      groups.set(automation.projectId, group);
    }
    group.automations.push(automation);
  }
  const compare = (a: string, b: string) => a.localeCompare(b, undefined, { sensitivity: 'base' });
  for (const group of groups.values()) {
    group.automations.sort((a, b) => compare(a.name, b.name) || a.createdAt - b.createdAt);
  }
  return [...groups.values()].sort((a, b) => Number(a.missing) - Number(b.missing) || compare(a.name, b.name));
}
