import { useState } from 'react';
import { KeyRound, RotateCw, TriangleAlert } from 'lucide-react';
import { PRODUCT_NAME, relativeTime } from '@pod/protocol';
import { useNow } from '../../../lib/hooks.ts';
import { useData } from '../../../state/store.ts';
import { linkKindLabel, sortLinks } from '../logic/pairing.ts';
import { togglePatch } from '../logic/settings.ts';
import { PairingQr, TailscaleStatus } from '../pairing/PairingParts.tsx';
import { usePairing } from '../pairing/usePairing.ts';
import { Note, SecretLink, SectionLabel, SwitchRow } from '../parts.tsx';
import { saveSettings } from './save.ts';

export function RemoteSection() {
  const settings = useData((s) => s.settings);
  const tailscale = useData((s) => s.host?.remote.tailscale);
  const pairing = usePairing();
  const [confirmRotate, setConfirmRotate] = useState(false);
  const now = useNow();

  const toggle = async (key: 'remoteAccess' | 'lanAccess', value: boolean) => {
    const ok = await saveSettings(togglePatch(settings, key, value));
    // The daemon answers once its listeners are up, so the links are current by now.
    if (ok) pairing.reload();
  };

  const info = pairing.info;
  const links = info ? sortLinks(info.links) : [];
  const anyRemote = settings.remoteAccess || settings.lanAccess;

  return (
    <>
      <SectionLabel>Reach this Mac</SectionLabel>
      <TailscaleStatus tailscale={tailscale} />
      <div className="dlg-rows">
        <SwitchRow
          label="Reachable over Tailscale"
          hint={`${PRODUCT_NAME} also listens on this Mac's Tailscale address. Only devices in your tailnet can reach it, and each one still needs the pairing link.`}
          checked={settings.remoteAccess}
          onChange={(value) => void toggle('remoteAccess', value)}
        />
        <SwitchRow
          label="Reachable on the local network"
          hint="Anyone on that network who has the link can control the agents. Leave this off on networks you do not own."
          checked={settings.lanAccess}
          onChange={(value) => void toggle('lanAccess', value)}
        />
      </div>
      {settings.remoteAccess && tailscale && !tailscale.detected ? (
        <Note tone="warn" icon={<TriangleAlert size={15} aria-hidden="true" />}>
          Tailscale access is on, but Tailscale is not running on this Mac, so nothing is reachable over it yet.
        </Note>
      ) : null}
      {settings.lanAccess ? (
        <Note tone="warn" icon={<TriangleAlert size={15} aria-hidden="true" />}>
          {PRODUCT_NAME} is open to the local network. Anyone on it who gets the pairing link can run commands on this Mac through
          the agents.
        </Note>
      ) : null}

      <SectionLabel>Pairing</SectionLabel>
      {pairing.error && !info ? (
        <div className="dlg-empty-line">
          <span>Could not load the pairing links: {pairing.error}</span>
          <button type="button" className="btn sec sm" onClick={pairing.reload}>
            Retry
          </button>
        </div>
      ) : (
        <div className="dlg-pairing">
          <PairingQr
            dataUrl={info?.qrDataUrl ?? null}
            loading={pairing.loading && !info}
            emptyText={anyRemote ? 'No remote address yet' : 'Turn on remote access for a QR code'}
          />
          <div className="dlg-pairing-links">
            {links.map((link) => (
              <SecretLink key={`${link.kind}:${link.url.split('#')[0] ?? ''}`} url={link.url} kind={linkKindLabel(link.kind)} />
            ))}
            {!links.length && pairing.loading ? <span className="dlg-muted">Loading the links...</span> : null}
            <p className="dlg-pairing-warning">
              <KeyRound size={13} aria-hidden="true" />
              <span>A pairing link is a password: whoever opens it controls the agents on this Mac.</span>
            </p>
          </div>
        </div>
      )}

      <div className="dlg-rotate">
        <div className="dlg-row-text">
          <span className="dlg-row-label">Rotate token</span>
          <span className="dlg-row-hint">
            {confirmRotate
              ? 'Every paired device will have to pair again. This browser moves to the new token by itself.'
              : info
                ? `Makes every existing link useless. Last rotated ${rotatedText(info.rotatedAt, now)}.`
                : 'Makes every existing link useless.'}
          </span>
        </div>
        {confirmRotate ? (
          <div className="dlg-confirm-actions">
            <button type="button" className="btn ghost sm" disabled={pairing.rotating} onClick={() => setConfirmRotate(false)}>
              Cancel
            </button>
            <button
              type="button"
              className="btn danger sm"
              disabled={pairing.rotating}
              onClick={() => void pairing.rotate().then(() => setConfirmRotate(false))}
            >
              {pairing.rotating ? <span className="spinner" aria-hidden="true" /> : null}
              Rotate and unpair devices
            </button>
          </div>
        ) : (
          <button type="button" className="btn sec sm" disabled={!info} onClick={() => setConfirmRotate(true)}>
            <RotateCw size={12} aria-hidden="true" />
            Rotate token
          </button>
        )}
      </div>
    </>
  );
}

function rotatedText(rotatedAt: number, now: number): string {
  const age = relativeTime(rotatedAt, now);
  return age === 'now' ? 'just now' : `${age} ago`;
}
