import { useRef, useState } from 'react';
import { Check, ChevronDown } from 'lucide-react';
import { EFFORTS, type Effort, type SessionEngine } from '@pod/protocol';
import { baseModelId, effortLabel, latestModels, modelEffortLabel, modelLabel, useModels } from '../lib/models.ts';
import { Popover, type Placement } from './Popover.tsx';
import './pickers.css';

export interface ModelPickerProps {
  model: string | null;
  effort: Effort | null;
  onChange(next: { model: string | null; effort: Effort | null }): void;
  placement?: Placement;
  /** `pill` is the compact composer control, `field` fills a form row. */
  variant?: 'pill' | 'field';
  disabled?: boolean;
  /** Whose models to list. Default Claude Code. */
  engine?: SessionEngine;
}

/**
 * Model and reasoning effort in one control. The button reads like
 * "Opus 5.6 · High"; the popover lists the newest model of each family and the
 * effort levels the chosen model accepts.
 */
export function ModelPicker({
  model,
  effort,
  onChange,
  placement = 'top-start',
  variant = 'pill',
  disabled,
  engine = 'claude',
}: ModelPickerProps) {
  const models = useModels(engine);
  const [open, setOpen] = useState(false);
  const anchor = useRef<HTMLButtonElement>(null);
  // A chat on "opus[1m]" has no entry of its own unless Claude Code lists one: its choice is "opus".
  const listed = model === null || models.some((m) => m.id === model) ? model : baseModelId(model);
  const offered = engine === 'claude' ? latestModels(models, listed) : models;
  const current = models.find((m) => m.id === listed);
  const efforts: readonly Effort[] = current ? current.efforts : EFFORTS;

  return (
    <>
      <button
        ref={anchor}
        type="button"
        className={`picker-btn picker-${variant}`}
        aria-haspopup="dialog"
        aria-expanded={open}
        disabled={disabled}
        onClick={() => setOpen((v) => !v)}
        title="Model and effort"
      >
        <span className="truncate">{modelEffortLabel(model, effort, models)}</span>
        <ChevronDown size={12} />
      </button>
      <Popover anchor={anchor.current} open={open} onClose={() => setOpen(false)} placement={placement}>
        <div className="picker-pop">
          <div className="menu-label">Model</div>
          <button
            type="button"
            className={`menu-item${model === null ? ' selected' : ''}`}
            onClick={() => onChange({ model: null, effort })}
          >
            <span className="truncate">Default</span>
            <span className="menu-hint">{engine === 'antigravity' ? 'Antigravity decides' : 'Claude Code decides'}</span>
            {model === null ? <Check size={14} /> : null}
          </button>
          {offered
            .filter((m) => m.id !== 'default')
            .map((m) => (
              <button
                key={m.id}
                type="button"
                className={`menu-item${listed === m.id ? ' selected' : ''}`}
                title={m.description}
                onClick={() =>
                  onChange({ model: listed === m.id ? model : m.id, effort: effort && m.efforts.length && !m.efforts.includes(effort) ? null : effort })
                }
              >
                <span className="truncate">{modelLabel(m.id, models)}</span>
                {listed === m.id ? <Check size={14} style={{ marginLeft: 'auto' }} /> : null}
              </button>
            ))}
          {efforts.length ? (
            <>
              <div className="menu-sep" />
              <div className="menu-label">Effort</div>
              <div className="picker-efforts">
                <button
                  type="button"
                  className={`chip${effort === null ? ' active' : ''}`}
                  onClick={() => onChange({ model, effort: null })}
                >
                  Default
                </button>
                {efforts.map((level) => (
                  <button
                    key={level}
                    type="button"
                    className={`chip${effort === level ? ' active' : ''}`}
                    onClick={() => onChange({ model, effort: level })}
                  >
                    {effortLabel(level)}
                  </button>
                ))}
              </div>
            </>
          ) : null}
        </div>
      </Popover>
    </>
  );
}
