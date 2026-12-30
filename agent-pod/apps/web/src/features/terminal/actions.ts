import type { Id, TerminalInfo } from '@pod/protocol';
import { guard } from '../../lib/actions.ts';
import { api } from '../../lib/api.ts';
import { data } from '../../state/store.ts';
import { ui } from '../../state/ui.ts';
import { estimateGrid, type Grid } from './grid.ts';

export interface CreateTerminalOptions {
  kind: 'shell' | 'claude';
  /** With kind `claude`: the Pod session whose conversation the CLI resumes. */
  sessionId?: Id | null;
  size?: Grid;
}

/** Size for a terminal created away from the panel, e.g. from a menu. */
function fallbackGrid(workspaceId: Id): Grid {
  const sibling = Object.values(data().terminals).find((t) => t.workspaceId === workspaceId && !t.exited);
  if (sibling) return { cols: sibling.cols, rows: sibling.rows };
  // Top bar, panel tab strip and terminal tab strip sit above the screen.
  return estimateGrid(ui().rightWidth, window.innerHeight - 120);
}

/** Start a terminal in a workspace and make it the active one. */
export async function createTerminal(workspaceId: Id, options: CreateTerminalOptions): Promise<TerminalInfo | undefined> {
  const size = options.size ?? fallbackGrid(workspaceId);
  const terminal = await guard(
    api.terminals.create(workspaceId, {
      cols: size.cols,
      rows: size.rows,
      kind: options.kind,
      sessionId: options.kind === 'claude' ? (options.sessionId ?? undefined) : undefined,
    }),
    options.kind === 'claude' ? 'Could not open Claude Code' : 'Could not open a terminal',
  );
  if (terminal) ui().setActiveTerminal(workspaceId, terminal.id);
  return terminal;
}

/** Kill the process behind a terminal and remove it from the list. */
export async function closeTerminal(terminalId: Id): Promise<void> {
  await guard(api.terminals.remove(terminalId), 'Could not close the terminal');
}

/**
 * Open the real Claude Code CLI on a session's conversation and show it in
 * the Terminal tab of the right panel. A CLI that is already running for the
 * session is brought to the front instead of starting a second one.
 */
export async function openClaudeTerminal(workspaceId: Id, sessionId: Id | null): Promise<void> {
  const running = sessionId
    ? Object.values(data().terminals).find(
        (t) => t.workspaceId === workspaceId && t.kind === 'claude' && t.sessionId === sessionId && !t.exited,
      )
    : undefined;
  if (running) {
    ui().setActiveTerminal(workspaceId, running.id);
  } else {
    const created = await createTerminal(workspaceId, { kind: 'claude', sessionId });
    if (!created) return;
  }
  ui().openRight('terminal');
}
