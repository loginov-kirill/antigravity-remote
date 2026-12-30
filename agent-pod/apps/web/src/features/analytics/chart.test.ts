import { describe, expect, it } from 'vitest';
import type { AnalyticsDay } from '@pod/protocol';
import {
  axisCost,
  axisTokens,
  barHeight,
  barLayout,
  barPath,
  dayTokens,
  dayValue,
  exactCost,
  exactTokens,
  heatLevel,
  hourLabel,
  indexAt,
  labelIndexes,
  longDate,
  niceScale,
  niceStep,
  peakHour,
  sharePercent,
  shortDate,
} from './chart.ts';

const day = (over: Partial<AnalyticsDay> = {}): AnalyticsDay => ({
  date: '2026-03-01',
  sessions: 0,
  turns: 0,
  userMessages: 0,
  inputTokens: 0,
  outputTokens: 0,
  cacheReadTokens: 0,
  costUsd: 0,
  ...over,
});

describe('niceStep', () => {
  it('picks 1, 2, 2.5 or 5 times a power of ten', () => {
    expect(niceStep(1_234_567)).toBe(500_000);
    expect(niceStep(3.7)).toBe(1);
    expect(niceStep(0.034)).toBe(0.01);
    expect(niceStep(10)).toBe(2.5);
    expect(niceStep(80)).toBe(20);
  });

  it('keeps whole steps for counts', () => {
    expect(niceStep(1, 4, true)).toBe(1);
    expect(niceStep(3, 4, true)).toBe(1);
    expect(niceStep(10, 4, true)).toBe(5);
    expect(niceStep(100, 4, true)).toBe(25);
  });

  it('falls back to 1 when there is nothing to scale', () => {
    expect(niceStep(0)).toBe(1);
    expect(niceStep(Number.NaN)).toBe(1);
    expect(niceStep(-5)).toBe(1);
  });
});

describe('niceScale', () => {
  it('covers the largest value with round ticks from zero', () => {
    expect(niceScale(1_234_567)).toEqual({ max: 1_500_000, step: 500_000, ticks: [0, 500_000, 1_000_000, 1_500_000] });
    expect(niceScale(3.7).ticks).toEqual([0, 1, 2, 3, 4]);
  });

  it('does not add a tick above a value that sits exactly on one', () => {
    expect(niceScale(100).ticks).toEqual([0, 25, 50, 75, 100]);
    expect(niceScale(100).max).toBe(100);
  });

  it('keeps small money ticks free of float noise', () => {
    expect(niceScale(0.034).ticks).toEqual([0, 0.01, 0.02, 0.03, 0.04]);
    expect(niceScale(0.3).ticks).toEqual([0, 0.1, 0.2, 0.3]);
  });

  it('returns a single zero tick for empty data', () => {
    expect(niceScale(0)).toEqual({ max: 1, step: 1, ticks: [0] });
  });

  it('never needs more than a handful of ticks', () => {
    for (const max of [1, 7, 13, 99, 101, 4321, 98_765, 0.0007, 12.5]) {
      const scale = niceScale(max);
      expect(scale.max).toBeGreaterThanOrEqual(max);
      expect(scale.ticks.length).toBeGreaterThanOrEqual(2);
      expect(scale.ticks.length).toBeLessThanOrEqual(6);
    }
  });
});

describe('bar geometry', () => {
  it('maps values to heights on a zero-based axis', () => {
    expect(barHeight(50, 100, 200)).toBe(100);
    expect(barHeight(0, 100, 200)).toBe(0);
    expect(barHeight(150, 100, 200)).toBe(200);
    expect(barHeight(5, 0, 200)).toBe(0);
  });

  it('caps the bar width and centers it in its slot', () => {
    const layout = barLayout(7, 700);
    expect(layout.band).toBe(100);
    expect(layout.bar).toBe(24);
    expect(layout.x(0)).toBe(38);
    expect(layout.center(2)).toBe(250);
  });

  it('keeps air between bars when the slots are narrow', () => {
    const layout = barLayout(30, 300);
    expect(layout.band).toBe(10);
    expect(layout.bar).toBeLessThanOrEqual(8);
    expect(layout.bar).toBeGreaterThanOrEqual(1);
    expect(layout.x(1) - (layout.x(0) + layout.bar)).toBeGreaterThanOrEqual(2);
  });

  it('survives an empty or unmeasured plot', () => {
    expect(barLayout(0, 300).band).toBe(0);
    expect(barLayout(14, 0).bar).toBe(1);
  });

  it('finds the slot under a pointer and clamps at the edges', () => {
    expect(indexAt(0, 10, 100)).toBe(0);
    expect(indexAt(55, 10, 100)).toBe(5);
    expect(indexAt(100, 10, 100)).toBe(9);
    expect(indexAt(-20, 10, 100)).toBe(0);
    expect(indexAt(10, 0, 100)).toBe(-1);
  });

  it('draws a rounded top and a square base', () => {
    expect(barPath(10, 100, 20, 40)).toBe('M10,100 V64 Q10,60 14,60 H26 Q30,60 30,64 V100 Z');
  });

  it('shrinks the corner radius for bars shorter than it', () => {
    expect(barPath(0, 100, 20, 2)).toBe('M0,100 V100 Q0,98 2,98 H18 Q20,98 20,100 V100 Z');
  });
});

describe('labelIndexes', () => {
  it('labels every slot when they all fit', () => {
    expect(labelIndexes(7, 7)).toEqual([0, 1, 2, 3, 4, 5, 6]);
  });

  it('thins evenly and always keeps the last slot', () => {
    expect(labelIndexes(14, 5)).toEqual([1, 4, 7, 10, 13]);
    expect(labelIndexes(30, 5)).toEqual([5, 11, 17, 23, 29]);
  });

  it('returns nothing when no label fits', () => {
    expect(labelIndexes(10, 0)).toEqual([]);
    expect(labelIndexes(0, 5)).toEqual([]);
  });
});

describe('values', () => {
  it('adds input, output and cache reads for a day', () => {
    const d = day({ inputTokens: 100, outputTokens: 20, cacheReadTokens: 3000, costUsd: 0.5 });
    expect(dayTokens(d)).toBe(3120);
    expect(dayValue(d, 'tokens')).toBe(3120);
    expect(dayValue(d, 'cost')).toBe(0.5);
  });

  it('keeps small shares visible and empty ones empty', () => {
    expect(sharePercent(50, 100)).toBe(50);
    expect(sharePercent(0.1, 100)).toBe(1.5);
    expect(sharePercent(0, 100)).toBe(0);
    expect(sharePercent(5, 0)).toBe(0);
  });

  it('tells any activity apart from none in a heat cell', () => {
    expect(heatLevel(0, 10)).toBe(0);
    expect(heatLevel(10, 10)).toBe(1);
    expect(heatLevel(1, 1000)).toBeGreaterThan(0.15);
    expect(heatLevel(5, 10)).toBeCloseTo(0.58);
  });

  it('finds the busiest hour', () => {
    const hours = new Array<number>(24).fill(0);
    expect(peakHour(hours)).toBe(-1);
    hours[9] = 4;
    hours[14] = 7;
    hours[20] = 7;
    expect(peakHour(hours)).toBe(14);
  });
});

describe('formats', () => {
  it('writes dates from the text without shifting the day', () => {
    expect(shortDate('2026-12-23')).toBe('Dec 23');
    expect(shortDate('2026-01-01')).toBe('Jan 1');
    expect(longDate('2026-12-23')).toBe('Wed, Dec 23');
    expect(shortDate('not a date')).toBe('not a date');
  });

  it('labels hours on a 24 hour clock', () => {
    expect(hourLabel(7)).toBe('07:00');
    expect(hourLabel(23)).toBe('23:00');
  });

  it('abbreviates token ticks without trailing zeros', () => {
    expect(axisTokens(0)).toBe('0');
    expect(axisTokens(500)).toBe('500');
    expect(axisTokens(1500)).toBe('1.5k');
    expect(axisTokens(250_000)).toBe('250k');
    expect(axisTokens(1_000_000)).toBe('1M');
    expect(axisTokens(2_500_000)).toBe('2.5M');
    expect(axisTokens(3_000_000_000)).toBe('3B');
  });

  it('gives every money tick on an axis the same decimals', () => {
    expect(axisCost(0, 1)).toBe('$0');
    expect(axisCost(3, 1)).toBe('$3');
    expect(axisCost(2.5, 2.5)).toBe('$2.50');
    expect(axisCost(5, 2.5)).toBe('$5.00');
    expect(axisCost(0.5, 0.25)).toBe('$0.50');
    expect(axisCost(0.03, 0.01)).toBe('$0.03');
    expect(axisCost(0.005, 0.0025)).toBe('$0.0050');
  });

  it('writes exact values for tooltips', () => {
    expect(exactTokens(1234567)).toBe('1,234,567');
    expect(exactCost(12.345)).toBe('$12.35');
    expect(exactCost(0.0042)).toBe('$0.0042');
    expect(exactCost(0)).toBe('$0.00');
  });
});
