import type { ITheme } from '@xterm/xterm';

/**
 * The xterm theme is derived from the design tokens instead of being a second
 * hand-kept palette, so it follows both themes and any future token change.
 */

/** Which token feeds which role of the terminal palette. */
export const TERMINAL_TOKEN_NAMES = {
  background: '--sb-bg',
  foreground: '--sb-ink',
  muted: '--sb-ink-muted',
  accent: '--sb-accent',
  red: '--pod-error',
  green: '--pod-completed',
  yellow: '--pod-waiting',
  blue: '--pod-info',
  magenta: '--pod-background',
  cyan: '--pod-teal',
} as const;

export type TerminalTokenKey = keyof typeof TERMINAL_TOKEN_NAMES;
export type TerminalTokens = Record<TerminalTokenKey, string>;

export interface Rgb {
  r: number;
  g: number;
  b: number;
}

const BLACK: Rgb = { r: 0, g: 0, b: 0 };
const WHITE: Rgb = { r: 255, g: 255, b: 255 };

/** Colored text keeps at least this contrast against the terminal background. */
export const PALETTE_MIN_CONTRAST = 3;

/** Parse `#rgb`, `#rrggbb`, `#rrggbbaa`, `rgb()` and `rgba()`. Alpha is ignored. */
export function parseColor(value: string): Rgb | null {
  const text = value.trim().toLowerCase();
  if (text.startsWith('#')) {
    const hex = text.slice(1);
    if (!/^[0-9a-f]+$/.test(hex)) return null;
    if (hex.length === 3 || hex.length === 4) {
      return {
        r: parseInt(hex.charAt(0) + hex.charAt(0), 16),
        g: parseInt(hex.charAt(1) + hex.charAt(1), 16),
        b: parseInt(hex.charAt(2) + hex.charAt(2), 16),
      };
    }
    if (hex.length === 6 || hex.length === 8) {
      return {
        r: parseInt(hex.slice(0, 2), 16),
        g: parseInt(hex.slice(2, 4), 16),
        b: parseInt(hex.slice(4, 6), 16),
      };
    }
    return null;
  }
  const match = /^rgba?\(([^)]+)\)$/.exec(text);
  if (!match) return null;
  const parts = (match[1] ?? '')
    .split(/[\s,/]+/)
    .filter(Boolean)
    .slice(0, 3)
    .map((part) => (part.endsWith('%') ? (parseFloat(part) / 100) * 255 : parseFloat(part)));
  const [r, g, b] = parts;
  if (r === undefined || g === undefined || b === undefined) return null;
  if (![r, g, b].every(Number.isFinite)) return null;
  const clamp = (n: number) => Math.min(255, Math.max(0, Math.round(n)));
  return { r: clamp(r), g: clamp(g), b: clamp(b) };
}

export function toHex(color: Rgb): string {
  const part = (n: number) => Math.min(255, Math.max(0, Math.round(n))).toString(16).padStart(2, '0');
  return `#${part(color.r)}${part(color.g)}${part(color.b)}`;
}

/** Move `from` toward `to`. 0 keeps `from`, 1 returns `to`. */
export function mix(from: Rgb, to: Rgb, amount: number): Rgb {
  const t = Math.min(1, Math.max(0, amount));
  return {
    r: from.r + (to.r - from.r) * t,
    g: from.g + (to.g - from.g) * t,
    b: from.b + (to.b - from.b) * t,
  };
}

/** WCAG relative luminance, 0 (black) to 1 (white). */
export function luminance(color: Rgb): number {
  const channel = (n: number) => {
    const s = n / 255;
    return s <= 0.03928 ? s / 12.92 : ((s + 0.055) / 1.055) ** 2.4;
  };
  return 0.2126 * channel(color.r) + 0.7152 * channel(color.g) + 0.0722 * channel(color.b);
}

/** WCAG contrast ratio, 1 (same) to 21 (black on white). */
export function contrastRatio(a: Rgb, b: Rgb): number {
  const la = luminance(a);
  const lb = luminance(b);
  return (Math.max(la, lb) + 0.05) / (Math.min(la, lb) + 0.05);
}

/** Nudge a color toward the ink until it is readable on the background. */
function readable(color: Rgb, background: Rgb, ink: Rgb): Rgb {
  let current = color;
  for (let step = 0; step < 12 && contrastRatio(current, background) < PALETTE_MIN_CONTRAST; step++) {
    current = mix(current, ink, 0.12);
  }
  return current;
}

function rgba(color: Rgb, alpha: number): string {
  return `rgba(${Math.round(color.r)}, ${Math.round(color.g)}, ${Math.round(color.b)}, ${alpha})`;
}

/**
 * Build the full xterm theme from token values. Works for a dark and a light
 * token set alike: which one it is follows from the background luminance.
 */
export function buildTerminalTheme(tokens: TerminalTokens): ITheme {
  const background = parseColor(tokens.background) ?? BLACK;
  const fallbackInk = luminance(background) < 0.4 ? WHITE : BLACK;
  const foreground = parseColor(tokens.foreground) ?? fallbackInk;
  const dark = luminance(background) < luminance(foreground);
  const pick = (value: string) => parseColor(value) ?? foreground;

  const muted = readable(pick(tokens.muted), background, foreground);
  const accent = pick(tokens.accent);
  const normal = (value: string) => readable(pick(value), background, foreground);
  // Bright variants move toward the ink, which adds contrast in either theme.
  const bright = (value: string) => readable(mix(pick(value), foreground, 0.3), background, foreground);

  // Black stays close to the background in the dark theme so colored cells
  // with black text keep working. xterm's minimum contrast ratio lifts black
  // text that a program prints straight onto the default background.
  const black = dark ? mix(background, foreground, 0.1) : foreground;
  const white = dark ? mix(foreground, background, 0.16) : mix(foreground, background, 0.4);
  const brightWhite = dark ? foreground : mix(foreground, background, 0.52);

  return {
    background: toHex(background),
    foreground: toHex(foreground),
    cursor: toHex(accent),
    cursorAccent: toHex(background),
    selectionBackground: rgba(accent, 0.32),
    selectionInactiveBackground: rgba(muted, 0.26),
    black: toHex(black),
    red: toHex(normal(tokens.red)),
    green: toHex(normal(tokens.green)),
    yellow: toHex(normal(tokens.yellow)),
    blue: toHex(normal(tokens.blue)),
    magenta: toHex(normal(tokens.magenta)),
    cyan: toHex(normal(tokens.cyan)),
    white: toHex(readable(white, background, foreground)),
    brightBlack: toHex(muted),
    brightRed: toHex(bright(tokens.red)),
    brightGreen: toHex(bright(tokens.green)),
    brightYellow: toHex(bright(tokens.yellow)),
    brightBlue: toHex(bright(tokens.blue)),
    brightMagenta: toHex(bright(tokens.magenta)),
    brightCyan: toHex(bright(tokens.cyan)),
    brightWhite: toHex(readable(brightWhite, background, foreground)),
  };
}

/** Read the current token values from the document. */
export function readTerminalTokens(element: Element = document.documentElement): TerminalTokens {
  const style = getComputedStyle(element);
  const tokens = {} as TerminalTokens;
  for (const key of Object.keys(TERMINAL_TOKEN_NAMES) as TerminalTokenKey[]) {
    tokens[key] = style.getPropertyValue(TERMINAL_TOKEN_NAMES[key]).trim();
  }
  return tokens;
}
