import { describe, expect, it } from 'vitest';
import {
  PALETTE_MIN_CONTRAST,
  buildTerminalTheme,
  contrastRatio,
  luminance,
  mix,
  parseColor,
  toHex,
  type TerminalTokens,
} from './theme.ts';

// The values of the dark and the light token sets in styles/tokens.css.
const DARK: TerminalTokens = {
  background: '#262624',
  foreground: '#faf9f5',
  muted: '#9c9a92',
  accent: '#d97757',
  red: '#ea4f4b',
  green: '#8fb573',
  yellow: '#e6b450',
  blue: '#7fa9d9',
  magenta: '#b39ae6',
  cyan: '#6fbdb0',
};

const LIGHT: TerminalTokens = {
  background: '#faf9f5',
  foreground: '#141413',
  muted: '#73726c',
  accent: '#c96442',
  red: '#b8362b',
  green: '#5f7d3a',
  yellow: '#a8730a',
  blue: '#346da8',
  magenta: '#7558b8',
  cyan: '#1c7a70',
};

const ANSI = [
  'black',
  'red',
  'green',
  'yellow',
  'blue',
  'magenta',
  'cyan',
  'white',
  'brightBlack',
  'brightRed',
  'brightGreen',
  'brightYellow',
  'brightBlue',
  'brightMagenta',
  'brightCyan',
  'brightWhite',
] as const;

function rgb(value: string | undefined) {
  const parsed = parseColor(value ?? '');
  if (!parsed) throw new Error(`not a color: ${String(value)}`);
  return parsed;
}

describe('parseColor', () => {
  it('reads the hex forms', () => {
    expect(parseColor('#fff')).toEqual({ r: 255, g: 255, b: 255 });
    expect(parseColor('#0D0E11')).toEqual({ r: 13, g: 14, b: 17 });
    expect(parseColor(' #3b82f680 ')).toEqual({ r: 59, g: 130, b: 246 });
  });

  it('reads rgb and rgba in both notations', () => {
    expect(parseColor('rgb(20, 22, 27)')).toEqual({ r: 20, g: 22, b: 27 });
    expect(parseColor('rgba(255, 255, 255, 0.08)')).toEqual({ r: 255, g: 255, b: 255 });
    expect(parseColor('rgb(20 22 27 / 50%)')).toEqual({ r: 20, g: 22, b: 27 });
  });

  it('rejects what it cannot read', () => {
    expect(parseColor('')).toBeNull();
    expect(parseColor('#12')).toBeNull();
    expect(parseColor('#ggg')).toBeNull();
    expect(parseColor('var(--sb-bg)')).toBeNull();
    expect(parseColor('rgb(1, 2)')).toBeNull();
  });
});

describe('color math', () => {
  it('formats and mixes', () => {
    expect(toHex({ r: 13, g: 14, b: 17 })).toBe('#0d0e11');
    expect(toHex(mix({ r: 0, g: 0, b: 0 }, { r: 255, g: 255, b: 255 }, 0.5))).toBe('#808080');
    expect(mix({ r: 10, g: 20, b: 30 }, { r: 200, g: 200, b: 200 }, 0)).toEqual({ r: 10, g: 20, b: 30 });
  });

  it('measures luminance and contrast on the WCAG scale', () => {
    expect(luminance({ r: 0, g: 0, b: 0 })).toBe(0);
    expect(luminance({ r: 255, g: 255, b: 255 })).toBeCloseTo(1, 5);
    expect(contrastRatio({ r: 0, g: 0, b: 0 }, { r: 255, g: 255, b: 255 })).toBeCloseTo(21, 5);
    expect(contrastRatio({ r: 90, g: 90, b: 90 }, { r: 90, g: 90, b: 90 })).toBe(1);
  });
});

describe.each([
  ['dark', DARK],
  ['light', LIGHT],
])('buildTerminalTheme with the %s tokens', (_name, tokens) => {
  const theme = buildTerminalTheme(tokens);
  const background = rgb(theme.background);

  it('takes background, text and cursor straight from the tokens', () => {
    expect(theme.background).toBe(tokens.background);
    expect(theme.foreground).toBe(tokens.foreground);
    expect(theme.cursor).toBe(tokens.accent);
    expect(theme.cursorAccent).toBe(tokens.background);
  });

  it('defines all 16 ANSI colors as hex', () => {
    for (const name of ANSI) expect(theme[name], name).toMatch(/^#[0-9a-f]{6}$/);
  });

  it('keeps every color except black readable on the background', () => {
    for (const name of ANSI) {
      // Black is the one color that is meant to sit close to a dark background.
      if (name === 'black') continue;
      expect(contrastRatio(rgb(theme[name]), background), name).toBeGreaterThanOrEqual(PALETTE_MIN_CONTRAST);
    }
    expect(contrastRatio(rgb(theme.foreground), background)).toBeGreaterThan(12);
  });

  it('makes black visibly different from the background', () => {
    expect(theme.black).not.toBe(theme.background);
  });

  it('gives bright colors more contrast than their normal variants', () => {
    for (const name of ['Red', 'Green', 'Yellow', 'Blue', 'Magenta', 'Cyan'] as const) {
      const normal = contrastRatio(rgb(theme[name.toLowerCase() as 'red']), background);
      const bright = contrastRatio(rgb(theme[`bright${name}`]), background);
      expect(bright, name).toBeGreaterThan(normal);
    }
  });

  it('uses a translucent accent for the selection', () => {
    expect(theme.selectionBackground).toMatch(/^rgba\(\d+, \d+, \d+, 0\.32\)$/);
  });
});

describe('buildTerminalTheme', () => {
  it('produces different palettes for the two themes', () => {
    const dark = buildTerminalTheme(DARK);
    const light = buildTerminalTheme(LIGHT);
    expect(dark.background).not.toBe(light.background);
    expect(dark.red).not.toBe(light.red);
    // Text printed "white" must still show on the light background.
    expect(luminance(rgb(light.white))).toBeLessThan(luminance(rgb(light.background)));
    expect(luminance(rgb(dark.white))).toBeGreaterThan(luminance(rgb(dark.background)));
  });

  it('keeps a dark black for colored cells in the dark theme and uses the ink in the light one', () => {
    expect(luminance(rgb(buildTerminalTheme(DARK).black))).toBeLessThan(0.05);
    expect(buildTerminalTheme(LIGHT).black).toBe(LIGHT.foreground);
  });

  it('accepts the rgb() form computed styles may return', () => {
    const theme = buildTerminalTheme({ ...DARK, background: 'rgb(38, 38, 36)', red: 'rgb(234, 79, 75)' });
    expect(theme.background).toBe('#262624');
    expect(theme.red).toBe('#ea4f4b');
  });

  it('falls back to black and white when the tokens are missing', () => {
    const empty = Object.fromEntries(Object.keys(DARK).map((key) => [key, ''])) as TerminalTokens;
    const theme = buildTerminalTheme(empty);
    expect(theme.background).toBe('#000000');
    expect(theme.foreground).toBe('#ffffff');
    expect(theme.red).toBe('#ffffff');
  });

  it('lifts a token that is too dim for the background', () => {
    const theme = buildTerminalTheme({ ...DARK, blue: '#101828' });
    expect(theme.blue).not.toBe('#101828');
    expect(contrastRatio(rgb(theme.blue), rgb(theme.background))).toBeGreaterThanOrEqual(PALETTE_MIN_CONTRAST);
  });
});
