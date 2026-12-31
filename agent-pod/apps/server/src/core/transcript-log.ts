import type { Id, TranscriptItem } from '@pod/protocol';

/** One line of a transcript file: an appended item, or fields merged into an earlier one. */
export type TranscriptRecord =
  | { t: 'a'; item: TranscriptItem }
  | { t: 'p'; id: Id; patch: Partial<TranscriptItem> };

/** What ordering needs to know about a line. `null` stands for a line that is not a readable record. */
export type RecordKey = { t: 'a'; id: Id; seq: number | null } | { t: 'p'; id: Id } | null;

/** Parse one line. A torn line after a crash is expected and gives `null`. */
export function parseRecord(line: string): TranscriptRecord | null {
  let value: unknown;
  try {
    value = JSON.parse(line);
  } catch {
    return null;
  }
  if (!value || typeof value !== 'object') return null;
  const record = value as { t?: unknown; id?: unknown; item?: { id?: unknown } | null; patch?: unknown };
  if (record.t === 'a') return typeof record.item?.id === 'string' ? (value as TranscriptRecord) : null;
  if (record.t !== 'p' || typeof record.id !== 'string') return null;
  return record.patch && typeof record.patch === 'object' ? (value as TranscriptRecord) : null;
}

export function keyOf(record: TranscriptRecord | null): RecordKey {
  if (!record) return null;
  if (record.t === 'p') return { t: 'p', id: record.id };
  return { t: 'a', id: record.item.id, seq: Number.isFinite(record.item.seq) ? record.item.seq : null };
}

/**
 * The order the lines of a file belong in, as a list of line indexes, or
 * `null` when they are in order already.
 *
 * Appends sort by `seq`. Everything without one (patches, items that carry no
 * number, unreadable lines) stays behind the highest `seq` written before it,
 * and a patch that landed before its item moves right behind that item. Lines
 * that tie keep their file order. Ordering an ordered file changes nothing.
 */
export function chronologicalOrder(keys: readonly RecordKey[]): number[] | null {
  const count = keys.length;
  // Sort columns: the seq a line belongs to, appends before the rest, then the position in the file.
  const seqs = new Float64Array(count);
  const ranks = new Uint8Array(count);
  const places = new Float64Array(count);

  const firstAppend = new Map<Id, number>();
  let highest = 0;
  for (let i = 0; i < count; i++) {
    const key = keys[i];
    const numbered = key?.t === 'a' && key.seq !== null;
    if (numbered) highest = Math.max(highest, key.seq!);
    seqs[i] = numbered ? key.seq! : highest;
    ranks[i] = numbered ? 0 : 1;
    places[i] = i;
    if (key?.t === 'a' && !firstAppend.has(key.id)) firstAppend.set(key.id, i);
  }
  for (let i = 0; i < count; i++) {
    const key = keys[i];
    if (key?.t !== 'p') continue;
    const target = firstAppend.get(key.id);
    if (target === undefined || target < i) continue;
    seqs[i] = Math.max(seqs[i]!, seqs[target]!);
    places[i] = target;
  }

  // A patch that shares the place of its item goes after it, whatever the file says.
  const compare = (a: number, b: number): number =>
    seqs[a]! - seqs[b]! ||
    ranks[a]! - ranks[b]! ||
    places[a]! - places[b]! ||
    Number(keys[a]?.t === 'p') - Number(keys[b]?.t === 'p') ||
    a - b;

  let ordered = true;
  for (let i = 1; i < count && ordered; i++) ordered = compare(i - 1, i) < 0;
  if (ordered) return null;
  return Array.from({ length: count }, (_, i) => i).sort(compare);
}
