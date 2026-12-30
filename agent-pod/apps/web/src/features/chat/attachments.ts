import { useEffect, useState } from 'react';
import { create } from 'zustand';
import type { Attachment, Id } from '@pod/protocol';
import { api } from '../../lib/api.ts';
import { data } from '../../state/store.ts';
import { newId } from './ids.ts';

export const MAX_ATTACHMENT_BYTES = 10 * 1024 * 1024;

export const EMPTY_ATTACHMENTS: readonly Attachment[] = [];

/** Files picked in the new session dialog, which has no session to key them by yet. */
export const NEW_SESSION_DRAFT: Id = 'new-session';

interface PendingAttachmentsState {
  /** Files picked for the next message, by session id. Kept in memory only. */
  bySession: Record<Id, Attachment[]>;
  add(sessionId: Id, attachments: Attachment[]): void;
  remove(sessionId: Id, attachmentId: Id): void;
  clear(sessionId: Id): void;
}

/** Outside the composer component so picked files survive switching sessions. */
export const usePendingAttachments = create<PendingAttachmentsState>((set) => ({
  bySession: {},
  add: (sessionId, attachments) =>
    set((s) => ({ bySession: { ...s.bySession, [sessionId]: [...(s.bySession[sessionId] ?? []), ...attachments] } })),
  remove: (sessionId, attachmentId) =>
    set((s) => ({
      bySession: {
        ...s.bySession,
        [sessionId]: (s.bySession[sessionId] ?? []).filter((attachment) => attachment.id !== attachmentId),
      },
    })),
  clear: (sessionId) =>
    set((s) => {
      if (!s.bySession[sessionId]?.length) return s;
      const bySession = { ...s.bySession };
      delete bySession[sessionId];
      return { bySession };
    }),
}));

/** Split a data URL into its media type and base64 payload. */
export function parseDataUrl(url: string): { mediaType: string; data: string } | null {
  const match = /^data:([^;,]*)(?:;[^,]*)?,(.*)$/s.exec(url);
  if (!match) return null;
  return { mediaType: match[1] ?? '', data: match[2] ?? '' };
}

export function attachmentKind(mediaType: string): Attachment['kind'] {
  return mediaType.startsWith('image/') ? 'image' : 'file';
}

function readFile(file: File): Promise<Attachment> {
  return new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onerror = () => reject(reader.error ?? new Error('Could not read the file'));
    reader.onload = () => {
      const parsed = typeof reader.result === 'string' ? parseDataUrl(reader.result) : null;
      if (!parsed) {
        reject(new Error('Could not read the file'));
        return;
      }
      const mediaType = file.type || parsed.mediaType || 'application/octet-stream';
      resolve({
        id: newId('att'),
        kind: attachmentKind(mediaType),
        name: file.name || (mediaType.startsWith('image/') ? 'pasted-image' : 'file'),
        mediaType,
        size: file.size,
        data: parsed.data,
      });
    };
    reader.readAsDataURL(file);
  });
}

/** Read files into attachments for the next message. Anything over the limit is refused with a toast. */
export async function attachFiles(sessionId: Id, files: readonly File[]): Promise<void> {
  const accepted: Attachment[] = [];
  for (const file of files) {
    if (file.size > MAX_ATTACHMENT_BYTES) {
      data().toast('error', `${file.name || 'File'} is over 10 MB and was not attached`);
      continue;
    }
    try {
      accepted.push(await readFile(file));
    } catch {
      data().toast('error', `Could not read ${file.name || 'the file'}`);
    }
  }
  if (accepted.length) usePendingAttachments.getState().add(sessionId, accepted);
}

// ---------------------------------------------------------------------------
// Pictures in the transcript
// ---------------------------------------------------------------------------

/** Data URLs already fetched, so scrolling back through a conversation costs nothing. */
const pictures = new Map<string, string>();
const loading = new Map<string, Promise<string | null>>();

function fetchPicture(sessionId: Id, attachmentId: Id): Promise<string | null> {
  const key = `${sessionId}:${attachmentId}`;
  const running = loading.get(key);
  if (running) return running;
  const load = api.sessions
    .attachment(sessionId, attachmentId)
    .then((content) => {
      const url = `data:${content.mediaType};base64,${content.data}`;
      pictures.set(key, url);
      return url;
    })
    .catch(() => null)
    .finally(() => loading.delete(key));
  loading.set(key, load);
  return load;
}

export interface AttachmentPicture {
  /** A data URL once the bytes are here. */
  src: string | null;
  /** The bytes are gone or could not be read: show the file chip instead. */
  failed: boolean;
}

/**
 * The picture of an image attachment. Fresh uploads still carry their bytes;
 * a replayed transcript carries metadata only, so those are fetched once and
 * then kept for the rest of the visit.
 */
export function useAttachmentPicture(sessionId: Id, attachment: Attachment): AttachmentPicture {
  const inline = attachment.data ? `data:${attachment.mediaType};base64,${attachment.data}` : null;
  const key = `${sessionId}:${attachment.id}`;
  const [fetched, setFetched] = useState<AttachmentPicture>(() => ({
    src: pictures.get(key) ?? null,
    failed: false,
  }));

  useEffect(() => {
    if (inline || attachment.kind !== 'image') return;
    const cached = pictures.get(key);
    if (cached) {
      setFetched({ src: cached, failed: false });
      return;
    }
    let alive = true;
    void fetchPicture(sessionId, attachment.id).then((src) => {
      if (alive) setFetched({ src, failed: src === null });
    });
    return () => {
      alive = false;
    };
  }, [key, inline, attachment.kind, attachment.id, sessionId]);

  if (inline) return { src: inline, failed: false };
  return fetched;
}

/** True when a drag or paste carries files rather than text. */
export function carriesFiles(transfer: DataTransfer | null): boolean {
  return Boolean(transfer && Array.from(transfer.types).includes('Files'));
}
