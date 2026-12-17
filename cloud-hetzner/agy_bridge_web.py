#!/usr/bin/env python3
"""
Embedded Mobile & Desktop Web Dashboard HTML shell for `agy_linux_bridge.py`.

Serves `GET /` and `GET /index.html` (`bridge.hq.solotounicorn.com`) using the
HQ & SystemBlocks Architectural Design System (Graphite Dark + Architectural Light)
so any mobile or desktop browser can connect with `?token=<BRIDGE_AUTH_TOKEN>`
alongside the native iOS `AntigravityRemote` and watchOS `AntigravityWatch` apps.
Strictly 100% English UI per project rules.
"""

from __future__ import annotations

MOBILE_WEB_DASHBOARD_HTML = """<!DOCTYPE html>
<html lang="en" data-theme="dark">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<meta name="apple-mobile-web-app-capable" content="yes">
<meta name="apple-mobile-web-app-status-bar-style" content="black-translucent">
<meta name="apple-mobile-web-app-title" content="Antigravity Cloud">
<meta name="theme-color" content="#0d0e11">
<script>
  try {
    var savedTheme = localStorage.getItem('hq_theme') || localStorage.getItem('sysarch_theme');
    var activeTheme = savedTheme === 'light' ? 'light' : 'dark';
    document.documentElement.dataset.theme = activeTheme;
    if (activeTheme === 'light') {
      var metaTheme = document.querySelector('meta[name="theme-color"]');
      if (metaTheme) metaTheme.setAttribute('content', '#f7f7f5');
    }
  } catch (e) {}
</script>
<link rel="preconnect" href="https://fonts.googleapis.com">
<link rel="preconnect" href="https://fonts.gstatic.com" crossorigin>
<link href="https://fonts.googleapis.com/css2?family=Inter:wght@400;500;600;700&family=JetBrains+Mono:wght@400;500;600&display=swap" rel="stylesheet">
<title>Cloud Bridge · Antigravity Cloud</title>
<style>
  :root,
  [data-theme="dark"] {
    color-scheme: dark;
    --font-sans: 'Inter', -apple-system, BlinkMacSystemFont, 'SF Pro Text', 'Segoe UI', sans-serif;
    --font-mono: 'JetBrains Mono', ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace;

    --sb-bg: #0d0e11;
    --sb-panel: #14161b;
    --sb-topbar: rgba(20, 22, 27, 0.92);
    --sb-surface: #181b21;
    --sb-surface-elevated: #1f232b;
    --sb-surface-subtle: #111317;
    --sb-border: rgba(255, 255, 255, 0.08);
    --sb-border-strong: rgba(255, 255, 255, 0.16);
    --sb-ink: #f3f4f6;
    --sb-ink-secondary: #a1a7b3;
    --sb-ink-muted: #6e7582;

    --sb-primary-bg: #f3f4f6;
    --sb-primary-fg: #0d0e11;
    --sb-primary-hover: #ffffff;

    --sb-accent: #3b82f6;
    --sb-accent-ink: #60a5fa;
    --sb-accent-soft: rgba(59, 130, 246, 0.12);
    --sb-accent-border: rgba(96, 165, 250, 0.28);

    --sb-emerald: #10b981;
    --sb-emerald-ink: #34d399;
    --sb-amber: #f59e0b;
    --sb-amber-ink: #fbbf24;
    --sb-amber-soft: rgba(245, 158, 11, 0.12);
    --sb-amber-border: rgba(251, 191, 36, 0.28);
    --sb-crimson: #ef4444;
    --sb-crimson-ink: #f87171;
    --sb-crimson-soft: rgba(239, 68, 68, 0.12);
    --sb-crimson-border: rgba(248, 113, 113, 0.30);
    --sb-purple: #a855f7;

    --sb-card-shadow: 0 1px 2px rgba(0, 0, 0, 0.28);
    --sb-dialog-shadow: 0 24px 64px rgba(0, 0, 0, 0.6);
    --sb-backdrop: rgba(0, 0, 0, 0.56);
    --sb-scrollbar: #272a33;
    --sb-scrollbar-hover: #3a3e4a;
  }

  [data-theme="light"] {
    color-scheme: light;
    --sb-bg: #f7f7f5;
    --sb-panel: #ffffff;
    --sb-topbar: rgba(255, 255, 255, 0.92);
    --sb-surface: #ffffff;
    --sb-surface-elevated: #f5f6f8;
    --sb-surface-subtle: #f1f2f5;
    --sb-border: rgba(17, 19, 24, 0.09);
    --sb-border-strong: rgba(17, 19, 24, 0.18);
    --sb-ink: #111318;
    --sb-ink-secondary: #4b5262;
    --sb-ink-muted: #717888;

    --sb-primary-bg: #111318;
    --sb-primary-fg: #ffffff;
    --sb-primary-hover: #252934;

    --sb-accent: #2563eb;
    --sb-accent-ink: #1d4ed8;
    --sb-accent-soft: rgba(37, 99, 235, 0.08);
    --sb-accent-border: rgba(37, 99, 235, 0.24);

    --sb-emerald: #059669;
    --sb-emerald-ink: #047857;
    --sb-amber: #d97706;
    --sb-amber-ink: #b45309;
    --sb-amber-soft: rgba(217, 119, 6, 0.09);
    --sb-amber-border: rgba(217, 119, 6, 0.26);
    --sb-crimson: #dc2626;
    --sb-crimson-ink: #b91c1c;
    --sb-crimson-soft: rgba(220, 38, 38, 0.08);
    --sb-crimson-border: rgba(220, 38, 38, 0.24);
    --sb-purple: #9333ea;

    --sb-card-shadow: 0 1px 2px rgba(15, 23, 42, 0.04);
    --sb-dialog-shadow: 0 24px 64px rgba(15, 23, 42, 0.16);
    --sb-backdrop: rgba(15, 23, 42, 0.36);
    --sb-scrollbar: #d4d7de;
    --sb-scrollbar-hover: #b4b9c4;
  }

  * { box-sizing: border-box; margin: 0; padding: 0; -webkit-tap-highlight-color: transparent; }
  html, body {
    min-height: 100%;
    background-color: var(--sb-bg);
    color: var(--sb-ink);
    font-family: var(--font-sans);
    font-feature-settings: 'cv02', 'cv03', 'cv04', 'cv11';
    font-variant-numeric: tabular-nums;
    -webkit-font-smoothing: antialiased;
    -moz-osx-font-smoothing: grayscale;
  }
  ::-webkit-scrollbar { width: 6px; height: 6px; }
  ::-webkit-scrollbar-track { background: transparent; }
  ::-webkit-scrollbar-thumb { background: var(--sb-scrollbar); border-radius: 9999px; }
  ::-webkit-scrollbar-thumb:hover { background: var(--sb-scrollbar-hover); }

  /* Sticky 54px HQ Topbar */
  .navbar {
    position: sticky;
    top: 0;
    z-index: 40;
    min-height: calc(54px + env(safe-area-inset-top, 0px));
    padding: env(safe-area-inset-top, 0px) 24px 0;
    background: var(--sb-topbar);
    backdrop-filter: blur(12px);
    -webkit-backdrop-filter: blur(12px);
    border-bottom: 1px solid var(--sb-border);
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 12px;
  }
  .nav-left { display: flex; align-items: center; gap: 14px; min-width: 0; }
  .brand-link {
    display: flex; align-items: center; gap: 9px;
    text-decoration: none; color: var(--sb-ink); flex-shrink: 0;
  }
  .brand-badge {
    width: 26px; height: 26px;
    border-radius: 7px;
    background: var(--sb-surface);
    border: 1px solid var(--sb-border-strong);
    display: flex; align-items: center; justify-content: center;
    font-family: var(--font-mono);
    font-size: 10.5px;
    font-weight: 600;
    color: var(--sb-ink);
    letter-spacing: -0.03em;
  }
  .brand-word {
    display: flex; align-items: baseline;
    font-size: 14.5px; font-weight: 600; letter-spacing: -0.025em;
  }
  .brand-tld {
    font-family: var(--font-mono);
    font-size: 11px; font-weight: 500;
    color: var(--sb-ink-muted);
    margin-left: 6px;
  }
  .nav-divider { width: 1px; height: 15px; background: var(--sb-border); flex-shrink: 0; }
  .nav-hq-link {
    display: inline-flex; align-items: center; gap: 5px;
    font-size: 12px; font-weight: 500;
    color: var(--sb-ink-secondary);
    text-decoration: none;
    padding: 5px 9px;
    border-radius: 6px;
    border: 1px solid transparent;
    transition: background-color 0.15s ease, color 0.15s ease, border-color 0.15s ease;
    white-space: nowrap;
  }
  .nav-hq-link:hover {
    color: var(--sb-ink);
    background: var(--sb-surface-elevated);
    border-color: var(--sb-border);
  }
  .host-badge {
    font-family: var(--font-mono);
    font-size: 11px;
    font-weight: 500;
    color: var(--sb-ink-muted);
    background: var(--sb-surface-subtle);
    border: 1px solid var(--sb-border);
    padding: 3px 8px;
    border-radius: 6px;
    white-space: nowrap;
    overflow: hidden;
    text-overflow: ellipsis;
    max-width: 200px;
  }

  .nav-right { display: flex; align-items: center; gap: 8px; flex-shrink: 0; }
  .nav-ctl {
    display: inline-flex; align-items: center; gap: 7px;
    padding: 6px 10px;
    border-radius: 8px;
    background: var(--sb-surface-subtle);
    border: 1px solid var(--sb-border);
    color: var(--sb-ink-secondary);
    font-family: var(--font-sans);
    font-size: 12px;
    font-weight: 500;
    cursor: pointer;
    transition: background-color 0.15s ease, border-color 0.15s ease, color 0.15s ease;
  }
  .nav-ctl:hover {
    background: var(--sb-surface-elevated);
    border-color: var(--sb-border-strong);
    color: var(--sb-ink);
  }
  .pill {
    display: inline-flex; align-items: center; gap: 6px;
    padding: 6px 10px;
    border-radius: 8px;
    background: var(--sb-surface-subtle);
    border: 1px solid var(--sb-border);
    font-family: var(--font-mono);
    font-size: 11.5px;
    font-weight: 500;
    color: var(--sb-ink-secondary);
    white-space: nowrap;
  }
  .dot {
    width: 6px; height: 6px;
    border-radius: 9999px;
    background: var(--sb-emerald);
    flex-shrink: 0;
  }
  .dot.off { background: var(--sb-crimson); }

  /* Buttons */
  .btn {
    display: inline-flex; align-items: center; justify-content: center; gap: 6px;
    background: var(--sb-primary-bg);
    color: var(--sb-primary-fg);
    border: 1px solid transparent;
    border-radius: 8px;
    padding: 6px 12px;
    font-family: var(--font-sans);
    font-size: 12.5px;
    font-weight: 600;
    line-height: 1.25;
    cursor: pointer;
    white-space: nowrap;
    vertical-align: middle;
    transition: background-color 0.15s ease, border-color 0.15s ease, color 0.15s ease;
  }
  .btn:hover { background: var(--sb-primary-hover); }
  .btn.sec-btn {
    background: var(--sb-surface-subtle);
    color: var(--sb-ink);
    border-color: var(--sb-border);
    font-weight: 500;
  }
  .btn.sec-btn:hover {
    background: var(--sb-surface-elevated);
    border-color: var(--sb-border-strong);
  }
  .btn.warn {
    background: var(--sb-amber-soft);
    color: var(--sb-amber-ink);
    border-color: var(--sb-amber-border);
  }
  .btn.warn:hover { border-color: var(--sb-amber); }
  .btn.danger {
    background: var(--sb-crimson-soft);
    color: var(--sb-crimson-ink);
    border-color: var(--sb-crimson-border);
  }
  .btn.danger:hover { border-color: var(--sb-crimson); }

  /* Main Container & Toolbar */
  .container {
    max-width: 980px;
    margin: 0 auto;
    padding: 20px 24px calc(56px + env(safe-area-inset-bottom, 0px));
  }
  .toolbar {
    display: flex;
    align-items: center;
    justify-content: space-between;
    flex-wrap: wrap;
    gap: 10px;
    margin-bottom: 16px;
  }
  .tabs {
    display: inline-flex;
    align-items: center;
    gap: 3px;
    padding: 3px;
    border-radius: 9px;
    background: var(--sb-surface-subtle);
    border: 1px solid var(--sb-border);
  }
  .tab {
    background: transparent;
    border: 1px solid transparent;
    color: var(--sb-ink-secondary);
    font-family: var(--font-sans);
    font-size: 12.5px;
    font-weight: 500;
    padding: 5px 13px;
    border-radius: 6px;
    cursor: pointer;
    white-space: nowrap;
    transition: background-color 0.15s ease, color 0.15s ease, border-color 0.15s ease;
  }
  .tab:hover { color: var(--sb-ink); }
  .tab.active {
    background: var(--sb-surface);
    color: var(--sb-ink);
    border-color: var(--sb-border-strong);
    box-shadow: var(--sb-card-shadow);
  }

  .filters {
    display: flex;
    align-items: center;
    gap: 6px;
    overflow-x: auto;
    scrollbar-width: none;
    padding: 2px 0;
  }
  .filters::-webkit-scrollbar { display: none; }
  .chip,
  .filter-pill {
    background: var(--sb-surface);
    border: 1px solid var(--sb-border);
    color: var(--sb-ink-secondary);
    font-family: var(--font-sans);
    font-size: 11.5px;
    font-weight: 500;
    padding: 4px 10px;
    border-radius: 999px;
    cursor: pointer;
    white-space: nowrap;
    transition: background-color 0.15s ease, color 0.15s ease, border-color 0.15s ease;
  }
  .chip:hover,
  .filter-pill:hover {
    color: var(--sb-ink);
    border-color: var(--sb-border-strong);
  }
  .chip.active,
  .filter-pill.active {
    background: var(--sb-accent-soft);
    color: var(--sb-accent-ink);
    border-color: var(--sb-accent-border);
  }

  /* Section Headers & Conversation Cards */
  .sec {
    margin: 18px 0 9px;
    font-size: 12px;
    font-weight: 600;
    letter-spacing: -0.01em;
    color: var(--sb-ink-secondary);
    display: flex;
    justify-content: space-between;
    align-items: center;
  }
  .sec:first-child { margin-top: 4px; }
  .card {
    background: var(--sb-surface);
    border: 1px solid var(--sb-border);
    border-radius: 10px;
    padding: 13px 15px;
    margin-bottom: 8px;
    box-shadow: var(--sb-card-shadow);
    cursor: pointer;
    transition: border-color 0.15s ease, background-color 0.15s ease;
  }
  .card:hover,
  .card:active {
    border-color: var(--sb-border-strong);
    background: var(--sb-surface-elevated);
  }
  .meta {
    display: flex;
    align-items: center;
    gap: 7px;
    font-family: var(--font-mono);
    font-size: 11.5px;
    font-weight: 500;
    margin-bottom: 5px;
    color: var(--sb-ink-muted);
  }
  .title {
    font-size: 14.5px;
    font-weight: 600;
    letter-spacing: -0.015em;
    line-height: 1.38;
    color: var(--sb-ink);
    margin-bottom: 3px;
  }
  .act {
    font-size: 12.8px;
    line-height: 1.45;
    color: var(--sb-ink-secondary);
    white-space: nowrap;
    overflow: hidden;
    text-overflow: ellipsis;
  }
  .pulse {
    width: 7px;
    height: 7px;
    border-radius: 9999px;
    display: inline-block;
    flex-shrink: 0;
  }
  .p-running { background: var(--sb-accent); }
  .p-waitingForUser { background: var(--sb-amber); }
  .p-completed { background: var(--sb-emerald); }
  .p-backgroundTask { background: var(--sb-purple); }
  .p-idle { background: var(--sb-ink-muted); opacity: 0.55; }

  /* Conversation Detail & New Conversation Modals */
  #detail,
  #newModal {
    position: fixed;
    inset: 0;
    z-index: 60;
    display: none;
    flex-direction: column;
    background: var(--sb-bg);
    padding-top: env(safe-area-inset-top, 0px);
  }
  #detail.open,
  #newModal.open { display: flex; }

  .modal-shell {
    display: flex;
    flex-direction: column;
    width: 100%;
    height: 100%;
    background: var(--sb-bg);
  }
  .d-head {
    display: flex;
    align-items: center;
    gap: 10px;
    min-height: 52px;
    padding: 9px 16px;
    background: var(--sb-panel);
    border-bottom: 1px solid var(--sb-border);
  }
  .d-proj {
    font-family: var(--font-mono);
    font-size: 11px;
    font-weight: 500;
    color: var(--sb-ink-muted);
  }
  .d-title {
    font-size: 14.5px;
    font-weight: 600;
    letter-spacing: -0.015em;
    color: var(--sb-ink);
    white-space: nowrap;
    overflow: hidden;
    text-overflow: ellipsis;
  }
  .msgs {
    flex: 1;
    overflow-y: auto;
    padding: 16px;
    background: var(--sb-bg);
  }
  .msg {
    border-radius: 10px;
    padding: 11px 14px;
    margin-bottom: 10px;
    font-size: 13.5px;
    line-height: 1.52;
    white-space: pre-wrap;
    word-break: break-word;
  }
  .msg.user {
    background: var(--sb-accent-soft);
    border: 1px solid var(--sb-accent-border);
    color: var(--sb-ink);
    margin-left: 32px;
  }
  .msg.assistant {
    background: var(--sb-surface);
    border: 1px solid var(--sb-border);
    color: var(--sb-ink);
    box-shadow: var(--sb-card-shadow);
    margin-right: 16px;
  }
  .err-box {
    background: var(--sb-crimson-soft);
    border: 1px solid var(--sb-crimson-border);
    color: var(--sb-ink);
    border-radius: 10px;
    padding: 12px 14px;
    margin-bottom: 10px;
    font-size: 13px;
  }
  .composer {
    display: flex;
    align-items: flex-end;
    gap: 8px;
    padding: 10px 16px calc(env(safe-area-inset-bottom, 0px) + 12px);
    border-top: 1px solid var(--sb-border);
    background: var(--sb-panel);
  }
  .composer .btn { height: 40px; padding: 0 14px; }

  .form-body {
    padding: 18px 16px calc(env(safe-area-inset-bottom, 0px) + 20px);
    display: flex;
    flex-direction: column;
    gap: 12px;
    overflow-y: auto;
  }
  .field-label {
    font-size: 12px;
    font-weight: 500;
    color: var(--sb-ink-secondary);
    margin-bottom: -4px;
  }
  textarea,
  input,
  select {
    background: var(--sb-surface-subtle);
    color: var(--sb-ink);
    border: 1px solid var(--sb-border);
    border-radius: 8px;
    padding: 9px 12px;
    font-size: 13.5px;
    font-family: var(--font-sans);
    outline: none;
    transition: border-color 0.15s ease, background-color 0.15s ease;
  }
  textarea::placeholder,
  input::placeholder { color: var(--sb-ink-muted); }
  textarea:focus,
  input:focus,
  select:focus {
    border-color: var(--sb-accent-border);
    background: var(--sb-surface);
  }
  .composer textarea {
    flex: 1;
    resize: none;
    min-height: 40px;
    max-height: 128px;
    line-height: 1.4;
  }

  @media (min-width: 720px) {
    #detail,
    #newModal {
      background: var(--sb-backdrop);
      backdrop-filter: blur(2px);
      -webkit-backdrop-filter: blur(2px);
      align-items: center;
      justify-content: center;
      padding: 28px 20px;
    }
    #detail .modal-shell {
      max-width: 820px;
      height: min(86vh, 840px);
      border: 1px solid var(--sb-border-strong);
      border-radius: 12px;
      box-shadow: var(--sb-dialog-shadow);
      overflow: hidden;
    }
    #newModal .modal-shell {
      max-width: 520px;
      height: auto;
      max-height: 86vh;
      background: var(--sb-surface);
      border: 1px solid var(--sb-border-strong);
      border-radius: 12px;
      box-shadow: var(--sb-dialog-shadow);
      overflow: hidden;
    }
    .composer { padding-bottom: 12px; }
    .form-body { padding-bottom: 18px; }
  }

  @media (max-width: 860px) {
    .hide-md { display: none; }
  }
  @media (max-width: 640px) {
    .navbar { padding-left: 14px; padding-right: 14px; gap: 8px; }
    .container { padding: 16px 14px calc(52px + env(safe-area-inset-bottom, 0px)); }
    .brand-tld, .hide-sm { display: none; }
    .nav-right { gap: 6px; }
    .pill { padding: 5px 8px; font-size: 11px; }
    textarea, input, select { font-size: 16px; }
  }
</style>
</head>
<body>
<nav class="navbar">
  <div class="nav-left">
    <a href="https://hq.solotounicorn.com" class="brand-link" title="Back to HQ Boards">
      <div class="brand-badge">BRG</div>
      <div class="brand-word">
        <span>Cloud Bridge</span>
        <span class="brand-tld">bridge.hq.solotounicorn.com</span>
      </div>
    </a>
    <span class="nav-divider hide-sm" aria-hidden="true"></span>
    <a href="https://hq.solotounicorn.com" class="nav-hq-link hide-sm" title="Return to HQ Command Center">&larr; HQ</a>
    <span id="hostTitle" class="host-badge hide-md">Antigravity Cloud</span>
  </div>
  <div class="nav-right">
    <span class="pill" title="Bridge connection status">
      <span id="connDot" class="dot off"></span>
      <span id="connLbl">Connecting</span>
    </span>
    <button type="button" class="btn" onclick="openNewChat()">+ New</button>
    <button type="button" class="nav-ctl" id="themeToggleBtn" title="Toggle theme" aria-label="Toggle theme" onclick="toggleTheme()">
      <span id="themeIcon" style="display:inline-flex"></span>
      <span class="hide-sm" id="themeLabel">Light</span>
    </button>
  </div>
</nav>

<div class="container">
  <div class="toolbar">
    <div class="tabs" role="tablist">
      <button type="button" class="tab active" id="tab-active" onclick="setTab('active')">Active</button>
      <button type="button" class="tab" id="tab-projects" onclick="setTab('projects')">Projects</button>
    </div>
    <div class="filters" id="labelBar"></div>
  </div>
  <main id="content"></main>
</div>

<div id="detail" onclick="if(event.target===this)closeChat()">
  <div class="modal-shell">
    <div class="d-head">
      <button type="button" class="btn sec-btn" onclick="closeChat()">Back</button>
      <div style="flex:1;min-width:0">
        <div id="dProj" class="d-proj"></div>
        <div id="dTitle" class="d-title"></div>
      </div>
      <button type="button" id="stopBtn" class="btn danger" style="display:none" onclick="stopActiveChat()">Stop</button>
    </div>
    <div class="msgs" id="msgList"></div>
    <div class="composer">
      <textarea id="promptBox" rows="1" placeholder="Message Cloud Agent..."></textarea>
      <button type="button" class="btn" onclick="sendText(false)">Send</button>
      <button type="button" class="btn warn" title="Interrupt and deliver immediately" onclick="sendText(true)">Now</button>
    </div>
  </div>
</div>

<div id="newModal" onclick="if(event.target===this)closeNewChat()">
  <div class="modal-shell">
    <div class="d-head">
      <button type="button" class="btn sec-btn" onclick="closeNewChat()">Cancel</button>
      <div class="d-title">New Cloud Conversation</div>
    </div>
    <div class="form-body">
      <label class="field-label" for="newProjSelect">Project</label>
      <select id="newProjSelect"></select>
      <label class="field-label" for="newCmdSelect">Slash Command (Optional)</label>
      <select id="newCmdSelect">
        <option value="">None</option>
        <option value="/goal ">/goal (Autonomous until complete)</option>
        <option value="/plan ">/plan (Plan before executing)</option>
        <option value="/boost ">/boost (Deep multi-angle reasoning)</option>
      </select>
      <label class="field-label" for="newPromptBox">Prompt</label>
      <textarea id="newPromptBox" rows="5" placeholder="Describe the task..."></textarea>
      <button type="button" class="btn" style="padding:9px 14px" onclick="submitNewChat()">Start Agent</button>
    </div>
  </div>
</div>

<script>
const THEME_ICONS = {
  sun: '<svg width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="12" r="4"/><path d="M12 2v2"/><path d="M12 20v2"/><path d="m4.93 4.93 1.41 1.41"/><path d="m17.66 17.66 1.41 1.41"/><path d="M2 12h2"/><path d="M20 12h2"/><path d="m6.34 17.66-1.41 1.41"/><path d="m19.07 4.93-1.41 1.41"/></svg>',
  moon: '<svg width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M12 3a6 6 0 0 0 9 9 9 9 0 1 1-9-9Z"/></svg>'
};
const LABEL_HEX = {
  red: '#ef4444',
  orange: '#f59e0b',
  yellow: '#eab308',
  green: '#10b981',
  blue: '#3b82f6',
  purple: '#a855f7',
  pink: '#ec4899'
};

function syncThemeUI() {
  const cur = document.documentElement.dataset.theme === 'light' ? 'light' : 'dark';
  const iconEl = document.getElementById('themeIcon');
  const lblEl = document.getElementById('themeLabel');
  if (iconEl) iconEl.innerHTML = cur === 'light' ? THEME_ICONS.moon : THEME_ICONS.sun;
  if (lblEl) lblEl.textContent = cur === 'light' ? 'Dark' : 'Light';
  const meta = document.querySelector('meta[name="theme-color"]');
  if (meta) meta.setAttribute('content', cur === 'light' ? '#f7f7f5' : '#0d0e11');
}

function toggleTheme() {
  const next = document.documentElement.dataset.theme === 'light' ? 'dark' : 'light';
  document.documentElement.dataset.theme = next;
  try {
    localStorage.setItem('hq_theme', next);
    localStorage.setItem('sysarch_theme', next);
  } catch (e) {}
  syncThemeUI();
}
syncThemeUI();

window.addEventListener('storage', (e) => {
  if (e && (e.key === 'hq_theme' || e.key === 'sysarch_theme') && (e.newValue === 'light' || e.newValue === 'dark')) {
    document.documentElement.dataset.theme = e.newValue;
    syncThemeUI();
  }
});

const qs = new URLSearchParams(location.search);
if (qs.get('token')) {
  localStorage.setItem('agy_bridge_token', qs.get('token'));
  history.replaceState({}, '', location.pathname);
}
function getToken() {
  let t = localStorage.getItem('agy_bridge_token') || '';
  if (!t) {
    t = prompt('Enter Antigravity Bridge Bearer Token:') || '';
    if (t) localStorage.setItem('agy_bridge_token', t.trim());
  }
  return t.trim();
}
async function api(path, opts = {}) {
  const headers = Object.assign({'Authorization': 'Bearer ' + getToken()}, opts.headers || {});
  const res = await fetch(path, Object.assign({}, opts, {headers}));
  if (res.status === 401) {
    localStorage.removeItem('agy_bridge_token');
    setConn(false, 'Auth Required');
    throw new Error('Unauthorized');
  }
  return res;
}
let state = {chats:[], recentChats:[], labeledChats:[], projects:[], chatColors:{}};
let extraRecent = [];
let recentOffset = 20;
let hasMoreRecent = false;
let loadingMore = false;
let currentTab = 'active';
let labelFilter = 'all';
let openChatId = null;
let openChatProj = '';
let didInitialScroll = false;

function setConn(ok, txt) {
  document.getElementById('connDot').className = ok ? 'dot' : 'dot off';
  document.getElementById('connLbl').textContent = txt || (ok ? 'Live (24/7)' : 'Offline');
}
function setTab(t) {
  currentTab = t;
  document.getElementById('tab-active').className = 'tab' + (t === 'active' ? ' active' : '');
  document.getElementById('tab-projects').className = 'tab' + (t === 'projects' ? ' active' : '');
  render();
}
function setLabel(f) { labelFilter = f; render(); }
function esc(s) {
  return String(s || '').replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;');
}
function cardHTML(c) {
  const color = c.colorTag || (state.chatColors && state.chatColors[c.id]) || '';
  const swatch = LABEL_HEX[color] || esc(color);
  const colorDot = color ? `<span style="color:${swatch}">●</span> ` : '';
  const act = c.errorText ? ('Error: ' + c.errorText) : (c.currentAction || c.phase || 'Recent');
  return `<div class="card" onclick="openChat('${esc(c.id)}','${esc(c.projectId)}','${esc(c.projectName)}','${esc(c.title)}')">
    <div class="meta"><span class="pulse p-${esc(c.phase || 'idle')}"></span><span>${colorDot}${esc(c.projectName || 'Global')}</span><span>· ${c.stepCount || 0} steps</span></div>
    <div class="title">${esc(c.title || 'Conversation')}</div>
    <div class="act">${esc(act)}</div>
  </div>`;
}
function renderLabels() {
  const bar = document.getElementById('labelBar');
  if (currentTab !== 'active') { bar.style.display = 'none'; return; }
  bar.style.display = 'flex';
  const labeled = state.labeledChats || [];
  const colors = ['red','orange','yellow','green','blue','purple','pink'];
  let html = `<button type="button" class="chip filter-pill ${labelFilter==='all'?'active':''}" onclick="setLabel('all')">All</button>`;
  if (labeled.length) {
    html += `<button type="button" class="chip filter-pill ${labelFilter==='any'?'active':''}" onclick="setLabel('any')">Labeled (${labeled.length})</button>`;
  }
  for (const col of colors) {
    const cnt = labeled.filter(x => (x.colorTag || state.chatColors[x.id]) === col).length;
    if (cnt > 0) {
      html += `<button type="button" class="chip filter-pill ${labelFilter===col?'active':''}" onclick="setLabel('${col}')">${col.toUpperCase()} (${cnt})</button>`;
    }
  }
  bar.innerHTML = html;
}
function render() {
  renderLabels();
  const root = document.getElementById('content');
  if (currentTab === 'projects') {
    let html = '';
    for (const p of (state.projects || [])) {
      html += `<div class="sec"><span>${esc(p.name)} (${p.totalCount || (p.chats||[]).length})</span></div>`;
      for (const c of (p.chats || [])) html += cardHTML(c);
    }
    root.innerHTML = html || '<div class="sec">No configured projects</div>';
    return;
  }
  if (labelFilter !== 'all') {
    const list = (state.labeledChats || []).filter(c => {
      const col = c.colorTag || (state.chatColors && state.chatColors[c.id]) || '';
      return labelFilter === 'any' ? Boolean(col) : col === labelFilter;
    });
    root.innerHTML = `<div class="sec">Labeled (${list.length})</div>` + list.map(cardHTML).join('');
    return;
  }
  let html = '';
  if ((state.chats || []).length) {
    html += `<div class="sec">Active (${state.chats.length})</div>` + state.chats.map(cardHTML).join('');
  }
  const seen = new Set((state.chats || []).map(c => c.id));
  const mergedRecent = [...(state.recentChats || []), ...extraRecent].filter(c => {
    if (seen.has(c.id)) return false;
    seen.add(c.id);
    return true;
  });
  html += `<div class="sec">Recent (${state.recentChatsTotal || mergedRecent.length})</div>` + mergedRecent.map(cardHTML).join('');
  if (hasMoreRecent) {
    html += `<button type="button" class="btn sec-btn" style="width:100%;margin-top:8px;padding:9px 14px" onclick="loadMoreRecent()">Load more chats</button>`;
  }
  root.innerHTML = html;
}
async function loadMoreRecent() {
  if (loadingMore || !hasMoreRecent) return;
  loadingMore = true;
  try {
    const res = await api(`/api/recent-chats?offset=${Math.max(0, recentOffset - 4)}&limit=40`);
    const data = await res.json();
    if (data.ok) {
      extraRecent.push(...(data.chats || []));
      recentOffset = (data.offset || 0) + (data.chats || []).length;
      hasMoreRecent = Boolean(data.hasMore);
      render();
    }
  } finally { loadingMore = false; }
}
function applyStatus(data) {
  if (!data || !data.ok) return;
  state = data;
  if (data.hostName) document.getElementById('hostTitle').textContent = data.hostName;
  hasMoreRecent = (data.recentChatsTotal || 0) > ((data.recentChats || []).length + extraRecent.length);
  setConn(true);
  render();
}
async function refreshStatus() {
  try {
    const res = await api('/api/status');
    applyStatus(await res.json());
  } catch (e) { setConn(false); }
}
function connectSSE() {
  const tok = encodeURIComponent(getToken());
  const es = new EventSource(`/api/stream?token=${tok}`);
  es.addEventListener('status', ev => {
    try { applyStatus(JSON.parse(ev.data)); } catch (_) {}
  });
  es.onerror = () => { setConn(false, 'Reconnecting'); };
}
async function openChat(id, pid, pname, title) {
  openChatId = id; openChatProj = pid || ''; didInitialScroll = false;
  document.getElementById('dProj').textContent = pname || 'Global';
  document.getElementById('dTitle').textContent = title || id;
  document.getElementById('detail').classList.add('open');
  await pollChatMessages();
}
function closeChat() {
  openChatId = null;
  document.getElementById('detail').classList.remove('open');
}
async function pollChatMessages() {
  if (!openChatId) return;
  try {
    const res = await api(`/api/chat/${encodeURIComponent(openChatId)}/messages?limit=20`);
    if (res.status === 304) return;
    const data = await res.json();
    if (!data.ok) return;
    const chat = data.chat || {};
    document.getElementById('stopBtn').style.display = (chat.phase === 'running' || chat.phase === 'backgroundTask') ? 'inline-block' : 'none';
    const box = document.getElementById('msgList');
    let html = '';
    for (const m of (data.messages || [])) {
      html += `<div class="msg ${m.role === 'user' ? 'user' : 'assistant'}">${esc(m.text)}</div>`;
    }
    if (data.liveThinking || (data.liveTools && data.liveTools.length)) {
      const tools = (data.liveTools || []).join(', ');
      html += `<div class="msg assistant" style="opacity:.8"><em>${esc(tools || 'Working...')}\\n${esc(data.liveThinking || '')}</em></div>`;
    }
    if (data.agentError) {
      html += `<div class="err-box"><strong>${esc(data.agentError.title)}</strong><div style="margin:6px 0">${esc(data.agentError.message)}</div><button type="button" class="btn warn" onclick="retryActiveChat()">Retry</button></div>`;
    }
    box.innerHTML = html;
    if (!didInitialScroll) { box.scrollTop = box.scrollHeight; didInitialScroll = true; }
  } catch (_) {}
}
async function sendText(forceSend) {
  if (!openChatId) return;
  const box = document.getElementById('promptBox');
  const text = box.value.trim();
  if (!text) return;
  box.value = '';
  await api(`/api/chat/${encodeURIComponent(openChatId)}/send`, {
    method: 'POST',
    headers: {'Content-Type': 'application/json'},
    body: JSON.stringify({text, projectId: openChatProj, forceSend: Boolean(forceSend)})
  });
  await pollChatMessages();
}
async function stopActiveChat() {
  if (!openChatId) return;
  await api(`/api/chat/${encodeURIComponent(openChatId)}/stop`, {
    method: 'POST', headers: {'Content-Type': 'application/json'},
    body: JSON.stringify({projectId: openChatProj})
  });
  await pollChatMessages();
}
async function retryActiveChat() {
  if (!openChatId) return;
  await api(`/api/chat/${encodeURIComponent(openChatId)}/retry`, {
    method: 'POST', headers: {'Content-Type': 'application/json'},
    body: JSON.stringify({projectId: openChatProj})
  });
  await pollChatMessages();
}
function openNewChat() {
  const sel = document.getElementById('newProjSelect');
  sel.innerHTML = (state.projects || []).map(p => `<option value="${esc(p.projectId)}">${esc(p.name)}</option>`).join('') || '<option value="">Default Workspace</option>';
  document.getElementById('newModal').classList.add('open');
}
function closeNewChat() { document.getElementById('newModal').classList.remove('open'); }
async function submitNewChat() {
  const pid = document.getElementById('newProjSelect').value;
  const cmd = document.getElementById('newCmdSelect').value;
  const raw = document.getElementById('newPromptBox').value.trim();
  if (!raw && !cmd) return;
  const res = await api('/api/chat/new', {
    method: 'POST', headers: {'Content-Type': 'application/json'},
    body: JSON.stringify({projectId: pid, text: cmd + raw})
  });
  const data = await res.json();
  closeNewChat();
  document.getElementById('newPromptBox').value = '';
  if (data.ok && data.chatId) {
    openChat(data.chatId, pid, pid, raw.slice(0, 48));
  }
  refreshStatus();
}
document.addEventListener('keydown', (e) => {
  if (e.key === 'Escape') {
    if (document.getElementById('newModal').classList.contains('open')) closeNewChat();
    else if (openChatId) closeChat();
  }
});
window.addEventListener('scroll', () => {
  if ((window.innerHeight + window.scrollY) >= (document.body.offsetHeight - 240)) loadMoreRecent();
});
setInterval(() => { if (openChatId) pollChatMessages(); }, 2000);
refreshStatus();
connectSSE();

if (window.location.hostname.endsWith('.solotounicorn.com')) {
  const dockScript = document.createElement('script');
  dockScript.src = '/__hq_dock.js';
  dockScript.defer = true;
  document.body.appendChild(dockScript);
}
</script>
</body>
</html>
"""
