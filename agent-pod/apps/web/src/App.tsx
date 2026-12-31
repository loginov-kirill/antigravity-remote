import { useEffect } from 'react';
import { PRODUCT_NAME } from '@pod/protocol';
import { Toasts } from './components/Toasts.tsx';
import { AnalyticsView } from './features/analytics/AnalyticsView.tsx';
import { AutomationsView } from './features/automations/AutomationsView.tsx';
import { DialogHost } from './features/dialogs/DialogHost.tsx';
import { PairGate } from './features/dialogs/PairGate.tsx';
import { InboxView } from './features/inbox/InboxView.tsx';
import { MobileShell } from './features/mobile/MobileShell.tsx';
import { Sidebar } from './features/sidebar/Sidebar.tsx';
import { Workbench } from './features/workbench/Workbench.tsx';
import { jumpToNextWaiting } from './lib/actions.ts';
import { useHotkey, useIsMobile, useMediaQuery } from './lib/hooks.ts';
import { startNotifications } from './lib/notifications.ts';
import { DARK_SCHEME_QUERY, resolveTheme, themeColor } from './lib/theme.ts';
import { events } from './lib/ws.ts';
import { useData } from './state/store.ts';
import { ui, useUi } from './state/ui.ts';

declare global {
  interface Window {
    /** Hooks for the native desktop shell. */
    __pod?: { selectSession(id: string): void };
  }
}

function Splash({ text }: { text: string }) {
  return (
    <div className="splash">
      <img src="/icon.svg" alt="" width={56} height={56} />
      <div className="splash-mark" aria-hidden="true">
        <i />
        <i />
        <i />
      </div>
      <div>{text}</div>
    </div>
  );
}

function MainView() {
  const view = useUi((s) => s.view);
  switch (view) {
    case 'automations':
      return <AutomationsView />;
    case 'analytics':
      return <AnalyticsView />;
    case 'inbox':
      return <InboxView />;
    default:
      return <Workbench />;
  }
}

export function App() {
  const connection = useData((s) => s.connection);
  const ready = useData((s) => s.ready);
  const themeSetting = useData((s) => s.settings.theme);
  const prefersDark = useMediaQuery(DARK_SCHEME_QUERY);
  const theme = resolveTheme(themeSetting, prefersDark);
  const isMobile = useIsMobile();

  useEffect(() => {
    events.start();
    const stopNotifications = startNotifications();
    return () => {
      stopNotifications();
      events.stop();
    };
  }, []);

  useEffect(() => {
    document.documentElement.dataset.theme = theme;
    try {
      // The setting, not the palette: a device that switches appearance at night must follow.
      localStorage.setItem('pod.theme', themeSetting);
    } catch {
      // Private mode.
    }
    document.querySelector('meta[name="theme-color"]')?.setAttribute('content', themeColor(theme));
  }, [theme, themeSetting]);

  // A session that no longer exists (deleted on another device) must not stay selected.
  const selectedSessionId = useUi((s) => s.selectedSessionId);
  const selectedExists = useData((s) => (selectedSessionId ? Boolean(s.sessions[selectedSessionId]) : true));
  useEffect(() => {
    if (ready && !selectedExists) ui().setSelectedSession(null);
  }, [ready, selectedExists]);

  useHotkey('mod+k', (event) => {
    event.preventDefault();
    const u = ui();
    if (u.dialog?.kind === 'palette') u.closeDialog();
    else u.openDialog({ kind: 'palette' });
  });
  useHotkey('mod+b', (event) => {
    event.preventDefault();
    ui().toggleSidebar();
  });
  useHotkey('mod+n', (event) => {
    event.preventDefault();
    ui().openDialog({ kind: 'new-session' });
  });
  useHotkey('mod+j', (event) => {
    event.preventDefault();
    ui().toggleRight();
  });
  useHotkey('mod+,', (event) => {
    event.preventDefault();
    ui().openDialog({ kind: 'settings' });
  });
  useHotkey(
    'mod+i',
    (event) => {
      event.preventDefault();
      const u = ui();
      u.setView(u.view === 'inbox' ? 'session' : 'inbox');
    },
    !isMobile,
  );
  useHotkey('mod+.', (event) => {
    event.preventDefault();
    jumpToNextWaiting();
  });

  if (connection === 'unauthorized') return <PairGate />;
  if (!ready) {
    return <Splash text={connection === 'offline' ? `${PRODUCT_NAME} is not answering. Retrying...` : `Connecting to ${PRODUCT_NAME}...`} />;
  }

  return (
    <>
      {isMobile ? (
        <MobileShell />
      ) : (
        <div className="shell">
          <Sidebar />
          <div className="shell-main">
            <MainView />
          </div>
        </div>
      )}
      <DialogHost />
      <Toasts />
      {connection !== 'online' ? (
        <div className="conn-banner" role="status">
          <span className="spinner" />
          Reconnecting
        </div>
      ) : null}
    </>
  );
}
