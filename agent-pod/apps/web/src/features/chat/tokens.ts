import type { SlashCommandInfo } from '@pod/protocol';

/** The piece of the draft that the caret is completing. */
export interface ComposerToken {
  kind: 'slash' | 'mention';
  /** Text after the "/" or "@", up to the caret. */
  query: string;
  /** Range of the whole token in the draft, trigger character included. */
  start: number;
  end: number;
}

function wordEnd(text: string, from: number): number {
  let end = from;
  while (end < text.length && !/\s/.test(text[end]!)) end += 1;
  return end;
}

/**
 * Find the command or file mention being typed at the caret. A command only
 * counts as the first word of the draft. A mention starts with "@" at the
 * start of a word, so an address like "name@host" never opens the file list.
 */
export function detectToken(text: string, caret: number): ComposerToken | null {
  const at = Math.max(0, Math.min(caret, text.length));
  const before = text.slice(0, at);

  const slash = /^\/(\S*)$/.exec(before);
  if (slash) return { kind: 'slash', query: slash[1]!, start: 0, end: wordEnd(text, at) };

  const mention = /(?:^|[\s([{"'])@([^\s@]*)$/.exec(before);
  if (mention) {
    const query = mention[1]!;
    return { kind: 'mention', query, start: at - query.length - 1, end: wordEnd(text, at) };
  }
  return null;
}

/** Replace a token with its completion and report where the caret lands. */
export function applyToken(
  text: string,
  token: Pick<ComposerToken, 'start' | 'end'>,
  insert: string,
): { text: string; caret: number } {
  let tail = text.slice(token.end);
  // The completion brings its own trailing space.
  if (/\s$/.test(insert) && /^[ \t]/.test(tail)) tail = tail.slice(1);
  return { text: text.slice(0, token.start) + insert + tail, caret: token.start + insert.length };
}

/** Commands matching what was typed after "/": name prefix first, then name, then description. */
export function filterCommands(commands: readonly SlashCommandInfo[], query: string): SlashCommandInfo[] {
  const q = query.toLowerCase();
  if (!q) return [...commands];
  const ranked: { command: SlashCommandInfo; rank: number; index: number }[] = [];
  commands.forEach((command, index) => {
    const name = command.name.toLowerCase();
    let rank = -1;
    if (name.startsWith(q)) rank = 0;
    // "plugin:review" should be found by typing "review".
    else if (name.split(/[:/]/).some((part) => part.startsWith(q))) rank = 1;
    else if (name.includes(q)) rank = 2;
    else if (command.description.toLowerCase().includes(q)) rank = 3;
    if (rank >= 0) ranked.push({ command, rank, index });
  });
  ranked.sort((a, b) => a.rank - b.rank || a.index - b.index);
  return ranked.map((entry) => entry.command);
}

/** The argument hint to show while the draft is just "/name " with nothing after it. */
export function pendingArgumentHint(draft: string, commands: readonly SlashCommandInfo[]): string | null {
  const match = /^\/(\S+)[ \t]+$/.exec(draft);
  if (!match) return null;
  return commands.find((command) => command.name === match[1])?.argumentHint || null;
}
