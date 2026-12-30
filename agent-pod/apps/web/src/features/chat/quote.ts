/** Pure parts of "comment on selection": quote text, the outgoing message, box placement. */

export const MAX_QUOTE_CHARS = 2000;

/**
 * Clean up selected text for quoting: one kind of line break, no trailing
 * spaces, no runs of blank lines, and a cap on the length.
 */
export function normalizeQuote(raw: string, max = MAX_QUOTE_CHARS): string {
  const text = raw
    .replace(/\r\n?/g, '\n')
    .replace(/\u00a0/g, ' ')
    .replace(/[ \t]+\n/g, '\n')
    .replace(/\n{3,}/g, '\n\n')
    .trim();
  if (text.length <= max) return text;
  return `${text.slice(0, max).trimEnd()}...`;
}

/** Markdown quote lines. A blank line keeps its marker, so the quote stays one block. */
export function quoteLines(quote: string): string {
  return quote
    .split('\n')
    .map((line) => (line.trim() ? `> ${line}` : '>'))
    .join('\n');
}

export interface QuoteEntry {
  quote: string;
  comment: string;
}

/**
 * The text that goes to the agent: every quote with its comment under it,
 * then what was typed. Blocks are separated by one blank line.
 *
 * A slash command only works as the first thing in a message, so when the
 * typed text is one, it stays in front and the comments follow it.
 */
export function buildMessageText(notes: readonly QuoteEntry[], typed: string): string {
  const blocks: string[] = [];
  for (const note of notes) {
    const quote = quoteLines(note.quote);
    const comment = note.comment.trim();
    blocks.push(comment ? `${quote}\n\n${comment}` : quote);
  }
  const text = typed.trim();
  if (!text) return blocks.join('\n\n');
  if (/^\/[a-zA-Z]/.test(text)) return [text, ...blocks].join('\n\n');
  return [...blocks, text].join('\n\n');
}

export interface MessagePart {
  kind: 'quote' | 'text';
  text: string;
}

const QUOTE_LINE = /^>( |$)/;

/**
 * Split a sent message into quote blocks and plain text. Returns null unless
 * the message opens with a quote, so ordinary messages keep their exact text.
 * A quote block starts at the top or after a blank line, never mid paragraph.
 */
export function parseQuotedMessage(text: string): MessagePart[] | null {
  const lines = text.replace(/\r\n?/g, '\n').split('\n');
  if (!QUOTE_LINE.test(lines[0] ?? '')) return null;

  const parts: MessagePart[] = [];
  let plain: string[] = [];
  const flushPlain = () => {
    // Blank lines around a block are spacing, which the layout supplies.
    while (plain.length && !plain[0]?.trim()) plain.shift();
    while (plain.length && !plain[plain.length - 1]?.trim()) plain.pop();
    if (plain.length) parts.push({ kind: 'text', text: plain.join('\n') });
    plain = [];
  };

  let index = 0;
  while (index < lines.length) {
    const line = lines[index] ?? '';
    const afterBlank = index === 0 || !(lines[index - 1] ?? '').trim();
    if (afterBlank && QUOTE_LINE.test(line)) {
      flushPlain();
      const quoted: string[] = [];
      while (index < lines.length && QUOTE_LINE.test(lines[index] ?? '')) {
        quoted.push((lines[index] ?? '').replace(/^> ?/, ''));
        index += 1;
      }
      parts.push({ kind: 'quote', text: quoted.join('\n') });
      continue;
    }
    plain.push(line);
    index += 1;
  }
  flushPlain();
  return parts;
}

export interface Edges {
  left: number;
  top: number;
  right: number;
  bottom: number;
}

export interface PlaceOptions {
  /** Distance between the selection and the box. */
  gap?: number;
  /** Distance kept from the left and right edge of the area. */
  margin?: number;
  /** Go above the selection when there is no room below. Off on touch, where the system menu sits above. */
  flip?: boolean;
}

export interface Placed {
  left: number;
  top: number;
  placement: 'below' | 'above';
}

const clamp = (value: number, min: number, max: number) => Math.min(Math.max(value, min), Math.max(min, max));

/**
 * Where the comment box goes: under the end of the selection, lined up with
 * its last line. `bounds` is the area it may use, which ends above the
 * composer, so the box never sits under it. All values share one coordinate space.
 */
export function placeBox(
  anchor: Edges,
  size: { width: number; height: number },
  bounds: Edges,
  { gap = 8, margin = 8, flip = true }: PlaceOptions = {},
): Placed {
  const left = clamp(anchor.left, bounds.left + margin, bounds.right - margin - size.width);
  const lowest = bounds.bottom - size.height;
  const below = anchor.bottom + gap;
  const above = anchor.top - gap - size.height;
  if (below <= lowest) return { left, top: clamp(below, bounds.top, lowest), placement: 'below' };
  if (flip && above >= bounds.top) return { left, top: above, placement: 'above' };
  // No room on either side: stay in view, even if that covers part of the selection.
  return { left, top: clamp(below, bounds.top, lowest), placement: 'below' };
}

/** True when the selection end has left the visible area entirely. */
export function isOutOfView(anchor: Edges, bounds: Edges): boolean {
  return anchor.bottom < bounds.top || anchor.top > bounds.bottom;
}

/** Chip text: "1 comment", "3 comments". */
export function commentCountLabel(count: number): string {
  return `${count} ${count === 1 ? 'comment' : 'comments'}`;
}
