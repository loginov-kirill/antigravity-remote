import { describe, expect, it } from 'vitest';
import type { SlashCommandInfo } from '@pod/protocol';
import { applyToken, detectToken, filterCommands, pendingArgumentHint } from './tokens.ts';

describe('detectToken: slash commands', () => {
  it('opens on a lone slash', () => {
    expect(detectToken('/', 1)).toEqual({ kind: 'slash', query: '', start: 0, end: 1 });
  });

  it('reports what was typed after the slash', () => {
    expect(detectToken('/comp', 5)).toEqual({ kind: 'slash', query: 'comp', start: 0, end: 5 });
  });

  it('covers the whole first word when the caret is inside it', () => {
    expect(detectToken('/compact now', 3)).toEqual({ kind: 'slash', query: 'co', start: 0, end: 8 });
  });

  it('closes once the command is followed by a space', () => {
    expect(detectToken('/compact ', 9)).toBeNull();
    expect(detectToken('/compact keep the plan', 22)).toBeNull();
  });

  it('only counts at the very start of the draft', () => {
    expect(detectToken('run /compact', 12)).toBeNull();
    expect(detectToken(' /compact', 9)).toBeNull();
    expect(detectToken('see src/app', 11)).toBeNull();
  });

  it('accepts namespaced command names', () => {
    expect(detectToken('/plugin:review-pr', 17)?.query).toBe('plugin:review-pr');
  });
});

describe('detectToken: file mentions', () => {
  it('opens after an @ at the start of a word', () => {
    expect(detectToken('look at @src/ap', 15)).toEqual({ kind: 'mention', query: 'src/ap', start: 8, end: 15 });
    expect(detectToken('@read', 5)).toEqual({ kind: 'mention', query: 'read', start: 0, end: 5 });
  });

  it('reports an empty query right after the @', () => {
    expect(detectToken('open @', 6)).toEqual({ kind: 'mention', query: '', start: 5, end: 6 });
  });

  it('works on a later line and after an opening bracket', () => {
    expect(detectToken('first line\n@lib/ws', 18)).toMatchObject({ kind: 'mention', query: 'lib/ws', start: 11 });
    expect(detectToken('see (@pack', 10)).toMatchObject({ kind: 'mention', query: 'pack', start: 5 });
  });

  it('covers the rest of the word after the caret', () => {
    expect(detectToken('fix @src/app.ts please', 8)).toEqual({ kind: 'mention', query: 'src', start: 4, end: 15 });
  });

  it('ignores an @ inside a word and a finished mention', () => {
    expect(detectToken('mail name@host', 14)).toBeNull();
    expect(detectToken('see @src/app.ts ', 16)).toBeNull();
    expect(detectToken('a @ b', 5)).toBeNull();
  });

  it('prefers the command when the draft starts with a slash', () => {
    expect(detectToken('/@x', 3)?.kind).toBe('slash');
  });

  it('tolerates a caret outside the text', () => {
    expect(detectToken('/he', 99)).toEqual({ kind: 'slash', query: 'he', start: 0, end: 3 });
    expect(detectToken('', 0)).toBeNull();
  });
});

describe('applyToken', () => {
  it('replaces a command token and puts the caret after it', () => {
    const token = detectToken('/comp', 5)!;
    expect(applyToken('/comp', token, '/compact ')).toEqual({ text: '/compact ', caret: 9 });
  });

  it('inserts a mention at the caret and keeps the text around it', () => {
    const text = 'fix @sr please';
    const token = detectToken(text, 7)!;
    expect(applyToken(text, token, '@src/app.ts ')).toEqual({ text: 'fix @src/app.ts please', caret: 16 });
  });

  it('replaces the whole word the caret sits in', () => {
    const text = 'fix @src/old.ts';
    const token = detectToken(text, 8)!;
    expect(applyToken(text, token, '@src/new.ts ').text).toBe('fix @src/new.ts ');
  });
});

const commands: SlashCommandInfo[] = [
  { name: 'compact', description: 'Summarize the conversation', argumentHint: '[instructions]' },
  { name: 'review', description: 'Review a pull request', argumentHint: '<pr number>' },
  { name: 'plugin:compare', description: 'Compare two branches' },
  { name: 'init', description: 'Create a memory file for the project' },
];

describe('filterCommands', () => {
  it('returns everything for an empty query', () => {
    expect(filterCommands(commands, '').map((c) => c.name)).toEqual(['compact', 'review', 'plugin:compare', 'init']);
  });

  it('ranks name prefixes before other matches', () => {
    expect(filterCommands(commands, 'comp').map((c) => c.name)).toEqual(['compact', 'plugin:compare']);
  });

  it('matches the part after a namespace, any part of the name, then the description', () => {
    expect(filterCommands(commands, 'compare').map((c) => c.name)).toEqual(['plugin:compare']);
    expect(filterCommands(commands, 'vie').map((c) => c.name)).toEqual(['review']);
    expect(filterCommands(commands, 'memory').map((c) => c.name)).toEqual(['init']);
  });

  it('ignores case and returns nothing when nothing matches', () => {
    expect(filterCommands(commands, 'REV').map((c) => c.name)).toEqual(['review']);
    expect(filterCommands(commands, 'zzz')).toEqual([]);
  });
});

describe('pendingArgumentHint', () => {
  it('shows the hint while only the command is typed', () => {
    expect(pendingArgumentHint('/review ', commands)).toBe('<pr number>');
  });

  it('hides it once arguments are typed, before the space, or for unknown commands', () => {
    expect(pendingArgumentHint('/review 42', commands)).toBeNull();
    expect(pendingArgumentHint('/review', commands)).toBeNull();
    expect(pendingArgumentHint('/nope ', commands)).toBeNull();
    expect(pendingArgumentHint('/init ', commands)).toBeNull();
  });
});
