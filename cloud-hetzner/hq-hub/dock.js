(function () {
  'use strict';
  if (typeof window === 'undefined' || typeof document === 'undefined') return;
  const host = (window.location && window.location.hostname) || '';
  if (!host.endsWith('.hq.solotounicorn.com')) return;
  if (document.getElementById('__hq_switcher_host')) return;

  const ITEMS = [
    { sub: 'hq', aliases: [], label: 'All Boards (HQ)', meta: 'hq.solotounicorn.com', url: 'https://hq.solotounicorn.com', badge: 'H' },
    { sub: 'copilot', aliases: ['rules'], label: 'Day Copilot & Rules', meta: 'copilot.hq.solotounicorn.com', url: 'https://copilot.hq.solotounicorn.com', badge: 'C' },
    { sub: 'calendar', aliases: ['events'], label: 'HCMC Events Calendar', meta: 'calendar.hq.solotounicorn.com', url: 'https://calendar.hq.solotounicorn.com', badge: 'E' },
    { sub: 'cfo', aliases: ['finance'], label: 'Finance & Personal CFO', meta: 'cfo.hq.solotounicorn.com', url: 'https://cfo.hq.solotounicorn.com', badge: '1' },
    { sub: 'network', aliases: [], label: 'Network Health & ROI', meta: 'network.hq.solotounicorn.com', url: 'https://network.hq.solotounicorn.com', badge: '2' },
    { sub: 'studio', aliases: [], label: 'Agent Social Studio', meta: 'studio.hq.solotounicorn.com', url: 'https://studio.hq.solotounicorn.com', badge: '3' },
    { sub: 'relocation', aliases: ['visa'], label: 'Relocation & Visas', meta: 'relocation.hq.solotounicorn.com', url: 'https://relocation.hq.solotounicorn.com', badge: '4' },
    { sub: 'bridge', aliases: [], label: 'Cloud Agent Bridge', meta: 'bridge.hq.solotounicorn.com', url: 'https://bridge.hq.solotounicorn.com', badge: '5' },
    { sub: 'dagu', aliases: ['cron'], label: 'Pipelines & Cron', meta: 'dagu.hq.solotounicorn.com', url: 'https://dagu.hq.solotounicorn.com', badge: '6' },
    { sub: 'vault', aliases: [], label: 'Password Vault', meta: 'vault.hq.solotounicorn.com', url: 'https://vault.hq.solotounicorn.com', badge: '7' },
    { sub: 'uptime', aliases: [], label: 'Uptime & Status', meta: 'uptime.hq.solotounicorn.com', url: 'https://uptime.hq.solotounicorn.com', badge: '8' },
    { sub: 'monitor', aliases: [], label: 'Server Telemetry', meta: 'monitor.hq.solotounicorn.com', url: 'https://monitor.hq.solotounicorn.com', badge: '9' },
    { sub: 'search', aliases: [], label: 'Private Search', meta: 'search.hq.solotounicorn.com', url: 'https://search.hq.solotounicorn.com', badge: '0' }
  ];

  const curSub = host.split('.')[0];
  const activeItem = ITEMS.find(i => i.sub === curSub || (i.aliases && i.aliases.includes(curSub))) || ITEMS[0];

  function resolveDockTheme(overrideTheme) {
    if (overrideTheme === 'light' || overrideTheme === 'dark') return overrideTheme;
    const docEl = document.documentElement;
    if (docEl && docEl.dataset && (docEl.dataset.theme === 'light' || docEl.dataset.theme === 'dark')) {
      return docEl.dataset.theme;
    }
    if (docEl && docEl.classList) {
      if (docEl.classList.contains('light')) return 'light';
      if (docEl.classList.contains('dark')) return 'dark';
    }
    try {
      const saved = localStorage.getItem('studio_theme_v6') || localStorage.getItem('hq_theme') || localStorage.getItem('sysarch_theme');
      if (saved === 'light') return 'light';
      if (saved === 'dark') return 'dark';
    } catch (e) {}
    return 'light';
  }

  const mount = document.createElement('div');
  mount.id = '__hq_switcher_host';
  const root = mount.attachShadow({ mode: 'open' });

  root.innerHTML = `
    <style>
      :host { all: initial; }
      * { box-sizing: border-box; }
      .theme-root,
      .theme-root[data-theme="dark"] {
        color-scheme: dark;
        --dk-surface: #181b21;
        --dk-pill-bg: rgba(24, 27, 33, 0.94);
        --dk-elevated: #1f232b;
        --dk-subtle: #111317;
        --dk-ink: #f3f4f6;
        --dk-ink-secondary: #a1a7b3;
        --dk-ink-muted: #6e7582;
        --dk-border: rgba(255, 255, 255, 0.08);
        --dk-border-mid: rgba(255, 255, 255, 0.12);
        --dk-border-strong: rgba(255, 255, 255, 0.16);
        --dk-border-hover: rgba(255, 255, 255, 0.28);
        --dk-pill-shadow: 0 2px 8px rgba(0, 0, 0, 0.36);
        --dk-backdrop: rgba(0, 0, 0, 0.58);
        --dk-dialog-shadow: 0 24px 64px rgba(0, 0, 0, 0.65);
        --dk-emerald: #10b981;
        --dk-emerald-ink: #34d399;
        --dk-emerald-soft: rgba(16, 185, 129, 0.12);
        --dk-emerald-border: rgba(16, 185, 129, 0.28);
        --dk-scrollbar: #272a33;
      }
      .theme-root[data-theme="light"] {
        color-scheme: light;
        --dk-surface: #ffffff;
        --dk-pill-bg: rgba(255, 255, 255, 0.94);
        --dk-elevated: #f5f6f8;
        --dk-subtle: #f1f2f5;
        --dk-ink: #111318;
        --dk-ink-secondary: #4b5262;
        --dk-ink-muted: #717888;
        --dk-border: rgba(17, 19, 24, 0.09);
        --dk-border-mid: rgba(17, 19, 24, 0.13);
        --dk-border-strong: rgba(17, 19, 24, 0.18);
        --dk-border-hover: rgba(17, 19, 24, 0.28);
        --dk-pill-shadow: 0 2px 8px rgba(15, 23, 42, 0.08);
        --dk-backdrop: rgba(15, 23, 42, 0.38);
        --dk-dialog-shadow: 0 24px 64px rgba(15, 23, 42, 0.18);
        --dk-emerald: #059669;
        --dk-emerald-ink: #047857;
        --dk-emerald-soft: rgba(5, 150, 105, 0.09);
        --dk-emerald-border: rgba(5, 150, 105, 0.25);
        --dk-scrollbar: #d4d7de;
      }
      .list::-webkit-scrollbar { width: 6px; height: 6px; }
      .list::-webkit-scrollbar-track { background: transparent; }
      .list::-webkit-scrollbar-thumb { background: var(--dk-scrollbar); border-radius: 9999px; }

      .dock {
        position: fixed;
        right: 16px;
        bottom: max(16px, env(safe-area-inset-bottom, 16px));
        z-index: 2147483640;
        font-family: 'Inter', -apple-system, BlinkMacSystemFont, 'SF Pro Text', 'Segoe UI', sans-serif;
      }
      .pill {
        display: inline-flex;
        align-items: center;
        gap: 8px;
        background: var(--dk-pill-bg);
        backdrop-filter: blur(10px);
        -webkit-backdrop-filter: blur(10px);
        color: var(--dk-ink);
        border: 1px solid var(--dk-border-strong);
        border-radius: 10px;
        padding: 7px 11px;
        font-size: 12px;
        font-weight: 500;
        cursor: pointer;
        box-shadow: var(--dk-pill-shadow);
        transition: background-color 0.15s ease, border-color 0.15s ease, color 0.15s ease;
      }
      .pill:hover {
        background: var(--dk-elevated);
        border-color: var(--dk-border-hover);
      }
      .hq-box {
        padding: 1px 5px;
        border-radius: 5px;
        background: var(--dk-subtle);
        border: 1px solid var(--dk-border-mid);
        font-family: 'JetBrains Mono', ui-monospace, SFMono-Regular, Menlo, monospace;
        font-size: 10px;
        font-weight: 600;
        color: var(--dk-ink);
      }
      .dot {
        width: 6px; height: 6px;
        border-radius: 9999px;
        background: var(--dk-emerald);
      }
      .kbd {
        font-family: 'JetBrains Mono', ui-monospace, SFMono-Regular, Menlo, monospace;
        font-size: 10px;
        color: var(--dk-ink-secondary);
        background: var(--dk-subtle);
        border: 1px solid var(--dk-border-mid);
        border-radius: 4px;
        padding: 1px 5px;
      }

      .backdrop {
        position: fixed;
        inset: 0;
        z-index: 2147483645;
        background: var(--dk-backdrop);
        backdrop-filter: blur(2px);
        -webkit-backdrop-filter: blur(2px);
        display: none;
        align-items: flex-start;
        justify-content: center;
        padding: 13vh 16px 20px;
        font-family: 'Inter', -apple-system, BlinkMacSystemFont, 'SF Pro Text', 'Segoe UI', sans-serif;
      }
      .backdrop.open { display: flex; }
      .dialog {
        width: 100%;
        max-width: 520px;
        background: var(--dk-surface);
        border: 1px solid var(--dk-border-strong);
        border-radius: 12px;
        box-shadow: var(--dk-dialog-shadow);
        overflow: hidden;
        color: var(--dk-ink);
      }
      .hdr {
        display: flex; align-items: center; gap: 10px;
        padding: 12px 15px;
        border-bottom: 1px solid var(--dk-border);
      }
      .search-ico {
        color: var(--dk-ink-muted);
        flex-shrink: 0;
      }
      .input {
        flex: 1;
        background: transparent;
        border: none;
        outline: none;
        color: var(--dk-ink);
        font-size: 14px;
        font-family: inherit;
      }
      .input::placeholder { color: var(--dk-ink-muted); }
      .esc {
        background: var(--dk-subtle);
        border: 1px solid var(--dk-border-mid);
        color: var(--dk-ink-secondary);
        border-radius: 4px;
        padding: 2px 7px;
        font-size: 10.5px;
        font-family: 'JetBrains Mono', ui-monospace, SFMono-Regular, Menlo, monospace;
        cursor: pointer;
      }
      .list {
        max-height: 52vh;
        overflow-y: auto;
        padding: 6px;
      }
      a.row {
        display: flex;
        align-items: center;
        justify-content: space-between;
        gap: 12px;
        padding: 8px 11px;
        border-radius: 8px;
        border: 1px solid transparent;
        text-decoration: none;
        color: var(--dk-ink-secondary);
      }
      a.row:hover,
      a.row.selected {
        background: var(--dk-elevated);
        border-color: var(--dk-border-strong);
        color: var(--dk-ink);
      }
      .row-title {
        font-size: 13px;
        font-weight: 600;
        color: var(--dk-ink);
        display: flex; align-items: center; gap: 7px;
      }
      .current-tag {
        font-family: 'JetBrains Mono', ui-monospace, SFMono-Regular, Menlo, monospace;
        font-size: 9.5px;
        font-weight: 500;
        color: var(--dk-emerald-ink);
        background: var(--dk-emerald-soft);
        border: 1px solid var(--dk-emerald-border);
        padding: 1px 5px;
        border-radius: 4px;
      }
      .row-meta {
        font-family: 'JetBrains Mono', ui-monospace, SFMono-Regular, Menlo, monospace;
        font-size: 10.5px;
        color: var(--dk-ink-muted);
        margin-top: 2px;
      }
      .ftr {
        padding: 8px 15px;
        border-top: 1px solid var(--dk-border);
        background: var(--dk-subtle);
        display: flex; align-items: center; justify-content: space-between;
        font-family: 'JetBrains Mono', ui-monospace, SFMono-Regular, Menlo, monospace;
        font-size: 10.5px;
        color: var(--dk-ink-muted);
      }
    </style>
    <div class="theme-root" id="themeRoot" data-theme="light">
      <div class="dock">
        <button class="pill" id="btn" type="button" title="Switch Board (Alt+H)">
          <span class="hq-box">HQ</span>
          <span class="dot"></span>
          <span>${activeItem.label}</span>
          <span class="kbd">Alt+H</span>
        </button>
      </div>
      <div class="backdrop" id="backdrop">
        <div class="dialog">
          <div class="hdr">
            <svg class="search-ico" width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><circle cx="11" cy="11" r="8"/><path d="m21 21-4.3-4.3"/></svg>
            <input class="input" id="search" type="text" placeholder="Jump to board... (Finance, Network, Studio, Vault, Cron)" autocomplete="off">
            <button class="esc" id="escBtn" type="button">ESC</button>
          </div>
          <div class="list" id="list"></div>
          <div class="ftr">
            <span>↑↓ navigate · ↵ open</span>
            <span>hq.solotounicorn.com</span>
          </div>
        </div>
      </div>
    </div>
  `;

  const themeRoot = root.getElementById('themeRoot');
  const btn = root.getElementById('btn');
  const backdrop = root.getElementById('backdrop');
  const search = root.getElementById('search');
  const listEl = root.getElementById('list');
  const escBtn = root.getElementById('escBtn');

  function syncDockTheme(storageOverride) {
    const next = resolveDockTheme(storageOverride);
    themeRoot.setAttribute('data-theme', next);
    mount.setAttribute('data-theme', next);
  }
  syncDockTheme();

  if (typeof MutationObserver !== 'undefined' && document.documentElement) {
    const themeObserver = new MutationObserver(() => syncDockTheme());
    themeObserver.observe(document.documentElement, {
      attributes: true,
      attributeFilter: ['data-theme', 'class']
    });
  }

  window.addEventListener('storage', (e) => {
    if (!e || !e.key || e.key === 'studio_theme_v6' || e.key === 'hq_theme' || e.key === 'sysarch_theme') {
      const next = (e && (e.newValue === 'light' || e.newValue === 'dark')) ? e.newValue : undefined;
      syncDockTheme(next);
    }
  });

  let selIdx = 0;
  let filtered = ITEMS.slice();

  function renderList() {
    const q = search.value.trim().toLowerCase();
    filtered = ITEMS.filter(i => !q || (i.label + ' ' + i.meta).toLowerCase().includes(q));
    if (selIdx >= filtered.length) selIdx = 0;
    listEl.innerHTML = filtered.map((i, idx) => `
      <a class="row ${idx === selIdx ? 'selected' : ''}" href="${i.url}" data-idx="${idx}">
        <div>
          <div class="row-title">
            <span>${i.label}</span>
            ${i.sub === activeItem.sub ? '<span class="current-tag">Current</span>' : ''}
          </div>
          <div class="row-meta">${i.meta}</div>
        </div>
        <span class="kbd">${i.badge}</span>
      </a>
    `).join('');

    listEl.querySelectorAll('a.row').forEach(a => {
      a.addEventListener('mouseenter', () => {
        selIdx = Number(a.dataset.idx);
        listEl.querySelectorAll('a.row').forEach((n, idx) => n.classList.toggle('selected', idx === selIdx));
      });
    });
  }

  function openModal() {
    backdrop.classList.add('open');
    search.value = '';
    selIdx = Math.max(0, ITEMS.findIndex(i => i.sub === activeItem.sub));
    renderList();
    setTimeout(() => search.focus(), 15);
  }

  function closeModal() {
    backdrop.classList.remove('open');
  }

  btn.addEventListener('click', (e) => {
    e.stopPropagation();
    backdrop.classList.contains('open') ? closeModal() : openModal();
  });
  escBtn.addEventListener('click', closeModal);
  backdrop.addEventListener('click', (e) => { if (e.target === backdrop) closeModal(); });
  search.addEventListener('input', () => { selIdx = 0; renderList(); });

  search.addEventListener('keydown', (e) => {
    if (e.key === 'Escape') {
      e.preventDefault();
      closeModal();
    } else if (e.key === 'ArrowDown' && filtered.length) {
      e.preventDefault();
      selIdx = (selIdx + 1) % filtered.length;
      renderList();
    } else if (e.key === 'ArrowUp' && filtered.length) {
      e.preventDefault();
      selIdx = (selIdx - 1 + filtered.length) % filtered.length;
      renderList();
    } else if (e.key === 'Enter' && filtered[selIdx]) {
      e.preventDefault();
      window.location.href = filtered[selIdx].url;
    }
  });

  document.addEventListener('keydown', (e) => {
    if (e.altKey && (e.key === 'h' || e.key === 'H')) {
      e.preventDefault();
      backdrop.classList.contains('open') ? closeModal() : openModal();
    } else if (e.key === 'Escape' && backdrop.classList.contains('open')) {
      closeModal();
    }
  });

  (document.body || document.documentElement).appendChild(mount);
})();
