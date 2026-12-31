import { useEffect, useState, type FormEvent } from 'react';
import { RefreshCw, TriangleAlert } from 'lucide-react';
import { PRODUCT_NAME } from '@pod/protocol';
import { api } from '../../lib/api.ts';
import { useAsync } from '../../lib/hooks.ts';
import { getToken, setToken } from '../../lib/token.ts';
import { events } from '../../lib/ws.ts';
import { useData } from '../../state/store.ts';
import { parsePairingInput } from './logic/pairing.ts';
import './pair-gate.css';

/**
 * Whether a token was just submitted from this screen. It lives outside the
 * component because App swaps this screen for the splash while the socket
 * connects: when the daemon refuses the token and the screen comes back, its
 * own state is gone.
 */
let attempted = false;
/** When this screen last reconnected by itself, to keep that from looping. */
let autoReconnectAt = 0;

let stopWatching: (() => void) | null = null;

/** Reconnect with the token that was just stored, and forget the attempt once it worked. */
function connectAfterSubmit(): void {
  attempted = true;
  stopWatching?.();
  const unsubscribe = useData.subscribe((state) => {
    if (state.connection !== 'online') return;
    attempted = false;
    unsubscribe();
    stopWatching = null;
  });
  stopWatching = unsubscribe;
  events.restart();
}

/** Shown instead of the app while this browser has no valid pairing token. */
export function PairGate() {
  const [value, setValue] = useState('');
  const [error, setError] = useState<string | null>(null);
  const [rejected, setRejected] = useState(() => attempted);
  const connection = useData((s) => s.connection);
  // Normally this screen is remounted when the daemon refuses the token, and the
  // initial state above already says so. This covers the case where it stays mounted.
  useEffect(() => {
    if (connection === 'unauthorized' && attempted) setRejected(true);
  }, [connection]);
  const ping = useAsync(() => api.ping(), []);
  const reachable = Boolean(ping.data);
  const unreachable = !ping.data && Boolean(ping.error);
  const reloadPing = ping.reload;

  // Keep knocking while the daemon is away, so the screen heals by itself.
  useEffect(() => {
    if (!unreachable || ping.loading) return;
    const timer = window.setTimeout(reloadPing, 5000);
    return () => window.clearTimeout(timer);
  }, [unreachable, ping.loading, reloadPing]);

  // The daemon accepts the stored token over HTTP, so the refusal came from a
  // socket that was too slow to authenticate. Try once more instead of asking to pair.
  const alreadyPaired = ping.data?.requiresAuth === false;
  useEffect(() => {
    if (!alreadyPaired || Date.now() - autoReconnectAt < 30_000) return;
    autoReconnectAt = Date.now();
    events.restart();
  }, [alreadyPaired]);

  const onSubmit = (event: FormEvent) => {
    event.preventDefault();
    const parsed = parsePairingInput(value);
    if (!parsed.ok) {
      setError(parsed.message);
      setRejected(false);
      return;
    }
    setToken(parsed.token);
    if (getToken() !== parsed.token) {
      setError('This browser blocks storage, so the token cannot be kept. Leave private browsing and try again.');
      return;
    }
    setValue('');
    setError(null);
    connectAfterSubmit();
  };

  return (
    <main className="dlg-gate">
      <div className="dlg-gate-card">
        <div className="splash-mark" aria-hidden="true">
          <i />
          <i />
          <i />
        </div>
        <h1 className="dlg-gate-title">This device is not paired</h1>

        {unreachable ? (
          <div className="dlg-gate-host" data-state="down" role="status">
            <TriangleAlert size={14} aria-hidden="true" />
            <span>Cannot reach {PRODUCT_NAME} on this address</span>
            <button type="button" className="btn sec sm" disabled={ping.loading} onClick={reloadPing}>
              <RefreshCw size={12} aria-hidden="true" />
              Retry
            </button>
          </div>
        ) : reachable ? (
          <div className="dlg-gate-host" data-state="up" role="status">
            <span className="dot" aria-hidden="true" />
            <span>
              {PRODUCT_NAME} on <strong>{ping.data?.hostName}</strong>
            </span>
          </div>
        ) : (
          <div className="dlg-gate-host" role="status">
            <span className="spinner" aria-hidden="true" />
            <span>Looking for {PRODUCT_NAME}...</span>
          </div>
        )}

        {alreadyPaired ? (
          <div className="dlg-gate-paired">
            <span>This browser already holds a valid token.</span>
            <button type="button" className="btn sm" onClick={() => events.restart()}>
              Reconnect
            </button>
          </div>
        ) : null}

        <ul className="dlg-gate-steps">
          <li>
            Open the pairing link shown on the Mac: Settings, Remote access, or <code>npm run pair</code> in the project
            folder.
          </li>
          <li>Or scan its QR code with the phone camera.</li>
          <li>Or paste the link or the token here.</li>
        </ul>

        <form className="dlg-gate-form" onSubmit={onSubmit} noValidate>
          <label className="sr-only" htmlFor="dlg-gate-input">
            Pairing link or token
          </label>
          <input
            id="dlg-gate-input"
            className="input mono"
            // Masked like a password: the link is one, and this screen may be shared or recorded.
            type="password"
            value={value}
            onChange={(event) => {
              setValue(event.target.value);
              setError(null);
              setRejected(false);
            }}
            placeholder="Pairing link or token"
            aria-invalid={error || rejected ? true : undefined}
            aria-describedby={error || rejected ? 'dlg-gate-error' : undefined}
            autoComplete="off"
            autoCapitalize="off"
            autoCorrect="off"
            spellCheck={false}
            data-1p-ignore
            data-lpignore="true"
          />
          <button type="submit" className="btn" disabled={!value.trim()}>
            Pair
          </button>
        </form>
        {error ? (
          <p className="dlg-gate-error" id="dlg-gate-error" role="alert">
            {error}
          </p>
        ) : rejected ? (
          <p className="dlg-gate-error" id="dlg-gate-error" role="alert">
            That token was not accepted. It may have been rotated: get a fresh link on the Mac.
          </p>
        ) : null}
      </div>
    </main>
  );
}
