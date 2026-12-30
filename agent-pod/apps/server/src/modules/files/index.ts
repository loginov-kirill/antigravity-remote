import { z } from 'zod';
import { API_PREFIX, type FileContent, type FileEntry } from '@pod/protocol';
import type { AppContext, PodModule } from '../../core/context.ts';
import { createLogger } from '../../core/log.ts';
import { badRequest } from '../../util/errors.ts';
import { readFileContent, writeFileContent } from './content.ts';
import { listDirectory } from './listing.ts';
import { FileIndex, SEARCH_DEFAULT_LIMIT, SEARCH_MAX_LIMIT } from './search.ts';

const log = createLogger('files');

const writeBody = z.strictObject({
  path: z.string().min(1).max(4096),
  content: z.string(),
  expectedMtime: z.number().nonnegative().optional(),
});

type WorkspaceParams = { Params: { id: string } };

function firstString(value: unknown): string | undefined {
  if (typeof value === 'string') return value;
  if (Array.isArray(value) && typeof value[0] === 'string') return value[0];
  return undefined;
}

function clampLimit(raw: string | undefined): number {
  const parsed = Number.parseInt(raw ?? '', 10);
  if (!Number.isFinite(parsed)) return SEARCH_DEFAULT_LIMIT;
  return Math.min(Math.max(parsed, 1), SEARCH_MAX_LIMIT);
}

/** The git module may still be starting, or absent in a test: a save must not fail over it. */
function refreshGitSummary(ctx: AppContext, workspaceId: string): void {
  try {
    void ctx.services.git.refreshSummary(workspaceId).catch((err: unknown) => {
      log.debug('Git summary refresh after a save failed', err);
    });
  } catch (err) {
    log.debug('Git summary refresh after a save is not available', err);
  }
}

export function createFilesModule(): PodModule {
  let index: FileIndex | null = null;

  return {
    name: 'files',

    register(app, ctx) {
      const fileIndex = new FileIndex(ctx.env);
      index = fileIndex;
      const rootOf = (id: string) => ctx.db.workspaces.require(id).path;

      app.get<WorkspaceParams>(`${API_PREFIX}/workspaces/:id/files`, async (req): Promise<FileEntry[]> => {
        const query = req.query as Record<string, unknown>;
        return listDirectory(rootOf(req.params.id), firstString(query.dir) ?? '', ctx.env);
      });

      app.get<WorkspaceParams>(`${API_PREFIX}/workspaces/:id/files/search`, async (req): Promise<FileEntry[]> => {
        const query = req.query as Record<string, unknown>;
        return fileIndex.search(
          req.params.id,
          rootOf(req.params.id),
          firstString(query.q) ?? '',
          clampLimit(firstString(query.limit)),
        );
      });

      app.get<WorkspaceParams>(`${API_PREFIX}/workspaces/:id/file`, async (req): Promise<FileContent> => {
        const query = req.query as Record<string, unknown>;
        const root = rootOf(req.params.id);
        const file = firstString(query.path);
        if (!file) throw badRequest('Query parameter "path" is required');
        return readFileContent(root, file);
      });

      app.put<WorkspaceParams>(`${API_PREFIX}/workspaces/:id/file`, async (req): Promise<FileContent> => {
        const root = rootOf(req.params.id);
        const parsed = writeBody.safeParse(req.body);
        if (!parsed.success) {
          const issue = parsed.error.issues[0];
          const where = issue && issue.path.length ? `${issue.path.join('.')}: ` : '';
          throw badRequest(`Invalid body. ${where}${issue?.message ?? 'Expected { path, content, expectedMtime? }'}`);
        }
        const written = await writeFileContent(root, parsed.data);
        fileIndex.clear(); // A new file should be searchable at once.
        refreshGitSummary(ctx, req.params.id);
        return written;
      });
    },

    stop() {
      index?.clear();
      index = null;
    },
  };
}

export const filesModule: PodModule = createFilesModule();
