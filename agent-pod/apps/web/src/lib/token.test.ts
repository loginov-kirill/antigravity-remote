import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { adoptTokenFromUrl, getToken, hideTokenInUrl, setToken, showTokenInUrl } from './token.ts';

const A = 'a'.repeat(64);
const B = 'b'.repeat(64);

/** A minimal browser: an address with a fragment, local storage and a display mode. */
function browser(hash: string, standalone = false, ua = 'iPhone') {
  const store = new Map<string, string>();
  const location = { pathname: '/', search: '', hash };
  vi.stubGlobal('localStorage', {
    getItem: (key: string) => store.get(key) ?? null,
    setItem: (key: string, value: string) => void store.set(key, value),
    removeItem: (key: string) => void store.delete(key),
  });
  // Only Safari sets `standalone`; a manifest install reports the display mode instead.
  vi.stubGlobal('navigator', ua === 'iPhone' ? { standalone, userAgent: ua } : { userAgent: ua });
  vi.stubGlobal('window', {
    location,
    matchMedia: () => ({ matches: standalone }),
    history: {
      replaceState: (_state: unknown, _title: string, url: string) => {
        const at = url.indexOf('#');
        location.hash = at === -1 ? '' : url.slice(at);
      },
    },
  });
  return location;
}

describe('pairing token in the address', () => {
  beforeEach(() => vi.unstubAllGlobals());
  afterEach(() => vi.unstubAllGlobals());

  it('moves a token from the fragment into storage and cleans the address', () => {
    const location = browser(`#token=${A}`);
    adoptTokenFromUrl();
    expect(getToken()).toBe(A);
    expect(location.hash).toBe('');
  });

  it('ignores a malformed token but still cleans the address', () => {
    const location = browser('#token=nope&view=1');
    adoptTokenFromUrl();
    expect(getToken()).toBeNull();
    expect(location.hash).toBe('#view=1');
  });

  it('lets a new link replace the stored token in a browser tab', () => {
    browser(`#token=${B}`);
    setToken(A);
    adoptTokenFromUrl();
    expect(getToken()).toBe(B);
  });

  it('keeps the stored token in a home screen app, whose icon link may be older', () => {
    const location = browser(`#token=${A}`, true);
    setToken(B);
    adoptTokenFromUrl();
    expect(getToken()).toBe(B);
    expect(location.hash).toBe('');
  });

  it('lets a new link replace the stored token in an installed Android app', () => {
    // There the app and the tab share one origin, so a link is never the older of the two.
    browser(`#token=${B}`, true, 'Android');
    setToken(A);
    adoptTokenFromUrl();
    expect(getToken()).toBe(B);
  });

  it('pairs a freshly added home screen app from its icon link', () => {
    browser(`#token=${A}`, true);
    adoptTokenFromUrl();
    expect(getToken()).toBe(A);
  });

  it('shows the token for the install step and hides it again', () => {
    const location = browser('');
    expect(showTokenInUrl()).toBe(false);
    setToken(A);
    expect(showTokenInUrl()).toBe(true);
    expect(location.hash).toBe(`#token=${A}`);
    hideTokenInUrl();
    expect(location.hash).toBe('');
  });
});
