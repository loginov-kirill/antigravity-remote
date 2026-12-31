import { randomUUID } from 'node:crypto';
import fs from 'node:fs';
import fsp from 'node:fs/promises';
import path from 'node:path';
import type { CanUseTool, SDKMessage, SDKResultMessage, SDKUserMessage } from '@anthropic-ai/claude-agent-sdk';
import {
  isLive,
  type AccountInfo,
  type Attachment,
  type AttachmentContent,
  type ClaudeEnvironment,
  type CreateSessionBody,
  type Effort,
  type Id,
  type ImportableSession,
  type ModelInfo,
  type PendingRequest,
  type PermissionMode,
  type Project,
  type QueuedMessage,
  type RequestResponse,
  type SendMessageBody,
  type Session,
  type SessionPhase,
  type SlashCommandInfo,
  type TranscriptItem,
  type TranscriptPage,
  type UpdateSessionBody,
  type UserItem,
  type Workspace,
  PRODUCT_NAME,
} from '@pod/protocol';
import type { AppContext, CreateSessionOptions, SessionService } from '../../core/context.ts';
import { createLogger } from '../../core/log.ts';
import { appendUsage } from '../../core/usage-log.ts';
import { badRequest, conflict, errorMessage, HttpError, notFound } from '../../util/errors.ts';
import { newId } from '../../util/ids.ts';
import { resolveInside } from '../../util/paths.ts';
import { Catalog } from './catalog.ts';
import { exportFileName, transcriptToMarkdown } from './export.ts';
import { historyToItems, type StoredMessage } from './history.ts';
import { InputQueue } from './input-queue.ts';
import { TranscriptMapper, type MapperEvent } from './mapper.ts';
import { modeLabel, RequestBroker } from './requests.ts';
import { asRecord, asString, clip, composeMessageText, DEFAULT_TITLE, deriveTitle, previewOf } from './text.ts';
import { parseTodos } from './todos.ts';
import { isAgentTool, isFileChangingTool } from './tool-summary.ts';
import type { ClaudeDeps, LiveQuery } from './types.ts';
import {
  addUsage,
  contextTokens,
  contextWindowFor,
  cumulativeUsage,
  EMPTY_SESSION_USAGE,
  fillRatio,
  usageDelta,
  type UsageTotals,
} from './usage.ts';

const log = createLogger('claude');

/** Activity lines change with every tool call; clients get at most a few updates per second. */
const LAZY_SAVE_MS = 300;
const GIT_REFRESH_MS = 600;
const INTERRUPT_TIMEOUT_MS = 8_000;
const SWEEP_MS = 30_000;
/** How often to check whether the plan limits went stale. */
const LIMITS_CHECK_MS = 15_000;
/** How long `stop` waits for closed processes to end. The SDK force-kills after about 2 s. */
const STOP_WAIT_MS = 5_000;
const ONE_SHOT_TIMEOUT_MS = 60_000;

const IMAGE_TYPES = new Set(['image/png', 'image/jpeg', 'image/gif', 'image/webp']);
/** The API refuses larger inline images; bigger ones are handed over as files instead. */
const MAX_INLINE_IMAGE_BYTES = 5 * 1024 * 1024;
const MAX_ATTACHMENT_BYTES = 32 * 1024 * 1024;
const MAX_QUEUE = 50;
const RESTART_NOTE = 'Interrupted by a restart';

type MessageContent = SDKUserMessage['message']['content'];
type ContentBlock = Exclude<MessageContent, string>[number];
type ImageMediaType = 'image/png' | 'image/jpeg' | 'image/gif' | 'image/webp';

interface Outgoing {
  text: string;
  attachments: Attachment[];
}

interface DeliverOptions {
  /** Jump ahead of the running turn. */
  now?: boolean;
  /** False when the message is already in the transcript (retry). */
  record?: boolean;
  /** Whether a person typed it just now, as opposed to a scheduled prompt. */
  human?: boolean;
}

/** One live Claude Code process and what Pod knows about its current turn. */
interface Runtime {
  sessionId: Id;
  workspaceId: Id;
  projectId: Id;
  cwd: string;
  query: LiveQuery;
  input: InputQueue<SDKUserMessage>;
  mapper: TranscriptMapper;
  /** The mode the process was started in. Bypass can only be entered at launch. */
  launchMode: PermissionMode;
  resumed: boolean;
  lastActivityAt: number;
  /** Messages pushed to the process that no `result` has answered yet, by uuid. */
  sent: Map<string, SDKUserMessage>;
  /** The CLI names the answered messages in its results. Older ones do not. */
  echoSeen: boolean;
  initSeen: boolean;
  closing: boolean;
  interrupting: boolean;
  interruptedAt: number;
  resumeFailed: boolean;
  /** A setting that cannot be changed on a live process: restart once the turn is over. */
  restartWhenIdle: boolean;
  /** Mode chosen by the user that only takes effect after a restart. */
  pendingMode: PermissionMode | null;
  cliMode: PermissionMode | null;
  resolvedModel: string | null;
  lastCumulative: UsageTotals | null;
  contextTokens: number;
  turnAnswer: string | null;
  /** Live subagent tasks, by task id, with the Agent call that started each one. */
  agentTasks: Map<string, string | null>;
  phaseBeforeWaiting: SessionPhase | null;
  retryNoticeId: Id | null;
  stderr: string[];
}

function safeFileName(name: string): string {
  const base = path.basename(name.replace(/\\/g, '/')).replace(/[^A-Za-z0-9._-]+/g, '_').replace(/^\.+/, '');
  return (base || 'file').slice(-120);
}

/** One attachment of this session, looked up in the messages waiting and then in the transcript. */
function findAttachment(
  items: readonly TranscriptItem[],
  queue: readonly QueuedMessage[],
  attachmentId: Id,
): Attachment | null {
  for (const message of queue) {
    const waiting = message.attachments.find((attachment) => attachment.id === attachmentId);
    if (waiting) return waiting;
  }
  // Newest first: a picture is asked for right after it was sent far more often than years later.
  for (let at = items.length - 1; at >= 0; at--) {
    const item = items[at];
    if (item?.kind !== 'user') continue;
    const sent = item.attachments.find((attachment) => attachment.id === attachmentId);
    if (sent) return sent;
  }
  return null;
}

function withTimeout<T>(promise: Promise<T>, ms: number): Promise<T> {
  let timer: NodeJS.Timeout | undefined;
  const timeout = new Promise<never>((_, reject) => {
    timer = setTimeout(() => reject(new Error('Timed out')), ms);
  });
  return Promise.race([promise, timeout]).finally(() => clearTimeout(timer));
}

/**
 * Decide whether a label change wins. Devices stamp each change with their
 * own clock; the newest stamp wins and a stamp at least as new as the stored
 * one is accepted, so a repeated request is harmless. The stamp is kept even
 * when the label is cleared, which is what stops an older "set" from another
 * device bringing a removed label back.
 */
export function resolveLabel(
  stored: Pick<Session, 'label' | 'labelUpdatedAt'>,
  label: Session['label'],
  stamp: number | undefined,
  now: number = Date.now(),
): Pick<Session, 'label' | 'labelUpdatedAt'> | null {
  // A clock far in the future would otherwise lock every other device out.
  const incoming = Math.min(stamp ?? now, now + 60_000);
  if (incoming + 1 <= stored.labelUpdatedAt) return null;
  return { label, labelUpdatedAt: incoming };
}

function resultErrors(result: SDKResultMessage): string[] {
  if (result.subtype === 'success') return result.is_error ? [clip(result.result || 'The turn ended with an error', 600)] : [];
  // Diagnostic lines are for Anthropic's logs, not for the person reading the transcript.
  const errors = result.errors.filter((line) => line && !line.startsWith('[ede_diagnostic]'));
  if (errors.length > 0) return errors.map((line) => clip(line, 600));
  if (result.subtype === 'error_max_turns') return ['Stopped after reaching the turn limit'];
  if (result.subtype === 'error_max_budget_usd') return ['Stopped after reaching the budget limit'];
  return ['The turn ended with an error'];
}

function waitingText(request: PendingRequest | undefined): string {
  if (!request) return 'Waiting for you';
  if (request.kind === 'question') return 'Waiting for your answer';
  if (request.kind === 'plan') return 'Waiting for plan approval';
  return clip(`Needs approval: ${request.summary}`, 120);
}

/**
 * The session is set to bypass but its process started in another mode.
 * Claude Code only enters bypass at launch, so until the process restarts the
 * calls it would ask about come here instead, and Pod answers them the way
 * the chosen mode says: yes, without asking again.
 */
function bypassAwaitingRestart(runtime: Runtime, session: Session): boolean {
  return session.permissionMode === 'bypassPermissions' && runtime.launchMode !== 'bypassPermissions';
}

/**
 * Owns every Pod session: the records, the live Claude Code process behind
 * each active one, and the translation of what those processes emit into
 * transcript items and session state.
 */
export class SessionManager implements SessionService {
  readonly catalog: Catalog;
  readonly requests: RequestBroker;

  private readonly runtimes = new Map<Id, Runtime>();
  /** One per started process, until its message stream has ended. Outlives the entry in `runtimes`. */
  private readonly pumps = new Set<Promise<void>>();
  private readonly starting = new Map<Id, Promise<Runtime>>();
  private readonly lazyPatches = new Map<Id, Partial<Session>>();
  private readonly lazyTimers = new Map<Id, NodeJS.Timeout>();
  private readonly gitTimers = new Map<Id, NodeJS.Timeout>();
  private readonly timers = new Set<NodeJS.Timeout>();
  private readonly oneShots = new Set<AbortController>();
  private sweepTimer: NodeJS.Timeout | null = null;
  private limitsTimer: NodeJS.Timeout | null = null;
  private stopped = false;

  constructor(
    private readonly ctx: AppContext,
    private readonly deps: ClaudeDeps,
  ) {
    this.catalog = new Catalog(ctx, deps);
    this.requests = new RequestBroker(ctx.bus, (sessionId) => this.onRequestsChanged(sessionId));
  }

  // ---------------------------------------------------------------------------
  // Lifecycle
  // ---------------------------------------------------------------------------

  /**
   * A restart ended every process, so a stored session cannot still be
   * running or waiting. Called before the server takes requests, so that no
   * client is ever shown the old state and no message is queued behind a turn
   * that no longer exists. Sessions with a process of this run are left alone.
   */
  recover(): void {
    for (const session of this.ctx.db.sessions.all()) {
      if (this.runtimes.has(session.id)) continue;
      // Records written before runs were timed: the last change is the closest
      // thing to a run start, and keeps the recency lists in a sane order.
      if (session.lastStartedAt === undefined) {
        this.ctx.db.sessions.update(session.id, { lastStartedAt: session.turnStartedAt ?? session.updatedAt });
      }
      const stale = session.activity !== null || session.subagentCount !== 0 || session.pendingRequestCount !== 0;
      if (isLive(session.phase)) {
        // The work was cut off, so it must stand out like any other failed turn and offer a retry.
        // An Antigravity conversation runs in its own app: the mirror finds out how it really ended.
        const failed = session.engine !== 'antigravity';
        this.notice(session.id, failed ? 'error' : 'warn', 'interrupted', RESTART_NOTE);
        this.ctx.db.sessions.update(session.id, {
          phase: failed ? 'error' : 'idle',
          lastError: failed ? RESTART_NOTE : null,
          activity: null,
          subagentCount: 0,
          pendingRequestCount: 0,
          turnStartedAt: null,
          transcriptLength: this.ctx.db.transcripts.length(session.id),
        });
      } else if (stale) {
        this.ctx.db.sessions.update(session.id, { activity: null, subagentCount: 0, pendingRequestCount: 0 });
      }
    }
  }

  start(): void {
    this.stopped = false;
    this.recover();
    if (this.limitsTimer) clearInterval(this.limitsTimer);
    this.limitsTimer = setInterval(() => this.catalog.refreshStaleLimits(), LIMITS_CHECK_MS);
    this.limitsTimer.unref();
    if (this.sweepTimer) clearInterval(this.sweepTimer);
    this.sweepTimer = setInterval(() => this.sweep(), Math.min(SWEEP_MS, Math.max(1_000, this.deps.idleMs / 2)));
    this.sweepTimer.unref();
  }

  /**
   * End every process and timer. Closing is graceful on the SDK's side (end
   * of input, a short grace, then a kill), and the kill is the SDK's timer in
   * this process, so wait for the streams to end before the daemon may exit.
   */
  async stop(): Promise<void> {
    this.stopped = true;
    if (this.limitsTimer) clearInterval(this.limitsTimer);
    this.limitsTimer = null;
    if (this.sweepTimer) clearInterval(this.sweepTimer);
    this.sweepTimer = null;
    for (const timer of [...this.lazyTimers.values(), ...this.gitTimers.values(), ...this.timers]) clearTimeout(timer);
    this.lazyTimers.clear();
    this.gitTimers.clear();
    this.timers.clear();
    for (const id of [...this.lazyPatches.keys()]) this.save(id, {});
    for (const runtime of [...this.runtimes.values()]) this.closeRuntime(runtime);
    for (const controller of this.oneShots) controller.abort();
    this.oneShots.clear();

    if (this.pumps.size === 0) return;
    let timer: NodeJS.Timeout | undefined;
    const gaveUp = new Promise<boolean>((resolve) => {
      timer = setTimeout(() => resolve(true), STOP_WAIT_MS);
    });
    const late = await Promise.race([Promise.allSettled([...this.pumps]).then(() => false), gaveUp]);
    clearTimeout(timer);
    if (late) log.warn(`${this.pumps.size} Claude Code process(es) did not end within ${STOP_WAIT_MS / 1000} s of being closed`);
  }

  /** Close processes that have been quiet for a while. They come back with `resume` on the next message. */
  sweep(): void {
    const now = Date.now();
    for (const runtime of [...this.runtimes.values()]) {
      const session = this.ctx.db.sessions.get(runtime.sessionId);
      if (!session) {
        this.closeRuntime(runtime);
        continue;
      }
      if (
        now - runtime.lastActivityAt < this.deps.idleMs ||
        isLive(session.phase) ||
        runtime.sent.size > 0 ||
        runtime.agentTasks.size > 0 ||
        this.requests.forSession(session.id).length > 0
      ) {
        continue;
      }
      log.debug(`Closing the idle process of session ${session.id}`);
      this.closeRuntime(runtime);
    }
  }

  private later(ms: number, fn: () => void): void {
    const timer = setTimeout(() => {
      this.timers.delete(timer);
      fn();
    }, ms);
    timer.unref();
    this.timers.add(timer);
  }

  // ---------------------------------------------------------------------------
  // Session records
  // ---------------------------------------------------------------------------

  /** Write a change now, together with anything that was waiting to be written. */
  private save(id: Id, patch: Partial<Session>, touch = true): Session | undefined {
    const timer = this.lazyTimers.get(id);
    if (timer) clearTimeout(timer);
    this.lazyTimers.delete(id);
    const pending = this.lazyPatches.get(id);
    this.lazyPatches.delete(id);

    const session = this.ctx.db.sessions.get(id);
    if (!session) return undefined;
    const merged: Partial<Session> = { ...pending, ...patch };
    if (touch) merged.transcriptLength = this.ctx.db.transcripts.length(id);
    const changed = (Object.keys(merged) as (keyof Session)[]).some(
      (key) => JSON.stringify(merged[key]) !== JSON.stringify(session[key]),
    );
    if (!changed) return session;
    if (touch) merged.updatedAt = Date.now();
    return this.ctx.db.sessions.update(id, merged);
  }

  /** Write a change soon. Used for the activity line, which would otherwise broadcast on every tool call. */
  private saveLazy(id: Id, patch: Partial<Session>): void {
    this.lazyPatches.set(id, { ...this.lazyPatches.get(id), ...patch });
    if (this.lazyTimers.has(id)) return;
    const timer = setTimeout(() => {
      this.lazyTimers.delete(id);
      this.save(id, {});
    }, LAZY_SAVE_MS);
    timer.unref();
    this.lazyTimers.set(id, timer);
  }

  private notice(sessionId: Id, level: 'info' | 'warn' | 'error', code: string, text: string): TranscriptItem {
    const [item] = this.ctx.db.transcripts.append(sessionId, {
      id: newId('itm'),
      ts: Date.now(),
      kind: 'notice',
      level,
      code,
      text,
    });
    return item as TranscriptItem;
  }

  private touchProject(projectId: Id): void {
    if (this.ctx.db.projects.get(projectId)) this.ctx.db.projects.update(projectId, { lastActivityAt: Date.now() });
  }

  /** A project whose sessions all come from automations is shown apart from the hand-made ones. */
  private recomputeAutomationFlag(projectId: Id): void {
    const project = this.ctx.db.projects.get(projectId);
    if (!project) return;
    const sessions = this.ctx.db.sessions.filter((session) => session.projectId === projectId);
    const isAutomation =
      !project.isChats && sessions.length > 0 && sessions.every((session) => session.origin === 'automation');
    if (project.isAutomation !== isAutomation) this.ctx.db.projects.update(projectId, { isAutomation });
  }

  /**
   * Remember what the user picked, so the next session in this project starts
   * the same way. Automations have their own settings and do not count. A
   * project only keeps a permission mode of its own while it differs from the
   * one in settings, so an old pick never quietly outranks a changed default.
   * Bypass is still never pinned to a project: it is chosen per session, or
   * set once in settings for every project.
   */
  private remember(
    projectId: Id,
    origin: Session['origin'],
    picked: { model?: string | null; effort?: Effort | null; permissionMode?: PermissionMode },
  ): void {
    if (origin === 'automation') return;
    const project = this.ctx.db.projects.get(projectId);
    if (!project) return;
    const patch: Partial<Project> = {};
    if (picked.model !== undefined && picked.model !== project.defaultModel) patch.defaultModel = picked.model;
    if (picked.effort !== undefined && picked.effort !== project.defaultEffort) patch.defaultEffort = picked.effort;
    if (picked.permissionMode !== undefined) {
      const wanted =
        picked.permissionMode === this.ctx.db.settings.defaultPermissionMode
          ? null
          : picked.permissionMode === 'bypassPermissions'
            ? project.defaultPermissionMode
            : picked.permissionMode;
      if (wanted !== project.defaultPermissionMode) patch.defaultPermissionMode = wanted;
    }
    if (Object.keys(patch).length > 0) this.ctx.db.projects.update(projectId, patch);
  }

  private refreshGit(workspaceId: Id): void {
    if (this.gitTimers.has(workspaceId) || this.stopped) return;
    const timer = setTimeout(() => {
      this.gitTimers.delete(workspaceId);
      try {
        // The git module may still be a placeholder, and a failed refresh must never break a turn.
        void Promise.resolve(this.ctx.services.git.refreshSummary(workspaceId)).catch(() => {});
      } catch {
        // Not registered.
      }
    }, GIT_REFRESH_MS);
    timer.unref();
    this.gitTimers.set(workspaceId, timer);
  }

  // ---------------------------------------------------------------------------
  // Create, update, delete
  // ---------------------------------------------------------------------------

  private async launchable(workspace: Workspace): Promise<string> {
    const claude = await this.deps.detectClaude(this.ctx.env);
    if (!claude.found || !claude.path) {
      throw conflict('Claude Code was not found on this machine. Install it and sign in, then try again.', 'claude_not_found');
    }
    if (!fs.existsSync(workspace.path)) {
      throw conflict(`The folder of this workspace no longer exists: ${workspace.name}`, 'workspace_missing');
    }
    return claude.path;
  }

  async create(body: CreateSessionBody, opts: CreateSessionOptions = {}): Promise<Session> {
    // No project means a chat outside any folder: it lives in the built-in chats project.
    const project = body.projectId
      ? this.ctx.db.projects.require(body.projectId)
      : await this.ctx.services.worktrees.ensureChatsProject();
    const adopt = body.resumeClaudeSessionId ?? null;
    const origin: Session['origin'] = adopt ? 'imported' : (opts.origin ?? 'user');

    let adopted: Awaited<ReturnType<ClaudeDeps['sdk']['sessionInfo']>>;
    if (adopt) {
      if (this.ctx.db.sessions.find((session) => session.claudeSessionId === adopt)) {
        throw conflict(`This conversation is already open in ${PRODUCT_NAME}`, 'already_imported');
      }
      try {
        adopted = await this.deps.sdk.sessionInfo(adopt, project.path);
      } catch (err) {
        log.debug('Could not read the conversation being imported', err);
      }
    }

    let workspace: Workspace;
    if (body.workspaceId) {
      workspace = this.ctx.db.workspaces.require(body.workspaceId);
      if (workspace.projectId !== project.id) throw badRequest('The workspace belongs to another project');
    } else if (adopt) {
      // A conversation can only be resumed from the folder it was started in.
      const cwd = adopted?.cwd ?? null;
      const match = cwd
        ? this.ctx.db.workspaces.find((candidate) => candidate.projectId === project.id && candidate.path === cwd)
        : undefined;
      workspace = match ?? (await this.ctx.services.worktrees.ensureMainWorkspace(project.id));
    } else if (body.newWorktree || (origin === 'user' && this.ctx.db.settings.worktreeByDefault && project.isGitRepo)) {
      const request = body.newWorktree && body.newWorktree !== true ? body.newWorktree : {};
      workspace = await this.ctx.services.worktrees.createWorkspace(project.id, request);
    } else {
      workspace = await this.ctx.services.worktrees.ensureMainWorkspace(project.id);
    }

    const prompt = body.prompt?.trim() ? body.prompt : '';
    const hasMessage = prompt !== '' || (body.attachments?.length ?? 0) > 0;
    if (hasMessage) await this.launchable(workspace);

    const settings = this.ctx.db.settings;
    const model = body.model !== undefined ? body.model : (project.defaultModel ?? settings.defaultModel);
    const effort = body.effort !== undefined ? body.effort : (project.defaultEffort ?? settings.defaultEffort);
    const permissionMode = body.permissionMode ?? project.defaultPermissionMode ?? settings.defaultPermissionMode;

    const explicitTitle = body.title?.trim() ?? '';
    const title =
      explicitTitle ||
      deriveTitle(prompt) ||
      deriveTitle(adopted?.customTitle ?? adopted?.summary ?? adopted?.firstPrompt) ||
      DEFAULT_TITLE;

    const now = Date.now();
    const session: Session = {
      id: newId('ses'),
      projectId: project.id,
      workspaceId: workspace.id,
      title,
      titleSource: explicitTitle ? 'user' : 'auto',
      claudeSessionId: adopt,
      phase: 'idle',
      activity: null,
      subagentCount: 0,
      pendingRequestCount: 0,
      label: null,
      labelUpdatedAt: 0,
      pinned: false,
      archived: false,
      model: model ?? null,
      effort: effort ?? null,
      permissionMode,
      origin,
      automationId: opts.automationId ?? null,
      createdAt: now,
      updatedAt: now,
      completedAt: null,
      turnStartedAt: null,
      lastStartedAt: now,
      usage: { ...EMPTY_SESSION_USAGE },
      queue: [],
      lastAnswerPreview: null,
      lastError: null,
      transcriptLength: 0,
      todos: [],
    };
    this.ctx.db.sessions.upsert(session);

    if (adopt) {
      await this.importHistory(session, workspace);
      // An imported conversation keeps its own age, so lists sort it by when it was last used,
      // not by when it was brought into Pod.
      if (adopted?.lastModified) {
        const patch: Partial<Session> = { updatedAt: adopted.lastModified, lastStartedAt: adopted.lastModified };
        if (adopted.lastModified < now) patch.createdAt = adopted.createdAt ?? adopted.lastModified;
        this.ctx.db.sessions.update(session.id, patch);
      }
    }

    this.recomputeAutomationFlag(project.id);
    this.remember(project.id, origin, {
      ...(body.model !== undefined ? { model: body.model } : {}),
      ...(body.effort !== undefined ? { effort: body.effort } : {}),
      ...(body.permissionMode !== undefined ? { permissionMode: body.permissionMode } : {}),
    });
    this.touchProject(project.id);

    if (hasMessage) {
      try {
        const message: SendMessageBody = { text: prompt };
        if (body.attachments) message.attachments = body.attachments;
        await this.send(session.id, message, { human: origin !== 'automation' });
      } catch (err) {
        // The session exists already; show what went wrong there instead of losing it.
        this.fail(session.id, errorMessage(err));
      }
    }
    return this.ctx.db.sessions.require(session.id);
  }

  /** Copy the conversation Claude Code has on disk into the Pod transcript. */
  private async importHistory(session: Session, workspace: Workspace): Promise<void> {
    if (!session.claudeSessionId) return;
    try {
      const messages = (await this.deps.sdk.sessionMessages(session.claudeSessionId, workspace.path)) as StoredMessage[];
      const items = historyToItems(messages, workspace.path);
      if (items.length > 0) this.ctx.db.transcripts.append(session.id, ...items);
      let lastAnswer: string | null = null;
      for (const item of items) if (item.kind === 'assistant' && !item.parentToolUseId) lastAnswer = item.text;
      this.notice(session.id, 'info', 'init', `Imported from Claude Code with ${items.length} earlier items`);
      this.save(session.id, { lastAnswerPreview: previewOf(lastAnswer) });
    } catch (err) {
      log.warn('Could not import the conversation history', err);
      this.notice(session.id, 'warn', 'error', 'The earlier messages of this conversation could not be loaded.');
      this.save(session.id, {});
    }
  }

  async update(id: Id, body: UpdateSessionBody): Promise<Session> {
    const session = this.ctx.db.sessions.require(id);
    const patch: Partial<Session> = {};

    if (body.title !== undefined) {
      const title = body.title.trim();
      if (!title) throw badRequest('The title must not be empty');
      patch.title = clip(title, 200);
      patch.titleSource = 'user';
    }
    if (body.pinned !== undefined) patch.pinned = body.pinned;
    if (body.archived !== undefined) patch.archived = body.archived;
    if (body.label !== undefined) {
      const resolved = resolveLabel(session, body.label, body.labelUpdatedAt);
      if (resolved) Object.assign(patch, resolved);
    }
    if (Object.keys(patch).length > 0) this.save(id, patch, false);

    const runtime = this.runtimes.get(id);
    if (body.model !== undefined && body.model !== session.model) {
      this.save(id, { model: body.model }, false);
      if (runtime) {
        try {
          await runtime.query.setModel(body.model);
        } catch (err) {
          log.debug('The model could not be changed on the live process', err);
          this.restartSoon(runtime);
        }
      }
    }
    if (body.effort !== undefined && body.effort !== session.effort) {
      this.save(id, { effort: body.effort }, false);
      if (runtime) {
        try {
          await runtime.query.setEffort(body.effort);
        } catch (err) {
          log.debug('The effort could not be changed on the live process', err);
          this.restartSoon(runtime);
        }
      }
    }
    if (body.permissionMode !== undefined && body.permissionMode !== session.permissionMode) {
      await this.changeMode(id, body.permissionMode);
    }
    this.remember(session.projectId, session.origin, {
      ...(body.model !== undefined ? { model: body.model } : {}),
      ...(body.effort !== undefined ? { effort: body.effort } : {}),
      ...(body.permissionMode !== undefined ? { permissionMode: body.permissionMode } : {}),
    });
    return this.ctx.db.sessions.require(id);
  }

  /** Restart the process as soon as no turn depends on it, so a changed setting takes effect. */
  private restartSoon(runtime: Runtime): void {
    const session = this.ctx.db.sessions.get(runtime.sessionId);
    if (session && !isLive(session.phase) && runtime.sent.size === 0) this.closeRuntime(runtime);
    else runtime.restartWhenIdle = true;
  }

  private async changeMode(id: Id, mode: PermissionMode): Promise<void> {
    const runtime = this.runtimes.get(id);
    if (!runtime) {
      this.save(id, { permissionMode: mode }, false);
      return;
    }
    if (mode === 'bypassPermissions' && runtime.launchMode !== 'bypassPermissions') {
      // Claude Code only enters bypass at launch, so this needs a new process. Until it
      // restarts, Pod answers the calls itself: what is on screen now, and what comes next.
      runtime.pendingMode = mode;
      this.save(id, { permissionMode: mode }, false);
      // The restart is booked first: while a call is still open the session counts as busy,
      // so the process stays up to run what is about to be let through.
      this.restartSoon(runtime);
      this.requests.allowOpen(id);
      if (!runtime.closing) {
        this.notice(id, 'info', 'permission_mode', `Permission mode: ${modeLabel(mode)}. This turn stops asking, the process restarts after it.`);
      }
      return;
    }
    runtime.pendingMode = null;
    runtime.restartWhenIdle = false;
    try {
      const actual = await runtime.query.setPermissionMode(mode);
      this.syncMode(runtime, actual ?? mode);
    } catch (err) {
      log.debug('The permission mode could not be changed on the live process', err);
      runtime.pendingMode = mode;
      this.save(id, { permissionMode: mode }, false);
      this.restartSoon(runtime);
    }
  }

  /** Bring the session record in line with the mode the process reports. */
  private syncMode(runtime: Runtime, mode: PermissionMode | null | undefined): void {
    if (!mode) return;
    runtime.cliMode = mode;
    if (runtime.pendingMode) return;
    const session = this.ctx.db.sessions.get(runtime.sessionId);
    if (!session || session.permissionMode === mode) return;
    this.save(runtime.sessionId, { permissionMode: mode }, false);
    this.notice(runtime.sessionId, 'info', 'permission_mode', `Permission mode: ${modeLabel(mode)}`);
    this.saveLazy(runtime.sessionId, {});
  }

  async remove(id: Id): Promise<void> {
    const session = this.ctx.db.sessions.require(id);
    await this.shutdown(id);
    this.lazyPatches.delete(id);
    this.ctx.db.sessions.remove(id);
    // Only Pod's own copy goes. The conversation Claude Code keeps on disk is the user's and stays.
    await this.ctx.db.transcripts.remove(id);
    await fsp.rm(path.join(this.ctx.config.dataDir, 'attachments', id), { recursive: true, force: true });
    this.recomputeAutomationFlag(session.projectId);
  }

  async shutdown(id: Id): Promise<void> {
    const runtime = this.runtimes.get(id);
    if (runtime) {
      runtime.mapper.failRunningTools('The session was stopped.');
      this.closeRuntime(runtime);
    }
    const session = this.ctx.db.sessions.get(id);
    if (session && (isLive(session.phase) || session.activity || session.subagentCount || session.pendingRequestCount)) {
      this.save(id, {
        phase: isLive(session.phase) ? 'idle' : session.phase,
        activity: null,
        subagentCount: 0,
        pendingRequestCount: 0,
        turnStartedAt: null,
      });
    }
  }

  /** The conversation as a Markdown document, with a file name for the download. */
  exportMarkdown(id: Id): { fileName: string; markdown: string } {
    const session = this.ctx.db.sessions.require(id);
    return {
      fileName: exportFileName(session),
      markdown: transcriptToMarkdown({
        session,
        project: this.ctx.db.projects.get(session.projectId),
        workspace: this.ctx.db.workspaces.get(session.workspaceId),
        items: this.ctx.db.transcripts.all(id),
      }),
    };
  }

  // ---------------------------------------------------------------------------
  // Messages
  // ---------------------------------------------------------------------------

  /** Write uploads to disk. From here on a message carries paths, never the bytes. */
  private async storeAttachments(sessionId: Id, incoming: Attachment[]): Promise<Attachment[]> {
    if (incoming.length === 0) return [];
    const dir = path.join(this.ctx.config.dataDir, 'attachments', sessionId);
    await fsp.mkdir(dir, { recursive: true, mode: 0o700 });
    const stored: Attachment[] = [];
    for (const attachment of incoming) {
      if (!attachment.data) throw badRequest(`The attachment "${attachment.name}" is empty`, 'attachment_empty');
      const bytes = Buffer.from(attachment.data, 'base64');
      if (bytes.length === 0) throw badRequest(`The attachment "${attachment.name}" is empty`, 'attachment_empty');
      if (bytes.length > MAX_ATTACHMENT_BYTES) {
        throw badRequest(`The attachment "${attachment.name}" is larger than 32 MB`, 'attachment_too_large');
      }
      const id = newId('att');
      // The name comes from the client, so the target is proven to stay inside the folder.
      const file = await resolveInside(dir, `${id}-${safeFileName(attachment.name)}`);
      await fsp.writeFile(file, bytes, { mode: 0o600 });
      const inline = IMAGE_TYPES.has(attachment.mediaType) && bytes.length <= MAX_INLINE_IMAGE_BYTES;
      stored.push({
        id,
        kind: inline ? 'image' : 'file',
        name: attachment.name,
        mediaType: attachment.mediaType,
        path: file,
        size: bytes.length,
      });
    }
    return stored;
  }

  /**
   * The bytes of one stored attachment. Transcripts keep the metadata only, so
   * this is how a client paints a picture it did not upload itself.
   */
  async attachment(sessionId: Id, attachmentId: Id): Promise<AttachmentContent> {
    const session = this.ctx.db.sessions.require(sessionId);
    const stored = findAttachment(this.ctx.db.transcripts.all(sessionId), session.queue, attachmentId);
    if (!stored?.path) throw notFound('Attachment');
    // The path was written by this server, never by a client. Prove it anyway.
    const dir = path.join(this.ctx.config.dataDir, 'attachments', sessionId);
    const file = await resolveInside(dir, path.basename(stored.path));
    let bytes: Buffer;
    try {
      bytes = await fsp.readFile(file);
    } catch {
      throw notFound('Attachment');
    }
    return {
      id: stored.id,
      name: stored.name,
      mediaType: stored.mediaType,
      size: bytes.length,
      data: bytes.toString('base64'),
    };
  }

  private async buildContent(message: Outgoing): Promise<MessageContent> {
    const withPath = message.attachments.filter((attachment) => attachment.path);
    // Images travel inside the message. Naming their path as well makes the model read them a second time.
    const files = withPath.filter((attachment) => attachment.kind !== 'image');
    const images = withPath.filter((attachment) => attachment.kind === 'image');
    let text = message.text;
    if (files.length > 0) {
      const lines = files.map((attachment) => `- ${attachment.path} (${attachment.name})`);
      text = `${text}${text ? '\n\n' : ''}Attached files:\n${lines.join('\n')}`;
    }
    if (images.length === 0) return text;
    const blocks: ContentBlock[] = text ? [{ type: 'text', text }] : [];
    for (const image of images) {
      try {
        const data = (await fsp.readFile(image.path as string)).toString('base64');
        blocks.push({ type: 'image', source: { type: 'base64', media_type: image.mediaType as ImageMediaType, data } });
      } catch {
        blocks.push({ type: 'text', text: `(The image ${image.name} could not be read.)` });
      }
    }
    return blocks;
  }

  async send(id: Id, body: SendMessageBody, opts: { human?: boolean } = {}): Promise<{ queued: boolean }> {
    const session = this.ctx.db.sessions.require(id);
    const text = composeMessageText(body.text ?? '', body.reviewNotes);
    if (!text && (body.attachments?.length ?? 0) === 0) throw badRequest('The message is empty', 'empty_message');

    const live = isLive(session.phase);
    if (live && body.delivery !== 'now') {
      if (session.queue.length >= MAX_QUEUE) throw conflict('Too many messages are waiting already', 'queue_full');
      const attachments = await this.storeAttachments(id, body.attachments ?? []);
      const queued: QueuedMessage = { id: newId('msg'), text, attachments, createdAt: Date.now() };
      const current = this.ctx.db.sessions.require(id);
      this.save(id, { queue: [...current.queue, queued] });
      return { queued: true };
    }

    // Fail before anything is stored when the session cannot run at all.
    await this.ensureRuntime(session);
    const attachments = await this.storeAttachments(id, body.attachments ?? []);
    await this.deliver(id, { text, attachments }, { now: live, human: opts.human ?? true });
    return { queued: false };
  }

  /** Hand one message to the session's process, starting the process if needed. */
  private async deliver(id: Id, message: Outgoing, opts: DeliverOptions = {}): Promise<void> {
    const session = this.ctx.db.sessions.require(id);
    const runtime = await this.ensureRuntime(session);
    const content = await this.buildContent(message);

    if (opts.record !== false) {
      this.ctx.db.transcripts.append(id, {
        id: newId('itm'),
        ts: Date.now(),
        kind: 'user',
        text: message.text,
        attachments: message.attachments,
      });
    }

    const uuid = randomUUID();
    const outgoing: SDKUserMessage = {
      type: 'user',
      message: { role: 'user', content },
      parent_tool_use_id: null,
      uuid,
    };
    if (opts.human !== false) outgoing.origin = { kind: 'human' };
    if (opts.now) outgoing.priority = 'now';

    runtime.sent.set(uuid, outgoing);
    runtime.lastActivityAt = Date.now();
    runtime.turnAnswer = null;
    // From here on an error result belongs to this message, not to an earlier interrupt.
    runtime.interruptedAt = 0;
    runtime.input.push(outgoing);

    const patch: Partial<Session> = {
      phase: this.requests.forSession(id).length > 0 ? 'waiting' : 'running',
      activity: runtime.initSeen ? 'Thinking' : 'Starting Claude Code',
      lastError: null,
    };
    const current = this.ctx.db.sessions.require(id);
    // A message that joins a running turn keeps the clock of that turn.
    if (!isLive(current.phase) || !current.turnStartedAt) {
      patch.turnStartedAt = Date.now();
      patch.lastStartedAt = patch.turnStartedAt;
    }
    if (current.titleSource === 'auto' && current.title === DEFAULT_TITLE) {
      const title = deriveTitle(message.text);
      if (title) patch.title = title;
    }
    this.save(id, patch);
    this.touchProject(session.projectId);
  }

  async interrupt(id: Id): Promise<void> {
    const session = this.ctx.db.sessions.require(id);
    const runtime = this.runtimes.get(id);
    if (!runtime) {
      if (isLive(session.phase)) {
        this.save(id, { phase: 'idle', activity: null, subagentCount: 0, pendingRequestCount: 0, turnStartedAt: null });
      }
      return;
    }
    if (!isLive(session.phase) && runtime.sent.size === 0) return;

    runtime.interrupting = true;
    runtime.interruptedAt = Date.now();
    this.requests.closeAll(id, 'Interrupted by the user.');
    let stillQueued: string[] = [];
    try {
      const answer = await withTimeout(runtime.query.interrupt(), INTERRUPT_TIMEOUT_MS);
      stillQueued = answer?.still_queued ?? [];
    } catch (err) {
      // A process that does not answer an interrupt is not coming back.
      log.warn(`Session ${id} did not stop when asked, closing its process`, err);
      this.closeRuntime(runtime);
    }
    runtime.mapper.finishStreaming();
    runtime.mapper.failRunningTools('Interrupted');
    for (const uuid of [...runtime.sent.keys()]) if (!stillQueued.includes(uuid)) runtime.sent.delete(uuid);
    runtime.agentTasks.clear();
    runtime.interrupting = false;
    runtime.interruptedAt = Date.now();

    this.notice(id, 'info', 'interrupted', 'Interrupted');
    const stillWorking = !runtime.closing && runtime.sent.size > 0;
    this.save(id, {
      phase: stillWorking ? 'running' : 'idle',
      activity: stillWorking ? 'Thinking' : null,
      subagentCount: 0,
      pendingRequestCount: 0,
      completedAt: Date.now(),
      ...(stillWorking ? {} : { turnStartedAt: null }),
    });
    this.refreshGit(session.workspaceId);
  }

  async retry(id: Id): Promise<void> {
    const session = this.ctx.db.sessions.require(id);
    if (session.phase !== 'error') throw conflict('There is nothing to retry: the last turn did not fail', 'nothing_to_retry');
    const items = this.ctx.db.transcripts.all(id);
    let last: UserItem | null = null;
    for (let i = items.length - 1; i >= 0 && !last; i--) {
      const item = items[i];
      if (item && item.kind === 'user') last = item;
    }
    if (!last) throw conflict('There is no message to send again', 'nothing_to_retry');
    await this.ensureRuntime(session);
    this.notice(id, 'info', 'retry', 'Sending the last message again');
    await this.deliver(id, { text: last.text, attachments: last.attachments }, { record: false });
  }

  markRead(id: Id): Session {
    const session = this.ctx.db.sessions.require(id);
    if (session.phase !== 'completed') return session;
    return this.save(id, { phase: 'idle' }, false) ?? session;
  }

  markAllRead(): void {
    for (const session of this.ctx.db.sessions.all()) {
      if (session.phase === 'completed') this.save(session.id, { phase: 'idle' }, false);
    }
  }

  removeQueued(id: Id, messageId: Id): Session {
    const session = this.ctx.db.sessions.require(id);
    const queue = session.queue.filter((message) => message.id !== messageId);
    if (queue.length === session.queue.length) return session;
    return this.save(id, { queue }, false) ?? session;
  }

  /** Deliver one waiting message right away, ahead of the running turn. */
  async sendQueuedNow(id: Id, messageId: Id): Promise<Session> {
    const session = this.ctx.db.sessions.require(id);
    const message = session.queue.find((queued) => queued.id === messageId);
    if (!message) return session;
    await this.ensureRuntime(session);
    this.save(id, { queue: session.queue.filter((queued) => queued.id !== messageId) }, false);
    try {
      await this.deliver(id, { text: message.text, attachments: message.attachments }, { now: isLive(session.phase) });
    } catch (err) {
      const current = this.ctx.db.sessions.get(id);
      if (current) this.save(id, { queue: [message, ...current.queue] }, false);
      throw err;
    }
    return this.ctx.db.sessions.require(id);
  }

  /** After a turn ended well, the oldest waiting message becomes the next turn. */
  private async drainQueue(id: Id): Promise<void> {
    const session = this.ctx.db.sessions.get(id);
    const next = session?.queue[0];
    if (!session || !next) return;
    this.save(id, { queue: session.queue.slice(1) });
    try {
      await this.deliver(id, { text: next.text, attachments: next.attachments });
    } catch (err) {
      const current = this.ctx.db.sessions.get(id);
      if (current) this.save(id, { queue: [next, ...current.queue] });
      this.fail(id, errorMessage(err));
    }
  }

  private fail(id: Id, message: string): void {
    const text = clip(message, 600);
    this.notice(id, 'error', 'error', text);
    this.save(id, {
      phase: 'error',
      lastError: text,
      activity: null,
      subagentCount: 0,
      pendingRequestCount: this.requests.forSession(id).length,
      completedAt: Date.now(),
      turnStartedAt: null,
    });
  }

  // ---------------------------------------------------------------------------
  // Requests
  // ---------------------------------------------------------------------------

  pendingRequests(): PendingRequest[] {
    return this.requests.list();
  }

  answerRequest(sessionId: Id, requestId: Id, response: RequestResponse): void {
    this.ctx.db.sessions.require(sessionId);
    const runtime = this.runtimes.get(sessionId);

    let wanted: PermissionMode | null = null;
    let effective: PermissionMode | undefined;
    if (response.kind === 'plan' && response.decision === 'approve') {
      // Approving a plan means leaving plan mode, so "plan" as the next mode falls back to asking.
      const asked = response.permissionMode ?? 'acceptEdits';
      wanted = asked === 'plan' ? 'default' : asked;
      const needsRelaunch = wanted === 'bypassPermissions' && runtime?.launchMode !== 'bypassPermissions';
      effective = needsRelaunch ? 'acceptEdits' : wanted;
    }

    const outcome = this.requests.answer(sessionId, requestId, response, effective);
    if (!runtime) return;
    runtime.lastActivityAt = Date.now();
    if (outcome.denied) runtime.mapper.markDenied(outcome.toolUseId);
    if (!outcome.continueIn || !wanted) return;

    const target = outcome.continueIn;
    if (wanted !== target) {
      runtime.pendingMode = wanted;
      runtime.restartWhenIdle = true;
      this.save(sessionId, { permissionMode: wanted }, false);
      this.notice(
        sessionId,
        'info',
        'permission_mode',
        `Permission mode: ${modeLabel(wanted)}. This turn stops asking, the process restarts after it.`,
      );
      return;
    }
    runtime.pendingMode = null;
    this.syncMode(runtime, target);
    // The answer itself carries the mode switch. Should a CLI ignore that part, ask again directly.
    this.later(2_500, () => {
      if (runtime.closing || runtime.cliMode === target || runtime.pendingMode) return;
      void runtime.query
        .setPermissionMode(target)
        .then((actual) => this.syncMode(runtime, actual ?? target))
        .catch((err: unknown) => log.debug('Could not confirm the permission mode after plan approval', err));
    });
  }

  private onRequestsChanged(sessionId: Id): void {
    const session = this.ctx.db.sessions.get(sessionId);
    if (!session) return;
    const open = this.requests.forSession(sessionId);
    const runtime = this.runtimes.get(sessionId);
    const patch: Partial<Session> = { pendingRequestCount: open.length };
    if (open.length > 0) {
      if (session.phase !== 'waiting' && runtime) runtime.phaseBeforeWaiting = session.phase;
      patch.phase = 'waiting';
      patch.activity = waitingText(open[0]);
    } else if (session.phase === 'waiting' && !runtime?.interrupting) {
      // A background agent can ask after the turn ended; then the session goes back to how it was.
      const before = runtime?.phaseBeforeWaiting ?? 'running';
      patch.phase = isLive(before) ? 'running' : before;
      patch.activity = patch.phase === 'running' ? 'Thinking' : null;
    }
    this.save(sessionId, patch);
  }

  private agentLabel(runtime: Runtime): string {
    const calls = runtime.mapper.runningAgentCalls();
    const first = calls.length === 1 ? calls[0] : undefined;
    const item = first ? this.ctx.db.transcripts.all(runtime.sessionId).find((entry) => entry.kind === 'tool' && entry.toolUseId === first) : undefined;
    return item && item.kind === 'tool' ? item.summary : 'Subagent';
  }

  private canUseTool(runtime: Runtime): CanUseTool {
    return async (toolName, input, options) => {
      const session = this.ctx.db.sessions.get(runtime.sessionId);
      if (runtime.closing || !session) {
        return { behavior: 'deny', message: 'The session is no longer active.', toolUseID: options.toolUseID };
      }
      runtime.lastActivityAt = Date.now();
      // A question and a plan are for the user either way, so only permission calls pass straight through.
      if (bypassAwaitingRestart(runtime, session) && toolName !== 'AskUserQuestion' && toolName !== 'ExitPlanMode') {
        return { behavior: 'allow', updatedInput: input, toolUseID: options.toolUseID, decisionClassification: 'config' };
      }
      const result = await this.requests.open(runtime.sessionId, toolName, input, options, {
        cwd: runtime.cwd,
        agentLabel: options.agentID ? this.agentLabel(runtime) : null,
      });
      runtime.lastActivityAt = Date.now();
      return result;
    };
  }

  // ---------------------------------------------------------------------------
  // Processes
  // ---------------------------------------------------------------------------

  private ensureRuntime(session: Session): Promise<Runtime> {
    const existing = this.runtimes.get(session.id);
    if (existing && !existing.closing) {
      if (!(existing.restartWhenIdle && existing.sent.size === 0 && !isLive(session.phase))) return Promise.resolve(existing);
      this.closeRuntime(existing);
    }
    const pending = this.starting.get(session.id);
    if (pending) return pending;
    const starting = this.startRuntime(session.id).finally(() => this.starting.delete(session.id));
    this.starting.set(session.id, starting);
    return starting;
  }

  private async startRuntime(id: Id): Promise<Runtime> {
    const first = this.ctx.db.sessions.require(id);
    const workspace = this.ctx.db.workspaces.get(first.workspaceId);
    if (!workspace) throw conflict('The workspace of this session no longer exists', 'workspace_missing');
    const executable = await this.launchable(workspace);
    // The record may have changed while Claude Code was being located.
    const session = this.ctx.db.sessions.require(id);

    const input = new InputQueue<SDKUserMessage>();
    const mapper = new TranscriptMapper(
      {
        append: (item) => {
          const [stored] = this.ctx.db.transcripts.append(id, item);
          this.saveLazy(id, {});
          return stored as TranscriptItem;
        },
        patch: (itemId, patch) => this.ctx.db.transcripts.patch(id, itemId, patch),
        delta: (itemId, text) => this.ctx.db.transcripts.delta(id, itemId, text),
      },
      { cwd: workspace.path },
    );

    const runtime: Runtime = {
      sessionId: id,
      workspaceId: workspace.id,
      projectId: session.projectId,
      cwd: workspace.path,
      // Filled in right below: the permission callback needs the runtime, and the query needs the callback.
      query: undefined as unknown as LiveQuery,
      input,
      mapper,
      launchMode: session.permissionMode,
      resumed: session.claudeSessionId !== null,
      lastActivityAt: Date.now(),
      sent: new Map(),
      echoSeen: false,
      initSeen: false,
      closing: false,
      interrupting: false,
      interruptedAt: 0,
      resumeFailed: false,
      restartWhenIdle: false,
      pendingMode: null,
      cliMode: null,
      resolvedModel: null,
      lastCumulative: null,
      contextTokens: 0,
      turnAnswer: null,
      agentTasks: new Map(),
      phaseBeforeWaiting: null,
      retryNoticeId: null,
      stderr: [],
    };
    // Files the user attaches are stored outside the workspace. Naming the folder here lets
    // the agent read them without a permission prompt for each one.
    const attachmentsDir = path.join(this.ctx.config.dataDir, 'attachments', id);
    fs.mkdirSync(attachmentsDir, { recursive: true, mode: 0o700 });
    runtime.query = this.deps.sdk.start({
      cwd: workspace.path,
      env: this.ctx.env,
      executable,
      permissionMode: session.permissionMode,
      model: session.model,
      effort: session.effort,
      resume: session.claudeSessionId,
      additionalDirectories: [attachmentsDir],
      input,
      canUseTool: this.canUseTool(runtime),
      onStderr: (text) => {
        const line = text.trim();
        if (!line) return;
        runtime.stderr.push(clip(line, 500));
        if (runtime.stderr.length > 20) runtime.stderr.shift();
      },
    });
    this.runtimes.set(id, runtime);
    const pump = this.pump(runtime);
    this.pumps.add(pump);
    void pump.finally(() => this.pumps.delete(pump));
    return runtime;
  }

  private async pump(runtime: Runtime): Promise<void> {
    let failure: unknown = null;
    try {
      for await (const message of runtime.query.messages) {
        // Keep reading after a close: the stream ends when the process is really gone.
        if (runtime.closing) continue;
        runtime.lastActivityAt = Date.now();
        try {
          this.handleMessage(runtime, message);
        } catch (err) {
          // One odd message must not end the whole session.
          log.error(`Could not process a message of session ${runtime.sessionId}`, err);
        }
      }
    } catch (err) {
      failure = err;
    }
    try {
      await this.onProcessEnd(runtime, failure);
    } catch (err) {
      log.error(`Cleanup after session ${runtime.sessionId} failed`, err);
    }
  }

  private closeRuntime(runtime: Runtime): void {
    if (runtime.closing) return;
    runtime.closing = true;
    if (this.runtimes.get(runtime.sessionId) === runtime) this.runtimes.delete(runtime.sessionId);
    this.requests.closeAll(runtime.sessionId, 'The session was closed.');
    runtime.mapper.finishStreaming();
    runtime.input.end();
    try {
      runtime.query.close();
    } catch (err) {
      log.debug('Closing a Claude Code process failed', err);
    }
  }

  private async onProcessEnd(runtime: Runtime, failure: unknown): Promise<void> {
    const id = runtime.sessionId;
    const deliberate = runtime.closing;
    const current = this.runtimes.get(id);
    if (current === runtime) this.runtimes.delete(id);
    runtime.closing = true;
    runtime.mapper.finishStreaming();
    runtime.input.end();
    // A closed process can take a moment to end. By then the session may have a new one with requests of its own.
    if (current === undefined || current === runtime) this.requests.closeAll(id, 'The session ended.');

    const session = this.ctx.db.sessions.get(id);
    if (!session || deliberate || this.stopped) return;

    if (runtime.resumeFailed) {
      // The conversation file is gone (deleted, or made on another machine). Carry on in a fresh one.
      const waiting = [...runtime.sent.values()];
      this.save(id, { claudeSessionId: null });
      this.notice(id, 'warn', 'error', 'The earlier Claude Code conversation could not be found, so this session continues in a new one.');
      try {
        const next = await this.ensureRuntime(this.ctx.db.sessions.require(id));
        for (const message of waiting) {
          if (message.uuid) next.sent.set(message.uuid, message);
          next.input.push(message);
        }
        this.save(id, {});
      } catch (err) {
        this.fail(id, errorMessage(err));
      }
      return;
    }

    if (!isLive(session.phase)) return;
    runtime.mapper.failRunningTools('The Claude Code process ended.');
    const reason = failure ? errorMessage(failure) : 'Claude Code stopped unexpectedly.';
    const hint = failure ? '' : (runtime.stderr.at(-1) ?? '');
    this.fail(id, hint ? `${reason} ${hint}` : reason);
    this.refreshGit(runtime.workspaceId);
  }

  // ---------------------------------------------------------------------------
  // Messages from Claude Code
  // ---------------------------------------------------------------------------

  private handleMessage(runtime: Runtime, message: SDKMessage): void {
    switch (message.type) {
      case 'stream_event':
        runtime.retryNoticeId = null;
        this.apply(runtime, runtime.mapper.handleStreamEvent(message));
        return;
      case 'assistant':
        runtime.retryNoticeId = null;
        this.apply(runtime, runtime.mapper.handleAssistant(message));
        return;
      case 'user':
        // Replays repeat what Pod sent; everything else of interest here is a tool result.
        if ('isReplay' in message && message.isReplay) return;
        this.apply(runtime, runtime.mapper.handleUser(message));
        return;
      case 'result':
        this.handleResult(runtime, message);
        return;
      case 'rate_limit_event': {
        const { info, statusChanged } = this.catalog.noteRateLimit(message.rate_limit_info);
        if (statusChanged && info.status !== 'allowed') {
          const used = info.utilization === null ? '' : ` ${Math.round(info.utilization * 100)}% used.`;
          const resets = info.resetsAt ? ` Resets at ${new Date(info.resetsAt).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' })}.` : '';
          const lead = info.status === 'rejected' ? 'Usage limit reached.' : 'Close to the usage limit.';
          this.notice(runtime.sessionId, info.status === 'rejected' ? 'error' : 'warn', 'rate_limit', `${lead}${used}${resets}`);
          this.saveLazy(runtime.sessionId, {});
        }
        return;
      }
      case 'system':
        this.handleSystem(runtime, message);
        return;
      default:
        return;
    }
  }

  private handleSystem(runtime: Runtime, message: Extract<SDKMessage, { type: 'system' }>): void {
    const id = runtime.sessionId;
    switch (message.subtype) {
      case 'init': {
        const session = this.ctx.db.sessions.get(id);
        if (!session) return;
        const first = !runtime.initSeen;
        runtime.initSeen = true;
        const patch: Partial<Session> = {};
        if (message.session_id && session.claudeSessionId !== message.session_id) patch.claudeSessionId = message.session_id;
        // A turn Claude Code starts on its own, for example when a background agent reports back.
        if (!isLive(session.phase)) {
          patch.phase = 'running';
          patch.activity = 'Thinking';
          patch.turnStartedAt = Date.now();
          patch.lastStartedAt = patch.turnStartedAt;
        }
        if (Object.keys(patch).length > 0) this.save(id, patch);

        const builtIn = message.tools.filter((tool) => !tool.startsWith('mcp__'));
        this.catalog.noteEnvironment(runtime.cwd, {
          claudeVersion: message.claude_code_version,
          model: message.model,
          outputStyle: message.output_style,
          tools: message.tools,
          mcpServers: message.mcp_servers.map((server) => ({
            name: server.name,
            status: server.status,
            source: server.source ?? null,
          })),
          skillNames: message.skills,
          agentNames: message.agents ?? [],
          plugins: message.plugins.map((plugin) => ({ name: plugin.name, version: plugin.version ?? null })),
          updatedAt: Date.now(),
        });
        if (first) {
          const connected = message.mcp_servers.filter((server) => server.status === 'connected').length;
          const parts = [
            `${runtime.resumed ? 'Resumed in' : 'Started'} Claude Code ${message.claude_code_version}`,
            message.model,
            `${builtIn.length} tools`,
            `${connected} of ${message.mcp_servers.length} MCP servers`,
            `${message.skills.length} skills`,
            `${message.plugins.length} plugins`,
          ];
          this.notice(id, 'info', 'init', parts.join(' · '));
          log.debug(`Session ${id} runs Claude Code ${message.claude_code_version} with tools: ${builtIn.join(', ')}`);
          void this.catalog.refreshFrom(runtime.query, runtime.cwd, message.skills).catch(() => {});
        } else if (runtime.resolvedModel && runtime.resolvedModel !== message.model) {
          this.notice(id, 'info', 'model', `Model: ${message.model}`);
        }
        runtime.resolvedModel = message.model;
        this.syncMode(runtime, message.permissionMode);
        this.saveLazy(id, {});
        return;
      }
      case 'status':
        if (message.permissionMode) this.syncMode(runtime, message.permissionMode);
        if (message.status === 'compacting') this.saveLazy(id, { activity: 'Compacting the conversation' });
        return;
      case 'compact_boundary': {
        const meta = message.compact_metadata;
        const how = meta.trigger === 'manual' ? 'on request' : 'automatically';
        this.notice(id, 'info', 'compact', `Conversation compacted ${how} (${meta.pre_tokens.toLocaleString('en-US')} tokens before)`);
        this.saveLazy(id, {});
        return;
      }
      case 'api_retry': {
        const wait = Math.max(1, Math.round(message.retry_delay_ms / 1000));
        const text = `The API request failed (${message.error}). Retrying in ${wait} s, attempt ${message.attempt} of ${message.max_retries}.`;
        // One notice per stretch of retries, kept current, instead of a line per attempt.
        if (runtime.retryNoticeId) this.ctx.db.transcripts.patch(id, runtime.retryNoticeId, { text });
        else runtime.retryNoticeId = this.notice(id, 'warn', 'error', text).id;
        this.saveLazy(id, { activity: 'Waiting to retry' });
        return;
      }
      case 'local_command_output':
        if (message.content.trim()) {
          this.ctx.db.transcripts.append(id, {
            id: newId('itm'),
            ts: Date.now(),
            kind: 'assistant',
            text: message.content,
            streaming: false,
          });
          this.saveLazy(id, {});
        }
        return;
      case 'hook_response':
        if (message.outcome === 'error') {
          const detail = clip((message.stderr || message.output || message.stdout).trim(), 300);
          this.notice(id, 'warn', 'hook', `Hook ${message.hook_name} failed${detail ? `: ${detail}` : ''}`);
          this.saveLazy(id, {});
        }
        return;
      case 'permission_denied':
        runtime.mapper.markDenied(message.tool_use_id);
        return;
      case 'model_refusal_fallback':
        if (message.content.trim()) {
          this.notice(id, 'warn', 'model', clip(message.content.trim(), 400));
          this.saveLazy(id, {});
        }
        return;
      case 'task_started':
        if (message.task_type === 'local_agent' && !message.ambient && !message.skip_transcript) {
          runtime.agentTasks.set(message.task_id, message.tool_use_id ?? null);
          this.countSubagents(runtime);
        }
        return;
      case 'task_notification':
        if (runtime.agentTasks.delete(message.task_id)) this.countSubagents(runtime);
        return;
      case 'background_tasks_changed': {
        // The list is the full set of background tasks, so anything missing from it has ended.
        const alive = new Set(message.tasks.map((task) => task.task_id));
        for (const [taskId, toolUseId] of runtime.agentTasks) {
          if (!alive.has(taskId) && !(toolUseId && runtime.mapper.isRunning(toolUseId))) runtime.agentTasks.delete(taskId);
        }
        for (const task of message.tasks) {
          if (task.task_type === 'local_agent' && !task.ambient && !runtime.agentTasks.has(task.task_id)) {
            runtime.agentTasks.set(task.task_id, null);
          }
        }
        this.countSubagents(runtime);
        return;
      }
      default:
        return;
    }
  }

  private countSubagents(runtime: Runtime): void {
    const calls = new Set(runtime.mapper.runningAgentCalls());
    let background = 0;
    for (const toolUseId of runtime.agentTasks.values()) if (!toolUseId || !calls.has(toolUseId)) background++;
    this.saveLazy(runtime.sessionId, { subagentCount: calls.size + background });
  }

  private apply(runtime: Runtime, events: MapperEvent[]): void {
    const id = runtime.sessionId;
    for (const event of events) {
      switch (event.type) {
        case 'activity':
          if (this.requests.forSession(id).length === 0) this.saveLazy(id, { activity: clip(event.text, 120) });
          break;
        case 'tool_start':
          if (isAgentTool(event.name)) this.countSubagents(runtime);
          // The agent's own checklist. Only the main thread's list is the session's; a subagent keeps its own.
          if (event.name === 'TodoWrite' && event.top) this.saveLazy(id, { todos: parseTodos(event.input) });
          break;
        case 'tool_end':
          if (isAgentTool(event.name)) this.countSubagents(runtime);
          if (isFileChangingTool(event.name) && event.status === 'done') this.refreshGit(runtime.workspaceId);
          if (event.top && this.requests.forSession(id).length === 0) this.saveLazy(id, { activity: 'Thinking' });
          break;
        case 'answer':
          runtime.turnAnswer = event.text;
          break;
        case 'usage': {
          const tokens = contextTokens(event.usage);
          if (tokens > 0) runtime.contextTokens = tokens;
          break;
        }
      }
    }
  }

  private handleResult(runtime: Runtime, result: SDKResultMessage): void {
    const id = runtime.sessionId;
    const session = this.ctx.db.sessions.get(id);
    if (!session) return;

    const rawErrors = result.subtype === 'success' ? [] : result.errors;
    if (runtime.resumed && !runtime.initSeen && rawErrors.some((line) => /no conversation found/i.test(line))) {
      // The process ends right after this; `onProcessEnd` starts over without `resume`.
      runtime.resumeFailed = true;
      return;
    }

    const answered = result.user_message_uuids ?? (result.user_message_uuid ? [result.user_message_uuid] : []);
    if (answered.length > 0) {
      runtime.echoSeen = true;
      for (const uuid of answered) runtime.sent.delete(uuid);
    } else if (!runtime.echoSeen) {
      // A CLI that does not name the answered messages: every result ends a turn Pod asked for.
      runtime.sent.clear();
    }

    const { totals, cumulative } = cumulativeUsage(result);
    const delta = cumulative ? usageDelta(runtime.lastCumulative, totals, session.usage, runtime.resumed) : totals;
    if (cumulative) runtime.lastCumulative = totals;
    const fill = fillRatio(runtime.contextTokens, contextWindowFor(result.modelUsage, runtime.resolvedModel));
    const usage = addUsage(session.usage, delta, result.num_turns, fill);
    appendUsage(this.ctx.config.dataDir, {
      ts: Date.now(),
      sessionId: id,
      projectId: session.projectId,
      model: runtime.resolvedModel ?? session.model,
      inputTokens: delta.inputTokens,
      outputTokens: delta.outputTokens,
      cacheReadTokens: delta.cacheReadTokens,
      cacheCreationTokens: delta.cacheCreationTokens,
      costUsd: delta.costUsd,
      turns: result.num_turns,
      durationMs: result.duration_ms,
    });

    runtime.mapper.finishStreaming();
    this.refreshGit(runtime.workspaceId);
    this.touchProject(session.projectId);

    // A turn cut short by an interrupt or by a message sent with "now" is not a failure and has no answer.
    const reason = asString(asRecord(result).terminal_reason) ?? '';
    const interrupted = runtime.interrupting || Date.now() - runtime.interruptedAt < 10_000;
    const cutShort = reason.startsWith('aborted') || (interrupted && result.subtype === 'error_during_execution');
    if (cutShort) {
      runtime.mapper.failRunningTools('Interrupted');
      const patch: Partial<Session> = { usage };
      if (runtime.sent.size === 0 && !interrupted && isLive(session.phase)) {
        patch.phase = 'idle';
        patch.activity = null;
        patch.completedAt = Date.now();
        patch.turnStartedAt = null;
      }
      this.save(id, patch);
      return;
    }

    const errors = resultErrors(result);
    const ok = errors.length === 0;
    this.ctx.db.transcripts.append(id, {
      id: newId('itm'),
      ts: Date.now(),
      kind: 'result',
      ok,
      durationMs: result.duration_ms,
      costUsd: delta.costUsd,
      numTurns: result.num_turns,
      errors,
    });
    runtime.mapper.prune();

    const answer = (result.subtype === 'success' ? result.result : '') || runtime.turnAnswer;
    runtime.turnAnswer = null;
    const now = Date.now();
    const patch: Partial<Session> = { usage, completedAt: now, subagentCount: this.subagentsNow(runtime) };
    if (ok) {
      patch.lastAnswerPreview = previewOf(answer) ?? session.lastAnswerPreview;
      patch.lastError = null;
    } else {
      patch.lastError = errors[0] ?? 'The turn ended with an error';
    }

    const moreInFlight = runtime.sent.size > 0;
    const drain = ok && !moreInFlight && session.queue.length > 0;
    if (moreInFlight || drain) {
      patch.phase = 'running';
      patch.activity = 'Thinking';
    } else {
      patch.phase = ok ? 'completed' : 'error';
      patch.activity = null;
      patch.turnStartedAt = null;
    }
    this.save(id, patch);

    if (!moreInFlight && runtime.restartWhenIdle) this.closeRuntime(runtime);
    else if (ok) void this.refreshContextFill(runtime);
    if (drain) void this.drainQueue(id);
  }

  private subagentsNow(runtime: Runtime): number {
    const calls = new Set(runtime.mapper.runningAgentCalls());
    let background = 0;
    for (const toolUseId of runtime.agentTasks.values()) if (!toolUseId || !calls.has(toolUseId)) background++;
    return calls.size + background;
  }

  /** Claude Code's own count of the context window, which is better than the estimate from token usage. */
  private async refreshContextFill(runtime: Runtime): Promise<void> {
    try {
      const context = await withTimeout(runtime.query.contextUsage(), 5_000);
      if (!context || runtime.closing) return;
      const fill = fillRatio(context.totalTokens, context.maxTokens);
      const session = this.ctx.db.sessions.get(runtime.sessionId);
      if (fill === null || !session) return;
      this.save(runtime.sessionId, { usage: { ...session.usage, contextFill: fill } }, false);
    } catch {
      // The estimate stays.
    }
  }

  // ---------------------------------------------------------------------------
  // Catalog and helpers for other modules
  // ---------------------------------------------------------------------------

  account(): AccountInfo | null {
    return this.catalog.account();
  }

  models(): Promise<ModelInfo[]> {
    return this.catalog.models();
  }

  commands(workspaceId: Id | undefined): Promise<SlashCommandInfo[]> {
    const workspace = workspaceId ? this.ctx.db.workspaces.require(workspaceId) : undefined;
    return this.catalog.commands(workspace?.path ?? null);
  }

  /** Skills, MCP servers, plugins, hooks and memory files of a workspace. */
  environment(workspaceId: Id | undefined): Promise<ClaudeEnvironment> {
    const workspace = workspaceId ? this.ctx.db.workspaces.require(workspaceId) : undefined;
    return this.catalog.environment(workspace?.path ?? null, workspace?.id ?? null);
  }

  transcript(id: Id, opts: { before?: number; limit?: number }): TranscriptPage {
    this.ctx.db.sessions.require(id);
    return this.ctx.db.transcripts.page(id, opts);
  }

  /** Claude Code conversations of this project's folders that no Pod session uses yet. */
  async importable(projectId: Id): Promise<ImportableSession[]> {
    const project = this.ctx.db.projects.require(projectId);
    const used = new Set(this.ctx.db.sessions.all().map((session) => session.claudeSessionId));
    const dirs = new Set([project.path]);
    for (const workspace of this.ctx.db.workspaces.filter((candidate) => candidate.projectId === projectId)) {
      dirs.add(workspace.path);
    }
    const found = new Map<string, ImportableSession>();
    for (const dir of dirs) {
      let listed: Awaited<ReturnType<ClaudeDeps['sdk']['listSessions']>>;
      try {
        listed = await this.deps.sdk.listSessions(dir);
      } catch (err) {
        log.debug('Could not list Claude Code conversations', err);
        continue;
      }
      for (const info of listed) {
        if (used.has(info.sessionId) || found.has(info.sessionId)) continue;
        found.set(info.sessionId, {
          claudeSessionId: info.sessionId,
          cwd: info.cwd ?? dir,
          summary: clip(info.customTitle ?? info.summary ?? '', 200),
          firstPrompt: info.firstPrompt ? clip(info.firstPrompt, 400) : null,
          gitBranch: info.gitBranch ?? null,
          lastModified: info.lastModified,
        });
      }
    }
    return [...found.values()].sort((a, b) => b.lastModified - a.lastModified).slice(0, 300);
  }

  async oneShot(opts: { cwd: string; prompt: string; model?: string; timeoutMs?: number }): Promise<string> {
    const claude = await this.deps.detectClaude(this.ctx.env);
    if (!claude.found || !claude.path) {
      throw conflict('Claude Code was not found on this machine. Install it and sign in, then try again.', 'claude_not_found');
    }
    const controller = new AbortController();
    this.oneShots.add(controller);
    const timeoutMs = opts.timeoutMs ?? ONE_SHOT_TIMEOUT_MS;
    let timer: NodeJS.Timeout | undefined;
    const timedOut = new Promise<never>((_, reject) => {
      timer = setTimeout(() => {
        controller.abort();
        reject(new HttpError(504, 'timeout', 'Claude Code did not answer in time'));
      }, timeoutMs);
    });
    const answer = this.deps.sdk.oneShot({
      cwd: opts.cwd,
      env: this.ctx.env,
      executable: claude.path,
      prompt: opts.prompt,
      model: opts.model ?? 'haiku',
      signal: controller.signal,
    });
    // The loser of the race still settles later; its outcome is already decided.
    answer.catch(() => {});
    try {
      return await Promise.race([answer, timedOut]);
    } finally {
      clearTimeout(timer);
      this.oneShots.delete(controller);
    }
  }
}
