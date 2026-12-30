import https from 'node:https';
import http from 'node:http';
import type { AntigravityQuotaBucket } from '@pod/protocol';
import { createLogger } from '../../core/log.ts';
import { run } from '../../util/exec.ts';

const log = createLogger('antigravity-rpc');

/**
 * The service the app's language server exposes to its own window: a
 * Connect-RPC JSON API behind a self-signed certificate on loopback. Each
 * running Antigravity client profile starts its own `language_server_real`
 * with its own `--csrf_token` and listening ports, so tokens must stay paired
 * strictly with the ports of their own PID.
 */
const SERVICE = 'exa.language_server_pb.LanguageServerService';
const RPC_TIMEOUT_MS = 5_000;

export interface RpcEndpoint {
  pid: number;
  baseUrl: string;
  csrfToken: string;
}

export interface RpcDiscovery {
  /** Origins of the app's pages, e.g. "https://127.0.0.1:61330", in order of preference. */
  pageOrigins(): Promise<string[]>;
}

/** Every standalone `language_server_real` process with its PID and CSRF token. */
export async function findLanguageServers(env: NodeJS.ProcessEnv): Promise<{ pid: number; csrfToken: string }[]> {
  let out: string;
  try {
    out = (await run('/bin/ps', ['-axo', 'pid=,command='], { env, timeoutMs: 4000 })).stdout;
  } catch (err) {
    log.debug('ps failed', err);
    return [];
  }
  const servers: { pid: number; csrfToken: string }[] = [];
  for (const raw of out.split('\n')) {
    const line = raw.trim();
    if (!line.includes('language_server_real') || line.includes('multicall')) continue;
    const token = /--csrf_token[ =]([^\s]+)/.exec(line)?.[1];
    const pid = Number(line.split(/\s+/)[0]);
    if (token && Number.isInteger(pid) && pid > 0) {
      servers.push({ pid, csrfToken: token });
    }
  }
  return servers;
}

/** First language server process, preserved for callers/tests expecting a single result. */
export async function findLanguageServer(env: NodeJS.ProcessEnv): Promise<{ pid: number; csrfToken: string } | null> {
  return (await findLanguageServers(env))[0] ?? null;
}

/** Loopback ports a specific language server PID listens on, through lsof. */
export async function listeningPorts(pid: number, env: NodeJS.ProcessEnv): Promise<number[]> {
  try {
    const result = await run('/usr/sbin/lsof', ['-nP', '-iTCP', '-sTCP:LISTEN', '-a', '-p', String(pid)], { env, timeoutMs: 4000 });
    const ports: number[] = [];
    for (const line of result.stdout.split('\n')) {
      const match = /(?:127\.0\.0\.1|localhost):(\d+)/.exec(line);
      if (match) {
        const port = Number(match[1]);
        if (!ports.includes(port)) ports.push(port);
      }
    }
    return ports;
  } catch {
    return [];
  }
}

function parseIsoMs(raw: unknown): number | null {
  if (typeof raw !== 'string' || !raw.trim()) return null;
  const ts = Date.parse(raw);
  return Number.isFinite(ts) ? ts : null;
}

function shortPoolLabel(name: string): string {
  const lower = name.toLowerCase();
  if (lower.includes('gemini')) return 'Gemini';
  if (lower.includes('claude')) return 'Claude 3P';
  if (lower.includes('gpt')) return 'GPT 3P';
  return name.replace(/\s+models?$/i, '').trim() || 'Quota';
}

/** A share left, 0..100. Proto3 JSON omits zero, so a bucket with only a reset time is used up. */
function remainingPercentOf(fraction: unknown, resetsAt: number | null): number | null {
  if (typeof fraction === 'number' && Number.isFinite(fraction)) return Math.round(Math.max(0, Math.min(1, fraction)) * 100);
  return resetsAt === null ? null : 0;
}

/**
 * Parse quota windows out of RetrieveUserQuotaSummary, which has a five-hour
 * and a weekly bucket per model group, or out of GetUserStatus, which only
 * knows the five-hour one. Labels read "<pool> 5h" or "<pool> Week".
 */
export function parseQuotaSummary(
  summary: Record<string, unknown> | null,
  userStatus?: Record<string, unknown> | null,
): AntigravityQuotaBucket[] {
  const buckets: AntigravityQuotaBucket[] = [];
  const response = (summary?.response ?? summary) as Record<string, unknown> | null;
  const groups = Array.isArray(response?.groups) ? (response.groups as Record<string, unknown>[]) : [];
  for (const group of groups) {
    const poolName = typeof group?.displayName === 'string' ? group.displayName.trim() : '';
    if (!poolName) continue;
    const pool = shortPoolLabel(poolName);
    const windows: AntigravityQuotaBucket[] = [];
    for (const bucket of Array.isArray(group.buckets) ? (group.buckets as Record<string, unknown>[]) : []) {
      const resetsAt = parseIsoMs(bucket?.resetTime);
      const remainingPercent = remainingPercentOf(bucket?.remainingFraction, resetsAt);
      if (remainingPercent === null) continue;
      const window = typeof bucket?.window === 'string' && bucket.window.toLowerCase().includes('week') ? 'Week' : '5h';
      windows.push({
        id: typeof bucket?.bucketId === 'string' && bucket.bucketId ? bucket.bucketId : `${pool}-${window}`,
        label: `${pool} ${window}`,
        remainingPercent,
        usedPercent: 100 - remainingPercent,
        resetsAt,
      });
    }
    // The app lists the week first. The short window comes first here, as in the Claude Code limits.
    windows.sort((a, b) => Number(a.label.endsWith('Week')) - Number(b.label.endsWith('Week')));
    buckets.push(...windows);
  }
  if (buckets.length) return buckets;

  // Fallback: per-model quotaInfo embedded in GetUserStatus.
  const user = ((userStatus?.userStatus ?? userStatus) ?? {}) as Record<string, unknown>;
  const data = (user.cascadeModelConfigData ?? {}) as Record<string, unknown>;
  const configs = Array.isArray(data.clientModelConfigs) ? (data.clientModelConfigs as Record<string, unknown>[]) : [];
  const seen = new Set<string>();
  for (const cfg of configs) {
    const label = typeof cfg?.label === 'string' ? cfg.label : '';
    const quota = (cfg?.quotaInfo ?? null) as Record<string, unknown> | null;
    if (!label || !quota || typeof quota.remainingFraction !== 'number') continue;
    const pool = shortPoolLabel(label);
    if (seen.has(pool)) continue;
    seen.add(pool);
    const remPct = Math.max(0, Math.min(100, Math.round(quota.remainingFraction * 100)));
    buckets.push({
      id: `pool:${pool}`,
      label: `${pool} 5h`,
      remainingPercent: remPct,
      usedPercent: 100 - remPct,
      resetsAt: parseIsoMs(quota.resetTime),
    });
  }
  return buckets.slice(0, 4);
}

export class LanguageServerClient {
  private cached: RpcEndpoint | null = null;
  private readonly agent = new https.Agent({ rejectUnauthorized: false, keepAlive: false });

  constructor(
    private readonly env: NodeJS.ProcessEnv,
    private readonly discovery: RpcDiscovery,
  ) {}

  private async endpoints(): Promise<RpcEndpoint[]> {
    const servers = await findLanguageServers(this.env);
    if (!servers.length) return [];

    const pageOrigins = await this.discovery.pageOrigins();
    const out: RpcEndpoint[] = [];
    const seen = new Set<string>();

    // Pair every language_server_real process strictly with its own PID's listening ports.
    await Promise.all(
      servers.map(async (server) => {
        const ports = await listeningPorts(server.pid, this.env);
        const portSet = new Set(ports.map(String));
        // Prefer page origins owned by this PID first, then all other HTTPS ports of this PID.
        for (const origin of pageOrigins) {
          try {
            const port = new URL(origin).port;
            if (portSet.has(port)) {
              const key = `${server.pid}:${origin}`;
              if (!seen.has(key)) {
                seen.add(key);
                out.push({ pid: server.pid, baseUrl: origin, csrfToken: server.csrfToken });
              }
            }
          } catch {
            // Skip malformed origin.
          }
        }
        for (const port of ports) {
          const baseUrl = `https://127.0.0.1:${port}`;
          const key = `${server.pid}:${baseUrl}`;
          if (!seen.has(key)) {
            seen.add(key);
            out.push({ pid: server.pid, baseUrl, csrfToken: server.csrfToken });
          }
        }
      }),
    );

    // Fallback when lsof is unavailable (sandboxed environment with a single server).
    if (!out.length && servers.length === 1 && servers[0]) {
      const only = servers[0];
      for (const origin of pageOrigins) {
        out.push({ pid: only.pid, baseUrl: origin, csrfToken: only.csrfToken });
      }
    }
    return out;
  }

  private post(endpoint: RpcEndpoint, method: string, body: unknown, timeoutMs: number): Promise<{ status: number; body: string }> {
    return new Promise((resolve, reject) => {
      const url = new URL(`${endpoint.baseUrl}/${SERVICE}/${method}`);
      const payload = JSON.stringify(body);
      const transport = url.protocol === 'https:' ? https : http;
      const req = transport.request(
        url,
        {
          method: 'POST',
          agent: url.protocol === 'https:' ? this.agent : undefined,
          headers: {
            'Content-Type': 'application/json',
            'Connect-Protocol-Version': '1',
            'x-codeium-csrf-token': endpoint.csrfToken,
            'Content-Length': Buffer.byteLength(payload),
          },
          timeout: timeoutMs,
        },
        (res) => {
          const chunks: Buffer[] = [];
          res.on('data', (chunk: Buffer) => chunks.push(chunk));
          res.on('end', () => resolve({ status: res.statusCode ?? 0, body: Buffer.concat(chunks).toString('utf8') }));
        },
      );
      req.on('timeout', () => req.destroy(new Error('Language server did not answer in time')));
      req.on('error', reject);
      req.end(payload);
    });
  }

  /**
   * Call one method. The endpoint found last time is tried first; after a
   * failure it is dropped and discovery runs across all running profiles.
   */
  async call<T = unknown>(method: string, body: unknown, timeoutMs = RPC_TIMEOUT_MS): Promise<T | null> {
    const discovered = await this.endpoints();
    const candidates = this.cached
      ? [this.cached, ...discovered.filter((e) => e.baseUrl !== this.cached?.baseUrl || e.csrfToken !== this.cached?.csrfToken)]
      : discovered;
    for (const endpoint of candidates) {
      try {
        const res = await this.post(endpoint, method, body, timeoutMs);
        if (res.status >= 200 && res.status < 300) {
          this.cached = endpoint;
          if (!res.body.trim()) return {} as T;
          try {
            return JSON.parse(res.body) as T;
          } catch {
            return {} as T;
          }
        }
        log.debug(`${method} answered ${res.status} at ${endpoint.baseUrl}`);
      } catch (err) {
        log.debug(`${method} failed at ${endpoint.baseUrl}`, err);
      }
      if (this.cached?.baseUrl === endpoint.baseUrl && this.cached?.csrfToken === endpoint.csrfToken) {
        this.cached = null;
      }
    }
    return null;
  }

  /** Resume a conversation without repeating the user's prompt: the app's own retry. */
  async retry(cascadeId: string): Promise<boolean> {
    return (await this.call('SendUserCascadeMessage', { cascadeId, items: [] })) !== null;
  }

  async markRead(cascadeIds: string[]): Promise<boolean> {
    if (!cascadeIds.length) return true;
    return (
      (await this.call(
        'UpdateConversationAnnotations',
        { cascadeIds, annotations: { markedAsUnread: false, lastUserViewTime: new Date().toISOString() }, mergeAnnotations: true },
        3_000,
      )) !== null
    );
  }

  async setArchived(cascadeId: string, archived: boolean): Promise<boolean> {
    return (
      (await this.call(
        'UpdateConversationAnnotations',
        { cascadeIds: [cascadeId], annotations: { archived, archivalStatusTimestamp: new Date().toISOString() }, mergeAnnotations: true },
        3_000,
      )) !== null
    );
  }

  async setPinned(cascadeId: string, pinned: boolean): Promise<boolean> {
    return (
      (await this.call('UpdateConversationAnnotations', { cascadeIds: [cascadeId], annotations: { pinned }, mergeAnnotations: true }, 3_000)) !==
      null
    );
  }

  async deleteConversation(cascadeId: string): Promise<boolean> {
    return (await this.call('DeleteCascadeTrajectory', { cascadeId })) !== null;
  }

  /** The signed-in account with its plan and the model catalog, as the app shows them. */
  userStatus(): Promise<Record<string, unknown> | null> {
    return this.call<Record<string, unknown>>('GetUserStatus', {}, 3_000);
  }

  /** Active model quota windows reported by the language server. */
  async quotas(): Promise<AntigravityQuotaBucket[]> {
    const [summary, status] = await Promise.all([
      this.call<Record<string, unknown>>('RetrieveUserQuotaSummary', {}, 3_000),
      this.userStatus(),
    ]);
    return parseQuotaSummary(summary, status);
  }

  forget(): void {
    this.cached = null;
  }
}
