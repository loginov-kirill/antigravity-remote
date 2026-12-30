import { describe, expect, it } from 'vitest';
import type { QuestionRequest, ToolItem, UserItem } from '@pod/protocol';
import { parseAnnotations } from '../src/modules/antigravity/annotations.ts';
import { parseDbTime, parseWorkspaceUris } from '../src/modules/antigravity/summaries.ts';
import {
  goalNudgeOf,
  itemPatch,
  mapTranscript,
  parseArgs,
  parseTranscript,
  resultText,
  summarizeAgTool,
  taskNoticeText,
  userText,
} from '../src/modules/antigravity/transcript.ts';

const CWD = '/work/app';

const USER = {
  step_index: 0,
  source: 'USER_EXPLICIT',
  type: 'USER_INPUT',
  status: 'DONE',
  created_at: '2026-12-25T06:44:38Z',
  content:
    '<USER_REQUEST>\n Make the tests pass. \n</USER_REQUEST>\n<ADDITIONAL_METADATA>\nThe current local time is: 2026-12-25T13:44:38+07:00.\n</ADDITIONAL_METADATA>\n<USER_SETTINGS_CHANGE>\nThe user changed setting `Model Selection`.\n</USER_SETTINGS_CHANGE>',
  media: [{ mime_type: 'image/png', uri: '/home/dev/.gemini/antigravity/brain/c1/.user_uploaded/shot.png' }],
};

const PLANNER = {
  step_index: 1,
  source: 'MODEL',
  type: 'PLANNER_RESPONSE',
  status: 'DONE',
  created_at: '2026-12-25T06:44:40Z',
  input_tokens: 1000,
  cache_read_tokens: 200,
  output_tokens: 50,
  thinking: 'Need to run the tests first.\n\n',
  tool_calls: [
    {
      name: 'run_command',
      args: { CommandLine: '"npm test"', WaitMsBeforeAsync: '5000', toolSummary: '"Run the test suite"' },
    },
    { name: 'view_file', args: { AbsolutePath: '"/work/app/src/a.ts"' } },
  ],
};

const RESULT_1 = {
  step_index: 2,
  source: 'MODEL',
  type: 'GENERIC',
  status: 'DONE',
  created_at: '2026-12-25T06:44:46Z',
  content: 'Created At: 2026-12-25T13:44:46+07:00\nCompleted At: 2026-12-25T13:44:47+07:00\nCommand exited with code 0.\n\nCommand output:\n3 passed\r\n',
};

const RESULT_2 = {
  step_index: 3,
  source: 'MODEL',
  type: 'GENERIC',
  status: 'ERROR',
  error: 'file not found',
  created_at: '2026-12-25T06:44:47Z',
  content: 'Created At: 2026-12-25T13:44:47+07:00\nEncountered error in step execution: file not found',
};

const ANSWER = {
  step_index: 4,
  source: 'MODEL',
  type: 'PLANNER_RESPONSE',
  status: 'DONE',
  created_at: '2026-12-25T06:44:50Z',
  input_tokens: 10,
  cache_read_tokens: 0,
  output_tokens: 5,
  content: 'All **3** tests pass.',
};

const lines = (...steps: unknown[]) => steps.map((step) => JSON.stringify(step)).join('\n') + '\n';

describe('antigravity transcript parsing', () => {
  it('reads the user request out of its frame and keeps uploads as attachments', () => {
    expect(userText(USER.content)).toBe('Make the tests pass.');
    expect(userText('<SUBAGENT>\nDo the thing\n</SUBAGENT>')).toBe('Do the thing');
    const steps = parseTranscript(lines(USER));
    const mapped = mapTranscript(steps, { sessionId: 'ses_1', cwd: CWD, live: false });
    const user = mapped.items[0] as UserItem;
    expect(user.kind).toBe('user');
    expect(user.text).toBe('Make the tests pass.');
    expect(user.attachments[0]?.kind).toBe('image');
    expect(user.attachments[0]?.path).toBe('/home/dev/.gemini/antigravity/brain/c1/.user_uploaded/shot.png');
  });

  it('skips a torn last line', () => {
    const steps = parseTranscript(lines(USER) + '{"step_index": 1, "type": "PLAN');
    expect(steps).toHaveLength(1);
  });

  it('unwraps the double-encoded tool arguments', () => {
    expect(parseArgs({ CommandLine: '"ls -la"', WaitMsBeforeAsync: '5000', questions: '[{"question":"Q?"}]', plain: 'hello' })).toEqual({
      CommandLine: 'ls -la',
      WaitMsBeforeAsync: 5000,
      questions: [{ question: 'Q?' }],
      plain: 'hello',
    });
  });

  it('summarizes tools like a person would say them', () => {
    expect(summarizeAgTool('run_command', { CommandLine: 'npm test' }, CWD)).toBe('Run npm test');
    expect(summarizeAgTool('run_command', { CommandLine: 'npm test', toolSummary: 'Run the tests' }, CWD)).toBe('Run the tests');
    expect(summarizeAgTool('view_file', { AbsolutePath: '/work/app/src/a.ts' }, CWD)).toBe('Read src/a.ts');
    expect(summarizeAgTool('edit_file', { TargetFile: '/work/app/src/a.ts' }, CWD)).toBe('Edit src/a.ts');
    expect(summarizeAgTool('invoke_subagent', { Prompt: 'Generate three images\nmore' }, CWD)).toBe('Subagent: Generate three images');
    expect(summarizeAgTool('schedule', { DurationSeconds: 19 }, CWD)).toBe('Wake up in 19s');
    expect(summarizeAgTool('call_mcp_tool', { ToolName: 'tg_send_message', ServerName: 'telegram' }, CWD)).toBe('tg_send_message (telegram)');
  });

  it('strips the timing header from tool output', () => {
    expect(resultText(RESULT_1.content)).toBe('Command exited with code 0.\n\nCommand output:\n3 passed');
  });

  it('pairs planner tool calls with the results that follow and sums usage', () => {
    const steps = parseTranscript(lines(USER, PLANNER, RESULT_1, RESULT_2, ANSWER));
    const mapped = mapTranscript(steps, { sessionId: 'ses_1', cwd: CWD, live: false });
    const kinds = mapped.items.map((item) => item.kind);
    expect(kinds).toEqual(['user', 'thinking', 'tool', 'tool', 'assistant']);
    const [, , first, second] = mapped.items as [unknown, unknown, ToolItem, ToolItem];
    expect(first.summary).toBe('Run the test suite');
    expect(first.status).toBe('done');
    expect(first.result).toContain('3 passed');
    expect(first.elapsedMs).toBe(6000);
    expect(second.status).toBe('error');
    expect(second.result).toContain('file not found');
    expect(mapped.lastAnswer).toBe('All **3** tests pass.');
    expect(mapped.usage).toMatchObject({ inputTokens: 1010, outputTokens: 55, cacheReadTokens: 200, turns: 1 });
    expect(mapped.requests).toEqual([]);
    expect(mapped.toolsPending).toBe(false);
    expect(mapped.lastError).toBeNull();
  });

  it('leaves a call without a result running while the app works, and marks it stopped otherwise', () => {
    const steps = parseTranscript(lines(USER, PLANNER));
    const live = mapTranscript(steps, { sessionId: 'ses_1', cwd: CWD, live: true });
    expect((live.items[2] as ToolItem).status).toBe('running');
    expect(live.toolsPending).toBe(true);
    expect(live.activity).toBe('Run the test suite');
    const stopped = mapTranscript(steps, { sessionId: 'ses_1', cwd: CWD, live: false });
    expect((stopped.items[2] as ToolItem).status).toBe('error');
  });

  it('turns an unanswered ask_question into a question request', () => {
    const ask = {
      ...PLANNER,
      step_index: 1,
      tool_calls: [
        {
          name: 'ask_question',
          args: {
            questions: '[{"options":["Red","Blue"],"question":"Which color?"},{"options":["Yes"],"question":"Ship it?"}]',
          },
        },
      ],
    };
    const steps = parseTranscript(lines(USER, ask));
    const mapped = mapTranscript(steps, { sessionId: 'ses_1', cwd: CWD, live: false });
    expect(mapped.requests).toHaveLength(1);
    const request = mapped.requests[0] as QuestionRequest;
    expect(request.kind).toBe('question');
    expect(request.id).toBe('ag1c0');
    expect(request.questions.map((q) => q.question)).toEqual(['Which color?', 'Ship it?']);
    expect(request.questions[0]?.options.map((o) => o.label)).toEqual(['Red', 'Blue']);
    expect(mapped.activity).toBe('Waiting for your answer');
    // Once the result step exists the question is answered.
    const answered = mapTranscript(parseTranscript(lines(USER, ask, { ...RESULT_1, content: 'Red' })), {
      sessionId: 'ses_1',
      cwd: CWD,
      live: false,
    });
    expect(answered.requests).toEqual([]);
  });

  it('reports the error of a turn that ended on one, and a result line before the next turn', () => {
    const failure = {
      step_index: 2,
      source: 'SYSTEM',
      type: 'ERROR_MESSAGE',
      status: 'DONE',
      created_at: '2026-12-25T06:44:46Z',
      error: 'API error (attempt 1): UNAVAILABLE (code 503)',
    };
    const failed = mapTranscript(parseTranscript(lines(USER, PLANNER, failure)), { sessionId: 'ses_1', cwd: CWD, live: false });
    expect(failed.lastError).toBe('API error (attempt 1): UNAVAILABLE (code 503)');
    const next = { ...USER, step_index: 3, created_at: '2026-12-25T06:50:00Z' };
    const resumed = mapTranscript(parseTranscript(lines(USER, PLANNER, failure, next)), { sessionId: 'ses_1', cwd: CWD, live: false });
    expect(resumed.lastError).toBeNull();
    const result = resumed.items.find((item) => item.kind === 'result');
    expect(result).toMatchObject({ kind: 'result', ok: false, id: 'ag3r', durationMs: 8000 });
    expect(resumed.usage.turns).toBe(2);
  });

  it('describes what changed between two passes over a growing file', () => {
    const before = mapTranscript(parseTranscript(lines(USER, PLANNER)), { sessionId: 'ses_1', cwd: CWD, live: true });
    const after = mapTranscript(parseTranscript(lines(USER, PLANNER, RESULT_1)), { sessionId: 'ses_1', cwd: CWD, live: true });
    const stored = { ...(before.items[2] as ToolItem), seq: 3 };
    const patch = itemPatch(stored, after.items[2] as ToolItem);
    expect(patch).toMatchObject({ status: 'done', elapsedMs: 6000 });
    expect(itemPatch(stored, before.items[2] as ToolItem)).toBeNull();
  });
});

describe('antigravity index and annotations', () => {
  it('parses the database timestamps and the zero date', () => {
    expect(parseDbTime('2026-12-25 07:05:24.393944+00:00')).toBe(Date.parse('2026-12-25T07:05:24.393+00:00'));
    expect(parseDbTime('0001-01-01 00:00:00+00:00')).toBeNull();
    expect(parseDbTime('')).toBeNull();
  });

  it('reads workspace folders out of the URI list', () => {
    expect(parseWorkspaceUris('["file:///Users/dev/Projects/app"]')).toEqual(['/Users/dev/Projects/app']);
    expect(parseWorkspaceUris('["file:///Users/dev/My%20Project/"]')).toEqual(['/Users/dev/My Project']);
    expect(parseWorkspaceUris('')).toEqual([]);
    expect(parseWorkspaceUris('nonsense')).toEqual([]);
  });

  it('reads the view time, flags and title out of the text-format annotations', () => {
    const text = 'title:"Fix the build" last_user_view_time:{seconds:1798182676 nanos:938000000} marked_as_unread:true archived:false';
    expect(parseAnnotations(text)).toEqual({
      title: 'Fix the build',
      lastViewedAt: 1798182676938,
      markedUnread: true,
      archived: false,
      pinned: false,
    });
    expect(parseAnnotations('')).toMatchObject({ title: null, lastViewedAt: null });
  });

  it('folds a run of goal nudges into one line and keeps the inter-agent header out', () => {
    const nudge = (index: number, elapsed: string) => ({
      step_index: index,
      source: 'SYSTEM',
      type: 'SYSTEM_MESSAGE',
      status: 'DONE',
      created_at: '2026-12-25T06:45:00Z',
      content:
        'The following is a <SYSTEM_MESSAGE> not actually sent by the user. It is provided by the system as important information to pay attention to.\n\n' +
        `<SYSTEM_MESSAGE>\nStop hook blocked termination: You are still working toward the user's goal.\n\nTime spent so far: ${elapsed}\nContinuation: #1\n`,
    });
    expect(goalNudgeOf(nudge(1, '53m 9s').content)?.elapsed).toBe('53m 9s');
    expect(goalNudgeOf('<SYSTEM_MESSAGE>\nThe user changed the model.\n</SYSTEM_MESSAGE>')).toBeNull();

    const steps = parseTranscript(lines(USER, nudge(1, '53m 9s'), nudge(2, '53m 13s'), nudge(3, '53m 38s')));
    const notices = mapTranscript(steps, { sessionId: 'ses_1', cwd: CWD, live: false }).items.filter(
      (item) => item.kind === 'notice',
    );
    expect(notices).toHaveLength(1);
    expect(notices[0]).toMatchObject({
      id: 'ag1',
      code: 'goal_nudge',
      text: 'The goal hook sent the agent back to work 3 times, 53m 38s on this goal.',
    });

    // A nudge with work after it opens a new line rather than counting into the old one.
    const after = parseTranscript(lines(USER, nudge(1, '1m 2s'), { ...ANSWER, step_index: 2 }, nudge(3, '2m 5s')));
    const split = mapTranscript(after, { sessionId: 'ses_1', cwd: CWD, live: false }).items.filter(
      (item) => item.kind === 'notice',
    );
    expect(split.map((item) => item.text)).toEqual([
      'The goal hook sent the agent back to work, 1m 2s on this goal.',
      'The goal hook sent the agent back to work, 2m 5s on this goal.',
    ]);
  });

  it('keeps a background task report to the task, the outcome and a short tail', () => {
    const report = (index: number, body: string) => ({
      step_index: index,
      source: 'SYSTEM',
      type: 'SYSTEM_MESSAGE',
      status: 'DONE',
      created_at: '2026-12-25T06:45:00Z',
      content: `<SYSTEM_MESSAGE>\n${body}\n</SYSTEM_MESSAGE>`,
    });
    const ok = report(1, 'Task id "c1/task-200" finished with result: Command exited with code 0.\n\nCommand output:\n[OK] shots are up to date');
    const bad = report(2, 'Task id "c1/task-191" finished with result: Command exited with code 1.\n\nCommand output:\nthe gate is closed');
    const mapped = mapTranscript(parseTranscript(lines(USER, ok, bad)), { sessionId: 'ses_1', cwd: CWD, live: false });
    expect(mapped.items.filter((item) => item.kind === 'notice').map((item) => item.text)).toEqual([
      'Task task-200 finished: [OK] shots are up to date',
      'Task task-191 failed with code 1: the gate is closed',
    ]);
  });

  it('strips file pointers from long, canceled and still running task reports', () => {
    expect(
      taskNoticeText(
        'Task id "c1/task-175" finished with result:\nThe tool\'s output was truncated due to being too long. You can find the full output in a file at file:///data/steps/175/output.txt.\n\nHere is a preview with the middle of the output truncated:\nCommand exited with code 2.\n\nCommand output:\nfirst\r\nlast\r\n\nLog: file:///data/tasks/task-175.log',
      ),
    ).toBe('Task task-175 failed with code 2: first\nlast');
    expect(taskNoticeText('Task id "c1/task-31" finished with result:\n\nThe command exited with code 0.\nOutput:\nOK 200')).toBe(
      'Task task-31 finished: OK 200',
    );
    expect(taskNoticeText('Task id "c1/task-12" was canceled with result:\nTool execution was canceled')).toBe('Task task-12 canceled.');
    expect(taskNoticeText('Background command is still running after 90s: npm test')).toBe(
      'Background command still running after 90s: npm test',
    );
  });

  it('shows a message from another agent without its routing header', () => {
    const message = {
      step_index: 1,
      source: 'SYSTEM',
      type: 'SYSTEM_MESSAGE',
      status: 'DONE',
      created_at: '2026-12-25T06:45:00Z',
      content:
        'The following is a <SYSTEM_MESSAGE> not actually sent by the user.\n\n<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-30T04:01:06Z sender=cce0a407-326b priority=MESSAGE_PRIORITY_HIGH content=The screenshots are up to date.\n</SYSTEM_MESSAGE>',
    };
    const mapped = mapTranscript(parseTranscript(lines(USER, message)), { sessionId: 'ses_1', cwd: CWD, live: false });
    const notice = mapped.items.find((item) => item.kind === 'notice');
    expect(notice).toMatchObject({ code: 'system', text: 'The screenshots are up to date.' });
  });

  it('switches activity back to Thinking once every tool call of the latest step has finished', () => {
    const steps = parseTranscript(lines(USER, PLANNER, RESULT_1, RESULT_2));
    const live = mapTranscript(steps, { sessionId: 'ses_1', cwd: CWD, live: true });
    expect(live.toolsPending).toBe(false);
    expect(live.activity).toBe('Thinking');
  });

});
