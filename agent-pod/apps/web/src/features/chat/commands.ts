import type { Id, SessionEngine, SlashCommandInfo } from '@pod/protocol';
import { api } from '../../lib/api.ts';

export const EMPTY_COMMANDS: readonly SlashCommandInfo[] = [];

const cache = new Map<string, Promise<SlashCommandInfo[]>>();

/**
 * The slash commands of a workspace. Loaded once and shared by every composer
 * on it. Antigravity sessions get the app's own commands, the same in every
 * workspace.
 */
export function loadCommands(workspaceId: Id, engine: SessionEngine = 'claude'): Promise<SlashCommandInfo[]> {
  const key = engine === 'antigravity' ? 'antigravity' : workspaceId;
  let pending = cache.get(key);
  if (!pending) {
    pending = (engine === 'antigravity' ? api.antigravity.commands() : api.claude.commands(workspaceId))
      // Names are stored without the slash, whichever way the daemon reports them.
      .then((commands) => commands.map((command) => ({ ...command, name: command.name.replace(/^\/+/, '') })));
    // A failed load is not kept, so opening the list again retries.
    pending.catch(() => {
      if (cache.get(key) === pending) cache.delete(key);
    });
    cache.set(key, pending);
  }
  return pending;
}
