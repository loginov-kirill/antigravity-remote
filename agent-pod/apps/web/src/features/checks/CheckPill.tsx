import { memo, useState } from 'react';
import clsx from 'clsx';
import { CircleCheck, CircleX, Play } from 'lucide-react';
import { relativeTime, type Id, type SessionCheck } from '@pod/protocol';
import { Popover } from '../../components/Popover.tsx';
import { runCheck } from '../../lib/actions.ts';
import './checks.css';

/** Short word for the state, used in the pill and in the popover heading. */
export function checkLabel(check: SessionCheck): string {
  if (check.state === 'running') return 'Checking';
  return check.state === 'passed' ? 'Check passed' : 'Check failed';
}

/** How long the last run took, as "1.4s". Null while it is still going. */
export function checkDuration(check: SessionCheck): string | null {
  if (check.finishedAt === null) return null;
  const seconds = Math.max(0, check.finishedAt - check.startedAt) / 1000;
  return seconds < 10 ? `${seconds.toFixed(1)}s` : `${Math.round(seconds)}s`;
}

interface Props {
  sessionId: Id;
  check: SessionCheck | null | undefined;
  /** False while the project has no check command, which hides the pill entirely. */
  configured: boolean;
}

/**
 * The project's check command as a pill: green when the last run passed, red
 * when it failed, with the output and a way to run it again on press.
 */
export const CheckPill = memo(function CheckPill({ sessionId, check, configured }: Props) {
  const [anchor, setAnchor] = useState<HTMLButtonElement | null>(null);
  const [open, setOpen] = useState(false);
  if (!configured || !check) return null;

  const running = check.state === 'running';
  const passed = check.state === 'passed';
  const duration = checkDuration(check);
  return (
    <>
      <button
        ref={setAnchor}
        type="button"
        className={clsx('chk-pill no-drag', `chk-pill-${check.state}`)}
        aria-haspopup="dialog"
        aria-expanded={open}
        title={`${check.command}\n${checkLabel(check)}`}
        onClick={() => setOpen((value) => !value)}
      >
        {running ? (
          <span className="spinner chk-spinner" aria-hidden="true" />
        ) : passed ? (
          <CircleCheck size={13} aria-hidden="true" />
        ) : (
          <CircleX size={13} aria-hidden="true" />
        )}
        <span className="chk-pill-text">{running ? 'Checking' : passed ? 'Passed' : 'Failed'}</span>
      </button>
      <Popover anchor={anchor} open={open} onClose={() => setOpen(false)} placement="bottom-end" className="chk-pop">
        <div className="chk-pop-head">
          <span className="chk-pop-title">{checkLabel(check)}</span>
          {duration ? <span className="chk-pop-meta">{duration}</span> : null}
          {check.finishedAt ? <span className="chk-pop-meta">{relativeTime(check.finishedAt)}</span> : null}
          <button
            type="button"
            className="btn ghost sm chk-run"
            disabled={running}
            onClick={() => void runCheck(sessionId)}
          >
            <Play size={11} aria-hidden="true" />
            Run again
          </button>
        </div>
        <code className="mono chk-pop-command">{check.command}</code>
        {check.output ? <pre className="mono chk-pop-output">{check.output}</pre> : <p className="chk-pop-empty">No output.</p>}
      </Popover>
    </>
  );
});
