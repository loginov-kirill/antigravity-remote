import fs from 'node:fs';
import fsp from 'node:fs/promises';
import path from 'node:path';
import { PRODUCT_NAME, type Id, type TranscriptItem, type TranscriptPage } from '@pod/protocol';
import type { Bus } from './bus.ts';
import { FileQueue } from './file-queue.ts';
import { createLogger } from './log.ts';
import { chronologicalOrder, keyOf, parseRecord, type TranscriptRecord } from './transcript-log.ts';
import { REPAIR_SUFFIX, repairTranscript } from './transcript-repair.ts';

const log = createLogger('transcripts');

type DistributiveOmit<T, K extends keyof T> = T extends unknown ? Omit<T, K> : never;

/** A transcript item before the store assigns its sequence number. */
export type NewTranscriptItem = DistributiveOmit<TranscriptItem, 'seq'>;

interface Loaded {
  items: TranscriptItem[];
  index: Map<Id, number>;
  lastSeq: number;
}

/** What one pass over the stored files did. */
export interface RepairSummary {
  checked: number;
  repaired: number;
  failed: number;
}

const FILE_SUFFIX = '.jsonl';
/** Tries per file before a closing daemon gives up on a disk that refuses the write. */
const CLOSE_ATTEMPTS = 3;
const CLOSE_PAUSE_MS = 100;

/**
 * Normalized session transcripts. Kept in memory once loaded and persisted
 * as an append-only JSONL log of appends and patches, one file per session.
 * Streamed text deltas mutate memory only; the final text is persisted by
 * the patch that ends the stream.
 *
 * Every write, rewrite and removal of a file goes through one queue per
 * session, so the lines land in the order they were made. While a session has
 * unwritten lines it stays in memory, which keeps a reload from missing them.
 */
export class TranscriptStore {
  private readonly cache = new Map<Id, Loaded>();
  private readonly dir: string;
  private readonly backupDir: string;
  private readonly repairMark: string;
  private readonly queues = new Map<Id, FileQueue>();
  /** Sessions with a removal under way. Their file counts as gone already. */
  private readonly removing = new Map<Id, number>();
  /** Sessions whose latest write failed. */
  private readonly failing = new Set<Id>();
  /** Sessions found shuffled while loading, waiting for a rewrite. */
  private readonly shuffled = new Set<Id>();
  private repairing: Promise<RepairSummary> | null = null;
  private repairAllowed = false;
  private closing = false;

  constructor(
    dataDir: string,
    private readonly bus: Bus,
  ) {
    this.dir = path.join(dataDir, 'transcripts');
    this.backupDir = path.join(dataDir, 'transcripts-backup');
    this.repairMark = path.join(dataDir, 'transcripts-repair.json');
    fs.mkdirSync(this.dir, { recursive: true, mode: 0o700 });
  }

  private file(sessionId: Id): string {
    return path.join(this.dir, `${sessionId}${FILE_SUFFIX}`);
  }

  private queue(sessionId: Id): FileQueue {
    let queue = this.queues.get(sessionId);
    if (!queue) {
      queue = new FileQueue(this.file(sessionId), {
        onFailure: (err) => {
          log.error(`Could not write the transcript of session ${sessionId}, trying again`, err);
          // One message for the whole outage. A full disk hits every session at once.
          if (this.failing.size === 0) {
            this.bus.publish({
              type: 'toast',
              level: 'error',
              text: `${PRODUCT_NAME} cannot save the chat history right now. It keeps trying. Check the free disk space.`,
            });
          }
          this.failing.add(sessionId);
        },
        onRecovered: () => {
          this.failing.delete(sessionId);
          log.info(`The transcript of session ${sessionId} has no failed writes left`);
        },
      });
      this.queues.set(sessionId, queue);
    }
    return queue;
  }

  private loadSync(sessionId: Id): Loaded {
    const cached = this.cache.get(sessionId);
    if (cached) return cached;
    const loaded: Loaded = { items: [], index: new Map(), lastSeq: 0 };
    let raw = '';
    if (!this.removing.has(sessionId)) {
      try {
        raw = fs.readFileSync(this.file(sessionId), 'utf8');
      } catch (err) {
        // A missing file means no transcript yet.
        if ((err as NodeJS.ErrnoException).code !== 'ENOENT') {
          log.error(`Could not read the transcript of session ${sessionId}`, err);
        }
      }
    }
    // An unreadable line, such as a torn one after a crash, is expected and harmless.
    const records = raw
      .split('\n')
      .filter(Boolean)
      .map(parseRecord);
    const order = chronologicalOrder(records.map(keyOf));
    if (order) this.noteShuffled(sessionId);
    for (const record of order ? order.map((index) => records[index]) : records) {
      if (!record) continue;
      const at = loaded.index.get(record.t === 'a' ? record.item.id : record.id);
      if (record.t === 'p') {
        if (at !== undefined) loaded.items[at] = { ...loaded.items[at], ...record.patch } as TranscriptItem;
        continue;
      }
      const seq = Number.isFinite(record.item.seq) ? record.item.seq : loaded.lastSeq;
      // The same append twice is one item. The same id under a new number is another item.
      if (at !== undefined && loaded.items[at]?.seq === seq) continue;
      loaded.index.set(record.item.id, loaded.items.length);
      loaded.items.push({ ...record.item, seq });
      loaded.lastSeq = Math.max(loaded.lastSeq, seq);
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

  private persist(sessionId: Id, records: TranscriptRecord[]): void {
    this.queue(sessionId).append(records.map((record) => `${JSON.stringify(record)}\n`));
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
      stamped.push(full);
    }
    this.persist(
      sessionId,
      stamped.map((item) => ({ t: 'a', item })),
    );
    if (stamped.length) this.bus.publish({ type: 'transcript.append', sessionId, items: stamped });
    return stamped;
  }

  /** Merge fields into an existing item, persist and notify. */
  patch(sessionId: Id, itemId: Id, patch: Partial<TranscriptItem>): void {
    const loaded = this.loadSync(sessionId);
    const at = loaded.index.get(itemId);
    if (at === undefined) return;
    loaded.items[at] = { ...loaded.items[at], ...patch } as TranscriptItem;
    this.persist(sessionId, [{ t: 'p', id: itemId, patch }]);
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
    let start = Math.max(0, stop - limit);
    // Items that share a number stay on one page: the next one asks for everything before it.
    while (start > 0 && start < stop && loaded.items[start - 1]?.seq === loaded.items[start]?.seq) start -= 1;
    return {
      sessionId,
      items: loaded.items.slice(start, stop),
      lastSeq: loaded.lastSeq,
      hasMoreBefore: start > 0,
    };
  }

  /** Delete a transcript. Lines still waiting to be written go with it. */
  async remove(sessionId: Id): Promise<void> {
    this.cache.delete(sessionId);
    this.shuffled.delete(sessionId);
    const queue = this.queue(sessionId);
    queue.dropWrites();
    this.removing.set(sessionId, (this.removing.get(sessionId) ?? 0) + 1);
    try {
      await queue.exclusive(() => fsp.rm(this.file(sessionId), { force: true }));
    } finally {
      const left = (this.removing.get(sessionId) ?? 1) - 1;
      if (left > 0) this.removing.set(sessionId, left);
      else this.removing.delete(sessionId);
    }
  }

  /** Drop the in-memory copy of a session nobody is looking at, once all of it is on disk. */
  evict(sessionId: Id): void {
    const queue = this.queues.get(sessionId);
    if (!queue?.busy) {
      this.cache.delete(sessionId);
      return;
    }
    void queue.drain().then((written) => {
      if (written && !queue.busy) this.cache.delete(sessionId);
    });
  }

  /**
   * Wait until everything appended so far is on disk. Call this before reading,
   * copying or exporting a raw file. `false` means a write failed and is still
   * being retried.
   */
  async flush(sessionId?: Id): Promise<boolean> {
    const queues = sessionId === undefined ? [...this.queues.values()] : [this.queues.get(sessionId)];
    const results = await Promise.all(queues.map((queue) => queue?.drain() ?? true));
    return results.every(Boolean);
  }

  /** Stop background work and write what is pending. Called on shutdown, and safe to call again. */
  async close(): Promise<void> {
    this.closing = true;
    let written = await this.flush();
    for (let attempt = 1; !written && attempt < CLOSE_ATTEMPTS; attempt++) {
      await new Promise((resolve) => setTimeout(resolve, CLOSE_PAUSE_MS));
      written = await this.flush();
    }
    if (written) {
      await this.repairing;
      return;
    }
    for (const [sessionId, queue] of this.queues) {
      if (queue.pendingLines > 0) log.error(`Lost ${queue.pendingLines} unwritten lines of session ${sessionId}`);
    }
  }

  // ---------------------------------------------------------------------------
  // Repair of files written out of order by earlier versions
  // ---------------------------------------------------------------------------

  /**
   * Rewrite shuffled files in the background, one after the other. The first
   * run checks every file and leaves a mark once all of them are fine. After
   * that only a file that turns out shuffled when it is loaded is rewritten.
   *
   * Call this only when this daemon is known to be the only one on the data
   * directory, which is after its port is open.
   */
  repairStored(): Promise<RepairSummary> {
    this.repairAllowed = true;
    this.repairing ??= this.runRepairs().finally(() => {
      this.repairing = null;
      if (this.shuffled.size > 0 && !this.closing) void this.repairStored();
    });
    return this.repairing;
  }

  private noteShuffled(sessionId: Id): void {
    this.shuffled.add(sessionId);
    if (this.repairAllowed && !this.closing) void this.repairStored();
  }

  private async runRepairs(): Promise<RepairSummary> {
    const summary: RepairSummary = { checked: 0, repaired: 0, failed: 0 };
    const startedAt = Date.now();
    try {
      const fullPass = !fs.existsSync(this.repairMark);
      if (fullPass) {
        for (const name of await fsp.readdir(this.dir)) {
          if (name.endsWith(REPAIR_SUFFIX)) await fsp.rm(path.join(this.dir, name), { force: true });
          else if (name.endsWith(FILE_SUFFIX)) this.shuffled.add(name.slice(0, -FILE_SUFFIX.length));
        }
      }
      for (const sessionId of this.shuffled) {
        if (this.closing) return summary;
        this.shuffled.delete(sessionId);
        summary.checked += 1;
        try {
          const outcome = await repairTranscript({
            file: this.file(sessionId),
            backupDir: this.backupDir,
            queue: this.queue(sessionId),
            shouldStop: () => this.closing || this.removing.has(sessionId),
          });
          if (outcome === 'repaired') summary.repaired += 1;
        } catch (err) {
          // The original is untouched, and loading sorts it in memory anyway.
          summary.failed += 1;
          log.error(`Could not repair the transcript of session ${sessionId}`, err);
        }
      }
      if (fullPass && summary.failed === 0 && !this.closing) {
        const mark = { version: 1, completedAt: Date.now(), checked: summary.checked, repaired: summary.repaired };
        await fsp.writeFile(this.repairMark, `${JSON.stringify(mark)}\n`, { mode: 0o600 });
      }
    } catch (err) {
      summary.failed += 1;
      log.error('The transcript repair stopped early', err);
    }
    if (summary.repaired > 0) {
      log.info(
        `Put ${summary.repaired} of ${summary.checked} transcripts back in order in ${Date.now() - startedAt} ms. ` +
          `The originals are in ${path.basename(this.backupDir)}`,
      );
    }
    return summary;
  }
}
