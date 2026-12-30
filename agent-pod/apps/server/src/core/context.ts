import type { FastifyInstance } from 'fastify';
import type {
  AccountInfo,
  AntigravityInfo,
  AttachmentContent,
  CreateSessionBody,
  CreateWorkspaceBody,
  DiffScope,
  FileDiff,
  GitStatus,
  Id,
  PendingRequest,
  Project,
  RemoveWorkspaceBody,
  RequestResponse,
  SendMessageBody,
  Session,
  TerminalInfo,
  TranscriptPage,
  UpdateSessionBody,
  Workspace,
} from '@pod/protocol';
import type { Auth } from './auth.ts';
import type { Bus } from './bus.ts';
import type { Config } from './config.ts';
import type { Db } from './db.ts';
import type { Network } from './network.ts';

/** Implemented by modules/projects. */
export interface WorktreeService {
  /** The workspace for the project's own checkout, created on first use. */
  ensureMainWorkspace(projectId: Id): Promise<Workspace>;
  /** The built-in project that holds chats started without one, created on first use. */
  ensureChatsProject(): Promise<Project>;
  /** The project for a folder: the existing one, or a new record for it. */
  ensureProject(dir: string): Promise<Project>;
  /** Create a git worktree on a new or existing branch and register it. */
  createWorkspace(projectId: Id, body: CreateWorkspaceBody): Promise<Workspace>;
  removeWorkspace(workspaceId: Id, body?: RemoveWorkspaceBody): Promise<void>;
}

/** Implemented by modules/claude. */
export interface CreateSessionOptions {
  origin?: Session['origin'];
  automationId?: Id | null;
}

export interface SessionService {
  create(body: CreateSessionBody, opts?: CreateSessionOptions): Promise<Session>;
  send(sessionId: Id, body: SendMessageBody): Promise<{ queued: boolean }>;
  interrupt(sessionId: Id): Promise<void>;
  /** Stop the live process and forget runtime state. The record stays. */
  shutdown(sessionId: Id): Promise<void>;
  pendingRequests(): PendingRequest[];
  account(): AccountInfo | null;
  /**
   * Run a single prompt with no tools and no persisted session, in `cwd`,
   * and return the text. Used for small helpers such as commit messages.
   */
  oneShot(opts: { cwd: string; prompt: string; model?: string; timeoutMs?: number }): Promise<string>;
}

/**
 * Implemented by modules/antigravity. Sessions whose `engine` is "antigravity"
 * are conversations of the Antigravity desktop app; the session routes hand
 * their calls over here.
 */
export interface AntigravityService {
  info(): AntigravityInfo;
  pendingRequests(): PendingRequest[];
  create(body: CreateSessionBody): Promise<Session>;
  send(sessionId: Id, body: SendMessageBody): Promise<{ queued: boolean }>;
  interrupt(sessionId: Id): Promise<void>;
  retry(sessionId: Id): Promise<void>;
  update(sessionId: Id, body: UpdateSessionBody): Promise<Session>;
  remove(sessionId: Id): Promise<void>;
  markRead(sessionId: Id): Session;
  markAllRead(): void;
  sendQueuedNow(sessionId: Id, messageId: Id): Promise<Session>;
  answerRequest(sessionId: Id, requestId: Id, response: RequestResponse): Promise<void>;
  /** Bring the mirrored transcript up to date with the app's file, then page it. */
  transcript(sessionId: Id, opts: { before?: number; limit?: number }): Promise<TranscriptPage>;
  attachment(sessionId: Id, attachmentId: Id): Promise<AttachmentContent>;
}

/** Implemented by modules/git. */
export interface GitService {
  status(workspaceId: Id): Promise<GitStatus>;
  /** The diff of a scope, as the review panel reads it. */
  diff(workspaceId: Id, scope: DiffScope, path?: string): Promise<FileDiff[]>;
  /** Recompute Workspace.git and publish `git.changed`. Safe to call often. */
  refreshSummary(workspaceId: Id): Promise<void>;
}

/** Implemented by modules/terminal. */
export interface TerminalService {
  list(): TerminalInfo[];
  closeForWorkspace(workspaceId: Id): void;
}

/** What a push notification carries. Already redacted by the sender. */
export interface PushMessage {
  title: string;
  body: string;
  sessionId: Id;
  /** Groups notifications of one session on the device, so a newer one replaces the older. */
  tag: string;
}

/** Implemented by modules/push. */
export interface PushService {
  /** Number of devices that asked for notifications. */
  deviceCount(): number;
  /** Deliver to every device. Never throws; a device that is gone is forgotten. */
  send(message: PushMessage): Promise<void>;
}

/**
 * Cross-module calls go through this registry. Each module assigns its
 * implementation during `register`; consumers read it lazily at call time,
 * so registration order between modules does not matter.
 */
export interface Services {
  worktrees: WorktreeService;
  sessions: SessionService;
  git: GitService;
  terminals: TerminalService;
  push: PushService;
  antigravity: AntigravityService;
}

export interface AppContext {
  config: Config;
  db: Db;
  bus: Bus;
  auth: Auth;
  network: Network;
  /** Environment for child processes: the user's login-shell environment. */
  env: NodeJS.ProcessEnv;
  services: Services;
}

export interface PodModule {
  name: string;
  /** Add routes and assign services. Must not start background work. */
  register(app: FastifyInstance, ctx: AppContext): void | Promise<void>;
  /** Called once the server is listening. */
  start?(ctx: AppContext): void | Promise<void>;
  /** Called on shutdown. Must stop child processes it owns. */
  stop?(ctx: AppContext): void | Promise<void>;
}

/** A registry whose entries throw a clear error until a module fills them in. */
export function createServices(): Services {
  const missing = (name: string) =>
    new Proxy(
      {},
      {
        get() {
          throw new Error(`Service "${name}" is not registered`);
        },
      },
    );
  return {
    worktrees: missing('worktrees') as WorktreeService,
    sessions: missing('sessions') as SessionService,
    git: missing('git') as GitService,
    terminals: missing('terminals') as TerminalService,
    push: missing('push') as PushService,
    antigravity: missing('antigravity') as AntigravityService,
  };
}
