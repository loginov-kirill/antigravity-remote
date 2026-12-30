import { useEffect, useLayoutEffect, useMemo, useRef, useState, type KeyboardEvent, type PointerEvent } from 'react';
import type { AnalyticsDay } from '@pod/protocol';
import { formatCost, formatTokens } from '../../lib/format.ts';
import {
  axisCost,
  axisTokens,
  barHeight,
  barLayout,
  barPath,
  dayTokens,
  dayValue,
  exactValue,
  indexAt,
  labelIndexes,
  longDate,
  niceScale,
  shortDate,
  type Measure,
} from './chart.ts';

/** Width of an element, kept current. Zero until it has been measured. */
export function useElementWidth<T extends HTMLElement>(): [React.RefObject<T | null>, number] {
  const ref = useRef<T>(null);
  const [width, setWidth] = useState(0);
  useEffect(() => {
    const node = ref.current;
    if (!node) return;
    setWidth(node.clientWidth);
    if (typeof ResizeObserver === 'undefined') return;
    const observer = new ResizeObserver((entries) => {
      const entry = entries[0];
      if (entry) setWidth(Math.round(entry.contentRect.width));
    });
    observer.observe(node);
    return () => observer.disconnect();
  }, []);
  return [ref, width];
}

const MARGIN = { top: 12, right: 10, bottom: 24, left: 46 };
/** Approximate width of one mono character of an axis label, for collision checks. */
const AXIS_CHAR = 6.4;

export interface DailyChartProps {
  days: AnalyticsDay[];
  measure: Measure;
  height?: number;
}

/**
 * One bar per day for the chosen measure. Plain SVG sized to its container.
 * Hover, tap or the arrow keys pick a day; the exact figures show in a
 * tooltip above the bar.
 */
export function DailyChart({ days, measure, height = 208 }: DailyChartProps) {
  const [wrapRef, width] = useElementWidth<HTMLDivElement>();
  const tipRef = useRef<HTMLDivElement>(null);
  const [active, setActive] = useState<number | null>(null);

  const values = useMemo(() => days.map((day) => dayValue(day, measure)), [days, measure]);
  const scale = useMemo(() => niceScale(Math.max(0, ...values), 4, measure === 'tokens'), [values, measure]);

  // A new range has other days under the same positions.
  useEffect(() => setActive(null), [days, measure]);

  const plotWidth = Math.max(0, width - MARGIN.left - MARGIN.right);
  const plotHeight = height - MARGIN.top - MARGIN.bottom;
  const baseline = MARGIN.top + plotHeight;
  const layout = barLayout(days.length, plotWidth);
  const shown = active !== null && active < days.length ? active : null;
  const activeDay = shown === null ? undefined : days[shown];

  const xLabels = useMemo(() => labelIndexes(days.length, Math.floor(plotWidth / 56)), [days.length, plotWidth]);

  // The tooltip sits above its bar and stays inside the chart on both sides.
  useLayoutEffect(() => {
    const tip = tipRef.current;
    if (!tip || shown === null) return;
    const center = MARGIN.left + layout.center(shown);
    const left = Math.min(Math.max(2, center - tip.offsetWidth / 2), Math.max(2, width - tip.offsetWidth - 2));
    const barTop = baseline - barHeight(values[shown] ?? 0, scale.max, plotHeight);
    const top = Math.max(0, barTop - tip.offsetHeight - 8);
    tip.style.transform = `translate(${Math.round(left)}px, ${Math.round(top)}px)`;
  });

  const pick = (event: PointerEvent<SVGRectElement>) => {
    const box = event.currentTarget.getBoundingClientRect();
    const index = indexAt(event.clientX - box.left, days.length, box.width);
    setActive(index === -1 ? null : index);
  };

  const onKeyDown = (event: KeyboardEvent) => {
    if (!days.length) return;
    const last = days.length - 1;
    let next: number | null | undefined;
    if (event.key === 'ArrowLeft') next = shown === null ? last : Math.max(0, shown - 1);
    else if (event.key === 'ArrowRight') next = shown === null ? last : Math.min(last, shown + 1);
    else if (event.key === 'Home') next = 0;
    else if (event.key === 'End') next = last;
    else if (event.key === 'Escape' && shown !== null) next = null;
    if (next === undefined) return;
    event.preventDefault();
    setActive(next);
  };

  const noun = measure === 'cost' ? 'estimated cost' : 'tokens';
  const tick = (value: number) => (measure === 'cost' ? axisCost(value, scale.step) : axisTokens(value));

  return (
    <div
      ref={wrapRef}
      className="an-chart"
      style={{ height }}
      tabIndex={0}
      role="group"
      aria-label={`Daily ${noun}, ${days.length} days. Use the left and right arrow keys to read each day.`}
      onKeyDown={onKeyDown}
      onBlur={() => setActive(null)}
    >
      {width > 0 ? (
        <svg width={width} height={height} className="an-chart-svg" aria-hidden="true">
          {scale.ticks.map((value) => {
            const y = Math.round(baseline - barHeight(value, scale.max, plotHeight)) + 0.5;
            return (
              <g key={value}>
                <line
                  x1={MARGIN.left}
                  x2={width - MARGIN.right}
                  y1={y}
                  y2={y}
                  className={value === 0 ? 'an-axis-base' : 'an-grid'}
                />
                <text x={MARGIN.left - 8} y={y} className="an-tick" textAnchor="end" dominantBaseline="middle">
                  {tick(value)}
                </text>
              </g>
            );
          })}

          {shown !== null ? (
            <rect
              className="an-band"
              x={MARGIN.left + shown * layout.band}
              y={MARGIN.top}
              width={layout.band}
              height={plotHeight}
              rx={3}
            />
          ) : null}

          {days.map((day, index) => {
            const h = barHeight(values[index] ?? 0, scale.max, plotHeight);
            if (h <= 0) return null;
            return (
              <path
                key={day.date}
                className={`an-bar${shown !== null && shown !== index ? ' an-bar-dim' : ''}`}
                // A value far below the scale still gets a visible sliver.
                d={barPath(MARGIN.left + layout.x(index), baseline, layout.bar, Math.max(h, 1.5))}
              />
            );
          })}

          {xLabels.map((index) => {
            const day = days[index];
            if (!day) return null;
            const label = shortDate(day.date);
            const center = MARGIN.left + layout.center(index);
            // The last label would stick out past the plot, so it ends at the edge instead.
            const overflow = center + (label.length * AXIS_CHAR) / 2 > width - 1;
            return (
              <text
                key={day.date}
                x={overflow ? width - 1 : center}
                y={height - 7}
                className={`an-tick${shown === index ? ' an-tick-on' : ''}`}
                textAnchor={overflow ? 'end' : 'middle'}
              >
                {label}
              </text>
            );
          })}

          <rect
            className="an-hit"
            x={MARGIN.left}
            y={0}
            width={plotWidth}
            height={baseline}
            onPointerMove={pick}
            onPointerDown={pick}
            onPointerLeave={(event) => {
              // A finger lifting should leave the day on screen; a mouse leaving should not.
              if (event.pointerType === 'mouse') setActive(null);
            }}
          />
        </svg>
      ) : null}

      {activeDay ? (
        <div ref={tipRef} className="an-tip" role="status">
          <div className="an-tip-value">
            <i className="an-key" aria-hidden="true" />
            {exactValue(dayValue(activeDay, measure), measure)}
            <span className="an-tip-unit">{measure === 'cost' ? 'estimated' : 'tokens'}</span>
          </div>
          <div className="an-tip-date">{longDate(activeDay.date)}</div>
          <div className="an-tip-rows">
            {measure === 'tokens' ? (
              <>
                <span>Input</span>
                <b>{formatTokens(activeDay.inputTokens)}</b>
                <span>Output</span>
                <b>{formatTokens(activeDay.outputTokens)}</b>
                <span>Cache read</span>
                <b>{formatTokens(activeDay.cacheReadTokens)}</b>
              </>
            ) : (
              <>
                <span>Tokens</span>
                <b>{formatTokens(dayTokens(activeDay))}</b>
              </>
            )}
            <span>Turns</span>
            <b>{activeDay.turns}</b>
            <span>Sessions</span>
            <b>{activeDay.sessions}</b>
          </div>
        </div>
      ) : null}
    </div>
  );
}

/** The same days as rows: the chart without needing a pointer. */
export function DailyTable({ days }: { days: AnalyticsDay[] }) {
  const rows = useMemo(() => [...days].reverse(), [days]);
  return (
    <div className="an-table-wrap">
      <table className="an-table">
        <thead>
          <tr>
            <th scope="col">Day</th>
            <th scope="col">Sessions</th>
            <th scope="col">Turns</th>
            <th scope="col">Tokens</th>
            <th scope="col">Cost</th>
          </tr>
        </thead>
        <tbody>
          {rows.map((day) => (
            <tr key={day.date}>
              <th scope="row">{longDate(day.date)}</th>
              <td>{day.sessions}</td>
              <td>{day.turns}</td>
              <td title={exactValue(dayTokens(day), 'tokens')}>{formatTokens(dayTokens(day))}</td>
              <td title={exactValue(day.costUsd, 'cost')}>{formatCost(day.costUsd)}</td>
            </tr>
          ))}
        </tbody>
      </table>
    </div>
  );
}
