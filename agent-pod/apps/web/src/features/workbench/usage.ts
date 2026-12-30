import type { SessionUsage } from '@pod/protocol';
import { formatTokens } from '../../lib/format.ts';

/** Above this share of the context window the meter turns orange. */
export const CONTEXT_WARN_FILL = 0.8;

/** Every token the session processed, cached ones included. */
export function totalTokens(usage: SessionUsage): number {
  return usage.inputTokens + usage.outputTokens + usage.cacheReadTokens + usage.cacheCreationTokens;
}

/** False for a session that has not reported any usage yet. */
export function hasUsage(usage: SessionUsage): boolean {
  return totalTokens(usage) > 0 || usage.costUsd > 0 || usage.contextFill !== null;
}

/** Clamp a 0..1 fill and express it as a whole percentage. */
export function contextPercent(fill: number): number {
  if (!Number.isFinite(fill)) return 0;
  return Math.round(Math.min(1, Math.max(0, fill)) * 100);
}

export function isContextHigh(fill: number | null): boolean {
  return fill !== null && fill > CONTEXT_WARN_FILL;
}

/** The hover text behind the compact numbers in the top bar. */
export function usageBreakdown(usage: SessionUsage): string {
  const parts = [
    `Input ${formatTokens(usage.inputTokens)}`,
    `Output ${formatTokens(usage.outputTokens)}`,
    `Cache read ${formatTokens(usage.cacheReadTokens)}`,
    `Cache write ${formatTokens(usage.cacheCreationTokens)}`,
    `${usage.turns} ${usage.turns === 1 ? 'turn' : 'turns'}`,
  ];
  if (usage.contextFill !== null) parts.push(`Context ${contextPercent(usage.contextFill)}% full`);
  return parts.join(' \u00b7 ');
}
