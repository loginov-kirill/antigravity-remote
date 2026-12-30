/** Small text measurements shared by the viewer and the editor. */

/** Width of a tab stop in columns. Matches `tab-size` in files.css. */
export const TAB_COLUMNS = 4;

/** Number of lines the way an editor counts them: a trailing newline starts one more. */
export function countLines(text: string): number {
  let lines = 1;
  for (let i = text.indexOf('\n'); i !== -1; i = text.indexOf('\n', i + 1)) lines++;
  return lines;
}

/** Line numbers "1\n2\n3" for a gutter drawn as one block of text. */
export function gutterText(lines: number): string {
  let out = '';
  for (let n = 1; n <= lines; n++) out += n === 1 ? '1' : `\n${n}`;
  return out;
}

/** Columns of the widest line, counting a tab as a full tab stop. */
export function longestLine(text: string): number {
  let longest = 0;
  let current = 0;
  for (let i = 0; i < text.length; i++) {
    const code = text.charCodeAt(i);
    if (code === 10) {
      if (current > longest) longest = current;
      current = 0;
    } else {
      current += code === 9 ? TAB_COLUMNS : 1;
    }
  }
  return Math.max(longest, current);
}

/** The `@path` reference Claude Code understands. Paths with spaces need quotes. */
export function mentionFor(path: string): string {
  return /\s/.test(path) ? `@"${path}"` : `@${path}`;
}

/** Append a file mention to a composer draft, separated by exactly one space. */
export function appendMention(draft: string, path: string): string {
  const gap = draft && !/\s$/.test(draft) ? ' ' : '';
  return `${draft}${gap}${mentionFor(path)} `;
}
