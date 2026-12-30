import { isBlank, isElement, textOf, walkElements, type HElement, type HRoot } from './hast.ts';

export type CalloutTone = 'tldr' | 'action' | 'note' | 'tip' | 'warning';

export interface CalloutMatch {
  tone: CalloutTone;
  /** The label as the author wrote it, without the colon. */
  label: string;
}

const TONES: Record<string, CalloutTone> = {
  'tl;dr': 'tldr',
  'action needed': 'action',
  action: 'action',
  'от тебя': 'action',
  note: 'note',
  tip: 'tip',
  warning: 'warning',
};

/** Recognize the bold text that opens a callout: "TL;DR", "Action needed:", "Note" and so on. */
export function matchCalloutLabel(raw: string): CalloutMatch | null {
  const label = raw
    .replace(/\s+/g, ' ')
    .trim()
    .replace(/\s*:$/, '');
  const tone = TONES[label.toLowerCase()];
  return tone ? { tone, label } : null;
}

/**
 * Turn a blockquote that opens with a bold label into a callout. The label
 * (and the colon after it) is removed from the content and stored on the
 * element as `data-callout` / `data-callout-label` for the renderer.
 */
export function applyCallout(blockquote: HElement): CalloutMatch | null {
  const first = blockquote.children.find((child) => !isBlank(child));
  if (!isElement(first, 'p')) return null;
  const lead = first.children.find((child) => !isBlank(child));
  if (!isElement(lead, 'strong')) return null;
  const match = matchCalloutLabel(textOf(lead));
  if (!match) return null;

  const rest = first.children.slice(first.children.indexOf(lead) + 1);
  // Drop what only separated the label from the text: a colon, spaces, a line break.
  while (rest.length) {
    const next = rest[0]!;
    if (next.type === 'text') {
      const trimmed = next.value.replace(/^\s*:?\s*/, '');
      if (trimmed) {
        rest[0] = { type: 'text', value: trimmed };
        break;
      }
      rest.shift();
    } else if (isElement(next, 'br')) {
      rest.shift();
    } else {
      break;
    }
  }
  if (rest.length) first.children = rest;
  else blockquote.children = blockquote.children.filter((child) => child !== first);

  blockquote.properties = { ...blockquote.properties, dataCallout: match.tone, dataCalloutLabel: match.label };
  return match;
}

/** rehype plugin: mark every callout blockquote in the tree. */
export function rehypeCallouts() {
  return (tree: HRoot): void => {
    walkElements(tree, (element) => {
      if (element.tagName === 'blockquote') applyCallout(element);
    });
  };
}
