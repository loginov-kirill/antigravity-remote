import { ChevronRight, TriangleAlert } from 'lucide-react';
import { PRODUCT_NAME } from '@pod/protocol';
import { Dialog } from '../../components/Dialog.tsx';
import { useData } from '../../state/store.ts';
import { ui } from '../../state/ui.ts';
import { bestRemoteLink, linkKindLabel } from './logic/pairing.ts';
import { togglePatch } from './logic/settings.ts';
import { PairingQr, TailscaleStatus } from './pairing/PairingParts.tsx';
import { usePairing } from './pairing/usePairing.ts';
import { Note, SecretLink, SwitchRow } from './parts.tsx';
import { saveSettings } from './settings/save.ts';

/** The short path to "I want this on my phone": one switch if needed, one code to scan. */
export function PairingDialog() {
  const settings = useData((s) => s.settings);
  const tailscale = useData((s) => s.host?.remote.tailscale);
  const pairing = usePairing();

  const info = pairing.info;
  const best = info ? bestRemoteLink(info.links) : null;
  const remoteOff = !settings.remoteAccess;
  const viaLan = best?.kind === 'lan';

  const enableTailscale = async (value: boolean) => {
    const ok = await saveSettings(togglePatch(settings, 'remoteAccess', value));
    if (ok) pairing.reload();
  };

  let emptyText = 'Turn on Tailscale access to get a code';
  if (pairing.error) emptyText = 'Could not load the code';
  else if (settings.remoteAccess && tailscale && !tailscale.detected) emptyText = 'Tailscale is not running on this Mac';
  else if (settings.remoteAccess) emptyText = 'Waiting for a Tailscale address';

  return (
    <Dialog className="dlg-dialog" title="Pair a phone" width={400} onClose={() => ui().closeDialog()}>
      {/* Keeps focus off the switch and the links when the dialog opens. */}
      <span className="dlg-focus-anchor" data-autofocus tabIndex={-1} />

      {remoteOff ? (
        <div className="dlg-pair-enable">
          <TailscaleStatus tailscale={tailscale} />
          <div className="dlg-rows">
            <SwitchRow
              label="Reachable over Tailscale"
              hint={`Lets devices in your tailnet open ${PRODUCT_NAME} on this Mac. Each one still needs the code below.`}
              checked={settings.remoteAccess}
              onChange={(value) => void enableTailscale(value)}
            />
          </div>
        </div>
      ) : null}

      {!remoteOff && tailscale && !tailscale.detected && !best ? (
        <Note tone="warn" icon={<TriangleAlert size={15} aria-hidden="true" />}>
          Tailscale is not running on this Mac. Start it and sign in, and the code appears here.
        </Note>
      ) : null}

      <div className="dlg-pair-center">
        <PairingQr
          size="lg"
          dataUrl={best ? (info?.qrDataUrl ?? null) : null}
          loading={pairing.loading && !info}
          emptyText={emptyText}
        />
        {pairing.error && !info ? (
          <button type="button" className="btn sec sm" onClick={pairing.reload}>
            Retry
          </button>
        ) : null}
        {best ? (
          <p className="dlg-pair-line">
            {viaLan
              ? 'Open the camera on a phone that is on the same local network and scan.'
              : 'Open the camera on a phone that is on the same tailnet and scan.'}
          </p>
        ) : null}
      </div>

      {best ? (
        <div className="dlg-pair-link">
          <SecretLink url={best.url} kind={linkKindLabel(best.kind)} />
          <span className="field-hint">The link is a password. Share it only with your own devices.</span>
        </div>
      ) : null}

      <button
        type="button"
        className="dlg-link-btn"
        onClick={() => ui().openDialog({ kind: 'settings', section: 'remote' })}
      >
        All remote access settings
        <ChevronRight size={13} aria-hidden="true" />
      </button>
    </Dialog>
  );
}
