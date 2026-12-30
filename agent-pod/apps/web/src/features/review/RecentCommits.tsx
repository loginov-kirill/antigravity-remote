import { useEffect, useRef, useState } from 'react';
import { ChevronDown, ChevronRight } from 'lucide-react';
import { relativeTime, type Id } from '@pod/protocol';
import { api } from '../../lib/api.ts';
import { useAsync, useNow } from '../../lib/hooks.ts';
import { revealWithin } from './dom.ts';
import { shortHash } from './logic.ts';

const LOG_SIZE = 15;

function CommitList({ workspaceId, rev }: { workspaceId: Id; rev: number }) {
  const log = useAsync(() => api.git.log(workspaceId, LOG_SIZE), [workspaceId, rev]);
  const now = useNow();
  const ref = useRef<HTMLUListElement>(null);
  const revealed = useRef(false);
  const loaded = Boolean(log.data);

  // The list opens below the fold of the footer. Show it once, and leave the scroll alone on later reloads.
  useEffect(() => {
    if (!loaded || revealed.current || !ref.current) return;
    revealed.current = true;
    revealWithin(ref.current, '.rv-foot', 0);
  }, [loaded]);
  if (!log.data) {
    if (log.error) {
      return (
        <div className="rv-log-state" role="alert">
          <span className="rv-error-text">{log.error}</span>
          <button type="button" className="btn ghost sm" onClick={log.reload}>
            Retry
          </button>
        </div>
      );
    }
    return (
      <div className="rv-log-state">
        <span className="spinner" aria-hidden="true" />
        Loading commits...
      </div>
    );
  }
  if (!log.data.length) return <div className="rv-log-state">No commits yet</div>;
  return (
    <ul ref={ref} className="rv-log-list">
      {log.data.map((commit) => (
        <li key={commit.hash} className="rv-log-row" title={commit.subject}>
          <span className="rv-hash">{shortHash(commit.hash)}</span>
          <span className="rv-log-subject">{commit.subject}</span>
          <span className="rv-log-meta">
            <span className="rv-log-author">{commit.author}</span> · {relativeTime(commit.ts, now)}
          </span>
        </li>
      ))}
    </ul>
  );
}

/** Collapsed by default. The log is only requested once it is opened. */
export function RecentCommits({ workspaceId, rev }: { workspaceId: Id; rev: number }) {
  const [open, setOpen] = useState(false);
  return (
    <div className="rv-log">
      <button type="button" className="rv-log-head" aria-expanded={open} onClick={() => setOpen((value) => !value)}>
        {open ? <ChevronDown size={13} aria-hidden="true" /> : <ChevronRight size={13} aria-hidden="true" />}
        Recent commits
      </button>
      {open ? <CommitList workspaceId={workspaceId} rev={rev} /> : null}
    </div>
  );
}
