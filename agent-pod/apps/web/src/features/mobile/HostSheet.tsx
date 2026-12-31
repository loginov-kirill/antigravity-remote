import { useCallback, useEffect, useState, useSyncExternalStore } from 'react';
import { ChevronRight, Settings, SquarePlus } from 'lucide-react';
import { PRODUCT_NAME, type RemoteAccessInfo } from '@pod/protocol';
import { canPromptInstall, promptInstall, subscribeInstallPrompt } from '../../lib/install.ts';
import { isIos } from '../../lib/push.ts';
import { hideTokenInUrl, isStandalone, showTokenInUrl } from '../../lib/token.ts';
import { useData, type Connection } from '../../state/store.ts';
import { ui } from '../../state/ui.ts';
import { Sheet } from './Sheet.tsx';
import './install.css';

/** How long the pairing token may sit in the address while the icon is being added. */
const INSTALL_WINDOW_MS = 5 * 60 * 1000;

/** A phone or tablet browser tab, where "Add to Home Screen" makes sense. */
function canInstall(): boolean {
  try {
    return !isStandalone() && window.matchMedia('(pointer: coarse)').matches;
  } catch {
    return false;
  }
}

/**
 * The steps for putting Pod on the home screen of an iPhone or iPad. While this
 * is shown the address carries the pairing token, because the icon keeps the
 * address it was made from and the installed app cannot see this tab's storage.
 */
function InstallSteps({ onDone }: { onDone(): void }) {
  useEffect(() => {
    showTokenInUrl();
    const timer = window.setTimeout(onDone, INSTALL_WINDOW_MS);
    return () => {
      window.clearTimeout(timer);
      hideTokenInUrl();
    };
  }, [onDone]);

  return (
    <div className="m-install">
      <div className="m-install-title">Add {PRODUCT_NAME} to the Home Screen</div>
      <ol className="m-install-steps">
        <li>Tap the Share button of Safari.</li>
        <li>Choose Add to Home Screen, then Add.</li>
        <li>Open {PRODUCT_NAME} from the new icon. It starts paired.</li>
      </ol>
      <p className="m-install-note">
        Until you press Done, the address of this page carries your pairing code. Do not share the link.
      </p>
      <button type="button" className="m-install-done" onClick={onDone}>
        Done
      </button>
    </div>
  );
}

/**
 * The install offer Chrome makes on Android. The installed app lives inside
 * this browser profile and shares its storage, so it is paired already and
 * nothing has to travel through the address.
 */
function InstallButton() {
  const ready = useSyncExternalStore(subscribeInstallPrompt, canPromptInstall, canPromptInstall);

  if (ready) {
    return (
      <button type="button" className="m-action" onClick={() => void promptInstall()}>
        <SquarePlus size={17} />
        <span className="truncate">Install {PRODUCT_NAME}</span>
        <ChevronRight className="m-action-chevron" size={16} aria-hidden="true" />
      </button>
    );
  }
  // A browser offers no install on a plain http address, and never will.
  if (typeof window === 'undefined' || window.isSecureContext) return null;
  return <p className="m-install-hint">Installing {PRODUCT_NAME} needs the https address of this Mac. See Remote access in Settings.</p>;
}

const CONNECTION_TEXT: Record<Connection, string> = {
  online: 'Connected',
  connecting: 'Connecting...',
  offline: 'Not answering, retrying',
  unauthorized: 'Not paired',
};

function remoteText(remote: RemoteAccessInfo | undefined): string {
  if (!remote) return 'Unknown';
  if (!remote.enabled) return 'Off';
  return remote.tailscale.detected ? 'On · Tailscale' : 'On';
}

/** What the host pill opens: the state of the connection and of the machine behind it. */
export function HostSheet({ onClose }: { onClose(): void }) {
  const connection = useData((s) => s.connection);
  const host = useData((s) => s.host);
  const online = connection === 'online';
  const [installing, setInstalling] = useState(false);
  const [installable] = useState(canInstall);
  const [ios] = useState(isIos);
  // Stable, so the steps do not take the token out of the address and put it back on every render.
  const stopInstalling = useCallback(() => setInstalling(false), []);

  return (
    <Sheet label="Host" onClose={onClose}>
      <div className="m-sheet-head">
        <span className={`m-host-dot${online ? ' m-host-dot-on' : ''}`} aria-hidden="true" />
        <div className="m-sheet-heading">
          <div className="m-sheet-title truncate">{host?.name ?? PRODUCT_NAME}</div>
          <div className="m-sheet-sub truncate">{CONNECTION_TEXT[connection]}</div>
        </div>
      </div>

      <dl className="m-facts">
        <div className="m-fact">
          <dt>Claude Code</dt>
          <dd className={host?.claude.found ? 'mono' : 'm-fact-warn'}>
            {host ? (host.claude.found ? (host.claude.version ?? 'Installed') : 'Not found') : 'Unknown'}
          </dd>
        </div>
        <div className="m-fact">
          <dt>Remote access</dt>
          <dd>{remoteText(host?.remote)}</dd>
        </div>
        {host ? (
          <div className="m-fact">
            <dt>{PRODUCT_NAME}</dt>
            <dd className="mono">{host.podVersion}</dd>
          </div>
        ) : null}
      </dl>

      {installing ? <InstallSteps onDone={stopInstalling} /> : null}

      <div className="m-actions">
        {installable && online && ios && !installing ? (
          <button type="button" className="m-action" onClick={() => setInstalling(true)}>
            <SquarePlus size={17} />
            <span className="truncate">Add to Home Screen</span>
            <ChevronRight className="m-action-chevron" size={16} aria-hidden="true" />
          </button>
        ) : null}
        {installable && online && !ios ? <InstallButton /> : null}
        <button
          type="button"
          className="m-action"
          onClick={() => {
            onClose();
            ui().openDialog({ kind: 'settings' });
          }}
        >
          <Settings size={17} />
          <span className="truncate">Settings</span>
          <ChevronRight className="m-action-chevron" size={16} aria-hidden="true" />
        </button>
      </div>
    </Sheet>
  );
}
