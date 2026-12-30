import { ui } from '../../state/ui.ts';
import { AnalyticsScreen } from './AnalyticsScreen.tsx';

function backToSessions(): void {
  ui().setView('session');
}

/**
 * Usage analytics in the desktop main area, in place of the workbench. The
 * phone layout renders `AnalyticsScreen` itself as its third tab.
 */
export function AnalyticsView() {
  return <AnalyticsScreen variant="desktop" onBack={backToSessions} />;
}
