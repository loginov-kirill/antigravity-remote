import { describe, expect, it } from 'vitest';
import type { AssistantItem, NoticeItem, ResultItem, ThinkingItem, ToolItem, TranscriptItem, UserItem } from '@pod/protocol';
import {
  activityLine,
  currentStepLabel,
  groupTranscript,
  hasStreamingThinking,
  latestThinking,
  needsTrailingThinkingCard,
  reconcileBlocks,
  retryTargetId,
  sameStep,
  summarizeActivity,
  turnFileChanges,
  type ActivityBlock,
  type Block,
} from './grouping.ts';

let seq = 0;
const base = (id: string, ts: number, parent?: string) => ({ id, seq: ++seq, ts, parentToolUseId: parent ?? null });

const user = (id: string, ts = 0): UserItem => ({ ...base(id, ts), kind: 'user', text: 'hi', attachments: [] });
const answer = (id: string, ts = 0, parent?: string): AssistantItem => ({
  ...base(id, ts, parent),
  kind: 'assistant',
  text: 'answer',
  streaming: false,
});
const thinking = (id: string, ts = 0, parent?: string, text = 'hmm'): ThinkingItem => ({
  ...base(id, ts, parent),
  kind: 'thinking',
  text,
  streaming: false,
});
const tool = (id: string, ts = 0, patch: Partial<ToolItem> = {}): ToolItem => ({
  ...base(id, ts, patch.parentToolUseId ?? undefined),
  kind: 'tool',
  toolUseId: `use-${id}`,
  name: 'Bash',
  summary: `Run ${id}`,
  input: {},
  status: 'done',
  result: null,
  resultTruncated: false,
  elapsedMs: null,
  diff: null,
  ...patch,
});
const notice = (id: string, level: NoticeItem['level'] = 'info', ts = 0): NoticeItem => ({
  ...base(id, ts),
  kind: 'notice',
  level,
  code: level === 'error' ? 'error' : 'init',
  text: id,
});
const result = (id: string, ts = 0): ResultItem => ({
  ...base(id, ts),
  kind: 'result',
  ok: true,
  durationMs: 1000,
  costUsd: 0.01,
  numTurns: 1,
  errors: [],
});

const activity = (block: Block | undefined): ActivityBlock => {
  if (block?.kind !== 'activity') throw new Error(`expected an activity block, got ${block?.kind}`);
  return block;
};

describe('groupTranscript', () => {
  it('returns nothing for an empty transcript', () => {
    expect(groupTranscript([])).toEqual([]);
  });

  it('folds consecutive thinking and tool items into one activity group', () => {
    const items: TranscriptItem[] = [user('u1'), thinking('t1'), tool('a'), tool('b'), answer('m1'), result('r1')];
    const blocks = groupTranscript(items);
    expect(blocks.map((b) => b.kind)).toEqual(['user', 'activity', 'assistant', 'result']);
    const group = activity(blocks[1]);
    expect(group.key).toBe('t1');
    expect(group.steps.map((s) => s.item.id)).toEqual(['t1', 'a', 'b']);
    expect(group.items.map((i) => i.id)).toEqual(['t1', 'a', 'b']);
  });

  it('keeps only the closing answer of a turn in the open', () => {
    const blocks = groupTranscript([
      user('u1'),
      { ...notice('start'), text: 'Started Claude Code 2.1' },
      answer('note1'),
      tool('a'),
      answer('note2'),
      tool('b'),
      thinking('t'),
      answer('final'),
      result('r'),
    ]);
    expect(blocks.map((b) => b.kind)).toEqual(['user', 'activity', 'assistant', 'result']);
    expect(activity(blocks[1]).steps.map((s) => s.item.id)).toEqual(['start', 'note1', 'a', 'note2', 'b', 't']);
    expect(blocks[2]!.key).toBe('final');
  });

  it('starts over after each user message and each result', () => {
    const blocks = groupTranscript([tool('a'), answer('m1'), result('r1'), tool('b'), answer('m2'), user('u'), answer('m3')]);
    expect(blocks.map((b) => b.kind)).toEqual(['activity', 'assistant', 'result', 'activity', 'assistant', 'user', 'assistant']);
  });

  it('folds the latest note while the agent works on, and shows it when nothing followed', () => {
    const items = [user('u'), tool('a'), answer('m'), tool('b')];
    expect(groupTranscript(items, true).map((b) => b.kind)).toEqual(['user', 'activity']);
    expect(groupTranscript(items, false).map((b) => b.kind)).toEqual(['user', 'activity', 'assistant']);
    // A text that may still turn out to be the answer stays in view.
    expect(groupTranscript(items.slice(0, 3), true).map((b) => b.kind)).toEqual(['user', 'activity', 'assistant']);
  });

  it('adds the work after the closing answer to the list above it', () => {
    const blocks = groupTranscript([user('u'), tool('a'), answer('m'), tool('b'), tool('c'), result('r')]);
    expect(blocks.map((b) => b.kind)).toEqual(['user', 'activity', 'assistant', 'result']);
    expect(activity(blocks[1]).steps.map((s) => s.item.id)).toEqual(['a', 'b', 'c']);
  });

  it('starts a new turn when a restarted process goes on to work, and only then', () => {
    const items = [tool('a'), answer('m'), notice('init')];
    expect(groupTranscript(items).map((b) => b.kind)).toEqual(['activity', 'assistant']);
    expect(groupTranscript([...items, tool('b'), answer('m2')]).map((b) => b.kind)).toEqual([
      'activity',
      'assistant',
      'activity',
      'assistant',
    ]);
  });

  it('folds an error the agent got past and counts it', () => {
    const past = groupTranscript([tool('a'), notice('e', 'error'), tool('b'), answer('m')]);
    expect(past.map((b) => b.kind)).toEqual(['activity', 'assistant']);
    expect(summarizeActivity(activity(past[0])).failed).toBe(1);
    expect(groupTranscript([tool('a'), notice('e', 'error')]).map((b) => b.kind)).toEqual(['activity', 'notice']);
  });

  it('keeps an answer that arrives in several texts together', () => {
    const blocks = groupTranscript([tool('a'), answer('m1'), answer('m2')]);
    expect(blocks.map((b) => b.kind)).toEqual(['activity', 'assistant', 'assistant']);
  });

  it('leaves the words before a question to the user in view', () => {
    const blocks = groupTranscript([tool('a'), answer('why'), tool('q', 0, { name: 'AskUserQuestion' }), answer('m')], true);
    expect(blocks.map((b) => b.kind)).toEqual(['activity', 'assistant', 'activity', 'assistant']);
  });

  it('shows a passing notice only until the turn moves on', () => {
    const mode: NoticeItem = { ...notice('n'), code: 'permission_mode', text: 'Permission mode: Plan' };
    expect(groupTranscript([tool('a'), mode], true).map((b) => b.kind)).toEqual(['activity', 'notice']);
    expect(groupTranscript([tool('a'), mode, tool('b')], true).map((b) => b.kind)).toEqual(['activity']);
  });

  it('leaves out a notice the mirror emptied, without splitting the group', () => {
    const blocks = groupTranscript([tool('a'), { ...notice('n'), text: '' }, tool('b')]);
    expect(blocks.map((b) => b.kind)).toEqual(['activity']);
  });

  it('keeps background task reports inside the group instead of splitting it', () => {
    const report = (id: string, text: string, code = 'task'): NoticeItem => ({ ...notice(id), code, text });
    const blocks = groupTranscript([
      tool('a', 0),
      report('n1', "Task task-175 finished: The tool's output was truncated due to being too long.", 'system'),
      thinking('t', 1000),
      report('n2', 'Task task-177 failed with code 2: the gate is closed'),
      tool('b', 60_000),
      answer('m', 120_000),
    ]);
    expect(blocks.map((b) => b.kind)).toEqual(['activity', 'assistant']);
    const group = activity(blocks[0]);
    expect(group.steps.map((s) => s.item.id)).toEqual(['a', 'n1', 't', 'n2', 'b']);
    expect(activityLine(summarizeActivity(group))).toBe('Worked for 2m 0s · 2 tools · 1 failed');
  });

  it('names a group of nothing but task reports for what it is', () => {
    const group = activity(groupTranscript([answer('m'), { ...notice('n'), code: 'task', text: 'Task task-9 canceled.' }])[1]);
    expect(activityLine(summarizeActivity(group))).toBe('1 background task update');
    const start = activity(groupTranscript([{ ...notice('i'), text: 'Started Claude Code 2.1 · 30 tools' }, answer('m')])[0]);
    expect(activityLine(summarizeActivity(start))).toBe('Session started');
  });

  it('splits groups on an interruption and on user messages', () => {
    const blocks = groupTranscript([tool('a'), { ...notice('n'), code: 'interrupted' }, tool('b'), user('u'), tool('c')]);
    expect(blocks.map((b) => b.kind)).toEqual(['activity', 'notice', 'activity', 'user', 'activity']);
  });

  it('nests subagent items under the step that started them', () => {
    const task = tool('task', 0, { name: 'Task', toolUseId: 'T1' });
    const items: TranscriptItem[] = [
      task,
      tool('sub1', 0, { parentToolUseId: 'T1' }),
      thinking('subthink', 0, 'T1'),
      answer('subtext', 0, 'T1'),
      tool('top', 0),
    ];
    const blocks = groupTranscript(items);
    expect(blocks).toHaveLength(1);
    const group = activity(blocks[0]);
    expect(group.steps.map((s) => s.item.id)).toEqual(['task', 'top']);
    expect(group.steps[0]!.children.map((s) => s.item.id)).toEqual(['sub1', 'subthink', 'subtext']);
    // The flat list keeps arrival order, nested items included.
    expect(group.items.map((i) => i.id)).toEqual(['task', 'sub1', 'subthink', 'subtext', 'top']);
  });

  it('treats subagent text as work and top-level text as an answer', () => {
    const blocks = groupTranscript([tool('task', 0, { name: 'Agent', toolUseId: 'T1' }), answer('inner', 0, 'T1'), answer('outer')]);
    expect(blocks.map((b) => b.kind)).toEqual(['activity', 'assistant']);
    expect(activity(blocks[0]).steps[0]!.children[0]!.item.id).toBe('inner');
  });

  it('nests a subagent of a subagent', () => {
    const blocks = groupTranscript([
      tool('outer', 0, { name: 'Task', toolUseId: 'T1' }),
      tool('inner', 0, { name: 'Task', toolUseId: 'T2', parentToolUseId: 'T1' }),
      tool('leaf', 0, { parentToolUseId: 'T2' }),
    ]);
    const group = activity(blocks[0]);
    expect(group.steps).toHaveLength(1);
    expect(group.steps[0]!.children[0]!.children[0]!.item.id).toBe('leaf');
  });

  it('keeps late subagent work under its step in an earlier group', () => {
    const blocks = groupTranscript([
      tool('task', 0, { name: 'Agent', toolUseId: 'T1' }),
      answer('m1'),
      tool('late', 0, { parentToolUseId: 'T1' }),
      tool('own', 0),
    ]);
    expect(blocks.map((b) => b.kind)).toEqual(['activity', 'assistant']);
    expect(activity(blocks[0]).steps[0]!.children.map((s) => s.item.id)).toEqual(['late']);
    expect(activity(blocks[0]).steps.map((s) => s.item.id)).toEqual(['task', 'own']);
  });

  it('shows subagent work at the top level when its parent step is not loaded', () => {
    const blocks = groupTranscript([tool('orphan', 0, { parentToolUseId: 'missing' }), answer('text', 0, 'missing')]);
    expect(blocks).toHaveLength(1);
    expect(activity(blocks[0]).steps.map((s) => s.item.id)).toEqual(['orphan', 'text']);
  });

  it('records when the next answer began, but not for a user message', () => {
    const first = groupTranscript([tool('a', 100), answer('m', 4100)]);
    expect(activity(first[0]).endTs).toBe(4100);
    const second = groupTranscript([tool('a', 100), user('u', 999_999)]);
    expect(activity(second[0]).endTs).toBeNull();
  });
});

describe('reconcileBlocks', () => {
  it('returns the previous list when nothing changed', () => {
    const items: TranscriptItem[] = [user('u'), tool('a'), answer('m')];
    const prev = groupTranscript(items);
    expect(reconcileBlocks(prev, groupTranscript(items))).toBe(prev);
  });

  it('reuses untouched blocks and replaces the changed one', () => {
    const u = user('u');
    const a = tool('a');
    const m = answer('m');
    const prev = groupTranscript([u, a, m]);
    const streamed: AssistantItem = { ...m, text: 'answer grows' };
    const next = reconcileBlocks(prev, groupTranscript([u, a, streamed]));
    expect(next).not.toBe(prev);
    expect(next[0]).toBe(prev[0]);
    expect(next[1]).toBe(prev[1]);
    expect(next[2]).not.toBe(prev[2]);
  });

  it('replaces an activity group when a step changes or is added', () => {
    const a = tool('a', 0, { status: 'running' });
    const prev = groupTranscript([a]);
    const done: ToolItem = { ...a, status: 'done' };
    expect(reconcileBlocks(prev, groupTranscript([done]))[0]).not.toBe(prev[0]);
    expect(reconcileBlocks(prev, groupTranscript([a, tool('b')]))[0]).not.toBe(prev[0]);
  });

  it('notices an appended block', () => {
    const u = user('u');
    const prev = groupTranscript([u]);
    const next = reconcileBlocks(prev, groupTranscript([u, answer('m')]));
    expect(next).toHaveLength(2);
    expect(next[0]).toBe(prev[0]);
  });
});

describe('sameStep', () => {
  it('compares the item and every nested child by identity', () => {
    const task = tool('task', 0, { name: 'Task', toolUseId: 'T1' });
    const sub = tool('sub', 0, { parentToolUseId: 'T1' });
    const one = activity(groupTranscript([task, sub])[0]).steps[0]!;
    const two = activity(groupTranscript([task, sub])[0]).steps[0]!;
    expect(sameStep(one, two)).toBe(true);
    const changed = activity(groupTranscript([task, { ...sub, status: 'error' as const }])[0]).steps[0]!;
    expect(sameStep(one, changed)).toBe(false);
    const grown = activity(groupTranscript([task, sub, tool('sub2', 0, { parentToolUseId: 'T1' })])[0]).steps[0]!;
    expect(sameStep(one, grown)).toBe(false);
  });
});

describe('summarizeActivity and activityLine', () => {
  it('counts tools, edits, subagents and failures across nesting', () => {
    const group = activity(
      groupTranscript([
        thinking('t', 1000),
        tool('a', 2000, { elapsedMs: 500 }),
        tool('edit', 3000, { name: 'Edit', diff: '@@ -1 +1 @@\n-a\n+b' }),
        tool('write', 4000, { name: 'Write' }),
        tool('task', 5000, { name: 'Task', toolUseId: 'T1' }),
        tool('sub', 6000, { parentToolUseId: 'T1', status: 'error' }),
        tool('no', 7000, { status: 'denied' }),
        answer('m', 43_000),
      ])[0],
    );
    const summary = summarizeActivity(group);
    expect(summary).toMatchObject({ tools: 6, edits: 2, subagents: 1, failed: 1, denied: 1, running: 0 });
    expect(summary.durationMs).toBe(42_000);
    expect(activityLine(summary)).toBe('Worked for 42s · 6 tools · 2 edits · 1 subagent · 1 failed · 1 denied');
  });

  it('leaves notices out of the clock', () => {
    const group = activity(groupTranscript([notice('init', 'info', 0), tool('a', 90_000_000, { elapsedMs: 2000 }), notice('n', 'info', 180_000_000)])[0]);
    expect(summarizeActivity(group).durationMs).toBe(2000);
  });

  it('uses the last step when no answer followed', () => {
    const group = activity(groupTranscript([tool('a', 1000), tool('b', 3000, { elapsedMs: 2500 })])[0]);
    expect(summarizeActivity(group).durationMs).toBe(4500);
  });

  it('describes a group with no tools as thinking, and never reports zero seconds', () => {
    const group = activity(groupTranscript([thinking('t', 1000)])[0]);
    expect(activityLine(summarizeActivity(group))).toBe('Thought for 1s');
  });

  it('uses singular forms', () => {
    const group = activity(groupTranscript([tool('a', 0, { name: 'Edit', elapsedMs: 65_000 })])[0]);
    expect(activityLine(summarizeActivity(group))).toBe('Worked for 1m 5s · 1 tool · 1 edit');
  });
});

describe('live card helpers', () => {
  it('names the newest running tool as the current step', () => {
    const group = activity(
      groupTranscript([tool('a', 0, { status: 'running', summary: 'Run npm test' }), tool('b', 0, { status: 'done' })])[0],
    );
    expect(currentStepLabel(group)).toBe('Run npm test');
  });

  it('reports thinking while the last thought streams, and nothing otherwise', () => {
    const streaming: ThinkingItem = { ...thinking('t'), streaming: true };
    expect(currentStepLabel(activity(groupTranscript([tool('a'), streaming])[0]))).toBe('Thinking');
    expect(currentStepLabel(activity(groupTranscript([tool('a')])[0]))).toBeNull();
  });

  it('returns the newest non-empty thinking text', () => {
    const group = activity(groupTranscript([thinking('t1', 0, undefined, 'first'), tool('a'), thinking('t2', 0, undefined, '  ')])[0]);
    expect(latestThinking(group)).toBe('first');
  });

  it('detects streaming thinking even when a finished sibling step follows it', () => {
    const task = tool('task', 0, { name: 'Task', toolUseId: 'T1', status: 'done' });
    const subThink: ThinkingItem = { ...thinking('st', 0, 'T1'), streaming: true };
    const subTool = tool('sd', 0, { parentToolUseId: 'T1', status: 'done' });
    const group = activity(groupTranscript([task, subThink, subTool])[0]);
    expect(hasStreamingThinking(group)).toBe(true);
    expect(currentStepLabel(group)).toBe('Thinking');
  });

  it('requires a trailing thinking card whenever a running turn has no trailing live activity or streaming reply', () => {
    expect(needsTrailingThinkingCard([], 'running')).toBe(true);
    expect(needsTrailingThinkingCard(groupTranscript([user('u1')]), 'running')).toBe(true);
    expect(needsTrailingThinkingCard(groupTranscript([user('u1'), answer('a1')]), 'running')).toBe(true);
    expect(needsTrailingThinkingCard(groupTranscript([user('u1'), notice('n1', 'error')]), 'running')).toBe(true);
    // A quiet notice opens the group, and the group is the live card.
    expect(needsTrailingThinkingCard(groupTranscript([user('u1'), notice('n1')], true), 'running')).toBe(false);
    expect(needsTrailingThinkingCard(groupTranscript([user('u1'), answer('a1'), result('r1')]), 'running')).toBe(true);

    // Already handled by the trailing live ActivityGroup or actively streaming prose.
    expect(needsTrailingThinkingCard(groupTranscript([user('u1'), tool('t1')]), 'running')).toBe(false);
    expect(needsTrailingThinkingCard(groupTranscript([user('u1'), { ...answer('a1'), streaming: true }]), 'running')).toBe(false);

    // Quiet phases never render a live thinking card unless a new prompt is in flight.
    expect(needsTrailingThinkingCard(groupTranscript([user('u1')]), 'idle')).toBe(false);
    expect(needsTrailingThinkingCard(groupTranscript([user('u1')]), 'completed')).toBe(false);
    expect(needsTrailingThinkingCard(groupTranscript([user('u1')]), 'waiting')).toBe(false);
    expect(needsTrailingThinkingCard(groupTranscript([user('u1')]), 'error')).toBe(false);
    expect(needsTrailingThinkingCard(groupTranscript([user('u1')]), 'idle', true)).toBe(true);
  });
});

describe('retryTargetId', () => {
  it('points at the last error after the newest user message', () => {
    expect(retryTargetId([user('u'), notice('e1', 'error'), tool('a'), notice('e2', 'error')])).toBe('e2');
  });

  it('ignores errors from earlier turns', () => {
    expect(retryTargetId([notice('old', 'error'), user('u'), tool('a')])).toBeNull();
    expect(retryTargetId([])).toBeNull();
  });
});

describe('turnFileChanges', () => {
  const turnUser = (id: string): TranscriptItem => ({ id, seq: 0, ts: 0, kind: 'user', text: 'go', attachments: [] });
  const turnResult = (id: string): TranscriptItem => ({
    id,
    seq: 0,
    ts: 0,
    kind: 'result',
    ok: true,
    durationMs: 1,
    costUsd: 0,
    numTurns: 1,
    errors: [],
  });
  const turnTool = (
    id: string,
    name: string,
    summary: string,
    diff: string | null = null,
    status: 'done' | 'error' | 'denied' = 'done',
    parent: string | null = null,
  ): TranscriptItem => ({
    id,
    seq: 0,
    ts: 0,
    kind: 'tool',
    toolUseId: id,
    name,
    summary,
    input: {},
    status,
    result: null,
    resultTruncated: false,
    elapsedMs: 1,
    diff,
    ...(parent ? { parentToolUseId: parent } : {}),
  });

  it('collects the files edited between a message and its result, summing every edit of a file', () => {
    const changes = turnFileChanges([
      turnUser('u1'),
      turnTool('t1', 'Edit', 'Edit src/a.ts', '--- a\n+++ b\n-x\n+y\n+z\n'),
      turnTool('t2', 'Read', 'Read src/b.ts'),
      turnTool('t3', 'Edit', 'Edit src/a.ts', '-q\n'),
      turnTool('t4', 'Write', 'Write docs/new.md', '+one\n+two\n', 'done', 'tu_agent'),
      turnResult('r1'),
      turnUser('u2'),
      turnTool('t5', 'Edit', 'Edit src/c.ts', '+c\n', 'error'),
      turnResult('r2'),
      turnUser('u3'),
      turnResult('r3'),
    ]);
    expect([...changes.keys()]).toEqual(['r1', 'r2']);
    expect(changes.get('r1')).toEqual([
      { path: 'src/a.ts', insertions: 2, deletions: 2, failed: false },
      { path: 'docs/new.md', insertions: 2, deletions: 0, failed: false },
    ]);
    expect(changes.get('r2')).toEqual([{ path: 'src/c.ts', insertions: 1, deletions: 0, failed: true }]);
  });

  it('starts a new turn at every result, even without a message in between', () => {
    const changes = turnFileChanges([
      turnUser('u1'),
      turnTool('t1', 'Edit', 'Edit a.ts', '+a\n'),
      turnResult('r1'),
      turnTool('t2', 'Edit', 'Edit b.ts', '+b\n'),
      turnResult('r2'),
    ]);
    expect(changes.get('r1')?.map((file) => file.path)).toEqual(['a.ts']);
    expect(changes.get('r2')?.map((file) => file.path)).toEqual(['b.ts']);
  });
});
