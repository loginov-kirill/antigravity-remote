import { Suspense, lazy, memo, useCallback, useMemo, useRef, useState } from 'react';
import clsx from 'clsx';
import { Plus, Sparkles, SquareTerminal, X } from 'lucide-react';
import type { Id, TerminalInfo } from '@pod/protocol';
import { useMediaQuery } from '../../lib/hooks.ts';
import { useData } from '../../state/store.ts';
import { ui, useUi } from '../../state/ui.ts';
import { closeTerminal, createTerminal } from './actions.ts';
import { estimateGrid } from './grid.ts';
import './terminal.css';

// xterm is the heaviest dependency of the app. It loads when a terminal is first shown.
const TerminalView = lazy(() => import('./TerminalView.tsx').then((module) => ({ default: module.TerminalView })));

const NO_VISITS: ReadonlySet<Id> = new Set();

interface TabProps {
  terminal: TerminalInfo;
  selected: boolean;
  onSelect(id: Id): void;
}

const TerminalTab = memo(function TerminalTab({ terminal, selected, onSelect }: TabProps) {
  const Icon = terminal.kind === 'claude' ? Sparkles : SquareTerminal;
  return (
    <div className={clsx('term-tab', selected && 'term-tab-selected', terminal.exited && 'term-tab-exited')}>
      <button
        type="button"
        role="tab"
        aria-selected={selected}
        className="term-tab-main"
        title={terminal.exited ? `${terminal.title} (exited)` : terminal.title}
        onClick={() => onSelect(terminal.id)}
      >
        <Icon size={13} aria-hidden="true" />
        <span className="truncate">{terminal.title}</span>
      </button>
      <button
        type="button"
        className="term-tab-close"
        aria-label={`Close ${terminal.title}`}
        title="Close terminal"
        onClick={() => void closeTerminal(terminal.id)}
      >
        <X size={12} />
      </button>
    </div>
  );
});

function TerminalPanelInner({ workspaceId, sessionId }: { workspaceId: Id; sessionId: Id | null }) {
  const all = useData((s) => s.terminals);
  const terminals = useMemo(
    () =>
      Object.values(all)
        .filter((t) => t.workspaceId === workspaceId)
        .sort((a, b) => a.createdAt - b.createdAt || a.id.localeCompare(b.id)),
    [all, workspaceId],
  );
  const activeId = useUi((s) => s.activeTerminal[workspaceId] ?? null);
  // The remembered terminal may be gone, or not announced yet right after creation.
  const active = terminals.find((t) => t.id === activeId) ?? terminals[terminals.length - 1] ?? null;
  const touch = useMediaQuery('(pointer: coarse)');
  const bodyRef = useRef<HTMLDivElement>(null);
  const [creating, setCreating] = useState(false);

  // A terminal gets its screen and socket the first time it is looked at, and
  // keeps both afterwards so going back to it does not replay the history.
  const [visited, setVisited] = useState<ReadonlySet<Id>>(NO_VISITS);
  if (active && !visited.has(active.id)) setVisited(new Set([...visited, active.id]));

  const select = useCallback((id: Id) => ui().setActiveTerminal(workspaceId, id), [workspaceId]);

  const create = async (kind: 'shell' | 'claude') => {
    if (creating) return;
    setCreating(true);
    const body = bodyRef.current;
    const size = body && body.clientWidth > 0 ? estimateGrid(body.clientWidth, body.clientHeight) : undefined;
    await createTerminal(workspaceId, { kind, sessionId, size });
    setCreating(false);
  };

  return (
    <div className="term-root">
      <div className="term-bar">
        <div className="term-tabs" role="tablist" aria-label="Terminals">
          {terminals.map((terminal) => (
            <TerminalTab
              key={terminal.id}
              terminal={terminal}
              selected={terminal.id === active?.id}
              onSelect={select}
            />
          ))}
        </div>
        <div className="term-actions">
          <button
            type="button"
            className="icon-btn sm"
            aria-label="New shell"
            title="New shell"
            disabled={creating}
            onClick={() => void create('shell')}
          >
            <Plus size={15} />
          </button>
          <button
            type="button"
            className="btn sm ghost term-claude"
            title="Open the Claude Code CLI on this conversation"
            disabled={creating}
            onClick={() => void create('claude')}
          >
            <Sparkles size={13} aria-hidden="true" />
            Claude Code
          </button>
        </div>
      </div>
      <div className="term-body" ref={bodyRef}>
        {terminals.length === 0 ? (
          <div className="empty-state term-empty">
            <SquareTerminal aria-hidden="true" />
            <div>No terminals in this workspace</div>
            <div className="term-empty-actions">
              <button type="button" className="btn sm" disabled={creating} onClick={() => void create('shell')}>
                <Plus size={13} aria-hidden="true" />
                New shell
              </button>
              <button type="button" className="btn sm sec" disabled={creating} onClick={() => void create('claude')}>
                <Sparkles size={13} aria-hidden="true" />
                Open Claude Code
              </button>
            </div>
          </div>
        ) : (
          <Suspense
            fallback={
              <div className="empty-state term-empty" role="status">
                <span className="spinner" />
                Loading terminal
              </div>
            }
          >
            {terminals
              .filter((terminal) => visited.has(terminal.id) || terminal.id === active?.id)
              .map((terminal) => (
                <TerminalView key={terminal.id} terminal={terminal} active={terminal.id === active?.id} touch={touch} />
              ))}
          </Suspense>
        )}
      </div>
    </div>
  );
}

/**
 * Terminals of one workspace: a tab per terminal and one live xterm screen
 * each. Fills its parent and adapts to its own size, so it works as a side
 * panel on the desktop and full screen on the phone.
 */
export function TerminalPanel(props: { workspaceId: Id; sessionId: Id | null }) {
  // Tabs, screens and sockets belong to one workspace. A different one starts clean.
  return <TerminalPanelInner key={props.workspaceId} workspaceId={props.workspaceId} sessionId={props.sessionId} />;
}
