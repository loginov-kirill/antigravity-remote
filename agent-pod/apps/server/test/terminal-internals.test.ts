import type { IPty } from 'node-pty';
import { describe, expect, it } from 'vitest';
import type { TerminalInfo, TerminalServerFrame } from '@pod/protocol';
import {
  CLIENT_BUFFER_LIMIT_BYTES,
  PtyTerminal,
  clampSize,
  type TerminalSocket,
} from '../src/modules/terminal/manager.ts';
import { Scrollback } from '../src/modules/terminal/scrollback.ts';

const ESC = '\x1b';
const BEL = '\x07';

/** Offsets at which a replay may begin: the start of a sequence or of a whole character. */
function cleanStarts(stream: string): Set<number> {
  const token = /\x1b\[[0-9;?]*[@-~]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1bP[^\x1b]*\x1b\\|[\s\S]/gu;
  const starts = new Set<number>([stream.length]);
  for (const match of stream.matchAll(token)) starts.add(match.index);
  return starts;
}

/** Feed `chunks` and check after every write that the buffer is a clean tail of the stream. */
function feed(scrollback: Scrollback, chunks: string[], bound: number): string {
  let stream = '';
  for (const chunk of chunks) {
    stream += chunk;
    scrollback.append(chunk);
    expect(scrollback.length).toBeLessThanOrEqual(bound);
  }
  const starts = cleanStarts(stream);
  const kept = scrollback.snapshot();
  // Mode switches replayed in front of the text are not part of the tail.
  const tail = kept.replace(/^(?:\x1b\[\?\d+[hl])*/, (prefix) => (stream.endsWith(kept) ? prefix : ''));
  expect(stream.endsWith(tail)).toBe(true);
  expect(starts.has(stream.length - tail.length)).toBe(true);
  return kept;
}

/** Split `text` into pieces of uneven sizes, the way a pty delivers it. */
function ragged(text: string, sizes: number[]): string[] {
  const chunks: string[] = [];
  for (let at = 0, i = 0; at < text.length; i++) {
    const size = sizes[i % sizes.length] ?? 1;
    chunks.push(text.slice(at, at + size));
    at += size;
  }
  return chunks;
}

describe('Scrollback', () => {
  it('keeps short output untouched', () => {
    const scrollback = new Scrollback(1000, 100);
    scrollback.append('hello ');
    scrollback.append(`${ESC}[1mworld${ESC}[0m`);
    expect(scrollback.snapshot()).toBe(`hello ${ESC}[1mworld${ESC}[0m`);
  });

  it('stays bounded and keeps the most recent output', () => {
    const scrollback = new Scrollback(1000, 100);
    const lines = Array.from({ length: 2000 }, (_, i) => `line ${i}\r\n`);
    const kept = feed(scrollback, lines, 1100);
    expect(kept.length).toBeGreaterThanOrEqual(900);
    expect(kept.endsWith('line 1999\r\n')).toBe(true);
  });

  it('never starts inside a color sequence', () => {
    // Almost every position of this stream is inside a sequence.
    let stream = '';
    for (let i = 0; i < 3000; i++) stream += `${ESC}[38;2;${i % 255};${(i * 7) % 255};10m${ESC}[48;5;${i % 200}m#`;
    for (const sizes of [[1], [7, 13, 1, 64], [997], [4096]]) {
      const kept = feed(new Scrollback(500, 40), ragged(stream, sizes), 540 + 4096);
      expect(kept.startsWith(ESC) || kept.startsWith('#')).toBe(true);
    }
  });

  it('never starts between the halves of a surrogate pair', () => {
    const stream = `a${'\u{1F600}'.repeat(4000)}`;
    for (const sizes of [[1], [3, 5], [1001]]) {
      const scrollback = new Scrollback(300, 20);
      feed(scrollback, ragged(stream, sizes), 320 + 1001);
      const first = scrollback.snapshot().charCodeAt(0);
      expect(first >= 0xdc00 && first <= 0xdfff).toBe(false);
    }
  });

  it('never starts inside a window title or hyperlink sequence', () => {
    let stream = '';
    for (let i = 0; i < 500; i++) {
      stream += `${ESC}]0;a rather long window title number ${i}${BEL}prompt ${i}$ `;
      stream += `${ESC}]8;;https://example.com/some/long/path/${i}${ESC}\\link${ESC}]8;;${ESC}\\\r\n`;
      stream += `${ESC}P1$r0m${ESC}\\`;
    }
    for (const sizes of [[1], [11, 2, 300], [5000]]) {
      feed(new Scrollback(400, 50), ragged(stream, sizes), 450 + 5000);
    }
  });

  it('gives up cleanly on a sequence longer than the whole window', () => {
    const scrollback = new Scrollback(1000, 100);
    scrollback.append(`before${ESC}]1337;File=inline=1:`);
    for (let i = 0; i < 50; i++) {
      scrollback.append('QUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVo='.repeat(10));
      expect(scrollback.length).toBeLessThanOrEqual(1100 + 360);
    }
    scrollback.append(`${BEL}after\r\n`);
    expect(scrollback.snapshot().endsWith('after\r\n')).toBe(true);
  });

  it('replays private modes that were switched in the dropped part', () => {
    const scrollback = new Scrollback(1000, 100);
    scrollback.append(`${ESC}[?1049h${ESC}[?2004h${ESC}[?25l${ESC}[?1000;1006h`);
    // Still inside the buffer: nothing to add in front.
    expect(scrollback.snapshot().startsWith(`${ESC}[?1049h${ESC}[?2004h`)).toBe(true);
    expect(scrollback.snapshot()).not.toContain(`${ESC}[?1006h${ESC}[?`);

    scrollback.append('x'.repeat(3000));
    const afterTrim = scrollback.snapshot();
    expect(afterTrim).toMatch(/^(?:\x1b\[\?\d+[hl])+x+$/);
    for (const mode of ['?1049h', '?2004h', '?25l', '?1000h', '?1006h']) {
      expect(afterTrim.split(`${ESC}[${mode}`)).toHaveLength(2);
    }

    // Leaving the alternate screen later flips the remembered value.
    scrollback.append(`${ESC}[?1049l${ESC}[?25h`);
    scrollback.append('y'.repeat(3000));
    const later = scrollback.snapshot();
    expect(later).toContain(`${ESC}[?1049l`);
    expect(later).toContain(`${ESC}[?25h`);
    expect(later).toContain(`${ESC}[?2004h`);
    expect(later).not.toContain(`${ESC}[?1049h`);
    expect(later).not.toContain(`${ESC}[?25l`);
  });

  it('leaves the requests of a program out of the replay', () => {
    const queries = [
      `${ESC}[c`,
      `${ESC}[0c`,
      `${ESC}[>c`,
      `${ESC}[>0c`,
      `${ESC}[=c`,
      `${ESC}[5n`,
      `${ESC}[6n`,
      `${ESC}[?6n`,
      `${ESC}[?996n`,
      `${ESC}[?2026$p`,
      `${ESC}[4$p`,
      `${ESC}[>q`,
      `${ESC}[>0q`,
      `${ESC}[?u`,
      `${ESC}]10;?${BEL}`,
      `${ESC}]11;?${ESC}\\`,
      `${ESC}]4;7;?${BEL}`,
      `${ESC}]52;c;?${BEL}`,
      `${ESC}P$qm${ESC}\\`,
      `${ESC}P+q544e${ESC}\\`,
    ];
    // Close relatives that change the screen or the keyboard and must survive.
    const kept = [
      `${ESC}[2 q`,
      `${ESC}[u`,
      `${ESC}[?6c`,
      `${ESC}[>4;2m`,
      `${ESC}[>1u`,
      `${ESC}[<u`,
      `${ESC}]0;is this a title?${BEL}`,
      `${ESC}]11;rgb:1e1e/1e1e/1e1e${BEL}`,
      `${ESC}]52;c;aGVsbG8=${BEL}`,
      `${ESC}[?25l`,
      `${ESC}[1;31m`,
      `${ESC}[2J`,
      `${ESC}[10;20H`,
      `${ESC}P1$r0m${ESC}\\`,
    ];
    const keptText = kept.map((sequence, i) => `k${i}${sequence}`).join('');
    const scrollback = new Scrollback(10_000, 100);
    scrollback.append(`${queries.map((sequence, i) => `q${i}${sequence}`).join('')}${keptText}end`);
    expect(scrollback.snapshot()).toBe(`${queries.map((_, i) => `q${i}`).join('')}${keptText}end`);

    // A request that is still being written is not touched: its answer is still wanted.
    scrollback.append(`${ESC}[6`);
    expect(scrollback.snapshot().endsWith(`end${ESC}[6`)).toBe(true);
  });

  it('ignores ordinary set and reset mode sequences', () => {
    const scrollback = new Scrollback(100, 10);
    scrollback.append(`${ESC}[4h${ESC}[20l${'z'.repeat(500)}`);
    expect(scrollback.snapshot()).toMatch(/^z+$/);
  });
});

describe('clampSize', () => {
  it('keeps sizes inside sane bounds', () => {
    expect(clampSize(80, 24)).toEqual({ cols: 80, rows: 24 });
    expect(clampSize(0, -5)).toEqual({ cols: 20, rows: 3 });
    expect(clampSize(1e9, 1e9)).toEqual({ cols: 500, rows: 300 });
    expect(clampSize(120.9, 40.2)).toEqual({ cols: 120, rows: 40 });
    expect(clampSize(Number.NaN, Number.POSITIVE_INFINITY)).toEqual({ cols: 80, rows: 24 });
  });
});

/** A pty that only does what the test tells it to. No process is involved. */
class FakePty {
  // Never a real pid: nothing in these tests may signal a process.
  readonly pid = 0;
  readonly written: string[] = [];
  readonly sizes: [number, number][] = [];
  killed = 0;
  private dataListener: (data: string) => void = () => {};
  private exitListener: (event: { exitCode: number; signal?: number }) => void = () => {};

  onData = (listener: (data: string) => void) => {
    this.dataListener = listener;
    return { dispose() {} };
  };
  onExit = (listener: (event: { exitCode: number; signal?: number }) => void) => {
    this.exitListener = listener;
    return { dispose() {} };
  };
  write = (data: string) => void this.written.push(data);
  resize = (cols: number, rows: number) => void this.sizes.push([cols, rows]);
  kill = () => void this.killed++;

  emit(data: string): void {
    this.dataListener(data);
  }
  exit(exitCode: number, signal?: number): void {
    this.exitListener({ exitCode, signal });
  }
}

class FakeSocket implements TerminalSocket {
  readonly OPEN = 1;
  readyState = 1;
  bufferedAmount = 0;
  terminated = false;
  closedWith: [number | undefined, string | undefined] | null = null;
  readonly frames: TerminalServerFrame[] = [];

  send(data: string): void {
    this.frames.push(JSON.parse(data) as TerminalServerFrame);
  }
  close(code?: number, reason?: string): void {
    this.closedWith = [code, reason];
    this.readyState = 3;
  }
  terminate(): void {
    this.terminated = true;
    this.readyState = 3;
  }
  get output(): string[] {
    return this.frames.flatMap((frame) => (frame.type === 'output' ? [frame.data] : []));
  }
}

function makeTerminal(): { pty: FakePty; terminal: PtyTerminal; exits: TerminalInfo[] } {
  const pty = new FakePty();
  const exits: TerminalInfo[] = [];
  const info: TerminalInfo = {
    id: 'trm_fake',
    workspaceId: 'wsp_fake',
    title: 'sh',
    kind: 'shell',
    sessionId: null,
    cols: 80,
    rows: 24,
    createdAt: 0,
    exited: false,
    exitCode: null,
  };
  const terminal = new PtyTerminal(pty as unknown as IPty, info, (ended) => exits.push(ended.info));
  return { pty, terminal, exits };
}

const settle = (ms = 40) => new Promise((resolve) => setTimeout(resolve, ms));

describe('PtyTerminal', () => {
  it('coalesces a burst of pty data into one frame', async () => {
    const { pty, terminal } = makeTerminal();
    const socket = new FakeSocket();
    terminal.attach(socket);
    for (let i = 0; i < 500; i++) pty.emit(`chunk ${i}\r\n`);
    expect(socket.output).toEqual([]);
    await settle();
    expect(socket.output).toHaveLength(1);
    expect(socket.output[0]).toBe(Array.from({ length: 500 }, (_, i) => `chunk ${i}\r\n`).join(''));

    pty.emit('later');
    await settle();
    expect(socket.output).toHaveLength(2);
  });

  it('does not hold back a very large burst until the timer', () => {
    const { pty, terminal } = makeTerminal();
    const socket = new FakeSocket();
    terminal.attach(socket);
    pty.emit('x'.repeat(200 * 1024));
    expect(socket.output).toHaveLength(1);
  });

  it('gives a late client the scrollback and no duplicate of the pending batch', async () => {
    const { pty, terminal } = makeTerminal();
    pty.emit('before anyone attached\r\n');
    const first = new FakeSocket();
    terminal.attach(first);
    expect(first.frames[0]).toMatchObject({ type: 'ready', scrollback: 'before anyone attached\r\n' });

    pty.emit('pending ');
    const second = new FakeSocket();
    terminal.attach(second);
    expect(second.frames).toEqual([
      { type: 'ready', terminal: terminal.info, scrollback: 'before anyone attached\r\npending ' },
    ]);
    pty.emit('shared');
    await settle();
    expect(first.output.join('')).toBe('pending shared');
    expect(second.output.join('')).toBe('shared');
  });

  it('passes live requests through and keeps them out of the replay', async () => {
    const { pty, terminal } = makeTerminal();
    const live = new FakeSocket();
    terminal.attach(live);
    pty.emit(`${ESC}[c${ESC}[6nprompt$ `);
    await settle();
    expect(live.output).toEqual([`${ESC}[c${ESC}[6nprompt$ `]);

    const late = new FakeSocket();
    terminal.attach(late);
    expect(late.frames[0]).toMatchObject({ type: 'ready', scrollback: 'prompt$ ' });
  });

  it('drops a client that stopped reading and keeps the terminal', async () => {
    const { pty, terminal, exits } = makeTerminal();
    const healthy = new FakeSocket();
    const stuck = new FakeSocket();
    terminal.attach(healthy);
    terminal.attach(stuck);
    expect(terminal.clientCount).toBe(2);

    stuck.bufferedAmount = CLIENT_BUFFER_LIMIT_BYTES + 1;
    pty.emit('build output');
    await settle();

    expect(stuck.terminated).toBe(true);
    expect(stuck.output).toEqual([]);
    expect(healthy.output).toEqual(['build output']);
    expect(terminal.clientCount).toBe(1);
    expect(pty.killed).toBe(0);
    expect(exits).toEqual([]);
    expect(terminal.info.exited).toBe(false);

    // It can come back and is brought up to date from the scrollback.
    const again = new FakeSocket();
    terminal.attach(again);
    expect(again.frames[0]).toMatchObject({ type: 'ready', scrollback: 'build output' });
  });

  it('detaches a client without touching the process', async () => {
    const { pty, terminal } = makeTerminal();
    const socket = new FakeSocket();
    const detach = terminal.attach(socket);
    detach();
    expect(terminal.clientCount).toBe(0);
    pty.emit('nobody is listening');
    await settle();
    expect(socket.output).toEqual([]);
    expect(pty.killed).toBe(0);
    terminal.write('still accepted\n');
    expect(pty.written).toEqual(['still accepted\n']);
  });

  it('reports the exit, flushes first and keeps the scrollback', () => {
    const { pty, terminal, exits } = makeTerminal();
    const socket = new FakeSocket();
    terminal.attach(socket);
    pty.emit('last words\r\n');
    pty.exit(0, 9);

    // Killed by a signal: reported the way a shell would, 128 plus the signal.
    expect(socket.frames.slice(1)).toEqual([
      { type: 'output', data: 'last words\r\n' },
      { type: 'exit', exitCode: 137 },
    ]);
    expect(terminal.info).toMatchObject({ exited: true, exitCode: 137 });
    expect(exits).toEqual([terminal.info]);

    const late = new FakeSocket();
    terminal.attach(late);
    expect(late.frames).toEqual([
      { type: 'ready', terminal: terminal.info, scrollback: 'last words\r\n' },
      { type: 'exit', exitCode: 137 },
    ]);

    // Nothing reaches a dead process.
    terminal.write('ls\n');
    expect(terminal.resize(100, 30)).toBe(false);
    expect(pty.written).toEqual([]);
    expect(pty.sizes).toEqual([]);
  });

  it('clamps resizes and reports only real changes', () => {
    const { pty, terminal } = makeTerminal();
    expect(terminal.resize(80, 24)).toBe(false);
    expect(terminal.resize(5000, 1)).toBe(true);
    expect(terminal.info).toMatchObject({ cols: 500, rows: 3 });
    expect(terminal.resize(9000, 0)).toBe(false);
    expect(pty.sizes).toEqual([[500, 3]]);
  });
});
