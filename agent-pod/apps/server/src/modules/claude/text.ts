import type { ReviewNote } from '@pod/protocol';

export const DEFAULT_TITLE = 'New session';
export const RESULT_LIMIT = 20_000;

/** Cut at a word boundary where one is close, and mark the cut with three dots. */
export function clip(text: string, max: number): string {
  if (text.length <= max) return text;
  const head = text.slice(0, max);
  const lastSpace = head.lastIndexOf(' ');
  const cut = lastSpace > max * 0.6 ? head.slice(0, lastSpace) : head;
  return `${cut.replace(/[\s.,;:!?-]+$/, '')}...`;
}

/** A session title from the first meaningful line of a prompt, or null when there is none. */
export function deriveTitle(prompt: string | null | undefined, max = 60): string | null {
  if (!prompt) return null;
  for (const raw of prompt.split('\n')) {
    const line = raw
      .replace(/^\s*(#{1,6}\s+|[-*+]\s+|>\s*|\d+[.)]\s+)/, '')
      .replace(/[`*_]/g, '')
      .replace(/\s+/g, ' ')
      .trim();
    if (line) return clip(line, max);
  }
  return null;
}

/** Plain-text preview of an assistant answer: markdown markers removed, whitespace collapsed. */
export function previewOf(text: string | null | undefined, max = 200): string | null {
  if (!text) return null;
  const plain = text
    .replace(/```[^\n]*\n?/g, ' ')
    .replace(/!\[([^\]]*)\]\([^)]*\)/g, '$1')
    .replace(/\[([^\]]+)\]\([^)]*\)/g, '$1')
    .replace(/^\s{0,3}(#{1,6}\s+|>\s?|[-*+]\s+|\d+[.)]\s+)/gm, '')
    .replace(/(\*\*|__|~~|`)/g, '')
    .replace(/(^|\s)[*_]([^*_\n]+)[*_](?=\s|[.,;:!?]|$)/g, '$1$2')
    .replace(/^\s*[-*_]{3,}\s*$/gm, ' ')
    .replace(/\|/g, ' ')
    .replace(/\s+/g, ' ')
    .trim();
  if (!plain) return null;
  return clip(plain, max);
}

export function truncate(text: string, max = RESULT_LIMIT): { text: string; truncated: boolean } {
  if (text.length <= max) return { text, truncated: false };
  return { text: text.slice(0, max), truncated: true };
}

/**
 * Copy a tool input with very long strings shortened. A Write call can carry
 * a whole file; the diff already shows it, and every transcript frame would
 * otherwise carry it twice.
 */
export function clampStrings(value: unknown, max = RESULT_LIMIT, depth = 0): unknown {
  if (typeof value === 'string') {
    return value.length > max ? `${value.slice(0, max)}\n... (${value.length - max} more characters)` : value;
  }
  if (value === null || typeof value !== 'object' || depth > 6) return value;
  if (Array.isArray(value)) return value.map((entry) => clampStrings(entry, max, depth + 1));
  const out: Record<string, unknown> = {};
  for (const [key, entry] of Object.entries(value)) out[key] = clampStrings(entry, max, depth + 1);
  return out;
}

/** Review notes as a block the agent can read: where, which line, and what the reviewer said. */
export function renderReviewNotes(notes: ReviewNote[]): string {
  if (notes.length === 0) return '';
  const lines = ['Review notes on the current changes:'];
  notes.forEach((note, index) => {
    const side = note.side === 'old' ? 'old side, the removed line' : 'new side';
    lines.push('');
    lines.push(`${index + 1}. ${note.path}, line ${note.line} (${side})`);
    const quoted = note.lineText.replace(/\s+$/, '');
    if (quoted.trim()) lines.push(`   > ${quoted}`);
    for (const part of note.note.trim().split('\n')) lines.push(`   ${part}`);
  });
  return lines.join('\n');
}

export function composeMessageText(text: string, notes: ReviewNote[] | undefined): string {
  const body = text.trim();
  const block = renderReviewNotes(notes ?? []);
  if (body && block) return `${body}\n\n${block}`;
  return body || block;
}

/** Text out of a tool_result `content`, which is a string or a list of content blocks. */
export function toolResultText(content: unknown): string {
  if (content === null || content === undefined) return '';
  if (typeof content === 'string') return content;
  if (!Array.isArray(content)) return safeJson(content);
  const parts: string[] = [];
  for (const block of content) {
    if (typeof block === 'string') {
      parts.push(block);
      continue;
    }
    if (!block || typeof block !== 'object') continue;
    const b = block as Record<string, unknown>;
    if (b.type === 'text' && typeof b.text === 'string') parts.push(b.text);
    else if (b.type === 'image') parts.push('[image]');
    else if (b.type === 'tool_reference' && typeof b.tool_name === 'string') parts.push(`[tool: ${b.tool_name}]`);
    else if (b.type === 'resource_link' && typeof b.uri === 'string') parts.push(`[resource: ${b.uri}]`);
    else if (typeof b.type === 'string') parts.push(`[${b.type}]`);
  }
  return parts.join('\n');
}

export function safeJson(value: unknown): string {
  try {
    return JSON.stringify(value) ?? '';
  } catch {
    return String(value);
  }
}

export function asRecord(value: unknown): Record<string, unknown> {
  return value !== null && typeof value === 'object' && !Array.isArray(value) ? (value as Record<string, unknown>) : {};
}

export function asString(value: unknown): string | null {
  return typeof value === 'string' ? value : null;
}
