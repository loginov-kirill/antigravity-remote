import Foundation

/// Everything the HUD puts into Google Antigravity's own window: seven colour labels on the
/// conversation rows and in the open chat's title bar.
///
/// These are plain strings with no side effects, so the logic suite can syntax-check them. They
/// only touch the DOM and never rewrite Antigravity's bundle, so an Antigravity update can at worst
/// make the labels disappear.
enum DesktopLabelScript {
    /// Bump whenever `install` changes, so windows that hold an older copy rebuild it.
    static let uiVersion = 7

    static let css = """
    [data-testid^="conversation-row-"][data-agy-color="red"]    { --agy-c: #EF4444; }
    [data-testid^="conversation-row-"][data-agy-color="orange"] { --agy-c: #F97316; }
    [data-testid^="conversation-row-"][data-agy-color="yellow"] { --agy-c: #EAB308; }
    [data-testid^="conversation-row-"][data-agy-color="green"]  { --agy-c: #22C55E; }
    [data-testid^="conversation-row-"][data-agy-color="blue"]   { --agy-c: #3B82F6; }
    [data-testid^="conversation-row-"][data-agy-color="purple"] { --agy-c: #A855F7; }
    [data-testid^="conversation-row-"][data-agy-color="pink"]   { --agy-c: #EC4899; }
    [data-testid^="conversation-row-"][data-agy-color] {
      box-shadow: inset 3.5px 0 0 var(--agy-c) !important;
      background-image: linear-gradient(90deg, color-mix(in srgb, var(--agy-c) 22%, transparent) 0%, color-mix(in srgb, var(--agy-c) 6%, transparent) 48%, transparent 88%) !important;
    }
    [data-testid^="conversation-row-"][data-agy-color][data-agy-tight-left="1"] {
      padding-left: 24px !important;
    }
    [data-testid^="conversation-row-"][data-agy-color]::before {
      content: "";
      position: absolute;
      left: 12px;
      top: 50%;
      transform: translateY(-50%);
      width: 8px;
      height: 8px;
      border-radius: 9999px;
      background: var(--agy-c);
      box-shadow: 0 0 7px color-mix(in srgb, var(--agy-c) 75%, transparent);
      pointer-events: none;
      z-index: 2;
    }
    [data-testid^="conversation-row-"][data-agy-color][data-agy-tight-left="1"]::before {
      left: 9px;
    }
    .__agy_hud_color_btn__, .__agy_hud_header_color_btn__ {
      display: inline-flex;
      align-items: center;
      justify-content: center;
      width: 24px;
      height: 24px;
      border-radius: 6px;
      border: none;
      background: transparent;
      color: var(--muted-foreground, rgba(160, 160, 160, 0.85));
      cursor: pointer;
      padding: 0;
      flex-shrink: 0;
      -webkit-app-region: no-drag;
      app-region: no-drag;
      transition: background-color 120ms ease, color 120ms ease;
    }
    .__agy_hud_header_color_btn__ {
      width: 28px;
      height: 28px;
    }
    .__agy_hud_color_btn__:hover, .__agy_hud_header_color_btn__:hover {
      background: var(--secondary, rgba(255, 255, 255, 0.10));
      color: var(--foreground, #fff);
    }
    .__agy_hud_color_dot__ {
      width: 11px;
      height: 11px;
      border-radius: 9999px;
      display: block;
      box-sizing: border-box;
    }
    .__agy_hud_tag_svg__ {
      display: block;
      pointer-events: none;
    }
    #__agy_hud_color_popover__ {
      position: fixed;
      z-index: 2147483647;
      display: none;
      align-items: center;
      gap: 6px;
      padding: 7px 9px;
      border-radius: 10px;
      background: rgba(24, 26, 32, 0.96);
      border: 1px solid rgba(255, 255, 255, 0.14);
      box-shadow: 0 10px 28px rgba(0, 0, 0, 0.48);
      backdrop-filter: blur(12px);
      -webkit-app-region: no-drag;
      app-region: no-drag;
    }
    #__agy_hud_color_popover__ * {
      -webkit-app-region: no-drag;
      app-region: no-drag;
    }
    #__agy_hud_color_popover__.open {
      display: flex;
    }
    .__agy_hud_swatch__ {
      width: 19px;
      height: 19px;
      border-radius: 9999px;
      border: 2px solid transparent;
      cursor: pointer;
      padding: 0;
      display: inline-flex;
      align-items: center;
      justify-content: center;
      color: #ffffff;
      font-size: 10px;
      font-weight: 700;
      line-height: 1;
      text-shadow: 0 1px 2px rgba(0, 0, 0, 0.55);
      transition: transform 110ms ease, border-color 110ms ease;
    }
    .__agy_hud_swatch__:hover {
      transform: scale(1.16);
    }
    .__agy_hud_swatch__.active {
      border-color: #ffffff;
      transform: scale(1.12);
    }
    .__agy_hud_clear_swatch__ {
      width: 20px;
      height: 20px;
      border-radius: 9999px;
      border: 1px solid rgba(255, 255, 255, 0.22);
      background: rgba(255, 255, 255, 0.06);
      color: rgba(255, 255, 255, 0.72);
      font-size: 11px;
      line-height: 1;
      cursor: pointer;
      display: inline-flex;
      align-items: center;
      justify-content: center;
      padding: 0;
      margin-left: 2px;
    }
    .__agy_hud_clear_swatch__:hover {
      background: rgba(255, 255, 255, 0.16);
      color: #ffffff;
    }
    """

    static var installStyle: String {
        """
        (() => {
          try {
            const id = '__agy_hud_sidebar_style__';
            const css = (\(json([css])))[0];
            let st = document.getElementById(id);
            if (!st) {
              st = document.createElement('style');
              st.id = id;
              (document.head || document.documentElement).appendChild(st);
            }
            if (st.textContent !== css) st.textContent = css;
          } catch (e) {}
        })()
        """
    }

    /// Clears what HUD versions up to patch 11 left in a window: injected checkbox and menu UI,
    /// `localStorage` keys (the only trace that reached disk, inside Antigravity's profile), and the
    /// rewritten bundle, which lives in the page's memory until the page loads again.
    ///
    /// Returns `clean`, `busy` (a rewritten bundle is loaded, but there is an unsent draft, ask
    /// again later) or `reload` (reload now). `reload` is answered at most once per window: the
    /// marker is written before the answer, so this can never turn into a reload loop.
    static let removeLegacyPatches = """
    (() => {
      const MARKER = '__agy_hud_legacy_reload__';
      for (const name of ['__agyHudCleanupListCheckboxes', '__agyHudCleanupTopNavMenu']) {
        if (typeof window[name] === 'function') {
          try { window[name](); } catch (e) {}
          window[name] = undefined;
        }
      }
      const patched = window.__AGY_HUD_SIDEBAR_PATCHED__ === true;
      if (patched) {
        // Put the rewritten bundle back on stock behaviour until it is unloaded. Its React hooks
        // still call the store functions, so those have to stay in place.
        window.__AGY_HUD_MAX_CONVOS__ = 6;
        window.__AGY_HUD_COMPACT_SIDEBAR__ = false;
        window.__AGY_HUD_INLINE_SEE_ALL__ = false;
        window.__agyHudRecordProjModel = undefined;
        try { window.__agyHudSetProjModelsMap && window.__agyHudSetProjModelsMap({}); } catch (e) {}
        try { window.__agyHudSetAutoCfg && window.__agyHudSetAutoCfg({ group: false, projects: {} }); } catch (e) {}
      }
      try {
        for (const key of ['max_convos', 'compact_sidebar', 'inline_see_all', 'group_automations',
          'auto_projects', 'project_mtimes', 'project_default_models', 'chat_colors']) {
          localStorage.removeItem('__agy_hud_' + key + '__');
        }
      } catch (e) {}
      if (!patched) {
        try { sessionStorage.removeItem(MARKER); } catch (e) {}
        return 'clean';
      }
      const hasDraft = Array.from(document.querySelectorAll('[data-testid="agent-input-box"] [contenteditable="true"]')).some(el =>
        (el.innerText || '').trim().length > 0 || !!el.querySelector('[data-lexical-decorator]'));
      const hasAnswer = Array.from(document.querySelectorAll('[data-testid="ask-question-writein"]')).some(el => {
        const field = el.matches('textarea, input') ? el : el.querySelector('textarea, input');
        return ((field && field.value) || '').trim().length > 0;
      });
      if (hasDraft || hasAnswer) return 'busy';
      try {
        if (sessionStorage.getItem(MARKER)) return 'clean';
        sessionStorage.setItem(MARKER, '1');
      } catch (e) { return 'clean'; }
      return 'reload';
    })()
    """

    /// Merges label edits made in the window while the HUD was away with the HUD's own map, newest
    /// timestamp wins, and returns the edits the HUD still has to store. `clearPendingChatId` drops
    /// the queued edit for a chat the HUD has just answered for.
    static func reconcile(
        colors: [String: String],
        updatedAtMs: [String: Double],
        clearPendingChatId: String? = nil
    ) -> String {
        """
        (() => {
          const KEY = '__agy_hud_pending_color_ops__';
          const colors = \(json(colors));
          const serverUpdatedAt = \(json(updatedAtMs));
          const clearCid = (\(json([clearPendingChatId ?? ""])))[0];
          const nowMs = Date.now();
          const pending = {};
          try {
            let raw = {};
            try { raw = JSON.parse(localStorage.getItem(KEY) || '{}') || {}; } catch (e) { raw = {}; }
            for (const [cid, entry] of Object.entries(raw)) {
              const isObj = !!entry && typeof entry === 'object';
              const val = isObj ? (entry.c || '') : (typeof entry === 'string' ? entry : '');
              const ts = isObj && typeof entry.ts === 'number' ? entry.ts : nowMs;
              const srvTs = Number(serverUpdatedAt[cid] || 0);
              if (cid === clearCid && (srvTs === 0 || srvTs + 5 >= ts)) continue;
              if ((colors[cid] || '') === val || (srvTs > 0 && srvTs >= ts)) continue;
              pending[cid] = { c: val, ts };
              if (val) colors[cid] = val;
              else delete colors[cid];
            }
            if (Object.keys(pending).length > 0) localStorage.setItem(KEY, JSON.stringify(pending));
            else localStorage.removeItem(KEY);
          } catch (e) {}
          window.__AGY_HUD_CHAT_COLORS__ = colors;
          const refresh = () => {
            if (typeof window.__agyHudRefreshChatColors === 'function') window.__agyHudRefreshChatColors();
          };
          refresh();
          setTimeout(refresh, 60);
          setTimeout(refresh, 220);
          return { pending };
        })()
        """
    }

    /// Draws the labels and the picker. Expects `reconcile` to have set the colour map.
    static func install(bridgePort: UInt16) -> String {
        """
        (() => {
          try {
            const COLOR_UI_VER = \(uiVersion);
            if (window.__AGY_HUD_COLOR_UI_VER__ === COLOR_UI_VER) return;
            if (typeof window.__agyHudCleanupColorUI === 'function') {
              try { window.__agyHudCleanupColorUI(); } catch (e) {}
            }
            // Remove any legacy buttons from older injections so they rebuild cleanly
            document.querySelectorAll('[data-agy-color-btn="1"], [data-agy-header-color-btn="1"]').forEach(el => el.remove());
            window.__AGY_HUD_COLOR_UI_VER__ = COLOR_UI_VER;

            const PALETTE = [
              { id: 'red', label: 'Red', hex: '#EF4444' },
              { id: 'orange', label: 'Orange', hex: '#F97316' },
              { id: 'yellow', label: 'Yellow', hex: '#EAB308' },
              { id: 'green', label: 'Green', hex: '#22C55E' },
              { id: 'blue', label: 'Blue', hex: '#3B82F6' },
              { id: 'purple', label: 'Purple', hex: '#A855F7' },
              { id: 'pink', label: 'Pink', hex: '#EC4899' }
            ];
            const HEX_BY_ID = Object.fromEntries(PALETTE.map(p => [p.id, p.hex]));
            const TAG_SVG = '<svg class="__agy_hud_tag_svg__" viewBox="0 0 24 24" width="14" height="14" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M12.586 2.586A2 2 0 0 0 11.172 2H4a2 2 0 0 0-2 2v7.172a2 2 0 0 0 .586 1.414l8.704 8.704a2.426 2.426 0 0 0 3.42 0l6.58-6.58a2.426 2.426 0 0 0 0-3.42z"/><circle cx="7.5" cy="7.5" r=".75" fill="currentColor"/></svg>';

            let popoverChatId = null;
            let rafScheduled = false;
            let fallbackTimer = null;

            function getCurrentRouteChatId() {
              const m = (location.pathname || '').match(/\\/c\\/([0-9a-fA-F-]{8,})/);
              return m ? m[1] : null;
            }

            function ensurePopover() {
              let pop = document.getElementById('__agy_hud_color_popover__');
              if (!pop) {
                pop = document.createElement('div');
                pop.id = '__agy_hud_color_popover__';
                pop.setAttribute('data-no-drag', '');
                pop.setAttribute('data-agy-ui', '1');
                pop.addEventListener('click', ev => ev.stopPropagation());
                document.body.appendChild(pop);
              }
              return pop;
            }

            function closePopover() {
              popoverChatId = null;
              const pop = document.getElementById('__agy_hud_color_popover__');
              if (pop) pop.classList.remove('open');
            }

            function setColorForChat(chatId, colorId) {
              if (!chatId) return;
              const ts = Date.now();
              const normalizedColor = colorId || '';
              const map = Object.assign({}, window.__AGY_HUD_CHAT_COLORS__ || {});
              if (normalizedColor) map[chatId] = normalizedColor;
              else delete map[chatId];
              try {
                const pending = JSON.parse(localStorage.getItem('__agy_hud_pending_color_ops__') || '{}') || {};
                pending[chatId] = { c: normalizedColor, ts };
                localStorage.setItem('__agy_hud_pending_color_ops__', JSON.stringify(pending));
              } catch (e) {}
              window.__AGY_HUD_CHAT_COLORS__ = map;
              closePopover();
              refreshAll();
              requestAnimationFrame(() => refreshAll());
              if (typeof window.__agyHudSetChatColor === 'function') {
                try {
                  window.__agyHudSetChatColor(JSON.stringify({ chatId, color: normalizedColor, ts }));
                } catch (e) {}
              }
              try {
                fetch('http://127.0.0.1:\(bridgePort)/api/chat/' + encodeURIComponent(chatId) + '/color', {
                  method: 'POST',
                  headers: { 'Content-Type': 'text/plain;charset=UTF-8' },
                  body: JSON.stringify({ color: normalizedColor, ts, source: 'desktop' })
                }).then(r => r.ok ? r.json() : null).then(d => {
                  if (d && d.ok) {
                    try {
                      const pending = JSON.parse(localStorage.getItem('__agy_hud_pending_color_ops__') || '{}') || {};
                      const cur = pending[chatId];
                      if (cur && typeof cur === 'object' && cur.ts === ts) {
                        delete pending[chatId];
                        if (Object.keys(pending).length === 0) localStorage.removeItem('__agy_hud_pending_color_ops__');
                        else localStorage.setItem('__agy_hud_pending_color_ops__', JSON.stringify(pending));
                      }
                    } catch (e) {}
                  }
                }).catch(() => {});
              } catch (e) {}
            }

            function openPopover(anchorEl, chatId) {
              if (!chatId) return;
              const pop = ensurePopover();
              if (pop.classList.contains('open') && popoverChatId === chatId) {
                closePopover();
                return;
              }
              popoverChatId = chatId;
              const currentColor = (window.__AGY_HUD_CHAT_COLORS__ || {})[chatId] || '';
              pop.innerHTML = '';

              for (const item of PALETTE) {
                const isActive = currentColor === item.id;
                const sw = document.createElement('button');
                sw.type = 'button';
                sw.className = '__agy_hud_swatch__' + (isActive ? ' active' : '');
                sw.style.background = item.hex;
                sw.textContent = isActive ? '✓' : '';
                sw.title = isActive ? (item.label + ' (click to clear)') : item.label;
                sw.setAttribute('aria-label', item.label);
                sw.addEventListener('click', ev => {
                  ev.stopPropagation();
                  ev.preventDefault();
                  setColorForChat(chatId, isActive ? '' : item.id);
                });
                pop.appendChild(sw);
              }

              const clr = document.createElement('button');
              clr.type = 'button';
              clr.className = '__agy_hud_clear_swatch__';
              clr.textContent = '×';
              clr.title = 'Clear color';
              clr.setAttribute('aria-label', 'Clear color');
              clr.addEventListener('click', ev => {
                ev.stopPropagation();
                ev.preventDefault();
                setColorForChat(chatId, '');
              });
              pop.appendChild(clr);

              pop.classList.add('open');
              const rect = anchorEl.getBoundingClientRect();
              const popRect = pop.getBoundingClientRect();
              let left = rect.left + (rect.width / 2) - (popRect.width / 2);
              left = Math.max(8, Math.min(left, window.innerWidth - popRect.width - 8));
              let top = rect.bottom + 6;
              if (top + popRect.height > window.innerHeight - 8) {
                top = Math.max(8, rect.top - popRect.height - 6);
              }
              pop.style.left = Math.round(left) + 'px';
              pop.style.top = Math.round(top) + 'px';
            }

            function renderButtonIcon(btn, colorId) {
              const hex = colorId ? HEX_BY_ID[colorId] : '';
              const nextKey = hex || 'none';
              if (btn.getAttribute('data-agy-icon-state') === nextKey) return;
              btn.setAttribute('data-agy-icon-state', nextKey);
              if (hex) {
                btn.innerHTML = '';
                const dot = document.createElement('span');
                dot.className = '__agy_hud_color_dot__';
                dot.style.background = hex;
                dot.style.border = '1.5px solid rgba(255,255,255,0.5)';
                dot.style.boxShadow = '0 0 6px ' + hex + '88';
                btn.appendChild(dot);
              } else {
                btn.innerHTML = TAG_SVG;
              }
            }

            function refreshAll() {
              const map = window.__AGY_HUD_CHAT_COLORS__ || {};

              // 1. Decorate sidebar & history conversation rows
              const rows = document.querySelectorAll('[data-testid^="conversation-row-"][data-cascade-id]');
              for (const row of rows) {
                const cid = row.getAttribute('data-cascade-id');
                if (!cid) continue;
                const colorId = map[cid] || '';
                if (colorId && HEX_BY_ID[colorId]) {
                  if (row.getAttribute('data-agy-color') !== colorId) {
                    row.setAttribute('data-agy-color', colorId);
                  }
                  const isIndented = row.classList.contains('pl-[30px]');
                  if (!isIndented) {
                    if (row.getAttribute('data-agy-tight-left') !== '1') {
                      row.setAttribute('data-agy-tight-left', '1');
                    }
                  } else if (row.hasAttribute('data-agy-tight-left')) {
                    row.removeAttribute('data-agy-tight-left');
                  }
                } else {
                  if (row.hasAttribute('data-agy-color')) row.removeAttribute('data-agy-color');
                  if (row.hasAttribute('data-agy-tight-left')) row.removeAttribute('data-agy-tight-left');
                }

                const pinBtn = row.querySelector('[data-testid="conversation-pin-button"]') || row.querySelector('[data-testid="conversation-kebab"]');
                if (pinBtn && pinBtn.parentElement) {
                  let btn = pinBtn.parentElement.querySelector('[data-agy-color-btn="1"]');
                  if (!btn) {
                    btn = document.createElement('button');
                    btn.type = 'button';
                    btn.className = '__agy_hud_color_btn__';
                    btn.setAttribute('data-agy-color-btn', '1');
                    btn.setAttribute('data-agy-ui', '1');
                    btn.setAttribute('data-no-drag', '');
                    btn.setAttribute('aria-label', 'Color tag');
                    btn.title = 'Color tag';
                    btn.addEventListener('click', ev => {
                      ev.stopPropagation();
                      ev.preventDefault();
                      const currentCid = row.getAttribute('data-cascade-id');
                      openPopover(btn, currentCid);
                    });
                    pinBtn.parentElement.insertBefore(btn, pinBtn);
                  }
                  renderButtonIcon(btn, colorId);
                }
              }

              // 2. Decorate open chat top titlebar toolbar
              const toolbar = document.querySelector('[data-testid="pane-titlebar-toolbar"]');
              if (toolbar) {
                const routeCid = getCurrentRouteChatId();
                let hBtn = toolbar.querySelector('[data-agy-header-color-btn="1"]');
                if (routeCid) {
                  if (!hBtn) {
                    hBtn = document.createElement('button');
                    hBtn.type = 'button';
                    hBtn.className = '__agy_hud_header_color_btn__';
                    hBtn.setAttribute('data-agy-header-color-btn', '1');
                    hBtn.setAttribute('data-agy-ui', '1');
                    hBtn.setAttribute('data-no-drag', '');
                    hBtn.setAttribute('aria-label', 'Color tag');
                    hBtn.title = 'Color tag';
                    hBtn.addEventListener('click', ev => {
                      ev.stopPropagation();
                      ev.preventDefault();
                      openPopover(hBtn, getCurrentRouteChatId());
                    });
                    toolbar.insertBefore(hBtn, toolbar.firstChild);
                  }
                  hBtn.style.display = 'inline-flex';
                  renderButtonIcon(hBtn, map[routeCid] || '');
                } else if (hBtn) {
                  hBtn.style.display = 'none';
                }
              }
            }

            function runScheduledRefresh() {
              rafScheduled = false;
              if (fallbackTimer) {
                clearTimeout(fallbackTimer);
                fallbackTimer = null;
              }
              refreshAll();
            }

            function scheduleRefresh() {
              if (rafScheduled) return;
              rafScheduled = true;
              requestAnimationFrame(runScheduledRefresh);
              // Fallback timer ensures DOM updates still execute when Antigravity is occluded/backgrounded and Chromium throttles rAF
              fallbackTimer = setTimeout(runScheduledRefresh, 75);
            }

            const onDocClick = () => closePopover();
            const onDocKeyDown = ev => { if (ev.key === 'Escape') closePopover(); };
            const onScroll = ev => {
              if (ev.target && ev.target.closest && (ev.target.closest('[role="navigation"]') || ev.target.querySelector?.('[data-testid^="conversation-row-"]'))) {
                scheduleRefresh();
              }
            };
            const onVisibilityOrFocus = () => refreshAll();

            document.addEventListener('click', onDocClick);
            document.addEventListener('keydown', onDocKeyDown);
            document.addEventListener('scroll', onScroll, true);
            document.addEventListener('visibilitychange', onVisibilityOrFocus);
            window.addEventListener('focus', onVisibilityOrFocus);
            window.addEventListener('popstate', scheduleRefresh);

            const obs = new MutationObserver(mutations => {
              for (const m of mutations) {
                const t = m.target;
                if (t && t.closest && t.closest('[data-agy-ui="1"]')) continue;
                scheduleRefresh();
                return;
              }
            });
            obs.observe(document.body || document.documentElement, {
              childList: true,
              subtree: true,
              attributes: true,
              attributeFilter: ['data-cascade-id']
            });

            window.__agyHudRefreshChatColors = refreshAll;
            window.__agyHudCleanupColorUI = () => {
              obs.disconnect();
              if (fallbackTimer) {
                clearTimeout(fallbackTimer);
                fallbackTimer = null;
              }
              document.removeEventListener('click', onDocClick);
              document.removeEventListener('keydown', onDocKeyDown);
              document.removeEventListener('scroll', onScroll, true);
              document.removeEventListener('visibilitychange', onVisibilityOrFocus);
              window.removeEventListener('focus', onVisibilityOrFocus);
              window.removeEventListener('popstate', scheduleRefresh);
            };

            refreshAll();
          } catch (e) {}
        })()
        """
    }

    private static func json(_ object: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }
}
