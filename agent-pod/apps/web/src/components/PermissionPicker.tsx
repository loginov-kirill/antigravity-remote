import { useRef, useState } from 'react';
import { Check, ChevronDown, ShieldAlert } from 'lucide-react';
import { PERMISSION_MODES, type PermissionMode } from '@pod/protocol';
import { permissionModeLabel } from '../lib/models.ts';
import { Popover, type Placement } from './Popover.tsx';
import './pickers.css';

export interface PermissionPickerProps {
  mode: PermissionMode;
  onChange(mode: PermissionMode): void;
  placement?: Placement;
  variant?: 'pill' | 'field';
  disabled?: boolean;
}

/**
 * Permission mode control. Bypass skips every safety prompt, so it is set
 * apart, styled as a warning, and needs a second press to confirm.
 */
export function PermissionPicker({ mode, onChange, placement = 'top-start', variant = 'pill', disabled }: PermissionPickerProps) {
  const [open, setOpen] = useState(false);
  const [confirmBypass, setConfirmBypass] = useState(false);
  const anchor = useRef<HTMLButtonElement>(null);
  const close = () => {
    setOpen(false);
    setConfirmBypass(false);
  };

  return (
    <>
      <button
        ref={anchor}
        type="button"
        className={`picker-btn picker-${variant}${mode === 'bypassPermissions' ? ' picker-danger' : ''}`}
        aria-haspopup="dialog"
        aria-expanded={open}
        disabled={disabled}
        onClick={() => (open ? close() : setOpen(true))}
        title="Permission mode"
      >
        {mode === 'bypassPermissions' ? <ShieldAlert size={12} /> : null}
        <span className="truncate">{permissionModeLabel(mode)}</span>
        <ChevronDown size={12} />
      </button>
      <Popover anchor={anchor.current} open={open} onClose={close} placement={placement}>
        <div className="picker-pop" style={{ minWidth: 268 }}>
          <div className="menu-label">Permissions</div>
          {PERMISSION_MODES.map((option) => {
            const danger = option.id === 'bypassPermissions';
            const needsConfirm = danger && mode !== option.id;
            return (
              <button
                key={option.id}
                type="button"
                className={`menu-item picker-mode${mode === option.id ? ' selected' : ''}${danger ? ' danger' : ''}`}
                onClick={() => {
                  if (needsConfirm && !confirmBypass) {
                    setConfirmBypass(true);
                    return;
                  }
                  onChange(option.id);
                  close();
                }}
              >
                <span className="picker-mode-text">
                  <span>{needsConfirm && confirmBypass ? 'Press again to skip all prompts' : option.label}</span>
                  <span className="picker-mode-hint">{option.hint}</span>
                </span>
                {mode === option.id ? <Check size={14} style={{ marginLeft: 'auto' }} /> : null}
              </button>
            );
          })}
        </div>
      </Popover>
    </>
  );
}
