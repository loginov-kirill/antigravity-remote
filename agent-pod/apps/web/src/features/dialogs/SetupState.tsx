import { useState } from 'react';
import { Check, ChevronDown, ChevronRight, TriangleAlert } from 'lucide-react';
import type { Workspace } from '@pod/protocol';

type SetupStateName = Workspace['setup']['state'];

const TEXT: Record<Exclude<SetupStateName, 'none'>, string> = {
  running: 'Setting up',
  done: 'Setup done',
  failed: 'Setup failed',
};

/** Compact status of the setup script, for a worktree row. Renders nothing when no script ran. */
export function SetupPill({ state }: { state: SetupStateName }) {
  if (state === 'none') return null;
  return (
    <span className="tint-pill dlg-setup-pill" data-setup={state}>
      {state === 'running' ? <span className="spinner" aria-hidden="true" /> : null}
      {state === 'done' ? <Check size={10} strokeWidth={3} aria-hidden="true" /> : null}
      {state === 'failed' ? <TriangleAlert size={10} aria-hidden="true" /> : null}
      {TEXT[state]}
    </span>
  );
}

export function SetupLog({ log }: { log: string }) {
  return (
    <pre className="dlg-log mono" tabIndex={0} aria-label="Setup script output">
      {log}
    </pre>
  );
}

/**
 * The setup script of a fresh worktree: its state and, on demand, the tail
 * of its output. A failed run opens the log by itself.
 */
export function SetupState({ workspace, expanded }: { workspace: Workspace; expanded?: boolean }) {
  const { state, log } = workspace.setup;
  const [open, setOpen] = useState<boolean | null>(null);
  if (state === 'none') return null;
  const shown = open ?? (state === 'failed' || (Boolean(expanded) && state === 'running'));
  return (
    <div className="dlg-setup">
      <div className="dlg-setup-head">
        <SetupPill state={state} />
        <span className="dlg-muted">
          {state === 'running'
            ? 'The setup script is running. A session can start right away.'
            : state === 'done'
              ? 'The setup script finished.'
              : 'The setup script failed. The worktree itself is ready.'}
        </span>
        {log ? (
          <button type="button" className="btn ghost sm" aria-expanded={shown} onClick={() => setOpen(!shown)}>
            {shown ? <ChevronDown size={12} aria-hidden="true" /> : <ChevronRight size={12} aria-hidden="true" />}
            Log
          </button>
        ) : null}
      </div>
      {shown && log ? <SetupLog log={log} /> : null}
    </div>
  );
}
