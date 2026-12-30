import fs from 'node:fs/promises';
import path from 'node:path';
import type { Id, ListeningPort, Workspace } from '@pod/protocol';

export interface Listener {
  pid: number;
  process: string;
  address: string;
  port: number;
}

/** Runs lsof with the given arguments and returns its stdout. */
export type LsofRunner = (args: string[]) => Promise<string>;

export const LISTENERS_ARGS = ['+c', '0', '-nP', '-iTCP', '-sTCP:LISTEN', '-Fpcn'];

/**
 * Parse `lsof -F pcn` output. Each line is one field: `p` starts a process,
 * `c` is its command name, `n` is a socket name such as `*:3000`,
 * `127.0.0.1:8080` or `[::1]:5173`. A server bound to both IPv4 and IPv6
 * shows up once per socket, so entries are merged per process and port.
 */
export function parseLsofListeners(output: string): Listener[] {
  const merged = new Map<string, Listener>();
  let pid = 0;
  let command = '';
  for (const line of output.split('\n')) {
    const value = line.slice(1);
    switch (line[0]) {
      case 'p':
        pid = Number(value);
        command = '';
        break;
      case 'c':
        command = value;
        break;
      case 'n': {
        if (!Number.isInteger(pid) || pid <= 0) break;
        // "a->b" is an established connection, never a listener.
        if (value.includes('->')) break;
        const colon = value.lastIndexOf(':');
        if (colon < 1) break;
        const port = Number(value.slice(colon + 1));
        if (!Number.isInteger(port) || port < 1 || port > 65535) break;
        const address = value.slice(0, colon).replace(/^\[|\]$/g, '');
        const key = `${pid}:${port}`;
        const existing = merged.get(key);
        if (!existing) merged.set(key, { pid, process: command, address, port });
        else if (address === '*') existing.address = '*';
        break;
      }
      default:
        break;
    }
  }
  return [...merged.values()].sort((a, b) => a.port - b.port || a.pid - b.pid);
}

/** Parse `lsof -a -d cwd -Fpn` output into pid -> working directory. */
export function parseLsofCwds(output: string): Map<number, string> {
  const cwds = new Map<number, string>();
  let pid = 0;
  for (const line of output.split('\n')) {
    const value = line.slice(1);
    if (line[0] === 'p') pid = Number(value);
    else if (line[0] === 'n' && Number.isInteger(pid) && pid > 0 && value.startsWith('/')) {
      // Linux reports an unreadable cwd as "/proc/N/cwd (readlink: ...)".
      if (!value.includes(' (readlink')) cwds.set(pid, value);
    }
  }
  return cwds;
}

interface Root {
  id: Id;
  path: string;
}

/** The workspace whose folder contains `dir`. The deepest match wins for nested checkouts. */
export function owningWorkspace(dir: string, roots: Root[]): Id | null {
  let best: Root | null = null;
  for (const root of roots) {
    const inside = dir === root.path || dir.startsWith(root.path.endsWith(path.sep) ? root.path : root.path + path.sep);
    if (inside && (!best || root.path.length > best.path.length)) best = root;
  }
  return best?.id ?? null;
}

export interface PortScannerOptions {
  lsof: LsofRunner;
  /** Read at scan time, because the port is not known when the module is built in tests. */
  ownPort: () => number;
  workspaces: () => Workspace[];
  ttlMs?: number;
}

/**
 * Lists TCP listeners on this machine. lsof walks every process, so results
 * are cached briefly and concurrent callers share one scan.
 */
export class PortScanner {
  private cache: { at: number; value: ListeningPort[] } | null = null;
  private inflight: Promise<ListeningPort[]> | null = null;
  private readonly ttlMs: number;

  constructor(private readonly opts: PortScannerOptions) {
    this.ttlMs = opts.ttlMs ?? 3000;
  }

  list(): Promise<ListeningPort[]> {
    if (this.cache && Date.now() - this.cache.at < this.ttlMs) return Promise.resolve(this.cache.value);
    if (!this.inflight) {
      this.inflight = this.scan()
        .catch(() => [] as ListeningPort[])
        .then((value) => {
          this.cache = { at: Date.now(), value };
          this.inflight = null;
          return value;
        });
    }
    return this.inflight;
  }

  clear(): void {
    this.cache = null;
  }

  private async scan(): Promise<ListeningPort[]> {
    // lsof exits non-zero when it could not inspect some process, with useful output all the same.
    const ownPort = this.opts.ownPort();
    const listeners = parseLsofListeners(await this.opts.lsof(LISTENERS_ARGS)).filter(
      // Pod's own listener, and its forwarders on the same port, are not somebody's dev server.
      (l) => l.pid !== process.pid && l.port !== ownPort,
    );
    if (listeners.length === 0) return [];

    const owners = await this.findOwners([...new Set(listeners.map((l) => l.pid))]);
    return listeners.map((l) => ({
      port: l.port,
      process: l.process,
      pid: l.pid,
      address: l.address,
      workspaceId: owners.get(l.pid) ?? null,
    }));
  }

  /** Best effort: a failure here only costs the workspace hint. */
  private async findOwners(pids: number[]): Promise<Map<number, Id>> {
    const owners = new Map<number, Id>();
    const workspaces = this.opts.workspaces();
    if (workspaces.length === 0) return owners;
    try {
      const cwds = parseLsofCwds(await this.opts.lsof(['-a', '-d', 'cwd', '-Fpn', '-p', pids.join(',')]));
      if (cwds.size === 0) return owners;
      // lsof reports resolved paths, while a stored workspace path may go through a symlink.
      const roots: Root[] = [];
      for (const ws of workspaces) {
        roots.push({ id: ws.id, path: ws.path });
        try {
          const real = await fs.realpath(ws.path);
          if (real !== ws.path) roots.push({ id: ws.id, path: real });
        } catch {
          // The folder is gone: nothing can be running in it.
        }
      }
      for (const [pid, cwd] of cwds) {
        const id = owningWorkspace(cwd, roots);
        if (id) owners.set(pid, id);
      }
    } catch {
      // Keep the list without owners.
    }
    return owners;
  }
}
