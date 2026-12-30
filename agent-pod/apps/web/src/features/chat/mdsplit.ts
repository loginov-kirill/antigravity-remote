import { isBlank, type HElement, type HParent, type HRoot } from './hast.ts';

/**
 * Markdown is parsed block by block so that a streaming answer only re-parses
 * its last block. A split is made only where it cannot change the result: at
 * a blank line outside a code fence, before a line that starts a new block at
 * column zero and is not a list item (a list item after a blank line still
 * belongs to the list above it).
 */

// Reference and footnote definitions resolve across the whole document.
const DEFINITION = /^ {0,3}\[[^\]\n]+\]:/m;
const FENCE_OPEN = /^\s*(`{3,}|~{3,})/;
const FENCE_CLOSE = /^\s*(`{3,}|~{3,})\s*$/;
const LIST_MARKER = /^(?:[-*+]|\d{1,9}[.)])(?:\s|$)/;
// A last line that may still turn into a list marker once more text arrives.
const MAYBE_MARKER = /^(?:[-*+]|\d{1,9}[.)]?)$/;

export function splitMarkdownBlocks(text: string): string[] {
  if (!text.trim()) return [];
  if (DEFINITION.test(text)) return [text];

  const lines = text.split('\n');
  const blocks: string[] = [];
  let start = 0;
  let fence: { char: string; size: number } | null = null;
  let afterBlank = false;

  const flush = (end: number) => {
    const block = lines.slice(start, end).join('\n').trimEnd();
    if (block.trim()) blocks.push(block);
    start = end;
  };

  for (let i = 0; i < lines.length; i++) {
    const line = lines[i]!;
    if (fence) {
      const close = FENCE_CLOSE.exec(line);
      if (close && close[1]![0] === fence.char && close[1]!.length >= fence.size) fence = null;
      afterBlank = false;
      continue;
    }
    if (!line.trim()) {
      afterBlank = true;
      continue;
    }
    if (afterBlank && i > start && startsNewBlock(line, i === lines.length - 1)) flush(i);
    afterBlank = false;
    const open = FENCE_OPEN.exec(line);
    if (open) fence = { char: open[1]![0]!, size: open[1]!.length };
  }
  flush(lines.length);
  return blocks;
}

function startsNewBlock(line: string, isLastLine: boolean): boolean {
  if (/^\s/.test(line)) return false;
  if (LIST_MARKER.test(line)) return false;
  if (isLastLine && MAYBE_MARKER.test(line)) return false;
  return true;
}

// Containers the caret may move into to reach the end of the text.
const CARET_CONTAINERS = new Set([
  'p',
  'li',
  'ul',
  'ol',
  'blockquote',
  'h1',
  'h2',
  'h3',
  'h4',
  'h5',
  'h6',
  'pre',
  'table',
  'thead',
  'tbody',
  'tr',
  'td',
  'th',
  'div',
  'section',
]);

/**
 * rehype plugin: put the streaming caret right after the last character of
 * the document, inside whatever block that character sits in.
 */
export function rehypeCaret() {
  return (tree: HRoot): void => {
    let parent: HParent = tree;
    for (;;) {
      const last = lastMeaningful(parent);
      if (!last || last.type !== 'element') break;
      const intoCode = last.tagName === 'code' && parent.type === 'element' && parent.tagName === 'pre';
      if (!intoCode && !CARET_CONTAINERS.has(last.tagName)) break;
      parent = last;
      if (intoCode) break;
    }
    const caret: HElement = { type: 'element', tagName: 'span', properties: { className: ['chat-caret'] }, children: [] };
    parent.children.push(caret);
  };
}

function lastMeaningful(parent: HParent) {
  for (let i = parent.children.length - 1; i >= 0; i--) {
    const child = parent.children[i]!;
    if (!isBlank(child)) return child;
  }
  return undefined;
}
