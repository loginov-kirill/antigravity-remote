import type { SessionUsage } from '@pod/protocol';
import { asRecord } from './text.ts';

/** Token and cost counters, either for one turn or running totals. */
export interface UsageTotals {
  inputTokens: number;
  outputTokens: number;
  cacheReadTokens: number;
  cacheCreationTokens: number;
  costUsd: number;
}

export const ZERO_USAGE: UsageTotals = {
  inputTokens: 0,
  outputTokens: 0,
  cacheReadTokens: 0,
  cacheCreationTokens: 0,
  costUsd: 0,
};

export const EMPTY_SESSION_USAGE: SessionUsage = { ...ZERO_USAGE, turns: 0, contextFill: null };

const KEYS = ['inputTokens', 'outputTokens', 'cacheReadTokens', 'cacheCreationTokens', 'costUsd'] as const;

function num(value: unknown): number {
  return typeof value === 'number' && Number.isFinite(value) ? value : 0;
}

/**
 * Running totals as a `result` message reports them. `modelUsage` covers
 * every model call of the process (subagents included) and is cumulative,
 * so it is the field to account from. Old or fake producers without it fall
 * back to the per-turn `usage` block.
 */
export function cumulativeUsage(result: {
  modelUsage?: unknown;
  usage?: unknown;
  total_cost_usd?: unknown;
}): { totals: UsageTotals; cumulative: boolean } {
  const models = Object.values(asRecord(result.modelUsage)).map(asRecord);
  if (models.length > 0) {
    const totals = { ...ZERO_USAGE };
    for (const model of models) {
      totals.inputTokens += num(model.inputTokens);
      totals.outputTokens += num(model.outputTokens);
      totals.cacheReadTokens += num(model.cacheReadInputTokens);
      totals.cacheCreationTokens += num(model.cacheCreationInputTokens);
      totals.costUsd += num(model.costUSD);
    }
    // The headline total can include calls that have no model row yet.
    totals.costUsd = Math.max(totals.costUsd, num(result.total_cost_usd));
    return { totals, cumulative: true };
  }
  const usage = asRecord(result.usage);
  return {
    totals: {
      inputTokens: num(usage.input_tokens),
      outputTokens: num(usage.output_tokens),
      cacheReadTokens: num(usage.cache_read_input_tokens),
      cacheCreationTokens: num(usage.cache_creation_input_tokens),
      costUsd: num(result.total_cost_usd),
    },
    cumulative: false,
  };
}

function atLeast(a: UsageTotals, b: UsageTotals): boolean {
  return KEYS.every((key) => a[key] + 1e-9 >= b[key]);
}

/**
 * What one turn added, given the running totals before and after it.
 *
 * `previous` is the last total this process reported, or null for its first
 * result. A resumed process may or may not start from the totals saved with
 * the conversation, depending on the Claude Code version. It is treated as
 * continuing only when its first total already covers everything recorded
 * for the session; otherwise it starts from zero. A total that went down
 * (after /clear) also starts from zero.
 */
export function usageDelta(
  previous: UsageTotals | null,
  current: UsageTotals,
  recorded: UsageTotals,
  resumed: boolean,
): UsageTotals {
  let baseline: UsageTotals = previous ?? ZERO_USAGE;
  if (previous === null && resumed && recorded.costUsd > 0 && atLeast(current, recorded)) baseline = recorded;
  if (!atLeast(current, baseline)) baseline = ZERO_USAGE;
  const delta = { ...ZERO_USAGE };
  for (const key of KEYS) delta[key] = Math.max(0, current[key] - baseline[key]);
  return delta;
}

export function addUsage(usage: SessionUsage, delta: UsageTotals, turns: number, contextFill: number | null): SessionUsage {
  return {
    inputTokens: usage.inputTokens + delta.inputTokens,
    outputTokens: usage.outputTokens + delta.outputTokens,
    cacheReadTokens: usage.cacheReadTokens + delta.cacheReadTokens,
    cacheCreationTokens: usage.cacheCreationTokens + delta.cacheCreationTokens,
    costUsd: usage.costUsd + delta.costUsd,
    turns: usage.turns + turns,
    contextFill: contextFill ?? usage.contextFill,
  };
}

/** Tokens the last model call had in its context: what it read plus what it wrote. */
export function contextTokens(messageUsage: unknown): number {
  const usage = asRecord(messageUsage);
  return (
    num(usage.input_tokens) +
    num(usage.cache_read_input_tokens) +
    num(usage.cache_creation_input_tokens) +
    num(usage.output_tokens)
  );
}

/** Context window of the model a turn ran on, from the per-model usage rows. */
export function contextWindowFor(modelUsage: unknown, model: string | null): number | null {
  const rows = Object.entries(asRecord(modelUsage)).map(([key, value]) => ({ key, window: num(asRecord(value).contextWindow) }));
  const usable = rows.filter((row) => row.window > 0);
  if (usable.length === 0) return null;
  if (model) {
    const match = usable.find((row) => row.key === model) ?? usable.find((row) => row.key.startsWith(model) || model.startsWith(row.key));
    if (match) return match.window;
  }
  return usable.length === 1 ? (usable[0] as { window: number }).window : null;
}

export function fillRatio(used: number, window: number | null): number | null {
  if (!window || window <= 0 || used <= 0) return null;
  return Math.min(1, Math.round((used / window) * 1000) / 1000);
}
