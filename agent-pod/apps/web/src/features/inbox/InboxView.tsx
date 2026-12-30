import { ui } from '../../state/ui.ts';
import { InboxScreen } from './InboxScreen.tsx';

function backToSessions(): void {
  ui().setView('session');
}

/** The inbox in the desktop main area, in place of the workbench. The phone shows its list inside the Active tab. */
export function InboxView() {
  return <InboxScreen variant="desktop" onBack={backToSessions} />;
}
