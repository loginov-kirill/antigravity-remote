// The page editor: circle an element with the pencil, say what to change, see it on the page at once.
// Runs in the page next to its own scripts but in a world of its own. All UI sits in a shadow root.
(() => {
  // Safari may load the file twice on one page. Opening is a separate call, see `background.js`.
  if (globalThis.AGWEditor) return;

  const core = globalThis.AGWEditorCore;
  const storeKey = `agw:${location.origin}`;
  const Speech = globalThis.SpeechRecognition || globalThis.webkitSpeechRecognition;

  // How the page reacts while the editor is open.
  const MODES = {
    hold: ['target', 'Hold to mark', 'Hold to mark, tap and scroll as usual'],
    pencil: ['pen', 'Pencil', 'The pencil draws, a finger scrolls'],
    finger: ['finger', 'Finger', 'Draw with a finger'],
    browse: ['hand', 'Browse', 'The page works as usual'],
  };

  const state = {
    open: false,
    menu: false,
    mode: 'hold',
    busy: false,
    before: false,
    listed: false,
    marks: [],
    edits: [],
    projects: [],
    project: '',
    lang: '',
    nextMark: 1,
    nextEdit: 1,
  };

  // ---------------------------------------------------------------- shell

  const host = document.createElement('agw-page-editor');
  host.style.cssText = 'all: initial !important; position: fixed !important; inset: 0 !important; z-index: 2147483647 !important; pointer-events: none !important;';
  const root = host.attachShadow({ mode: 'open' });

  const icon = (d) => `<svg viewBox="0 0 24 24" aria-hidden="true"><path d="${d}"/></svg>`;
  const ICONS = {
    mic: icon('M12 3a3 3 0 0 0-3 3v6a3 3 0 0 0 6 0V6a3 3 0 0 0-3-3ZM5 11a7 7 0 0 0 14 0M12 18v3'),
    pen: icon('M4 20l1-4L16 5l3 3L8 19l-4 1ZM14 7l3 3'),
    eye: icon('M2 12s4-7 10-7 10 7 10 7-4 7-10 7S2 12 2 12ZM12 9a3 3 0 1 0 0 6 3 3 0 0 0 0-6Z'),
    finger: icon('M9 12V5a1.5 1.5 0 0 1 3 0v6l5 1.4a2 2 0 0 1 1.4 2.4L17.5 20H10l-4-5a1.5 1.5 0 0 1 2.3-1.9L9 14'),
    target: icon('M4 8V4h4M16 4h4v4M20 16v4h-4M8 20H4v-4M12 9v6M9 12h6'),
    hand: icon('M5 4l14 7-6 2-2 6L5 4Z'),
    bubble: icon('M4 20l1-4L16 5l3 3L8 19l-4 1ZM14 7l3 3'),
    close: icon('M5 12l5 5L19 7'),
    hide: icon('M4 4l16 16M10 6c8-1 12 6 12 6a18 18 0 0 1-3 3.5M6 8a17 17 0 0 0-4 4s4 7 10 7a10 10 0 0 0 4-.8'),
    undo: icon('M9 7L4 12l5 5M4 12h10a6 6 0 0 1 6 6'),
  };

  const CSS_TEXT = `
    :host { all: initial; }
    [hidden] { display: none !important; }
    * { box-sizing: border-box; font: 500 15px/1.4 -apple-system, system-ui, sans-serif; letter-spacing: 0; }
    canvas { position: fixed; inset: 0; width: 100%; height: 100%; pointer-events: none; }
    .bubble, .menu, .panel { position: fixed; left: 0; top: 0; pointer-events: auto; background: #0e0f12; color: #e6e8f0;
      border: 1px solid rgba(255,255,255,.16); box-shadow: 0 8px 28px rgba(0,0,0,.35); -webkit-user-select: none; user-select: none; }
    button.bubble { width: 52px; height: 52px; padding: 0; border-radius: 26px; touch-action: none; }
    .bubble svg { width: 24px; height: 24px; }
    .bubble.active { background: #47adff; color: #04121f; }
    .bubble b { position: absolute; top: -5px; right: -5px; min-width: 20px; height: 20px; padding: 0 5px; border-radius: 10px;
      background: #ff4d4d; color: #fff; font-size: 12px; font-weight: 700; line-height: 20px; text-align: center; }
    .menu { width: 224px; padding: 6px; border-radius: 16px; overflow: auto; }
    .menu button { width: 100%; min-height: 40px; justify-content: flex-start; gap: 12px; padding: 0 10px; }
    .menu select { width: 100%; }
    .menu hr { border: 0; border-top: 1px solid rgba(255,255,255,.1); margin: 6px 4px; }
    .panel { width: min(340px, calc(100vw - 16px)); display: flex; flex-direction: column; padding: 6px; gap: 6px; border-radius: 16px; overflow: hidden; }
    button { flex: none; border: 0; background: none; color: inherit; cursor: pointer; border-radius: 10px; min-width: 38px; min-height: 38px;
      display: inline-flex; align-items: center; justify-content: center; padding: 0 8px; touch-action: manipulation; }
    button:disabled { opacity: .4; cursor: default; }
    button:focus-visible, select:focus-visible, textarea:focus-visible, a:focus-visible { outline: 2px solid #47adff; outline-offset: -2px; }
    svg { width: 20px; height: 20px; fill: none; stroke: currentColor; stroke-width: 1.8; stroke-linecap: round; stroke-linejoin: round; }
    .on { background: rgba(71,173,255,.2); color: #7cc4ff; }
    .live { background: #ff4d4d; color: #fff; }
    .edits { flex: 0 1 auto; min-height: 0; max-height: 30vh; overflow: auto; margin: 0; padding: 0; list-style: none; }
    .status:empty { display: none; }
    .edits li { display: flex; align-items: center; background: #181a1f; border-radius: 10px; padding-left: 10px; margin-bottom: 4px; }
    .edits span { flex: 1; padding: 6px 0; font-size: 13px; -webkit-user-select: text; user-select: text; overflow-wrap: anywhere; }
    .edits small { display: block; font-size: 12px; color: #9aa0ad; }
    .marks { display: flex; flex: none; align-items: center; gap: 4px; }
    .chips { display: flex; flex: 1; min-width: 0; gap: 4px; overflow-x: auto; scrollbar-width: none; }
    .chips button { min-height: 32px; min-width: 34px; background: rgba(71,173,255,.2); color: #a9d7ff; font-size: 13px; }
    .marks > button { min-height: 32px; color: #9aa0ad; font-size: 13px; }
    textarea { flex: 1; min-width: 0; height: 40px; max-height: 128px; resize: none; border: 1px solid rgba(255,255,255,.12); border-radius: 10px;
      background: #181a1f; color: #fff; padding: 8px 10px; font-size: 16px; -webkit-user-select: text; user-select: text; }
    textarea::placeholder { color: #8a909c; }
    .row { display: flex; flex: none; align-items: flex-end; gap: 2px; }
    .grow { flex: 1; min-width: 0; }
    .primary { background: #47adff; color: #04121f; font-weight: 650; padding: 0 12px; margin-left: 4px; }
    .code { display: block; background: #3dd68c; color: #04170d; font-weight: 650; padding: 0 12px; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
    .count { color: #9aa0ad; font-size: 13px; }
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

  root.adoptedStyleSheets = [makeSheet(CSS_TEXT)];
  root.innerHTML = `
    <canvas></canvas>
    <button class="bubble" aria-haspopup="menu" aria-expanded="false"></button>
    <div class="menu" role="menu" aria-label="Page editor" hidden>
      ${Object.entries(MODES).map(([mode, [glyph, name]]) => `<button role="menuitemradio" data-mode="${mode}">${ICONS[glyph]}${name}</button>`).join('')}
      <hr>
      <select aria-label="Project"></select>
      <button role="menuitemcheckbox" data-do="before">${ICONS.eye}Show original</button>
      <hr>
      <button role="menuitem" data-do="close">${ICONS.close}Finish editing</button>
      <button role="menuitem" data-do="hide">${ICONS.hide}Hide this button</button>
    </div>
    <section class="panel" role="region" aria-label="Page editor" hidden>
        <ul class="edits" hidden></ul>
        <div class="marks" hidden>
          <div class="chips"></div>
          <button data-do="clear">Clear</button>
        </div>
        <div class="row">
          <button data-do="mic" aria-pressed="false" aria-label="Dictate">${ICONS.mic}</button>
          <button data-do="lang" aria-label="Dictation language"></button>
          <textarea rows="1" aria-label="What to change" placeholder="What to change"></textarea>
          <button class="primary" data-do="apply">Apply</button>
        </div>
        <div class="row" data-part="ship" hidden>
          <button class="count" data-do="list" aria-expanded="false"></button>
          <button data-do="undo" aria-label="Undo the last edit">${ICONS.undo}</button>
          <button class="code grow" data-do="code"></button>
        </div>
        <div class="status" role="status"></div>
    </section>`;

  const $ = (sel) => root.querySelector(sel);
  const canvas = $('canvas');
  const panel = $('.panel');
  const bubble = $('.bubble');
  const menu = $('.menu');
  const input = $('textarea');
  const select = $('select');
  const status = $('.status');
  // One line until there is more to read.
  function fit() {
    input.style.height = '40px';
    input.style.height = `${Math.min(128, input.scrollHeight + 2)}px`;
    input.scrollTop = input.scrollHeight;
  }
  const button = (name) => $(`[data-do="${name}"]`);

  function say(text, bad = false) {
    status.textContent = text;
    status.classList.toggle('bad', bad);
  }

  // ---------------------------------------------------------------- app and storage

  async function ask(message) {
    try {
      return (await browser.runtime.sendMessage(message)) || { ok: false, error: 'No answer from the app' };
    } catch (error) {
      return { ok: false, error: String((error && error.message) || error) };
    }
  }

  function save() {
    const edits = state.edits.slice(-60);
    browser.storage.local.set({ [storeKey]: { edits, project: state.project }, 'agw:lang': state.lang, 'agw:bubble': { mode: state.mode, spot } }).catch(() => {});
  }

  async function load() {
    const kept = await browser.storage.local.get([storeKey, 'agw:lang', 'agw:projects', 'agw:bubble']).catch(() => ({}));
    const page = kept[storeKey] || {};
    state.edits = page.edits || [];
    state.project = page.project || '';
    state.projects = kept['agw:projects'] || [];
    const bubbleKept = kept['agw:bubble'] || {};
    if (MODES[bubbleKept.mode]) state.mode = bubbleKept.mode;
    if (bubbleKept.spot) Object.assign(spot, bubbleKept.spot);
    state.nextEdit = 1 + Math.max(0, ...state.edits.map((e) => e.id));
    const russian = (navigator.languages || []).some((l) => l.startsWith('ru'));
    state.lang = kept['agw:lang'] || (russian ? 'ru-RU' : 'en-US');
  }

  // ---------------------------------------------------------------- preview on the page

  let pageSheet = null;
  let textUndo = [];

  const pageEdits = () => state.edits.filter((e) => e.path === location.pathname);

  function find(selector) {
    try {
      return [...document.querySelectorAll(selector)].filter((el) => el !== host);
    } catch {
      return [];
    }
  }

  // The node whose words people see: the element itself, or its longest own piece of text next to an icon.
  function textSlot(el) {
    if (el instanceof HTMLInputElement) return ['button', 'submit', 'reset'].includes(el.type) ? [el, 'value'] : [el, 'placeholder'];
    if (el instanceof HTMLTextAreaElement) return [el, 'placeholder'];
    if (!el.children.length) return [el, 'textContent'];
    const own = [...el.childNodes].filter((n) => n.nodeType === Node.TEXT_NODE && n.data.trim());
    own.sort((a, b) => b.data.length - a.data.length);
    return own.length ? [own[0], 'data'] : null;
  }

  function restoreTexts() {
    for (const { node, prop, old, text } of textUndo.reverse()) {
      if (node[prop] === text) node[prop] = old;
    }
    textUndo = [];
  }

  // Safari answers a long press with a link preview or a text selection. In the hold mode it is ours.
  const HOLD_CSS = `html, html * { -webkit-touch-callout: none !important; -webkit-user-select: none !important; user-select: none !important; }
    html input, html textarea, html [contenteditable] { -webkit-user-select: text !important; user-select: text !important; }`;

  // Safe to call again and again: frameworks re-render and put their own text and sheets back.
  function render() {
    const show = state.open && !state.before;
    const css = [...(show ? pageEdits().map((e) => e.css) : []), state.open && state.mode === 'hold' ? HOLD_CSS : '']
      .filter(Boolean).join('\n');
    if (!pageSheet) pageSheet = makeSheet('');
    if (pageSheet.agwText !== css) {
      pageSheet.replaceSync(css);
      pageSheet.agwText = css;
    }
    const sheets = [...document.adoptedStyleSheets];
    if (sheets[sheets.length - 1] !== pageSheet) {
      document.adoptedStyleSheets = [...sheets.filter((s) => s !== pageSheet), pageSheet];
    }
    let hits = 0;
    if (show) {
      for (const edit of pageEdits()) {
        for (const change of edit.texts) {
          for (const el of find(change.selector)) {
            const slot = textSlot(el);
            if (!slot) continue;
            hits += 1;
            const [node, prop] = slot;
            if (node[prop] === change.text) continue;
            if (change.old === undefined) change.old = node[prop];
            // A counter or a clock moves on by itself. Fighting it would never end.
            const known = textUndo.some((u) => u.node === node && u.prop === prop);
            if (known && node[prop] !== change.old) continue;
            textUndo.push({ node, prop, old: node[prop], text: change.text });
            node[prop] = change.text;
          }
        }
      }
    }
    redraw();
    return hits;
  }

  function rerender() {
    restoreTexts();
    return render();
  }

  let settle = 0;
  let path = location.pathname;
  const observer = new MutationObserver(() => {
    clearTimeout(settle);
    settle = setTimeout(() => {
      if (!host.isConnected && state.open) document.documentElement.append(host);
      // Sites built as an app swap the page without loading a new one.
      if (path !== location.pathname) {
        path = location.pathname;
        state.marks = state.marks.filter((m) => m.el.isConnected);
        showMarks();
        showEdits();
      }
      render();
    }, 120);
  });

  // ---------------------------------------------------------------- reading the page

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

  const STYLE_PROPS = [
    'color', 'background-color', 'background-image', 'font-size', 'font-weight', 'font-family', 'line-height', 'letter-spacing',
    'text-align', 'text-transform', 'padding', 'margin', 'border', 'border-radius', 'box-shadow', 'opacity', 'display', 'gap',
    'flex-direction', 'justify-content', 'align-items', 'grid-template-columns', 'position', 'max-width',
  ];
  const BORING = new Set(['none', 'normal', 'auto', '0px', 'static', 'rgba(0, 0, 0, 0)', 'start', '1', 'row']);

  function styleOf(el, props = STYLE_PROPS) {
    const cs = getComputedStyle(el);
    const out = {};
    for (const prop of props) {
      const value = cs.getPropertyValue(prop);
      if (value && !BORING.has(value) && !value.startsWith('0px none')) out[prop] = core.clip(value, 140);
    }
    return out;
  }

  // `brief` leaves out the surroundings, so that twenty marks still make a short request.
  function describe(el, brief) {
    const r = el.getBoundingClientRect();
    const info = {
      tag: el.localName,
      selector: selectorFor(el),
      classes: core.clip(classesOf(el), 300),
      text: words(el, 200),
      size: `${Math.round(r.width)}x${Math.round(r.height)}`,
      style: styleOf(el),
    };
    for (const name of ['role', 'aria-label', 'alt', 'type']) {
      if (el.getAttribute(name)) info[name] = core.clip(el.getAttribute(name), 80);
    }
    if (brief) return info;
    const children = [...el.children].slice(0, 10).map((c) => ({ tag: c.localName, selector: selectorFor(c), text: words(c, 60) }));
    if (children.length) info.children = children;
    const parent = el.parentElement;
    if (parent && parent !== document.body) {
      info.parent = {
        selector: selectorFor(parent),
        style: styleOf(parent, ['display', 'gap', 'flex-direction', 'justify-content', 'align-items', 'grid-template-columns', 'padding', 'background-color']),
        children: parent.children.length,
      };
    }
    return info;
  }

  const onScreen = (el) => {
    const r = el.getBoundingClientRect();
    return r.width > 0 && r.height > 0 && r.bottom > 0 && r.top < innerHeight && r.right > 0 && r.left < innerWidth;
  };

  function outline(limit) {
    const tags = 'header, nav, main, section, article, footer, aside, h1, h2, h3, button, a, img, form, input';
    return find(tags).filter(onScreen).slice(0, limit).map((el) => ({ tag: el.localName, selector: selectorFor(el), text: words(el, 50) }));
  }

  // Colours people see right now, each with a place it is used in: "green like the headline".
  function palette() {
    const seen = new Map();
    const note = (kind, value, el) => {
      if (!value || BORING.has(value)) return;
      const key = `${kind} ${value}`;
      const entry = seen.get(key) || { kind, value, uses: 0, example: '' };
      entry.uses += 1;
      if (!entry.example) entry.example = `${el.localName} ${words(el, 40)}`.trim();
      seen.set(key, entry);
    };
    for (const el of [...document.body.querySelectorAll('*')].slice(0, 3000)) {
      if (el === host || el.ownerSVGElement || !onScreen(el)) continue;
      const cs = getComputedStyle(el);
      if ([...el.childNodes].some((n) => n.nodeType === Node.TEXT_NODE && n.data.trim())) note('text', cs.color, el);
      note('background', cs.backgroundColor, el);
    }
    return [...seen.values()].sort((a, b) => b.uses - a.uses).slice(0, 24);
  }

  // Colours and radii the site already has, so that "make it our green" finds the right one.
  function theme() {
    const names = new Set();
    const walk = (rules) => {
      for (const rule of rules) {
        if (names.size > 200) return;
        if (rule.selectorText && /(^|,)\s*(:root|html|:host)\b/.test(rule.selectorText)) {
          for (const prop of rule.style) {
            if (prop.startsWith('--') && /color|bg|background|foreground|text|accent|primary|secondary|brand|surface|border|radius|font|muted/i.test(prop)) names.add(prop);
          }
        }
        if (rule.cssRules) walk(rule.cssRules);
      }
    };
    for (const sheet of document.styleSheets) {
      try { walk(sheet.cssRules); } catch { /* a sheet from another site cannot be read */ }
    }
    const cs = getComputedStyle(document.documentElement);
    const variables = {};
    for (const name of [...names].slice(0, 50)) {
      const value = cs.getPropertyValue(name).trim();
      if (value) variables[name] = core.clip(value, 80);
    }
    return { body: styleOf(document.body, ['color', 'background-color', 'font-family', 'font-size']), palette: palette(), variables };
  }

  // ---------------------------------------------------------------- marks

  function targetAt(box) {
    const all = [];
    for (const el of document.body.querySelectorAll('*')) {
      if (el === host || el.ownerSVGElement || ['script', 'style', 'br', 'template'].includes(el.localName)) continue;
      const rect = el.getBoundingClientRect();
      if (rect.width < 2 || rect.height < 2 || rect.bottom < box.top - 20 || rect.top > box.bottom + 20) continue;
      all.push({ el, rect });
    }
    const ranked = core.rankTargets(box, all).slice(0, 12);
    // Skip what lies hidden under a dialog or behind another layer.
    const visible = ranked.find(({ el, rect }) => {
      const x = Math.min(innerWidth - 1, Math.max(0, (Math.max(rect.left, box.left) + Math.min(rect.right, box.right)) / 2));
      const y = Math.min(innerHeight - 1, Math.max(0, (Math.max(rect.top, box.top) + Math.min(rect.bottom, box.bottom)) / 2));
      if (getComputedStyle(el).visibility === 'hidden') return false;
      const hit = document.elementFromPoint(x, y);
      return hit && (el.contains(hit) || hit.contains(el));
    });
    return (visible || ranked[0] || {}).el || null;
  }

  const relative = (points, el) => {
    const r = el.getBoundingClientRect();
    return points.map((p) => ({ x: p.x - r.left, y: p.y - r.top }));
  };

  function addMark(points, alone = false) {
    const box = core.strokeBox(points);
    const now = Date.now();
    const last = state.marks[state.marks.length - 1];
    if (!alone && core.continuesMark(last, box, now)) {
      const whole = core.union(last.box, box);
      const target = targetAt(whole);
      if (!target) return;
      const shifted = last.strokes.map((s) => {
        const r = last.el.getBoundingClientRect();
        return relative(s.map((p) => ({ x: p.x + r.left, y: p.y + r.top })), target);
      });
      Object.assign(last, { el: target, box: whole, at: now, strokes: [...shifted, relative(points, target)] });
    } else {
      const target = targetAt(box);
      if (!target) return;
      const mark = { n: state.nextMark, el: target, box, at: now, strokes: [relative(points, target)] };
      state.nextMark += 1;
      state.marks.push(mark);
      voice.cut(mark.n);
    }
    showMarks();
    redraw();
  }

  // Holding a finger marks an element, doing it again takes the mark back.
  function pick(point) {
    const target = targetAt(core.strokeBox([point]));
    if (!target) return;
    const old = state.marks.find((m) => m.el === target);
    if (old) removeMark(old.n);
    else addMark([point], true);
  }

  function removeMark(n) {
    state.marks = state.marks.filter((m) => m.n !== n);
    voice.forget(n);
    input.value = input.value.replace(new RegExp(`\\s*\\[${n}\\]`, 'g'), '');
    fit();
    showMarks();
    redraw();
  }

  function showMarks() {
    const chips = $('.chips');
    chips.replaceChildren(...state.marks.map((mark) => {
      const chip = document.createElement('button');
      const text = words(mark.el, 28);
      chip.textContent = `${mark.n} ×`;
      chip.setAttribute('aria-label', `Remove mark ${mark.n}, ${mark.el.localName} ${text}`);
      chip.addEventListener('click', () => removeMark(mark.n));
      return chip;
    }));
    $('.marks').hidden = !state.marks.length;
    chips.scrollLeft = chips.scrollWidth;
    showBubble();
  }

  // ---------------------------------------------------------------- pencil

  let drawing = null;
  let lastStrokeAt = 0;
  let frame = 0;

  const inPanel = (event) => event.composedPath().includes(host);
  // Whoever has a pencil can draw with it in the finger mode as well.
  const takesPencil = () => state.mode === 'pencil' || state.mode === 'hold';
  const draws = (event) => !inPanel(event) && event.isPrimary && event.button === 0
    && (state.mode === 'finger' || (takesPencil() && event.pointerType === 'pen'));

  function redraw() {
    cancelAnimationFrame(frame);
    frame = requestAnimationFrame(paint);
  }

  function paint() {
    const scale = devicePixelRatio || 1;
    const w = Math.round(innerWidth * scale);
    const h = Math.round(innerHeight * scale);
    if (canvas.width !== w || canvas.height !== h) Object.assign(canvas, { width: w, height: h });
    const g = canvas.getContext('2d');
    g.setTransform(scale, 0, 0, scale, 0, 0);
    g.clearRect(0, 0, innerWidth, innerHeight);
    if (!state.open) return;
    g.lineCap = 'round';
    g.lineJoin = 'round';
    const line = (points, dx = 0, dy = 0) => {
      g.beginPath();
      points.forEach((p, i) => (i ? g.lineTo(p.x + dx, p.y + dy) : g.moveTo(p.x + dx, p.y + dy)));
      g.stroke();
    };
    for (const mark of state.marks) {
      if (!mark.el.isConnected) continue;
      const r = mark.el.getBoundingClientRect();
      if (r.bottom < 0 || r.top > innerHeight) continue;
      g.strokeStyle = 'rgba(255,77,77,.55)';
      g.lineWidth = 2.5;
      mark.strokes.forEach((s) => line(s, r.left, r.top));
      g.strokeStyle = '#47adff';
      g.lineWidth = 2;
      g.strokeRect(r.left - 3, r.top - 3, r.width + 6, r.height + 6);
      const x = Math.max(2, r.left - 3);
      const y = Math.max(2, r.top - 25);
      g.fillStyle = '#47adff';
      g.fillRect(x, y, 22, 22);
      g.fillStyle = '#04121f';
      g.font = '700 13px -apple-system, system-ui, sans-serif';
      g.textAlign = 'center';
      g.fillText(String(mark.n), x + 11, y + 16);
    }
    if (drawing) {
      g.strokeStyle = '#ff4d4d';
      g.lineWidth = 3;
      line(drawing.points);
    }
  }

  const HOLD_MS = 450;
  let press = null;
  let heldAt = 0;
  let dismissedAt = 0;
  function startPress(e) {
    endPress();
    if (state.mode !== 'hold' || inPanel(e) || draws(e) || !e.isPrimary || e.button !== 0) return;
    const now = { x: e.clientX, y: e.clientY, held: false };
    now.timer = setTimeout(() => { now.held = true; pick(now); }, HOLD_MS);
    press = now;
  }
  function endPress() {
    if (!press) return;
    clearTimeout(press.timer);
    if (press.held) heldAt = Date.now();
    press = null;
  }
  const listeners = [
    ['pointerdown', (e) => {
      if (state.menu && !inPanel(e)) {
        openMenu(false);
        // The first tap next to an open menu only closes it. A pencil stroke counts right away.
        if (e.pointerType !== 'pen' || !takesPencil()) {
          dismissedAt = Date.now();
          e.preventDefault();
          return;
        }
      }
      startPress(e);
      if (!draws(e)) return;
      e.preventDefault();
      e.stopImmediatePropagation();
      drawing = { id: e.pointerId, points: [{ x: e.clientX, y: e.clientY }] };
      redraw();
    }],
    ['pointermove', (e) => {
      // A finger that moves wants to scroll.
      if (press && !press.held && e.isPrimary && Math.hypot(e.clientX - press.x, e.clientY - press.y) > 10) endPress();
      if (!drawing || e.pointerId !== drawing.id) return;
      e.preventDefault();
      e.stopImmediatePropagation();
      for (const p of (e.getCoalescedEvents && e.getCoalescedEvents()) || []) drawing.points.push({ x: p.clientX, y: p.clientY });
      drawing.points.push({ x: e.clientX, y: e.clientY });
      redraw();
    }],
    ['pointerup', (e) => {
      if (e.isPrimary) endPress();
      if (!drawing || e.pointerId !== drawing.id) return;
      e.preventDefault();
      e.stopImmediatePropagation();
      const { points } = drawing;
      drawing = null;
      lastStrokeAt = Date.now();
      addMark(points);
      redraw();
    }],
    ['pointercancel', (e) => {
      if (e.isPrimary) endPress();
      if (drawing && e.pointerId === drawing.id) { drawing = null; redraw(); }
    }],
    // Without this the pencil scrolls the page instead of drawing.
    ['touchstart', (e) => {
      if (inPanel(e)) return;
      const pencil = [...e.changedTouches].some((t) => t.touchType === 'stylus');
      if (state.mode === 'finger' || (takesPencil() && pencil)) e.preventDefault();
    }],
    // Lifting the finger after a hold must not open the link under it.
    ['touchend', (e) => { if ((press && press.held) || Date.now() - heldAt < 300) e.preventDefault(); }],
    ['contextmenu', (e) => { if (state.mode === 'hold' && !inPanel(e)) e.preventDefault(); }],
    ['dragstart', (e) => { if (state.mode === 'hold' && !inPanel(e)) e.preventDefault(); }],
    // A mark on a link must not follow the link.
    ['click', (e) => {
      if (inPanel(e)) return;
      const own = state.mode === 'finger' || (takesPencil() && Date.now() - lastStrokeAt < 500);
      if (own || Date.now() - Math.max(dismissedAt, heldAt) < 700) {
        e.preventDefault();
        e.stopImmediatePropagation();
      }
    }],
    ['scroll', redraw],
    ['resize', redraw],
  ];

  // ---------------------------------------------------------------- voice

  // Safari's own dictation shows the words while you talk. Where it is missing or refuses to work, the
  // sound is recorded and the Mac writes it down after the stop.
  const voice = {
    session: null,
    recording: null,
    liveFails: !Speech,
    wanted: false,
    before: '',
    phrases: [],
    cuts: [],

    show() {
      input.value = core.dictatedText(this.before, this.phrases, this.cuts);
      fit();
    },

    cut(n) {
      if (!this.wanted) return;
      if (this.recording) {
        this.recording.cuts.push({ n, at: Date.now() - this.recording.started });
        return;
      }
      const phrase = Math.max(0, this.phrases.length - 1);
      this.cuts.push({ n, phrase, offset: (this.phrases[phrase] || '').length });
      this.show();
    },

    forget(n) {
      this.cuts = this.cuts.filter((c) => c.n !== n);
      if (this.recording) this.recording.cuts = this.recording.cuts.filter((c) => c.n !== n);
    },

    start() {
      if (this.liveFails) {
        this.record();
        return;
      }
      this.wanted = true;
      this.listen();
      mic();
      say('Listening. Circle things while you talk.');
    },

    listen() {
      this.before = input.value;
      this.phrases = [];
      this.cuts = [];
      const session = new Speech();
      session.lang = state.lang;
      session.continuous = true;
      session.interimResults = true;
      session.onresult = (event) => {
        if (this.session !== session) return;
        this.phrases = [...event.results].map((r) => r[0].transcript);
        this.show();
      };
      session.onerror = (event) => {
        if (['not-allowed', 'service-not-allowed', 'language-not-supported', 'audio-capture'].includes(event.error)) {
          this.session = null;
          this.liveFails = true;
          if (this.wanted) this.record();
        }
      };
      session.onend = () => {
        if (this.session !== session) return;
        this.session = null;
        // The recogniser stops by itself after a pause. Keep going until the button is tapped.
        if (this.wanted && state.open) this.listen();
        else { this.wanted = false; mic(); }
      };
      this.session = session;
      try {
        session.start();
      } catch {
        this.session = null;
        this.liveFails = true;
        this.record();
      }
    },

    async record() {
      this.wanted = true;
      mic();
      let stream;
      try {
        stream = await navigator.mediaDevices.getUserMedia({ audio: true });
        const type = ['audio/mp4', 'audio/webm'].find((t) => MediaRecorder.isTypeSupported(t));
        const recorder = new MediaRecorder(stream, { mimeType: type, audioBitsPerSecond: 48000 });
        const chunks = [];
        recorder.ondataavailable = (event) => chunks.push(event.data);
        recorder.start();
        this.recording = { recorder, stream, chunks, cuts: [], started: Date.now() };
        // Nobody dictates an edit for three minutes. This is a microphone somebody forgot.
        this.recording.limit = setTimeout(() => this.stop(), 180000);
      } catch {
        if (stream) stream.getTracks().forEach((t) => t.stop());
        this.wanted = false;
        this.unavailable();
        return;
      }
      if (!this.wanted || !state.open) this.stop();
      else say('Recording. Tap the microphone again to finish.');
    },

    async finishRecording() {
      const { recorder, stream, chunks, cuts, started, limit } = this.recording;
      this.recording = null;
      clearTimeout(limit);
      const length = Math.max(1, Date.now() - started);
      await new Promise((resolve) => { recorder.onstop = resolve; recorder.stop(); });
      stream.getTracks().forEach((t) => t.stop());
      if (!state.open) return;
      say('Writing down what you said');
      const bytes = new Uint8Array(await new Blob(chunks).arrayBuffer());
      let binary = '';
      for (let i = 0; i < bytes.length; i += 8192) binary += String.fromCharCode(...bytes.subarray(i, i + 8192));
      const reply = await ask({ kind: 'voice', audio: btoa(binary), lang: state.lang });
      if (!reply.ok) {
        say(reply.error || 'Could not understand the recording', true);
        return;
      }
      // The Mac returns no word times, so a mark goes to the same share of the text as of the time.
      this.before = input.value;
      this.phrases = [reply.text];
      this.cuts = cuts.map(({ n, at }) => ({ n, phrase: 0, offset: Math.round((reply.text.length * at) / length) }));
      this.show();
      say('');
    },

    // Resolves after the last words have arrived.
    stop() {
      this.wanted = false;
      mic();
      if (this.recording) return this.finishRecording();
      const { session } = this;
      if (!session) return Promise.resolve();
      return new Promise((resolve) => {
        const done = () => { clearTimeout(limit); resolve(); };
        const limit = setTimeout(() => { if (this.session === session) this.session = null; resolve(); }, 1500);
        session.addEventListener('end', done, { once: true });
        session.stop();
      });
    },

    unavailable() {
      mic();
      input.focus();
      say('Safari gave no microphone here. Tap the microphone on the keyboard instead.', true);
    },
  };

  function mic() {
    const b = button('mic');
    b.classList.toggle('live', voice.wanted);
    b.setAttribute('aria-pressed', String(voice.wanted));
    b.setAttribute('aria-label', voice.wanted ? 'Stop dictation' : 'Dictate');
  }

  // ---------------------------------------------------------------- edits

  function removeEdit(edit) {
    state.edits = state.edits.filter((e) => e !== edit);
    rerender();
    showEdits();
    save();
    say('');
  }

  function showEdits() {
    $('.edits').replaceChildren(...pageEdits().map((edit) => {
      const row = document.createElement('li');
      const text = document.createElement('span');
      const note = document.createElement('small');
      text.textContent = edit.reply || edit.request;
      note.textContent = [edit.needsCode && 'finished in the code', edit.sent && 'sent'].filter(Boolean).join(', ');
      if (note.textContent) text.append(note);
      const undo = document.createElement('button');
      undo.innerHTML = ICONS.undo;
      undo.setAttribute('aria-label', `Undo: ${edit.reply || edit.request}`);
      undo.addEventListener('click', () => removeEdit(edit));
      row.append(text, undo);
      return row;
    }));
    const list = $('.edits');
    list.scrollTop = list.scrollHeight;
    const shown = pageEdits().length;
    const waiting = state.edits.filter((e) => !e.sent).length;
    $('[data-part="ship"]').hidden = !shown && !waiting;
    list.hidden = !state.listed || !shown;
    button('list').hidden = !shown;
    button('undo').hidden = !shown;
    button('list').textContent = `${shown} ${shown === 1 ? 'edit' : 'edits'} ${list.hidden ? '▾' : '▴'}`;
    button('list').setAttribute('aria-expanded', String(!list.hidden));
    button('code').hidden = waiting === 0;
    showTarget();
  }

  // The button names the project, so nobody sends a change to the wrong one.
  function showTarget() {
    const project = state.projects.find((p) => p.id === state.project);
    button('code').textContent = project ? `Send to ${project.name}` : 'Pick a project';
  }

  async function apply() {
    if (state.busy) return;
    if (voice.wanted) await voice.stop();
    const request = input.value.trim();
    if (!request) {
      if (!status.classList.contains('bad')) say('Say or type what to change.', true);
      return;
    }
    state.busy = true;
    button('apply').disabled = true;
    const started = Date.now();
    const clock = setInterval(() => say(`Changing the page, ${Math.round((Date.now() - started) / 1000)} s`), 1000);
    say('Changing the page');

    const marked = state.marks.filter((m) => m.el.isConnected);
    const marks = marked.map((m) => ({ n: m.n, ...describe(m.el, marked.length > 6) }));
    const path = location.pathname;
    const url = location.origin + location.pathname;
    const reply = await ask({
      kind: 'edit',
      payload: {
        request,
        url,
        title: document.title,
        viewport: `${innerWidth}x${innerHeight}`,
        theme: theme(),
        marks,
        outline: outline(marks.length ? 20 : 40),
        previousEdits: pageEdits().slice(-8).map(({ request: r, css, texts }) => ({ request: r, css, texts })),
      },
    });

    clearInterval(clock);
    state.busy = false;
    button('apply').disabled = false;
    if (!reply.ok) {
      say(reply.error || 'The edit failed', true);
      return;
    }
    const css = reply.css || '';
    const texts = reply.texts || [];
    if (!css && !texts.length && !reply.needsCode) {
      // A question back. The words and the marks stay for the next try.
      say(reply.reply || 'Nothing changed, try to say it differently', true);
      return;
    }
    const edit = {
      id: state.nextEdit,
      path,
      url,
      request,
      reply: reply.reply || '',
      css,
      texts,
      needsCode: Boolean(reply.needsCode),
      marks: marks.map(({ n, tag, selector, classes, text }) => ({ n, tag, selector, classes, text })),
    };
    state.nextEdit += 1;
    state.edits.push(edit);
    state.marks = [];
    state.nextMark = 1;
    state.before = false;
    input.value = '';
    fit();
    voice.before = '';
    const hits = render();
    showBefore();
    showMarks();
    showEdits();
    save();
    if (texts.length && !hits && !css) say('The new text found no place on the page. It will still go to the code.', true);
    else say(edit.reply || 'Done');
  }

  function showProjects(hint) {
    const known = state.projects.some((p) => p.id === state.project);
    // Before the list has arrived nothing is known, and a choice made earlier must not get lost.
    if (!known && state.projects.length) state.project = core.guessProject(location.hostname, state.projects);
    const options = state.projects.map((p) => new Option(p.name, p.id, false, p.id === state.project));
    select.replaceChildren(new Option(hint, '', false, !state.project), ...options);
    showTarget();
  }

  // The list from last time shows at once, the fresh one replaces it.
  async function loadProjects() {
    showProjects(state.projects.length ? 'Pick a project' : 'Loading projects');
    const reply = await ask({ kind: 'projects' });
    if (reply.ok && reply.projects.length) {
      state.projects = reply.projects;
      browser.storage.local.set({ 'agw:projects': state.projects }).catch(() => {});
    } else if (!state.projects.length) {
      say(reply.error || 'The Mac sent no projects', true);
    }
    showProjects(state.projects.length ? 'Pick a project' : 'No projects');
  }

  async function sendToCode() {
    const waiting = state.edits.filter((e) => !e.sent);
    if (!waiting.length || state.busy) return;
    if (!state.project) {
      openMenu(true);
      select.focus();
      return;
    }
    state.busy = true;
    button('code').disabled = true;
    say('Sending to the code agent');
    const reply = await ask({ kind: 'code', projectId: state.project, text: core.codePrompt(location.host, waiting) });
    state.busy = false;
    button('code').disabled = false;
    if (!reply.ok) {
      say(reply.error || 'Could not send', true);
      return;
    }
    waiting.forEach((e) => { e.sent = true; });
    save();
    showEdits();
    say('The agent is on it. ');
    if (reply.chatId) {
      const link = document.createElement('a');
      link.href = `antigravity-remote://chat?id=${encodeURIComponent(reply.chatId)}&projectId=${encodeURIComponent(state.project)}`;
      link.textContent = 'Open the chat';
      status.append(link);
    }
  }

  // ---------------------------------------------------------------- panel

  function showBefore() {
    button('before').classList.toggle('on', state.before);
    button('before').setAttribute('aria-checked', String(state.before));
  }

  function showBubble() {
    const [glyph, name] = MODES[state.mode];
    const count = state.marks.length;
    bubble.innerHTML = `${state.open ? ICONS[glyph] : ICONS.bubble}${count ? `<b>${count}</b>` : ''}`;
    bubble.classList.toggle('active', state.open && state.mode !== 'browse');
    bubble.setAttribute('aria-label', state.open ? `Page editor, ${name}` : 'Edit this page');
    bubble.setAttribute('aria-expanded', String(state.menu));
  }

  function openMenu(open) {
    state.menu = open;
    menu.hidden = !open;
    // Browsing is for looking at the page, so the input steps aside as well. The menu needs its place.
    panel.hidden = open || !state.open || state.mode === 'browse';
    for (const item of root.querySelectorAll('[data-mode]')) {
      item.classList.toggle('on', item.dataset.mode === state.mode);
      item.setAttribute('aria-checked', String(item.dataset.mode === state.mode));
    }
    showBubble();
    place();
  }

  function setMode(mode) {
    state.mode = mode;
    if (mode === 'browse') voice.stop();
    openMenu(false);
    render();
    say(MODES[mode][2]);
    save();
  }

  const actions = {
    apply,
    clear: () => {
      for (const { n } of [...state.marks]) removeMark(n);
      state.nextMark = 1;
    },
    undo: () => removeEdit(pageEdits().pop()),
    list: () => { state.listed = !state.listed; showEdits(); say(''); },
    code: sendToCode,
    close: () => api.close(),
    mic: () => (voice.wanted ? voice.stop() : voice.start()),
    before: () => { state.before = !state.before; rerender(); showBefore(); openMenu(false); say(state.before ? 'This is the original page' : ''); },
    lang: () => {
      state.lang = state.lang.startsWith('ru') ? 'en-US' : 'ru-RU';
      showLang();
      save();
      if (voice.wanted) voice.stop().then(() => voice.start());
    },
    hide: () => {
      api.close();
      forget();
      host.remove();
    },
  };

  function showLang() {
    button('lang').textContent = state.lang.slice(0, 2).toUpperCase();
  }

  root.addEventListener('click', (event) => {
    const hit = event.target.closest('[data-do]');
    if (hit && !hit.disabled) actions[hit.dataset.do]();
    const mode = event.target.closest('[data-mode]');
    if (mode) setMode(mode.dataset.mode);
  });
  // Typing takes over from dictation, otherwise the next words would overwrite it.
  input.addEventListener('input', () => { fit(); if (voice.session) { voice.session.abort(); voice.session = null; voice.wanted = false; mic(); } });
  input.addEventListener('keydown', (event) => {
    event.stopPropagation();
    if (event.key === 'Enter' && (event.metaKey || event.ctrlKey)) apply();
  });
  select.addEventListener('change', () => { state.project = select.value; showTarget(); save(); });

  // The bubble sits where the user left it. The menu and the input open next to it, towards the side
  // with more room, and always stay whole on the screen however much they hold.
  const spot = { x: 1, y: 0.8 };
  const SIZE = 52;
  const EDGE = 10;
  function place() {
    const view = globalThis.visualViewport;
    const covered = view ? innerHeight - view.height - view.offsetTop : 0;
    // The keyboard covers fixed elements in Safari without resizing the page.
    const bottom = innerHeight - (covered > 80 && root.activeElement === input ? covered : 0);
    const clamp = (value, max) => Math.max(EDGE, Math.min(max, value));
    const x = clamp(spot.x * innerWidth - SIZE / 2, innerWidth - SIZE - EDGE);
    const y = clamp(spot.y * innerHeight - SIZE / 2, bottom - SIZE - EDGE);
    bubble.style.transform = `translate(${x}px, ${y}px)`;
    for (const box of [menu, panel]) {
      if (box.hidden) continue;
      box.style.maxHeight = `${bottom - 2 * EDGE}px`;
      const w = box.offsetWidth;
      const h = box.offsetHeight;
      const right = x + SIZE / 2 < innerWidth / 2;
      let left = right ? x + SIZE + 8 : x - w - 8;
      let top = y + SIZE - h;
      if (left < EDGE || left + w > innerWidth - EDGE) {
        // A narrow screen has no room beside the bubble, so the box goes above or below it.
        left = clamp(left, innerWidth - w - EDGE);
        top = y - h - 8 >= EDGE ? y - h - 8 : y + SIZE + 8;
      }
      box.style.transform = `translate(${left}px, ${clamp(top, bottom - h - EDGE)}px)`;
    }
  }
  const sizes = new ResizeObserver(() => place());

  let grab = null;
  bubble.addEventListener('pointerdown', (e) => {
    grab = { x: e.clientX, y: e.clientY, moved: false };
    bubble.setPointerCapture(e.pointerId);
  });
  bubble.addEventListener('pointermove', (e) => {
    if (!grab || (!grab.moved && Math.hypot(e.clientX - grab.x, e.clientY - grab.y) < 8)) return;
    grab.moved = true;
    spot.x = e.clientX / innerWidth;
    spot.y = e.clientY / innerHeight;
    place();
  });
  bubble.addEventListener('pointerup', () => {
    if (grab && grab.moved) {
      spot.x = spot.x < 0.5 ? 0 : 1;
      spot.y = Math.min(1, Math.max(0, spot.y));
      place();
      save();
    }
  });
  bubble.addEventListener('pointercancel', () => { grab = null; });
  bubble.addEventListener('click', () => {
    const dragged = grab && grab.moved;
    grab = null;
    if (dragged) return;
    if (!state.open) api.open();
    else openMenu(!state.menu);
  });

  // ---------------------------------------------------------------- open and close

  // Sites where the bubble waits by itself. `launcher.js` reads this list on every page.
  async function sites(change) {
    const kept = await browser.storage.local.get('agw:sites').catch(() => ({}));
    const list = new Set(kept['agw:sites'] || []);
    change(list);
    await browser.storage.local.set({ 'agw:sites': [...list] }).catch(() => {});
  }
  const remember = () => sites((list) => list.add(location.origin));
  const forget = () => sites((list) => list.delete(location.origin));

  // Following a link must not end the editing. The page's own storage lives exactly as long as the tab.
  function stayOpen(open) {
    try {
      if (open) sessionStorage.setItem('agw-open', '1');
      else sessionStorage.removeItem('agw-open');
    } catch { /* The site forbids storage, then the button has to be tapped again. */ }
  }
  function wasOpen() {
    try { return sessionStorage.getItem('agw-open') === '1'; } catch { return false; }
  }

  const api = {
    // The button in Safari's address bar.
    async toggle() {
      await this.ready;
      if (!host.isConnected) this.show();
      if (state.open) openMenu(!state.menu);
      else this.open();
    },
    // Only the bubble. The page stays as it is.
    show() {
      document.documentElement.append(host);
      sizes.observe(panel);
      sizes.observe(menu);
      globalThis.addEventListener('resize', place);
      globalThis.visualViewport?.addEventListener('resize', place);
      globalThis.visualViewport?.addEventListener('scroll', place);
      showBubble();
      place();
    },
    open(menuToo = true) {
      state.open = true;
      stayOpen(true);
      for (const [type, fn] of listeners) globalThis.addEventListener(type, fn, { capture: true, passive: false });
      observer.observe(document.documentElement, { childList: true, subtree: true, characterData: true });
      showLang();
      showEdits();
      showMarks();
      rerender();
      loadProjects();
      openMenu(menuToo);
      remember();
    },
    close() {
      state.open = false;
      stayOpen(false);
      voice.stop();
      observer.disconnect();
      clearTimeout(settle);
      for (const [type, fn] of listeners) globalThis.removeEventListener(type, fn, { capture: true });
      state.marks = [];
      state.nextMark = 1;
      state.before = false;
      rerender();
      showBefore();
      showMarks();
      openMenu(false);
    },
  };
  globalThis.AGWEditor = api;

  // An app update puts a second editor on pages that stay open. The older one leaves.
  const REPLACED = 'agw-page-editor-replaced';
  api.ready = load().then(() => {
    const reopen = wasOpen();
    document.dispatchEvent(new Event(REPLACED));
    document.querySelectorAll('agw-page-editor').forEach((old) => old.remove());
    document.addEventListener(REPLACED, () => {
      api.close();
      host.remove();
    }, { once: true });
    api.show();
    if (reopen) api.open(false);
  });
})();
