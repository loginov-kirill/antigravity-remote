/** Font settings shared by the terminal and the size estimate below. */
export const TERMINAL_FONT_SIZE = 12.5;
export const TERMINAL_LINE_HEIGHT = 1.1;
/** Space between the terminal text and the panel edge, in pixels. */
export const TERMINAL_PADDING = 8;

export interface Grid {
  cols: number;
  rows: number;
}

export const DEFAULT_GRID: Grid = { cols: 80, rows: 24 };

// JetBrains Mono advances 0.6em per character. The row height is what xterm
// measures for this font size and line height.
const CELL_WIDTH = TERMINAL_FONT_SIZE * 0.6;
const CELL_HEIGHT = 18.5;
/** xterm keeps this much of the width free for its scrollbar. */
const SCROLLBAR_WIDTH = 15;

/**
 * A terminal has to be created with a size before any xterm exists to measure
 * one. This guess from the panel's pixel size is close enough that the first
 * prompt does not visibly reflow once the real fit arrives.
 */
export function estimateGrid(width: number, height: number): Grid {
  if (!(width > 0) || !(height > 0)) return DEFAULT_GRID;
  const cols = Math.floor((width - TERMINAL_PADDING * 2 - SCROLLBAR_WIDTH) / CELL_WIDTH);
  const rows = Math.floor((height - TERMINAL_PADDING * 2) / CELL_HEIGHT);
  return {
    cols: Math.min(400, Math.max(20, cols)),
    rows: Math.min(200, Math.max(5, rows)),
  };
}
