import type { EpochMs, ToolItem } from '@pod/protocol';

/**
 * Which files the agent touched, read off the tool items of a transcript. The
 * daemon writes tool summaries as "Edit src/app.ts", with the path relative
 * to the workspace, so the path is taken from there rather than guessed from
 * the raw input and the folder the session runs in.
 */

const EDIT_TOOLS = new Set(['Edit', 'Write', 'MultiEdit', 'NotebookEdit']);
const SUMMARY_PREFIX = /^(?:Edit notebook|Edit|Write)\s+(.+)$/;

/** Files edited within the last two minutes are worth pointing at. */
export const RECENT_EDIT_MS = 120_000;
/** Up to here an edit reads as "just now". */
export const HOT_EDIT_MS = 20_000;

/** The workspace-relative path an edit tool worked on, or null for anything else. */
export function editedPathOf(item: Pick<ToolItem, 'kind' | 'name' | 'summary'>): string | null {
  if (item.kind !== 'tool' || !EDIT_TOOLS.has(item.name)) return null;
  const match = SUMMARY_PREFIX.exec(item.summary.trim());
  const path = match?.[1]?.trim();
  if (!path) return null;
  // A file outside the workspace ("~/notes.md", "/etc/hosts") has no row in the tree.
  if (path.startsWith('/') || path.startsWith('~') || path.startsWith('..')) return null;
  return path.replace(/^\.\//, '');
}

/** Added and removed lines of a unified diff, as the review panel would count them. */
export function countDiffLines(diff: string | null): { insertions: number; deletions: number } {
  let insertions = 0;
  let deletions = 0;
  if (!diff) return { insertions, deletions };
  for (const line of diff.split('\n')) {
    if (line.startsWith('+++') || line.startsWith('---')) continue;
    if (line.startsWith('+')) insertions += 1;
    else if (line.startsWith('-')) deletions += 1;
  }
  return { insertions, deletions };
}

export type Freshness = 'hot' | 'warm' | null;

/** How recent an edit is: "hot" right after it, "warm" for a while, then nothing. */
export function freshness(editedAt: EpochMs | undefined, now: EpochMs): Freshness {
  if (editedAt === undefined) return null;
  const age = now - editedAt;
  if (age < 0) return 'hot';
  if (age < HOT_EDIT_MS) return 'hot';
  if (age < RECENT_EDIT_MS) return 'warm';
  return null;
}

/** Record an edit and drop the ones nobody would still look at. */
export function withEdit(
  edits: Readonly<Record<string, EpochMs>>,
  path: string,
  now: EpochMs,
): Record<string, EpochMs> {
  const next: Record<string, EpochMs> = {};
  for (const [existing, ts] of Object.entries(edits)) if (now - ts < RECENT_EDIT_MS) next[existing] = ts;
  next[path] = now;
  return next;
}

/**
 * The freshness of a folder: that of its newest edited file, so a closed
 * folder still shows that something changed inside it.
 */
export function folderFreshness(edits: Readonly<Record<string, EpochMs>> | undefined, dir: string, now: EpochMs): Freshness {
  if (!edits) return null;
  const prefix = `${dir}/`;
  let newest: EpochMs | undefined;
  for (const [path, ts] of Object.entries(edits)) {
    if (path.startsWith(prefix) && (newest === undefined || ts > newest)) newest = ts;
  }
  return freshness(newest, now);
}
