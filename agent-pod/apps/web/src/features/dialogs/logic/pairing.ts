import type { PairingInfo } from '@pod/protocol';

export type PairingLink = PairingInfo['links'][number];

const TOKEN = /^[a-f0-9]{64}$/;
const MASK = '*'.repeat(12);

export type ParsedPairing = { ok: true; token: string } | { ok: false; message: string };

function normalizeToken(candidate: string | null | undefined): string | null {
  const value = (candidate ?? '').trim().toLowerCase();
  return TOKEN.test(value) ? value : null;
}

/** The `token` value of a URL fragment ("a=1&token=..."), validated. Null when missing or malformed. */
function tokenFromFragment(fragment: string): string | null {
  return normalizeToken(new URLSearchParams(fragment).get('token'));
}

/** The pairing token carried in the `#` fragment of a link, or null. */
export function tokenFromLink(link: string): string | null {
  const hash = link.indexOf('#');
  if (hash === -1) return null;
  return tokenFromFragment(link.slice(hash + 1));
}

/**
 * Accepts what people actually paste into the pairing field: the full link
 * from the Mac, just its fragment, or the bare 64-character token. The
 * messages never echo the input, because the input is the secret.
 */
export function parsePairingInput(input: string): ParsedPairing {
  const text = input.trim();
  if (!text) return { ok: false, message: 'Paste the pairing link or the token.' };

  const bare = normalizeToken(text);
  if (bare) return { ok: true, token: bare };

  const hash = text.indexOf('#');
  const fragment = hash !== -1 ? text.slice(hash + 1) : /^token=/i.test(text) ? text : null;
  if (fragment !== null) {
    const token = tokenFromFragment(fragment);
    if (token) return { ok: true, token };
    const hasTokenField = new URLSearchParams(fragment).has('token');
    return {
      ok: false,
      message: hasTokenField
        ? 'The token in this link is not valid. Copy the whole link again.'
        : 'This link has no token. Copy the whole pairing link, including the part after #.',
    };
  }

  if (/^https?:\/\//i.test(text)) {
    return { ok: false, message: 'This link has no token. Copy the whole pairing link, including the part after #.' };
  }
  if (/^[a-f0-9]+$/i.test(text)) {
    return { ok: false, message: `A token has 64 characters. This one has ${text.length}.` };
  }
  return { ok: false, message: 'That is neither a pairing link nor a token.' };
}

/**
 * A pairing link with its secret hidden. Everything after `#` is treated as
 * secret, so the result is safe to show on a screen someone else can see.
 */
export function maskLink(url: string): string {
  const hash = url.indexOf('#');
  const base = (hash === -1 ? url : url.slice(0, hash)).replace(/([?&]token=)[^&]*/gi, `$1${MASK}`);
  if (hash === -1) return base;
  const fragment = url.slice(hash + 1);
  if (!fragment) return base;
  return /(^|&)token=/i.test(fragment) ? `${base}#token=${MASK}` : `${base}#${MASK}`;
}

/** "k***@example.com": enough to recognize the account, not enough to read it off a shared screen. */
export function maskEmail(email: string): string {
  const value = email.trim();
  if (!value) return '';
  const at = value.lastIndexOf('@');
  if (at <= 0) return `${value.charAt(0)}***`;
  return `${value.charAt(0)}***${value.slice(at)}`;
}

function hostOf(url: string): string {
  try {
    return new URL(url).hostname.replace(/^\[|\]$/g, '');
  } catch {
    return '';
  }
}

function isIpAddress(host: string): boolean {
  return /^\d{1,3}(\.\d{1,3}){3}$/.test(host) || host.includes(':');
}

/** Lower is better. Local links never qualify: a phone cannot open them. */
function remoteRank(link: PairingLink): number {
  if (link.kind === 'lan') return 3;
  if (link.kind !== 'tailscale') return Number.POSITIVE_INFINITY;
  // https first: an app on the home screen and its notifications need it.
  if (/^https:\/\//i.test(link.url)) return 0;
  const host = hostOf(link.url);
  // The MagicDNS name survives an address change; the bare address does not.
  return host && !isIpAddress(host) ? 1 : 2;
}

/** The link a phone should open: Tailscale https, then its name, then its address, then the local network. */
export function bestRemoteLink(links: readonly PairingLink[]): PairingLink | null {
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

/** Remote links first, in the order a phone would prefer them, then this Mac. */
export function sortLinks(links: readonly PairingLink[]): PairingLink[] {
  return links
    .map((link, index) => ({ link, index, rank: remoteRank(link) }))
    .sort((a, b) => a.rank - b.rank || a.index - b.index)
    .map((entry) => entry.link);
}

export function linkKindLabel(kind: PairingLink['kind']): string {
  switch (kind) {
    case 'tailscale':
      return 'Tailscale';
    case 'lan':
      return 'Local network';
    default:
      return 'This Mac';
  }
}

/**
 * The token this browser has to adopt after a rotation. The local link is
 * preferred, but every link carries the same token.
 */
export function tokenFromPairing(info: Pick<PairingInfo, 'links'>): string | null {
  const local = info.links.find((link) => link.kind === 'local');
  const fromLocal = local ? tokenFromLink(local.url) : null;
  if (fromLocal) return fromLocal;
  for (const link of info.links) {
    const token = tokenFromLink(link.url);
    if (token) return token;
  }
  return null;
}
