import {
  WS_TERMINAL_PATH,
  type Id,
  type TerminalClientFrame,
  type TerminalInfo,
  type TerminalServerFrame,
} from '@pod/protocol';
import { getToken } from '../../lib/token.ts';
import { data } from '../../state/store.ts';

export type ConnectionState = 'connecting' | 'open' | 'reconnecting' | 'closed';

export interface TerminalConnectionEvents {
  /** The server attached us. `scrollback` is the whole screen history so far. */
  ready(scrollback: string, terminal: TerminalInfo): void;
  output(chunk: string): void;
  exit(exitCode: number | null): void;
  state(state: ConnectionState): void;
}

const UNAUTHORIZED = 4401;
const NORMAL_CLOSURE = 1000;
const MAX_BACKOFF_MS = 5000;
/** Refused handshakes in a row before this view stops trying to attach. */
const MAX_REFUSALS = 5;

/**
 * The socket of one terminal view. Closing it never ends the process: the
 * terminal lives in the daemon, and a view only attaches to it. A dropped
 * socket is reopened with a short backoff for as long as the terminal exists.
 */
export class TerminalConnection {
  private socket: WebSocket | null = null;
  private attempts = 0;
  private refusals = 0;
  private timer: number | null = null;
  private stopped = true;
  private ready = false;
  private exited = false;
  /** The server ended the connection on purpose. Only `restart` tries again. */
  private final = false;
  private size: { cols: number; rows: number } | null = null;
  private sentSize: string | null = null;

  constructor(
    private readonly terminalId: Id,
    private readonly events: TerminalConnectionEvents,
  ) {}

  start(): void {
    if (!this.stopped) return;
    this.stopped = false;
    this.final = false;
    document.addEventListener('visibilitychange', this.onVisible);
    window.addEventListener('online', this.onVisible);
    this.connect();
  }

  /** Drop the socket and attach again from scratch. */
  restart(): void {
    this.stop();
    this.attempts = 0;
    this.refusals = 0;
    this.start();
  }

  stop(): void {
    this.stopped = true;
    document.removeEventListener('visibilitychange', this.onVisible);
    window.removeEventListener('online', this.onVisible);
    if (this.timer !== null) window.clearTimeout(this.timer);
    this.timer = null;
    this.ready = false;
    const socket = this.socket;
    this.socket = null;
    socket?.close();
  }

  /** Keystrokes and pasted text. Dropped while the socket is not attached. */
  send(input: string): void {
    if (!input || !this.ready || this.exited) return;
    this.sendFrame({ type: 'input', data: input });
  }

  /** Remember the fitted size and tell the server once attached. */
  resize(cols: number, rows: number): void {
    if (!(cols > 0) || !(rows > 0)) return;
    this.size = { cols, rows };
    this.flushSize();
  }

  /**
   * Another client may have resized the terminal since our last frame. Called
   * when this view gets the focus, so the screen the user types into wins.
   */
  claimSize(): void {
    const size = this.size;
    const info = data().terminals[this.terminalId];
    if (!size || !info || (info.cols === size.cols && info.rows === size.rows)) return;
    this.sentSize = null;
    this.flushSize();
  }

  private flushSize(): void {
    if (!this.size || !this.ready || this.exited) return;
    const key = `${this.size.cols}x${this.size.rows}`;
    if (key === this.sentSize) return;
    this.sentSize = key;
    this.sendFrame({ type: 'resize', cols: this.size.cols, rows: this.size.rows });
  }

  private sendFrame(frame: TerminalClientFrame): void {
    if (this.socket?.readyState === WebSocket.OPEN) this.socket.send(JSON.stringify(frame));
  }

  private onVisible = (): void => {
    // A phone coming back from the background has a dead socket and a long timer.
    if (document.visibilityState !== 'visible' || this.stopped || this.exited || this.final) return;
    if (this.socket && this.socket.readyState <= WebSocket.OPEN) return;
    if (this.timer !== null) window.clearTimeout(this.timer);
    this.timer = null;
    this.attempts = 0;
    this.connect();
  };

  private connect(): void {
    this.timer = null;
    if (this.stopped) return;
    const token = getToken();
    // A terminal that left the list was closed on purpose: nothing to attach to.
    if (!token || !data().terminals[this.terminalId]) {
      this.events.state('closed');
      return;
    }
    this.events.state(this.attempts === 0 ? 'connecting' : 'reconnecting');
    const scheme = window.location.protocol === 'https:' ? 'wss' : 'ws';
    const path = `${WS_TERMINAL_PATH}/${encodeURIComponent(this.terminalId)}`;
    const socket = new WebSocket(`${scheme}://${window.location.host}${path}`);
    this.socket = socket;

    socket.onopen = () => {
      if (this.socket === socket) this.sendFrame({ type: 'auth', token });
    };

    socket.onmessage = (message) => {
      if (this.socket !== socket) return;
      let frame: TerminalServerFrame;
      try {
        frame = JSON.parse(String(message.data)) as TerminalServerFrame;
      } catch {
        return;
      }
      switch (frame.type) {
        case 'ready':
          this.attempts = 0;
          this.refusals = 0;
          this.ready = true;
          this.exited = frame.terminal.exited;
          // The server already has this size, so an equal fit needs no frame.
          this.sentSize = `${frame.terminal.cols}x${frame.terminal.rows}`;
          this.events.state('open');
          this.events.ready(frame.scrollback, frame.terminal);
          this.flushSize();
          return;
        case 'output':
          this.events.output(frame.data);
          return;
        case 'exit':
          this.exited = true;
          this.events.exit(frame.exitCode);
          return;
      }
    };

    socket.onclose = (event) => {
      if (this.socket !== socket) return;
      this.socket = null;
      this.ready = false;
      if (this.stopped) return;
      // A terminal closed on purpose, or a process that is over: the screen
      // already shows everything there will ever be.
      if (event.code === NORMAL_CLOSURE || this.exited) {
        this.final = true;
        this.events.state('closed');
        return;
      }
      // A refusal is usually a handshake that was too slow on a phone network,
      // not a lost pairing: the events socket owns that verdict. Keep trying
      // while this device is still paired, and give up only if it never works.
      if (event.code === UNAUTHORIZED) {
        this.refusals += 1;
        if (this.refusals > MAX_REFUSALS) {
          this.final = true;
          this.events.state('closed');
          return;
        }
      }
      this.events.state('reconnecting');
      const delay = Math.min(MAX_BACKOFF_MS, 300 * 2 ** this.attempts) * (0.8 + Math.random() * 0.4);
      this.attempts += 1;
      this.timer = window.setTimeout(() => this.connect(), delay);
    };

    socket.onerror = () => {
      // onclose follows and owns the reconnect.
    };
  }
}
