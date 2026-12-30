import {
  memo,
  useCallback,
  useEffect,
  useMemo,
  useRef,
  useState,
  type CSSProperties,
  type Dispatch,
  type KeyboardEvent,
  type SetStateAction,
} from 'react';
import { ArrowLeft, AtSign, Copy, FileWarning, Pencil, Save } from 'lucide-react';
import type { FileContent, Id } from '@pod/protocol';
import { PodApiError, api, describeError } from '../../lib/api.ts';
import { formatBytes } from '../../lib/format.ts';
import { hotkeyLabel, useAsync, useGitRevision } from '../../lib/hooks.ts';
import { data } from '../../state/store.ts';
import { ui } from '../../state/ui.ts';
import { copyText } from '../workbench/dom.ts';
import { isDirty, markSaved, type EditBuffer } from './editBuffers.ts';
import { highlightToHtml } from './highlight.ts';
import { languageForPath, shouldHighlight } from './languages.ts';
import { appendMention, countLines, gutterText, longestLine } from './text.ts';
import { splitPath } from './tree.ts';

export interface FileViewerProps {
  workspaceId: Id;
  path: string;
  /** The edit buffer of this file, or null in read mode. Owned by the panel so it outlives the viewer. */
  edit: EditBuffer | null;
  setEdit: Dispatch<SetStateAction<EditBuffer | null>>;
  /** Another file (or the tree) was requested while this one has unsaved edits. */
  leaving: boolean;
  /** Cancel that request and stay on this file. */
  onStay(): void;
  /** Present in the one-column layout, where the viewer covers the tree. */
  onBack?: () => void;
}

const WAITING_TINT = { '--tint': 'var(--pod-waiting)' } as CSSProperties;

/** Only whole utf8 text can be written back without losing data. */
function editableText(file: FileContent | undefined): string | null {
  if (!file || file.truncated || file.encoding !== 'utf8') return null;
  return file.content;
}

function isImage(file: FileContent): boolean {
  return file.encoding === 'base64' && file.content !== null && file.mediaType.startsWith('image/');
}

interface CodeViewProps {
  path: string;
  text: string;
  size: number;
}

/** Read-only text with line numbers. One gutter block and one code block, not an element per line. */
const CodeView = memo(function CodeView({ path, text, size }: CodeViewProps) {
  const language = shouldHighlight(path, size) ? languageForPath(path) : null;
  const [highlighted, setHighlighted] = useState<{ text: string; html: string } | null>(null);
  useEffect(() => {
    if (!language) {
      setHighlighted(null);
      return;
    }
    let cancelled = false;
    void highlightToHtml(text, language).then((html) => {
      if (!cancelled) setHighlighted(html === null ? null : { text, html });
    });
    return () => {
      cancelled = true;
    };
  }, [text, language]);
  const gutter = useMemo(() => gutterText(countLines(text)), [text]);
  // Markup of an older version of the file must never be shown under new line numbers.
  const html = highlighted && highlighted.text === text ? highlighted.html : null;
  return (
    <div className="files-scroll" tabIndex={0} role="region" aria-label={`Contents of ${path}`}>
      <div className="files-code">
        <pre className="files-gutter" aria-hidden="true">
          {gutter}
        </pre>
        {html !== null ? (
          <pre className="files-source">
            <code dangerouslySetInnerHTML={{ __html: html }} />
          </pre>
        ) : (
          <pre className="files-source">
            <code>{text}</code>
          </pre>
        )}
      </div>
    </div>
  );
});

function insertAtCaret(field: HTMLTextAreaElement, text: string, onChange: (value: string) => void): void {
  // execCommand keeps the change on the browser's undo stack, which setRangeText does not.
  let inserted = false;
  try {
    inserted = document.execCommand('insertText', false, text);
  } catch {
    inserted = false;
  }
  if (inserted) return;
  field.setRangeText(text, field.selectionStart, field.selectionEnd, 'end');
  onChange(field.value);
}

interface CodeEditorProps {
  path: string;
  value: string;
  /** Put the caret in the editor on mount. Off when a buffer is merely restored. */
  focusOnMount: boolean;
  onChange(value: string): void;
  onSave(): void;
}

/** A plain textarea that lines up with the read view: same font, line height and gutter. */
const CodeEditor = memo(function CodeEditor({ path, value, focusOnMount, onChange, onSave }: CodeEditorProps) {
  const fieldRef = useRef<HTMLTextAreaElement>(null);
  const focusOnce = useRef(focusOnMount);
  useEffect(() => {
    if (!focusOnce.current) return;
    focusOnce.current = false;
    const field = fieldRef.current;
    if (!field) return;
    field.focus({ preventScroll: true });
    field.setSelectionRange(0, 0);
  }, []);
  const lines = useMemo(() => countLines(value), [value]);
  const columns = useMemo(() => longestLine(value), [value]);
  const gutter = useMemo(() => gutterText(lines), [lines]);
  const onKeyDown = (event: KeyboardEvent<HTMLTextAreaElement>) => {
    if ((event.metaKey || event.ctrlKey) && !event.altKey && event.key.toLowerCase() === 's') {
      event.preventDefault();
      onSave();
      return;
    }
    // Shift + Tab keeps its meaning, so the keyboard can still leave the editor.
    if (event.key === 'Tab' && !event.shiftKey && !event.metaKey && !event.ctrlKey && !event.altKey) {
      event.preventDefault();
      insertAtCaret(event.currentTarget, '  ', onChange);
    }
  };
  // The textarea grows with its text and the surrounding box scrolls, so the gutter never drifts.
  const size = { '--files-lines': lines, '--files-cols': columns } as CSSProperties;
  return (
    <div className="files-scroll">
      <div className="files-code">
        <pre className="files-gutter" aria-hidden="true">
          {gutter}
        </pre>
        <textarea
          ref={fieldRef}
          className="files-editor"
          style={size}
          value={value}
          wrap="off"
          spellCheck={false}
          autoCapitalize="off"
          autoCorrect="off"
          autoComplete="off"
          aria-label={`Edit ${path}`}
          onChange={(event) => onChange(event.target.value)}
          onKeyDown={onKeyDown}
        />
      </div>
    </div>
  );
});

/** One open file: header with actions, then text, an image, an editor or a notice. */
export function FileViewer({ workspaceId, path, edit, setEdit, leaving, onStay, onBack }: FileViewerProps) {
  const file = useAsync(() => api.files.read(workspaceId, path), [workspaceId, path]);
  const { reload } = file;
  const revision = useGitRevision(workspaceId);
  const [saving, setSaving] = useState(false);
  const [conflict, setConflict] = useState(false);
  const [confirmExit, setConfirmExit] = useState(false);
  const dirty = isDirty(edit);
  const editRef = useRef(edit);
  editRef.current = edit;
  const savingRef = useRef(false);
  /** Set by the Edit button, so only a deliberate start of editing grabs the focus. */
  const focusEditor = useRef(false);

  useEffect(() => {
    if (!dirty) setConfirmExit(false);
  }, [dirty]);

  // The agent or git changed files: pick the new content up, unless that
  // would throw away what the user typed. A later save then reports the conflict.
  const seenRevision = useRef(revision);
  useEffect(() => {
    if (revision === seenRevision.current) return;
    seenRevision.current = revision;
    if (!isDirty(editRef.current)) reload();
  }, [revision, reload]);

  // Fresh content from disk replaces an untouched buffer. Keyed on the loaded
  // file only: after a save the buffer is briefly ahead of the last read.
  const loaded = file.data;
  useEffect(() => {
    const buffer = editRef.current;
    if (!loaded || !buffer || isDirty(buffer)) return;
    const text = editableText(loaded);
    if (text === null) {
      setEdit(null);
      return;
    }
    if (text !== buffer.original || loaded.mtime !== buffer.mtime) {
      setEdit({ path, content: text, original: text, mtime: loaded.mtime });
    }
  }, [loaded, path, setEdit]);

  const save = useCallback(
    async (overwrite: boolean) => {
      const buffer = editRef.current;
      if (!buffer || savingRef.current) return;
      savingRef.current = true;
      setSaving(true);
      try {
        const saved = await api.files.write(workspaceId, {
          path,
          content: buffer.content,
          expectedMtime: overwrite ? undefined : buffer.mtime,
        });
        markSaved(workspaceId, path, buffer.content, saved.mtime);
        setEdit((current) =>
          current && current.path === path ? { ...current, original: buffer.content, mtime: saved.mtime } : current,
        );
        setConflict(false);
        data().toast('success', 'Saved');
        reload();
      } catch (err) {
        if (err instanceof PodApiError && err.code === 'file_changed') setConflict(true);
        else data().toast('error', `Could not save: ${describeError(err)}`);
      } finally {
        savingRef.current = false;
        setSaving(false);
      }
    },
    [workspaceId, path, setEdit, reload],
  );

  const saveNow = useCallback(() => void save(false), [save]);
  const onChange = useCallback(
    (content: string) => setEdit((current) => (current && current.path === path ? { ...current, content } : current)),
    [path, setEdit],
  );

  const startEdit = () => {
    const text = editableText(loaded);
    if (text === null || !loaded) return;
    focusEditor.current = true;
    setEdit({ path, content: text, original: text, mtime: loaded.mtime });
  };

  const stopEdit = () => {
    if (dirty) setConfirmExit(true);
    else setEdit(null);
  };

  const discard = () => {
    setConfirmExit(false);
    setConflict(false);
    setEdit(null);
  };

  const keepEditing = () => {
    setConfirmExit(false);
    if (leaving) onStay();
  };

  const reloadFromDisk = () => {
    setConflict(false);
    // Marking the buffer clean lets the reloaded content replace it.
    setEdit((current) => (current ? { ...current, content: current.original } : current));
    reload();
  };

  const mention = () => {
    const sessionId = ui().selectedSessionId;
    if (!sessionId || !data().sessions[sessionId]) {
      data().toast('info', 'Open a session to mention a file');
      return;
    }
    ui().setDraft(sessionId, appendMention(ui().drafts[sessionId] ?? '', path));
    data().toast('success', 'Added to the message');
  };

  const { dir, name } = splitPath(path);
  const canEdit = editableText(loaded) !== null;
  const guarding = edit !== null && dirty && (leaving || confirmExit);

  let body;
  if (edit) {
    body = (
      <CodeEditor
        path={path}
        value={edit.content}
        focusOnMount={focusEditor.current}
        onChange={onChange}
        onSave={saveNow}
      />
    );
  } else if (!loaded) {
    body = file.error ? (
      <div className="empty-state files-state">
        <FileWarning aria-hidden="true" />
        <div>Could not open the file</div>
        <div className="files-muted">{file.error}</div>
        <button type="button" className="btn sm sec" onClick={reload}>
          Retry
        </button>
      </div>
    ) : (
      <div className="empty-state files-state" role="status">
        <span className="spinner" />
        Loading
      </div>
    );
  } else if (isImage(loaded)) {
    body = (
      <div className="files-media">
        <img src={`data:${loaded.mediaType};base64,${loaded.content ?? ''}`} alt={name} />
      </div>
    );
  } else if (loaded.content === null || loaded.encoding !== 'utf8') {
    body = (
      <div className="empty-state files-state">
        <FileWarning aria-hidden="true" />
        <div>{loaded.truncated ? 'Too large to show' : 'Binary file, not shown'}</div>
        <div className="files-muted mono">
          {formatBytes(loaded.size)} {'\u00b7'} {loaded.mediaType}
        </div>
      </div>
    );
  } else {
    body = <CodeView path={path} text={loaded.content} size={loaded.size} />;
  }

  return (
    <div className="files-viewer">
      <div className="files-head">
        {onBack ? (
          <button type="button" className="icon-btn sm" aria-label="Back to the file list" onClick={onBack}>
            <ArrowLeft size={15} />
          </button>
        ) : null}
        <div className="files-path mono" title={path}>
          {dir ? <span className="files-path-dir">{dir}</span> : null}
          <span className="files-path-name">{name}</span>
        </div>
        {dirty ? (
          <span className="tint-pill" style={WAITING_TINT}>
            Unsaved
          </span>
        ) : loaded ? (
          <span className="files-size mono">{formatBytes(loaded.size)}</span>
        ) : null}
        <div className="files-actions">
          {edit ? (
            <>
              <button
                type="button"
                className="btn sm"
                disabled={!dirty || saving}
                title={`Save (${hotkeyLabel('mod+s')})`}
                onClick={saveNow}
              >
                {saving ? <span className="spinner" /> : <Save size={13} aria-hidden="true" />}
                Save
              </button>
              <button type="button" className="btn sm ghost" onClick={stopEdit}>
                {dirty ? 'Cancel' : 'Done'}
              </button>
            </>
          ) : (
            <>
              <button
                type="button"
                className="btn sm ghost files-action"
                title="Mention in chat"
                aria-label="Mention in chat"
                onClick={mention}
              >
                <AtSign size={13} aria-hidden="true" />
                <span className="files-action-label">Mention in chat</span>
              </button>
              <button
                type="button"
                className="btn sm ghost files-action"
                title="Copy path"
                aria-label="Copy path"
                onClick={() => void copyText(path, 'Path copied')}
              >
                <Copy size={13} aria-hidden="true" />
                <span className="files-action-label">Copy path</span>
              </button>
              <button
                type="button"
                className="btn sm ghost files-action"
                title={canEdit ? 'Edit' : 'Only complete text files can be edited'}
                aria-label="Edit"
                disabled={!canEdit}
                onClick={startEdit}
              >
                <Pencil size={13} aria-hidden="true" />
                <span className="files-action-label">Edit</span>
              </button>
            </>
          )}
        </div>
      </div>

      {conflict ? (
        <div className="files-banner files-banner-warn" role="alert">
          <span>The file changed on disk after you opened it.</span>
          <span className="files-banner-actions">
            <button type="button" className="btn sm sec" onClick={reloadFromDisk}>
              Reload
            </button>
            <button type="button" className="btn sm warn" disabled={saving} onClick={() => void save(true)}>
              Overwrite
            </button>
          </span>
        </div>
      ) : null}
      {guarding ? (
        <div className="files-banner files-banner-warn" role="alert">
          <span>Unsaved changes in {name}.</span>
          <span className="files-banner-actions">
            <button type="button" className="btn sm ghost" onClick={keepEditing}>
              Keep editing
            </button>
            <button type="button" className="btn sm danger" onClick={discard}>
              Discard
            </button>
          </span>
        </div>
      ) : null}
      {!edit && loaded?.truncated && loaded.content !== null ? (
        <div className="files-banner" role="note">
          Showing the first part of a large file ({formatBytes(loaded.size)}). Editing is off.
        </div>
      ) : null}
      {!edit && loaded && file.error ? (
        <div className="files-banner files-banner-warn" role="alert">
          <span>Could not refresh: {file.error}</span>
        </div>
      ) : null}

      <div className="files-content">{body}</div>
    </div>
  );
}
