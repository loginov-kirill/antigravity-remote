import { memo, useState } from 'react';
import { History, RotateCcw, Trash2, TriangleAlert } from 'lucide-react';
import { relativeTime, type Checkpoint, type Id } from '@pod/protocol';
import { Dialog } from '../../components/Dialog.tsx';
import { guard } from '../../lib/actions.ts';
import { api } from '../../lib/api.ts';
import { useAsync, useNow } from '../../lib/hooks.ts';
import { formatBytes } from '../../lib/format.ts';
import { data, useSession } from '../../state/store.ts';
import { ui } from '../../state/ui.ts';
import './checkpoints.css';

interface RowProps {
  checkpoint: Checkpoint;
  now: number;
  busy: boolean;
  onRestore(id: Id): void;
  onRemove(id: Id): void;
}

const Row = memo(function Row({ checkpoint, now, busy, onRestore, onRemove }: RowProps) {
  const [confirming, setConfirming] = useState(false);
  const files = `${checkpoint.fileCount} ${checkpoint.fileCount === 1 ? 'file' : 'files'}`;
  return (
    <li className="cpt-row">
      <div className="cpt-main">
        <div className="cpt-title truncate">{checkpoint.label}</div>
        <div className="cpt-meta">
          <span className="mono">{relativeTime(checkpoint.createdAt, now)}</span>
          <span>{files}</span>
          {checkpoint.bytes > 0 ? <span>{formatBytes(checkpoint.bytes)}</span> : null}
          {checkpoint.restoredAt ? <span className="cpt-restored">restored</span> : null}
        </div>
        {checkpoint.skipped.length > 0 ? (
          <div className="cpt-skipped">
            {checkpoint.skipped.length === 1
              ? '1 file was too large to keep'
              : `${checkpoint.skipped.length} files were too large to keep`}
          </div>
        ) : null}
      </div>
      {confirming ? (
        <div className="cpt-confirm">
          <span className="cpt-confirm-text">Put these files back? Newer changes to them are lost.</span>
          <button type="button" className="btn ghost sm" disabled={busy} onClick={() => setConfirming(false)}>
            Cancel
          </button>
          <button
            type="button"
            className="btn sm"
            disabled={busy}
            onClick={() => {
              setConfirming(false);
              onRestore(checkpoint.id);
            }}
          >
            {busy ? <span className="spinner" aria-hidden="true" /> : null}
            Restore
          </button>
        </div>
      ) : (
        <div className="cpt-actions">
          <button type="button" className="btn sec sm" disabled={busy} onClick={() => setConfirming(true)}>
            <RotateCcw size={12} aria-hidden="true" />
            Restore
          </button>
          <button
            type="button"
            className="icon-btn sm"
            aria-label={`Delete checkpoint ${checkpoint.label}`}
            title="Delete"
            disabled={busy}
            onClick={() => onRemove(checkpoint.id)}
          >
            <Trash2 size={14} />
          </button>
        </div>
      )}
    </li>
  );
});

/**
 * The file copies taken before each turn of a session, with a way back. Only
 * the files are restored: commits, branches and the conversation stay as they
 * are, so this undoes work in progress and nothing else.
 */
export function CheckpointsDialog({ sessionId }: { sessionId: Id }) {
  const session = useSession(sessionId);
  const close = () => ui().closeDialog();
  const list = useAsync(() => api.checkpoints.list(sessionId), [sessionId]);
  const [busy, setBusy] = useState(false);
  const now = useNow();

  const restore = async (id: Id) => {
    setBusy(true);
    const result = await guard(api.checkpoints.restore(id), 'Could not restore the files');
    setBusy(false);
    if (!result) return;
    const parts = [`${result.restored} put back`];
    if (result.removed > 0) parts.push(`${result.removed} removed`);
    if (result.reverted > 0) parts.push(`${result.reverted} back to the last commit`);
    data().toast(
      result.headMoved ? 'warn' : 'success',
      result.headMoved
        ? `Files restored (${parts.join(', ')}). The workspace is on another commit than it was.`
        : `Files restored: ${parts.join(', ')}`,
    );
    list.reload();
  };

  const remove = async (id: Id) => {
    setBusy(true);
    const done = await guard(api.checkpoints.remove(id), 'Could not delete the checkpoint');
    setBusy(false);
    if (done) list.reload();
  };

  const takeOne = async () => {
    setBusy(true);
    const made = await guard(api.checkpoints.create(sessionId), 'Could not take a checkpoint');
    setBusy(false);
    if (made === undefined) return;
    if (made === null) data().toast('info', 'Nothing to keep: no uncommitted changes in this workspace');
    else list.reload();
  };

  const checkpoints = list.data ?? [];
  return (
    <Dialog
      className="dlg-dialog"
      title={`Checkpoints · ${session?.title ?? 'Session'}`}
      width={620}
      onClose={close}
      footer={
        <>
          <span className="dlg-foot-status">Files only. Commits and the conversation are untouched.</span>
          <button type="button" className="btn ghost" onClick={close}>
            Close
          </button>
          <button type="button" className="btn sec" disabled={busy} onClick={() => void takeOne()}>
            <History size={13} aria-hidden="true" />
            Take one now
          </button>
        </>
      }
    >
      <span className="dlg-focus-anchor" data-autofocus tabIndex={-1} />
      {list.error ? (
        <div className="empty-state">
          <TriangleAlert aria-hidden="true" />
          <div>{list.error}</div>
        </div>
      ) : checkpoints.length === 0 ? (
        <div className="dlg-empty-line">
          {list.loading
            ? 'Reading the checkpoints...'
            : 'No checkpoints yet. One is taken before every turn that starts with uncommitted changes in a git workspace.'}
        </div>
      ) : (
        <ul className="dlg-card-list">
          {checkpoints.map((checkpoint) => (
            <Row
              key={checkpoint.id}
              checkpoint={checkpoint}
              now={now}
              busy={busy}
              onRestore={(id) => void restore(id)}
              onRemove={(id) => void remove(id)}
            />
          ))}
        </ul>
      )}
    </Dialog>
  );
}
