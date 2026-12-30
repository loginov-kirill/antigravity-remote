import type { TranscriptItem } from '@pod/protocol';

/** What a background task told the agent: which one, how it went, and what it printed. */
export interface TaskReport {
  title: string;
  /** The output or the command, empty when the report carries none. */
  detail: string;
  outcome: 'done' | 'failed' | 'canceled' | 'running';
}

/**
 * Read a background task report out of a notice, or null when the notice is
 * something else. Transcripts mirrored before reports had their own code carry
 * them as `system`, partly in the app's raw wording, so both are understood.
 */
export function taskReportOf(item: TranscriptItem): TaskReport | null {
  if (item.kind !== 'notice' || (item.code !== 'task' && item.code !== 'system')) return null;

  const running = /^Background command (?:is )?still running after ([^\s:]+):?\s*([\s\S]*)$/.exec(item.text);
  if (running) {
    return { title: `Background task still running after ${running[1]}`, detail: (running[2] ?? '').trim(), outcome: 'running' };
  }

  const canceled = /^Task (?:id "[^"]*?)?task-(\d+)"? (?:was )?canceled\b/.exec(item.text);
  if (canceled) return { title: `Background task ${canceled[1]} canceled`, detail: '', outcome: 'canceled' };

  const ended = /^Task task-(\d+) (finished|failed with code -?\d+)(?:: ([\s\S]*)|\.)$/.exec(item.text);
  if (!ended) return null;
  const output = (ended[3] ?? '').trim();
  return {
    title: `Background task ${ended[1]} ${ended[2]}`,
    // Older reports of a long output hold only a note about a file in the app's data folder.
    detail: output.startsWith("The tool's output was truncated") ? '' : output,
    outcome: ended[2] === 'finished' ? 'done' : 'failed',
  };
}
