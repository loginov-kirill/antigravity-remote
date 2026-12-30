import { describe, expect, it } from 'vitest';
import type { HElement, HNode, HRoot } from './hast.ts';
import { rehypeCaret, splitMarkdownBlocks } from './mdsplit.ts';

describe('splitMarkdownBlocks', () => {
  it('returns nothing for blank text', () => {
    expect(splitMarkdownBlocks('')).toEqual([]);
    expect(splitMarkdownBlocks('  \n\n')).toEqual([]);
  });

  it('splits paragraphs and headings at blank lines', () => {
    expect(splitMarkdownBlocks('# Title\n\nFirst paragraph\nstill first.\n\n\nSecond paragraph.')).toEqual([
      '# Title',
      'First paragraph\nstill first.',
      'Second paragraph.',
    ]);
  });

  it('never splits inside a code fence', () => {
    const text = 'Intro\n\n```ts\nconst a = 1;\n\nconst b = 2;\n```\n\nAfter';
    expect(splitMarkdownBlocks(text)).toEqual(['Intro', '```ts\nconst a = 1;\n\nconst b = 2;\n```', 'After']);
  });

  it('keeps everything after an unclosed fence in one block', () => {
    expect(splitMarkdownBlocks('Intro\n\n```\ncode\n\nmore code')).toEqual(['Intro', '```\ncode\n\nmore code']);
  });

  it('needs a matching fence to close: a shorter or different one does not', () => {
    const text = '````md\n```\n\ninner\n```\n\n~~~\n````\n\nAfter';
    expect(splitMarkdownBlocks(text)).toEqual(['````md\n```\n\ninner\n```\n\n~~~\n````', 'After']);
  });

  it('keeps a loose list in one block with the text before it', () => {
    const text = 'Steps:\n\n1. one\n\n2. two\n\n   continued\n\n- bullet\n\nDone.';
    expect(splitMarkdownBlocks(text)).toEqual(['Steps:\n\n1. one\n\n2. two\n\n   continued\n\n- bullet', 'Done.']);
  });

  it('does not split before indented lines', () => {
    expect(splitMarkdownBlocks('- item\n\n    code in item\n\npara')).toEqual(['- item\n\n    code in item', 'para']);
  });

  it('splits before bold text and thematic text that only looks like a list marker', () => {
    expect(splitMarkdownBlocks('one\n\n**bold** start\n\n-not a list')).toEqual(['one', '**bold** start', '-not a list']);
  });

  it('waits when the last line could still become a list marker', () => {
    expect(splitMarkdownBlocks('- a\n\n1')).toEqual(['- a\n\n1']);
    expect(splitMarkdownBlocks('- a\n\n12.')).toEqual(['- a\n\n12.']);
    expect(splitMarkdownBlocks('- a\n\n*')).toEqual(['- a\n\n*']);
    // The same characters followed by more text on a later line are decided.
    expect(splitMarkdownBlocks('- a\n\n1\nmore')).toEqual(['- a', '1\nmore']);
  });

  it('keeps earlier blocks identical while text is appended', () => {
    const full = '# Plan\n\nFirst we read.\n\n```sh\nnpm test\n\nnpm run build\n```\n\n- one\n- two\n\nThen we ship **today**.';
    let previous: string[] = [];
    for (let end = 1; end <= full.length; end++) {
      const blocks = splitMarkdownBlocks(full.slice(0, end));
      // Only the last block of the previous step may have changed.
      const stable = previous.slice(0, -1);
      expect(blocks.slice(0, stable.length)).toEqual(stable);
      previous = blocks;
    }
    expect(previous).toEqual(['# Plan', 'First we read.', '```sh\nnpm test\n\nnpm run build\n```\n\n- one\n- two', 'Then we ship **today**.']);
  });

  it('does not split a document with reference or footnote definitions', () => {
    const text = 'See [the docs][d].\n\nMore text.\n\n[d]: https://example.com';
    expect(splitMarkdownBlocks(text)).toEqual([text]);
    const notes = 'Claim.[^1]\n\nNext.\n\n[^1]: Source.';
    expect(splitMarkdownBlocks(notes)).toEqual([notes]);
  });
});

const text = (value: string): HNode => ({ type: 'text', value });
const el = (tagName: string, children: HNode[] = []): HElement => ({ type: 'element', tagName, properties: {}, children });
const isCaret = (node: HNode | undefined): boolean =>
  node?.type === 'element' && node.tagName === 'span' && String(node.properties?.className) === 'chat-caret';

describe('rehypeCaret', () => {
  const run = (children: HNode[]): HRoot => {
    const tree: HRoot = { type: 'root', children };
    rehypeCaret()(tree);
    return tree;
  };

  it('puts the caret at the end of the last paragraph', () => {
    const p = el('p', [text('Hello '), el('strong', [text('world')])]);
    run([el('h1', [text('T')]), text('\n'), p, text('\n')]);
    expect(isCaret(p.children[2])).toBe(true);
    expect((p.children[1] as HElement).children).toHaveLength(1);
  });

  it('follows the last list item, nested lists included', () => {
    const inner = el('li', [text('deep')]);
    const outer = el('li', [text('top\n'), el('ul', [text('\n'), inner, text('\n')]), text('\n')]);
    run([el('ul', [text('\n'), outer, text('\n')])]);
    expect(isCaret(inner.children[1])).toBe(true);
  });

  it('goes inside a code block and the last table cell', () => {
    const code = el('code', [el('span', [text('const')]), text(' a')]);
    run([el('pre', [code])]);
    expect(isCaret(code.children[2])).toBe(true);

    const cell = el('td', [text('last')]);
    run([el('table', [el('thead', [el('tr', [el('th', [text('h')])])]), el('tbody', [el('tr', [el('td', [text('a')]), cell])])])]);
    expect(isCaret(cell.children[1])).toBe(true);
  });

  it('stays outside inline code and after a rule', () => {
    const p = el('p', [text('run '), el('code', [text('npm')])]);
    run([p]);
    expect(isCaret(p.children[2])).toBe(true);

    const tree = run([el('p', [text('a')]), el('hr')]);
    expect(isCaret(tree.children[2])).toBe(true);
  });

  it('adds a caret to an empty document', () => {
    const tree = run([]);
    expect(isCaret(tree.children[0])).toBe(true);
  });
});
