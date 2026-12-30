import { textOf, type HElement } from './hast.ts';

/** A list item the reader ticked in an answer. */
export interface SelectedItem {
  /** Stable identity: transcript item, markdown block and source offset. */
  key: string;
  text: string;
}

// Nested lists have their own boxes, and the task checkbox is not text.
const SKIPPED = new Set(['ul', 'ol', 'input', 'button']);

/** The text of one list item, without its nested lists, on a single line. */
export function listItemPlainText(li: HElement): string {
  let out = '';
  for (const child of li.children) out += textOf(child, SKIPPED);
  return out.replace(/\s+/g, ' ').trim();
}

/** Position of a key in pick order, starting at 1. Zero when it is not selected. */
export function orderOf(items: readonly SelectedItem[] | undefined, key: string): number {
  if (!items) return 0;
  return items.findIndex((item) => item.key === key) + 1;
}

/** Add the item at the end of the pick order, or remove it when it is already there. */
export function toggleSelected(items: readonly SelectedItem[], item: SelectedItem): SelectedItem[] {
  if (items.some((existing) => existing.key === item.key)) return items.filter((existing) => existing.key !== item.key);
  return [...items, item];
}

/** The block that "Insert" puts into the composer. */
export function formatSelectedItems(items: readonly { text: string }[]): string {
  if (!items.length) return '';
  return ['Selected items:', ...items.map((item, index) => `${index + 1}. ${item.text}`)].join('\n');
}

/** Append a block to an existing draft, separated by one empty line. */
export function appendToDraft(draft: string, block: string): string {
  if (!block) return draft;
  const head = draft.replace(/\s+$/, '');
  return head ? `${head}\n\n${block}` : block;
}
