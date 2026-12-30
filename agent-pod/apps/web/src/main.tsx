import '@fontsource-variable/inter';
import '@fontsource-variable/jetbrains-mono';
import './styles/tokens.css';
import './styles/base.css';
import './styles/shell.css';
import { StrictMode } from 'react';
import { createRoot } from 'react-dom/client';
import { App } from './App.tsx';
import { selectSession } from './lib/actions.ts';
import { watchInstallPrompt } from './lib/install.ts';
import { ensureServiceWorker, isIos } from './lib/push.ts';
import { adoptTokenFromUrl } from './lib/token.ts';

// Before anything renders: take a pairing token out of the address bar, and give
// the native shell its hook for "show this session" (notification clicks).
adoptTokenFromUrl();
window.__pod = { selectSession: (id) => selectSession(id) };

// The manifest goes in here rather than in index.html, because an iOS home
// screen icon must keep opening the address it was made from: that address is
// where the installed app gets its pairing token, and a manifest would send it
// to start_url instead. Everywhere else the manifest is what makes Pod
// installable, and an installed app there shares this origin's storage anyway.
if (!isIos()) {
  const manifest = document.createElement('link');
  manifest.rel = 'manifest';
  manifest.href = '/manifest.webmanifest';
  document.head.appendChild(manifest);
  watchInstallPrompt();
  void ensureServiceWorker();
}

// A push notification tapped while no window was open names its session in the address.
const wanted = new URLSearchParams(window.location.search).get('session');
if (wanted && /^[A-Za-z0-9_-]{1,100}$/.test(wanted)) {
  selectSession(wanted);
  window.history.replaceState(null, '', window.location.pathname + window.location.hash);
}

createRoot(document.getElementById('root')!).render(
  <StrictMode>
    <App />
  </StrictMode>,
);
