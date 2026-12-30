import { useCallback, useEffect, useRef, useState } from 'react';
import clsx from 'clsx';
import { FileText } from 'lucide-react';
import type { Id } from '@pod/protocol';
import { ui, useUi } from '../../state/ui.ts';
import { useNarrow } from '../workbench/dom.ts';
import { getBuffer, isDirty, putBuffer, type EditBuffer } from './editBuffers.ts';
import { FileTree } from './FileTree.tsx';
import { FileViewer } from './FileViewer.tsx';
import './files.css';

/** Narrower than this, the tree and the viewer take turns instead of sharing the panel. */
const ONE_COLUMN_BELOW = 560;

function FilesPanelInner({ workspaceId }: { workspaceId: Id }) {
  const rootRef = useRef<HTMLDivElement>(null);
  const narrow = useNarrow(rootRef, ONE_COLUMN_BELOW);
  const requested = useUi((s) => s.openFile[workspaceId] ?? null);

  const [edit, setEdit] = useState<EditBuffer | null>(() => getBuffer(workspaceId));
  const dirty = isDirty(edit);
  // The file on screen. It trails the requested one while unsaved edits wait for a decision.
  const [shown, setShown] = useState<string | null>(() => {
    const buffer = getBuffer(workspaceId);
    return buffer && isDirty(buffer) ? buffer.path : requested;
  });

  useEffect(() => {
    putBuffer(workspaceId, edit);
  }, [workspaceId, edit]);

  useEffect(() => {
    if (dirty) return;
    // Nothing to lose: follow the request and leave edit mode of the old file.
    if (edit && edit.path !== requested) setEdit(null);
    if (requested !== shown) setShown(requested);
  }, [requested, shown, dirty, edit]);

  const open = useCallback((path: string) => ui().setOpenFile(workspaceId, path), [workspaceId]);
  const back = useCallback(() => ui().setOpenFile(workspaceId, null), [workspaceId]);
  const stay = useCallback(() => ui().setOpenFile(workspaceId, shown), [workspaceId, shown]);

  const showTree = !narrow || shown === null;
  const showViewer = !narrow || shown !== null;

  return (
    <div ref={rootRef} className={clsx('files-root', narrow && 'files-narrow', edit && 'files-editing')}>
      {showTree ? <FileTree workspaceId={workspaceId} selectedPath={shown} onOpen={open} /> : null}
      {showViewer ? (
        shown !== null ? (
          <FileViewer
            key={shown}
            workspaceId={workspaceId}
            path={shown}
            edit={edit && edit.path === shown ? edit : null}
            setEdit={setEdit}
            leaving={requested !== shown}
            onStay={stay}
            onBack={narrow ? back : undefined}
          />
        ) : (
          <div className="empty-state files-viewer files-state">
            <FileText aria-hidden="true" />
            <div>Pick a file to view it</div>
          </div>
        )
      ) : null}
    </div>
  );
}

/**
 * Browse and edit the files of one workspace. Fills its parent and lays
 * itself out by its own width: two columns when there is room, otherwise the
 * tree and the viewer as two screens with a back button.
 */
export function FilesPanel(props: { workspaceId: Id }) {
  // Tree, open file and edit buffer belong to one workspace. A different one starts clean.
  return <FilesPanelInner key={props.workspaceId} workspaceId={props.workspaceId} />;
}
