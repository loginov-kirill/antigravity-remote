import type { Id, ListeningPort } from '@pod/protocol';

/**
 * Address handling for the Preview tab. Pure, because the rules are easy to
 * get subtly wrong: the same panel runs on the Mac (where the page host is
 * 127.0.0.1) and on a phone (where it is the Mac's tailnet name).
 */

const LOOPBACK_HOSTS = new Set(['localhost', '127.0.0.1', '::1', '[::1]']);
/** "Every interface" is a listen address, not somewhere a browser can go. */
const WILDCARD_HOSTS = new Set(['0.0.0.0', '::', '[::]', '*']);

function bare(hostname: string): string {
  return hostname.trim().toLowerCase();
}

export function isLoopbackHost(hostname: string): boolean {
  const host = bare(hostname);
  return LOOPBACK_HOSTS.has(host) || host.endsWith('.localhost');
}

/** A bare IPv6 address needs brackets inside a URL. */
export function hostForUrl(hostname: string): string {
  const host = hostname.trim();
  return host.includes(':') && !host.startsWith('[') ? `[${host}]` : host;
}

/**
 * Where a dev server on `port` is reached from this page. The page's own
 * hostname is used on purpose: it is the one name that leads to the Mac from
 * wherever the page was opened.
 */
export function previewUrlForPort(pageHostname: string, port: number): string {
  return `http://${hostForUrl(pageHostname || 'localhost')}:${port}`;
}

/**
 * Turn what was typed into the address bar into a loadable URL, or null.
 * - "5173" and ":5173/docs" mean a port on the Mac.
 * - A missing scheme becomes http.
 * - "localhost" printed by a dev server means the Mac, so on a phone it is
 *   rewritten to the page's hostname. Only http and https are allowed.
 */
export function normalizePreviewUrl(input: string, pageHostname: string): string | null {
  const text = input.trim();
  if (!text) return null;

  const portOnly = /^:?(\d{2,5})(\/.*)?$/.exec(text);
  if (portOnly) {
    const port = Number(portOnly[1]);
    if (port < 1 || port > 65535) return null;
    return previewUrlForPort(pageHostname, port) + (portOnly[2] ?? '');
  }

  const withScheme = /^[a-z][a-z0-9+.-]*:\/\//i.test(text) ? text : `http://${text}`;
  let url: URL;
  try {
    url = new URL(withScheme);
  } catch {
    return null;
  }
  if (url.protocol !== 'http:' && url.protocol !== 'https:') return null;
  if (!url.hostname) return null;

  const target = bare(url.hostname);
  const pageIsRemote = pageHostname !== '' && !isLoopbackHost(pageHostname);
  if (WILDCARD_HOSTS.has(target) || (pageIsRemote && isLoopbackHost(target))) {
    url.hostname = hostForUrl(pageHostname || 'localhost');
  }
  return url.href;
}

/** True when the server only accepts connections from the Mac itself. */
export function isLocalOnly(address: string): boolean {
  return isLoopbackHost(address);
}

/** This workspace's servers first, then by port number. Pod's own port is left out. */
export function sortPorts(ports: readonly ListeningPort[], workspaceId: Id, ownPort?: number | null): ListeningPort[] {
  return ports
    .filter((entry) => entry.port !== ownPort)
    .sort((a, b) => {
      const aOwn = a.workspaceId === workspaceId ? 0 : 1;
      const bOwn = b.workspaceId === workspaceId ? 0 : 1;
      return aOwn - bOwn || a.port - b.port || a.pid - b.pid;
    });
}

/** The port a URL points at, with the scheme default filled in. Null for an unparsable URL. */
export function portOfUrl(url: string): number | null {
  try {
    const parsed = new URL(url);
    if (parsed.port) return Number(parsed.port);
    return parsed.protocol === 'https:' ? 443 : parsed.protocol === 'http:' ? 80 : null;
  } catch {
    return null;
  }
}

/**
 * A page served over https may not embed plain http, except from loopback,
 * which browsers treat as trustworthy.
 */
export function isBlockedMixedContent(pageProtocol: string, url: string): boolean {
  if (pageProtocol !== 'https:') return false;
  try {
    const parsed = new URL(url);
    return parsed.protocol === 'http:' && !isLoopbackHost(parsed.hostname);
  } catch {
    return false;
  }
}
