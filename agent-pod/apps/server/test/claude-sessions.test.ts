import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import type { PermissionResult, SDKMessage, SDKUserMessage } from '@anthropic-ai/claude-agent-sdk';
import type {
  AccountInfo,
  ClaudeEnvironment,
  HostInfo,
  ImportableSession,
  ModelInfo,
  PendingRequest,
  Project,
  ServerEvent,
  Session,
  SlashCommandInfo,
  TranscriptItem,
  TranscriptPage,
  Workspace,
} from '@pod/protocol';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { GitService } from '../src/core/context.ts';
import { readUsage } from '../src/core/usage-log.ts';
import { createClaudeModule, managerOf } from '../src/modules/claude/index.ts';
import { InputQueue } from '../src/modules/claude/input-queue.ts';
import type { SessionManager } from '../src/modules/claude/manager.ts';
import { limitsToRateLimit, toRateLimit } from '../src/modules/claude/catalog.ts';
import type { ClaudeSdk, LiveQuery, PlanLimits, QueryStart } from '../src/modules/claude/types.ts';
import { createTestApp, type TestApp } from './helpers.ts';

// ---------------------------------------------------------------------------
// A scripted stand-in for a Claude Code process
// ---------------------------------------------------------------------------

class FakeQuery implements LiveQuery {
  private readonly out = new InputQueue<SDKMessage>();
  private failure: Error | null = null;
  readonly received: SDKUserMessage[] = [];
  readonly modes: string[] = [];
  readonly models: (string | null)[] = [];
  readonly efforts: (string | null)[] = [];
  readonly messages: AsyncIterable<SDKMessage>;
  interrupts = 0;
  closed = false;
  hangOnInterrupt = false;
  /** A real process takes a moment to go after it was closed. Set to end the stream by hand with `exit`. */
  lingerOnClose = false;

  constructor(readonly opts: QueryStart) {
    void (async () => {
      for await (const message of opts.input) this.received.push(message);
    })();
    const self = this;
    this.messages = (async function* () {
      for await (const message of self.out) yield message;
      if (self.failure) throw self.failure;
    })();
  }

  emit(message: unknown): void {
    this.out.push(message as SDKMessage);
  }

  /** End the stream the way a crashed process does. */
  die(error: Error): void {
    this.failure = error;
    this.out.end();
  }

  exit(): void {
    this.out.end();
  }

  /** uuid of the n-th message Pod pushed. */
  uuid(index: number): string {
    return this.received[index]?.uuid ?? 'missing';
  }

  text(index: number): string {
    const content = this.received[index]?.message.content;
    if (typeof content === 'string') return content;
    return (content ?? []).map((block) => (block.type === 'text' ? block.text : `[${block.type}]`)).join('\n');
  }

  async interrupt() {
    this.interrupts++;
    if (this.hangOnInterrupt) await new Promise(() => {});
    return { still_queued: [] };
  }
  async setPermissionMode(mode: Parameters<LiveQuery['setPermissionMode']>[0]) {
    if (mode === 'bypassPermissions' && this.opts.permissionMode !== 'bypassPermissions') {
      throw new Error('Cannot set permission mode to bypassPermissions');
    }
    this.modes.push(mode);
    return mode;
  }
  async setModel(model: string | null) {
    this.models.push(model);
  }
  async setEffort(effort: Parameters<LiveQuery['setEffort']>[0]) {
    this.efforts.push(effort);
  }
  async supportedModels() {
    return [
      { value: 'default', displayName: 'Default (live)', description: 'From the process', supportsEffort: true, supportedEffortLevels: ['low', 'high'] as ('low' | 'high')[] },
      { value: 'haiku', displayName: 'Haiku', description: 'Fast' },
    ];
  }
  async supportedCommands() {
    return [
      { name: 'compact', description: 'Compact the conversation', argumentHint: '', builtin: true },
      { name: 'ship', description: 'Ship it (user)', argumentHint: '<branch>' },
    ];
  }
  async accountInfo() {
    return { email: 'dev@example.com', organization: 'Example', subscriptionType: 'Max', apiProvider: 'firstParty' as const };
  }
  async contextUsage() {
    return { totalTokens: 50_000, maxTokens: 200_000 };
  }
  close(): void {
    this.closed = true;
    if (!this.lingerOnClose) this.out.end();
  }
}

interface StoredConversation {
  sessionId: string;
  summary: string;
  lastModified: number;
  cwd: string;
  firstPrompt?: string;
  messages: unknown[];
}

interface Harness {
  t: TestApp;
  manager: SessionManager;
  queries: FakeQuery[];
  project: Project;
  workspace: Workspace;
  events: ServerEvent[];
  refreshSummary: ReturnType<typeof vi.fn>;
  conversations: StoredConversation[];
  probes: { count: number };
  limits: { count: number; next: PlanLimits | null; error: Error | null };
  claude: { found: boolean };
  home: string;
}

const tempDirs: string[] = [];
let harness: Harness | null = null;

function tempDir(prefix: string): string {
  const dir = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), prefix)));
  tempDirs.push(dir);
  return dir;
}

afterEach(async () => {
  await harness?.t.close();
  harness = null;
  for (const dir of tempDirs.splice(0)) fs.rmSync(dir, { recursive: true, force: true });
});

async function boot(opts: { idleMs?: number; isGitRepo?: boolean } = {}): Promise<Harness> {
  const queries: FakeQuery[] = [];
  const conversations: StoredConversation[] = [];
  const probes = { count: 0 };
  const limits: Harness['limits'] = { count: 0, next: null, error: null };
  const claude = { found: true };
  const home = tempDir('pod-home-');

  const sdk: ClaudeSdk = {
    start: (start) => {
      const query = new FakeQuery(start);
      queries.push(query);
      return query;
    },
    oneShot: async (one) => `answer to: ${one.prompt} (${one.model})`,
    probe: async () => {
      probes.count++;
      return {
        models: [{ value: 'default', displayName: 'Default (probe)', description: '', supportsEffort: true, supportedEffortLevels: ['low'] }],
        account: { email: 'probe@example.com', subscriptionType: 'Pro' },
      };
    },
    planLimits: async () => {
      limits.count++;
      if (limits.error) throw limits.error;
      return limits.next;
    },
    listSessions: async (dir) => conversations.filter((conversation) => conversation.cwd === dir),
    sessionInfo: async (id) => conversations.find((conversation) => conversation.sessionId === id),
    sessionMessages: async (id) => (conversations.find((conversation) => conversation.sessionId === id)?.messages ?? []) as never,
  };

  const module = createClaudeModule({
    sdk,
    detectClaude: async (): Promise<HostInfo['claude']> =>
      claude.found
        ? { found: true, path: '/fake/bin/claude', version: '9.9.9', signedIn: true }
        : { found: false, path: null, version: null, signedIn: null },
    idleMs: opts.idleMs ?? 60_000,
    homeDir: home,
  });
  const t = await createTestApp([module]);

  const projectDir = tempDir('pod-project-');
  const now = Date.now();
  const project: Project = {
    id: 'prj_test',
    name: 'test',
    path: projectDir,
    isGitRepo: opts.isGitRepo ?? false,
    defaultBranch: null,
    createdAt: now,
    lastActivityAt: 0,
    collapsed: false,
    showAll: false,
    defaultModel: null,
    defaultEffort: null,
    defaultPermissionMode: null,
    isAutomation: false,
    isChats: false,
    setupScript: null,
    checkCommand: null,
    copyOnCreate: [],
  };
  t.ctx.db.projects.upsert(project);
  const makeWorkspace = (id: string, name: string, kind: Workspace['kind'], dir: string): Workspace =>
    t.ctx.db.workspaces.upsert({
      id,
      projectId: project.id,
      name,
      kind,
      path: dir,
      branch: null,
      baseBranch: null,
      createdAt: now,
      archivedAt: null,
      git: null,
      setup: { state: 'none' },
    });
  const workspace = makeWorkspace('wsp_main', 'main', 'main', projectDir);

  // The projects and git modules are stood in for, so these tests only exercise this module.
  t.ctx.services.worktrees = {
    ensureMainWorkspace: async () => workspace,
    ensureChatsProject: async () => project,
    ensureProject: async () => project,
    createWorkspace: async (_projectId, body) => makeWorkspace('wsp_tree', body.name ?? 'tree', 'worktree', tempDir('pod-tree-')),
    removeWorkspace: async () => {},
  };
  const refreshSummary = vi.fn(async () => {});
  t.ctx.services.git = { refreshSummary } as unknown as GitService;

  const events: ServerEvent[] = [];
  t.ctx.bus.on((event) => events.push(event));

  harness = {
    t,
    manager: managerOf(t.ctx) as SessionManager,
    queries,
    project,
    workspace,
    events,
    refreshSummary,
    conversations,
    probes,
    limits,
    claude,
    home,
  };
  return harness;
}

async function waitFor<T>(read: () => T | undefined | null | false, what = 'condition'): Promise<T> {
  const deadline = Date.now() + 3000;
  for (;;) {
    const value = read();
    if (value) return value;
    if (Date.now() > deadline) throw new Error(`Timed out waiting for ${what}`);
    await new Promise((resolve) => setTimeout(resolve, 5));
  }
}

const session = (h: Harness, id: string): Session => h.t.ctx.db.sessions.require(id);
const items = (h: Harness, id: string): TranscriptItem[] => h.t.ctx.db.transcripts.all(id);
const kinds = (h: Harness, id: string): string[] => items(h, id).map((item) => (item.kind === 'notice' ? `notice:${item.code}` : item.kind));

function init(extra: Record<string, unknown> = {}) {
  return {
    type: 'system',
    subtype: 'init',
    session_id: 'claude-session-1',
    cwd: '/x',
    tools: ['Bash', 'Read', 'Write', 'mcp__srv__tool'],
    mcp_servers: [
      { name: 'srv', status: 'connected' },
      { name: 'down', status: 'failed' },
    ],
    model: 'model-a',
    permissionMode: 'default',
    slash_commands: ['compact'],
    skills: ['dataviz'],
    plugins: [{ name: 'p', path: '/p' }],
    claude_code_version: '9.9.9',
    apiKeySource: 'none',
    output_style: 'default',
    uuid: 'u-init',
    ...extra,
  };
}

/** A `result` message. `cumulative` is the running total the process reports. */
function result(uuids: string[], cumulative: { cost: number; input: number; output: number }, extra: Record<string, unknown> = {}) {
  return {
    type: 'result',
    subtype: 'success',
    is_error: false,
    result: 'All **done**.',
    duration_ms: 1200,
    duration_api_ms: 1000,
    num_turns: 1,
    total_cost_usd: cumulative.cost,
    usage: { input_tokens: 1, output_tokens: 1 },
    modelUsage: {
      'model-a': {
        inputTokens: cumulative.input,
        outputTokens: cumulative.output,
        cacheReadInputTokens: 0,
        cacheCreationInputTokens: 0,
        costUSD: cumulative.cost,
        contextWindow: 200_000,
      },
    },
    permission_denials: [],
    terminal_reason: 'completed',
    user_message_uuids: uuids,
    user_message_uuid: uuids[uuids.length - 1],
    session_id: 'claude-session-1',
    uuid: 'u-result',
    ...extra,
  };
}

const textStream = (text: string) => [
  { type: 'stream_event', parent_tool_use_id: null, event: { type: 'message_start', message: { id: 'msg_1' } } },
  { type: 'stream_event', parent_tool_use_id: null, event: { type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } } },
  { type: 'stream_event', parent_tool_use_id: null, event: { type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text } } },
  {
    type: 'assistant',
    parent_tool_use_id: null,
    message: { id: 'msg_1', role: 'assistant', model: 'model-a', content: [{ type: 'text', text }], usage: { input_tokens: 40_000, output_tokens: 100 } },
  },
];

const toolUse = (id: string, name: string, input: unknown, parent: string | null = null) => ({
  type: 'assistant',
  parent_tool_use_id: parent,
  message: { id: `msg_${id}`, role: 'assistant', model: 'model-a', content: [{ type: 'tool_use', id, name, input }] },
});

const toolResult = (id: string, content: string, isError = false) => ({
  type: 'user',
  parent_tool_use_id: null,
  message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: id, content, is_error: isError }] },
});

async function createSession(h: Harness, body: Record<string, unknown> = {}): Promise<Session> {
  const res = await h.t.call<Session>('POST', '/api/sessions', { projectId: h.project.id, ...body });
  expect(res.status).toBe(200);
  return res.body;
}

/** Create a session with a prompt and wait until the fake process has the message. */
async function startTurn(h: Harness, body: Record<string, unknown> = {}): Promise<{ id: string; query: FakeQuery }> {
  const created = await createSession(h, { prompt: 'Say hello', ...body });
  const query = await waitFor(() => h.queries[h.queries.length - 1], 'a process');
  await waitFor(() => query.received.length > 0, 'the first message');
  return { id: created.id, query };
}

function ask(query: FakeQuery, tool: string, input: Record<string, unknown>, extra: Record<string, unknown> = {}) {
  const controller = new AbortController();
  const promise = query.opts.canUseTool(tool, input, {
    signal: controller.signal,
    toolUseID: `tu_${tool}`,
    requestId: 'r1',
    ...extra,
  } as Parameters<QueryStart['canUseTool']>[2]) as Promise<PermissionResult>;
  return { promise, controller };
}

// ---------------------------------------------------------------------------

describe('creating sessions', () => {
  it('creates an idle session with defaults and no process', async () => {
    const h = await boot();
    const created = await createSession(h);
    expect(created).toMatchObject({
      projectId: h.project.id,
      workspaceId: h.workspace.id,
      title: 'New session',
      titleSource: 'auto',
      phase: 'idle',
      permissionMode: 'default',
      model: null,
      effort: null,
      origin: 'user',
      claudeSessionId: null,
      queue: [],
    });
    expect(h.queries).toHaveLength(0);
    // Nothing was chosen explicitly, so nothing is remembered.
    expect(h.t.ctx.db.projects.require(h.project.id)).toMatchObject({ defaultModel: null, defaultPermissionMode: null });
  });

  it('takes defaults from the request, then the project, then the settings', async () => {
    const h = await boot();
    h.t.ctx.db.updateSettings({ defaultModel: 'sonnet', defaultEffort: 'low', defaultPermissionMode: 'acceptEdits' });
    expect(await createSession(h)).toMatchObject({ model: 'sonnet', effort: 'low', permissionMode: 'acceptEdits' });

    h.t.ctx.db.projects.update(h.project.id, { defaultModel: 'opus', defaultPermissionMode: 'plan' });
    expect(await createSession(h)).toMatchObject({ model: 'opus', effort: 'low', permissionMode: 'plan' });

    const explicit = await createSession(h, { model: null, effort: 'high', permissionMode: 'default', title: '  My title ' });
    expect(explicit).toMatchObject({ model: null, effort: 'high', permissionMode: 'default', title: 'My title', titleSource: 'user' });
    // An explicit choice becomes the project's memory, null included.
    expect(h.t.ctx.db.projects.require(h.project.id)).toMatchObject({
      defaultModel: null,
      defaultEffort: 'high',
      defaultPermissionMode: 'default',
    });
  });

  it('never remembers bypass and never picks it on its own', async () => {
    const h = await boot();
    const bypass = await createSession(h, { permissionMode: 'bypassPermissions' });
    expect(bypass.permissionMode).toBe('bypassPermissions');
    expect(h.t.ctx.db.projects.require(h.project.id).defaultPermissionMode).toBeNull();
    expect((await createSession(h)).permissionMode).toBe('default');
  });

  it('drops a project mode that only repeats the one in settings, so a changed default reaches the project', async () => {
    const h = await boot();
    await createSession(h, { permissionMode: 'acceptEdits' });
    expect(h.t.ctx.db.projects.require(h.project.id).defaultPermissionMode).toBe('acceptEdits');

    h.t.ctx.db.updateSettings({ defaultPermissionMode: 'bypassPermissions' });
    // The old pick still rules until the user picks again in this project.
    expect((await createSession(h)).permissionMode).toBe('acceptEdits');

    await createSession(h, { permissionMode: 'bypassPermissions' });
    expect(h.t.ctx.db.projects.require(h.project.id).defaultPermissionMode).toBeNull();
    expect((await createSession(h)).permissionMode).toBe('bypassPermissions');
  });

  it('sends the prompt right away and titles the session after it', async () => {
    const h = await boot();
    const { id, query } = await startTurn(h, { prompt: 'Fix the login bug\nDetails follow', model: 'haiku', effort: 'high', permissionMode: 'plan' });
    expect(session(h, id)).toMatchObject({ title: 'Fix the login bug', phase: 'running', activity: 'Starting Claude Code' });
    expect(query.opts).toMatchObject({
      cwd: h.workspace.path,
      executable: '/fake/bin/claude',
      permissionMode: 'plan',
      model: 'haiku',
      effort: 'high',
      resume: null,
    });
    expect(query.opts.env).toBe(h.t.ctx.env);
    expect(query.text(0)).toBe('Fix the login bug\nDetails follow');
    expect(query.received[0]).toMatchObject({ type: 'user', parent_tool_use_id: null, origin: { kind: 'human' } });
    expect(query.received[0]?.priority).toBeUndefined();
    expect(items(h, id)[0]).toMatchObject({ kind: 'user', text: 'Fix the login bug\nDetails follow', seq: 1 });
    expect(h.t.ctx.db.projects.require(h.project.id).lastActivityAt).toBeGreaterThan(0);
  });

  it('creates a worktree when asked, or by default on a git project', async () => {
    const h = await boot({ isGitRepo: true });
    expect((await createSession(h, { newWorktree: { name: 'feature' } })).workspaceId).toBe('wsp_tree');
    expect((await createSession(h, { newWorktree: false })).workspaceId).toBe('wsp_main');
    h.t.ctx.db.updateSettings({ worktreeByDefault: true });
    expect((await createSession(h)).workspaceId).toBe('wsp_tree');
    expect((await createSession(h, { workspaceId: 'wsp_main' })).workspaceId).toBe('wsp_main');
    // An automation decides for itself whether it wants a worktree.
    const automated = await h.t.ctx.services.sessions.create({ projectId: h.project.id }, { origin: 'automation', automationId: 'aut_1' });
    expect(automated).toMatchObject({ workspaceId: 'wsp_main', origin: 'automation', automationId: 'aut_1' });
  });

  it('answers 409 when Claude Code is missing and creates nothing', async () => {
    const h = await boot();
    h.claude.found = false;
    const res = await h.t.call<{ error: { code: string } }>('POST', '/api/sessions', { projectId: h.project.id, prompt: 'hi' });
    expect(res.status).toBe(409);
    expect(res.body.error.code).toBe('claude_not_found');
    expect(h.t.ctx.db.sessions.all()).toHaveLength(0);
  });

  it('validates the body', async () => {
    const h = await boot();
    expect((await h.t.call('POST', '/api/sessions', { projectId: h.project.id, permissionMode: 'yolo' })).status).toBe(400);
    expect((await h.t.call('POST', '/api/sessions', { projectId: h.project.id, surprise: true })).status).toBe(400);
    expect((await h.t.call('POST', '/api/sessions', { projectId: 'prj_nope' })).status).toBe(404);
    expect((await h.t.call('POST', '/api/sessions', { projectId: h.project.id, resumeClaudeSessionId: '../../etc/passwd' })).status).toBe(400);
  });

  it('puts a session with no project into the chats project', async () => {
    const h = await boot();
    const res = await h.t.call<Session>('POST', '/api/sessions', {});
    expect(res.status).toBe(200);
    expect(res.body.projectId).toBe(h.project.id);
  });

  it('flags a project whose sessions all come from automations', async () => {
    const h = await boot();
    const flag = () => h.t.ctx.db.projects.require(h.project.id).isAutomation;
    const auto = await h.t.ctx.services.sessions.create(
      { projectId: h.project.id, model: 'opus', permissionMode: 'acceptEdits' },
      { origin: 'automation', automationId: 'aut_1' },
    );
    expect(flag()).toBe(true);
    // Automations do not write the project's memory.
    expect(h.t.ctx.db.projects.require(h.project.id)).toMatchObject({ defaultModel: null, defaultPermissionMode: null });

    const manual = await createSession(h);
    expect(flag()).toBe(false);
    expect((await h.t.call('DELETE', `/api/sessions/${manual.id}`)).body).toEqual({ ok: true });
    expect(flag()).toBe(true);
    await h.t.call('DELETE', `/api/sessions/${auto.id}`);
    expect(flag()).toBe(false);
  });
});

describe('a turn', () => {
  it('streams into the transcript and ends completed with usage', async () => {
    const h = await boot();
    const { id, query } = await startTurn(h);

    query.emit(init());
    await waitFor(() => session(h, id).claudeSessionId === 'claude-session-1', 'the Claude session id');
    const initNotice = items(h, id).find((item) => item.kind === 'notice' && item.code === 'init');
    expect(initNotice).toMatchObject({ text: 'Started Claude Code 9.9.9 · model-a · 3 tools · 1 of 2 MCP servers · 1 skills · 1 plugins' });

    for (const message of textStream('Hello there.')) query.emit(message);
    await waitFor(() => items(h, id).some((item) => item.kind === 'assistant' && !item.streaming), 'the answer');
    expect(session(h, id).phase).toBe('running');

    query.emit(result([query.uuid(0)], { cost: 0.5, input: 1000, output: 200 }));
    await waitFor(() => session(h, id).phase === 'completed', 'completion');

    const done = session(h, id);
    expect(done).toMatchObject({ activity: null, lastAnswerPreview: 'All done.', lastError: null, subagentCount: 0 });
    expect(done.completedAt).toBeGreaterThan(0);
    expect(done.usage).toMatchObject({ inputTokens: 1000, outputTokens: 200, costUsd: 0.5, turns: 1 });
    expect(done.transcriptLength).toBe(items(h, id).length);
    expect(kinds(h, id)).toEqual(['user', 'notice:init', 'assistant', 'result']);
    expect(items(h, id).at(-1)).toMatchObject({ kind: 'result', ok: true, durationMs: 1200, costUsd: 0.5, numTurns: 1, errors: [] });

    // The process reports its own context count shortly after the turn.
    await waitFor(() => session(h, id).usage.contextFill === 0.25, 'the context fill');

    const usage = readUsage(h.t.dataDir);
    expect(usage).toHaveLength(1);
    expect(usage[0]).toMatchObject({ sessionId: id, projectId: h.project.id, model: 'model-a', inputTokens: 1000, costUsd: 0.5, turns: 1 });
    await waitFor(() => h.refreshSummary.mock.calls.length > 0, 'a git refresh');
    expect(h.refreshSummary).toHaveBeenCalledWith(h.workspace.id);

    const read = await h.t.call<Session>('POST', `/api/sessions/${id}/read`);
    expect(read.body.phase).toBe('idle');
  });

  it('charges each turn only its own share of the running totals', async () => {
    const h = await boot();
    const { id, query } = await startTurn(h);
    query.emit(init());
    query.emit(result([query.uuid(0)], { cost: 0.5, input: 1000, output: 200 }));
    await waitFor(() => session(h, id).phase === 'completed', 'the first turn');

    await h.t.call('POST', `/api/sessions/${id}/messages`, { text: 'And again' });
    await waitFor(() => query.received.length === 2, 'the second message');
    query.emit(init());
    query.emit(result([query.uuid(1)], { cost: 0.8, input: 1500, output: 260 }, { num_turns: 2 }));
    await waitFor(() => session(h, id).usage.turns === 3, 'the second turn');

    const usage = session(h, id).usage;
    expect(usage.inputTokens).toBe(1500);
    expect(usage.outputTokens).toBe(260);
    expect(usage.costUsd).toBeCloseTo(0.8);
    const results = items(h, id).filter((item) => item.kind === 'result');
    expect(results[1]).toMatchObject({ numTurns: 2 });
    expect((results[1] as { costUsd: number }).costUsd).toBeCloseTo(0.3);
    // One process for the whole session, one init notice.
    expect(h.queries).toHaveLength(1);
    expect(kinds(h, id).filter((kind) => kind === 'notice:init')).toHaveLength(1);
  });

  it('ends in error with the reason when the turn fails', async () => {
    const h = await boot();
    const { id, query } = await startTurn(h);
    query.emit(init());
    query.emit(
      result([query.uuid(0)], { cost: 0.1, input: 10, output: 1 }, {
        subtype: 'error_during_execution',
        is_error: true,
        result: undefined,
        errors: ['[ede_diagnostic] internal', 'The model is overloaded'],
        terminal_reason: 'api_error',
      }),
    );
    await waitFor(() => session(h, id).phase === 'error', 'the error');
    expect(session(h, id)).toMatchObject({ lastError: 'The model is overloaded', activity: null });
    expect(items(h, id).at(-1)).toMatchObject({ kind: 'result', ok: false, errors: ['The model is overloaded'] });
  });

  it('retries the last message after an error without repeating it in the transcript', async () => {
    const h = await boot();
    const { id, query } = await startTurn(h, { prompt: 'Try this' });
    expect((await h.t.call('POST', `/api/sessions/${id}/retry`)).status).toBe(409);

    query.emit(init());
    query.emit(result([query.uuid(0)], { cost: 0, input: 0, output: 0 }, { subtype: 'success', is_error: true, result: 'API Error: 529' }));
    await waitFor(() => session(h, id).phase === 'error', 'the error');
    expect(session(h, id).lastError).toBe('API Error: 529');

    expect((await h.t.call('POST', `/api/sessions/${id}/retry`)).body).toEqual({ ok: true });
    await waitFor(() => query.received.length === 2, 'the resent message');
    expect(query.text(1)).toBe('Try this');
    expect(session(h, id)).toMatchObject({ phase: 'running', lastError: null });
    expect(items(h, id).filter((item) => item.kind === 'user')).toHaveLength(1);
    expect(kinds(h, id)).toContain('notice:retry');
  });

  it('tracks tools, activity and subagents', async () => {
    const h = await boot();
    const { id, query } = await startTurn(h);
    query.emit(init());
    query.emit(toolUse('tu_agent', 'Task', { description: 'Audit the tests', prompt: 'p' }));
    await waitFor(() => session(h, id).subagentCount === 1, 'the subagent count');
    expect(session(h, id).activity).toBe('Agent: Audit the tests');

    query.emit(toolUse('tu_sub', 'Bash', { command: 'npm test' }, 'tu_agent'));
    await waitFor(() => session(h, id).activity === 'Run npm test', 'the nested activity');
    expect(items(h, id).find((item) => item.kind === 'tool' && item.toolUseId === 'tu_sub')).toMatchObject({ parentToolUseId: 'tu_agent' });

    query.emit(toolResult('tu_agent', 'Looks fine'));
    await waitFor(() => session(h, id).subagentCount === 0, 'the subagent to finish');

    query.emit(toolUse('tu_write', 'Write', { file_path: path.join(h.workspace.path, 'a.txt'), content: 'a\n' }));
    query.emit(toolResult('tu_write', 'File created'));
    await waitFor(() => h.refreshSummary.mock.calls.length > 0, 'a git refresh after the edit');
    const write = items(h, id).find((item) => item.kind === 'tool' && item.toolUseId === 'tu_write');
    expect(write).toMatchObject({ summary: 'Write a.txt', status: 'done', diff: '--- /dev/null\n+++ b/a.txt\n@@ -0,0 +1 @@\n+a\n' });
  });

  it('turns system messages into short notices', async () => {
    const h = await boot();
    const { id, query } = await startTurn(h);
    query.emit(init());
    query.emit({ type: 'system', subtype: 'compact_boundary', compact_metadata: { trigger: 'auto', pre_tokens: 150000 } });
    query.emit({ type: 'system', subtype: 'api_retry', attempt: 1, max_retries: 10, retry_delay_ms: 2000, error_status: 529, error: 'overloaded' });
    query.emit({ type: 'system', subtype: 'api_retry', attempt: 2, max_retries: 10, retry_delay_ms: 4000, error_status: 529, error: 'overloaded' });
    query.emit({ type: 'system', subtype: 'status', status: null, permissionMode: 'acceptEdits' });
    query.emit({ type: 'system', subtype: 'hook_response', hook_name: 'PreToolUse:Bash', hook_event: 'PreToolUse', output: '', stdout: '', stderr: 'boom', outcome: 'error' });
    query.emit({ type: 'system', subtype: 'local_command_output', content: 'Context: 12% used' });
    query.emit({ type: 'command_lifecycle', state: 'queued' });
    await waitFor(() => items(h, id).some((item) => item.kind === 'assistant'), 'the command output');

    const notices = items(h, id).filter((item) => item.kind === 'notice').map((item) => (item.kind === 'notice' ? `${item.code}|${item.level}|${item.text}` : ''));
    expect(notices).toEqual([
      expect.stringMatching(/^init\|info\|Started Claude Code/),
      'compact|info|Conversation compacted automatically (150,000 tokens before)',
      // Two retries, one line, kept current.
      'error|warn|The API request failed (overloaded). Retrying in 4 s, attempt 2 of 10.',
      'permission_mode|info|Permission mode: Accept edits',
      'hook|warn|Hook PreToolUse:Bash failed: boom',
    ]);
    expect(session(h, id).permissionMode).toBe('acceptEdits');
  });

  it('keeps the account current from rate limit events', async () => {
    const h = await boot();
    const { id, query } = await startTurn(h);
    query.emit({ type: 'rate_limit_event', rate_limit_info: { status: 'allowed', resetsAt: 1_798_011_000, rateLimitType: 'five_hour', unifiedWindows: { five_hour: { utilization: 0.2 } } } });
    await waitFor(() => h.manager.account()?.rateLimit, 'the rate limit');
    expect(h.manager.account()?.rateLimit).toMatchObject({ status: 'allowed', utilization: 0.2, resetsAt: 1_798_011_000_000 });
    expect(h.events.some((event) => event.type === 'account')).toBe(true);
    expect(kinds(h, id)).not.toContain('notice:rate_limit');

    query.emit({ type: 'rate_limit_event', rate_limit_info: { status: 'allowed_warning', utilization: 0.92 } });
    await waitFor(() => kinds(h, id).includes('notice:rate_limit'), 'the warning');
    expect(items(h, id).find((item) => item.kind === 'notice' && item.code === 'rate_limit')).toMatchObject({
      level: 'warn',
      text: 'Close to the usage limit. 92% used.',
    });

    // The first process start also teaches the catalog the real lists.
    query.emit(init());
    await waitFor(() => h.manager.account()?.email === 'dev@example.com', 'the account');
    expect(h.t.ctx.services.sessions.account()).toMatchObject({ email: 'dev@example.com', subscriptionType: 'Max', authSource: 'subscription' });
  });

  it('reports a crashed process as an error', async () => {
    const h = await boot();
    const { id, query } = await startTurn(h);
    query.emit(init());
    query.emit(toolUse('tu_1', 'Bash', { command: 'sleep 100' }));
    await waitFor(() => items(h, id).some((item) => item.kind === 'tool'), 'the tool');
    query.die(new Error('Claude Code process exited with code 1'));
    await waitFor(() => session(h, id).phase === 'error', 'the crash');
    expect(session(h, id).lastError).toBe('Claude Code process exited with code 1');
    expect(items(h, id).find((item) => item.kind === 'tool')).toMatchObject({ status: 'error' });
    expect(items(h, id).at(-1)).toMatchObject({ kind: 'notice', level: 'error', code: 'error' });

    // The next message starts a new process that resumes the same conversation.
    await h.t.call('POST', `/api/sessions/${id}/messages`, { text: 'Still there?' });
    await waitFor(() => h.queries.length === 2, 'a new process');
    expect(h.queries[1]?.opts.resume).toBe('claude-session-1');
  });
});

describe('queue and delivery', () => {
  it('queues a message during a turn and delivers it when the turn ends', async () => {
    const h = await boot();
    const { id, query } = await startTurn(h);
    query.emit(init());

    const queued = await h.t.call<{ ok: boolean; queued: boolean }>('POST', `/api/sessions/${id}/messages`, { text: 'Then do B' });
    expect(queued.body).toEqual({ ok: true, queued: true });
    await h.t.call('POST', `/api/sessions/${id}/messages`, { text: 'Then do C' });
    expect(session(h, id).queue.map((message) => message.text)).toEqual(['Then do B', 'Then do C']);
    expect(query.received).toHaveLength(1);
    expect(items(h, id).filter((item) => item.kind === 'user')).toHaveLength(1);

    query.emit(result([query.uuid(0)], { cost: 0.1, input: 10, output: 1 }));
    await waitFor(() => query.received.length === 2, 'the queued message');
    expect(query.text(1)).toBe('Then do B');
    expect(query.received[1]?.priority).toBeUndefined();
    // Straight on to the next turn: one at a time, without a stop at "completed".
    expect(session(h, id)).toMatchObject({ phase: 'running' });
    expect(session(h, id).queue.map((message) => message.text)).toEqual(['Then do C']);
    expect(h.events.some((event) => event.type === 'session.upsert' && event.session.id === id && event.session.phase === 'completed')).toBe(false);

    query.emit(result([query.uuid(1)], { cost: 0.2, input: 20, output: 2 }));
    await waitFor(() => query.received.length === 3, 'the last queued message');
    query.emit(result([query.uuid(2)], { cost: 0.3, input: 30, output: 3 }));
    await waitFor(() => session(h, id).phase === 'completed', 'completion');
    expect(session(h, id).queue).toEqual([]);
    expect(items(h, id).filter((item) => item.kind === 'user').map((item) => (item.kind === 'user' ? item.text : ''))).toEqual([
      'Say hello',
      'Then do B',
      'Then do C',
    ]);
  });

  it('keeps the queue after a failed turn and lets entries be removed or sent now', async () => {
    const h = await boot();
    const { id, query } = await startTurn(h);
    query.emit(init());
    await h.t.call('POST', `/api/sessions/${id}/messages`, { text: 'B' });
    await h.t.call('POST', `/api/sessions/${id}/messages`, { text: 'C' });
    const [b, c] = session(h, id).queue;

    query.emit(result([query.uuid(0)], { cost: 0, input: 0, output: 0 }, { subtype: 'error_max_turns', is_error: true, errors: [] }));
    await waitFor(() => session(h, id).phase === 'error', 'the error');
    expect(session(h, id).lastError).toBe('Stopped after reaching the turn limit');
    expect(session(h, id).queue).toHaveLength(2);
    expect(query.received).toHaveLength(1);

    const removed = await h.t.call<Session>('DELETE', `/api/sessions/${id}/queue/${b?.id}`);
    expect(removed.body.queue.map((message) => message.text)).toEqual(['C']);

    const sent = await h.t.call<Session>('POST', `/api/sessions/${id}/queue/${c?.id}/send-now`);
    expect(sent.body).toMatchObject({ queue: [], phase: 'running' });
    await waitFor(() => query.received.length === 2, 'the message');
    expect(query.text(1)).toBe('C');
    // Nothing was running, so there was nothing to jump ahead of.
    expect(query.received[1]?.priority).toBeUndefined();
  });

  it('delivers "now" with priority and treats the cut-short turn as replaced', async () => {
    const h = await boot();
    const { id, query } = await startTurn(h);
    query.emit(init());

    const now = await h.t.call<{ queued: boolean }>('POST', `/api/sessions/${id}/messages`, { text: 'Stop, do this instead', delivery: 'now' });
    expect(now.body.queued).toBe(false);
    await waitFor(() => query.received.length === 2, 'the urgent message');
    expect(query.received[1]).toMatchObject({ priority: 'now' });
    expect(session(h, id).queue).toEqual([]);

    // Claude Code ends the running turn first, then answers the new message.
    query.emit(result([query.uuid(0)], { cost: 0.1, input: 10, output: 1 }, { result: '', terminal_reason: 'aborted_streaming' }));
    await waitFor(() => session(h, id).usage.costUsd > 0, 'the usage of the cut-short turn');
    expect(session(h, id).phase).toBe('running');
    expect(items(h, id).some((item) => item.kind === 'result')).toBe(false);

    query.emit(result([query.uuid(1)], { cost: 0.3, input: 30, output: 3 }));
    await waitFor(() => session(h, id).phase === 'completed', 'completion');
    expect(items(h, id).filter((item) => item.kind === 'result')).toHaveLength(1);
    expect(session(h, id).usage.costUsd).toBeCloseTo(0.3);
  });

  it('sends a waiting message ahead of the running turn on request', async () => {
    const h = await boot();
    const { id, query } = await startTurn(h);
    query.emit(init());
    await h.t.call('POST', `/api/sessions/${id}/messages`, { text: 'Urgent' });
    const [queued] = session(h, id).queue;
    await h.t.call('POST', `/api/sessions/${id}/queue/${queued?.id}/send-now`);
    await waitFor(() => query.received.length === 2, 'the message');
    expect(query.received[1]).toMatchObject({ priority: 'now' });
  });

  it('renders review notes and attachments into the message', async () => {
    const h = await boot();
    const created = await createSession(h);
    const png = Buffer.from('fake png bytes').toString('base64');
    const res = await h.t.call<{ queued: boolean }>('POST', `/api/sessions/${created.id}/messages`, {
      text: 'Please look',
      reviewNotes: [{ path: 'src/a.ts', line: 4, side: 'new', lineText: 'const a = 1;', note: 'Rename this.' }],
      attachments: [
        { id: 'c1', kind: 'image', name: 'shot.png', mediaType: 'image/png', data: png, size: 14 },
        { id: 'c2', kind: 'file', name: '../../notes.txt', mediaType: 'text/plain', data: Buffer.from('hello').toString('base64'), size: 5, path: '/etc/passwd' },
      ],
    });
    expect(res.body.queued).toBe(false);
    const query = await waitFor(() => h.queries[0], 'a process');
    await waitFor(() => query.received.length === 1, 'the message');

    const content = query.received[0]?.message.content;
    expect(Array.isArray(content)).toBe(true);
    const blocks = content as { type: string; text?: string; source?: { type: string; media_type: string; data: string } }[];
    expect(blocks.map((block) => block.type)).toEqual(['text', 'image']);
    expect(blocks[1]?.source).toEqual({ type: 'base64', media_type: 'image/png', data: png });
    const text = blocks[0]?.text ?? '';
    expect(text).toContain('Please look\n\nReview notes on the current changes:\n\n1. src/a.ts, line 4 (new side)\n   > const a = 1;\n   Rename this.');
    expect(text).toContain('Attached files:');

    const user = items(h, created.id)[0];
    expect(user?.kind).toBe('user');
    const stored = user?.kind === 'user' ? user.attachments : [];
    expect(stored.map((attachment) => [attachment.kind, attachment.name, attachment.size, attachment.data])).toEqual([
      ['image', 'shot.png', 14, undefined],
      ['file', '../../notes.txt', 5, undefined],
    ]);
    // Uploads land in the session's own folder whatever the client called them or pointed at.
    const folder = path.join(fs.realpathSync(h.t.dataDir), 'attachments', created.id);
    for (const attachment of stored) expect(path.dirname(attachment.path ?? '')).toBe(folder);
    // The file is named by path. The image is already inside the message, so its path is left out.
    expect(text).toContain(`- ${stored[1]?.path} (../../notes.txt)`);
    expect(text).not.toContain(stored[0]?.path);
    expect(fs.readFileSync(stored[1]?.path ?? '', 'utf8')).toBe('hello');
    expect(text).not.toContain('/etc/passwd');
  });

  it('sends a picture with no text as an image block alone', async () => {
    const h = await boot();
    const created = await createSession(h);
    const png = Buffer.from('fake png bytes').toString('base64');
    const res = await h.t.call('POST', `/api/sessions/${created.id}/messages`, {
      attachments: [{ id: 'c1', kind: 'image', name: 'shot.png', mediaType: 'image/png', data: png, size: 14 }],
    });
    expect(res.status).toBe(200);
    const query = await waitFor(() => h.queries[0], 'a process');
    await waitFor(() => query.received.length === 1, 'the message');
    // An empty text block would be refused by the API.
    expect(query.received[0]?.message.content).toEqual([{ type: 'image', source: { type: 'base64', media_type: 'image/png', data: png } }]);
  });

  it('hands back the bytes of a stored attachment', async () => {
    const h = await boot();
    const created = await createSession(h);
    const png = Buffer.from('fake png bytes').toString('base64');
    await h.t.call('POST', `/api/sessions/${created.id}/messages`, {
      attachments: [{ id: 'c1', kind: 'image', name: 'shot.png', mediaType: 'image/png', data: png, size: 14 }],
    });
    const user = items(h, created.id)[0];
    const stored = user?.kind === 'user' ? user.attachments[0] : undefined;
    // The transcript carries no bytes, so the picture is fetched by id.
    expect(stored?.data).toBeUndefined();

    const res = await h.t.call<{ name: string; mediaType: string; size: number; data: string }>(
      'GET',
      `/api/sessions/${created.id}/attachments/${stored?.id}`,
    );
    expect(res.status).toBe(200);
    expect(res.body).toMatchObject({ name: 'shot.png', mediaType: 'image/png', size: 14, data: png });

    const missing = await h.t.call('GET', `/api/sessions/${created.id}/attachments/att_nothing`);
    expect(missing.status).toBe(404);
  });

  it('refuses an empty message', async () => {
    const h = await boot();
    const created = await createSession(h);
    const res = await h.t.call<{ error: { code: string } }>('POST', `/api/sessions/${created.id}/messages`, { text: '   ' });
    expect(res.status).toBe(400);
    expect(res.body.error.code).toBe('empty_message');
    expect((await h.t.call('POST', '/api/sessions/ses_nope/messages', { text: 'hi' })).status).toBe(404);
  });
});

describe('interrupt', () => {
  it('stops the turn, closes requests and leaves the session idle', async () => {
    const h = await boot();
    const { id, query } = await startTurn(h);
    query.emit(init());
    query.emit(toolUse('tu_1', 'Bash', { command: 'sleep 100' }));
    await waitFor(() => items(h, id).some((item) => item.kind === 'tool'), 'the tool');
    const pending = ask(query, 'Bash', { command: 'rm -rf build' });
    await waitFor(() => session(h, id).phase === 'waiting', 'the request');
    await h.t.call('POST', `/api/sessions/${id}/messages`, { text: 'Later' });

    expect((await h.t.call('POST', `/api/sessions/${id}/interrupt`)).body).toEqual({ ok: true });
    expect(query.interrupts).toBe(1);
    expect(await pending.promise).toMatchObject({ behavior: 'deny' });
    expect(session(h, id)).toMatchObject({ phase: 'idle', activity: null, pendingRequestCount: 0, subagentCount: 0 });
    expect(h.manager.pendingRequests()).toEqual([]);
    expect(items(h, id).find((item) => item.kind === 'tool')).toMatchObject({ status: 'error', result: 'Interrupted' });
    expect(items(h, id).at(-1)).toMatchObject({ kind: 'notice', code: 'interrupted', text: 'Interrupted' });

    // What Claude Code reports for the stopped turn is not shown as a failure.
    query.emit(
      result([query.uuid(0)], { cost: 0.05, input: 5, output: 1 }, {
        subtype: 'error_during_execution',
        is_error: true,
        errors: ['[ede_diagnostic] aborted'],
        terminal_reason: 'aborted_streaming',
      }),
    );
    await waitFor(() => session(h, id).usage.costUsd > 0, 'the usage');
    expect(session(h, id)).toMatchObject({ phase: 'idle', lastError: null });
    expect(items(h, id).some((item) => item.kind === 'result')).toBe(false);
    // A waiting message is not sent on its own after an interrupt.
    expect(session(h, id).queue).toHaveLength(1);
    expect(query.received).toHaveLength(1);

    // The same process takes the next message.
    await h.t.call('POST', `/api/sessions/${id}/messages`, { text: 'Carry on' });
    await waitFor(() => query.received.length === 2, 'the next message');
    expect(h.queries).toHaveLength(1);
  });

  it('closes a process that does not answer the interrupt', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] });
    try {
      const h = await boot();
      const created = await createSession(h);
      const sending = h.t.call('POST', `/api/sessions/${created.id}/messages`, { text: 'hi' });
      await vi.advanceTimersByTimeAsync(50);
      await sending;
      const query = h.queries[0] as FakeQuery;
      query.hangOnInterrupt = true;
      const interrupting = h.manager.interrupt(created.id);
      await vi.advanceTimersByTimeAsync(9000);
      await interrupting;
      expect(query.closed).toBe(true);
      expect(session(h, created.id).phase).toBe('idle');
    } finally {
      vi.useRealTimers();
    }
  });

  it('does nothing for a session that is not working', async () => {
    const h = await boot();
    const created = await createSession(h);
    expect((await h.t.call('POST', `/api/sessions/${created.id}/interrupt`)).status).toBe(200);
    expect(items(h, created.id)).toHaveLength(0);
  });
});

describe('requests', () => {
  it('opens a permission request and allows with the accepted suggestions', async () => {
    const h = await boot();
    const { id, query } = await startTurn(h);
    query.emit(init());
    const file = path.join(h.workspace.path, 'notes.txt');
    const suggestion = { type: 'addRules', rules: [{ toolName: 'Bash', ruleContent: 'npm test:*' }], behavior: 'allow', destination: 'projectSettings' };
    const mode = { type: 'setMode', mode: 'acceptEdits', destination: 'session' };
    const pending = ask(query, 'Write', { file_path: file, content: 'hello\n' }, { suggestions: [suggestion, mode], decisionReason: 'Edits need approval in this mode' });

    const request = await waitFor(() => h.manager.pendingRequests()[0], 'the request');
    expect(request).toMatchObject({
      kind: 'permission',
      sessionId: id,
      toolName: 'Write',
      summary: 'Write notes.txt',
      diff: '--- /dev/null\n+++ b/notes.txt\n@@ -0,0 +1 @@\n+hello\n',
      reason: 'Edits need approval in this mode',
      suggestions: [
        { id: 'sug_1', label: 'Always allow npm test in this project' },
        { id: 'sug_2', label: 'Switch to Accept edits mode for this session' },
      ],
      agentLabel: null,
    });
    expect(session(h, id)).toMatchObject({ phase: 'waiting', pendingRequestCount: 1, activity: 'Needs approval: Write notes.txt' });
    expect(h.events).toContainEqual({ type: 'request.open', request });
    expect(h.t.ctx.services.sessions.pendingRequests()).toEqual([request]);

    const wrong = await h.t.call('POST', `/api/sessions/${id}/requests/${request.id}`, { kind: 'plan', decision: 'approve' });
    expect(wrong.status).toBe(400);
    expect((await h.t.call('POST', `/api/sessions/${id}/requests/req_nope`, { kind: 'permission', decision: 'allow' })).status).toBe(404);

    const answered = await h.t.call('POST', `/api/sessions/${id}/requests/${request.id}`, {
      kind: 'permission',
      decision: 'allow',
      acceptSuggestionIds: ['sug_1', 'sug_unknown'],
    });
    expect(answered.body).toEqual({ ok: true });
    expect(await pending.promise).toMatchObject({
      behavior: 'allow',
      updatedInput: { file_path: file, content: 'hello\n' },
      updatedPermissions: [suggestion],
    });
    expect(session(h, id)).toMatchObject({ phase: 'running', pendingRequestCount: 0 });
    expect(h.events).toContainEqual({ type: 'request.close', sessionId: id, id: request.id });
    expect(h.manager.pendingRequests()).toEqual([]);
  });

  it('denies with the user message and marks the tool call as denied', async () => {
    const h = await boot();
    const { id, query } = await startTurn(h);
    query.emit(init());
    query.emit(toolUse('tu_Bash', 'Bash', { command: 'rm -rf build' }));
    await waitFor(() => items(h, id).some((item) => item.kind === 'tool'), 'the tool');
    const pending = ask(query, 'Bash', { command: 'rm -rf build' });
    const request = await waitFor(() => h.manager.pendingRequests()[0], 'the request');

    await h.t.call('POST', `/api/sessions/${id}/requests/${request.id}`, { kind: 'permission', decision: 'deny', message: 'Keep the build folder.' });
    const outcome = await pending.promise;
    expect(outcome).toMatchObject({ behavior: 'deny', message: 'Keep the build folder.' });
    expect('updatedPermissions' in outcome).toBe(false);

    query.emit(toolResult('tu_Bash', 'Keep the build folder.', true));
    await waitFor(() => items(h, id).some((item) => item.kind === 'tool' && item.status === 'denied'), 'the denied tool');
  });

  it('answers a question with the chosen labels keyed by question text', async () => {
    const h = await boot();
    const { id, query } = await startTurn(h);
    const questions = [
      { question: 'Which color?', header: 'Color', multiSelect: false, options: [{ label: 'Maroon', description: 'Dark red' }, { label: 'Teal', description: 'Blue green' }] },
      { question: 'Which sizes?', header: 'Sizes', multiSelect: true, options: [{ label: 'S', description: '' }, { label: 'M', description: '' }] },
    ];
    const pending = ask(query, 'AskUserQuestion', { questions });
    const request = await waitFor(() => h.manager.pendingRequests()[0], 'the question');
    expect(request).toMatchObject({ kind: 'question', questions });
    expect(session(h, id)).toMatchObject({ phase: 'waiting', activity: 'Waiting for your answer' });

    await h.t.call('POST', `/api/sessions/${id}/requests/${request.id}`, {
      kind: 'question',
      answers: { 'Which color?': 'Maroon', 'Which sizes?': 'S, M' },
    });
    expect(await pending.promise).toMatchObject({
      behavior: 'allow',
      updatedInput: { questions, answers: { 'Which color?': 'Maroon', 'Which sizes?': 'S, M' } },
    });

    const skipped = ask(query, 'AskUserQuestion', { questions });
    const second = await waitFor(() => h.manager.pendingRequests()[0], 'the second question');
    await h.t.call('POST', `/api/sessions/${id}/requests/${second.id}`, { kind: 'question', answers: {}, skipped: true });
    expect(await skipped.promise).toMatchObject({ behavior: 'deny' });
  });

  it('approves a plan and switches the permission mode', async () => {
    const h = await boot();
    const { id, query } = await startTurn(h, { permissionMode: 'plan' });
    query.emit(init({ permissionMode: 'plan' }));
    const pending = ask(query, 'ExitPlanMode', { plan: '# Plan\n\n1. Add the file', planFilePath: '/somewhere/plan.md' });
    const request = await waitFor(() => h.manager.pendingRequests()[0], 'the plan');
    expect(request).toMatchObject({ kind: 'plan', plan: '# Plan\n\n1. Add the file' });
    expect(session(h, id).activity).toBe('Waiting for plan approval');

    await h.t.call('POST', `/api/sessions/${id}/requests/${request.id}`, { kind: 'plan', decision: 'approve' });
    expect(await pending.promise).toMatchObject({
      behavior: 'allow',
      updatedInput: { plan: '# Plan\n\n1. Add the file' },
      updatedPermissions: [{ type: 'setMode', mode: 'acceptEdits', destination: 'session' }],
    });
    expect(session(h, id)).toMatchObject({ permissionMode: 'acceptEdits', phase: 'running' });
    expect(items(h, id).at(-1)).toMatchObject({ kind: 'notice', code: 'permission_mode', text: 'Permission mode: Accept edits' });

    // Claude Code confirming the switch does not add a second notice.
    query.emit({ type: 'system', subtype: 'status', status: null, permissionMode: 'acceptEdits' });
    query.emit(result([query.uuid(0)], { cost: 0.1, input: 1, output: 1 }));
    await waitFor(() => session(h, id).phase === 'completed', 'completion');
    expect(kinds(h, id).filter((kind) => kind === 'notice:permission_mode')).toHaveLength(1);
    // The mode an approved plan continues in is a choice like any other.
    expect(h.t.ctx.db.projects.require(h.project.id).defaultPermissionMode).toBe('plan');
  });

  it('continues an approved plan in the chosen mode, and rejects with feedback', async () => {
    const h = await boot();
    const { id, query } = await startTurn(h, { permissionMode: 'plan' });
    query.emit(init({ permissionMode: 'plan' }));

    const rejected = ask(query, 'ExitPlanMode', { plan: 'v1' });
    const first = await waitFor(() => h.manager.pendingRequests()[0], 'the plan');
    await h.t.call('POST', `/api/sessions/${id}/requests/${first.id}`, { kind: 'plan', decision: 'reject', feedback: 'Add tests first.' });
    expect(await rejected.promise).toMatchObject({ behavior: 'deny', message: 'The user did not approve the plan and said: Add tests first.' });
    expect(session(h, id).permissionMode).toBe('plan');

    const approved = ask(query, 'ExitPlanMode', { plan: 'v2' });
    const second = await waitFor(() => h.manager.pendingRequests()[0], 'the second plan');
    await h.t.call('POST', `/api/sessions/${id}/requests/${second.id}`, { kind: 'plan', decision: 'approve', permissionMode: 'default' });
    expect(await approved.promise).toMatchObject({ updatedPermissions: [{ type: 'setMode', mode: 'default', destination: 'session' }] });
    expect(session(h, id).permissionMode).toBe('default');
  });

  it('approves a plan into bypass: the process runs on with edits accepted and nothing is asked again', async () => {
    const h = await boot();
    const { id, query } = await startTurn(h, { permissionMode: 'plan' });
    query.emit(init({ permissionMode: 'plan' }));
    const pending = ask(query, 'ExitPlanMode', { plan: 'go' });
    const request = await waitFor(() => h.manager.pendingRequests()[0], 'the plan');
    await h.t.call('POST', `/api/sessions/${id}/requests/${request.id}`, { kind: 'plan', decision: 'approve', permissionMode: 'bypassPermissions' });
    expect(await pending.promise).toMatchObject({ updatedPermissions: [{ type: 'setMode', mode: 'acceptEdits', destination: 'session' }] });
    expect(session(h, id).permissionMode).toBe('bypassPermissions');

    // The process cannot be in bypass yet, so Pod answers the calls it would ask about.
    expect(await ask(query, 'Bash', { command: 'npm test' }).promise).toMatchObject({ behavior: 'allow' });
    expect(h.manager.pendingRequests()).toEqual([]);

    query.emit({ type: 'system', subtype: 'status', status: null, permissionMode: 'acceptEdits' });
    query.emit(result([query.uuid(0)], { cost: 0.1, input: 1, output: 1 }));
    await waitFor(() => session(h, id).phase === 'completed', 'completion');
    expect(session(h, id).permissionMode).toBe('bypassPermissions');
    // The process is replaced so the next turn can start in bypass.
    expect(query.closed).toBe(true);
    await h.t.call('POST', `/api/sessions/${id}/messages`, { text: 'Next' });
    await waitFor(() => h.queries.length === 2, 'a new process');
    expect(h.queries[1]?.opts).toMatchObject({ permissionMode: 'bypassPermissions', resume: 'claude-session-1' });
  });

  it('lets the open call through the moment bypass is picked, and asks nothing more this turn', async () => {
    const h = await boot();
    const { id, query } = await startTurn(h);
    const pending = ask(query, 'Bash', { command: 'rm -rf build' });
    await waitFor(() => h.manager.pendingRequests()[0], 'the request');

    await h.t.call('PATCH', `/api/sessions/${id}`, { permissionMode: 'bypassPermissions' });
    expect(await pending.promise).toMatchObject({ behavior: 'allow', updatedInput: { command: 'rm -rf build' } });
    expect(h.manager.pendingRequests()).toEqual([]);
    expect(session(h, id)).toMatchObject({ permissionMode: 'bypassPermissions', phase: 'running' });
    // The process is still the one that launched in the old mode, so the next call comes here too.
    expect(await ask(query, 'Edit', { file_path: 'a.ts' }).promise).toMatchObject({ behavior: 'allow' });

    // A question is for the user whatever the mode says.
    ask(query, 'AskUserQuestion', { questions: [{ question: 'Which one?', header: 'Pick', options: [] }] });
    expect(await waitFor(() => h.manager.pendingRequests()[0], 'the question')).toMatchObject({ kind: 'question' });
  });

  it('closes the request when Claude Code withdraws it', async () => {
    const h = await boot();
    const { id, query } = await startTurn(h);
    const pending = ask(query, 'Bash', { command: 'ls' });
    const request = await waitFor(() => h.manager.pendingRequests()[0], 'the request');
    pending.controller.abort();
    expect(await pending.promise).toMatchObject({ behavior: 'deny' });
    expect(h.manager.pendingRequests()).toEqual([]);
    expect(h.events).toContainEqual({ type: 'request.close', sessionId: id, id: request.id });
    expect(session(h, id)).toMatchObject({ phase: 'running', pendingRequestCount: 0 });
  });

  it('names the subagent that asked', async () => {
    const h = await boot();
    const { query } = await startTurn(h);
    query.emit(init());
    query.emit(toolUse('tu_agent', 'Task', { description: 'Audit the tests', prompt: 'p' }));
    await waitFor(() => h.manager.pendingRequests().length === 0 && h.queries.length === 1, 'idle');
    await new Promise((resolve) => setTimeout(resolve, 20));
    ask(query, 'Bash', { command: 'npm test' }, { agentID: 'agent-1' });
    const request = await waitFor(() => h.manager.pendingRequests()[0], 'the request');
    expect(request).toMatchObject({ kind: 'permission', agentLabel: 'Agent: Audit the tests' });
  });
});

describe('updating sessions', () => {
  it('renames, pins, archives and labels with last-write-wins', async () => {
    const h = await boot();
    const created = await createSession(h);
    const patch = (body: unknown) => h.t.call<Session>('PATCH', `/api/sessions/${created.id}`, body);

    expect((await patch({ title: ' Renamed ', pinned: true, archived: true })).body).toMatchObject({
      title: 'Renamed',
      titleSource: 'user',
      pinned: true,
      archived: true,
    });
    expect((await patch({ title: '   ' })).status).toBe(400);

    const stamp = Date.now() - 10_000;
    expect((await patch({ label: 'red', labelUpdatedAt: stamp })).body).toMatchObject({ label: 'red', labelUpdatedAt: stamp });
    // An older write from another device loses and still gets the current session back.
    const stale = await patch({ label: 'blue', labelUpdatedAt: stamp - 5 });
    expect(stale.status).toBe(200);
    expect(stale.body).toMatchObject({ label: 'red', labelUpdatedAt: stamp });
    // Clearing keeps the stamp, so an older "set" cannot bring the label back.
    expect((await patch({ label: null, labelUpdatedAt: stamp + 100 })).body).toMatchObject({ label: null, labelUpdatedAt: stamp + 100 });
    expect((await patch({ label: 'green', labelUpdatedAt: stamp + 50 })).body).toMatchObject({ label: null, labelUpdatedAt: stamp + 100 });
    expect((await patch({ label: 'green', labelUpdatedAt: stamp + 200 })).body).toMatchObject({ label: 'green' });
    expect((await patch({ label: 'mauve', labelUpdatedAt: stamp + 300 })).status).toBe(400);
    expect((await h.t.call('PATCH', '/api/sessions/ses_nope', { pinned: true })).status).toBe(404);
  });

  it('applies model, effort and mode to the live process and remembers them for the project', async () => {
    const h = await boot();
    const { id, query } = await startTurn(h);
    query.emit(init());
    const res = await h.t.call<Session>('PATCH', `/api/sessions/${id}`, { model: 'opus', effort: 'max', permissionMode: 'acceptEdits' });
    expect(res.body).toMatchObject({ model: 'opus', effort: 'max', permissionMode: 'acceptEdits' });
    expect(query.models).toEqual(['opus']);
    expect(query.efforts).toEqual(['max']);
    expect(query.modes).toEqual(['acceptEdits']);
    expect(h.t.ctx.db.projects.require(h.project.id)).toMatchObject({
      defaultModel: 'opus',
      defaultEffort: 'max',
      defaultPermissionMode: 'acceptEdits',
    });
    expect(items(h, id).at(-1)).toMatchObject({ kind: 'notice', code: 'permission_mode', text: 'Permission mode: Accept edits' });
  });

  it('only changes the record when no process is running', async () => {
    const h = await boot();
    const created = await createSession(h);
    const res = await h.t.call<Session>('PATCH', `/api/sessions/${created.id}`, { permissionMode: 'plan', model: 'haiku' });
    expect(res.body).toMatchObject({ permissionMode: 'plan', model: 'haiku' });
    expect(h.queries).toHaveLength(0);
    expect(items(h, created.id)).toHaveLength(0);
  });

  it('restarts an idle process to enter bypass, without remembering bypass', async () => {
    const h = await boot();
    const { id, query } = await startTurn(h);
    query.emit(init());
    query.emit(result([query.uuid(0)], { cost: 0.1, input: 1, output: 1 }));
    await waitFor(() => session(h, id).phase === 'completed', 'completion');

    const res = await h.t.call<Session>('PATCH', `/api/sessions/${id}`, { permissionMode: 'bypassPermissions' });
    expect(res.body.permissionMode).toBe('bypassPermissions');
    expect(query.closed).toBe(true);
    expect(query.modes).toEqual([]);
    expect(h.t.ctx.db.projects.require(h.project.id).defaultPermissionMode).toBeNull();
  });
});

describe('process lifetime', () => {
  it('closes an idle process and resumes the conversation on the next message', async () => {
    const h = await boot({ idleMs: 30 });
    const { id, query } = await startTurn(h);
    query.emit(init());
    query.emit(result([query.uuid(0)], { cost: 0.5, input: 1000, output: 200 }));
    await waitFor(() => session(h, id).phase === 'completed', 'completion');

    h.manager.sweep();
    expect(query.closed).toBe(false);
    await new Promise((resolve) => setTimeout(resolve, 60));
    h.manager.sweep();
    expect(query.closed).toBe(true);
    // Closing an idle process is invisible: no notice, no phase change.
    expect(session(h, id).phase).toBe('completed');
    expect(kinds(h, id)).toEqual(['user', 'notice:init', 'result']);

    await h.t.call('POST', `/api/sessions/${id}/messages`, { text: 'What was the code word?' });
    await waitFor(() => h.queries.length === 2, 'a new process');
    const next = h.queries[1] as FakeQuery;
    expect(next.opts.resume).toBe('claude-session-1');
    await waitFor(() => next.received.length === 1, 'the message');

    next.emit(init());
    // A resumed process that starts counting from zero is charged in full.
    next.emit(result([next.uuid(0)], { cost: 0.2, input: 300, output: 50 }));
    await waitFor(() => session(h, id).usage.turns === 2, 'the second turn');
    expect(session(h, id).usage.inputTokens).toBe(1300);
    expect(session(h, id).usage.costUsd).toBeCloseTo(0.7);
    expect(session(h, id).claudeSessionId).toBe('claude-session-1');
    expect(items(h, id).filter((item) => item.kind === 'notice' && item.code === 'init').at(-1)).toMatchObject({
      text: expect.stringMatching(/^Resumed in Claude Code/),
    });
  });

  it('keeps a process that is working, waiting or has messages in flight', async () => {
    const h = await boot({ idleMs: 10 });
    const { query } = await startTurn(h);
    await new Promise((resolve) => setTimeout(resolve, 30));
    h.manager.sweep();
    expect(query.closed).toBe(false);
  });

  it('starts a new conversation when the old one cannot be resumed', async () => {
    const h = await boot();
    const created = await createSession(h);
    h.t.ctx.db.sessions.update(created.id, { claudeSessionId: 'gone-session' });
    await h.t.call('POST', `/api/sessions/${created.id}/messages`, { text: 'Hello again' });
    const first = await waitFor(() => h.queries[0], 'a process');
    await waitFor(() => first.received.length === 1, 'the message');
    expect(first.opts.resume).toBe('gone-session');

    first.emit(
      result([], { cost: 0, input: 0, output: 0 }, {
        subtype: 'error_during_execution',
        is_error: true,
        errors: ['No conversation found with session ID: gone-session'],
        user_message_uuid: undefined,
        user_message_uuids: undefined,
        terminal_reason: undefined,
        modelUsage: {},
      }),
    );
    first.die(new Error('Claude Code returned an error result: No conversation found with session ID: gone-session'));

    const second = await waitFor(() => h.queries[1], 'a fresh process');
    expect(second.opts.resume).toBeNull();
    await waitFor(() => second.received.length === 1, 'the message again');
    expect(second.text(0)).toBe('Hello again');
    expect(session(h, created.id)).toMatchObject({ phase: 'running', claudeSessionId: null });
    expect(items(h, created.id).some((item) => item.kind === 'result')).toBe(false);
    expect(items(h, created.id).at(-1)).toMatchObject({ kind: 'notice', level: 'warn' });

    second.emit(init({ session_id: 'claude-session-2' }));
    second.emit(result([second.uuid(0)], { cost: 0.1, input: 1, output: 1 }));
    await waitFor(() => session(h, created.id).phase === 'completed', 'completion');
    expect(session(h, created.id).claudeSessionId).toBe('claude-session-2');
  });

  it('marks sessions that were live before a restart as failed', async () => {
    const h = await boot();
    const running = await createSession(h);
    const waiting = await createSession(h);
    const done = await createSession(h);
    h.t.ctx.db.sessions.update(running.id, { phase: 'running', activity: 'Run npm test', subagentCount: 2 });
    h.t.ctx.db.sessions.update(waiting.id, { phase: 'waiting', pendingRequestCount: 1 });
    h.t.ctx.db.sessions.update(done.id, { phase: 'completed', activity: 'stale' });

    // What the module does while it registers, before the server takes its first request.
    h.manager.recover();

    for (const id of [running.id, waiting.id]) {
      expect(session(h, id)).toMatchObject({
        phase: 'error',
        lastError: 'Interrupted by a restart',
        activity: null,
        subagentCount: 0,
        pendingRequestCount: 0,
        transcriptLength: 1,
      });
      expect(items(h, id)).toEqual([
        expect.objectContaining({ kind: 'notice', level: 'error', code: 'interrupted', text: 'Interrupted by a restart' }),
      ]);
    }
    expect(session(h, done.id)).toMatchObject({ phase: 'completed', activity: null });
    expect(items(h, done.id)).toHaveLength(0);
  });

  it('offers a retry for a turn that a restart cut off', async () => {
    const h = await boot();
    const { id } = await createSession(h);
    h.t.ctx.db.transcripts.append(id, { id: 'itm_cut', ts: 1, kind: 'user', text: 'Try this', attachments: [] });
    h.t.ctx.db.sessions.update(id, { phase: 'running' });
    h.manager.recover();

    expect((await h.t.call('POST', `/api/sessions/${id}/retry`)).body).toEqual({ ok: true });
    expect(session(h, id)).toMatchObject({ phase: 'running', lastError: null });
  });

  it('does not call an Antigravity conversation failed because Pod restarted', async () => {
    const h = await boot();
    const { id } = await createSession(h);
    h.t.ctx.db.sessions.update(id, { engine: 'antigravity', phase: 'running' });
    h.manager.recover();
    expect(session(h, id)).toMatchObject({ phase: 'idle', lastError: null });
  });

  it('leaves a session with a process of this run alone when it recovers', async () => {
    const h = await boot();
    const turn = await startTurn(h);
    h.manager.recover();
    h.manager.start();
    expect(session(h, turn.id).phase).toBe('running');
    expect(items(h, turn.id).some((item) => item.kind === 'notice' && item.code === 'interrupted')).toBe(false);
    expect(turn.query.closed).toBe(false);
  });

  it('waits on shutdown until the closed processes have ended', async () => {
    const h = await boot();
    const turn = await startTurn(h);
    turn.query.lingerOnClose = true;

    let stopped = false;
    const stopping = h.manager.stop().then(() => (stopped = true));
    expect(turn.query.closed).toBe(true);
    await new Promise((resolve) => setTimeout(resolve, 50));
    expect(stopped).toBe(false);

    // Output of a process that is on its way out is ignored.
    for (const message of textStream('Too late')) turn.query.emit(message);
    turn.query.exit();
    await stopping;
    expect(stopped).toBe(true);
    expect(items(h, turn.id).some((item) => item.kind === 'assistant')).toBe(false);
  });

  it('keeps the requests of a new process when the old one ends late', async () => {
    const h = await boot();
    const { id, query: first } = await startTurn(h);
    const created = { id };
    first.emit(init());
    first.emit(result([first.uuid(0)], { cost: 0.1, input: 1, output: 1 }));
    await waitFor(() => session(h, created.id).phase === 'completed', 'completion');

    first.lingerOnClose = true;
    await h.t.ctx.services.sessions.shutdown(created.id);
    expect(first.closed).toBe(true);

    expect((await h.t.call('POST', `/api/sessions/${created.id}/messages`, { text: 'Second' })).status).toBe(200);
    const second = await waitFor(() => h.queries[1], 'a new process');
    const asked = ask(second, 'Bash', { command: 'ls' }).promise;
    await waitFor(() => h.manager.pendingRequests().length === 1, 'the request');

    first.exit();
    await new Promise((resolve) => setTimeout(resolve, 30));
    expect(h.manager.pendingRequests()).toHaveLength(1);
    expect(session(h, created.id).phase).toBe('waiting');

    const request = h.manager.pendingRequests()[0]!;
    await h.t.call('POST', `/api/sessions/${created.id}/requests/${request.id}`, { kind: 'permission', decision: 'allow' });
    expect(await asked).toMatchObject({ behavior: 'allow' });
  });

  it('stops every process on shutdown and on delete', async () => {
    const h = await boot();
    const a = await startTurn(h);
    const b = await startTurn(h);
    b.query.emit(init());
    await waitFor(() => items(h, b.id).length === 2, 'the transcript');

    expect((await h.t.call('DELETE', `/api/sessions/${b.id}`)).body).toEqual({ ok: true });
    expect(b.query.closed).toBe(true);
    expect(h.t.ctx.db.sessions.get(b.id)).toBeUndefined();
    expect(fs.existsSync(path.join(h.t.dataDir, 'transcripts', `${b.id}.jsonl`))).toBe(false);
    expect(h.events).toContainEqual({ type: 'session.remove', id: b.id });

    await h.t.ctx.services.sessions.shutdown(a.id);
    expect(a.query.closed).toBe(true);
    expect(session(h, a.id)).toMatchObject({ phase: 'idle', activity: null });

    const c = await startTurn(h);
    await h.manager.stop();
    expect(c.query.closed).toBe(true);
  });
});

describe('importing and the catalog', () => {
  it('adopts a conversation from disk with its history', async () => {
    const h = await boot();
    h.conversations.push({
      sessionId: 'aaaaaaaa-1111-4222-8333-444444444444',
      summary: 'Code word PELICAN',
      lastModified: 2000,
      cwd: h.project.path,
      firstPrompt: 'Remember the code word PELICAN',
      messages: [
        { type: 'user', message: { role: 'user', content: 'Remember the code word PELICAN' } },
        { type: 'assistant', message: { role: 'assistant', content: [{ type: 'text', text: 'I will remember **PELICAN**.' }] } },
      ],
    });
    h.conversations.push({ sessionId: 'bbbbbbbb-1111-4222-8333-444444444444', summary: 'Older', lastModified: 1000, cwd: h.project.path, messages: [] });

    const before = await h.t.call<ImportableSession[]>('GET', `/api/claude/importable?projectId=${h.project.id}`);
    expect(before.body.map((entry) => entry.summary)).toEqual(['Code word PELICAN', 'Older']);
    expect(before.body[0]).toMatchObject({ cwd: h.project.path, firstPrompt: 'Remember the code word PELICAN', gitBranch: null });

    const adopted = await createSession(h, { resumeClaudeSessionId: 'aaaaaaaa-1111-4222-8333-444444444444' });
    expect(adopted).toMatchObject({
      origin: 'imported',
      claudeSessionId: 'aaaaaaaa-1111-4222-8333-444444444444',
      title: 'Code word PELICAN',
      phase: 'idle',
      lastAnswerPreview: 'I will remember PELICAN.',
      transcriptLength: 3,
      // The conversation keeps its own age.
      updatedAt: 2000,
      createdAt: 2000,
    });
    expect(kinds(h, adopted.id)).toEqual(['user', 'assistant', 'notice:init']);
    expect(h.queries).toHaveLength(0);

    const after = await h.t.call<ImportableSession[]>('GET', `/api/claude/importable?projectId=${h.project.id}`);
    expect(after.body.map((entry) => entry.summary)).toEqual(['Older']);
    const again = await h.t.call('POST', '/api/sessions', { projectId: h.project.id, resumeClaudeSessionId: 'aaaaaaaa-1111-4222-8333-444444444444' });
    expect(again.status).toBe(409);
    expect((await h.t.call('GET', '/api/claude/importable')).status).toBe(400);

    // The first message resumes that conversation.
    await h.t.call('POST', `/api/sessions/${adopted.id}/messages`, { text: 'What was the code word?' });
    const query = await waitFor(() => h.queries[0], 'a process');
    expect(query.opts.resume).toBe('aaaaaaaa-1111-4222-8333-444444444444');
  });

  it('serves the transcript in pages', async () => {
    const h = await boot();
    const created = await createSession(h);
    for (let i = 0; i < 5; i++) {
      h.t.ctx.db.transcripts.append(created.id, { id: `itm_${i}`, ts: i, kind: 'notice', level: 'info', code: 'init', text: `n${i}` });
    }
    const page = await h.t.call<TranscriptPage>('GET', `/api/sessions/${created.id}/transcript?limit=2`);
    expect(page.body).toMatchObject({ sessionId: created.id, lastSeq: 5, hasMoreBefore: true });
    expect(page.body.items.map((item) => item.seq)).toEqual([4, 5]);
    const earlier = await h.t.call<TranscriptPage>('GET', `/api/sessions/${created.id}/transcript?limit=2&before=4`);
    expect(earlier.body.items.map((item) => item.seq)).toEqual([2, 3]);
    expect((await h.t.call('GET', `/api/sessions/${created.id}/transcript?limit=0`)).status).toBe(400);
    expect((await h.t.call('GET', '/api/sessions/ses_nope/transcript')).status).toBe(404);
  });

  it('reads the plan limits on request and tells every client', async () => {
    const h = await boot();
    h.limits.next = {
      five_hour: { utilization: 11, utilization_precise: 10.5, resets_at: '2099-01-01T05:00:00Z' },
      seven_day: { utilization: 100, utilization_precise: 99.9, resets_at: null },
    };
    const res = await h.t.call<AccountInfo>('POST', '/api/claude/limits/refresh');
    expect(res.status).toBe(200);
    expect(res.body.rateLimit).toMatchObject({
      status: 'allowed',
      utilization: 1,
      fiveHour: { utilization: 0.105, resetsAt: Date.parse('2099-01-01T05:00:00Z') },
      sevenDay: { utilization: 1, resetsAt: null },
    });
    expect(h.events.some((event) => event.type === 'account' && event.account?.rateLimit?.fiveHour?.utilization === 0.105)).toBe(true);
  });

  it('keeps a refusal from the last request until its window resets', () => {
    const now = 1_700_000_000_000;
    const refused = toRateLimit({ status: 'rejected', rateLimitType: 'five_hour', resetsAt: now / 1000 + 60 }, now);
    const limits: PlanLimits = { five_hour: { utilization: 100, resets_at: null } };
    expect(limitsToRateLimit(limits, refused, now)).toMatchObject({ status: 'rejected', limitType: 'five_hour' });
    expect(limitsToRateLimit(limits, refused, now + 120_000)).toMatchObject({ status: 'allowed', limitType: null });
  });

  it('keeps the last numbers when the limits cannot be read', async () => {
    const h = await boot();
    h.limits.next = { five_hour: { utilization: 20, resets_at: null } };
    await h.t.call('POST', '/api/claude/limits/refresh');
    h.limits.error = new Error('offline');
    expect((await h.t.call('POST', '/api/claude/limits/refresh')).status).toBeGreaterThanOrEqual(500);
    expect(h.manager.account()?.rateLimit?.fiveHour?.utilization).toBe(0.2);
  });

  it('refreshes stale limits in the background only while a client is connected', async () => {
    const h = await boot();
    h.limits.next = { five_hour: { utilization: 20, resets_at: null } };
    h.manager.catalog.refreshStaleLimits();
    expect(h.limits.count).toBe(0);

    const watching = vi.spyOn(h.t.ctx.bus, 'clientCount', 'get').mockReturnValue(1);
    h.manager.catalog.refreshStaleLimits();
    await waitFor(() => h.manager.account()?.rateLimit?.fiveHour?.utilization === 0.2, 'the limits');
    h.manager.catalog.refreshStaleLimits();
    expect(h.limits.count).toBe(1);
    h.manager.catalog.refreshStaleLimits(Date.now() + 6 * 60_000);
    await waitFor(() => h.limits.count === 2, 'the second read');
    watching.mockRestore();
  });

  it('lists models from a probe, then from a live process, with a cache on disk', async () => {
    const h = await boot();
    const first = await h.t.call<ModelInfo[]>('GET', '/api/claude/models');
    expect(first.body).toEqual([{ id: 'default', displayName: 'Default (probe)', efforts: ['low'], isDefault: true }]);
    expect(h.probes.count).toBe(1);
    const account = await h.t.call<AccountInfo>('GET', '/api/claude/account');
    expect(account.body).toMatchObject({ email: 'probe@example.com', subscriptionType: 'Pro', authSource: 'subscription', rateLimit: null });
    expect(h.probes.count).toBe(1);
    await waitFor(() => fs.existsSync(path.join(h.t.dataDir, 'models-cache.json')), 'the model cache');

    const { query } = await startTurn(h);
    query.emit(init());
    await waitFor(() => h.manager.account()?.email === 'dev@example.com', 'the live account');
    const live = await h.t.call<ModelInfo[]>('GET', '/api/claude/models');
    expect(live.body.map((model) => model.displayName)).toEqual(['Default (live)', 'Haiku']);
    expect(live.body[1]).toEqual({ id: 'haiku', displayName: 'Haiku', description: 'Fast', efforts: [] });

    const commands = await h.t.call<SlashCommandInfo[]>('GET', `/api/claude/commands?workspaceId=${h.workspace.id}`);
    expect(commands.body).toEqual([
      { name: 'compact', description: 'Compact the conversation', source: 'builtin' },
      { name: 'ship', description: 'Ship it (user)', argumentHint: '<branch>', source: 'user' },
    ]);
  });

  it('falls back to static models and to commands found on disk', async () => {
    const h = await boot();
    h.claude.found = false;
    const models = await h.t.call<ModelInfo[]>('GET', '/api/claude/models');
    expect(models.body.map((model) => model.id)).toEqual(['default', 'opus', 'sonnet', 'haiku']);
    expect(models.body[0]).toMatchObject({ displayName: 'Default', isDefault: true });
    expect((await h.t.call<AccountInfo>('GET', '/api/claude/account')).body).toEqual({
      email: null,
      organization: null,
      subscriptionType: null,
      authSource: null,
      rateLimit: null,
    });
    expect(h.t.ctx.services.sessions.account()).toBeNull();

    const write = (root: string, file: string, text: string) => {
      fs.mkdirSync(path.dirname(path.join(root, file)), { recursive: true });
      fs.writeFileSync(path.join(root, file), text);
    };
    write(h.home, '.claude/commands/ship.md', '---\ndescription: Ship the branch\nargument-hint: <branch>\n---\nDo it.\n');
    write(h.home, '.claude/skills/charts/SKILL.md', '---\nname: charts\ndescription: Draw charts\n---\n# Charts\n');
    write(h.project.path, '.claude/commands/lint.md', 'Run the linter and fix what it finds.\n');

    const commands = await h.t.call<SlashCommandInfo[]>('GET', `/api/claude/commands?workspaceId=${h.workspace.id}`);
    expect(commands.body).toEqual([
      { name: 'charts', description: 'Draw charts', source: 'skill' },
      { name: 'lint', description: 'Run the linter and fix what it finds.', source: 'project' },
      { name: 'ship', description: 'Ship the branch', argumentHint: '<branch>', source: 'user' },
    ]);
    const userOnly = await h.t.call<SlashCommandInfo[]>('GET', '/api/claude/commands');
    expect(userOnly.body.map((command) => command.name)).toEqual(['charts', 'ship']);
    expect((await h.t.call('GET', '/api/claude/commands?workspaceId=wsp_nope')).status).toBe(404);
  });

  it('reports what the workspace loads, from disk and then from the live process', async () => {
    const h = await boot();
    const write = (root: string, file: string, text: string) => {
      fs.mkdirSync(path.dirname(path.join(root, file)), { recursive: true });
      fs.writeFileSync(path.join(root, file), text);
    };
    write(h.home, '.claude/skills/dataviz/SKILL.md', '---\nname: dataviz\ndescription: Draws charts\n---\n');
    write(h.home, '.claude/settings.json', JSON.stringify({ hooks: { Stop: [{ hooks: [{ type: 'command', command: 'say done' }] }] } }));
    write(h.project.path, '.mcp.json', JSON.stringify({ mcpServers: { srv: {} } }));

    const onDisk = await h.t.call<ClaudeEnvironment>('GET', `/api/claude/environment?workspaceId=${h.workspace.id}`);
    expect(onDisk.body.source).toBe('disk');
    expect(onDisk.body.workspaceId).toBe(h.workspace.id);
    expect(onDisk.body.skills).toEqual([{ name: 'dataviz', description: 'Draws charts', source: 'user' }]);
    expect(onDisk.body.mcpServers).toEqual([{ name: 'srv', status: 'configured', source: 'project' }]);
    expect(onDisk.body.hooks).toEqual([{ event: 'Stop', matcher: null, command: 'say done', source: 'user' }]);
    expect(onDisk.body.tools).toEqual([]);

    const { id, query } = await startTurn(h);
    query.emit(init());
    await waitFor(() => kinds(h, id).includes('notice:init'), 'the init notice');

    const live = await h.t.call<ClaudeEnvironment>('GET', `/api/claude/environment?workspaceId=${h.workspace.id}`);
    expect(live.body.source).toBe('live');
    expect(live.body.claudeVersion).toBe('9.9.9');
    expect(live.body.model).toBe('model-a');
    expect(live.body.tools).toEqual(['Bash', 'Read', 'Write', 'mcp__srv__tool']);
    expect(live.body.mcpServers).toEqual([
      { name: 'srv', status: 'connected', source: null },
      { name: 'down', status: 'failed', source: null },
    ]);
    expect(live.body.skills).toEqual([{ name: 'dataviz', description: 'Draws charts', source: 'user' }]);
    expect(live.body.plugins).toEqual([{ name: 'p', version: null }]);
    // The hooks and the memory files always come from the files on disk.
    expect(live.body.hooks).toHaveLength(1);
    expect((await h.t.call('GET', '/api/claude/environment?workspaceId=wsp_nope')).status).toBe(404);
  });

  it('runs a one-shot prompt on haiku by default', async () => {
    const h = await boot();
    expect(await h.t.ctx.services.sessions.oneShot({ cwd: h.project.path, prompt: 'Summarize' })).toBe('answer to: Summarize (haiku)');
    expect(await h.t.ctx.services.sessions.oneShot({ cwd: h.project.path, prompt: 'Summarize', model: 'sonnet' })).toBe(
      'answer to: Summarize (sonnet)',
    );
    h.claude.found = false;
    await expect(h.t.ctx.services.sessions.oneShot({ cwd: h.project.path, prompt: 'x' })).rejects.toMatchObject({ status: 409 });
  });

  it('marks everything read at once', async () => {
    const h = await boot();
    const a = await createSession(h);
    const b = await createSession(h);
    const c = await createSession(h);
    h.t.ctx.db.sessions.update(a.id, { phase: 'completed' });
    h.t.ctx.db.sessions.update(b.id, { phase: 'completed' });
    h.t.ctx.db.sessions.update(c.id, { phase: 'error' });
    expect((await h.t.call('POST', '/api/sessions/read-all')).body).toEqual({ ok: true });
    expect([a, b, c].map((entry) => session(h, entry.id).phase)).toEqual(['idle', 'idle', 'error']);
  });
});

// Keeps the request type import honest: a pending request is one of three kinds.
const _kinds: PendingRequest['kind'][] = ['permission', 'question', 'plan'];
void _kinds;

describe('the task list and the turn clock', () => {
  it('keeps the TodoWrite list of the main thread on the session and clears the clock when the turn ends', async () => {
    const h = await boot();
    const { id, query } = await startTurn(h);
    expect(session(h, id).turnStartedAt).toBeGreaterThan(0);
    expect(session(h, id).todos).toEqual([]);

    query.emit(init());
    query.emit(
      toolUse('tu_todo', 'TodoWrite', {
        todos: [
          { content: 'Read the code', status: 'completed', activeForm: 'Reading the code' },
          { content: 'Fix the bug', status: 'in_progress', activeForm: 'Fixing the bug' },
          { content: 'Run the tests', status: 'odd', activeForm: '' },
          { content: '   ', status: 'pending' },
        ],
      }),
    );
    await waitFor(() => session(h, id).todos?.length === 3, 'the task list');
    expect(session(h, id).todos).toEqual([
      { content: 'Read the code', status: 'completed', activeForm: 'Reading the code' },
      { content: 'Fix the bug', status: 'in_progress', activeForm: 'Fixing the bug' },
      { content: 'Run the tests', status: 'pending', activeForm: null },
    ]);

    // A subagent's list is its own business.
    query.emit(toolUse('tu_agent', 'Task', { description: 'Helper', prompt: 'p' }));
    query.emit(toolUse('tu_sub_todo', 'TodoWrite', { todos: [{ content: 'Sub task', status: 'pending' }] }, 'tu_agent'));
    query.emit(toolResult('tu_sub_todo', 'ok'));
    query.emit(toolResult('tu_agent', 'done'));
    query.emit(result([query.uuid(0)], { cost: 0.1, input: 10, output: 5 }));
    await waitFor(() => session(h, id).phase === 'completed', 'the turn to end');
    expect(session(h, id).todos).toHaveLength(3);
    expect(session(h, id).turnStartedAt).toBeNull();
  });

  it('exports the conversation as a Markdown document', async () => {
    const h = await boot();
    const { id, query } = await startTurn(h, { prompt: 'Say hello to the reader' });
    query.emit(init());
    query.emit(toolUse('tu_1', 'Bash', { command: 'npm test' }));
    query.emit(toolResult('tu_1', 'all green'));
    for (const message of textStream('Hello **reader**')) query.emit(message);
    query.emit(result([query.uuid(0)], { cost: 0.1, input: 10, output: 5 }));
    await waitFor(() => session(h, id).phase === 'completed', 'the turn to end');

    const res = await h.t.app.inject({
      method: 'GET',
      url: `/api/sessions/${id}/export`,
      headers: { host: '127.0.0.1', authorization: `Bearer ${h.t.ctx.auth.token}` },
    });
    expect(res.statusCode).toBe(200);
    expect(res.headers['content-type']).toContain('text/markdown');
    expect(res.headers['content-disposition']).toMatch(/^attachment; filename="say-hello-to-the-reader-\d{4}-\d{2}-\d{2}\.md"$/);
    expect(res.body).toContain('# Say hello to the reader');
    expect(res.body).toContain('## You');
    expect(res.body).toContain('Say hello to the reader');
    expect(res.body).toContain('- Run npm test');
    expect(res.body).toContain('## Claude');
    expect(res.body).toContain('Hello **reader**');
    expect(res.body).not.toContain('all green');
  });
});
