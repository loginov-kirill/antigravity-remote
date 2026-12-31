import fs from 'node:fs';
import fsp from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import type { ServerEvent, TranscriptItem } from '@pod/protocol';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { Bus } from '../src/core/bus.ts';
import { Db } from '../src/core/db.ts';
import { chronologicalOrder, keyOf, parseRecord } from '../src/core/transcript-log.ts';
import { TranscriptStore, type NewTranscriptItem } from '../src/core/transcripts.ts';

const SID = 'ses_test';

let dataDir = '';
let stores: TranscriptStore[] = [];

beforeEach(() => {
  dataDir = fs.mkdtempSync(path.join(os.tmpdir(), 'pod-transcripts-'));
});

afterEach(async () => {
  vi.restoreAllMocks();
  await Promise.all(stores.splice(0).map((store) => store.close()));
  fs.rmSync(dataDir, { recursive: true, force: true });
});

/** A store on the shared data directory. A second one stands for a restarted daemon. */
function open(bus = new Bus()): TranscriptStore {
  const store = new TranscriptStore(dataDir, bus);
  stores.push(store);
  return store;
}

const fileOf = (id = SID): string => path.join(dataDir, 'transcripts', `${id}.jsonl`);
const backupOf = (name = `${SID}.jsonl`): string => path.join(dataDir, 'transcripts-backup', name);
const markFile = (): string => path.join(dataDir, 'transcripts-repair.json');
const linesOf = (file: string): string[] => fs.readFileSync(file, 'latin1').split('\n').filter(Boolean);

const user = (id: string, text = id): NewTranscriptItem => ({ id, ts: 1, kind: 'user', text, attachments: [] });
const added = (id: string, seq: number | undefined, text = id): string =>
  JSON.stringify({ t: 'a', item: { ...user(id, text), seq } });
const patched = (id: string, text: string): string => JSON.stringify({ t: 'p', id, patch: { text } });

function writeRaw(lines: string[], id = SID, end = '\n'): void {
  fs.mkdirSync(path.dirname(fileOf(id)), { recursive: true });
  fs.writeFileSync(fileOf(id), lines.join('\n') + end, { mode: 0o600 });
}

const textOf = (item: TranscriptItem): string => ('text' in item ? item.text : '');
const view = (store: TranscriptStore, id = SID): string[] => store.all(id).map((item) => `${item.seq}:${item.id}:${textOf(item)}`);

/** Every readable append in file order. */
function seqsOnDisk(id = SID): number[] {
  return linesOf(fileOf(id)).flatMap((line) => {
    const record = parseRecord(line);
    return record?.t === 'a' ? [record.item.seq] : [];
  });
}

const isSorted = (values: number[]): boolean => values.every((value, i) => i === 0 || values[i - 1]! <= value);

/** A repeatable shuffle. */
function shuffle<T>(input: readonly T[], seed: number): T[] {
  const out = [...input];
  let state = seed;
  for (let i = out.length - 1; i > 0; i--) {
    state = (state * 1103515245 + 12345) % 2147483648;
    const j = state % (i + 1);
    [out[i], out[j]] = [out[j]!, out[i]!];
  }
  return out;
}

describe('writing', () => {
  it('keeps concurrent appends and patches in order, per session', async () => {
    const store = open();
    const bursts = Array.from({ length: 40 }, async (_, burst) => {
      for (let i = 0; i < 25; i++) {
        const id = `itm_${burst}_${i}`;
        const session = burst % 2 ? SID : 'ses_other';
        store.append(session, user(id, 'x'.repeat((i * 997) % 20_000)));
        store.patch(session, id, { text: `done ${id}` });
        if (i % 5 === 0) await new Promise((resolve) => setImmediate(resolve));
      }
    });
    await Promise.all(bursts);
    expect(await store.flush()).toBe(true);

    for (const id of [SID, 'ses_other']) {
      expect(seqsOnDisk(id)).toEqual(Array.from({ length: 500 }, (_, i) => i + 1));
      expect(linesOf(fileOf(id))).toHaveLength(1000);
      expect(chronologicalOrder(linesOf(fileOf(id)).map((line) => keyOf(parseRecord(line))))).toBeNull();
      expect(view(open(), id)).toEqual(view(store, id));
    }
    expect(fs.statSync(fileOf()).mode & 0o777).toBe(0o600);
  });

  it('retries a failed write in order and reports the outage once', async () => {
    const events: ServerEvent[] = [];
    const bus = new Bus();
    bus.on((event) => events.push(event));
    const errors = vi.spyOn(console, 'error').mockImplementation(() => {});
    const store = open(bus);

    // A folder in the place of the file makes every write fail.
    fs.mkdirSync(fileOf());
    fs.mkdirSync(fileOf('ses_other'));
    store.append(SID, user('a'));
    store.append('ses_other', user('z'));
    expect(await store.flush()).toBe(false);
    store.append(SID, user('b'));
    store.patch(SID, 'a', { text: 'patched' });
    expect(await store.flush()).toBe(false);
    expect(events.filter((event) => event.type === 'toast')).toHaveLength(1);
    expect(errors.mock.calls.filter(([line]) => String(line).includes('Could not write'))).toHaveLength(2);

    fs.rmdirSync(fileOf());
    fs.rmdirSync(fileOf('ses_other'));
    await vi.waitFor(async () => expect(await store.flush()).toBe(true));
    expect(linesOf(fileOf())).toEqual([added('a', 1), added('b', 2), patched('a', 'patched')]);
    expect(view(open())).toEqual(['1:a:patched', '2:b:b']);
  });

  it('takes back a half-finished write before trying again', async () => {
    vi.spyOn(console, 'error').mockImplementation(() => {});
    const store = open();
    store.append(SID, user('a'));
    await store.flush();

    const realOpen = fsp.open;
    const spy = vi.spyOn(fsp, 'open').mockImplementationOnce(async (...args) => {
      const handle = await realOpen(...args);
      const append = handle.appendFile.bind(handle);
      handle.appendFile = async (data) => {
        await append(String(data).slice(0, 20));
        throw Object.assign(new Error('no space left on device'), { code: 'ENOSPC' });
      };
      return handle;
    });
    store.append(SID, user('b'));
    await vi.waitFor(async () => expect(await store.flush()).toBe(true));
    expect(spy.mock.calls.length).toBeGreaterThan(1);
    expect(linesOf(fileOf())).toEqual([added('a', 1), added('b', 2)]);
  });

  it('starts a new line after a torn one, so the next record survives', async () => {
    writeRaw([added('a', 1), '{"t":"a","item":{"id":"to'], SID, '');
    const store = open();
    store.append(SID, user('b'));
    await store.flush();
    expect(view(open())).toEqual(['1:a:a', '2:b:b']);
  });

  it('writes everything that is pending on shutdown', async () => {
    const db = new Db(dataDir, new Bus());
    for (let i = 0; i < 300; i++) db.transcripts.append(SID, user(`itm_${i}`));
    db.transcripts.patch(SID, 'itm_299', { text: 'last words' });
    await db.close();
    expect(linesOf(fileOf())).toHaveLength(301);
    expect(open().get(SID, 'itm_299')).toMatchObject({ seq: 300, text: 'last words' });

    // A late record from a request that was still running is covered by the second call.
    db.transcripts.append(SID, user('late'));
    await db.close();
    expect(linesOf(fileOf())).toHaveLength(302);
  });

  it('does not hang a shutdown on a disk that refuses the write', async () => {
    const errors = vi.spyOn(console, 'error').mockImplementation(() => {});
    const store = open();
    fs.mkdirSync(fileOf());
    store.append(SID, user('a'), user('b'));
    await store.close();
    expect(errors.mock.calls.flat().join('\n')).toContain('Lost 2 unwritten lines');
  });

  it('deletes a session with writes pending without bringing the file back', async () => {
    const store = open();
    for (let i = 0; i < 200; i++) store.append(SID, user(`itm_${i}`, 'x'.repeat(5000)));
    await new Promise((resolve) => setImmediate(resolve));
    for (let i = 200; i < 400; i++) store.append(SID, user(`itm_${i}`));
    const removed = store.remove(SID);
    // The file may still be there, but the session starts empty from this moment.
    expect(store.read(SID)).toEqual([]);
    await removed;
    await store.flush();
    expect(fs.existsSync(fileOf())).toBe(false);
  });

  it('keeps what is added after a removal was asked for', async () => {
    const store = open();
    store.append(SID, user('old'));
    const removed = store.remove(SID);
    store.append(SID, user('new'));
    await removed;
    await store.flush();
    expect(view(open())).toEqual(['1:new:new']);
  });

  it('evicts a session only after its lines are on disk', async () => {
    const store = open();
    store.append(SID, user('a'));
    store.evict(SID);
    expect(store.append(SID, user('b'))[0]?.seq).toBe(2);
    await store.flush();
    await Promise.resolve();
    expect(view(store)).toEqual(['1:a:a', '2:b:b']);
  });
});


describe('loading', () => {
  it('applies a patch that landed before its item', () => {
    writeRaw([patched('b', 'first'), added('a', 1), patched('b', 'second'), added('b', 2)]);
    expect(view(open())).toEqual(['1:a:a', '2:b:second']);
  });

  it('sorts a shuffled file and pages through it', () => {
    writeRaw(shuffle(Array.from({ length: 50 }, (_, i) => added(`i${i + 1}`, i + 1)), 7));
    const store = open();
    expect(store.all(SID).map((item) => item.seq)).toEqual(Array.from({ length: 50 }, (_, i) => i + 1));
    const page = store.page(SID, { limit: 10 });
    expect(page).toMatchObject({ lastSeq: 50, hasMoreBefore: true });
    expect(page.items.map((item) => item.seq)).toEqual([41, 42, 43, 44, 45, 46, 47, 48, 49, 50]);
    expect(store.page(SID, { before: 41, limit: 40 }).items.map((item) => item.seq)).toHaveLength(40);
    expect(store.append(SID, user('next'))[0]?.seq).toBe(51);
  });

  it('survives torn and foreign lines', () => {
    writeRaw([added('b', 2), 'null', '{"t":"a"}', '{"t":"p","id":"a"}', added('a', 1), '{"t":"a","item":{"id":"c","s'], SID, '');
    expect(view(open())).toEqual(['1:a:a', '2:b:b']);
  });

  it('keeps items with an equal or missing number in file order', () => {
    writeRaw([added('c', 2), added('x', 1), added('d', 2), added('loose', undefined), added('e', 3), added('c', 2)]);
    const store = open();
    // The repeated append of "c" is the same item, "d" only shares its number.
    expect(view(store)).toEqual(['1:x:x', '2:c:c', '2:d:d', '2:loose:loose', '3:e:e']);
    // Items that share a number are never split between two pages.
    const page = store.page(SID, { limit: 2 });
    expect(page.items.map((item) => item.id)).toEqual(['c', 'd', 'loose', 'e']);
    expect(store.page(SID, { before: 2 }).items.map((item) => item.id)).toEqual(['x']);
  });

  it('keeps two items that share an id, and patches the newer one', () => {
    writeRaw([added('n', 3, 'new'), added('n', 2, 'old'), added('a', 1), patched('n', 'patched')]);
    expect(view(open())).toEqual(['1:a:a', '2:n:old', '3:n:patched']);
  });
});

describe('repair', () => {
  /** A shuffled log with patches, repeated numbers, bytes that are not UTF-8 and a torn end. */
  function writeMess(id = SID, seed = 3): Buffer {
    const lines: string[] = [];
    for (let i = 1; i <= 120; i++) {
      lines.push(added(`i${i}`, i, `caf\u00e9 \u{1f600} ${i}`));
      if (i % 3 === 0) lines.push(patched(`i${i}`, `one ${i}`), patched(`i${i}`, `two ${i}`));
      if (i % 40 === 0) lines.push(added(`twin${i}`, i));
    }
    const body = shuffle(lines, seed).map((line) => Buffer.from(`${line}\n`));
    body.splice(10, 0, Buffer.from([0x7b, 0xff, 0xfe, 0x0a]));
    const raw = Buffer.concat([...body, Buffer.from('{"t":"a","item":{"id":"to')]);
    fs.mkdirSync(path.dirname(fileOf(id)), { recursive: true });
    fs.writeFileSync(fileOf(id), raw, { mode: 0o644 });
    return raw;
  }

  it('sorts the file, keeps every byte of every record and backs up the original', async () => {
    const raw = writeMess();
    const before = linesOf(fileOf());
    const loaded = view(open());

    const store = open();
    expect(await store.repairStored()).toEqual({ checked: 1, repaired: 1, failed: 0 });

    const after = linesOf(fileOf());
    expect(after).not.toEqual(before);
    expect([...after].sort()).toEqual([...before].sort());
    expect(isSorted(seqsOnDisk())).toBe(true);
    expect(fs.statSync(fileOf()).mode & 0o777).toBe(0o600);
    expect(fs.readFileSync(backupOf()).equals(raw)).toBe(true);
    expect(fs.readdirSync(path.join(dataDir, 'transcripts'))).toEqual([`${SID}.jsonl`]);
    expect(view(open())).toEqual(loaded);
  });

  it('changes nothing the second time, with or without the mark', async () => {
    writeMess();
    await open().repairStored();
    const once = fs.readFileSync(fileOf());
    const { ino } = fs.statSync(fileOf());

    expect(await open().repairStored()).toEqual({ checked: 0, repaired: 0, failed: 0 });
    fs.rmSync(markFile());
    expect(await open().repairStored()).toEqual({ checked: 1, repaired: 0, failed: 0 });
    expect(fs.readFileSync(fileOf()).equals(once)).toBe(true);
    expect(fs.statSync(fileOf()).ino).toBe(ino);
    expect(fs.readdirSync(path.dirname(backupOf()))).toEqual([`${SID}.jsonl`]);
  });

  it('leaves an ordered file alone', async () => {
    writeRaw([added('a', 1), patched('a', 'x'), added('b', 2)]);
    const { ino } = fs.statSync(fileOf());
    expect(await open().repairStored()).toEqual({ checked: 1, repaired: 0, failed: 0 });
    expect(fs.statSync(fileOf()).ino).toBe(ino);
    expect(fs.existsSync(path.dirname(backupOf()))).toBe(false);
  });

  it('orders any shuffle once and for all', () => {
    for (let seed = 1; seed <= 200; seed++) {
      const lines = Array.from({ length: 30 }, (_, i) =>
        i % 3 === 2 ? patched(`i${i % 7}`, `${i}`) : i % 11 === 10 ? 'torn' : added(`i${i % 13}`, i % 9 === 8 ? undefined : i >> 1),
      );
      const mixed = shuffle(lines, seed);
      const keys = mixed.map((line) => keyOf(parseRecord(line)));
      const order = chronologicalOrder(keys) ?? keys.map((_, i) => i);
      expect([...order].sort((a, b) => a - b)).toEqual(keys.map((_, i) => i));
      expect(chronologicalOrder(order.map((i) => keys[i]!))).toBeNull();
    }
  });

  it('keeps lines written while the repair runs', async () => {
    writeMess();
    const store = open();
    const last = store.page(SID).lastSeq;
    const repair = store.repairStored();
    const ids: string[] = [];
    let done = false;
    void repair.then(() => (done = true));
    while (!done) {
      ids.push(`live${ids.length}`);
      store.append(SID, user(ids[ids.length - 1]!));
      await new Promise((resolve) => setImmediate(resolve));
    }
    expect((await repair).repaired).toBe(1);
    await store.flush();
    expect(ids.length).toBeGreaterThan(1);
    expect(isSorted(seqsOnDisk())).toBe(true);
    const reloaded = open();
    expect(view(reloaded)).toEqual(view(store));
    expect(reloaded.all(SID).filter((item) => item.seq > last)).toHaveLength(ids.length);
  });

  it('finishes the job of a daemon that was killed before the rename', async () => {
    const raw = writeMess();
    fs.mkdirSync(path.dirname(backupOf()));
    fs.linkSync(fileOf(), backupOf());
    fs.writeFileSync(`${fileOf()}.repair`, 'half a co');

    expect((await open().repairStored()).repaired).toBe(1);
    expect(fs.readdirSync(path.join(dataDir, 'transcripts'))).toEqual([`${SID}.jsonl`]);
    expect(fs.readdirSync(path.dirname(backupOf()))).toEqual([`${SID}.jsonl`]);
    expect(fs.readFileSync(backupOf()).equals(raw)).toBe(true);
  });

  it('never replaces an earlier backup', async () => {
    const first = writeMess(SID, 3);
    await open().repairStored();
    const second = writeMess(SID, 9);

    // The mark is there, so loading the shuffled file is what triggers this one.
    const store = open();
    store.all(SID);
    expect((await store.repairStored()).repaired).toBe(1);
    expect(fs.readFileSync(backupOf()).equals(first)).toBe(true);
    // Writing in place reused the repaired file, so the second original got its own number.
    expect(fs.readFileSync(backupOf(`${SID}.2.jsonl`)).equals(second)).toBe(true);
  });

  it('leaves the original in place when the copy cannot be written, and tries again next time', async () => {
    vi.spyOn(console, 'error').mockImplementation(() => {});
    const raw = writeMess();
    fs.writeFileSync(path.join(dataDir, 'transcripts-backup'), 'in the way');
    expect(await open().repairStored()).toEqual({ checked: 1, repaired: 0, failed: 1 });
    expect(fs.readFileSync(fileOf()).equals(raw)).toBe(true);
    expect(fs.existsSync(markFile())).toBe(false);

    fs.rmSync(path.join(dataDir, 'transcripts-backup'));
    expect((await open().repairStored()).repaired).toBe(1);
  });

  it('does not bring back a session that is deleted during its repair', async () => {
    writeMess();
    const store = open();
    const repair = store.repairStored();
    await new Promise((resolve) => setImmediate(resolve));
    await store.remove(SID);
    await repair;
    expect(fs.readdirSync(path.join(dataDir, 'transcripts'))).toEqual([]);
  });

  it('stops for a shutdown and picks up on the next start', async () => {
    for (let i = 0; i < 20; i++) writeMess(`ses_${i}`, i + 1);
    const store = open();
    const repair = store.repairStored();
    await store.close();
    expect((await repair).repaired).toBeLessThan(20);
    expect(fs.existsSync(markFile())).toBe(false);
    await open().repairStored();
    expect(fs.existsSync(markFile())).toBe(true);
    for (let i = 0; i < 20; i++) expect(isSorted(seqsOnDisk(`ses_${i}`))).toBe(true);
    expect(fs.readdirSync(path.dirname(backupOf()))).toHaveLength(20);
  });
});
