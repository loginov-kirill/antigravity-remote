import { create } from 'zustand';
import type { Id } from '@pod/protocol';
import { toggleSelected, type SelectedItem } from './selection.ts';

interface ListSelectionState {
  /** Ticked list items in pick order, by session id. */
  bySession: Record<Id, SelectedItem[]>;
  toggle(sessionId: Id, item: SelectedItem): void;
  /** Keep the stored text in step with an item that is still streaming. */
  syncText(sessionId: Id, key: string, text: string): void;
  clear(sessionId: Id): void;
}

export const EMPTY_SELECTION: readonly SelectedItem[] = [];

/** Selection lives outside the transcript so it survives streaming re-renders and session switches. */
export const useListSelection = create<ListSelectionState>((set) => ({
  bySession: {},
  toggle: (sessionId, item) =>
    set((s) => ({ bySession: { ...s.bySession, [sessionId]: toggleSelected(s.bySession[sessionId] ?? [], item) } })),
  syncText: (sessionId, key, text) =>
    set((s) => {
      const items = s.bySession[sessionId];
      const at = items?.findIndex((item) => item.key === key) ?? -1;
      if (!items || at === -1 || items[at]!.text === text) return s;
      const next = items.slice();
      next[at] = { key, text };
      return { bySession: { ...s.bySession, [sessionId]: next } };
    }),
  clear: (sessionId) =>
    set((s) => {
      if (!s.bySession[sessionId]?.length) return s;
      const bySession = { ...s.bySession };
      delete bySession[sessionId];
      return { bySession };
    }),
}));
