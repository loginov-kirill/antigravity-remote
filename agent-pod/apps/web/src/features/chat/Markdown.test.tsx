import { renderToStaticMarkup } from 'react-dom/server';
import { describe, expect, it } from 'vitest';
import { Markdown } from './Markdown.tsx';

const render = (text: string, props: Partial<Parameters<typeof Markdown>[0]> = {}) =>
  renderToStaticMarkup(<Markdown text={text} {...props} />);

describe('Markdown', () => {
  it('opens links in a new tab without leaking the opener', () => {
    const html = render('See [the docs](https://example.com/docs).');
    expect(html).toContain('<a href="https://example.com/docs" target="_blank" rel="noopener noreferrer">the docs</a>');
  });

  it('renders GFM: tables, task lists and strikethrough', () => {
    const html = render('| a | b |\n|---|---|\n| 1 | 2 |\n\n- [x] done\n- [ ] open\n\n~~old~~');
    expect(html).toContain('<div class="chat-table-wrap"><table>');
    expect(html).toContain('class="task-list-item"');
    expect(html).toContain('type="checkbox"');
    expect(html).toContain('<del>old</del>');
  });

  it('wraps code blocks with a language tag and a copy button, and highlights them', () => {
    const html = render('```ts\nconst answer = 42;\n```');
    expect(html).toContain('<span class="chat-code-lang">ts</span>');
    expect(html).toContain('aria-label="Copy code"');
    expect(html).toContain('class="hljs language-ts"');
    expect(html).toContain('<span class="hljs-keyword">const</span>');
  });

  it('labels a block without a language as text and leaves it plain', () => {
    const html = render('```\nplain <b>\n```');
    expect(html).toContain('<span class="chat-code-lang">text</span>');
    expect(html).toContain('plain &lt;b&gt;');
    expect(html).not.toContain('hljs-');
  });

  it('does not throw on a language the highlighter does not know', () => {
    expect(render('```nosuchlang\nx = 1\n```')).toContain('<span class="chat-code-lang">nosuchlang</span>');
  });

  it('turns a labeled blockquote into a callout', () => {
    const html = render('> **TL;DR:** Ship it.\n\n> **Action Needed**: approve\n\n> **От тебя:** нажми\n\n> plain quote');
    expect(html).toContain('<div class="chat-callout" data-tone="tldr" role="note"><div class="chat-callout-label">TL;DR</div>');
    expect(html).toContain('<p>Ship it.</p>');
    expect(html).toContain('data-tone="action" role="note"><div class="chat-callout-label">Action Needed</div>');
    expect(html).toContain('<p>approve</p>');
    expect(html).toContain('<div class="chat-callout-label">От тебя</div>');
    expect(html).toContain('<blockquote>');
    expect(html).not.toContain('<strong>TL;DR');
  });

  it('keeps the tone for note, tip and warning', () => {
    const html = render('> **note** one\n\n> **Tip:** two\n\n> **WARNING:** three');
    expect(html).toContain('data-tone="note"');
    expect(html).toContain('data-tone="tip"');
    expect(html).toContain('data-tone="warning"');
  });

  it('escapes raw HTML instead of rendering it', () => {
    const html = render('Hello <img src=x onerror=alert(1)> <script>alert(1)</script>');
    expect(html).not.toContain('<script>');
    expect(html).not.toContain('<img src=x');
  });

  it('drops unsafe link targets', () => {
    expect(render('[x](javascript:alert(1))')).not.toContain('javascript:');
  });

  it('shows a caret at the end of the text only while streaming', () => {
    const streaming = render('First paragraph.\n\nSecond one', { streaming: true });
    expect(streaming).toContain('<p>Second one<span class="chat-caret"></span></p>');
    expect(streaming.match(/chat-caret/g)).toHaveLength(1);
    expect(render('First paragraph.\n\nSecond one')).not.toContain('chat-caret');
    expect(render('', { streaming: true })).toContain('chat-caret');
  });

  it('puts the caret inside a streaming code block and list item', () => {
    expect(render('```js\nlet a', { streaming: true })).toMatch(/<code[^>]*>.*<span class="chat-caret"><\/span>\s*<\/code>/s);
    expect(render('- one\n- two', { streaming: true })).toContain('two<span class="chat-caret"></span></li>');
  });

  it('adds a checkbox to every list item only when selection is on', () => {
    const text = '1. first\n2. second\n   - nested';
    const plain = render(text);
    expect(plain).not.toContain('chat-li-check');
    const selectable = render(text, { selectable: { sessionId: 's1', itemId: 'm1' } });
    expect(selectable.match(/class="chat-li-check"/g)).toHaveLength(3);
    expect(selectable).toContain('data-selectable=""');
    expect(selectable).toContain('aria-pressed="false"');
  });

  it('renders the same document whether or not it is split into blocks', () => {
    const text = '# Title\n\nIntro text.\n\n- a\n- b\n\n```sh\nnpm test\n```\n\nDone.';
    const html = render(text);
    expect(html.match(/<h1>/g)).toHaveLength(1);
    expect(html.match(/<ul>/g)).toHaveLength(1);
    expect(html.match(/<li>/g)).toHaveLength(2);
    expect(html.match(/class="chat-code"/g)).toHaveLength(1);
    expect(html.indexOf('Title')).toBeLessThan(html.indexOf('Intro text.'));
    expect(html.indexOf('npm test')).toBeLessThan(html.indexOf('Done.'));
  });

  it('shows a picture on another host as a link and never fetches it', () => {
    const html = render('![chart](https://example.com/c.png) and ![](https://example.com/pixel.gif)');
    expect(html).not.toContain('<img');
    expect(html).toContain(
      '<a class="chat-img-link" href="https://example.com/c.png" target="_blank" rel="noreferrer noopener">chart</a>',
    );
    // No alt text: the address itself is the link text.
    expect(html).toContain('rel="noreferrer noopener">https://example.com/pixel.gif</a>');
    expect(render('![x](//example.com/p.png)')).not.toContain('<img');
  });

  it('keeps pictures that are already here as images', () => {
    const data = render('![dot](data:image/png;base64,iVBORw0KGgo=)');
    expect(data).toContain('<img src="data:image/png;base64,iVBORw0KGgo="');
    expect(data).toContain('alt="dot"');
    expect(data).toContain('loading="lazy"');
    expect(data).toContain('referrerPolicy="no-referrer"');
    expect(render('![shot](docs/shot.png)')).toContain('<img src="docs/shot.png"');
    expect(render('![shot](/assets/shot.png)')).toContain('<img src="/assets/shot.png"');
  });

  it('does not turn other data addresses into pictures or links', () => {
    const html = render('![x](data:text/html;base64,PHNjcmlwdD4=) [y](data:text/html;base64,PHNjcmlwdD4=)');
    expect(html).not.toContain('data:text/html');
    expect(html).not.toContain('<img');
  });

  it('marks the text as quotable only when asked', () => {
    expect(render('Some reply')).not.toContain('data-quote-id');
    expect(render('Some reply', { quoteId: 'item-7' })).toContain('data-quote-id="item-7"');
  });
});
