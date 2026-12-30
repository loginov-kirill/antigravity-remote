import { memo, useCallback, useEffect, useRef, useState, type CSSProperties } from 'react';
import clsx from 'clsx';
import {
  Archive,
  ArchiveRestore,
  ArrowRightLeft,
  Copy,
  Download,
  Ellipsis,
  FolderGit2,
  GitBranch,
  History,
  ListChecks,
  Minimize2,
  Orbit,
  PanelLeft,
  Pencil,
  Pin,
  PinOff,
  Play,
  SquareTerminal,
  Tag,
  Trash2,
} from 'lucide-react';
import { LABEL_COLORS, type Id, type LabelColorId, type Session, type SessionEngine, type SessionUsage } from '@pod/protocol';
import { ContextRing } from '../../components/ContextRing.tsx';
import { LabelPicker } from '../../components/LabelPicker.tsx';
import { Menu, type MenuEntry } from '../../components/Menu.tsx';
import { PhaseIndicator } from '../../components/PhaseIndicator.tsx';
import { Popover } from '../../components/Popover.tsx';
import {
  compactSession,
  deleteSession,
  exportSession,
  renameSession,
  runCheck,
  setArchived,
  setLabel,
  togglePin,
} from '../../lib/actions.ts';
import { formatCost, formatTokens, shortPath } from '../../lib/format.ts';
import { hotkeyLabel } from '../../lib/hooks.ts';
import { useData, useSession, useWorkspace } from '../../state/store.ts';
import { ui, useUi } from '../../state/ui.ts';
import { handoffSession, openInAntigravity } from '../antigravity/actions.ts';
import { CheckPill } from '../checks/CheckPill.tsx';
import { TodoList } from '../chat/TodoList.tsx';
import { progressLabel, showTodos, todoProgress } from '../chat/todos.ts';
import { openClaudeTerminal } from '../terminal/actions.ts';
import { copyText } from './dom.ts';
import { RIGHT_TABS } from './tabs.ts';
import { hasUsage, isContextHigh, totalTokens, usageBreakdown } from './usage.ts';

const ERROR_TINT = { '--tint': 'var(--pod-error)' } as CSSProperties;

interface TitleProps {
  sessionId: Id;
  title: string;
  unread: boolean;
  renaming: boolean;
  setRenaming(renaming: boolean): void;
}

/** The session title. Double-click, or Rename in the menu, turns it into a field. */
const SessionTitle = memo(function SessionTitle({ sessionId, title, unread, renaming, setRenaming }: TitleProps) {
  const inputRef = useRef<HTMLInputElement>(null);
  // Removing a focused field fires a blur, which must not save after Escape.
  const settled = useRef(false);

  useEffect(() => {
    if (!renaming) return;
    settled.current = false;
    const input = inputRef.current;
    input?.focus();
    input?.select();
  }, [renaming]);

  if (!renaming) {
    return (
      <h1
        className={clsx('wb-title truncate no-drag', unread && 'wb-title-unread')}
        title={`${title}\nDouble-click to rename`}
        onDoubleClick={() => setRenaming(true)}
      >
        {title}
      </h1>
    );
  }

  const finish = (save: boolean) => {
    if (settled.current) return;
    settled.current = true;
    const next = inputRef.current?.value.trim() ?? '';
    setRenaming(false);
    if (save && next && next !== title) void renameSession(sessionId, next);
  };

  return (
    <input
      ref={inputRef}
      className="wb-title-input"
      defaultValue={title}
      maxLength={200}
      aria-label="Session title"
      spellCheck={false}
      onBlur={() => finish(true)}
      onKeyDown={(event) => {
        if (event.key === 'Enter') {
          event.preventDefault();
          finish(true);
        } else if (event.key === 'Escape') {
          event.preventDefault();
          event.stopPropagation();
          finish(false);
        }
      }}
    />
  );
});

/** Project name and branch. Opens a small menu to copy the path or the branch name. */
const WorkspaceChip = memo(function WorkspaceChip({ projectId, workspaceId }: { projectId: Id; workspaceId: Id }) {
  const projectName = useData((s) => s.projects[projectId]?.name ?? null);
  const workspace = useWorkspace(workspaceId);
  const [anchor, setAnchor] = useState<HTMLButtonElement | null>(null);
  const [open, setOpen] = useState(false);

  if (!workspace) {
    return (
      <span className="tint-pill wb-gone" style={ERROR_TINT} title="The folder this session ran in was removed">
        Workspace removed
      </span>
    );
  }

  const branch = workspace.git?.branch ?? workspace.branch;
  const isWorktree = workspace.kind === 'worktree';
  const BranchIcon = isWorktree ? FolderGit2 : GitBranch;
  const items: MenuEntry[] = [
    { label: 'Copy path', icon: <Copy />, onSelect: () => void copyText(workspace.path, 'Path copied') },
    {
      label: 'Copy branch name',
      icon: <GitBranch />,
      disabled: !branch,
      onSelect: () => {
        if (branch) void copyText(branch, 'Branch name copied');
      },
    },
  ];

  return (
    <>
      <button
        ref={setAnchor}
        type="button"
        className="chip wb-chip"
        aria-haspopup="menu"
        aria-expanded={open}
        title={`${shortPath(workspace.path)}${isWorktree ? ' (worktree)' : ''}`}
        onClick={() => setOpen((value) => !value)}
      >
        <span className="wb-chip-project truncate">{projectName ?? 'Unknown project'}</span>
        {branch ? (
          <span className="wb-chip-branch mono">
            <BranchIcon size={12} aria-label={isWorktree ? 'Worktree branch' : 'Branch'} />
            <span className="truncate">{branch}</span>
          </span>
        ) : null}
      </button>
      <Menu anchor={anchor} open={open} onClose={() => setOpen(false)} items={items} />
    </>
  );
});

/**
 * Tokens, estimated cost and how full the context window is. Deliberately
 * quiet, until the window runs high: then a one-press way to compact it appears.
 */
const UsageMeter = memo(function UsageMeter({ sessionId, usage }: { sessionId: Id; usage: SessionUsage }) {
  if (!hasUsage(usage)) return null;
  const tokens = totalTokens(usage);
  const fill = usage.contextFill;
  const high = isContextHigh(fill);
  return (
    <div className="wb-usage no-drag" title={usageBreakdown(usage)}>
      <span className="wb-usage-text">
        {tokens > 0 ? <span>{formatTokens(tokens)} tokens</span> : null}
        {tokens > 0 && usage.costUsd > 0 ? <span aria-hidden="true">{'\u00b7'}</span> : null}
        {usage.costUsd > 0 ? <span>est. {formatCost(usage.costUsd)}</span> : null}
      </span>
      <ContextRing fill={fill} />
      {high ? (
        <button
          type="button"
          className="btn warn sm wb-compact"
          title="Ask Claude Code to compact the conversation, so the context window has room again"
          onClick={() => void compactSession(sessionId)}
        >
          <Minimize2 size={12} aria-hidden="true" />
          Compact
        </button>
      ) : null}
    </div>
  );
});

/** The agent's checklist as a pill: "3 of 7", a thin progress bar, and the full list on press. */
const TodoPill = memo(function TodoPill({ session }: { session: Pick<Session, 'todos' | 'phase'> }) {
  const [anchor, setAnchor] = useState<HTMLButtonElement | null>(null);
  const [open, setOpen] = useState(false);
  const progress = todoProgress(session.todos);
  if (!progress || !showTodos(session)) return null;
  const todos = session.todos ?? [];
  const done = progress.done === progress.total;
  return (
    <>
      <button
        ref={setAnchor}
        type="button"
        className={clsx('todo-pill no-drag', done && 'todo-pill-done')}
        aria-haspopup="dialog"
        aria-expanded={open}
        title={progress.active ? `Now: ${progress.active}` : 'The task list the agent keeps for itself'}
        onClick={() => setOpen((value) => !value)}
      >
        <ListChecks size={13} aria-hidden="true" />
        <span className="todo-pill-text">{progressLabel(progress, true)}</span>
        {progress.active ? <span className="todo-pill-active truncate">{progress.active}</span> : null}
        <span className="todo-pill-bar" style={{ width: `${Math.round(progress.ratio * 100)}%` }} aria-hidden="true" />
      </button>
      <Popover anchor={anchor} open={open} onClose={() => setOpen(false)} placement="bottom-end" className="todo-pop">
        <div className="todo-pop-head">
          <ListChecks size={14} aria-hidden="true" />
          Task list
          <span className="todo-pop-count">{progressLabel(progress)} done</span>
        </div>
        <TodoList todos={todos} />
      </Popover>
    </>
  );
});

/** Four toggles for the tools of the right panel. */
const PanelToggles = memo(function PanelToggles({ workspaceId }: { workspaceId: Id }) {
  const rightOpen = useUi((s) => s.rightOpen);
  const rightTab = useUi((s) => s.rightTab);
  const changed = useData((s) => s.workspaces[workspaceId]?.git?.changedFiles ?? 0);
  return (
    <div className="wb-toggles" role="group" aria-label="Side panel">
      {RIGHT_TABS.map(({ id, label, Icon }) => {
        const active = rightOpen && rightTab === id;
        const count = id === 'review' ? changed : 0;
        return (
          <button
            key={id}
            type="button"
            className={clsx('icon-btn wb-toggle', active && 'active')}
            aria-pressed={active}
            aria-label={count > 0 ? `${label}, ${count} changed ${count === 1 ? 'file' : 'files'}` : label}
            title={label}
            onClick={() => ui().toggleRight(id)}
          >
            <Icon size={16} />
            {count > 0 ? <span className="wb-badge mono">{count > 99 ? '99+' : count}</span> : null}
          </button>
        );
      })}
    </div>
  );
});

interface MenuProps {
  sessionId: Id;
  workspaceId: Id;
  hasWorkspace: boolean;
  engine: SessionEngine;
  /** The project has a check command, so running it is offered. */
  checkConfigured: boolean;
  pinned: boolean;
  archived: boolean;
  label: LabelColorId | null;
  onRename(): void;
}

/** The "..." menu. Label and Delete continue in a popover on the same button. */
const SessionMenu = memo(function SessionMenu({
  sessionId,
  workspaceId,
  hasWorkspace,
  engine,
  checkConfigured,
  pinned,
  archived,
  label,
  onRename,
}: MenuProps) {
  const [anchor, setAnchor] = useState<HTMLButtonElement | null>(null);
  const [open, setOpen] = useState<'menu' | 'label' | 'delete' | null>(null);
  const antigravityFound = useData((s) => Boolean(s.host?.antigravity?.found));
  const close = () => setOpen(null);

  const items: MenuEntry[] = [
    { label: 'Rename', icon: <Pencil />, onSelect: onRename },
    {
      label: pinned ? 'Unpin' : 'Pin',
      icon: pinned ? <PinOff /> : <Pin />,
      onSelect: () => void togglePin(sessionId),
    },
    {
      label: 'Label',
      icon: <Tag />,
      hint: LABEL_COLORS.find((color) => color.id === label)?.label,
      onSelect: () => setOpen('label'),
    },
    { type: 'separator' },
    ...(engine === 'antigravity'
      ? [
          {
            label: 'Open in Antigravity',
            icon: <Orbit />,
            onSelect: () => void openInAntigravity(sessionId),
          } satisfies MenuEntry,
          {
            label: 'Continue in Claude Code',
            icon: <ArrowRightLeft />,
            onSelect: () => void handoffSession(sessionId, 'claude'),
          } satisfies MenuEntry,
        ]
      : [
          {
            label: 'Open in Claude Code CLI',
            icon: <SquareTerminal />,
            disabled: !hasWorkspace,
            onSelect: () => void openClaudeTerminal(workspaceId, sessionId),
          } satisfies MenuEntry,
          ...(antigravityFound
            ? [
                {
                  label: 'Continue in Antigravity',
                  icon: <Orbit />,
                  onSelect: () => void handoffSession(sessionId, 'antigravity'),
                } satisfies MenuEntry,
              ]
            : []),
        ]),
    {
      label: 'Compact context',
      icon: <Minimize2 />,
      hint: '/compact',
      disabled: !hasWorkspace,
      onSelect: () => void compactSession(sessionId),
    },
    {
      label: 'Checkpoints',
      icon: <History />,
      hint: 'Undo the files of a turn',
      disabled: !hasWorkspace,
      onSelect: () => ui().openDialog({ kind: 'checkpoints', sessionId }),
    },
    {
      label: 'Run check',
      icon: <Play />,
      disabled: !hasWorkspace || !checkConfigured,
      hint: checkConfigured ? undefined : 'No check command',
      onSelect: () => void runCheck(sessionId),
    },
    {
      label: 'Export as Markdown',
      icon: <Download />,
      onSelect: () => void exportSession(sessionId),
    },
    { type: 'separator' },
    {
      label: archived ? 'Unarchive' : 'Archive',
      icon: archived ? <ArchiveRestore /> : <Archive />,
      onSelect: () => void setArchived(sessionId, !archived),
    },
    { label: 'Delete', icon: <Trash2 />, danger: true, onSelect: () => setOpen('delete') },
  ];

  return (
    <>
      <button
        ref={setAnchor}
        type="button"
        className="icon-btn"
        aria-label="Session actions"
        aria-haspopup="menu"
        aria-expanded={open !== null}
        onClick={() => setOpen((value) => (value ? null : 'menu'))}
      >
        <Ellipsis size={16} />
      </button>
      <Menu anchor={anchor} open={open === 'menu'} onClose={close} items={items} placement="bottom-end" />
      <Popover anchor={anchor} open={open === 'label'} onClose={close} placement="bottom-end">
        <div className="menu-label">Label</div>
        <LabelPicker
          value={label}
          onChange={(next) => {
            close();
            void setLabel(sessionId, next);
          }}
        />
      </Popover>
      <Popover anchor={anchor} open={open === 'delete'} onClose={close} placement="bottom-end" className="wb-confirm">
        <div className="wb-confirm-text">Delete this session? This cannot be undone.</div>
        <div className="wb-confirm-actions">
          <button type="button" className="btn sm ghost" onClick={close}>
            Cancel
          </button>
          <button
            type="button"
            className="btn sm danger"
            onClick={() => {
              close();
              void deleteSession(sessionId);
            }}
          >
            Delete
          </button>
        </div>
      </Popover>
    </>
  );
});

function SessionBar({ sessionId }: { sessionId: Id }) {
  const session = useSession(sessionId);
  const hasWorkspace = useData((s) => (session ? Boolean(s.workspaces[session.workspaceId]) : false));
  const checkConfigured = useData((s) => (session ? Boolean(s.projects[session.projectId]?.checkCommand) : false));
  const [renaming, setRenaming] = useState(false);
  const startRename = useCallback(() => setRenaming(true), []);
  if (!session) return <div className="wb-spacer" />;
  return (
    <>
      <PhaseIndicator phase={session.phase} className="wb-phase" />
      <SessionTitle
        sessionId={sessionId}
        title={session.title}
        unread={session.phase === 'completed'}
        renaming={renaming}
        setRenaming={setRenaming}
      />
      <WorkspaceChip projectId={session.projectId} workspaceId={session.workspaceId} />
      {session.engine === 'antigravity' ? (
        <span className="tint-pill wb-engine no-drag" title="This conversation lives in the Antigravity app">
          <Orbit size={11} aria-hidden="true" />
          Antigravity
        </span>
      ) : null}
      <TodoPill session={session} />
      <CheckPill sessionId={sessionId} check={session.check} configured={checkConfigured} />
      <div className="wb-spacer" />
      <UsageMeter sessionId={sessionId} usage={session.usage} />
      <PanelToggles workspaceId={session.workspaceId} />
      <SessionMenu
        sessionId={sessionId}
        workspaceId={session.workspaceId}
        hasWorkspace={hasWorkspace}
        engine={session.engine ?? 'claude'}
        checkConfigured={checkConfigured}
        pinned={session.pinned}
        archived={session.archived}
        label={session.label}
        onRename={startRename}
      />
    </>
  );
}

/**
 * The 44px bar above the chat. It is also the handle the native shell drags
 * the window by, so everything interactive in it opts out of dragging.
 */
export const TopBar = memo(function TopBar({ sessionId }: { sessionId: Id | null }) {
  const sidebarCollapsed = useUi((s) => s.sidebarCollapsed);
  return (
    <header className={clsx('wb-topbar drag-region', sidebarCollapsed && 'wb-topbar-inset')}>
      {sidebarCollapsed ? (
        <button
          type="button"
          className="icon-btn"
          aria-label="Show sidebar"
          title={`Show sidebar (${hotkeyLabel('mod+b')})`}
          onClick={() => ui().toggleSidebar()}
        >
          <PanelLeft size={16} />
        </button>
      ) : null}
      {sessionId ? <SessionBar key={sessionId} sessionId={sessionId} /> : <div className="wb-spacer" />}
    </header>
  );
});
