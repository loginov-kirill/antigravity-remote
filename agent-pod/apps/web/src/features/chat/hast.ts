/**
 * The small part of the hast tree shape this feature reads and rewrites.
 * Declared here so the feature does not depend on a transitive types package.
 */

export interface HText {
  type: 'text';
  value: string;
}

export interface HElement {
  type: 'element';
  tagName: string;
  properties?: Record<string, unknown>;
  children: HNode[];
  position?: { start?: { offset?: number } };
}

export interface HOther {
  type: 'comment' | 'doctype' | 'raw';
  value?: string;
}

export interface HRoot {
  type: 'root';
  children: HNode[];
}

export type HNode = HText | HElement | HOther;
export type HParent = HRoot | HElement;

export function isElement(node: HNode | undefined, tagName?: string): node is HElement {
  return node?.type === 'element' && (tagName === undefined || node.tagName === tagName);
}

export function isBlank(node: HNode): boolean {
  return node.type === 'text' && !node.value.trim();
}

/** Concatenated text of a node. `skip` names tags whose content is left out. */
export function textOf(node: HNode, skip?: ReadonlySet<string>): string {
  if (node.type === 'text') return node.value;
  if (node.type !== 'element') return '';
  if (skip?.has(node.tagName)) return '';
  // A hard break separates words even though it carries no text.
  if (node.tagName === 'br') return ' ';
  let out = '';
  for (const child of node.children) out += textOf(child, skip);
  return out;
}

/** Depth-first walk over every element of a tree. */
export function walkElements(parent: HParent, visit: (element: HElement) => void): void {
  for (const child of parent.children) {
    if (child.type !== 'element') continue;
    visit(child);
    walkElements(child, visit);
  }
}

export function classNames(element: HElement): string[] {
  const value = element.properties?.className;
  if (Array.isArray(value)) return value.map(String);
  if (typeof value === 'string') return value.split(/\s+/).filter(Boolean);
  return [];
}

/** The language named on the `code` element of a fenced block, e.g. "ts". */
export function codeLanguage(pre: HElement | undefined): string | null {
  const code = pre?.children.find((child) => isElement(child, 'code'));
  if (!isElement(code)) return null;
  for (const name of classNames(code)) {
    if (name.startsWith('language-')) return name.slice('language-'.length) || null;
  }
  return null;
}
