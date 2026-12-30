import { describe, expect, it } from 'vitest';
import { applyCallout, matchCalloutLabel, rehypeCallouts } from './callout.ts';
import type { HElement, HNode, HRoot } from './hast.ts';

const text = (value: string): HNode => ({ type: 'text', value });
const el = (tagName: string, children: HNode[] = [], properties: Record<string, unknown> = {}): HElement => ({
  type: 'element',
  tagName,
  properties,
  children,
});
// The shape remark-rehype produces: newlines between block children.
const quote = (...paragraphs: HElement[]): HElement =>
  el('blockquote', [text('\n'), ...paragraphs.flatMap((p) => [p, text('\n')])]);

describe('matchCalloutLabel', () => {
  it.each([
    ['TL;DR', 'tldr', 'TL;DR'],
    ['TL;DR:', 'tldr', 'TL;DR'],
    ['tl;dr', 'tldr', 'tl;dr'],
    ['Action Needed', 'action', 'Action Needed'],
    ['Action needed:', 'action', 'Action needed'],
    ['ACTION', 'action', 'ACTION'],
    ['От тебя:', 'action', 'От тебя'],
    ['от тебя', 'action', 'от тебя'],
    ['Note', 'note', 'Note'],
    ['Tip:', 'tip', 'Tip'],
    ['  Warning :', 'warning', 'Warning'],
  ])('recognizes %j', (raw, tone, label) => {
    expect(matchCalloutLabel(raw)).toEqual({ tone, label });
  });

  it.each(['Summary', 'Notes', 'Action items', 'TL', '', 'Warning: disk full'])('rejects %j', (raw) => {
    expect(matchCalloutLabel(raw)).toBeNull();
  });
});

describe('applyCallout', () => {
  it('marks a blockquote that opens with a bold label and removes the label', () => {
    const node = quote(el('p', [el('strong', [text('TL;DR:')]), text(' Ship it today.')]));
    expect(applyCallout(node)).toEqual({ tone: 'tldr', label: 'TL;DR' });
    expect(node.properties).toMatchObject({ dataCallout: 'tldr', dataCalloutLabel: 'TL;DR' });
    const paragraph = node.children.find((c) => c.type === 'element') as HElement;
    expect(paragraph.children).toEqual([text('Ship it today.')]);
  });

  it('accepts the colon outside the bold', () => {
    const node = quote(el('p', [el('strong', [text('Action Needed')]), text(': approve the plan')]));
    expect(applyCallout(node)?.tone).toBe('action');
    const paragraph = node.children.find((c) => c.type === 'element') as HElement;
    expect(paragraph.children).toEqual([text('approve the plan')]);
  });

  it('keeps inline formatting that follows the label', () => {
    const code = el('code', [text('npm test')]);
    const node = quote(el('p', [el('strong', [text('Tip')]), text(': run '), code, text(' first')]));
    applyCallout(node);
    const paragraph = node.children.find((c) => c.type === 'element') as HElement;
    expect(paragraph.children).toEqual([text('run '), code, text(' first')]);
  });

  it('drops the first paragraph when the label stands alone', () => {
    const body = el('p', [text('Second paragraph.')]);
    const node = quote(el('p', [el('strong', [text('Warning')])]), body);
    expect(applyCallout(node)?.tone).toBe('warning');
    expect(node.children.filter((c) => c.type === 'element')).toEqual([body]);
  });

  it('strips a line break between the label and the text', () => {
    const node = quote(el('p', [el('strong', [text('Note:')]), el('br'), text('\nBody')]));
    applyCallout(node);
    const paragraph = node.children.find((c) => c.type === 'element') as HElement;
    expect(paragraph.children).toEqual([text('Body')]);
  });

  it('reads a label that has nested formatting', () => {
    const node = quote(el('p', [el('strong', [el('em', [text('От тебя')]), text(':')]), text(' нажми кнопку')]));
    expect(applyCallout(node)).toEqual({ tone: 'action', label: 'От тебя' });
  });

  it('leaves ordinary quotes alone', () => {
    const plain = quote(el('p', [text('Just a quote.')]));
    expect(applyCallout(plain)).toBeNull();
    expect(plain.properties).toEqual({});

    const boldLater = quote(el('p', [text('See '), el('strong', [text('Note')]), text(' below')]));
    expect(applyCallout(boldLater)).toBeNull();

    const otherLabel = quote(el('p', [el('strong', [text('Summary:')]), text(' text')]));
    expect(applyCallout(otherLabel)).toBeNull();
    expect((otherLabel.children[1] as HElement).children).toHaveLength(2);

    const listFirst = quote(el('ul', [el('li', [el('strong', [text('Note')])])]));
    expect(applyCallout(listFirst)).toBeNull();
  });
});

describe('rehypeCallouts', () => {
  it('marks every callout in a tree, nested ones included', () => {
    const inner = quote(el('p', [el('strong', [text('Tip')]), text(': inner')]));
    const outer = quote(el('p', [el('strong', [text('Note')]), text(': outer')]), inner);
    const plain = quote(el('p', [text('plain')]));
    const tree: HRoot = { type: 'root', children: [outer, plain] };
    rehypeCallouts()(tree);
    expect(outer.properties?.dataCallout).toBe('note');
    expect(inner.properties?.dataCallout).toBe('tip');
    expect(plain.properties?.dataCallout).toBeUndefined();
  });
});
