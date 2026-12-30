import { describe, expect, it } from 'vitest';
import type { HElement, HNode } from './hast.ts';
import { appendToDraft, formatSelectedItems, listItemPlainText, orderOf, toggleSelected } from './selection.ts';

const text = (value: string): HNode => ({ type: 'text', value });
const el = (tagName: string, children: HNode[] = []): HElement => ({ type: 'element', tagName, properties: {}, children });

describe('listItemPlainText', () => {
  it('flattens inline formatting into plain text', () => {
    const li = el('li', [text('Run '), el('code', [text('npm test')]), text(' and '), el('strong', [text('fix')]), text(' failures')]);
    expect(listItemPlainText(li)).toBe('Run npm test and fix failures');
  });

  it('leaves nested lists out', () => {
    const li = el('li', [
      text('Parent item\n'),
      el('ul', [text('\n'), el('li', [text('child one')]), text('\n'), el('li', [text('child two')]), text('\n')]),
      text('\n'),
    ]);
    expect(listItemPlainText(li)).toBe('Parent item');
  });

  it('reads the paragraphs of a loose item on one line', () => {
    const li = el('li', [text('\n'), el('p', [text('First line')]), text('\n'), el('p', [text('second   line')]), text('\n')]);
    expect(listItemPlainText(li)).toBe('First line second line');
  });

  it('ignores the task checkbox and treats a line break as a space', () => {
    const li = el('li', [el('input'), text(' Write tests'), el('br'), text('today')]);
    expect(listItemPlainText(li)).toBe('Write tests today');
  });
});

describe('toggleSelected and orderOf', () => {
  it('numbers items in the order they were picked', () => {
    let items = toggleSelected([], { key: 'b', text: 'second in the list' });
    items = toggleSelected(items, { key: 'a', text: 'first in the list' });
    expect(orderOf(items, 'b')).toBe(1);
    expect(orderOf(items, 'a')).toBe(2);
    expect(orderOf(items, 'missing')).toBe(0);
    expect(orderOf(undefined, 'a')).toBe(0);
  });

  it('removes an item that is picked again and renumbers the rest', () => {
    let items = toggleSelected([], { key: 'a', text: 'A' });
    items = toggleSelected(items, { key: 'b', text: 'B' });
    items = toggleSelected(items, { key: 'c', text: 'C' });
    items = toggleSelected(items, { key: 'a', text: 'A' });
    expect(items.map((i) => i.key)).toEqual(['b', 'c']);
    expect(orderOf(items, 'c')).toBe(2);
  });

  it('does not mutate the list it was given', () => {
    const before = [{ key: 'a', text: 'A' }];
    toggleSelected(before, { key: 'b', text: 'B' });
    expect(before).toHaveLength(1);
  });
});

describe('formatSelectedItems', () => {
  it('builds the numbered block in pick order', () => {
    expect(formatSelectedItems([{ text: 'Fix the login bug' }, { text: 'Add a test' }])).toBe(
      'Selected items:\n1. Fix the login bug\n2. Add a test',
    );
  });

  it('is empty when nothing is selected', () => {
    expect(formatSelectedItems([])).toBe('');
  });
});

describe('appendToDraft', () => {
  it('uses the block as the draft when the draft is empty', () => {
    expect(appendToDraft('', 'Selected items:\n1. A')).toBe('Selected items:\n1. A');
    expect(appendToDraft('  \n', 'block')).toBe('block');
  });

  it('separates the block from existing text with one empty line', () => {
    expect(appendToDraft('Do these first\n', 'Selected items:\n1. A')).toBe('Do these first\n\nSelected items:\n1. A');
  });

  it('keeps the draft when there is nothing to add', () => {
    expect(appendToDraft('draft', '')).toBe('draft');
  });
});
