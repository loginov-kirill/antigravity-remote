// What the page editor and the panel for selected text share: the look of the controls, the way to the
// app and the names of page elements. Runs on every page, so nothing here may touch the page by itself.
(() => {
  if (globalThis.AGWKit) return;

  const core = globalThis.AGWEditorCore;

  const MIC = '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M12 3a3 3 0 0 0-3 3v6a3 3 0 0 0 6 0V6a3 3 0 0 0-3-3ZM5 11a7 7 0 0 0 14 0M12 18v3"/></svg>';

  const CONTROLS_CSS = `
    :host { all: initial; }
    [hidden] { display: none !important; }
    * { box-sizing: border-box; font: 500 15px/1.4 -apple-system, system-ui, sans-serif; letter-spacing: 0; }
    button { flex: none; border: 0; background: none; color: inherit; cursor: pointer; border-radius: 10px; min-width: 38px; min-height: 38px;
      display: inline-flex; align-items: center; justify-content: center; padding: 0 8px; touch-action: manipulation; }
    button:disabled { opacity: .4; cursor: default; }
    button:focus-visible, select:focus-visible, textarea:focus-visible, a:focus-visible { outline: 2px solid #47adff; outline-offset: -2px; }
    svg { width: 20px; height: 20px; fill: none; stroke: currentColor; stroke-width: 1.8; stroke-linecap: round; stroke-linejoin: round; }
    .live { background: #ff4d4d; color: #fff; }
    .status:empty { display: none; }
    textarea { flex: 1; min-width: 0; height: 40px; max-height: 128px; resize: none; border: 1px solid rgba(255,255,255,.12); border-radius: 10px;
      background: #181a1f; color: #fff; padding: 8px 10px; font-size: 16px; -webkit-user-select: text; user-select: text; }
    textarea::placeholder { color: #8a909c; }
    .row { display: flex; flex: none; align-items: flex-end; gap: 2px; }
    .grow { flex: 1; min-width: 0; }
    .primary { background: #47adff; color: #04121f; font-weight: 650; padding: 0 12px; margin-left: 4px; }
    select { height: 38px; text-overflow: ellipsis; border-radius: 10px; border: 0; background: #181a1f; color: #e6e8f0; padding: 0 8px; font-size: 16px; }
    textarea { scrollbar-width: none; }
    .status { flex: none; color: #9aa0ad; font-size: 13px; padding: 0 6px; }
    .status.bad { color: #ff9a9a; }
    .status a { color: #7cc4ff; font-size: 13px; }
    @media (prefers-reduced-motion: no-preference) { .live { animation: pulse 1.4s ease-in-out infinite; } }
    @keyframes pulse { 50% { opacity: .65; } }
  `;

  // Constructed sheets are not inline styles, so a strict content policy of the page lets them through.
  function makeSheet(css) {
    const sheet = new CSSStyleSheet();
    sheet.replaceSync(css);
    return sheet;
  }

  async function ask(message) {
    try {
      return (await browser.runtime.sendMessage(message)) || { ok: false, error: 'No answer from the app' };
    } catch (error) {
      return { ok: false, retry: true, error: String((error && error.message) || error) };
    }
  }

  const words = (el, max) => core.clip((el.innerText || el.textContent || '').replace(/\s+/g, ' ').trim(), max);
  const classesOf = (el) => (typeof el.className === 'string' ? el.className : el.getAttribute('class') || '');

  const LANDMARKS = new Set(['h1', 'header', 'nav', 'main', 'footer', 'body']);

  function selectorFor(el) {
    const unique = (sel) => {
      try { return document.querySelectorAll(sel).length === 1; } catch { return false; }
    };
    const parts = [];
    for (let node = el; node && node.nodeType === 1; node = node.parentElement) {
      // Ids such as ":r1:" or "radix-12" change with every render.
      if (node.id && /^[A-Za-z][A-Za-z_-]*$/.test(node.id) && unique(`#${node.id}`)) {
        parts.unshift(`#${node.id}`);
        break;
      }
      const tag = CSS.escape(node.localName);
      const twins = node.parentElement ? [...node.parentElement.children].filter((c) => c.localName === node.localName) : [];
      parts.unshift(twins.length > 1 ? `${tag}:nth-of-type(${twins.indexOf(node) + 1})` : tag);
      // Stop early only at something the page has once by nature. A path that is unique by chance
      // would soon match another block as well.
      if (LANDMARKS.has(node.localName) && unique(node.localName)) {
        parts[0] = tag;
        break;
      }
    }
    return parts.join(' > ');
  }

  globalThis.AGWKit = { MIC, CONTROLS_CSS, makeSheet, ask, words, classesOf, selectorFor };
})();
