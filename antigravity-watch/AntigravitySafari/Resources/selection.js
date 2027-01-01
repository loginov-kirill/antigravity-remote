// Select text on any page and a button shows up under it: say what you want, and the text goes to the
// agent together with your words and the place on the page it came from.
// Safari lets nobody add to its own selection menu, so the button sits next to the selection.
(() => {
  if (globalThis.AGWSelection) return;
  globalThis.AGWSelection = true;

  const core = globalThis.AGWEditorCore;
  const { MIC, CONTROLS_CSS, makeSheet, ask, words, classesOf, selectorFor } = globalThis.AGWKit;

  const TARGET_KEY = `agw:target:${location.origin}`;
  const SETTLE_MS = 300;

  const CSS_TEXT = `
    .ask, .panel { position: fixed; left: 0; top: 0; pointer-events: auto; background: #0e0f12; color: #e6e8f0;
      border: 1px solid rgba(255,255,255,.16); box-shadow: 0 8px 28px rgba(0,0,0,.35); -webkit-user-select: none; user-select: none; -webkit-touch-callout: none; }
    button.ask { height: 44px; padding: 0 16px 0 12px; gap: 8px; border-radius: 22px; font-weight: 600; white-space: nowrap; }
    .ask svg { color: #47adff; }
    .panel { width: min(360px, calc(100vw - 20px)); display: flex; flex-direction: column; gap: 6px; padding: 6px; border-radius: 16px; overflow: hidden; }
    .head { display: flex; flex: none; align-items: center; gap: 4px; touch-action: none; cursor: grab; }
    .quote { flex: 1; min-width: 0; margin: 0 0 0 6px; padding-left: 10px; border-left: 3px solid #47adff; color: #b6bcc8; font-size: 13px;
      display: -webkit-box; -webkit-box-orient: vertical; -webkit-line-clamp: 2; overflow: hidden; overflow-wrap: anywhere; }
    .head button { color: #9aa0ad; font-size: 20px; }
  `;

  let host = null;
  let ui = null;
  // What is selected now: the text and a range that outlives the selection itself.
  let picked = null;
  // The panel that is open. A late answer for a closed one finds another object here and stops.
  let talk = null;
  let settle = 0;
  let pressing = false;
  let gone = false;
  // Known before the tap, because Safari lets the microphone start only right inside of it.
  let lang = (navigator.languages || []).some((l) => l.startsWith('ru')) ? 'ru-RU' : 'en-US';

  // ---------------------------------------------------------------- reading the page

  const elementOf = (node) => (node.nodeType === Node.ELEMENT_NODE ? node : node.parentElement);

  const shown = (el) => {
    const r = el.getBoundingClientRect();
    return r.width > 0 && r.height > 0;
  };

  // Selecting a whole paragraph ends at the very start of the next one, which was never meant.
  function trimmed(range) {
    const out = range.cloneRange();
    if (out.endOffset !== 0 || out.collapsed) return out;
    let node = out.endContainer;
    while (node.parentNode && node.parentNode !== out.commonAncestorContainer && !node.previousSibling) node = node.parentNode;
    if (node !== out.commonAncestorContainer) out.setEndBefore(node);
    return out;
  }

  function labelOf(el) {
    const label = el.labels && el.labels[0];
    return label ? words(label, 80) : '';
  }

  // Names a developer would search the code for. What was typed into a field stays on the page.
  function facts(el) {
    const out = {};
    if (el.id) out.id = core.clip(el.id, 80);
    for (const { name, value } of el.attributes) {
      if (!value || !/^(role|aria-label|name|type|placeholder|alt|data-(test|testid|test-id|cy|qa|component|slot|id|section|block))$/.test(name)) continue;
      out[name] = core.clip(value, 80);
    }
    const label = labelOf(el);
    if (label) out.label = label;
    if (el.localName === 'a' && el.href) out.href = core.clip(core.safeURL(el.href) || el.protocol, 200);
    return out;
  }

  const describe = (el, withText) => ({
    tag: el.localName,
    selector: selectorFor(el),
    classes: classesOf(el).trim(),
    facts: facts(el),
    text: withText ? words(el, 160) : '',
  });

  const levelOf = (el) => Number(el.getAttribute('aria-level')) || Number((/^h([1-6])$/.exec(el.localName) || [])[1]) || 6;

  // The headings a reader would name to say where this is, the biggest one first.
  function headings(range) {
    const scopes = 'section, article, form, li, dialog, [role="dialog"], aside, nav, footer, fieldset';
    const start = range.startContainer;
    const before = [];
    let own = null;
    for (const el of document.querySelectorAll('h1, h2, h3, h4, h5, h6, [role="heading"], legend')) {
      if (!shown(el) || !words(el, 120)) continue;
      if (range.intersectsNode(el)) {
        own = own || el;
        continue;
      }
      if (!(el.compareDocumentPosition(start) & Node.DOCUMENT_POSITION_FOLLOWING)) break;
      const scope = el.closest(scopes);
      if (!scope || scope.contains(start)) before.push(el);
    }
    const trail = own ? [own] : [];
    for (const el of before.reverse()) {
      if (!trail.length || levelOf(el) < levelOf(trail[0])) trail.unshift(el);
    }
    return trail.map((el) => words(el, 120));
  }

  // The words before and after the selection, from the smallest block that has any.
  function around(block, text) {
    const flat = text.replace(/\s+/g, ' ').trim();
    for (let el = block, i = 0; el && el !== document.documentElement && i < 5; el = el.parentElement, i += 1) {
      const all = words(el, 100000);
      if (all.length < flat.length + 20) continue;
      const at = Math.max(0, all.indexOf(flat.slice(0, 80)));
      const from = Math.max(0, at - 400);
      const to = Math.min(all.length, at + flat.length + 400);
      // A long selection would only be repeated here.
      if (flat.length > 400) return [all.slice(from, at), '[the selected text]', all.slice(at + flat.length, to)].join(' ').trim();
      return all.slice(from, to);
    }
    return '';
  }

  function describeSelection({ text, range: raw }) {
    const range = trimmed(raw);
    let block = elementOf(range.commonAncestorContainer) || document.body;
    while (block.parentElement && block !== document.body && /^(inline|contents)$/.test(getComputedStyle(block).display) && block.localName !== 'a') {
      block = block.parentElement;
    }
    const parents = [];
    for (let el = block.parentElement; el && el !== document.body && el !== document.documentElement && parents.length < 5; el = el.parentElement) {
      parents.push(describe(el, false));
    }
    const elements = [...block.querySelectorAll('h1, h2, h3, h4, h5, h6, p, li, label, legend, a, button, input, select, textarea, img, td, th, pre, blockquote')]
      .filter((el) => range.intersectsNode(el) && shown(el))
      .slice(0, 16)
      .map((el) => describe(el, true));
    return {
      text,
      url: core.safeURL(location.href),
      title: document.title,
      headings: headings(range),
      block: describe(block, false),
      parents,
      elements,
      around: around(block, text),
      screen: `${innerWidth}x${innerHeight}, ${matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'light'} theme, ${new Date().toLocaleString('sv-SE')}`,
    };
  }

  // ---------------------------------------------------------------- shell

  function build() {
    host = document.createElement('agw-selection');
    host.style.cssText = 'all: initial !important; position: fixed !important; inset: 0 !important; z-index: 2147483647 !important; pointer-events: none !important;';
    const root = host.attachShadow({ mode: 'open' });
    root.adoptedStyleSheets = [makeSheet(CONTROLS_CSS + CSS_TEXT)];
    root.innerHTML = `
      <button class="ask" hidden>${MIC}Send to agent</button>
      <section class="panel" role="dialog" aria-label="Send the selected text" hidden>
        <div class="head"><p class="quote"></p><button data-do="close" aria-label="Close">×</button></div>
        <div class="row">
          <button data-do="mic" aria-pressed="false">${MIC}</button>
          <button data-do="lang" aria-label="Dictation language"></button>
          <textarea rows="1" aria-label="What to do with it" placeholder="What to do with it"></textarea>
        </div>
        <div class="row">
          <select class="grow" aria-label="Where to send it"></select>
          <button class="primary" data-do="send">Send</button>
        </div>
        <div class="status" role="status"></div>
      </section>`;
    const $ = (sel) => root.querySelector(sel);
    ui = {
      root,
      ask: $('.ask'),
      panel: $('.panel'),
      head: $('.head'),
      quote: $('.quote'),
      input: $('textarea'),
      select: $('select'),
      status: $('.status'),
      button: (name) => $(`[data-do="${name}"]`),
    };
    // The tap itself may drop the selection, and the button must not go away under the finger.
    ui.ask.addEventListener('pointerdown', (e) => { pressing = true; e.preventDefault(); });
    const release = () => { if (pressing) { pressing = false; look(); } };
    ui.ask.addEventListener('pointercancel', release);
    // Lifted next to the button: there will be no click.
    ui.ask.addEventListener('pointerup', () => setTimeout(release, 400));
    ui.ask.addEventListener('click', () => { pressing = false; if (picked) open(); });
    ui.button('close').addEventListener('click', close);
    ui.button('mic').addEventListener('click', () => (talk.voice.wanted || talk.voice.unsent ? talk.voice.stop() : talk.voice.start()));
    ui.button('send').addEventListener('click', send);
    ui.button('lang').addEventListener('click', async () => {
      lang = lang.startsWith('ru') ? 'en-US' : 'ru-RU';
      showLang();
      browser.storage.local.set({ 'agw:lang': lang }).catch(() => {});
      const { voice } = talk;
      if (voice.session) { await voice.stop(); voice.start(); }
    });
    ui.select.addEventListener('change', () => {
      talk.target = ui.select.value;
      browser.storage.local.set({ [TARGET_KEY]: talk.target }).catch(() => {});
      say('');
    });
    ui.input.addEventListener('input', () => {
      fit();
      // Typing takes over from dictation, otherwise the next words would overwrite it.
      const { voice } = talk;
      if (voice.session) { voice.session.abort(); voice.session = null; voice.wanted = false; showMic(); }
    });
    ui.panel.addEventListener('keydown', (e) => {
      // Shortcuts of the site stay out of it.
      e.stopPropagation();
      if (e.key === 'Escape') close();
      if (e.key === 'Enter' && (e.metaKey || e.ctrlKey)) send();
    });
    new ResizeObserver(place).observe(ui.panel);

    let grab = null;
    ui.head.addEventListener('pointerdown', (e) => {
      if (e.target.closest('button')) return;
      const r = ui.panel.getBoundingClientRect();
      grab = { x: e.clientX - r.left, y: e.clientY - r.top };
      ui.head.setPointerCapture(e.pointerId);
    });
    ui.head.addEventListener('pointermove', (e) => {
      if (!grab) return;
      talk.spot = { left: e.clientX - grab.x, top: e.clientY - grab.y };
      place();
    });
    for (const type of ['pointerup', 'pointercancel']) ui.head.addEventListener(type, () => { grab = null; });
  }

  // The part of the page people see: without the keyboard, and right while the page is zoomed in.
  function view() {
    const v = globalThis.visualViewport;
    if (!v) return { left: 0, top: 0, right: innerWidth, bottom: innerHeight };
    return { left: v.offsetLeft, top: v.offsetTop, right: v.offsetLeft + v.width, bottom: v.offsetTop + v.height };
  }

  function place() {
    if (!ui) return;
    const area = view();
    const box = talk ? ui.panel : ui.ask;
    if (box.hidden) return;
    const size = { width: box.offsetWidth, height: box.offsetHeight };
    let spot = talk && talk.spot;
    if (!spot) {
      const rect = (talk ? talk.picked : picked).range.getBoundingClientRect();
      // Scrolled away: the button goes with its text, an open panel stays.
      if (!talk) host.style.setProperty('visibility', rect.bottom < area.top || rect.top > area.bottom ? 'hidden' : 'visible', 'important');
      spot = core.besideSelection(rect, size, area);
    }
    const left = Math.max(area.left + 10, Math.min(spot.left, area.right - size.width - 10));
    const top = Math.max(area.top + 10, Math.min(spot.top, area.bottom - size.height - 10));
    box.style.transform = `translate(${Math.round(left)}px, ${Math.round(top)}px)`;
  }

  // ---------------------------------------------------------------- the button

  function current() {
    const selection = document.getSelection();
    if (!selection || selection.isCollapsed || !selection.rangeCount) return null;
    const active = document.activeElement;
    if (active && (active.isContentEditable || /^(input|textarea)$/.test(active.localName))) return null;
    const range = selection.getRangeAt(0);
    const inside = elementOf(range.commonAncestorContainer);
    if (!inside || inside.closest('agw-page-editor, agw-selection')) return null;
    const text = selection.toString().replace(/\n{3,}/g, '\n\n').trim();
    return text.length > 1 ? { text, range: range.cloneRange() } : null;
  }

  function look() {
    if (talk || pressing || gone) return;
    picked = current();
    if (!picked) {
      if (ui) ui.ask.hidden = true;
      return;
    }
    if (!host) build();
    if (!host.isConnected) document.documentElement.append(host);
    ui.ask.hidden = false;
    place();
    browser.storage.local.get('agw:lang').then((kept) => { lang = kept['agw:lang'] || lang; }, () => {});
  }

  document.addEventListener('selectionchange', () => {
    clearTimeout(settle);
    if (ui && !pressing && !talk) ui.ask.hidden = true;
    settle = setTimeout(look, SETTLE_MS);
  });
  let frame = 0;
  const follow = () => {
    if (!ui || (!talk && ui.ask.hidden)) return;
    cancelAnimationFrame(frame);
    frame = requestAnimationFrame(place);
  };
  globalThis.addEventListener('scroll', follow, { capture: true, passive: true });
  globalThis.addEventListener('resize', follow);
  globalThis.visualViewport?.addEventListener('resize', follow);
  globalThis.visualViewport?.addEventListener('scroll', follow);

  // ---------------------------------------------------------------- the panel

  function say(text, bad = false) {
    ui.status.textContent = text;
    ui.status.classList.toggle('bad', bad);
  }

  function fit() {
    ui.input.style.height = '40px';
    ui.input.style.height = `${Math.min(128, ui.input.scrollHeight + 2)}px`;
    ui.input.scrollTop = ui.input.scrollHeight;
  }

  function showMic() {
    if (!talk) return;
    const b = ui.button('mic');
    b.classList.toggle('live', talk.voice.wanted);
    b.setAttribute('aria-pressed', String(talk.voice.wanted));
    b.setAttribute('aria-label', talk.voice.wanted ? 'Stop dictation' : 'Dictate');
  }

  function showLang() {
    ui.button('lang').textContent = lang.slice(0, 2).toUpperCase();
  }

  function open() {
    const mine = { picked, target: '', projects: [], chats: [], spot: null, busy: false };
    // Read now: a page that redraws itself would leave nothing to describe later.
    mine.page = describeSelection(picked);
    talk = mine;
    mine.voice = globalThis.AGWVoice({
      input: ui.input,
      fit,
      say,
      showMic,
      lang: () => lang,
      isOpen: () => talk === mine,
      hint: 'Listening. Tap Send when you are done.',
    });
    host.style.setProperty('visibility', 'visible', 'important');
    ui.ask.hidden = true;
    ui.panel.hidden = false;
    ui.input.value = '';
    ui.quote.textContent = core.clip(picked.text.replace(/\s+/g, ' '), 160);
    ui.button('send').disabled = false;
    say('');
    fit();
    showLang();
    place();
    mine.voice.start();
    prepare(mine);
  }

  async function prepare(mine) {
    const editorKey = `agw:${location.origin}`;
    const kept = await browser.storage.local.get(['agw:projects', 'agw:chats', TARGET_KEY, editorKey]).catch(() => ({}));
    if (talk !== mine) return;
    mine.projects = kept['agw:projects'] || [];
    mine.chats = kept['agw:chats'] || [];
    const project = (kept[editorKey] || {}).project;
    mine.target = kept[TARGET_KEY] || (project ? `new:${project}` : '');
    showTargets(mine);

    // The lists from last time show at once, the fresh ones replace them.
    const fresh = async (kind) => {
      const reply = await ask({ kind });
      if (!reply.ok) return reply.error || 'Cannot reach Mac';
      mine[kind] = reply[kind];
      browser.storage.local.set({ [`agw:${kind}`]: reply[kind] }).catch(() => {});
      return '';
    };
    const errors = await Promise.all([fresh('chats'), fresh('projects')]);
    mine.fresh = true;
    if (talk !== mine) return;
    showTargets(mine);
    if (!mine.projects.length && !mine.chats.length) say(errors.find(Boolean) || 'The Mac sent no projects', true);
  }

  // "new:<project>" starts a chat, "chat:<id>" writes into one.
  function showTargets(mine) {
    const ids = new Set([...mine.chats.map((c) => `chat:${c.id}`), ...mine.projects.map((p) => `new:${p.id}`)]);
    const guess = core.guessProject(location.hostname, mine.projects);
    // A chat that left the list is not a place to write to. Until the fresh list is here it may come back.
    let chosen = ids.has(mine.target) ? mine.target : '';
    if (!chosen && guess && (!mine.target || mine.fresh)) chosen = `new:${guess}`;
    if (chosen || mine.fresh) mine.target = chosen;
    const group = (label, options) => {
      const g = document.createElement('optgroup');
      g.label = label;
      g.append(...options);
      return g;
    };
    const option = (value, text) => new Option(text, value, false, value === chosen);
    ui.select.replaceChildren(
      new Option('Where to send it', '', false, !chosen),
      group('Chats', mine.chats.map((c) => option(`chat:${c.id}`, core.clip(c.title, 48)))),
      group('New chat in', mine.projects.map((p) => option(`new:${p.id}`, `New chat: ${p.name}`))),
    );
  }

  async function send() {
    const mine = talk;
    if (!mine || mine.busy) return;
    mine.busy = true;
    ui.button('send').disabled = true;
    const done = () => {
      mine.busy = false;
      if (talk === mine) ui.button('send').disabled = false;
    };
    const { voice } = mine;
    const spoke = voice.wanted || voice.unsent;
    if (spoke) await voice.stop();
    if (talk !== mine) return;
    // The words did not make it, and the text alone is not what was meant. A second tap sends it anyway
    // when there is nothing to save.
    if (voice.unsent || (spoke && !ui.input.value.trim())) {
      if (!ui.status.classList.contains('bad')) say('I heard nothing. Tap Send again to send only the text.', true);
      done();
      return;
    }
    const target = ui.select.value;
    if (!target) {
      say('Pick where to send it.', true);
      done();
      return;
    }
    say('Sending');
    const text = core.selectionPrompt(ui.input.value.trim(), mine.page);
    const id = target.slice(target.indexOf(':') + 1);
    const chat = target.startsWith('chat:') ? mine.chats.find((c) => c.id === id) : null;
    const projectId = chat ? chat.projectId : id;
    const reply = await ask(chat ? { kind: 'send', chatId: id, projectId, text } : { kind: 'code', projectId, text });
    done();
    if (talk !== mine) return;
    if (!reply.ok) {
      say(reply.error || 'Could not send', true);
      return;
    }
    browser.storage.local.set({ [TARGET_KEY]: target }).catch(() => {});
    ui.input.value = '';
    fit();
    ui.button('send').disabled = true;
    say('Sent. ');
    if (reply.chatId) {
      const link = document.createElement('a');
      link.href = `antigravity-remote://chat?id=${encodeURIComponent(reply.chatId)}&projectId=${encodeURIComponent(projectId)}`;
      link.textContent = 'Open the chat';
      ui.status.append(link);
    }
    setTimeout(() => { if (talk === mine) close(); }, 6000);
  }

  function close() {
    const { voice } = talk;
    talk = null;
    voice.stop();
    ui.panel.hidden = true;
    picked = null;
    document.getSelection()?.removeAllRanges();
  }

  // An app update runs this file again on pages that stay open. The older button leaves.
  const REPLACED = 'agw-selection-replaced';
  document.dispatchEvent(new Event(REPLACED));
  document.addEventListener(REPLACED, () => {
    if (talk) close();
    if (host) host.remove();
    gone = true;
  }, { once: true });
})();
