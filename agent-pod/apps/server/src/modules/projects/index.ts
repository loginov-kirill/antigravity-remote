import {
  API_PREFIX,
  type CreateWorkspaceBody,
  type Project,
  type RemoveWorkspaceBody,
  type Workspace,
} from '@pod/protocol';
import type { AppContext, PodModule } from '../../core/context.ts';
import { ProjectsService } from './service.ts';

interface IdParams {
  id: string;
}

type Ok = { ok: true };

// One service per running app, so tests that boot several apps in a row do not share state.
const services = new WeakMap<AppContext, ProjectsService>();

/**
 * Projects (folders) and their workspaces: the main checkout plus one git
 * worktree per parallel line of work.
 */
export const projectsModule: PodModule = {
  name: 'projects',

  register(app, ctx) {
    const service = new ProjectsService(ctx);
    services.set(ctx, service);

    // Plain functions rather than the instance, so callers may pass the methods around freely.
    ctx.services.worktrees = {
      ensureMainWorkspace: (projectId) => service.ensureMainWorkspace(projectId),
      ensureChatsProject: () => service.ensureChatsProject(),
      ensureProject: (dir) => service.ensureProject(dir),
      createWorkspace: (projectId, body) => service.createWorkspace(projectId, body),
      removeWorkspace: (workspaceId, body) => service.removeWorkspace(workspaceId, body),
    };

    app.post(`${API_PREFIX}/projects`, async (req): Promise<Project> => service.addProject(req.body));

    app.patch<{ Params: IdParams }>(
      `${API_PREFIX}/projects/:id`,
      async (req): Promise<Project> => service.updateProject(req.params.id, req.body),
    );

    app.delete<{ Params: IdParams }>(`${API_PREFIX}/projects/:id`, async (req): Promise<Ok> => {
      await service.deleteProject(req.params.id);
      return { ok: true };
    });

    app.get<{ Params: IdParams }>(`${API_PREFIX}/projects/:id/branches`, async (req) =>
      service.listBranches(req.params.id),
    );

    // The body types below are what clients should send, not a promise: the service
    // validates every body itself, because other modules call it directly too.
    app.post<{ Params: IdParams; Body: CreateWorkspaceBody | null }>(
      `${API_PREFIX}/projects/:id/workspaces`,
      async (req): Promise<Workspace> => service.createWorkspace(req.params.id, req.body ?? {}),
    );

    app.delete<{ Params: IdParams; Body: RemoveWorkspaceBody | null }>(
      `${API_PREFIX}/workspaces/:id`,
      async (req): Promise<Ok> => {
        await service.removeWorkspace(req.params.id, req.body ?? {});
        return { ok: true };
      },
    );
  },

  async start(ctx) {
    await services.get(ctx)?.start();
  },

  stop(ctx) {
    services.get(ctx)?.stop();
  },
};
