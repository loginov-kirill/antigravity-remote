import { PRODUCT_NAME, type Session, type SessionPhase } from '@pod/protocol';
import { useData } from '../state/store.ts';
import { selectSession } from './actions.ts';
import { isDesktopShell } from './hooks.ts';
import { listenForNotificationTaps } from './push.ts';

/**
 * Browser notifications and the tab title badge. The native desktop shell
 * posts its own notifications, so this stays quiet inside it.
 */

export function notificationsSupported(): boolean {
  return typeof Notification !== 'undefined';
}

export async function requestNotificationPermission(): Promise<NotificationPermission | 'unsupported'> {
  if (!notificationsSupported()) return 'unsupported';
  if (Notification.permission !== 'default') return Notification.permission;
  return Notification.requestPermission();
}

function describe(session: Session, projectName: string): { title: string; body: string } | null {
  switch (session.phase) {
    case 'waiting':
      return { title: `Waiting for reply · ${projectName}`, body: session.title };
    case 'completed':
      return { title: `Done · ${projectName}`, body: session.lastAnswerPreview || session.title };
    case 'error':
      return { title: `Failed · ${projectName}`, body: session.lastError || session.title };
    default:
      return null;
  }
}

function shouldNotify(previous: SessionPhase | undefined, next: SessionPhase): boolean {
  if (previous === undefined || previous === next) return false;
  if (next === 'waiting' || next === 'error') return true;
  return next === 'completed' && previous === 'running';
}

export function startNotifications(): () => void {
  const phases = new Map<string, SessionPhase>();
  let primed = false;
  const baseTitle = PRODUCT_NAME;

  const unsubscribe = useData.subscribe((state) => {
    if (!state.ready) return;
    let waiting = 0;
    for (const session of Object.values(state.sessions)) {
      if (session.archived) continue;
      if (session.phase === 'waiting') waiting += 1;
      const previous = phases.get(session.id);
      phases.set(session.id, session.phase);
      if (!primed || !shouldNotify(previous, session.phase)) continue;
      if (!state.settings.desktopNotifications || isDesktopShell()) continue;
      if (!notificationsSupported() || Notification.permission !== 'granted') continue;
      // Someone looking at the app does not need a banner for it.
      if (document.visibilityState === 'visible' && document.hasFocus()) continue;
      const text = describe(session, state.projects[session.projectId]?.name ?? PRODUCT_NAME);
      if (!text) continue;
      try {
        const notification = new Notification(text.title, { body: text.body.slice(0, 180), tag: session.id });
        notification.onclick = () => {
          window.focus();
          selectSession(session.id);
          notification.close();
        };
      } catch {
        // Some mobile browsers only allow notifications from a service worker.
      }
    }
    primed = true;
    document.title = waiting > 0 ? `(${waiting}) ${baseTitle}` : baseTitle;
  });

  // A push notification tapped on the phone names the session to show.
  const stopTaps = listenForNotificationTaps((sessionId) => selectSession(sessionId));

  return () => {
    unsubscribe();
    stopTaps();
  };
}
