import type { ResultItem, Workspace } from '@pod/protocol';
import { formatCost, formatDuration } from '../../lib/format.ts';

/** Elapsed time of one step: milliseconds under a second, then the usual "42s" / "1m 12s". */
export function formatElapsed(ms: number): string {
  if (ms < 1000) return `${Math.max(0, Math.round(ms))}ms`;
  return formatDuration(ms);
}

/**
 * The quiet footer of a turn, e.g. "Done · 1m 12s · 5 turns · est. $0.04".
 * The cost is Claude Code's own estimate, so it is always labeled as one.
 */
export function resultLine(item: Pick<ResultItem, 'ok' | 'durationMs' | 'numTurns' | 'costUsd'>): string {
  const parts = [item.ok ? 'Done' : 'Failed'];
  if (item.durationMs > 0) parts.push(formatDuration(item.durationMs));
  if (item.numTurns > 0) parts.push(`${item.numTurns} turn${item.numTurns === 1 ? '' : 's'}`);
  if (item.costUsd > 0) parts.push(`est. ${formatCost(item.costUsd)}`);
  return parts.join(' · ');
}

/** Context window fill for the status line. Null when Claude Code has not reported it. */
export function contextFillLabel(fill: number | null | undefined): { text: string; high: boolean } | null {
  if (fill === null || fill === undefined || !Number.isFinite(fill)) return null;
  const percent = Math.round(Math.min(1, Math.max(0, fill)) * 100);
  return { text: `Context ${percent}%`, high: fill > 0.8 };
}

/** Where a session runs, for the empty conversation: the branch, or the worktree and its branch. */
export function workspaceLabel(workspace: Pick<Workspace, 'name' | 'kind' | 'branch'> | undefined): string | null {
  if (!workspace) return null;
  if (workspace.kind === 'main') return workspace.branch ?? 'Main checkout';
  if (workspace.branch && workspace.branch !== workspace.name) return `${workspace.name} · ${workspace.branch}`;
  return workspace.name;
}

/** First line of a text, shortened, for one-line previews. */
export function firstLine(text: string, max = 140): string {
  const line =
    text
      .split('\n')
      .map((part) => part.trim())
      .find(Boolean) ?? '';
  return line.length > max ? `${line.slice(0, max - 3)}...` : line;
}

/** The end of a long text, cut at a line start, for the live thinking preview. */
export function textTail(text: string, max = 700): string {
  const trimmed = text.replace(/\s+$/, '');
  if (trimmed.length <= max) return trimmed;
  const tail = trimmed.slice(-max);
  const lineStart = tail.indexOf('\n');
  return lineStart >= 0 && lineStart < tail.length - 1 ? tail.slice(lineStart + 1) : tail;
}

/** Text without the inline markers of markdown, for places that show it as plain text. */
export function plainInline(text: string): string {
  return text.replace(/\*\*|`/g, '').replace(/^#{1,6}\s+/gm, '');
}
