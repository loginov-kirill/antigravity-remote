import { memo, useEffect, useMemo, useRef, useState, type KeyboardEvent } from 'react';
import { FileText, Minus, Plus, Undo2 } from 'lucide-react';
import type { DiffScope, FileChange } from '@pod/protocol';
import { useMediaQuery } from '../../lib/hooks.ts';
import { ConfirmButton } from './ConfirmButton.tsx';
import { useColumns } from './hooks.ts';
import {
  fitPath,
  pathBudget,
  PATH_CHAR_PX,
  rowActions,
  statParts,
  STATUS_LETTER,
  STATUS_WORD,
  type ScopeLists,
} from './logic.ts';

export interface FileListProps {
  scope: DiffScope;
  lists: ScopeLists;
  selectedPath: string | null;
  busy: ReadonlySet<string>;
  onSelect(scope: DiffScope, path: string): void;
  /** Move the selection by one row. Returns false at either end of the list. */
  onStep(delta: number): boolean;
  onStage(change: FileChange): void;
  onUnstage(change: FileChange): void;
  onDiscard(change: FileChange): void;
  onOpen(path: string): void;
  onStageAll(): void;
  onUnstageAll(): void;
}

// These follow the row layout in review.css: margins, borders, padding, badge, gap and the scrollbar.
const ROW_FIXED_PX = 50;
const STAT_CHAR_PX = 6.6;
const STAT_GAP_PX = 7;
const TOUCH_ACTION_PX = 34;

function reservedPx(statChars: number, actionCount: number, coarse: boolean): number {
  const stat = statChars ? statChars * STAT_CHAR_PX + STAT_GAP_PX : 0;
  // With a mouse the actions float over the row on hover. On touch they are always there and take room.
  const actions = coarse ? actionCount * TOUCH_ACTION_PX + 4 : 0;
  return ROW_FIXED_PX + stat + actions;
}

interface FileRowProps {
  change: FileChange;
  rowScope: DiffScope;
  selected: boolean;
  busy: boolean;
  columns: number;
  coarse: boolean;
  onSelect(scope: DiffScope, path: string): void;
  onStage(change: FileChange): void;
  onUnstage(change: FileChange): void;
  onDiscard(change: FileChange): void;
  onOpen(path: string): void;
}

const FileRow = memo(function FileRow({
  change,
  rowScope,
  selected,
  busy,
  columns,
  coarse,
  onSelect,
  onStage,
  onUnstage,
  onDiscard,
  onOpen,
}: FileRowProps) {
  const [asking, setAsking] = useState(false);
  const stat = statParts(change);
  const actions = rowActions(change, rowScope);
  const actionCount = Number(actions.stage) + Number(actions.unstage) + Number(actions.discard) + Number(actions.open);
  const statChars = stat.binary ? 3 : (stat.added?.length ?? 0) + (stat.removed?.length ?? 0) + (stat.added && stat.removed ? 1 : 0);
  const parts = useMemo(
    () => fitPath(change.path, pathBudget(columns, reservedPx(statChars, actionCount, coarse))),
    [change.path, columns, statChars, actionCount, coarse],
  );
  const title = change.oldPath ? `${change.path} (renamed from ${change.oldPath})` : change.path;

  return (
    <div
      className="rv-file"
      data-selected={selected ? 'true' : undefined}
      data-asking={asking ? 'true' : undefined}
      data-busy={busy ? 'true' : undefined}
    >
      <button
        type="button"
        className="rv-file-main"
        title={title}
        aria-current={selected ? 'true' : undefined}
        onClick={(event) => {
          // Safari does not focus a button on click, and the list keys need focus inside the list.
          event.currentTarget.focus();
          onSelect(rowScope, change.path);
        }}
      >
        <span className="rv-badge" data-status={change.status} aria-hidden="true">
          {STATUS_LETTER[change.status]}
        </span>
        <span className="sr-only">{STATUS_WORD[change.status]}</span>
        <span className="rv-path">
          {parts.dir ? <span className="rv-dir">{parts.dir}</span> : null}
          <span className="rv-name">{parts.name}</span>
        </span>
        {statChars ? (
          <span className="rv-stat">
            {stat.binary ? <span className="rv-bin">bin</span> : null}
            {stat.added ? <span className="rv-add">{stat.added}</span> : null}
            {stat.removed ? <span className="rv-del">{stat.removed}</span> : null}
          </span>
        ) : null}
      </button>
      {actionCount ? (
        <span className="rv-file-actions">
          {busy ? <span className="spinner rv-row-spinner" aria-label="Working" /> : null}
          {actions.open ? (
            <button
              type="button"
              className="icon-btn sm"
              aria-label={`Open file ${change.path}`}
              title="Open file"
              onClick={() => onOpen(change.path)}
            >
              <FileText size={14} aria-hidden="true" />
            </button>
          ) : null}
          {actions.discard ? (
            <ConfirmButton
              className="icon-btn sm"
              confirmClassName="btn danger sm rv-ask"
              confirmLabel="Discard?"
              label={`Discard changes in ${change.path}`}
              title={change.status === 'untracked' ? 'Discard (deletes this untracked file)' : 'Discard changes'}
              disabled={busy}
              onConfirm={() => onDiscard(change)}
              onArmedChange={setAsking}
            >
              <Undo2 size={14} aria-hidden="true" />
            </ConfirmButton>
          ) : null}
          {actions.stage ? (
            <button
              type="button"
              className="icon-btn sm"
              aria-label={`Stage ${change.path}`}
              title="Stage"
              disabled={busy}
              onClick={() => onStage(change)}
            >
              <Plus size={14} aria-hidden="true" />
            </button>
          ) : null}
          {actions.unstage ? (
            <button
              type="button"
              className="icon-btn sm"
              aria-label={`Unstage ${change.path}`}
              title="Unstage"
              disabled={busy}
              onClick={() => onUnstage(change)}
            >
              <Minus size={14} aria-hidden="true" />
            </button>
          ) : null}
        </span>
      ) : null}
    </div>
  );
});

interface GroupProps {
  title: string;
  rowScope: DiffScope;
  changes: FileChange[];
  action?: { label: string; busy: boolean; run(): void };
  active: boolean;
  selectedPath: string | null;
  busy: ReadonlySet<string>;
  columns: number;
  coarse: boolean;
  handlers: Pick<FileRowProps, 'onSelect' | 'onStage' | 'onUnstage' | 'onDiscard' | 'onOpen'>;
}

function Group({ title, rowScope, changes, action, active, selectedPath, busy, columns, coarse, handlers }: GroupProps) {
  if (!changes.length) return null;
  return (
    <section className="rv-group" aria-label={title}>
      <div className="rv-group-head">
        <span className="rv-group-title">
          {title} ({changes.length})
        </span>
        {action ? (
          <button type="button" className="rv-group-act" disabled={action.busy} onClick={action.run}>
            {action.busy ? <span className="spinner" aria-hidden="true" /> : null}
            {action.label}
          </button>
        ) : null}
      </div>
      {changes.map((change) => (
        <FileRow
          key={change.path}
          change={change}
          rowScope={rowScope}
          selected={active && change.path === selectedPath}
          busy={busy.has(`file:${change.path}`)}
          columns={columns}
          coarse={coarse}
          {...handlers}
        />
      ))}
    </section>
  );
}

/** The changed files of the current scope. Arrow keys and j / k walk the rows while focus is inside. */
export const FileList = memo(function FileList({
  scope,
  lists,
  selectedPath,
  busy,
  onSelect,
  onStep,
  onStage,
  onUnstage,
  onDiscard,
  onOpen,
  onStageAll,
  onUnstageAll,
}: FileListProps) {
  const ref = useRef<HTMLDivElement>(null);
  const columns = useColumns(ref, PATH_CHAR_PX);
  const coarse = useMediaQuery('(pointer: coarse)');
  const followFocus = useRef(false);
  const handlers = useMemo(
    () => ({ onSelect, onStage, onUnstage, onDiscard, onOpen }),
    [onSelect, onStage, onUnstage, onDiscard, onOpen],
  );

  useEffect(() => {
    const list = ref.current;
    const row = list?.querySelector<HTMLElement>('.rv-file[data-selected="true"]');
    if (!list || !row) return;
    // Only the list itself may scroll: scrollIntoView would also move any clipped ancestor,
    // which breaks layouts that slide panels sideways.
    const box = list.getBoundingClientRect();
    const at = row.getBoundingClientRect();
    if (box.height > 0) {
      // The group header stays pinned at the top and would cover the row.
      const top = box.top + (list.querySelector<HTMLElement>('.rv-group-head')?.offsetHeight ?? 0);
      if (at.top < top) list.scrollTop -= top - at.top;
      else if (at.bottom > box.bottom) list.scrollTop += at.bottom - box.bottom;
    }
    if (followFocus.current) row.querySelector<HTMLElement>('.rv-file-main')?.focus({ preventScroll: true });
    followFocus.current = false;
  }, [scope, selectedPath]);

  const onKeyDown = (event: KeyboardEvent<HTMLDivElement>) => {
    if (event.metaKey || event.ctrlKey || event.altKey) return;
    const delta =
      event.key === 'j' || event.key === 'ArrowDown' ? 1 : event.key === 'k' || event.key === 'ArrowUp' ? -1 : 0;
    if (!delta) return;
    event.preventDefault();
    followFocus.current = onStep(delta);
  };

  const shared = { selectedPath, busy, columns, coarse, handlers };
  return (
    <div ref={ref} className="rv-files-list" role="group" aria-label="Changed files" onKeyDown={onKeyDown}>
      {scope === 'branch' ? (
        <Group title="On this branch" rowScope="branch" changes={lists.branch} active {...shared} />
      ) : (
        <>
          <Group
            title="Staged"
            rowScope="staged"
            changes={lists.staged}
            active={scope === 'staged'}
            action={{ label: 'Unstage all', busy: busy.has('unstage-all'), run: onUnstageAll }}
            {...shared}
          />
          <Group
            title="Changes"
            rowScope="working"
            changes={lists.working}
            active={scope === 'working'}
            action={{ label: 'Stage all', busy: busy.has('stage-all'), run: onStageAll }}
            {...shared}
          />
        </>
      )}
    </div>
  );
});
