import type { HLJSApi } from 'highlight.js';

let loader: Promise<HLJSApi> | null = null;

/** highlight.js is only needed once a file is opened, so it loads on demand. */
function load(): Promise<HLJSApi> {
  loader ??= Promise.all([import('highlight.js/lib/common'), import('highlight.js/lib/languages/dockerfile')]).then(
    ([core, dockerfile]) => {
      const hljs = core.default;
      if (!hljs.getLanguage('dockerfile')) hljs.registerLanguage('dockerfile', dockerfile.default);
      return hljs;
    },
  );
  // A failed chunk load must not be cached, or highlighting stays off until a reload.
  loader.catch(() => {
    loader = null;
  });
  return loader;
}

/**
 * Highlighted HTML for a piece of code, or null when the language is unknown
 * or the library could not be loaded. highlight.js escapes the source, so the
 * result is safe to insert as markup.
 */
export async function highlightToHtml(code: string, language: string): Promise<string | null> {
  try {
    const hljs = await load();
    if (!hljs.getLanguage(language)) return null;
    return hljs.highlight(code, { language, ignoreIllegals: true }).value;
  } catch {
    return null;
  }
}
