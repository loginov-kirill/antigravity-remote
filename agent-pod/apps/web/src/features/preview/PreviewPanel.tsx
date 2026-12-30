import { memo, useCallback, useEffect, useMemo, useRef, useState, type CSSProperties, type FormEvent } from 'react';
import clsx from 'clsx';
import { ExternalLink, Globe, RefreshCw, RotateCw, X } from 'lucide-react';
import type { Id, ListeningPort } from '@pod/protocol';
import { api } from '../../lib/api.ts';
import { useAsync } from '../../lib/hooks.ts';
import { data } from '../../state/store.ts';
import { ui, useUi } from '../../state/ui.ts';
import {
  isBlockedMixedContent,
  isLocalOnly,
  isLoopbackHost,
  normalizePreviewUrl,
  portOfUrl,
  previewUrlForPort,
  sortPorts,
} from './url.ts';
import './preview.css';

/**
 * Enough for an ordinary dev app (scripts, forms, storage, popups, dialogs,
 * downloads) while keeping the frame from navigating the Pod window itself.
 */
const FRAME_SANDBOX = 'allow-scripts allow-forms allow-same-origin allow-popups allow-modals allow-downloads';

const OWN_TINT = { '--tint': 'var(--pod-completed)' } as CSSProperties;

function pageHostname(): string {
  return window.location.hostname;
}

interface PortChipProps {
  entry: ListeningPort;
  own: boolean;
  active: boolean;
  onPick(port: number): void;
}

const PortChip = memo(function PortChip({ entry, own, active, onPick }: PortChipProps) {
  return (
    <button
      type="button"
      className={clsx('chip pv-chip', active && 'active')}
      title={`${entry.process} on port ${entry.port}${own ? ', started in this workspace' : ''}`}
      aria-pressed={active}
      onClick={() => onPick(entry.port)}
    >
      {own ? <span className="dot pv-own-dot" aria-hidden="true" /> : null}
      <span className="mono">{entry.port}</span>
      <span className="pv-chip-process truncate">{entry.process}</span>
    </button>
  );
});

interface PortRowProps {
  entry: ListeningPort;
  own: boolean;
  /** The page is opened from another device and this server only listens on the Mac itself. */
  unreachable: boolean;
  onPick(port: number): void;
}

const PortRow = memo(function PortRow({ entry, own, unreachable, onPick }: PortRowProps) {
  return (
    <li>
      <button type="button" className="pv-port" onClick={() => onPick(entry.port)}>
        <span className="pv-port-number mono">{entry.port}</span>
        <span className="pv-port-process truncate">{entry.process}</span>
        {unreachable ? <span className="pv-port-note">localhost only</span> : null}
        {own ? (
          <span className="tint-pill" style={OWN_TINT}>
            This workspace
          </span>
        ) : null}
      </button>
    </li>
  );
});

function PreviewPanelInner({ workspaceId }: { workspaceId: Id }) {
  const url = useUi((s) => s.previewUrl[workspaceId] ?? '');
  const [draft, setDraft] = useState(url);
  const [reloads, setReloads] = useState(0);
  const [loading, setLoading] = useState(url !== '');
  const rootRef = useRef<HTMLDivElement>(null);
  const ports = useAsync(() => api.ports(), []);
  const reloadPorts = ports.reload;

  // The address bar follows the loaded address, e.g. after a port was picked.
  useEffect(() => {
    setDraft(url);
  }, [url]);

  // Refresh the port list whenever the panel comes back into view: after the
  // phone wakes up, or after a host that keeps the panel mounted shows it again.
  useEffect(() => {
    const onVisible = () => {
      if (document.visibilityState === 'visible') reloadPorts();
    };
    document.addEventListener('visibilitychange', onVisible);
    const node = rootRef.current;
    let seen = true;
    const observer = node
      ? new IntersectionObserver((entries) => {
          const visible = entries.some((entry) => entry.isIntersecting);
          if (visible && !seen) reloadPorts();
          seen = visible;
        })
      : null;
    if (node && observer) observer.observe(node);
    return () => {
      document.removeEventListener('visibilitychange', onVisible);
      observer?.disconnect();
    };
  }, [reloadPorts]);

  const ownPort = window.location.port ? Number(window.location.port) : null;
  const listed = useMemo(
    () => sortPorts(ports.data ?? [], workspaceId, ownPort),
    [ports.data, workspaceId, ownPort],
  );
  const remotePage = !isLoopbackHost(pageHostname());
  const currentPort = url ? portOfUrl(url) : null;
  const currentEntry = currentPort === null ? undefined : listed.find((entry) => entry.port === currentPort);

  const load = useCallback(
    (next: string) => {
      ui().setPreviewUrl(workspaceId, next);
      setReloads((n) => n + 1);
      setLoading(next !== '');
    },
    [workspaceId],
  );

  const pickPort = useCallback((port: number) => load(previewUrlForPort(pageHostname(), port)), [load]);

  const submit = (event: FormEvent) => {
    event.preventDefault();
    if (!draft.trim()) {
      load('');
      return;
    }
    const next = normalizePreviewUrl(draft, pageHostname());
    if (!next) {
      data().toast('error', 'That is not an address the preview can load');
      return;
    }
    setDraft(next);
    load(next);
  };

  const reloadFrame = () => {
    if (!url) return;
    setReloads((n) => n + 1);
    setLoading(true);
  };

  const hint = (
    <p className="pv-hint">
      Previews load from <span className="mono">{pageHostname() || 'this host'}</span>, the address this page was
      opened on. A dev server bound only to localhost is reachable from a phone only if it listens on all interfaces,
      for example with <span className="mono">--host 0.0.0.0</span>.
    </p>
  );

  return (
    <div className="pv-root" ref={rootRef}>
      <form className="pv-bar" onSubmit={submit}>
        <button
          type="button"
          className="icon-btn sm"
          aria-label="Reload preview"
          title="Reload"
          disabled={!url}
          onClick={reloadFrame}
        >
          <RotateCw size={14} className={clsx(loading && url && 'pv-spin')} />
        </button>
        <input
          className="pv-address mono"
          type="text"
          inputMode="url"
          enterKeyHint="go"
          value={draft}
          placeholder="Port or address, for example 5173"
          aria-label="Preview address"
          spellCheck={false}
          autoCapitalize="off"
          autoCorrect="off"
          autoComplete="off"
          onChange={(event) => setDraft(event.target.value)}
          onFocus={(event) => event.currentTarget.select()}
        />
        {url ? (
          <>
            <a
              className="icon-btn sm"
              href={url}
              target="_blank"
              rel="noopener noreferrer"
              aria-label="Open in browser"
              title="Open in browser"
            >
              <ExternalLink size={14} />
            </a>
            <button
              type="button"
              className="icon-btn sm"
              aria-label="Close preview"
              title="Close preview"
              onClick={() => load('')}
            >
              <X size={14} />
            </button>
          </>
        ) : null}
      </form>

      {url ? (
        <div className="pv-strip">
          <div className="pv-chips">
            {listed.length === 0 ? (
              <span className="pv-strip-empty">{ports.loading ? 'Looking for ports...' : 'No listening ports'}</span>
            ) : (
              listed.map((entry) => (
                <PortChip
                  key={`${entry.port}:${entry.pid}`}
                  entry={entry}
                  own={entry.workspaceId === workspaceId}
                  active={entry.port === currentPort}
                  onPick={pickPort}
                />
              ))
            )}
          </div>
          <button
            type="button"
            className="icon-btn sm"
            aria-label="Refresh ports"
            title="Refresh ports"
            disabled={ports.loading}
            onClick={reloadPorts}
          >
            <RefreshCw size={13} className={clsx(ports.loading && 'pv-spin')} />
          </button>
        </div>
      ) : null}

      {url && isBlockedMixedContent(window.location.protocol, url) ? (
        <div className="pv-warn" role="alert">
          This page is served over HTTPS, so the browser blocks a plain HTTP preview inside it. Use Open in browser.
        </div>
      ) : url && remotePage && currentEntry && isLocalOnly(currentEntry.address) ? (
        <div className="pv-warn" role="alert">
          Port {currentEntry.port} listens on localhost only, so it cannot load on this device. Restart the dev server
          on all interfaces, for example with <span className="mono">--host 0.0.0.0</span>.
        </div>
      ) : null}

      <div className="pv-stage">
        {url ? (
          <iframe
            key={`${url}\u0000${reloads}`}
            className="pv-frame"
            src={url}
            title="Preview"
            sandbox={FRAME_SANDBOX}
            allow="fullscreen; clipboard-write"
            referrerPolicy="no-referrer"
            onLoad={() => setLoading(false)}
          />
        ) : (
          <div className="pv-start">
            <div className="pv-start-head">
              <span className="pv-title">Listening ports</span>
              <button
                type="button"
                className="icon-btn sm"
                aria-label="Refresh ports"
                title="Refresh ports"
                disabled={ports.loading}
                onClick={reloadPorts}
              >
                <RefreshCw size={13} className={clsx(ports.loading && 'pv-spin')} />
              </button>
            </div>
            {listed.length > 0 ? (
              <ul className="pv-ports">
                {listed.map((entry) => (
                  <PortRow
                    key={`${entry.port}:${entry.pid}`}
                    entry={entry}
                    own={entry.workspaceId === workspaceId}
                    unreachable={remotePage && isLocalOnly(entry.address)}
                    onPick={pickPort}
                  />
                ))}
              </ul>
            ) : ports.error ? (
              <div className="empty-state pv-empty">
                <div>Could not read the listening ports</div>
                <div className="pv-muted">{ports.error}</div>
              </div>
            ) : ports.loading && !ports.data ? (
              <div className="empty-state pv-empty" role="status">
                <span className="spinner" />
                Looking for ports
              </div>
            ) : (
              <div className="empty-state pv-empty">
                <Globe aria-hidden="true" />
                <div>Nothing is listening. Start a dev server in the terminal or ask the agent to.</div>
              </div>
            )}
            {hint}
          </div>
        )}
      </div>
    </div>
  );
}

/**
 * Look at a dev server an agent started: pick a listening port or type an
 * address, and the page loads in a frame. Fills its parent.
 */
export function PreviewPanel(props: { workspaceId: Id }) {
  // The address and the frame belong to one workspace. A different one starts clean.
  return <PreviewPanelInner key={props.workspaceId} workspaceId={props.workspaceId} />;
}
