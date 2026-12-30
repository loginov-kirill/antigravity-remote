import { describe, expect, it } from 'vitest';
import { estimateGrid, DEFAULT_GRID } from './grid.ts';
import { BAR_KEYS, applyCtrl, keySequence, type KeyContext } from './keys.ts';

const plain: KeyContext = { ctrl: false, applicationCursor: false };
const ctrl: KeyContext = { ctrl: true, applicationCursor: false };
const app: KeyContext = { ctrl: false, applicationCursor: true };

describe('applyCtrl', () => {
  it('turns Ctrl + C into 0x03 in either case', () => {
    expect(applyCtrl('c')).toBe('\x03');
    expect(applyCtrl('C')).toBe('\x03');
  });

  it('covers the whole alphabet', () => {
    expect(applyCtrl('a')).toBe('\x01');
    expect(applyCtrl('d')).toBe('\x04');
    expect(applyCtrl('l')).toBe('\x0c');
    expect(applyCtrl('r')).toBe('\x12');
    expect(applyCtrl('z')).toBe('\x1a');
  });

  it('maps the punctuation with a control code', () => {
    expect(applyCtrl('[')).toBe('\x1b');
    expect(applyCtrl('\\')).toBe('\x1c');
    expect(applyCtrl(']')).toBe('\x1d');
    expect(applyCtrl('_')).toBe('\x1f');
    expect(applyCtrl('@')).toBe('\x00');
    expect(applyCtrl(' ')).toBe('\x00');
    expect(applyCtrl('?')).toBe('\x7f');
  });

  it('leaves characters without a control code alone', () => {
    expect(applyCtrl('1')).toBe('1');
    expect(applyCtrl('.')).toBe('.');
    expect(applyCtrl('\u00e9')).toBe('\u00e9');
  });

  it('never touches longer input such as a paste or an escape sequence', () => {
    expect(applyCtrl('cd')).toBe('cd');
    expect(applyCtrl('\x1b[A')).toBe('\x1b[A');
    expect(applyCtrl('')).toBe('');
  });
});

describe('keySequence', () => {
  it('sends Esc and Tab as their control characters', () => {
    expect(keySequence('esc', plain)).toBe('\x1b');
    expect(keySequence('tab', plain)).toBe('\t');
    expect(keySequence('esc', ctrl)).toBe('\x1b');
  });

  it('sends cursor keys in normal mode', () => {
    expect(keySequence('up', plain)).toBe('\x1b[A');
    expect(keySequence('down', plain)).toBe('\x1b[B');
    expect(keySequence('right', plain)).toBe('\x1b[C');
    expect(keySequence('left', plain)).toBe('\x1b[D');
  });

  it('switches to SS3 sequences when the program asked for application cursor keys', () => {
    expect(keySequence('up', app)).toBe('\x1bOA');
    expect(keySequence('left', app)).toBe('\x1bOD');
  });

  it('adds the Ctrl modifier to cursor keys for word jumps', () => {
    expect(keySequence('right', ctrl)).toBe('\x1b[1;5C');
    expect(keySequence('left', { ctrl: true, applicationCursor: true })).toBe('\x1b[1;5D');
  });

  it('sends the symbols as typed', () => {
    for (const key of ['|', '/', '-', '~'] as const) expect(keySequence(key, plain)).toBe(key);
  });

  it('applies Ctrl to the symbols', () => {
    expect(keySequence('/', ctrl)).toBe('\x1f');
    expect(keySequence('|', ctrl)).toBe('\x1c');
    expect(keySequence('~', ctrl)).toBe('\x1e');
  });
});

describe('BAR_KEYS', () => {
  it('offers every key a phone keyboard lacks, once', () => {
    const keys = BAR_KEYS.map((entry) => entry.key);
    expect(keys).toEqual(['esc', 'tab', 'left', 'up', 'down', 'right', '|', '/', '-', '~']);
    expect(new Set(keys).size).toBe(keys.length);
  });

  it('labels every key for screen readers', () => {
    for (const entry of BAR_KEYS) expect(entry.label.length).toBeGreaterThan(0);
  });
});

describe('estimateGrid', () => {
  it('falls back to 80x24 without a measured size', () => {
    expect(estimateGrid(0, 0)).toEqual(DEFAULT_GRID);
    expect(estimateGrid(Number.NaN, 400)).toEqual(DEFAULT_GRID);
  });

  it('derives columns and rows from the pixel size', () => {
    const grid = estimateGrid(520, 600);
    expect(grid.cols).toBe(65);
    expect(grid.rows).toBeGreaterThan(25);
    expect(grid.rows).toBeLessThan(40);
  });

  it('grows with the panel and never returns an unusable grid', () => {
    expect(estimateGrid(1200, 900).cols).toBeGreaterThan(estimateGrid(520, 600).cols);
    expect(estimateGrid(40, 30)).toEqual({ cols: 20, rows: 5 });
  });
});
