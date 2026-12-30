import fs from 'node:fs';
import fsp from 'node:fs/promises';
import path from 'node:path';
import type { Id, TranscriptItem, TranscriptPage } from '@pod/protocol';
import type { Bus } from './bus.ts';

type DistributiveOmit<T, K extends keyof T> = T extends unknown ? Omit<T, K> : never;

/** A transcript item before the store assigns its sequence number. */
export type NewTranscriptItem = DistributiveOmit<TranscriptItem, 'seq'>;

type Record_ =
  | { t: 'a'; item: TranscriptItem }
  | { t: 'p'; id: Id; patch: Partial<TranscriptItem> };

interface Loaded {
  items: TranscriptItem[];
  index: Map<Id, number>;
  lastSeq: number;
}

/**
 * Normalized session transcripts. Kept in memory once loaded and persisted
 * as an append-only JSONL log of appends and patches, one file per session.
 * Streamed text deltas mutate memory only; the final text is persisted by
 * the patch that ends the stream.
 */
export class TranscriptStore {
  private readonly cache = new Map<Id, Loaded>();
  private readonly dir: string;

  constructor(
    dataDir: string,
    private readonly bus: Bus,
  ) {
    this.dir = path.join(dataDir, 'transcripts');
    fs.mkdirSync(this.dir, { recursive: true, mode: 0o700 });
  }

  private file(sessionId: Id): string {
    return path.join(this.dir, `${sessionId}.jsonl`);
  }

  private loadSync(sessionId: Id): Loaded {
    const cached = this.cache.get(sessionId);
    if (cached) return cached;
    const loaded: Loaded = { items: [], index: new Map(), lastSeq: 0 };
    let raw = '';
    try {
      raw = fs.readFileSync(this.file(sessionId), 'utf8');
    } catch {
      // No transcript yet.
    }
    for (const line of raw.split('\n')) {
      if (!line) continue;
      let record: Record_;
      try {
        record = JSON.parse(line) as Record_;
      } catch {
        continue; // A torn final line after a crash is expected and harmless.
      }
      if (record.t === 'a') {
        loaded.index.set(record.item.id, loaded.items.length);
        loaded.items.push(record.item);
        loaded.lastSeq = Math.max(loaded.lastSeq, record.item.seq);
      } else {
        const at = loaded.index.get(record.id);
        if (at !== undefined) {
          loaded.items[at] = { ...loaded.items[at], ...record.patch } as TranscriptItem;
        }
      }
    }
    // Anything still marked as streaming or running was cut off by a restart.
    loaded.items = loaded.items.map((item) => {
      if ((item.kind === 'assistant' || item.kind === 'thinking') && item.streaming) {
        return { ...item, streaming: false };
      }
      if (item.kind === 'tool' && item.status === 'running') {
        return { ...item, status: 'error', result: item.result ?? 'Interrupted by a restart.' };
      }
      return item;
    });
    this.cache.set(sessionId, loaded);
    return loaded;
  }

  private persist(sessionId: Id, record: Record_): void {
    fs.appendFile(this.file(sessionId), `${JSON.stringify(record)}\n`, { mode: 0o600 }, () => {});
  }

  length(sessionId: Id): number {
    return this.loadSync(sessionId).items.length;
  }

  all(sessionId: Id): TranscriptItem[] {
    return this.loadSync(sessionId).items;
  }

  /**
   * The items of a session for a one-off read, such as a search across every
   * conversation. A transcript nobody had open is not kept in memory afterwards.
   */
  read(sessionId: Id): TranscriptItem[] {
    const wasLoaded = this.cache.has(sessionId);
    const items = this.loadSync(sessionId).items;
    if (!wasLoaded) this.cache.delete(sessionId);
    return items;
  }

  get(sessionId: Id, itemId: Id): TranscriptItem | undefined {
    const loaded = this.loadSync(sessionId);
    const at = loaded.index.get(itemId);
    return at === undefined ? undefined : loaded.items[at];
  }

  /** Append items, assign sequence numbers, persist and notify subscribers. */
  append(sessionId: Id, ...items: NewTranscriptItem[]): TranscriptItem[] {
    const loaded = this.loadSync(sessionId);
    const stamped: TranscriptItem[] = [];
    for (const item of items) {
      const full = { ...item, seq: ++loaded.lastSeq } as TranscriptItem;
      loaded.index.set(full.id, loaded.items.length);
      loaded.items.push(full);
      this.persist(sessionId, { t: 'a', item: full });
      stamped.push(full);
    }
    if (stamped.length) this.bus.publish({ type: 'transcript.append', sessionId, items: stamped });
    return stamped;
  }

  /** Merge fields into an existing item, persist and notify. */
  patch(sessionId: Id, itemId: Id, patch: Partial<TranscriptItem>): void {
    const loaded = this.loadSync(sessionId);
    const at = loaded.index.get(itemId);
    if (at === undefined) return;
    loaded.items[at] = { ...loaded.items[at], ...patch } as TranscriptItem;
    this.persist(sessionId, { t: 'p', id: itemId, patch });
    this.bus.publish({ type: 'transcript.patch', sessionId, id: itemId, patch });
  }

  /** Append streamed text to an assistant or thinking item. Memory only. */
  delta(sessionId: Id, itemId: Id, text: string): void {
    if (!text) return;
    const loaded = this.loadSync(sessionId);
    const at = loaded.index.get(itemId);
    if (at === undefined) return;
    const item = loaded.items[at];
    if (!item || (item.kind !== 'assistant' && item.kind !== 'thinking')) return;
    loaded.items[at] = { ...item, text: item.text + text };
    this.bus.publish({ type: 'transcript.delta', sessionId, id: itemId, text, offset: item.text.length });
  }

  /** Newest `limit` items, optionally only those before a sequence number. */
  page(sessionId: Id, opts: { before?: number; limit?: number } = {}): TranscriptPage {
    const loaded = this.loadSync(sessionId);
    const limit = Math.min(Math.max(opts.limit ?? 400, 1), 2000);
    const end =
      opts.before === undefined ? loaded.items.length : loaded.items.findIndex((i) => i.seq >= opts.before!);
    const stop = end === -1 ? loaded.items.length : end;
    const start = Math.max(0, stop - limit);
    return {
      sessionId,
      items: loaded.items.slice(start, stop),
      lastSeq: loaded.lastSeq,
      hasMoreBefore: start > 0,
    };
  }

  async remove(sessionId: Id): Promise<void> {
    this.cache.delete(sessionId);
    await fsp.rm(this.file(sessionId), { force: true });
  }

  /** Drop the in-memory copy of a session nobody is looking at. */
  evict(sessionId: Id): void {
    this.cache.delete(sessionId);
  }
}
