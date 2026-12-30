import { memo, useCallback, useEffect, useMemo, useRef, useState, type KeyboardEvent, type ReactNode } from 'react';
import { createPortal } from 'react-dom';
import {
  AppWindow,
  ArrowDown,
  ArrowUp,
  BarChart3,
  Blocks,
  CalendarClock,
  CheckCheck,
  Columns3,
  FileText,
  FolderPlus,
  FolderTree,
  GitBranchPlus,
  GitCompare,
  Inbox,
  MessageSquareText,
  PanelLeft,
  Search,
  Settings,
  Smartphone,
  SquarePen,
  SquareTerminal,
  SunMoon,
  User,
  type LucideIcon,
} from 'lucide-react';
import { relativeTime, type FileEntry, type Id, type SearchHit } from '@pod/protocol';
import { PhaseIndicator } from '../../components/PhaseIndicator.tsx';
import { markAllRead, selectSession } from '../../lib/actions.ts';
import { api } from '../../lib/api.ts';
import { hotkeyLabel, useIsMobile, useMediaQuery, useNow } from '../../lib/hooks.ts';
import { DARK_SCHEME_QUERY, oppositeTheme, resolveTheme } from '../../lib/theme.ts';
import { data, useData } from '../../state/store.ts';
import { ui, useUi, type RightTab } from '../../state/ui.ts';
import {
  availableActions,
  buildPaletteGroups,
  conversationSearchText,
  fileSearchText,
  flattenGroups,
  moveIndex,
  parseQuery,
  type PaletteActionId,
  type PaletteItem,
} from './logic/palette.ts';
import { saveSettings } from './settings/save.ts';
import './palette.css';

const ACTION_ICONS: Record<PaletteActionId, LucideIcon> = {
  'new-session': SquarePen,
  'add-project': FolderPlus,
  'new-worktree': GitBranchPlus,
  'compare-runs': Columns3,
  settings: Settings,
  pair: Smartphone,
  'toggle-theme': SunMoon,
  'toggle-sidebar': PanelLeft,
  'open-review': GitCompare,
  'open-files': FolderTree,
  'open-terminal': SquareTerminal,
  'open-preview': AppWindow,
  'open-setup': Blocks,
  automations: CalendarClock,
  analytics: BarChart3,
  inbox: Inbox,
  'mark-all-read': CheckCheck,
};

/** Shortcuts the app registers globally, shown as a hint on the matching action. */
const ACTION_HOTKEYS: Partial<Record<PaletteActionId, string>> = {
  'new-session': 'mod+N',
  settings: 'mod+,',
  'toggle-sidebar': 'mod+B',
  inbox: 'mod+I',
};

/** The matched word of a search hit, marked inside its snippet. */
function Snippet({ hit }: { hit: SearchHit }) {
  if (hit.matchAt < 0) return <>{hit.snippet}</>;
  const before = hit.snippet.slice(0, hit.matchAt);
  const match = hit.snippet.slice(hit.matchAt, hit.matchAt + hit.matchLength);
  const after = hit.snippet.slice(hit.matchAt + hit.matchLength);
  return (
    <>
      {before}
      <mark className="dlg-pal-match">{match}</mark>
      {after}
    </>
  );
}

const RIGHT_TABS: Partial<Record<PaletteActionId, RightTab>> = {
  'open-review': 'review',
  'open-files': 'files',
  'open-terminal': 'terminal',
  'open-preview': 'preview',
  'open-setup': 'setup',
};

function runAction(id: PaletteActionId, worktreeProjectId: Id | null): void {
  const u = ui();
  const tab = RIGHT_TABS[id];
  if (tab) {
    u.closeDialog();
    u.setView('session');
    u.openRight(tab);
    return;
  }
  switch (id) {
    case 'new-session':
      u.openDialog({ kind: 'new-session' });
      return;
    case 'add-project':
      u.openDialog({ kind: 'add-project' });
      return;
    case 'new-worktree':
      if (worktreeProjectId) u.openDialog({ kind: 'new-workspace', projectId: worktreeProjectId });
      else u.closeDialog();
      return;
    case 'compare-runs':
      if (worktreeProjectId) u.openDialog({ kind: 'compare', projectId: worktreeProjectId });
      else u.closeDialog();
      return;
    case 'settings':
      u.openDialog({ kind: 'settings' });
      return;
    case 'pair':
      u.openDialog({ kind: 'pairing' });
      return;
    case 'toggle-theme': {
      u.closeDialog();
      const shown = resolveTheme(data().settings.theme, window.matchMedia(DARK_SCHEME_QUERY).matches);
      void saveSettings({ theme: oppositeTheme(shown) });
      return;
    }
    case 'inbox':
      u.closeDialog();
      u.setView('inbox');
      u.setMobileTab('active');
      u.setMobileScreen('list');
      return;
    case 'toggle-sidebar':
      u.closeDialog();
      u.toggleSidebar();
      return;
    case 'automations':
      u.closeDialog();
      u.setView('automations');
      return;
    case 'analytics':
      u.closeDialog();
      u.setView('analytics');
      u.setMobileTab('analytics');
      u.setMobileScreen('list');
      return;
    case 'mark-all-read':
      u.closeDialog();
      void markAllRead();
      return;
  }
}

function choose(item: PaletteItem, worktreeProjectId: Id | null): void {
  const u = ui();
  if (item.kind === 'session') {
    u.closeDialog();
    selectSession(item.session.id);
  } else if (item.kind === 'file') {
    u.closeDialog();
    u.setOpenFile(item.workspaceId, item.path);
    u.setView('session');
    u.openRight('files');
  } else if (item.kind === 'hit') {
    u.closeDialog();
    selectSession(item.hit.sessionId);
    u.requestJump(item.hit.sessionId, item.hit.itemId);
  } else {
    runAction(item.action.id, worktreeProjectId);
  }
}

interface RowProps {
  item: PaletteItem;
  index: number;
  active: boolean;
  now: number;
  onChoose(item: PaletteItem): void;
  onHover(key: string): void;
}

const Row = memo(function Row({ item, index, active, now, onChoose, onHover }: RowProps) {
  let mark: ReactNode;
  let title: ReactNode;
  let detail: ReactNode = null;
  let side: ReactNode = null;
  let label: string | undefined;
  let strong = false;

  if (item.kind === 'session') {
    const { session } = item;
    mark = <PhaseIndicator phase={session.phase} />;
    title = session.title || 'Untitled session';
    label = session.label ?? undefined;
    strong = session.phase === 'completed';
    detail = [item.projectName, session.archived ? 'Archived' : null].filter(Boolean).join(' · ');
    side =
      session.phase === 'waiting' ? (
        <span className="tint-pill dlg-pal-waiting">Waiting</span>
      ) : (
        <span className="dlg-pal-time mono">{relativeTime(session.updatedAt, now)}</span>
      );
  } else if (item.kind === 'action') {
    const Icon = ACTION_ICONS[item.action.id];
    const hotkey = ACTION_HOTKEYS[item.action.id];
    mark = <Icon size={15} aria-hidden="true" />;
    title = item.action.label;
    detail = item.action.detail;
    side = hotkey ? <span className="kbd dlg-pal-hotkey">{hotkeyLabel(hotkey)}</span> : null;
  } else if (item.kind === 'hit') {
    const Icon = item.hit.role === 'user' ? User : MessageSquareText;
    mark = <Icon size={15} aria-hidden="true" />;
    title = <Snippet hit={item.hit} />;
    detail = [item.hit.sessionTitle, item.projectName].filter(Boolean).join(' · ');
    side = <span className="dlg-pal-time mono">{relativeTime(item.hit.ts, now)}</span>;
  } else {
    mark = <FileText size={15} aria-hidden="true" />;
    title = item.name;
    detail = item.dir ? <span className="mono">{item.dir}</span> : null;
  }

  return (
    <button
      type="button"
      role="option"
      id={`dlg-pal-opt-${index}`}
      tabIndex={-1}
      aria-selected={active}
      data-active={active || undefined}
      data-kind={item.kind}
      data-label={label}
      className={`dlg-pal-row${active ? ' active' : ''}`}
      onMouseMove={() => {
        if (!active) onHover(item.key);
      }}
      onClick={() => onChoose(item)}
    >
      <span className="dlg-pal-mark">{mark}</span>
      {label ? <span className="dlg-pal-label" aria-hidden="true" /> : null}
      <span className={`dlg-pal-title truncate${strong ? ' strong' : ''}`}>{title}</span>
      {detail ? <span className="dlg-pal-detail truncate">{detail}</span> : null}
      {side ? <span className="dlg-pal-side">{side}</span> : null}
    </button>
  );
});

interface FileResults {
  workspaceId: Id;
  entries: FileEntry[];
}

export function CommandPalette() {
  const sessionsMap = useData((s) => s.sessions);
  const projectsMap = useData((s) => s.projects);
  const waitingCount = useData((s) => s.requests.length);
  const themeSetting = useData((s) => s.settings.theme);
  const theme = resolveTheme(themeSetting, useMediaQuery(DARK_SCHEME_QUERY));
  const selectedSessionId = useUi((s) => s.selectedSessionId);
  const isMobile = useIsMobile();
  const now = useNow();

  const [query, setQuery] = useState('');
  const [activeKey, setActiveKey] = useState<string | null>(null);
  const [files, setFiles] = useState<FileResults | null>(null);
  const [searching, setSearching] = useState(false);
  const [fileError, setFileError] = useState(false);
  const [hits, setHits] = useState<{ query: string; hits: SearchHit[] }>({ query: '', hits: [] });
  const inputRef = useRef<HTMLInputElement>(null);
  const listRef = useRef<HTMLDivElement>(null);

  const selected = selectedSessionId ? sessionsMap[selectedSessionId] : undefined;
  // The phone layout keeps its Files tab in local state, so a file picked here
  // could not be shown there: files are searched on the desktop layout only.
  const fileWorkspaceId = isMobile ? null : (selected?.workspaceId ?? null);
  const selectedProject = selected ? projectsMap[selected.projectId] : undefined;
  // A new worktree goes to the project on screen, or to the only project there is.
  const worktreeProject = useMemo(() => {
    if (selectedProject) return selectedProject.isGitRepo ? selectedProject : null;
    const all = Object.values(projectsMap);
    return all.length === 1 && all[0]?.isGitRepo ? all[0] : null;
  }, [selectedProject, projectsMap]);
  const worktreeProjectId = worktreeProject?.id ?? null;

  const sessions = useMemo(() => Object.values(sessionsMap), [sessionsMap]);
  const unreadCount = useMemo(
    () => sessions.reduce((n, s) => n + (s.phase === 'completed' && !s.archived ? 1 : 0), 0),
    [sessions],
  );
  const actions = useMemo(
    () =>
      availableActions({
        worktreeProjectName: worktreeProject?.name ?? null,
        hasSelectedSession: Boolean(fileWorkspaceId),
        theme,
        desktopLayout: !isMobile,
        unreadCount,
        waitingCount,
      }),
    [worktreeProject?.name, fileWorkspaceId, theme, isMobile, unreadCount, waitingCount],
  );

  // Debounced search through the conversations themselves. A stale answer is dropped.
  const hitText = conversationSearchText(query);
  useEffect(() => {
    if (!hitText) {
      setHits((current) => (current.hits.length ? { query: '', hits: [] } : current));
      return;
    }
    let cancelled = false;
    const timer = window.setTimeout(() => {
      api
        .search(hitText, 12)
        .then((response) => {
          if (!cancelled) setHits({ query: hitText, hits: response.hits });
        })
        .catch(() => {
          if (!cancelled) setHits({ query: hitText, hits: [] });
        });
    }, 220);
    return () => {
      cancelled = true;
      window.clearTimeout(timer);
    };
  }, [hitText]);

  // Debounced file search. An answer for an older query is dropped.
  const fileText = fileSearchText(query, Boolean(fileWorkspaceId));
  useEffect(() => {
    if (!fileText || !fileWorkspaceId) {
      setFiles(null);
      setSearching(false);
      setFileError(false);
      return;
    }
    let cancelled = false;
    setSearching(true);
    const timer = window.setTimeout(() => {
      api.files
        .search(fileWorkspaceId, fileText, 30)
        .then((entries) => {
          if (cancelled) return;
          setFiles({ workspaceId: fileWorkspaceId, entries });
          setFileError(false);
          setSearching(false);
        })
        .catch(() => {
          if (cancelled) return;
          setFiles(null);
          setFileError(true);
          setSearching(false);
        });
    }, 170);
    return () => {
      cancelled = true;
      window.clearTimeout(timer);
    };
  }, [fileText, fileWorkspaceId]);

  const groups = useMemo(
    () =>
      buildPaletteGroups({
        query,
        sessions,
        projects: projectsMap,
        actions,
        files: files && files.workspaceId === fileWorkspaceId ? files.entries : [],
        fileWorkspaceId,
        hits: hitText && hits.query === hitText ? hits.hits : [],
      }),
    [query, sessions, projectsMap, actions, files, fileWorkspaceId, hits, hitText],
  );
  const flat = useMemo(() => flattenGroups(groups), [groups]);
  // The active row is tracked by key, so it stays put when live updates reorder the list.
  const found = activeKey ? flat.findIndex((item) => item.key === activeKey) : -1;
  const activeIndex = found === -1 ? 0 : found;

  const worktreeRef = useRef(worktreeProjectId);
  worktreeRef.current = worktreeProjectId;
  const onChoose = useCallback((item: PaletteItem) => choose(item, worktreeRef.current), []);
  const onHover = useCallback((key: string) => setActiveKey(key), []);

  useEffect(() => {
    const previous = document.activeElement as HTMLElement | null;
    inputRef.current?.focus();
    return () => previous?.focus?.();
  }, []);

  useEffect(() => {
    listRef.current?.querySelector('[data-active="true"]')?.scrollIntoView({ block: 'nearest' });
  }, [activeIndex, flat]);

  const move = (delta: number) => {
    const next = flat[moveIndex(activeIndex, delta, flat.length)];
    if (next) setActiveKey(next.key);
  };

  const onKeyDown = (event: KeyboardEvent<HTMLDivElement>) => {
    switch (event.key) {
      case 'ArrowDown':
        event.preventDefault();
        move(1);
        break;
      case 'ArrowUp':
        event.preventDefault();
        move(-1);
        break;
      case 'PageDown':
        event.preventDefault();
        setActiveKey(flat[Math.min(flat.length - 1, activeIndex + 6)]?.key ?? null);
        break;
      case 'PageUp':
        event.preventDefault();
        setActiveKey(flat[Math.max(0, activeIndex - 6)]?.key ?? null);
        break;
      case 'Tab':
        // Focus stays in the field; Tab walks the list like the arrows do.
        event.preventDefault();
        move(event.shiftKey ? -1 : 1);
        break;
      case 'Enter': {
        // Enter while an input method is composing confirms the composition, not the row.
        if (event.nativeEvent.isComposing) break;
        event.preventDefault();
        const item = flat[activeIndex];
        if (item) onChoose(item);
        break;
      }
      case 'Escape':
        event.preventDefault();
        event.stopPropagation();
        ui().closeDialog();
        break;
    }
  };

  const mode = parseQuery(query).mode;
  let empty: string | null = null;
  if (flat.length === 0) {
    if (mode === 'files' && isMobile) empty = 'File search works on the desktop layout.';
    else if (mode === 'files' && !fileWorkspaceId) empty = 'Open a session to search the files of its workspace.';
    else if (mode === 'files' && !fileText) empty = 'Type a file name.';
    else if (searching) empty = 'Searching files...';
    else if (fileError && mode === 'files') empty = 'The file search failed.';
    else empty = mode === 'files' ? 'No file matches.' : 'Nothing matches.';
  }

  let offset = 0;
  return createPortal(
    <div
      className="dlg-pal-backdrop"
      onPointerDown={(event) => {
        if (event.target === event.currentTarget) ui().closeDialog();
      }}
    >
      <div
        className="dlg-pal"
        role="dialog"
        aria-modal="true"
        aria-label="Command palette"
        onKeyDown={onKeyDown}
        // Typing must keep working after a press anywhere in the panel, so focus never leaves the field.
        onMouseDown={(event) => {
          if (event.target !== inputRef.current) event.preventDefault();
        }}
      >
        <div className="dlg-pal-input">
          <Search size={15} aria-hidden="true" />
          <input
            ref={inputRef}
            value={query}
            onChange={(event) => {
              setQuery(event.target.value);
              setActiveKey(null);
            }}
            placeholder={
              fileWorkspaceId ? 'Search sessions, conversations, actions and files...' : 'Search sessions, conversations and actions...'
            }
            role="combobox"
            aria-expanded="true"
            aria-controls="dlg-pal-list"
            aria-autocomplete="list"
            aria-activedescendant={flat.length ? `dlg-pal-opt-${activeIndex}` : undefined}
            aria-label="Search sessions, actions and files"
            autoComplete="off"
            autoCapitalize="off"
            autoCorrect="off"
            spellCheck={false}
            enterKeyHint="go"
          />
          {searching ? <span className="spinner" aria-label="Searching files" /> : null}
          <button type="button" className="kbd dlg-pal-esc" onClick={() => ui().closeDialog()} aria-label="Close">
            Esc
          </button>
        </div>

        <div className="dlg-pal-list" id="dlg-pal-list" role="listbox" aria-label="Results" ref={listRef}>
          {groups.map((group) => {
            const start = offset;
            offset += group.items.length;
            return (
              <div key={group.id} role="group" aria-label={group.title} className="dlg-pal-group" data-group={group.id}>
                <div className="dlg-pal-head" aria-hidden="true">
                  {group.title}
                </div>
                {group.items.map((item, i) => (
                  <Row
                    key={item.key}
                    item={item}
                    index={start + i}
                    active={start + i === activeIndex}
                    now={now}
                    onChoose={onChoose}
                    onHover={onHover}
                  />
                ))}
              </div>
            );
          })}
          {empty ? <div className="dlg-pal-empty">{empty}</div> : null}
        </div>

        <div className="dlg-pal-foot" aria-hidden="true">
          <span>
            <span className="kbd">
              <ArrowUp size={10} />
            </span>
            <span className="kbd">
              <ArrowDown size={10} />
            </span>
            move
          </span>
          <span>
            <span className="kbd">Enter</span>open
          </span>
          {fileWorkspaceId ? (
            <span>
              <span className="kbd">@</span>files only
            </span>
          ) : null}
        </div>
      </div>
    </div>,
    document.body,
  );
}
