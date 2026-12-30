import fs from 'node:fs';
import path from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import type { AntigravityPaths } from './paths.ts';
import type { AgStep } from './transcript.ts';

/** `steps.step_type` of an error in `conversations/<id>.db`. */
const ERROR_STEP_TYPE = 17;

type Field = { number: number; varint: number; bytes: Uint8Array | null };

/** The top-level fields of one protobuf message, or null when the bytes are not one. */
function protobufFields(data: Uint8Array): Field[] | null {
  const out: Field[] = [];
  let pos = 0;
  const varint = (): number | null => {
    let value = 0;
    let scale = 1;
    for (let i = 0; i < 10 && pos < data.length; i += 1) {
      const byte = data[pos++]!;
      value += (byte & 0x7f) * scale;
      if (byte < 0x80) return value;
      scale *= 128;
    }
    return null;
  };
  while (pos < data.length) {
    const tag = varint();
    if (tag === null || tag < 8) return null;
    const wire = tag % 8;
    const number = Math.floor(tag / 8);
    if (wire === 0) {
      const value = varint();
      if (value === null) return null;
      out.push({ number, varint: value, bytes: null });
      continue;
    }
    const length = wire === 2 ? varint() : wire === 1 ? 8 : wire === 5 ? 4 : null;
    if (length === null || pos + length > data.length) return null;
    if (wire === 2) out.push({ number, varint: 0, bytes: data.subarray(pos, pos + length) });
    pos += length;
  }
  return out;
}

function child(data: Uint8Array | null, number: number): Uint8Array | null {
  if (!data) return null;
  return protobufFields(data)?.find((f) => f.number === number && f.bytes?.length)?.bytes ?? null;
}

function clock(ms: number, now: number): string {
  const at = new Date(ms);
  const time = at.toLocaleTimeString('en-GB', { hour: '2-digit', minute: '2-digit' });
  if (at.toDateString() === new Date(now).toDateString()) return time;
  return `${at.toLocaleDateString('en-US', { month: 'short', day: 'numeric' })}, ${time}`;
}

/**
 * The text and time of an error row's `step_payload`. Field 24.3 is the error
 * (1 = readable text, 2 = raw text, 10 = `google.rpc` details as JSON) and
 * 5.1 is the creation time.
 */
export function decodeErrorPayload(payload: Uint8Array, now: number): { text: string; at: number } | null {
  const error = child(child(payload, 24), 3);
  const fields = error ? protobufFields(error) : null;
  if (!fields) return null;
  const text = (number: number): string => {
    const bytes = fields.find((f) => f.number === number && f.bytes?.length)?.bytes;
    return bytes ? Buffer.from(bytes).toString('utf8').trim() : '';
  };
  const raw = text(1) || text(2);
  if (!raw) return null;
  const stamp = child(child(payload, 5), 1);
  const seconds = (stamp ? protobufFields(stamp) : null)?.find((f) => f.number === 1)?.varint ?? 0;
  const at = seconds ? seconds * 1000 : now;

  for (const field of fields) {
    if (field.number !== 10 || !field.bytes) continue;
    let info: { reason?: unknown; metadata?: { model?: unknown; quotaResetTimeStamp?: unknown } } | null;
    try {
      info = JSON.parse(Buffer.from(field.bytes).toString('utf8'));
    } catch {
      continue;
    }
    if (info?.reason !== 'QUOTA_EXHAUSTED') continue;
    const model = typeof info.metadata?.model === 'string' ? ` for ${info.metadata.model}` : '';
    const resetAt = Date.parse(String(info.metadata?.quotaResetTimeStamp ?? ''));
    // The server's "Resets in 35m" goes stale once stored, so say a clock time instead.
    if (!Number.isFinite(resetAt)) return { text: `The Antigravity limit${model} is used up. ${raw}`, at };
    return {
      text: `The Antigravity limit${model} is used up, so the agent never answered. It resets at ${clock(resetAt, now)}. Retry after that, or hand the chat to Claude now.`,
      at,
    };
  }
  return { text: raw, at };
}

/**
 * Antigravity leaves the newest step out of the transcript file when it is an
 * error, so a turn that died on a spent quota reads as a prompt with no reply.
 * The conversation's own database has the row.
 */
export class StepStore {
  private cache = new Map<string, { signature: string; step: AgStep | null }>();
  private readonly paths: Pick<AntigravityPaths, 'home'>;

  constructor(paths: Pick<AntigravityPaths, 'home'>) {
    this.paths = paths;
  }

  /** The error the conversation ended on, as the transcript line the app did not write. */
  trailingError(conversationId: string, now: number): AgStep | null {
    const file = path.join(this.paths.home, 'conversations', `${conversationId}.db`);
    let db: DatabaseSync | null = null;
    try {
      const main = fs.statSync(file);
      const wal = fs.statSync(`${file}-wal`, { throwIfNoEntry: false });
      const pendingWal = (wal?.size ?? 0) > 0;
      const signature = `${main.size}:${main.mtimeMs}` + (pendingWal ? `:${wal!.size}:${wal!.mtimeMs}` : '');
      const cached = this.cache.get(file);
      if (cached?.signature === signature) return cached.step;

      // Without a pending WAL, `immutable` avoids leaving `-wal` and `-shm` files next to the chat.
      const url = new URL(`file://${file.split('/').map(encodeURIComponent).join('/')}`);
      url.searchParams.set('mode', 'ro');
      if (!pendingWal) url.searchParams.set('immutable', '1');
      db = new DatabaseSync(url, { readOnly: true });
      const row = db.prepare('SELECT idx, step_type, step_payload FROM steps ORDER BY idx DESC LIMIT 1').get() as
        | { idx: number; step_type: number; step_payload: Uint8Array | null }
        | undefined;
      const decoded = row?.step_type === ERROR_STEP_TYPE && row.step_payload ? decodeErrorPayload(row.step_payload, now) : null;
      const step: AgStep | null =
        row && decoded
          ? {
              step_index: row.idx,
              source: 'SYSTEM',
              type: 'ERROR_MESSAGE',
              status: 'DONE',
              created_at: new Date(decoded.at).toISOString(),
              error: decoded.text,
            }
          : null;
      if (this.cache.size > 512) this.cache.clear();
      this.cache.set(file, { signature, step });
      return step;
    } catch {
      // No database, or one that is locked right now: the next scan asks again.
      return null;
    } finally {
      db?.close();
    }
  }
}
