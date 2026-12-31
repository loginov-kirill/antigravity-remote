// The page editor: circle an element with the pencil, say what to change, see it on the page at once.
// Runs in the page next to its own scripts but in a world of its own. All UI sits in a shadow root.
(() => {
  if (globalThis.AGWEditor) {
    globalThis.AGWEditor.toggle();
    return;
  }

  const core = globalThis.AGWEditorCore;
  const storeKey = `agw:${location.origin}`;
  const Speech = globalThis.SpeechRecognition || globalThis.webkitSpeechRecognition;

  const state = {
    open: false,
    busy: false,
    before: false,
    finger: false,
    minimized: false,
    marks: [],
    edits: [],
    projects: null,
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
    min: icon('M6 9l6 6 6-6'),
    close: icon('M6 6l12 12M18 6L6 18'),
    undo: icon('M9 7L4 12l5 5M4 12h10a6 6 0 0 1 6 6'),
  };

  const CSS_TEXT = `
    :host { all: initial; }
    [hidden] { display: none !important; }
    * { box-sizing: border-box; font: 500 15px/1.4 -apple-system, system-ui, sans-serif; letter-spacing: 0; }
    canvas { position: fixed; inset: 0; width: 100%; height: 100%; pointer-events: none; }
    .panel { position: fixed; right: 16px; bottom: 16px; width: min(420px, calc(100vw - 32px)); pointer-events: auto;
      background: #0e0f12; color: #e6e8f0; border: 1px solid rgba(255,255,255,.14); border-radius: 18px;
      box-shadow: 0 18px 50px rgba(0,0,0,.45); overflow: hidden; -webkit-user-select: none; user-select: none; }
    header { display: flex; align-items: center; gap: 4px; padding: 6px 6px 6px 16px; touch-action: none; cursor: grab; }
    header b { flex: 1; font-weight: 650; }
    button { border: 0; background: none; color: inherit; cursor: pointer; border-radius: 12px; min-width: 44px; min-height: 44px;
      display: inline-flex; align-items: center; justify-content: center; gap: 6px; padding: 0 10px; touch-action: manipulation; }
    button:disabled { opacity: .4; cursor: default; }
    button:focus-visible, select:focus-visible, textarea:focus-visible, a:focus-visible { outline: 2px solid #47adff; outline-offset: -2px; }
    svg { width: 22px; height: 22px; fill: none; stroke: currentColor; stroke-width: 1.8; stroke-linecap: round; stroke-linejoin: round; }
    .on { background: rgba(71,173,255,.2); color: #7cc4ff; }
    .live { background: #ff4d4d; color: #fff; }
    .body { padding: 0 12px 12px; display: grid; gap: 10px; }
    .minimized .body { display: none; }
    .edits { display: grid; gap: 6px; max-height: 26vh; overflow: auto; margin: 0; padding: 0; list-style: none; }
    .edits:empty, .chips:empty, .status:empty { display: none; }
    .edits li { display: flex; align-items: center; gap: 4px; background: #181a1f; border-radius: 12px; padding: 2px 2px 2px 12px; }
    .edits span { flex: 1; padding: 8px 0; -webkit-user-select: text; user-select: text; overflow-wrap: anywhere; }
    .edits small { display: block; font-size: 12px; color: #9aa0ad; }
    .chips { display: flex; flex-wrap: wrap; gap: 6px; }
    .chips button { min-height: 36px; background: rgba(255,92,92,.16); color: #ffb3b3; padding: 0 12px; font-size: 13px; max-width: 100%; }
    .chips i { font-style: normal; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; font-size: 13px; }
    textarea { width: 100%; min-height: 72px; max-height: 30vh; resize: none; border: 1px solid rgba(255,255,255,.12); border-radius: 12px;
      background: #181a1f; color: #fff; padding: 10px 12px; font-size: 16px; -webkit-user-select: text; user-select: text; }
    textarea::placeholder { color: #8a909c; }
    .row { display: flex; align-items: center; gap: 6px; }
    .grow { flex: 1; min-width: 0; }
    .primary { background: #47adff; color: #04121f; font-weight: 650; padding: 0 18px; }
    .code { background: #3dd68c; color: #04170d; font-weight: 650; padding: 0 16px; white-space: nowrap; }
    select { height: 44px; border-radius: 12px; border: 1px solid rgba(255,255,255,.12); background: #181a1f; color: #e6e8f0; padding: 0 10px; font-size: 16px; }
    .status { color: #9aa0ad; font-size: 13px; }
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
    <section class="panel" role="region" aria-label="Page editor">
      <header>
        <b>Page editor</b>
        <button data-do="before" aria-pressed="false" aria-label="Show the page before the changes">${ICONS.eye}</button>
        <button data-do="minimize" aria-label="Collapse">${ICONS.min}</button>
        <button data-do="close" aria-label="Close the editor">${ICONS.close}</button>
      </header>
      <div class="body">
        <ul class="edits"></ul>
        <div class="chips"></div>
        <textarea aria-label="What to change" placeholder="Circle something with the pencil and say what to change"></textarea>
        <div class="row">
          <button data-do="mic" aria-pressed="false" aria-label="Dictate">${ICONS.mic}</button>
          <button data-do="lang" aria-label="Dictation language"></button>
          <button data-do="finger" aria-pressed="false" aria-label="Draw with a finger">${ICONS.pen}</button>
          <span class="grow"></span>
          <button class="primary" data-do="apply">Apply</button>
        </div>
        <div class="row" data-part="ship" hidden>
          <select class="grow" aria-label="Project"></select>
          <button class="code" data-do="code">Send to code</button>
        </div>
        <div class="status" role="status"></div>
      </div>
    </section>`;

  const $ = (sel) => root.querySelector(sel);
  const canvas = $('canvas');
  const panel = $('.panel');
  const input = $('textarea');
  const select = $('select');
  const status = $('.status');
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
    browser.storage.local.set({ [storeKey]: { edits, project: state.project }, 'agw:lang': state.lang }).catch(() => {});
  }

  async function load() {
    const kept = await browser.storage.local.get([storeKey, 'agw:lang']).catch(() => ({}));
    const page = kept[storeKey] || {};
    state.edits = page.edits || [];
    state.project = page.project || '';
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

  // Safe to call again and again: frameworks re-render and put their own text and sheets back.
  function render() {
    const show = state.open && !state.before;
    const css = show ? pageEdits().map((e) => e.css).filter(Boolean).join('\n') : '';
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
  const observer = new MutationObserver(() => {
    clearTimeout(settle);
    settle = setTimeout(() => {
      if (!host.isConnected && state.open) document.documentElement.append(host);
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

  function describe(el) {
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

  function addMark(points) {
    const box = core.strokeBox(points);
    const now = Date.now();
    const last = state.marks[state.marks.length - 1];
    if (core.continuesMark(last, box, now)) {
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

  function removeMark(n) {
    state.marks = state.marks.filter((m) => m.n !== n);
    voice.forget(n);
    input.value = input.value.replace(new RegExp(`\\s*\\[${n}\\]`, 'g'), '');
    showMarks();
    redraw();
  }

  function showMarks() {
    const chips = $('.chips');
    chips.replaceChildren(...state.marks.map((mark) => {
      const chip = document.createElement('button');
      const label = document.createElement('i');
      const text = words(mark.el, 28);
      label.textContent = `${mark.n}  ${mark.el.localName}${text ? ` "${text}"` : ''}  ×`;
      chip.setAttribute('aria-label', `Remove mark ${mark.n}`);
      chip.append(label);
      chip.addEventListener('click', () => removeMark(mark.n));
      return chip;
    }));
  }

  // ---------------------------------------------------------------- pencil

  let drawing = null;
  let lastStrokeAt = 0;
  let frame = 0;

  const inPanel = (event) => event.composedPath().includes(panel);
  const draws = (event) => state.open && !state.minimized && !inPanel(event)
    && (event.pointerType === 'pen' || state.finger) && event.isPrimary && event.button === 0;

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
    if (!state.open || state.minimized) return;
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

  const listeners = [
    ['pointerdown', (e) => {
      if (!draws(e)) return;
      e.preventDefault();
      e.stopImmediatePropagation();
      drawing = { id: e.pointerId, points: [{ x: e.clientX, y: e.clientY }] };
      redraw();
    }],
    ['pointermove', (e) => {
      if (!drawing || e.pointerId !== drawing.id) return;
      e.preventDefault();
      e.stopImmediatePropagation();
      for (const p of (e.getCoalescedEvents && e.getCoalescedEvents()) || []) drawing.points.push({ x: p.clientX, y: p.clientY });
      drawing.points.push({ x: e.clientX, y: e.clientY });
      redraw();
    }],
    ['pointerup', (e) => {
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
      if (drawing && e.pointerId === drawing.id) { drawing = null; redraw(); }
    }],
    // Without this the pencil scrolls the page. Fingers keep scrolling unless finger drawing is on.
    ['touchstart', (e) => {
      if (!state.open || state.minimized || inPanel(e)) return;
      if (state.finger || [...e.changedTouches].some((t) => t.touchType === 'stylus')) e.preventDefault();
    }],
    // A mark on a link must not follow the link.
    ['click', (e) => {
      if (inPanel(e) || !state.open || state.minimized) return;
      if (state.finger || Date.now() - lastStrokeAt < 500) {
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
      input.scrollTop = input.scrollHeight;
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
      else say('Recording. Circle things while you talk, then tap the microphone again.');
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
      undo.addEventListener('click', () => {
        state.edits = state.edits.filter((e) => e !== edit);
        rerender();
        showEdits();
        save();
      });
      row.append(text, undo);
      return row;
    }));
    const list = $('.edits');
    list.scrollTop = list.scrollHeight;
    const waiting = state.edits.filter((e) => !e.sent).length;
    $('[data-part="ship"]').hidden = waiting === 0;
    button('code').textContent = waiting > 1 ? `Send ${waiting} to code` : 'Send to code';
    if (waiting && !state.projects) loadProjects();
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

    const marks = state.marks.filter((m) => m.el.isConnected).slice(-8).map((m) => ({ n: m.n, ...describe(m.el) }));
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
    voice.before = '';
    const hits = render();
    showBefore();
    showMarks();
    showEdits();
    save();
    if (texts.length && !hits && !css) say('The new text found no place on the page. It will still go to the code.', true);
    else say(`Done in ${((Date.now() - started) / 1000).toFixed(1)} s`);
  }

  async function loadProjects() {
    state.projects = [];
    const reply = await ask({ kind: 'projects' });
    if (!reply.ok) {
      state.projects = null;
      say(reply.error || 'Could not load the projects', true);
      return;
    }
    state.projects = reply.projects || [];
    const known = state.projects.some((p) => p.id === state.project);
    if (!known) state.project = core.guessProject(location.hostname, state.projects);
    const options = state.projects.map((p) => new Option(p.name, p.id, false, p.id === state.project));
    select.replaceChildren(new Option('Pick a project', '', false, !state.project), ...options);
  }

  async function sendToCode() {
    const waiting = state.edits.filter((e) => !e.sent);
    if (!waiting.length || state.busy) return;
    if (!state.project) {
      say('Pick the project of this site first.', true);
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
    const b = button('before');
    b.classList.toggle('on', state.before);
    b.setAttribute('aria-pressed', String(state.before));
  }

  const actions = {
    apply,
    code: sendToCode,
    close: () => api.toggle(),
    mic: () => (voice.wanted ? voice.stop() : voice.start()),
    before: () => { state.before = !state.before; rerender(); showBefore(); say(state.before ? 'This is the page before the changes' : ''); },
    finger: () => {
      state.finger = !state.finger;
      button('finger').classList.toggle('on', state.finger);
      button('finger').setAttribute('aria-pressed', String(state.finger));
      say(state.finger ? 'Draw with a finger. Tap the pen again to scroll.' : '');
    },
    lang: () => {
      state.lang = state.lang.startsWith('ru') ? 'en-US' : 'ru-RU';
      showLang();
      save();
      if (voice.wanted) voice.stop().then(() => voice.start());
    },
    minimize: () => {
      state.minimized = !state.minimized;
      panel.classList.toggle('minimized', state.minimized);
      button('minimize').setAttribute('aria-label', state.minimized ? 'Expand' : 'Collapse');
      button('minimize').style.transform = state.minimized ? 'rotate(180deg)' : '';
      redraw();
    },
  };

  function showLang() {
    button('lang').textContent = state.lang.slice(0, 2).toUpperCase();
  }

  root.addEventListener('click', (event) => {
    const hit = event.target.closest('[data-do]');
    if (hit && !hit.disabled) actions[hit.dataset.do]();
  });
  // Typing takes over from dictation, otherwise the next words would overwrite it.
  input.addEventListener('input', () => { if (voice.session) { voice.session.abort(); voice.session = null; voice.wanted = false; mic(); } });
  input.addEventListener('keydown', (event) => {
    event.stopPropagation();
    if (event.key === 'Enter' && (event.metaKey || event.ctrlKey)) apply();
  });
  select.addEventListener('change', () => { state.project = select.value; save(); });

  const offset = { x: 0, y: 0, keyboard: 0 };
  function place() {
    const r = panel.getBoundingClientRect();
    const free = { x: r.left - offset.x, y: r.top - offset.y + offset.keyboard };
    offset.x = Math.min(innerWidth - r.width - 8 - free.x, Math.max(8 - free.x, offset.x));
    offset.y = Math.min(innerHeight - 60 - free.y, Math.max(8 - free.y, offset.y));
    panel.style.transform = `translate(${offset.x}px, ${offset.y - offset.keyboard}px)`;
  }

  let grab = null;
  const header = $('header');
  header.addEventListener('pointerdown', (e) => {
    if (e.target.closest('button')) return;
    grab = { x: e.clientX - offset.x, y: e.clientY - offset.y };
    header.setPointerCapture(e.pointerId);
  });
  header.addEventListener('pointermove', (e) => {
    if (!grab) return;
    offset.x = e.clientX - grab.x;
    offset.y = e.clientY - grab.y;
    place();
  });
  for (const type of ['pointerup', 'pointercancel']) header.addEventListener(type, () => { grab = null; });

  // The on-screen keyboard covers fixed elements in Safari without resizing the page.
  function aboveKeyboard() {
    const view = globalThis.visualViewport;
    const hidden = view ? Math.max(0, innerHeight - view.height - view.offsetTop) : 0;
    offset.keyboard = hidden > 80 && root.activeElement === input ? hidden : 0;
    panel.style.transform = `translate(${offset.x}px, ${offset.y - offset.keyboard}px)`;
  }

  // ---------------------------------------------------------------- open and close

  const api = {
    toggle() {
      if (state.open) this.close();
      else this.open();
    },
    open() {
      state.open = true;
      document.documentElement.append(host);
      for (const [type, fn] of listeners) globalThis.addEventListener(type, fn, { capture: true, passive: false });
      globalThis.visualViewport?.addEventListener('resize', aboveKeyboard);
      globalThis.visualViewport?.addEventListener('scroll', aboveKeyboard);
      observer.observe(document.documentElement, { childList: true, subtree: true, characterData: true });
      showLang();
      showEdits();
      showMarks();
      rerender();
      say(pageEdits().length ? '' : 'Circle things with the pencil. No pencil? Tap the pen button and use a finger.');
    },
    close() {
      state.open = false;
      voice.stop();
      observer.disconnect();
      clearTimeout(settle);
      for (const [type, fn] of listeners) globalThis.removeEventListener(type, fn, { capture: true });
      globalThis.visualViewport?.removeEventListener('resize', aboveKeyboard);
      globalThis.visualViewport?.removeEventListener('scroll', aboveKeyboard);
      rerender();
      host.remove();
    },
  };
  globalThis.AGWEditor = api;

  load().then(() => api.open());
})();
