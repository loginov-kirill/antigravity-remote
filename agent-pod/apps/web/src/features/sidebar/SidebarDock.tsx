import { Play, Settings } from 'lucide-react';
import { EngineMark } from '../../components/EngineMark.tsx';
import { hotkeyLabel, useNow } from '../../lib/hooks.ts';
import { useData } from '../../state/store.ts';
import { ui } from '../../state/ui.ts';
import { launchAntigravity } from '../antigravity/actions.ts';
import { quotaRows, remoteAccessLabel, usageMeters, type UsageRow } from './helpers.ts';

/** One pool per line: its name, then the five-hour and the weekly window next to each other. */
function LimitRow({ label, meters }: UsageRow) {
  return (
    <div className="sb-limit">
      <span className="truncate">{label}</span>
      {meters.map((meter) => {
        const hint = `${meter.hint}: ${meter.percent}% used${meter.left ? `, resets in ${meter.left}` : ''}`;
        return (
          <div key={meter.label} className="sb-limit-cell" data-tone={meter.tone} title={hint}>
            <div className="sb-limit-text">
              {meter.label ? <span className="sb-limit-window">{meter.label}</span> : null}
              <span className="sb-dock-num sb-limit-percent">{meter.percent}%</span>
              {meter.left ? <span className="sb-limit-left">{meter.left}</span> : null}
            </div>
            <div
              className="sb-meter"
              role="meter"
              aria-label={hint}
              aria-valuemin={0}
              aria-valuemax={100}
              aria-valuenow={meter.percent}
            >
              <i style={{ width: `${meter.percent}%` }} />
            </div>
          </div>
        );
      })}
    </div>
  );
}

/** The compact status block under the list: connection, remote access, Claude Code and Antigravity with their limits. */
export function SidebarDock() {
  const online = useData((s) => s.connection === 'online');
  const claude = useData((s) => s.host?.claude);
  const antigravity = useData((s) => s.host?.antigravity);
  const agMirror = useData((s) => s.settings.antigravityMirror);
  const remote = useData((s) => s.host?.remote);
  const platform = useData((s) => s.host?.platform);
  const rateLimit = useData((s) => s.account?.rateLimit);
  const now = useNow(60_000);

  const meters = usageMeters(rateLimit, now);
  const access = remoteAccessLabel(remote, platform);
  const runningAgClients = antigravity?.clients?.filter((c) => c.running).length ?? (antigravity?.running ? 1 : 0);

  return (
    <div className="sb-dock">
      <div className="sb-dock-row">
        <span className={`dot${online ? '' : ' pulse'}`} data-phase={online ? 'completed' : 'waiting'} />
        <span className="truncate" role="status">
          {online ? 'Connected' : 'Reconnecting'}
        </span>
        <button
          type="button"
          className="sb-dock-remote sb-dock-end"
          title={`Remote access: ${access.text}. Pair a phone`}
          onClick={() => ui().openDialog({ kind: 'pairing' })}
        >
          {access.on ? <span className="tint-pill sb-pill sb-pill-on">{access.text}</span> : access.text}
        </button>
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
          <>
            <EngineMark engine="claude" decorative />
            <span className="truncate">
              Claude Code{claude.version ? <span className="sb-dock-num"> {claude.version}</span> : null}
            </span>
          </>
        ) : (
          <span className="truncate sb-dock-warn">Claude Code not found</span>
        )}
      </div>

      {meters.length ? <LimitRow label="Usage" meters={meters} /> : null}

      {agMirror && antigravity?.found ? (
        <>
          <div className="sb-dock-row sb-dock-ag">
            <EngineMark engine="antigravity" decorative />
            <span className="truncate">Antigravity</span>
            {antigravity.running ? (
              <span className="tint-pill sb-pill sb-pill-on sb-dock-end">
                {runningAgClients > 1 ? `${runningAgClients} clients` : 'Live'}
              </span>
            ) : (
              <button
                type="button"
                className="sb-dock-launch sb-dock-end"
                title={antigravity.problem ?? 'Start the Antigravity desktop app'}
                onClick={() => void launchAntigravity()}
              >
                <Play size={10} aria-hidden="true" />
                Launch
              </button>
            )}
          </div>
          {quotaRows(antigravity.quotas, now).map((row) => (
            <LimitRow key={row.label} {...row} />
          ))}
        </>
      ) : null}
    </div>
  );
}
