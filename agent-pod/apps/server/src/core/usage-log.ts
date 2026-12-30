import fs from 'node:fs';
import path from 'node:path';
import type { EpochMs, Id } from '@pod/protocol';

/** One finished turn. Written by the claude module, read by analytics. */
export interface UsageEntry {
  ts: EpochMs;
  sessionId: Id;
  projectId: Id;
  model: string | null;
  inputTokens: number;
  outputTokens: number;
  cacheReadTokens: number;
  cacheCreationTokens: number;
  costUsd: number;
  /** Agent turns inside this run, as reported by Claude Code. */
  turns: number;
  durationMs: number;
}

function file(dataDir: string): string {
  return path.join(dataDir, 'usage.jsonl');
}

export function appendUsage(dataDir: string, entry: UsageEntry): void {
  fs.appendFile(file(dataDir), `${JSON.stringify(entry)}\n`, { mode: 0o600 }, () => {});
}

export function readUsage(dataDir: string, sinceTs: EpochMs = 0): UsageEntry[] {
  let raw = '';
  try {
    raw = fs.readFileSync(file(dataDir), 'utf8');
  } catch {
    return [];
  }
  const entries: UsageEntry[] = [];
  for (const line of raw.split('\n')) {
    if (!line) continue;
    try {
      const entry = JSON.parse(line) as UsageEntry;
      if (entry.ts >= sinceTs) entries.push(entry);
    } catch {
      // Torn line: skip.
    }
  }
  return entries;
}
