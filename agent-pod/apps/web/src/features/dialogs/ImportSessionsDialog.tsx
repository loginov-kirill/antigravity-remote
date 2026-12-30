import { memo, useCallback, useMemo, useRef, useState } from 'react';
import { GitBranch, MessagesSquare, Search } from 'lucide-react';
import { relativeTime, type Id, type ImportableSession } from '@pod/protocol';
import { Dialog } from '../../components/Dialog.tsx';
import { createSession } from '../../lib/actions.ts';
import { api } from '../../lib/api.ts';
import { useAsync, useNow } from '../../lib/hooks.ts';
import { useProject } from '../../state/store.ts';
import { ui } from '../../state/ui.ts';
import { filterImportable, importableTitle } from './logic/importable.ts';

interface RowProps {
  item: ImportableSession;
  now: number;
  /** Id being imported right now. Every row is disabled meanwhile. */
  busyId: string | null;
  onImport(id: string): void;
}

const Row = memo(function Row({ item, now, busyId, onImport }: RowProps) {
  const title = importableTitle(item);
  const prompt = item.firstPrompt?.trim();
  const importing = busyId === item.claudeSessionId;
  return (
    <li className="dlg-import-row">
      <div className="dlg-import-text">
        <div className="dlg-import-title truncate" title={title}>
          {title}
        </div>
        {prompt && prompt !== title ? <div className="dlg-import-prompt truncate">{prompt}</div> : null}
        <div className="dlg-import-meta">
          {item.gitBranch ? (
            <span className="tint-pill dlg-branch-pill">
              <GitBranch size={10} aria-hidden="true" />
              <span className="truncate">{item.gitBranch}</span>
            </span>
          ) : null}
          <span className="mono">{relativeTime(item.lastModified, now)}</span>
        </div>
      </div>
      <button
        type="button"
        className="btn sec sm"
        disabled={busyId !== null}
        onClick={() => onImport(item.claudeSessionId)}
      >
        {importing ? <span className="spinner" aria-hidden="true" /> : null}
        {importing ? 'Importing...' : 'Import'}
      </button>
    </li>
  );
});

export function ImportSessionsDialog({ projectId }: { projectId: Id }) {
  const project = useProject(projectId);
  const list = useAsync(() => api.claude.importable(projectId), [projectId]);
  const [filter, setFilter] = useState('');
  const [busyId, setBusyId] = useState<string | null>(null);
  const now = useNow();

  const shown = useMemo(() => filterImportable(list.data ?? [], filter), [list.data, filter]);
  const total = list.data?.length ?? 0;

  const busyRef = useRef(false);
  // Stable identity, so a keystroke in the filter does not re-render every row.
  const onImport = useCallback(
    async (claudeSessionId: string) => {
      if (busyRef.current) return;
      busyRef.current = true;
      setBusyId(claudeSessionId);
      const session = await createSession({ projectId, resumeClaudeSessionId: claudeSessionId });
      if (!session) {
        busyRef.current = false;
        setBusyId(null);
        return;
      }
      if (ui().dialog?.kind === 'import-sessions') ui().closeDialog();
    },
    [projectId],
  );

  return (
    <Dialog
      className="dlg-dialog"
      title={project ? `Import Claude Code sessions · ${project.name}` : 'Import Claude Code sessions'}
      width={600}
      flush
      onClose={() => ui().closeDialog()}
    >
      <div className="dlg-import-head">
        <p className="dlg-lead">
          Conversations started in the terminal with Claude Code in this folder. Importing one continues the same
          conversation here.
        </p>
        <div className="dlg-search">
          <Search size={14} aria-hidden="true" />
          <input
            data-autofocus
            value={filter}
            onChange={(event) => setFilter(event.target.value)}
            placeholder="Filter by text or branch"
            aria-label="Filter conversations"
            autoComplete="off"
            spellCheck={false}
          />
          {total > 0 ? <span className="count">{filter.trim() ? `${shown.length}/${total}` : total}</span> : null}
        </div>
      </div>

      <div className="dlg-import-body">
        {list.loading && !list.data ? (
          <div className="empty-state">
            <span className="spinner" aria-hidden="true" />
            Looking for conversations...
          </div>
        ) : list.error && !list.data ? (
          <div className="empty-state">
            <span>Could not read the conversations: {list.error}</span>
            <button type="button" className="btn sec sm" onClick={list.reload}>
              Retry
            </button>
          </div>
        ) : total === 0 ? (
          <div className="empty-state">
            <MessagesSquare aria-hidden="true" />
            <span>No Claude Code conversations found for this folder.</span>
          </div>
        ) : shown.length === 0 ? (
          <div className="empty-state">Nothing matches this filter.</div>
        ) : (
          <ul className="dlg-import-list">
            {shown.map((item) => (
              <Row key={item.claudeSessionId} item={item} now={now} busyId={busyId} onImport={onImport} />
            ))}
          </ul>
        )}
      </div>
    </Dialog>
  );
}
