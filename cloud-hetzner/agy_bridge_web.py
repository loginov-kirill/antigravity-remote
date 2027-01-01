#!/usr/bin/env python3
"""
Embedded Mobile & Desktop Web Dashboard HTML shell for `agy_linux_bridge.py`.

Serves `GET /` and `GET /index.html` so any mobile or desktop browser can connect
with `?token=<BRIDGE_AUTH_TOKEN>` alongside the native iOS `AntigravityRemote` and
watchOS `AntigravityWatch` apps. Strictly 100% English UI per project rules.

Three optional environment variables connect the page to other dashboards you host
next to the bridge. Without them the page stands on its own:
- `BRIDGE_HQ_URL`: `http(s)` address of your main dashboard, adds the "HQ" links.
- `BRIDGE_WEB_LABEL`: the small host label at the bottom of the sidebar.
- `BRIDGE_DOCK_HOST_SUFFIX`: when the page is opened on a hostname with this suffix,
  it also loads `/__hq_dock.js` and `/__hq_theme.css`, which your reverse proxy has to serve.
"""

from __future__ import annotations

import html
import json
import os
import re
from typing import Mapping, Optional

DEFAULT_WEB_LABEL = "self-hosted"

_DASHBOARD_TEMPLATE = """<!DOCTYPE html>
<html lang="en" data-theme="light" data-surface="app">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<meta name="apple-mobile-web-app-capable" content="yes">
<meta name="apple-mobile-web-app-status-bar-style" content="default">
<meta name="apple-mobile-web-app-title" content="Cloud Bridge">
<meta name="color-scheme" content="light dark">
<meta name="theme-color" content="#ffffff">
<script>
  try {
    var savedTheme = localStorage.getItem('studio_theme_v6') || localStorage.getItem('hq_theme') || localStorage.getItem('sysarch_theme');
    var activeTheme = savedTheme === 'dark' ? 'dark' : 'light';
    document.documentElement.dataset.theme = activeTheme;
    var metaTheme = document.querySelector('meta[name="theme-color"]');
    if (metaTheme) metaTheme.setAttribute('content', activeTheme === 'dark' ? '#0d1117' : '#ffffff');
  } catch (e) {}
</script>
<link rel="icon" type="image/svg+xml" href="data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 128 128'%3E%3Crect width='128' height='128' rx='28' fill='%23111315'/%3E%3Cpath fill='%23FAF9F6' d='M55.5 21 H72.5 L86.72 56.76 L64 42.4 L41.5 104 H22.5 L55.5 21 Z M80.59 88.1 L95.96 80 L105.5 104 H86.5 L80.59 88.1 Z'/%3E%3Cpath fill='%2310B981' d='M60.8 53.2 C61.9 50.3 65.5 49.2 68.1 50.9 L94.8 68.1 C97.4 69.8 97.3 73.6 94.6 75.1 L55.6 96.2 C52.4 97.9 48.8 94.8 50.1 91.4 L60.8 53.2 Z'/%3E%3C/svg%3E">
<link rel="preconnect" href="https://fonts.googleapis.com">
<link rel="preconnect" href="https://fonts.gstatic.com" crossorigin>
<link href="https://fonts.googleapis.com/css2?family=Inter:wght@400;500;600;700&family=JetBrains+Mono:wght@400;500;600&display=swap" rel="stylesheet">
<title>Cloud Bridge &middot; Studio Workspace</title>
<style>
  :root,
  [data-theme="light"] {
    color-scheme: light;
    --font-sans: -apple-system, BlinkMacSystemFont, 'Segoe UI', 'Noto Sans', Helvetica, Arial, sans-serif, 'Apple Color Emoji', 'Segoe UI Emoji';
    --font-mono: ui-monospace, SFMono-Regular, 'SF Mono', Menlo, Consolas, 'Liberation Mono', monospace;

    --sb-bg: #ffffff;
    --sb-panel: #f6f8fa;
    --sb-topbar: #f6f8fa;
    --sb-surface: #ffffff;
    --sb-surface-elevated: #f6f8fa;
    --sb-surface-subtle: #f6f8fa;
    --sb-border: #d1d9e0;
    --sb-border-strong: #d1d9e0;
    --sb-ink: #1f2328;
    --sb-ink-secondary: #59636e;
    --sb-ink-muted: #59636e;

    --sb-primary-bg: #1f883d;
    --sb-primary-fg: #ffffff;
    --sb-primary-hover: #1c8139;

    --sb-accent: #0969da;
    --sb-emerald: #1a7f37;
    --sb-emerald-ink: #1a7f37;
    --sb-amber: #9a6700;
    --sb-amber-ink: #9a6700;
    --sb-amber-soft: #fff8c5;
    --sb-amber-border: #d4a72c66;
    --sb-crimson: #d1242f;
    --sb-crimson-ink: #d1242f;
    --sb-crimson-soft: #ffebe9;
    --sb-crimson-border: #ff818266;
    --sb-purple: #8250df;

    --sb-card-shadow: none;
    --sb-dialog-shadow: 0 0 0 1px #d1d9e000, 0 40px 80px 0 #25292e3d;
    --sb-backdrop: #c8d1da66;
    --sb-scrollbar: #d1d9e0;
    --sb-scrollbar-hover: #818b98;
  }

  [data-theme="dark"] {
    color-scheme: dark;
    --font-sans: -apple-system, BlinkMacSystemFont, 'Segoe UI', 'Noto Sans', Helvetica, Arial, sans-serif, 'Apple Color Emoji', 'Segoe UI Emoji';
    --font-mono: ui-monospace, SFMono-Regular, 'SF Mono', Menlo, Consolas, 'Liberation Mono', monospace;

    --sb-bg: #0d1117;
    --sb-panel: #010409;
    --sb-topbar: #010409;
    --sb-surface: #0d1117;
    --sb-surface-elevated: #212830;
    --sb-surface-subtle: #151b23;
    --sb-border: #3d444d;
    --sb-border-strong: #3d444d;
    --sb-ink: #f0f6fc;
    --sb-ink-secondary: #9198a1;
    --sb-ink-muted: #9198a1;

    --sb-primary-bg: #238636;
    --sb-primary-fg: #ffffff;
    --sb-primary-hover: #29903b;

    --sb-accent: #4493f8;
    --sb-emerald: #3fb950;
    --sb-emerald-ink: #3fb950;
    --sb-amber: #d29922;
    --sb-amber-ink: #d29922;
    --sb-amber-soft: #bb800926;
    --sb-amber-border: #bb800966;
    --sb-crimson: #f85149;
    --sb-crimson-ink: #f85149;
    --sb-crimson-soft: #f851491a;
    --sb-crimson-border: #f8514966;
    --sb-purple: #ab7df8;

    --sb-card-shadow: none;
    --sb-dialog-shadow: 0 0 0 1px #3d444d, 0 24px 48px 0 #010409;
    --sb-backdrop: #21283066;
    --sb-scrollbar: #3d444d;
    --sb-scrollbar-hover: #656c76;
  }

  * { box-sizing: border-box; margin: 0; padding: 0; -webkit-tap-highlight-color: transparent; }
  html, body {
    min-height: 100%;
    background-color: var(--sb-bg);
    color: var(--sb-ink);
    font-family: var(--font-sans);
    font-size: 13.5px;
    line-height: 1.48;
    font-feature-settings: 'cv02', 'cv03', 'cv04', 'cv11';
    font-variant-numeric: tabular-nums;
    -webkit-font-smoothing: antialiased;
    -moz-osx-font-smoothing: grayscale;
  }
  .cos-workspace-root {
    background: var(--sb-bg);
    color: var(--sb-ink);
    min-height: 100dvh;
    max-width: 100vw;
    overflow-x: clip;
  }
  ::-webkit-scrollbar { width: 6px; height: 6px; }
  ::-webkit-scrollbar-track { background: transparent; }
  ::-webkit-scrollbar-thumb { background: var(--sb-scrollbar); border-radius: 9999px; }
  ::-webkit-scrollbar-thumb:hover { background: var(--sb-scrollbar-hover); }

  /* Studio 2-Column App Shell */
  .app-shell {
    display: grid;
    grid-template-columns: 224px minmax(0, 1fr);
    min-height: 100dvh;
  }
  .app-shell.sidebar-collapsed {
    grid-template-columns: 60px minmax(0, 1fr);
  }
  .sidebar {
    position: sticky;
    top: 0;
    align-self: start;
    height: 100dvh;
    max-height: 100dvh;
    background: var(--sb-panel);
    border-right: 1px solid var(--sb-border);
    display: flex;
    flex-direction: column;
    z-index: 50;
  }
  .sidebar-brand-row {
    height: 52px;
    padding: 0 14px;
    display: flex;
    align-items: center;
    justify-content: space-between;
    border-bottom: 1px solid var(--sb-border);
    flex-shrink: 0;
  }
  .topbar-brand {
    display: inline-flex;
    align-items: center;
    gap: 8px;
    min-width: 0;
    text-decoration: none;
    color: var(--sb-ink);
  }
  .brand-monogram-svg {
    width: 22px;
    height: 22px;
    flex-shrink: 0;
    border-radius: 5px;
    display: block;
  }
  .brand-title {
    font-weight: 600;
    font-size: 14px;
    letter-spacing: -0.015em;
    white-space: nowrap;
    color: var(--sb-ink);
  }
  .brand-code {
    font-family: var(--font-mono);
    font-size: 10px;
    font-weight: 600;
    padding: 1px 5px;
    border-radius: 4px;
    background: var(--sb-surface-subtle);
    border: 1px solid var(--sb-border);
    color: var(--sb-ink-muted);
  }
  .sidebar-collapse-btn {
    background: transparent;
    border: 1px solid transparent;
    color: var(--sb-ink-muted);
    border-radius: 6px;
    width: 26px;
    height: 26px;
    padding: 0;
    cursor: pointer;
    display: inline-flex;
    align-items: center;
    justify-content: center;
    flex-shrink: 0;
  }
  .sidebar-collapse-btn:hover {
    background: var(--sb-surface-subtle);
    color: var(--sb-ink);
  }

  .sidebar-search-wrap {
    padding: 10px 10px 2px;
    flex-shrink: 0;
  }
  .sidebar-search-box {
    width: 100%;
    height: 32px;
    padding: 0 9px;
    border-radius: 7px;
    border: 1px solid var(--sb-border);
    background: var(--sb-surface);
    color: var(--sb-ink);
    font-size: 12.5px;
    font-family: inherit;
    display: flex;
    align-items: center;
    gap: 6px;
  }
  .sidebar-search-box:focus-within {
    border-color: var(--sb-ink);
  }
  .sidebar-search-input {
    flex: 1;
    min-width: 0;
    border: 0 !important;
    background: transparent !important;
    color: var(--sb-ink);
    font-size: 12.5px !important;
    padding: 0 !important;
    height: 28px;
    outline: none;
  }

  .sidebar-nav {
    padding: 8px 10px 10px;
    display: flex;
    flex-direction: column;
    gap: 11px;
    flex: 1;
    min-height: 0;
    overflow-y: auto;
    overflow-x: hidden;
    scrollbar-width: thin;
  }
  .nav-group {
    display: flex;
    flex-direction: column;
    gap: 1.5px;
  }
  .nav-group-primary {
    padding-bottom: 9px;
    border-bottom: 1px solid var(--sb-border);
  }
  .nav-group-label {
    font-size: 10.5px;
    font-weight: 560;
    letter-spacing: 0.04em;
    text-transform: uppercase;
    color: var(--sb-ink-muted);
    padding: 1px 8px 4px;
    user-select: none;
  }
  .nav-tab {
    width: 100%;
    min-height: 32px;
    padding: 5px 9px;
    border-radius: 7px;
    border: 1px solid transparent;
    background: transparent;
    color: var(--sb-ink-secondary);
    font-family: inherit;
    font-size: 13px;
    font-weight: 480;
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 8px;
    cursor: pointer;
    text-align: left;
    text-decoration: none;
    transition: background 0.12s ease, color 0.12s ease;
  }
  .nav-tab:hover {
    background: var(--sb-surface-subtle);
    color: var(--sb-ink);
  }
  .nav-tab.active {
    background: var(--sb-surface);
    border-color: var(--sb-border);
    color: var(--sb-ink);
    font-weight: 580;
    box-shadow: var(--sb-card-shadow);
  }
  [data-theme="dark"] .nav-tab.active {
    background: var(--sb-surface-elevated);
  }
  .nav-tab-left {
    display: inline-flex;
    align-items: center;
    gap: 8px;
    min-width: 0;
    overflow: hidden;
  }
  .nav-icon-svg {
    width: 15px;
    height: 15px;
    flex-shrink: 0;
    color: var(--sb-ink-muted);
    transition: color 0.12s ease;
  }
  .nav-tab:hover .nav-icon-svg,
  .nav-tab.active .nav-icon-svg {
    color: var(--sb-ink);
  }
  .nav-label {
    white-space: nowrap;
    overflow: hidden;
    text-overflow: ellipsis;
  }
  .tab-count {
    font-family: var(--font-mono);
    font-size: 11px;
    font-weight: 520;
    color: var(--sb-ink-muted);
    padding: 0 5.5px;
    min-width: 19px;
    height: 18px;
    display: inline-flex;
    align-items: center;
    justify-content: center;
    border-radius: 999px;
    background: var(--sb-surface-subtle);
    flex-shrink: 0;
  }
  .nav-tab.active .tab-count { color: var(--sb-ink); }

  /* Collapsed Sidebar */
  .app-shell.sidebar-collapsed .brand-title,
  .app-shell.sidebar-collapsed .brand-code,
  .app-shell.sidebar-collapsed .sidebar-search-wrap,
  .app-shell.sidebar-collapsed .nav-group-label,
  .app-shell.sidebar-collapsed .nav-label,
  .app-shell.sidebar-collapsed .tab-count,
  .app-shell.sidebar-collapsed .sidebar-status-label,
  .app-shell.sidebar-collapsed .sidebar-host-wrap {
    display: none;
  }
  .app-shell.sidebar-collapsed .sidebar-brand-row { padding: 0 6px; justify-content: center; }
  .app-shell.sidebar-collapsed .topbar-brand { display: none; }
  .app-shell.sidebar-collapsed .nav-tab { justify-content: center; padding: 6px 4px; }
  .app-shell.sidebar-collapsed .nav-icon-svg { width: 16.5px; height: 16.5px; }
  .app-shell.sidebar-collapsed .nav-group + .nav-group { padding-top: 8px; border-top: 1px solid var(--sb-border); }
  .app-shell.sidebar-collapsed .nav-group-primary { padding-bottom: 0; border-bottom: none; }

  .sidebar-bottom-dock {
    flex-shrink: 0;
    border-top: 1px solid var(--sb-border);
    background: var(--sb-panel);
    display: flex;
    flex-direction: column;
  }
  .sidebar-status-dock {
    padding: 6px 8px;
    display: flex;
    flex-direction: column;
    gap: 2px;
  }
  .sidebar-status-row {
    width: 100%;
    height: 26px;
    padding: 0 6px;
    border-radius: 6px;
    border: 0;
    background: transparent;
    color: var(--sb-ink-secondary);
    font-family: inherit;
    font-size: 11px;
    font-weight: 500;
    display: flex;
    align-items: center;
    gap: 6px;
    cursor: pointer;
    text-align: left;
    text-decoration: none;
  }
  .sidebar-status-row:hover {
    background: var(--sb-surface-subtle);
    color: var(--sb-ink);
  }
  .sidebar-status-label {
    white-space: nowrap;
    overflow: hidden;
    text-overflow: ellipsis;
  }
  .app-shell.sidebar-collapsed .sidebar-status-row { justify-content: center; padding: 0; }
  .sidebar-host-wrap {
    padding: 8px 12px;
    border-top: 1px solid var(--sb-border);
    display: flex;
    flex-direction: column;
    gap: 1px;
  }
  .host-badge {
    font-size: 12px;
    font-weight: 560;
    color: var(--sb-ink);
    white-space: nowrap;
    overflow: hidden;
    text-overflow: ellipsis;
  }
  .brand-tld {
    font-family: var(--font-mono);
    font-size: 10.5px;
    color: var(--sb-ink-muted);
    white-space: nowrap;
    overflow: hidden;
    text-overflow: ellipsis;
  }

  /* Slim 52px Sticky Topbar */
  .app-main-col {
    min-width: 0;
    display: flex;
    flex-direction: column;
    min-height: 100dvh;
  }
  .navbar {
    position: sticky;
    top: 0;
    z-index: 40;
    min-height: calc(52px + env(safe-area-inset-top, 0px));
    padding: env(safe-area-inset-top, 0px) 18px 0;
    background: var(--sb-topbar);
    backdrop-filter: blur(12px);
    -webkit-backdrop-filter: blur(12px);
    border-bottom: 1px solid var(--sb-border);
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 10px;
  }
  .nav-left { display: flex; align-items: center; gap: 8px; min-width: 0; flex: 1; }
  .mobile-menu-btn {
    display: none;
    width: 30px;
    height: 30px;
    border-radius: 7px;
    border: 1px solid var(--sb-border);
    background: var(--sb-surface);
    color: var(--sb-ink);
    align-items: center;
    justify-content: center;
    cursor: pointer;
    flex-shrink: 0;
  }
  .breadcrumb-group {
    font-size: 11px;
    font-weight: 560;
    letter-spacing: 0.04em;
    text-transform: uppercase;
    color: var(--sb-ink-muted);
    white-space: nowrap;
  }
  .breadcrumb-sep { color: var(--sb-ink-muted); opacity: 0.5; }
  .breadcrumb-current {
    font-size: 13.5px;
    font-weight: 600;
    color: var(--sb-ink);
    white-space: nowrap;
    overflow: hidden;
    text-overflow: ellipsis;
  }
  .nav-hq-link {
    display: inline-flex;
    align-items: center;
    gap: 4px;
    font-size: 12px;
    font-weight: 500;
    color: var(--sb-ink-secondary);
    text-decoration: none;
    height: 30px;
    padding: 0 9px;
    border-radius: 7px;
    border: 1px solid var(--sb-border);
    background: var(--sb-surface);
    transition: background-color 0.12s ease, color 0.12s ease, border-color 0.12s ease;
    white-space: nowrap;
  }
  .nav-hq-link:hover {
    color: var(--sb-ink);
    background: var(--sb-surface-subtle);
    border-color: var(--sb-border-strong);
  }

  .nav-right { display: flex; align-items: center; gap: 7px; flex-shrink: 0; }
  .nav-ctl {
    height: 30px;
    display: inline-flex;
    align-items: center;
    gap: 6px;
    padding: 0 10px;
    border-radius: 7px;
    background: var(--sb-surface);
    border: 1px solid var(--sb-border);
    color: var(--sb-ink-secondary);
    font-family: var(--font-sans);
    font-size: 12px;
    font-weight: 500;
    cursor: pointer;
    transition: background-color 0.12s ease, border-color 0.12s ease, color 0.12s ease;
  }
  .nav-ctl:hover {
    background: var(--sb-surface-subtle);
    border-color: var(--sb-border-strong);
    color: var(--sb-ink);
  }
  .pill {
    height: 30px;
    display: inline-flex;
    align-items: center;
    gap: 6px;
    padding: 0 10px;
    border-radius: 7px;
    background: var(--sb-surface);
    border: 1px solid var(--sb-border);
    font-family: var(--font-mono);
    font-size: 11.5px;
    font-weight: 500;
    color: var(--sb-ink-secondary);
    white-space: nowrap;
  }
  .dot {
    width: 6px;
    height: 6px;
    border-radius: 9999px;
    background: var(--sb-emerald);
    flex-shrink: 0;
  }
  .dot.off { background: var(--sb-crimson); }

  /* Buttons */
  .btn {
    height: 30px;
    display: inline-flex;
    align-items: center;
    justify-content: center;
    gap: 6px;
    background: var(--sb-primary-bg);
    color: var(--sb-primary-fg);
    border: 1px solid var(--sb-primary-bg);
    border-radius: 7px;
    padding: 0 11px;
    font-family: var(--font-sans);
    font-size: 12px;
    font-weight: 560;
    line-height: 1.25;
    cursor: pointer;
    white-space: nowrap;
    vertical-align: middle;
    transition: background-color 0.12s ease, border-color 0.12s ease, color 0.12s ease;
  }
  .btn:hover { background: var(--sb-primary-hover); border-color: var(--sb-primary-hover); }
  .btn.sec-btn {
    background: var(--sb-surface);
    color: var(--sb-ink);
    border-color: var(--sb-border);
    font-weight: 500;
  }
  .btn.sec-btn:hover {
    background: var(--sb-surface-subtle);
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

  /* Main Container & Filter Dock */
  .container {
    width: 100%;
    max-width: 1120px;
    margin: 0 auto;
    padding: 20px 22px calc(56px + env(safe-area-inset-bottom, 0px));
  }
  .toolbar {
    display: flex;
    align-items: center;
    justify-content: space-between;
    flex-wrap: wrap;
    gap: 10px;
    margin-bottom: 14px;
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
    transition: background-color 0.12s ease, color 0.12s ease, border-color 0.12s ease;
  }
  .chip:hover,
  .filter-pill:hover {
    color: var(--sb-ink);
    border-color: var(--sb-border-strong);
    background: var(--sb-surface-subtle);
  }
  .chip.active,
  .filter-pill.active {
    background: var(--sb-primary-bg);
    color: var(--sb-primary-fg);
    border-color: var(--sb-primary-bg);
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
  .sec:first-child { margin-top: 2px; }
  .card {
    background: var(--sb-surface);
    border: 1px solid var(--sb-border);
    border-radius: 10px;
    padding: 13px 15px;
    margin-bottom: 8px;
    box-shadow: var(--sb-card-shadow);
    cursor: pointer;
    transition: border-color 0.12s ease, background-color 0.12s ease;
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
    margin-bottom: 4px;
    color: var(--sb-ink-muted);
  }
  .title {
    font-size: 14px;
    font-weight: 600;
    letter-spacing: -0.015em;
    line-height: 1.38;
    color: var(--sb-ink);
    margin-bottom: 3px;
  }
  .act {
    font-size: 12.5px;
    line-height: 1.45;
    color: var(--sb-ink-secondary);
    white-space: nowrap;
    overflow: hidden;
    text-overflow: ellipsis;
  }
  .pulse {
    width: 6px;
    height: 6px;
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
    z-index: 95;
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
    font-size: 14px;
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
    background: var(--sb-surface-subtle);
    border: 1px solid var(--sb-border-strong);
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
  .composer .btn { height: 38px; padding: 0 14px; }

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
    border-radius: 7px;
    padding: 8px 11px;
    font-size: 13.5px;
    font-family: var(--font-sans);
    outline: none;
    transition: border-color 0.12s ease, background-color 0.12s ease;
  }
  textarea::placeholder,
  input::placeholder { color: var(--sb-ink-muted); }
  textarea:focus,
  input:focus,
  select:focus {
    border-color: var(--sb-ink);
    background: var(--sb-surface);
  }
  .composer textarea {
    flex: 1;
    resize: none;
    min-height: 38px;
    max-height: 128px;
    line-height: 1.4;
  }

  .mobile-sidebar-backdrop,
  .mobile-bottom-nav { display: none; }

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

  @media (max-width: 1024px) {
    .app-shell,
    .app-shell.sidebar-collapsed {
      grid-template-columns: minmax(0, 1fr);
    }
    .sidebar {
      position: fixed;
      top: 0;
      left: 0;
      bottom: 0;
      width: min(280px, 84vw);
      height: 100dvh;
      padding-top: env(safe-area-inset-top, 0px);
      transform: translateX(-104%);
      transition: transform 0.2s cubic-bezier(0.22, 1, 0.36, 1);
      z-index: 90;
      box-shadow: var(--sb-dialog-shadow);
    }
    .sidebar.mobile-open { transform: translateX(0); }
    .mobile-sidebar-backdrop.visible {
      display: block;
      position: fixed;
      inset: 0;
      background: rgba(0, 0, 0, 0.42);
      z-index: 85;
    }
    .mobile-menu-btn { display: inline-flex; }
    .sidebar-collapse-btn,
    .breadcrumb-group,
    .breadcrumb-sep { display: none; }
    .container {
      padding: 16px 14px calc(76px + env(safe-area-inset-bottom, 0px));
    }
    .mobile-bottom-nav {
      display: grid;
      grid-template-columns: repeat(@@NAV_COLUMNS@@, minmax(0, 1fr));
      position: fixed;
      left: 0;
      right: 0;
      bottom: 0;
      z-index: 80;
      background: var(--sb-topbar);
      backdrop-filter: blur(14px);
      -webkit-backdrop-filter: blur(14px);
      border-top: 1px solid var(--sb-border);
      padding: 4px 6px calc(4px + env(safe-area-inset-bottom, 0px));
    }
    .mobile-nav-item {
      height: 48px;
      border: 0;
      border-radius: 6px;
      background: transparent;
      color: var(--sb-ink-muted);
      font-family: inherit;
      font-size: 11px;
      font-weight: 500;
      display: flex;
      flex-direction: column;
      gap: 3px;
      align-items: center;
      justify-content: center;
      text-decoration: none;
      cursor: pointer;
    }
    .mobile-nav-item svg { width: 18px; height: 18px; flex: none; }
    body:has([data-nav-more]) .mobile-menu-btn { display: none; }
    .mobile-nav-item.active {
      color: var(--sb-ink);
      font-weight: 600;
      background: var(--sb-surface-subtle);
    }
  }
  @media (max-width: 640px) {
    .navbar { padding-left: 14px; padding-right: 14px; gap: 6px; }
    .hide-sm { display: none; }
    .nav-right { gap: 6px; }
    .pill { padding: 0 8px; font-size: 11px; }
    textarea, input, select { font-size: 16px; }
  }
</style>
@@DOCK@@<script>
// The shared theme loads with the page, otherwise the old look flashes until the dock script adds it.
if (window.location.hostname.endsWith(@@DOCK_HOST_SUFFIX@@)) document.write('<link rel="stylesheet" href="/__hq_theme.css">');
</script>
@@/DOCK@@</head>
<body>
<div class="cos-workspace-root">
  <div class="mobile-sidebar-backdrop" id="mobileBackdrop"></div>
  <div class="app-shell" id="appShell">
    <aside class="sidebar" id="appSidebar">
      <div class="sidebar-brand-row">
        <a href="@@HOME_URL@@" class="topbar-brand" title="Cloud Bridge@@HQ@@ · Return to HQ@@/HQ@@">
          <svg class="brand-monogram-svg" viewBox="0 0 128 128" fill="none" aria-hidden="true">
            <rect width="128" height="128" rx="28" fill="#111315"></rect>
            <rect x="0.75" y="0.75" width="126.5" height="126.5" rx="27.25" stroke="#FFFFFF" stroke-opacity="0.14" stroke-width="1.5"></rect>
            <path fill="#FAF9F6" d="M55.5 21 H72.5 L86.72 56.76 L64 42.4 L41.5 104 H22.5 L55.5 21 Z M80.59 88.1 L95.96 80 L105.5 104 H86.5 L80.59 88.1 Z"></path>
            <path fill="#10B981" d="M60.8 53.2 C61.9 50.3 65.5 49.2 68.1 50.9 L94.8 68.1 C97.4 69.8 97.3 73.6 94.6 75.1 L55.6 96.2 C52.4 97.9 48.8 94.8 50.1 91.4 L60.8 53.2 Z"></path>
          </svg>
          <span class="brand-title">Cloud Bridge</span>
          <span class="brand-code">BRG</span>
        </a>
        <button type="button" class="sidebar-collapse-btn" id="btnCollapseSidebar" title="Toggle Sidebar (Cmd+B)" aria-label="Toggle Sidebar">
          <svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"><rect width="18" height="18" x="3" y="3" rx="2"/><path d="M9 3v18"/><path d="m16 15-3-3 3-3"/></svg>
        </button>
      </div>

      <div class="sidebar-search-wrap">
        <div class="sidebar-search-box">
          <svg width="13.5" height="13.5" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" style="opacity:0.72;flex-shrink:0"><circle cx="11" cy="11" r="8"/><path d="m21 21-4.3-4.3"/></svg>
          <input type="text" id="searchBox" class="sidebar-search-input" placeholder="Filter chats..." autocomplete="off" oninput="render()">
        </div>
      </div>

      <nav class="sidebar-nav" aria-label="Bridge sections">
        <div class="nav-group nav-group-primary">
          <button type="button" class="nav-tab active" id="tab-active" onclick="setTab('active')">
            <span class="nav-tab-left">
              <svg class="nav-icon-svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"><polyline points="22 12 18 12 15 21 9 3 6 12 2 12"/></svg>
              <span class="nav-label">Active &amp; Recent</span>
            </span>
            <span class="tab-count" id="activeNavCnt">0</span>
          </button>
          <button type="button" class="nav-tab" id="tab-projects" onclick="setTab('projects')">
            <span class="nav-tab-left">
              <svg class="nav-icon-svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"><path d="M22 19a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h5l2 3h9a2 2 0 0 1 2 2z"/></svg>
              <span class="nav-label">Projects</span>
            </span>
            <span class="tab-count" id="projNavCnt">0</span>
          </button>
        </div>

        <div class="nav-group">
          <div class="nav-group-label">Actions</div>
          <button type="button" class="nav-tab" onclick="openNewChat()">
            <span class="nav-tab-left">
              <svg class="nav-icon-svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"><rect width="18" height="18" x="3" y="3" rx="2"/><line x1="12" y1="8" x2="12" y2="16"/><line x1="8" y1="12" x2="16" y2="12"/></svg>
              <span class="nav-label">New Conversation</span>
            </span>
          </button>
@@HQ@@          <a class="nav-tab" href="@@HOME_URL@@">
            <span class="nav-tab-left">
              <svg class="nav-icon-svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"><rect width="7" height="9" x="3" y="3" rx="1"/><rect width="7" height="5" x="14" y="3" rx="1"/><rect width="7" height="9" x="14" y="12" rx="1"/><rect width="7" height="5" x="3" y="16" rx="1"/></svg>
              <span class="nav-label">All HQ Boards</span>
            </span>
          </a>
@@/HQ@@        </div>

        <div class="nav-group" id="sidebarProjGroup" style="display:none">
          <div class="nav-group-label">Workspaces</div>
          <div id="sidebarProjList"></div>
        </div>
      </nav>

      <div class="sidebar-bottom-dock">
        <div class="sidebar-status-dock">
          <button type="button" class="sidebar-status-row" onclick="refreshStatus()" title="Click to refresh status">
            <span class="dot off" id="sidebarConnDot"></span>
            <span class="sidebar-status-label" id="sidebarConnLbl">Connecting</span>
          </button>
        </div>
        <div class="sidebar-host-wrap">
          <span id="hostTitle" class="host-badge">Antigravity Cloud</span>
          <span class="brand-tld">@@WEB_LABEL@@</span>
        </div>
      </div>
    </aside>

    <div class="app-main-col">
      <nav class="navbar">
        <div class="nav-left">
          <button type="button" class="mobile-menu-btn" id="mobileMenuBtn" aria-label="Open menu">
            <svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><line x1="3" y1="6" x2="21" y2="6"/><line x1="3" y1="12" x2="21" y2="12"/><line x1="3" y1="18" x2="21" y2="18"/></svg>
          </button>
          <span class="breadcrumb-group">Cloud Bridge</span>
          <span class="breadcrumb-sep">/</span>
          <span class="breadcrumb-current" id="breadcrumbCurrent">Active &amp; Recent</span>
@@HQ@@          <a href="@@HOME_URL@@" class="nav-hq-link hide-sm" title="Return to HQ Command Center">&larr; HQ</a>
@@/HQ@@        </div>
        <div class="nav-right">
          <span class="pill" title="Bridge connection status">
            <span id="connDot" class="dot off"></span>
            <span id="connLbl">Connecting</span>
          </span>
          <button type="button" class="nav-ctl" id="themeToggleBtn" title="Toggle theme" aria-label="Toggle theme" onclick="toggleTheme()">
            <span id="themeIcon" style="display:inline-flex"></span>
            <span class="hide-sm" id="themeLabel">Dark</span>
          </button>
          <button type="button" class="btn" onclick="openNewChat()">+ New</button>
        </div>
      </nav>

      <div class="container">
        <div class="toolbar">
          <div class="filters" id="labelBar"></div>
        </div>
        <main id="content"></main>
      </div>
    </div>
  </div>

  <nav class="mobile-bottom-nav" aria-label="Quick tabs">
    <button type="button" class="mobile-nav-item active" id="mob-tab-active" onclick="setTab('active')"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><polyline points="22 12 18 12 15 21 9 3 6 12 2 12"/></svg><span>Active</span></button>
    <button type="button" class="mobile-nav-item" id="mob-tab-projects" onclick="setTab('projects')"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M22 19a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h5l2 3h9a2 2 0 0 1 2 2z"/></svg><span>Projects</span></button>
    <button type="button" class="mobile-nav-item" id="mobileMoreBtn" data-nav-more><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><circle cx="5" cy="12" r="1"/><circle cx="12" cy="12" r="1"/><circle cx="19" cy="12" r="1"/></svg><span>More</span></button>
@@HQ@@    <a class="mobile-nav-item" href="@@HOME_URL@@">HQ</a>
@@/HQ@@  </nav>
</div>

<div id="detail" onclick="if(event.target===this)closeChat()">
  <div class="modal-shell">
    <div class="d-head">
      <button type="button" class="btn sec-btn" onclick="closeChat()">Back</button>
      <div style="flex:1;min-width:0">
        <div id="dProj" class="d-proj"></div>
        <div id="dTitle" class="d-title"></div>
      </div>
      <button type="button" id="handoffBtn" class="btn sec-btn" onclick="handoffActiveChat()">Continue in Claude</button>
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
      <label class="field-label" for="newEngineSelect">Engine</label>
      <select id="newEngineSelect">
        <option value="antigravity">Antigravity</option>
        <option value="claude_code">Claude Code</option>
      </select>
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
      <button type="button" class="btn" style="height:36px" onclick="submitNewChat()">Start Agent</button>
    </div>
  </div>
</div>

<script>
const THEME_ICONS = {
  sun: '<svg width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="12" r="4"/><path d="M12 2v2"/><path d="M12 20v2"/><path d="m4.93 4.93 1.41 1.41"/><path d="m17.66 17.66 1.41 1.41"/><path d="M2 12h2"/><path d="M20 12h2"/><path d="m6.34 17.66-1.41 1.41"/><path d="m19.07 4.93-1.41 1.41"/></svg>',
  moon: '<svg width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M12 3a6 6 0 0 0 9 9 9 9 0 1 1-9-9Z"/></svg>'
};
const LABEL_HEX = {
  red: 'var(--sb-crimson, #ef4444)',
  orange: 'var(--sb-amber, #f59e0b)',
  yellow: 'var(--sb-yellow, #eab308)',
  green: 'var(--sb-emerald, #10b981)',
  blue: 'var(--sb-accent, #3b82f6)',
  purple: 'var(--sb-violet, #a855f7)',
  pink: 'var(--sb-rose, #ec4899)'
};

const SIDEBAR_COLLAPSED_KEY = 'bridge_sidebar_collapsed_v1';
const appShell = document.getElementById('appShell');
const appSidebar = document.getElementById('appSidebar');
const mobileBackdrop = document.getElementById('mobileBackdrop');
try {
  if (localStorage.getItem(SIDEBAR_COLLAPSED_KEY) === '1') appShell.classList.add('sidebar-collapsed');
} catch (e) {}

function toggleSidebarCollapsed() {
  const c = appShell.classList.toggle('sidebar-collapsed');
  try { localStorage.setItem(SIDEBAR_COLLAPSED_KEY, c ? '1' : '0'); } catch (e) {}
}
function closeMobileSidebar() {
  appSidebar.classList.remove('mobile-open');
  mobileBackdrop.classList.remove('visible');
}
document.getElementById('btnCollapseSidebar').addEventListener('click', toggleSidebarCollapsed);
function toggleMobileSidebar() {
  appSidebar.classList.toggle('mobile-open');
  mobileBackdrop.classList.toggle('visible', appSidebar.classList.contains('mobile-open'));
}
document.getElementById('mobileMenuBtn').addEventListener('click', toggleMobileSidebar);
document.getElementById('mobileMoreBtn').addEventListener('click', toggleMobileSidebar);
mobileBackdrop.addEventListener('click', closeMobileSidebar);

function syncThemeUI() {
  const cur = document.documentElement.dataset.theme === 'dark' ? 'dark' : 'light';
  const iconEl = document.getElementById('themeIcon');
  const lblEl = document.getElementById('themeLabel');
  if (iconEl) iconEl.innerHTML = cur === 'light' ? THEME_ICONS.moon : THEME_ICONS.sun;
  if (lblEl) lblEl.textContent = cur === 'light' ? 'Dark' : 'Light';
  const meta = document.querySelector('meta[name="theme-color"]');
  if (meta) meta.setAttribute('content', cur === 'light' ? '#ffffff' : '#0d1117');
}

function toggleTheme() {
  const next = document.documentElement.dataset.theme === 'dark' ? 'light' : 'dark';
  document.documentElement.dataset.theme = next;
  try {
    localStorage.setItem('studio_theme_v6', next);
    localStorage.setItem('hq_theme', next);
    localStorage.setItem('sysarch_theme', next);
  } catch (e) {}
  syncThemeUI();
}
syncThemeUI();

window.addEventListener('storage', (e) => {
  if (e && (e.key === 'studio_theme_v6' || e.key === 'hq_theme' || e.key === 'sysarch_theme') && (e.newValue === 'light' || e.newValue === 'dark')) {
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
  return (localStorage.getItem('agy_bridge_token') || '').trim();
}
function saveTokenInput() {
  const el = document.getElementById('tokenPairInput');
  const val = ((el && el.value) || '').trim();
  if (!val) return;
  localStorage.setItem('agy_bridge_token', val);
  refreshStatus();
  connectSSE();
}
async function api(path, opts = {}) {
  const tok = getToken();
  if (!tok) {
    setConn(false, 'Pair Token');
    render();
    throw new Error('MissingToken');
  }
  const headers = Object.assign({'Authorization': 'Bearer ' + tok}, opts.headers || {});
  const res = await fetch(path, Object.assign({}, opts, {headers}));
  if (res.status === 401) {
    localStorage.removeItem('agy_bridge_token');
    setConn(false, 'Auth Required');
    render();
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
let selectedProjFilter = '';
let labelFilter = 'all';
let engineFilter = 'all';
let engineRecent = {
  antigravity: {items:[], offset:0, hasMore:true, total:null},
  claude_code: {items:[], offset:0, hasMore:true, total:null}
};
let openChatId = null;

function isClaudeItem(c) {
  return Boolean(c && (c.engine === 'claude_code' || String(c.id || '').startsWith('cc:')));
}
function matchesEngine(c) {
  if (engineFilter === 'claude_code') return isClaudeItem(c);
  if (engineFilter === 'antigravity') return !isClaudeItem(c);
  return true;
}
function setEngine(eng) {
  engineFilter = (engineFilter === eng) ? 'all' : (eng || 'all');
  render();
  if (engineFilter !== 'all') {
    const st = engineRecent[engineFilter];
    if (st && st.offset === 0 && st.hasMore) loadMoreRecent();
  }
}
let openChatProj = '';
let didInitialScroll = false;

function setConn(ok, txt) {
  const label = txt || (ok ? 'Live (24/7)' : 'Offline');
  document.getElementById('connDot').className = ok ? 'dot' : 'dot off';
  document.getElementById('connLbl').textContent = label;
  const sDot = document.getElementById('sidebarConnDot');
  const sLbl = document.getElementById('sidebarConnLbl');
  if (sDot) sDot.className = ok ? 'dot' : 'dot off';
  if (sLbl) sLbl.textContent = label;
}
function setTab(t, projName) {
  currentTab = t;
  selectedProjFilter = projName || '';
  document.getElementById('tab-active').className = 'nav-tab' + (t === 'active' ? ' active' : '');
  document.getElementById('tab-projects').className = 'nav-tab' + (t === 'projects' && !selectedProjFilter ? ' active' : '');
  const mAct = document.getElementById('mob-tab-active');
  const mPrj = document.getElementById('mob-tab-projects');
  if (mAct) mAct.classList.toggle('active', t === 'active');
  if (mPrj) mPrj.classList.toggle('active', t === 'projects');
  document.getElementById('breadcrumbCurrent').textContent = selectedProjFilter || (t === 'projects' ? 'Projects' : 'Active & Recent');
  closeMobileSidebar();
  render();
}
function setLabel(f) { labelFilter = f; render(); }
function esc(s) {
  return String(s || '').replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;');
}
function matchesQuery(c, q) {
  if (!q) return true;
  const blob = ((c.title || '') + ' ' + (c.projectName || '') + ' ' + (c.currentAction || '')).toLowerCase();
  return blob.includes(q);
}
function isClaudeChat(c) {
  return (c && c.engine === 'claude_code') || String((c && c.id) || '').startsWith('cc:');
}
function cardHTML(c) {
  const color = c.colorTag || (state.chatColors && state.chatColors[c.id]) || '';
  const swatch = LABEL_HEX[color] || esc(color);
  const colorDot = color ? `<span style="color:${swatch}">●</span> ` : '';
  const engBadge = isClaudeChat(c) ? `<span style="color:#e07a4b;font-weight:700">Claude</span> &middot; ` : '';
  const act = c.errorText ? ('Error: ' + c.errorText) : (c.currentAction || c.phase || 'Recent');
  return `<div class="card" onclick="openChat('${esc(c.id)}','${esc(c.projectId)}','${esc(c.projectName)}','${esc(c.title)}')">
    <div class="meta"><span class="pulse p-${esc(c.phase || 'idle')}"></span><span>${colorDot}${engBadge}${esc(c.projectName || 'Global')}</span><span>&middot; ${c.stepCount || 0} steps</span></div>
    <div class="title">${esc(c.title || 'Conversation')}</div>
    <div class="act">${esc(act)}</div>
  </div>`;
}
function renderSidebarMeta() {
  const totalRecent = state.recentChatsTotal || ((state.recentChats || []).length + (state.chats || []).length);
  const projs = state.projects || [];
  const aCnt = document.getElementById('activeNavCnt');
  const pCnt = document.getElementById('projNavCnt');
  if (aCnt) aCnt.textContent = String(totalRecent);
  if (pCnt) pCnt.textContent = String(projs.length);
  const grp = document.getElementById('sidebarProjGroup');
  const lst = document.getElementById('sidebarProjList');
  if (grp && lst) {
    if (!projs.length) {
      grp.style.display = 'none';
    } else {
      grp.style.display = '';
      lst.innerHTML = projs.slice(0, 10).map(p => {
        const isAct = currentTab === 'projects' && selectedProjFilter === p.name;
        const cnt = p.totalCount || (p.chats || []).length;
        return `<button type="button" class="nav-tab ${isAct ? 'active' : ''}" onclick="setTab('projects','${esc(p.name)}')">
          <span class="nav-tab-left"><span class="nav-label">${esc(p.name)}</span></span>
          <span class="tab-count">${cnt}</span>
        </button>`;
      }).join('');
    }
  }
}
function renderLabels() {
  const bar = document.getElementById('labelBar');
  if (currentTab !== 'active') { bar.style.display = 'none'; return; }
  bar.style.display = 'flex';
  const labeled = (state.labeledChats || []).filter(matchesEngine);
  const colors = ['red','orange','yellow','green','blue','purple','pink'];
  let html = `<button type="button" class="chip filter-pill ${(labelFilter==='all'&&engineFilter==='all')?'active':''}" onclick="engineFilter='all';setLabel('all')">All</button>`;
  html += `<button type="button" class="chip filter-pill ${engineFilter==='antigravity'?'active':''}" onclick="setEngine('antigravity')">AGY</button>`;
  html += `<button type="button" class="chip filter-pill ${engineFilter==='claude_code'?'active':''}" onclick="setEngine('claude_code')">Claude</button>`;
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
  renderSidebarMeta();
  renderLabels();
  const root = document.getElementById('content');
  if (!getToken()) {
    document.getElementById('labelBar').style.display = 'none';
    root.innerHTML = `<div class="card" style="cursor:default;max-width:520px;padding:18px">
      <div class="meta"><span class="pulse p-waitingForUser"></span><span>PAIRING REQUIRED</span></div>
      <div class="title" style="margin-bottom:6px">Connect Cloud Agent Bridge</div>
      <div class="act" style="white-space:normal;margin-bottom:12px">Paste your Bridge bearer token or open this board via your paired QR / ?token= link to stream live 24/7 cloud conversations.</div>
      <div style="display:flex;gap:8px;flex-wrap:wrap">
        <input type="password" id="tokenPairInput" placeholder="Enter Bridge Bearer Token..." style="flex:1;min-width:220px" onkeydown="if(event.key==='Enter')saveTokenInput()">
        <button type="button" class="btn" style="height:36px" onclick="saveTokenInput()">Connect</button>
      </div>
    </div>`;
    return;
  }
  const q = ((document.getElementById('searchBox') || {}).value || '').trim().toLowerCase();
  if (currentTab === 'projects') {
    let html = '';
    const projs = (state.projects || []).filter(p => !selectedProjFilter || p.name === selectedProjFilter);
    for (const p of projs) {
      const chats = (p.chats || []).filter(c => matchesQuery(c, q));
      if (q && !chats.length) continue;
      html += `<div class="sec"><span>${esc(p.name)} (${p.totalCount || (p.chats||[]).length})</span></div>`;
      for (const c of chats) html += cardHTML(c);
    }
    root.innerHTML = html || '<div class="sec">No matching conversations</div>';
    return;
  }
  if (labelFilter !== 'all') {
    const list = (state.labeledChats || []).filter(c => {
      const col = c.colorTag || (state.chatColors && state.chatColors[c.id]) || '';
      const okCol = labelFilter === 'any' ? Boolean(col) : col === labelFilter;
      return okCol && matchesQuery(c, q);
    });
    root.innerHTML = `<div class="sec">Labeled (${list.length})</div>` + list.map(cardHTML).join('');
    return;
  }
  let html = '';
  const activeChats = (state.chats || []).filter(c => matchesEngine(c) && matchesQuery(c, q));
  if (activeChats.length) {
    html += `<div class="sec">Active (${activeChats.length})</div>` + activeChats.map(cardHTML).join('');
  }
  const seen = new Set((state.chats || []).map(c => c.id));
  const isScoped = (engineFilter === 'antigravity' || engineFilter === 'claude_code');
  const st = isScoped ? engineRecent[engineFilter] : null;
  const sourceRecent = (isScoped && st && st.items.length)
    ? [...(state.recentChats || []).filter(matchesEngine), ...st.items]
    : [...(state.recentChats || []), ...extraRecent];
  const mergedRecent = sourceRecent.filter(c => {
    if (!c || seen.has(c.id)) return false;
    if (!matchesEngine(c)) return false;
    seen.add(c.id);
    return matchesQuery(c, q);
  });
  const totalCount = q
    ? mergedRecent.length
    : (isScoped
        ? Math.max((st && st.total != null) ? st.total : ((engineFilter === 'antigravity' ? state.antigravityRecentChatsTotal : state.claudeRecentChatsTotal) || state.recentChatsTotal || 0), mergedRecent.length)
        : Math.max(state.recentChatsTotal || 0, mergedRecent.length));
  const showMore = isScoped ? Boolean(st && st.hasMore && mergedRecent.length < totalCount) : hasMoreRecent;
  html += `<div class="sec">Recent (${totalCount})</div>` + mergedRecent.map(cardHTML).join('');
  if (showMore && !q) {
    html += `<button type="button" class="btn sec-btn" style="width:100%;margin-top:8px;height:36px" onclick="loadMoreRecent()">Load more chats</button>`;
  }
  root.innerHTML = html;
}
async function loadMoreRecent() {
  const isScoped = (engineFilter === 'antigravity' || engineFilter === 'claude_code');
  const st = isScoped ? engineRecent[engineFilter] : null;
  const canLoad = isScoped ? Boolean(st && st.hasMore) : hasMoreRecent;
  if (loadingMore || !canLoad) return;
  loadingMore = true;
  try {
    const startOff = isScoped ? (st.offset > 0 ? Math.max(0, st.offset - 2) : 0) : Math.max(0, recentOffset - 4);
    const engParam = isScoped ? `&engine=${encodeURIComponent(engineFilter)}` : '';
    const res = await api(`/api/recent-chats?offset=${startOff}&limit=40${engParam}`);
    const data = await res.json();
    if (data.ok) {
      if (isScoped && st) {
        st.items.push(...(data.chats || []));
        st.offset = (data.offset || 0) + (data.chats || []).length;
        st.hasMore = Boolean(data.hasMore);
        if (typeof data.total === 'number') st.total = data.total;
      } else {
        extraRecent.push(...(data.chats || []));
        recentOffset = (data.offset || 0) + (data.chats || []).length;
        hasMoreRecent = Boolean(data.hasMore);
      }
      render();
    }
  } finally { loadingMore = false; }
}
function applyStatus(data) {
  if (!data || !data.ok) return;
  state = data;
  if (data.hostName) document.getElementById('hostTitle').textContent = data.hostName;
  if (extraRecent.length === 0 && Array.isArray(data.recentChats) && data.recentChats.length) {
    recentOffset = data.recentChats.length;
  }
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
let activeSSE = null;
function connectSSE() {
  const rawTok = getToken();
  if (!rawTok) return;
  if (activeSSE) { try { activeSSE.close(); } catch (_) {} }
  const tok = encodeURIComponent(rawTok);
  const es = new EventSource(`/api/stream?token=${tok}`);
  activeSSE = es;
  es.addEventListener('status', ev => {
    try { applyStatus(JSON.parse(ev.data)); } catch (_) {}
  });
  es.onerror = () => { setConn(false, 'Reconnecting'); };
}
async function openChat(id, pid, pname, title) {
  openChatId = id; openChatProj = pid || ''; didInitialScroll = false;
  document.getElementById('dProj').textContent = pname || 'Global';
  document.getElementById('dTitle').textContent = title || id;
  const hb = document.getElementById('handoffBtn');
  if (hb) hb.textContent = String(id || '').startsWith('cc:') ? 'Continue in AGY' : 'Continue in Claude';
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
    document.getElementById('stopBtn').style.display = (chat.phase === 'running' || chat.phase === 'backgroundTask') ? 'inline-flex' : 'none';
    const box = document.getElementById('msgList');
    let html = '';
    for (const m of (data.messages || [])) {
      html += `<div class="msg ${m.role === 'user' ? 'user' : 'assistant'}">${esc(m.text)}</div>`;
    }
    const isWorking = (chat.phase === 'running' || chat.phase === 'backgroundTask');
    if (data.liveThinking || (data.liveTools && data.liveTools.length) || isWorking) {
      const tools = (data.liveTools || []).join(', ');
      const head = tools || chat.currentAction || 'Thinking...';
      const body = data.liveThinking ? `\\n${esc(data.liveThinking)}` : '';
      html += `<div class="msg assistant" style="opacity:.8"><em>${esc(head)}${body}</em></div>`;
    }
    if (data.agentError) {
      const altLbl = String(openChatId || '').startsWith('cc:') ? 'Continue in AGY' : 'Continue in Claude';
      html += `<div class="err-box"><strong>${esc(data.agentError.title)}</strong><div style="margin:6px 0">${esc(data.agentError.message)}</div><div style="display:flex;gap:8px;flex-wrap:wrap"><button type="button" class="btn warn" onclick="retryActiveChat()">Retry</button><button type="button" class="btn sec-btn" onclick="handoffActiveChat()">${altLbl}</button></div></div>`;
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
async function handoffActiveChat() {
  if (!openChatId) return;
  const targetEngine = String(openChatId).startsWith('cc:') ? 'antigravity' : 'claude_code';
  const res = await api(`/api/chat/${encodeURIComponent(openChatId)}/handoff`, {
    method: 'POST', headers: {'Content-Type': 'application/json'},
    body: JSON.stringify({projectId: openChatProj, targetEngine})
  });
  const data = await res.json();
  if (data.ok && data.chatId) {
    openChat(data.chatId, openChatProj, document.getElementById('dProj').textContent, document.getElementById('dTitle').textContent);
    refreshStatus();
  }
}
function openNewChat() {
  closeMobileSidebar();
  const sel = document.getElementById('newProjSelect');
  sel.innerHTML = (state.projects || []).map(p => `<option value="${esc(p.projectId)}">${esc(p.name)}</option>`).join('') || '<option value="">Default Workspace</option>';
  const engSel = document.getElementById('newEngineSelect');
  if (engSel && state.defaultEngine) engSel.value = state.defaultEngine;
  document.getElementById('newModal').classList.add('open');
}
function closeNewChat() { document.getElementById('newModal').classList.remove('open'); }
async function submitNewChat() {
  const pid = document.getElementById('newProjSelect').value;
  const eng = (document.getElementById('newEngineSelect') || {}).value || 'antigravity';
  const cmd = document.getElementById('newCmdSelect').value;
  const raw = document.getElementById('newPromptBox').value.trim();
  if (!raw && !cmd) return;
  const res = await api('/api/chat/new', {
    method: 'POST', headers: {'Content-Type': 'application/json'},
    body: JSON.stringify({projectId: pid, engine: eng, text: cmd + raw})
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
  if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 'b') {
    e.preventDefault();
    toggleSidebarCollapsed();
    return;
  }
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
@@DOCK@@
if (window.location.hostname.endsWith(@@DOCK_HOST_SUFFIX@@)) {
  const dockScript = document.createElement('script');
  dockScript.src = '/__hq_dock.js';
  dockScript.defer = true;
  document.body.appendChild(dockScript);
}
@@/DOCK@@</script>
</body>
</html>
"""


def _section(page: str, name: str, keep: bool) -> str:
    """Keep or drop every `@@NAME@@...@@/NAME@@` block, removing the markers either way."""
    pattern = re.compile(rf"@@{name}@@(.*?)@@/{name}@@", re.DOTALL)
    return pattern.sub(lambda match: match.group(1) if keep else "", page)


def render_dashboard_html(env: Optional[Mapping[str, str]] = None) -> str:
    """Fill the page from the optional `BRIDGE_*` variables described in the module docstring."""
    source = os.environ if env is None else env
    hq_url = source.get("BRIDGE_HQ_URL", "").strip()
    if not hq_url.startswith(("https://", "http://")):
        hq_url = ""
    label = source.get("BRIDGE_WEB_LABEL", "").strip() or DEFAULT_WEB_LABEL
    dock_suffix = source.get("BRIDGE_DOCK_HOST_SUFFIX", "").strip()

    page = _section(_DASHBOARD_TEMPLATE, "HQ", bool(hq_url))
    page = _section(page, "DOCK", bool(dock_suffix))
    # `<` is escaped so the value can never close the surrounding script element.
    suffix_literal = json.dumps(dock_suffix).replace("<", "\\u003c")
    return (
        page.replace("@@HOME_URL@@", html.escape(hq_url or "/", quote=True))
        .replace("@@NAV_COLUMNS@@", "4" if hq_url else "3")
        .replace("@@WEB_LABEL@@", html.escape(label, quote=True))
        .replace("@@DOCK_HOST_SUFFIX@@", suffix_literal)
    )


MOBILE_WEB_DASHBOARD_HTML = render_dashboard_html()
