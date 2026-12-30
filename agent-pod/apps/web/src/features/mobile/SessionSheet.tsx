import { useEffect, useState, type FormEvent, type ReactNode } from 'react';
import { Archive, ArchiveRestore, ArrowRightLeft, CheckCheck, Download, Orbit, Pencil, Pin, PinOff, SquareTerminal, Trash2 } from 'lucide-react';
import type { Id } from '@pod/protocol';
import { LabelPicker } from '../../components/LabelPicker.tsx';
import { PhaseIndicator } from '../../components/PhaseIndicator.tsx';
import { deleteSession, exportSession, markRead, renameSession, setArchived, setLabel, togglePin } from '../../lib/actions.ts';
import { useData, useProject, useSession } from '../../state/store.ts';
import { handoffSession, openInAntigravity } from '../antigravity/actions.ts';
import { Sheet } from './Sheet.tsx';

export interface SessionSheetProps {
  sessionId: Id;
  onClose(): void;
  /** Shown as "Open in Claude Code CLI" when given, or under `openLabel`. */
  onOpenCli?(): void;
  openLabel?: string;
}

interface ActionProps {
  icon: ReactNode;
  label: string;
  danger?: boolean;
  /** A destructive row that was pressed once and waits for the second press. */
  armed?: boolean;
  disabled?: boolean;
  onSelect(): void;
}

function Action({ icon, label, danger, armed, disabled, onSelect }: ActionProps) {
  const tone = `${danger ? ' m-action-danger' : ''}${armed ? ' m-action-armed' : ''}`;
  return (
    <button type="button" className={`m-action${tone}`} disabled={disabled} onClick={onSelect}>
      {icon}
      <span className="truncate">{label}</span>
    </button>
  );
}

/** The actions of one session, as a sheet: label, pin, rename, read state, archive, delete. */
export function SessionSheet({ sessionId, onClose, onOpenCli, openLabel }: SessionSheetProps) {
  const session = useSession(sessionId);
  const project = useProject(session?.projectId);
  const antigravityFound = useData((s) => Boolean(s.host?.antigravity?.found));
  const [renaming, setRenaming] = useState(false);
  const [title, setTitle] = useState('');
  const [confirmDelete, setConfirmDelete] = useState(false);

  // Deleted elsewhere while the sheet was open.
  useEffect(() => {
    if (!session) onClose();
  }, [session, onClose]);

  // The delete row arms for a few seconds, then goes back to rest.
  useEffect(() => {
    if (!confirmDelete) return;
    const timer = window.setTimeout(() => setConfirmDelete(false), 4000);
    return () => window.clearTimeout(timer);
  }, [confirmDelete]);

  if (!session) return null;

  const run = (action: () => unknown) => {
    onClose();
    void action();
  };

  const submitRename = (event: FormEvent) => {
    event.preventDefault();
    const clean = title.trim();
    if (clean && clean !== session.title) void renameSession(session.id, clean);
    onClose();
  };

  return (
    <Sheet label={`Actions for ${session.title}`} onClose={onClose}>
      <div className="m-sheet-head">
        <PhaseIndicator phase={session.phase} size={8} />
        <div className="m-sheet-heading">
          <div className="m-sheet-title truncate">{session.title || 'Untitled session'}</div>
          {project ? <div className="m-sheet-sub truncate">{project.name}</div> : null}
        </div>
      </div>

      {renaming ? (
        <form className="m-rename" onSubmit={submitRename}>
          <input
            className="input"
            value={title}
            // The field exists only after the user asked for it, so taking the focus is expected.
            autoFocus
            aria-label="Session title"
            autoComplete="off"
            enterKeyHint="done"
            onChange={(event) => setTitle(event.target.value)}
            onFocus={(event) => event.target.select()}
          />
          <div className="m-rename-actions">
            <button type="button" className="btn sec lg" onClick={() => setRenaming(false)}>
              Cancel
            </button>
            <button type="submit" className="btn lg" disabled={!title.trim()}>
              Save
            </button>
          </div>
        </form>
      ) : (
        <>
          <div className="m-sheet-labels">
            <span className="m-sheet-caption">Label</span>
            <LabelPicker value={session.label} onChange={(label) => void setLabel(session.id, label)} />
          </div>
          <div className="m-actions">
            <Action
              icon={session.pinned ? <PinOff size={17} /> : <Pin size={17} />}
              label={session.pinned ? 'Unpin' : 'Pin'}
              onSelect={() => run(() => togglePin(session.id))}
            />
            <Action
              icon={<Pencil size={17} />}
              label="Rename"
              onSelect={() => {
                setTitle(session.title);
                setRenaming(true);
              }}
            />
            <Action
              icon={<CheckCheck size={17} />}
              label="Mark as read"
              disabled={session.phase !== 'completed'}
              onSelect={() => run(() => markRead(session.id))}
            />
            {session.engine === 'antigravity' ? (
              <>
                <Action icon={<Orbit size={17} />} label="Open in Antigravity" onSelect={() => run(() => openInAntigravity(session.id))} />
                <Action
                  icon={<ArrowRightLeft size={17} />}
                  label="Continue in Claude Code"
                  onSelect={() => run(() => handoffSession(session.id, 'claude'))}
                />
              </>
            ) : (
              <>
                {onOpenCli ? (
                  <Action icon={<SquareTerminal size={17} />} label={openLabel ?? 'Open in Claude Code CLI'} onSelect={() => run(onOpenCli)} />
                ) : null}
                {antigravityFound ? (
                  <Action
                    icon={<Orbit size={17} />}
                    label="Continue in Antigravity"
                    onSelect={() => run(() => handoffSession(session.id, 'antigravity'))}
                  />
                ) : null}
              </>
            )}
            <Action icon={<Download size={17} />} label="Export as Markdown" onSelect={() => run(() => exportSession(session.id))} />
            <Action
              icon={session.archived ? <ArchiveRestore size={17} /> : <Archive size={17} />}
              label={session.archived ? 'Unarchive' : 'Archive'}
              onSelect={() => run(() => setArchived(session.id, !session.archived))}
            />
            <Action
              icon={<Trash2 size={17} />}
              label={confirmDelete ? 'Tap again to delete for good' : 'Delete'}
              danger
              armed={confirmDelete}
              onSelect={() => {
                if (confirmDelete) run(() => deleteSession(session.id));
                else setConfirmDelete(true);
              }}
            />
          </div>
        </>
      )}
    </Sheet>
  );
}
