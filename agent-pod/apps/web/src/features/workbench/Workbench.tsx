import { useRef } from 'react';
import clsx from 'clsx';
import { TriangleAlert } from 'lucide-react';
import { useData } from '../../state/store.ts';
import { ui, useUi } from '../../state/ui.ts';
import { ChatView } from '../chat/ChatView.tsx';
import { useNarrow } from './dom.ts';
import { PaneBoundary } from './PaneBoundary.tsx';
import { RightPanel } from './RightPanel.tsx';
import { TopBar } from './TopBar.tsx';
import { Welcome } from './Welcome.tsx';
import './workbench.css';

/** Narrower than this, the right panel overlays the chat instead of squeezing it. */
const DRAWER_BELOW = 980;

/**
 * The main area beside the sidebar: a top bar, the conversation, and the
 * tool panel on the right. It reads only ids and booleans from the stores, so
 * a streaming session never re-renders this frame.
 */
export function Workbench() {
  const rootRef = useRef<HTMLDivElement>(null);
  const drawer = useNarrow(rootRef, DRAWER_BELOW);
  const selectedId = useUi((s) => s.selectedSessionId);
  // A selection that points at a deleted session counts as no selection.
  const sessionId = useData((s) => (selectedId && s.sessions[selectedId] ? selectedId : null));
  const workspaceId = useData((s) => (sessionId ? (s.sessions[sessionId]?.workspaceId ?? null) : null));
  const hasWorkspace = useData((s) => (workspaceId ? Boolean(s.workspaces[workspaceId]) : false));
  const rightOpen = useUi((s) => s.rightOpen);
  const showRight = rightOpen && sessionId !== null;

  return (
    <div ref={rootRef} className={clsx('wb-root', drawer && 'wb-root-narrow')}>
      <TopBar sessionId={sessionId} />
      <div className="wb-body">
        <main className="wb-center">
          {sessionId ? (
            <>
              {!hasWorkspace ? (
                <div className="wb-notice" role="status">
                  <TriangleAlert size={14} aria-hidden="true" />
                  <span>
                    The workspace of this session was removed. The conversation is still here, but it cannot run
                    anything in that folder anymore.
                  </span>
                </div>
              ) : null}
              <div className="wb-chat">
                <PaneBoundary key={sessionId} what="conversation">
                  <ChatView sessionId={sessionId} />
                </PaneBoundary>
              </div>
            </>
          ) : (
            <Welcome />
          )}
        </main>
        {showRight && sessionId ? (
          <>
            {drawer ? <div className="wb-backdrop" aria-hidden="true" onClick={() => ui().closeRight()} /> : null}
            <RightPanel
              key={workspaceId ?? 'none'}
              sessionId={sessionId}
              workspaceId={hasWorkspace ? workspaceId : null}
              drawer={drawer}
            />
          </>
        ) : null}
      </div>
    </div>
  );
}
