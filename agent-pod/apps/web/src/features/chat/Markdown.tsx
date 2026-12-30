import {
  createContext,
  memo,
  useContext,
  useDeferredValue,
  useEffect,
  useMemo,
  useRef,
  useState,
  type ComponentProps,
} from 'react';
import ReactMarkdown, { defaultUrlTransform, type Components, type ExtraProps, type UrlTransform } from 'react-markdown';
import rehypeHighlight from 'rehype-highlight';
import remarkGfm from 'remark-gfm';
import type { Id } from '@pod/protocol';
import { rehypeCallouts } from './callout.ts';
import { CopyButton } from './CopyButton.tsx';
import { codeLanguage, type HElement } from './hast.ts';
import { isInlineImageData, isLocalImage } from './images.ts';
import { rehypeCaret, splitMarkdownBlocks } from './mdsplit.ts';
import { listItemPlainText, orderOf } from './selection.ts';
import { useListSelection } from './selectionStore.ts';
import './markdown.css';

/** Turns on the list checkboxes: selections are stored per session, keyed by the transcript item. */
export interface MarkdownSelectable {
  sessionId: Id;
  itemId: Id;
}

export interface MarkdownProps {
  text: string;
  /** Tokens are still arriving: shows a caret at the end and keeps re-parsing cheap. */
  streaming?: boolean;
  selectable?: MarkdownSelectable | null;
  /** Makes the text quotable ("comment on selection"). The id names the reply in the stored comment. */
  quoteId?: Id | null;
  className?: string;
}

interface SelectScope {
  sessionId: Id;
  /** Item id and block index: together with a source offset this names one list item. */
  prefix: string;
}

const SelectContext = createContext<SelectScope | null>(null);

const REMARK_PLUGINS = [remarkGfm];
const REHYPE_PLUGINS = [rehypeHighlight, rehypeCallouts];
const REHYPE_PLUGINS_CARET = [rehypeHighlight, rehypeCallouts, rehypeCaret];

type Props<Tag extends keyof React.JSX.IntrinsicElements> = ComponentProps<Tag> & ExtraProps;

function Anchor({ node: _node, children, href, ...rest }: Props<'a'>) {
  // Footnote links stay on the page. Everything else leaves the app.
  if (href?.startsWith('#')) {
    return (
      <a {...rest} href={href}>
        {children}
      </a>
    );
  }
  return (
    <a {...rest} href={href} target="_blank" rel="noopener noreferrer">
      {children}
    </a>
  );
}

function Pre({ node, children }: Props<'pre'>) {
  const ref = useRef<HTMLPreElement>(null);
  const language = codeLanguage(node as HElement | undefined);
  return (
    <div className="chat-code">
      <div className="chat-code-head">
        <span className="chat-code-lang">{language ?? 'text'}</span>
        <CopyButton label="Copy code" getText={() => ref.current?.textContent ?? ''} />
      </div>
      <pre ref={ref}>{children}</pre>
    </div>
  );
}

function Table({ node: _node, children, ...rest }: Props<'table'>) {
  return (
    <div className="chat-table-wrap">
      <table {...rest}>{children}</table>
    </div>
  );
}

// The default filter drops `data:` addresses. Pictures that carry their own bytes are safe in an <img>.
const urlTransform: UrlTransform = (url, key, node) =>
  key === 'src' && node.tagName === 'img' && isInlineImageData(url) ? url : defaultUrlTransform(url);

function Image({ node: _node, alt, src, ...rest }: Props<'img'>) {
  const [failed, setFailed] = useState(false);
  const address = typeof src === 'string' ? src : '';
  const origin = typeof window === 'undefined' ? undefined : window.location.origin;
  if (!address) return alt ? <span className="chat-img-missing">{alt}</span> : null;
  // A picture on another host would be fetched the moment the reply is shown. A link leaves that to the reader.
  if (!isLocalImage(address, origin)) {
    return (
      <a className="chat-img-link" href={address} target="_blank" rel="noreferrer noopener">
        {alt || address}
      </a>
    );
  }
  if (failed) return <span className="chat-img-missing">{alt || address}</span>;
  return (
    <img
      {...rest}
      src={address}
      alt={alt ?? ''}
      loading="lazy"
      decoding="async"
      referrerPolicy="no-referrer"
      onError={() => setFailed(true)}
    />
  );
}

function Blockquote({ node, children, ...rest }: Props<'blockquote'>) {
  const properties = (node as HElement | undefined)?.properties;
  const tone = properties?.dataCallout;
  if (typeof tone !== 'string') return <blockquote {...rest}>{children}</blockquote>;
  return (
    <div className="chat-callout" data-tone={tone} role="note">
      <div className="chat-callout-label">{String(properties?.dataCalloutLabel ?? '')}</div>
      <div className="chat-callout-body">{children}</div>
    </div>
  );
}

function ListItem({ node, children, ...rest }: Props<'li'>) {
  const scope = useContext(SelectContext);
  if (!scope || !node) return <li {...rest}>{children}</li>;
  return (
    <SelectableItem scope={scope} node={node as HElement} {...rest}>
      {children}
    </SelectableItem>
  );
}

function SelectableItem({
  scope,
  node,
  children,
  className,
  ...rest
}: ComponentProps<'li'> & { scope: SelectScope; node: HElement }) {
  const key = `${scope.prefix}:${node.position?.start?.offset ?? 0}`;
  const order = useListSelection((s) => orderOf(s.bySession[scope.sessionId], key));
  const selected = order > 0;
  // A selected item may still be streaming: keep the stored text current.
  const text = selected ? listItemPlainText(node) : '';
  useEffect(() => {
    if (selected) useListSelection.getState().syncText(scope.sessionId, key, text);
  }, [selected, text, scope.sessionId, key]);

  return (
    <li {...rest} className={`${className ?? ''} chat-li${selected ? ' is-selected' : ''}`}>
      <button
        type="button"
        className="chat-li-check"
        aria-pressed={selected}
        aria-label={selected ? `Selected as number ${order}. Remove from selection` : 'Select this item'}
        onClick={() => useListSelection.getState().toggle(scope.sessionId, { key, text: listItemPlainText(node) })}
      >
        {selected ? order : null}
      </button>
      {children}
    </li>
  );
}

const COMPONENTS: Components = {
  a: Anchor,
  pre: Pre,
  table: Table,
  img: Image,
  blockquote: Blockquote,
  li: ListItem,
};

interface BlockProps {
  text: string;
  index: number;
  caret: boolean;
  sessionId: Id | null;
  itemId: Id | null;
}

/** One top-level chunk of the document. Memoized, so finished chunks are parsed once. */
const MarkdownBlock = memo(function MarkdownBlock({ text, index, caret, sessionId, itemId }: BlockProps) {
  const scope = useMemo<SelectScope | null>(
    () => (sessionId && itemId ? { sessionId, prefix: `${itemId}:${index}` } : null),
    [sessionId, itemId, index],
  );
  const body = (
    <ReactMarkdown
      remarkPlugins={REMARK_PLUGINS}
      rehypePlugins={caret ? REHYPE_PLUGINS_CARET : REHYPE_PLUGINS}
      components={COMPONENTS}
      urlTransform={urlTransform}
    >
      {text}
    </ReactMarkdown>
  );
  return scope ? <SelectContext.Provider value={scope}>{body}</SelectContext.Provider> : body;
});

/**
 * Assistant markdown: GFM, highlighted code with a copy button, callouts and
 * optional list checkboxes. The text is parsed in independent blocks, so a
 * long streaming answer only re-parses its last block on every frame.
 */
export const Markdown = memo(function Markdown({ text, streaming = false, selectable, quoteId, className }: MarkdownProps) {
  // While streaming, React may skip frames it cannot keep up with.
  const deferred = useDeferredValue(text);
  const source = streaming ? deferred : text;
  const blocks = useMemo(() => splitMarkdownBlocks(source), [source]);
  const sessionId = selectable?.sessionId ?? null;
  const itemId = selectable?.itemId ?? null;
  const selecting = useListSelection((s) => (sessionId ? (s.bySession[sessionId]?.length ?? 0) > 0 : false));

  return (
    <div
      className={`chat-md${className ? ` ${className}` : ''}`}
      data-selectable={sessionId ? '' : undefined}
      data-selecting={selecting ? '' : undefined}
      data-quote-id={quoteId || undefined}
    >
      {blocks.map((block, index) => (
        <MarkdownBlock
          key={index}
          text={block}
          index={index}
          caret={streaming && index === blocks.length - 1}
          sessionId={sessionId}
          itemId={itemId}
        />
      ))}
      {streaming && !blocks.length ? <span className="chat-caret" /> : null}
    </div>
  );
});
