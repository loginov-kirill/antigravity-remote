import { useEffect, useId, useMemo, useRef, useState, type KeyboardEvent, type ReactNode } from 'react';
import { Check, ChevronDown, Copy, Eye, EyeOff, Search } from 'lucide-react';
import { Popover } from '../../components/Popover.tsx';
import { useCopy } from './clipboard.ts';
import { maskLink } from './logic/pairing.ts';
import './dialogs.css';

// ---------------------------------------------------------------------------
// Switch
// ---------------------------------------------------------------------------

export interface SwitchProps {
  checked: boolean;
  onChange(next: boolean): void;
  disabled?: boolean;
  label?: string;
  labelledBy?: string;
  describedBy?: string;
}

export function Switch({ checked, onChange, disabled, label, labelledBy, describedBy }: SwitchProps) {
  return (
    <button
      type="button"
      role="switch"
      className="dlg-switch"
      aria-checked={checked}
      aria-label={label}
      aria-labelledby={labelledBy}
      aria-describedby={describedBy}
      disabled={disabled}
      onClick={() => onChange(!checked)}
    >
      <span className="dlg-switch-thumb" aria-hidden="true" />
    </button>
  );
}

export interface SwitchRowProps {
  label: ReactNode;
  hint?: ReactNode;
  checked: boolean;
  onChange(next: boolean): void;
  disabled?: boolean;
}

/** A setting with a switch. The whole row is the press target, which matters on a phone. */
export function SwitchRow({ label, hint, checked, onChange, disabled }: SwitchRowProps) {
  const id = useId();
  return (
    <label className="dlg-row dlg-row-press">
      <span className="dlg-row-text">
        <span className="dlg-row-label" id={`${id}-l`}>
          {label}
        </span>
        {hint ? (
          <span className="dlg-row-hint" id={`${id}-h`}>
            {hint}
          </span>
        ) : null}
      </span>
      <Switch
        checked={checked}
        onChange={onChange}
        disabled={disabled}
        labelledBy={`${id}-l`}
        describedBy={hint ? `${id}-h` : undefined}
      />
    </label>
  );
}

/** A setting with any control on the right. `wide` puts the control on its own line. */
export function Row({
  label,
  hint,
  children,
  wide,
}: {
  label: ReactNode;
  hint?: ReactNode;
  children: ReactNode;
  wide?: boolean;
}) {
  const id = useId();
  return (
    <div className={`dlg-row${wide ? ' dlg-row-wide' : ''}`} role="group" aria-labelledby={`${id}-l`}>
      <div className="dlg-row-text">
        <span className="dlg-row-label" id={`${id}-l`}>
          {label}
        </span>
        {hint ? <span className="dlg-row-hint">{hint}</span> : null}
      </div>
      <div className="dlg-row-control">{children}</div>
    </div>
  );
}

// ---------------------------------------------------------------------------
// Form fields
// ---------------------------------------------------------------------------

export interface FieldProps {
  label: ReactNode;
  hint?: ReactNode;
  error?: string | null;
  optional?: boolean;
  /**
   * `label` wraps a native input, so a press on the caption focuses it.
   * `group` is for custom controls (popover selects), where that would open them by surprise.
   */
  as?: 'label' | 'group';
  children: ReactNode;
}

export function Field({ label, hint, error, optional, as = 'label', children }: FieldProps) {
  const id = useId();
  const caption = (
    <span className="field-label" id={id}>
      {label}
      {optional ? <span className="dlg-optional"> · optional</span> : null}
    </span>
  );
  const note = error ? (
    <span className="dlg-error" role="alert">
      {error}
    </span>
  ) : hint ? (
    <span className="field-hint">{hint}</span>
  ) : null;
  if (as === 'group') {
    return (
      <div className="dlg-field" role="group" aria-labelledby={id}>
        {caption}
        {children}
        {note}
      </div>
    );
  }
  return (
    <label className="dlg-field">
      {caption}
      {children}
      {note}
    </label>
  );
}

export function SectionLabel({ children }: { children: ReactNode }) {
  return <div className="dlg-section-label">{children}</div>;
}

export type NoteTone = 'info' | 'ok' | 'warn' | 'danger';

/** A tinted callout: 9% fill, 24% stroke, 3px bar, the same recipe as callouts in answers. */
export function Note({ tone = 'info', icon, children }: { tone?: NoteTone; icon?: ReactNode; children: ReactNode }) {
  return (
    <div className="dlg-note" data-tone={tone} role={tone === 'danger' ? 'alert' : undefined}>
      {icon}
      <div className="dlg-note-body">{children}</div>
    </div>
  );
}

// ---------------------------------------------------------------------------
// Segmented choice
// ---------------------------------------------------------------------------

export interface SegmentedOption<T extends string> {
  value: T;
  label: string;
  icon?: ReactNode;
  disabled?: boolean;
  title?: string;
}

export interface SegmentedProps<T extends string> {
  value: T;
  options: readonly SegmentedOption<T>[];
  onChange(value: T): void;
  ariaLabel: string;
  /** Three long labels do not fit a 360px screen side by side: stack them there. */
  stackOnPhone?: boolean;
}

export function Segmented<T extends string>({ value, options, onChange, ariaLabel, stackOnPhone }: SegmentedProps<T>) {
  return (
    <div className={`segmented dlg-seg${stackOnPhone ? ' dlg-seg-stack' : ''}`} role="radiogroup" aria-label={ariaLabel}>
      {options.map((option) => (
        <button
          key={option.value}
          type="button"
          role="radio"
          aria-checked={option.value === value}
          className={option.value === value ? 'active' : undefined}
          disabled={option.disabled}
          title={option.title}
          onClick={() => onChange(option.value)}
        >
          {option.icon}
          {option.label}
        </button>
      ))}
    </div>
  );
}

// ---------------------------------------------------------------------------
// Select
// ---------------------------------------------------------------------------

export interface SelectOption<T extends string> {
  value: T;
  label: string;
  detail?: string;
  icon?: ReactNode;
}

export interface SelectFieldProps<T extends string> {
  value: T | null;
  options: readonly SelectOption<T>[];
  onChange(value: T): void;
  placeholder?: string;
  ariaLabel?: string;
  disabled?: boolean;
  loading?: boolean;
  mono?: boolean;
  /** An extra entry under the options, e.g. "Add project...". */
  action?: { label: string; icon?: ReactNode; onSelect(): void };
  emptyText?: string;
}

/** Above this many options the list gets a filter box. */
const FILTER_FROM = 9;

/**
 * A select drawn with the app's own popover, so it matches the model and
 * permission pickers next to it and can carry icons, details and an action.
 */
export function SelectField<T extends string>({
  value,
  options,
  onChange,
  placeholder = 'Choose...',
  ariaLabel,
  disabled,
  loading,
  mono,
  action,
  emptyText = 'Nothing to choose',
}: SelectFieldProps<T>) {
  const [open, setOpen] = useState(false);
  const [filter, setFilter] = useState('');
  const anchor = useRef<HTMLButtonElement>(null);
  const body = useRef<HTMLDivElement>(null);
  const listId = useId();
  const current = options.find((option) => option.value === value);
  const searchable = options.length >= FILTER_FROM;

  const shown = useMemo(() => {
    const needle = filter.trim().toLowerCase();
    if (!needle) return options;
    return options.filter(
      (option) => option.label.toLowerCase().includes(needle) || (option.detail?.toLowerCase().includes(needle) ?? false),
    );
  }, [options, filter]);

  const close = () => {
    setOpen(false);
    setFilter('');
    anchor.current?.focus();
  };

  const pick = (next: T) => {
    close();
    if (next !== value) onChange(next);
  };

  useEffect(() => {
    if (!open) return;
    // The popover is still hidden while it measures itself; focus has to wait a frame.
    const frame = requestAnimationFrame(() => {
      const root = body.current;
      if (!root) return;
      const selected = root.querySelector<HTMLElement>('[aria-selected="true"]');
      selected?.scrollIntoView({ block: 'nearest' });
      (root.querySelector<HTMLElement>('input') ?? selected ?? root.querySelector<HTMLElement>('button'))?.focus();
    });
    return () => cancelAnimationFrame(frame);
  }, [open]);

  const onKeyDown = (event: KeyboardEvent<HTMLDivElement>) => {
    const root = body.current;
    if (!root) return;
    const buttons = [...root.querySelectorAll<HTMLButtonElement>('button')];
    const at = buttons.indexOf(document.activeElement as HTMLButtonElement);
    switch (event.key) {
      case 'ArrowDown':
        event.preventDefault();
        buttons[Math.min(buttons.length - 1, at + 1)]?.focus();
        break;
      case 'ArrowUp':
        event.preventDefault();
        if (at <= 0) (root.querySelector<HTMLElement>('input') ?? buttons[0])?.focus();
        else buttons[at - 1]?.focus();
        break;
      case 'Home':
        if (event.target instanceof HTMLInputElement) break;
        event.preventDefault();
        buttons[0]?.focus();
        break;
      case 'End':
        if (event.target instanceof HTMLInputElement) break;
        event.preventDefault();
        buttons[buttons.length - 1]?.focus();
        break;
      case 'Enter':
        if (event.target instanceof HTMLInputElement) {
          event.preventDefault();
          const first = shown[0];
          if (first) pick(first.value);
        }
        break;
      case 'Tab':
        // The list lives at the end of <body>; tabbing on would leave the dialog.
        event.preventDefault();
        close();
        break;
    }
  };

  return (
    <>
      <button
        ref={anchor}
        type="button"
        className={`dlg-select${mono ? ' mono' : ''}`}
        aria-haspopup="listbox"
        aria-expanded={open}
        aria-controls={open ? listId : undefined}
        aria-label={ariaLabel}
        disabled={disabled}
        onClick={() => (open ? close() : setOpen(true))}
        onKeyDown={(event) => {
          if (!open && (event.key === 'ArrowDown' || event.key === 'ArrowUp')) {
            event.preventDefault();
            setOpen(true);
          }
        }}
      >
        {current?.icon}
        <span className="dlg-select-value truncate">
          {current ? current.label : <span className="dlg-select-placeholder">{placeholder}</span>}
        </span>
        {loading ? <span className="spinner" aria-hidden="true" /> : <ChevronDown size={13} aria-hidden="true" />}
      </button>
      <Popover anchor={anchor.current} open={open} onClose={close} placement="bottom-start" matchWidth className="dlg-select-pop">
        <div ref={body} onKeyDown={onKeyDown}>
          {searchable ? (
            <div className="dlg-select-filter">
              <Search size={13} aria-hidden="true" />
              <input
                value={filter}
                onChange={(event) => setFilter(event.target.value)}
                placeholder="Filter"
                aria-label="Filter options"
                autoComplete="off"
                autoCapitalize="off"
                spellCheck={false}
              />
            </div>
          ) : null}
          <div className="dlg-select-list" role="listbox" id={listId} aria-label={ariaLabel}>
            {shown.map((option) => {
              const selected = option.value === value;
              return (
                <button
                  key={option.value}
                  type="button"
                  role="option"
                  aria-selected={selected}
                  className={`menu-item${selected ? ' selected' : ''}${mono ? ' mono' : ''}`}
                  onClick={() => pick(option.value)}
                >
                  {option.icon}
                  <span className="truncate">{option.label}</span>
                  {option.detail ? <span className="menu-hint truncate">{option.detail}</span> : null}
                  {selected ? <Check size={14} className="dlg-select-check" aria-hidden="true" /> : null}
                </button>
              );
            })}
            {shown.length === 0 ? <div className="dlg-select-empty">{filter ? 'No match' : emptyText}</div> : null}
          </div>
          {action ? (
            <>
              <div className="menu-sep" />
              <button
                type="button"
                className="menu-item"
                onClick={() => {
                  setOpen(false);
                  setFilter('');
                  action.onSelect();
                }}
              >
                {action.icon}
                <span className="truncate">{action.label}</span>
              </button>
            </>
          ) : null}
        </div>
      </Popover>
    </>
  );
}

// ---------------------------------------------------------------------------
// Secret link
// ---------------------------------------------------------------------------

/** How long a revealed link stays readable before it hides itself again. */
const REVEAL_MS = 30_000;

/**
 * A pairing link. It carries the token, so it is masked until "Reveal" and
 * the real text is not in the page at all while masked. Copy works either way.
 */
export function SecretLink({ url, kind }: { url: string; kind?: ReactNode }) {
  const [revealed, setRevealed] = useState(false);
  const { copied, copy } = useCopy();

  useEffect(() => {
    setRevealed(false);
  }, [url]);

  useEffect(() => {
    if (!revealed) return;
    const timer = window.setTimeout(() => setRevealed(false), REVEAL_MS);
    return () => window.clearTimeout(timer);
  }, [revealed]);

  return (
    <div className="dlg-secret">
      {kind ? <span className="dlg-secret-kind">{kind}</span> : null}
      <code className={`dlg-secret-text mono${revealed ? ' revealed' : ''}`}>{revealed ? url : maskLink(url)}</code>
      <span className="dlg-secret-actions">
        <button type="button" className="btn sec sm" aria-pressed={revealed} onClick={() => setRevealed((v) => !v)}>
          {revealed ? <EyeOff size={12} aria-hidden="true" /> : <Eye size={12} aria-hidden="true" />}
          {revealed ? 'Hide' : 'Reveal'}
        </button>
        <button type="button" className="btn sec sm" onClick={() => void copy(url)}>
          {copied ? <Check size={12} aria-hidden="true" /> : <Copy size={12} aria-hidden="true" />}
          {copied ? 'Copied' : 'Copy'}
        </button>
      </span>
    </div>
  );
}
