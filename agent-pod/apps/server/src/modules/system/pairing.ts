import net from 'node:net';
import QRCode from 'qrcode';
import type { PairingInfo } from '@pod/protocol';
import type { AppContext } from '../../core/context.ts';
import { createLogger } from '../../core/log.ts';

const log = createLogger('pairing');

type PairingLink = PairingInfo['links'][number];

/** Lower is better. Local links never qualify: a phone cannot open them. */
function remoteRank(link: PairingLink): number {
  if (link.kind === 'lan') return 2;
  if (link.kind !== 'tailscale') return Number.POSITIVE_INFINITY;
  let host = '';
  try {
    host = new URL(link.url).hostname.replace(/^\[|\]$/g, '');
  } catch {
    return 1;
  }
  // The MagicDNS name survives an address change; the bare IP does not.
  return net.isIP(host) === 0 ? 0 : 1;
}

/** The link worth putting in a QR code: Tailscale name, then Tailscale IP, then LAN. */
export function bestRemoteLink(links: PairingLink[]): PairingLink | null {
  let best: PairingLink | null = null;
  let bestRank = Number.POSITIVE_INFINITY;
  for (const link of links) {
    const rank = remoteRank(link);
    if (rank < bestRank) {
      best = link;
      bestRank = rank;
    }
  }
  return best;
}

/**
 * Pairing links carry the token in the URL fragment on purpose: a browser
 * never sends the fragment to a server, so it cannot land in an access log
 * or a Referer header. For the same reason nothing here logs a link.
 */
export async function buildPairingInfo(ctx: AppContext): Promise<PairingInfo> {
  // Read the token state once, so a rotation during the QR render cannot mix two tokens.
  const token = ctx.auth.token;
  const tokenPreview = ctx.auth.preview;
  const rotatedAt = ctx.auth.rotatedAt;

  const links: PairingLink[] = ctx.network.info().urls.map(({ kind, url }) => ({
    kind,
    url: `${url.replace(/\/+$/, '')}/#token=${token}`,
  }));

  let qrDataUrl: string | null = null;
  const best = bestRemoteLink(links);
  if (best) {
    try {
      qrDataUrl = await QRCode.toDataURL(best.url, { errorCorrectionLevel: 'M', margin: 2, width: 480 });
    } catch {
      // The error may quote its input, which is the secret link: log a fixed line only.
      log.warn('Could not render the pairing QR code');
    }
  }

  return { links, qrDataUrl, tokenPreview, rotatedAt };
}
