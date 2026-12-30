import type { ImportableSession } from '@pod/protocol';

/** What a conversation found on disk is called in the list: its summary, else how it started. */
export function importableTitle(item: Pick<ImportableSession, 'summary' | 'firstPrompt'>): string {
  return item.summary.trim() || item.firstPrompt?.trim() || 'Untitled conversation';
}

/** Newest first, narrowed by a case-insensitive match on summary, first prompt and branch. */
export function filterImportable(items: readonly ImportableSession[], filter: string): ImportableSession[] {
  const needle = filter.trim().toLowerCase();
  const sorted = [...items].sort((a, b) => b.lastModified - a.lastModified);
  if (!needle) return sorted;
  return sorted.filter((item) =>
    [item.summary, item.firstPrompt, item.gitBranch].some((text) => text?.toLowerCase().includes(needle)),
  );
}
