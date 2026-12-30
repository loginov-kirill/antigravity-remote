import type { Id, TranscriptItem } from '@pod/protocol';
import { describe, expect, it } from 'vitest';
import type { NewTranscriptItem } from '../src/core/transcripts.ts';
import { historyToItems, isSyntheticUserText, userTextOf } from '../src/modules/claude/history.ts';
import { TranscriptMapper, type MapperEvent } from '../src/modules/claude/mapper.ts';

const CWD = '/work/app';

/** A transcript in memory that records what the mapper did to it. */
function harness() {
  const items: TranscriptItem[] = [];
  const log: string[] = [];
  let clock = 1000;
  const find = (id: Id) => items.find((item) => item.id === id);
  const mapper = new TranscriptMapper(
    {
      append(item: NewTranscriptItem) {
        const stored = { ...item, seq: items.length + 1 } as TranscriptItem;
        items.push(stored);
        log.push(`append:${item.kind}`);
        return stored;
      },
      patch(id, patch) {
        const item = find(id);
        if (item) Object.assign(item, patch);
        log.push(`patch:${item?.kind}`);
      },
      delta(id, text) {
        const item = find(id);
        if (item && (item.kind === 'assistant' || item.kind === 'thinking')) item.text += text;
        log.push('delta');
      },
    },
    { cwd: CWD, now: () => clock },
  );
  return {
    items,
    log,
    mapper,
    tick: (ms: number) => {
      clock += ms;
    },
  };
}

const stream = (event: unknown, parent: string | null = null) => ({ event, parent_tool_use_id: parent });
const assistant = (content: unknown[], parent: string | null = null, extra: Record<string, unknown> = {}) => ({
  message: { id: 'msg_1', role: 'assistant', model: 'model-a', content, ...extra },
  parent_tool_use_id: parent,
});
const toolResult = (toolUseId: string, content: unknown, isError = false, structured?: unknown) => ({
  message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: toolUseId, content, is_error: isError }] },
  parent_tool_use_id: null,
  tool_use_result: structured,
});

describe('streamed text', () => {
  it('creates the item at block start, streams deltas and settles on the complete message', () => {
    const h = harness();
    const events: MapperEvent[] = [];
    h.mapper.handleStreamEvent(stream({ type: 'message_start', message: { id: 'msg_1' } }));
    events.push(...h.mapper.handleStreamEvent(stream({ type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } })));
    expect(h.items).toHaveLength(1);
    expect(h.items[0]).toMatchObject({ kind: 'assistant', text: '', streaming: true });
    expect(events).toEqual([{ type: 'activity', text: 'Writing' }]);

    h.mapper.handleStreamEvent(stream({ type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: 'Hel' } }));
    h.mapper.handleStreamEvent(stream({ type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: 'lo' } }));
    expect(h.items[0]).toMatchObject({ text: 'Hello', streaming: true });

    const done = h.mapper.handleAssistant(assistant([{ type: 'text', text: 'Hello.' }], null, { usage: { input_tokens: 10, output_tokens: 2 } }));
    h.mapper.handleStreamEvent(stream({ type: 'content_block_stop', index: 0 }));
    expect(h.items).toHaveLength(1);
    expect(h.items[0]).toMatchObject({ kind: 'assistant', text: 'Hello.', streaming: false });
    expect(done).toContainEqual({ type: 'answer', text: 'Hello.' });
    expect(done).toContainEqual({ type: 'usage', usage: { input_tokens: 10, output_tokens: 2 }, model: 'model-a' });
    expect(h.log).toEqual(['append:assistant', 'delta', 'delta', 'patch:assistant']);
  });

  it('settles each block of a message with its own complete message', () => {
    const h = harness();
    h.mapper.handleStreamEvent(stream({ type: 'message_start', message: { id: 'msg_1' } }));
    h.mapper.handleStreamEvent(stream({ type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } }));
    h.mapper.handleStreamEvent(stream({ type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: 'First' } }));
    h.mapper.handleAssistant(assistant([{ type: 'text', text: 'First' }]));
    h.mapper.handleStreamEvent(stream({ type: 'content_block_start', index: 1, content_block: { type: 'tool_use', id: 'tu_1', name: 'Read' } }));
    h.mapper.handleAssistant(assistant([{ type: 'tool_use', id: 'tu_1', name: 'Read', input: { file_path: '/work/app/a.ts' } }]));
    expect(h.items.map((item) => item.kind)).toEqual(['assistant', 'tool']);
    expect(h.items[0]).toMatchObject({ text: 'First', streaming: false });
  });

  it('adds a complete message that never streamed', () => {
    const h = harness();
    h.mapper.handleAssistant(assistant([{ type: 'text', text: 'Whole.' }]));
    expect(h.items).toHaveLength(1);
    expect(h.items[0]).toMatchObject({ kind: 'assistant', text: 'Whole.', streaming: false });
  });

  it('closes a stream that was cut off, keeping the text so far', () => {
    const h = harness();
    h.mapper.handleStreamEvent(stream({ type: 'message_start', message: { id: 'msg_1' } }));
    h.mapper.handleStreamEvent(stream({ type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } }));
    h.mapper.handleStreamEvent(stream({ type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: 'Half an ans' } }));
    h.mapper.finishStreaming();
    expect(h.items[0]).toMatchObject({ text: 'Half an ans', streaming: false });
  });
});

describe('a stream closed early', () => {
  it('lets the complete message that arrives late settle the same item', () => {
    const h = harness();
    h.mapper.handleStreamEvent(stream({ type: 'message_start', message: { id: 'msg_1' } }));
    h.mapper.handleStreamEvent(stream({ type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } }));
    h.mapper.handleStreamEvent(stream({ type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: '1\n2\n' } }));
    // An interrupt closes the stream; Claude Code then still sends what it had.
    h.mapper.finishStreaming();
    expect(h.items[0]).toMatchObject({ text: '1\n2\n', streaming: false });
    h.mapper.handleAssistant(assistant([{ type: 'text', text: '1\n2\n3' }]));
    expect(h.items).toHaveLength(1);
    expect(h.items[0]).toMatchObject({ text: '1\n2\n3', streaming: false });
    // Only once: a second message with the same id is new content.
    h.mapper.handleAssistant(assistant([{ type: 'text', text: 'Separate.' }]));
    expect(h.items).toHaveLength(2);
  });

  it('does not hand a new message the items of an older one', () => {
    const h = harness();
    h.mapper.handleStreamEvent(stream({ type: 'message_start', message: { id: 'msg_1' } }));
    h.mapper.handleStreamEvent(stream({ type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } }));
    h.mapper.handleStreamEvent(stream({ type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: 'Old' } }));
    h.mapper.finishStreaming();
    h.mapper.handleAssistant({ message: { id: 'msg_2', role: 'assistant', content: [{ type: 'text', text: 'New' }] }, parent_tool_use_id: null });
    expect(h.items.map((item) => (item.kind === 'assistant' ? item.text : ''))).toEqual(['Old', 'New']);
    h.mapper.prune();
    h.mapper.handleAssistant(assistant([{ type: 'text', text: 'After the turn' }]));
    expect(h.items).toHaveLength(3);
  });
});

describe('thinking', () => {
  it('shows thinking only when there is readable text', () => {
    const h = harness();
    const startEvents = h.mapper.handleStreamEvent(stream({ type: 'message_start', message: { id: 'msg_1' } }));
    expect(startEvents).toEqual([{ type: 'activity', text: 'Thinking' }]);
    expect(h.mapper.handleStreamEvent(stream({ type: 'message_start', message: { id: 'msg_sub' } }, 'tu_sub'))).toEqual([]);
    const events = h.mapper.handleStreamEvent(stream({ type: 'content_block_start', index: 0, content_block: { type: 'thinking', thinking: '' } }));
    expect(events).toEqual([{ type: 'activity', text: 'Thinking' }]);
    expect(h.items).toHaveLength(0);
    // Redacted thinking: a signature and no text.
    h.mapper.handleStreamEvent(stream({ type: 'content_block_delta', index: 0, delta: { type: 'signature_delta', signature: 'abc' } }));
    h.mapper.handleAssistant(assistant([{ type: 'thinking', thinking: '', signature: 'abc' }]));
    expect(h.items).toHaveLength(0);
  });

  it('streams readable thinking into its own item', () => {
    const h = harness();
    h.mapper.handleStreamEvent(stream({ type: 'message_start', message: { id: 'msg_1' } }));
    h.mapper.handleStreamEvent(stream({ type: 'content_block_start', index: 0, content_block: { type: 'thinking', thinking: '' } }));
    h.mapper.handleStreamEvent(stream({ type: 'content_block_delta', index: 0, delta: { type: 'thinking_delta', thinking: 'Let me ' } }));
    h.mapper.handleStreamEvent(stream({ type: 'content_block_delta', index: 0, delta: { type: 'thinking_delta', thinking: 'check.' } }));
    expect(h.items[0]).toMatchObject({ kind: 'thinking', text: 'Let me check.', streaming: true });
    h.mapper.handleAssistant(assistant([{ type: 'thinking', thinking: 'Let me check.', signature: 's' }]));
    expect(h.items[0]).toMatchObject({ kind: 'thinking', text: 'Let me check.', streaming: false });
    expect(h.items).toHaveLength(1);
  });
});

describe('tools', () => {
  it('records a tool call and patches it when the result arrives', () => {
    const h = harness();
    const started = h.mapper.handleAssistant(
      assistant([{ type: 'tool_use', id: 'tu_1', name: 'Bash', input: { command: 'npm test' } }]),
    );
    expect(started).toContainEqual({
      type: 'tool_start',
      toolUseId: 'tu_1',
      name: 'Bash',
      summary: 'Run npm test',
      top: true,
      input: { command: 'npm test' },
    });
    expect(started).toContainEqual({ type: 'activity', text: 'Run npm test' });
    expect(h.items[0]).toMatchObject({
      kind: 'tool',
      toolUseId: 'tu_1',
      name: 'Bash',
      summary: 'Run npm test',
      status: 'running',
      result: null,
      elapsedMs: null,
      diff: null,
    });

    h.tick(1500);
    const ended = h.mapper.handleUser(toolResult('tu_1', '3 passed'));
    expect(ended).toEqual([{ type: 'tool_end', toolUseId: 'tu_1', name: 'Bash', status: 'done', top: true }]);
    expect(h.items[0]).toMatchObject({ status: 'done', result: '3 passed', resultTruncated: false, elapsedMs: 1500 });
  });

  it('marks failures, and denials when the user said no', () => {
    const h = harness();
    h.mapper.handleAssistant(
      assistant([
        { type: 'tool_use', id: 'tu_err', name: 'Bash', input: { command: 'false' } },
        { type: 'tool_use', id: 'tu_no', name: 'Write', input: { file_path: '/work/app/x.txt', content: 'x' } },
        { type: 'tool_use', id: 'tu_late', name: 'Bash', input: { command: 'rm -rf build' } },
      ]),
    );
    h.mapper.handleUser(toolResult('tu_err', 'exit 1', true));
    h.mapper.markDenied('tu_no');
    h.mapper.handleUser(toolResult('tu_no', 'The user denied this action.', true));
    // The denial can also become known after the failed result was recorded.
    h.mapper.handleUser(toolResult('tu_late', 'Permission denied by a rule', true));
    h.mapper.markDenied('tu_late');
    expect(h.items.map((item) => (item.kind === 'tool' ? item.status : null))).toEqual(['error', 'denied', 'denied']);
  });

  it('truncates long results', () => {
    const h = harness();
    h.mapper.handleAssistant(assistant([{ type: 'tool_use', id: 'tu_1', name: 'Bash', input: { command: 'cat big' } }]));
    h.mapper.handleUser(toolResult('tu_1', 'x'.repeat(30_000)));
    const item = h.items[0];
    expect(item?.kind === 'tool' && item.result?.length).toBe(20_000);
    expect(item?.kind === 'tool' && item.resultTruncated).toBe(true);
  });

  it('previews an edit and then takes the real patch from the result', () => {
    const h = harness();
    h.mapper.handleAssistant(
      assistant([{ type: 'tool_use', id: 'tu_1', name: 'Edit', input: { file_path: '/work/app/src/a.ts', old_string: 'old', new_string: 'new' } }]),
    );
    expect(h.items[0]).toMatchObject({ diff: '--- a/src/a.ts\n+++ b/src/a.ts\n@@ -1 +1 @@\n-old\n+new\n' });
    h.mapper.handleUser(
      toolResult('tu_1', 'The file has been updated.', false, {
        filePath: '/work/app/src/a.ts',
        structuredPatch: [{ oldStart: 12, oldLines: 1, newStart: 12, newLines: 1, lines: ['-old', '+new'] }],
      }),
    );
    expect(h.items[0]).toMatchObject({ status: 'done', diff: '--- a/src/a.ts\n+++ b/src/a.ts\n@@ -12 +12 @@\n-old\n+new\n' });
  });

  it('nests subagent output under the Agent call and counts running agents', () => {
    const h = harness();
    h.mapper.handleAssistant(assistant([{ type: 'tool_use', id: 'tu_agent', name: 'Task', input: { description: 'Audit tests', prompt: 'p' } }]));
    expect(h.mapper.runningAgentCalls()).toEqual(['tu_agent']);

    const nested = h.mapper.handleAssistant(
      assistant(
        [
          { type: 'text', text: 'Looking around.' },
          { type: 'tool_use', id: 'tu_sub', name: 'Read', input: { file_path: '/work/app/a.ts' } },
        ],
        'tu_agent',
      ),
    );
    expect(h.items[1]).toMatchObject({ kind: 'assistant', parentToolUseId: 'tu_agent', text: 'Looking around.' });
    expect(h.items[2]).toMatchObject({ kind: 'tool', parentToolUseId: 'tu_agent', name: 'Read' });
    // Subagent text is not the session's answer.
    expect(nested.some((event) => event.type === 'answer')).toBe(false);
    expect(nested).toContainEqual({
      type: 'tool_start',
      toolUseId: 'tu_sub',
      name: 'Read',
      summary: 'Read a.ts',
      top: false,
      input: expect.anything(),
    });

    h.mapper.handleUser({ ...toolResult('tu_sub', 'contents'), parent_tool_use_id: 'tu_agent' });
    h.mapper.handleUser(toolResult('tu_agent', [{ type: 'text', text: 'All good.' }]));
    expect(h.mapper.runningAgentCalls()).toEqual([]);
    expect(h.items[0]).toMatchObject({ status: 'done', result: 'All good.' });
  });

  it('keeps main and subagent streams apart', () => {
    const h = harness();
    h.mapper.handleStreamEvent(stream({ type: 'message_start', message: { id: 'msg_main' } }));
    h.mapper.handleStreamEvent(stream({ type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } }));
    h.mapper.handleStreamEvent(stream({ type: 'message_start', message: { id: 'msg_sub' } }, 'tu_agent'));
    h.mapper.handleStreamEvent(stream({ type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } }, 'tu_agent'));
    h.mapper.handleStreamEvent(stream({ type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: 'sub' } }, 'tu_agent'));
    h.mapper.handleStreamEvent(stream({ type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: 'main' } }));
    expect(h.items[0]).toMatchObject({ text: 'main' });
    expect(h.items[1]).toMatchObject({ text: 'sub', parentToolUseId: 'tu_agent' });
  });

  it('fails calls that will never report back and forgets finished ones', () => {
    const h = harness();
    h.mapper.handleAssistant(
      assistant([
        { type: 'tool_use', id: 'tu_1', name: 'Bash', input: { command: 'sleep 100' } },
        { type: 'tool_use', id: 'tu_2', name: 'Read', input: { file_path: '/work/app/a.ts' } },
      ]),
    );
    h.mapper.handleUser(toolResult('tu_2', 'ok'));
    h.mapper.failRunningTools('Interrupted');
    expect(h.items[0]).toMatchObject({ status: 'error', result: 'Interrupted' });
    expect(h.items[1]).toMatchObject({ status: 'done', result: 'ok' });
    h.mapper.prune();
    expect(h.mapper.isRunning('tu_1')).toBe(false);
    // A repeated result for a forgotten call changes nothing.
    expect(h.mapper.handleUser(toolResult('tu_2', 'again'))).toEqual([]);
  });

  it('ignores user-role text, which is the CLI talking to itself', () => {
    const h = harness();
    expect(h.mapper.handleUser({ message: { role: 'user', content: '[Request interrupted by user]' }, parent_tool_use_id: null })).toEqual([]);
    expect(h.items).toHaveLength(0);
  });
});

describe('imported history', () => {
  it('tells typed text from CLI bookkeeping', () => {
    expect(isSyntheticUserText('<command-name>/compact</command-name>')).toBe(true);
    expect(isSyntheticUserText('<system-reminder>note</system-reminder>')).toBe(true);
    expect(isSyntheticUserText('[Request interrupted by user]')).toBe(true);
    expect(isSyntheticUserText('Please fix the login page')).toBe(false);
    expect(userTextOf({ role: 'user', content: [{ type: 'tool_result', tool_use_id: 'x', content: 'y' }] })).toBeNull();
    expect(
      userTextOf({
        role: 'user',
        content: [
          { type: 'text', text: 'Look at this' },
          { type: 'image', source: {} },
        ],
      }),
    ).toBe('Look at this\n\n[1 image attached]');
  });

  it('turns a stored conversation into transcript items', () => {
    const items = historyToItems(
      [
        { type: 'user', message: { role: 'user', content: 'Add a README' }, timestamp: '2026-01-05T10:00:00.000Z' },
        {
          type: 'assistant',
          message: {
            role: 'assistant',
            content: [
              { type: 'thinking', thinking: '', signature: 's' },
              { type: 'text', text: 'On it.' },
              { type: 'tool_use', id: 'tu_1', name: 'Write', input: { file_path: '/work/app/README.md', content: '# App\n' } },
            ],
          },
          timestamp: '2026-01-05T10:00:02.000Z',
        },
        {
          type: 'user',
          message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: 'tu_1', content: 'File created' }] },
          timestamp: '2026-01-05T10:00:03.000Z',
        },
        { type: 'user', message: { role: 'user', content: '<system-reminder>ignore</system-reminder>' } },
        { type: 'assistant', message: { role: 'assistant', content: [{ type: 'text', text: 'Done.' }] }, timestamp: '2026-01-05T10:00:04.000Z' },
        { type: 'assistant', message: { role: 'assistant', content: [{ type: 'tool_use', id: 'tu_2', name: 'Bash', input: { command: 'ls' } }] } },
        { type: 'system', message: { anything: true } },
      ],
      CWD,
    );
    expect(items.map((item) => item.kind)).toEqual(['user', 'assistant', 'tool', 'assistant', 'tool']);
    expect(items[0]).toMatchObject({ kind: 'user', text: 'Add a README', ts: Date.parse('2026-01-05T10:00:00.000Z') });
    expect(items[2]).toMatchObject({ kind: 'tool', summary: 'Write README.md', status: 'done', result: 'File created', elapsedMs: 1000 });
    expect(items[3]).toMatchObject({ kind: 'assistant', text: 'Done.', streaming: false });
    // The last call has no stored result.
    expect(items[4]).toMatchObject({ kind: 'tool', status: 'error' });
    expect(items.every((item) => !('seq' in item) || (item as { seq?: number }).seq === undefined)).toBe(true);
  });
});
