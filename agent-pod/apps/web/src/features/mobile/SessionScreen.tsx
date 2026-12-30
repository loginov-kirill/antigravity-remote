import { useState, type ReactNode } from 'react';
import { ChevronLeft, CircleCheck, CircleX, GitBranch, ListChecks, MoreHorizontal } from 'lucide-react';
import type { Id } from '@pod/protocol';
import { PhaseIndicator } from '../../components/PhaseIndicator.tsx';
import { data, useProject, useSession, useWorkspace } from '../../state/store.ts';
import { ChatView } from '../chat/ChatView.tsx';
import { progressLabel, showTodos, todoProgress } from '../chat/todos.ts';
import { FilesPanel } from '../files/FilesPanel.tsx';
import { EnvironmentPanel } from '../environment/EnvironmentPanel.tsx';
import { PreviewPanel } from '../preview/PreviewPanel.tsx';
import { ReviewPanel } from '../review/ReviewPanel.tsx';
import { openInAntigravity } from '../antigravity/actions.ts';
import { openClaudeTerminal } from '../terminal/actions.ts';
import { TerminalPanel } from '../terminal/TerminalPanel.tsx';
import { SessionSheet } from './SessionSheet.tsx';

type Tab = 'chat' | 'review' | 'files' | 'terminal' | 'preview' | 'setup';

// Text only: five labels fit a 360px screen side by side, five labels with icons do not.
const TABS: readonly { id: Tab; label: string }[] = [
  { id: 'chat', label: 'Chat' },
  { id: 'review', label: 'Review' },
  { id: 'files', label: 'Files' },
  { id: 'terminal', label: 'Terminal' },
  { id: 'preview', label: 'Preview' },
  { id: 'setup', label: 'Setup' },
];

export interface SessionScreenProps {
  sessionId: Id;
  onBack(): void;
}

/**
 * One session full screen: a top bar, a slim tab row and the active tab.
 * Mount it with the session id as its key, so every session opens on Chat.
 */
export function SessionScreen({ sessionId, onBack }: SessionScreenProps) {
  const session = useSession(sessionId);
  const project = useProject(session?.projectId);
  const workspace = useWorkspace(session?.workspaceId);
  const [tab, setTab] = useState<Tab>('chat');
  const [menuOpen, setMenuOpen] = useState(false);

  if (!session) return null;

  const branch = workspace?.branch ?? workspace?.git?.branch ?? null;
  const changed = workspace?.git?.changedFiles ?? 0;
  const workspaceId = workspace?.id;
  const progress = showTodos(session) ? todoProgress(session.todos) : null;

  const foreign = session.engine === 'antigravity';
  const openCli = foreign
    ? () => openInAntigravity(sessionId)
    : workspaceId
    ? async () => {
        await openClaudeTerminal(workspaceId, sessionId);
        // Only switch when there is a terminal to look at: a failed start already showed a toast.
        const started = Object.values(data().terminals).some(
          (t) => t.workspaceId === workspaceId && t.kind === 'claude' && t.sessionId === sessionId && !t.exited,
        );
        if (started) setTab('terminal');
      }
    : undefined;

  let panel: ReactNode = null;
  if (tab !== 'chat') {
    if (!workspaceId) panel = <p className="m-quiet m-quiet-block">The workspace of this session no longer exists.</p>;
    else if (tab === 'review') panel = <ReviewPanel workspaceId={workspaceId} sessionId={sessionId} />;
    else if (tab === 'files') panel = <FilesPanel workspaceId={workspaceId} />;
    else if (tab === 'terminal') panel = <TerminalPanel workspaceId={workspaceId} sessionId={sessionId} />;
    else if (tab === 'preview') panel = <PreviewPanel workspaceId={workspaceId} />;
    else panel = <EnvironmentPanel workspaceId={workspaceId} />;
  }

  return (
    <>
      <header className="m-bar" data-label={session.label ?? undefined}>
        <button type="button" className="icon-btn m-bar-btn" aria-label="Back to sessions" onClick={onBack}>
          <ChevronLeft size={22} />
        </button>
        <PhaseIndicator phase={session.phase} size={8} />
        <div className="m-bar-text">
          <div className="m-bar-title">
            {session.label ? <i className="m-row-label" aria-hidden="true" /> : null}
            <span className="truncate">{session.title || 'Untitled session'}</span>
          </div>
          <div className="m-bar-sub">
            <span className="truncate">{project?.name ?? 'Removed project'}</span>
            {branch ? (
              <span className="m-bar-branch">
                <GitBranch size={10} aria-hidden="true" />
                <span className="truncate">{branch}</span>
              </span>
            ) : null}
            {session.check && session.check.state !== 'running' ? (
              <span
                className="m-bar-check"
                data-state={session.check.state}
                title={`${session.check.command}: ${session.check.state}`}
              >
                {session.check.state === 'passed' ? <CircleCheck size={10} aria-hidden="true" /> : <CircleX size={10} aria-hidden="true" />}
                check
              </span>
            ) : null}
            {progress ? (
              <span className="m-bar-todos" title={progress.active ? `Now: ${progress.active}` : 'Task list'}>
                <ListChecks size={10} aria-hidden="true" />
                {progressLabel(progress, true)}
              </span>
            ) : null}
          </div>
        </div>
        <button
          type="button"
          className="icon-btn m-bar-btn"
          aria-label="Session actions"
          aria-haspopup="dialog"
          onClick={() => setMenuOpen(true)}
        >
          <MoreHorizontal size={20} />
        </button>
      </header>

      <div className="m-tabs" role="tablist" aria-label="Session views">
        {TABS.map((item) => (
          <button
            key={item.id}
            type="button"
            role="tab"
            id={`m-view-${item.id}`}
            aria-selected={tab === item.id}
            className={`m-tab${tab === item.id ? ' m-tab-on' : ''}`}
            onClick={(event) => {
              setTab(item.id);
              event.currentTarget.scrollIntoView({ block: 'nearest', inline: 'nearest' });
            }}
          >
            {item.label}
            {item.id === 'review' && changed > 0 ? (
              <span className="count" aria-label={`${changed} changed files`}>
                {changed}
              </span>
            ) : null}
          </button>
        ))}
      </div>

      <div className="m-panes">
        {/* Chat stays mounted under the other tabs so its scroll position and draft survive a look at a diff. */}
        <div
          className={`m-pane${tab === 'chat' ? '' : ' m-pane-off'}`}
          role="tabpanel"
          aria-labelledby="m-view-chat"
          aria-hidden={tab !== 'chat'}
          inert={tab !== 'chat'}
        >
          <ChatView sessionId={sessionId} />
        </div>
        {tab !== 'chat' ? (
          <div key={tab} className="m-pane" role="tabpanel" aria-labelledby={`m-view-${tab}`}>
            {panel}
          </div>
        ) : null}
      </div>

      {menuOpen ? (
        <SessionSheet
          sessionId={sessionId}
          onClose={() => setMenuOpen(false)}
          onOpenCli={openCli}
          openLabel={foreign ? 'Open in Antigravity' : undefined}
        />
      ) : null}
    </>
  );
}
