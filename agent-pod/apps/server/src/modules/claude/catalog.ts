import fs from 'node:fs';
import fsp from 'node:fs/promises';
import path from 'node:path';
import type {
  AccountInfo as SdkAccountInfo,
  ModelInfo as SdkModelInfo,
  SlashCommand as SdkSlashCommand,
} from '@anthropic-ai/claude-agent-sdk';
import {
  EFFORTS,
  type AccountInfo,
  type ClaudeEnvironment,
  type Effort,
  type Id,
  type ModelInfo,
  type RateLimitInfo,
  type RateLimitWindow,
  type SlashCommandInfo,
} from '@pod/protocol';
import type { AppContext } from '../../core/context.ts';
import { createLogger } from '../../core/log.ts';
import {
  mergeEnvironment,
  scanEnvironment,
  type LiveEnvironment,
} from './environment.ts';
import { readFrontMatter } from './front-matter.ts';
import { asRecord, clip } from './text.ts';
import type { ClaudeDeps, LiveQuery, PlanLimits, PlanLimitWindow } from './types.ts';

const log = createLogger('claude');

const ALL_EFFORTS: Effort[] = [...EFFORTS];

/** Shown until Claude Code has reported its own list once. These aliases are stable across versions. */
export const FALLBACK_MODELS: ModelInfo[] = [
  { id: 'default', displayName: 'Default', description: 'Let Claude Code choose', efforts: ALL_EFFORTS, isDefault: true },
  { id: 'opus', displayName: 'Opus', description: 'Most capable', efforts: ALL_EFFORTS },
  { id: 'sonnet', displayName: 'Sonnet', description: 'Balanced', efforts: ALL_EFFORTS },
  { id: 'haiku', displayName: 'Haiku', description: 'Fastest', efforts: [] },
];

export function toModelInfo(model: SdkModelInfo): ModelInfo {
  const efforts = model.supportsEffort
    ? (model.supportedEffortLevels ?? ALL_EFFORTS).filter((effort): effort is Effort => ALL_EFFORTS.includes(effort as Effort))
    : [];
  const info: ModelInfo = { id: model.value, displayName: model.displayName || model.value, efforts };
  if (model.description) info.description = model.description;
  if (model.value === 'default') info.isDefault = true;
  return info;
}

export function toCommandInfo(command: SdkSlashCommand, skills: ReadonlySet<string>): SlashCommandInfo {
  const description = command.description ?? '';
  const info: SlashCommandInfo = { name: command.name, description };
  if (command.argumentHint) info.argumentHint = command.argumentHint;
  // Claude Code marks where a custom command comes from at the end of its description.
  const tag = /\((user|project|plugin|managed)[^)]*\)\s*$/i.exec(description)?.[1]?.toLowerCase();
  if (command.name.startsWith('mcp__')) info.source = 'mcp';
  else if (command.builtin) info.source = 'builtin';
  else if (tag === 'plugin' || command.name.includes(':')) info.source = 'plugin';
  else if (tag === 'user') info.source = 'user';
  else if (tag === 'project') info.source = 'project';
  else if (skills.has(command.name)) info.source = 'skill';
  // Whatever is left carries no mark of its own: it ships with Claude Code.
  else info.source = 'builtin';
  return info;
}

export function toAccountInfo(account: SdkAccountInfo, rateLimit: RateLimitInfo | null): AccountInfo {
  const keySource = account.apiKeySource;
  let authSource: string | null = null;
  if (account.apiProvider && account.apiProvider !== 'firstParty') authSource = account.apiProvider;
  else if (keySource && keySource !== 'none') authSource = 'api_key';
  else if (account.email || account.subscriptionType || account.tokenSource) authSource = 'subscription';
  return {
    email: account.email ?? null,
    organization: account.organization ?? null,
    subscriptionType: account.subscriptionType ?? null,
    authSource,
    rateLimit,
  };
}

function unit(value: unknown): number | null {
  if (typeof value !== 'number' || !Number.isFinite(value) || value < 0) return null;
  // Reported as a fraction; tolerate a percentage in case a version sends one.
  return Math.min(1, value > 1 ? value / 100 : value);
}

/** A reset stamp as Claude Code sends it: unix seconds, sometimes already milliseconds. */
function stamp(value: unknown): number | null {
  if (typeof value !== 'number' || !Number.isFinite(value) || value <= 0) return null;
  return value < 1e12 ? value * 1000 : value;
}

function toWindow(raw: unknown): RateLimitWindow | null {
  const info = asRecord(raw);
  const utilization = unit(info.utilization);
  if (utilization === null) return null;
  return { utilization, resetsAt: stamp(info.resetsAt) };
}

/** Rate limit state from a `rate_limit_event`. Reset times arrive in seconds. */
export function toRateLimit(raw: unknown, now: number = Date.now()): RateLimitInfo {
  const info = asRecord(raw);
  const status = info.status === 'allowed_warning' || info.status === 'rejected' ? info.status : 'allowed';
  const limitType = typeof info.rateLimitType === 'string' ? info.rateLimitType : null;
  // Current CLIs report utilization per window as well as at the top level.
  const windows = asRecord(info.unifiedWindows);
  const fiveHour = toWindow(windows.five_hour);
  const sevenDay = toWindow(windows.seven_day);
  let utilization = unit(info.utilization);
  if (utilization === null) {
    const active = limitType ? unit(asRecord(windows[limitType]).utilization) : null;
    const all = Object.values(windows)
      .map((window) => unit(asRecord(window).utilization))
      .filter((value): value is number => value !== null);
    utilization = active ?? (all.length > 0 ? Math.max(...all) : null);
  }
  return {
    status,
    utilization,
    resetsAt: stamp(info.resetsAt),
    limitType,
    fiveHour,
    sevenDay,
    updatedAt: now,
  };
}

function toPlanWindow(raw: PlanLimitWindow | null | undefined): RateLimitWindow | null {
  const used = raw?.utilization;
  if (typeof used !== 'number' || !Number.isFinite(used)) return null;
  // The precise figure can read just under 100 on a blocked account, so a full window keeps the whole number.
  const percent = used < 100 && typeof raw?.utilization_precise === 'number' ? raw.utilization_precise : used;
  const resetsAt = raw?.resets_at ? Date.parse(raw.resets_at) : Number.NaN;
  return { utilization: Math.min(1, Math.max(0, percent / 100)), resetsAt: Number.isFinite(resetsAt) ? resetsAt : null };
}

/**
 * Rate limit state from the plan limits. They carry no verdict, so a warning
 * or a refusal from the last request stands until its window resets.
 */
export function limitsToRateLimit(limits: PlanLimits, previous: RateLimitInfo | null, now: number = Date.now()): RateLimitInfo | null {
  const fiveHour = toPlanWindow(limits.five_hour);
  const sevenDay = toPlanWindow(limits.seven_day);
  const windows = [fiveHour, sevenDay].filter((window): window is RateLimitWindow => window !== null);
  if (windows.length === 0) return null;
  const utilization = Math.max(...windows.map((window) => window.utilization));
  const stands = previous !== null && previous.status !== 'allowed' && previous.resetsAt !== null && previous.resetsAt > now;
  const fullest = windows.find((window) => window.utilization === utilization);
  return {
    status: stands ? previous.status : 'allowed',
    utilization,
    resetsAt: stands ? previous.resetsAt : (fullest?.resetsAt ?? null),
    limitType: stands ? previous.limitType : null,
    fiveHour,
    sevenDay,
    updatedAt: now,
  };
}

function firstBodyLine(text: string): string {
  const body = text.replace(/^---\r?\n[\s\S]*?\r?\n---\r?\n?/, '');
  for (const line of body.split('\n')) {
    const plain = line.replace(/^#+\s*/, '').trim();
    if (plain) return clip(plain, 120);
  }
  return '';
}

async function markdownFiles(dir: string, depth = 0): Promise<string[]> {
  let entries: fs.Dirent[];
  try {
    entries = await fsp.readdir(dir, { withFileTypes: true });
  } catch {
    return [];
  }
  const files: string[] = [];
  for (const entry of entries) {
    const full = path.join(dir, entry.name);
    if (entry.isDirectory() && depth < 3) files.push(...(await markdownFiles(full, depth + 1)));
    else if (entry.isFile() && entry.name.endsWith('.md')) files.push(full);
  }
  return files;
}

/**
 * Commands and skills found on disk. Used only until a Claude Code process
 * has reported the real list for a workspace, which also covers built-in,
 * plugin and MCP commands.
 */
export async function scanCommands(homeDir: string, cwd: string | null): Promise<SlashCommandInfo[]> {
  const found = new Map<string, SlashCommandInfo>();
  const roots: Array<{ dir: string; source: 'user' | 'project' }> = [{ dir: path.join(homeDir, '.claude'), source: 'user' }];
  if (cwd) roots.push({ dir: path.join(cwd, '.claude'), source: 'project' });

  for (const root of roots) {
    for (const file of await markdownFiles(path.join(root.dir, 'commands'))) {
      try {
        const text = await fsp.readFile(file, 'utf8');
        const meta = readFrontMatter(text);
        const name = path.basename(file, '.md');
        const info: SlashCommandInfo = { name, description: meta.description ?? firstBodyLine(text), source: root.source };
        if (meta.argumentHint) info.argumentHint = meta.argumentHint;
        found.set(name, info);
      } catch {
        // An unreadable file is simply not listed.
      }
    }
    let skillDirs: fs.Dirent[] = [];
    try {
      skillDirs = await fsp.readdir(path.join(root.dir, 'skills'), { withFileTypes: true });
    } catch {
      // No skills folder.
    }
    for (const entry of skillDirs) {
      if (!entry.isDirectory() && !entry.isSymbolicLink()) continue;
      try {
        const text = await fsp.readFile(path.join(root.dir, 'skills', entry.name, 'SKILL.md'), 'utf8');
        const meta = readFrontMatter(text);
        const name = meta.name ?? entry.name;
        found.set(name, { name, description: clip(meta.description ?? firstBodyLine(text), 240), source: 'skill' });
      } catch {
        // Not a skill folder.
      }
    }
  }
  return [...found.values()].sort((a, b) => a.name.localeCompare(b.name));
}

/** Plan limits older than this are read again in the background. */
const LIMITS_STALE_MS = 5 * 60_000;

const EMPTY_ACCOUNT: AccountInfo = {
  email: null,
  organization: null,
  subscriptionType: null,
  authSource: null,
  rateLimit: null,
};

/**
 * What Claude Code can tell about itself: models, slash commands, the signed
 * in account and the current rate limit. Everything is learned from running
 * processes and cached; nothing here is hardcoded beyond the fallbacks.
 */
export class Catalog {
  private modelList: ModelInfo[] | null = null;
  private modelsLive = false;
  private readonly commandsByCwd = new Map<string, SlashCommandInfo[]>();
  private readonly environmentByCwd = new Map<string, LiveEnvironment>();
  private sdkAccount: SdkAccountInfo | null = null;
  private rateLimit: RateLimitInfo | null = null;
  private probing: Promise<void> | null = null;
  private lastProbeAt = 0;
  private readingLimits: Promise<void> | null = null;
  private limitsAskedAt = 0;

  constructor(
    private readonly ctx: AppContext,
    private readonly deps: ClaudeDeps,
  ) {}

  private get cacheFile(): string {
    return path.join(this.ctx.config.dataDir, 'models-cache.json');
  }

  private loadCachedModels(): ModelInfo[] | null {
    try {
      const parsed = asRecord(JSON.parse(fs.readFileSync(this.cacheFile, 'utf8')));
      const models = Array.isArray(parsed.models) ? (parsed.models as ModelInfo[]) : [];
      const valid = models.filter((model) => typeof model?.id === 'string' && typeof model.displayName === 'string' && Array.isArray(model.efforts));
      return valid.length > 0 ? valid : null;
    } catch {
      return null;
    }
  }

  private setModels(models: SdkModelInfo[]): void {
    const mapped = models.filter((model) => typeof model?.value === 'string').map(toModelInfo);
    if (mapped.length === 0) return;
    this.modelList = mapped;
    this.modelsLive = true;
    fs.writeFile(this.cacheFile, JSON.stringify({ updatedAt: Date.now(), models: mapped }), { mode: 0o600 }, () => {});
  }

  private setAccount(account: SdkAccountInfo): void {
    const before = JSON.stringify(this.account());
    this.sdkAccount = account;
    const after = this.account();
    if (JSON.stringify(after) !== before) this.ctx.bus.publish({ type: 'account', account: after });
  }

  /**
   * Ask a throwaway process for the model list and the account. It loads no
   * settings, tools or MCP servers and sends nothing to the API, so it is
   * quick. Runs at most once every few minutes and never in parallel.
   */
  private probe(): Promise<void> {
    if (this.probing) return this.probing;
    if (Date.now() - this.lastProbeAt < 5 * 60_000) return Promise.resolve();
    this.lastProbeAt = Date.now();
    this.probing = (async () => {
      try {
        const claude = await this.deps.detectClaude(this.ctx.env);
        if (!claude.found || !claude.path) return;
        const info = await this.deps.sdk.probe({ cwd: this.ctx.config.dataDir, env: this.ctx.env, executable: claude.path });
        if (!this.modelsLive) this.setModels(info.models);
        if (info.account) this.setAccount(info.account);
      } catch (err) {
        log.debug('Could not read models and account from Claude Code', err);
      } finally {
        this.probing = null;
      }
    })();
    return this.probing;
  }

  async models(): Promise<ModelInfo[]> {
    if (this.modelList && this.modelsLive) return this.modelList;
    if (!this.modelList) this.modelList = this.loadCachedModels();
    if (this.modelList) {
      // A list from an earlier run is good enough to answer with; refresh it behind the scenes.
      void this.probe();
      return this.modelList;
    }
    await this.probe();
    return this.modelList ?? FALLBACK_MODELS;
  }

  async commands(cwd: string | null): Promise<SlashCommandInfo[]> {
    if (cwd) {
      const live = this.commandsByCwd.get(cwd);
      if (live) return live;
    }
    return scanCommands(this.deps.homeDir, cwd);
  }

  /** What a starting session process reported about its workspace. */
  noteEnvironment(cwd: string, live: LiveEnvironment): void {
    this.environmentByCwd.set(cwd, live);
  }

  /**
   * Everything loaded in a workspace: the config files on disk, plus what a
   * session process reported about itself when one has run here.
   */
  async environment(cwd: string | null, workspaceId: Id | null): Promise<ClaudeEnvironment> {
    const [disk, commands] = await Promise.all([
      scanEnvironment(this.deps.homeDir, cwd),
      this.commands(cwd),
    ]);
    const live = cwd ? (this.environmentByCwd.get(cwd) ?? null) : null;
    return { workspaceId, cwd: cwd ?? '', ...mergeEnvironment(disk, live), commands };
  }

  /** The cached account, or null when Claude Code has not reported one yet. */
  account(): AccountInfo | null {
    if (!this.sdkAccount) return this.rateLimit ? { ...EMPTY_ACCOUNT, rateLimit: this.rateLimit } : null;
    return toAccountInfo(this.sdkAccount, this.rateLimit);
  }

  async accountFresh(): Promise<AccountInfo> {
    if (!this.sdkAccount) await this.probe();
    return this.account() ?? EMPTY_ACCOUNT;
  }

  /** Returns true when the limit status changed, which is worth telling the user about. */
  noteRateLimit(raw: unknown): { info: RateLimitInfo; statusChanged: boolean } {
    const info = toRateLimit(raw);
    const statusChanged = (this.rateLimit?.status ?? 'allowed') !== info.status;
    this.rateLimit = info;
    this.ctx.bus.publish({ type: 'account', account: this.account() });
    return { info, statusChanged };
  }

  /**
   * Read the plan limits now. Requests only report them while Claude is
   * working in Pod, so use elsewhere and resets would go unnoticed.
   */
  refreshLimits(): Promise<void> {
    this.readingLimits ??= this.readLimits().finally(() => {
      this.readingLimits = null;
    });
    return this.readingLimits;
  }

  private async readLimits(): Promise<void> {
    this.limitsAskedAt = Date.now();
    const claude = await this.deps.detectClaude(this.ctx.env);
    if (!claude.found || !claude.path) return;
    const limits = await this.deps.sdk.planLimits({ cwd: this.ctx.config.dataDir, env: this.ctx.env, executable: claude.path });
    const info = limits && limitsToRateLimit(limits, this.rateLimit);
    if (!info) return;
    this.rateLimit = info;
    this.ctx.bus.publish({ type: 'account', account: this.account() });
  }

  /** The background refresh: only while someone is looking, and only when nothing newer came in. */
  refreshStaleLimits(now: number = Date.now()): void {
    if (this.ctx.bus.clientCount === 0) return;
    if (now - Math.max(this.limitsAskedAt, this.rateLimit?.updatedAt ?? 0) < LIMITS_STALE_MS) return;
    this.refreshLimits().catch((err: unknown) => log.debug('Could not read the usage limits', err));
  }

  /** Learn from a session process that just started: it knows the real lists for its workspace. */
  async refreshFrom(query: LiveQuery, cwd: string, skills: string[]): Promise<void> {
    const skillSet = new Set(skills);
    const [models, commands, account] = await Promise.allSettled([
      query.supportedModels(),
      query.supportedCommands(),
      query.accountInfo(),
    ]);
    if (models.status === 'fulfilled') this.setModels(models.value);
    if (commands.status === 'fulfilled' && commands.value.length > 0) {
      this.commandsByCwd.set(
        cwd,
        commands.value.map((command) => toCommandInfo(command, skillSet)),
      );
    }
    if (account.status === 'fulfilled' && account.value) this.setAccount(account.value);
  }
}
