import { useId, useMemo, useState } from 'react';
import { ArrowDownToLine, GitMerge, Trash2 } from 'lucide-react';
import type { GitStatus, Id, MergeStrategy } from '@pod/protocol';
import { guard } from '../../lib/actions.ts';
import { api } from '../../lib/api.ts';
import { data, useData, useWorkspace } from '../../state/store.ts';
import type { GitAction } from './CommitBox.tsx';
import { plural } from './logic.ts';

export interface FinishBoxProps {
  workspaceId: Id;
  status: GitStatus;
  busy: ReadonlySet<string>;
  act: GitAction;
}

const STRATEGIES: { id: MergeStrategy; label: string; hint: string }[] = [
  { id: 'merge', label: 'Merge commit', hint: 'Keeps every commit of the branch and adds one that joins them' },
  { id: 'ff', label: 'Fast-forward', hint: 'Moves the base branch forward. Only when it has not moved since' },
  { id: 'squash', label: 'Squash', hint: 'One commit on the base branch with everything the branch did' },
];

/** "origin/main" reads as "main" to a person. */
export function shortBase(base: string): string {
  const slash = base.indexOf('/');
  return slash === -1 ? base : base.slice(slash + 1);
}

/**
 * Finishing a worktree: bring it up to date with its base branch, merge it
 * back, and let the worktree go. Only worktrees have this; the main checkout
 * is the base.
 */
export function FinishBox({ workspaceId, status, busy, act }: FinishBoxProps) {
  const workspace = useWorkspace(workspaceId);
  const sessionCount = useData((s) => Object.values(s.sessions).filter((session) => session.workspaceId === workspaceId).length);
  const [open, setOpen] = useState(false);
  const [strategy, setStrategy] = useState<MergeStrategy>('merge');
  const [remove, setRemove] = useState(true);
  const [message, setMessage] = useState('');
  const [removing, setRemoving] = useState(false);
  const messageId = useId();

  const base = status.baseBranch ? shortBase(status.baseBranch) : null;
  const dirty = status.changes.length > 0;
  const gitBusy = useMemo(
    () => ['rebase', 'merge', 'commit', 'push', 'pull', 'pr'].some((key) => busy.has(key)) || removing,
    [busy, removing],
  );

  if (!workspace || workspace.kind !== 'worktree' || !base || !status.branch || status.branch === base) return null;

  const update = async () => {
    const next = await act('rebase', () => api.git.rebase(workspaceId));
    if (next) data().toast('success', `Updated from ${base}`);
  };

  const merge = async () => {
    const next = await act('merge', () => api.git.mergeIntoBase(workspaceId, { strategy, message: message.trim() || undefined }));
    if (!next) return;
    data().toast('success', `Merged ${status.branch} into ${base}`);
    setOpen(false);
    if (!remove) return;
    setRemoving(true);
    const gone = await guard(api.workspaces.remove(workspaceId, { deleteBranch: true }), 'The worktree could not be removed');
    setRemoving(false);
    if (gone) data().toast('success', 'Worktree and branch removed');
  };

  const summary: string[] = [];
  if (status.baseAhead > 0) summary.push(`${plural(status.baseAhead, 'commit')} ahead of ${base}`);
  if (status.baseBehind > 0) summary.push(`${status.baseBehind} behind`);
  if (!summary.length) summary.push(`Even with ${base}`);

  return (
    <div className="rv-finish" role="group" aria-label="Finish this branch">
      <div className="rv-finish-row">
        <GitMerge size={14} className="rv-finish-icon" aria-hidden="true" />
        <span className="rv-finish-text truncate" title={summary.join(', ')}>
          {summary.join(' · ')}
        </span>
        <span className="rv-space" />
        {status.baseBehind > 0 ? (
          <button
            type="button"
            className="btn sec sm"
            disabled={gitBusy || dirty}
            title={dirty ? 'Commit or discard the changes first' : `Rebase this branch onto the newest ${base}`}
            onClick={() => void update()}
          >
            {busy.has('rebase') ? <span className="spinner" aria-hidden="true" /> : <ArrowDownToLine size={13} aria-hidden="true" />}
            Update from {base}
          </button>
        ) : null}
        {status.baseAhead > 0 ? (
          <button
            type="button"
            className="btn sm"
            aria-expanded={open}
            disabled={(gitBusy && !busy.has('merge')) || dirty}
            title={dirty ? 'Commit or discard the changes first' : `Bring this work into ${base}`}
            onClick={() => setOpen((value) => !value)}
          >
            <GitMerge size={13} aria-hidden="true" />
            Merge into {base}
          </button>
        ) : null}
      </div>
      {dirty && (status.baseAhead > 0 || status.baseBehind > 0) ? (
        <div className="rv-finish-hint">Commit or discard the changes in the working tree first.</div>
      ) : null}

      {open ? (
        <div className="rv-finish-form">
          <div className="segmented rv-finish-seg" role="radiogroup" aria-label="How to merge">
            {STRATEGIES.map((entry) => (
              <button
                key={entry.id}
                type="button"
                role="radio"
                aria-checked={strategy === entry.id}
                className={strategy === entry.id ? 'active' : undefined}
                title={entry.hint}
                disabled={entry.id === 'ff' && status.baseBehind > 0}
                onClick={() => setStrategy(entry.id)}
              >
                {entry.label}
              </button>
            ))}
          </div>
          <div className="rv-finish-note">{STRATEGIES.find((entry) => entry.id === strategy)?.hint}</div>
          {strategy !== 'ff' ? (
            <>
              <label className="sr-only" htmlFor={messageId}>
                Commit message
              </label>
              <input
                id={messageId}
                className="input"
                placeholder={
                  strategy === 'squash' ? `Squash branch '${status.branch}' into ${base}` : `Merge branch '${status.branch}' into ${base}`
                }
                value={message}
                onChange={(event) => setMessage(event.target.value)}
              />
            </>
          ) : null}
          <label className="rv-check rv-finish-remove">
            <input type="checkbox" checked={remove} onChange={(event) => setRemove(event.target.checked)} />
            <span>
              Remove the worktree and its branch afterwards.
              {sessionCount > 0 ? (
                <span className="rv-finish-warn">
                  {' '}
                  {sessionCount === 1 ? 'Its session goes' : `Its ${sessionCount} sessions go`} with it; Claude Code keeps the
                  conversation files.
                </span>
              ) : null}
            </span>
          </label>
          <div className="rv-finish-actions">
            <span className="rv-space" />
            <button type="button" className="btn ghost sm" onClick={() => setOpen(false)}>
              Cancel
            </button>
            <button type="button" className="btn sm" disabled={gitBusy} onClick={() => void merge()}>
              {busy.has('merge') || removing ? <span className="spinner" aria-hidden="true" /> : null}
              {remove ? (
                <>
                  <Trash2 size={12} aria-hidden="true" />
                  Merge and remove
                </>
              ) : (
                'Merge'
              )}
            </button>
          </div>
        </div>
      ) : null}
    </div>
  );
}
