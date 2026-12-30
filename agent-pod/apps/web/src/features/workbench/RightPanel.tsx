import { memo, useRef, useState } from 'react';
import clsx from 'clsx';
import { TriangleAlert, X } from 'lucide-react';
import type { Id } from '@pod/protocol';
import { Resizer } from '../../components/Resizer.tsx';
import { useData } from '../../state/store.ts';
import { RIGHT_MIN, ui, useUi } from '../../state/ui.ts';
import { EnvironmentPanel } from '../environment/EnvironmentPanel.tsx';
import { FilesPanel } from '../files/FilesPanel.tsx';
import { PreviewPanel } from '../preview/PreviewPanel.tsx';
import { ReviewPanel } from '../review/ReviewPanel.tsx';
import { TerminalPanel } from '../terminal/TerminalPanel.tsx';
import { PaneBoundary } from './PaneBoundary.tsx';
import { RIGHT_TABS } from './tabs.ts';

export interface RightPanelProps {
  sessionId: Id;
  /** Null when the session's workspace was removed. */
  workspaceId: Id | null;
  /** The workbench is narrow: the panel floats over the chat instead of sitting beside it. */
  drawer: boolean;
}

const DEFAULT_WIDTH = 520;
/** Room the chat keeps when the panel sits beside it. Matches workbench.css. */
const CHAT_MIN = 380;
/** Strip of chat left visible next to the drawer. Matches workbench.css. */
const DRAWER_GAP = 44;

/** The tool panel on the right: its own tab strip over Review, Files, Terminal, Preview or Setup. */
export const RightPanel = memo(function RightPanel({ sessionId, workspaceId, drawer }: RightPanelProps) {
  const tab = useUi((s) => s.rightTab);
  const width = useUi((s) => s.rightWidth);
  const changed = useData((s) => (workspaceId ? (s.workspaces[workspaceId]?.git?.changedFiles ?? 0) : 0));
  const asideRef = useRef<HTMLElement>(null);
  const drag = useRef<{ stored: number; actual: number } | null>(null);

  // Once opened, the terminal stays mounted behind the other tabs, so its
  // screens and sockets survive a look at the diff. It goes with the panel.
  const [terminalKept, setTerminalKept] = useState(tab === 'terminal');
  if (tab === 'terminal' && !terminalKept) setTerminalKept(true);

  const widthLimit = () => {
    const room = asideRef.current?.parentElement?.clientWidth;
    if (!room) return Number.POSITIVE_INFINITY;
    return Math.max(RIGHT_MIN, room - (drawer ? DRAWER_GAP : CHAT_MIN));
  };

  return (
    <aside
      ref={asideRef}
      className={clsx('wb-right', drawer && 'wb-right-drawer')}
      style={{ width }}
      aria-label="Workspace tools"
      onPointerDownCapture={(event) => {
        // The remembered width can be wider than what fits. Dragging starts from what is on screen.
        if ((event.target as HTMLElement).classList.contains('resizer')) {
          drag.current = { stored: width, actual: asideRef.current?.offsetWidth ?? width };
        }
      }}
    >
      <Resizer
        edge="left"
        width={width}
        onResize={(next) => {
          const start = drag.current;
          const wanted = start ? start.actual + (next - start.stored) : next;
          ui().setRightWidth(Math.min(wanted, widthLimit()));
        }}
        onDoubleClick={() => ui().setRightWidth(Math.min(DEFAULT_WIDTH, widthLimit()))}
      />
      <div className="wb-right-inner">
        <div className="wb-tabs">
          <div className="wb-tablist" role="tablist" aria-label="Workspace tools">
            {RIGHT_TABS.map(({ id, label, Icon }) => {
              const count = id === 'review' ? changed : 0;
              return (
                <button
                  key={id}
                  type="button"
                  role="tab"
                  aria-selected={tab === id}
                  className={clsx('wb-tab', tab === id && 'wb-tab-active')}
                  title={label}
                  // The text label is hidden when the panel is narrow, so the name cannot rely on it.
                  aria-label={count > 0 ? `${label}, ${count} changed ${count === 1 ? 'file' : 'files'}` : label}
                  onClick={() => ui().openRight(id)}
                >
                  <Icon size={13} aria-hidden="true" />
                  <span className="wb-tab-label">{label}</span>
                  {count > 0 ? <span className="count wb-tab-count">{count > 99 ? '99+' : count}</span> : null}
                </button>
              );
            })}
          </div>
          <button
            type="button"
            className="icon-btn sm"
            aria-label="Close panel"
            title="Close panel"
            onClick={() => ui().closeRight()}
          >
            <X size={14} />
          </button>
        </div>
        <div className="wb-panes">
          {workspaceId === null ? (
            <div className="empty-state wb-pane">
              <TriangleAlert aria-hidden="true" />
              <div>The workspace of this session was removed</div>
              <div className="wb-muted">These tools all need its folder.</div>
            </div>
          ) : (
            <>
              {tab === 'review' ? (
                <div className="wb-pane" role="tabpanel" aria-label="Review">
                  <PaneBoundary what="Review">
                    <ReviewPanel workspaceId={workspaceId} sessionId={sessionId} />
                  </PaneBoundary>
                </div>
              ) : null}
              {tab === 'files' ? (
                <div className="wb-pane" role="tabpanel" aria-label="Files">
                  <PaneBoundary what="Files">
                    <FilesPanel workspaceId={workspaceId} />
                  </PaneBoundary>
                </div>
              ) : null}
              {terminalKept ? (
                <div
                  className={clsx('wb-pane', tab !== 'terminal' && 'wb-pane-hidden')}
                  role="tabpanel"
                  aria-label="Terminal"
                >
                  <PaneBoundary what="Terminal">
                    <TerminalPanel workspaceId={workspaceId} sessionId={sessionId} />
                  </PaneBoundary>
                </div>
              ) : null}
              {tab === 'preview' ? (
                <div className="wb-pane" role="tabpanel" aria-label="Preview">
                  <PaneBoundary what="Preview">
                    <PreviewPanel workspaceId={workspaceId} />
                  </PaneBoundary>
                </div>
              ) : null}
              {tab === 'setup' ? (
                <div className="wb-pane" role="tabpanel" aria-label="Setup">
                  <PaneBoundary what="Setup">
                    <EnvironmentPanel workspaceId={workspaceId} />
                  </PaneBoundary>
                </div>
              ) : null}
            </>
          )}
        </div>
      </div>
    </aside>
  );
});
