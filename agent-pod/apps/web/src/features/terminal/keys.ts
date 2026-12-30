/**
 * Keys a phone keyboard lacks, and the translation a hardware Ctrl key would
 * apply. Pure, so the on-screen key bar can be tested without a terminal.
 */

export type ArrowKey = 'up' | 'down' | 'left' | 'right';
export type BarKey = 'esc' | 'tab' | ArrowKey | '|' | '/' | '-' | '~';

export interface KeyContext {
  /** The sticky Ctrl modifier is armed. */
  ctrl: boolean;
  /** The program switched the cursor keys to application mode (vim, less, htop). */
  applicationCursor: boolean;
}

const ARROW_FINAL: Record<ArrowKey, string> = { up: 'A', down: 'B', right: 'C', left: 'D' };

/** Punctuation that shares a control code with a neighbour on a US keyboard. */
const CTRL_PUNCTUATION: Record<string, string> = {
  ' ': '\x00',
  '/': '\x1f',
  '-': '\x1f',
  '~': '\x1e',
  '|': '\x1c',
  '?': '\x7f',
};

/**
 * Ctrl plus one typed character. Letters and `@ [ \ ] ^ _` map to the control
 * code with the same low five bits, so Ctrl + C is 0x03. Anything without a
 * control code is returned unchanged.
 */
export function applyCtrl(input: string): string {
  if (input.length !== 1) return input;
  const punctuation = CTRL_PUNCTUATION[input];
  if (punctuation !== undefined) return punctuation;
  let code = input.charCodeAt(0);
  if (code >= 0x61 && code <= 0x7a) code -= 0x20;
  if (code >= 0x40 && code <= 0x5f) return String.fromCharCode(code & 0x1f);
  return input;
}

function isArrow(key: BarKey): key is ArrowKey {
  return key === 'up' || key === 'down' || key === 'left' || key === 'right';
}

/** The bytes a key of the bar sends to the terminal. */
export function keySequence(key: BarKey, context: KeyContext): string {
  if (key === 'esc') return '\x1b';
  if (key === 'tab') return '\t';
  if (isArrow(key)) {
    const final = ARROW_FINAL[key];
    // The modifier form is the same in both cursor modes.
    if (context.ctrl) return `\x1b[1;5${final}`;
    return context.applicationCursor ? `\x1bO${final}` : `\x1b[${final}`;
  }
  return context.ctrl ? applyCtrl(key) : key;
}

/** Keys of the bar in display order. Ctrl is rendered separately as a toggle. */
export const BAR_KEYS: readonly { key: BarKey; label: string }[] = [
  { key: 'esc', label: 'Esc' },
  { key: 'tab', label: 'Tab' },
  { key: 'left', label: 'Left' },
  { key: 'up', label: 'Up' },
  { key: 'down', label: 'Down' },
  { key: 'right', label: 'Right' },
  { key: '|', label: '|' },
  { key: '/', label: '/' },
  { key: '-', label: '-' },
  { key: '~', label: '~' },
];
