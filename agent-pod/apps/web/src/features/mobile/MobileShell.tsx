import { useCallback, useEffect, useRef, useState } from 'react';
import type { Id } from '@pod/protocol';
import { selectSession } from '../../lib/actions.ts';
import { useData } from '../../state/store.ts';
import { ui, useUi } from '../../state/ui.ts';
import { AutomationsScreen } from '../automations/AutomationsScreen.tsx';
import { HostSheet } from './HostSheet.tsx';
import { ListScreen } from './ListScreen.tsx';
import { AUTOMATIONS_DEPTH, SESSION_DEPTH, dropBackEntry, useBackEntry, useKeyboardViewport } from './navigation.ts';
import { SessionScreen } from './SessionScreen.tsx';
import { SessionSheet } from './SessionSheet.tsx';
import './mobile.css';

function showList(): void {
  ui().setMobileScreen('list');
}

/**
 * The phone layout: a list screen, the automations screen and one session
 * full screen, stacked. The browser's back button and back gesture walk the
 * stack instead of leaving the app.
 */
export function MobileShell() {
  const shell = useRef<HTMLDivElement>(null);
  useKeyboardViewport(shell);

  const mobileScreen = useUi((s) => s.mobileScreen);
  const selectedSessionId = useUi((s) => s.selectedSessionId);
  const selectedExists = useData((s) => (selectedSessionId ? Boolean(s.sessions[selectedSessionId]) : false));
  const [automationsOpen, setAutomationsOpen] = useState(false);
  const [menuFor, setMenuFor] = useState<Id | null>(null);
  const [hostOpen, setHostOpen] = useState(false);

  const sessionOpen = mobileScreen === 'session' && selectedExists;
  const closeAutomations = useBackEntry(AUTOMATIONS_DEPTH, automationsOpen, () => setAutomationsOpen(false));
  const closeSession = useBackEntry(SESSION_DEPTH, sessionOpen, showList);

  // The open session was deleted or archived: fall back to the list.
  useEffect(() => {
    if (mobileScreen !== 'session' || selectedExists) return;
    // Read the live value: in development this effect can run twice for one change.
    if (ui().mobileScreen !== 'session') return;
    showList();
    dropBackEntry(SESSION_DEPTH);
  }, [mobileScreen, selectedExists]);

  const openSession = useCallback((id: Id) => selectSession(id), []);
  const openMenu = useCallback((id: Id) => setMenuFor(id), []);
  const openHost = useCallback(() => setHostOpen(true), []);
  const openAutomations = useCallback(() => setAutomationsOpen(true), []);
  const closeMenu = useCallback(() => setMenuFor(null), []);
  const closeHost = useCallback(() => setHostOpen(false), []);

  const listHidden = sessionOpen || automationsOpen;

  return (
    <div ref={shell} className="m-shell">
      <div className={`m-screen${listHidden ? ' m-screen-off' : ''}`} aria-hidden={listHidden} inert={listHidden}>
        <ListScreen onOpen={openSession} onMenu={openMenu} onHost={openHost} onManageAutomations={openAutomations} />
      </div>

      {automationsOpen ? (
        <div className={`m-screen m-screen-over${sessionOpen ? ' m-screen-off' : ''}`} aria-hidden={sessionOpen} inert={sessionOpen}>
          <AutomationsScreen variant="phone" onBack={closeAutomations} />
        </div>
      ) : null}

      {sessionOpen && selectedSessionId ? (
        <div className="m-screen m-screen-over m-session">
          <SessionScreen key={selectedSessionId} sessionId={selectedSessionId} onBack={closeSession} />
        </div>
      ) : null}

      {menuFor ? <SessionSheet sessionId={menuFor} onClose={closeMenu} /> : null}
      {hostOpen ? <HostSheet onClose={closeHost} /> : null}
    </div>
  );
}
