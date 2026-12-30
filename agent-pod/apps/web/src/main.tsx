import '@fontsource-variable/inter';
import '@fontsource-variable/jetbrains-mono';
import './styles/tokens.css';
import './styles/base.css';
import './styles/shell.css';
import { StrictMode } from 'react';
import { createRoot } from 'react-dom/client';
import { App } from './App.tsx';
import { selectSession } from './lib/actions.ts';
import { adoptTokenFromUrl } from './lib/token.ts';

// Before anything renders: take a pairing token out of the address bar, and give
// the native shell its hook for "show this session" (notification clicks).
adoptTokenFromUrl();
window.__pod = { selectSession: (id) => selectSession(id) };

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
