export interface SwitchProps {
  checked: boolean;
  onChange(checked: boolean): void;
  /** Read by screen readers. Leave out when `labelledBy` points at visible text. */
  label?: string;
  labelledBy?: string;
  disabled?: boolean;
}

/** An on/off control. The shared primitives have no switch, so automations keep their own. */
export function Switch({ checked, onChange, label, labelledBy, disabled }: SwitchProps) {
  return (
    <button
      type="button"
      role="switch"
      className="auto-switch"
      aria-checked={checked}
      aria-label={label}
      aria-labelledby={labelledBy}
      disabled={disabled}
      onClick={() => onChange(!checked)}
    >
      <span className="auto-switch-thumb" aria-hidden="true" />
    </button>
  );
}
