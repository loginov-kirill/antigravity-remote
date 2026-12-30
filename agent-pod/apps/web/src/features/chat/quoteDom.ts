import { normalizeQuote, type Edges } from './quote.ts';

/** Attribute that marks a reply body whose text can be quoted. Its value is the transcript item id. */
export const QUOTE_ATTR = 'data-quote-id';

const HIGHLIGHT_NAME = 'chat-quote';
const FLASH_NAME = 'chat-quote-flash';

export interface QuoteTarget {
  /** The selected passage, kept so it can stay marked after the native selection is gone. */
  range: Range;
  quote: string;
  itemId: string;
}

function regionOf(node: Node): HTMLElement | null {
  const element = node instanceof Element ? node : node.parentElement;
  return element?.closest<HTMLElement>(`[${QUOTE_ATTR}]`) ?? null;
}

/**
 * The current selection as a quote, or null when it is not one: collapsed,
 * outside this conversation, or reaching into anything other than a single
 * reply body.
 */
export function readSelection(root: HTMLElement): QuoteTarget | null {
  const selection = document.getSelection();
  if (!selection || selection.rangeCount === 0 || selection.isCollapsed) return null;
  const range = selection.getRangeAt(0);
  const startRegion = regionOf(range.startContainer);
  const endRegion = regionOf(range.endContainer);
  const region = startRegion ?? endRegion;
  if (!region || !root.contains(region)) return null;
  if (startRegion && endRegion && startRegion !== endRegion) return null;

  // A triple click ends at the start of the next block, just outside the
  // body. That still counts, as long as no text out there is selected.
  const kept = range.cloneRange();
  if (!startRegion) {
    const head = document.createRange();
    head.setStart(range.startContainer, range.startOffset);
    head.setEnd(region, 0);
    if (head.toString().trim()) return null;
    kept.setStart(region, 0);
  }
  if (!endRegion) {
    const tail = document.createRange();
    tail.setStart(region, region.childNodes.length);
    tail.setEnd(range.endContainer, range.endOffset);
    if (tail.toString().trim()) return null;
    kept.setEnd(region, region.childNodes.length);
  }

  // The selection's own text follows the layout: line breaks between blocks, nothing from unselectable controls.
  const quote = normalizeQuote(selection.toString());
  const itemId = region.getAttribute(QUOTE_ATTR);
  if (!quote || !itemId) return null;
  return { range: kept, quote, itemId };
}

/** The last visible piece of a range: the end of the selection as the reader sees it. */
export function endEdges(range: Range): Edges | null {
  const rects = range.getClientRects();
  for (let index = rects.length - 1; index >= 0; index -= 1) {
    const rect = rects[index];
    if (rect && rect.width > 0 && rect.height > 0) {
      return { left: rect.left, top: rect.top, right: rect.right, bottom: rect.bottom };
    }
  }
  const box = range.getBoundingClientRect();
  if (!box.width && !box.height) return null;
  return { left: box.left, top: box.top, right: box.right, bottom: box.bottom };
}

function highlightRegistry(): HighlightRegistry | null {
  if (typeof CSS === 'undefined' || typeof Highlight === 'undefined') return null;
  return CSS.highlights ?? null;
}

/** Keep a passage marked without a selection. Does nothing where the browser cannot. */
export function markQuote(range: Range): void {
  try {
    highlightRegistry()?.set(HIGHLIGHT_NAME, new Highlight(range));
  } catch {
    // The mark is a nicety. Without it the box still works.
  }
}

export function unmarkQuote(): void {
  try {
    highlightRegistry()?.delete(HIGHLIGHT_NAME);
  } catch {
    // Nothing was marked.
  }
}

/** True for a press on something that has its own job, so it must not count as selecting text. */
export function isControl(target: EventTarget | null): boolean {
  return target instanceof Element && target.closest('button, a, input, textarea, select, summary, label, [role="button"]') !== null;
}

/**
 * Find a quote inside the reply it was taken from. Only its first line is
 * looked up: later lines sit in other blocks, where the page text and the
 * selected text differ in spacing.
 */
function findQuote(region: HTMLElement, quote: string): Range | null {
  const needle = (quote.split('\n')[0] ?? '').trim();
  if (!needle) return null;
  const walker = document.createTreeWalker(region, NodeFilter.SHOW_TEXT, {
    // Controls inside a reply are not part of its text, and never part of a quote.
    acceptNode: (node) =>
      node.parentElement?.closest('button, .chat-code-head') ? NodeFilter.FILTER_REJECT : NodeFilter.FILTER_ACCEPT,
  });
  const nodes: { node: Text; start: number }[] = [];
  let text = '';
  for (let node = walker.nextNode(); node; node = walker.nextNode()) {
    nodes.push({ node: node as Text, start: text.length });
    text += node.nodeValue ?? '';
  }
  const from = text.indexOf(needle);
  if (from < 0) return null;
  const to = from + needle.length;
  const at = (offset: number, end: boolean) => {
    for (let index = nodes.length - 1; index >= 0; index -= 1) {
      const entry = nodes[index];
      // An end offset on a node boundary belongs to the node before it.
      if (entry && (end ? entry.start < offset : entry.start <= offset)) return { node: entry.node, offset: offset - entry.start };
    }
    return null;
  };
  const start = at(from, false);
  const end = at(to, true);
  if (!start || !end) return null;
  try {
    const range = document.createRange();
    range.setStart(start.node, start.offset);
    range.setEnd(end.node, end.offset);
    return range;
  } catch {
    return null;
  }
}

const FLASH_MS = 1600;
let flashTimer: number | undefined;

/**
 * Show where a comment was made: scroll to the quoted passage and mark it for
 * a moment. When the passage cannot be found (the reply changed, or marks are
 * not supported) the reply itself is shown. False when it is not on the page.
 */
export function revealQuoteSource(root: ParentNode, itemId: string, quote: string): boolean {
  const region = root.querySelector<HTMLElement>(`[${QUOTE_ATTR}="${CSS.escape(itemId)}"]`);
  if (!region) return false;
  const smooth = !window.matchMedia('(prefers-reduced-motion: reduce)').matches;
  const behavior: ScrollBehavior = smooth ? 'smooth' : 'auto';
  const registry = highlightRegistry();
  const range = findQuote(region, quote);
  const target = range?.startContainer.parentElement;
  window.clearTimeout(flashTimer);
  if (range && target && registry) {
    target.scrollIntoView({ block: 'center', behavior });
    try {
      registry.set(FLASH_NAME, new Highlight(range));
      flashTimer = window.setTimeout(() => registry.delete(FLASH_NAME), FLASH_MS);
      return true;
    } catch {
      // Fall through to marking the whole reply.
    }
  }
  if (target) target.scrollIntoView({ block: 'center', behavior });
  // A reply taller than the view is shown from its top, not from its middle.
  else region.scrollIntoView({ block: region.offsetHeight > window.innerHeight * 0.6 ? 'start' : 'center', behavior });
  region.setAttribute('data-quote-flash', '');
  flashTimer = window.setTimeout(() => region.removeAttribute('data-quote-flash'), FLASH_MS);
  return true;
}
