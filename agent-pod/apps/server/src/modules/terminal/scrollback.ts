/**
 * The recent output of one terminal, kept so a client that attaches later (a
 * phone joining a desktop session, a page reload) can repaint the screen.
 *
 * The buffer is cut from the front as it grows. A blind cut can land inside
 * an escape sequence or between the two halves of a surrogate pair, and the
 * replay would then start with garbage such as "38;5;12m". The dropped part
 * is therefore walked with a small escape-sequence state machine and the cut
 * moves forward to the first position where a terminal would be back in its
 * ground state.
 *
 * Private modes switched in the dropped part (alternate screen, bracketed
 * paste, mouse reporting, cursor visibility) would be lost with it, so their
 * last values are remembered and replayed in front of the text.
 *
 * The replay also leaves out the requests a program sent to the terminal
 * (see QUERIES below), because a recording must not ask its questions again.
 */

/** Characters kept per terminal. For terminal output this is close to the byte count. */
export const SCROLLBACK_LIMIT = 256 * 1024;

/** A runaway stream of mode switches must not grow the replay prefix without bound. */
const MAX_TRACKED_MODES = 64;

/**
 * Sequences that make a terminal emulator answer. They were answered, or
 * timed out, when the program first sent them. Replayed into a fresh
 * emulator they would be answered again, and that answer reaches the program
 * as if the user had typed it: stray text at the shell prompt after every
 * reconnect. Only the replay drops them. Live output is never filtered.
 */
const QUERY_PATTERNS = [
  /\x1b\[[>=]?[0-9;]*c/, // device attributes (DA1, DA2, DA3)
  /\x1b\[\??[0-9;]*n/, // status reports, cursor position included
  /\x1b\[\??[0-9;]*\$p/, // mode requests (DECRQM)
  /\x1b\[>[0-9;]*q/, // terminal name and version (XTVERSION)
  /\x1b\[\?u/, // keyboard protocol flags
  /\x1b\](?:4|1[0-9]|52);(?:[^\x07\x1b]*;)?\?(?:\x07|\x1b\\)/, // palette, color and clipboard queries
  /\x1bP[$+]q[^\x1b]*\x1b\\/, // setting and capability requests (DECRQSS, XTGETTCAP)
];
const QUERIES = new RegExp(QUERY_PATTERNS.map((pattern) => pattern.source).join('|'), 'g');

const GROUND = 0;
const ESC = 1;
const ESC_INTERMEDIATE = 2;
const CSI = 3;
/** Operating system command: ends with BEL or the string terminator. */
const OSC = 4;
/** DCS, SOS, PM and APC strings: end with the string terminator only. */
const STRING = 5;
const OSC_ESC = 6;
const STRING_ESC = 7;

function isLowSurrogate(code: number): boolean {
  return code >= 0xdc00 && code <= 0xdfff;
}

export class Scrollback {
  private text = '';
  private readonly modes = new Map<number, boolean>();
  private readonly slack: number;

  /**
   * @param limit characters to keep after a trim
   * @param slack extra characters allowed before the next trim, so the buffer
   *              is not rescanned on every small write
   */
  constructor(
    private readonly limit = SCROLLBACK_LIMIT,
    slack?: number,
  ) {
    this.slack = slack ?? Math.ceil(limit / 4);
  }

  /** Characters of raw output currently held, without the mode prefix. */
  get length(): number {
    return this.text.length;
  }

  append(data: string): void {
    this.text += data;
    if (this.text.length > this.limit + this.slack) this.trim();
  }

  /** What a newly attached client should write into an empty terminal. */
  snapshot(): string {
    let prefix = '';
    for (const [mode, on] of this.modes) prefix += `\x1b[?${mode}${on ? 'h' : 'l'}`;
    return prefix + this.text.replace(QUERIES, '');
  }

  /**
   * Drop the oldest output. The buffer always starts in the ground state
   * (the stream start, or an earlier clean cut), so walking it from index 0
   * tells exactly where sequences begin and end.
   */
  private trim(): void {
    const text = this.text;
    const target = text.length - this.limit;
    let state = GROUND;
    let paramsStart = 0;
    let cut = -1;

    for (let i = 0; i < text.length; i++) {
      const c = text.charCodeAt(i);
      switch (state) {
        case GROUND:
          if (i >= target && !isLowSurrogate(c)) {
            cut = i;
          } else if (c === 0x1b) {
            state = ESC;
          } else if (c === 0x9b) {
            state = CSI;
            paramsStart = i + 1;
          } else if (c === 0x9d) {
            state = OSC;
          } else if (c === 0x90 || c === 0x98 || c === 0x9e || c === 0x9f) {
            state = STRING;
          }
          break;
        case ESC:
          if (c === 0x5b) {
            state = CSI;
            paramsStart = i + 1;
          } else if (c === 0x5d) {
            state = OSC;
          } else if (c === 0x50 || c === 0x58 || c === 0x5e || c === 0x5f) {
            state = STRING;
          } else if (c >= 0x20 && c <= 0x2f) {
            state = ESC_INTERMEDIATE;
          } else if (c !== 0x1b) {
            state = GROUND;
          }
          break;
        case ESC_INTERMEDIATE:
          if (c === 0x1b) state = ESC;
          else if (c < 0x20 || c > 0x2f) state = GROUND;
          break;
        case CSI:
          if (c >= 0x40 && c <= 0x7e) {
            if (c === 0x68 || c === 0x6c) this.noteModes(text.slice(paramsStart, i), c === 0x68);
            state = GROUND;
          } else if (c === 0x1b) {
            state = ESC;
          } else if (c === 0x18 || c === 0x1a || c > 0x7e) {
            state = GROUND;
          }
          // Parameters, intermediates and embedded control characters keep the sequence open.
          break;
        case OSC:
          if (c === 0x07 || c === 0x9c || c === 0x18 || c === 0x1a) state = GROUND;
          else if (c === 0x1b) state = OSC_ESC;
          break;
        case STRING:
          if (c === 0x9c || c === 0x18 || c === 0x1a) state = GROUND;
          else if (c === 0x1b) state = STRING_ESC;
          break;
        default:
          // ESC inside a string: "\" completes the terminator, anything else
          // aborts the string and starts a new sequence with this character.
          if (c === 0x5c) {
            state = GROUND;
          } else {
            state = ESC;
            i--;
          }
          break;
      }
      if (cut !== -1) break;
    }

    if (cut === -1) {
      if (state === GROUND) {
        // A sequence that began before the target ended on the very last character.
        cut = text.length;
      } else {
        // One sequence is longer than the whole window (an inline image, say).
        // Nothing clean exists, so cut where the size limit asks for it.
        cut = isLowSurrogate(text.charCodeAt(target)) ? target + 1 : target;
      }
    }
    this.text = text.slice(cut);
  }

  /** Record `CSI ? Pm h` and `CSI ? Pm l`, the DEC private mode switches. */
  private noteModes(params: string, on: boolean): void {
    if (params.charCodeAt(0) !== 0x3f) return;
    for (const part of params.slice(1).split(';')) {
      const mode = Number(part);
      if (!Number.isInteger(mode) || mode <= 0) continue;
      if (!this.modes.has(mode) && this.modes.size >= MAX_TRACKED_MODES) continue;
      this.modes.set(mode, on);
    }
  }
}
