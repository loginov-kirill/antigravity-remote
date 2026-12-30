import { useEffect, useId, useRef, useState, type ReactNode } from 'react';
import { Check, Minus, Plus } from 'lucide-react';
import { data, useData } from '../../../state/store.ts';
import { textSettingPatch, type TextSettingKey } from '../logic/settings.ts';
import { saveSettings } from './save.ts';

export interface TextSettingProps {
  settingKey: TextSettingKey;
  label: ReactNode;
  hint?: ReactNode;
  placeholder?: string;
  mono?: boolean;
  inputMode?: 'text' | 'url';
}

/**
 * A typed setting. It is saved when the field loses focus or on Enter, not
 * on every keystroke, and a value the daemon would refuse is caught here
 * with a message under the field. Escape puts the saved value back.
 */
export function TextSetting({ settingKey, label, hint, placeholder, mono, inputMode = 'text' }: TextSettingProps) {
  const saved = useData((s) => s.settings[settingKey]);
  const [draft, setDraft] = useState(saved);
  const [error, setError] = useState<string | null>(null);
  const [status, setStatus] = useState<'idle' | 'saving' | 'saved'>('idle');
  const focused = useRef(false);
  const statusTimer = useRef<number | null>(null);
  const id = useId();

  // Another device may change the value: follow it unless someone is typing here.
  useEffect(() => {
    if (!focused.current) setDraft(saved);
  }, [saved]);

  useEffect(
    () => () => {
      if (statusTimer.current) window.clearTimeout(statusTimer.current);
    },
    [],
  );

  const commit = async () => {
    const result = textSettingPatch(settingKey, draft, data().settings);
    if (!result.ok) {
      setError(result.error);
      return;
    }
    setError(null);
    setDraft(result.value);
    if (!result.patch) return;
    setStatus('saving');
    const ok = await saveSettings(result.patch);
    if (!ok) {
      setStatus('idle');
      setError('Not saved.');
      return;
    }
    setStatus('saved');
    if (statusTimer.current) window.clearTimeout(statusTimer.current);
    statusTimer.current = window.setTimeout(() => setStatus('idle'), 1800);
  };

  return (
    <div className="dlg-row dlg-row-wide">
      <div className="dlg-row-text">
        <label className="dlg-row-label" htmlFor={id}>
          {label}
        </label>
        {hint ? (
          <span className="dlg-row-hint" id={`${id}-h`}>
            {hint}
          </span>
        ) : null}
      </div>
      <div className="dlg-row-control dlg-text-setting">
        <input
          id={id}
          className={`input${mono ? ' mono' : ''}`}
          value={draft}
          placeholder={placeholder}
          inputMode={inputMode}
          aria-describedby={hint ? `${id}-h` : undefined}
          aria-invalid={error ? true : undefined}
          autoComplete="off"
          autoCapitalize="off"
          autoCorrect="off"
          spellCheck={false}
          onChange={(event) => {
            setDraft(event.target.value);
            setError(null);
          }}
          onFocus={() => {
            focused.current = true;
          }}
          onBlur={() => {
            focused.current = false;
            void commit();
          }}
          onKeyDown={(event) => {
            if (event.key === 'Enter') {
              event.preventDefault();
              event.currentTarget.blur();
            } else if (event.key === 'Escape' && draft !== saved) {
              // Handled here, so the dialog does not close with a half-typed value.
              event.preventDefault();
              setDraft(saved);
              setError(null);
            }
          }}
        />
        <span className="dlg-text-status" aria-live="polite">
          {status === 'saving' ? <span className="spinner" aria-label="Saving" /> : null}
          {status === 'saved' ? <Check size={14} aria-label="Saved" /> : null}
        </span>
      </div>
      {error ? (
        <span className="dlg-error dlg-row-error" role="alert">
          {error}
        </span>
      ) : null}
    </div>
  );
}

export interface StepperProps {
  value: number;
  min: number;
  max: number;
  onChange(next: number): void;
  label: string;
}

export function Stepper({ value, min, max, onChange, label }: StepperProps) {
  return (
    <div className="dlg-stepper" role="group" aria-label={label}>
      <button type="button" aria-label="Fewer" disabled={value <= min} onClick={() => onChange(value - 1)}>
        <Minus size={13} />
      </button>
      <output className="mono" aria-live="polite">
        {value}
      </output>
      <button type="button" aria-label="More" disabled={value >= max} onClick={() => onChange(value + 1)}>
        <Plus size={13} />
      </button>
    </div>
  );
}
