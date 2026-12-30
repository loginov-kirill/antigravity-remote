import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { AntigravityInfo, HostInfo, Project, QuestionRequest, ServerEvent, Session, Snapshot, TranscriptPage, Workspace } from '@pod/protocol';
import type { GitService } from '../src/core/context.ts';
import type { AntigravityBridge } from '../src/modules/antigravity/bridge.ts';
import { createAntigravityModule, managerOf } from '../src/modules/antigravity/index.ts';
import type { AntigravityPaths } from '../src/modules/antigravity/paths.ts';
import { createClaudeModule } from '../src/modules/claude/index.ts';
import type { ClaudeSdk } from '../src/modules/claude/types.ts';
import { createTestApp, type TestApp } from './helpers.ts';

// ---------------------------------------------------------------------------
// A stand-in for the Antigravity data folder and the running app
// ---------------------------------------------------------------------------

const CONV = 'c0000000-0000-4000-8000-000000000001';
const CONV_LIVE = 'c0000000-0000-4000-8000-000000000002';
const AG_PROJECT = 'p0000000-0000-4000-8000-000000000001';

interface Fixture {
  root: string;
  paths: AntigravityPaths;
  configDir: string;
  workspace: string;
  db: DatabaseSync;
}

function dbTime(ms: number): string {
  return new Date(ms).toISOString().replace('T', ' ').replace('Z', '+00:00');
}

function makeFixture(): Fixture {
  const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'pod-ag-')));
  const home = path.join(root, 'antigravity');
  const configDir = path.join(root, 'config');
  const workspace = path.join(root, 'work', 'app');
  fs.mkdirSync(path.join(home, 'brain'), { recursive: true });
  fs.mkdirSync(path.join(home, 'annotations'), { recursive: true });
  fs.mkdirSync(path.join(configDir, 'projects'), { recursive: true });
  fs.mkdirSync(workspace, { recursive: true });
  fs.writeFileSync(
    path.join(configDir, 'projects', `${AG_PROJECT}.json`),
    JSON.stringify({ id: AG_PROJECT, name: 'app', projectResources: { resources: [{ gitFolder: { folderUri: `file://${workspace}` } }] } }),
  );
  fs.writeFileSync(path.join(configDir, 'config.json'), JSON.stringify({ sidecars: {} }));
  const db = new DatabaseSync(path.join(home, 'conversation_summaries.db'));
  db.exec(
    'CREATE TABLE conversation_summaries (conversation_id text PRIMARY KEY, title text NOT NULL DEFAULT "", preview text NOT NULL DEFAULT "", ' +
      'step_count integer NOT NULL DEFAULT 0, last_modified_time datetime NOT NULL, workspace_uris text NOT NULL, status text NOT NULL DEFAULT "", ' +
      'source text NOT NULL DEFAULT "", project_id text NOT NULL DEFAULT "", agent_name text NOT NULL DEFAULT "", parent_conversation_id text NOT NULL DEFAULT "", ' +
      'nesting_depth integer NOT NULL DEFAULT 0, not_fully_idle numeric NOT NULL DEFAULT false, killed numeric NOT NULL DEFAULT false, ' +
      'last_user_input_time datetime NOT NULL, last_user_input_step_index integer NOT NULL DEFAULT -1)',
  );
  const paths: AntigravityPaths = {
    home,
    summariesDb: path.join(home, 'conversation_summaries.db'),
    brainDir: path.join(home, 'brain'),
    annotationsDir: path.join(home, 'annotations'),
    devToolsPortFiles: [path.join(root, 'DevToolsActivePort')],
  };
  return { root, paths, configDir, workspace, db };
}

interface RowInput {
  id: string;
  title?: string;
  preview?: string;
  stepCount: number;
  modifiedAt: number;
  userInputAt?: number;
  userInputStep?: number;
  workspace?: string | null;
  status?: string;
  notFullyIdle?: boolean;
  parentId?: string;
  depth?: number;
  projectId?: string;
}

function upsertRow(f: Fixture, row: RowInput): void {
  f.db
    .prepare(
      'INSERT OR REPLACE INTO conversation_summaries (conversation_id, title, preview, step_count, last_modified_time, workspace_uris, status, project_id, ' +
        'agent_name, parent_conversation_id, nesting_depth, not_fully_idle, killed, last_user_input_time, last_user_input_step_index) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
    )
    .run(
      row.id,
      row.title ?? '',
      row.preview ?? '',
      row.stepCount,
      dbTime(row.modifiedAt),
      row.workspace === null ? '' : JSON.stringify([`file://${row.workspace ?? f.workspace}`]),
      row.status ?? 'CASCADE_RUN_STATUS_IDLE',
      row.projectId ?? AG_PROJECT,
      row.parentId ? 'helper' : '',
      row.parentId ?? '',
      row.depth ?? 0,
      row.notFullyIdle ? 1 : 0,
      0,
      row.userInputAt ? dbTime(row.userInputAt) : '0001-01-01 00:00:00+00:00',
      row.userInputStep ?? -1,
    );
}

function writeTranscript(f: Fixture, conversationId: string, steps: unknown[]): void {
  const dir = path.join(f.paths.brainDir, conversationId, '.system_generated', 'logs');
  fs.mkdirSync(dir, { recursive: true });
  fs.writeFileSync(path.join(dir, 'transcript_full.jsonl'), steps.map((step) => JSON.stringify(step)).join('\n') + '\n');
}

/** Protobuf bytes for a `steps.step_payload`: strings and nested messages are length-delimited, numbers varints. */
function pb(...fields: [number, number | string | Buffer][]): Buffer {
  const varint = (value: number): number[] => (value < 128 ? [value] : [(value % 128) | 128, ...varint(Math.floor(value / 128))]);
  return Buffer.concat(
    fields.map(([number, value]) => {
      if (typeof value === 'number') return Buffer.from([...varint(number * 8), ...varint(value)]);
      const body = Buffer.from(value as string);
      return Buffer.concat([Buffer.from([...varint(number * 8 + 2), ...varint(body.length)]), body]);
    }),
  );
}

/** The conversation's own database, holding the error the app leaves out of the transcript file. */
function writeStoreError(f: Fixture, conversationId: string, index: number, at: number, resetsAt: string): string {
  const dir = path.join(f.paths.home, 'conversations');
  fs.mkdirSync(dir, { recursive: true });
  const file = path.join(dir, `${conversationId}.db`);
  const db = new DatabaseSync(file);
  db.exec('PRAGMA journal_mode = WAL; CREATE TABLE steps (idx integer PRIMARY KEY, step_type integer, step_payload blob)');
  const details = JSON.stringify({ reason: 'QUOTA_EXHAUSTED', metadata: { model: 'gemini-helium-medium', quotaResetTimeStamp: resetsAt } });
  const error = pb([1, 'Individual quota reached. Resets in 1h23m42s.'], [7, 429], [10, details]);
  db.prepare('INSERT INTO steps VALUES (?, 17, ?)').run(
    index,
    pb([1, 17], [5, pb([1, pb([1, Math.floor(at / 1000)])])], [24, pb([3, error])]),
  );
  db.close();
  return dir;
}

const T0 = Date.parse('2026-12-25T06:44:38Z');

const userStep = (index: number, text: string, at = T0) => ({
  step_index: index,
  source: 'USER_EXPLICIT',
  type: 'USER_INPUT',
  status: 'DONE',
  created_at: new Date(at).toISOString(),
  content: `<USER_REQUEST>\n${text}\n</USER_REQUEST>`,
});
const plannerStep = (index: number, extra: Record<string, unknown>, at = T0 + 2000) => ({
  step_index: index,
  source: 'MODEL',
  type: 'PLANNER_RESPONSE',
  status: 'DONE',
  created_at: new Date(at).toISOString(),
  input_tokens: 100,
  cache_read_tokens: 0,
  output_tokens: 10,
  ...extra,
});
const resultStep = (index: number, content: string, at = T0 + 4000) => ({
  step_index: index,
  source: 'MODEL',
  type: 'GENERIC',
  status: 'DONE',
  created_at: new Date(at).toISOString(),
  content: `Created At: x\nCompleted At: y\n${content}`,
});

class FakeBridge implements AntigravityBridge {
  running = true;
  sent: Parameters<AntigravityBridge['sendMessage']>[0][] = [];
  created: Parameters<AntigravityBridge['createConversation']>[0][] = [];
  answered: Parameters<AntigravityBridge['answerQuestion']>[0][] = [];
  stopped: string[] = [];
  retried: string[] = [];
  read: string[][] = [];
  nextConversationId = 'c0000000-0000-4000-8000-00000000new1';

  async probe() {
    return this.running ? { running: true, problem: null } : { running: false, problem: 'Antigravity is not running' };
  }
  async sendMessage(opts: Parameters<AntigravityBridge['sendMessage']>[0]) {
    this.sent.push(opts);
  }
  async createConversation(opts: Parameters<AntigravityBridge['createConversation']>[0]) {
    this.created.push(opts);
    return this.nextConversationId;
  }
  async answerQuestion(opts: Parameters<AntigravityBridge['answerQuestion']>[0]) {
    this.answered.push(opts);
  }
  async stop(conversationId: string) {
    this.stopped.push(conversationId);
  }
  async retry(conversationId: string) {
    this.retried.push(conversationId);
  }
  async sendQueuedNow() {}
  async open() {}
  async selectModel() {}
  async models() {
    return [{ id: 'Gemini 4 Carbon', displayName: 'Gemini 4 Carbon', efforts: ['low' as const, 'high' as const] }];
  }
  async markRead(ids: string[]) {
    this.read.push(ids);
    return true;
  }
  async setArchived() {
    return true;
  }
  async setPinned() {
    return true;
  }
}

// ---------------------------------------------------------------------------
// Booting Pod with the fixture
// ---------------------------------------------------------------------------

let t: TestApp | null = null;
const fixtures: Fixture[] = [];

afterEach(async () => {
  await t?.close();
  t = null;
  for (const f of fixtures.splice(0)) {
    f.db.close();
    fs.rmSync(f.root, { recursive: true, force: true });
  }
});

/** The Claude module with an SDK that is never reached: these tests only route through it. */
function claudeStub() {
  const sdk = {
    start: () => {
      throw new Error('not in this test');
    },
    oneShot: async () => '',
    probe: async () => ({ models: [], account: null }),
    planLimits: async () => null,
    listSessions: async () => [],
    sessionInfo: async () => undefined,
    sessionMessages: async () => [],
  } as unknown as ClaudeSdk;
  return createClaudeModule({ sdk, detectClaude: async () => ({ found: false, path: null, version: null, signedIn: null }) });
}

async function boot(bridge = new FakeBridge(), now?: () => number) {
  const f = makeFixture();
  fixtures.push(f);
  const module = createAntigravityModule({ paths: f.paths, configDir: f.configDir, bridge, watch: false, ...(now ? { now } : {}) });
  const app = await createTestApp([claudeStub(), module]);
  t = app;

  // The projects and git modules are stood in for.
  let counter = 0;
  const projects = new Map<string, Project>();
  const makeProject = (dir: string, isChats: boolean): Project => {
    const existing = [...projects.values()].find((p) => (isChats ? p.isChats : p.path === dir && !p.isChats));
    if (existing) return existing;
    const nowMs = Date.now();
    const project: Project = {
      id: `prj_${++counter}`,
      name: isChats ? 'Chats' : path.basename(dir),
      path: dir,
      isGitRepo: false,
      defaultBranch: null,
      createdAt: nowMs,
      lastActivityAt: nowMs,
      collapsed: false,
      showAll: false,
      defaultModel: null,
      defaultEffort: null,
      defaultPermissionMode: null,
      isAutomation: false,
      isChats,
      setupScript: null,
      checkCommand: null,
      copyOnCreate: [],
    } as Project;
    projects.set(project.id, project);
    app.ctx.db.projects.upsert(project);
    return project;
  };
  const mainOf = (projectId: string): Workspace => {
    const found = app.ctx.db.workspaces.find((w) => w.projectId === projectId && w.kind === 'main');
    if (found) return found;
    const project = app.ctx.db.projects.require(projectId);
    return app.ctx.db.workspaces.upsert({
      id: `wsp_${projectId}`,
      projectId,
      name: 'main',
      kind: 'main',
      path: project.path,
      branch: null,
      baseBranch: null,
      createdAt: Date.now(),
      archivedAt: null,
      git: null,
      setup: { state: 'none' },
    });
  };
  app.ctx.services.worktrees = {
    ensureMainWorkspace: async (projectId) => mainOf(projectId),
    ensureChatsProject: async () => makeProject(os.homedir(), true),
    ensureProject: async (dir) => makeProject(dir, false),
    createWorkspace: async () => {
      throw new Error('not in this test');
    },
    removeWorkspace: async () => {},
  };
  app.ctx.services.git = { refreshSummary: vi.fn(async () => {}) } as unknown as GitService;

  const events: ServerEvent[] = [];
  app.ctx.bus.on((event) => events.push(event));
  const manager = managerOf(app.ctx)!;
  return { app, f, bridge, manager, events };
}

const agSessions = (app: TestApp) => app.ctx.db.sessions.filter((s) => s.engine === 'antigravity');

// ---------------------------------------------------------------------------

describe('antigravity mirror', () => {
  it('reads the quota windows on request and keeps them through a missed call', async () => {
    const bridge = new FakeBridge();
    let used = 40;
    let missed = false;
    const quotas = async () =>
      missed ? [] : [{ id: 'gemini-5h', label: 'Gemini 5h', usedPercent: used, remainingPercent: 100 - used, resetsAt: null }];
    const { app } = await boot(Object.assign(bridge, { quotas }));
    const refresh = async () => (await app.call<AntigravityInfo>('POST', '/api/antigravity/limits/refresh')).body.quotas?.[0]?.usedPercent;
    expect(await refresh()).toBe(40);
    used = 55;
    expect(await refresh()).toBe(55);
    missed = true;
    expect(await refresh()).toBe(55);
  });

  it('mirrors recent conversations as sessions in the project of their folder', async () => {
    const { app, f, manager } = await boot();
    const modifiedAt = Date.now() - 3600_000;
    upsertRow(f, { id: CONV, title: 'Fix the build', stepCount: 5, modifiedAt, userInputAt: modifiedAt - 60_000, userInputStep: 0 });
    upsertRow(f, { id: 'child', stepCount: 2, modifiedAt, parentId: CONV, depth: 1 });
    await manager.scan();

    const sessions = agSessions(app);
    expect(sessions).toHaveLength(1);
    const session = sessions[0]!;
    expect(session.title).toBe('Fix the build');
    expect(session.antigravityConversationId).toBe(CONV);
    expect(session.phase).toBe('idle');
    expect(session.permissionMode).toBe('default');
    expect(session.updatedAt).toBe(modifiedAt);
    const project = app.ctx.db.projects.require(session.projectId);
    expect(project.path).toBe(f.workspace);
    expect(app.ctx.db.workspaces.require(session.workspaceId).path).toBe(f.workspace);

    const snapshot = await app.call<Snapshot>('GET', '/api/state');
    expect(snapshot.body.sessions.map((s) => s.id)).toContain(session.id);
    expect(snapshot.body.host.antigravity).toMatchObject({ found: true, mirrored: 1 });
  });

  it('puts a conversation without a folder into the chats project and marks a fresh finished one as unread', async () => {
    const { app, f, manager } = await boot();
    const modifiedAt = Date.now() - 60_000;
    upsertRow(f, { id: CONV, preview: 'What is the weather', stepCount: 3, modifiedAt, userInputAt: modifiedAt - 5000, userInputStep: 0, workspace: null, projectId: 'outside-of-project' });
    await manager.scan();
    const session = agSessions(app)[0]!;
    expect(app.ctx.db.projects.require(session.projectId).isChats).toBe(true);
    expect(session.title).toBe('What is the weather');
    expect(session.phase).toBe('completed');

    // Opening it in Pod reads it, here and in the app.
    const read = await app.call<Session>('POST', `/api/sessions/${session.id}/read`);
    expect(read.body.phase).toBe('idle');
    await manager.scan();
    expect(app.ctx.db.sessions.require(session.id).phase).toBe('idle');
  });

  it('shows a working conversation as running with its current step, then as done when it stops', async () => {
    const { app, f, manager, events } = await boot();
    const now = Date.now();
    upsertRow(f, { id: CONV_LIVE, title: 'Ship it', stepCount: 2, modifiedAt: now, userInputAt: now - 2000, userInputStep: 0, status: 'CASCADE_RUN_STATUS_RUNNING' });
    writeTranscript(f, CONV_LIVE, [
      userStep(0, 'Run the tests', now - 2000),
      plannerStep(1, { thinking: 'Let me run them.', tool_calls: [{ name: 'run_command', args: { CommandLine: '"npm test"' } }] }, now),
    ]);
    await manager.scan();
    let session = agSessions(app)[0]!;
    expect(session.phase).toBe('running');
    expect(session.activity).toBe('Run npm test');
    expect(session.turnStartedAt).toBe(now - 2000);

    // The transcript came along for the live conversation.
    const page = await app.call<TranscriptPage>('GET', `/api/sessions/${session.id}/transcript`);
    expect(page.body.items.map((i) => i.kind)).toEqual(['user', 'thinking', 'tool']);
    expect(page.body.items[2]).toMatchObject({ kind: 'tool', status: 'running', summary: 'Run npm test' });

    // The result lands and the turn ends.
    writeTranscript(f, CONV_LIVE, [
      userStep(0, 'Run the tests', now - 2000),
      plannerStep(1, { thinking: 'Let me run them.', tool_calls: [{ name: 'run_command', args: { CommandLine: '"npm test"' } }] }, now),
      resultStep(2, '3 passed', now + 3000),
      plannerStep(3, { content: 'All green.' }, now + 4000),
    ]);
    upsertRow(f, { id: CONV_LIVE, title: 'Ship it', stepCount: 4, modifiedAt: now + 4000, userInputAt: now - 2000, userInputStep: 0 });
    await manager.scan();
    session = app.ctx.db.sessions.require(session.id);
    expect(session.phase).toBe('completed');
    expect(session.activity).toBeNull();
    expect(session.lastAnswerPreview).toBe('All green.');
    expect(session.usage.inputTokens).toBe(200);
    const items = app.ctx.db.transcripts.all(session.id);
    expect(items.map((i) => i.kind)).toEqual(['user', 'thinking', 'tool', 'assistant']);
    expect(items[2]).toMatchObject({ kind: 'tool', status: 'done', result: '3 passed' });
    expect(events.some((e) => e.type === 'transcript.patch')).toBe(true);
  });

  it('turns an open question into a request and answers it through the app', async () => {
    const { app, f, manager, bridge } = await boot();
    const now = Date.now();
    upsertRow(f, { id: CONV_LIVE, title: 'Pick', stepCount: 2, modifiedAt: now, userInputAt: now - 2000, userInputStep: 0, status: 'CASCADE_RUN_STATUS_RUNNING' });
    writeTranscript(f, CONV_LIVE, [
      userStep(0, 'Pick a color', now - 2000),
      plannerStep(1, {
        tool_calls: [{ name: 'ask_question', args: { questions: '[{"options":["Red","Blue"],"question":"Which color?"}]' } }],
      }),
    ]);
    await manager.scan();
    const session = agSessions(app)[0]!;
    expect(session.phase).toBe('waiting');
    expect(session.pendingRequestCount).toBe(1);
    const snapshot = await app.call<Snapshot>('GET', '/api/state');
    const request = snapshot.body.requests[0] as QuestionRequest;
    expect(request).toMatchObject({ kind: 'question', sessionId: session.id });
    expect(request.questions[0]?.options.map((o) => o.label)).toEqual(['Red', 'Blue']);

    const answer = await app.call('POST', `/api/sessions/${session.id}/requests/${request.id}`, {
      kind: 'question',
      answers: { 'Which color?': 'Blue' },
    });
    expect(answer.status).toBe(200);
    expect(bridge.answered).toHaveLength(1);
    expect(bridge.answered[0]).toMatchObject({ conversationId: CONV_LIVE, action: 'submit', answers: [{ optionIndices: [1], writeIn: '', skip: false }] });
    expect(app.ctx.db.sessions.require(session.id).phase).toBe('running');
    const after = await app.call<Snapshot>('GET', '/api/state');
    expect(after.body.requests).toEqual([]);
  });

  it('sends messages, stops and retries through the app', async () => {
    const { app, f, manager, bridge } = await boot();
    const modifiedAt = Date.now() - 3600_000;
    upsertRow(f, { id: CONV, title: 'Idle one', stepCount: 3, modifiedAt, userInputAt: modifiedAt - 1000, userInputStep: 0 });
    await manager.scan();
    const session = agSessions(app)[0]!;

    const sent = await app.call<{ queued: boolean }>('POST', `/api/sessions/${session.id}/messages`, { text: 'Also lint it' });
    expect(sent.status).toBe(200);
    expect(sent.body.queued).toBe(false);
    expect(bridge.sent[0]).toMatchObject({ conversationId: CONV, projectId: AG_PROJECT, text: 'Also lint it', now: null });
    let current = app.ctx.db.sessions.require(session.id);
    expect(current.phase).toBe('running');
    // The message shows at once, before the app has written it to its transcript.
    const items = app.ctx.db.transcripts.all(session.id);
    expect(items[items.length - 1]).toMatchObject({ kind: 'user', text: 'Also lint it' });

    // While it works, a plain send is queued in the app and shown in the queue here.
    const queued = await app.call<{ queued: boolean }>('POST', `/api/sessions/${session.id}/messages`, { text: 'And format' });
    expect(queued.body.queued).toBe(true);
    expect(bridge.sent[1]).toMatchObject({ text: 'And format', now: false });
    expect(app.ctx.db.sessions.require(session.id).queue.map((m) => m.text)).toEqual(['And format']);

    await app.call('POST', `/api/sessions/${session.id}/interrupt`);
    expect(bridge.stopped).toEqual([CONV]);

    // A failed turn can be retried.
    app.ctx.db.sessions.update(session.id, { phase: 'error', lastError: 'boom' });
    const retry = await app.call('POST', `/api/sessions/${session.id}/retry`);
    expect(retry.status).toBe(200);
    expect(bridge.retried).toEqual([CONV]);
    current = app.ctx.db.sessions.require(session.id);
    expect(current.phase).toBe('running');
    expect(current.lastError).toBeNull();
  });

  it('keeps a turn running when the shared index still calls the conversation idle', async () => {
    const { app, f, manager } = await boot();
    const before = Date.now() - 3600_000;
    const old = [userStep(0, 'Set it up', before), plannerStep(1, { content: 'Set up.' }, before + 1000)];
    writeTranscript(f, CONV, old);
    // Another app window owns this row and never updates it again.
    upsertRow(f, { id: CONV, title: 'Set up', stepCount: 2, modifiedAt: before + 1000, userInputAt: before, userInputStep: 0 });
    await manager.scan();
    const id = agSessions(app)[0]!.id;
    const phase = () => app.ctx.db.sessions.require(id).phase;

    // Sent, and not in the transcript yet.
    await app.call('POST', `/api/sessions/${id}/messages`, { text: 'What next?' });
    await manager.scan();
    expect(phase()).toBe('running');

    // The agent is between a tool result and its reply.
    const now = Date.now();
    const working = [
      ...old,
      userStep(2, 'What next?', now),
      plannerStep(3, { tool_calls: [{ name: 'search_web', args: { query: '"next"' } }] }, now),
      resultStep(4, 'Found it', now),
    ];
    writeTranscript(f, CONV, working);
    await manager.scan();
    expect(phase()).toBe('running');
    await app.call('GET', `/api/sessions/${id}/transcript`);
    expect(phase()).toBe('running');

    writeTranscript(f, CONV, [...working, plannerStep(5, { content: 'Do this.' }, now + 1000)]);
    await manager.scan();
    expect(phase()).toBe('completed');
    expect(app.ctx.db.sessions.require(id).lastAnswerPreview).toBe('Do this.');
  });

  it('lets a stopped turn end when the shared index is behind', async () => {
    const { app, f, manager } = await boot();
    const at = Date.now() - 5000;
    writeTranscript(f, CONV, [userStep(0, 'Set it up', at), plannerStep(1, { content: 'Set up.' }, at), userStep(2, 'More', at), resultStep(3, 'x', at)]);
    upsertRow(f, { id: CONV, title: 'Set up', stepCount: 2, modifiedAt: at, userInputAt: at, userInputStep: 0 });
    await manager.scan();
    const id = agSessions(app)[0]!.id;
    expect(app.ctx.db.sessions.require(id).phase).toBe('running');
    await app.call('POST', `/api/sessions/${id}/interrupt`);
    await manager.scan();
    expect(app.ctx.db.sessions.require(id).phase).toBe('completed');
  });

  it('shows the quota error a first turn died on, which the transcript file never gets', async () => {
    const { app, f, manager } = await boot();
    const at = Date.now() - 60_000;
    writeTranscript(f, CONV, [userStep(0, 'Find me a buyer', at)]);
    // The app leaves `last_user_input_step_index` at -1 for these.
    upsertRow(f, { id: CONV, title: 'Find a buyer', stepCount: 2, modifiedAt: at, userInputAt: at - 1000, userInputStep: -1 });
    await manager.scan();
    const id = agSessions(app)[0]!.id;
    expect(app.ctx.db.sessions.require(id).phase).toBe('completed');

    // The row can land after the index already says idle.
    const dir = writeStoreError(f, CONV, 1, at, '2026-12-30T13:29:07Z');
    await manager.scan();
    const session = app.ctx.db.sessions.require(id);
    expect(session.phase).toBe('error');
    expect(session.lastError).toContain('gemini-helium-medium is used up');
    expect(session.lastError).not.toContain('1h23m');
    // Looking at a chat must not leave SQLite side files in the app's folder.
    expect(fs.readdirSync(dir)).toEqual([`${CONV}.db`]);

    const page = await app.call<TranscriptPage>('GET', `/api/sessions/${id}/transcript`);
    expect(page.body.items.map((item) => item.kind)).toEqual(['user', 'notice']);
    expect(page.body.items[1]).toMatchObject({ level: 'error', code: 'error' });

    // The next turn moves the conversation past the error.
    writeTranscript(f, CONV, [userStep(0, 'Find me a buyer', at), userStep(2, 'Again', at + 1000), plannerStep(3, { content: 'Found one' }, at + 2000)]);
    upsertRow(f, { id: CONV, title: 'Find a buyer', stepCount: 4, modifiedAt: at + 3000, userInputAt: at + 1000, userInputStep: 2 });
    await manager.scan();
    expect(app.ctx.db.sessions.require(id).lastError).toBeNull();
  });

  it('reads vault-archived transcripts and surfaces an error card on 1-step stopped turns', async () => {
    const { app, f, manager } = await boot();
    const at = Date.now() - 120_000;

    // 1. Transcript moved to `vault/brain/<id>` by `antigravity-chat-vault` still mirrors cleanly.
    const vaultLogs = path.join(f.paths.home, 'vault', 'brain', CONV, '.system_generated', 'logs');
    fs.mkdirSync(vaultLogs, { recursive: true });
    const vaultSteps = [userStep(0, 'Audit build cache', at), plannerStep(1, { content: 'Build cache is healthy.' }, at + 1000)];
    fs.writeFileSync(path.join(vaultLogs, 'transcript_full.jsonl'), `${vaultSteps.map((s) => JSON.stringify(s)).join('\n')}\n`);
    upsertRow(f, { id: CONV, title: 'Audit build cache', stepCount: 2, modifiedAt: at + 1000, userInputAt: at, userInputStep: 0 });

    // 2. 1-step conversation stopped right after `USER_INPUT` surfaces an actionable ErrorCard instead of an empty thread.
    writeTranscript(f, CONV_LIVE, [userStep(0, 'Check deployment health', at)]);
    upsertRow(f, { id: CONV_LIVE, title: 'Check deployment health', stepCount: 1, modifiedAt: at, userInputAt: at, userInputStep: 0 });

    await manager.scan();

    const vaultSession = agSessions(app).find((s) => s.antigravityConversationId === CONV)!;
    const vaultPage = await app.call<TranscriptPage>('GET', `/api/sessions/${vaultSession.id}/transcript`);
    expect(vaultPage.body.items.map((item) => item.kind)).toEqual(['user', 'assistant']);

    const stalledSession = agSessions(app).find((s) => s.antigravityConversationId === CONV_LIVE)!;
    expect(stalledSession.phase).toBe('error');
    expect(stalledSession.lastError).toContain('Tap Retry');
    const stalledPage = await app.call<TranscriptPage>('GET', `/api/sessions/${stalledSession.id}/transcript`);
    expect(stalledPage.body.items.map((item) => item.kind)).toEqual(['user', 'notice']);
  });

  it('starts a new conversation in the app for a project it knows', async () => {
    const { app, f, manager, bridge } = await boot();
    await manager.scan();
    const project = await app.ctx.services.worktrees.ensureProject(f.workspace);
    const created = await app.call<Session>('POST', '/api/sessions', {
      engine: 'antigravity',
      projectId: project.id,
      prompt: 'Write the changelog',
      model: 'Gemini 4 Carbon',
      effort: 'high',
    });
    expect(created.status).toBe(200);
    expect(created.body.engine).toBe('antigravity');
    expect(created.body.antigravityConversationId).toBe(bridge.nextConversationId);
    expect(created.body.title).toBe('Write the changelog');
    expect(created.body.phase).toBe('running');
    expect(bridge.created[0]).toMatchObject({ projectId: AG_PROJECT, text: 'Write the changelog', model: 'Gemini 4 Carbon (High)' });

    // A folder the app has never opened is registered as a project of the app, so the session still starts.
    const stranger = await app.ctx.services.worktrees.ensureProject(path.join(f.root, 'work'));
    const registered = await app.call<Session>('POST', '/api/sessions', { engine: 'antigravity', projectId: stranger.id, prompt: 'Hi' });
    expect(registered.status).toBe(200);
    const added = fs
      .readdirSync(path.join(f.configDir, 'projects'))
      .map((name) => name.slice(0, -'.json'.length))
      .find((id) => id !== AG_PROJECT);
    expect(added).toBeTruthy();
    expect(bridge.created[1]).toMatchObject({ projectId: added, text: 'Hi' });

    // A folder that is no longer on disk cannot start one.
    const gone = path.join(f.root, 'gone');
    fs.mkdirSync(gone, { recursive: true });
    const missing = await app.ctx.services.worktrees.ensureProject(gone);
    fs.rmSync(gone, { recursive: true, force: true });
    const refused = await app.call<{ error: { code: string } }>('POST', '/api/sessions', { engine: 'antigravity', projectId: missing.id, prompt: 'Hi' });
    expect(refused.status).toBe(409);
    expect(refused.body.error.code).toBe('antigravity_no_project');
  });

  it('forgets a deleted conversation and keeps it out of later scans', async () => {
    const { app, f, manager } = await boot();
    const modifiedAt = Date.now() - 3600_000;
    upsertRow(f, { id: CONV, title: 'Gone', stepCount: 3, modifiedAt, userInputAt: modifiedAt, userInputStep: 0 });
    await manager.scan();
    const session = agSessions(app)[0]!;
    const removed = await app.call('DELETE', `/api/sessions/${session.id}`);
    expect(removed.status).toBe(200);
    expect(agSessions(app)).toHaveLength(0);
    await manager.scan();
    expect(agSessions(app)).toHaveLength(0);
    expect(JSON.parse(fs.readFileSync(path.join(app.dataDir, 'antigravity.json'), 'utf8')).forgotten).toEqual([CONV]);
  });

  it('lets conversations go when they leave the window, unless they are pinned or labeled', async () => {
    let clock = Date.now();
    const { app, f, manager } = await boot(new FakeBridge(), () => clock);
    upsertRow(f, { id: CONV, title: 'Old', stepCount: 3, modifiedAt: clock - 3600_000, userInputAt: clock - 3600_000, userInputStep: 0 });
    upsertRow(f, { id: CONV_LIVE, title: 'Kept', stepCount: 3, modifiedAt: clock - 3600_000, userInputAt: clock - 3600_000, userInputStep: 0 });
    await manager.scan();
    const kept = agSessions(app).find((s) => s.title === 'Kept')!;
    await app.call('PATCH', `/api/sessions/${kept.id}`, { pinned: true });
    clock += 20 * 24 * 3600_000;
    await manager.scan();
    const titles = agSessions(app).map((s) => s.title);
    expect(titles).toEqual(['Kept']);
  });

  it('reports the app and its models on its own routes', async () => {
    const { app, bridge, manager } = await boot();
    await manager.scan();
    const status = await app.call<HostInfo['antigravity']>('GET', '/api/antigravity/status');
    expect(status.body).toMatchObject({ found: true, running: true, problem: null });
    const models = await app.call<{ id: string }[]>('GET', '/api/antigravity/models');
    expect(models.body.map((m) => m.id)).toEqual(['Gemini 4 Carbon']);
    const commands = await app.call<{ name: string }[]>('GET', '/api/antigravity/commands');
    expect(commands.body.map((c) => c.name)).toContain('goal');
    bridge.running = false;
    const rescan = await app.call<HostInfo['antigravity']>('POST', '/api/antigravity/rescan');
    expect(rescan.body).toMatchObject({ running: false, problem: 'Antigravity is not running' });
  });

  it('removes the mirrored sessions when the setting is turned off', async () => {
    const { app, f, manager } = await boot();
    const modifiedAt = Date.now() - 3600_000;
    upsertRow(f, { id: CONV, title: 'Mirror', stepCount: 3, modifiedAt, userInputAt: modifiedAt, userInputStep: 0 });
    await manager.scan();
    expect(agSessions(app)).toHaveLength(1);
    app.ctx.db.updateSettings({ antigravityMirror: false });
    expect(agSessions(app)).toHaveLength(0);
    expect(manager.info().mirrored).toBe(0);
  });

  it('remembers per-project Antigravity model and effort, serves workspace setup, and hands off across engines', async () => {
    const { app, f, bridge, manager } = await boot();
    fs.writeFileSync(path.join(f.workspace, 'GEMINI.md'), '# Project rules\n');
    await manager.scan();

    const project = await app.ctx.services.worktrees.ensureProject(f.workspace);
    const workspace = await app.ctx.services.worktrees.ensureMainWorkspace(project.id);

    const first = await app.call<Session>('POST', '/api/sessions', {
      engine: 'antigravity',
      projectId: project.id,
      prompt: 'First task',
      model: 'Gemini Carbon',
      effort: 'high',
    });
    expect(first.status).toBe(200);
    expect(app.ctx.db.projects.require(project.id).defaultAntigravityModel).toBe('Gemini Carbon');
    expect(app.ctx.db.projects.require(project.id).defaultAntigravityEffort).toBe('high');

    // A second Antigravity session in the same project inherits the remembered model & effort.
    bridge.nextConversationId = 'c0000000-0000-4000-8000-00000000new2';
    const second = await app.call<Session>('POST', '/api/sessions', {
      engine: 'antigravity',
      projectId: project.id,
      prompt: 'Second task',
    });
    expect(second.status).toBe(200);
    expect(second.body.model).toBe('Gemini Carbon');
    expect(second.body.effort).toBe('high');
    expect(bridge.created[1]?.model).toBe('Gemini Carbon (High)');

    // Antigravity Setup route surfaces GEMINI.md and built-in subagents.
    const env = await app.call<{ memoryFiles: string[]; agents: { name: string }[] }>(
      'GET',
      `/api/antigravity/environment?workspaceId=${workspace.id}`,
    );
    expect(env.status).toBe(200);
    expect(env.body.memoryFiles).toContain(path.join(f.workspace, 'GEMINI.md'));
    expect(env.body.agents.map((a) => a.name)).toContain('research');

    // Handing off a Claude Code session into Antigravity carries recent turns into the same workspace.
    const claudeSession: Session = {
      id: 'ses_claude_src',
      projectId: project.id,
      workspaceId: workspace.id,
      title: 'Refactor auth',
      titleSource: 'user',
      claudeSessionId: '00000000-1111-2222-3333-444444444444',
      engine: 'claude',
      phase: 'error',
      activity: null,
      subagentCount: 0,
      pendingRequestCount: 0,
      label: null,
      labelUpdatedAt: 0,
      pinned: false,
      archived: false,
      model: null,
      effort: null,
      permissionMode: 'default',
      origin: 'user',
      automationId: null,
      createdAt: Date.now(),
      updatedAt: Date.now(),
      completedAt: null,
      turnStartedAt: null,
      lastStartedAt: Date.now(),
      usage: { inputTokens: 0, outputTokens: 0, cacheReadTokens: 0, cacheCreationTokens: 0, costUsd: 0, turns: 1, contextFill: null },
      queue: [],
      lastAnswerPreview: null,
      lastError: 'Rate limit reached',
      transcriptLength: 1,
      todos: [],
    };
    app.ctx.db.sessions.upsert(claudeSession);
    app.ctx.db.transcripts.append(claudeSession.id, {
      id: 'msg_1',
      ts: Date.now(),
      kind: 'user',
      text: 'Split the token middleware into its own file',
      attachments: [],
    });

    bridge.nextConversationId = 'c0000000-0000-4000-8000-00000000new3';
    const handedOff = await app.call<Session>('POST', `/api/sessions/${claudeSession.id}/handoff`, {
      targetEngine: 'antigravity',
    });
    expect(handedOff.status).toBe(200);
    expect(handedOff.body.engine).toBe('antigravity');
    expect(handedOff.body.projectId).toBe(project.id);
    expect(bridge.created[2]?.text).toContain('Split the token middleware into its own file');
    expect(bridge.created[2]?.text).toContain('Rate limit reached');
  });
});
