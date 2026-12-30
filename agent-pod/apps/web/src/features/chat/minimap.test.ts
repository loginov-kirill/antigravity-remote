import { describe, expect, it } from 'vitest';
import type { AssistantItem, NoticeItem, PendingRequest, ResultItem, UserItem } from '@pod/protocol';
import type { Block } from './grouping.ts';
import { buildTicks, markOf, requestTick, viewportOf, type BlockBox } from './minimap.ts';

const user = (id: string): Block => ({ kind: 'user', key: id, item: { id, seq: 1, ts: 1, kind: 'user', text: 'hi', attachments: [] } as UserItem });
const answer = (id: string): Block => ({ kind: 'assistant', key: id, item: { id, seq: 2, ts: 2, kind: 'assistant', text: 'yo', streaming: false } as AssistantItem });
const notice = (id: string, level: NoticeItem['level']): Block => ({
  kind: 'notice',
  key: id,
  item: { id, seq: 3, ts: 3, kind: 'notice', level, code: 'x', text: 't' } as NoticeItem,
});
const result = (id: string, ok: boolean): Block => ({
  kind: 'result',
  key: id,
  item: { id, seq: 4, ts: 4, kind: 'result', ok, durationMs: 1, costUsd: 0, numTurns: 1, errors: [] } as ResultItem,
});

describe('markOf', () => {
  it('tells messages, work and failures apart', () => {
    expect(markOf(user('u'))).toBe('user');
    expect(markOf(answer('a'))).toBe('assistant');
    expect(markOf(notice('n', 'info'))).toBe('notice');
    expect(markOf(notice('n', 'error'))).toBe('error');
    expect(markOf(result('r', true))).toBe('notice');
    expect(markOf(result('r', false))).toBe('error');
    expect(markOf({ kind: 'activity', key: 'w', items: [], steps: [], endTs: null })).toBe('activity');
  });
});

describe('buildTicks', () => {
  const boxes = new Map<string, BlockBox>([
    ['u1', { key: 'u1', top: 0, height: 100 }],
    ['a1', { key: 'a1', top: 100, height: 400 }],
    ['n1', { key: 'n1', top: 500, height: 20 }],
    ['r1', { key: 'r1', top: 520, height: 20 }],
    ['e1', { key: 'e1', top: 540, height: 1 }],
  ]);

  it('places marks by measured position and leaves quiet notices out', () => {
    const ticks = buildTicks([user('u1'), answer('a1'), notice('n1', 'info'), result('r1', true), notice('e1', 'error')], boxes, 1000);
    expect(ticks.map((tick) => tick.key)).toEqual(['u1', 'a1', 'e1']);
    expect(ticks[0]).toMatchObject({ mark: 'user', at: 0, size: 0.1 });
    expect(ticks[1]).toMatchObject({ mark: 'assistant', at: 0.1, size: 0.4 });
    // A hairline block still gets a visible mark.
    expect(ticks[2]!.size).toBeGreaterThan(0);
  });

  it('skips blocks that were not measured and answers nothing for an empty scroll area', () => {
    expect(buildTicks([user('missing')], boxes, 1000)).toEqual([]);
    expect(buildTicks([user('u1')], boxes, 0)).toEqual([]);
  });
});

describe('viewport and the waiting mark', () => {
  it('maps the visible part of the scroll area to the strip', () => {
    expect(viewportOf(0, 500, 1000)).toEqual({ at: 0, size: 0.5 });
    expect(viewportOf(250, 500, 1000)).toEqual({ at: 0.25, size: 0.5 });
    expect(viewportOf(0, 1000, 800)).toEqual({ at: 0, size: 1 });
  });

  it('marks the bottom while a request is open', () => {
    expect(requestTick([])).toBeNull();
    const request = { kind: 'plan', id: 'r', sessionId: 's', createdAt: 1, plan: 'p' } as PendingRequest;
    expect(requestTick([request])).toMatchObject({ key: 'requests', mark: 'request' });
  });
});
