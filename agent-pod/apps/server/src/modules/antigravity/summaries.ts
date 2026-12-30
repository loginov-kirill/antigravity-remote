import { DatabaseSync } from 'node:sqlite';

/** One row of the app's conversation index, as Pod reads it. */
export interface ConversationRow {
  id: string;
  title: string;
  preview: string;
  stepCount: number;
  lastModifiedAt: number;
  /** Folders the conversation works in. Empty for a chat outside any project. */
  workspacePaths: string[];
  /** CASCADE_RUN_STATUS_IDLE, CASCADE_RUN_STATUS_RUNNING and friends. */
  status: string;
  /** The app's own project id, or "outside-of-project". */
  projectId: string;
  /** Set on a subagent's conversation. */
  agentName: string;
  parentId: string;
  nestingDepth: number;
  /** Idle, but with background work (a subagent, a task, a timer) still going. */
  notFullyIdle: boolean;
  killed: boolean;
  lastUserInputAt: number | null;
  lastUserInputStep: number;
}

interface RawRow {
  conversation_id: string;
  title: string;
  preview: string;
  step_count: number;
  last_modified_time: string;
  workspace_uris: string;
  status: string;
  project_id: string;
  agent_name: string;
  parent_conversation_id: string;
  nesting_depth: number;
  not_fully_idle: number | string;
  killed: number | string;
  last_user_input_time: string;
  last_user_input_step_index: number;
}

const COLUMNS =
  'conversation_id, title, preview, step_count, last_modified_time, workspace_uris, status, project_id, agent_name, ' +
  'parent_conversation_id, nesting_depth, not_fully_idle, killed, last_user_input_time, last_user_input_step_index';

/** "2026-12-25 07:05:24.393944+00:00" as a timestamp. The zero date of the app reads as null. */
export function parseDbTime(value: string | null | undefined): number | null {
  if (!value || value.startsWith('0001-')) return null;
  const iso = value.trim().replace(' ', 'T').replace(/(\.\d{3})\d+/, '$1');
  const ts = Date.parse(iso);
  return Number.isFinite(ts) ? ts : null;
}

/** The folders of a `workspace_uris` cell: a JSON list of file URIs. */
export function parseWorkspaceUris(value: string | null | undefined): string[] {
  if (!value) return [];
  let list: unknown;
  try {
    list = JSON.parse(value);
  } catch {
    return [];
  }
  if (!Array.isArray(list)) return [];
  const out: string[] = [];
  for (const entry of list) {
    if (typeof entry !== 'string') continue;
    if (entry.startsWith('file://')) {
      try {
        out.push(decodeURIComponent(entry.slice('file://'.length)).replace(/\/+$/, ''));
      } catch {
        out.push(entry.slice('file://'.length));
      }
    } else if (entry.startsWith('/')) {
      out.push(entry.replace(/\/+$/, ''));
    }
  }
  return out;
}

function truthy(value: unknown): boolean {
  return value === 1 || value === '1' || value === 'true' || value === true;
}

function toRow(raw: RawRow): ConversationRow {
  return {
    id: raw.conversation_id,
    title: raw.title ?? '',
    preview: raw.preview ?? '',
    stepCount: Number(raw.step_count) || 0,
    lastModifiedAt: parseDbTime(raw.last_modified_time) ?? 0,
    workspacePaths: parseWorkspaceUris(raw.workspace_uris),
    status: raw.status ?? '',
    projectId: raw.project_id ?? '',
    agentName: raw.agent_name ?? '',
    parentId: raw.parent_conversation_id ?? '',
    nestingDepth: Number(raw.nesting_depth) || 0,
    notFullyIdle: truthy(raw.not_fully_idle),
    killed: truthy(raw.killed),
    lastUserInputAt: parseDbTime(raw.last_user_input_time),
    lastUserInputStep: Number(raw.last_user_input_step_index ?? -1),
  };
}

/** Status strings that mean the agent is working. */
export function isRunningStatus(status: string): boolean {
  return status.includes('RUNNING') || status.includes('STARTING') || status.includes('QUEUED');
}

/**
 * Read-only view of `conversation_summaries.db`. The app writes it, Pod only
 * reads, so the file is opened read-only and reopened after any error (the app
 * can checkpoint or rebuild it at any moment).
 */
export class SummariesDb {
  private db: DatabaseSync | null = null;

  constructor(private readonly file: string) {}

  private open(): DatabaseSync {
    if (this.db) return this.db;
    this.db = new DatabaseSync(this.file, { readOnly: true });
    return this.db;
  }

  close(): void {
    try {
      this.db?.close();
    } catch {
      // Already closed.
    }
    this.db = null;
  }

  private query<T>(fn: (db: DatabaseSync) => T): T {
    try {
      return fn(this.open());
    } catch (err) {
      this.close();
      throw err;
    }
  }

  /** Top-level conversations changed since `sinceMs`, newest first. */
  recent(sinceMs: number, limit: number): ConversationRow[] {
    return this.query((db) => {
      const since = new Date(sinceMs).toISOString().replace('T', ' ').replace('Z', '+00:00');
      const rows = db
        .prepare(
          `SELECT ${COLUMNS} FROM conversation_summaries WHERE nesting_depth = 0 AND last_modified_time > ? ORDER BY last_modified_time DESC LIMIT ?`,
        )
        .all(since, limit) as unknown as RawRow[];
      return rows.map(toRow);
    });
  }

  row(id: string): ConversationRow | null {
    return this.query((db) => {
      const raw = db.prepare(`SELECT ${COLUMNS} FROM conversation_summaries WHERE conversation_id = ?`).get(id) as
        | RawRow
        | undefined;
      return raw ? toRow(raw) : null;
    });
  }

  /** Subagent conversations of the given parents that are still at work, counted per parent. */
  liveChildren(parentIds: string[]): Map<string, number> {
    const counts = new Map<string, number>();
    if (!parentIds.length) return counts;
    return this.query((db) => {
      const marks = parentIds.map(() => '?').join(', ');
      const rows = db
        .prepare(
          `SELECT parent_conversation_id, status, not_fully_idle FROM conversation_summaries WHERE nesting_depth > 0 AND parent_conversation_id IN (${marks})`,
        )
        .all(...parentIds) as unknown as Pick<RawRow, 'parent_conversation_id' | 'status' | 'not_fully_idle'>[];
      for (const row of rows) {
        if (!isRunningStatus(row.status ?? '') && !truthy(row.not_fully_idle)) continue;
        counts.set(row.parent_conversation_id, (counts.get(row.parent_conversation_id) ?? 0) + 1);
      }
      return counts;
    });
  }

  /** The newest conversation that worked in a folder, for finding the app's project of a Pod project. */
  latestInWorkspace(workspacePath: string): ConversationRow | null {
    return this.query((db) => {
      const rows = db
        .prepare(
          `SELECT ${COLUMNS} FROM conversation_summaries WHERE nesting_depth = 0 AND workspace_uris LIKE ? ORDER BY last_modified_time DESC LIMIT 20`,
        )
        .all(`%${workspacePath.replace(/[%_]/g, '')}%`) as unknown as RawRow[];
      for (const raw of rows) {
        const row = toRow(raw);
        if (row.workspacePaths.includes(workspacePath)) return row;
      }
      return null;
    });
  }
}
