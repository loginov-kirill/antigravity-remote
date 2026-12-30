const KEY = 'pod.token';

/**
 * The pairing token arrives in the URL fragment (`/#token=...`), which
 * browsers never send to a server or write to access logs. It is moved into
 * localStorage and stripped from the address bar immediately.
 */
export function adoptTokenFromUrl(): void {
  const hash = window.location.hash.replace(/^#/, '');
  if (!hash) return;
  const params = new URLSearchParams(hash);
  const token = params.get('token');
  if (!token) return;
  // An iOS home screen icon opens the link it was made from, every time. If the
  // app was paired again since, the stored token is the newer one and it wins.
  const keepStored = isIos() && isStandalone() && Boolean(getToken());
  if (/^[a-f0-9]{64}$/.test(token) && !keepStored) setToken(token);
  hideTokenInUrl();
}

/**
 * iPhones and iPads, where the home screen app is a copy of a link with
 * storage of its own. Everywhere else an installed app and the tab it was
 * installed from share one origin, and with it one pairing token.
 */
export function isIos(): boolean {
  if (typeof navigator === 'undefined') return false;
  return /iPhone|iPad|iPod/.test(navigator.userAgent) || (navigator.platform === 'MacIntel' && navigator.maxTouchPoints > 1);
}

/** True when the page runs as an app opened from the home screen. */
export function isStandalone(): boolean {
  try {
    if ((navigator as Navigator & { standalone?: boolean }).standalone === true) return true;
    return window.matchMedia('(display-mode: standalone)').matches;
  } catch {
    return false;
  }
}

/**
 * Put the pairing token back into the address for a moment. A home screen icon
 * remembers the address of the page it was added from, and its app has storage
 * of its own, so this is how the installed app starts out paired. Call
 * `hideTokenInUrl` as soon as the icon is added.
 */
export function showTokenInUrl(): boolean {
  const token = getToken();
  if (!token) return false;
  const params = new URLSearchParams(window.location.hash.replace(/^#/, ''));
  params.set('token', token);
  window.history.replaceState(null, '', `${window.location.pathname}${window.location.search}#${params.toString()}`);
  return true;
}

export function hideTokenInUrl(): void {
  const params = new URLSearchParams(window.location.hash.replace(/^#/, ''));
  if (!params.has('token')) return;
  params.delete('token');
  const rest = params.toString();
  window.history.replaceState(null, '', window.location.pathname + window.location.search + (rest ? `#${rest}` : ''));
}

export function getToken(): string | null {
  try {
    return localStorage.getItem(KEY);
  } catch {
    return null;
  }
}

export function setToken(token: string): void {
  try {
    localStorage.setItem(KEY, token.trim());
  } catch {
    // Private mode: the session simply stays unpaired after a reload.
  }
}

export function clearToken(): void {
  try {
    localStorage.removeItem(KEY);
  } catch {
    // Nothing to clear.
  }
}
