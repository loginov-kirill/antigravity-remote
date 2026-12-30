import type {
  Attachment,
  Id,
  PendingRequest,
  Question,
  SessionUsage,
  ToolStatus,
  TranscriptItem,
} from '@pod/protocol';
import type { NewTranscriptItem } from '../../core/transcripts.ts';
import { clip, previewOf, truncate } from '../claude/text.ts';
import { displayPath } from '../claude/tool-summary.ts';

/**
 * One line of the transcript Antigravity writes for a conversation, under
 * `<data>/brain/<conversation>/.system_generated/logs/transcript_full.jsonl`.
 * Only the fields Pod reads are typed; the file carries more.
 */
export interface AgStep {
  step_index: number;
  /** USER_EXPLICIT, MODEL or SYSTEM. */
  source: string;
  /** USER_INPUT, PLANNER_RESPONSE, GENERIC (a tool result), SYSTEM_MESSAGE, CHECKPOINT, ERROR_MESSAGE, EPHEMERAL_MESSAGE. */
  type: string;
  /** DONE, RUNNING, ERROR or INVALID. */
  status: string;
  created_at: string;
  content?: string;
  media?: { mime_type?: string; uri?: string }[];
  thinking?: string;
  tool_calls?: { name?: string; args?: Record<string, unknown> }[];
  input_tokens?: number;
  cache_read_tokens?: number;
  output_tokens?: number;
  error?: string;
}

export interface AgToolCall {
  name: string;
  args: Record<string, unknown>;
}

/** Parse the JSONL file. A torn last line, while the app is still writing it, is skipped. */
export function parseTranscript(text: string): AgStep[] {
  const steps: AgStep[] = [];
  for (const line of text.split('\n')) {
    if (!line.trim()) continue;
    let value: unknown;
    try {
      value = JSON.parse(line);
    } catch {
      continue;
    }
    if (!value || typeof value !== 'object') continue;
    const step = value as AgStep;
    if (typeof step.step_index !== 'number' || typeof step.type !== 'string') continue;
    steps.push(step);
  }
  steps.sort((a, b) => a.step_index - b.step_index);
  return steps;
}

export function stepTime(step: Pick<AgStep, 'created_at'>, fallback: number): number {
  const ts = Date.parse(step.created_at ?? '');
  return Number.isFinite(ts) ? ts : fallback;
}

/**
 * Tool arguments arrive with every value JSON-encoded a second time
 * (`"CommandLine": "\"ls\""`). Unwrap what unwraps; keep the rest as it is.
 */
export function parseArgs(raw: Record<string, unknown> | undefined): Record<string, unknown> {
  const out: Record<string, unknown> = {};
  for (const [key, value] of Object.entries(raw ?? {})) {
    if (typeof value !== 'string') {
      out[key] = value;
      continue;
    }
    const trimmed = value.trim();
    if (/^(["[{]|-?\d|true$|false$|null$)/.test(trimmed)) {
      try {
        out[key] = JSON.parse(trimmed);
        continue;
      } catch {
        // Not JSON after all: a plain string.
      }
    }
    out[key] = value;
  }
  return out;
}

export function toolCallsOf(step: AgStep): AgToolCall[] {
  const calls: AgToolCall[] = [];
  for (const call of step.tool_calls ?? []) {
    if (!call || typeof call.name !== 'string') continue;
    calls.push({ name: call.name, args: parseArgs(call.args) });
  }
  return calls;
}

const str = (value: unknown): string | null => (typeof value === 'string' && value.trim() ? value : null);

function firstLine(text: string, max = 80): string {
  const line = text.split('\n').find((part) => part.trim()) ?? '';
  return clip(line.replace(/\s+/g, ' ').trim(), max);
}

/** One line a person can read for an Antigravity tool call. */
export function summarizeAgTool(name: string, args: Record<string, unknown>, cwd: string): string {
  const explicit = str(args.toolSummary) ?? str(args.ToolSummary);
  if (explicit) return clip(explicit.replace(/\s+/g, ' ').trim(), 96);
  const pathOf = (...keys: string[]): string | null => {
    for (const key of keys) {
      const value = str(args[key]);
      if (value) return displayPath(value, cwd);
    }
    return null;
  };
  switch (name) {
    case 'run_command':
      return `Run ${firstLine(str(args.CommandLine) ?? str(args.command) ?? '')}`.trim();
    case 'read_file':
    case 'view_file':
    case 'view_file_outline':
      return `Read ${pathOf('AbsolutePath', 'path', 'file_path') ?? 'file'}`;
    case 'edit_file':
    case 'replace_file_content':
    case 'multi_replace_file_content':
      return `Edit ${pathOf('TargetFile', 'AbsolutePath', 'path', 'file_path') ?? 'file'}`;
    case 'write_file':
    case 'write_to_file':
      return `Write ${pathOf('TargetFile', 'AbsolutePath', 'path', 'file_path') ?? 'file'}`;
    case 'list_dir':
      return `List ${pathOf('DirectoryPath', 'path') ?? 'folder'}`;
    case 'grep_search':
    case 'find_by_name':
      return `Search ${firstLine(str(args.Query) ?? str(args.Pattern) ?? str(args.query) ?? '', 60)}`.trim();
    case 'search_web':
      return `Search the web: ${firstLine(str(args.query) ?? str(args.Query) ?? '', 70)}`;
    case 'read_url_content':
    case 'browser_subagent':
      return `Browse ${firstLine(str(args.Url) ?? str(args.url) ?? str(args.Task) ?? '', 70)}`.trim();
    case 'invoke_subagent':
    case 'define_subagent':
      return `Subagent: ${firstLine(str(args.Prompt) ?? str(args.Role) ?? str(args.Name) ?? '', 70)}`.trim();
    case 'manage_subagents':
      return 'Manage subagents';
    case 'send_message':
      return `Message to ${clip(str(args.Recipient) ?? 'a subagent', 20)}`;
    case 'generate_image':
      return `Generate image ${str(args.ImageName) ?? ''}`.trim();
    case 'call_mcp_tool':
      return `${str(args.ToolName) ?? str(args.toolName) ?? 'MCP tool'} (${str(args.ServerName) ?? str(args.serverName) ?? 'MCP'})`;
    case 'manage_task':
      return 'Update the task list';
    case 'ask_question':
      return 'Ask a question';
    case 'ask_permission':
      return 'Ask for permission';
    case 'schedule': {
      const seconds = Number(args.DurationSeconds);
      return Number.isFinite(seconds) && seconds > 0 ? `Wake up in ${seconds}s` : 'Schedule a wake-up';
    }
    case 'notify_user':
      return 'Notify the user';
    case 'task_boundary':
      return str(args.TaskName) ? `Task: ${clip(str(args.TaskName) as string, 70)}` : 'Task boundary';
    default: {
      if (name.startsWith('mcp_')) return name.slice(4).replace(/_/g, ' ');
      const hint = firstLine(str(args.Prompt) ?? str(args.Query) ?? str(args.query) ?? str(args.Message) ?? '', 60);
      const human = name.replace(/[_-]+/g, ' ');
      return hint ? `${human}: ${hint}` : human;
    }
  }
}

/** The text of a user step, without the metadata the app wraps around it. */
export function userText(content: string | undefined): string {
  if (!content) return '';
  const request = /<USER_REQUEST>([\s\S]*?)<\/USER_REQUEST>/.exec(content);
  if (request) return (request[1] ?? '').trim();
  // Subagent briefs and other framed inputs: drop the frames, keep the words.
  return content
    .replace(/<ADDITIONAL_METADATA>[\s\S]*?<\/ADDITIONAL_METADATA>/g, '')
    .replace(/<USER_SETTINGS_CHANGE>[\s\S]*?<\/USER_SETTINGS_CHANGE>/g, '')
    .replace(/<\/?[A-Z_]+>/g, '')
    .trim();
}

/** A system message without the boilerplate that tells the model how to treat it. */
function systemText(content: string | undefined): string {
  if (!content) return '';
  // The app wraps the message in a line that names the tag it is about to use
  // ("The following is a <SYSTEM_MESSAGE> not actually sent by the user..."),
  // so the opening tag of the message itself is the last one, and the closing
  // tag is missing on long messages.
  const close = content.lastIndexOf('</SYSTEM_MESSAGE>');
  const open = content.lastIndexOf('<SYSTEM_MESSAGE>', close === -1 ? content.length : close);
  const body =
    open === -1 ? content : content.slice(open + '<SYSTEM_MESSAGE>'.length, close === -1 ? undefined : close);
  const text = body.trim();
  // A message from another agent carries a routing header before the words:
  // "[Message] timestamp=... sender=<uuid> priority=... content=<the message>".
  const header = /^\[Message\][^\n]*?\scontent=/.exec(text);
  return header ? text.slice(header[0].length).trim() : text;
}

/** What a nudge of the `/goal` stop hook says, out of the page of instructions around it. */
export interface GoalNudge {
  /** How long the goal has been running, as the hook puts it ("53m 38s"). */
  elapsed: string | null;
}

/**
 * The `/goal` stop hook answers every attempt to finish with the same page of
 * text, and a stuck agent can trigger it every few seconds. Shown one by one
 * those steps bury the conversation, so Pod recognises them here and the
 * mapper folds a run of them into a single line.
 */
export function goalNudgeOf(content: string | undefined): GoalNudge | null {
  if (!content || !/Stop hook blocked termination/.test(content)) return null;
  const elapsed = /Time spent so far:\s*(.+)/.exec(content)?.[1]?.trim();
  return { elapsed: elapsed || null };
}

const TASK_OUTPUT_LIMIT = 2000;

/**
 * A background task reports back as
 * `Task id "<conversation>/task-191" finished with result: Command exited with
 * code 1.\n\nCommand output: ...`, as `was canceled with result: ...`, or, while
 * it runs, as `Background command is still running after 45s: <command>`. The
 * conversation id is the chat you are already in and the paths point into the
 * app's own data folder, so the report keeps the task, how it ended and what it
 * printed. The web app reads this format back in `taskReportOf`.
 */
export function taskNoticeText(text: string): string | null {
  const running = /^Background command is still running after (\S+?):\s*([\s\S]*)$/.exec(text);
  if (running) return `Background command still running after ${running[1]}: ${clip((running[2] ?? '').trim(), 400)}`;

  const head = /^Task id "[^"]*?(task-\d+)" (finished|was canceled) with result:\s*/.exec(text);
  if (!head) return null;
  if (head[2] === 'was canceled') return `Task ${head[1]} canceled.`;
  const rest = text
    .slice(head[0].length)
    .replace(/\r/g, '')
    // A long output comes with a note on where the full text is, before a preview of it.
    .replace(/^The tool's output was truncated due to being too long\.[^\n]*\s*(?:Here is a preview[^\n]*\s*)?/, '')
    .replace(/\n+Log: file:\/\/\S+\s*$/, '')
    .trim();
  const exit = /^(?:The c|C)ommand exited with code (-?\d+)\.\s*/.exec(rest);
  const output = (exit ? rest.slice(exit[0].length) : rest).replace(/^(?:Command output|Output):\s*/, '').trim();
  const outcome = !exit || exit[1] === '0' ? 'finished' : `failed with code ${exit[1]}`;
  return output ? `Task ${head[1]} ${outcome}: ${clip(output, TASK_OUTPUT_LIMIT)}` : `Task ${head[1]} ${outcome}.`;
}

/** The one line a run of goal nudges collapses into. */
export function goalNudgeText(count: number, elapsed: string | null): string {
  const times = count > 1 ? ` ${count} times` : '';
  const spent = elapsed ? `, ${elapsed} on this goal` : '';
  return `The goal hook sent the agent back to work${times}${spent}.`;
}

/** Tool output without the "Created At / Completed At" header lines the app adds. */
export function resultText(content: string | undefined): string {
  if (!content) return '';
  const lines = content.split('\n');
  let at = 0;
  while (at < lines.length && /^(Created At|Completed At): /.test(lines[at] ?? '')) at += 1;
  while (at < lines.length && !(lines[at] ?? '').trim()) at += 1;
  return lines.slice(at).join('\n').replace(/\r/g, '').trimEnd();
}

function mediaAttachments(step: AgStep, prefix: string): Attachment[] {
  const out: Attachment[] = [];
  (step.media ?? []).forEach((media, index) => {
    const uri = str(media.uri);
    if (!uri) return;
    const filePath = uri.startsWith('file://') ? decodeURIComponent(uri.slice('file://'.length)) : uri;
    const mediaType = str(media.mime_type) ?? 'application/octet-stream';
    out.push({
      id: `${prefix}m${index}`,
      kind: mediaType.startsWith('image/') ? 'image' : 'file',
      name: filePath.split('/').pop() || 'attachment',
      mediaType,
      path: filePath,
      size: 0,
    });
  });
  return out;
}

export function toQuestions(args: Record<string, unknown>): Question[] {
  const raw = Array.isArray(args.questions) ? args.questions : [];
  const questions: Question[] = [];
  for (const entry of raw) {
    if (!entry || typeof entry !== 'object') continue;
    const record = entry as Record<string, unknown>;
    const options = Array.isArray(record.options) ? record.options : [];
    questions.push({
      question: str(record.question) ?? str(record.Question) ?? '',
      header: str(record.header) ?? '',
      options: options.map((option) => {
        if (typeof option === 'string') return { label: option, description: '' };
        const item = (option ?? {}) as Record<string, unknown>;
        return { label: str(item.label) ?? str(item.value) ?? '', description: str(item.description) ?? '' };
      }),
      multiSelect: record.multiSelect === true || record.allowMultiple === true || record.multi_select === true,
    });
  }
  return questions;
}

function extractBackgroundTaskId(content: string | undefined): string | null {
  if (!content) return null;
  const match = /running as a background task with task id:\s*([^\s\n"]+)/i.exec(content);
  return match?.[1]?.trim() ?? null;
}

function collectFinishedTaskIds(steps: AgStep[]): Set<string> {
  const done = new Set<string>();
  for (const step of steps) {
    if (step.type === 'SYSTEM_MESSAGE' && step.content) {
      for (const m of step.content.matchAll(/Task id "([^"]+)" finished/g)) {
        if (m[1]) done.add(m[1]);
      }
      for (const m of step.content.matchAll(/sender=([^\s\n]+?\/task-[^\s\n]+)/g)) {
        if (m[1]) done.add(m[1]);
      }
    } else if (step.type === 'PLANNER_RESPONSE') {
      for (const call of toolCallsOf(step)) {
        if (call.name === 'manage_task' && call.args.Action === 'kill' && typeof call.args.TaskId === 'string') {
          done.add(call.args.TaskId);
        }
      }
    }
  }
  return done;
}

function toolStatus(result: AgStep | undefined, call: AgToolCall, finishedTasks: Set<string>, live: boolean): ToolStatus {
  if (!result) return live ? 'running' : 'error';
  switch (result.status) {
    case 'DONE':
      return 'done';
    case 'RUNNING': {
      if (!live || call.args.IsDaemon === true) return 'done';
      const taskId = extractBackgroundTaskId(result.content);
      if (taskId && finishedTasks.has(taskId)) return 'done';
      return 'running';
    }
    default:
      return 'error';
  }
}

/** Antigravity tools after which the working tree may differ. */
export function isAgFileChangingTool(name: string): boolean {
  return (
    name === 'edit_file' ||
    name === 'write_file' ||
    name === 'write_to_file' ||
    name === 'replace_file_content' ||
    name === 'multi_replace_file_content' ||
    name === 'run_command'
  );
}

export interface MappedTranscript {
  items: NewTranscriptItem[];
  /** Questions and permission prompts the conversation is blocked on. */
  requests: PendingRequest[];
  /** What the agent is doing now, for a running conversation. */
  activity: string | null;
  /** The last reply to the user, in full. */
  lastAnswer: string | null;
  /** The error of the last step, when the conversation ended on one. */
  lastError: string | null;
  usage: SessionUsage;
  /** Time of the first and the last step, when there are any. */
  firstTs: number | null;
  lastTs: number | null;
  /** Time the current turn began: the last user message. */
  turnStartedAt: number | null;
  /** True when the last steps are tool calls whose results have not arrived. */
  toolsPending: boolean;
}

export interface MapOptions {
  sessionId: Id;
  cwd: string;
  /** The app reports the conversation as working. Decides how unfinished calls read. */
  live: boolean;
  now?: number;
  /** Step count reported by `conversation_summaries.db`, so a late store step still in flight is not prematurely treated as missing. */
  expectedStepCount?: number;
}

/**
 * Turn the steps of a conversation into Pod transcript items. Item ids are
 * derived from the step index, so a later pass over a longer file finds the
 * same ids and can patch what changed (a tool result that came in) and append
 * only what is new.
 */
export function mapTranscript(steps: AgStep[], opts: MapOptions): MappedTranscript {
  const now = opts.now ?? Date.now();
  const items: NewTranscriptItem[] = [];
  const requests: PendingRequest[] = [];
  const usage: SessionUsage = {
    inputTokens: 0,
    outputTokens: 0,
    cacheReadTokens: 0,
    cacheCreationTokens: 0,
    costUsd: 0,
    turns: 0,
    contextFill: null,
  };
  let lastAnswer: string | null = null;
  let lastError: string | null = null;
  let activity: string | null = null;
  let firstTs: number | null = null;
  let lastTs: number | null = null;
  let turnStartedAt: number | null = null;
  let turnFailed = false;
  let turnHadWork = false;
  let toolsPending = false;

  const byIndex = new Map<number, AgStep>();
  for (const step of steps) byIndex.set(step.step_index, step);
  const finishedTasks = collectFinishedTaskIds(steps);
  // How many goal nudges each folded notice stands for, keyed by its item id.
  const nudges = new Map<string, number>();
  // Tool results follow their planner step as GENERIC steps, one per call, in call order.
  const consumed = new Set<number>();

  for (const step of steps) {
    const ts = stepTime(step, lastTs ?? now);
    const previousTs = lastTs;
    firstTs ??= ts;
    lastTs = ts;
    const id = `ag${step.step_index}`;

    switch (step.type) {
      case 'USER_INPUT': {
        if (turnStartedAt !== null && turnHadWork) {
          items.push({
            id: `${id}r`,
            ts,
            kind: 'result',
            ok: !turnFailed,
            // Up to the last step of the turn, not up to the message that opens the next one.
            durationMs: Math.max(0, (previousTs ?? ts) - turnStartedAt),
            costUsd: 0,
            numTurns: 1,
            errors: [],
          });
        }
        usage.turns += 1;
        turnStartedAt = ts;
        turnFailed = false;
        turnHadWork = false;
        lastError = null;
        activity = 'Thinking';
        toolsPending = false;
        items.push({ id, ts, kind: 'user', text: userText(step.content), attachments: mediaAttachments(step, id) });
        break;
      }
      case 'PLANNER_RESPONSE': {
        turnHadWork = true;
        usage.inputTokens += step.input_tokens ?? 0;
        usage.outputTokens += step.output_tokens ?? 0;
        usage.cacheReadTokens += step.cache_read_tokens ?? 0;
        const thinking = str(step.thinking);
        if (thinking) items.push({ id: `${id}k`, ts, kind: 'thinking', text: thinking.trim(), streaming: false });
        const text = str(step.content);
        if (text) {
          items.push({ id, ts, kind: 'assistant', text: text.trim(), streaming: false });
          lastAnswer = text.trim();
        }
        const calls = toolCallsOf(step);
        activity = calls.length ? null : 'Thinking';
        toolsPending = false;
        let next = step.step_index + 1;
        calls.forEach((call, index) => {
          // The next unconsumed GENERIC step is this call's result.
          let result: AgStep | undefined;
          while (byIndex.has(next)) {
            const candidate = byIndex.get(next) as AgStep;
            next += 1;
            if (candidate.type !== 'GENERIC' || consumed.has(candidate.step_index)) continue;
            result = candidate;
            consumed.add(candidate.step_index);
            break;
          }
          const summary = summarizeAgTool(call.name, call.args, opts.cwd);
          const status = toolStatus(result, call, finishedTasks, opts.live);
          if (status === 'running') {
            toolsPending = true;
            // Calls run in order, so the first one still running is the one active now.
            activity ??= summary;
          }
          if (status === 'error') turnFailed = true;
          const output = result ? resultText(result.content) : '';
          const extra = result?.error && !output.includes(result.error) ? `${output ? `${output}\n` : ''}${result.error}` : output;
          const media = result ? mediaAttachments(result, `${id}c${index}`) : [];
          const withMedia = media.length ? `${extra}${extra ? '\n' : ''}${media.map((m) => `[${m.kind}: ${m.name}]`).join('\n')}` : extra;
          const clipped = truncate(withMedia);
          items.push({
            id: `${id}c${index}`,
            ts,
            kind: 'tool',
            toolUseId: `${id}c${index}`,
            name: call.name,
            summary,
            input: call.args,
            status,
            result: clipped.text || null,
            resultTruncated: clipped.truncated,
            elapsedMs: result ? Math.max(0, stepTime(result, ts) - ts) : null,
            diff: null,
          });
          if (!result && (call.name === 'ask_question' || call.name === 'ask_permission')) {
            requests.push(questionRequest(opts.sessionId, `${id}c${index}`, call, ts, opts.cwd));
          }
        });
        // Once every tool call of the step has returned, a still-live conversation is back to thinking.
        activity ??= 'Thinking';
        break;
      }
      case 'GENERIC': {
        if (consumed.has(step.step_index)) break;
        // Output that belongs to no call of this transcript, e.g. after a compaction.
        const text = resultText(step.content);
        if (!text) break;
        turnHadWork = true;
        items.push({ id, ts, kind: 'notice', level: step.status === 'ERROR' ? 'warn' : 'info', code: 'tool_output', text: clip(text, 600) });
        break;
      }
      case 'SYSTEM_MESSAGE': {
        const nudge = goalNudgeOf(step.content);
        if (nudge) {
          const previous = items[items.length - 1];
          if (previous?.kind === 'notice' && previous.code === 'goal_nudge') {
            const count = (nudges.get(previous.id) ?? 1) + 1;
            nudges.set(previous.id, count);
            previous.text = goalNudgeText(count, nudge.elapsed);
            break;
          }
          nudges.set(id, 1);
          items.push({ id, ts, kind: 'notice', level: 'info', code: 'goal_nudge', text: goalNudgeText(1, nudge.elapsed) });
          break;
        }
        const text = systemText(step.content);
        if (text) {
          const task = taskNoticeText(text);
          items.push({ id, ts, kind: 'notice', level: 'info', code: task ? 'task' : 'system', text: task ?? clip(text, 600) });
        }
        break;
      }
      case 'CHECKPOINT': {
        items.push({ id, ts, kind: 'notice', level: 'info', code: 'compact', text: 'Context compacted. The agent continues from a summary of the conversation so far.' });
        break;
      }
      case 'ERROR_MESSAGE': {
        const text = str(step.error) ?? str(step.content) ?? 'The agent hit an error';
        turnFailed = true;
        turnHadWork = true;
        lastError = clip(text.trim(), 600);
        items.push({ id, ts, kind: 'notice', level: 'error', code: 'error', text: lastError });
        break;
      }
      default:
        break;
    }
  }

  // An error that was followed by more work is not the last word.
  const last = steps[steps.length - 1];
  if (last && last.type !== 'ERROR_MESSAGE') lastError = null;

  // An idle conversation ending on a user prompt with zero planner work and zero
  // recorded error stopped before step 1; light up ErrorCard (Retry / Handoff)
  // once at least 15s have passed so a fresh submission never flashes an error.
  if (
    !opts.live &&
    !requests.length &&
    !lastError &&
    !turnHadWork &&
    last?.type === 'USER_INPUT' &&
    opts.expectedStepCount !== undefined &&
    opts.expectedStepCount <= last.step_index + 1 &&
    turnStartedAt !== null &&
    now - turnStartedAt >= 15_000
  ) {
    lastError = 'The agent went idle before generating a reply. Tap Retry to run this message again, or hand the chat to Claude.';
    items.push({ id: `ag${last.step_index}uerr`, ts: turnStartedAt, kind: 'notice', level: 'error', code: 'error', text: lastError });
  }

  return {
    items,
    requests,
    activity: requests.length ? 'Waiting for your answer' : activity,
    lastAnswer,
    lastError,
    usage,
    firstTs,
    lastTs,
    turnStartedAt,
    toolsPending,
  };
}

function questionRequest(sessionId: Id, requestId: Id, call: AgToolCall, ts: number, cwd: string): PendingRequest {
  if (call.name === 'ask_permission') {
    return {
      kind: 'permission',
      id: requestId,
      sessionId,
      createdAt: ts,
      toolName: str(call.args.ToolName) ?? str(call.args.toolName) ?? 'ask_permission',
      summary: summarizeAgTool(call.name, call.args, cwd),
      input: call.args,
      diff: null,
      reason: str(call.args.Reason) ?? str(call.args.reason) ?? null,
      suggestions: [],
      agentLabel: null,
    };
  }
  const questions = toQuestions(call.args);
  return {
    kind: 'question',
    id: requestId,
    sessionId,
    createdAt: ts,
    questions: questions.length ? questions : [{ question: 'The agent asked a question', header: '', options: [], multiSelect: false }],
  };
}

/** Short preview of the last reply for list rows. */
export function answerPreview(text: string | null): string | null {
  return previewOf(text);
}

/** The fields of a stored item that a later pass may change. */
export function itemPatch(before: TranscriptItem, after: NewTranscriptItem): Partial<TranscriptItem> | null {
  if (before.kind !== after.kind) return null;
  if (before.kind === 'tool' && after.kind === 'tool') {
    const patch: Partial<TranscriptItem> = {};
    if (before.status !== after.status) (patch as Partial<typeof before>).status = after.status;
    if (before.result !== after.result) (patch as Partial<typeof before>).result = after.result;
    if (before.resultTruncated !== after.resultTruncated) (patch as Partial<typeof before>).resultTruncated = after.resultTruncated;
    if (before.elapsedMs !== after.elapsedMs) (patch as Partial<typeof before>).elapsedMs = after.elapsedMs;
    return Object.keys(patch).length ? patch : null;
  }
  if ((before.kind === 'assistant' && after.kind === 'assistant') || (before.kind === 'thinking' && after.kind === 'thinking')) {
    return before.text !== after.text ? ({ text: after.text } as Partial<TranscriptItem>) : null;
  }
  if (before.kind === 'result' && after.kind === 'result') {
    return before.durationMs !== after.durationMs ? ({ durationMs: after.durationMs } as Partial<TranscriptItem>) : null;
  }
  if (before.kind === 'notice' && after.kind === 'notice') {
    const patch: Partial<TranscriptItem> = {};
    if (before.text !== after.text) (patch as Partial<typeof before>).text = after.text;
    if (before.code !== after.code) (patch as Partial<typeof before>).code = after.code;
    return Object.keys(patch).length ? patch : null;
  }
  return null;
}
