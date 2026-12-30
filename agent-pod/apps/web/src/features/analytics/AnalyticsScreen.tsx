import { memo, useMemo, useState, type KeyboardEvent, type ReactNode } from 'react';
import { ArrowLeft, BarChart3, Info, PanelLeft, RefreshCw, Table2 } from 'lucide-react';
import type { Analytics, Id } from '@pod/protocol';
import { PhaseIndicator } from '../../components/PhaseIndicator.tsx';
import { selectSession } from '../../lib/actions.ts';
import { api } from '../../lib/api.ts';
import { formatCost, formatTokens } from '../../lib/format.ts';
import { useAsync } from '../../lib/hooks.ts';
import { modelLabel } from '../../lib/models.ts';
import { useData } from '../../state/store.ts';
import { ui, useUi } from '../../state/ui.ts';
import { exactCost, exactTokens, heatLevel, hourLabel, peakHour, sharePercent, type Measure } from './chart.ts';
import { DailyChart, DailyTable } from './DailyChart.tsx';
import './analytics.css';

export interface AnalyticsScreenProps {
  variant: 'desktop' | 'phone';
  /** Desktop only: back to the sessions. */
  onBack?(): void;
}

const RANGES = [7, 14, 30] as const;
type Range = (typeof RANGES)[number];

const MEASURES: readonly { id: Measure; label: string }[] = [
  { id: 'tokens', label: 'Tokens' },
  { id: 'cost', label: 'Cost' },
];

// The phone unmounts this screen when another tab is shown. Remember the choices for the visit.
let rememberedRange: Range = 14;
let rememberedMeasure: Measure = 'tokens';

function hasUsage(analytics: Analytics): boolean {
  const { totals } = analytics;
  return totals.sessions > 0 || totals.turns > 0 || totals.tokens > 0 || totals.costUsd > 0;
}

/** Usage over the last days. The desktop main area and the phone's third tab both render it. */
export function AnalyticsScreen({ variant, onBack }: AnalyticsScreenProps) {
  const [range, setRangeState] = useState<Range>(rememberedRange);
  const [measure, setMeasureState] = useState<Measure>(rememberedMeasure);
  const sidebarCollapsed = useUi((s) => s.sidebarCollapsed);
  const { data: analytics, error, loading, reload } = useAsync(() => api.analytics(range), [range]);

  const setRange = (next: Range) => {
    rememberedRange = next;
    setRangeState(next);
  };
  const setMeasure = (next: Measure) => {
    rememberedMeasure = next;
    setMeasureState(next);
  };

  const controls = (
    <div className="an-controls">
      <div className="segmented an-seg an-seg-num" role="radiogroup" aria-label="Range">
        {RANGES.map((days) => (
          <button
            key={days}
            type="button"
            role="radio"
            aria-checked={range === days}
            aria-label={`Last ${days} days`}
            className={range === days ? 'active' : undefined}
            onClick={() => setRange(days)}
          >
            {days}d
          </button>
        ))}
      </div>
      <div className="segmented an-seg" role="radiogroup" aria-label="Measure">
        {MEASURES.map((option) => (
          <button
            key={option.id}
            type="button"
            role="radio"
            aria-checked={measure === option.id}
            className={measure === option.id ? 'active' : undefined}
            onClick={() => setMeasure(option.id)}
          >
            {option.label}
          </button>
        ))}
      </div>
      <button type="button" className="icon-btn an-refresh" aria-label="Refresh" title="Refresh" onClick={reload} disabled={loading}>
        {loading ? <span className="spinner" /> : <RefreshCw size={15} />}
      </button>
    </div>
  );

  // The response for the previous range stays on screen, dimmed, until the new one arrives.
  const stale = Boolean(analytics) && (loading || analytics?.rangeDays !== range);

  return (
    <section className={`an-view an-${variant}`} data-measure={measure} aria-label="Analytics">
      {variant === 'desktop' ? (
        <header className={`an-top drag-region${sidebarCollapsed ? ' an-top-edge' : ''}`}>
          {sidebarCollapsed ? (
            <button type="button" className="icon-btn" aria-label="Show sidebar" onClick={() => ui().toggleSidebar()}>
              <PanelLeft size={16} />
            </button>
          ) : null}
          {onBack ? (
            <button type="button" className="btn ghost an-back" onClick={onBack}>
              <ArrowLeft size={14} />
              Sessions
            </button>
          ) : null}
          <h1 className="an-title truncate">Analytics</h1>
          {controls}
        </header>
      ) : (
        <div className="an-phone-bar">{controls}</div>
      )}

      <div className="an-scroll">
        <div className="an-body">
          {error ? (
            <div className="an-error" role="alert">
              <span>Could not load usage: {error}</span>
              <button type="button" className="btn sec sm" onClick={reload}>
                Retry
              </button>
            </div>
          ) : null}

          {!analytics ? (
            loading ? (
              <div className="an-state" role="status">
                <span className="spinner" />
                Loading usage...
              </div>
            ) : null
          ) : !hasUsage(analytics) ? (
            <div className="an-state">
              <BarChart3 aria-hidden="true" />
              <div className="an-state-title">No usage recorded yet</div>
              <div>
                Nothing in the last {analytics.rangeDays} days. Numbers appear here once an agent finishes a turn.
              </div>
            </div>
          ) : (
            <div className={`an-content${stale ? ' an-stale' : ''}`}>
              <Report analytics={analytics} measure={measure} />
            </div>
          )}
        </div>
      </div>
    </section>
  );
}

// ---------------------------------------------------------------------------
// The report
// ---------------------------------------------------------------------------

const Report = memo(function Report({ analytics, measure }: { analytics: Analytics; measure: Measure }) {
  const [asTable, setAsTable] = useState(false);
  const { totals } = analytics;
  const pick = (row: { tokens: number; costUsd: number }) => (measure === 'cost' ? row.costUsd : row.tokens);

  const projects = useMemo(
    () => [...analytics.byProject].sort((a, b) => pick(b) - pick(a)),
    // eslint-disable-next-line react-hooks/exhaustive-deps
    [analytics.byProject, measure],
  );
  const models = useMemo(
    () => [...analytics.byModel].sort((a, b) => pick(b) - pick(a)),
    // eslint-disable-next-line react-hooks/exhaustive-deps
    [analytics.byModel, measure],
  );
  const projectMax = Math.max(0, ...projects.map(pick));
  const modelMax = Math.max(0, ...models.map(pick));

  return (
    <>
      <div className="an-tiles">
        <Tile label="Sessions" value={String(totals.sessions)} />
        <Tile label="Agent turns" value={totals.turns.toLocaleString('en-US')} />
        <Tile label="Tokens" value={formatTokens(totals.tokens)} title={exactTokens(totals.tokens)} />
        <Tile label="Estimated cost" value={formatCost(totals.costUsd)} title={exactCost(totals.costUsd)} />
        <Tile label="Active days" value={String(totals.activeDays)} suffix={`of ${analytics.rangeDays}`} />
      </div>

      <p className="an-note">
        <Info size={13} aria-hidden="true" />
        <span>Cost is Claude Code's own client-side estimate, not a bill.</span>
      </p>

      <Card
        title={measure === 'cost' ? 'Estimated cost per day' : 'Tokens per day'}
        action={
          <button
            type="button"
            className="icon-btn sm an-card-btn"
            aria-pressed={asTable}
            aria-label={asTable ? 'Show as chart' : 'Show as table'}
            title={asTable ? 'Show as chart' : 'Show as table'}
            onClick={() => setAsTable((value) => !value)}
          >
            {asTable ? <BarChart3 size={14} /> : <Table2 size={14} />}
          </button>
        }
      >
        {asTable ? <DailyTable days={analytics.days} /> : <DailyChart days={analytics.days} measure={measure} />}
      </Card>

      <div className="an-pair">
        <Card title="Activity by hour of day">
          <HourStrip byHour={analytics.byHour} />
        </Card>

        <Card title="By model">
          {models.length ? (
            <div className="an-rank an-rank-model" role="table" aria-label="Usage by model">
              <div className="an-rank-head" role="row">
                <span role="columnheader">Model</span>
                <span role="columnheader">Turns</span>
                <span role="columnheader">Tokens</span>
                <span role="columnheader">Cost</span>
              </div>
              {models.map((row) => (
                <div key={row.model} className="an-rank-row" role="row">
                  <span className="an-rank-name truncate" role="cell" title={row.model}>
                    {modelLabel(row.model)}
                  </span>
                  <span role="cell">{row.turns}</span>
                  <span role="cell" title={exactTokens(row.tokens)}>
                    {formatTokens(row.tokens)}
                  </span>
                  <span role="cell" title={exactCost(row.costUsd)}>
                    {formatCost(row.costUsd)}
                  </span>
                  <Bar value={pick(row)} max={modelMax} />
                </div>
              ))}
            </div>
          ) : (
            <div className="an-none">No model usage in this range</div>
          )}
        </Card>
      </div>

      <Card title="By project">
        {projects.length ? (
          <div className="an-rank an-rank-project" role="table" aria-label="Usage by project">
            <div className="an-rank-head" role="row">
              <span role="columnheader">Project</span>
              <span role="columnheader" className="an-wide">
                Sessions
              </span>
              <span role="columnheader" className="an-wide">
                Turns
              </span>
              <span role="columnheader">Tokens</span>
              <span role="columnheader">Cost</span>
            </div>
            {projects.map((row) => (
              <div key={row.projectId} className="an-rank-row" role="row">
                <span className="an-rank-name truncate" role="cell" title={row.name}>
                  {row.name}
                </span>
                <span role="cell" className="an-wide">
                  {row.sessions}
                </span>
                <span role="cell" className="an-wide">
                  {row.turns}
                </span>
                <span role="cell" title={exactTokens(row.tokens)}>
                  {formatTokens(row.tokens)}
                </span>
                <span role="cell" title={exactCost(row.costUsd)}>
                  {formatCost(row.costUsd)}
                </span>
                <Bar value={pick(row)} max={projectMax} />
              </div>
            ))}
          </div>
        ) : (
          <div className="an-none">No project usage in this range</div>
        )}
      </Card>

      <Card title="Top sessions">
        {analytics.topSessions.length ? (
          <div className="an-top-list">
            {analytics.topSessions.map((row) => (
              <TopSession key={row.sessionId} {...row} />
            ))}
          </div>
        ) : (
          <div className="an-none">No sessions with recorded usage in this range</div>
        )}
      </Card>
    </>
  );
});

function Tile({ label, value, suffix, title }: { label: string; value: string; suffix?: string; title?: string }) {
  return (
    <div className="an-tile" title={title}>
      <div className="an-tile-label">{label}</div>
      <div className="an-tile-value">
        {value}
        {suffix ? <span className="an-tile-suffix">{suffix}</span> : null}
      </div>
    </div>
  );
}

function Card({ title, action, children }: { title: string; action?: ReactNode; children: ReactNode }) {
  return (
    <section className="card an-card" aria-label={title}>
      <div className="an-card-head">
        <h2 className="an-card-title">{title}</h2>
        {action}
      </div>
      {children}
    </section>
  );
}

/** A thin bar on a shared baseline, proportional to the largest row. */
function Bar({ value, max }: { value: number; max: number }) {
  return (
    <span className="an-rank-bar" aria-hidden="true">
      <i style={{ width: `${sharePercent(value, max)}%` }} />
    </span>
  );
}

interface TopSessionProps {
  sessionId: Id;
  title: string;
  projectName: string;
  turns: number;
  costUsd: number;
}

function TopSession({ sessionId, title, projectName, turns, costUsd }: TopSessionProps) {
  const phase = useData((s) => s.sessions[sessionId]?.phase);
  return (
    <button type="button" className="an-top-row" onClick={() => selectSession(sessionId)} disabled={!phase}>
      <span className="an-top-mark">{phase ? <PhaseIndicator phase={phase} size={7} /> : null}</span>
      <span className="an-top-text">
        <span className="an-top-title truncate">{title}</span>
        <span className="an-top-project truncate">{projectName}</span>
      </span>
      <span className="an-top-num">{turns === 1 ? '1 turn' : `${turns} turns`}</span>
      <span className="an-top-num an-top-cost" title={exactCost(costUsd)}>
        {formatCost(costUsd)}
      </span>
    </button>
  );
}

/** Agent turns by hour of the day, as 24 cells of one hue: more turns, more color. */
function HourStrip({ byHour }: { byHour: number[] }) {
  const [active, setActive] = useState<number | null>(null);
  const hours = useMemo(() => Array.from({ length: 24 }, (_, hour) => byHour[hour] ?? 0), [byHour]);
  const max = Math.max(0, ...hours);
  const peak = peakHour(hours);
  const turns = (count: number) => (count === 1 ? '1 turn' : `${count} turns`);

  const onKeyDown = (event: KeyboardEvent) => {
    let next: number | null | undefined;
    if (event.key === 'ArrowLeft') next = active === null ? 23 : Math.max(0, active - 1);
    else if (event.key === 'ArrowRight') next = active === null ? 0 : Math.min(23, active + 1);
    else if (event.key === 'Home') next = 0;
    else if (event.key === 'End') next = 23;
    else if (event.key === 'Escape' && active !== null) next = null;
    if (next === undefined) return;
    event.preventDefault();
    setActive(next);
  };

  const readout =
    active !== null
      ? `${hourLabel(active)} to ${hourLabel((active + 1) % 24)} · ${turns(hours[active] ?? 0)}`
      : peak === -1
        ? 'No turns in this range'
        : `Busiest at ${hourLabel(peak)} · ${turns(hours[peak] ?? 0)}`;

  return (
    <div className="an-hours">
      <div
        className="an-hour-cells"
        tabIndex={0}
        role="group"
        aria-label="Agent turns by hour of day. Use the left and right arrow keys to read each hour."
        onKeyDown={onKeyDown}
        onBlur={() => setActive(null)}
        onPointerLeave={(event) => {
          if (event.pointerType === 'mouse') setActive(null);
        }}
      >
        {hours.map((count, hour) => (
          <span
            key={hour}
            className={`an-hour${active === hour ? ' an-hour-on' : ''}`}
            onPointerEnter={() => setActive(hour)}
            onPointerDown={() => setActive(hour)}
          >
            <i style={{ opacity: heatLevel(count, max) }} />
          </span>
        ))}
      </div>
      <div className="an-hour-axis" aria-hidden="true">
        <span style={{ gridColumn: '1 / span 4' }}>00</span>
        <span style={{ gridColumn: '7 / span 4' }}>06</span>
        <span style={{ gridColumn: '13 / span 4' }}>12</span>
        <span style={{ gridColumn: '19 / span 4' }}>18</span>
        <span style={{ gridColumn: '23 / span 2', textAlign: 'right' }}>23</span>
      </div>
      <div className="an-hour-readout" role="status">
        {readout}
      </div>
      <div className="an-hour-scale" aria-hidden="true">
        <span>Fewer</span>
        <i style={{ opacity: 0.16 }} />
        <i style={{ opacity: 0.44 }} />
        <i style={{ opacity: 0.72 }} />
        <i style={{ opacity: 1 }} />
        <span>More turns</span>
      </div>
    </div>
  );
}
