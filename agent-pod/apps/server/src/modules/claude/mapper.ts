import type { Id, ToolItem, ToolStatus, TranscriptItem } from '@pod/protocol';
import type { NewTranscriptItem } from '../../core/transcripts.ts';
import { newId } from '../../util/ids.ts';
import { diffFromStructuredPatch, toolDiff } from './diff.ts';
import { asRecord, asString, clampStrings, toolResultText, truncate } from './text.ts';
import { isAgentTool, isDiffTool, summarizeTool } from './tool-summary.ts';

/** Where mapped items go. The session manager binds this to one session's transcript. */
export interface TranscriptSink {
  append(item: NewTranscriptItem): TranscriptItem;
  patch(id: Id, patch: Partial<TranscriptItem>): void;
  delta(id: Id, text: string): void;
}

/** Things the session manager reacts to; the transcript itself is written through the sink. */
export type MapperEvent =
  | { type: 'activity'; text: string }
  | { type: 'tool_start'; toolUseId: string; name: string; summary: string; top: boolean; input: unknown }
  | { type: 'tool_end'; toolUseId: string; name: string; status: ToolStatus; top: boolean }
  /** Final text of a top-level assistant block, for the answer preview. */
  | { type: 'answer'; text: string }
  /** Token usage of a top-level model call, for the context fill estimate. */
  | { type: 'usage'; usage: unknown; model: string | null };

interface Block {
  kind: 'text' | 'thinking' | 'other';
  itemId: Id | null;
  text: string;
  done: boolean;
}

interface Stream {
  messageId: string | null;
  blocks: Map<number, Block>;
}

interface ToolRecord {
  itemId: Id;
  name: string;
  startedAt: number;
  top: boolean;
  filePath: string | null;
  status: ToolStatus;
}

export interface MapperOptions {
  cwd: string;
  now?: () => number;
}

/**
 * Turns the SDK's message stream into Pod transcript items.
 *
 * With partial messages on, the CLI sends each content block twice: first as
 * stream events (start, deltas, stop), then as a complete assistant message
 * carrying just that block. Text and thinking items are created from the
 * stream so tokens show up as they arrive, and the complete message then
 * settles the final text. Blocks that never streamed (subagent output,
 * synthetic messages, imported history) are appended whole.
 */
export class TranscriptMapper {
  /** Open streams, one per conversation thread: '' is the main thread, otherwise the subagent's tool_use id. */
  private readonly streams = new Map<string, Stream>();
  /**
   * Streams that were closed before their complete messages arrived, by
   * message id. After an interrupt the CLI still sends the cut-off message
   * whole; it has to land in the item that streamed it, not in a new one.
   */
  private readonly closedEarly = new Map<string, Stream>();
  private readonly tools = new Map<string, ToolRecord>();
  private readonly denied = new Set<string>();
  private readonly cwd: string;
  private readonly now: () => number;

  constructor(
    private readonly sink: TranscriptSink,
    opts: MapperOptions,
  ) {
    this.cwd = opts.cwd;
    this.now = opts.now ?? Date.now;
  }

  private nested(parent: string | null): { parentToolUseId?: string } {
    return parent ? { parentToolUseId: parent } : {};
  }

  handleStreamEvent(message: { event: unknown; parent_tool_use_id: string | null }): MapperEvent[] {
    const parent = message.parent_tool_use_id ?? null;
    const key = parent ?? '';
    const event = asRecord(message.event);

    if (event.type === 'message_start') {
      this.settleStream(key);
      this.streams.set(key, { messageId: asString(asRecord(event.message).id), blocks: new Map() });
      return parent ? [] : [{ type: 'activity', text: 'Thinking' }];
    }

    let stream = this.streams.get(key);
    if (!stream) {
      stream = { messageId: null, blocks: new Map() };
      this.streams.set(key, stream);
    }
    const index = typeof event.index === 'number' ? event.index : -1;

    if (event.type === 'content_block_start') {
      const block = asRecord(event.content_block);
      const type = asString(block.type) ?? '';
      if (type === 'text') {
        const item = this.sink.append({
          id: newId('itm'),
          ts: this.now(),
          kind: 'assistant',
          text: '',
          streaming: true,
          ...this.nested(parent),
        });
        const record: Block = { kind: 'text', itemId: item.id, text: '', done: false };
        stream.blocks.set(index, record);
        const initial = asString(block.text);
        if (initial) {
          record.text = initial;
          this.sink.delta(item.id, initial);
        }
        return parent ? [] : [{ type: 'activity', text: 'Writing' }];
      }
      if (type === 'thinking' || type === 'redacted_thinking') {
        // Thinking often arrives with no readable text at all, so the item waits for the first real delta.
        stream.blocks.set(index, { kind: 'thinking', itemId: null, text: '', done: false });
        return parent ? [] : [{ type: 'activity', text: 'Thinking' }];
      }
      stream.blocks.set(index, { kind: 'other', itemId: null, text: '', done: false });
      const name = asString(block.name);
      // A large Write streams its input for a while before the complete tool call arrives.
      return !parent && type.endsWith('tool_use') && name ? [{ type: 'activity', text: `Preparing ${name}` }] : [];
    }

    if (event.type === 'content_block_delta') {
      const block = stream.blocks.get(index);
      if (!block || block.done) return [];
      const delta = asRecord(event.delta);
      if (delta.type === 'text_delta' && block.kind === 'text' && block.itemId) {
        const text = asString(delta.text) ?? '';
        if (!text) return [];
        block.text += text;
        this.sink.delta(block.itemId, text);
      } else if (delta.type === 'thinking_delta' && block.kind === 'thinking') {
        const text = asString(delta.thinking) ?? '';
        if (!text) return [];
        if (!block.itemId) {
          block.itemId = this.sink.append({
            id: newId('itm'),
            ts: this.now(),
            kind: 'thinking',
            text: '',
            streaming: true,
            ...this.nested(parent),
          }).id;
        }
        block.text += text;
        this.sink.delta(block.itemId, text);
      }
    }
    return [];
  }

  /** First open streamed block of a kind, in block order. Marks it settled. */
  private takeOpen(stream: Stream | null, kind: Block['kind']): Block | null {
    if (!stream) return null;
    const indexes = [...stream.blocks.keys()].sort((a, b) => a - b);
    for (const index of indexes) {
      const block = stream.blocks.get(index) as Block;
      if (block.kind === kind && !block.done) {
        block.done = true;
        return block;
      }
    }
    return null;
  }

  handleAssistant(message: { message: unknown; parent_tool_use_id: string | null }): MapperEvent[] {
    const parent = message.parent_tool_use_id ?? null;
    const body = asRecord(message.message);
    const content: unknown[] = Array.isArray(body.content)
      ? body.content
      : typeof body.content === 'string'
        ? [{ type: 'text', text: body.content }]
        : [];
    const open = this.streams.get(parent ?? '') ?? null;
    const messageId = asString(body.id);
    // Only blocks of the message that is streaming right now can settle a streamed item.
    const current = open && (open.messageId === null || messageId === null || open.messageId === messageId) ? open : null;
    const stream = current ?? (messageId ? (this.closedEarly.get(messageId) ?? null) : null);
    const events: MapperEvent[] = [];

    for (const raw of content) {
      const block = asRecord(raw);
      const type = asString(block.type) ?? '';
      if (type === 'text') {
        const text = asString(block.text) ?? '';
        const streamed = this.takeOpen(stream, 'text');
        if (streamed?.itemId) {
          this.sink.patch(streamed.itemId, { text, streaming: false });
        } else if (text.trim()) {
          this.sink.append({
            id: newId('itm'),
            ts: this.now(),
            kind: 'assistant',
            text,
            streaming: false,
            ...this.nested(parent),
          });
        }
        if (!parent && text.trim()) events.push({ type: 'answer', text });
      } else if (type === 'thinking') {
        const text = asString(block.thinking) ?? '';
        const streamed = this.takeOpen(stream, 'thinking');
        if (streamed?.itemId) {
          this.sink.patch(streamed.itemId, { text: text || streamed.text, streaming: false });
        } else if (text.trim()) {
          this.sink.append({
            id: newId('itm'),
            ts: this.now(),
            kind: 'thinking',
            text,
            streaming: false,
            ...this.nested(parent),
          });
        }
      } else if (type === 'redacted_thinking') {
        this.takeOpen(stream, 'thinking');
      } else if (type.endsWith('tool_use')) {
        const id = asString(block.id);
        const name = asString(block.name);
        if (id && name) events.push(...this.startTool(parent, id, name, block.input));
      } else if (typeof block.tool_use_id === 'string') {
        // Server-side tools report their result inside the assistant message.
        const inner = asString(asRecord(block.content).type) ?? '';
        const failed = inner.endsWith('error') || block.is_error === true;
        events.push(...this.finishTool(block.tool_use_id, failed, block.content, undefined));
      }
    }

    if (!parent && body.usage) events.push({ type: 'usage', usage: body.usage, model: asString(body.model) });
    return events;
  }

  private startTool(parent: string | null, toolUseId: string, name: string, input: unknown): MapperEvent[] {
    if (this.tools.has(toolUseId)) return [];
    const summary = summarizeTool(name, input, this.cwd);
    const now = this.now();
    const item = this.sink.append({
      id: newId('itm'),
      ts: now,
      kind: 'tool',
      toolUseId,
      name,
      summary,
      input: clampStrings(input),
      status: 'running',
      result: null,
      resultTruncated: false,
      elapsedMs: null,
      diff: toolDiff(name, input, this.cwd),
      ...this.nested(parent),
    });
    const fields = asRecord(input);
    this.tools.set(toolUseId, {
      itemId: item.id,
      name,
      startedAt: now,
      top: !parent,
      filePath: asString(fields.file_path) ?? asString(fields.notebook_path),
      status: 'running',
    });
    return [
      { type: 'tool_start', toolUseId, name, summary, top: !parent, input },
      { type: 'activity', text: summary },
    ];
  }

  private finishTool(toolUseId: string, failed: boolean, content: unknown, structured: unknown): MapperEvent[] {
    const tool = this.tools.get(toolUseId);
    if (!tool || tool.status !== 'running') return [];
    const { text, truncated } = truncate(toolResultText(content));
    const status: ToolStatus = failed ? (this.denied.has(toolUseId) ? 'denied' : 'error') : 'done';
    tool.status = status;
    const patch: Partial<ToolItem> = {
      status,
      result: text,
      resultTruncated: truncated,
      elapsedMs: Math.max(0, this.now() - tool.startedAt),
    };
    if (!failed && isDiffTool(tool.name) && structured !== undefined) {
      const diff = diffFromStructuredPatch(tool.filePath ?? '', structured, this.cwd);
      if (diff) patch.diff = diff;
    }
    this.sink.patch(tool.itemId, patch);
    return [{ type: 'tool_end', toolUseId, name: tool.name, status, top: tool.top }];
  }

  /** Tool results come back inside user-role messages. Anything else in them is the CLI's own bookkeeping. */
  handleUser(message: { message: unknown; parent_tool_use_id: string | null; tool_use_result?: unknown }): MapperEvent[] {
    const content = asRecord(message.message).content;
    if (!Array.isArray(content)) return [];
    const results = content.map(asRecord).filter((block) => block.type === 'tool_result' && typeof block.tool_use_id === 'string');
    const events: MapperEvent[] = [];
    for (const block of results) {
      // The structured result describes one call, so it is only trusted when the message carries one.
      const structured = results.length === 1 ? message.tool_use_result : undefined;
      events.push(...this.finishTool(block.tool_use_id as string, block.is_error === true, block.content, structured));
    }
    return events;
  }

  /** Remember that the user (or a rule) refused this call, so its failure reads as "denied". */
  markDenied(toolUseId: string): void {
    this.denied.add(toolUseId);
    const tool = this.tools.get(toolUseId);
    if (tool && tool.status === 'error') {
      tool.status = 'denied';
      this.sink.patch(tool.itemId, { status: 'denied' });
    }
  }

  private settleStream(key: string): void {
    const stream = this.streams.get(key);
    if (!stream) return;
    let unsettled = false;
    for (const block of stream.blocks.values()) {
      if (block.done) continue;
      if (block.itemId) {
        this.sink.patch(block.itemId, { text: block.text, streaming: false });
        unsettled = true;
      } else {
        block.done = true;
      }
    }
    this.streams.delete(key);
    // Blocks that showed text stay claimable by their complete message, should it still come.
    if (unsettled && stream.messageId) {
      this.closedEarly.set(stream.messageId, stream);
      if (this.closedEarly.size > 20) this.closedEarly.delete(this.closedEarly.keys().next().value as string);
    }
  }

  /** Close every item that is still streaming, keeping the text received so far. */
  finishStreaming(): void {
    for (const key of [...this.streams.keys()]) this.settleStream(key);
  }

  /** Mark tool calls that will never report back, after an interrupt or a crash. */
  failRunningTools(reason: string): void {
    const now = this.now();
    for (const tool of this.tools.values()) {
      if (tool.status !== 'running') continue;
      tool.status = 'error';
      this.sink.patch(tool.itemId, { status: 'error', result: reason, elapsedMs: Math.max(0, now - tool.startedAt) });
    }
  }

  runningAgentCalls(): string[] {
    const ids: string[] = [];
    for (const [id, tool] of this.tools) if (tool.status === 'running' && isAgentTool(tool.name)) ids.push(id);
    return ids;
  }

  isRunning(toolUseId: string): boolean {
    return this.tools.get(toolUseId)?.status === 'running';
  }

  /** Forget finished calls. Called between turns so a long session does not accumulate them. */
  prune(): void {
    this.closedEarly.clear();
    for (const [id, tool] of this.tools) {
      if (tool.status !== 'running') {
        this.tools.delete(id);
        this.denied.delete(id);
      }
    }
  }
}
