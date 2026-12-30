import type { KeyboardEvent } from 'react';
import { Bell, Info, SlidersHorizontal, Smartphone, type LucideIcon } from 'lucide-react';
import { Dialog } from '../../components/Dialog.tsx';
import { ui, type SettingsSection } from '../../state/ui.ts';
import { AboutSection } from './settings/AboutSection.tsx';
import { GeneralSection } from './settings/GeneralSection.tsx';
import { NotificationsSection } from './settings/NotificationsSection.tsx';
import { RemoteSection } from './settings/RemoteSection.tsx';
import './settings.css';

const SECTIONS: { id: SettingsSection; label: string; icon: LucideIcon }[] = [
  { id: 'general', label: 'General', icon: SlidersHorizontal },
  { id: 'remote', label: 'Remote access', icon: Smartphone },
  { id: 'notifications', label: 'Notifications', icon: Bell },
  { id: 'about', label: 'About', icon: Info },
];

/**
 * The section lives in the dialog state, not in local state, so it survives
 * a remount (the app swaps its whole tree while the connection is being
 * re-established, which is exactly what a token rotation causes).
 */
function go(section: SettingsSection): void {
  ui().openDialog({ kind: 'settings', section });
}

export function SettingsDialog({ section }: { section?: SettingsSection }) {
  const active = SECTIONS.some((s) => s.id === section) && section ? section : 'general';

  const onNavKey = (event: KeyboardEvent<HTMLDivElement>) => {
    const at = SECTIONS.findIndex((s) => s.id === active);
    let next = at;
    if (event.key === 'ArrowDown' || event.key === 'ArrowRight') next = (at + 1) % SECTIONS.length;
    else if (event.key === 'ArrowUp' || event.key === 'ArrowLeft') next = (at - 1 + SECTIONS.length) % SECTIONS.length;
    else if (event.key === 'Home') next = 0;
    else if (event.key === 'End') next = SECTIONS.length - 1;
    else return;
    event.preventDefault();
    const target = SECTIONS[next];
    if (!target) return;
    go(target.id);
    event.currentTarget.querySelector<HTMLElement>(`[data-section="${target.id}"]`)?.focus();
  };

  return (
    <Dialog title="Settings" width={780} flush className="dlg-dialog dlg-settings" onClose={() => ui().closeDialog()}>
      <div className="dlg-settings-layout">
        <div className="dlg-settings-nav" role="tablist" aria-label="Settings sections" aria-orientation="vertical" onKeyDown={onNavKey}>
          {SECTIONS.map(({ id, label, icon: Icon }) => (
            <button
              key={id}
              type="button"
              role="tab"
              id={`dlg-settings-tab-${id}`}
              data-section={id}
              // Focus starts on the active section instead of the first text field,
              // which would pop the keyboard open on a phone.
              data-autofocus={id === active ? '' : undefined}
              aria-selected={id === active}
              aria-controls="dlg-settings-pane"
              tabIndex={id === active ? 0 : -1}
              className={`dlg-settings-tab${id === active ? ' active' : ''}`}
              onClick={() => go(id)}
            >
              <Icon size={15} aria-hidden="true" />
              <span>{label}</span>
            </button>
          ))}
        </div>
        <div
          className="dlg-settings-pane"
          id="dlg-settings-pane"
          role="tabpanel"
          aria-labelledby={`dlg-settings-tab-${active}`}
          key={active}
        >
          {active === 'general' ? <GeneralSection /> : null}
          {active === 'remote' ? <RemoteSection /> : null}
          {active === 'notifications' ? <NotificationsSection /> : null}
          {active === 'about' ? <AboutSection /> : null}
        </div>
      </div>
    </Dialog>
  );
}
