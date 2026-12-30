import { memo, useCallback, useEffect, useMemo, useRef, useState, type CSSProperties, type KeyboardEvent } from 'react';
import { ArrowRight, ChevronDown, ChevronUp, FileText, MessageSquareText, Plus, WrapText, X } from 'lucide-react';
import type { DiffHunk, DiffLine, DiffScope, FileChange, Id, ReviewNote } from '@pod/protocol';
import { hotkeyLabel, useIsMobile, useMediaQuery } from '../../lib/hooks.ts';
import { ui, useUi } from '../../state/ui.ts';
import { revealWithin } from './dom.ts';
import { useColumns, type FileDiffState } from './hooks.ts';
import {
  anchorKey,
  canHighlight,
  capHunks,
  detachedNotes,
  FIRST_LINES,
  fitPath,
  gutterDigits,
  lineAnchor,
  MORE_LINES,
  noteForLine,
  notesByAnchor,
  PATH_CHAR_PX,
  pathBudget,
  statParts,
  STATUS_WORD,
  type IndexedNote,
} from './logic.ts';

type HighlightModule = typeof import('./highlight.ts');
type HighlightFn = (text: string) => string | null;

let highlightModule: HighlightModule | null = null;
let highlightLoading: Promise<HighlightModule> | null = null;

/** Grammars arrive after the first paint. Until then, and for unknown file types, lines stay plain. */
function useHighlighter(path: string, enabled: boolean): HighlightFn | null {
  const [mod, setMod] = useState<HighlightModule | null>(highlightModule);
  useEffect(() => {
    if (mod || !enabled) return;
    let cancelled = false;
    highlightLoading ??= import('./highlight.ts');
    highlightLoading
      .then((loaded) => {
        highlightModule = loaded;
        if (!cancelled) setMod(loaded);
      })
      .catch(() => {
        // Colors are optional. A failed chunk load leaves plain text and may be tried again later.
        highlightLoading = null;
      });
    return () => {
      cancelled = true;
    };
  }, [mod, enabled]);
  return useMemo(() => {
    if (!mod || !enabled) return null;
    const language = mod.languageFor(path);
    if (!language) return null;
    return (text: string) => mod.highlightLine(language, text);
  }, [mod, enabled, path]);
}

function NoteCard({ item, where, onRemove }: { item: IndexedNote; where?: string; onRemove(index: number): void }) {
  return (
    <div className="rv-note-row">
      <div className="rv-note">
        <MessageSquareText size={13} aria-hidden="true" />
        <div className="rv-note-text">
          {where ? <span className="rv-note-where">{where}</span> : null}
          {item.note.note}
        </div>
        <button type="button" className="icon-btn sm" aria-label="Remove note" title="Remove note" onClick={() => onRemove(item.index)}>
          <X size={13} aria-hidden="true" />
        </button>
      </div>
    </div>
  );
}

function NoteEditor({ onAdd, onCancel }: { onAdd(text: string): void; onCancel(): void }) {
  const [text, setText] = useState('');
  const ref = useRef<HTMLTextAreaElement>(null);
  const cardRef = useRef<HTMLDivElement>(null);
  useEffect(() => {
    ref.current?.focus({ preventScroll: true });
    if (cardRef.current) revealWithin(cardRef.current, '.rv-diff-scroll');
  }, []);
  const ready = text.trim().length > 0;
  return (
    <div className="rv-note-row">
      <div ref={cardRef} className="rv-note-edit">
        <textarea
          ref={ref}
          className="textarea"
          rows={3}
          placeholder="Note for the agent about this line..."
          aria-label="Review note"
          value={text}
          onChange={(event) => setText(event.target.value)}
          onKeyDown={(event) => {
            if (event.key === 'Enter' && (event.metaKey || event.ctrlKey)) {
              event.preventDefault();
              if (ready) onAdd(text);
            } else if (event.key === 'Escape') {
              event.preventDefault();
              event.stopPropagation();
              onCancel();
            }
          }}
        />
        <div className="rv-note-edit-foot">
          <span className="rv-hint">
            <span className="kbd">{hotkeyLabel('mod+Enter')}</span>
          </span>
          <button type="button" className="btn ghost sm" onClick={onCancel}>
            Cancel
          </button>
          <button type="button" className="btn sm" disabled={!ready} onClick={() => onAdd(text)}>
            Add note
          </button>
        </div>
      </div>
    </div>
  );
}

interface RowHandlers {
  onStart(key: string): void;
  onAdd(line: DiffLine, text: string): void;
  onCancel(): void;
  onRemove(index: number): void;
}

interface DiffRowProps extends RowHandlers {
  line: DiffLine;
  notes: IndexedNote[] | undefined;
  editing: boolean;
  /** One line per hunk is a tab stop. The arrow keys reach the rest. */
  tabStop: boolean;
  highlight: HighlightFn | null;
}

const MARKER = { add: '+', del: '-', context: ' ' } as const;

const DiffRow = memo(function DiffRow({ line, notes, editing, tabStop, highlight, onStart, onAdd, onCancel, onRemove }: DiffRowProps) {
  const anchor = lineAnchor(line);
  const html = highlight ? highlight(line.text) : null;
  return (
    <>
      <div className="rv-line" data-kind={line.kind}>
        <button
          type="button"
          className="rv-gut"
          tabIndex={tabStop ? 0 : -1}
          disabled={!anchor}
          aria-label={anchor ? `Add note on ${anchor.side === 'old' ? 'removed line' : 'line'} ${anchor.line}` : undefined}
          onClick={() => {
            if (anchor) onStart(anchorKey(anchor));
          }}
        >
          <span className="rv-no">{line.oldNo ?? ''}</span>
          <span className="rv-no">{line.newNo ?? ''}</span>
          <span className="rv-mark" aria-hidden="true">
            {MARKER[line.kind]}
          </span>
          <span className="rv-plus" aria-hidden="true">
            <Plus size={11} strokeWidth={2.6} />
          </span>
        </button>
        {html !== null ? (
          <code className="rv-code" dangerouslySetInnerHTML={{ __html: html }} />
        ) : (
          <code className="rv-code">{line.text}</code>
        )}
      </div>
      {notes?.map((item) => <NoteCard key={item.index} item={item} onRemove={onRemove} />)}
      {editing ? <NoteEditor onAdd={(text) => onAdd(line, text)} onCancel={onCancel} /> : null}
    </>
  );
});

interface HunkBlockProps extends RowHandlers {
  hunk: DiffHunk;
  byAnchor: ReadonlyMap<string, IndexedNote[]>;
  editKey: string | null;
  highlight: HighlightFn | null;
}

const HunkBlock = memo(function HunkBlock({ hunk, byAnchor, editKey, highlight, onStart, onAdd, onCancel, onRemove }: HunkBlockProps) {
  return (
    <div className="rv-hunk">
      <div className="rv-hunk-head">
        <span>{hunk.header}</span>
      </div>
      {hunk.lines.map((line, index) => {
        const anchor = lineAnchor(line);
        const key = anchor ? anchorKey(anchor) : null;
        return (
          <DiffRow
            key={index}
            line={line}
            notes={key ? byAnchor.get(key) : undefined}
            editing={key !== null && key === editKey}
            tabStop={index === 0}
            highlight={highlight}
            onStart={onStart}
            onAdd={onAdd}
            onCancel={onCancel}
            onRemove={onRemove}
          />
        );
      })}
    </div>
  );
});

function describeAnchor(note: ReviewNote): string {
  return note.side === 'old' ? `Removed line ${note.line}` : `Line ${note.line}`;
}

interface DiffBodyProps {
  workspaceId: Id;
  path: string;
  hunks: DiffHunk[];
  wrap: boolean;
}

function DiffBody({ workspaceId, path, hunks, wrap }: DiffBodyProps) {
  const [limit, setLimit] = useState(FIRST_LINES);
  const [editKey, setEditKey] = useState<string | null>(null);
  const allNotes = useUi((s) => s.reviewNotes[workspaceId]);
  const capped = useMemo(() => capHunks(hunks, limit), [hunks, limit]);
  const digits = useMemo(() => gutterDigits(hunks), [hunks]);
  const byAnchor = useMemo(() => notesByAnchor(allNotes, path), [allNotes, path]);
  const detached = useMemo(() => detachedNotes(byAnchor, hunks), [byAnchor, hunks]);
  const colored = useMemo(() => canHighlight(hunks), [hunks]);
  const highlight = useHighlighter(path, colored);

  const onStart = useCallback((key: string) => setEditKey(key), []);
  const onCancel = useCallback(() => setEditKey(null), []);
  const onAdd = useCallback(
    (line: DiffLine, text: string) => {
      const note = noteForLine(path, line, text);
      if (note) ui().addReviewNote(workspaceId, note);
      setEditKey(null);
    },
    [path, workspaceId],
  );
  const onRemove = useCallback((index: number) => ui().removeReviewNote(workspaceId, index), [workspaceId]);

  const onKeyDown = (event: KeyboardEvent<HTMLDivElement>) => {
    if (event.key !== 'ArrowDown' && event.key !== 'ArrowUp') return;
    const target = event.target;
    if (!(target instanceof HTMLButtonElement) || !target.classList.contains('rv-gut')) return;
    const gutters = Array.from(event.currentTarget.querySelectorAll<HTMLButtonElement>('button.rv-gut'));
    const next = gutters[gutters.indexOf(target) + (event.key === 'ArrowDown' ? 1 : -1)];
    if (!next) return;
    event.preventDefault();
    next.focus();
  };

  const hidden = capped.total - capped.shown;
  return (
    <div className="rv-diff-scroll" onKeyDown={onKeyDown}>
      <div className="rv-diff-inner" data-wrap={wrap ? 'true' : undefined} style={{ '--rv-digits': digits } as CSSProperties}>
        {detached.length ? (
          <div className="rv-detached">
            <div className="rv-note-row rv-detached-title">Notes on lines that are not in this diff</div>
            {detached.map((item) => (
              <NoteCard key={item.index} item={item} where={describeAnchor(item.note)} onRemove={onRemove} />
            ))}
          </div>
        ) : null}
        {capped.hunks.map((hunk, index) => (
          <HunkBlock
            key={index}
            hunk={hunk}
            byAnchor={byAnchor}
            editKey={editKey}
            highlight={highlight}
            onStart={onStart}
            onAdd={onAdd}
            onCancel={onCancel}
            onRemove={onRemove}
          />
        ))}
        {hidden > 0 ? (
          <div className="rv-note-row rv-more">
            <span>
              Showing {capped.shown} of {capped.total} lines
            </span>
            <button type="button" className="btn sec sm" onClick={() => setLimit((n) => n + MORE_LINES)}>
              Show more
            </button>
          </div>
        ) : null}
      </div>
    </div>
  );
}

export interface DiffViewProps {
  workspaceId: Id;
  scope: DiffScope;
  /** The list entry of the file, shown while its diff is still on the way. */
  change: FileChange;
  state: FileDiffState;
  /** Pending notes on this file. */
  noteCount: number;
  /** Whether a file comes before and after this one in the list. */
  hasPrevious: boolean;
  hasNext: boolean;
  onStep(delta: number): void;
  onOpenFile(path: string): void;
}

/** Below this many characters of room the bar names only the new path of a rename. */
const RENAME_MIN_CHARS = 44;

/** The reader's own choice wins over the default for the rest of the visit, across files and tabs. */
let wrapChoice: boolean | null = null;

/** Unified diff of one file, with notes pinned to its lines. */
export function DiffView({ workspaceId, scope, change, state, noteCount, hasPrevious, hasNext, onStep, onOpenFile }: DiffViewProps) {
  const isMobile = useIsMobile();
  const [chosenWrap, setChosenWrap] = useState<boolean | null>(wrapChoice);
  // Phones have no room to scroll sideways comfortably, so lines wrap there by default.
  const wrap = chosenWrap ?? isMobile;
  const diff = state.diff;
  const stat = statParts(diff ?? change);
  const barRef = useRef<HTMLDivElement>(null);
  const columns = useColumns(barRef, PATH_CHAR_PX);
  const coarse = useMediaQuery('(pointer: coarse)');
  const oldPath = diff?.oldPath ?? change.oldPath;
  const status = diff?.status ?? change.status;
  const canOpen = status !== 'deleted';
  // What the bar holds besides the path, as laid out in review.css: the gaps, the buttons, the counts and the note pill.
  const buttons = canOpen ? 4 : 3;
  const items = 3 + buttons + (noteCount ? 1 : 0);
  const statChars = (stat.added?.length ?? 0) + (stat.removed?.length ?? 0) + 1;
  const reserved = (items - 1) * 8 + buttons * (coarse ? 36 : 24) + statChars * 6.6 + (noteCount ? 40 : 0) + 6;
  const budget = pathBudget(columns, reserved);
  // A rename names two paths. The old one is shown only where both fit a readable share; the tooltip always has it.
  const showOld = Boolean(oldPath) && budget >= RENAME_MIN_CHARS;
  const crowded = showOld && change.path.length + (oldPath?.length ?? 0) + 3 > budget;
  const parts = fitPath(change.path, crowded ? Math.floor(budget * 0.6) : budget);

  let body;
  if (diff === undefined) {
    body = state.error ? (
      <div className="rv-state" role="alert">
        <span className="rv-error-text">{state.error}</span>
        <button type="button" className="btn sec sm" onClick={state.retry}>
          Retry
        </button>
      </div>
    ) : (
      <div className="rv-state">
        <span className="spinner" aria-hidden="true" />
        Loading diff...
      </div>
    );
  } else if (diff === null) {
    body = <div className="rv-state">No changes to show for this file</div>;
  } else if (diff.binary) {
    body = <div className="rv-state">Binary file. No text diff.</div>;
  } else if (diff.tooLarge) {
    body = (
      <div className="rv-state">
        Diff too large to show
        {canOpen ? (
          <button type="button" className="btn sec sm" onClick={() => onOpenFile(change.path)}>
            Open file
          </button>
        ) : null}
      </div>
    );
  } else if (!diff.hunks.length) {
    body = <div className="rv-state">{status === 'renamed' ? 'Renamed without changes' : 'No text changes'}</div>;
  } else {
    // Keyed per file: the line cap and an open note editor belong to one file and must not carry over.
    body = (
      <DiffBody
        key={`${scope}\u0000${change.path}`}
        workspaceId={workspaceId}
        path={change.path}
        hunks={diff.hunks}
        wrap={wrap}
      />
    );
  }

  return (
    <div className="rv-diff">
      <div ref={barRef} className="rv-diff-bar">
        <span className="rv-diff-path" title={oldPath ? `${change.path} (renamed from ${oldPath})` : change.path}>
          {showOld ? (
            <>
              <span className="rv-dir rv-old-path">{oldPath}</span>
              <ArrowRight size={12} className="rv-rename-arrow" aria-label="renamed to" />
            </>
          ) : null}
          {parts.dir ? <span className="rv-dir">{parts.dir}</span> : null}
          <span className="rv-name">{parts.name}</span>
        </span>
        <span className="rv-stat" aria-label={STATUS_WORD[status]}>
          {stat.added ? <span className="rv-add">{stat.added}</span> : null}
          {stat.removed ? <span className="rv-del">{stat.removed}</span> : null}
        </span>
        {state.loading && diff !== undefined ? <span className="spinner rv-diff-spinner" aria-label="Refreshing" /> : null}
        <span className="rv-space" />
        {noteCount ? (
          <span className="tint-pill rv-note-count" title={`${noteCount} pending ${noteCount === 1 ? 'note' : 'notes'} on this file`}>
            <MessageSquareText size={11} aria-hidden="true" />
            {noteCount}
          </span>
        ) : null}
        <button
          type="button"
          className="icon-btn sm"
          aria-label="Previous file"
          title="Previous file"
          disabled={!hasPrevious}
          onClick={() => onStep(-1)}
        >
          <ChevronUp size={14} aria-hidden="true" />
        </button>
        <button
          type="button"
          className="icon-btn sm"
          aria-label="Next file"
          title="Next file"
          disabled={!hasNext}
          onClick={() => onStep(1)}
        >
          <ChevronDown size={14} aria-hidden="true" />
        </button>
        <button
          type="button"
          className={`icon-btn sm${wrap ? ' active' : ''}`}
          aria-label="Wrap long lines"
          aria-pressed={wrap}
          title={wrap ? 'Wrapping long lines' : 'Wrap long lines'}
          onClick={() => {
            wrapChoice = !wrap;
            setChosenWrap(!wrap);
          }}
        >
          <WrapText size={14} aria-hidden="true" />
        </button>
        {canOpen ? (
          <button type="button" className="icon-btn sm" aria-label="Open file" title="Open file" onClick={() => onOpenFile(change.path)}>
            <FileText size={14} aria-hidden="true" />
          </button>
        ) : null}
      </div>
      {state.error && diff !== undefined ? (
        <div className="rv-error-bar" role="alert">
          <span className="rv-error-text">{state.error}</span>
          <button type="button" className="btn ghost sm" onClick={state.retry}>
            Retry
          </button>
        </div>
      ) : null}
      {body}
    </div>
  );
}
