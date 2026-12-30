/** The YAML header of a command, skill or agent file, as far as Pod needs it. */
export interface FrontMatter {
  name?: string;
  description?: string;
  argumentHint?: string;
}

const KEYS: Record<string, keyof FrontMatter> = {
  name: 'name',
  description: 'description',
  'argument-hint': 'argumentHint',
};

function unquote(value: string): string {
  return value.trim().replace(/^["']|["']$/g, '');
}

/**
 * Reads the leading `---` block: flat `key: value` pairs, plus the folded and
 * literal forms (`description: >-` with the text indented underneath), which
 * skills use for their long descriptions.
 */
export function readFrontMatter(text: string): FrontMatter {
  const match = /^---\r?\n([\s\S]*?)\r?\n---/.exec(text);
  if (!match) return {};
  const out: FrontMatter = {};
  const lines = (match[1] as string).split(/\r?\n/);

  for (let index = 0; index < lines.length; index += 1) {
    const line = lines[index] as string;
    const pair = /^([A-Za-z-]+):\s*(.*)$/.exec(line);
    if (!pair) continue;
    const key = KEYS[pair[1] as string];
    if (!key) continue;
    const raw = (pair[2] as string).trim();

    // A block scalar: the value is the indented lines that follow.
    if (/^[>|][-+]?\d*$/.test(raw)) {
      const folded = raw.startsWith('>');
      const block: string[] = [];
      while (index + 1 < lines.length) {
        const next = lines[index + 1] as string;
        if (next.trim() && !/^\s/.test(next)) break;
        block.push(next.trim());
        index += 1;
      }
      const value = folded ? block.join(' ').replace(/\s+/g, ' ').trim() : block.join('\n').trim();
      if (value) out[key] = value;
      continue;
    }

    const value = unquote(raw);
    if (value) out[key] = value;
  }
  return out;
}
