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

/** The transcript files for one conversation across live `brain/` and the `vault/brain/` archive tier. */
export function transcriptFiles(paths: Pick<AntigravityPaths, 'brainDir' | 'home'>, conversationId: string): string[] {
  const vaultBrain = path.join(paths.home ?? path.dirname(paths.brainDir), 'vault', 'brain');
  const out: string[] = [];
  for (const base of [paths.brainDir, vaultBrain]) {
    const logs = path.join(base, conversationId, '.system_generated', 'logs');
    out.push(path.join(logs, 'transcript_full.jsonl'), path.join(logs, 'transcript.jsonl'));
  }
  return out;
}

export function annotationFile(paths: Pick<AntigravityPaths, 'annotationsDir'>, conversationId: string): string {
  return path.join(paths.annotationsDir, `${conversationId}.pbtxt`);
}

/** The folder a conversation may read attachments from: its live brain folder (plus `vault/brain/<id>`). */
export function conversationDir(paths: Pick<AntigravityPaths, 'brainDir'>, conversationId: string): string {
  return path.join(paths.brainDir, conversationId);
}

export function conversationDirs(paths: Pick<AntigravityPaths, 'brainDir' | 'home'>, conversationId: string): string[] {
  const vaultBrain = path.join(paths.home ?? path.dirname(paths.brainDir), 'vault', 'brain');
  return [path.join(paths.brainDir, conversationId), path.join(vaultBrain, conversationId)];
}
