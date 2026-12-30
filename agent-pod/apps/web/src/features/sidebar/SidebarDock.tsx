import { Play, Settings } from 'lucide-react';
import { EngineMark } from '../../components/EngineMark.tsx';
import { hotkeyLabel, useNow } from '../../lib/hooks.ts';
import { useData } from '../../state/store.ts';
import { ui } from '../../state/ui.ts';
import { launchAntigravity } from '../antigravity/actions.ts';
import { remoteAccessLabel, resetsIn, usageMeters, type UsageTone } from './helpers.ts';

function agQuotaTone(usedPercent: number): UsageTone {
  if (usedPercent >= 98) return 'full';
  if (usedPercent >= 80) return 'warn';
  return 'normal';
}

/** The compact status block under the list: connection, Claude Code, Antigravity, usage, remote access. */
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
  const agQuotas = antigravity?.quotas ?? [];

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
          {agQuotas.map((bucket) => {
            const resets = resetsIn(bucket.resetsAt, now);
            const tone = agQuotaTone(bucket.usedPercent);
            const hint = `${bucket.label}: ${bucket.usedPercent}% used (${bucket.remainingPercent}% remaining)`;
            return (
              <div key={bucket.id} className="sb-dock-usage" data-tone={tone} title={hint}>
                <div className="sb-dock-row">
                  <span className="sb-dock-window">{bucket.label}</span>
                  <span className="sb-dock-num sb-dock-percent">{bucket.usedPercent}%</span>
                  {resets ? <span className="truncate sb-dock-end">{resets}</span> : null}
                </div>
                <div
                  className="sb-meter"
                  role="meter"
                  aria-label={hint}
                  aria-valuemin={0}
                  aria-valuemax={100}
                  aria-valuenow={bucket.usedPercent}
                >
                  <i style={{ width: `${bucket.usedPercent}%` }} />
                </div>
              </div>
            );
          })}
        </>
      ) : null}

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
