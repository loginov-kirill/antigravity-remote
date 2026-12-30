import { describe, expect, it } from 'vitest';
import type { SessionUsage } from '@pod/protocol';
import { contextPercent, hasUsage, isContextHigh, totalTokens, usageBreakdown } from './usage.ts';

const usage = (over: Partial<SessionUsage> = {}): SessionUsage => ({
  inputTokens: 0,
  outputTokens: 0,
  cacheReadTokens: 0,
  cacheCreationTokens: 0,
  costUsd: 0,
  turns: 0,
  contextFill: null,
  ...over,
});

describe('usage', () => {
  it('adds every kind of token', () => {
    expect(totalTokens(usage({ inputTokens: 1200, outputTokens: 300, cacheReadTokens: 40_000, cacheCreationTokens: 500 }))).toBe(
      42_000,
    );
  });

  it('knows when there is nothing to show yet', () => {
    expect(hasUsage(usage())).toBe(false);
    expect(hasUsage(usage({ outputTokens: 1 }))).toBe(true);
    expect(hasUsage(usage({ costUsd: 0.01 }))).toBe(true);
    expect(hasUsage(usage({ contextFill: 0 }))).toBe(true);
  });

  it('clamps the context fill to a whole percentage', () => {
    expect(contextPercent(0.634)).toBe(63);
    expect(contextPercent(1.4)).toBe(100);
    expect(contextPercent(-0.2)).toBe(0);
    expect(contextPercent(Number.NaN)).toBe(0);
  });

  it('warns only above 80% of the context window', () => {
    expect(isContextHigh(null)).toBe(false);
    expect(isContextHigh(0.8)).toBe(false);
    expect(isContextHigh(0.81)).toBe(true);
  });

  it('spells the numbers out for the tooltip', () => {
    const text = usageBreakdown(usage({ inputTokens: 1500, outputTokens: 300, turns: 1, contextFill: 0.5 }));
    expect(text).toBe('Input 1.5k \u00b7 Output 300 \u00b7 Cache read 0 \u00b7 Cache write 0 \u00b7 1 turn \u00b7 Context 50% full');
    expect(usageBreakdown(usage({ turns: 3 }))).toContain('3 turns');
    expect(usageBreakdown(usage())).not.toContain('Context');
  });
});
