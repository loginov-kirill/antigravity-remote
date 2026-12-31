import fsp from 'node:fs/promises';
import path from 'node:path';

interface WriteOp {
  kind: 'write';
  lines: string[];
  dropped: boolean;
}
interface JobOp {
  kind: 'job';
  /** Settles the caller's promise and never throws. */
  run: () => Promise<void>;
}

export interface FileQueueHooks {
  /** The first failed write of a streak. The lines stay queued and are tried again. */
  onFailure(err: unknown): void;
  /** Writing works again, or the lines that could not be written were dropped. */
  onRecovered(): void;
}

const RETRY_MIN_MS = 250;
const RETRY_MAX_MS = 30_000;
const NEWLINE = 0x0a;

/**
 * Everything that touches one line-based file, strictly one step at a time and
 * in the order it was asked for. Lines that pile up while a write is running
 * go out together in the next one. A failed write is retried until it works,
 * and nothing behind it overtakes it.
 */
export class FileQueue {
  private readonly ops: (WriteOp | JobOp)[] = [];
  private inFlight: WriteOp | null = null;
  private pumping = false;
  private failures = 0;
  private tailChecked = false;
  private wake: (() => void) | null = null;
  private waiters: ((ok: boolean) => void)[] = [];

  constructor(
    private readonly file: string,
    private readonly hooks: FileQueueHooks,
  ) {}

  get busy(): boolean {
    return this.pumping;
  }

  /** Lines that are not on disk yet. */
  get pendingLines(): number {
    let count = this.inFlight?.lines.length ?? 0;
    for (const op of this.ops) if (op.kind === 'write') count += op.lines.length;
    return count;
  }

  append(lines: readonly string[]): void {
    if (lines.length === 0) return;
    const last = this.ops[this.ops.length - 1];
    if (last?.kind === 'write') for (const line of lines) last.lines.push(line);
    else this.ops.push({ kind: 'write', lines: [...lines], dropped: false });
    void this.pump();
  }

  /** Run `job` once everything asked for before it is done. Nothing else touches the file meanwhile. */
  exclusive<T>(job: () => Promise<T>): Promise<T> {
    return new Promise<T>((resolve, reject) => {
      this.ops.push({ kind: 'job', run: () => job().then(resolve, reject) });
      void this.pump();
    });
  }

  /** Forget lines that are not written yet, because the file is about to go. */
  dropWrites(): void {
    if (this.inFlight) this.inFlight.dropped = true;
    for (let i = this.ops.length - 1; i >= 0; i--) if (this.ops[i]?.kind === 'write') this.ops.splice(i, 1);
    this.recovered();
    this.wake?.();
  }

  /**
   * Resolves with `true` once nothing is left to do, or with `false` as soon as
   * a write fails, so a caller never hangs on a full disk. Skips a retry pause.
   */
  drain(): Promise<boolean> {
    if (!this.pumping) return Promise.resolve(true);
    return new Promise((resolve) => {
      this.waiters.push(resolve);
      this.wake?.();
    });
  }

  private async pump(): Promise<void> {
    if (this.pumping) return;
    this.pumping = true;
    await null; // Lines added in the same tick share one write.
    for (let op = this.ops.shift(); op; op = this.ops.shift()) {
      if (op.kind === 'job') {
        await op.run();
        continue;
      }
      this.inFlight = op;
      try {
        await this.write(op.lines);
        this.inFlight = null;
        this.recovered();
      } catch (err) {
        this.inFlight = null;
        if (op.dropped) continue;
        this.ops.unshift(op);
        this.failures += 1;
        if (this.failures === 1) this.hooks.onFailure(err);
        this.settle(false);
        await this.pause(Math.min(RETRY_MIN_MS * 2 ** (this.failures - 1), RETRY_MAX_MS));
      }
    }
    this.pumping = false;
    this.settle(true);
  }

  private async write(lines: string[]): Promise<void> {
    const handle = await this.open();
    try {
      const { size } = await handle.stat();
      let text = lines.join('');
      if (!this.tailChecked && size > 0) {
        // A daemon killed in the middle of a write leaves half a line. Without a
        // line break the next record would be glued to it and be lost as well.
        const { buffer } = await handle.read(Buffer.alloc(1), 0, 1, size - 1);
        if (buffer[0] !== NEWLINE) text = `\n${text}`;
      }
      try {
        await handle.appendFile(text);
        this.tailChecked = true;
      } catch (err) {
        // Take back what a full disk let through, or the retry would write it twice.
        this.tailChecked = false;
        await handle.truncate(size).catch(() => {});
        throw err;
      }
    } finally {
      await handle.close().catch(() => {});
    }
  }

  private async open(): Promise<fsp.FileHandle> {
    try {
      return await fsp.open(this.file, 'a+', 0o600);
    } catch (err) {
      if ((err as NodeJS.ErrnoException).code !== 'ENOENT') throw err;
      await fsp.mkdir(path.dirname(this.file), { recursive: true, mode: 0o700 });
      return fsp.open(this.file, 'a+', 0o600);
    }
  }

  private recovered(): void {
    if (this.failures === 0) return;
    this.failures = 0;
    this.hooks.onRecovered();
  }

  private settle(ok: boolean): void {
    for (const resolve of this.waiters.splice(0)) resolve(ok);
  }

  private pause(ms: number): Promise<void> {
    return new Promise((resolve) => {
      const done = (): void => {
        clearTimeout(timer);
        this.wake = null;
        resolve();
      };
      const timer = setTimeout(done, ms);
      timer.unref();
      this.wake = done;
    });
  }
}
