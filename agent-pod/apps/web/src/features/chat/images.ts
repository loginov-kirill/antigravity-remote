/**
 * True when an image address can be shown inline: bytes that are already here
 * (`data:`, `blob:`) or a file served by this app. Anything on another host
 * is shown as a link instead, so opening a reply never calls out to a server
 * the agent picked.
 */
export function isLocalImage(src: string, origin?: string): boolean {
  const url = src.trim();
  if (!url) return false;
  if (/^(data|blob):/i.test(url)) return true;
  const hasScheme = /^[a-z][a-z0-9+.-]*:/i.test(url);
  if (!hasScheme && !url.startsWith('//')) return true;
  if (!origin) return false;
  try {
    return new URL(url, origin).origin === origin;
  } catch {
    return false;
  }
}

/** Inline image data the markdown renderer may keep. Everything else goes through its default filter. */
export function isInlineImageData(url: string): boolean {
  return /^data:image\/[a-z0-9.+-]+[;,]/i.test(url) || /^blob:/i.test(url);
}
