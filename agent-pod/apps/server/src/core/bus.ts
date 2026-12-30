import type { Id, ServerEvent, ServerFrame } from '@pod/protocol';

export interface BusClient {
  id: string;
  send(frame: ServerFrame): void;
  /** End the underlying connection. */
  close(code: number, reason: string): void;
  /** Sessions whose transcript frames this client wants. */
  subscriptions: Set<Id>;
}

type Listener = (event: ServerEvent) => void;

const TRANSCRIPT_EVENTS = new Set(['transcript.append', 'transcript.patch', 'transcript.delta']);

/**
 * Fan-out hub. Modules publish protocol events; connected clients receive
 * them wrapped in a monotonically increasing sequence number. Transcript
 * events only go to clients subscribed to that session, since token deltas
 * are far too chatty to broadcast.
 */
export class Bus {
  private seq = 0;
  private readonly clients = new Set<BusClient>();
  private readonly listeners = new Set<Listener>();

  get currentSeq(): number {
    return this.seq;
  }

  addClient(client: BusClient): void {
    this.clients.add(client);
  }

  removeClient(client: BusClient): void {
    this.clients.delete(client);
  }

  /** Disconnect every client, e.g. after the pairing token was rotated. */
  closeAll(code: number, reason: string): void {
    for (const client of [...this.clients]) {
      try {
        client.close(code, reason);
      } catch {
        // Already closing.
      }
    }
    this.clients.clear();
  }

  get clientCount(): number {
    return this.clients.size;
  }

  /** In-process subscription, used by modules that react to state changes. */
  on(listener: Listener): () => void {
    this.listeners.add(listener);
    return () => this.listeners.delete(listener);
  }

  publish(event: ServerEvent): void {
    const frame: ServerFrame = { seq: ++this.seq, event };
    const sessionScoped = TRANSCRIPT_EVENTS.has(event.type);
    const sessionId = sessionScoped ? (event as { sessionId: Id }).sessionId : null;
    for (const client of this.clients) {
      if (sessionId && !client.subscriptions.has(sessionId)) continue;
      try {
        client.send(frame);
      } catch {
        // A broken socket is cleaned up by its own close handler.
      }
    }
    for (const listener of this.listeners) {
      try {
        listener(event);
      } catch (err) {
        console.error('bus listener failed', err);
      }
    }
  }
}
