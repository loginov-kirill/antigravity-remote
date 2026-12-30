import { describe, expect, it } from 'vitest';
import {
  buildMessageText,
  commentCountLabel,
  isOutOfView,
  MAX_QUOTE_CHARS,
  normalizeQuote,
  parseQuotedMessage,
  placeBox,
  quoteLines,
} from './quote.ts';

describe('normalizeQuote', () => {
  it('trims the ends and keeps line breaks', () => {
    expect(normalizeQuote('  first line\nsecond line  \n')).toBe('first line\nsecond line');
  });

  it('uses one kind of line break and drops trailing spaces', () => {
    expect(normalizeQuote('a  \r\nb\t\rc')).toBe('a\nb\nc');
  });

  it('keeps one blank line between paragraphs, never more', () => {
    expect(normalizeQuote('one\n\n\n\n\ntwo\n\nthree')).toBe('one\n\ntwo\n\nthree');
  });

  it('turns non-breaking spaces into plain ones', () => {
    expect(normalizeQuote('a\u00a0b')).toBe('a b');
  });

  it('is empty for whitespace only', () => {
    expect(normalizeQuote(' \n\t \n')).toBe('');
  });

  it('caps a long selection and says so with three dots', () => {
    const quote = normalizeQuote('x'.repeat(MAX_QUOTE_CHARS + 500));
    expect(quote).toHaveLength(MAX_QUOTE_CHARS + 3);
    expect(quote.endsWith('...')).toBe(true);
    expect(normalizeQuote('y'.repeat(MAX_QUOTE_CHARS))).toHaveLength(MAX_QUOTE_CHARS);
  });

  it('does not leave a space before the dots when the cut lands after one', () => {
    expect(normalizeQuote('ab cd', 3)).toBe('ab...');
  });
});

describe('quoteLines', () => {
  it('marks every line', () => {
    expect(quoteLines('first\nsecond')).toBe('> first\n> second');
  });

  it('keeps a blank line inside the quote as a bare marker', () => {
    expect(quoteLines('one\n\ntwo')).toBe('> one\n>\n> two');
  });
});

describe('buildMessageText', () => {
  const quoted = { quote: 'first line of the quote\nsecond line of the quote', comment: 'The comment text' };

  it('puts the quote, a blank line and the comment, in that order', () => {
    expect(buildMessageText([quoted], '')).toBe(
      '> first line of the quote\n> second line of the quote\n\nThe comment text',
    );
  });

  it('adds the typed text after a blank line', () => {
    expect(buildMessageText([quoted], '  Please fix both.  ')).toBe(
      '> first line of the quote\n> second line of the quote\n\nThe comment text\n\nPlease fix both.',
    );
  });

  it('sends a quote with no comment as the quote block alone', () => {
    expect(buildMessageText([{ quote: 'just this', comment: '   ' }], '')).toBe('> just this');
    expect(buildMessageText([{ quote: 'just this', comment: '' }], 'and then?')).toBe('> just this\n\nand then?');
  });

  it('separates several comments with one blank line each, in the order they were made', () => {
    const text = buildMessageText(
      [
        { quote: 'alpha', comment: 'one' },
        { quote: 'beta', comment: '' },
        { quote: 'gamma\ndelta', comment: 'three' },
      ],
      'typed',
    );
    expect(text).toBe('> alpha\n\none\n\n> beta\n\n> gamma\n> delta\n\nthree\n\ntyped');
  });

  it('is the typed text alone when there are no comments', () => {
    expect(buildMessageText([], '  hello  ')).toBe('hello');
  });

  it('keeps a slash command in front, so Claude Code still sees it as a command', () => {
    expect(buildMessageText([{ quote: 'this part', comment: 'too long' }], '/review focus here')).toBe(
      '/review focus here\n\n> this part\n\ntoo long',
    );
    // A path or a lone slash is ordinary text.
    expect(buildMessageText([{ quote: 'q', comment: '' }], '/ what?')).toBe('> q\n\n/ what?');
    expect(buildMessageText([], '   ')).toBe('');
  });
});

describe('parseQuotedMessage', () => {
  it('leaves a message that does not open with a quote alone', () => {
    expect(parseQuotedMessage('hello\n> not a leading quote')).toBeNull();
    expect(parseQuotedMessage('>no space, so not a quote')).toBeNull();
    expect(parseQuotedMessage('')).toBeNull();
  });

  it('reads back what buildMessageText wrote', () => {
    const text = buildMessageText(
      [
        { quote: 'alpha\n\nbeta', comment: 'one' },
        { quote: 'gamma', comment: '' },
      ],
      'typed text\nsecond line',
    );
    expect(parseQuotedMessage(text)).toEqual([
      { kind: 'quote', text: 'alpha\n\nbeta' },
      { kind: 'text', text: 'one' },
      { kind: 'quote', text: 'gamma' },
      { kind: 'text', text: 'typed text\nsecond line' },
    ]);
  });

  it('handles a quote with nothing after it', () => {
    expect(parseQuotedMessage('> only a quote')).toEqual([{ kind: 'quote', text: 'only a quote' }]);
  });

  it('does not start a quote in the middle of a paragraph', () => {
    expect(parseQuotedMessage('> q\n\nline one\n> still text')).toEqual([
      { kind: 'quote', text: 'q' },
      { kind: 'text', text: 'line one\n> still text' },
    ]);
  });

  it('ends the quote at the first line without a marker', () => {
    expect(parseQuotedMessage('> q\ncomment right under it')).toEqual([
      { kind: 'quote', text: 'q' },
      { kind: 'text', text: 'comment right under it' },
    ]);
  });

  it('accepts Windows line breaks', () => {
    expect(parseQuotedMessage('> q\r\n\r\ncomment')).toEqual([
      { kind: 'quote', text: 'q' },
      { kind: 'text', text: 'comment' },
    ]);
  });
});

describe('placeBox', () => {
  const bounds = { left: 0, top: 100, right: 800, bottom: 600 };
  const size = { width: 340, height: 40 };

  it('goes under the end of the selection, lined up with its last line', () => {
    const placed = placeBox({ left: 200, top: 300, right: 420, bottom: 320 }, size, bounds);
    expect(placed).toEqual({ left: 200, top: 328, placement: 'below' });
  });

  it('flips above when there is no room below', () => {
    const placed = placeBox({ left: 200, top: 560, right: 420, bottom: 580 }, size, bounds);
    expect(placed).toEqual({ left: 200, top: 512, placement: 'above' });
  });

  it('never reaches past the bottom of the area, where the composer starts', () => {
    for (const bottom of [100, 300, 559, 560, 590, 900]) {
      const placed = placeBox({ left: 10, top: bottom - 20, right: 60, bottom }, size, bounds, { flip: false });
      expect(placed.top + size.height).toBeLessThanOrEqual(bounds.bottom);
      expect(placed.top).toBeGreaterThanOrEqual(bounds.top);
    }
  });

  it('stays below on touch, clamped, instead of flipping', () => {
    const placed = placeBox({ left: 200, top: 560, right: 420, bottom: 580 }, size, bounds, { flip: false });
    expect(placed).toEqual({ left: 200, top: 560, placement: 'below' });
  });

  it('stays in view when the selection is taller than the area', () => {
    const placed = placeBox({ left: 200, top: 0, right: 420, bottom: 900 }, size, bounds);
    expect(placed).toEqual({ left: 200, top: 560, placement: 'below' });
  });

  it('keeps a margin from the left and right edge', () => {
    expect(placeBox({ left: -50, top: 300, right: 20, bottom: 320 }, size, bounds).left).toBe(8);
    expect(placeBox({ left: 700, top: 300, right: 790, bottom: 320 }, size, bounds).left).toBe(800 - 8 - 340);
  });

  it('pins to the left margin when the area is narrower than the box', () => {
    const narrow = { left: 0, top: 0, right: 300, bottom: 500 };
    expect(placeBox({ left: 120, top: 100, right: 200, bottom: 120 }, size, narrow).left).toBe(8);
  });

  it('comes back into view when the selection scrolled above the area', () => {
    const placed = placeBox({ left: 200, top: 20, right: 420, bottom: 40 }, size, bounds);
    expect(placed.top).toBe(bounds.top);
  });

  it('honors a custom gap', () => {
    expect(placeBox({ left: 200, top: 300, right: 420, bottom: 320 }, size, bounds, { gap: 2 }).top).toBe(322);
  });
});

describe('isOutOfView', () => {
  const bounds = { left: 0, top: 100, right: 800, bottom: 600 };

  it('is true only when the selection end left the area entirely', () => {
    expect(isOutOfView({ left: 0, top: 50, right: 10, bottom: 99 }, bounds)).toBe(true);
    expect(isOutOfView({ left: 0, top: 601, right: 10, bottom: 620 }, bounds)).toBe(true);
    expect(isOutOfView({ left: 0, top: 90, right: 10, bottom: 110 }, bounds)).toBe(false);
    expect(isOutOfView({ left: 0, top: 590, right: 10, bottom: 610 }, bounds)).toBe(false);
    expect(isOutOfView({ left: 0, top: 300, right: 10, bottom: 320 }, bounds)).toBe(false);
  });
});

describe('commentCountLabel', () => {
  it('counts in words', () => {
    expect(commentCountLabel(1)).toBe('1 comment');
    expect(commentCountLabel(3)).toBe('3 comments');
  });
});
