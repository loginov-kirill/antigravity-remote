import fs from 'node:fs';
import fsp from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import {
  isLive,
  type AntigravityInfo,
  type AntigravityQuotaBucket,
  type Attachment,
  type AttachmentContent,
  type ClaudeEnvironment,
  type CreateSessionBody,
  type Effort,
  type Id,
  type ModelInfo,
  type PendingRequest,
  type QueuedMessage,
  type RequestResponse,
  type SendMessageBody,
  type Session,
  type SessionPhase,
  type SlashCommandInfo,
  type TranscriptPage,
  type UpdateSessionBody,
  type UserItem,
} from '@pod/protocol';
import type { AntigravityService, AppContext } from '../../core/context.ts';
import { JsonFile } from '../../core/json-file.ts';
import { createLogger } from '../../core/log.ts';
import { badRequest, conflict, errorMessage, notFound } from '../../util/errors.ts';
import { newId } from '../../util/ids.ts';
import { resolveInside } from '../../util/paths.ts';
import { clip, composeMessageText, deriveTitle } from '../claude/text.ts';
import { EMPTY_ANNOTATIONS, parseAnnotations, type Annotations } from './annotations.ts';
import { modelLabel, splitModelLabel, type AntigravityBridge, type QuestionAnswer } from './bridge.ts';
import { ANTIGRAVITY_BUILTIN_COMMANDS, scanAntigravityEnvironment } from './environment.ts';
import { HudColorBridge } from './hud-colors.ts';
import { annotationFile, conversationDirs, transcriptFiles, type AntigravityPaths } from './paths.ts';
import { projectForFolder, readProjects, readSidecarProjectIds, registerAntigravityProject, type AgProject } from './projects-config.ts';
import { isRunningStatus, SummariesDb, type ConversationRow } from './summaries.ts';
import { StepStore } from './step-store.ts';
import { answerPreview, itemPatch, mapTranscript, parseTranscript, type AgStep, type MappedTranscript } from './transcript.ts';
import { correctedRow, TurnTails } from './turn-state.ts';

const log = createLogger('antigravity');

/** Conversations changed within this window are mirrored. */
const WINDOW_MS = 14 * 24 * 3600_000;
const LIMIT = 300;
/** How often the index is read when something is running, and when nothing is. */
const POLL_LIVE_MS = 1_500;
const POLL_IDLE_MS = 10_000;
const DEBOUNCE_MS = 150;
/** A conversation the app still calls busy after this long is treated as finished. */
const STALE_LIVE_MS = 12 * 3600_000;
/** A finished conversation first seen this soon after its last step counts as unread. */
const FRESH_UNREAD_MS = 30 * 60_000;
const MARKED_UNREAD_MS = 24 * 3600_000;
/** Transcripts opened this recently are kept in step with the file while the app works. */
const HOT_MS = 10 * 60_000;
/** How long a message sent from Pod may take to show up in the transcript before the index is believed again. */
const SENT_GRACE_MS = 60_000;
const MAX_ATTACHMENT_BYTES = 32 * 1024 * 1024;
const IMAGE_TYPES = new Set(['image/png', 'image/jpeg', 'image/gif', 'image/webp']);

interface MirrorState {
  /** Conversations the user deleted in Pod. They stay in the app and are not mirrored again. */
  forgotten: string[];
  /** When the user last opened a conversation in Pod, by conversation id. */
  readAt: Record<string, number>;
}

interface SyncMark {
  file: string;
  size: number;
  mtimeMs: number;
  live: boolean;
  /** Index of the error step taken from the conversation's database, when the file lacks it. */
  errorStep: number | null;
}

export interface AntigravityDeps {
  paths: AntigravityPaths;
  /** `~/.gemini/config`: the app's project configs and its settings file. */
  configDir: string;
  bridge: AntigravityBridge;
  now?: () => number;
  windowMs?: number;
  limit?: number;
  /** False in tests: no file watcher and no timer, scans run on request. */
  watch?: boolean;
}

function safeFileName(name: string): string {
  const base = path.basename(name).replace(/[^\w.() -]+/g, '_');
  return base || 'file';
}

/**
 * Keeps the conversations of the Antigravity desktop app in Pod as sessions
 * of their own engine. The app's index and transcript files are the source
 * of truth; Pod reads them and never writes to them. Steering (messages,
 * answers, stop, retry) goes through the bridge into the running app.
 */
export class AntigravityManager implements AntigravityService {
  private db: SummariesDb | null = null;
  private readonly byConversation = new Map<string, Id>();
  private readonly requests = new Map<Id, PendingRequest[]>();
  private readonly synced = new Map<Id, SyncMark>();
  private readonly stepStore: StepStore;
  private readonly hot = new Map<Id, number>();
  private readonly turnTails = new TurnTails();
  /** Messages handed to the app whose step has not been seen yet, by session. */
  private readonly sentAt = new Map<Id, number>();
  /** Turns the user stopped from Pod, by conversation id. */
  private readonly stoppedAt = new Map<string, number>();
  private readonly state: MirrorState;
  private readonly stateFile: JsonFile<MirrorState>;
  private agProjects = new Map<string, AgProject>();
  private running: { running: boolean; problem: string | null; at: number } = { running: false, problem: null, at: 0 };
  private quotas: AntigravityQuotaBucket[] = [];
  private quotasAt = 0;
  private readonly hudColors: HudColorBridge;
  private readonly importedLabelAt = new Map<Id, number>();
  private watchers: fs.FSWatcher[] = [];
  private pollTimer: NodeJS.Timeout | null = null;
  private scanTimer: NodeJS.Timeout | null = null;
  private scanning: Promise<void> | null = null;
  private scanAgain = false;
  private stopped = false;
  private offSettings: (() => void) | null = null;
  private offLabels: (() => void) | null = null;
  private readonly now: () => number;

  constructor(
    private readonly ctx: AppContext,
    private readonly deps: AntigravityDeps,
  ) {
    this.now = deps.now ?? (() => Date.now());
    this.stepStore = new StepStore(deps.paths);
    this.hudColors = new HudColorBridge(ctx.env, os.homedir(), deps.watch !== false);
    const file = path.join(ctx.config.dataDir, 'antigravity.json');
    const stored = JsonFile.read<Partial<MirrorState>>(file);
    this.state = { forgotten: stored?.forgotten ?? [], readAt: stored?.readAt ?? {} };
    this.stateFile = new JsonFile<MirrorState>(file, () => this.state);
  }

  // ---------------------------------------------------------------------------
  // Lifecycle
  // ---------------------------------------------------------------------------

  /** Relearn which session stands for which conversation. Before the server listens. */
  recover(): void {
    for (const session of this.ctx.db.sessions.all()) {
      if (session.engine !== 'antigravity' || !session.antigravityConversationId) continue;
      this.byConversation.set(session.antigravityConversationId, session.id);
    }
  }

  get enabled(): boolean {
    return this.ctx.db.settings.antigravityMirror && fs.existsSync(this.deps.paths.summariesDb);
  }

  start(): void {
    this.offSettings = this.ctx.bus.on((event) => {
      if (event.type !== 'settings') return;
      if (event.settings.antigravityMirror) this.begin();
      else this.end(true);
    });
    if (this.deps.watch !== false) {
      this.offLabels = this.ctx.bus.on((event) => {
        if (event.type !== 'session.upsert') return;
        const s = event.session;
        if (!s.labelUpdatedAt || this.importedLabelAt.get(s.id) === s.labelUpdatedAt) return;
        const extId =
          s.engine === 'antigravity'
            ? (s.antigravityConversationId ?? '')
            : s.claudeSessionId
              ? `cc:${s.claudeSessionId}`
              : '';
        if (extId) {
          this.importedLabelAt.set(s.id, s.labelUpdatedAt);
          void this.hudColors.push(extId, s.label);
        }
      });
    }
    this.begin();
  }

  private begin(): void {
    if (this.stopped || !this.enabled) return;
    if (!this.db) this.db = new SummariesDb(this.deps.paths.summariesDb);
    this.loadProjects();
    if (this.deps.watch !== false && !this.watchers.length) {
      for (const dir of [this.deps.paths.home, this.deps.paths.annotationsDir]) {
        try {
          const watcher = fs.watch(dir, () => this.scheduleScan(DEBOUNCE_MS));
          watcher.on('error', (err) => log.debug('Watcher failed', err));
          this.watchers.push(watcher);
        } catch (err) {
          log.debug(`Cannot watch ${dir}`, err);
        }
      }
      this.armPoll(POLL_IDLE_MS);
    }
    this.scheduleScan(0);
  }

  /** Stop following the app. With `forget`, the mirrored sessions go too. */
  private end(forget: boolean): void {
    for (const watcher of this.watchers.splice(0)) watcher.close();
    if (this.pollTimer) clearTimeout(this.pollTimer);
    this.pollTimer = null;
    if (this.scanTimer) clearTimeout(this.scanTimer);
    this.scanTimer = null;
    this.db?.close();
    this.db = null;
    if (!forget) return;
    for (const [conversationId, sessionId] of [...this.byConversation]) {
      this.dropSession(sessionId);
      this.byConversation.delete(conversationId);
    }
  }

  stop(): void {
    this.stopped = true;
    this.offSettings?.();
    this.offLabels?.();
    this.end(false);
    this.stateFile.flush();
  }

  private armPoll(ms: number): void {
    if (this.pollTimer) clearTimeout(this.pollTimer);
    this.pollTimer = setTimeout(() => {
      this.pollTimer = null;
      void this.scan().finally(() => {
        if (!this.stopped && this.db) this.armPoll(this.anyLive() ? POLL_LIVE_MS : POLL_IDLE_MS);
      });
    }, ms);
    this.pollTimer.unref();
  }

  private anyLive(): boolean {
    for (const sessionId of this.byConversation.values()) {
      const session = this.ctx.db.sessions.get(sessionId);
      if (session && isLive(session.phase)) return true;
    }
    return false;
  }

  scheduleScan(delayMs: number): void {
    if (this.stopped || !this.db) return;
    if (this.scanTimer) clearTimeout(this.scanTimer);
    this.scanTimer = setTimeout(() => {
      this.scanTimer = null;
      void this.scan();
    }, delayMs);
    this.scanTimer.unref();
  }

  private loadProjects(): void {
    const sidecars = readSidecarProjectIds(path.join(this.deps.configDir, 'config.json'));
    this.agProjects = readProjects(path.join(this.deps.configDir, 'projects'), sidecars);
  }

  private persistState(): void {
    this.stateFile.schedule();
  }

  // ---------------------------------------------------------------------------
  // Scanning the app's index
  // ---------------------------------------------------------------------------

  /** Read the index and bring the mirrored sessions up to date. One scan runs at a time. */
  scan(): Promise<void> {
    if (this.scanning) {
      this.scanAgain = true;
      return this.scanning;
    }
    this.scanning = this.scanOnce()
      .catch((err: unknown) => log.warn('Scan failed', err))
      .finally(() => {
        this.scanning = null;
        if (this.scanAgain) {
          this.scanAgain = false;
          this.scheduleScan(50);
        }
      });
    return this.scanning;
  }

  private async scanOnce(): Promise<void> {
    const db = this.db;
    if (!db) return;
    const now = this.now();
    this.loadProjects();
    let rows: ConversationRow[];
    try {
      rows = db.recent(now - (this.deps.windowMs ?? WINDOW_MS), this.deps.limit ?? LIMIT).map((row) => this.corrected(row));
    } catch (err) {
      // The app may be writing: try again shortly rather than report half an index.
      log.debug('Index read failed', err);
      this.scheduleScan(400);
      return;
    }
    const forgotten = new Set(this.state.forgotten);
    const seen = new Set<string>();
    const kept = rows.filter((row) => !row.killed && !forgotten.has(row.id));
    const liveChildren = db.liveChildren(kept.map((row) => row.id));

    for (const row of kept) {
      seen.add(row.id);
      try {
        await this.applyRow(row, liveChildren.get(row.id) ?? 0, now);
      } catch (err) {
        log.warn(`Could not mirror conversation ${row.id}`, err);
      }
    }

    // Conversations that left the window are let go, unless the user marked them in Pod.
    for (const [conversationId, sessionId] of [...this.byConversation]) {
      if (seen.has(conversationId)) continue;
      const session = this.ctx.db.sessions.get(sessionId);
      if (!session) {
        this.byConversation.delete(conversationId);
        continue;
      }
      let row: ConversationRow | null = null;
      try {
        row = this.rowOf(conversationId);
      } catch {
        continue;
      }
      if (row && (session.pinned || session.label)) {
        await this.applyRow(row, liveChildren.get(row.id) ?? 0, now).catch(() => {});
        continue;
      }
      this.dropSession(sessionId);
      this.byConversation.delete(conversationId);
    }
    // Seed non-archived, non-automation Antigravity user projects even when they have 0 recent chats.
    if (this.deps.watch !== false) {
      for (const agProject of this.agProjects.values()) {
        if (agProject.archived || agProject.automation || agProject.workspaceOnly) continue;
        const folder = agProject.folders[0];
        if (folder && fs.existsSync(folder)) {
          await this.home(folder).catch(() => {});
        }
      }
      await this.reconcileHudColors();
    }
    await this.refreshRunning();
  }

  /** Reconcile 7-color labels from AntigravityHUD (LWW) across Antigravity and Claude Code sessions. */
  private async reconcileHudColors(): Promise<void> {
    const hud = await this.hudColors.read();
    const entries = Object.entries(hud.labels);
    if (!entries.length) return;
    for (const session of this.ctx.db.sessions.all()) {
      const extId =
        session.engine === 'antigravity'
          ? (session.antigravityConversationId ?? '')
          : session.claudeSessionId
            ? `cc:${session.claudeSessionId}`
            : '';
      if (!extId) continue;
      const remote = hud.labels[extId];
      if (!remote || remote.updatedAt <= session.labelUpdatedAt) continue;
      if (remote.label === session.label) {
        this.importedLabelAt.set(session.id, remote.updatedAt);
        continue;
      }
      this.importedLabelAt.set(session.id, remote.updatedAt);
      this.ctx.db.sessions.update(session.id, { label: remote.label, labelUpdatedAt: remote.updatedAt });
    }
  }

  private readAnnotations(conversationId: string): Annotations {
    try {
      return parseAnnotations(fs.readFileSync(annotationFile(this.deps.paths, conversationId), 'utf8'));
    } catch {
      return EMPTY_ANNOTATIONS;
    }
  }

  private homeCache = new Map<string, Promise<{ projectId: Id; workspaceId: Id }>>();

  /** The Pod project and workspace for a folder of the app. The chats project when there is none. */
  private home(folder: string | null): Promise<{ projectId: Id; workspaceId: Id }> {
    const key = folder ?? '';
    let pending = this.homeCache.get(key);
    if (!pending) {
      pending = (async () => {
        const worktrees = this.ctx.services.worktrees;
        const project = folder && fs.existsSync(folder) ? await worktrees.ensureProject(folder) : await worktrees.ensureChatsProject();
        const workspace = await worktrees.ensureMainWorkspace(project.id);
        return { projectId: project.id, workspaceId: workspace.id };
      })();
      pending.catch(() => this.homeCache.delete(key));
      this.homeCache.set(key, pending);
      // Folders can be added or removed any time; the cache only spans a burst of scans.
      setTimeout(() => this.homeCache.delete(key), 60_000).unref();
    }
    return pending;
  }

  private async applyRow(row: ConversationRow, liveChildren: number, now: number): Promise<void> {
    const agProject = this.agProjects.get(row.projectId);
    const folder = row.workspacePaths[0] ?? agProject?.folders[0] ?? null;
    const sessionId = this.byConversation.get(row.id);
    const existing = sessionId ? this.ctx.db.sessions.get(sessionId) : undefined;
    const home = existing ? { projectId: existing.projectId, workspaceId: existing.workspaceId } : await this.home(folder);

    const fresh = now - row.lastModifiedAt < STALE_LIVE_MS;
    const busy = (fresh && (isRunningStatus(row.status) || row.notFullyIdle || liveChildren > 0)) || (sessionId !== undefined && this.awaitsStep(sessionId, row, now));
    const annotations = this.readAnnotations(row.id);

    const id = sessionId ?? newId('ses');
    const previous = existing?.phase;
    const changed = !existing || existing.updatedAt !== row.lastModifiedAt || isLive(existing.phase) !== busy;
    const wantsSync =
      busy ||
      (!busy && fresh && row.stepCount <= 1 && !this.synced.has(id)) ||
      (changed && (isLive(existing?.phase ?? 'idle') || (this.hot.get(id) ?? 0) > now - HOT_MS));

    let mapped: MappedTranscript | null = null;
    if (wantsSync || (existing && changed && this.synced.has(id))) {
      mapped = await this.syncTranscript(id, row, home.workspaceId, busy);
    }

    // The error that ended a turn is missing from the transcript file, and can land in the
    // conversation's database a little after the index says the agent is idle.
    const storeError = !busy && fresh ? this.trailingError(row) : null;
    if (storeError && !mapped && this.synced.has(id)) mapped = await this.syncTranscript(id, row, home.workspaceId, busy);

    const requests = busy ? (this.requests.get(id) ?? []) : [];
    if (!busy && this.requests.get(id)?.length) this.setRequests(id, []);

    const readAt = Math.max(this.state.readAt[row.id] ?? 0, annotations.lastViewedAt ?? 0);
    const readInApp = readAt >= row.lastModifiedAt - 500;
    const endedWithModel = row.lastUserInputStep < row.stepCount - 1 && row.stepCount > 0;
    const lastError = mapped ? mapped.lastError : (storeError?.error ?? existing?.lastError ?? null);

    let phase: SessionPhase;
    if (busy) phase = requests.length ? 'waiting' : 'running';
    else if (lastError) phase = 'error';
    else if (previous !== undefined && isLive(previous)) phase = 'completed';
    else if (previous === 'completed') phase = readInApp ? 'idle' : 'completed';
    else if (previous === 'idle' || previous === 'error') phase = 'idle';
    else {
      // First sighting of a finished conversation.
      const age = now - row.lastModifiedAt;
      const unread = endedWithModel && !readInApp && (annotations.markedUnread ? age < MARKED_UNREAD_MS : age < FRESH_UNREAD_MS);
      phase = unread ? 'completed' : 'idle';
    }

    const title =
      existing?.titleSource === 'user'
        ? existing.title
        : row.title.trim() || annotations.title?.trim() || deriveTitle(row.preview) || existing?.title || 'New conversation';

    const fallbackActivity = isRunningStatus(row.status) ? 'Thinking' : liveChildren > 0 ? 'Subagent working' : 'Working';
    const activity = busy ? (mapped?.activity ?? existing?.activity ?? fallbackActivity) : null;
    const lastStartedAt = row.lastUserInputAt ?? existing?.lastStartedAt ?? row.lastModifiedAt;

    const patch: Partial<Session> = {
      projectId: home.projectId,
      workspaceId: home.workspaceId,
      title,
      phase,
      activity,
      subagentCount: busy ? liveChildren : 0,
      pendingRequestCount: requests.length,
      origin: agProject?.automation ? 'automation' : 'user',
      updatedAt: row.lastModifiedAt,
      completedAt: busy ? (existing?.completedAt ?? null) : row.lastModifiedAt,
      turnStartedAt: busy ? (mapped?.turnStartedAt ?? row.lastUserInputAt ?? existing?.turnStartedAt ?? row.lastModifiedAt) : null,
      lastStartedAt,
      lastError: phase === 'error' ? lastError : null,
      transcriptLength: mapped ? mapped.items.length : (existing?.transcriptLength ?? row.stepCount),
    };
    if (mapped) {
      patch.usage = mapped.usage;
      patch.lastAnswerPreview = answerPreview(mapped.lastAnswer);
      if (mapped.firstTs && (!existing || existing.createdAt > mapped.firstTs)) patch.createdAt = mapped.firstTs;
    }

    if (!existing) {
      const session: Session = {
        id,
        projectId: home.projectId,
        workspaceId: home.workspaceId,
        title,
        titleSource: 'auto',
        claudeSessionId: null,
        engine: 'antigravity',
        antigravityConversationId: row.id,
        phase,
        activity,
        subagentCount: 0,
        pendingRequestCount: 0,
        label: null,
        labelUpdatedAt: 0,
        pinned: annotations.pinned,
        archived: annotations.archived,
        model: null,
        effort: null,
        permissionMode: 'default',
        origin: 'user',
        automationId: null,
        createdAt: Math.min(row.lastUserInputAt ?? row.lastModifiedAt, row.lastModifiedAt),
        updatedAt: row.lastModifiedAt,
        completedAt: null,
        turnStartedAt: null,
        lastStartedAt,
        usage: { inputTokens: 0, outputTokens: 0, cacheReadTokens: 0, cacheCreationTokens: 0, costUsd: 0, turns: 0, contextFill: null },
        queue: [],
        lastAnswerPreview: null,
        lastError: null,
        transcriptLength: row.stepCount,
        todos: [],
        ...patch,
      };
      this.byConversation.set(row.id, id);
      this.ctx.db.sessions.upsert(session);
      return;
    }
    this.save(id, patch);
  }

  /** Write only what differs, so the clients are not told about nothing. */
  private save(id: Id, patch: Partial<Session>): Session | undefined {
    const session = this.ctx.db.sessions.get(id);
    if (!session) return undefined;
    const effective: Partial<Session> = {};
    for (const [key, value] of Object.entries(patch) as [keyof Session, Session[keyof Session]][]) {
      if (JSON.stringify(session[key]) !== JSON.stringify(value)) (effective as Record<string, unknown>)[key] = value;
    }
    if (!Object.keys(effective).length) return session;
    return this.ctx.db.sessions.update(id, effective);
  }

  private dropSession(sessionId: Id): void {
    this.setRequests(sessionId, []);
    this.synced.delete(sessionId);
    this.hot.delete(sessionId);
    this.sentAt.delete(sessionId);
    if (this.ctx.db.sessions.get(sessionId)) this.ctx.db.sessions.remove(sessionId);
    void this.ctx.db.transcripts.remove(sessionId);
  }

  private async refreshRunning(): Promise<void> {
    const now = this.now();
    if (now - this.running.at < 5_000) return;
    try {
      const probe = await this.deps.bridge.probe();
      let quotasChanged = false;
      if (probe.running && this.deps.bridge.quotas && now - this.quotasAt >= 45_000) {
        this.quotasAt = now;
        const nextQuotas = await this.deps.bridge.quotas().catch(() => []);
        // An empty answer is a missed call, not an account without limits.
        if (nextQuotas.length && JSON.stringify(nextQuotas) !== JSON.stringify(this.quotas)) {
          this.quotas = nextQuotas;
          quotasChanged = true;
        }
      }
      const changed = probe.running !== this.running.running || probe.problem !== this.running.problem || quotasChanged;
      this.running = { ...probe, at: now };
      if (changed) this.ctx.bus.publish({ type: 'host', host: await this.hostInfo() });
    } catch (err) {
      this.running = { running: false, problem: errorMessage(err), at: now };
    }
  }

  private async hostInfo() {
    // Lazy import keeps the module free of a cycle with the http core at load time.
    const { buildHostInfo } = await import('../../core/http.ts');
    return buildHostInfo(this.ctx);
  }

  // ---------------------------------------------------------------------------
  // Transcripts
  // ---------------------------------------------------------------------------

  /** The error this conversation ended on. A database behind the index still shows an older one, which does not count. */
  private trailingError(row: ConversationRow): AgStep | null {
    const step = this.stepStore.trailingError(row.id, this.now());
    return step && step.step_index >= row.stepCount - 1 ? step : null;
  }

  private transcriptFile(conversationId: string): string | null {
    for (const file of transcriptFiles(this.deps.paths, conversationId)) {
      if (fs.existsSync(file)) return file;
    }
    return null;
  }

  /**
   * Bring Pod's copy of a transcript in line with the file the app writes:
   * new steps are appended, steps that finished since are patched. Returns
   * what the file says now, or null when it did not change.
   */
  private async syncTranscript(sessionId: Id, row: ConversationRow, workspaceId: Id, live: boolean, force = false): Promise<MappedTranscript | null> {
    const file = this.transcriptFile(row.id);
    const mark = this.synced.get(sessionId);
    const storeError = live ? null : this.trailingError(row);
    const errorStep = storeError?.step_index ?? null;
    let markFile = '';
    let markSize = 0;
    let markMtimeMs = 0;
    let text = '';
    let steps: AgStep[] = [];

    if (file) {
      let stat: fs.Stats;
      try {
        stat = await fsp.stat(file);
      } catch {
        return null;
      }
      markFile = file;
      markSize = stat.size;
      markMtimeMs = stat.mtimeMs;
      if (
        !force &&
        mark &&
        mark.file === markFile &&
        mark.size === markSize &&
        mark.mtimeMs === markMtimeMs &&
        mark.live === live &&
        mark.errorStep === errorStep
      ) {
        return null;
      }
      text = await fsp.readFile(file, 'utf8');
      steps = parseTranscript(text);
    } else {
      const fallback = this.stepStore.fallbackSteps(row.id, this.now());
      if (!fallback) return null;
      markFile = fallback.file;
      markSize = fallback.size;
      markMtimeMs = fallback.mtimeMs;
      if (
        !force &&
        mark &&
        mark.file === markFile &&
        mark.size === markSize &&
        mark.mtimeMs === markMtimeMs &&
        mark.live === live &&
        mark.errorStep === errorStep
      ) {
        return null;
      }
      steps = fallback.steps;
    }

    const cwd = this.ctx.db.workspaces.get(workspaceId)?.path ?? row.workspacePaths[0] ?? '';
    if (storeError && storeError.step_index > (steps[steps.length - 1]?.step_index ?? -1)) steps.push(storeError);
    const mapped = mapTranscript(steps, { sessionId, cwd, live, now: this.now(), expectedStepCount: row.stepCount });

    const stored = this.ctx.db.transcripts.all(sessionId);
    const byId = new Map(stored.map((item) => [item.id, item]));
    const fresh = [];
    for (const item of mapped.items) {
      const before = byId.get(item.id);
      if (!before) {
        fresh.push(item);
        continue;
      }
      const patch = itemPatch(before, item);
      if (patch) this.ctx.db.transcripts.patch(sessionId, item.id, patch);
    }
    if (fresh.length) this.ctx.db.transcripts.append(sessionId, ...fresh);
    // A notice the mapper no longer writes, because a run of goal nudges now
    // folds into one line, is emptied. An empty notice renders as nothing.
    const mappedIds = new Set(mapped.items.map((item) => item.id));
    for (const item of stored) {
      if (item.kind !== 'notice' || !item.text || mappedIds.has(item.id)) continue;
      this.ctx.db.transcripts.patch(sessionId, item.id, { text: '' });
    }
    this.reconcilePending(sessionId, stored, fresh);
    this.synced.set(sessionId, { file: markFile, size: markSize, mtimeMs: markMtimeMs, live, errorStep });

    this.setRequests(sessionId, live ? mapped.requests : []);
    const session = this.ctx.db.sessions.get(sessionId);
    if (session && text) {
      const model = lastModelPick(text);
      if (model && (session.model !== model.base || session.effort !== model.effort)) {
        this.save(sessionId, { model: model.base, effort: model.effort });
      }
    }
    return mapped;
  }

  /**
   * A message sent from Pod shows up at once as a pending item and in the
   * queue. Once the app has written the real step, the stand-in is emptied
   * (an empty user item renders as nothing) and the queue entry goes.
   */
  private reconcilePending(sessionId: Id, stored: readonly { id: Id; kind: string }[], fresh: readonly { kind: string; text?: string; ts: number }[]): void {
    const arrived = fresh.filter((item): item is UserItem & { ts: number } => item.kind === 'user');
    if (!arrived.length) return;
    const matches = (text: string, since: number) =>
      arrived.some((item) => item.ts >= since - 15_000 && (item.text.includes(text) || text.includes(item.text)));
    for (const item of stored) {
      if (item.kind !== 'user' || !item.id.startsWith('pending_')) continue;
      const user = item as UserItem;
      if (user.text && matches(user.text, user.ts)) this.ctx.db.transcripts.patch(sessionId, item.id, { text: '', attachments: [] });
    }
    const session = this.ctx.db.sessions.get(sessionId);
    if (!session?.queue.length) return;
    const queue = session.queue.filter((message) => !matches(message.text, message.createdAt));
    if (queue.length !== session.queue.length) this.save(sessionId, { queue });
  }

  private setRequests(sessionId: Id, next: PendingRequest[]): void {
    const current = this.requests.get(sessionId) ?? [];
    const nextIds = new Set(next.map((request) => request.id));
    for (const request of current) {
      if (!nextIds.has(request.id)) this.ctx.bus.publish({ type: 'request.close', sessionId, id: request.id });
    }
    const currentIds = new Set(current.map((request) => request.id));
    for (const request of next) {
      if (!currentIds.has(request.id)) this.ctx.bus.publish({ type: 'request.open', request });
    }
    if (next.length) this.requests.set(sessionId, next);
    else this.requests.delete(sessionId);
  }

  // ---------------------------------------------------------------------------
  // The service
  // ---------------------------------------------------------------------------

  info(): AntigravityInfo {
    const clients = this.deps.bridge.clients?.();
    return {
      found: fs.existsSync(this.deps.paths.summariesDb),
      running: this.running.running,
      mirrored: this.byConversation.size,
      problem: this.running.problem,
      ...(clients?.length ? { clients } : {}),
      ...(this.quotas.length ? { quotas: this.quotas } : {}),
    };
  }

  pendingRequests(): PendingRequest[] {
    return [...this.requests.values()].flat();
  }

  private conversationOf(session: Session): string {
    const id = session.antigravityConversationId;
    if (session.engine !== 'antigravity' || !id) throw badRequest('This is not an Antigravity session');
    return id;
  }

  private rowOf(conversationId: string): ConversationRow | null {
    try {
      const row = this.db?.row(conversationId);
      return row ? this.corrected(row) : null;
    } catch {
      return null;
    }
  }

  /** The index row, brought up to date from the transcript when the index is behind it. */
  private corrected(row: ConversationRow): ConversationRow {
    const tail = this.turnTails.newerThan(row, this.transcriptFile(row.id));
    return tail ? correctedRow(row, tail, this.now(), this.stoppedAt.get(row.id)) : row;
  }

  /** True while a message sent from Pod has not reached the transcript, so an index that still says idle is not believed. */
  private awaitsStep(sessionId: Id, row: ConversationRow, now: number): boolean {
    const sentAt = this.sentAt.get(sessionId);
    if (sentAt === undefined) return false;
    // Steps carry whole seconds.
    const arrived = (row.lastUserInputAt ?? 0) >= Math.floor(sentAt / 1000) * 1000;
    if (!arrived && now - sentAt < SENT_GRACE_MS) return true;
    this.sentAt.delete(sessionId);
    return false;
  }

  private requireApp(): void {
    if (!this.enabled) throw conflict('Antigravity is not set up on this machine', 'antigravity_missing');
  }

  private async storeAttachments(sessionId: Id, incoming: Attachment[]): Promise<Attachment[]> {
    if (!incoming.length) return [];
    const dir = path.join(this.ctx.config.dataDir, 'attachments', sessionId);
    await fsp.mkdir(dir, { recursive: true, mode: 0o700 });
    const stored: Attachment[] = [];
    for (const attachment of incoming) {
      if (!attachment.data) throw badRequest(`The attachment "${attachment.name}" is empty`, 'attachment_empty');
      const bytes = Buffer.from(attachment.data, 'base64');
      if (!bytes.length) throw badRequest(`The attachment "${attachment.name}" is empty`, 'attachment_empty');
      if (bytes.length > MAX_ATTACHMENT_BYTES) throw badRequest(`The attachment "${attachment.name}" is larger than 32 MB`, 'attachment_too_large');
      const id = newId('att');
      const file = await resolveInside(dir, `${id}-${safeFileName(attachment.name)}`);
      await fsp.writeFile(file, bytes, { mode: 0o600 });
      stored.push({
        id,
        kind: IMAGE_TYPES.has(attachment.mediaType) ? 'image' : 'file',
        name: attachment.name,
        mediaType: attachment.mediaType,
        path: file,
        size: bytes.length,
      });
    }
    return stored;
  }

  async create(body: CreateSessionBody): Promise<Session> {
    this.requireApp();
    const project = body.projectId ? this.ctx.db.projects.require(body.projectId) : await this.ctx.services.worktrees.ensureChatsProject();
    const workspace = body.workspaceId
      ? this.ctx.db.workspaces.require(body.workspaceId)
      : await this.ctx.services.worktrees.ensureMainWorkspace(project.id);
    if (workspace.projectId !== project.id) throw badRequest('The workspace belongs to another project');
    const prompt = body.prompt?.trim() ?? '';
    if (!prompt && !(body.attachments?.length ?? 0)) {
      throw badRequest('Antigravity starts a conversation from its first message. Write one.', 'empty_message');
    }
    this.loadProjects();
    let agProject: AgProject | null = null;
    if (!project.isChats) {
      agProject = projectForFolder(this.agProjects, workspace.path) ?? projectForFolder(this.agProjects, project.path);
      if (!agProject) {
        const latest = this.db?.latestInWorkspace(workspace.path) ?? this.db?.latestInWorkspace(project.path);
        if (latest?.projectId && this.agProjects.has(latest.projectId)) {
          agProject = this.agProjects.get(latest.projectId) ?? null;
        }
      }
      if (!agProject && fs.existsSync(project.path)) {
        agProject = registerAntigravityProject({
          projectsDir: path.join(this.deps.configDir, 'projects'),
          name: project.name,
          folder: project.path,
          isGitRepo: project.isGitRepo,
          defaultBranch: project.defaultBranch,
        });
        this.agProjects.set(agProject.id, agProject);
      }
      if (!agProject) {
        throw conflict(`Antigravity has no project for ${project.name}. Open the folder in Antigravity once, then try again.`, 'antigravity_no_project');
      }
    }
    const id = newId('ses');
    const attachments = await this.storeAttachments(id, body.attachments ?? []);
    const model = body.model ?? (!project.isChats ? (project.defaultAntigravityModel ?? null) : null);
    const effort = model ? (body.effort ?? (!project.isChats ? (project.defaultAntigravityEffort ?? null) : null)) : null;
    if (!project.isChats && (body.model !== undefined || body.effort !== undefined)) {
      this.ctx.db.projects.update(project.id, {
        defaultAntigravityModel: model,
        defaultAntigravityEffort: effort,
      });
    }
    let conversationId: string;
    try {
      conversationId = await this.deps.bridge.createConversation({
        projectId: agProject?.id ?? null,
        text: prompt,
        model: modelLabel(model, effort),
        attachments: attachments.map((attachment) => attachment.path as string),
      });
    } catch (err) {
      await fsp.rm(path.join(this.ctx.config.dataDir, 'attachments', id), { recursive: true, force: true });
      throw conflict(`Antigravity did not start the conversation: ${errorMessage(err)}`, 'antigravity_failed');
    }
    const now = this.now();
    const session: Session = {
      id,
      projectId: project.id,
      workspaceId: workspace.id,
      title: deriveTitle(prompt) ?? 'New conversation',
      titleSource: 'auto',
      claudeSessionId: null,
      engine: 'antigravity',
      antigravityConversationId: conversationId,
      phase: 'running',
      activity: 'Thinking',
      subagentCount: 0,
      pendingRequestCount: 0,
      label: null,
      labelUpdatedAt: 0,
      pinned: false,
      archived: false,
      model,
      effort,
      permissionMode: 'default',
      origin: 'user',
      automationId: null,
      createdAt: now,
      updatedAt: now,
      completedAt: null,
      turnStartedAt: now,
      lastStartedAt: now,
      usage: { inputTokens: 0, outputTokens: 0, cacheReadTokens: 0, cacheCreationTokens: 0, costUsd: 0, turns: 1, contextFill: null },
      queue: [],
      lastAnswerPreview: null,
      lastError: null,
      transcriptLength: 1,
      todos: [],
    };
    this.byConversation.set(conversationId, id);
    this.ctx.db.sessions.upsert(session);
    this.ctx.db.transcripts.append(id, { id: `pending_${newId('msg')}`, ts: now, kind: 'user', text: prompt, attachments });
    this.hot.set(id, now);
    this.scheduleScan(400);
    return this.ctx.db.sessions.require(id);
  }

  async send(id: Id, body: SendMessageBody): Promise<{ queued: boolean }> {
    this.requireApp();
    const session = this.ctx.db.sessions.require(id);
    const conversationId = this.conversationOf(session);
    const text = composeMessageText(body.text ?? '', body.reviewNotes);
    if (!text && !(body.attachments?.length ?? 0)) throw badRequest('The message is empty', 'empty_message');
    const attachments = await this.storeAttachments(id, body.attachments ?? []);
    const live = isLive(session.phase);
    const now = body.delivery === 'now' ? true : live ? false : null;
    const row = this.rowOf(conversationId);
    const handedOverAt = this.now();
    try {
      await this.deps.bridge.sendMessage({
        conversationId,
        projectId: row?.projectId ?? '',
        text: text || `(${attachments.length} attached files)`,
        now,
        attachments: attachments.map((attachment) => attachment.path as string),
      });
    } catch (err) {
      throw conflict(`Antigravity did not take the message: ${errorMessage(err)}`, 'antigravity_failed');
    }
    const at = this.now();
    this.hot.set(id, at);
    if (live && now === false) {
      const queued: QueuedMessage = { id: newId('msg'), text, attachments, createdAt: at };
      this.save(id, { queue: [...this.ctx.db.sessions.require(id).queue, queued] });
      this.scheduleScan(400);
      return { queued: true };
    }
    this.sentAt.set(id, handedOverAt);
    this.stoppedAt.delete(conversationId);
    this.ctx.db.transcripts.append(id, { id: `pending_${newId('msg')}`, ts: at, kind: 'user', text, attachments });
    this.save(id, {
      phase: 'running',
      activity: 'Thinking',
      lastError: null,
      turnStartedAt: at,
      lastStartedAt: at,
      completedAt: null,
      pendingRequestCount: 0,
    });
    this.setRequests(id, []);
    this.scheduleScan(400);
    return { queued: false };
  }

  async interrupt(id: Id): Promise<void> {
    const session = this.ctx.db.sessions.require(id);
    const conversationId = this.conversationOf(session);
    if (!isLive(session.phase)) return;
    const row = this.rowOf(conversationId);
    try {
      await this.deps.bridge.stop(conversationId, row?.projectId ?? '');
    } catch (err) {
      throw conflict(errorMessage(err), 'antigravity_failed');
    }
    this.sentAt.delete(id);
    this.stoppedAt.set(conversationId, this.now());
    this.save(id, { activity: 'Stopping' });
    this.scheduleScan(350);
  }

  async retry(id: Id): Promise<void> {
    const session = this.ctx.db.sessions.require(id);
    const conversationId = this.conversationOf(session);
    if (session.phase !== 'error') throw conflict('There is nothing to retry: the last turn did not fail', 'nothing_to_retry');
    const row = this.rowOf(conversationId);
    try {
      await this.deps.bridge.retry(conversationId, row?.projectId ?? '');
    } catch (err) {
      throw conflict(`Antigravity could not retry: ${errorMessage(err)}`, 'antigravity_failed');
    }
    const now = this.now();
    this.stoppedAt.delete(conversationId);
    this.save(id, { phase: 'running', activity: 'Thinking', lastError: null, turnStartedAt: now, lastStartedAt: now });
    this.scheduleScan(350);
  }

  async sendQueuedNow(id: Id, messageId: Id): Promise<Session> {
    const session = this.ctx.db.sessions.require(id);
    const conversationId = this.conversationOf(session);
    const message = session.queue.find((queued) => queued.id === messageId);
    if (!message) return session;
    const row = this.rowOf(conversationId);
    try {
      await this.deps.bridge.sendQueuedNow(conversationId, row?.projectId ?? '', message.text);
    } catch (err) {
      throw conflict(errorMessage(err), 'antigravity_failed');
    }
    const at = this.now();
    this.hot.set(id, at);
    this.stoppedAt.delete(conversationId);
    this.ctx.db.transcripts.append(id, {
      id: `pending_${newId('msg')}`,
      ts: at,
      kind: 'user',
      text: message.text,
      attachments: message.attachments,
    });
    this.save(id, {
      queue: session.queue.filter((queued) => queued.id !== messageId),
      phase: 'running',
      activity: 'Thinking',
      lastError: null,
      turnStartedAt: session.turnStartedAt ?? at,
      lastStartedAt: at,
    });
    this.scheduleScan(400);
    return this.ctx.db.sessions.require(id);
  }

  async update(id: Id, body: UpdateSessionBody): Promise<Session> {
    const session = this.ctx.db.sessions.require(id);
    const conversationId = this.conversationOf(session);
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
      const at = body.labelUpdatedAt ?? this.now();
      if (at >= session.labelUpdatedAt) {
        patch.label = body.label;
        patch.labelUpdatedAt = at;
      }
    }
    if (body.model !== undefined) patch.model = body.model;
    if (body.effort !== undefined) patch.effort = body.effort;
    this.save(id, patch);

    const bridge = this.deps.bridge;
    const quietly = (promise: Promise<unknown>, what: string) => promise.catch((err: unknown) => log.debug(`${what} did not reach the app`, err));
    if (body.pinned !== undefined && body.pinned !== session.pinned) void quietly(bridge.setPinned(conversationId, body.pinned), 'Pin');
    if (body.archived !== undefined && body.archived !== session.archived) void quietly(bridge.setArchived(conversationId, body.archived), 'Archive');
    const wantsModel = (body.model !== undefined && body.model !== session.model) || (body.effort !== undefined && body.effort !== session.effort);
    if (wantsModel) {
      const current = this.ctx.db.sessions.require(id);
      const proj = this.ctx.db.projects.get(current.projectId);
      if (proj && !proj.isChats) {
        this.ctx.db.projects.update(proj.id, {
          defaultAntigravityModel: current.model,
          defaultAntigravityEffort: current.effort,
        });
      }
      const label = modelLabel(current.model, current.effort);
      if (label) {
        const row = this.rowOf(conversationId);
        void quietly(bridge.selectModel(conversationId, row?.projectId ?? '', label), 'Model choice');
      }
    }
    return this.ctx.db.sessions.require(id);
  }

  async remove(id: Id): Promise<void> {
    const session = this.ctx.db.sessions.require(id);
    const conversationId = this.conversationOf(session);
    if (!this.state.forgotten.includes(conversationId)) {
      this.state.forgotten.push(conversationId);
      // Forgetting is deliberate and rare: it is written at once, not on the lazy timer.
      this.stateFile.schedule();
      this.stateFile.flush();
    }
    this.byConversation.delete(conversationId);
    this.dropSession(id);
    await fsp.rm(path.join(this.ctx.config.dataDir, 'attachments', id), { recursive: true, force: true });
  }

  markRead(id: Id): Session {
    const session = this.ctx.db.sessions.require(id);
    const conversationId = this.conversationOf(session);
    this.state.readAt[conversationId] = this.now();
    this.persistState();
    if (session.phase !== 'completed') return session;
    // Read here is read in the app too, so its own unread marks agree.
    void this.deps.bridge.markRead([conversationId]).catch(() => {});
    return this.save(id, { phase: 'idle' }) ?? session;
  }

  markAllRead(): void {
    for (const sessionId of this.byConversation.values()) {
      const session = this.ctx.db.sessions.get(sessionId);
      if (session?.phase === 'completed') this.markRead(sessionId);
    }
  }

  async answerRequest(id: Id, requestId: Id, response: RequestResponse): Promise<void> {
    const session = this.ctx.db.sessions.require(id);
    const conversationId = this.conversationOf(session);
    const request = (this.requests.get(id) ?? []).find((entry) => entry.id === requestId);
    if (!request) throw notFound('Request');
    const row = this.rowOf(conversationId);
    const projectId = row?.projectId ?? '';
    let answers: QuestionAnswer[] = [];
    let action: 'submit' | 'skip' | 'cancel' = 'submit';
    if (request.kind === 'question' && response.kind === 'question') {
      if (response.skipped) action = 'skip';
      else answers = request.questions.map((question) => toAnswer(question.options.map((o) => o.label), response.answers[question.question]));
    } else if (request.kind === 'permission' && response.kind === 'permission') {
      if (response.decision === 'allow') answers = [{ optionIndices: [0], writeIn: '', skip: false }];
      else if (response.message?.trim()) answers = [{ optionIndices: [], writeIn: response.message.trim(), skip: false }];
      else action = 'skip';
    } else {
      throw badRequest('The answer does not match the request');
    }
    try {
      await this.deps.bridge.answerQuestion({ conversationId, projectId, answers, action });
    } catch (err) {
      throw conflict(`Antigravity did not take the answer: ${errorMessage(err)}`, 'antigravity_failed');
    }
    this.setRequests(id, (this.requests.get(id) ?? []).filter((entry) => entry.id !== requestId));
    const left = this.requests.get(id)?.length ?? 0;
    this.save(id, { pendingRequestCount: left, phase: left ? 'waiting' : 'running', activity: left ? 'Waiting for your answer' : 'Thinking' });
    this.scheduleScan(400);
  }

  async transcript(id: Id, opts: { before?: number; limit?: number }): Promise<TranscriptPage> {
    const session = this.ctx.db.sessions.require(id);
    const conversationId = this.conversationOf(session);
    this.hot.set(id, this.now());
    const row = this.rowOf(conversationId);
    if (row) {
      try {
        const mapped = await this.syncTranscript(id, row, session.workspaceId, isLive(session.phase), !this.synced.has(id));
        if (mapped) {
          const patch: Partial<Session> = {
            usage: mapped.usage,
            lastAnswerPreview: answerPreview(mapped.lastAnswer),
            transcriptLength: mapped.items.length,
          };
          if (!isLive(session.phase) && mapped.lastError) {
            patch.lastError = mapped.lastError;
            patch.phase = 'error';
          }
          if (mapped.firstTs && session.createdAt > mapped.firstTs) patch.createdAt = mapped.firstTs;
          this.save(id, patch);
        }
      } catch (err) {
        log.warn(`Transcript of ${conversationId} could not be read`, err);
      }
    }
    return this.ctx.db.transcripts.page(id, opts);
  }

  async attachment(id: Id, attachmentId: Id): Promise<AttachmentContent> {
    const session = this.ctx.db.sessions.require(id);
    const conversationId = this.conversationOf(session);
    let found: Attachment | undefined;
    for (const item of this.ctx.db.transcripts.all(id)) {
      if (item.kind !== 'user') continue;
      found = item.attachments.find((attachment) => attachment.id === attachmentId);
      if (found) break;
    }
    found ??= session.queue.flatMap((message) => message.attachments).find((attachment) => attachment.id === attachmentId);
    if (!found?.path) throw notFound('Attachment');
    const workspacePath = this.ctx.db.workspaces.get(session.workspaceId)?.path;
    const roots = [
      ...conversationDirs(this.deps.paths, conversationId),
      path.join(this.ctx.config.dataDir, 'attachments', id),
      ...(workspacePath ? [workspacePath] : []),
    ];
    let candidatePath = found.path;
    if (!fs.existsSync(candidatePath) && candidatePath.includes('/brain/') && !candidatePath.includes('/vault/brain/')) {
      const vaultCandidate = candidatePath.replace('/brain/', '/vault/brain/');
      if (fs.existsSync(vaultCandidate)) candidatePath = vaultCandidate;
    }
    let file: string | null = null;
    for (const root of roots) {
      const relative = path.relative(root, candidatePath);
      if (relative.startsWith('..') || path.isAbsolute(relative)) continue;
      try {
        file = await resolveInside(root, relative);
        break;
      } catch {
        // Not under this root.
      }
    }
    if (!file) throw notFound('Attachment');
    let bytes: Buffer;
    try {
      bytes = await fsp.readFile(file);
    } catch {
      throw notFound('Attachment');
    }
    return { id: found.id, name: found.name, mediaType: found.mediaType, size: bytes.length, data: bytes.toString('base64') };
  }

  async open(id: Id): Promise<void> {
    const session = this.ctx.db.sessions.require(id);
    const conversationId = this.conversationOf(session);
    const row = this.rowOf(conversationId);
    try {
      await this.deps.bridge.open(conversationId, row?.projectId ?? '');
    } catch (err) {
      throw conflict(errorMessage(err), 'antigravity_failed');
    }
  }

  models(): Promise<ModelInfo[]> {
    return this.deps.bridge.models();
  }

  async commands(): Promise<SlashCommandInfo[]> {
    const env = await scanAntigravityEnvironment({
      homeDir: os.homedir(),
      agHomeDir: this.deps.paths.home,
      configDir: this.deps.configDir,
      workspaceId: null,
      cwd: null,
      running: this.running.running,
    });
    const seen = new Set(ANTIGRAVITY_BUILTIN_COMMANDS.map((cmd) => cmd.name));
    const skillCommands: SlashCommandInfo[] = [];
    for (const skill of env.skills) {
      if (seen.has(skill.name)) continue;
      seen.add(skill.name);
      skillCommands.push({ name: skill.name, description: skill.description, source: 'skill' });
    }
    return [...ANTIGRAVITY_BUILTIN_COMMANDS, ...skillCommands];
  }

  async environment(workspaceId?: Id): Promise<ClaudeEnvironment> {
    const workspace = workspaceId ? this.ctx.db.workspaces.get(workspaceId) : undefined;
    const latest = workspaceId
      ? this.ctx.db.sessions
          .filter((s) => s.engine === 'antigravity' && s.workspaceId === workspaceId && Boolean(s.model))
          .sort((a, b) => b.updatedAt - a.updatedAt)[0]
      : undefined;
    const activeModel = latest ? modelLabel(latest.model, latest.effort) : null;
    return scanAntigravityEnvironment({
      homeDir: os.homedir(),
      agHomeDir: this.deps.paths.home,
      configDir: this.deps.configDir,
      workspaceId: workspace?.id ?? null,
      cwd: workspace?.path ?? null,
      running: this.running.running,
      activeModel,
    });
  }

  async launch(): Promise<AntigravityInfo> {
    if (this.deps.bridge.launch) {
      await this.deps.bridge.launch();
      await new Promise<void>((resolve) => setTimeout(resolve, 900));
    }
    return this.rescan();
  }

  /** Re-read the index now, for the status route. */
  /** Read the quota windows now instead of at the next poll. */
  async refreshQuotas(): Promise<AntigravityInfo> {
    this.quotasAt = 0;
    this.running.at = 0;
    await this.refreshRunning();
    return this.info();
  }

  async rescan(): Promise<AntigravityInfo> {
    this.running.at = 0;
    if (this.enabled && !this.db) this.begin();
    await this.scan();
    return this.info();
  }
}

/** One answer as the app's card wants it: the picked options by index, or free text. */
export function toAnswer(options: string[], value: string | undefined): QuestionAnswer {
  if (value === undefined || value.trim() === '') return { optionIndices: [], writeIn: '', skip: true };
  const parts = value.split(',').map((part) => part.trim()).filter(Boolean);
  const indices = parts.map((part) => options.indexOf(part)).filter((index) => index >= 0);
  if (indices.length && indices.length === parts.length) return { optionIndices: indices, writeIn: '', skip: false };
  const whole = options.indexOf(value.trim());
  if (whole >= 0) return { optionIndices: [whole], writeIn: '', skip: false };
  return { optionIndices: [], writeIn: value.trim(), skip: false };
}

/** The last model pick the app recorded in a user step: "... from X to Gemini 4 Carbon (High)". */
export function lastModelPick(transcript: string): { base: string; effort: Effort | null } | null {
  const matches = transcript.match(/`Model Selection` from [^\n]*? to ([^\n.]+?)\. No need/g);
  const last = matches?.[matches.length - 1];
  if (!last) return null;
  const label = /to ([^\n.]+?)\. No need/.exec(last)?.[1]?.trim();
  if (!label) return null;
  const { base, effort } = splitModelLabel(label.replace(/\\"/g, ''));
  return { base, effort };
}
