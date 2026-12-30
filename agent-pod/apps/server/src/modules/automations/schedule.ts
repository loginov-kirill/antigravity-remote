import type { Automation, AutomationSchedule, EpochMs } from '@pod/protocol';

const MINUTE_MS = 60_000;
const MONTHS = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

/** The fields the schedule math depends on. */
export type ScheduleState = Pick<Automation, 'schedule' | 'enabled' | 'lastRunAt'>;

/** Weekday of a calendar date. Read at noon so a clock change at midnight cannot shift the answer. */
function weekdayOf(year: number, month: number, day: number): number {
  return new Date(year, month, day, 12).getDay();
}

/**
 * The first slot of `schedule` strictly after `after`, with no regard to run
 * history. Null when the schedule never fires by itself.
 *
 * Daily slots are built from local calendar fields, so the wall-clock time
 * stays put when the UTC offset changes. A time that does not exist on the
 * night clocks go forward runs at the shifted time on that day, and a time
 * that happens twice when clocks go back runs on its first occurrence only.
 */
export function nextSlotAfter(schedule: AutomationSchedule, after: EpochMs): EpochMs | null {
  if (schedule.type === 'manual') return null;
  if (schedule.type === 'interval') return after + schedule.everyMinutes * MINUTE_MS;

  const from = new Date(after);
  const year = from.getFullYear();
  const month = from.getMonth();
  const day = from.getDate();
  // Today plus a full week: enough to reach the same weekday again when today's slot has passed.
  for (let offset = 0; offset <= 8; offset++) {
    if (!schedule.weekdays.includes(weekdayOf(year, month, day + offset))) continue;
    const candidate = new Date(year, month, day + offset, schedule.hour, schedule.minute, 0, 0).getTime();
    if (candidate > after) return candidate;
  }
  return null;
}

/**
 * When an automation should fire next, or null when it should not fire on
 * its own (manual or disabled). Pure: the clock is the `now` argument.
 *
 * An interval counts from the last run, so a slot missed while the daemon
 * was down lands in the past and fires exactly once on the next tick.
 */
export function computeNextRunAt(automation: ScheduleState, now: EpochMs = Date.now()): EpochMs | null {
  if (!automation.enabled) return null;
  const { schedule } = automation;
  if (schedule.type === 'interval') return nextSlotAfter(schedule, automation.lastRunAt ?? now);
  return nextSlotAfter(schedule, now);
}

/** Order-insensitive comparison, used to tell a real schedule change from a resubmitted one. */
export function sameSchedule(a: AutomationSchedule, b: AutomationSchedule): boolean {
  if (a.type === 'interval' && b.type === 'interval') return a.everyMinutes === b.everyMinutes;
  if (a.type === 'daily' && b.type === 'daily') {
    const days = (s: typeof a) => [...new Set(s.weekdays)].sort((x, y) => x - y).join(',');
    return a.hour === b.hour && a.minute === b.minute && days(a) === days(b);
  }
  return a.type === b.type;
}

/** Session title for one run: the automation name plus a short local date and time. */
export function formatRunTitle(name: string, now: EpochMs): string {
  const d = new Date(now);
  const two = (n: number) => String(n).padStart(2, '0');
  return `${name}, ${MONTHS[d.getMonth()]} ${d.getDate()} ${two(d.getHours())}:${two(d.getMinutes())}`;
}
