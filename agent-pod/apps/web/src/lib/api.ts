import {
  PRODUCT_NAME,
  type AccountInfo,
  type Analytics,
  type AntigravityInfo,
  type ApiError,
  type AttachmentContent,
  type Automation,
  type Checkpoint,
  type ComparisonResult,
  type ClaudeEnvironment,
  type CommitBody,
  type CommitInfo,
  type CreateAutomationBody,
  type CreateComparisonBody,
  type CreateProjectBody,
  type CreatePullRequestBody,
  type CreateSessionBody,
  type CreateTerminalBody,
  type CreateWorkspaceBody,
  type DiffScope,
  type FileContent,
  type FileDiff,
  type FileEntry,
  type GitStatus,
  type HandoffSessionBody,
  type Id,
  type ImportableSession,
  type ListeningPort,
  type MergeIntoBaseBody,
  type ModelInfo,
  type PairingInfo,
  type PingResponse,
  type Project,
  type PushDevice,
  type PushInfo,
  type PushSubscriptionBody,
  type RemoveWorkspaceBody,
  type RequestResponse,
  type RestoreCheckpointResult,
  type SearchResponse,
  type SendMessageBody,
  type Session,
  type Settings,
  type SlashCommandInfo,
  type Snapshot,
  type TerminalInfo,
  type TranscriptPage,
  type UpdateAutomationBody,
  type UpdateProjectBody,
  type UpdateSessionBody,
  type Workspace,
  type WriteFileBody,
} from '@pod/protocol';
import { getToken } from './token.ts';

export class PodApiError extends Error {
  constructor(
    public readonly status: number,
    public readonly code: string,
    message: string,
  ) {
    super(message);
    this.name = 'PodApiError';
  }
}

type Query = Record<string, string | number | boolean | null | undefined>;

function withQuery(path: string, query?: Query): string {
  if (!query) return path;
  const params = new URLSearchParams();
  for (const [key, value] of Object.entries(query)) {
    if (value !== undefined && value !== null && value !== '') params.set(key, String(value));
  }
  const qs = params.toString();
  return qs ? `${path}?${qs}` : path;
}

async function request<T>(method: string, path: string, body?: unknown, query?: Query): Promise<T> {
  const headers: Record<string, string> = {};
  const token = getToken();
  if (token) headers.Authorization = `Bearer ${token}`;
  if (body !== undefined) headers['Content-Type'] = 'application/json';
  let res: Response;
  try {
    res = await fetch(withQuery(`/api${path}`, query), {
      method,
      headers,
      body: body === undefined ? undefined : JSON.stringify(body),
    });
  } catch {
    throw new PodApiError(0, 'offline', `Cannot reach ${PRODUCT_NAME} on this address`);
  }
  if (!res.ok) {
    let code = 'http_error';
    let message = `Request failed (${res.status})`;
    try {
      const parsed = (await res.json()) as ApiError;
      code = parsed.error?.code ?? code;
      message = parsed.error?.message ?? message;
    } catch {
      // Not JSON: keep the generic message.
    }
    throw new PodApiError(res.status, code, message);
  }
  if (res.status === 204) return undefined as T;
  return (await res.json()) as T;
}

/** A route that answers with a document rather than JSON, such as an export. */
async function requestText(path: string): Promise<string> {
  const headers: Record<string, string> = {};
  const token = getToken();
  if (token) headers.Authorization = `Bearer ${token}`;
  let res: Response;
  try {
    res = await fetch(`/api${path}`, { headers });
  } catch {
    throw new PodApiError(0, 'offline', `Cannot reach ${PRODUCT_NAME} on this address`);
  }
  if (!res.ok) {
    let message = `Request failed (${res.status})`;
    try {
      message = ((await res.json()) as ApiError).error?.message ?? message;
    } catch {
      // Not JSON: keep the generic message.
    }
    throw new PodApiError(res.status, 'http_error', message);
  }
  return res.text();
}

const get = <T>(path: string, query?: Query) => request<T>('GET', path, undefined, query);
const post = <T>(path: string, body?: unknown) => request<T>('POST', path, body ?? {});
const patch = <T>(path: string, body: unknown) => request<T>('PATCH', path, body);
const put = <T>(path: string, body: unknown) => request<T>('PUT', path, body);
const del = <T>(path: string, body?: unknown) => request<T>('DELETE', path, body);

type Ok = { ok: true };

/** Typed client for every daemon route. Features call these, never `fetch`. */
export const api = {
  ping: () => get<PingResponse>('/ping'),
  state: () => get<Snapshot>('/state'),

  settings: {
    get: () => get<Settings>('/settings'),
    update: (body: Partial<Settings>) => patch<Settings>('/settings', body),
  },
  pairing: {
    get: () => get<PairingInfo>('/pairing'),
    rotate: () => post<PairingInfo>('/pairing/rotate'),
  },
  ports: () => get<ListeningPort[]>('/ports'),
  dirs: (path?: string) =>
    get<{ path: string; parent: string | null; dirs: { name: string; path: string; isGitRepo: boolean }[] }>(
      '/fs/dirs',
      { path },
    ),

  projects: {
    create: (body: CreateProjectBody) => post<Project>('/projects', body),
    update: (id: Id, body: UpdateProjectBody) => patch<Project>(`/projects/${id}`, body),
    remove: (id: Id) => del<Ok>(`/projects/${id}`),
    branches: (id: Id) => get<{ current: string | null; branches: string[] }>(`/projects/${id}/branches`),
    createWorkspace: (id: Id, body: CreateWorkspaceBody) => post<Workspace>(`/projects/${id}/workspaces`, body),
  },
  workspaces: {
    remove: (id: Id, body: RemoveWorkspaceBody = {}) => del<Ok>(`/workspaces/${id}`, body),
  },

  sessions: {
    create: (body: CreateSessionBody) => post<Session>('/sessions', body),
    update: (id: Id, body: UpdateSessionBody) => patch<Session>(`/sessions/${id}`, body),
    remove: (id: Id) => del<Ok>(`/sessions/${id}`),
    transcript: (id: Id, query: { before?: number; limit?: number } = {}) =>
      get<TranscriptPage>(`/sessions/${id}/transcript`, query),
    send: (id: Id, body: SendMessageBody) => post<{ ok: true; queued: boolean }>(`/sessions/${id}/messages`, body),
    interrupt: (id: Id) => post<Ok>(`/sessions/${id}/interrupt`),
    read: (id: Id) => post<Session>(`/sessions/${id}/read`),
    retry: (id: Id) => post<Ok>(`/sessions/${id}/retry`),
    check: (id: Id) => post<Session>(`/sessions/${id}/check`),
    review: (id: Id) => post<Session>(`/sessions/${id}/review`),
    readAll: () => post<Ok>('/sessions/read-all'),
    removeQueued: (id: Id, messageId: Id) => del<Session>(`/sessions/${id}/queue/${messageId}`),
    sendQueuedNow: (id: Id, messageId: Id) => post<Session>(`/sessions/${id}/queue/${messageId}/send-now`),
    respond: (id: Id, requestId: Id, body: RequestResponse) =>
      post<Ok>(`/sessions/${id}/requests/${requestId}`, body),
    attachment: (id: Id, attachmentId: Id) =>
      get<AttachmentContent>(`/sessions/${id}/attachments/${attachmentId}`),
    exportMarkdown: (id: Id) => requestText(`/sessions/${id}/export`),
    handoff: (id: Id, body: HandoffSessionBody) => post<Session>(`/sessions/${id}/handoff`, body),
  },
  comparisons: {
    create: (body: CreateComparisonBody) => post<ComparisonResult>('/comparisons', body),
  },
  checkpoints: {
    list: (sessionId: Id) => get<Checkpoint[]>(`/sessions/${sessionId}/checkpoints`),
    create: (sessionId: Id, label?: string) =>
      post<Checkpoint | null>(`/sessions/${sessionId}/checkpoints`, label ? { label } : {}),
    restore: (id: Id) => post<RestoreCheckpointResult>(`/checkpoints/${id}/restore`),
    remove: (id: Id) => del<Ok>(`/checkpoints/${id}`),
  },
  search: (q: string, limit = 30) => get<SearchResponse>('/search', { q, limit }),
  antigravity: {
    status: () => get<AntigravityInfo>('/antigravity/status'),
    rescan: () => post<AntigravityInfo>('/antigravity/rescan'),
    launch: () => post<AntigravityInfo>('/antigravity/launch'),
    refreshLimits: () => post<AntigravityInfo>('/antigravity/limits/refresh'),
    models: () => get<ModelInfo[]>('/antigravity/models'),
    commands: () => get<SlashCommandInfo[]>('/antigravity/commands'),
    environment: (workspaceId?: Id) => get<ClaudeEnvironment>('/antigravity/environment', { workspaceId }),
    open: (id: Id) => post<Ok>(`/antigravity/sessions/${id}/open`),
  },
  claude: {
    models: () => get<ModelInfo[]>('/claude/models'),
    commands: (workspaceId?: Id) => get<SlashCommandInfo[]>('/claude/commands', { workspaceId }),
    account: () => get<AccountInfo>('/claude/account'),
    refreshLimits: () => post<AccountInfo>('/claude/limits/refresh'),
    environment: (workspaceId?: Id) => get<ClaudeEnvironment>('/claude/environment', { workspaceId }),
    importable: (projectId: Id) => get<ImportableSession[]>('/claude/importable', { projectId }),
  },

  git: {
    status: (workspaceId: Id) => get<GitStatus>(`/workspaces/${workspaceId}/git/status`),
    diff: (workspaceId: Id, scope: DiffScope, path?: string) =>
      get<FileDiff[]>(`/workspaces/${workspaceId}/git/diff`, { scope, path }),
    log: (workspaceId: Id, limit = 30) => get<CommitInfo[]>(`/workspaces/${workspaceId}/git/log`, { limit }),
    stage: (workspaceId: Id, paths: string[]) => post<GitStatus>(`/workspaces/${workspaceId}/git/stage`, { paths }),
    unstage: (workspaceId: Id, paths: string[]) =>
      post<GitStatus>(`/workspaces/${workspaceId}/git/unstage`, { paths }),
    discard: (workspaceId: Id, paths: string[]) =>
      post<GitStatus>(`/workspaces/${workspaceId}/git/discard`, { paths }),
    commit: (workspaceId: Id, body: CommitBody) => post<GitStatus>(`/workspaces/${workspaceId}/git/commit`, body),
    push: (workspaceId: Id) => post<GitStatus>(`/workspaces/${workspaceId}/git/push`),
    pull: (workspaceId: Id) => post<GitStatus>(`/workspaces/${workspaceId}/git/pull`),
    createPr: (workspaceId: Id, body: CreatePullRequestBody) =>
      post<GitStatus>(`/workspaces/${workspaceId}/git/pr`, body),
    suggestCommit: (workspaceId: Id) => post<{ message: string }>(`/workspaces/${workspaceId}/git/suggest-commit`),
    rebase: (workspaceId: Id) => post<GitStatus>(`/workspaces/${workspaceId}/git/rebase`),
    mergeIntoBase: (workspaceId: Id, body: MergeIntoBaseBody) =>
      post<GitStatus>(`/workspaces/${workspaceId}/git/merge-into-base`, body),
  },

  push: {
    info: () => get<PushInfo>('/push'),
    subscribe: (body: PushSubscriptionBody) => post<PushDevice>('/push/subscriptions', body),
    unsubscribe: (endpoint: string) => del<Ok>('/push/subscriptions', { endpoint }),
    test: () => post<Ok>('/push/test'),
  },

  files: {
    list: (workspaceId: Id, dir = '') => get<FileEntry[]>(`/workspaces/${workspaceId}/files`, { dir }),
    search: (workspaceId: Id, q: string, limit = 40) =>
      get<FileEntry[]>(`/workspaces/${workspaceId}/files/search`, { q, limit }),
    read: (workspaceId: Id, path: string) => get<FileContent>(`/workspaces/${workspaceId}/file`, { path }),
    write: (workspaceId: Id, body: WriteFileBody) => put<FileContent>(`/workspaces/${workspaceId}/file`, body),
  },

  terminals: {
    list: () => get<TerminalInfo[]>('/terminals'),
    create: (workspaceId: Id, body: CreateTerminalBody) =>
      post<TerminalInfo>(`/workspaces/${workspaceId}/terminals`, body),
    remove: (id: Id) => del<Ok>(`/terminals/${id}`),
  },

  automations: {
    list: () => get<Automation[]>('/automations'),
    create: (body: CreateAutomationBody) => post<Automation>('/automations', body),
    update: (id: Id, body: UpdateAutomationBody) => patch<Automation>(`/automations/${id}`, body),
    remove: (id: Id) => del<Ok>(`/automations/${id}`),
    run: (id: Id) => post<Session>(`/automations/${id}/run`),
  },
  analytics: (days = 14) => get<Analytics>('/analytics', { days }),
};

export function describeError(err: unknown): string {
  if (err instanceof PodApiError) return err.message;
  if (err instanceof Error) return err.message;
  return 'Something went wrong';
}
