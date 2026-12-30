/**
 * The browser's own install offer, as Chrome on Android makes it. The event
 * fires once, early, and only when the page really is installable (manifest,
 * icons, secure origin), so it has to be kept from page load until the host
 * sheet asks for it. iOS has no such event: there the install is manual.
 */

interface InstallPromptEvent extends Event {
  prompt(): Promise<void>;
  userChoice: Promise<{ outcome: 'accepted' | 'dismissed' }>;
}

let pending: InstallPromptEvent | null = null;
const watchers = new Set<() => void>();

function announce(): void {
  for (const watcher of watchers) watcher();
}

/** Start keeping the event. Call once, before anything renders. */
export function watchInstallPrompt(): void {
  if (typeof window === 'undefined') return;
  window.addEventListener('beforeinstallprompt', (event) => {
    // Without this the browser shows its own banner, which carries no pairing context.
    event.preventDefault();
    pending = event as InstallPromptEvent;
    announce();
  });
  window.addEventListener('appinstalled', () => {
    pending = null;
    announce();
  });
}

export function canPromptInstall(): boolean {
  return pending !== null;
}

export function subscribeInstallPrompt(onChange: () => void): () => void {
  watchers.add(onChange);
  return () => watchers.delete(onChange);
}

/** Show the browser's install dialog. True when the user went through with it. */
export async function promptInstall(): Promise<boolean> {
  const event = pending;
  if (!event) return false;
  // A prompt can be shown once; a dismissed one is gone either way.
  pending = null;
  announce();
  await event.prompt();
  const choice = await event.userChoice;
  return choice.outcome === 'accepted';
}
