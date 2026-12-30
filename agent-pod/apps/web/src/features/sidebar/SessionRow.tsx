import { memo, useContext, useEffect, useRef, useState } from 'react';
import type {
  KeyboardEvent as ReactKeyboardEvent,
  MouseEvent as ReactMouseEvent,
  PointerEvent as ReactPointerEvent,
  SyntheticEvent,
} from 'react';
import { clsx } from 'clsx';
import { Archive, ArchiveRestore, ArrowRightLeft, GitBranch, MailOpen, Orbit, Pencil, Pin, PinOff, Tag, Trash2 } from 'lucide-react';
import { relativeTime, type Id } from '@pod/protocol';
import { LabelPicker } from '../../components/LabelPicker.tsx';
import type { MenuEntry } from '../../components/Menu.tsx';
import { PhaseIndicator } from '../../components/PhaseIndicator.tsx';
import { Popover } from '../../components/Popover.tsx';
import {
  deleteSession,
  markRead,
  renameSession,
  selectSession,
  setArchived,
  setLabel,
  togglePin,
} from '../../lib/actions.ts';
import { useData, useSession } from '../../state/store.ts';
import { handoffSession, openInAntigravity } from '../antigravity/actions.ts';
import { NowContext } from './hooks.ts';
import { SidebarMenu } from './SidebarMenu.tsx';

const LONG_PRESS_MS = 500;
/** A finger that travels further than this is scrolling, not pressing. */
const LONG_PRESS_SLOP = 10;

interface Point {
  x: number;
  y: number;
}

interface RowMenu {
  anchor: Point;
  viaKeyboard: boolean;
  returnFocus: HTMLElement | null;
}

export interface SessionRowProps {
  id: Id;
  selected: boolean;
  /** The one row Tab lands on. The arrow keys move from there. */
  tabStop: boolean;
}

const stop = (event: SyntheticEvent) => event.stopPropagation();

/** Where a menu opened from the keyboard hangs: just under the start of the title. */
function pointBelow(element: HTMLElement): Point {
  const rect = element.getBoundingClientRect();
  return { x: rect.left + 18, y: rect.bottom - 4 };
}

function RowTime({ ts }: { ts: number }) {
  const now = useContext(NowContext);
  return <span className="sb-row-time">{relativeTime(ts, now || Date.now())}</span>;
}

function RenameField({
  initial,
  onDone,
}: {
  initial: string;
  onDone(title: string | null, viaKeyboard: boolean): void;
}) {
  const [value, setValue] = useState(initial);
  // Enter and Escape unmount the field, and some browsers send a blur on the way out.
  const settled = useRef(false);
  const finish = (title: string | null, viaKeyboard: boolean) => {
    if (settled.current) return;
    settled.current = true;
    onDone(title, viaKeyboard);
  };
  return (
    <input
      className="sb-row-rename"
      value={value}
      aria-label="Session title"
      maxLength={200}
      spellCheck={false}
      autoFocus
      onFocus={(event) => event.currentTarget.select()}
      onChange={(event) => setValue(event.target.value)}
      onClick={stop}
      onDoubleClick={stop}
      onPointerDown={stop}
      onContextMenu={stop}
      onKeyDown={(event) => {
        event.stopPropagation();
        // Enter also confirms an input method candidate. That one is not ours.
        if (event.nativeEvent.isComposing) return;
        if (event.key === 'Enter') {
          event.preventDefault();
          finish(value, true);
        } else if (event.key === 'Escape') {
          event.preventDefault();
          finish(null, true);
        }
      }}
      onBlur={() => finish(value, false)}
    />
  );
}

/**
 * One session, one 23px line. The row subscribes to its own session, so a
 * change in another session never renders it.
 */
export const SessionRow = memo(function SessionRow({ id, selected, tabStop }: SessionRowProps) {
  const session = useSession(id);
  const workspaceId = session?.workspaceId;
  const worktree = useData((s) => {
    const workspace = workspaceId ? s.workspaces[workspaceId] : undefined;
    return workspace?.kind === 'worktree' ? workspace.name : null;
  });
  const antigravityFound = useData((s) => Boolean(s.host?.antigravity?.found));

  const [menu, setMenu] = useState<RowMenu | null>(null);
  const [confirmDelete, setConfirmDelete] = useState(false);
  const [labelAnchor, setLabelAnchor] = useState<HTMLElement | null>(null);
  const [renaming, setRenaming] = useState(false);

  const mainRef = useRef<HTMLButtonElement>(null);
  const labelRef = useRef<HTMLButtonElement>(null);
  const press = useRef<{ timer: number; x: number; y: number } | null>(null);
  const swallowClick = useRef(false);
  const refocus = useRef(false);

  useEffect(
    () => () => {
      if (press.current) window.clearTimeout(press.current.timer);
    },
    [],
  );

  // Renaming swaps the row button for a text field. Give focus back once the button returns.
  useEffect(() => {
    if (renaming || !refocus.current) return;
    refocus.current = false;
    mainRef.current?.focus({ preventScroll: true });
  }, [renaming]);

  if (!session) return null;

  const { archived, label, phase, pinned } = session;
  const title = session.title || 'New session';

  const openMenu = (anchor: Point, viaKeyboard: boolean) => {
    setConfirmDelete(false);
    setLabelAnchor(null);
    setMenu({ anchor, viaKeyboard, returnFocus: mainRef.current });
  };
  const closeMenu = () => {
    setMenu(null);
    setConfirmDelete(false);
  };

  const cancelPress = () => {
    if (!press.current) return;
    window.clearTimeout(press.current.timer);
    press.current = null;
  };

  const startRename = () => {
    if (!archived) setRenaming(true);
  };
  const finishRename = (next: string | null, viaKeyboard: boolean) => {
    refocus.current = viaKeyboard;
    setRenaming(false);
    const clean = next?.trim();
    if (clean && clean !== session.title) void renameSession(id, clean);
  };

  const menuItems = (): MenuEntry[] => {
    const remove: MenuEntry = {
      label: confirmDelete ? 'Press again to delete' : 'Delete',
      icon: <Trash2 />,
      danger: true,
      onSelect: () => {
        if (confirmDelete) {
          void deleteSession(id);
          return;
        }
        // The menu closes itself before it calls this. Put it back for the second press.
        setMenu(menu);
        setConfirmDelete(true);
      },
    };
    if (archived) {
      return [
        { label: 'Unarchive', icon: <ArchiveRestore />, onSelect: () => void setArchived(id, false) },
        { type: 'separator' },
        remove,
      ];
    }
    const items: MenuEntry[] = [
      { label: 'Rename', icon: <Pencil />, hint: 'F2', onSelect: startRename },
      { label: pinned ? 'Unpin' : 'Pin', icon: pinned ? <PinOff /> : <Pin />, onSelect: () => void togglePin(id) },
    ];
    if (phase === 'completed') {
      items.push({ label: 'Mark as read', icon: <MailOpen />, onSelect: () => void markRead(id) });
    }
    const isAg = session.engine === 'antigravity';
    items.push(
      { label: 'Label', icon: <Tag />, onSelect: () => setLabelAnchor(labelRef.current) },
      { type: 'separator' },
    );
    if (isAg) {
      items.push(
        { label: 'Open in Antigravity', icon: <Orbit />, onSelect: () => void openInAntigravity(id) },
        { label: 'Continue in Claude Code', icon: <ArrowRightLeft />, onSelect: () => void handoffSession(id, 'claude') },
        { type: 'separator' },
      );
    } else if (antigravityFound) {
      items.push(
        { label: 'Continue in Antigravity', icon: <Orbit />, onSelect: () => void handoffSession(id, 'antigravity') },
        { type: 'separator' },
      );
    }
    items.push(
      { label: 'Archive', icon: <Archive />, onSelect: () => void setArchived(id, true) },
      remove,
    );
    return items;
  };

  const onClick = () => {
    if (swallowClick.current) {
      swallowClick.current = false;
      return;
    }
    if (!renaming) selectSession(id);
  };

  const onContextMenu = (event: ReactMouseEvent<HTMLDivElement>) => {
    event.preventDefault();
    cancelPress();
    // A menu key reports no pointer position. Hang the menu off the row instead.
    if (event.clientX === 0 && event.clientY === 0) openMenu(pointBelow(event.currentTarget), true);
    else openMenu({ x: event.clientX, y: event.clientY }, false);
  };

  // Long press, for touch screens that send no contextmenu event of their own.
  const onPointerDown = (event: ReactPointerEvent<HTMLDivElement>) => {
    swallowClick.current = false;
    if (event.pointerType === 'mouse') return;
    if ((event.target as Element).closest('.sb-row-ctl')) return;
    cancelPress();
    const point = { x: event.clientX, y: event.clientY };
    const timer = window.setTimeout(() => {
      press.current = null;
      // The finger is still down. Lifting it must not open the session.
      swallowClick.current = true;
      openMenu(point, false);
    }, LONG_PRESS_MS);
    press.current = { timer, ...point };
  };
  const onPointerMove = (event: ReactPointerEvent<HTMLDivElement>) => {
    const start = press.current;
    if (start && Math.hypot(event.clientX - start.x, event.clientY - start.y) > LONG_PRESS_SLOP) cancelPress();
  };

  const onKeyDown = (event: ReactKeyboardEvent<HTMLButtonElement>) => {
    if (event.key === 'F2') {
      event.preventDefault();
      startRename();
    } else if (event.key === 'ContextMenu' || (event.key === 'F10' && event.shiftKey)) {
      event.preventDefault();
      openMenu(pointBelow(event.currentTarget), true);
    }
  };

  // The mark and the age share one slot: a working session shows the spinner
  // instead of its age, and a quiet one shows the age with no gray dot at all.
  const mark = (
    <span className="sb-row-mark">{phase === 'idle' ? null : <PhaseIndicator phase={phase} size={9} />}</span>
  );

  // The menu and the picker are siblings of the row, not children: React sends
  // events from a portal to its React parent, and a press inside a menu must
  // not count as a press on the row.
  return (
    <>
      <div
        className={clsx('sb-row', selected && 'selected', archived && 'archived', phase === 'completed' && 'unread')}
        data-label={label ?? undefined}
        data-open={menu || labelAnchor ? '' : undefined}
        onClick={onClick}
        onContextMenu={onContextMenu}
        onPointerDown={onPointerDown}
        onPointerMove={onPointerMove}
        onPointerUp={cancelPress}
        onPointerCancel={cancelPress}
        onPointerLeave={cancelPress}
      >
        {renaming ? (
          <span className="sb-row-main">
            <RenameField initial={session.title} onDone={finishRename} />
          </span>
        ) : (
          <button
            ref={mainRef}
            type="button"
            className="sb-row-main"
            data-sb-row={id}
            tabIndex={tabStop ? 0 : -1}
            aria-current={selected ? 'true' : undefined}
            onKeyDown={onKeyDown}
            onDoubleClick={startRename}
          >
            <span className="sb-row-title truncate" title={title}>
              {title}
            </span>
            {session.engine === 'antigravity' ? (
              <span className="sb-row-branch sb-row-engine" role="img" aria-label="Antigravity conversation" title="Antigravity">
                <Orbit size={11} />
              </span>
            ) : null}
            {worktree ? (
              <span className="sb-row-branch" role="img" aria-label={`Worktree ${worktree}`} title={worktree}>
                <GitBranch size={11} />
              </span>
            ) : null}
            {session.subagentCount > 0 ? (
              <span
                className="tint-pill sb-pill sb-pill-sub"
                title={session.subagentCount === 1 ? '1 subagent working' : `${session.subagentCount} subagents working`}
              >
                +{session.subagentCount}
              </span>
            ) : null}
          </button>
        )}

        {archived || renaming ? null : (
          <>
            <button
              ref={labelRef}
              type="button"
              className={clsx('sb-row-ctl', label && 'set')}
              tabIndex={-1}
              title={label ? 'Change label' : 'Label'}
              aria-label={label ? `Label: ${label}. Change label` : 'Add label'}
              aria-haspopup="dialog"
              aria-expanded={labelAnchor !== null}
              onClick={(event) => {
                event.stopPropagation();
                const button = event.currentTarget;
                setLabelAnchor((open) => (open ? null : button));
              }}
            >
              {label ? <span className="sb-label-dot" /> : <Tag size={13} />}
            </button>
            <button
              type="button"
              className={clsx('sb-row-ctl', pinned && 'set pinned')}
              tabIndex={-1}
              title={pinned ? 'Unpin' : 'Pin'}
              aria-label={pinned ? 'Unpin' : 'Pin'}
              aria-pressed={pinned}
              onClick={(event) => {
                event.stopPropagation();
                void togglePin(id);
              }}
            >
              <Pin size={13} fill={pinned ? 'currentColor' : 'none'} />
            </button>
          </>
        )}

        {phase === 'waiting' ? (
          <span className="tint-pill sb-pill sb-pill-wait">Waiting</span>
        ) : phase === 'error' ? (
          <span className="tint-pill sb-pill sb-pill-fail" title={session.lastError ?? undefined}>
            Failed
          </span>
        ) : phase === 'running' ? null : (
          <RowTime ts={session.updatedAt} />
        )}

        {mark}
      </div>

      {menu ? (
        <SidebarMenu
          anchor={menu.anchor}
          onClose={closeMenu}
          items={menuItems()}
          viaKeyboard={menu.viaKeyboard}
          returnFocus={menu.returnFocus}
        />
      ) : null}
      {labelAnchor ? (
        <Popover anchor={labelAnchor} open onClose={() => setLabelAnchor(null)} placement="bottom-end">
          <LabelPicker
            value={label}
            onChange={(next) => {
              setLabelAnchor(null);
              void setLabel(id, next);
            }}
          />
        </Popover>
      ) : null}
    </>
  );
});
