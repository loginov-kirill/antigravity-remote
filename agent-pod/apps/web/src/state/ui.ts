import { create } from 'zustand';
import { persist } from 'zustand/middleware';
import type { EngineFilter, Id, ReviewNote, SessionEngine, SessionPhase } from '@pod/protocol';

/** Tabs of the panel on the right of the chat. All are scoped to the session's workspace. */
export type RightTab = 'review' | 'files' | 'terminal' | 'preview' | 'setup';

/** What the main area shows. */
export type MainView = 'session' | 'automations' | 'analytics' | 'inbox';

/** A request to scroll a conversation to one of its items. `nonce` makes a repeat of the same target count. */
export interface JumpTarget {
  sessionId: Id;
  itemId: Id;
  nonce: number;
}

export type SettingsSection = 'general' | 'remote' | 'notifications' | 'about';

/** At most one dialog is open at a time. `DialogHost` renders it. */
export type DialogState =
  | null
  | { kind: 'new-session'; projectId?: Id; workspaceId?: Id; engine?: SessionEngine }
  | { kind: 'add-project' }
  | { kind: 'new-workspace'; projectId: Id }
  | { kind: 'import-sessions'; projectId: Id }
  | { kind: 'project-settings'; projectId: Id }
  | { kind: 'settings'; section?: SettingsSection }
  | { kind: 'pairing' }
  | { kind: 'palette' }
  | { kind: 'automation'; automationId?: Id; projectId?: Id }
  | { kind: 'checkpoints'; sessionId: Id }
  | { kind: 'compare'; projectId: Id };

export type MobileTab = 'active' | 'projects' | 'analytics';

/** A passage of an agent reply the user selected, with what they wrote about it. Goes out with the next message. */
export interface QuoteNote {
  id: string;
  /** Transcript item (or plan request) the passage was selected in. */
  itemId: Id;
  quote: string;
  /** Empty for a plain quote. */
  comment: string;
  createdAt: number;
}

export interface UiState {
  selectedSessionId: Id | null;
  view: MainView;
  /** Filter sessions by engine in the sidebar, fleet and phone lists. */
  engineFilter: EngineFilter;
  /** The one status the fleet overview shows, or null for all. Not kept across a reload. */
  fleetPhase: SessionPhase | null;
  /** Last engine explicitly picked in New Session. */
  preferredEngine: SessionEngine;

  sidebarCollapsed: boolean;
  sidebarWidth: number;
  /** Phone and narrow windows: the sidebar slides over the content. */
  sidebarDrawerOpen: boolean;

  rightOpen: boolean;
  rightTab: RightTab;
  rightWidth: number;

  dialog: DialogState;

  mobileTab: MobileTab;
  /** Phone navigation: the list, or one session full screen. */
  mobileScreen: 'list' | 'session';

  /** Unsent composer text, by session id. */
  drafts: Record<Id, string>;
  /** Review notes waiting to be sent to the agent, by workspace id. */
  reviewNotes: Record<Id, ReviewNote[]>;
  /** Comments on selected reply text waiting to be sent, by session id. */
  quoteNotes: Record<Id, QuoteNote[]>;
  /** File open in the Files tab, by workspace id. */
  openFile: Record<Id, string | null>;
  /** File the Review tab is focused on, by workspace id. */
  reviewFile: Record<Id, string | null>;
  /** Terminal shown in the Terminal tab, by workspace id. */
  activeTerminal: Record<Id, Id | null>;
  /** Address shown in the Preview tab, by workspace id. */
  previewUrl: Record<Id, string>;
  /** An item the open conversation should scroll to, set by search and the minimap. */
  jumpTo: JumpTarget | null;

  setSelectedSession(id: Id | null): void;
  setView(view: MainView): void;
  setEngineFilter(filter: EngineFilter): void;
  /** Filter by engine and bring the fleet overview up, whatever the main area was showing. */
  showFleet(filter: EngineFilter): void;
  /** Show only one status in the fleet. The status already shown brings all of them back. */
  toggleFleetPhase(phase: SessionPhase): void;
  setPreferredEngine(engine: SessionEngine): void;
  toggleSidebar(): void;
  setSidebarWidth(width: number): void;
  setSidebarDrawer(open: boolean): void;
  /** Open the right panel on a tab. Passing the tab that is already open closes the panel. */
  toggleRight(tab?: RightTab): void;
  openRight(tab: RightTab): void;
  closeRight(): void;
  setRightWidth(width: number): void;
  openDialog(dialog: Exclude<DialogState, null>): void;
  closeDialog(): void;
  setMobileTab(tab: MobileTab): void;
  setMobileScreen(screen: 'list' | 'session'): void;
  setDraft(sessionId: Id, text: string): void;
  addReviewNote(workspaceId: Id, note: ReviewNote): void;
  removeReviewNote(workspaceId: Id, index: number): void;
  clearReviewNotes(workspaceId: Id): void;
  addQuoteNote(sessionId: Id, note: QuoteNote): void;
  removeQuoteNote(sessionId: Id, noteId: string): void;
  clearQuoteNotes(sessionId: Id): void;
  setOpenFile(workspaceId: Id, path: string | null): void;
  setReviewFile(workspaceId: Id, path: string | null): void;
  setActiveTerminal(workspaceId: Id, terminalId: Id | null): void;
  setPreviewUrl(workspaceId: Id, url: string): void;
  requestJump(sessionId: Id, itemId: Id): void;
  clearJump(): void;
}

const clamp = (value: number, min: number, max: number) => Math.min(max, Math.max(min, value));

export const SIDEBAR_MIN = 220;
export const SIDEBAR_MAX = 420;
export const RIGHT_MIN = 320;
export const RIGHT_MAX = 1100;

export const useUi = create<UiState>()(
  persist(
    (set) => ({
      selectedSessionId: null,
      view: 'session',
      engineFilter: 'all',
      fleetPhase: null,
      preferredEngine: 'claude',
      sidebarCollapsed: false,
      sidebarWidth: 272,
      sidebarDrawerOpen: false,
      rightOpen: false,
      rightTab: 'review',
      rightWidth: 520,
      dialog: null,
      mobileTab: 'active',
      mobileScreen: 'list',
      drafts: {},
      reviewNotes: {},
      quoteNotes: {},
      openFile: {},
      reviewFile: {},
      activeTerminal: {},
      previewUrl: {},
      jumpTo: null,

      setSelectedSession: (id) => set({ selectedSessionId: id }),
      setView: (view) => set({ view }),
      setEngineFilter: (engineFilter) => set({ engineFilter }),
      showFleet: (engineFilter) => set({ engineFilter, view: 'session', selectedSessionId: null }),
      toggleFleetPhase: (phase) => set((s) => ({ fleetPhase: s.fleetPhase === phase ? null : phase })),
      setPreferredEngine: (preferredEngine) => set({ preferredEngine }),
      toggleSidebar: () => set((s) => ({ sidebarCollapsed: !s.sidebarCollapsed })),
      setSidebarWidth: (width) => set({ sidebarWidth: clamp(Math.round(width), SIDEBAR_MIN, SIDEBAR_MAX) }),
      setSidebarDrawer: (open) => set({ sidebarDrawerOpen: open }),
      toggleRight: (tab) =>
        set((s) => {
          if (!tab) return { rightOpen: !s.rightOpen };
          if (s.rightOpen && s.rightTab === tab) return { rightOpen: false };
          return { rightOpen: true, rightTab: tab };
        }),
      openRight: (tab) => set({ rightOpen: true, rightTab: tab }),
      closeRight: () => set({ rightOpen: false }),
      setRightWidth: (width) => set({ rightWidth: clamp(Math.round(width), RIGHT_MIN, RIGHT_MAX) }),
      openDialog: (dialog) => set({ dialog }),
      closeDialog: () => set({ dialog: null }),
      setMobileTab: (tab) => set({ mobileTab: tab }),
      setMobileScreen: (screen) => set({ mobileScreen: screen }),
      setDraft: (sessionId, text) =>
        set((s) => {
          if (!text) {
            if (!(sessionId in s.drafts)) return s;
            const drafts = { ...s.drafts };
            delete drafts[sessionId];
            return { drafts };
          }
          return { drafts: { ...s.drafts, [sessionId]: text } };
        }),
      addReviewNote: (workspaceId, note) =>
        set((s) => ({ reviewNotes: { ...s.reviewNotes, [workspaceId]: [...(s.reviewNotes[workspaceId] ?? []), note] } })),
      removeReviewNote: (workspaceId, index) =>
        set((s) => ({
          reviewNotes: {
            ...s.reviewNotes,
            [workspaceId]: (s.reviewNotes[workspaceId] ?? []).filter((_, i) => i !== index),
          },
        })),
      clearReviewNotes: (workspaceId) => set((s) => ({ reviewNotes: { ...s.reviewNotes, [workspaceId]: [] } })),
      addQuoteNote: (sessionId, note) =>
        set((s) => ({ quoteNotes: { ...s.quoteNotes, [sessionId]: [...(s.quoteNotes[sessionId] ?? []), note] } })),
      removeQuoteNote: (sessionId, noteId) =>
        set((s) => {
          const current = s.quoteNotes[sessionId];
          if (!current?.some((note) => note.id === noteId)) return s;
          const left = current.filter((note) => note.id !== noteId);
          const quoteNotes = { ...s.quoteNotes };
          if (left.length) quoteNotes[sessionId] = left;
          else delete quoteNotes[sessionId];
          return { quoteNotes };
        }),
      clearQuoteNotes: (sessionId) =>
        set((s) => {
          if (!(sessionId in s.quoteNotes)) return s;
          const quoteNotes = { ...s.quoteNotes };
          delete quoteNotes[sessionId];
          return { quoteNotes };
        }),
      setOpenFile: (workspaceId, path) => set((s) => ({ openFile: { ...s.openFile, [workspaceId]: path } })),
      setReviewFile: (workspaceId, path) => set((s) => ({ reviewFile: { ...s.reviewFile, [workspaceId]: path } })),
      setActiveTerminal: (workspaceId, terminalId) =>
        set((s) => ({ activeTerminal: { ...s.activeTerminal, [workspaceId]: terminalId } })),
      setPreviewUrl: (workspaceId, url) => set((s) => ({ previewUrl: { ...s.previewUrl, [workspaceId]: url } })),
      requestJump: (sessionId, itemId) => set((s) => ({ jumpTo: { sessionId, itemId, nonce: (s.jumpTo?.nonce ?? 0) + 1 } })),
      clearJump: () => set((s) => (s.jumpTo ? { jumpTo: null } : s)),
    }),
    {
      name: 'pod.ui',
      version: 1,
      // Only layout and drafts survive a reload. Dialogs and transient screens do not.
      partialize: (s) => ({
        selectedSessionId: s.selectedSessionId,
        view: s.view,
        engineFilter: s.engineFilter,
        preferredEngine: s.preferredEngine,
        sidebarCollapsed: s.sidebarCollapsed,
        sidebarWidth: s.sidebarWidth,
        rightOpen: s.rightOpen,
        rightTab: s.rightTab,
        rightWidth: s.rightWidth,
        mobileTab: s.mobileTab,
        drafts: s.drafts,
        reviewNotes: s.reviewNotes,
        quoteNotes: s.quoteNotes,
        previewUrl: s.previewUrl,
      }),
    },
  ),
);

/** Non-reactive read, for event handlers. */
export const ui = () => useUi.getState();
