import fsp from 'node:fs/promises';
import path from 'node:path';
import type { FileQueue } from './file-queue.ts';
import { chronologicalOrder, keyOf, parseRecord, type RecordKey } from './transcript-log.ts';

/** Suffix of the half-finished rewrite next to a transcript. Leftovers of a killed daemon are safe to delete. */
export const REPAIR_SUFFIX = '.repair';

export type RepairOutcome = 'repaired' | 'ordered' | 'missing' | 'stopped';

export interface RepairOptions {
  file: string;
  backupDir: string;
  /** The queue every writer of this file goes through. */
  queue: FileQueue;
  /** Checked between small steps. Giving up leaves the original as it was. */
  shouldStop?: () => boolean;
}

/** Longest stretch of parsing before other work gets a turn. */
const SLICE_MS = 8;
const CHUNK_BYTES = 1 << 20;
const NEWLINE = 0x0a;
const LINE_BREAK = Buffer.from('\n');

const codeOf = (err: unknown): string | undefined => (err as NodeJS.ErrnoException).code;
const nextTurn = (): Promise<void> => new Promise((resolve) => setImmediate(resolve));

/**
 * Put the lines of a shuffled transcript in order. Lines move as raw bytes and
 * are never re-encoded, dropped or merged.
 *
 * The sorted copy is built next to the original while the session keeps
 * writing. Only the last step holds the queue: lines that arrived meanwhile are
 * added, the copy is synced, the original gets a second name in the backup
 * folder, and an atomic rename puts the copy in place. A kill at any point
 * leaves either the original or the complete copy under the real name.
 */
export async function repairTranscript(options: RepairOptions): Promise<RepairOutcome> {
  const { file, queue } = options;
  const shouldStop = options.shouldStop ?? (() => false);
  // Asked through the queue, so the size never falls inside a line that is being written.
  const before = await queue.exclusive(() => statOrNull(file));
  if (!before) return 'missing';

  const lines: Buffer[] = [];
  const keys: RecordKey[] = [];
  const content = await readPrefix(file, before.size);
  if (!content) return 'missing';
  let sliceStart = performance.now();
  for (let start = 0; start < content.length; ) {
    const found = content.indexOf(NEWLINE, start);
    const end = found === -1 ? content.length : found;
    if (end > start) {
      const line = content.subarray(start, end);
      lines.push(line);
      keys.push(keyOf(parseRecord(line.toString('utf8'))));
    }
    start = end + 1;
    if (performance.now() - sliceStart > SLICE_MS) {
      await nextTurn();
      if (shouldStop()) return 'stopped';
      sliceStart = performance.now();
    }
  }
  const order = chronologicalOrder(keys);
  if (!order) return 'ordered';

  const copy = `${file}${REPAIR_SUFFIX}`;
  try {
    const handle = await fsp.open(copy, 'w', 0o600);
    try {
      await handle.chmod(0o600);
      if (!(await writeLines(handle, lines, order, shouldStop))) return 'stopped';
      // The slow part of the sync happens here, while the session can still write.
      await handle.sync();
      return await queue.exclusive(async () => {
        const now = await statOrNull(file);
        // Deleted, or deleted and started again: this copy is about a file that is gone.
        if (!now || now.ino !== before.ino || now.size < before.size) return 'missing';
        if (shouldStop()) return 'stopped';
        if (now.size > before.size) {
          await appendRange(handle, file, before.size, now.size);
          await handle.sync();
        }
        await keepOriginal(file, now.ino, options.backupDir);
        await fsp.rename(copy, file);
        await syncDir(path.dirname(file));
        return 'repaired';
      });
    } finally {
      await handle.close();
    }
  } finally {
    // Gone already after a rename.
    await fsp.rm(copy, { force: true });
  }
}

async function statOrNull(file: string): Promise<{ size: number; ino: number } | null> {
  try {
    return await fsp.stat(file);
  } catch (err) {
    if (codeOf(err) === 'ENOENT') return null;
    throw err;
  }
}

/** The first `size` bytes, or `null` when the file went away. */
async function readPrefix(file: string, size: number): Promise<Buffer | null> {
  try {
    const content = await fsp.readFile(file);
    return content.length < size ? null : content.subarray(0, size);
  } catch (err) {
    if (codeOf(err) === 'ENOENT') return null;
    throw err;
  }
}

async function writeAll(handle: fsp.FileHandle, data: Buffer): Promise<void> {
  for (let at = 0; at < data.length; ) at += (await handle.write(data, at, data.length - at)).bytesWritten;
}

async function writeLines(
  handle: fsp.FileHandle,
  lines: readonly Buffer[],
  order: readonly number[],
  shouldStop: () => boolean,
): Promise<boolean> {
  let chunk: Buffer[] = [];
  let bytes = 0;
  let total = 0;
  for (const index of order) {
    const line = lines[index]!;
    chunk.push(line, LINE_BREAK);
    bytes += line.length + 1;
    if (bytes < CHUNK_BYTES) continue;
    await writeAll(handle, Buffer.concat(chunk));
    if (shouldStop()) return false;
    total += bytes;
    chunk = [];
    bytes = 0;
  }
  await writeAll(handle, Buffer.concat(chunk));
  total += bytes;

  const expected = lines.reduce((sum, line) => sum + line.length + 1, 0);
  const { size } = await handle.stat();
  if (order.length !== lines.length || total !== expected || size !== expected) {
    throw new Error(`The sorted copy has ${size} bytes instead of ${expected}`);
  }
  return true;
}

/** Copy bytes `from` to `to` of the live file. They were written in order already. */
async function appendRange(target: fsp.FileHandle, file: string, from: number, to: number): Promise<void> {
  const source = await fsp.open(file, 'r');
  try {
    const buffer = Buffer.alloc(Math.min(CHUNK_BYTES, to - from));
    for (let at = from; at < to; ) {
      const { bytesRead } = await source.read(buffer, 0, Math.min(buffer.length, to - at), at);
      if (bytesRead === 0) throw new Error('The transcript became shorter while it was copied');
      await writeAll(target, buffer.subarray(0, bytesRead));
      at += bytesRead;
    }
  } finally {
    await source.close();
  }
}

/**
 * Give the original file a second name in the backup folder. A hard link costs
 * no copy and is the very same file. An earlier backup is never replaced: a
 * second repair of the same session gets the next free number.
 */
async function keepOriginal(file: string, ino: number, backupDir: string): Promise<void> {
  await fsp.mkdir(backupDir, { recursive: true, mode: 0o700 });
  const { name, ext } = path.parse(file);
  for (let n = 1; ; n++) {
    const target = path.join(backupDir, n === 1 ? `${name}${ext}` : `${name}.${n}${ext}`);
    try {
      await fsp.link(file, target);
    } catch (err) {
      if (codeOf(err) === 'EEXIST') {
        // Linked by a repair that was killed before its rename.
        if ((await fsp.stat(target)).ino === ino) break;
        continue;
      }
      if (codeOf(err) !== 'ENOTSUP' && codeOf(err) !== 'EPERM' && codeOf(err) !== 'EXDEV') throw err;
      if (await statOrNull(target)) continue;
      await copyDurably(file, target);
    }
    break;
  }
  await syncDir(backupDir);
}

/** For a disk without hard links. */
async function copyDurably(file: string, target: string): Promise<void> {
  const partial = `${target}.partial`;
  await fsp.copyFile(file, partial);
  const handle = await fsp.open(partial, 'r+');
  try {
    await handle.chmod(0o600);
    await handle.sync();
  } finally {
    await handle.close();
  }
  await fsp.rename(partial, target);
}

/** Make a new name in a folder survive a power cut. Not every file system offers it. */
async function syncDir(dir: string): Promise<void> {
  try {
    const handle = await fsp.open(dir, 'r');
    try {
      await handle.sync();
    } finally {
      await handle.close();
    }
  } catch {
    // The rename itself is atomic either way.
  }
}
