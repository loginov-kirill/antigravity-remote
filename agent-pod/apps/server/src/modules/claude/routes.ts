import type { FastifyInstance } from 'fastify';
import { z } from 'zod';
import {
  API_PREFIX,
  LABEL_COLORS,
  type AccountInfo,
  type AttachmentContent,
  type ClaudeEnvironment,
  type CreateSessionBody,
  type HandoffSessionBody,
  type ImportableSession,
  type ModelInfo,
  type RequestResponse,
  type SendMessageBody,
  type Session,
  type SlashCommandInfo,
  type TranscriptPage,
  type UpdateSessionBody,
} from '@pod/protocol';
import type { AppContext } from '../../core/context.ts';
import { badRequest, conflict } from '../../util/errors.ts';
import { clip } from './text.ts';
import type { SessionManager } from './manager.ts';

const EFFORT_IDS = ['low', 'medium', 'high', 'xhigh', 'max'] as const;
const PERMISSION_MODE_IDS = ['default', 'acceptEdits', 'plan', 'auto', 'dontAsk', 'bypassPermissions'] as const;
const LABEL_IDS = LABEL_COLORS.map((color) => color.id) as [(typeof LABEL_COLORS)[number]['id'], ...(typeof LABEL_COLORS)[number]['id'][]];

const modelId = z.string().trim().min(1).max(200);

/**
 * An upload. A `path` sent by a client is dropped on purpose: the server
 * decides where attachments live, and a client must not be able to point a
 * message at an arbitrary file on the host.
 */
const attachmentSchema = z
  .object({
    id: z.string().max(100).optional(),
    kind: z.enum(['image', 'file']),
    name: z.string().trim().min(1).max(300),
    mediaType: z.string().trim().max(200),
    data: z.string().min(1, 'An attachment needs its data'),
    size: z.number().nonnegative().optional(),
  })
  .transform((attachment) => ({
    id: attachment.id ?? '',
    kind: attachment.kind,
    name: attachment.name,
    mediaType: attachment.mediaType || 'application/octet-stream',
    data: attachment.data,
    size: attachment.size ?? 0,
  }));

const attachments = z.array(attachmentSchema).max(20);

const newWorktreeSchema = z.strictObject({
  name: z.string().trim().max(120).optional(),
  baseBranch: z.string().trim().min(1).max(250).optional(),
  existingBranch: z.string().trim().min(1).max(250).optional(),
});

export const createSessionSchema = z
  .strictObject({
    // Left out for a chat that belongs to no project.
    projectId: z.string().min(1).max(100).optional(),
    workspaceId: z.string().min(1).max(100).optional(),
    newWorktree: z.union([z.boolean(), newWorktreeSchema]).optional(),
    prompt: z.string().max(2_000_000).optional(),
    attachments: attachments.optional(),
    title: z.string().max(200).optional(),
    model: modelId.nullable().optional(),
    effort: z.enum(EFFORT_IDS).nullable().optional(),
    permissionMode: z.enum(PERMISSION_MODE_IDS).optional(),
    // Ends up as a file name inside Claude Code's own folders, so only id characters are let through.
    resumeClaudeSessionId: z
      .string()
      .regex(/^[A-Za-z0-9][A-Za-z0-9_-]{7,99}$/, 'is not a Claude Code session id')
      .optional(),
    engine: z.enum(['claude', 'antigravity']).optional(),
  })
  .transform(({ newWorktree, ...rest }): CreateSessionBody => {
    // `false` means the same as leaving it out.
    return newWorktree === undefined || newWorktree === false ? rest : { ...rest, newWorktree };
  });

export const updateSessionSchema = z.strictObject({
  title: z.string().max(200).optional(),
  pinned: z.boolean().optional(),
  archived: z.boolean().optional(),
  model: modelId.nullable().optional(),
  effort: z.enum(EFFORT_IDS).nullable().optional(),
  permissionMode: z.enum(PERMISSION_MODE_IDS).optional(),
  label: z.enum(LABEL_IDS).nullable().optional(),
  labelUpdatedAt: z.number().int().nonnegative().optional(),
});

const reviewNoteSchema = z.object({
  path: z.string().min(1).max(2000),
  line: z.number().int().nonnegative(),
  side: z.enum(['old', 'new']),
  lineText: z.string().max(4000),
  note: z.string().trim().min(1).max(20_000),
});

export const sendMessageSchema = z.strictObject({
  text: z.string().max(2_000_000).default(''),
  attachments: attachments.optional(),
  delivery: z.enum(['queue', 'now']).optional(),
  reviewNotes: z.array(reviewNoteSchema).max(500).optional(),
});

export const requestResponseSchema = z.discriminatedUnion('kind', [
  z.strictObject({
    kind: z.literal('permission'),
    decision: z.enum(['allow', 'deny']),
    acceptSuggestionIds: z.array(z.string().max(100)).max(50).optional(),
    message: z.string().max(20_000).optional(),
  }),
  z.strictObject({
    kind: z.literal('question'),
    answers: z.record(z.string(), z.string().max(20_000)).default({}),
    skipped: z.boolean().optional(),
  }),
  z.strictObject({
    kind: z.literal('plan'),
    decision: z.enum(['approve', 'reject']),
    permissionMode: z.enum(PERMISSION_MODE_IDS).optional(),
    feedback: z.string().max(20_000).optional(),
  }),
]);

const transcriptQuerySchema = z.object({
  before: z.coerce.number().int().positive().optional(),
  limit: z.coerce.number().int().min(1).max(2000).optional(),
});

export const handoffSessionSchema = z.strictObject({
  targetEngine: z.enum(['claude', 'antigravity']),
  note: z.string().trim().max(20_000).optional(),
});

// Compile-time proof that the schemas still describe the protocol bodies.
type Assignable<T, _U extends T> = true;
export type SchemaChecks = [
  Assignable<CreateSessionBody, z.infer<typeof createSessionSchema>>,
  Assignable<UpdateSessionBody, z.infer<typeof updateSessionSchema>>,
  Assignable<SendMessageBody, z.infer<typeof sendMessageSchema>>,
  Assignable<RequestResponse, z.infer<typeof requestResponseSchema>>,
  Assignable<HandoffSessionBody, z.infer<typeof handoffSessionSchema>>,
];

/** Validate input, turning the first problem into a 400 a person can read. */
export function parse<S extends z.ZodType>(schema: S, value: unknown): z.infer<S> {
  const result = schema.safeParse(value ?? {});
  if (result.success) return result.data;
  const issue = result.error.issues[0];
  const where = issue && issue.path.length > 0 ? `${issue.path.join('.')}: ` : '';
  throw badRequest(`${where}${issue?.message ?? 'Invalid request'}`);
}

interface IdParams {
  id: string;
}
interface QueueParams extends IdParams {
  messageId: string;
}
interface RequestParams extends IdParams {
  requestId: string;
}
interface AttachmentParams extends IdParams {
  attachmentId: string;
}

type Ok = { ok: true };
const OK: Ok = { ok: true };

function queryString(query: unknown, key: string): string | undefined {
  const value = (query as Record<string, unknown> | null)?.[key];
  return typeof value === 'string' && value.trim() ? value.trim() : undefined;
}

/**
 * The session routes serve every engine. A session of the Antigravity desktop
 * app is handed to that module's service; everything else is Claude Code.
 * `ctx` is optional for tests that exercise this module alone.
 */
export function registerRoutes(app: FastifyInstance, manager: SessionManager, ctx?: AppContext): void {
  const sessions = `${API_PREFIX}/sessions`;
  const other = (id: string) => (ctx && ctx.db.sessions.get(id)?.engine === 'antigravity' ? ctx.services.antigravity : null);

  app.post(sessions, async (req): Promise<Session> => {
    const body = parse(createSessionSchema, req.body);
    if (body.engine === 'antigravity' && ctx) return ctx.services.antigravity.create(body);
    return manager.create(body);
  });

  // Registered before the `:id` routes so "read-all" is never taken for a session id.
  app.post(`${sessions}/read-all`, async (): Promise<Ok> => {
    manager.markAllRead();
    try {
      ctx?.services.antigravity.markAllRead();
    } catch {
      // Not registered.
    }
    return OK;
  });

  app.patch<{ Params: IdParams }>(`${sessions}/:id`, async (req): Promise<Session> => {
    const body = parse(updateSessionSchema, req.body);
    return (other(req.params.id) ?? manager).update(req.params.id, body);
  });

  app.delete<{ Params: IdParams }>(`${sessions}/:id`, async (req): Promise<Ok> => {
    await (other(req.params.id) ?? manager).remove(req.params.id);
    return OK;
  });

  app.get<{ Params: IdParams }>(`${sessions}/:id/transcript`, async (req): Promise<TranscriptPage> => {
    const query = parse(transcriptQuerySchema, req.query);
    const ag = other(req.params.id);
    return ag ? ag.transcript(req.params.id, query) : manager.transcript(req.params.id, query);
  });

  app.post<{ Params: IdParams }>(`${sessions}/:id/messages`, async (req): Promise<Ok & { queued: boolean }> => {
    const body = parse(sendMessageSchema, req.body);
    const { queued } = await (other(req.params.id) ?? manager).send(req.params.id, body);
    return { ok: true, queued };
  });

  app.post<{ Params: IdParams }>(`${sessions}/:id/interrupt`, async (req): Promise<Ok> => {
    await (other(req.params.id) ?? manager).interrupt(req.params.id);
    return OK;
  });

  app.post<{ Params: IdParams }>(`${sessions}/:id/read`, async (req): Promise<Session> => {
    return (other(req.params.id) ?? manager).markRead(req.params.id);
  });

  app.post<{ Params: IdParams }>(`${sessions}/:id/retry`, async (req): Promise<Ok> => {
    await (other(req.params.id) ?? manager).retry(req.params.id);
    return OK;
  });

  app.delete<{ Params: QueueParams }>(
    `${sessions}/:id/queue/:messageId`,
    async (req): Promise<Session> => manager.removeQueued(req.params.id, req.params.messageId),
  );

  app.post<{ Params: QueueParams }>(`${sessions}/:id/queue/:messageId/send-now`, async (req): Promise<Session> => {
    return (other(req.params.id) ?? manager).sendQueuedNow(req.params.id, req.params.messageId);
  });

  app.get<{ Params: AttachmentParams }>(`${sessions}/:id/attachments/:attachmentId`, async (req): Promise<AttachmentContent> => {
    return (other(req.params.id) ?? manager).attachment(req.params.id, req.params.attachmentId);
  });

  app.get<{ Params: IdParams }>(`${sessions}/:id/export`, async (req, reply): Promise<string> => {
    const ag = other(req.params.id);
    if (ag) await ag.transcript(req.params.id, { limit: 1 });
    const { fileName, markdown } = manager.exportMarkdown(req.params.id);
    void reply
      .type('text/markdown; charset=utf-8')
      .header('Content-Disposition', `attachment; filename="${fileName}"`)
      .header('Cache-Control', 'no-store');
    return markdown;
  });

  app.post<{ Params: IdParams }>(`${sessions}/:id/handoff`, async (req): Promise<Session> => {
    const body = parse(handoffSessionSchema, req.body);
    if (!ctx) throw conflict('Cross-engine handoff needs the full daemon context', 'handoff_unavailable');
    const source = ctx.db.sessions.require(req.params.id);
    const sourceEngine = source.engine ?? 'claude';
    const ag = other(req.params.id);
    if (ag) await ag.transcript(req.params.id, { limit: 40 });
    const items = ctx.db.transcripts.all(req.params.id);
    const turns = items
      .filter((item): item is Extract<(typeof items)[number], { kind: 'user' | 'assistant' }> =>
        (item.kind === 'user' || item.kind === 'assistant') && Boolean(item.text.trim()),
      )
      .slice(-8);

    const workspace = ctx.db.workspaces.get(source.workspaceId);
    const fromName = sourceEngine === 'antigravity' ? 'Antigravity' : 'Claude Code';
    const lines: string[] = [
      `Continuing session "${source.title}" handed off from ${fromName}.`,
      ...(workspace ? [`Workspace: ${workspace.path}`] : []),
    ];
    if (turns.length) {
      lines.push('', 'Recent conversation context:');
      for (const turn of turns) {
        const who = turn.kind === 'user' ? 'User' : fromName;
        lines.push(`[${who}]: ${clip(turn.text.trim(), 1200)}`);
      }
    }
    if (source.lastError) {
      lines.push('', `Previous engine stopped with error: ${clip(source.lastError, 500)}`);
    }
    lines.push('', body.note?.trim() || 'Continue from the current workspace state and finish the task.');
    const prompt = lines.join('\n');
    const project = ctx.db.projects.get(source.projectId);
    const createBody: CreateSessionBody = {
      engine: body.targetEngine,
      ...(project && !project.isChats ? { projectId: source.projectId, workspaceId: source.workspaceId } : {}),
      title: source.title,
      prompt,
    };
    return body.targetEngine === 'antigravity' ? ctx.services.antigravity.create(createBody) : manager.create(createBody);
  });

  app.post<{ Params: RequestParams }>(`${sessions}/:id/requests/:requestId`, async (req): Promise<Ok> => {
    const response = parse(requestResponseSchema, req.body);
    const ag = other(req.params.id);
    if (ag) await ag.answerRequest(req.params.id, req.params.requestId, response);
    else manager.answerRequest(req.params.id, req.params.requestId, response);
    return OK;
  });

  const claude = `${API_PREFIX}/claude`;

  app.get(`${claude}/models`, async (): Promise<ModelInfo[]> => manager.models());

  app.get(`${claude}/commands`, async (req): Promise<SlashCommandInfo[]> => {
    return manager.commands(queryString(req.query, 'workspaceId'));
  });

  app.get(`${claude}/account`, async (): Promise<AccountInfo> => manager.catalog.accountFresh());

  app.post(`${claude}/limits/refresh`, async (): Promise<AccountInfo> => {
    await manager.catalog.refreshLimits();
    return manager.catalog.accountFresh();
  });

  app.get(`${claude}/environment`, async (req): Promise<ClaudeEnvironment> => {
    return manager.environment(queryString(req.query, 'workspaceId'));
  });

  app.get(`${claude}/importable`, async (req): Promise<ImportableSession[]> => {
    const projectId = queryString(req.query, 'projectId');
    if (!projectId) throw badRequest('projectId is required');
    return manager.importable(projectId);
  });
}
