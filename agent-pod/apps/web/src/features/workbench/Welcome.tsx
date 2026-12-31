import { Check, FolderPlus, Smartphone, TriangleAlert } from 'lucide-react';
import { PRODUCT_NAME } from '@pod/protocol';
import { hotkeyLabel } from '../../lib/hooks.ts';
import { isUserProject } from '../../lib/sessions.ts';
import { useData } from '../../state/store.ts';
import { ui, useUi } from '../../state/ui.ts';
import { Fleet } from './Fleet.tsx';

function Mark() {
  return (
    <div className="wb-mark" aria-hidden="true">
      <i />
      <i />
      <i />
    </div>
  );
}

const CLAUDE_INSTALL_URL = 'https://docs.claude.com/en/docs/claude-code';

const SHORTCUTS: { combo: string; label: string }[] = [
  { combo: 'mod+k', label: 'Command palette' },
  { combo: 'mod+n', label: 'New session' },
  { combo: 'mod+i', label: 'Inbox' },
  { combo: 'mod+.', label: 'Next waiting session' },
  { combo: 'mod+b', label: 'Toggle sidebar' },
];

function Shortcuts() {
  return (
    <div className="wb-shortcuts">
      {SHORTCUTS.map((entry) => (
        <span key={entry.combo}>
          <span className="kbd">{hotkeyLabel(entry.combo)}</span> {entry.label}
        </span>
      ))}
    </div>
  );
}

/** First run: nothing can happen before a project exists, so this is a checklist. */
function Setup() {
  const claude = useData((s) => s.host?.claude ?? null);
  return (
    <>
      <div className="wb-welcome-head">
        <div className="wb-welcome-title">Set up {PRODUCT_NAME}</div>
        <div className="wb-welcome-text">Three steps, and the last one can wait.</div>
      </div>
      <ol className="wb-steps">
        <li className="wb-step">
          <span className="wb-step-n mono">1</span>
          <div className="wb-step-body">
            <div className="wb-step-title">Add a project folder</div>
            <div className="wb-step-hint">A git repository works best: every session can get its own worktree.</div>
          </div>
          <button type="button" className="btn sm" onClick={() => ui().openDialog({ kind: 'add-project' })}>
            <FolderPlus size={13} aria-hidden="true" />
            Add project
          </button>
        </li>
        <li className="wb-step">
          <span className="wb-step-n mono">2</span>
          <div className="wb-step-body">
            <div className="wb-step-title">Claude Code</div>
            {claude === null ? (
              <div className="wb-step-hint">Checking...</div>
            ) : claude.found && claude.signedIn !== false ? (
              <div className="wb-step-hint wb-step-ok">
                <Check size={13} aria-hidden="true" />
                <span>
                  Found{claude.version ? <span className="mono"> {claude.version}</span> : null}
                </span>
              </div>
            ) : claude.found ? (
              <div className="wb-step-hint wb-step-warn">
                <TriangleAlert size={13} aria-hidden="true" />
                <span>
                  Installed, but not signed in. Run <span className="mono">claude</span> once in a
                  terminal and log in, then reload this page.
                </span>
              </div>
            ) : (
              <div className="wb-step-hint wb-step-warn">
                <TriangleAlert size={13} aria-hidden="true" />
                <span>
                  Not found on the PATH.{' '}
                  <a href={CLAUDE_INSTALL_URL} target="_blank" rel="noreferrer noopener">
                    Install Claude Code
                  </a>
                  , then restart {PRODUCT_NAME}.
                </span>
              </div>
            )}
          </div>
        </li>
        <li className="wb-step">
          <span className="wb-step-n mono">3</span>
          <div className="wb-step-body">
            <div className="wb-step-title">Pair a phone</div>
            <div className="wb-step-hint">Optional. Follow and answer sessions from anywhere on your tailnet.</div>
          </div>
          <button type="button" className="btn sm sec" onClick={() => ui().openDialog({ kind: 'pairing' })}>
            <Smartphone size={13} aria-hidden="true" />
            Pair
          </button>
        </li>
      </ol>
    </>
  );
}

/** The main area with no session selected: the fleet at a glance, or the first-run checklist. */
export function Welcome() {
  const engineFilter = useUi((s) => s.engineFilter);
  const hasProjects = useData((s) => Object.values(s.projects).some(isUserProject));
  const claudeReady = useData((s) => {
    const claude = s.host?.claude;
    return claude == null || (claude.found && claude.signedIn !== false);
  });
  if (hasProjects) {
    return (
      // Keyed by the filter so each list starts from its top, not from the last scroll position.
      <div key={engineFilter} className="wb-welcome wb-welcome-fleet">
        {claudeReady ? null : <Setup />}
        <Fleet />
        <Shortcuts />
      </div>
    );
  }
  return (
    <div className="wb-welcome">
      <Mark />
      <Setup />
      <Shortcuts />
    </div>
  );
}
