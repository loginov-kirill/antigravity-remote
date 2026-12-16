#!/usr/bin/env python3
"""
Embedded Mobile Web Dashboard HTML shell for `agy_linux_bridge.py`.

Serves `GET /` and `GET /index.html` so any mobile or desktop browser can connect
with `?token=<BRIDGE_AUTH_TOKEN>` alongside the native iOS `AntigravityRemote` and
watchOS `AntigravityWatch` apps. Strictly 100% English UI per project rules.
"""

from __future__ import annotations

MOBILE_WEB_DASHBOARD_HTML = """<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no,viewport-fit=cover">
<meta name="apple-mobile-web-app-capable" content="yes">
<meta name="apple-mobile-web-app-status-bar-style" content="black-translucent">
<meta name="apple-mobile-web-app-title" content="Antigravity Cloud">
<title>Antigravity Cloud Remote</title>
<style>
  :root{--bg:#0b0c10;--card:#151821;--card2:#1c202c;--text:#f3f5f9;--muted:#8e96a8;--cyan:#38bdf8;--orange:#fb923c;--green:#4ade80;--red:#f87171;--purple:#c084fc;--border:rgba(255,255,255,.09)}
  *{box-sizing:border-box;-webkit-tap-highlight-color:transparent}
  body{margin:0;background:var(--bg);color:var(--text);font-family:-apple-system,BlinkMacSystemFont,"SF Pro Text",system-ui,sans-serif;padding:env(safe-area-inset-top) 14px calc(env(safe-area-inset-bottom) + 24px)}
  header{display:flex;align-items:center;justify-content:space-between;gap:8px;padding:14px 2px 10px;position:sticky;top:0;background:rgba(11,12,16,.9);backdrop-filter:blur(16px);z-index:10}
  h1{margin:0;font-size:19px;font-weight:700;letter-spacing:-.3px}
  .pill{display:inline-flex;align-items:center;gap:6px;font-size:12px;color:var(--muted);background:var(--card);padding:5px 10px;border-radius:999px;border:1px solid var(--border)}
  .dot{width:8px;height:8px;border-radius:50%;background:var(--green)}
  .dot.off{background:var(--red)}
  .tabs,.filters{display:flex;gap:8px;overflow-x:auto;padding:6px 0 8px;scrollbar-width:none}
  .tab,.chip{border:1px solid var(--border);background:var(--card);color:var(--muted);padding:7px 13px;border-radius:999px;font-size:13px;font-weight:600;cursor:pointer;white-space:nowrap}
  .tab.active,.chip.active{background:rgba(56,189,248,.18);color:var(--cyan);border-color:rgba(56,189,248,.45)}
  .sec{margin:14px 0 8px;font-size:12px;font-weight:600;text-transform:uppercase;letter-spacing:.6px;color:var(--muted);display:flex;justify-content:space-between;align-items:center}
  .card{background:var(--card);border:1px solid var(--border);border-radius:16px;padding:12px 14px;margin-bottom:10px;cursor:pointer}
  .card:active{background:var(--card2)}
  .meta{display:flex;align-items:center;gap:6px;font-size:12px;font-weight:600;margin-bottom:4px;color:var(--muted)}
  .title{font-size:15px;font-weight:600;line-height:1.35;margin-bottom:4px}
  .act{font-size:13px;color:var(--muted);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
  .pulse{width:8px;height:8px;border-radius:50%;display:inline-block}
  .p-running{background:var(--cyan);box-shadow:0 0 8px var(--cyan)}
  .p-waitingForUser{background:var(--orange);box-shadow:0 0 8px var(--orange)}
  .p-completed{background:var(--green)}
  .p-backgroundTask{background:var(--purple)}
  .p-idle{background:#525866}
  .btn{background:var(--cyan);color:#06131f;border:none;border-radius:12px;padding:9px 14px;font-size:13px;font-weight:700;cursor:pointer}
  .btn.sec-btn{background:var(--card2);color:var(--text);border:1px solid var(--border)}
  .btn.warn{background:var(--orange);color:#1f0d02}
  .btn.danger{background:var(--red);color:#1f0505}
  #detail,#newModal{position:fixed;inset:0;background:var(--bg);z-index:30;display:none;flex-direction:column;padding-top:env(safe-area-inset-top)}
  #detail.open,#newModal.open{display:flex}
  .d-head{display:flex;align-items:center;gap:10px;padding:10px 14px;border-bottom:1px solid var(--border)}
  .msgs{flex:1;overflow-y:auto;padding:14px}
  .msg{border-radius:14px;padding:11px 13px;margin-bottom:10px;font-size:14px;line-height:1.45;white-space:pre-wrap;word-break:break-word}
  .msg.user{background:rgba(56,189,248,.16);border:1px solid rgba(56,189,248,.3);margin-left:28px}
  .msg.assistant{background:var(--card);border:1px solid var(--border);margin-right:16px}
  .err-box{background:rgba(248,113,113,.14);border:1px solid rgba(248,113,113,.4);border-radius:14px;padding:12px;margin-bottom:10px}
  .composer{display:flex;gap:8px;padding:10px 14px calc(env(safe-area-inset-bottom) + 12px);border-top:1px solid var(--border);background:var(--card)}
  textarea,input,select{background:var(--card2);color:var(--text);border:1px solid var(--border);border-radius:12px;padding:10px 12px;font-size:14px;font-family:inherit}
  textarea{flex:1;resize:none;min-height:42px;max-height:120px}
</style>
</head>
<body>
<header>
  <div>
    <h1 id="hostTitle">Antigravity Cloud</h1>
  </div>
  <div style="display:flex;gap:8px;align-items:center">
    <button class="btn" onclick="openNewChat()">+ New</button>
    <span class="pill"><span id="connDot" class="dot off"></span><span id="connLbl">Connecting</span></span>
  </div>
</header>

<div class="tabs">
  <button class="tab active" id="tab-active" onclick="setTab('active')">Active</button>
  <button class="tab" id="tab-projects" onclick="setTab('projects')">Projects</button>
</div>

<div class="filters" id="labelBar"></div>
<main id="content"></main>

<div id="detail">
  <div class="d-head">
    <button class="btn sec-btn" onclick="closeChat()">Back</button>
    <div style="flex:1;min-width:0">
      <div id="dProj" style="font-size:11px;color:var(--muted);font-weight:600"></div>
      <div id="dTitle" style="font-size:15px;font-weight:700;white-space:nowrap;overflow:hidden;text-overflow:ellipsis"></div>
    </div>
    <button id="stopBtn" class="btn danger" style="display:none" onclick="stopActiveChat()">Stop</button>
  </div>
  <div class="msgs" id="msgList"></div>
  <div class="composer">
    <textarea id="promptBox" rows="1" placeholder="Message Antigravity on Hetzner..."></textarea>
    <button class="btn" onclick="sendText(false)">Send</button>
    <button class="btn warn" title="Interrupt and deliver immediately" onclick="sendText(true)">Now</button>
  </div>
</div>

<div id="newModal">
  <div class="d-head">
    <button class="btn sec-btn" onclick="closeNewChat()">Cancel</button>
    <div style="font-weight:700">New Cloud Conversation</div>
  </div>
  <div style="padding:16px;display:flex;flex-direction:column;gap:12px">
    <label style="font-size:12px;color:var(--muted)">Project</label>
    <select id="newProjSelect"></select>
    <label style="font-size:12px;color:var(--muted)">Slash Command (Optional)</label>
    <select id="newCmdSelect">
      <option value="">None</option>
      <option value="/goal ">/goal (Autonomous until complete)</option>
      <option value="/plan ">/plan (Plan before executing)</option>
      <option value="/boost ">/boost (Deep multi-angle reasoning)</option>
    </select>
    <label style="font-size:12px;color:var(--muted)">Prompt</label>
    <textarea id="newPromptBox" rows="5" placeholder="Describe the task..."></textarea>
    <button class="btn" onclick="submitNewChat()">Start Agent</button>
  </div>
</div>

<script>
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
  const colorDot = color ? `<span style="color:${color}">●</span> ` : '';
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
  let html = `<button class="chip ${labelFilter==='all'?'active':''}" onclick="setLabel('all')">All</button>`;
  if (labeled.length) {
    html += `<button class="chip ${labelFilter==='any'?'active':''}" onclick="setLabel('any')">Labeled (${labeled.length})</button>`;
  }
  for (const col of colors) {
    const cnt = labeled.filter(x => (x.colorTag || state.chatColors[x.id]) === col).length;
    if (cnt > 0) {
      html += `<button class="chip ${labelFilter===col?'active':''}" onclick="setLabel('${col}')">${col.toUpperCase()} (${cnt})</button>`;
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
    html += `<button class="btn sec-btn" style="width:100%;margin-top:8px" onclick="loadMoreRecent()">Load more chats</button>`;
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
      html += `<div class="err-box"><strong>${esc(data.agentError.title)}</strong><div style="margin:6px 0">${esc(data.agentError.message)}</div><button class="btn warn" onclick="retryActiveChat()">Retry</button></div>`;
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
window.addEventListener('scroll', () => {
  if ((window.innerHeight + window.scrollY) >= (document.body.offsetHeight - 240)) loadMoreRecent();
});
setInterval(() => { if (openChatId) pollChatMessages(); }, 2000);
refreshStatus();
connectSSE();
</script>
</body>
</html>
"""
