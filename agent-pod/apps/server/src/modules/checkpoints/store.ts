import fsp from 'node:fs/promises';
import path from 'node:path';
import type { Checkpoint, Id } from '@pod/protocol';

/** One file as it was when the checkpoint was taken. */
export interface CheckpointEntry {
  /** Path relative to the workspace, POSIX separators. */
  path: string;
  /** The file did not exist then: a restore removes it again. */
  deleted: boolean;
  /** Git knows this path, so it can be reverted to the last commit. */
  tracked: boolean;
  size: number;
}

export interface CheckpointRecord extends Checkpoint {
  entries: CheckpointEntry[];
}

interface IndexFile {
  version: 1;
  checkpoints: CheckpointRecord[];
}

/**
 * Checkpoints on disk: one folder per session with an index and a copy of each
 * stored file under `files/`. Kept out of the main state file, which clients
 * receive whole on every connect.
 */
export class CheckpointStore {
  constructor(private readonly root: string) {}

  dirFor(sessionId: Id, checkpointId: Id): string {
    return path.join(this.root, sessionId, checkpointId);
  }

  private indexPath(sessionId: Id): string {
    return path.join(this.root, sessionId, 'index.json');
  }

  async list(sessionId: Id): Promise<CheckpointRecord[]> {
    try {
      const parsed = JSON.parse(await fsp.readFile(this.indexPath(sessionId), 'utf8')) as Partial<IndexFile>;
      const all = Array.isArray(parsed.checkpoints) ? parsed.checkpoints : [];
      return all.filter((one) => typeof one?.id === 'string' && Array.isArray(one.entries));
    } catch {
      // No checkpoints for this session yet, or an unreadable index.
      return [];
    }
  }

  private async write(sessionId: Id, checkpoints: CheckpointRecord[]): Promise<void> {
    const file = this.indexPath(sessionId);
    await fsp.mkdir(path.dirname(file), { recursive: true, mode: 0o700 });
    const body: IndexFile = { version: 1, checkpoints };
    await fsp.writeFile(file, JSON.stringify(body), { mode: 0o600 });
  }

  /** Add a checkpoint and drop the oldest ones beyond `keep`, files included. */
  async add(sessionId: Id, record: CheckpointRecord, keep: number): Promise<void> {
    const all = [record, ...(await this.list(sessionId))];
    const kept = all.slice(0, keep);
    await this.write(sessionId, kept);
    for (const dropped of all.slice(keep)) {
      await fsp.rm(this.dirFor(sessionId, dropped.id), { recursive: true, force: true });
    }
  }

  async get(sessionId: Id, checkpointId: Id): Promise<CheckpointRecord | undefined> {
    return (await this.list(sessionId)).find((one) => one.id === checkpointId);
  }

  async replace(sessionId: Id, record: CheckpointRecord): Promise<void> {
    const all = await this.list(sessionId);
    await this.write(
      sessionId,
      all.map((one) => (one.id === record.id ? record : one)),
    );
  }

  async remove(sessionId: Id, checkpointId: Id): Promise<boolean> {
    const all = await this.list(sessionId);
    const left = all.filter((one) => one.id !== checkpointId);
    if (left.length === all.length) return false;
    await this.write(sessionId, left);
    await fsp.rm(this.dirFor(sessionId, checkpointId), { recursive: true, force: true });
    return true;
  }

  /** Forget everything stored for a session, e.g. when the session is deleted. */
  async removeSession(sessionId: Id): Promise<void> {
    await fsp.rm(path.join(this.root, sessionId), { recursive: true, force: true });
  }

  /** Every session that has checkpoints, for cleaning up after deleted ones. */
  async sessions(): Promise<Id[]> {
    try {
      return await fsp.readdir(this.root);
    } catch {
      return [];
    }
  }
}

/** Metadata without the file list, which is what clients get. */
export function toCheckpoint(record: CheckpointRecord): Checkpoint {
  const { entries: _entries, ...rest } = record;
  return rest;
}
