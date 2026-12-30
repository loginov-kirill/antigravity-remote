import { ui } from '../../state/ui.ts';
import { AutomationsScreen } from './AutomationsScreen.tsx';

function backToSessions(): void {
  ui().setView('session');
}

/**
 * Automations in the desktop main area, in place of the workbench. The phone
 * layout renders `AutomationsScreen` itself, with its own way back.
 */
export function AutomationsView() {
  return <AutomationsScreen variant="desktop" onBack={backToSessions} />;
}
