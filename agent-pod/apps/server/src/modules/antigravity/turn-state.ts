import fs from 'node:fs';
import type { ConversationRow } from './summaries.ts';
import { parseTranscript, stepTime, toolCallsOf, type AgStep } from './transcript.ts';

/** How much of the end of a transcript is read to see where the conversation stands. */
const TAIL_BYTES = 512 * 1024;
/** The index is written right after the transcript, so a small gap between the two is normal. */
const INDEX_GRACE_MS = 1_000;
/** How long a turn may write nothing before it no longer counts as working. */
const THINKING_QUIET_MS = 5 * 60_000;
const TOOL_QUIET_MS = 30 * 60_000;
const QUESTION_QUIET_MS = 12 * 3600_000;

const RUNNING = 'CASCADE_RUN_STATUS_RUNNING';
const IDLE = 'CASCADE_RUN_STATUS_IDLE';

/** Where a conversation stands according to its own transcript. */
export interface TurnTail {
  lastIndex: number;
  lastStepAt: number;
  lastUserAt: number | null;
  lastUserIndex: number | null;
  /** How long the turn may stay quiet and still be working. 0 when it ended, null when the steps do not say. */
  quietMs: number | null;
  mtimeMs: number;
}

/** What the last steps say about the turn. A reply without tool calls ends it, everything else is followed by more. */
export function tailOf(steps: AgStep[], mtimeMs: number): TurnTail | null {
  const last = steps[steps.length - 1];
  if (!last) return null;
  const user = steps.findLast((step) => step.type === 'USER_INPUT');
  const word = steps.findLast((step) => step.type !== 'CHECKPOINT' && step.type !== 'EPHEMERAL_MESSAGE');
  let quietMs: number | null = THINKING_QUIET_MS;
  // The app retries after some errors, and only the index knows whether it will.
  if (!word || word.type === 'ERROR_MESSAGE') quietMs = null;
  else if (word.type === 'PLANNER_RESPONSE') {
    const calls = toolCallsOf(word);
    if (!calls.length) quietMs = 0;
    else quietMs = calls.some((call) => call.name === 'ask_question' || call.name === 'ask_permission') ? QUESTION_QUIET_MS : TOOL_QUIET_MS;
  }
  return {
    lastIndex: last.step_index,
    lastStepAt: stepTime(last, mtimeMs),
    lastUserAt: user ? stepTime(user, mtimeMs) : null,
    lastUserIndex: user?.step_index ?? null,
    quietMs,
    mtimeMs,
  };
}

/**
 * The index row, corrected when the transcript is ahead of it.
 *
 * Several Antigravity windows with their own profile share one index, and each
 * writes what it last knew. A conversation that one of them is working on can
 * therefore sit in the index as idle, with an old step count, for minutes or
 * for good. The transcript is written by the process that does the work.
 */
export function correctedRow(row: ConversationRow, tail: TurnTail, now: number, stoppedAt = 0): ConversationRow {
  if (tail.lastIndex < row.stepCount) return row;
  let status = row.status;
  if (tail.quietMs !== null) {
    const stopped = stoppedAt > 0 && tail.lastStepAt <= stoppedAt;
    status = tail.quietMs > 0 && !stopped && now - tail.mtimeMs < tail.quietMs ? RUNNING : IDLE;
  }
  return {
    ...row,
    status,
    stepCount: tail.lastIndex + 1,
    lastModifiedAt: Math.max(row.lastModifiedAt, tail.lastStepAt),
    lastUserInputAt: Math.max(row.lastUserInputAt ?? 0, tail.lastUserAt ?? 0) || null,
    lastUserInputStep: Math.max(row.lastUserInputStep, tail.lastUserIndex ?? -1),
  };
}

/** Reads the end of transcripts that are newer than the index, once per change of the file. */
export class TurnTails {
  private readonly cache = new Map<string, { size: number; mtimeMs: number; tail: TurnTail | null }>();

  /** Null when the file is no newer than the index row, or cannot be read. */
  newerThan(row: ConversationRow, file: string | null): TurnTail | null {
    if (!file) return null;
    try {
      const { size, mtimeMs } = fs.statSync(file);
      if (mtimeMs <= row.lastModifiedAt + INDEX_GRACE_MS) return null;
      const cached = this.cache.get(file);
      if (cached && cached.size === size && cached.mtimeMs === mtimeMs) return cached.tail;
      const tail = tailOf(parseTranscript(this.readEnd(file, size)), mtimeMs);
      if (this.cache.size > 512) this.cache.clear();
      this.cache.set(file, { size, mtimeMs, tail });
      return tail;
    } catch {
      return null;
    }
  }

  private readEnd(file: string, size: number): string {
    const start = Math.max(0, size - TAIL_BYTES);
    const buffer = Buffer.alloc(size - start);
    const fd = fs.openSync(file, 'r');
    try {
      const read = fs.readSync(fd, buffer, 0, buffer.length, start);
      // Cut into the middle of the file, the first line is a fragment and does not parse.
      return buffer.toString('utf8', 0, read);
    } finally {
      fs.closeSync(fd);
    }
  }
}
