import { PROTOCOL_VERSION, WS_EVENTS_PATH, type ClientEvent, type Id, type ServerFrame } from '@pod/protocol';
import { useData } from '../state/store.ts';
import { api } from './api.ts';
import { getToken } from './token.ts';

/** How often we send a ping. The daemon answers every one of them with a pong. */
const PING_INTERVAL_MS = 20_000;
/** No frame for this long means the socket is dead even though the browser still calls it open. */
const SILENCE_LIMIT_MS = 50_000;
/** A socket that never finishes its handshake is dropped and opened again. */
const HANDSHAKE_LIMIT_MS = 12_000;
/** The watchdog looks at the socket this often. */
const WATCHDOG_INTERVAL_MS = 4_000;
/** Backoff ceiling while the user is looking at the page, and while the page is hidden. */
const MAX_BACKOFF_VISIBLE_MS = 4_000;
const MAX_BACKOFF_HIDDEN_MS = 20_000;

/**
 * The single events connection. It is meant to be permanent: once a device is
 * paired it keeps itself connected for the lifetime of the page, through sleep,
 * network changes and daemon restarts, and never asks to pair again on its own.
 *
 * Authenticates with the first frame, replays transcript subscriptions after
 * every reconnect, backs off with jitter, and runs a watchdog because a socket
 * that died with the network stays `OPEN` in the browser until something writes
 * to it. A refusal is only believed once the HTTP API confirms the token is gone.
 */
class EventsSocket {
  private socket: WebSocket | null = null;
  private attempts = 0;
  private reconnectTimer: number | null = null;
  private pingTimer: number | null = null;
  private watchdogTimer: number | null = null;
  private stopped = true;
  /** When the current socket last heard anything from the daemon. */
  private lastFrameAt = 0;
  /** When the current socket started connecting, to catch a handshake that hangs. */
  private openingSince = 0;
  /** A refusal is being checked against the HTTP API right now. */
  private checkingToken = false;
  private readonly subscriptions = new Map<Id, number>();

  start(): void {
    if (!this.stopped) return;
    this.stopped = false;
    this.connect();
    document.addEventListener('visibilitychange', this.onWake);
    window.addEventListener('online', this.onWake);
    window.addEventListener('focus', this.onWake);
    window.addEventListener('pageshow', this.onWake);
    this.watchdogTimer = window.setInterval(this.watchdog, WATCHDOG_INTERVAL_MS);
  }

  stop(): void {
    this.stopped = true;
    document.removeEventListener('visibilitychange', this.onWake);
    window.removeEventListener('online', this.onWake);
    window.removeEventListener('focus', this.onWake);
    window.removeEventListener('pageshow', this.onWake);
    if (this.reconnectTimer) window.clearTimeout(this.reconnectTimer);
    if (this.pingTimer) window.clearInterval(this.pingTimer);
    if (this.watchdogTimer) window.clearInterval(this.watchdogTimer);
    this.reconnectTimer = null;
    this.pingTimer = null;
    this.watchdogTimer = null;
    this.socket?.close();
    this.socket = null;
  }

  /** Reconnect immediately, e.g. after pairing with a new token. */
  restart(): void {
    this.stop();
    this.attempts = 0;
    this.start();
  }

  /**
   * Something happened that makes a dead socket likely: the page came back from
   * the background or the bfcache, the window got the focus, the network
   * returned. Reconnect at once instead of waiting out the backoff.
   */
  private onWake = (): void => {
    if (this.stopped) return;
    if (document.visibilityState !== 'visible') return;
    this.reconnectNow();
  };

  /** Drop whatever we have and connect again, unless a healthy socket is already up. */
  private reconnectNow(): void {
    if (this.stopped) return;
    const socket = this.socket;
    if (socket && socket.readyState === WebSocket.OPEN && Date.now() - this.lastFrameAt < SILENCE_LIMIT_MS) return;
    if (this.reconnectTimer) window.clearTimeout(this.reconnectTimer);
    this.reconnectTimer = null;
    if (socket) {
      // Forget it before closing, so its handler does not schedule a second attempt.
      this.socket = null;
      try {
        socket.close();
      } catch {
        // Already gone.
      }
    }
    this.attempts = 0;
    this.connect();
  }

  /**
   * A socket whose network went away can sit in `OPEN` forever without a close
   * event: a phone that changed cell, a Mac that slept, a tunnel that was cut.
   * Pings go out every 20s and every one is answered, so silence means death.
   * This also restarts an attempt that hung, and covers a timer the browser
   * froze while the page was in the background.
   */
  private watchdog = (): void => {
    if (this.stopped) return;
    const socket = this.socket;
    const now = Date.now();
    if (!socket) {
      // No socket and no attempt pending: the backoff timer was dropped by the browser.
      if (this.reconnectTimer === null && !this.checkingToken) this.connect();
      return;
    }
    if (socket.readyState === WebSocket.CONNECTING) {
      if (now - this.openingSince > HANDSHAKE_LIMIT_MS) this.dropAndRetry(socket);
      return;
    }
    if (socket.readyState === WebSocket.OPEN && now - this.lastFrameAt > SILENCE_LIMIT_MS) {
      this.dropAndRetry(socket);
    }
  };

  /** Close a socket the watchdog declared dead and reconnect without waiting. */
  private dropAndRetry(socket: WebSocket): void {
    if (this.socket === socket) this.socket = null;
    try {
      socket.close();
    } catch {
      // Already gone.
    }
    if (this.pingTimer) window.clearInterval(this.pingTimer);
    this.pingTimer = null;
    useData.getState().setConnection('offline');
    this.scheduleReconnect();
  }

  private scheduleReconnect(): void {
    if (this.stopped || this.reconnectTimer !== null) return;
    const ceiling = document.visibilityState === 'visible' ? MAX_BACKOFF_VISIBLE_MS : MAX_BACKOFF_HIDDEN_MS;
    const delay = Math.min(ceiling, 400 * 2 ** this.attempts) * (0.7 + Math.random() * 0.6);
    this.attempts += 1;
    this.reconnectTimer = window.setTimeout(() => {
      this.reconnectTimer = null;
      this.connect();
    }, delay);
  }

  /**
   * The daemon refused the socket. That is usually not a lost pairing: a slow
   * phone network can miss the auth window, and a daemon that is still starting
   * up can refuse a frame it has not read yet. Ask the HTTP API whether the
   * stored token still works and only give up when it says it does not.
   */
  private handleRefusal(): void {
    if (this.stopped || this.checkingToken) return;
    if (!getToken()) {
      useData.getState().setConnection('unauthorized');
      return;
    }
    this.checkingToken = true;
    useData.getState().setConnection('offline');
    void api
      .ping()
      .then((ping) => {
        this.checkingToken = false;
        if (this.stopped) return;
        if (ping.requiresAuth) {
          // The token really is gone: this device has to be paired again.
          useData.getState().setConnection('unauthorized');
          return;
        }
        this.scheduleReconnect();
      })
      .catch(() => {
        this.checkingToken = false;
        // The daemon is unreachable, which says nothing about the token. Keep trying.
        if (!this.stopped) this.scheduleReconnect();
      });
  }

  private connect(): void {
    if (this.stopped) return;
    if (this.reconnectTimer) window.clearTimeout(this.reconnectTimer);
    this.reconnectTimer = null;
    const token = getToken();
    if (!token) {
      useData.getState().setConnection('unauthorized');
      return;
    }
    if (useData.getState().connection !== 'online') useData.getState().setConnection('connecting');
    const scheme = window.location.protocol === 'https:' ? 'wss' : 'ws';
    let socket: WebSocket;
    try {
      socket = new WebSocket(`${scheme}://${window.location.host}${WS_EVENTS_PATH}`);
    } catch {
      // Some browsers throw instead of firing an error event, e.g. with no network at all.
      useData.getState().setConnection('offline');
      this.scheduleReconnect();
      return;
    }
    this.socket = socket;
    this.openingSince = Date.now();
    this.lastFrameAt = Date.now();

    socket.onopen = () => {
      if (this.socket !== socket) return;
      this.lastFrameAt = Date.now();
      this.sendRaw({ type: 'auth', token, protocolVersion: PROTOCOL_VERSION });
      for (const sessionId of this.subscriptions.keys()) this.sendRaw({ type: 'subscribe', sessionId });
      if (this.pingTimer) window.clearInterval(this.pingTimer);
      this.pingTimer = window.setInterval(() => this.sendRaw({ type: 'ping' }), PING_INTERVAL_MS);
    };

    socket.onmessage = (message) => {
      if (this.socket !== socket) return;
      this.lastFrameAt = Date.now();
      let frame: ServerFrame;
      try {
        frame = JSON.parse(String(message.data)) as ServerFrame;
      } catch {
        return;
      }
      if (frame.event.type === 'hello') this.attempts = 0;
      // A pong only proves the socket is alive, which `lastFrameAt` already recorded.
      if (frame.event.type === 'pong') return;
      useData.getState().applyEvent(frame.event);
    };

    socket.onclose = (event) => {
      if (this.socket !== socket) return;
      this.socket = null;
      if (this.pingTimer) window.clearInterval(this.pingTimer);
      this.pingTimer = null;
      if (this.stopped) return;
      if (event.code === 4401) {
        this.handleRefusal();
        return;
      }
      useData.getState().setConnection('offline');
      this.scheduleReconnect();
    };

    socket.onerror = () => {
      // onclose follows and owns the reconnect.
    };
  }

  private sendRaw(event: ClientEvent): void {
    if (this.socket?.readyState === WebSocket.OPEN) this.socket.send(JSON.stringify(event));
  }

  /**
   * Ask for transcript frames of a session. Reference counted, so two views
   * of the same session can subscribe independently. Returns the unsubscribe.
   */
  subscribe(sessionId: Id): () => void {
    const count = this.subscriptions.get(sessionId) ?? 0;
    this.subscriptions.set(sessionId, count + 1);
    if (count === 0) this.sendRaw({ type: 'subscribe', sessionId });
    let released = false;
    return () => {
      if (released) return;
      released = true;
      const left = (this.subscriptions.get(sessionId) ?? 1) - 1;
      if (left <= 0) {
        this.subscriptions.delete(sessionId);
        this.sendRaw({ type: 'unsubscribe', sessionId });
      } else {
        this.subscriptions.set(sessionId, left);
      }
    };
  }
}

export const events = new EventsSocket();
