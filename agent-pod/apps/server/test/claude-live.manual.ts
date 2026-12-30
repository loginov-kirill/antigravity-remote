/**
 * Live end-to-end check of the Claude Code session module. It starts a real
 * Pod daemon on a throwaway data directory, registers a throwaway git
 * repository as a project and drives real sessions through the HTTP API and
 * the event socket. Every prompt is tiny and runs on haiku.
 *
 * Not part of the test suite (the name keeps vitest away from it):
 *
 *   npx tsx apps/server/test/claude-live.manual.ts            every check
 *   npx tsx apps/server/test/claude-live.manual.ts plain plan  only these
 *
 * Checks: plain harness permission question plan interrupt queue now resume restart
 * idle mode subagent attachment import catalog. All of them go through the daemon
 * except "idle", which runs the module in this process so the quiet time before
 * a process is closed can be seconds instead of fifteen minutes.
 * POD_LIVE_PORT picks the port (default 7801). POD_LIVE_KEEP=1 keeps the temp folders.
 */
import { spawn, type ChildProcess } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import zlib from 'node:zlib';
import type {
  AccountInfo,
  ModelInfo,
  PendingRequest,
  Project,
  ServerEvent,
  ServerFrame,
  Session,
  SlashCommandInfo,
  Snapshot,
  TranscriptItem,
  TranscriptPage,
} from '@pod/protocol';
import { resolveUserEnv } from '../src/core/shell-env.ts';
import { detectClaude } from '../src/core/http.ts';
import { createClaudeModule, managerOf } from '../src/modules/claude/index.ts';
import { realSdk } from '../src/modules/claude/sdk.ts';
import { run } from '../src/util/exec.ts';
import { createTestApp } from './helpers.ts';

const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../../..');
const port = Number(process.env.POD_LIVE_PORT ?? 7801);
const base = `http://127.0.0.1:${port}`;
const MODEL = 'haiku';
// Written into the repository's CLAUDE.md. The memory checks use numbers so the two cannot be confused.
const CODE_WORD = 'ZEBRA-7';

const ALL = [
  'plain',
  'harness',
  'permission',
  'question',
  'plan',
  'interrupt',
  'queue',
  'now',
  'resume',
  'restart',
  'idle',
  'mode',
  'subagent',
  'attachment',
  'import',
  'catalog',
] as const;
type Check = (typeof ALL)[number];
const wanted = (process.argv.slice(2).filter((name) => (ALL as readonly string[]).includes(name)) as Check[]);
const checks: Check[] = wanted.length > 0 ? wanted : [...ALL];

const t0 = Date.now();
const say = (text: string) => console.log(`[${((Date.now() - t0) / 1000).toFixed(1).padStart(6)}s] ${text}`);
const sleep = (ms: number) => new Promise<void>((resolve) => setTimeout(resolve, ms));

interface Outcome {
  name: string;
  ok: boolean;
  observed: string[];
}
const outcomes: Outcome[] = [];

/** One check: collects what was seen and fails on the first expectation that does not hold. */
class Report {
  readonly observed: string[] = [];
  constructor(readonly name: string) {}
  note(text: string): void {
    this.observed.push(text);
    say(`  ${this.name}: ${text}`);
  }
  expect(condition: unknown, text: string): void {
    if (!condition) throw new Error(`expected: ${text}`);
    this.note(`ok: ${text}`);
  }
}

// ---------------------------------------------------------------------------
// Daemon
// ---------------------------------------------------------------------------

let daemon: ChildProcess | null = null;
let daemonLog = '';
let token = '';

async function startDaemon(dataDir: string): Promise<void> {
  daemon = spawn(process.execPath, ['--import', 'tsx', 'apps/server/src/main.ts'], {
    cwd: repoRoot,
    env: { ...process.env, POD_HOME: dataDir, POD_PORT: String(port), POD_LOG_LEVEL: 'debug' },
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  daemon.stdout?.on('data', (chunk: Buffer) => (daemonLog += chunk.toString('utf8')));
  daemon.stderr?.on('data', (chunk: Buffer) => (daemonLog += chunk.toString('utf8')));
  const started = Date.now();
  for (;;) {
    if (daemon.exitCode !== null) throw new Error(`The daemon exited early:\n${daemonLog.slice(-2000)}`);
    try {
      const res = await fetch(`${base}/api/ping`);
      if (res.ok) break;
    } catch {
      // Not listening yet.
    }
    if (Date.now() - started > 60_000) throw new Error(`The daemon did not start:\n${daemonLog.slice(-2000)}`);
    await sleep(200);
  }
  token = (JSON.parse(fs.readFileSync(path.join(dataDir, 'token.json'), 'utf8')) as { token: string }).token;
  say(`daemon up on ${base} (pid ${daemon.pid})`);
}

async function stopDaemon(): Promise<void> {
  const child = daemon;
  daemon = null;
  if (!child || child.exitCode !== null) return;
  const exited = new Promise<void>((resolve) => child.once('exit', () => resolve()));
  child.kill('SIGTERM');
  await Promise.race([exited, sleep(10_000)]);
  if (child.exitCode === null) child.kill('SIGKILL');
  say('daemon stopped');
}

async function api<T>(method: string, url: string, body?: unknown): Promise<T> {
  const res = await fetch(`${base}${url}`, {
    method,
    headers: { authorization: `Bearer ${token}`, ...(body === undefined ? {} : { 'content-type': 'application/json' }) },
    ...(body === undefined ? {} : { body: JSON.stringify(body) }),
  });
  const text = await res.text();
  if (!res.ok) throw new Error(`${method} ${url} answered ${res.status}: ${text.slice(0, 300)}`);
  return JSON.parse(text) as T;
}

// ---------------------------------------------------------------------------
// Event socket: a small mirror of what a client would hold
// ---------------------------------------------------------------------------

class Mirror {
  readonly sessions = new Map<string, Session>();
  readonly requests = new Map<string, PendingRequest>();
  readonly phases = new Map<string, string[]>();
  readonly deltas = new Map<string, number>();
  readonly maxSubagents = new Map<string, number>();
  readonly events: ServerEvent[] = [];
  private socket: WebSocket | null = null;

  async connect(): Promise<void> {
    const socket = new WebSocket(`ws://127.0.0.1:${port}/ws/events`);
    this.socket = socket;
    await new Promise<void>((resolve, reject) => {
      socket.addEventListener('open', () => {
        socket.send(JSON.stringify({ type: 'auth', token, protocolVersion: 1 }));
      });
      socket.addEventListener('error', () => reject(new Error('The event socket failed')));
      socket.addEventListener('message', (message) => {
        const frame = JSON.parse(String(message.data)) as ServerFrame;
        this.apply(frame.event);
        if (frame.event.type === 'hello') resolve();
      });
    });
  }

  close(): void {
    this.socket?.close();
    this.socket = null;
  }

  subscribe(sessionId: string): void {
    this.socket?.send(JSON.stringify({ type: 'subscribe', sessionId }));
  }

  private apply(event: ServerEvent): void {
    this.events.push(event);
    if (event.type === 'hello') {
      const snapshot: Snapshot = event.snapshot;
      // A new connection starts from the snapshot alone, as a real client does.
      this.sessions.clear();
      this.requests.clear();
      for (const session of snapshot.sessions) this.sessions.set(session.id, session);
      for (const request of snapshot.requests) this.requests.set(request.id, request);
    } else if (event.type === 'session.upsert') {
      const seen = this.phases.get(event.session.id) ?? [];
      if (seen[seen.length - 1] !== event.session.phase) seen.push(event.session.phase);
      this.phases.set(event.session.id, seen);
      this.maxSubagents.set(event.session.id, Math.max(this.maxSubagents.get(event.session.id) ?? 0, event.session.subagentCount));
      this.sessions.set(event.session.id, event.session);
    } else if (event.type === 'session.remove') {
      this.sessions.delete(event.id);
    } else if (event.type === 'request.open') {
      this.requests.set(event.request.id, event.request);
    } else if (event.type === 'request.close') {
      this.requests.delete(event.id);
    } else if (event.type === 'transcript.delta') {
      this.deltas.set(event.sessionId, (this.deltas.get(event.sessionId) ?? 0) + 1);
    }
  }

  session(id: string): Session {
    const session = this.sessions.get(id);
    if (!session) throw new Error(`Session ${id} is unknown`);
    return session;
  }

  requestFor(sessionId: string): PendingRequest | undefined {
    return [...this.requests.values()].find((request) => request.sessionId === sessionId);
  }
}

const mirror = new Mirror();

async function until<T>(what: string, read: () => T | undefined | null | false, timeoutMs = 150_000): Promise<T> {
  const started = Date.now();
  for (;;) {
    const value = read();
    if (value) return value;
    if (Date.now() - started > timeoutMs) throw new Error(`Timed out after ${Math.round(timeoutMs / 1000)} s waiting for ${what}`);
    await sleep(50);
  }
}

/** Turn an async check into one `until` can poll: it reports the last answer that came back. */
function async_(check: () => Promise<boolean>): () => boolean {
  let last = false;
  let busy = false;
  return () => {
    if (!busy) {
      busy = true;
      check()
        .then((value) => (last = value))
        .catch(() => (last = false))
        .finally(() => (busy = false));
    }
    return last;
  };
}

/** Wait until the session has stopped working, whatever way it ended. */
async function settled(id: string, timeoutMs = 180_000): Promise<Session> {
  await until(`session ${id} to finish`, () => !['running', 'waiting'].includes(mirror.session(id).phase), timeoutMs);
  return mirror.session(id);
}

async function transcript(id: string): Promise<TranscriptItem[]> {
  return (await api<TranscriptPage>('GET', `/api/sessions/${id}/transcript?limit=2000`)).items;
}

const describeItem = (item: TranscriptItem): string => {
  if (item.kind === 'tool') return `tool(${item.name}:${item.status})`;
  if (item.kind === 'notice') return `notice(${item.code})`;
  if (item.kind === 'result') return `result(${item.ok ? 'ok' : 'failed'})`;
  return item.kind;
};

function lastAnswer(items: TranscriptItem[]): string {
  for (let i = items.length - 1; i >= 0; i--) {
    const item = items[i];
    if (item && item.kind === 'assistant' && !item.parentToolUseId) return item.text;
  }
  return '';
}

async function createSession(projectId: string, body: Record<string, unknown>): Promise<Session> {
  const session = await api<Session>('POST', '/api/sessions', { projectId, model: MODEL, ...body });
  mirror.sessions.set(session.id, session);
  mirror.subscribe(session.id);
  return session;
}

const send = (id: string, body: Record<string, unknown>) =>
  api<{ ok: true; queued: boolean }>('POST', `/api/sessions/${id}/messages`, body);

/** Wait for the session to finish, allowing every permission request on the way. Returns what was allowed. */
async function settledAllowing(id: string, timeoutMs = 180_000): Promise<string[]> {
  const allowed: string[] = [];
  const started = Date.now();
  for (;;) {
    const request = mirror.requestFor(id);
    if (request && request.kind === 'permission') {
      allowed.push(request.summary);
      mirror.requests.delete(request.id);
      await api('POST', `/api/sessions/${id}/requests/${request.id}`, { kind: 'permission', decision: 'allow' });
    } else if (!['running', 'waiting'].includes(mirror.session(id).phase)) {
      return allowed;
    }
    if (Date.now() - started > timeoutMs) throw new Error(`Timed out waiting for session ${id} to finish`);
    await sleep(50);
  }
}

function crc32(data: Buffer): number {
  let crc = 0xffffffff;
  for (const byte of data) {
    crc ^= byte;
    for (let bit = 0; bit < 8; bit++) crc = (crc >>> 1) ^ (crc & 1 ? 0xedb88320 : 0);
  }
  return (crc ^ 0xffffffff) >>> 0;
}

/** A small single-color PNG, built by hand so the check needs no image file. */
function solidPng(size: number, [red, green, blue]: [number, number, number]): Buffer {
  const row = size * 3 + 1;
  const raw = Buffer.alloc(row * size);
  for (let y = 0; y < size; y++) {
    for (let x = 0; x < size; x++) {
      const at = y * row + 1 + x * 3;
      raw[at] = red;
      raw[at + 1] = green;
      raw[at + 2] = blue;
    }
  }
  const chunk = (type: string, data: Buffer): Buffer => {
    const body = Buffer.concat([Buffer.from(type, 'ascii'), data]);
    const length = Buffer.alloc(4);
    length.writeUInt32BE(data.length);
    const sum = Buffer.alloc(4);
    sum.writeUInt32BE(crc32(body));
    return Buffer.concat([length, body, sum]);
  };
  const header = Buffer.alloc(13);
  header.writeUInt32BE(size, 0);
  header.writeUInt32BE(size, 4);
  header[8] = 8; // bits per channel
  header[9] = 2; // RGB
  return Buffer.concat([
    Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
    chunk('IHDR', header),
    chunk('IDAT', zlib.deflateSync(raw)),
    chunk('IEND', Buffer.alloc(0)),
  ]);
}

// ---------------------------------------------------------------------------
// Checks
// ---------------------------------------------------------------------------

interface World {
  project: Project;
  repo: string;
  dataDir: string;
}

const run_: Record<Check, (r: Report, w: World) => Promise<void>> = {
  /** 1. A plain prompt streams and ends in a result, running then completed, usage filled. */
  async plain(r, w) {
    const session = await createSession(w.project.id, { prompt: 'Reply with exactly: PONG', permissionMode: 'default' });
    r.expect(session.phase === 'running', `the session is running right after create (phase ${session.phase})`);
    const done = await settled(session.id);
    const items = await transcript(session.id);
    r.note(`phases seen on the socket: ${(mirror.phases.get(session.id) ?? []).join(' > ')}`);
    r.note(`transcript: ${items.map(describeItem).join(', ')}`);
    r.expect(done.phase === 'completed', `phase is completed (${done.phase}${done.lastError ? `, ${done.lastError}` : ''})`);
    r.expect((mirror.deltas.get(session.id) ?? 0) > 0, `text arrived as stream deltas (${mirror.deltas.get(session.id) ?? 0} delta frames)`);
    const last = items[items.length - 1];
    r.expect(last?.kind === 'result' && last.ok, 'the transcript ends in an ok result item');
    r.expect(lastAnswer(items).includes('PONG'), `the answer contains PONG ("${lastAnswer(items).slice(0, 80).replace(/\n/g, ' ')}")`);
    r.expect(done.usage.inputTokens + done.usage.cacheReadTokens + done.usage.cacheCreationTokens > 0 && done.usage.outputTokens > 0, 'token usage is filled');
    r.expect(done.usage.costUsd > 0 && done.usage.turns >= 1, `cost and turns are filled (cost ${done.usage.costUsd.toFixed(4)}, turns ${done.usage.turns})`);
    await until('the context fill', () => mirror.session(session.id).usage.contextFill !== null, 15_000).catch(() => undefined);
    r.note(`context fill: ${mirror.session(session.id).usage.contextFill}`);
    r.expect(Boolean(done.claudeSessionId), 'the Claude Code session id is recorded');
    r.expect(Boolean(done.lastAnswerPreview), `answer preview: "${done.lastAnswerPreview}"`);
    r.expect(fs.existsSync(path.join(w.dataDir, 'usage.jsonl')), 'a line was written to the usage log');
  },

  /** 6. The session really is Claude Code with the user's and the project's settings. */
  async harness(r, w) {
    const session = await createSession(w.project.id, {
      prompt: "What is the project code word given in this project's CLAUDE.md? Reply with just the code word.",
      permissionMode: 'default',
    });
    const done = await settled(session.id);
    const items = await transcript(session.id);
    const initNotice = items.find((item) => item.kind === 'notice' && item.code === 'init');
    r.expect(initNotice?.kind === 'notice', `init notice: ${initNotice?.kind === 'notice' ? initNotice.text : 'missing'}`);
    r.expect(done.phase === 'completed', `phase is completed (${done.phase})`);
    r.expect(lastAnswer(items).includes(CODE_WORD), `the model read the project CLAUDE.md (answer: "${lastAnswer(items).slice(0, 80).replace(/\n/g, ' ')}")`);
    const toolsLine = daemonLog.split('\n').find((line) => line.includes(`Session ${session.id} runs Claude Code`)) ?? '';
    const tools = toolsLine.split('with tools: ')[1]?.split(', ') ?? [];
    r.note(`built-in tools reported by the init message (${tools.length}): ${tools.join(', ')}`);
    for (const tool of ['Bash', 'Read', 'Edit', 'Write', 'Task', 'AskUserQuestion', 'ExitPlanMode']) {
      r.expect(tools.includes(tool), `Claude Code tool present: ${tool}`);
    }
    const commands = await api<SlashCommandInfo[]>('GET', `/api/claude/commands?workspaceId=${session.workspaceId}`);
    const bySource = new Map<string, number>();
    for (const command of commands) bySource.set(command.source ?? 'unknown', (bySource.get(command.source ?? 'unknown') ?? 0) + 1);
    r.note(`live commands: ${commands.length} (${[...bySource].map(([source, count]) => `${source} ${count}`).join(', ')})`);
    r.expect(commands.some((command) => command.source === 'builtin'), 'the command list comes from the live process (has built-in commands)');
  },

  /** 2. Default mode: creating a file asks first. Allow creates it, deny does not. */
  async permission(r, w) {
    const session = await createSession(w.project.id, {
      prompt: 'Use the Write tool to create the file allow.txt containing the single word hello. Do not use Bash.',
      permissionMode: 'default',
    });
    const first = await until('a permission request', () => mirror.requestFor(session.id));
    r.expect(first.kind === 'permission' && first.toolName === 'Write', `a permission request opened for ${first.kind === 'permission' ? first.toolName : first.kind}`);
    if (first.kind === 'permission') {
      r.note(`summary: ${first.summary}; reason: ${first.reason}; suggestions: ${first.suggestions.map((s) => s.label).join(' | ') || 'none'}`);
      r.expect(Boolean(first.diff?.includes('+hello')), 'the request carries a diff preview');
    }
    r.expect(mirror.session(session.id).phase === 'waiting' && mirror.session(session.id).pendingRequestCount === 1, 'the session is waiting with one pending request');
    r.expect(!fs.existsSync(path.join(w.repo, 'allow.txt')), 'the file does not exist while the request is open');
    await api('POST', `/api/sessions/${session.id}/requests/${first.id}`, { kind: 'permission', decision: 'allow' });
    let done = await settled(session.id);
    r.expect(done.phase === 'completed', `the turn completed after allowing (${done.phase})`);
    r.expect(fs.existsSync(path.join(w.repo, 'allow.txt')), 'allow.txt was created');

    await send(session.id, {
      text: 'Now use the Write tool to create deny.txt containing hello. If that is refused, do not try any other way, just reply REFUSED.',
    });
    const second = await until('a second permission request', () => mirror.requestFor(session.id));
    await api('POST', `/api/sessions/${session.id}/requests/${second.id}`, { kind: 'permission', decision: 'deny', message: 'Not this file.' });
    done = await settled(session.id);
    const items = await transcript(session.id);
    r.note(`transcript: ${items.map(describeItem).join(', ')}`);
    r.expect(!fs.existsSync(path.join(w.repo, 'deny.txt')), 'deny.txt was not created');
    r.expect(items.some((item) => item.kind === 'tool' && item.name === 'Write' && item.status === 'denied'), 'the refused call is marked denied in the transcript');
    r.expect(done.phase === 'completed', `the turn still completed after the denial (${done.phase})`);
  },

  /** 3. AskUserQuestion opens a question and the chosen answer reaches the model. */
  async question(r, w) {
    const session = await createSession(w.project.id, {
      prompt:
        'Use the AskUserQuestion tool to ask me which color I prefer, with exactly two options: Maroon and Teal. After I answer, reply with exactly: COLOR=<my answer>.',
      permissionMode: 'default',
    });
    const request = await until('a question', () => mirror.requestFor(session.id));
    r.expect(request.kind === 'question', `a question request opened (${request.kind})`);
    if (request.kind !== 'question') return;
    const question = request.questions[0];
    r.note(`question: "${question?.question}" options: ${question?.options.map((option) => option.label).join(', ')}`);
    const pick = question?.options.find((option) => /maroon/i.test(option.label))?.label ?? question?.options[0]?.label ?? 'Maroon';
    await api('POST', `/api/sessions/${session.id}/requests/${request.id}`, { kind: 'question', answers: { [question?.question ?? '']: pick } });
    const done = await settled(session.id);
    const items = await transcript(session.id);
    const tool = items.find((item) => item.kind === 'tool' && item.name === 'AskUserQuestion');
    r.note(`tool result: ${tool?.kind === 'tool' ? (tool.result ?? '').slice(0, 120) : 'missing'}`);
    r.expect(done.phase === 'completed', `phase is completed (${done.phase})`);
    r.expect(lastAnswer(items).includes(pick), `the model repeated the chosen answer (answer: "${lastAnswer(items).slice(0, 80).replace(/\n/g, ' ')}")`);
  },

  /** 4. Plan mode: the plan asks for approval, and approving lets the work continue. */
  async plan(r, w) {
    const session = await createSession(w.project.id, {
      prompt:
        'Plan how to add a file named planned.txt containing the word done. Keep the plan to two lines and present it with ExitPlanMode right away, without asking me anything. After I approve, create the file.',
      permissionMode: 'plan',
    });
    const request = await until('a plan request', () => mirror.requestFor(session.id), 240_000);
    r.expect(request.kind === 'plan', `a plan request opened (${request.kind})`);
    if (request.kind === 'plan') r.note(`plan: ${request.plan.slice(0, 200).replace(/\n/g, ' / ')}`);
    r.expect(!fs.existsSync(path.join(w.repo, 'planned.txt')), 'nothing was written while planning');
    await api('POST', `/api/sessions/${session.id}/requests/${request.id}`, { kind: 'plan', decision: 'approve' });
    // Approval continues in "accept edits", so the write goes through without another request.
    const done = await settled(session.id, 240_000);
    const items = await transcript(session.id);
    r.note(`transcript: ${items.map(describeItem).join(', ')}`);
    r.expect(done.phase === 'completed', `phase is completed (${done.phase}${done.lastError ? `, ${done.lastError}` : ''})`);
    r.expect(done.permissionMode === 'acceptEdits', `the session switched to accept edits (${done.permissionMode})`);
    r.expect(fs.existsSync(path.join(w.repo, 'planned.txt')), 'planned.txt was created after approval');
    r.expect(items.filter((item) => item.kind === 'notice' && item.code === 'permission_mode').length === 1, 'exactly one permission mode notice');
  },

  /** 5a. Interrupt stops a long turn. */
  async interrupt(r, w) {
    const session = await createSession(w.project.id, {
      prompt: 'Count from 1 to 400, one number per line, with no other text.',
      permissionMode: 'default',
    });
    await until('streamed text', () => (mirror.deltas.get(session.id) ?? 0) >= 3);
    const before = Date.now();
    await api('POST', `/api/sessions/${session.id}/interrupt`);
    r.note(`interrupt answered after ${Date.now() - before} ms`);
    r.expect(mirror.session(session.id).phase === 'idle', `phase is idle right after the interrupt (${mirror.session(session.id).phase})`);
    await sleep(4000);
    const items = await transcript(session.id);
    r.note(`transcript: ${items.map(describeItem).join(', ')}`);
    r.expect(mirror.session(session.id).phase === 'idle', `phase stays idle (${mirror.session(session.id).phase})`);
    r.expect(items.some((item) => item.kind === 'notice' && item.code === 'interrupted'), 'an interrupted notice was added');
    r.expect(!items.some((item) => item.kind === 'result'), 'the stopped turn left no result item');
    r.expect(!/\b400\b/.test(lastAnswer(items)), 'the count did not reach 400');
    r.expect(items.every((item) => item.kind !== 'assistant' || !item.streaming), 'no item is left streaming');
    r.expect(items.filter((item) => item.kind === 'assistant').length === 1, 'the cut-off answer is one item, not repeated');

    // The same process answers the next message.
    await send(session.id, { text: 'Reply with exactly: STILL HERE' });
    const done = await settled(session.id);
    r.expect(done.phase === 'completed', `the next message completed (${done.phase})`);
    r.expect(lastAnswer(await transcript(session.id)).includes('STILL HERE'), 'the session answered after the interrupt');
  },

  /** 5b. A message sent during a turn waits and is delivered when the turn ends. */
  async queue(r, w) {
    const session = await createSession(w.project.id, {
      prompt: 'Count from 1 to 60, one number per line, then write FIRST-DONE on the last line.',
      permissionMode: 'default',
    });
    await until('streamed text', () => (mirror.deltas.get(session.id) ?? 0) >= 2);
    const answer = await send(session.id, { text: 'Reply with exactly: SECOND-DONE' });
    r.expect(answer.queued === true, 'the message sent during the turn was queued');
    r.expect(mirror.session(session.id).queue.length === 1 || (await until('the queue', () => mirror.session(session.id).queue.length === 1, 3000)), 'the session shows one queued message');
    await until('both turns', () => mirror.session(session.id).queue.length === 0 && mirror.session(session.id).phase === 'completed', 240_000);
    const items = await transcript(session.id);
    r.note(`transcript: ${items.map(describeItem).join(', ')}`);
    const users = items.filter((item) => item.kind === 'user');
    const results = items.filter((item) => item.kind === 'result');
    r.expect(users.length === 2 && results.length === 2, `two user messages and two results (${users.length}, ${results.length})`);
    const firstResult = items.findIndex((item) => item.kind === 'result');
    const secondUser = items.findIndex((item) => item.kind === 'user' && item.text.includes('SECOND-DONE'));
    r.expect(secondUser > firstResult, 'the queued message appears after the first turn ended');
    r.expect(lastAnswer(items).includes('SECOND-DONE'), 'the queued message was answered');
    r.expect(items.some((item) => item.kind === 'assistant' && item.text.includes('FIRST-DONE')), 'the first turn ran to its end');
    r.note(`phases seen on the socket: ${(mirror.phases.get(session.id) ?? []).join(' > ')}`);
  },

  /** What `delivery: "now"` does in the middle of a turn. */
  async now(r, w) {
    const session = await createSession(w.project.id, {
      prompt: 'Count from 1 to 400, one number per line, with no other text.',
      permissionMode: 'default',
    });
    await until('streamed text', () => (mirror.deltas.get(session.id) ?? 0) >= 3);
    const answer = await send(session.id, { text: 'Stop counting. Reply with exactly: SWITCHED', delivery: 'now' });
    r.expect(answer.queued === false, 'the message was not queued');
    await until('the new turn', () => mirror.session(session.id).phase === 'completed', 240_000);
    const items = await transcript(session.id);
    r.note(`transcript: ${items.map(describeItem).join(', ')}`);
    r.note(`phases seen on the socket: ${(mirror.phases.get(session.id) ?? []).join(' > ')}`);
    const counting = items.find((item) => item.kind === 'assistant');
    r.expect(counting?.kind === 'assistant' && !/\b400\b/.test(counting.text), 'the running turn was cut short');
    r.expect(lastAnswer(items).includes('SWITCHED'), 'the new message was answered');
    r.expect(items.filter((item) => item.kind === 'result').length === 1, 'only the new turn has a result item');
    r.expect(!(mirror.phases.get(session.id) ?? []).includes('error'), 'the cut-short turn was not shown as an error');
  },

  /** 5c. After the process is gone the conversation resumes with the same id and its context. */
  async resume(r, w) {
    const session = await createSession(w.project.id, {
      prompt: 'Remember this number for later: 48213. Reply with exactly: OK',
      permissionMode: 'default',
    });
    const first = await settled(session.id);
    r.expect(first.phase === 'completed' && Boolean(first.claudeSessionId), 'the first turn completed and has a Claude Code session id');
    const claudeSessionId = first.claudeSessionId;

    // Restarting the daemon ends the Claude Code process for certain.
    mirror.close();
    await stopDaemon();
    await startDaemon(w.dataDir);
    await mirror.connect();
    mirror.subscribe(session.id);
    r.expect(mirror.session(session.id).claudeSessionId === claudeSessionId, 'the session survived the restart with its Claude Code session id');

    await send(session.id, { text: 'Which number did I ask you to remember? Reply with just the number.' });
    const done = await settled(session.id);
    const items = await transcript(session.id);
    const inits = items.filter((item) => item.kind === 'notice' && item.code === 'init');
    r.note(`init notices: ${inits.map((item) => (item.kind === 'notice' ? item.text.split(' · ')[0] : '')).join(' | ')}`);
    r.expect(done.phase === 'completed', `phase is completed (${done.phase}${done.lastError ? `, ${done.lastError}` : ''})`);
    r.expect(done.claudeSessionId === claudeSessionId, 'the Claude Code session id is unchanged');
    r.expect(lastAnswer(items).includes('48213'), `the context was kept (answer: "${lastAnswer(items).slice(0, 60).replace(/\n/g, ' ')}")`);
    r.expect(done.usage.turns >= 2 && done.usage.costUsd > first.usage.costUsd, `usage kept adding up across the restart (turns ${done.usage.turns})`);

    const other = await api<{ claudeSessionId: string }[]>('GET', `/api/claude/importable?projectId=${w.project.id}`);
    r.expect(!other.some((entry) => entry.claudeSessionId === claudeSessionId), 'a conversation used by a Pod session is not offered for import');
  },

  /** Stopping the daemon ends its Claude Code processes, and the next start tidies up what was running. */
  async restart(r, w) {
    const waiting = await createSession(w.project.id, {
      prompt: 'Use the Write tool to create restart.txt containing hello. Do not use Bash.',
      permissionMode: 'default',
    });
    await until('a permission request', () => mirror.requestFor(waiting.id));
    // Started second, so it is certainly still counting when the daemon goes down.
    const running = await createSession(w.project.id, {
      prompt: 'Count from 1 to 400, one number per line, with no other text.',
      permissionMode: 'default',
    });
    await until('streamed text', () => (mirror.deltas.get(running.id) ?? 0) >= 3);
    r.expect(mirror.session(running.id).phase === 'running' && mirror.session(waiting.id).phase === 'waiting', 'one session is running and one is waiting when the daemon is stopped');
    const daemonPid = daemon?.pid ?? 0;
    const children = (await run('pgrep', ['-P', String(daemonPid)])).stdout.split('\n').filter(Boolean);
    r.expect(children.length >= 2, `the daemon has a child process per live session (${children.length} children)`);

    mirror.close();
    await stopDaemon();
    const stoppedAt = Date.now();
    const alive = async () => (await run('ps', ['-o', 'pid=', '-p', children.join(',')])).stdout.split('\n').filter((line) => line.trim() !== '');
    let left = await alive();
    while (left.length > 0 && Date.now() - stoppedAt < 15_000) {
      await sleep(100);
      left = await alive();
    }
    r.expect(left.length === 0, `every child process ended with the daemon (${left.length} left, checked for ${Date.now() - stoppedAt} ms; pids ${children.join(', ')})`);

    await startDaemon(w.dataDir);
    await mirror.connect();
    for (const [label, id] of [
      ['the running session', running.id],
      ['the waiting session', waiting.id],
    ] as const) {
      const session = mirror.session(id);
      const items = await transcript(id);
      r.expect(session.phase === 'error' && session.pendingRequestCount === 0 && session.activity === null, `${label} is failed after the restart (${session.phase})`);
      r.expect(
        items.some((item) => item.kind === 'notice' && item.code === 'interrupted' && item.text === 'Interrupted by a restart'),
        `${label} has the "Interrupted by a restart" notice`,
      );
      r.expect(items.every((item) => (item.kind !== 'assistant' && item.kind !== 'thinking') || !item.streaming), `${label} has no item left streaming`);
      r.expect(items.every((item) => item.kind !== 'tool' || item.status !== 'running'), `${label} has no tool left running`);
    }
    r.expect(![...mirror.requests.values()].some((request) => request.sessionId === waiting.id), 'the open request is gone');
    r.expect(!fs.existsSync(path.join(w.repo, 'restart.txt')), 'the unanswered write did not happen');

    mirror.subscribe(running.id);
    await send(running.id, { text: 'Reply with exactly: BACK' });
    const done = await settled(running.id);
    r.expect(done.phase === 'completed' && lastAnswer(await transcript(running.id)).includes('BACK'), 'the session works again after the restart');
  },

  /** 5d. A quiet process is closed and the next message brings the conversation back with `resume`. */
  async idle(r, w) {
    const t = await createTestApp([createClaudeModule({ idleMs: 2000 })]);
    try {
      Object.assign(t.ctx.env, await resolveUserEnv());
      const now = Date.now();
      t.ctx.db.projects.upsert({
        id: 'prj_idle',
        name: 'idle',
        path: w.repo,
        isGitRepo: true,
        defaultBranch: 'main',
        createdAt: now,
        lastActivityAt: now,
        collapsed: false,
        showAll: false,
        defaultModel: null,
        defaultEffort: null,
        defaultPermissionMode: null,
        isAutomation: false,
        isChats: false,
        setupScript: null,
        checkCommand: null,
        copyOnCreate: [],
      });
      t.ctx.db.workspaces.upsert({
        id: 'wsp_idle',
        projectId: 'prj_idle',
        name: 'main',
        kind: 'main',
        path: w.repo,
        branch: 'main',
        baseBranch: null,
        createdAt: now,
        archivedAt: null,
        git: null,
        setup: { state: 'none' },
      });
      const manager = managerOf(t.ctx);
      // The count of live Claude Code processes is not part of any API, so this check looks inside.
      const live = () => (manager as unknown as { runtimes: Map<string, unknown> }).runtimes.size;
      const phase = (id: string) => t.ctx.db.sessions.require(id).phase;
      const finished = (id: string) => until(`session ${id} to finish`, () => !['running', 'waiting'].includes(phase(id)));

      const created = await t.call<Session>('POST', '/api/sessions', {
        projectId: 'prj_idle',
        workspaceId: 'wsp_idle',
        model: MODEL,
        permissionMode: 'default',
        prompt: 'Remember this number for later: 73094. Reply with exactly: OK',
      });
      r.expect(created.status === 200, `the session was created (status ${created.status})`);
      const id = created.body.id;
      await finished(id);
      const first = t.ctx.db.sessions.require(id);
      r.expect(first.phase === 'completed' && Boolean(first.claudeSessionId), 'the first turn completed');
      r.expect(live() === 1, `one Claude Code process is alive after the turn (${live()})`);

      const closedAfter = Date.now();
      await until('the quiet process to be closed', () => live() === 0, 20_000);
      r.note(`the process was closed ${Date.now() - closedAfter} ms after the turn ended (quiet time set to 2000 ms)`);
      r.expect(t.ctx.db.sessions.require(id).phase === 'completed', 'closing the process did not change the session phase');

      const sent = await t.call<{ queued: boolean }>('POST', `/api/sessions/${id}/messages`, { text: 'Which number did I ask you to remember? Reply with just the number.' });
      r.expect(sent.status === 200 && sent.body.queued === false, 'the next message was accepted right away');
      await finished(id);
      const done = t.ctx.db.sessions.require(id);
      const items = t.ctx.db.transcripts.all(id);
      const inits = items.filter((item) => item.kind === 'notice' && item.code === 'init');
      r.note(`init notices: ${inits.map((item) => (item.kind === 'notice' ? item.text.split(' · ')[0] : '')).join(' | ')}`);
      r.expect(done.phase === 'completed', `phase is completed (${done.phase}${done.lastError ? `, ${done.lastError}` : ''})`);
      r.expect(inits.length === 2, 'a second process was started for the conversation');
      r.expect(done.claudeSessionId === first.claudeSessionId, 'the Claude Code session id is unchanged');
      r.expect(lastAnswer(items).includes('73094'), `the context was kept (answer: "${lastAnswer(items).slice(0, 60).replace(/\n/g, ' ')}")`);
      r.expect(done.usage.turns === 2 && done.usage.costUsd > first.usage.costUsd, `usage kept adding up (turns ${done.usage.turns})`);
    } finally {
      await t.close();
    }
  },

  /** A mode change reaches the live process: after switching to accept edits a write is not asked about. */
  async mode(r, w) {
    const session = await createSession(w.project.id, { prompt: 'Reply with exactly: READY', permissionMode: 'default' });
    await settled(session.id);
    const patched = await api<Session>('PATCH', `/api/sessions/${session.id}`, { permissionMode: 'acceptEdits', effort: 'low' });
    r.expect(patched.permissionMode === 'acceptEdits', 'the session record shows accept edits');
    const opened = () => mirror.events.filter((event) => event.type === 'request.open' && event.request.sessionId === session.id).length;
    await send(session.id, { text: 'Use the Write tool to create mode.txt containing ok. Do not use Bash.' });
    const done = await settled(session.id);
    const items = await transcript(session.id);
    r.note(`transcript: ${items.map(describeItem).join(', ')}`);
    r.expect(done.phase === 'completed', `phase is completed (${done.phase}${done.lastError ? `, ${done.lastError}` : ''})`);
    r.expect(opened() === 0, 'no permission request was opened for the write');
    r.expect(fs.existsSync(path.join(w.repo, 'mode.txt')), 'mode.txt was created');
    r.expect(items.some((item) => item.kind === 'notice' && item.code === 'permission_mode'), 'the mode change is noted in the transcript');
    r.expect(w.project.id !== '' && (await api<Snapshot>('GET', '/api/state')).projects.find((p) => p.id === w.project.id)?.defaultPermissionMode === 'acceptEdits', 'the project remembers the chosen mode');
  },

  /** Subagent output is nested under the Agent call and counted while it runs. */
  async subagent(r, w) {
    const session = await createSession(w.project.id, {
      prompt:
        'Start one general-purpose subagent with the Agent tool (also known as Task) and give it exactly this prompt: "Reply with exactly: NESTED-OK". You must really start the subagent. Then tell me what it answered.',
      permissionMode: 'default',
    });
    const allowed = await settledAllowing(session.id, 240_000);
    const done = mirror.session(session.id);
    const items = await transcript(session.id);
    r.note(`transcript: ${items.map((item) => `${item.parentToolUseId ? '  nested ' : ''}${describeItem(item)}`).join(', ')}`);
    if (allowed.length > 0) r.note(`requests allowed on the way: ${allowed.join(' | ')}`);
    const call = items.find((item) => item.kind === 'tool' && (item.name === 'Task' || item.name === 'Agent'));
    if (!call) {
      for (const item of items) {
        if (item.kind === 'tool') r.note(`tool ${item.name}: ${item.summary} = ${(item.result ?? '').slice(0, 300).replace(/\n/g, ' ')}`);
      }
      r.note(`answer: "${lastAnswer(items).slice(0, 400).replace(/\n/g, ' ')}"`);
    }
    r.expect(call?.kind === 'tool', `an agent call is in the transcript (${call?.kind === 'tool' ? call.summary : 'missing'})`);
    if (call?.kind !== 'tool') return;
    r.expect(call.status === 'done', `the agent call finished (${call.status})`);
    const nested = items.filter((item) => item.parentToolUseId === call.toolUseId);
    r.expect(nested.length > 0, `subagent items are nested under the call (${nested.map(describeItem).join(', ')})`);
    r.expect((mirror.maxSubagents.get(session.id) ?? 0) >= 1, `the subagent count went up while it ran (max ${mirror.maxSubagents.get(session.id) ?? 0})`);
    r.expect(done.subagentCount === 0, `the subagent count is back to zero (${done.subagentCount})`);
    r.expect(done.phase === 'completed', `phase is completed (${done.phase})`);
    r.expect(lastAnswer(items).includes('NESTED-OK'), `the answer reports the subagent (answer: "${lastAnswer(items).slice(0, 80).replace(/\n/g, ' ')}")`);
  },

  /** An image goes in as an image block; another file is stored and read by path. */
  async attachment(r, w) {
    const session = await createSession(w.project.id, { permissionMode: 'default' });
    r.expect(session.phase === 'idle' && session.title === 'New session', 'a session without a prompt starts idle');
    await send(session.id, {
      text: 'Two things are attached: an image and a text file. Read the text file, then reply with exactly: COLOR=<the color of the image> WORD=<the code word in the text file>',
      attachments: [
        { id: 'a1', kind: 'image', name: 'swatch.png', mediaType: 'image/png', data: solidPng(32, [220, 20, 20]).toString('base64'), size: 0 },
        { id: 'a2', kind: 'file', name: 'note.txt', mediaType: 'text/plain', data: Buffer.from('The code word is HERON-9.\n').toString('base64'), size: 0 },
      ],
    });
    const allowed = await settledAllowing(session.id);
    const done = mirror.session(session.id);
    const items = await transcript(session.id);
    r.note(`transcript: ${items.map(describeItem).join(', ')}`);
    r.note(`requests allowed on the way: ${allowed.map((summary) => summary.replace(/\/\S*\//, '.../')).join(' | ') || 'none'}`);
    const reads = items.filter((item) => item.kind === 'tool' && item.name === 'Read');
    r.expect(reads.length === 1 && reads[0]?.kind === 'tool' && reads[0].summary.includes('note.txt'), 'only the text file was read from disk: the image went in with the message');
    const user = items.find((item) => item.kind === 'user');
    const stored = user?.kind === 'user' ? user.attachments : [];
    r.expect(stored.length === 2 && stored.every((attachment) => attachment.data === undefined), 'the transcript keeps both attachments without their bytes');
    r.expect(
      stored.every((attachment) => attachment.path?.startsWith(path.join(w.dataDir, 'attachments', session.id)) && fs.existsSync(attachment.path)),
      'both were written under the data directory',
    );
    r.expect(done.phase === 'completed', `phase is completed (${done.phase}${done.lastError ? `, ${done.lastError}` : ''})`);
    const answer = lastAnswer(items);
    r.expect(/red/i.test(answer), `the model saw the image (answer: "${answer.slice(0, 80).replace(/\n/g, ' ')}")`);
    r.expect(answer.includes('HERON-9'), 'the model read the attached file from its path');
    r.expect(mirror.session(session.id).title !== 'New session', `the session took its title from the first message ("${mirror.session(session.id).title}")`);
  },

  /** A conversation Pod no longer manages can be adopted again, with its history and its context. */
  async import(r, w) {
    const original = await createSession(w.project.id, { prompt: 'Remember this number for later: 61527. Reply with exactly: OK', permissionMode: 'default' });
    const first = await settled(original.id);
    const claudeSessionId = first.claudeSessionId as string;
    r.expect(Boolean(claudeSessionId), 'the conversation has a Claude Code session id');
    await api('DELETE', `/api/sessions/${original.id}`);
    r.expect(!mirror.sessions.has(original.id), 'the Pod session was deleted');
    const transcriptFiles = await realSdk.listSessions(w.repo);
    r.expect(transcriptFiles.some((entry) => entry.sessionId === claudeSessionId), "Claude Code's own conversation file is still there after the delete");

    const offered = await api<{ claudeSessionId: string; summary: string; firstPrompt: string | null }[]>('GET', `/api/claude/importable?projectId=${w.project.id}`);
    const entry = offered.find((candidate) => candidate.claudeSessionId === claudeSessionId);
    r.expect(Boolean(entry), `the conversation is offered for import (${offered.length} offered, summary "${entry?.summary}")`);

    // Claude Code writes an answer to its conversation file a moment after the turn ends.
    await until('the answer in the conversation file', async_(() => realSdk.sessionMessages(claudeSessionId, w.repo).then((stored) => stored.length >= 2)), 10_000);
    const adopted = await createSession(w.project.id, { resumeClaudeSessionId: claudeSessionId });
    const history = await transcript(adopted.id);
    r.note(`imported transcript: ${history.map(describeItem).join(', ')}`);
    r.expect(adopted.origin === 'imported' && adopted.claudeSessionId === claudeSessionId && adopted.phase === 'idle', 'the adopted session is idle, marked imported, with the same id');
    r.expect(history.some((item) => item.kind === 'user' && item.text.includes('61527')), 'the earlier user message is in the transcript');
    r.expect(history.some((item) => item.kind === 'assistant' && item.text.includes('OK')), 'the earlier answer is in the transcript');
    r.note(`title: "${adopted.title}"`);

    await send(adopted.id, { text: 'Which number did I ask you to remember? Reply with just the number.' });
    const done = await settled(adopted.id);
    r.expect(done.phase === 'completed', `phase is completed (${done.phase}${done.lastError ? `, ${done.lastError}` : ''})`);
    r.expect(done.claudeSessionId === claudeSessionId, 'the Claude Code session id is unchanged');
    r.expect(lastAnswer(await transcript(adopted.id)).includes('61527'), 'the adopted session kept its context');
  },

  /** Models, account, one-shot. */
  async catalog(r, w) {
    const models = await api<ModelInfo[]>('GET', '/api/claude/models');
    r.note(`models: ${models.map((model) => `${model.id} [${model.efforts.join('/') || 'no effort'}]`).join(', ')}`);
    r.expect(models.length > 0 && models.some((model) => model.isDefault), 'the model list has a default entry');
    r.expect(fs.existsSync(path.join(w.dataDir, 'models-cache.json')), 'the model list was cached on disk');
    const account = await api<AccountInfo>('GET', '/api/claude/account');
    r.note(
      `account: email ${account.email ? 'present' : 'missing'}, subscription ${account.subscriptionType ?? 'unknown'}, auth ${account.authSource}, rate limit ${account.rateLimit ? `${account.rateLimit.status} ${account.rateLimit.utilization}` : 'none yet'}`,
    );
    r.expect(Boolean(account.email) && account.authSource !== null, 'the account is known');

    const env = await resolveUserEnv();
    const claude = await detectClaude(env);
    r.expect(claude.found && Boolean(claude.path), `Claude Code found, version ${claude.version}`);
    const started = Date.now();
    const controller = new AbortController();
    const text = await realSdk.oneShot({
      cwd: w.repo,
      env,
      executable: claude.path as string,
      prompt: 'Reply with exactly: ONE-SHOT',
      model: MODEL,
      signal: controller.signal,
    });
    r.expect(text.includes('ONE-SHOT'), `one-shot answered in ${Date.now() - started} ms: "${text.slice(0, 60)}"`);
    const listed = await realSdk.listSessions(w.repo);
    r.note(`Claude Code conversations on disk for the repository: ${listed.length}`);
  },
};

// ---------------------------------------------------------------------------

async function main(): Promise<void> {
  const dataDir = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'pod-live-home-')));
  const repo = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'pod-live-repo-')));
  const git = (args: string[]) => run('git', args, { cwd: repo });
  await git(['init', '-b', 'main']);
  await git(['config', 'user.email', 'test@example.com']);
  await git(['config', 'user.name', 'Pod Live Check']);
  await git(['config', 'commit.gpgsign', 'false']);
  fs.writeFileSync(path.join(repo, 'README.md'), '# Live check\n');
  fs.writeFileSync(path.join(repo, 'CLAUDE.md'), `# Notes\n\nThe project code word is ${CODE_WORD}.\n`);
  await git(['add', '-A']);
  await git(['commit', '-m', 'init']);

  let failed = false;
  try {
    await startDaemon(dataDir);
    await mirror.connect();
    const project = await api<Project>('POST', '/api/projects', { path: repo });
    say(`project ${project.id} registered through the real project routes`);
    const world: World = { project, repo, dataDir };

    for (const name of checks) {
      const report = new Report(name);
      say(`--- ${name}`);
      try {
        await run_[name](report, world);
        outcomes.push({ name, ok: true, observed: report.observed });
      } catch (err) {
        failed = true;
        report.note(`FAILED: ${(err as Error).message}`);
        outcomes.push({ name, ok: false, observed: report.observed });
        // Leave nothing running or waiting behind for the next check.
        for (const session of mirror.sessions.values()) {
          if (session.phase === 'running' || session.phase === 'waiting') {
            await api('POST', `/api/sessions/${session.id}/interrupt`).catch(() => undefined);
          }
        }
      }
    }
  } finally {
    mirror.close();
    await stopDaemon();
    const problems = daemonLog.split('\n').filter((line) => / (ERROR|WARN) /.test(line));
    say(`daemon log: ${problems.length} warning or error lines`);
    for (const line of problems.slice(0, 20)) say(`  ${line.slice(0, 300)}`);
    if (process.env.POD_LIVE_KEEP === '1') {
      say(`kept ${dataDir} and ${repo}`);
    } else {
      fs.rmSync(dataDir, { recursive: true, force: true });
      fs.rmSync(repo, { recursive: true, force: true });
    }
  }

  console.log('\nSummary');
  for (const outcome of outcomes) console.log(`  ${outcome.ok ? 'PASS' : 'FAIL'}  ${outcome.name}`);
  process.exit(failed || outcomes.length === 0 ? 1 : 0);
}

main().catch(async (err) => {
  console.error(err);
  await stopDaemon();
  process.exit(1);
});
