/**
 * Pod protocol: the single source of truth shared by the daemon (apps/server)
 * and every client (apps/web, the desktop shell, future native apps).
 *
 * Rules:
 * - Pure types plus a few constants. No runtime dependencies.
 * - Every REST body and every WebSocket frame is declared here.
 * - Additive changes only once clients ship; never repurpose a field.
 */

/**
 * The name people read, for the web app and the daemon. Anything shown to a person uses this.
 * Files that cannot import it (index.html, the web manifest, sw.js, the plain Node scripts) hold
 * the same word as a literal, and `apps/server/test/product-name.test.ts` fails when one differs.
 */
export const PRODUCT_NAME = 'Agentwhistle';

export const PROTOCOL_VERSION = 1;
export const DEFAULT_PORT = 7717;
export const API_PREFIX = '/api';
export const WS_EVENTS_PATH = '/ws/events';
export const WS_TERMINAL_PATH = '/ws/terminal';

export type Id = string;
/** Milliseconds since the Unix epoch. */
export type EpochMs = number;

// ---------------------------------------------------------------------------
// Labels (the 7-color conversation tags)
// ---------------------------------------------------------------------------

export const LABEL_COLORS = [
  { id: 'red', label: 'Red', hex: '#EF4444' },
  { id: 'orange', label: 'Orange', hex: '#F97316' },
  { id: 'yellow', label: 'Yellow', hex: '#EAB308' },
  { id: 'green', label: 'Green', hex: '#22C55E' },
  { id: 'blue', label: 'Blue', hex: '#3B82F6' },
  { id: 'purple', label: 'Purple', hex: '#A855F7' },
  { id: 'pink', label: 'Pink', hex: '#EC4899' },
] as const;

export type LabelColorId = (typeof LABEL_COLORS)[number]['id'];

export function labelHex(id: LabelColorId | null | undefined): string | null {
  if (!id) return null;
  return LABEL_COLORS.find((c) => c.id === id)?.hex ?? null;
}

// ---------------------------------------------------------------------------
// Claude Code session options
// ---------------------------------------------------------------------------

export type Effort = 'low' | 'medium' | 'high' | 'xhigh' | 'max';
export const EFFORTS: readonly Effort[] = ['low', 'medium', 'high', 'xhigh', 'max'];

/** Mirrors the Claude Code permission modes exactly. */
export type PermissionMode =
  | 'default'
  | 'acceptEdits'
  | 'plan'
  | 'auto'
  | 'dontAsk'
  | 'bypassPermissions';

export const PERMISSION_MODES: readonly { id: PermissionMode; label: string; hint: string }[] = [
  { id: 'default', label: 'Ask', hint: 'Ask before edits and commands' },
  { id: 'acceptEdits', label: 'Accept edits', hint: 'Auto-approve file edits, ask for commands' },
  { id: 'plan', label: 'Plan', hint: 'Read-only planning, approve the plan before work starts' },
  { id: 'auto', label: 'Auto', hint: 'Claude decides what is safe to run' },
  { id: 'bypassPermissions', label: 'Bypass', hint: 'Skip every permission prompt' },
];

export interface ModelInfo {
  /** Value passed to the SDK, e.g. "claude-opus-5-6" or an alias like "opus". */
  id: string;
  displayName: string;
  description?: string;
  /** Efforts this model accepts. Empty means effort is not configurable. */
  efforts: Effort[];
  isDefault?: boolean;
}

export interface SlashCommandInfo {
  name: string;
  description: string;
  argumentHint?: string;
  source?: 'builtin' | 'user' | 'project' | 'plugin' | 'skill' | 'mcp';
}

// ---------------------------------------------------------------------------
// Core entities
// ---------------------------------------------------------------------------

export interface Project {
  id: Id;
  name: string;
  /** Absolute path of the repository root (or plain folder). */
  path: string;
  isGitRepo: boolean;
  defaultBranch: string | null;
  createdAt: EpochMs;
  lastActivityAt: EpochMs;
  /** Sidebar: collapsed project header. */
  collapsed: boolean;
  /** Sidebar: "See all" expanded for this project. */
  showAll: boolean;
  /** Per-project memory of the last manually chosen options. */
  defaultModel: string | null;
  defaultEffort: Effort | null;
  defaultPermissionMode: PermissionMode | null;
  /** Per-project memory of the last manually chosen Antigravity model and effort. */
  defaultAntigravityModel?: string | null;
  defaultAntigravityEffort?: Effort | null;
  /** True when every session in the project is created by automations. */
  isAutomation: boolean;
  /**
   * The built-in home of chats started without a project. There is at most
   * one, it is never offered as a folder, and the sidebar lists its sessions
   * flat at the bottom.
   */
  isChats: boolean;
  /** Shell command run once inside a fresh worktree (e.g. "npm install"). */
  setupScript: string | null;
  /**
   * Shell command run in the workspace after every finished turn, to tell at a
   * glance whether the agent left the project working (e.g. "npm test").
   * Null turns the check off.
   */
  checkCommand: string | null;
  /** Relative paths copied from the main checkout into a fresh worktree. */
  copyOnCreate: string[];
  /**
   * Prompts saved for this project, offered in the composer. Absent on records
   * written by an older daemon.
   */
  promptTemplates?: PromptTemplate[];
  /** Review the diff after every finished turn, without being asked. */
  reviewAfterTurn?: boolean;
}

/** A saved prompt, inserted into the composer from a list. */
export interface PromptTemplate {
  id: Id;
  name: string;
  text: string;
}

export type WorkspaceKind = 'main' | 'worktree';

export interface Workspace {
  id: Id;
  projectId: Id;
  /** Short human name, also the worktree folder name. "main" for the main checkout. */
  name: string;
  kind: WorkspaceKind;
  /** Absolute path of the working directory sessions and terminals run in. */
  path: string;
  branch: string | null;
  baseBranch: string | null;
  createdAt: EpochMs;
  archivedAt: EpochMs | null;
  /** Cached summary, refreshed by the git module. */
  git: WorkspaceGitSummary | null;
  setup: { state: 'none' | 'running' | 'done' | 'failed'; log?: string };
}

export interface WorkspaceGitSummary {
  branch: string | null;
  ahead: number;
  behind: number;
  changedFiles: number;
  insertions: number;
  deletions: number;
  hasUpstream: boolean;
  updatedAt: EpochMs;
}

/**
 * idle      finished and already seen
 * running   the agent is working
 * waiting   blocked on the user (permission, question or plan approval)
 * completed finished a turn the user has not opened yet (the unread cue)
 * error     the last turn failed
 */
export type SessionPhase = 'idle' | 'running' | 'waiting' | 'completed' | 'error';

/**
 * Which program runs a conversation. "claude" is Claude Code through the Agent
 * SDK. "antigravity" is a conversation of the Google Antigravity desktop app,
 * mirrored from its data folder and steered through the running app.
 */
export type SessionEngine = 'claude' | 'antigravity';

export type EngineFilter = 'all' | SessionEngine;

export const ENGINE_FILTERS: readonly { id: EngineFilter; label: string }[] = [
  { id: 'all', label: 'All' },
  { id: 'claude', label: 'Claude' },
  { id: 'antigravity', label: 'Antigravity' },
];

export interface SessionUsage {
  inputTokens: number;
  outputTokens: number;
  cacheReadTokens: number;
  cacheCreationTokens: number;
  /** Client-side estimate reported by Claude Code, not billing data. */
  costUsd: number;
  turns: number;
  /** Context window fill of the last turn, 0..1, when known. */
  contextFill: number | null;
}

export interface QueuedMessage {
  id: Id;
  text: string;
  attachments: Attachment[];
  createdAt: EpochMs;
}

export type SessionTodoStatus = 'pending' | 'in_progress' | 'completed';

/** One entry of the task list the agent keeps for itself (its TodoWrite tool). */
export interface SessionTodo {
  content: string;
  status: SessionTodoStatus;
  /** Present-tense form shown while the item is in progress, e.g. "Running tests". */
  activeForm: string | null;
}

/**
 * A second pair of eyes on the diff, from a throwaway Claude Code prompt with
 * no tools. The findings are plain review notes, so they go to the agent the
 * same way the ones written by hand do.
 */
export interface SessionReview {
  state: 'running' | 'done' | 'failed';
  createdAt: EpochMs;
  finishedAt: EpochMs | null;
  /** One line about the change as a whole. Empty when the model said nothing. */
  summary: string;
  notes: ReviewNote[];
  error: string | null;
}

/**
 * Result of the project's check command for a session, as of its last run.
 * `running` while the command is still going.
 */
export interface SessionCheck {
  command: string;
  state: 'running' | 'passed' | 'failed';
  exitCode: number | null;
  /** Tail of the combined output, clipped by the server. */
  output: string;
  startedAt: EpochMs;
  finishedAt: EpochMs | null;
}

export interface Session {
  id: Id;
  projectId: Id;
  workspaceId: Id;
  title: string;
  titleSource: 'auto' | 'user';
  /** Claude Code session id (transcript file name). Null until the first init. */
  claudeSessionId: string | null;
  /** Absent on records written before other engines existed: Claude Code. */
  engine?: SessionEngine;
  /** The Antigravity conversation (cascade) id, for sessions of that engine. */
  antigravityConversationId?: string | null;
  phase: SessionPhase;
  /** One short line describing what the agent is doing right now. */
  activity: string | null;
  /** Live subagents working under this session (the "+N" badge). */
  subagentCount: number;
  pendingRequestCount: number;
  label: LabelColorId | null;
  /** Last-write-wins timestamp for the label. Survives clearing (tombstone). */
  labelUpdatedAt: EpochMs;
  pinned: boolean;
  archived: boolean;
  model: string | null;
  effort: Effort | null;
  permissionMode: PermissionMode;
  origin: 'user' | 'automation' | 'imported';
  automationId: Id | null;
  createdAt: EpochMs;
  updatedAt: EpochMs;
  /** When the current/last turn finished. */
  completedAt: EpochMs | null;
  /** When the running turn began. Null between turns. Absent on records written by an older daemon. */
  turnStartedAt?: EpochMs | null;
  /**
   * When a run was last launched here: the session itself, or the start of a
   * turn. Unlike `updatedAt` it stands still while the agent works, so the
   * "Recent" orders do not reshuffle mid-run. Absent on older records.
   */
  lastStartedAt?: EpochMs;
  usage: SessionUsage;
  queue: QueuedMessage[];
  /** Short summary of the last assistant answer, shown on completed rows. */
  lastAnswerPreview: string | null;
  lastError: string | null;
  /** Number of transcript items stored for this session. */
  transcriptLength: number;
  /**
   * The agent's own task list, as last written by its TodoWrite tool. Empty
   * when it keeps none. Absent on records written by an older daemon.
   */
  todos?: SessionTodo[];
  /**
   * Last run of the project's check command for this session. Absent when the
   * project has none, or when nothing has run yet.
   */
  check?: SessionCheck | null;
  /** Last diff review asked for in this session. Absent when none was. */
  review?: SessionReview | null;
  /**
   * Set when the session is one run of a comparison: several sessions started
   * from the same prompt, each in its own worktree, to be judged side by side.
   */
  comparisonId?: Id | null;
}

// ---------------------------------------------------------------------------
// Transcript
// ---------------------------------------------------------------------------

export interface Attachment {
  id: Id;
  kind: 'image' | 'file';
  name: string;
  mediaType: string;
  /** Base64 payload. Present on upload, omitted when the transcript is replayed. */
  data?: string;
  /** Absolute path on the host when the attachment was stored on disk. */
  path?: string;
  size: number;
}

/**
 * The bytes of an attachment the server already stored. Transcripts carry the
 * metadata only, so a client asks for this when it wants to show the picture.
 */
export interface AttachmentContent {
  id: Id;
  name: string;
  mediaType: string;
  size: number;
  /** Base64 payload. */
  data: string;
}

interface ItemBase {
  /** Stable id, unique inside the session. */
  id: Id;
  /** Monotonic sequence number inside the session, starts at 1. */
  seq: number;
  ts: EpochMs;
  /** Set for items produced inside a subagent. */
  parentToolUseId?: string | null;
}

export interface UserItem extends ItemBase {
  kind: 'user';
  text: string;
  attachments: Attachment[];
}

export interface AssistantItem extends ItemBase {
  kind: 'assistant';
  text: string;
  /** True while tokens are still arriving. */
  streaming: boolean;
}

export interface ThinkingItem extends ItemBase {
  kind: 'thinking';
  text: string;
  streaming: boolean;
}

export type ToolStatus = 'running' | 'done' | 'error' | 'denied';

export interface ToolItem extends ItemBase {
  kind: 'tool';
  /** Claude tool_use id. */
  toolUseId: string;
  name: string;
  /** One-line human summary, e.g. "Edit src/app.ts" or "Run npm test". */
  summary: string;
  input: unknown;
  status: ToolStatus;
  /** Text result, truncated by the server to keep frames small. */
  result: string | null;
  resultTruncated: boolean;
  elapsedMs: number | null;
  /** For Edit/Write/MultiEdit: a unified diff the UI can render inline. */
  diff: string | null;
}

export interface NoticeItem extends ItemBase {
  kind: 'notice';
  level: 'info' | 'warn' | 'error';
  /** init, compact, interrupted, model, permission_mode, rate_limit, retry, error, hook, task */
  code: string;
  text: string;
}

export interface ResultItem extends ItemBase {
  kind: 'result';
  ok: boolean;
  durationMs: number;
  costUsd: number;
  numTurns: number;
  errors: string[];
}

export type TranscriptItem =
  | UserItem
  | AssistantItem
  | ThinkingItem
  | ToolItem
  | NoticeItem
  | ResultItem;

// ---------------------------------------------------------------------------
// Requests that block a session on the user
// ---------------------------------------------------------------------------

export interface PermissionSuggestion {
  id: Id;
  /** Human text, e.g. "Always allow npm test in this project". */
  label: string;
}

export interface PermissionRequest {
  kind: 'permission';
  id: Id;
  sessionId: Id;
  createdAt: EpochMs;
  toolName: string;
  summary: string;
  input: unknown;
  /** Unified diff preview for file edits, when available. */
  diff: string | null;
  reason: string | null;
  suggestions: PermissionSuggestion[];
  /** Set when a subagent asked. */
  agentLabel: string | null;
}

export interface QuestionOption {
  label: string;
  description: string;
}

export interface Question {
  question: string;
  header: string;
  options: QuestionOption[];
  multiSelect: boolean;
}

export interface QuestionRequest {
  kind: 'question';
  id: Id;
  sessionId: Id;
  createdAt: EpochMs;
  questions: Question[];
}

export interface PlanRequest {
  kind: 'plan';
  id: Id;
  sessionId: Id;
  createdAt: EpochMs;
  /** Markdown plan the agent wants approved. */
  plan: string;
}

export type PendingRequest = PermissionRequest | QuestionRequest | PlanRequest;

export type RequestResponse =
  | {
      kind: 'permission';
      decision: 'allow' | 'deny';
      /** Ids of suggestions to persist ("always allow ..."). */
      acceptSuggestionIds?: Id[];
      /** Feedback sent to the agent with a denial. */
      message?: string;
    }
  | {
      kind: 'question';
      /** Keyed by the question text. Multi-select answers are comma-joined labels. */
      answers: Record<string, string>;
      skipped?: boolean;
    }
  | {
      kind: 'plan';
      decision: 'approve' | 'reject';
      /** Mode to continue in after approval. */
      permissionMode?: PermissionMode;
      feedback?: string;
    };

// ---------------------------------------------------------------------------
// Git and review
// ---------------------------------------------------------------------------

export type FileChangeStatus =
  | 'modified'
  | 'added'
  | 'deleted'
  | 'renamed'
  | 'untracked'
  | 'conflicted';

export interface FileChange {
  path: string;
  oldPath: string | null;
  status: FileChangeStatus;
  staged: boolean;
  insertions: number;
  deletions: number;
  binary: boolean;
}

/**
 * CI state of a pull request, as the GitHub CLI reports its check rollup.
 * "none" means the pull request has no checks at all.
 */
export interface PullRequestChecks {
  state: 'passing' | 'failing' | 'pending' | 'none';
  total: number;
  passed: number;
  failed: number;
  pending: number;
}

export interface GitStatus {
  workspaceId: Id;
  branch: string | null;
  baseBranch: string | null;
  upstream: string | null;
  ahead: number;
  behind: number;
  /** Working tree and index changes. */
  changes: FileChange[];
  /** Files changed on the branch relative to the base branch (committed work). */
  branchChanges: FileChange[];
  lastCommit: { hash: string; subject: string; author: string; ts: EpochMs } | null;
  pullRequest: {
    number: number;
    url: string;
    state: string;
    title: string;
    /** Null on a daemon that could not read the checks, or before it tried. */
    checks: PullRequestChecks | null;
  } | null;
  /** Commits on this branch that the base branch does not have. 0 on the base branch itself. */
  baseAhead: number;
  /** Commits on the base branch that this branch does not have yet. */
  baseBehind: number;
}

/** How a finished branch goes into its base branch. */
export type MergeStrategy = 'ff' | 'merge' | 'squash';

export interface MergeIntoBaseBody {
  /** Default "merge": a merge commit. "ff" refuses anything but a fast-forward, "squash" makes one commit. */
  strategy?: MergeStrategy;
  /** Commit message for a merge or squash commit. Generated when omitted. */
  message?: string;
}

export type DiffScope = 'working' | 'staged' | 'branch';

export interface DiffLine {
  kind: 'context' | 'add' | 'del';
  oldNo: number | null;
  newNo: number | null;
  text: string;
}

export interface DiffHunk {
  header: string;
  lines: DiffLine[];
}

export interface FileDiff {
  path: string;
  oldPath: string | null;
  status: FileChangeStatus;
  binary: boolean;
  tooLarge: boolean;
  insertions: number;
  deletions: number;
  hunks: DiffHunk[];
}

/** A note pinned to a changed line, sent back to the agent as feedback. */
export interface ReviewNote {
  path: string;
  line: number;
  side: 'old' | 'new';
  lineText: string;
  note: string;
}

export interface CommitInfo {
  hash: string;
  subject: string;
  author: string;
  ts: EpochMs;
}

// ---------------------------------------------------------------------------
// What Claude Code loads in a workspace (the Setup panel)
// ---------------------------------------------------------------------------

export interface McpServerInfo {
  name: string;
  /** "connected", "failed", "pending", or whatever the CLI reports. */
  status: string;
  /** Where the definition came from: "sdk", "plugin", or a config scope. */
  source: string | null;
}

export interface PluginInfo {
  name: string;
  version: string | null;
}

export interface SkillInfo {
  name: string;
  description: string;
  source: 'user' | 'project' | 'plugin' | 'unknown';
}

export interface AgentInfo {
  name: string;
  description: string;
  source: 'user' | 'project' | 'plugin' | 'unknown';
}

/** One hook entry as the settings files declare it. */
export interface HookInfo {
  /** PreToolUse, PostToolUse, Stop, SessionStart, and the rest. */
  event: string;
  /** Tool pattern the hook waits for, when it has one. */
  matcher: string | null;
  /** First command of the entry, clipped. */
  command: string;
  source: 'user' | 'project' | 'local' | 'unknown';
}

/**
 * Everything Claude Code brings into one workspace: the tools, MCP servers,
 * skills, subagents, plugins, hooks and memory files it loaded. Read from a
 * running session when there is one, otherwise from the config files on disk.
 */
export interface ClaudeEnvironment {
  workspaceId: Id | null;
  cwd: string;
  /** "live" when a session process reported it, "disk" when it was read from the config files. */
  source: 'live' | 'disk';
  claudeVersion: string | null;
  model: string | null;
  outputStyle: string | null;
  /** Built-in and MCP tool names, as the CLI listed them. Empty on a disk read. */
  tools: string[];
  mcpServers: McpServerInfo[];
  skills: SkillInfo[];
  agents: AgentInfo[];
  plugins: PluginInfo[];
  hooks: HookInfo[];
  /** CLAUDE.md files in effect, as absolute paths. */
  memoryFiles: string[];
  commands: SlashCommandInfo[];
  updatedAt: EpochMs;
}

// ---------------------------------------------------------------------------
// Checkpoints (undo for the files of a turn)
// ---------------------------------------------------------------------------

/**
 * A copy of the working tree's changed files, taken before a turn starts, so
 * the files can be put back the way they were. Only the files that differed
 * from the last commit are kept, which is what a turn can touch; the git
 * history itself is never rewritten.
 */
export interface Checkpoint {
  id: Id;
  sessionId: Id;
  workspaceId: Id;
  createdAt: EpochMs;
  /** "Before turn 3", or what the user called it. */
  label: string;
  /** Commit the workspace was on. A restore says so when it has moved on since. */
  head: string | null;
  /** Files stored, including the ones that were deleted at the time. */
  fileCount: number;
  bytes: number;
  /** Files left out because they were too large, with their paths. */
  skipped: string[];
  /** When this checkpoint was last put back. */
  restoredAt: EpochMs | null;
}

export interface CreateCheckpointBody {
  label?: string;
}

export interface RestoreCheckpointResult {
  checkpoint: Checkpoint;
  /** Files written back. */
  restored: number;
  /** Files created after the checkpoint and removed again. */
  removed: number;
  /** Files reverted to the last commit because they were not in the checkpoint. */
  reverted: number;
  /** True when the workspace is on another commit than it was: the files are back, the history is not. */
  headMoved: boolean;
}

// ---------------------------------------------------------------------------
// Files, terminals, previews
// ---------------------------------------------------------------------------

export interface FileEntry {
  name: string;
  /** Path relative to the workspace root, POSIX separators. */
  path: string;
  type: 'file' | 'dir' | 'symlink';
  size: number;
  ignored: boolean;
}

export interface FileContent {
  path: string;
  /** utf8 text, or base64 for images. Null when binary or too large. */
  content: string | null;
  encoding: 'utf8' | 'base64' | null;
  mediaType: string;
  size: number;
  truncated: boolean;
  mtime: EpochMs;
}

export interface TerminalInfo {
  id: Id;
  workspaceId: Id;
  title: string;
  /** "shell" for a login shell, "claude" for the raw Claude Code CLI. */
  kind: 'shell' | 'claude';
  /** Session whose conversation the raw CLI resumed, if any. */
  sessionId: Id | null;
  cols: number;
  rows: number;
  createdAt: EpochMs;
  exited: boolean;
  exitCode: number | null;
}

export interface ListeningPort {
  port: number;
  process: string;
  pid: number;
  /** Address the server is bound to, e.g. "127.0.0.1" or "*". */
  address: string;
  /** Best guess of the workspace that owns the process. */
  workspaceId: Id | null;
}

// ---------------------------------------------------------------------------
// Automations (scheduled prompts)
// ---------------------------------------------------------------------------

export type AutomationSchedule =
  | { type: 'interval'; everyMinutes: number }
  | { type: 'daily'; hour: number; minute: number; weekdays: number[] }
  | { type: 'manual' };

export interface Automation {
  id: Id;
  projectId: Id;
  name: string;
  prompt: string;
  schedule: AutomationSchedule;
  enabled: boolean;
  /** Run each time in a fresh worktree instead of the main checkout. */
  useWorktree: boolean;
  model: string | null;
  effort: Effort | null;
  permissionMode: PermissionMode;
  createdAt: EpochMs;
  lastRunAt: EpochMs | null;
  nextRunAt: EpochMs | null;
  lastSessionId: Id | null;
  runCount: number;
}

// ---------------------------------------------------------------------------
// Host, settings, pairing
// ---------------------------------------------------------------------------

export interface HostInfo {
  name: string;
  platform: string;
  podVersion: string;
  protocolVersion: number;
  claude: {
    found: boolean;
    path: string | null;
    version: string | null;
    /**
     * Whether the CLI has credentials to run with. An installed but signed-out
     * `claude` passes `--version` and then fails every session, so "found" on
     * its own is not a prerequisite anyone can act on. `null` means the check
     * could not tell either way.
     */
    signedIn: boolean | null;
  };
  /** Absent on a daemon without the Antigravity module. */
  antigravity?: AntigravityInfo;
  remote: RemoteAccessInfo;
}

/** One Antigravity desktop client profile discovered on this machine. */
export interface AntigravityClientInfo {
  id: string;
  label: string;
  running: boolean;
  account: string | null;
}

/** One model quota window reported by the Antigravity language server. */
export interface AntigravityQuotaBucket {
  id: string;
  /** The model pool and its window: "Gemini 5h", "Gemini Week". */
  label: string;
  /** 0..100 */
  usedPercent: number;
  /** 0..100 */
  remainingPercent: number;
  resetsAt: EpochMs | null;
}

/** What Pod knows about the Google Antigravity desktop app on this machine. */
export interface AntigravityInfo {
  /** The app's data folder exists, so there are conversations to mirror. */
  found: boolean;
  /** The app is running and its window can be driven. Sending needs this. */
  running: boolean;
  /** Conversations currently mirrored as sessions. */
  mirrored: number;
  /** Why the last attempt to reach the app failed, for the setup screen. */
  problem: string | null;
  /** Discovered client profiles (multi-account user-data dirs), when known. */
  clients?: AntigravityClientInfo[];
  /** Active quota windows reported by the app's language server, when reachable. */
  quotas?: AntigravityQuotaBucket[];
}

export interface RemoteAccessInfo {
  enabled: boolean;
  port: number;
  /** URLs that reach this daemon, best first. Never contains the token. */
  urls: { kind: 'local' | 'tailscale' | 'lan'; url: string }[];
  tailscale: { detected: boolean; ip: string | null; dnsName: string | null };
}

/** How the sessions inside a project are ordered. */
export type SessionSort = 'recent' | 'created' | 'name' | 'status';

export const SESSION_SORTS: readonly { id: SessionSort; label: string }[] = [
  { id: 'recent', label: 'Recent activity' },
  { id: 'created', label: 'Newest first' },
  { id: 'name', label: 'Name' },
  { id: 'status', label: 'Status' },
];

/** How the project groups are ordered. */
export type ProjectSort = 'name' | 'recent' | 'active';

export const PROJECT_SORTS: readonly { id: ProjectSort; label: string }[] = [
  { id: 'name', label: 'Name' },
  { id: 'recent', label: 'Recent activity' },
  { id: 'active', label: 'Active first' },
];

/** "system" follows the appearance of the device the page is open on. */
export type ThemeSetting = 'dark' | 'light' | 'system';

export interface Settings {
  theme: ThemeSetting;
  /** Listen on the Tailscale address as well as loopback. */
  remoteAccess: boolean;
  /** Also listen on the LAN address. Off by default. */
  lanAccess: boolean;
  /** Max sessions shown per project before "See all". */
  sidebarSessionsPerProject: number;
  /** Order of the sessions inside a project, in the sidebar and the phone lists. */
  sidebarSessionSort: SessionSort;
  /** Order of the project groups themselves. */
  sidebarProjectSort: ProjectSort;
  sidebarCompact: boolean;
  sidebarGroupAutomations: boolean;
  automationsExpanded: boolean;
  listCheckboxes: boolean;
  defaultModel: string | null;
  defaultEffort: Effort | null;
  defaultPermissionMode: PermissionMode;
  /** Create a fresh worktree for every new session by default. */
  worktreeByDefault: boolean;
  worktreeRoot: string;
  branchPrefix: string;
  /** POSTed with a small JSON body when a session needs the user. Empty disables. */
  notifyWebhookUrl: string;
  notifyOn: { waiting: boolean; completed: boolean; error: boolean };
  /** Browser/desktop notifications. */
  desktopNotifications: boolean;
  /** Show the conversations of the Antigravity desktop app as sessions. */
  antigravityMirror: boolean;
}

export const DEFAULT_SETTINGS: Settings = {
  theme: 'dark',
  remoteAccess: false,
  lanAccess: false,
  sidebarSessionsPerProject: 2,
  sidebarSessionSort: 'recent',
  sidebarProjectSort: 'name',
  sidebarCompact: true,
  sidebarGroupAutomations: true,
  automationsExpanded: false,
  listCheckboxes: true,
  defaultModel: null,
  defaultEffort: null,
  defaultPermissionMode: 'default',
  worktreeByDefault: false,
  worktreeRoot: '~/.agent-pod/worktrees',
  branchPrefix: 'pod/',
  notifyWebhookUrl: '',
  notifyOn: { waiting: true, completed: true, error: true },
  desktopNotifications: true,
  antigravityMirror: true,
};

export interface PairingInfo {
  /** Links that open the web app already paired. The token rides in the URL fragment. */
  links: { kind: 'local' | 'tailscale' | 'lan'; url: string }[];
  /** PNG data URL of a QR code for the best remote link, or null when remote access is off. */
  qrDataUrl: string | null;
  tokenPreview: string;
  rotatedAt: EpochMs;
}

// ---------------------------------------------------------------------------
// Usage and analytics
// ---------------------------------------------------------------------------

/** One subscription usage window, as Claude Code reports it. */
export interface RateLimitWindow {
  /** 0..1. */
  utilization: number;
  resetsAt: EpochMs | null;
}

export interface RateLimitInfo {
  status: 'allowed' | 'allowed_warning' | 'rejected';
  /** 0..1 when Claude Code reports it. The fullest window when it reports several. */
  utilization: number | null;
  resetsAt: EpochMs | null;
  /** Which window the status belongs to: "five_hour", "seven_day", and others Claude Code may add. */
  limitType: string | null;
  /** The five-hour session window, when Claude Code reports per-window usage. */
  fiveHour: RateLimitWindow | null;
  /** The seven-day window, when Claude Code reports per-window usage. */
  sevenDay: RateLimitWindow | null;
  updatedAt: EpochMs;
}

export interface AccountInfo {
  email: string | null;
  organization: string | null;
  subscriptionType: string | null;
  /** "subscription" when using the Claude login, "api_key" when a key is in the environment. */
  authSource: string | null;
  rateLimit: RateLimitInfo | null;
}

export interface AnalyticsDay {
  /** Local date, YYYY-MM-DD. */
  date: string;
  sessions: number;
  turns: number;
  userMessages: number;
  inputTokens: number;
  outputTokens: number;
  cacheReadTokens: number;
  costUsd: number;
}

export interface Analytics {
  rangeDays: number;
  days: AnalyticsDay[];
  byProject: { projectId: Id; name: string; sessions: number; turns: number; costUsd: number; tokens: number }[];
  byModel: { model: string; turns: number; costUsd: number; tokens: number }[];
  byHour: number[];
  totals: { sessions: number; turns: number; costUsd: number; tokens: number; activeDays: number };
  topSessions: { sessionId: Id; title: string; projectName: string; turns: number; costUsd: number }[];
}

// ---------------------------------------------------------------------------
// Search across conversations
// ---------------------------------------------------------------------------

/** One passage of a conversation that matched a search. */
export interface SearchHit {
  sessionId: Id;
  projectId: Id;
  sessionTitle: string;
  /** Transcript item the passage belongs to, for jumping to it. */
  itemId: Id;
  seq: number;
  ts: EpochMs;
  /** Who wrote the passage. */
  role: 'user' | 'assistant';
  /** The text around the first match, cut to a line or so. */
  snippet: string;
  /** Where the query starts inside `snippet`, or -1 when the match was cut away. */
  matchAt: number;
  matchLength: number;
}

export interface SearchResponse {
  query: string;
  hits: SearchHit[];
  /** True when more passages matched than were returned. */
  truncated: boolean;
}

// ---------------------------------------------------------------------------
// Web Push (notifications on a paired phone)
// ---------------------------------------------------------------------------

/** What `pushManager.subscribe` returns, as the daemon stores it. */
export interface PushSubscriptionBody {
  endpoint: string;
  keys: { p256dh: string; auth: string };
  /** A name for the device, shown in the settings. */
  label?: string;
}

export interface PushDevice {
  id: Id;
  label: string;
  /** Host of the push service the browser handed out, e.g. "web.push.apple.com". */
  service: string;
  createdAt: EpochMs;
  lastSentAt: EpochMs | null;
}

export interface PushInfo {
  /** Base64url VAPID public key the browser needs to subscribe. */
  publicKey: string;
  devices: PushDevice[];
}

/** A Claude Code conversation found on disk that Pod does not manage yet. */
export interface ImportableSession {
  claudeSessionId: string;
  cwd: string | null;
  summary: string;
  firstPrompt: string | null;
  gitBranch: string | null;
  lastModified: EpochMs;
}

// ---------------------------------------------------------------------------
// Snapshot: everything a client needs to paint the first frame
// ---------------------------------------------------------------------------

export interface Snapshot {
  host: HostInfo;
  settings: Settings;
  projects: Project[];
  workspaces: Workspace[];
  sessions: Session[];
  requests: PendingRequest[];
  automations: Automation[];
  terminals: TerminalInfo[];
  account: AccountInfo | null;
  /** Server event sequence at the time of the snapshot. */
  eventSeq: number;
}

// ---------------------------------------------------------------------------
// REST bodies
// ---------------------------------------------------------------------------

export interface ApiError {
  error: { code: string; message: string };
}

export interface PingResponse {
  ok: true;
  name: 'agent-pod';
  podVersion: string;
  protocolVersion: number;
  /** False only when the caller already presented a valid token. */
  requiresAuth: boolean;
  hostName: string;
}

export interface CreateProjectBody {
  path: string;
  name?: string;
}

export type UpdateProjectBody = Partial<
  Pick<
    Project,
    | 'name'
    | 'collapsed'
    | 'showAll'
    | 'defaultModel'
    | 'defaultEffort'
    | 'defaultPermissionMode'
    | 'defaultAntigravityModel'
    | 'defaultAntigravityEffort'
    | 'setupScript'
    | 'checkCommand'
    | 'copyOnCreate'
    | 'promptTemplates'
    | 'reviewAfterTurn'
  >
>;

export interface CreateWorkspaceBody {
  /** Folder and branch suffix. Generated when omitted. */
  name?: string;
  baseBranch?: string;
  /** Check out an existing branch instead of creating a new one. */
  existingBranch?: string;
}

export interface RemoveWorkspaceBody {
  deleteBranch?: boolean;
  force?: boolean;
}

export interface CreateSessionBody {
  /** Omit to start a chat outside any project, in the built-in chats project. */
  projectId?: Id;
  /** Existing workspace to run in. Omit with `newWorktree` to create one. */
  workspaceId?: Id;
  newWorktree?: CreateWorkspaceBody | true;
  prompt?: string;
  attachments?: Attachment[];
  title?: string;
  model?: string | null;
  effort?: Effort | null;
  permissionMode?: PermissionMode;
  /** Adopt an existing Claude Code conversation from disk. */
  resumeClaudeSessionId?: string;
  /** Which program runs the session. Default "claude". */
  engine?: SessionEngine;
}

export type UpdateSessionBody = Partial<
  Pick<Session, 'title' | 'pinned' | 'archived' | 'model' | 'effort' | 'permissionMode'>
> & {
  /** null clears the label. Requires `labelUpdatedAt` for last-write-wins. */
  label?: LabelColorId | null;
  labelUpdatedAt?: EpochMs;
};

/** One run of a comparison: the same prompt on another model or effort. */
export interface ComparisonVariant {
  model?: string | null;
  effort?: Effort | null;
  permissionMode?: PermissionMode;
  /** Shown as the run's title. Generated from the model when omitted. */
  title?: string;
}

export interface CreateComparisonBody {
  projectId: Id;
  prompt: string;
  /** Two to four runs. Each gets a fresh worktree on its own branch. */
  variants: ComparisonVariant[];
  baseBranch?: string;
}

export interface ComparisonResult {
  comparisonId: Id;
  sessions: Session[];
}

export interface HandoffSessionBody {
  /** The other agent to continue the conversation in. */
  targetEngine: SessionEngine;
  /** Optional extra steering instruction appended to the context handoff. */
  note?: string;
}

export interface SendMessageBody {
  text: string;
  attachments?: Attachment[];
  /**
   * queue: wait for the current turn to end (default while the agent works).
   * now:   stop the running turn and start on this message at once. Claude Code
   *        keeps the conversation, the cut-short turn just has no result line.
   */
  delivery?: 'queue' | 'now';
  /** Review notes are rendered into the message text by the server. */
  reviewNotes?: ReviewNote[];
}

export interface TranscriptPage {
  sessionId: Id;
  items: TranscriptItem[];
  /** Highest seq stored on the server. */
  lastSeq: number;
  hasMoreBefore: boolean;
}

export interface CommitBody {
  message: string;
  /** Stage everything before committing. */
  all?: boolean;
  push?: boolean;
}

export interface PathsBody {
  paths: string[];
}

export interface CreatePullRequestBody {
  title: string;
  body: string;
  draft?: boolean;
  base?: string;
}

export interface CreateTerminalBody {
  cols: number;
  rows: number;
  kind?: 'shell' | 'claude';
  /** With kind "claude": resume this Pod session in the raw CLI. */
  sessionId?: Id;
}

export interface WriteFileBody {
  path: string;
  content: string;
  /** Reject the write when the file changed after this mtime. */
  expectedMtime?: EpochMs;
}

export type CreateAutomationBody = Pick<
  Automation,
  'projectId' | 'name' | 'prompt' | 'schedule' | 'useWorktree' | 'model' | 'effort' | 'permissionMode'
> & { enabled?: boolean };

export type UpdateAutomationBody = Partial<Omit<CreateAutomationBody, 'projectId'>> & {
  enabled?: boolean;
};

/**
 * Route table. Every route requires `Authorization: Bearer <token>` except
 * GET /api/ping. Errors use `ApiError` with a 4xx/5xx status.
 *
 * System
 *   GET    /api/ping                                   -> PingResponse (no auth)
 *   GET    /api/state                                  -> Snapshot
 *   GET    /api/settings                               -> Settings
 *   PATCH  /api/settings            Partial<Settings>  -> Settings
 *   GET    /api/pairing                                -> PairingInfo
 *   POST   /api/pairing/rotate                         -> PairingInfo
 *   GET    /api/ports                                  -> ListeningPort[]
 *   GET    /api/fs/dirs?path=                          -> { path, parent, dirs: {name,path,isGitRepo}[] }
 *
 * Projects and workspaces
 *   POST   /api/projects            CreateProjectBody  -> Project
 *   PATCH  /api/projects/:id        UpdateProjectBody  -> Project
 *   DELETE /api/projects/:id                           -> { ok: true }   (forgets it, never deletes files)
 *   GET    /api/projects/:id/branches                  -> { current, branches: string[] }
 *   POST   /api/projects/:id/workspaces  CreateWorkspaceBody -> Workspace
 *   DELETE /api/workspaces/:id      RemoveWorkspaceBody -> { ok: true }
 *
 * Sessions (Claude Code)
 *   POST   /api/sessions            CreateSessionBody  -> Session
 *   PATCH  /api/sessions/:id        UpdateSessionBody  -> Session
 *   DELETE /api/sessions/:id                           -> { ok: true }
 *   GET    /api/sessions/:id/transcript?before=&limit= -> TranscriptPage
 *   POST   /api/sessions/:id/messages  SendMessageBody -> { ok: true, queued: boolean }
 *   POST   /api/sessions/:id/interrupt                 -> { ok: true }
 *   POST   /api/sessions/:id/read                      -> Session
 *   POST   /api/sessions/:id/retry                     -> { ok: true }
 *   POST   /api/sessions/:id/check                     -> Session   (run the project's check command now)
 *   POST   /api/sessions/:id/review                    -> Session   (ask Claude Code to look over the diff)
 *   GET    /api/sessions/:id/checkpoints               -> Checkpoint[]
 *   POST   /api/sessions/:id/checkpoints  CreateCheckpointBody -> Checkpoint
 *   POST   /api/checkpoints/:id/restore                -> RestoreCheckpointResult
 *   DELETE /api/checkpoints/:id                        -> { ok: true }
 *   POST   /api/sessions/read-all                      -> { ok: true }
 *   POST   /api/comparisons        CreateComparisonBody -> ComparisonResult
 *   DELETE /api/sessions/:id/queue/:messageId          -> Session
 *   POST   /api/sessions/:id/queue/:messageId/send-now -> Session
 *   POST   /api/sessions/:id/requests/:requestId  RequestResponse -> { ok: true }
 *   GET    /api/sessions/:id/attachments/:attachmentId -> AttachmentContent
 *   GET    /api/sessions/:id/export                    -> text/markdown (the conversation as a document)
 *   POST   /api/sessions/:id/handoff  HandoffSessionBody -> Session
 *   GET    /api/search?q=&limit=                       -> SearchResponse
 *   GET    /api/claude/models                          -> ModelInfo[]
 *   GET    /api/claude/commands?workspaceId=           -> SlashCommandInfo[]
 *   GET    /api/claude/account                         -> AccountInfo
 *   POST   /api/claude/limits/refresh                  -> AccountInfo   (read the plan limits now)
 *   GET    /api/claude/environment?workspaceId=        -> ClaudeEnvironment
 *   GET    /api/claude/importable?projectId=           -> ImportableSession[]
 *
 * Antigravity (the desktop app, mirrored and steered; sessions share the routes above)
 *   GET    /api/antigravity/status                     -> AntigravityInfo
 *   GET    /api/antigravity/models                     -> ModelInfo[]
 *   GET    /api/antigravity/commands                   -> SlashCommandInfo[]
 *   GET    /api/antigravity/environment?workspaceId=   -> ClaudeEnvironment
 *   POST   /api/antigravity/limits/refresh             -> AntigravityInfo   (read the quota windows now)
 *   POST   /api/antigravity/launch                     -> AntigravityInfo
 *   POST   /api/antigravity/sessions/:id/open          -> { ok: true }   (show the conversation in the app)
 *   POST   /api/antigravity/rescan                     -> AntigravityInfo
 *
 * Git
 *   GET    /api/workspaces/:id/git/status              -> GitStatus
 *   GET    /api/workspaces/:id/git/diff?scope=&path=   -> FileDiff[]
 *   GET    /api/workspaces/:id/git/log?limit=          -> CommitInfo[]
 *   POST   /api/workspaces/:id/git/stage    PathsBody  -> GitStatus
 *   POST   /api/workspaces/:id/git/unstage  PathsBody  -> GitStatus
 *   POST   /api/workspaces/:id/git/discard  PathsBody  -> GitStatus
 *   POST   /api/workspaces/:id/git/commit   CommitBody -> GitStatus
 *   POST   /api/workspaces/:id/git/push                -> GitStatus
 *   POST   /api/workspaces/:id/git/pull                -> GitStatus
 *   POST   /api/workspaces/:id/git/pr  CreatePullRequestBody -> GitStatus
 *   POST   /api/workspaces/:id/git/suggest-commit      -> { message: string }
 *   POST   /api/workspaces/:id/git/rebase              -> GitStatus   (onto the base branch)
 *   POST   /api/workspaces/:id/git/merge-into-base  MergeIntoBaseBody -> GitStatus
 *
 * Push notifications
 *   GET    /api/push                                   -> PushInfo
 *   POST   /api/push/subscriptions  PushSubscriptionBody -> PushDevice
 *   DELETE /api/push/subscriptions  { endpoint }       -> { ok: true }
 *   POST   /api/push/test                              -> { ok: true }   (a notification to every device)
 *
 * Files
 *   GET    /api/workspaces/:id/files?dir=              -> FileEntry[]
 *   GET    /api/workspaces/:id/files/search?q=&limit=  -> FileEntry[]
 *   GET    /api/workspaces/:id/file?path=              -> FileContent
 *   PUT    /api/workspaces/:id/file     WriteFileBody  -> FileContent
 *
 * Terminals
 *   GET    /api/terminals                              -> TerminalInfo[]
 *   POST   /api/workspaces/:id/terminals  CreateTerminalBody -> TerminalInfo
 *   DELETE /api/terminals/:id                          -> { ok: true }
 *
 * Automations and analytics
 *   GET    /api/automations                            -> Automation[]
 *   POST   /api/automations         CreateAutomationBody -> Automation
 *   PATCH  /api/automations/:id     UpdateAutomationBody -> Automation
 *   DELETE /api/automations/:id                        -> { ok: true }
 *   POST   /api/automations/:id/run                    -> Session
 *   GET    /api/analytics?days=                        -> Analytics
 */
export const ROUTES_DOC = 'See the route table in @pod/protocol.';

// ---------------------------------------------------------------------------
// WebSocket: /ws/events
// ---------------------------------------------------------------------------

/**
 * Handshake: the first client frame must be `auth`. The server answers with
 * `hello` (carrying a full Snapshot) or closes with code 4401.
 * Transcript frames are sent only for subscribed sessions.
 */
export type ClientEvent =
  | { type: 'auth'; token: string; protocolVersion: number }
  | { type: 'subscribe'; sessionId: Id }
  | { type: 'unsubscribe'; sessionId: Id }
  | { type: 'ping' };

export type ServerEvent =
  | { type: 'hello'; snapshot: Snapshot }
  | { type: 'pong' }
  | { type: 'project.upsert'; project: Project }
  | { type: 'project.remove'; id: Id }
  | { type: 'workspace.upsert'; workspace: Workspace }
  | { type: 'workspace.remove'; id: Id }
  | { type: 'session.upsert'; session: Session }
  | { type: 'session.remove'; id: Id }
  | { type: 'transcript.append'; sessionId: Id; items: TranscriptItem[] }
  /** Replace fields of an existing item (tool finished, streaming ended). */
  | { type: 'transcript.patch'; sessionId: Id; id: Id; patch: Partial<TranscriptItem> }
  /** Append streamed text to an assistant or thinking item. */
  /**
   * Streamed text for an assistant or thinking item. `offset` is the length of
   * the item's text before this piece, so a client can drop what it already has
   * (for example from a transcript page fetched while the reply was streaming).
   */
  | { type: 'transcript.delta'; sessionId: Id; id: Id; text: string; offset?: number }
  | { type: 'request.open'; request: PendingRequest }
  | { type: 'request.close'; sessionId: Id; id: Id }
  | { type: 'automation.upsert'; automation: Automation }
  | { type: 'automation.remove'; id: Id }
  | { type: 'terminal.upsert'; terminal: TerminalInfo }
  | { type: 'terminal.remove'; id: Id }
  | { type: 'git.changed'; workspaceId: Id }
  | { type: 'settings'; settings: Settings }
  | { type: 'host'; host: HostInfo }
  | { type: 'account'; account: AccountInfo | null }
  | { type: 'toast'; level: 'info' | 'success' | 'warn' | 'error'; text: string };

/** Every broadcast frame is wrapped with a sequence number for gap detection. */
export interface ServerFrame {
  seq: number;
  event: ServerEvent;
}

// ---------------------------------------------------------------------------
// WebSocket: /ws/terminal/:id
// ---------------------------------------------------------------------------

/** First frame must be `auth`. Output frames carry raw terminal bytes as utf8. */
export type TerminalClientFrame =
  | { type: 'auth'; token: string }
  | { type: 'input'; data: string }
  | { type: 'resize'; cols: number; rows: number };

export type TerminalServerFrame =
  | { type: 'ready'; terminal: TerminalInfo; scrollback: string }
  | { type: 'output'; data: string }
  | { type: 'exit'; exitCode: number | null };

// ---------------------------------------------------------------------------
// Small shared helpers
// ---------------------------------------------------------------------------

/** Sort weight used by every list: waiting and errors first, then running, completed, idle. */
export function phaseRank(phase: SessionPhase): number {
  switch (phase) {
    case 'waiting':
      return 0;
    case 'error':
      return 1;
    case 'running':
      return 2;
    case 'completed':
      return 3;
    default:
      return 4;
  }
}

export function isLive(phase: SessionPhase): boolean {
  return phase === 'running' || phase === 'waiting';
}

/** "now", "5m", "3h", "2d" */
export function relativeTime(ts: EpochMs, now: EpochMs = Date.now()): string {
  const s = Math.max(0, Math.floor((now - ts) / 1000));
  if (s < 45) return 'now';
  const m = Math.floor(s / 60);
  if (m < 60) return `${Math.max(1, m)}m`;
  const h = Math.floor(m / 60);
  if (h < 24) return `${h}h`;
  const d = Math.floor(h / 24);
  if (d < 30) return `${d}d`;
  const mo = Math.floor(d / 30);
  if (mo < 12) return `${mo}mo`;
  return `${Math.floor(mo / 12)}y`;
}
