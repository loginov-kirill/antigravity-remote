import fs from 'node:fs';
import path from 'node:path';
import { spawn, type IPty } from 'node-pty';
import type { CreateTerminalBody, Id, TerminalInfo, TerminalServerFrame, Workspace } from '@pod/protocol';
import type { AppContext } from '../../core/context.ts';
import { detectClaude } from '../../core/http.ts';
import { createLogger } from '../../core/log.ts';
import { HttpError, badRequest, conflict, errorMessage } from '../../util/errors.ts';
import { newId } from '../../util/ids.ts';
import { Scrollback } from './scrollback.ts';

const log = createLogger('terminal');

export const MIN_COLS = 20;
export const MAX_COLS = 500;
export const MIN_ROWS = 3;
export const MAX_ROWS = 300;

/** PTY output is collected for this long before it goes out as one frame. */
const OUTPUT_BATCH_MS = 5;
/** A batch this large is sent right away instead of waiting for the timer. */
const OUTPUT_BATCH_MAX_CHARS = 128 * 1024;
/**
 * A client that has this much unsent data queued is not reading. It is cut
 * loose and can reattach, which replays the scrollback and so brings it back
 * in sync faster than draining megabytes of stale output would.
 */
export const CLIENT_BUFFER_LIMIT_BYTES = 4 * 1024 * 1024;
/** Time a process gets to react to SIGHUP before it is killed outright. */
const KILL_GRACE_MS = 1500;
/** After SIGKILL the exit event normally follows at once. Never wait longer than this. */
const KILL_CONFIRM_MS = 1000;
/** Pseudo terminals are a limited system resource. */
const MAX_TERMINALS = 64;

/**
 * Variables that describe the terminal emulator the daemon itself was
 * started from. Programs inside a Pod terminal would read them and emit
 * sequences meant for that other emulator, or resume its saved shell session.
 */
const FOREIGN_TERMINAL_VARS = [
  'TERM_PROGRAM',
  'TERM_PROGRAM_VERSION',
  'TERM_SESSION_ID',
  'TMUX',
  'TMUX_PANE',
  'STY',
  'WINDOW',
  'WINDOWID',
  'TERMCAP',
  'COLUMNS',
  'LINES',
];

/** The part of a `ws` socket the terminal needs. Narrow so tests can pass a stand-in. */
export interface TerminalSocket {
  readonly readyState: number;
  readonly OPEN: number;
  readonly bufferedAmount: number;
  send(data: string): void;
  close(code?: number, reason?: string): void;
  terminate(): void;
}

export function clampSize(cols: number, rows: number): { cols: number; rows: number } {
  const fit = (value: number, min: number, max: number, fallback: number) =>
    Number.isFinite(value) ? Math.min(max, Math.max(min, Math.floor(value))) : fallback;
  return { cols: fit(cols, MIN_COLS, MAX_COLS, 80), rows: fit(rows, MIN_ROWS, MAX_ROWS, 24) };
}

function encode(frame: TerminalServerFrame): string {
  return JSON.stringify(frame);
}

/**
 * Signal the child and everything in its process group. The child is the
 * leader of its own session, so its pid is also the group id.
 */
function signalGroup(pid: number, signal: NodeJS.Signals): void {
  // A pid of 0 or 1 would address our own group or every process we may signal.
  if (!Number.isInteger(pid) || pid <= 1) return;
  try {
    process.kill(-pid, signal);
    return;
  } catch {
    // No such group: fall back to the single process.
  }
  try {
    process.kill(pid, signal);
  } catch {
    // Already gone.
  }
}

function isExecutableFile(file: string): boolean {
  try {
    fs.accessSync(file, fs.constants.X_OK);
    return fs.statSync(file).isFile();
  } catch {
    return false;
  }
}

function isDirectory(dir: string): boolean {
  try {
    return fs.statSync(dir).isDirectory();
  } catch {
    return false;
  }
}

function resolveShell(env: NodeJS.ProcessEnv): string {
  for (const candidate of [env.SHELL, '/bin/zsh', '/bin/bash', '/bin/sh']) {
    if (candidate && path.isAbsolute(candidate) && isExecutableFile(candidate)) return candidate;
  }
  throw conflict('No usable shell was found on this machine', 'shell_not_found');
}

function buildEnv(base: NodeJS.ProcessEnv, extra: Record<string, string>): Record<string, string> {
  const env: Record<string, string> = {};
  for (const [key, value] of Object.entries(base)) {
    // node-pty writes "KEY=undefined" for unset entries, so they must not get through.
    if (typeof value === 'string') env[key] = value;
  }
  for (const key of FOREIGN_TERMINAL_VARS) delete env[key];
  // A daemon started outside a terminal has no locale, and shells then mangle non-ASCII input.
  if (!env.LANG && !env.LC_ALL && !env.LC_CTYPE) env.LANG = 'en_US.UTF-8';
  return { ...env, TERM: 'xterm-256color', COLORTERM: 'truecolor', ...extra };
}

/** One pseudo terminal, its scrollback and the clients attached to it. */
export class PtyTerminal {
  private current: TerminalInfo;
  private readonly scrollback = new Scrollback();
  private readonly clients = new Set<TerminalSocket>();
  private pending = '';
  private flushTimer: NodeJS.Timeout | null = null;
  private killTimer: NodeJS.Timeout | null = null;
  private killing: Promise<void> | null = null;
  private settleKill: (() => void) | null = null;

  constructor(
    private readonly pty: IPty,
    info: TerminalInfo,
    private readonly onExit: (terminal: PtyTerminal) => void,
  ) {
    this.current = info;
    pty.onData((data) => this.handleData(data));
    pty.onExit(({ exitCode, signal }) => this.handleExit(exitCode, signal));
  }

  get info(): TerminalInfo {
    return this.current;
  }

  get id(): Id {
    return this.current.id;
  }

  get pid(): number {
    return this.pty.pid;
  }

  get clientCount(): number {
    return this.clients.size;
  }

  /**
   * Add a client: it gets `ready` with the scrollback, then live output.
   * Returns the function that detaches it again.
   */
  attach(socket: TerminalSocket): () => void {
    // The waiting batch is already part of the scrollback. Deliver it to the
    // clients attached so far, otherwise the newcomer would receive it twice.
    this.flush();
    socket.send(encode({ type: 'ready', terminal: this.current, scrollback: this.scrollback.snapshot() }));
    if (this.current.exited) socket.send(encode({ type: 'exit', exitCode: this.current.exitCode }));
    this.clients.add(socket);
    return () => {
      this.clients.delete(socket);
    };
  }

  write(data: string): void {
    if (this.current.exited || this.killing) return;
    this.pty.write(data);
  }

  /** Apply a new size. Returns true when the size actually changed. */
  resize(cols: number, rows: number): boolean {
    const next = clampSize(cols, rows);
    if (this.current.exited) return false;
    if (next.cols === this.current.cols && next.rows === this.current.rows) return false;
    try {
      this.pty.resize(next.cols, next.rows);
    } catch (err) {
      // The process can end between the exit check and the ioctl.
      log.debug(`Resize of ${this.id} failed`, err);
      return false;
    }
    this.current = { ...this.current, ...next };
    return true;
  }

  /**
   * Hang up the process and kill it if it does not leave in time. Resolves
   * once it is gone. Safe to call more than once.
   */
  kill(): Promise<void> {
    if (this.current.exited) return Promise.resolve();
    this.killing ??= new Promise<void>((resolve) => {
      this.settleKill = resolve;
      signalGroup(this.pid, 'SIGHUP');
      this.killTimer = setTimeout(() => {
        signalGroup(this.pid, 'SIGKILL');
        this.killTimer = setTimeout(resolve, KILL_CONFIRM_MS);
      }, KILL_GRACE_MS);
    });
    return this.killing;
  }

  /** Last resort for a daemon that exits without a clean shutdown. Synchronous. */
  killNow(): void {
    if (!this.current.exited) signalGroup(this.pid, 'SIGKILL');
  }

  /** Disconnect every attached client. The process is not touched. */
  closeClients(code: number, reason: string): void {
    if (this.flushTimer) clearTimeout(this.flushTimer);
    this.flushTimer = null;
    this.pending = '';
    for (const socket of this.clients) {
      try {
        socket.close(code, reason);
      } catch {
        // A socket that is already closing needs nothing more.
      }
    }
    this.clients.clear();
  }

  private handleData(data: string): void {
    this.scrollback.append(data);
    if (this.clients.size === 0) return;
    this.pending += data;
    if (this.pending.length >= OUTPUT_BATCH_MAX_CHARS) {
      this.flush();
    } else if (!this.flushTimer) {
      // Not a debounce: the timer starts with the first chunk and is never
      // pushed back, so steady output still reaches the client every few ms.
      this.flushTimer = setTimeout(() => this.flush(), OUTPUT_BATCH_MS);
    }
  }

  private flush(): void {
    if (this.flushTimer) clearTimeout(this.flushTimer);
    this.flushTimer = null;
    if (!this.pending) return;
    const data = this.pending;
    this.pending = '';
    this.broadcast(encode({ type: 'output', data }));
  }

  private broadcast(payload: string): void {
    for (const socket of this.clients) {
      // A closing socket is detached by its own close handler.
      if (socket.readyState !== socket.OPEN) continue;
      if (socket.bufferedAmount > CLIENT_BUFFER_LIMIT_BYTES) {
        // terminate() rather than close(): a close frame would queue behind
        // the very backlog that made us give up on this client.
        log.warn(`Terminal ${this.id}: dropping a client that stopped reading`);
        this.clients.delete(socket);
        socket.terminate();
        continue;
      }
      try {
        socket.send(payload);
      } catch (err) {
        log.debug(`Terminal ${this.id}: send failed`, err);
      }
    }
  }

  private handleExit(exitCode: number, signal: number | undefined): void {
    this.flush();
    if (this.killTimer) clearTimeout(this.killTimer);
    this.killTimer = null;
    // A process ended by a signal has no exit status. Report it the way a shell does.
    const code = signal ? 128 + signal : exitCode;
    this.current = { ...this.current, exited: true, exitCode: code };
    this.broadcast(encode({ type: 'exit', exitCode: code }));
    this.settleKill?.();
    this.settleKill = null;
    this.onExit(this);
  }
}

/** Registry of every terminal the daemon owns. */
export class TerminalManager {
  private readonly terminals = new Map<Id, PtyTerminal>();
  /** Removed from the list, but the process may still be on its way out. */
  private readonly dying = new Set<PtyTerminal>();
  private unsubscribe: (() => void) | null = null;
  private offRotate: (() => void) | null = null;
  private exitHookInstalled = false;
  private stopped = false;

  constructor(private readonly ctx: AppContext) {}

  /**
   * `stop` is the normal way out. This covers the paths that skip it, such
   * as a fatal error calling process.exit, where no timer would fire anymore.
   */
  private readonly killAllNow = (): void => {
    for (const terminal of [...this.terminals.values(), ...this.dying]) terminal.killNow();
  };

  start(): void {
    // Sockets opened with a token that was rotated away must not keep typing access.
    this.offRotate ??= this.ctx.auth.onRotate(() => {
      for (const terminal of this.terminals.values()) terminal.closeClients(4401, 'token rotated');
    });
    // The projects module is expected to call closeForWorkspace itself. Following
    // the event as well means a removed worktree can never keep a shell behind.
    this.unsubscribe ??= this.ctx.bus.on((event) => {
      if (event.type === 'workspace.remove') this.closeForWorkspace(event.id);
    });
  }

  list(): TerminalInfo[] {
    return [...this.terminals.values()].map((terminal) => terminal.info);
  }

  get(id: Id): PtyTerminal | undefined {
    return this.terminals.get(id);
  }

  async create(workspace: Workspace, body: CreateTerminalBody): Promise<TerminalInfo> {
    if (this.stopped) throw conflict('The daemon is shutting down', 'shutting_down');
    if (this.terminals.size >= MAX_TERMINALS) {
      throw conflict(`Too many open terminals (limit ${MAX_TERMINALS}). Close one first.`, 'too_many_terminals');
    }
    if (!isDirectory(workspace.path)) {
      throw conflict('The workspace folder does not exist anymore', 'workspace_missing');
    }

    const kind = body.kind ?? 'shell';
    let file: string;
    let args: string[];
    let titleBase: string;
    let sessionId: Id | null = null;

    if (kind === 'claude') {
      const claude = await detectClaude(this.ctx.env);
      if (!claude.found || !claude.path) {
        throw conflict('Claude Code was not found on this machine', 'claude_not_found');
      }
      file = claude.path;
      args = [];
      titleBase = 'Claude';
      if (body.sessionId) {
        const session = this.ctx.db.sessions.require(body.sessionId);
        // Claude Code looks a conversation up by working directory, so it can
        // only be resumed from the workspace it ran in.
        if (session.workspaceId !== workspace.id) {
          throw badRequest('That session belongs to a different workspace', 'session_workspace_mismatch');
        }
        if (session.claudeSessionId) {
          // The id becomes a command line argument. It must not be readable as a flag.
          if (!/^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$/.test(session.claudeSessionId)) {
            throw badRequest('That session has an invalid Claude session id', 'invalid_claude_session_id');
          }
          args = ['--resume', session.claudeSessionId];
          sessionId = session.id;
        }
      }
    } else {
      file = resolveShell(this.ctx.env);
      args = ['-l'];
      titleBase = path.basename(file);
    }

    // detectClaude is the only await above. Shutdown may have begun meanwhile.
    if (this.stopped) throw conflict('The daemon is shutting down', 'shutting_down');

    const id = newId('trm');
    const size = clampSize(body.cols, body.rows);
    const env = buildEnv(this.ctx.env, { POD_WORKSPACE_ID: workspace.id, POD_TERMINAL_ID: id });

    let child: IPty;
    try {
      child = spawn(file, args, { name: 'xterm-256color', cols: size.cols, rows: size.rows, cwd: workspace.path, env });
    } catch (err) {
      throw new HttpError(500, 'terminal_spawn_failed', `Could not start the terminal: ${errorMessage(err)}`);
    }

    const info: TerminalInfo = {
      id,
      workspaceId: workspace.id,
      title: this.nextTitle(workspace.id, titleBase),
      kind,
      sessionId,
      cols: size.cols,
      rows: size.rows,
      createdAt: Date.now(),
      exited: false,
      exitCode: null,
    };
    const terminal = new PtyTerminal(child, info, (ended) => this.handleExit(ended));
    this.terminals.set(id, terminal);
    if (!this.exitHookInstalled) {
      process.on('exit', this.killAllNow);
      this.exitHookInstalled = true;
    }
    log.info(`Terminal ${id} started (${kind}, pid ${child.pid})`);
    this.ctx.bus.publish({ type: 'terminal.upsert', terminal: info });
    return info;
  }

  /** Apply a client resize. The last one wins, and every client hears about it. */
  resize(terminal: PtyTerminal, cols: number, rows: number): void {
    if (this.terminals.get(terminal.id) !== terminal) return;
    if (terminal.resize(cols, rows)) {
      this.ctx.bus.publish({ type: 'terminal.upsert', terminal: terminal.info });
    }
  }

  /** Kill the process and forget the terminal. Returns false for an unknown id. */
  remove(id: Id): boolean {
    const terminal = this.terminals.get(id);
    if (!terminal) return false;
    this.terminals.delete(id);
    terminal.closeClients(1000, 'terminal closed');
    if (!terminal.info.exited) {
      this.dying.add(terminal);
      void terminal.kill().then(() => this.dying.delete(terminal));
    }
    log.info(`Terminal ${id} closed`);
    this.ctx.bus.publish({ type: 'terminal.remove', id });
    return true;
  }

  closeForWorkspace(workspaceId: Id): void {
    for (const terminal of [...this.terminals.values()]) {
      if (terminal.info.workspaceId === workspaceId) this.remove(terminal.id);
    }
  }

  /** End every process and wait until they are gone. */
  async stop(): Promise<void> {
    this.stopped = true;
    this.unsubscribe?.();
    this.unsubscribe = null;
    this.offRotate?.();
    this.offRotate = null;
    const all = [...this.terminals.values(), ...this.dying];
    this.terminals.clear();
    for (const terminal of all) terminal.closeClients(1001, 'daemon shutting down');
    await Promise.all(all.map((terminal) => terminal.kill()));
    this.dying.clear();
    if (this.exitHookInstalled) {
      process.off('exit', this.killAllNow);
      this.exitHookInstalled = false;
    }
  }

  private handleExit(terminal: PtyTerminal): void {
    // A terminal that was removed first has nobody left to tell.
    if (this.terminals.get(terminal.id) !== terminal) return;
    log.info(`Terminal ${terminal.id} exited with code ${terminal.info.exitCode}`);
    this.ctx.bus.publish({ type: 'terminal.upsert', terminal: terminal.info });
  }

  /** "zsh", then "zsh 2", "zsh 3": the lowest number that is free in the workspace. */
  private nextTitle(workspaceId: Id, base: string): string {
    const taken = new Set<string>();
    for (const terminal of this.terminals.values()) {
      if (terminal.info.workspaceId === workspaceId) taken.add(terminal.info.title);
    }
    if (!taken.has(base)) return base;
    let n = 2;
    while (taken.has(`${base} ${n}`)) n++;
    return `${base} ${n}`;
  }
}
