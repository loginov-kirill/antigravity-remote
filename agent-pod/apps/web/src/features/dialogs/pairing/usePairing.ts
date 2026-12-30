import { useCallback, useEffect, useRef, useState } from 'react';
import type { PairingInfo } from '@pod/protocol';
import { guard } from '../../../lib/actions.ts';
import { api, describeError } from '../../../lib/api.ts';
import { setToken } from '../../../lib/token.ts';
import { events } from '../../../lib/ws.ts';
import { data, useData } from '../../../state/store.ts';
import { tokenFromPairing } from '../logic/pairing.ts';

export interface PairingState {
  info: PairingInfo | null;
  loading: boolean;
  error: string | null;
  rotating: boolean;
  reload(): void;
  /** Mint a new token and move this browser onto it. Resolves true when done. */
  rotate(): Promise<boolean>;
}

/**
 * The pairing links and QR code. They are refetched whenever the set of
 * addresses that reach the daemon changes, e.g. after remote access is
 * switched on. The result holds the secret token: keep it in component
 * state only, never in the store or in storage.
 */
export function usePairing(): PairingState {
  // A primitive, so the selector is stable: the addresses that currently reach the daemon.
  const addresses = useData((s) => (s.host ? s.host.remote.urls.map((u) => u.url).join('|') : ''));
  const [info, setInfo] = useState<PairingInfo | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [rotating, setRotating] = useState(false);
  const [tick, setTick] = useState(0);
  const seq = useRef(0);

  useEffect(() => {
    const mine = ++seq.current;
    setLoading(true);
    api.pairing
      .get()
      .then((result) => {
        if (mine !== seq.current) return;
        setInfo(result);
        setError(null);
        setLoading(false);
      })
      .catch((err: unknown) => {
        if (mine !== seq.current) return;
        setError(describeError(err));
        setLoading(false);
      });
  }, [addresses, tick]);

  const reload = useCallback(() => setTick((t) => t + 1), []);

  const rotate = useCallback(async () => {
    setRotating(true);
    const next = await guard(api.pairing.rotate(), 'Could not rotate the token');
    if (!next) {
      setRotating(false);
      return false;
    }
    // The old token died with the request above. Adopt the new one before anything else
    // talks to the daemon, then reconnect the event stream with it.
    const token = tokenFromPairing(next);
    if (token) {
      setToken(token);
    } else {
      data().toast('error', 'Token rotated, but the new one could not be read. Pair this browser again.');
    }
    events.restart();
    // Drop any answer still in flight: it would carry the dead token.
    seq.current += 1;
    setInfo(next);
    setError(null);
    setLoading(false);
    setRotating(false);
    if (token) data().toast('success', 'Token rotated. Every other device has to pair again.');
    return Boolean(token);
  }, []);

  return { info, loading, error, rotating, reload, rotate };
}
