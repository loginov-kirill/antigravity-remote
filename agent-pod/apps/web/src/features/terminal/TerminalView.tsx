import { memo, useCallback, useEffect, useRef, useState, type PointerEvent as ReactPointerEvent } from 'react';
import { FitAddon } from '@xterm/addon-fit';
import { WebLinksAddon } from '@xterm/addon-web-links';
import { Terminal } from '@xterm/xterm';
import '@xterm/xterm/css/xterm.css';
import clsx from 'clsx';
import { ArrowDown, ArrowLeft, ArrowRight, ArrowUp, type LucideIcon } from 'lucide-react';
import type { TerminalInfo } from '@pod/protocol';
import { data } from '../../state/store.ts';
import { closeTerminal } from './actions.ts';
import { TerminalConnection, type ConnectionState } from './connection.ts';
import { TERMINAL_FONT_SIZE, TERMINAL_LINE_HEIGHT } from './grid.ts';
import { BAR_KEYS, applyCtrl, keySequence, type ArrowKey, type BarKey } from './keys.ts';
import { buildTerminalTheme, readTerminalTokens } from './theme.ts';

export interface TerminalViewProps {
  terminal: TerminalInfo;
  /** On screen right now. Hidden views stay attached, so switching tabs is instant. */
  active: boolean;
  /** Touch device: show the key bar and never take the focus unasked, which would raise the keyboard. */
  touch: boolean;
}

/** Below this the container is hidden or collapsed and has no usable grid. */
const MIN_HOST_PX = 24;
/** How long the first paint waits for the mono font before using a fallback. */
const FONT_WAIT_MS = 1200;

const ARROW_ICONS: Record<ArrowKey, LucideIcon> = {
  left: ArrowLeft,
  up: ArrowUp,
  down: ArrowDown,
  right: ArrowRight,
};

function isArrowKey(key: BarKey): key is ArrowKey {
  return key in ARROW_ICONS;
}

interface KeyBarProps {
  ctrl: boolean;
  onToggleCtrl(): void;
  onKey(key: BarKey): void;
}

/** The keys a phone keyboard does not have. */
const KeyBar = memo(function KeyBar({ ctrl, onToggleCtrl, onKey }: KeyBarProps) {
  // A press must not move the focus, or the on-screen keyboard would close.
  const keepFocus = (event: ReactPointerEvent | React.MouseEvent) => event.preventDefault();
  const button = (entry: (typeof BAR_KEYS)[number]) => {
    const Icon = isArrowKey(entry.key) ? ARROW_ICONS[entry.key] : null;
    return (
      <button
        key={entry.key}
        type="button"
        className="term-key"
        aria-label={entry.label}
        onPointerDown={keepFocus}
        onMouseDown={keepFocus}
        onClick={() => onKey(entry.key)}
      >
        {Icon ? <Icon size={15} /> : entry.label}
      </button>
    );
  };
  return (
    <div className="term-keys" role="toolbar" aria-label="Terminal keys">
      {BAR_KEYS.slice(0, 2).map(button)}
      <button
        type="button"
        className={clsx('term-key', ctrl && 'term-key-armed')}
        aria-pressed={ctrl}
        aria-label="Ctrl, applies to the next key"
        onPointerDown={keepFocus}
        onMouseDown={keepFocus}
        onClick={onToggleCtrl}
      >
        Ctrl
      </button>
      {BAR_KEYS.slice(2).map(button)}
    </div>
  );
});

/** One xterm screen attached to one daemon terminal. */
export const TerminalView = memo(function TerminalView({ terminal, active, touch }: TerminalViewProps) {
  const hostRef = useRef<HTMLDivElement>(null);
  const termRef = useRef<Terminal | null>(null);
  const connRef = useRef<TerminalConnection | null>(null);
  const refitRef = useRef<() => void>(() => {});
  const focusRef = useRef<() => void>(() => {});
  const ctrlRef = useRef(false);
  const [ctrl, setCtrlState] = useState(false);
  const [state, setState] = useState<ConnectionState>('connecting');
  const [exit, setExit] = useState<{ code: number | null } | null>(null);
  const terminalId = terminal.id;

  const setCtrl = useCallback((armed: boolean) => {
    ctrlRef.current = armed;
    setCtrlState(armed);
  }, []);

  useEffect(() => {
    const host = hostRef.current;
    if (!host) return;
    let disposed = false;
    let opened = false;
    let fontSettled = false;
    let wantsFocus = false;
    let frame = 0;

    const root = document.documentElement;
    const fontFamily = getComputedStyle(root).getPropertyValue('--font-mono').trim() || 'monospace';
    const known = data().terminals[terminalId];
    const term = new Terminal({
      // Start at the size the process already has, so the replayed history does not reflow twice.
      cols: known?.cols ?? 80,
      rows: known?.rows ?? 24,
      fontFamily,
      fontSize: TERMINAL_FONT_SIZE,
      lineHeight: TERMINAL_LINE_HEIGHT,
      cursorBlink: true,
      scrollback: 5000,
      theme: buildTerminalTheme(readTerminalTokens(root)),
      // Programs pick colors for a dark screen. This keeps their text legible on the light theme too.
      minimumContrastRatio: 4.5,
    });
    const fit = new FitAddon();
    term.loadAddon(fit);
    term.loadAddon(
      new WebLinksAddon((_event, uri) => {
        window.open(uri, '_blank', 'noopener,noreferrer');
      }),
    );

    const conn = new TerminalConnection(terminalId, {
      ready: (scrollback, info) => {
        // Every attach replays the whole history, so the old screen has to go first.
        term.reset();
        term.write(scrollback, () => term.scrollToBottom());
        setExit(info.exited ? { code: info.exitCode } : null);
      },
      output: (chunk) => term.write(chunk),
      exit: (code) => setExit({ code }),
      state: setState,
    });

    const inputSub = term.onData((input) => {
      // Only a single typed character consumes the sticky Ctrl. Replies the
      // terminal generates itself (focus and cursor reports) are longer.
      if (ctrlRef.current && input.length === 1) {
        setCtrl(false);
        conn.send(applyCtrl(input));
        return;
      }
      conn.send(input);
    });
    const resizeSub = term.onResize(({ cols, rows }) => conn.resize(cols, rows));

    const hasSize = () => host.clientWidth >= MIN_HOST_PX && host.clientHeight >= MIN_HOST_PX;

    const focusIfFree = () => {
      const focused = document.activeElement;
      const typingElsewhere =
        focused instanceof HTMLElement &&
        !host.contains(focused) &&
        focused.matches('input, textarea, select, [contenteditable="true"]');
      // Never pull the caret out of the composer or a dialog field.
      if (!typingElsewhere) term.focus();
    };

    const refit = () => {
      if (disposed || !opened || !hasSize()) return;
      try {
        fit.fit();
      } catch {
        // The renderer has not measured a cell yet. The next resize tries again.
      }
    };

    const open = () => {
      if (disposed || opened || !fontSettled || !hasSize()) return;
      term.open(host);
      opened = true;
      refit();
      conn.resize(term.cols, term.rows);
      if (wantsFocus) focusIfFree();
      wantsFocus = false;
      // One more pass after layout, in case the first measurement came too early.
      schedule();
    };

    const schedule = () => {
      cancelAnimationFrame(frame);
      frame = requestAnimationFrame(() => {
        if (opened) refit();
        else open();
      });
    };

    refitRef.current = schedule;
    focusRef.current = () => {
      if (opened) focusIfFree();
      else wantsFocus = true;
    };

    // xterm measures its cell from the font at open time, so wait for the
    // web font briefly rather than lay the grid out with a fallback face.
    const settleFont = () => {
      if (fontSettled) return;
      fontSettled = true;
      schedule();
    };
    const fontTimer = window.setTimeout(settleFont, FONT_WAIT_MS);
    const fonts: FontFaceSet | undefined = document.fonts;
    if (fonts) {
      fonts.load(`${TERMINAL_FONT_SIZE}px ${fontFamily}`).then(() => {
        const late = fontSettled && opened;
        settleFont();
        if (late && !disposed) {
          // The grid was measured with the fallback. A changed family string makes xterm measure again.
          term.options.fontFamily = `${fontFamily}, monospace`;
          schedule();
        }
      }, settleFont);
    } else {
      settleFont();
    }

    // The theme attribute is written by an effect that runs after this one,
    // so the tokens are re-read when the attribute actually changes.
    const themeObserver = new MutationObserver(() => {
      term.options.theme = buildTerminalTheme(readTerminalTokens(root));
    });
    themeObserver.observe(root, { attributes: true, attributeFilter: ['data-theme', 'class'] });

    // Also fires when a hidden view is shown again, which is when it gets a size back.
    const resizeObserver = new ResizeObserver(schedule);
    resizeObserver.observe(host);

    termRef.current = term;
    connRef.current = conn;
    conn.start();

    return () => {
      disposed = true;
      cancelAnimationFrame(frame);
      window.clearTimeout(fontTimer);
      resizeObserver.disconnect();
      themeObserver.disconnect();
      inputSub.dispose();
      resizeSub.dispose();
      // Detaching leaves the process running. Only the close button ends it.
      conn.stop();
      term.dispose();
      termRef.current = null;
      connRef.current = null;
      refitRef.current = () => {};
      focusRef.current = () => {};
    };
  }, [terminalId, setCtrl]);

  useEffect(() => {
    if (!active) return;
    refitRef.current();
    if (!touch) focusRef.current();
  }, [active, touch]);

  const exited = exit ?? (terminal.exited ? { code: terminal.exitCode } : null);
  const hasExited = exited !== null;
  useEffect(() => {
    const term = termRef.current;
    if (term) term.options.disableStdin = hasExited;
  }, [hasExited]);

  const pressKey = useCallback(
    (key: BarKey) => {
      const term = termRef.current;
      const conn = connRef.current;
      if (!term || !conn) return;
      conn.send(keySequence(key, { ctrl: ctrlRef.current, applicationCursor: term.modes.applicationCursorKeysMode }));
      if (ctrlRef.current) setCtrl(false);
    },
    [setCtrl],
  );
  const toggleCtrl = useCallback(() => setCtrl(!ctrlRef.current), [setCtrl]);

  return (
    <div
      className={clsx('term-view', !active && 'term-view-hidden')}
      role="tabpanel"
      aria-label={terminal.title}
      aria-hidden={!active}
    >
      {touch && !exited ? <KeyBar ctrl={ctrl} onToggleCtrl={toggleCtrl} onKey={pressKey} /> : null}
      <div className="term-screen">
        <div
          ref={hostRef}
          className="term-host"
          // A tap has to focus the hidden input to bring up the phone keyboard.
          onClick={() => termRef.current?.focus()}
          onFocusCapture={() => connRef.current?.claimSize()}
        />
        {state === 'reconnecting' ? (
          <div className="term-status" role="status">
            <span className="spinner" />
            Reconnecting
          </div>
        ) : null}
        {state === 'closed' && !exited ? (
          <div className="term-status" role="status">
            Disconnected
            <button type="button" className="btn sm sec" onClick={() => connRef.current?.restart()}>
              Reconnect
            </button>
          </div>
        ) : null}
      </div>
      {exited ? (
        <div className="term-exit" role="status">
          <span className="truncate">
            Process exited
            {exited.code !== null ? <span className="mono"> {'\u00b7'} code {exited.code}</span> : null}
          </span>
          <button type="button" className="btn sm sec" onClick={() => void closeTerminal(terminalId)}>
            Close
          </button>
        </div>
      ) : null}
    </div>
  );
});
