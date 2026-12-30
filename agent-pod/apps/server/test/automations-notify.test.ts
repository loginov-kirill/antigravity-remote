import http from 'node:http';
import type { AddressInfo } from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { afterEach, describe, expect, it } from 'vitest';
import type { AccountInfo, PendingRequest, Project, Session, SessionPhase, Workspace } from '@pod/protocol';
import type { SessionService } from '../src/core/context.ts';
import { createAutomationsModule } from '../src/modules/automations/index.ts';
import {
  describeRequest,
  notificationFor,
  redact,
  transitionEvent,
  webhookTarget,
  type NotificationPayload,
  type Notifier,
  type NotifierOptions,
} from '../src/modules/automations/notify.ts';
import { createTestApp, type TestApp } from './helpers.ts';

function makeSession(overrides: Partial<Session> = {}): Session {
  return {
    id: 'ses_one',
    projectId: 'prj_test',
    workspaceId: 'wsp_test',
    title: 'Fix the login redirect',
    titleSource: 'auto',
    claudeSessionId: null,
    phase: 'running',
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
    createdAt: 0,
    updatedAt: 0,
    completedAt: null,
    usage: {
      inputTokens: 0,
      outputTokens: 0,
      cacheReadTokens: 0,
      cacheCreationTokens: 0,
      costUsd: 0,
      turns: 0,
      contextFill: null,
    },
    queue: [],
    lastAnswerPreview: null,
    lastError: null,
    transcriptLength: 0,
    ...overrides,
  };
}

const permissionRequest = (summary: string, overrides: Partial<PendingRequest> = {}): PendingRequest =>
  ({
    kind: 'permission',
    id: 'req_one',
    sessionId: 'ses_one',
    createdAt: 1,
    toolName: 'Bash',
    summary,
    input: {},
    diff: null,
    reason: null,
    suggestions: [],
    agentLabel: null,
    ...overrides,
  }) as PendingRequest;

// ---------------------------------------------------------------------------
// Pure parts
// ---------------------------------------------------------------------------

describe('transitionEvent', () => {
  const phases: SessionPhase[] = ['idle', 'running', 'waiting', 'completed', 'error'];

  it('is silent the first time a session is seen', () => {
    for (const next of phases) expect(transitionEvent(undefined, next)).toBeNull();
  });

  it('is silent when the phase did not change', () => {
    for (const phase of phases) expect(transitionEvent(phase, phase)).toBeNull();
  });

  it('reports entering waiting from any other phase', () => {
    for (const previous of phases.filter((p) => p !== 'waiting')) {
      expect(transitionEvent(previous, 'waiting')).toBe('waiting');
    }
  });

  it('reports entering error from any other phase', () => {
    for (const previous of phases.filter((p) => p !== 'error')) {
      expect(transitionEvent(previous, 'error')).toBe('error');
    }
  });

  it('reports completed only for a turn that just finished', () => {
    expect(transitionEvent('running', 'completed')).toBe('completed');
    expect(transitionEvent('idle', 'completed')).toBeNull();
    expect(transitionEvent('waiting', 'completed')).toBeNull();
    expect(transitionEvent('error', 'completed')).toBeNull();
  });

  it('reports nothing for the quiet phases', () => {
    for (const previous of phases) {
      expect(transitionEvent(previous, 'idle')).toBeNull();
      expect(transitionEvent(previous, 'running')).toBeNull();
    }
  });
});

describe('notificationFor', () => {
  const context = { projectName: 'storefront' };

  it('builds the waiting notification with the pending request', () => {
    const session = makeSession({ phase: 'waiting' });
    expect(notificationFor('running', session, { ...context, requestSummary: 'Run npm test' })).toEqual({
      title: 'Waiting for reply: storefront',
      body: 'Fix the login redirect: Run npm test',
      event: 'waiting',
      sessionId: 'ses_one',
      sessionTitle: 'Fix the login redirect',
      projectName: 'storefront',
      source: 'pod',
    });
  });

  it('builds the completed notification with the answer preview', () => {
    const session = makeSession({ phase: 'completed', lastAnswerPreview: 'The redirect now keeps the query string.' });
    expect(notificationFor('running', session, context)).toMatchObject({
      title: 'Done: storefront',
      body: 'Fix the login redirect: The redirect now keeps the query string.',
      event: 'completed',
    });
  });

  it('builds the error notification with the error text', () => {
    const session = makeSession({ phase: 'error', lastError: 'Rate limit reached' });
    expect(notificationFor('running', session, context)).toMatchObject({
      title: 'Failed: storefront',
      body: 'Fix the login redirect: Rate limit reached',
      event: 'error',
    });
  });

  it('falls back to the session title alone when there is no detail', () => {
    expect(notificationFor('running', makeSession({ phase: 'waiting' }), context)?.body).toBe('Fix the login redirect');
    expect(notificationFor('running', makeSession({ phase: 'completed' }), context)?.body).toBe(
      'Fix the login redirect',
    );
  });

  it('returns null when the change is not worth a notification', () => {
    expect(notificationFor(undefined, makeSession({ phase: 'waiting' }), context)).toBeNull();
    expect(notificationFor('running', makeSession({ phase: 'idle' }), context)).toBeNull();
    expect(notificationFor('waiting', makeSession({ phase: 'waiting' }), context)).toBeNull();
    expect(notificationFor('idle', makeSession({ phase: 'completed' }), context)).toBeNull();
  });

  it('trims the body to about 180 characters and flattens line breaks', () => {
    const session = makeSession({ phase: 'completed', lastAnswerPreview: `First line\n\nsecond line ${'word '.repeat(80)}` });
    const body = notificationFor('running', session, context)?.body ?? '';
    expect(body.length).toBeLessThanOrEqual(180);
    expect(body.endsWith('...')).toBe(true);
    expect(body).toContain('First line second line');
    expect(body).not.toMatch(/\n/);
  });

  it('keeps a very long session title from eating the whole body', () => {
    const session = makeSession({ phase: 'error', title: 'T'.repeat(300), lastError: 'Boom' });
    const payload = notificationFor('running', session, context);
    expect(payload?.sessionTitle.length).toBeLessThanOrEqual(80);
    expect(payload?.body).toMatch(/: Boom$/);
  });

  it('describes each kind of pending request in one line', () => {
    expect(describeRequest(permissionRequest('Edit src/app.ts'))).toBe('Edit src/app.ts');
    expect(describeRequest(permissionRequest(''))).toBe('Bash');
    expect(
      describeRequest({
        kind: 'question',
        id: 'req_q',
        sessionId: 'ses_one',
        createdAt: 1,
        questions: [{ question: 'Which database?', header: 'DB', options: [], multiSelect: false }],
      }),
    ).toBe('Which database?');
    expect(
      describeRequest({ kind: 'plan', id: 'req_p', sessionId: 'ses_one', createdAt: 1, plan: '# Secret plan' }),
    ).toBe('A plan is ready for review');
  });
});

describe('redact', () => {
  it('turns absolute paths into their last segment', () => {
    expect(redact('Edit /srv/checkouts/app/src/server.ts')).toBe('Edit server.ts');
    expect(redact('Run cat /etc/ssh/sshd_config and /opt/tools/bin/deploy')).toBe('Run cat sshd_config and deploy');
    expect(redact('at /srv/app/src/a.ts:12:5')).toBe('at a.ts:12:5');
    expect(redact('--cwd=/srv/app/build "/srv/app/out"')).toBe('--cwd=build "out"');
    expect(redact('PATH=/opt/a/bin:/opt/b/bin')).toBe('PATH=bin:bin');
    expect(redact('open file:///srv/app/index.html')).toBe('open index.html');
    expect(redact('C:\\Work\\app\\src\\main.ts failed')).toBe('main.ts failed');
  });

  it('makes paths under a known root relative', () => {
    const roots = ['/srv/checkouts/app'];
    expect(redact('Edit /srv/checkouts/app/src/server.ts', { roots })).toBe('Edit src/server.ts');
    expect(redact('cd /srv/checkouts/app', { roots })).toBe('cd app');
    expect(redact('cd /srv/checkouts/app/', { roots: ['/srv/checkouts/app/'] })).toBe('cd ');
    // A sibling folder that merely starts with the same name is not the root.
    expect(redact('Edit /srv/checkouts/app2/src/x.ts', { roots })).toBe('Edit x.ts');
    // The deepest root wins when one contains the other.
    expect(redact('Edit /srv/checkouts/app/wt/one/a.ts', { roots: [...roots, '/srv/checkouts/app/wt/one'] })).toBe(
      'Edit a.ts',
    );
  });

  it('never shows the home directory, spaces included', () => {
    const inHome = path.join(os.homedir(), 'My Projects', 'shop', 'index.ts');
    expect(redact(`Edit ${inHome}`)).toBe('Edit ~/My Projects/shop/index.ts');
    expect(redact(`cd ${os.homedir()}`)).toBe('cd ~');
  });

  it('leaves relative paths, URLs and slash commands alone', () => {
    expect(redact('Edit src/modules/app.ts and ./scripts/run.sh')).toBe('Edit src/modules/app.ts and ./scripts/run.sh');
    expect(redact('Fetch https://example.com/docs/api/v2 now')).toBe('Fetch https://example.com/docs/api/v2 now');
    expect(redact('Ran /compact and/or /help, 3/4 done')).toBe('Ran /compact and/or /help, 3/4 done');
    expect(redact('see ~/notes/todo.md')).toBe('see ~/notes/todo.md');
  });

  it('removes secrets, long hex strings and email addresses', () => {
    const token = 'ab12'.repeat(16);
    expect(redact(`token ${token} end`, { secrets: [token] })).toBe('token [redacted] end');
    expect(redact(`token ${token} end`)).toBe('token [redacted] end');
    expect(redact('signed in as dev@example.com today', { secrets: ['dev@example.com'] })).toBe(
      'signed in as [redacted] today',
    );
    expect(redact('mail someone.else+tag@mail.example.org')).toBe('mail [redacted]');
    expect(redact('commit abc1234 is fine')).toBe('commit abc1234 is fine');
    expect(redact('Run npm install react@18.2.0 @types/node')).toBe('Run npm install react@18.2.0 @types/node');
  });
});

describe('webhookTarget', () => {
  it('accepts only non-empty http and https URLs', () => {
    expect(webhookTarget({ notifyWebhookUrl: '' })).toBeNull();
    expect(webhookTarget({ notifyWebhookUrl: '   ' })).toBeNull();
    expect(webhookTarget({ notifyWebhookUrl: 'not a url' })).toBeNull();
    expect(webhookTarget({ notifyWebhookUrl: 'file:///tmp/out' })).toBeNull();
    expect(webhookTarget({ notifyWebhookUrl: 'ftp://example.com/x' })).toBeNull();
    expect(webhookTarget({ notifyWebhookUrl: 'javascript:alert(1)' })).toBeNull();
    expect(webhookTarget({ notifyWebhookUrl: ' https://example.com/hook ' })?.href).toBe('https://example.com/hook');
    expect(webhookTarget({ notifyWebhookUrl: 'http://localhost:8080/x' })?.href).toBe('http://localhost:8080/x');
  });
});

// ---------------------------------------------------------------------------
// End to end against a local webhook
// ---------------------------------------------------------------------------

interface Received {
  method: string | undefined;
  url: string | undefined;
  contentType: string | undefined;
  raw: string;
  json: NotificationPayload;
}

interface Sink {
  url: string;
  received: Received[];
  mode: 'ok' | 'error' | 'hang';
  close(): Promise<void>;
}

async function startSink(): Promise<Sink> {
  const sink: Sink = { url: '', received: [], mode: 'ok', close: async () => {} };
  const server = http.createServer((req, res) => {
    const chunks: Buffer[] = [];
    req.on('data', (chunk: Buffer) => chunks.push(chunk));
    req.on('end', () => {
      const raw = Buffer.concat(chunks).toString('utf8');
      sink.received.push({
        method: req.method,
        url: req.url,
        contentType: req.headers['content-type'],
        raw,
        json: JSON.parse(raw) as NotificationPayload,
      });
      if (sink.mode === 'hang') return; // Never answers: the client has to give up by itself.
      res.statusCode = sink.mode === 'error' ? 500 : 204;
      res.end();
    });
  });
  await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve));
  sink.url = `http://127.0.0.1:${(server.address() as AddressInfo).port}/hook`;
  sink.close = () =>
    new Promise<void>((resolve) => {
      server.closeAllConnections();
      server.close(() => resolve());
    });
  return sink;
}

interface Harness {
  t: TestApp;
  sink: Sink;
  notifier: Notifier;
  requests: PendingRequest[];
  account: { value: AccountInfo | null };
  project: Project;
  workspace: Workspace;
  /** Store a session for the first time. */
  see(overrides?: Partial<Session>): Session;
  /** Change the phase of a stored session, as the claude module would. */
  move(phase: SessionPhase, patch?: Partial<Session>, id?: string): void;
}

let harness: Harness | null = null;
afterEach(async () => {
  await harness?.t.close();
  await harness?.sink.close();
  harness = null;
});

const sleep = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));

async function setup(options: NotifierOptions & { configure?: boolean } = {}): Promise<Harness> {
  const { configure = true, ...notify } = options;
  const mod = createAutomationsModule({
    scheduler: { tickMs: null },
    notify: { settleMs: 15, minGapMs: 250, timeoutMs: 400, ...notify },
  });
  const t = await createTestApp([mod]);
  const sink = await startSink();
  const notifier = mod.runtime(t.ctx).notifier;
  if (!notifier) throw new Error('notifier is off');

  const project = t.ctx.db.projects.upsert({
    id: 'prj_test',
    name: 'storefront',
    path: '/srv/checkouts/storefront',
    isGitRepo: true,
    defaultBranch: 'main',
    createdAt: 0,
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
  });
  const workspace = t.ctx.db.workspaces.upsert({
    id: 'wsp_test',
    projectId: project.id,
    name: 'main',
    kind: 'main',
    path: '/srv/checkouts/storefront',
    branch: 'main',
    baseBranch: null,
    createdAt: 0,
    archivedAt: null,
    git: null,
    setup: { state: 'none' },
  });

  const requests: PendingRequest[] = [];
  const account: Harness['account'] = { value: null };
  const fake: Pick<SessionService, 'pendingRequests' | 'account'> = {
    pendingRequests: () => requests,
    account: () => account.value,
  };
  t.ctx.services.sessions = fake as SessionService;

  if (configure) t.ctx.db.updateSettings({ notifyWebhookUrl: sink.url });

  const h: Harness = {
    t,
    sink,
    notifier,
    requests,
    account,
    project,
    workspace,
    see: (overrides = {}) => t.ctx.db.sessions.upsert(makeSession(overrides)),
    move: (phase, patch = {}, id = 'ses_one') => {
      t.ctx.db.sessions.update(id, { phase, ...patch });
    },
  };
  harness = h;
  return h;
}

describe('notifications', () => {
  it('sends nothing anywhere with the default settings', async () => {
    const h = await setup({ configure: false });
    expect(h.t.ctx.db.settings.notifyWebhookUrl).toBe('');
    h.see();
    h.move('waiting');
    h.move('running');
    h.move('completed');
    h.move('running');
    h.move('error');
    await h.notifier.idle();
    await sleep(60);
    expect(h.sink.received).toEqual([]);
  });

  it('posts when a session starts waiting, with the pending request', async () => {
    const h = await setup();
    h.see();
    h.requests.push(permissionRequest('Run npm test'));
    h.move('waiting', { pendingRequestCount: 1 });
    await h.notifier.idle();

    expect(h.sink.received).toHaveLength(1);
    const got = h.sink.received[0];
    expect(got?.method).toBe('POST');
    expect(got?.url).toBe('/hook');
    expect(got?.contentType).toBe('application/json');
    expect(got?.json).toEqual({
      title: 'Waiting for reply: storefront',
      body: 'Fix the login redirect: Run npm test',
      event: 'waiting',
      sessionId: 'ses_one',
      sessionTitle: 'Fix the login redirect',
      projectName: 'storefront',
      source: 'pod',
    });
  });

  it('uses the newest request of that session only', async () => {
    const h = await setup();
    h.see();
    h.requests.push(
      permissionRequest('Old request', { id: 'req_old', createdAt: 1 }),
      permissionRequest('Newest request', { id: 'req_new', createdAt: 5 }),
      permissionRequest('Other session', { id: 'req_other', sessionId: 'ses_two', createdAt: 9 }),
    );
    h.move('waiting');
    await h.notifier.idle();
    expect(h.sink.received[0]?.json.body).toBe('Fix the login redirect: Newest request');
  });

  it('posts when a running turn completes, with the answer preview', async () => {
    const h = await setup();
    h.see();
    h.move('completed', { lastAnswerPreview: 'The redirect now keeps the query string.' });
    await h.notifier.idle();
    expect(h.sink.received).toHaveLength(1);
    expect(h.sink.received[0]?.json).toMatchObject({
      title: 'Done: storefront',
      body: 'Fix the login redirect: The redirect now keeps the query string.',
      event: 'completed',
      source: 'pod',
    });
  });

  it('posts when a session fails, with the error text', async () => {
    const h = await setup();
    h.see();
    h.move('error', { lastError: 'Rate limit reached' });
    await h.notifier.idle();
    expect(h.sink.received).toHaveLength(1);
    expect(h.sink.received[0]?.json).toMatchObject({
      title: 'Failed: storefront',
      body: 'Fix the login redirect: Rate limit reached',
      event: 'error',
    });
  });

  it('reports each event of one session in turn', async () => {
    const h = await setup();
    h.see();
    h.move('waiting');
    await h.notifier.idle();
    h.move('running');
    h.move('completed');
    await h.notifier.idle();
    h.move('running');
    h.move('error');
    await h.notifier.idle();
    expect(h.sink.received.map((r) => r.json.event)).toEqual(['waiting', 'completed', 'error']);
  });

  it('respects each notifyOn flag', async () => {
    const h = await setup();
    h.t.ctx.db.updateSettings({ notifyOn: { waiting: false, completed: true, error: false } });
    h.see();
    h.move('waiting');
    await h.notifier.idle();
    h.move('running');
    h.move('error');
    await h.notifier.idle();
    await sleep(40);
    expect(h.sink.received).toEqual([]);

    h.move('running');
    h.move('completed');
    await h.notifier.idle();
    expect(h.sink.received.map((r) => r.json.event)).toEqual(['completed']);

    h.t.ctx.db.updateSettings({ notifyOn: { waiting: true, completed: false, error: true } });
    h.move('running');
    h.move('completed');
    await h.notifier.idle();
    h.move('running');
    h.move('waiting');
    await h.notifier.idle();
    expect(h.sink.received.map((r) => r.json.event)).toEqual(['completed', 'waiting']);
  });

  it('sends nothing when the URL is empty or not http', async () => {
    const h = await setup();
    h.see();
    for (const url of ['', '   ', 'not a url', 'file:///tmp/pod-notify', 'ftp://example.com/hook']) {
      h.t.ctx.db.updateSettings({ notifyWebhookUrl: url });
      h.move('running');
      h.move('waiting');
      await h.notifier.idle();
    }
    await sleep(40);
    expect(h.sink.received).toEqual([]);
  });

  it('drops a pending notification when the webhook is cleared before it goes out', async () => {
    const h = await setup({ settleMs: 60 });
    h.see();
    h.move('waiting');
    h.t.ctx.db.updateSettings({ notifyWebhookUrl: '' });
    await h.notifier.idle();
    expect(h.sink.received).toEqual([]);
  });

  it('stays silent for sessions seen for the first time', async () => {
    const h = await setup();
    // New sessions that show up already waiting, completed or failed.
    h.see({ id: 'ses_a', phase: 'waiting' });
    h.see({ id: 'ses_b', phase: 'completed' });
    h.see({ id: 'ses_c', phase: 'error' });
    // The same state published again is not a transition either.
    h.move('waiting', { activity: 'still waiting' }, 'ses_a');
    await h.notifier.idle();
    await sleep(40);
    expect(h.sink.received).toEqual([]);
  });

  it('stays silent about sessions that were already there at start', async () => {
    const h = await setup();
    h.notifier.stop();
    h.see({ id: 'ses_old', phase: 'waiting' });
    h.see({ id: 'ses_done', phase: 'completed' });
    h.see({ id: 'ses_busy', phase: 'running' });
    h.notifier.start(); // What a daemon start does: the stored sessions are simply known.
    h.move('waiting', { activity: 'same phase again' }, 'ses_old');
    h.move('completed', { activity: 'same phase again' }, 'ses_done');
    await h.notifier.idle();
    await sleep(40);
    expect(h.sink.received).toEqual([]);

    // Their phase at start is the baseline, so the very next change is reported as usual.
    h.move('completed', {}, 'ses_busy');
    await h.notifier.idle();
    expect(h.sink.received.map((r) => [r.json.sessionId, r.json.event])).toEqual([['ses_busy', 'completed']]);
  });

  it('sends one notification for a burst of flips into waiting', async () => {
    const h = await setup();
    h.see();
    for (let i = 0; i < 4; i++) {
      h.move('waiting');
      h.move('running');
    }
    h.move('waiting');
    await h.notifier.idle();
    expect(h.sink.received).toHaveLength(1);
    expect(h.sink.received[0]?.json.event).toBe('waiting');
  });

  it('holds back a second waiting notification that follows within the gap', async () => {
    const h = await setup({ settleMs: 15, minGapMs: 300 });
    h.see();
    h.move('waiting');
    await h.notifier.idle();
    expect(h.sink.received).toHaveLength(1);

    // Flips again right away: answered, then blocked once more.
    h.move('running');
    h.move('waiting');
    await sleep(80);
    expect(h.sink.received).toHaveLength(1);

    // Answered before the gap is over: nothing more to say.
    h.move('running');
    await h.notifier.idle();
    expect(h.sink.received).toHaveLength(1);
  });

  it('still reports a session that stays blocked after the gap', async () => {
    const h = await setup({ settleMs: 15, minGapMs: 120 });
    h.see();
    h.move('waiting');
    await h.notifier.idle();
    h.move('running');
    h.move('waiting');
    await sleep(40);
    expect(h.sink.received).toHaveLength(1);
    await h.notifier.idle();
    expect(h.sink.received).toHaveLength(2);
  });

  it('says nothing about a prompt that is answered at once', async () => {
    const h = await setup({ settleMs: 50 });
    h.see();
    h.move('waiting');
    await sleep(10);
    h.move('running');
    await h.notifier.idle();
    expect(h.sink.received).toEqual([]);
  });

  it('says nothing about a result that is read at once', async () => {
    const h = await setup({ settleMs: 50 });
    h.see();
    h.move('completed');
    await sleep(10);
    h.move('idle');
    await h.notifier.idle();
    expect(h.sink.received).toEqual([]);
  });

  it('does not call a turn done when completed follows waiting directly', async () => {
    const h = await setup({ settleMs: 50 });
    h.see();
    h.move('waiting');
    await sleep(10);
    h.move('completed');
    await h.notifier.idle();
    expect(h.sink.received).toEqual([]);
  });

  it('reports only the latest event when phases change quickly', async () => {
    const h = await setup({ settleMs: 50 });
    h.see();
    h.move('waiting');
    await sleep(10);
    h.move('error', { lastError: 'Process exited' });
    await h.notifier.idle();
    expect(h.sink.received.map((r) => r.json.event)).toEqual(['error']);
  });

  it('forgets a session that is removed before its notification goes out', async () => {
    const h = await setup({ settleMs: 50 });
    h.see();
    h.move('waiting');
    h.t.ctx.db.sessions.remove('ses_one');
    await h.notifier.idle();
    expect(h.sink.received).toEqual([]);
  });

  it('keeps sessions apart', async () => {
    const h = await setup();
    h.see({ id: 'ses_a', title: 'First' });
    h.see({ id: 'ses_b', title: 'Second' });
    h.move('waiting', {}, 'ses_a');
    h.move('waiting', {}, 'ses_b');
    await h.notifier.idle();
    expect(h.sink.received.map((r) => r.json.sessionId).sort()).toEqual(['ses_a', 'ses_b']);
  });

  it('keeps the token, absolute paths and the account email out of the payload', async () => {
    const h = await setup();
    const token = h.t.ctx.auth.token;
    const home = os.homedir();
    h.account.value = {
      email: 'dev@example.com',
      organization: null,
      subscriptionType: null,
      authSource: null,
      rateLimit: null,
    };
    h.see({ title: `Fix ${h.workspace.path}/src/login.ts for dev@example.com` });
    h.requests.push(
      permissionRequest(
        `Run curl -H "Authorization: Bearer ${token}" /opt/tools/bin/deploy ${home}/keys/id.pem ` +
          `${h.t.dataDir}/token.json ${h.workspace.path}/scripts/run.sh as dev@example.com`,
      ),
    );
    h.move('waiting');
    await h.notifier.idle();
    h.move('running');
    h.move('error', { lastError: `ENOENT: no such file, open '${home}/work/app/.env' (token ${token})` });
    await h.notifier.idle();
    h.move('running');
    h.move('completed', { lastAnswerPreview: `Wrote ${h.workspace.path}/dist/out.js and /var/log/app/run.log` });
    await h.notifier.idle();

    expect(h.sink.received).toHaveLength(3);
    for (const got of h.sink.received) {
      expect(got.raw).not.toContain(token);
      expect(got.raw).not.toContain('dev@example.com');
      expect(got.raw).not.toContain(home);
      expect(got.raw).not.toContain(h.t.dataDir);
      expect(got.raw).not.toContain(h.workspace.path);
      expect(got.raw).not.toContain('/opt/');
      expect(got.raw).not.toContain('/var/');
      // No value starts an absolute path of two or more segments anywhere.
      for (const value of Object.values(got.json)) {
        expect(String(value)).not.toMatch(/(^|[\s"'(=:])\/[\w.-]+\/[\w.-]/);
      }
      expect(Object.keys(got.json).sort()).toEqual(
        ['body', 'event', 'projectName', 'sessionId', 'sessionTitle', 'source', 'title'].sort(),
      );
    }
    expect(h.sink.received[0]?.json.sessionTitle).toBe('Fix src/login.ts for [redacted]');
    expect(h.sink.received[0]?.json.body).toContain('deploy');
    expect(h.sink.received[0]?.json.body).toContain('[redacted]');
    expect(h.sink.received[2]?.json.body).toContain('Wrote dist/out.js and run.log');
  });

  it('survives a webhook that answers with an error', async () => {
    const h = await setup();
    h.sink.mode = 'error';
    h.see();
    h.move('waiting');
    await h.notifier.idle();
    expect(h.sink.received).toHaveLength(1);

    // The next event is still attempted.
    h.sink.mode = 'ok';
    h.move('running');
    h.move('completed');
    await h.notifier.idle();
    expect(h.sink.received.map((r) => r.json.event)).toEqual(['waiting', 'completed']);
  });

  it('survives a webhook that is not reachable', async () => {
    const h = await setup();
    const dead = await startSink();
    await dead.close();
    h.t.ctx.db.updateSettings({ notifyWebhookUrl: dead.url });
    h.see();
    h.move('waiting');
    await expect(h.notifier.idle()).resolves.toBeUndefined();
    expect(h.sink.received).toEqual([]);
    expect(dead.received).toEqual([]);
  });

  it('gives up on a webhook that never answers', async () => {
    const h = await setup({ timeoutMs: 80 });
    h.sink.mode = 'hang';
    h.see();
    h.move('waiting');
    const started = Date.now();
    await h.notifier.idle();
    expect(h.sink.received).toHaveLength(1);
    expect(Date.now() - started).toBeLessThan(2000);
  });

  it('sends nothing after stop', async () => {
    const h = await setup({ settleMs: 40 });
    h.see();
    h.move('waiting');
    h.notifier.stop();
    await sleep(100);
    h.move('running');
    h.move('error');
    await sleep(60);
    expect(h.sink.received).toEqual([]);
  });
});
