import { describe, expect, it } from 'vitest';
import { parseQuotaSummary } from '../src/modules/antigravity/rpc.ts';

const fiveHourReset = '2026-01-01T05:00:00Z';
const weekReset = '2026-01-07T00:00:00Z';

const status = {
  userStatus: {
    cascadeModelConfigData: {
      clientModelConfigs: [{ label: 'Gemini Pro', quotaInfo: { remainingFraction: 0.5, resetTime: fiveHourReset } }],
    },
  },
};

describe('parseQuotaSummary', () => {
  it('reads the five-hour and the weekly window of every model group', () => {
    const summary = {
      response: {
        groups: [
          {
            displayName: 'Gemini Models',
            buckets: [
              { bucketId: 'gemini-weekly', window: 'weekly', remainingFraction: 0.64, resetTime: weekReset },
              { bucketId: 'gemini-5h', window: '5h', remainingFraction: 0.56, resetTime: fiveHourReset },
            ],
          },
          {
            displayName: 'Claude and GPT models',
            buckets: [
              { bucketId: '3p-weekly', window: 'weekly', resetTime: weekReset },
              { bucketId: '3p-5h', window: '5h', remainingFraction: 1 },
            ],
          },
        ],
      },
    };
    expect(parseQuotaSummary(summary, status)).toEqual([
      { id: 'gemini-5h', label: 'Gemini 5h', remainingPercent: 56, usedPercent: 44, resetsAt: Date.parse(fiveHourReset) },
      { id: 'gemini-weekly', label: 'Gemini Week', remainingPercent: 64, usedPercent: 36, resetsAt: Date.parse(weekReset) },
      { id: '3p-5h', label: 'Claude 3P 5h', remainingPercent: 100, usedPercent: 0, resetsAt: null },
      // Zero is omitted on the wire: a reset time without a share means the week is used up.
      { id: '3p-weekly', label: 'Claude 3P Week', remainingPercent: 0, usedPercent: 100, resetsAt: Date.parse(weekReset) },
    ]);
  });

  it('falls back to the five-hour share of the account status', () => {
    expect(parseQuotaSummary(null, status).map((bucket) => bucket.label)).toEqual(['Gemini 5h']);
    expect(parseQuotaSummary({}, status).map((bucket) => bucket.label)).toEqual(['Gemini 5h']);
  });
});
