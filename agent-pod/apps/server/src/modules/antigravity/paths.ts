import os from 'node:os';
import path from 'node:path';

/** Where the Antigravity desktop app keeps its data on this machine. */
export interface AntigravityPaths {
  /** `~/.gemini/antigravity`: the conversation index, per-conversation folders and annotations. */
  home: string;
  summariesDb: string;
  /** One folder per conversation, with the transcript the app writes while it works. */
  brainDir: string;
  annotationsDir: string;
  /** Files that name the DevTools port of a running app. Several, because the app has had several names. */
  devToolsPortFiles: string[];
}

export function antigravityPaths(homeDir: string = os.homedir()): AntigravityPaths {
  const home = path.join(homeDir, '.gemini', 'antigravity');
  const support = path.join(homeDir, 'Library', 'Application Support');
  return {
    home,
    summariesDb: path.join(home, 'conversation_summaries.db'),
    brainDir: path.join(home, 'brain'),
    annotationsDir: path.join(home, 'annotations'),
    devToolsPortFiles: ['Antigravity', 'Antigravity 2', 'Antigravity-2'].map((name) =>
      path.join(support, name, 'DevToolsActivePort'),
    ),
  };
}

/** The transcript the app writes for one conversation. The full one when it exists, the short one otherwise. */
export function transcriptFiles(paths: Pick<AntigravityPaths, 'brainDir'>, conversationId: string): string[] {
  const logs = path.join(paths.brainDir, conversationId, '.system_generated', 'logs');
  return [path.join(logs, 'transcript_full.jsonl'), path.join(logs, 'transcript.jsonl')];
}

export function annotationFile(paths: Pick<AntigravityPaths, 'annotationsDir'>, conversationId: string): string {
  return path.join(paths.annotationsDir, `${conversationId}.pbtxt`);
}

/** The folder a conversation may read attachments from: its own brain folder. */
export function conversationDir(paths: Pick<AntigravityPaths, 'brainDir'>, conversationId: string): string {
  return path.join(paths.brainDir, conversationId);
}
