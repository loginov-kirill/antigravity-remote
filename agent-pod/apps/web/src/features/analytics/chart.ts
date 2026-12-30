import type { AnalyticsDay } from '@pod/protocol';

/**
 * Pure helpers for the analytics charts: axis scales, tick selection, bar
 * geometry and the number formats the axes and tooltips use.
 */

export type Measure = 'tokens' | 'cost';

/** Floating point steps like 0.1 * 3 pick up noise in the last digits. */
function tidy(value: number): number {
  return Number(value.toPrecision(12));
}

/**
 * A step of 1, 2, 2.5 or 5 times a power of ten that splits `max` into about
 * `target` intervals. With `integer`, never below 1 (counts have no halves).
 */
export function niceStep(max: number, target = 4, integer = false): number {
  if (!(max > 0) || !Number.isFinite(max)) return 1;
  const raw = max / Math.max(1, target);
  const power = 10 ** Math.floor(Math.log10(raw));
  const fraction = raw / power;
  const nice = fraction <= 1 ? 1 : fraction <= 2 ? 2 : fraction <= 2.5 ? 2.5 : fraction <= 5 ? 5 : 10;
  const step = tidy(nice * power);
  if (!integer) return step;
  // 2.5 is the only candidate with a fraction once the power is at least 1.
  return Math.max(1, step === 2.5 ? 5 : Math.ceil(step));
}

export interface AxisScale {
  /** Top of the axis: the first tick at or above the largest value. */
  max: number;
  step: number;
  /** From zero up to `max`, inclusive. */
  ticks: number[];
}

/** A zero-based axis with round ticks that covers `max`. */
export function niceScale(max: number, target = 4, integer = false): AxisScale {
  if (!(max > 0) || !Number.isFinite(max)) return { max: 1, step: 1, ticks: [0] };
  const step = niceStep(max, target, integer);
  const count = Math.max(1, Math.ceil(tidy(max / step)));
  const ticks: number[] = [];
  for (let i = 0; i <= count; i++) ticks.push(tidy(i * step));
  return { max: tidy(count * step), step, ticks };
}

/** Map a value on a zero-based axis to a height in pixels. */
export function barHeight(value: number, axisMax: number, plotHeight: number): number {
  if (!(axisMax > 0) || !(value > 0)) return 0;
  return Math.min(plotHeight, (value / axisMax) * plotHeight);
}

export interface BarLayout {
  /** Width of the slot each bar sits in. */
  band: number;
  /** Width of the bar itself: capped, with air left in the slot. */
  bar: number;
  /** Left edge of bar `index`, measured from the left of the plot. */
  x(index: number): number;
  /** Center of slot `index`. */
  center(index: number): number;
}

/** Evenly spaced bars across `width`. Bars stay thin and never touch. */
export function barLayout(count: number, width: number, maxBar = 24, gap = 2): BarLayout {
  const band = count > 0 ? Math.max(0, width) / count : 0;
  const bar = Math.max(1, Math.min(maxBar, band - gap, band * 0.72));
  return {
    band,
    bar,
    x: (index) => index * band + (band - bar) / 2,
    center: (index) => index * band + band / 2,
  };
}

/** The slot a horizontal position falls into, clamped to the valid range. */
export function indexAt(x: number, count: number, width: number): number {
  if (count <= 0 || !(width > 0)) return -1;
  return Math.min(count - 1, Math.max(0, Math.floor((x / width) * count)));
}

/**
 * Which slots get an axis label when only `maxLabels` fit. Evenly spaced and
 * anchored on the last slot, because the most recent day matters most.
 */
export function labelIndexes(count: number, maxLabels: number): number[] {
  if (count <= 0 || maxLabels <= 0) return [];
  if (count <= maxLabels) return Array.from({ length: count }, (_, i) => i);
  const every = Math.ceil(count / maxLabels);
  const picked: number[] = [];
  for (let i = count - 1; i >= 0; i -= every) picked.push(i);
  return picked.reverse();
}

/** An SVG path for a bar with a rounded top and a square base, sitting on `baseline`. */
export function barPath(x: number, baseline: number, width: number, height: number, radius = 4): string {
  const r = Math.max(0, Math.min(radius, width / 2, height));
  const top = baseline - height;
  const right = x + width;
  return [
    `M${round(x)},${round(baseline)}`,
    `V${round(top + r)}`,
    `Q${round(x)},${round(top)} ${round(x + r)},${round(top)}`,
    `H${round(right - r)}`,
    `Q${round(right)},${round(top)} ${round(right)},${round(top + r)}`,
    `V${round(baseline)}`,
    'Z',
  ].join(' ');
}

function round(value: number): number {
  return Math.round(value * 100) / 100;
}

// ---------------------------------------------------------------------------
// Values
// ---------------------------------------------------------------------------

/** Tokens of one day. The daily record has no cache-creation count, so the day total leaves it out. */
export function dayTokens(day: AnalyticsDay): number {
  return day.inputTokens + day.outputTokens + day.cacheReadTokens;
}

export function dayValue(day: AnalyticsDay, measure: Measure): number {
  return measure === 'cost' ? day.costUsd : dayTokens(day);
}

/** Share of `max` as a percentage for a proportional bar. Small non-zero values stay visible. */
export function sharePercent(value: number, max: number, floor = 1.5): number {
  if (!(max > 0) || !(value > 0)) return 0;
  return Math.min(100, Math.max(floor, (value / max) * 100));
}

/** Fill level of a heat cell, 0 to 1. Any activity is told apart from none. */
export function heatLevel(value: number, max: number, floor = 0.16): number {
  if (!(max > 0) || !(value > 0)) return 0;
  return Math.min(1, floor + (1 - floor) * (value / max));
}

/** The hour with the most activity, or -1 when there was none. Ties go to the earlier hour. */
export function peakHour(byHour: readonly number[]): number {
  let best = -1;
  let bestValue = 0;
  byHour.forEach((value, hour) => {
    if (value > bestValue) {
      best = hour;
      bestValue = value;
    }
  });
  return best;
}

// ---------------------------------------------------------------------------
// Formats
// ---------------------------------------------------------------------------

const MONTHS = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
const WEEKDAYS = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'];

function parseDate(date: string): { year: number; month: number; day: number } | null {
  const match = /^(\d{4})-(\d{2})-(\d{2})$/.exec(date);
  if (!match) return null;
  const month = Number(match[2]);
  const day = Number(match[3]);
  if (month < 1 || month > 12 || day < 1 || day > 31) return null;
  return { year: Number(match[1]), month, day };
}

/** "Dec 23" from "2026-12-23". Read from the text, so no time zone can shift the day. */
export function shortDate(date: string): string {
  const parsed = parseDate(date);
  return parsed ? `${MONTHS[parsed.month - 1]} ${parsed.day}` : date;
}

/** "Wed, Dec 23" */
export function longDate(date: string): string {
  const parsed = parseDate(date);
  if (!parsed) return date;
  const weekday = WEEKDAYS[new Date(parsed.year, parsed.month - 1, parsed.day, 12).getDay()];
  return `${weekday}, ${MONTHS[parsed.month - 1]} ${parsed.day}`;
}

/** "07:00" */
export function hourLabel(hour: number): string {
  return `${String(hour).padStart(2, '0')}:00`;
}

/** Up to two decimals, without trailing zeros. */
function trimmed(value: number): string {
  return String(Number(value.toFixed(2)));
}

/** Axis text for token counts: "0", "500", "1.5k", "250k", "1M", "2.5M". */
export function axisTokens(value: number): string {
  const abs = Math.abs(value);
  if (abs < 1000) return trimmed(value);
  if (abs < 1_000_000) return `${trimmed(value / 1000)}k`;
  if (abs < 1_000_000_000) return `${trimmed(value / 1_000_000)}M`;
  return `${trimmed(value / 1_000_000_000)}B`;
}

/** Decimals needed to write `step` exactly, up to four. */
function decimalsOf(step: number): number {
  for (let digits = 0; digits <= 4; digits++) {
    const scaled = step * 10 ** digits;
    if (Math.abs(scaled - Math.round(scaled)) < 1e-9) return digits;
  }
  return 4;
}

/**
 * Axis text for money. The step decides the decimals, so every tick on one
 * axis looks alike, and money never shows a single decimal.
 */
export function axisCost(value: number, step: number): string {
  if (value === 0) return '$0';
  const needed = decimalsOf(step);
  return `$${value.toFixed(needed === 0 ? 0 : Math.max(2, needed))}`;
}

/** The full number, for tooltips and the table: "1,234,567". */
export function exactTokens(value: number): string {
  return Math.round(value).toLocaleString('en-US');
}

/** The estimate to the cent, or to a hundredth of a cent when it is tiny: "$12.34", "$0.0042". */
export function exactCost(value: number): string {
  if (!(value > 0)) return '$0.00';
  return `$${value.toFixed(value < 0.01 ? 4 : 2)}`;
}

export function exactValue(value: number, measure: Measure): string {
  return measure === 'cost' ? exactCost(value) : exactTokens(value);
}
