import { QrCode } from 'lucide-react';
import type { HostInfo } from '@pod/protocol';

type Tailscale = HostInfo['remote']['tailscale'];

/** What was detected on the Mac: Tailscale connected with its name, or not found. */
export function TailscaleStatus({ tailscale }: { tailscale: Tailscale | undefined }) {
  const connected = Boolean(tailscale?.detected);
  const name = tailscale?.dnsName ?? tailscale?.ip ?? null;
  return (
    <div className="dlg-detect" data-ok={connected || undefined}>
      <span className="dot" aria-hidden="true" />
      <span className="dlg-detect-text">
        {connected ? 'Tailscale connected' : 'Tailscale not found on this Mac'}
        {connected && name ? (
          <>
            {' · '}
            <span className="mono dlg-detect-name">{name}</span>
          </>
        ) : null}
      </span>
    </div>
  );
}

export interface PairingQrProps {
  dataUrl: string | null;
  loading: boolean;
  /** Shown in the empty frame when there is no code to scan. */
  emptyText: string;
  size?: 'md' | 'lg';
}

export function PairingQr({ dataUrl, loading, emptyText, size = 'md' }: PairingQrProps) {
  if (dataUrl) {
    return (
      <div className="dlg-qr" data-size={size}>
        <img src={dataUrl} alt="Pairing QR code" draggable={false} />
      </div>
    );
  }
  return (
    <div className="dlg-qr dlg-qr-empty" data-size={size}>
      {loading ? <span className="spinner" aria-label="Loading" /> : <QrCode size={22} aria-hidden="true" />}
      {loading ? null : <span>{emptyText}</span>}
    </div>
  );
}
