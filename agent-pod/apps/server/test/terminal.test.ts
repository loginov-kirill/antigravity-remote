import fs from 'node:fs';
import type { AddressInfo } from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { afterEach, describe, expect, it, vi } from 'vitest';
import WebSocket from 'ws';
import {
  WS_TERMINAL_PATH,
  type ApiError,
  type Project,
  type ServerEvent,
  type Session,
  type TerminalClientFrame,
  type TerminalInfo,
  type TerminalServerFrame,
  type Workspace,
} from '@pod/protocol';
import { terminalModule } from '../src/modules/terminal/index.ts';
import { createTestApp, type TestApp } from './helpers.ts';

type ReadyFrame = Extract<TerminalServerFrame, { type: 'ready' }>;
type ExitFrame = Extract<TerminalServerFrame, { type: 'exit' }>;

let t: TestApp | null = null;
let counter = 0;
const tempDirs: string[] = [];
const sockets: WebSocket[] = [];

afterEach(async () => {
  for (const socket of sockets.splice(0)) socket.terminate();
  await t?.close();
  t = null;
  for (const dir of tempDirs.splice(0)) fs.rmSync(dir, { recursive: true, force: true });
});

function tempDir(prefix: string): string {
  const dir = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), prefix)));
  tempDirs.push(dir);
  return dir;
}

/** Point the shell at /bin/sh with an empty home, so no personal profile runs. */
function useHermeticShell(app: TestApp): void {
  app.ctx.env.SHELL = '/bin/sh';
  // No prompt: a line typed before the shell is ready is echoed first, and the
  // prompt would then land in front of its output.
  app.ctx.env.PS1 = '';
  app.ctx.env.HOME = tempDir('pod-term-home-');
}

async function listen(app: TestApp): Promise<number> {
  await app.app.listen({ port: 0, host: '127.0.0.1' });
  return (app.app.server.address() as AddressInfo).port;
}

async function boot(): Promise<{ app: TestApp; port: number }> {
  const app = await createTestApp([terminalModule]);
  t = app;
  useHermeticShell(app);
  return { app, port: await listen(app) };
}

function addWorkspace(app: TestApp): Workspace {
  const n = ++counter;
  const dir = tempDir('pod-term-ws-');
  const now = Date.now();
  const project: Project = {
    id: `prj_term${n}`,
    name: `project-${n}`,
    path: dir,
    isGitRepo: false,
    defaultBranch: null,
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
  };
  app.ctx.db.projects.upsert(project);
  return app.ctx.db.workspaces.upsert({
    id: `wsp_term${n}`,
    projectId: project.id,
    name: 'main',
    kind: 'main',
    path: dir,
    branch: null,
    baseBranch: null,
    createdAt: now,
    archivedAt: null,
    git: null,
    setup: { state: 'none' },
  });
}

function addSession(app: TestApp, workspace: Workspace, claudeSessionId: string | null): Session {
  const now = Date.now();
  return app.ctx.db.sessions.upsert({
    id: `ses_term${++counter}`,
    projectId: workspace.projectId,
    workspaceId: workspace.id,
    title: 'Terminal test',
    titleSource: 'auto',
    claudeSessionId,
    phase: 'idle',
    activity: null,
    subagentCount: 0,
    pendingRequestCount: 0,
    label: null,
    labelUpdatedAt: 0,
    pinned: false,
    archived: false,
    model: null,
    effort: null,
    permissionMode: 'default',
    origin: 'user',
    automationId: null,
    createdAt: now,
    updatedAt: now,
    completedAt: null,
    usage: {
      inputTokens: 0,
      outputTokens: 0,
      cacheReadTokens: 0,
      cacheCreationTokens: 0,
      costUsd: 0,
      turns: 0,
      contextFill: null,
    },
    queue: [],
    lastAnswerPreview: null,
    lastError: null,
    transcriptLength: 0,
  });
}

async function createTerminal(app: TestApp, workspace: Workspace, extra: object = {}): Promise<TerminalInfo> {
  const res = await app.call<TerminalInfo>('POST', `/api/workspaces/${workspace.id}/terminals`, {
    cols: 80,
    rows: 24,
    ...extra,
  });
  expect(res.status).toBe(200);
  return res.body;
}

async function until<T>(read: () => T | null | undefined | false, what: string, timeoutMs = 10_000): Promise<T> {
  const deadline = Date.now() + timeoutMs;
  for (;;) {
    const value = read();
    if (value) return value;
    if (Date.now() > deadline) throw new Error(`Timed out waiting for ${what}`);
    await new Promise((resolve) => setTimeout(resolve, 15));
  }
}

function isAlive(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
}

class TermClient {
  readonly frames: TerminalServerFrame[] = [];
  /** Everything received in `output` frames, in order. */
  output = '';
  closeCode: number | null = null;

  constructor(readonly socket: WebSocket) {
    socket.on('message', (raw) => {
      const frame = JSON.parse(raw.toString()) as TerminalServerFrame;
      this.frames.push(frame);
      if (frame.type === 'output') this.output += frame.data;
    });
    socket.on('close', (code) => {
      this.closeCode = code;
    });
    socket.on('error', () => {});
  }

  send(frame: TerminalClientFrame): void {
    this.socket.send(JSON.stringify(frame));
  }

  type(text: string): void {
    this.send({ type: 'input', data: text });
  }

  ready(): Promise<ReadyFrame> {
    return until(() => this.frames.find((f): f is ReadyFrame => f.type === 'ready'), 'the ready frame');
  }

  exit(): Promise<ExitFrame> {
    return until(() => this.frames.find((f): f is ExitFrame => f.type === 'exit'), 'the exit frame');
  }

  sees(pattern: RegExp): Promise<RegExpExecArray> {
    return until(() => pattern.exec(this.output), `output matching ${pattern}`);
  }

  closed(): Promise<number> {
    return until(() => this.closeCode, 'the socket to close');
  }

  /** The pid of the shell on the other end, printed by the shell itself. */
  async shellPid(): Promise<number> {
    await this.ready();
    this.type('echo pid:$$\n');
    return Number((await this.sees(/pid:(\d+)/))[1]);
  }
}

/** Open a terminal socket and send `firstFrame` as soon as it is connected. */
function connect(port: number, id: string, firstFrame: unknown, query = ''): TermClient {
  const socket = new WebSocket(`ws://127.0.0.1:${port}${WS_TERMINAL_PATH}/${id}${query}`);
  sockets.push(socket);
  socket.on('open', () => socket.send(JSON.stringify(firstFrame)));
  return new TermClient(socket);
}

function attach(app: TestApp, port: number, id: string): TermClient {
  return connect(port, id, { type: 'auth', token: app.ctx.auth.token });
}

describe('terminal routes', () => {
  it('creates, lists and deletes terminals', async () => {
    const { app } = await boot();
    const workspace = addWorkspace(app);
    const events: ServerEvent[] = [];
    app.ctx.bus.on((event) => events.push(event));

    const first = await createTerminal(app, workspace, { cols: 100, rows: 30 });
    expect(first.id).toMatch(/^trm_/);
    expect(first).toMatchObject({
      workspaceId: workspace.id,
      title: 'sh',
      kind: 'shell',
      sessionId: null,
      cols: 100,
      rows: 30,
      exited: false,
      exitCode: null,
    });
    expect(events).toContainEqual({ type: 'terminal.upsert', terminal: first });

    // Sizes outside the sane range are clamped, and a second shell gets a number.
    const second = await createTerminal(app, workspace, { cols: 100_000, rows: 0 });
    expect(second).toMatchObject({ title: 'sh 2', cols: 500, rows: 3 });

    const listed = await app.call<TerminalInfo[]>('GET', '/api/terminals');
    expect(listed.status).toBe(200);
    expect(listed.body).toEqual([first, second]);
    expect(app.ctx.services.terminals.list()).toEqual([first, second]);

    const removed = await app.call('DELETE', `/api/terminals/${first.id}`);
    expect(removed.status).toBe(200);
    expect(removed.body).toEqual({ ok: true });
    expect(events).toContainEqual({ type: 'terminal.remove', id: first.id });
    expect((await app.call<TerminalInfo[]>('GET', '/api/terminals')).body).toEqual([second]);

    // The freed name is handed out again.
    expect((await createTerminal(app, workspace)).title).toBe('sh');

    expect((await app.call('DELETE', `/api/terminals/${first.id}`)).status).toBe(404);
  });

  it('rejects bad requests', async () => {
    const { app } = await boot();
    const workspace = addWorkspace(app);
    const url = `/api/workspaces/${workspace.id}/terminals`;

    expect((await app.call('POST', '/api/workspaces/wsp_missing/terminals', { cols: 80, rows: 24 })).status).toBe(404);
    expect((await app.call('POST', url, { cols: 'wide', rows: 24 })).status).toBe(400);
    expect((await app.call('POST', url, { rows: 24 })).status).toBe(400);
    expect((await app.call('POST', url, { cols: 80, rows: 24, kind: 'tmux' })).status).toBe(400);
    expect(app.ctx.services.terminals.list()).toEqual([]);

    // A workspace whose folder is gone cannot host a shell.
    fs.rmSync(workspace.path, { recursive: true, force: true });
    const gone = await app.call<ApiError>('POST', url, { cols: 80, rows: 24 });
    expect(gone.status).toBe(409);
    expect(gone.body.error.code).toBe('workspace_missing');
  });

  it('needs the pairing token like every other API route', async () => {
    const { app } = await boot();
    const res = await app.app.inject({ method: 'GET', url: '/api/terminals', headers: { host: '127.0.0.1' } });
    expect(res.statusCode).toBe(401);
  });
});

describe('terminal WebSocket', () => {
  it('runs a shell session shared by several clients', async () => {
    const { app, port } = await boot();
    const workspace = addWorkspace(app);
    const events: ServerEvent[] = [];
    app.ctx.bus.on((event) => events.push(event));
    const terminal = await createTerminal(app, workspace);

    const desktop = attach(app, port, terminal.id);
    const ready = await desktop.ready();
    expect(ready.terminal).toEqual(terminal);
    expect(typeof ready.scrollback).toBe('string');

    // The echoed command line has "echo " in front, only real output starts a line.
    desktop.type('echo pod-term-ok\n');
    await desktop.sees(/\npod-term-ok\r?\n/);

    // The shell runs in the workspace folder with the Pod variables set.
    desktop.type('echo "cwd=$(pwd) term=$TERM color=$COLORTERM ws=$POD_WORKSPACE_ID id=$POD_TERMINAL_ID"\n');
    const where = await desktop.sees(/\ncwd=(\S+) term=(\S+) color=(\S+) ws=(\S+) id=(\S+)\r?\n/);
    expect(where.slice(1)).toEqual([workspace.path, 'xterm-256color', 'truecolor', workspace.id, terminal.id]);

    // Resize: the pty follows and the new size is broadcast.
    desktop.send({ type: 'resize', cols: 132, rows: 40 });
    await until(
      () => events.find((e) => e.type === 'terminal.upsert' && e.terminal.cols === 132 && e.terminal.rows === 40),
      'the resize broadcast',
    );
    desktop.type('stty size\n');
    await desktop.sees(/\n40 132\r?\n/);
    expect(app.ctx.services.terminals.list()[0]).toMatchObject({ cols: 132, rows: 40 });

    // A second client gets what happened so far, then the same live output.
    const phone = attach(app, port, terminal.id);
    const phoneReady = await phone.ready();
    expect(phoneReady.terminal).toMatchObject({ id: terminal.id, cols: 132, rows: 40 });
    expect(phoneReady.scrollback).toMatch(/\npod-term-ok\r?\n/);
    expect(phoneReady.scrollback).toMatch(/\n40 132\r?\n/);

    phone.type('echo shared-$((20 + 3))\n');
    await phone.sees(/\nshared-23\r?\n/);
    await desktop.sees(/\nshared-23\r?\n/);
    expect(phone.output).not.toContain('pod-term-ok');

    // The last resize wins, whoever sends it.
    phone.send({ type: 'resize', cols: 60, rows: 20 });
    desktop.type('\n');
    await until(() => app.ctx.services.terminals.list()[0]?.cols === 60, 'the second resize');

    // A client leaving does not end the shell.
    const pid = await desktop.shellPid();
    desktop.socket.close();
    await desktop.closed();
    await new Promise((resolve) => setTimeout(resolve, 150));
    expect(isAlive(pid)).toBe(true);
    expect(app.ctx.services.terminals.list()[0]).toMatchObject({ id: terminal.id, exited: false });
    phone.type('echo still-$((1 + 1))\n');
    await phone.sees(/\nstill-2\r?\n/);

    // Exit: clients are told, the record stays with its scrollback.
    phone.type('exit 3\n');
    expect(await phone.exit()).toEqual({ type: 'exit', exitCode: 3 });
    const afterExit = app.ctx.services.terminals.list();
    expect(afterExit).toHaveLength(1);
    expect(afterExit[0]).toMatchObject({ id: terminal.id, exited: true, exitCode: 3 });
    expect(events).toContainEqual({ type: 'terminal.upsert', terminal: afterExit[0] });
    expect(isAlive(pid)).toBe(false);

    const late = attach(app, port, terminal.id);
    const lateReady = await late.ready();
    expect(lateReady.terminal).toMatchObject({ exited: true, exitCode: 3 });
    expect(lateReady.scrollback).toMatch(/\nstill-2\r?\n/);
    expect(await late.exit()).toEqual({ type: 'exit', exitCode: 3 });

    // Removing the terminal hangs up on whoever is still attached.
    expect((await app.call('DELETE', `/api/terminals/${terminal.id}`)).status).toBe(200);
    expect(await late.closed()).toBe(1000);
    expect(await phone.closed()).toBe(1000);
  }, 30_000);

  it('does not lose frames sent right behind the auth frame', async () => {
    const { app, port } = await boot();
    const terminal = await createTerminal(app, addWorkspace(app));
    const socket = new WebSocket(`ws://127.0.0.1:${port}${WS_TERMINAL_PATH}/${terminal.id}`);
    sockets.push(socket);
    const client = new TermClient(socket);
    socket.on('open', () => {
      socket.send(JSON.stringify({ type: 'auth', token: app.ctx.auth.token }));
      socket.send(JSON.stringify({ type: 'resize', cols: 111, rows: 33 }));
      socket.send(JSON.stringify({ type: 'input', data: 'echo early-$((2 + 2))\n' }));
    });
    await client.sees(/\nearly-4\r?\n/);
    expect(app.ctx.services.terminals.list()[0]).toMatchObject({ cols: 111, rows: 33 });
  }, 20_000);

  it('closes with 4401 unless the first frame carries the token', async () => {
    const { app, port } = await boot();
    const terminal = await createTerminal(app, addWorkspace(app));
    const token = app.ctx.auth.token;

    const wrongToken = connect(port, terminal.id, { type: 'auth', token: '0'.repeat(64) });
    expect(await wrongToken.closed()).toBe(4401);

    const notAuth = connect(port, terminal.id, { type: 'input', data: 'echo nope\n' });
    expect(await notAuth.closed()).toBe(4401);

    // A token in the URL counts for nothing.
    const urlToken = connect(port, terminal.id, { type: 'auth' }, `?token=${token}`);
    expect(await urlToken.closed()).toBe(4401);

    for (const client of [wrongToken, notAuth, urlToken]) expect(client.frames).toEqual([]);
    expect(app.ctx.services.terminals.list()).toHaveLength(1);
  }, 20_000);

  it('closes with 4404 for an unknown terminal', async () => {
    const { app, port } = await boot();
    const client = attach(app, port, 'trm_doesnotexist');
    expect(await client.closed()).toBe(4404);
    expect(client.frames).toEqual([]);
  });

  it('refuses an upgrade for a foreign host or origin', async () => {
    const { app, port } = await boot();
    const terminal = await createTerminal(app, addWorkspace(app));
    const socket = new WebSocket(`ws://127.0.0.1:${port}${WS_TERMINAL_PATH}/${terminal.id}`, {
      headers: { host: 'evil.example' },
    });
    sockets.push(socket);
    let status: number | undefined;
    socket.on('unexpected-response', (_req, res) => {
      status = res.statusCode;
      res.resume();
    });
    socket.on('error', () => {});
    expect(await until(() => status, 'the upgrade to be refused')).toBe(403);

    // The same for a page of another site that tries to open the socket.
    const foreign = new WebSocket(`ws://127.0.0.1:${port}${WS_TERMINAL_PATH}/${terminal.id}`, {
      origin: 'https://evil.example',
    });
    sockets.push(foreign);
    let foreignStatus: number | undefined;
    foreign.on('unexpected-response', (_req, res) => {
      foreignStatus = res.statusCode;
      res.resume();
    });
    foreign.on('error', () => {});
    expect(await until(() => foreignStatus, 'the cross-origin upgrade to be refused')).toBe(403);
  });
});

describe('terminal lifecycle', () => {
  it('kills a deleted terminal even when it ignores the hangup', async () => {
    const { app, port } = await boot();
    const terminal = await createTerminal(app, addWorkspace(app));
    const client = attach(app, port, terminal.id);
    const pid = await client.shellPid();
    client.type("trap '' HUP; echo trapped-$((1 + 1))\n");
    await client.sees(/\ntrapped-2\r?\n/);

    expect((await app.call('DELETE', `/api/terminals/${terminal.id}`)).status).toBe(200);
    expect(app.ctx.services.terminals.list()).toEqual([]);
    // Still there right after the hangup, gone once the grace period has passed.
    expect(isAlive(pid)).toBe(true);
    await until(() => !isAlive(pid), 'the stubborn shell to be killed');
  }, 20_000);

  it('closes the terminals of one workspace and leaves the others alone', async () => {
    const { app, port } = await boot();
    const a = addWorkspace(app);
    const b = addWorkspace(app);
    const a1 = await createTerminal(app, a);
    const a2 = await createTerminal(app, a);
    const b1 = await createTerminal(app, b);
    const clientA = attach(app, port, a1.id);
    const clientB = attach(app, port, b1.id);
    const pidA = await clientA.shellPid();
    const pidB = await clientB.shellPid();
    const events: ServerEvent[] = [];
    app.ctx.bus.on((event) => events.push(event));

    app.ctx.services.terminals.closeForWorkspace(a.id);

    expect(app.ctx.services.terminals.list()).toEqual([b1]);
    expect(events).toContainEqual({ type: 'terminal.remove', id: a1.id });
    expect(events).toContainEqual({ type: 'terminal.remove', id: a2.id });
    expect(events).not.toContainEqual({ type: 'terminal.remove', id: b1.id });
    expect(await clientA.closed()).toBe(1000);
    await until(() => !isAlive(pidA), 'the closed shell to exit');
    expect(isAlive(pidB)).toBe(true);
    clientB.type('echo other-$((3 + 4))\n');
    await clientB.sees(/\nother-7\r?\n/);

    // Removing the workspace record itself has the same effect.
    app.ctx.db.workspaces.remove(b.id);
    expect(app.ctx.services.terminals.list()).toEqual([]);
    await until(() => !isAlive(pidB), 'the shell of the removed workspace to exit');
  }, 20_000);

  it('leaves no child process behind when the module stops', async () => {
    const { app, port } = await boot();
    const workspace = addWorkspace(app);

    const plain = attach(app, port, (await createTerminal(app, workspace)).id);
    const plainPid = await plain.shellPid();

    // A shell that ignores SIGHUP has to be killed outright.
    const stubborn = attach(app, port, (await createTerminal(app, workspace)).id);
    const stubbornPid = await stubborn.shellPid();
    stubborn.type("trap '' HUP; echo trapped-$((1 + 1))\n");
    await stubborn.sees(/\ntrapped-2\r?\n/);

    // A foreground job, the way a dev server would be running.
    const busy = attach(app, port, (await createTerminal(app, workspace)).id);
    const busyPid = await busy.shellPid();
    busy.type("sh -c 'echo job:$$; exec sleep 300'\n");
    const jobPid = Number((await busy.sees(/job:(\d+)/))[1]);

    // Removed earlier, still inside its grace period when the module stops.
    const removed = await createTerminal(app, workspace);
    const dying = attach(app, port, removed.id);
    const dyingPid = await dying.shellPid();
    dying.type("trap '' HUP; echo trapped-$((1 + 1))\n");
    await dying.sees(/\ntrapped-2\r?\n/);
    await app.call('DELETE', `/api/terminals/${removed.id}`);

    for (const pid of [plainPid, stubbornPid, busyPid, jobPid, dyingPid]) expect(isAlive(pid)).toBe(true);

    t = null;
    await app.close();

    // The direct children are gone by the time stop returns.
    for (const pid of [plainPid, stubbornPid, busyPid, dyingPid]) expect(isAlive(pid)).toBe(false);
    // The job is hung up by its shell and by the kernel, a moment later at most.
    await until(() => !isAlive(jobPid), 'the foreground job to exit', 3000);
  }, 30_000);
});

describe('claude terminals', () => {
  /**
   * detectClaude caches its answer per module instance. A fresh module graph
   * per test keeps "not installed" and "installed" from leaking into each other.
   */
  async function bootFresh(): Promise<{ app: TestApp; port: number }> {
    vi.resetModules();
    const helpers = await import('./helpers.ts');
    const mod = await import('../src/modules/terminal/index.ts');
    const app = await helpers.createTestApp([mod.terminalModule]);
    t = app;
    useHermeticShell(app);
    return { app, port: await listen(app) };
  }

  /** A stand-in CLI that reports how it was started and then waits for input. */
  function installFakeClaude(app: TestApp): void {
    const file = path.join(tempDir('pod-term-bin-'), 'claude');
    fs.writeFileSync(
      file,
      [
        '#!/bin/sh',
        'if [ "$1" = "--version" ]; then echo "9.9.9 (fake)"; exit 0; fi',
        'tty=no; [ -t 0 ] && [ -t 1 ] && tty=yes',
        'echo "fake-claude args=[$*] tty=$tty term=$TERM cwd=$(pwd) id=$POD_TERMINAL_ID"',
        'exec cat',
        '',
      ].join('\n'),
      { mode: 0o755 },
    );
    app.ctx.env.POD_CLAUDE_PATH = file;
  }

  async function startupLine(client: TermClient): Promise<string> {
    const ready = await client.ready();
    return (await until(() => /fake-claude [^\r\n]*/.exec(ready.scrollback + client.output), 'the CLI to start'))[0];
  }

  it('answers 409 when Claude Code is not installed', async () => {
    const { app } = await bootFresh();
    delete app.ctx.env.POD_CLAUDE_PATH;
    app.ctx.env.PATH = tempDir('pod-term-empty-path-');
    const workspace = addWorkspace(app);
    const res = await app.call<ApiError>('POST', `/api/workspaces/${workspace.id}/terminals`, {
      cols: 80,
      rows: 24,
      kind: 'claude',
    });
    expect(res.status).toBe(409);
    expect(res.body.error.code).toBe('claude_not_found');
    expect(app.ctx.services.terminals.list()).toEqual([]);
  });

  it('runs the CLI on a pty and resumes the conversation of a Pod session', async () => {
    const { app, port } = await bootFresh();
    installFakeClaude(app);
    const workspace = addWorkspace(app);
    const claudeSessionId = '0a1b2c3d-1111-4222-8333-444455556666';
    const session = addSession(app, workspace, claudeSessionId);

    const resumed = await createTerminal(app, workspace, { kind: 'claude', sessionId: session.id });
    expect(resumed).toMatchObject({ kind: 'claude', title: 'Claude', sessionId: session.id });
    expect(await startupLine(attach(app, port, resumed.id))).toBe(
      `fake-claude args=[--resume ${claudeSessionId}] tty=yes term=xterm-256color cwd=${workspace.path} id=${resumed.id}`,
    );

    // Without a session the CLI starts a new conversation.
    const fresh = await createTerminal(app, workspace, { kind: 'claude' });
    expect(fresh).toMatchObject({ kind: 'claude', title: 'Claude 2', sessionId: null });
    expect(await startupLine(attach(app, port, fresh.id))).toContain('args=[] tty=yes');

    // A session that never reached Claude Code has nothing to resume.
    const unborn = addSession(app, workspace, null);
    const blank = await createTerminal(app, workspace, { kind: 'claude', sessionId: unborn.id });
    expect(blank).toMatchObject({ title: 'Claude 3', sessionId: null });
    expect(await startupLine(attach(app, port, blank.id))).toContain('args=[] tty=yes');

    // A shell next to them keeps its own numbering and ignores the session.
    const shell = await createTerminal(app, workspace, { sessionId: session.id });
    expect(shell).toMatchObject({ kind: 'shell', title: 'sh', sessionId: null });
  }, 20_000);

  it('refuses sessions it cannot resume here', async () => {
    const { app } = await bootFresh();
    installFakeClaude(app);
    const workspace = addWorkspace(app);
    const elsewhere = addSession(app, addWorkspace(app), '0a1b2c3d-1111-4222-8333-444455556666');
    const flagLike = addSession(app, workspace, '--dangerously-skip-permissions');
    const url = `/api/workspaces/${workspace.id}/terminals`;
    const body = { cols: 80, rows: 24, kind: 'claude' };

    expect((await app.call('POST', url, { ...body, sessionId: 'ses_missing' })).status).toBe(404);
    const wrongPlace = await app.call<ApiError>('POST', url, { ...body, sessionId: elsewhere.id });
    expect(wrongPlace.status).toBe(400);
    expect(wrongPlace.body.error.code).toBe('session_workspace_mismatch');
    expect((await app.call('POST', url, { ...body, sessionId: flagLike.id })).status).toBe(400);
    expect(app.ctx.services.terminals.list()).toEqual([]);
  });
});
