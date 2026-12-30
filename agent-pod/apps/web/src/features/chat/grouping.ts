import type {
  AssistantItem,
  Id,
  NoticeItem,
  ResultItem,
  SessionPhase,
  ThinkingItem,
  ToolItem,
  TranscriptItem,
  UserItem,
} from '@pod/protocol';
import { countDiffLines, editedPathOf } from '../../lib/edits.ts';
import { firstLine, plainInline } from './format.ts';
import { taskReportOf } from './taskReport.ts';

/**
 * Items that count as work between answers. Assistant text when a subagent
 * wrote it or when it is a note on the way to the answer, a notice when it is
 * background noise of the turn. `foldItems` decides about both.
 */
export type StepItem = ToolItem | ThinkingItem | AssistantItem | NoticeItem;

export interface ActivityStep {
  item: StepItem;
  /** What a subagent did under this Task / Agent step. */
  children: ActivityStep[];
}

export interface ActivityBlock {
  kind: 'activity';
  key: string;
  /** Every item of the group in arrival order, nested ones included. */
  items: StepItem[];
  /** Top-level steps. Subagent work hangs under the step that started it. */
  steps: ActivityStep[];
  /** When the next answer began, if the transcript tells. */
  endTs: number | null;
}

export type Block =
  | { kind: 'user'; key: string; item: UserItem }
  | { kind: 'assistant'; key: string; item: AssistantItem }
  | ActivityBlock
  | { kind: 'notice'; key: string; item: NoticeItem }
  | { kind: 'result'; key: string; item: ResultItem };

/** Tools that put a question to the user. The words right before one belong to the question. */
const ASK_TOOLS = new Set(['AskUserQuestion', 'ExitPlanMode', 'ask_question', 'ask_permission']);

/** Notices that never need a line of their own. */
const QUIET_NOTICES = new Set(['init', 'system', 'task', 'tool_output', 'goal_nudge']);
/** Notices worth a line while they are the latest news, and part of the work once the turn moved on. */
const PASSING_NOTICES = new Set(['permission_mode', 'model', 'retry', 'hook', 'compact', 'error', 'rate_limit']);

interface Folding {
  /** Texts and notices that belong to the work and not to the conversation. */
  folded: Set<Id>;
  /** What came after the closing answer of a finished turn, such as cleaning up. It joins the work above the answer. */
  tail: Set<Id>;
}

const isWork = (item: TranscriptItem): boolean => item.kind === 'tool' || item.kind === 'thinking';

/** Decide for one turn, given its top-level items, what folds into the work. */
function foldTurn(turn: readonly TranscriptItem[], live: boolean, { folded, tail }: Folding): void {
  let answerEnd = turn.length - 1;
  while (answerEnd >= 0 && turn[answerEnd]!.kind !== 'assistant') answerEnd -= 1;
  // One answer can arrive as several texts in a row.
  let answerStart = answerEnd;
  while (answerStart > 0 && turn[answerStart - 1]!.kind === 'assistant') answerStart -= 1;
  // While the agent works on, its last words were a note. Once the turn is over they are all the answer there is.
  const after = turn.slice(answerEnd + 1);
  if (live && after.some(isWork)) answerStart = turn.length;
  else if (!live && answerEnd >= 0) for (const item of after) tail.add(item.id);

  let movedOn = false;
  for (let i = turn.length - 1; i >= 0; i--) {
    const item = turn[i]!;
    if (item.kind === 'assistant') {
      const next = turn[i + 1];
      const asks = next?.kind === 'tool' && ASK_TOOLS.has(next.name);
      const answers = i >= answerStart && i <= answerEnd;
      if (!answers && !asks) folded.add(item.id);
      movedOn = true;
    } else if (item.kind === 'notice') {
      if (QUIET_NOTICES.has(item.code) || (movedOn && PASSING_NOTICES.has(item.code))) folded.add(item.id);
    } else {
      movedOn = true;
    }
  }
}

/**
 * Sort out what belongs to the work and what to the conversation. Of everything the
 * agent writes in a turn only the closing answer stays in the open, together
 * with the words that lead into a question to the user.
 */
function foldItems(items: readonly TranscriptItem[], live: boolean): Folding {
  const folding: Folding = { folded: new Set(), tail: new Set() };
  let turn: TranscriptItem[] = [];
  /** Where a process started after an answer. If it goes on to work, that is a new turn, as after an import. */
  let restart = -1;
  const close = (isLive: boolean) => {
    foldTurn(turn, isLive, folding);
    turn = [];
    restart = -1;
  };
  for (const item of items) {
    if (item.parentToolUseId || (item.kind === 'notice' && !item.text)) continue;
    if (item.kind === 'user' || item.kind === 'result') {
      close(false);
      continue;
    }
    if (restart >= 0 && (isWork(item) || item.kind === 'assistant')) {
      const next = turn.splice(restart);
      close(false);
      turn = next;
    }
    if (restart < 0 && item.kind === 'notice' && item.code === 'init' && turn.some((other) => other.kind === 'assistant')) {
      restart = turn.length;
    }
    turn.push(item);
  }
  close(live);
  return folding;
}

function asStep(item: TranscriptItem, folded: ReadonlySet<Id>): StepItem | null {
  if (item.kind === 'thinking' || item.kind === 'tool') return item;
  if (item.kind === 'assistant' && (item.parentToolUseId || folded.has(item.id))) return item;
  if (item.kind === 'notice' && folded.has(item.id)) return item;
  return null;
}

function plainBlock(item: UserItem | AssistantItem | NoticeItem | ResultItem): Block {
  switch (item.kind) {
    case 'user':
      return { kind: 'user', key: item.id, item };
    case 'assistant':
      return { kind: 'assistant', key: item.id, item };
    case 'notice':
      return { kind: 'notice', key: item.id, item };
    case 'result':
      return { kind: 'result', key: item.id, item };
  }
}

/**
 * Turn the flat transcript into what the conversation shows: user bubbles,
 * answers, notices, results, and one activity group for the work before each
 * answer: thinking, tools, notes along the way and quiet notices. `live` says
 * that the last turn is still going. An item produced inside a subagent nests under the tool
 * step that started it, even when that step sits in an earlier group, so a
 * background agent keeps reporting in one place.
 */
export function groupTranscript(items: readonly TranscriptItem[], live = false): Block[] {
  const { folded, tail } = foldItems(items, live);
  const blocks: Block[] = [];
  let open: ActivityBlock | null = null;
  /** The newest group of the turn, open or not. */
  let recent: ActivityBlock | null = null;
  const owners = new Map<string, { step: ActivityStep; block: ActivityBlock }>();

  for (const raw of items) {
    // A notice the mirror emptied (one of a folded run) is not shown at all.
    if (raw.kind === 'notice' && !raw.text) continue;
    const item = asStep(raw, folded);
    if (!item) {
      if (open) {
        // A user message can arrive long after the work stopped, so it says nothing about the end.
        open.endTs = raw.kind === 'user' ? null : raw.ts;
        open = null;
      }
      if (raw.kind === 'user' || raw.kind === 'result') recent = null;
      if (raw.kind !== 'thinking' && raw.kind !== 'tool') blocks.push(plainBlock(raw));
      continue;
    }

    const step: ActivityStep = { item, children: [] };
    const owner = item.parentToolUseId ? owners.get(item.parentToolUseId) : undefined;
    let home: ActivityBlock;
    if (owner) {
      owner.step.children.push(step);
      home = owner.block;
    } else if (!open && recent && tail.has(item.id)) {
      recent.steps.push(step);
      home = recent;
    } else {
      if (!open) {
        open = { kind: 'activity', key: item.id, items: [], steps: [], endTs: null };
        blocks.push(open);
        recent = open;
      }
      open.steps.push(step);
      home = open;
    }
    home.items.push(item);
    if (item.kind === 'tool') owners.set(item.toolUseId, { step, block: home });
  }
  return blocks;
}

function sameBlock(a: Block, b: Block): boolean {
  if (a.kind === 'activity' || b.kind === 'activity') {
    if (a.kind !== 'activity' || b.kind !== 'activity') return false;
    if (a.endTs !== b.endTs || a.items.length !== b.items.length) return false;
    return a.items.every((item, index) => item === b.items[index]);
  }
  return a.kind === b.kind && a.item === b.item;
}

/**
 * Reuse the previous block objects wherever nothing changed, so memoized rows
 * skip rendering while one answer streams. Returns `prev` itself when the
 * whole list is unchanged.
 */
export function reconcileBlocks(prev: readonly Block[], next: readonly Block[]): Block[] {
  const byKey = new Map(prev.map((block) => [block.key, block]));
  let changed = prev.length !== next.length;
  const out = next.map((block, index) => {
    const old = byKey.get(block.key);
    if (old && sameBlock(old, block)) {
      if (prev[index] !== old) changed = true;
      return old;
    }
    changed = true;
    return block;
  });
  return changed ? out : (prev as Block[]);
}

/** True when two step trees hold the very same items, for memoized step rows. */
export function sameStep(a: ActivityStep, b: ActivityStep): boolean {
  if (a.item !== b.item || a.children.length !== b.children.length) return false;
  return a.children.every((child, index) => sameStep(child, b.children[index]!));
}

const EDIT_TOOLS = new Set(['Edit', 'Write', 'MultiEdit', 'NotebookEdit']);
const SUBAGENT_TOOLS = new Set(['Task', 'Agent']);

export function isEditTool(name: string): boolean {
  return EDIT_TOOLS.has(name);
}

export function isSubagentTool(name: string): boolean {
  return SUBAGENT_TOOLS.has(name);
}

export interface ActivitySummary {
  startTs: number;
  durationMs: number;
  tools: number;
  thoughts: number;
  /** Texts the agent or a subagent wrote along the way. */
  notes: number;
  /** Reports of background tasks. */
  reports: number;
  /** The text of every other notice in the group, in order. */
  notices: string[];
  edits: number;
  subagents: number;
  failed: number;
  denied: number;
  running: number;
}

export function summarizeActivity(block: ActivityBlock): ActivitySummary {
  const summary: ActivitySummary = {
    startTs: block.items[0]?.ts ?? 0,
    durationMs: 0,
    tools: 0,
    thoughts: 0,
    notes: 0,
    reports: 0,
    notices: [],
    edits: 0,
    subagents: 0,
    failed: 0,
    denied: 0,
    running: 0,
  };
  // A notice can come in hours before or after the work, so only the work itself sets the clock.
  const timed = block.items.filter((item) => item.kind !== 'notice');
  if (timed.length) summary.startTs = Math.min(...timed.map((item) => item.ts));
  let end = block.endTs ?? 0;
  for (const item of timed) end = Math.max(end, item.ts + (item.kind === 'tool' ? (item.elapsedMs ?? 0) : 0));
  for (const item of block.items) {
    if (item.kind === 'thinking') summary.thoughts += 1;
    if (item.kind === 'assistant') summary.notes += 1;
    if (item.kind === 'notice') {
      const report = taskReportOf(item);
      if (report) summary.reports += 1;
      else summary.notices.push(noticeTitle(item));
      if (report?.outcome === 'failed' || item.level === 'error') summary.failed += 1;
    }
    if (item.kind !== 'tool') continue;
    summary.tools += 1;
    if (isEditTool(item.name) || item.diff) summary.edits += 1;
    if (isSubagentTool(item.name)) summary.subagents += 1;
    if (item.status === 'error') summary.failed += 1;
    if (item.status === 'denied') summary.denied += 1;
    if (item.status === 'running') summary.running += 1;
  }
  summary.durationMs = Math.max(0, end - summary.startTs);
  return summary;
}

/** One line for a notice inside a group. The start line of a session is long, so it gets a name. */
export function noticeTitle(item: NoticeItem): string {
  if (item.code === 'init' && item.text.startsWith('Started ')) return 'Session started';
  return firstLine(item.text, 90);
}

function plural(count: number, word: string): string {
  return `${count} ${word}${count === 1 ? '' : 's'}`;
}

function shortDuration(ms: number): string {
  const s = Math.max(1, Math.round(ms / 1000));
  if (s < 60) return `${s}s`;
  const m = Math.floor(s / 60);
  if (m < 60) return `${m}m ${s % 60}s`;
  return `${Math.floor(m / 60)}h ${m % 60}m`;
}

/** The quiet line a finished group collapses to: "Worked for 42s · 6 tools · 2 edits". */
export function activityLine(summary: ActivitySummary): string {
  // Notices with no work around them did not take the agent any time.
  const idle = !summary.tools && !summary.thoughts && !summary.notes;
  const quiet = summary.reports
    ? plural(summary.reports, 'background task update')
    : summary.notices.length === 1
      ? summary.notices[0]!
      : plural(summary.notices.length, 'system note');
  const parts = [
    idle
      ? quiet
      : `${summary.tools ? 'Worked' : 'Thought'} for ${shortDuration(summary.durationMs)}`,
  ];
  if (summary.tools) parts.push(plural(summary.tools, 'tool'));
  if (summary.edits) parts.push(plural(summary.edits, 'edit'));
  if (summary.subagents) parts.push(plural(summary.subagents, 'subagent'));
  if (summary.failed) parts.push(`${summary.failed} failed`);
  if (summary.denied) parts.push(`${summary.denied} denied`);
  return parts.join(' · ');
}

/** True when any thinking item inside the group is still streaming. */
export function hasStreamingThinking(block: ActivityBlock): boolean {
  return block.items.some((item) => item.kind === 'thinking' && item.streaming);
}

/** What the live card names as the current step, or null when the caller should fall back. */
export function currentStepLabel(block: ActivityBlock): string | null {
  for (let i = block.items.length - 1; i >= 0; i--) {
    const item = block.items[i]!;
    if (item.kind === 'tool' && item.status === 'running') return item.summary || item.name;
  }
  if (hasStreamingThinking(block)) return 'Thinking';
  return null;
}

/**
 * True when the agent is actively working (or a newly sent message is in
 * flight) and the last block of the transcript does not already render a live
 * activity card or an actively streaming reply.
 */
export function needsTrailingThinkingCard(
  blocks: readonly Block[],
  phase: SessionPhase,
  hasPendingSend = false,
): boolean {
  if (hasPendingSend) return true;
  if (phase !== 'running') return false;
  const last = blocks[blocks.length - 1];
  if (!last) return true;
  if (last.kind === 'activity') return false;
  if (last.kind === 'assistant' && last.item.streaming) return false;
  return true;
}

/** The newest thinking text or note of a group, for the live card. */
export function latestThinking(block: ActivityBlock): string {
  for (let i = block.items.length - 1; i >= 0; i--) {
    const item = block.items[i]!;
    if (item.kind === 'thinking' && item.text.trim()) return item.text;
    if (item.kind === 'assistant' && !item.parentToolUseId && item.text.trim()) return plainInline(item.text);
  }
  return '';
}

/** One file the agent changed during a turn, with the lines it added and removed across every edit. */
export interface TurnFileChange {
  path: string;
  insertions: number;
  deletions: number;
  /** The last edit of the file in this turn failed or was refused. */
  failed: boolean;
}

/**
 * The files changed in each turn, keyed by the id of the result item that
 * ends the turn. A turn starts at the newest user message before the result.
 * Subagent edits count too: they changed the working tree all the same.
 */
export function turnFileChanges(items: readonly TranscriptItem[]): Map<Id, TurnFileChange[]> {
  const byResult = new Map<Id, TurnFileChange[]>();
  let current = new Map<string, TurnFileChange>();
  for (const item of items) {
    if (item.kind === 'user' && !item.parentToolUseId) {
      current = new Map();
      continue;
    }
    if (item.kind === 'tool') {
      const path = editedPathOf(item);
      if (!path) continue;
      const counts = countDiffLines(item.diff);
      const entry = current.get(path) ?? { path, insertions: 0, deletions: 0, failed: false };
      entry.insertions += counts.insertions;
      entry.deletions += counts.deletions;
      entry.failed = item.status === 'error' || item.status === 'denied';
      current.set(path, entry);
      continue;
    }
    if (item.kind === 'result') {
      if (current.size) byResult.set(item.id, [...current.values()]);
      // The next turn starts from nothing, even without a user message in between (queued or automatic turns).
      current = new Map();
    }
  }
  return byResult;
}

/**
 * The error notice that "Retry" belongs to: the last one after the newest
 * user message. Older failures only offer a copy.
 */
export function retryTargetId(items: readonly TranscriptItem[]): string | null {
  for (let i = items.length - 1; i >= 0; i--) {
    const item = items[i]!;
    if (item.kind === 'user') return null;
    if (item.kind === 'notice' && item.level === 'error') return item.id;
  }
  return null;
}
