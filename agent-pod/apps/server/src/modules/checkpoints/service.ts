import fsp from 'node:fs/promises';
import path from 'node:path';
import type {
  Checkpoint,
  FileChange,
  Id,
  RestoreCheckpointResult,
  Session,
  Workspace,
} from '@pod/protocol';
import type { AppContext } from '../../core/context.ts';
import { createLogger } from '../../core/log.ts';
import { badRequest, notFound } from '../../util/errors.ts';
import { git } from '../../util/exec.ts';
import { newId } from '../../util/ids.ts';
import { resolveInside } from '../../util/paths.ts';
import { CheckpointStore, toCheckpoint, type CheckpointEntry, type CheckpointRecord } from './store.ts';

const log = createLogger('checkpoints');

/** Per session. Older ones are dropped with their files. */
const KEEP_PER_SESSION = 20;
/** A single file larger than this is noted as skipped instead of copied. */
const MAX_FILE_BYTES = 4 * 1024 * 1024;
/** Total bytes one checkpoint may store. */
const MAX_TOTAL_BYTES = 64 * 1024 * 1024;

function isDeleted(change: FileChange): boolean {
  return change.status === 'deleted';
}

/**
 * Taking and putting back copies of the files a turn can touch. Everything is
 * scoped to the files that already differ from the last commit: committed work
 * and the git history are never touched, so a restore can only undo work in
 * progress.
 */
export class CheckpointService {
  private readonly store: CheckpointStore;
  /** One capture at a time per session. */
  private readonly inFlight = new Map<Id, Promise<Checkpoint | null>>();

  constructor(private readonly ctx: AppContext) {
    this.store = new CheckpointStore(path.join(ctx.config.dataDir, 'checkpoints'));
  }

  async list(sessionId: Id): Promise<Checkpoint[]> {
    this.ctx.db.sessions.require(sessionId);
    return (await this.store.list(sessionId)).map(toCheckpoint);
  }

  /**
   * Copy the changed files of the session's workspace. Returns null when there
   * is nothing to keep: no git repository, or a clean tree.
   */
  capture(sessionId: Id, label: string): Promise<Checkpoint | null> {
    const running = this.inFlight.get(sessionId);
    if (running) return running;
    const task = this.captureNow(sessionId, label).finally(() => {
      if (this.inFlight.get(sessionId) === task) this.inFlight.delete(sessionId);
    });
    this.inFlight.set(sessionId, task);
    return task;
  }

  private async captureNow(sessionId: Id, label: string): Promise<Checkpoint | null> {
    const session = this.ctx.db.sessions.require(sessionId);
    const workspace = this.ctx.db.workspaces.get(session.workspaceId);
    if (!workspace) return null;
    const project = this.ctx.db.projects.get(session.projectId);
    if (!project?.isGitRepo) return null;

    const status = await this.ctx.services.git.status(workspace.id);
    const changes = status.changes.filter((change) => !change.binary || change.status !== 'untracked');
    if (changes.length === 0) return null;

    const id = newId('cpt');
    const dir = this.store.dirFor(sessionId, id);
    const entries: CheckpointEntry[] = [];
    const skipped: string[] = [];
    let bytes = 0;

    for (const change of changes) {
      const tracked = change.status !== 'untracked';
      if (isDeleted(change)) {
        entries.push({ path: change.path, deleted: true, tracked, size: 0 });
        continue;
      }
      let source: string;
      try {
        source = await resolveInside(workspace.path, change.path);
      } catch {
        // A path that does not resolve inside the workspace is not ours to copy.
        continue;
      }
      let size = 0;
      try {
        const stat = await fsp.stat(source);
        if (!stat.isFile()) continue;
        size = stat.size;
      } catch {
        // Gone between the status and the copy: nothing to store.
        continue;
      }
      if (size > MAX_FILE_BYTES || bytes + size > MAX_TOTAL_BYTES) {
        skipped.push(change.path);
        continue;
      }
      const target = path.join(dir, 'files', change.path);
      try {
        await fsp.mkdir(path.dirname(target), { recursive: true, mode: 0o700 });
        await fsp.copyFile(source, target);
      } catch (err) {
        log.debug(`Could not copy ${change.path} into a checkpoint`, err);
        skipped.push(change.path);
        continue;
      }
      bytes += size;
      entries.push({ path: change.path, deleted: false, tracked, size });
    }

    if (entries.length === 0 && skipped.length === 0) {
      await fsp.rm(dir, { recursive: true, force: true });
      return null;
    }

    const record: CheckpointRecord = {
      id,
      sessionId,
      workspaceId: workspace.id,
      createdAt: Date.now(),
      label,
      head: status.lastCommit?.hash ?? null,
      fileCount: entries.length,
      bytes,
      skipped,
      restoredAt: null,
      entries,
    };
    await this.store.add(sessionId, record, KEEP_PER_SESSION);
    return toCheckpoint(record);
  }

  /** Put the files of a checkpoint back, and undo what was changed after it. */
  async restore(checkpointId: Id): Promise<RestoreCheckpointResult> {
    const found = await this.find(checkpointId);
    if (!found) throw notFound('Checkpoint');
    const { session, record } = found;
    const workspace = this.ctx.db.workspaces.get(session.workspaceId);
    if (!workspace) throw badRequest('The workspace of this session is gone', 'workspace_missing');

    const status = await this.ctx.services.git.status(workspace.id);
    const stored = new Map(record.entries.map((entry) => [entry.path, entry]));
    let restored = 0;
    let removed = 0;
    let reverted = 0;

    // Files that changed after the checkpoint and are not in it go back to the
    // last commit, or away when git never knew them.
    for (const change of status.changes) {
      if (stored.has(change.path)) continue;
      if (change.status === 'untracked') {
        if (await this.removeFile(workspace, change.path)) removed += 1;
      } else if (await this.revertFile(workspace, change.path)) {
        reverted += 1;
      }
    }

    for (const entry of record.entries) {
      if (entry.deleted) {
        if (await this.removeFile(workspace, entry.path)) removed += 1;
        continue;
      }
      const source = path.join(this.store.dirFor(session.id, record.id), 'files', entry.path);
      let target: string;
      try {
        target = await resolveInside(workspace.path, entry.path);
      } catch {
        continue;
      }
      try {
        await fsp.mkdir(path.dirname(target), { recursive: true });
        await fsp.copyFile(source, target);
        restored += 1;
      } catch (err) {
        log.warn(`Could not put ${entry.path} back`, err);
      }
    }

    const updated: CheckpointRecord = { ...record, restoredAt: Date.now() };
    await this.store.replace(session.id, updated);
    void this.ctx.services.git.refreshSummary(workspace.id);

    return {
      checkpoint: toCheckpoint(updated),
      restored,
      removed,
      reverted,
      headMoved: Boolean(record.head && status.lastCommit?.hash && record.head !== status.lastCommit.hash),
    };
  }

  async remove(checkpointId: Id): Promise<void> {
    const found = await this.find(checkpointId);
    if (!found) throw notFound('Checkpoint');
    await this.store.remove(found.session.id, checkpointId);
  }

  /** Drop the checkpoints of sessions Pod no longer has. Runs once at start. */
  async prune(): Promise<void> {
    for (const sessionId of await this.store.sessions()) {
      if (!this.ctx.db.sessions.get(sessionId)) await this.store.removeSession(sessionId);
    }
  }

  forget(sessionId: Id): void {
    void this.store.removeSession(sessionId).catch(() => {});
  }

  private async find(checkpointId: Id): Promise<{ session: Session; record: CheckpointRecord } | null> {
    for (const session of this.ctx.db.sessions.all()) {
      const record = await this.store.get(session.id, checkpointId);
      if (record) return { session, record };
    }
    return null;
  }

  private async removeFile(workspace: Workspace, relative: string): Promise<boolean> {
    try {
      const target = await resolveInside(workspace.path, relative);
      await fsp.rm(target, { force: true });
      return true;
    } catch {
      return false;
    }
  }

  private async revertFile(workspace: Workspace, relative: string): Promise<boolean> {
    const res = await git(workspace.path, ['checkout', 'HEAD', '--', relative], {
      env: this.ctx.env,
      timeoutMs: 30_000,
    });
    return res.code === 0;
  }
}
