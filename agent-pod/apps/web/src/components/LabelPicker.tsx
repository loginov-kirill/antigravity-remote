import { Check, X } from 'lucide-react';
import { LABEL_COLORS, type LabelColorId } from '@pod/protocol';
import './label-picker.css';

export interface LabelPickerProps {
  value: LabelColorId | null;
  /** Called with the new label. Choosing the active color again clears it. */
  onChange(label: LabelColorId | null): void;
}

/** The row of seven color swatches plus a clear button. Put it inside a Popover. */
export function LabelPicker({ value, onChange }: LabelPickerProps) {
  return (
    <div className="label-picker" role="group" aria-label="Label color">
      {LABEL_COLORS.map((color) => (
        <button
          key={color.id}
          type="button"
          className={`label-swatch${value === color.id ? ' active' : ''}`}
          data-label={color.id}
          title={color.label}
          aria-label={color.label}
          aria-pressed={value === color.id}
          onClick={() => onChange(value === color.id ? null : color.id)}
        >
          {value === color.id ? <Check size={12} strokeWidth={3} /> : null}
        </button>
      ))}
      <button
        type="button"
        className="label-clear"
        title="Clear label"
        aria-label="Clear label"
        disabled={!value}
        onClick={() => onChange(null)}
      >
        <X size={13} />
      </button>
    </div>
  );
}
