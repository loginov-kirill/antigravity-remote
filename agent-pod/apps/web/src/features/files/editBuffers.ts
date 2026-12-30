import type { Id } from '@pod/protocol';

/** The text being edited, and what it was when editing started. */
export interface EditBuffer {
  path: string;
  content: string;
  /** Content as last loaded or saved. The buffer is dirty when `content` differs. */
  original: string;
  /** Modification time the server reported for `original`. Sent back to detect conflicts. */
  mtime: number;
}

/**
 * One buffer per workspace, kept outside React. The Files panel is unmounted
 * whenever another tab or session is shown, and typed text must survive that.
 */
const buffers = new Map<Id, EditBuffer>();
let unloadGuardInstalled = false;

export function isDirty(buffer: EditBuffer | null | undefined): boolean {
  return Boolean(buffer) && buffer!.content !== buffer!.original;
}

export function getBuffer(workspaceId: Id): EditBuffer | null {
  return buffers.get(workspaceId) ?? null;
}

function installUnloadGuard(): void {
  if (unloadGuardInstalled || typeof window === 'undefined') return;
  unloadGuardInstalled = true;
  window.addEventListener('beforeunload', (event) => {
    for (const buffer of buffers.values()) {
      if (isDirty(buffer)) {
        // The browser shows its own "leave site?" prompt. The text cannot be customized.
        event.preventDefault();
        event.returnValue = '';
        return;
      }
    }
  });
}

export function putBuffer(workspaceId: Id, buffer: EditBuffer | null): void {
  if (buffer) {
    buffers.set(workspaceId, buffer);
    installUnloadGuard();
  } else {
    buffers.delete(workspaceId);
  }
}

/**
 * Record a finished save even if the panel was closed while the request was
 * in flight. Text typed after the save started stays as an unsaved change.
 */
export function markSaved(workspaceId: Id, path: string, savedContent: string, mtime: number): void {
  const buffer = buffers.get(workspaceId);
  if (!buffer || buffer.path !== path) return;
  buffers.set(workspaceId, { ...buffer, original: savedContent, mtime });
}
