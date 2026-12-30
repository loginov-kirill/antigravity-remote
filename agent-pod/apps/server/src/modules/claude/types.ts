import type {
  AccountInfo as SdkAccountInfo,
  CanUseTool,
  ModelInfo as SdkModelInfo,
  SDKMessage,
  SDKSessionInfo,
  SDKUserMessage,
  SessionMessage,
  SlashCommand as SdkSlashCommand,
} from '@anthropic-ai/claude-agent-sdk';
import type { Effort, HostInfo, PermissionMode } from '@pod/protocol';

/**
 * The part of a running Claude Code process the session manager talks to.
 * The real one wraps the SDK's `Query`; tests supply a scripted one, so the
 * manager can be exercised without starting the CLI.
 */
export interface LiveQuery {
  /** Everything the CLI emits, until the process ends. */
  readonly messages: AsyncIterable<SDKMessage>;
  interrupt(): Promise<{ still_queued?: string[] } | undefined>;
  /** Resolves with the mode now in effect when the CLI names one. */
  setPermissionMode(mode: PermissionMode): Promise<PermissionMode | null>;
  setModel(model: string | null): Promise<void>;
  setEffort(effort: Effort | null): Promise<void>;
  supportedModels(): Promise<SdkModelInfo[]>;
  supportedCommands(): Promise<SdkSlashCommand[]>;
  accountInfo(): Promise<SdkAccountInfo>;
  contextUsage(): Promise<{ totalTokens: number; maxTokens: number } | null>;
  /** End the process now. Safe to call more than once. */
  close(): void;
}

export interface QueryStart {
  cwd: string;
  env: NodeJS.ProcessEnv;
  /** Path of the user's installed `claude` binary. */
  executable: string;
  permissionMode: PermissionMode;
  /** Null lets Claude Code pick. */
  model: string | null;
  effort: Effort | null;
  /** Claude Code session id to continue, if the Pod session already has one. */
  resume: string | null;
  /** Folders outside the workspace the session may use, e.g. where its attachments are stored. */
  additionalDirectories?: string[];
  input: AsyncIterable<SDKUserMessage>;
  canUseTool: CanUseTool;
  onStderr(text: string): void;
}

export interface OneShotStart {
  cwd: string;
  env: NodeJS.ProcessEnv;
  executable: string;
  prompt: string;
  model: string;
  signal: AbortSignal;
}

export interface ProbeStart {
  cwd: string;
  env: NodeJS.ProcessEnv;
  executable: string;
}

/** Every call into the Agent SDK goes through this, so tests can replace it. */
export interface PlanLimitWindow {
  /** 0..100. */
  utilization: number | null;
  utilization_precise?: number | null;
  /** ISO 8601. */
  resets_at: string | null;
}

export interface PlanLimits {
  five_hour?: PlanLimitWindow | null;
  seven_day?: PlanLimitWindow | null;
}

export interface ClaudeSdk {
  start(opts: QueryStart): LiveQuery;
  oneShot(opts: OneShotStart): Promise<string>;
  /** Models and account as a bare process reports them, without starting a conversation. */
  probe(opts: ProbeStart): Promise<{ models: SdkModelInfo[]; account: SdkAccountInfo | null }>;
  /** The plan limits as `/usage` shows them, read by a bare process. Null when the login has no plan limits. */
  planLimits(opts: ProbeStart): Promise<PlanLimits | null>;
  listSessions(dir: string): Promise<SDKSessionInfo[]>;
  sessionInfo(claudeSessionId: string, dir?: string): Promise<SDKSessionInfo | undefined>;
  sessionMessages(claudeSessionId: string, dir?: string): Promise<SessionMessage[]>;
}

export interface ClaudeDeps {
  sdk: ClaudeSdk;
  detectClaude(env: NodeJS.ProcessEnv): Promise<HostInfo['claude']>;
  /** Close a live process after this long without activity. */
  idleMs: number;
  /** Home directory scanned for user-level commands and skills. */
  homeDir: string;
}
