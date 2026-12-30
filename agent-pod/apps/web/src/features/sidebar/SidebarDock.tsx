import { Settings } from 'lucide-react';
import { hotkeyLabel, useNow } from '../../lib/hooks.ts';
import { useData } from '../../state/store.ts';
import { ui } from '../../state/ui.ts';
import { remoteAccessLabel, usageMeters } from './helpers.ts';

/** The compact status block under the list: connection, Claude Code, usage, remote access. */
export function SidebarDock() {
  const online = useData((s) => s.connection === 'online');
  const claude = useData((s) => s.host?.claude);
  const remote = useData((s) => s.host?.remote);
  const platform = useData((s) => s.host?.platform);
  const rateLimit = useData((s) => s.account?.rateLimit);
  const now = useNow(60_000);

  const meters = usageMeters(rateLimit, now);
  const access = remoteAccessLabel(remote, platform);

  return (
    <div className="sb-dock">
      <div className="sb-dock-row">
        <span className={`dot${online ? '' : ' pulse'}`} data-phase={online ? 'completed' : 'waiting'} />
        <span className="truncate" role="status">
          {online ? 'Connected' : 'Reconnecting'}
        </span>
        <button
          type="button"
          className="icon-btn sm sb-dock-gear"
          title={`Settings (${hotkeyLabel('mod+,')})`}
          aria-label="Settings"
          onClick={() => ui().openDialog({ kind: 'settings' })}
        >
          <Settings size={14} />
        </button>
      </div>

      <div className="sb-dock-row">
        {claude?.found ? (
          <span className="truncate">
            Claude Code{claude.version ? <span className="sb-dock-num"> {claude.version}</span> : null}
          </span>
        ) : (
          <span className="truncate sb-dock-warn">Claude Code not found</span>
        )}
      </div>

      {meters.map((meter) => (
        <div key={meter.label} className="sb-dock-usage" data-tone={meter.tone} title={meter.hint}>
          <div className="sb-dock-row">
            <span className="sb-dock-window">{meter.label}</span>
            <span className="sb-dock-num sb-dock-percent">{meter.percent}%</span>
            {meter.resets ? <span className="truncate sb-dock-end">{meter.resets}</span> : null}
          </div>
          <div
            className="sb-meter"
            role="meter"
            aria-label={meter.hint}
            aria-valuemin={0}
            aria-valuemax={100}
            aria-valuenow={meter.percent}
          >
            <i style={{ width: `${meter.percent}%` }} />
          </div>
        </div>
      ))}

      <button
        type="button"
        className="sb-dock-row sb-dock-remote"
        title="Pair a phone"
        onClick={() => ui().openDialog({ kind: 'pairing' })}
      >
        <span className="truncate">Remote access</span>
        {access.on ? (
          <span className="tint-pill sb-pill sb-pill-on sb-dock-end">{access.text}</span>
        ) : (
          <span className="truncate sb-dock-end">{access.text}</span>
        )}
      </button>
    </div>
  );
}
