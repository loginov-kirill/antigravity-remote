import type { FastifyInstance } from 'fastify';
import {
  API_PREFIX,
  type AntigravityInfo,
  type ClaudeEnvironment,
  type ModelInfo,
  type SlashCommandInfo,
} from '@pod/protocol';
import { ANTIGRAVITY_BUILTIN_COMMANDS } from './environment.ts';
import type { AntigravityManager } from './manager.ts';

interface IdParams {
  id: string;
}

type Ok = { ok: true };
const OK: Ok = { ok: true };

/** Re-exported for tests and callers expecting the built-in command list. */
export const ANTIGRAVITY_COMMANDS: SlashCommandInfo[] = [...ANTIGRAVITY_BUILTIN_COMMANDS];

function queryString(query: unknown, key: string): string | undefined {
  const value = (query as Record<string, unknown> | null)?.[key];
  return typeof value === 'string' && value.trim() ? value.trim() : undefined;
}

export function registerRoutes(app: FastifyInstance, manager: AntigravityManager): void {
  const base = `${API_PREFIX}/antigravity`;

  app.get(`${base}/status`, async (): Promise<AntigravityInfo> => manager.info());

  app.post(`${base}/rescan`, async (): Promise<AntigravityInfo> => manager.rescan());

  app.post(`${base}/limits/refresh`, async (): Promise<AntigravityInfo> => manager.refreshQuotas());

  app.post(`${base}/launch`, async (): Promise<AntigravityInfo> => manager.launch());

  app.get(`${base}/models`, async (): Promise<ModelInfo[]> => manager.models());

  app.get(`${base}/commands`, async (): Promise<SlashCommandInfo[]> => manager.commands());

  app.get(`${base}/environment`, async (req): Promise<ClaudeEnvironment> => {
    return manager.environment(queryString(req.query, 'workspaceId'));
  });

  app.post<{ Params: IdParams }>(`${base}/sessions/:id/open`, async (req): Promise<Ok> => {
    await manager.open(req.params.id);
    return OK;
  });
}
