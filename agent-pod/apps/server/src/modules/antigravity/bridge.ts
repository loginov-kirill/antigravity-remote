import fs from 'node:fs';
import type { AntigravityClientInfo, AntigravityQuotaBucket, Effort, ModelInfo } from '@pod/protocol';
import { createLogger } from '../../core/log.ts';
import { run } from '../../util/exec.ts';
import { CdpLocator, jsString as js, type CdpSession, type WindowRouteHint } from './cdp.ts';
import { NO_PROJECT_IDS } from './projects-config.ts';
import { LanguageServerClient } from './rpc.ts';

const log = createLogger('antigravity-bridge');

const sleep = (ms: number) => new Promise<void>((resolve) => setTimeout(resolve, ms));

/** One answer to one question of an ask_question card. */
export interface QuestionAnswer {
  optionIndices: number[];
  writeIn: string;
  skip: boolean;
}

export interface SendOptions {
  conversationId: string;
  projectId: string;
  text: string;
  /** True: start on it now (Send Now). False: queue it. Null: whatever the app does on Enter. */
  now: boolean | null;
  /** Model label as the app shows it, e.g. "Gemini Carbon (High)". */
  model?: string | null;
  /** Files on this machine to attach. */
  attachments?: string[];
}

export interface CreateOptions {
  /** The app's project id, or null for a conversation outside any project. */
  projectId: string | null;
  text: string;
  model: string | null;
  attachments: string[];
}

export interface AnswerOptions {
  conversationId: string;
  projectId: string;
  answers: QuestionAnswer[];
  action: 'submit' | 'skip' | 'cancel';
}

/**
 * Everything Pod asks the running app to do. The app has no API for these,
 * so they are done the way a person does them: in the app's own window,
 * through the DevTools protocol, plus the few calls its language server
 * accepts directly. Tests replace this with a fake.
 */
export interface AntigravityBridge {
  probe(): Promise<{ running: boolean; problem: string | null }>;
  sendMessage(opts: SendOptions): Promise<void>;
  /** Start a conversation and return its id. */
  createConversation(opts: CreateOptions): Promise<string>;
  answerQuestion(opts: AnswerOptions): Promise<void>;
  stop(conversationId: string, projectId: string): Promise<void>;
  retry(conversationId: string, projectId: string): Promise<void>;
  sendQueuedNow(conversationId: string, projectId: string, text: string): Promise<void>;
  /** Show the conversation in the app and bring the app to the front. */
  open(conversationId: string, projectId: string): Promise<void>;
  selectModel(conversationId: string, projectId: string, label: string): Promise<void>;
  models(): Promise<ModelInfo[]>;
  markRead(conversationIds: string[]): Promise<boolean>;
  setArchived(conversationId: string, archived: boolean): Promise<boolean>;
  setPinned(conversationId: string, pinned: boolean): Promise<boolean>;
  clients?(): AntigravityClientInfo[];
  quotas?(): Promise<AntigravityQuotaBucket[]>;
  launch?(): Promise<void>;
}

// ---------------------------------------------------------------------------
// Models
// ---------------------------------------------------------------------------

const EFFORT_SUFFIXES: [string, Effort][] = [
  ['XHigh', 'xhigh'],
  ['High', 'high'],
  ['Medium', 'medium'],
  ['Low', 'low'],
];

const APP_EFFORT: Record<Effort, string> = { low: 'Low', medium: 'Medium', high: 'High', xhigh: 'XHigh', max: 'XHigh' };

/** Normalize legacy generation numbers ("Gemini 4 Carbon" -> "gemini carbon"). */
export function normalizeModelBase(name: string): string {
  return name
    .trim()
    .toLowerCase()
    .replace(/^gemini\s+\d+(?:\.\d+)?\s+/, 'gemini ')
    .replace(/\s+/g, ' ');
}

/** The models the app offers before the live catalog is fetched. */
export const FALLBACK_MODELS: ModelInfo[] = [
  { id: 'Gemini Carbon', displayName: 'Gemini Carbon', efforts: ['low', 'medium', 'high', 'xhigh'], isDefault: true },
  { id: 'Gemini Neon', displayName: 'Gemini Neon', efforts: ['low', 'medium', 'high', 'xhigh'] },
  { id: 'Gemini Helium', displayName: 'Gemini Helium', efforts: ['low', 'medium', 'high', 'xhigh'] },
  { id: 'Gemini Hydrogen', displayName: 'Gemini Hydrogen', efforts: ['low', 'medium', 'high'] },
];

/** "Gemini Carbon (High)" splits into the model and its effort; a flat label has none. */
export function splitModelLabel(label: string): { base: string; effort: Effort | null } {
  const trimmed = label.trim();
  for (const [suffix, effort] of EFFORT_SUFFIXES) {
    if (trimmed.endsWith(` (${suffix})`)) return { base: trimmed.slice(0, -(suffix.length + 3)).trim(), effort };
  }
  return { base: trimmed, effort: null };
}

/** The label the app's menu shows for a model and effort pick. */
export function modelLabel(model: string | null, effort: Effort | null): string | null {
  if (!model) return null;
  return effort ? `${model} (${APP_EFFORT[effort]})` : model;
}

/** Group the labels of the app's catalog into models with their efforts, in catalog order. */
export function modelsFromLabels(labels: string[]): ModelInfo[] {
  const models: ModelInfo[] = [];
  for (const label of labels) {
    const { base, effort } = splitModelLabel(label);
    if (!base) continue;
    let model = models.find((m) => m.id === base);
    if (!model) {
      model = { id: base, displayName: base, efforts: [] };
      models.push(model);
    }
    if (effort && !model.efforts.includes(effort)) model.efforts.push(effort);
  }
  for (const model of models) {
    model.efforts.sort((a, b) => EFFORT_SUFFIXES.findIndex(([, e]) => e === b) - EFFORT_SUFFIXES.findIndex(([, e]) => e === a));
  }
  if (models[0]) models[0].isDefault = true;
  return models;
}

/** Pull the model labels out of the user status the language server reports. */
export function labelsFromUserStatus(status: Record<string, unknown> | null): string[] {
  const user = (status?.userStatus ?? status) as Record<string, unknown> | undefined;
  const data = user?.cascadeModelConfigData as Record<string, unknown> | undefined;
  if (!data) return [];
  const ordered: string[] = [];
  for (const sort of (data.clientModelSorts as unknown[] | undefined) ?? []) {
    for (const group of ((sort as Record<string, unknown>)?.groups as unknown[] | undefined) ?? []) {
      for (const label of ((group as Record<string, unknown>)?.modelLabels as unknown[] | undefined) ?? []) {
        if (typeof label === 'string' && !ordered.includes(label)) ordered.push(label);
      }
    }
  }
  if (ordered.length) return ordered;
  for (const config of (data.clientModelConfigs as unknown[] | undefined) ?? []) {
    const label = (config as Record<string, unknown>)?.label;
    if (typeof label === 'string' && !ordered.includes(label)) ordered.push(label);
  }
  return ordered;
}

// ---------------------------------------------------------------------------
// Scripts run in the app's window
// ---------------------------------------------------------------------------

const COMPOSER =
  `document.querySelector('[contenteditable="true"][aria-label="Message input"]')` +
  ` || document.querySelector('[contenteditable="true"][role="combobox"]')` +
  ` || document.querySelector('[contenteditable="true"]')`;

const FOCUS_COMPOSER = `(() => {
  const el = ${COMPOSER};
  if (!el) return false;
  el.focus();
  const sel = window.getSelection();
  if (sel) {
    const range = document.createRange();
    range.selectNodeContents(el);
    range.collapse(false);
    sel.removeAllRanges();
    sel.addRange(range);
  }
  return true;
})()`;

const SELECT_EXISTING = `(() => {
  const el = ${COMPOSER};
  if (!el) return false;
  const hasText = (el.innerText || '').trim().length > 0;
  const hasChip = el.querySelectorAll('[data-lexical-decorator="true"]').length > 0;
  if (!hasText && !hasChip) return false;
  el.focus();
  const sel = window.getSelection();
  if (!sel) return false;
  const range = document.createRange();
  range.selectNodeContents(el);
  sel.removeAllRanges();
  sel.addRange(range);
  return true;
})()`;

const COMPOSER_STATE = (decoratorsBefore: number) => `(() => {
  const el = ${COMPOSER};
  if (!el) return { chipCreated: false, menuOpen: false, endsWithSpace: false, hasContent: false };
  const decCount = el.querySelectorAll('[data-lexical-decorator="true"]').length;
  const menuOpen = !!document.querySelector('[data-mention-menu]');
  const raw = el.textContent || '';
  return {
    chipCreated: decCount > ${decoratorsBefore},
    menuOpen,
    endsWithSpace: raw.length > 0 && /\\s$/.test(raw),
    hasContent: (el.innerText || '').trim().length > 0 || decCount > 0
  };
})()`;

const COUNT_DECORATORS = `(() => {
  const el = ${COMPOSER};
  return el ? el.querySelectorAll('[data-lexical-decorator="true"]').length : 0;
})()`;

/** Pick a slash command in the typeahead. The click must land on the inner label, the wrapper has no handler. */
const SELECT_COMMAND = (command: string) => `(() => {
  const target = ${js(command)};
  const menu = document.querySelector('[data-mention-menu][role="listbox"]')
    || document.querySelector('[data-mention-menu]')
    || document.getElementById('typeahead-menu');
  if (!menu) return 'no_popup';
  const options = Array.from(menu.querySelectorAll('[role="option"]')).filter((opt) => {
    if (opt.getAttribute('aria-disabled') === 'true') return false;
    const inner = opt.firstElementChild;
    if (inner && inner.getAttribute('aria-disabled') === 'true') return false;
    const r = opt.getBoundingClientRect();
    return r.width > 0 && r.height > 0;
  });
  if (!options.length) return 'no_popup';
  const getLabel = (opt) => {
    const lbl = opt.querySelector('[data-testid="menu-option-label"]');
    if (lbl) return (lbl.innerText || lbl.textContent || '').trim().toLowerCase();
    const txt = (opt.innerText || opt.textContent || '').trim().toLowerCase();
    return txt.split(/\\s+/)[0] || '';
  };
  let best = options.find((opt) => { const l = getLabel(opt); return l === target || l === '/' + target; });
  if (!best) best = options.find((opt) => { const l = getLabel(opt); return l.startsWith(target) || l.startsWith('/' + target); });
  if (!best) return 'popup_no_match';
  const clickTarget = best.querySelector('[data-testid="menu-option-label"]') || best.firstElementChild || best;
  clickTarget.dispatchEvent(new MouseEvent('mouseenter', { bubbles: true, cancelable: true, view: window }));
  clickTarget.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true, view: window }));
  return 'clicked';
})()`;

const PASTE_CHIP = (command: string) => `(() => {
  const el = ${COMPOSER};
  if (!el) return false;
  el.focus();
  const sel = window.getSelection();
  if (sel) {
    const range = document.createRange();
    range.selectNodeContents(el);
    sel.removeAllRanges();
    sel.addRange(range);
  }
  const dt = new DataTransfer();
  const cmd = ${js(command)};
  dt.setData('text/plain', '[/' + cmd + '](slashCommand;' + cmd + ') ');
  el.dispatchEvent(new ClipboardEvent('paste', { bubbles: true, cancelable: true, clipboardData: dt }));
  return true;
})()`;

/** Click "Send now" on a message that landed in the queue, or "Send all" when the turn ended meanwhile. */
const FLUSH_IMMEDIATE = (text: string) => `(() => {
  const norm = (s) => (s || '').replace(/\\s+/g, ' ').trim();
  const targetNorm = norm(${js(text)});
  const shortLabel = targetNorm.length > 60 ? (targetNorm.slice(0, 57) + '...') : targetNorm;
  const expectedAria = targetNorm ? ('Send now: ' + shortLabel) : 'Send Now';
  const isVisible = (el) => {
    if (!el || el.disabled) return false;
    const r = el.getBoundingClientRect();
    return r.width > 0 && r.height > 0;
  };
  const expandBtn = document.querySelector('[data-testid="queued-messages-expand-button"]');
  if (expandBtn && expandBtn.getAttribute('aria-expanded') === 'false') expandBtn.click();
  const decorators = Array.from(document.querySelectorAll('[data-testid="queued-decorators"]'));
  const found = [];
  for (const dec of decorators) {
    for (const b of Array.from(dec.querySelectorAll('button')).filter(isVisible)) {
      const aria = (b.getAttribute('aria-label') || '').trim();
      if (/^Send now(:|$)/i.test(aria)) found.push({ btn: b, dec, aria });
    }
  }
  if (found.length) {
    let match = found.find((x) => x.aria === expectedAria);
    if (!match && targetNorm) {
      match = found.find((x) => {
        const row = (x.dec.closest('.flex-row, [role="listitem"], div') || {}).parentElement || (x.dec.parentElement || {}).parentElement;
        const rowText = norm(row ? row.innerText : '');
        return rowText && (rowText.includes(targetNorm) || targetNorm.includes(rowText));
      });
    }
    if (!match && found.length === 1) match = found[0];
    if (match) {
      match.btn.click();
      return 'clicked:' + match.aria;
    }
  }
  const pendingBox = document.querySelector('[data-testid="pending-user-messages"]');
  if (pendingBox) {
    const sendAll = Array.from(pendingBox.querySelectorAll('button'))
      .find((b) => isVisible(b) && /^Send all\\b/i.test((b.innerText || b.textContent || '').trim()));
    if (sendAll) {
      sendAll.click();
      return 'clicked:send_all';
    }
  }
  return expandBtn && expandBtn.getAttribute('aria-expanded') === 'false' ? 'expanded' : 'not_found';
})()`;

const CLICK_STOP = `(() => {
  const btns = Array.from(document.querySelectorAll('button')).filter((b) => {
    if (b.disabled) return false;
    const r = b.getBoundingClientRect();
    return r.width > 0 && r.height > 0;
  });
  const cancels = btns.filter((b) => {
    const label = ((b.getAttribute('aria-label') || '') + ' ' + (b.getAttribute('title') || '') + ' ' + (b.innerText || '')).trim();
    return /^cancel(\\s|$|\\()/i.test(label) || /^stop\\s*(generat|response|turn|agent)/i.test(label);
  }).sort((a, b) => b.getBoundingClientRect().y - a.getBoundingClientRect().y);
  let target = cancels[0];
  if (!target) target = btns.find((b) => /stop execution/i.test(b.getAttribute('aria-label') || ''));
  if (!target) return 'not_found';
  target.click();
  return 'clicked';
})()`;

const CLICK_RETRY = `(() => {
  const scope = document.querySelector('[data-testid="conversation-view"]') || document.body;
  const nav = document.querySelector('[role="navigation"]');
  for (const btn of Array.from(scope.querySelectorAll('button'))) {
    if (nav && nav.contains(btn)) continue;
    if (btn.disabled) continue;
    const rect = btn.getBoundingClientRect();
    if (rect.width <= 0 || rect.height <= 0) continue;
    const label = (btn.innerText || btn.textContent || '').trim().toLowerCase();
    if (label === 'retry' || label === 'try again') {
      btn.click();
      return 'clicked';
    }
  }
  return 'not_found';
})()`;

const QUESTION_READY = `(() => !!(document.querySelector('[data-testid="ask-question-option"]')
  || document.querySelector('[data-testid="ask-question-writein"]')
  || document.querySelector('[data-testid="interaction-continue-button"]')
  || document.querySelector('[data-testid="interaction-skip-button"]')))()`;

const CLICK_TESTID = (testId: string) => `(() => {
  const btn = document.querySelector('[data-testid=${js(testId)}]');
  if (!btn) return 'missing';
  btn.click();
  return 'ok';
})()`;

const SELECT_OPTIONS = (indices: number[]) => `(() => {
  const opts = Array.from(document.querySelectorAll('[data-testid="ask-question-option"]'));
  if (!opts.length) return 'no_options';
  const isMulti = !!document.querySelector('[data-testid="ask-question-option"] input[type="checkbox"]');
  const headerBefore = (document.querySelector('[data-testid="ask-question-header-text"]') || {}).textContent || '';
  let clicked = 0;
  for (const i of [${indices.join(',')}]) {
    if (i < 0 || i >= opts.length) continue;
    const input = opts[i].querySelector('input');
    if (input) {
      if (isMulti && input.checked) { clicked++; continue; }
      input.click();
    } else {
      opts[i].click();
    }
    clicked++;
  }
  if (clicked === 0) return 'out_of_range';
  return JSON.stringify({ isMulti, headerBefore });
})()`;

const SUBMIT_QUESTION = (isLast: boolean, isMulti: boolean, headerBefore: string) => `(() => {
  const btn = document.querySelector('[data-testid="interaction-continue-button"]');
  if (!btn) return 'done';
  const headerNow = (document.querySelector('[data-testid="ask-question-header-text"]') || {}).textContent || '';
  if (${isLast} || ${isMulti} || headerNow === ${js(headerBefore)}) {
    if (!btn.disabled) { btn.click(); return 'clicked'; }
    return 'disabled';
  }
  return 'auto_advanced';
})()`;

/**
 * Where a new conversation stands. The app empties the composer the moment it
 * takes a message and puts the text back when the start fails, so an enabled
 * send button on the start page means nothing is in flight.
 */
const NEW_CONVERSATION_STATE = `(() => {
  const m = window.location.pathname.match(/^\\/c\\/([^\\/]+)/);
  const send = document.querySelector('[data-testid="send-button"]');
  const toast = document.querySelector('[data-testid="toast-notification"][data-notification-tag="start-conversation-error"]')
    || document.querySelector('[data-testid="toast-notification"][data-notification-tag="send-intent-validation-error"]');
  return {
    id: m ? m[1] : '',
    unsent: !m && !!send && !send.disabled,
    problem: toast ? (toast.innerText || '').replace(/\\s+/g, ' ').trim().slice(0, 200) : ''
  };
})()`;

const CLICK_SEND = `(() => {
  const btn = document.querySelector('[data-testid="send-button"]');
  if (!btn || btn.disabled || /^\\/c\\//.test(window.location.pathname)) return false;
  btn.click();
  return true;
})()`;

const MODEL_MENU_OPEN = `(() => {
  const btn = document.querySelector('[data-testid="model-selector-trigger"]');
  if (!btn || btn.getAttribute('aria-expanded') !== 'true') return false;
  const items = Array.from(document.querySelectorAll('[data-testid="model-selector-effort-group"], [data-testid="model-selector-item"]'));
  return items.some((el) => { const menu = el.closest('[role="menu"]'); return !menu || menu.getAttribute('data-state') !== 'closed'; });
})()`;

const RECT_OF = (selector: string) => `(() => {
  const el = document.querySelector(${js(selector)});
  if (!el) return null;
  const r = el.getBoundingClientRect();
  if (r.width <= 0 || r.height <= 0) return null;
  return { x: r.x + r.width / 2, y: r.y + r.height / 2 };
})()`;

const CURRENT_MODEL = `(() => { const btn = document.querySelector('[data-testid="model-selector-trigger"]'); return btn ? (btn.innerText || '').trim() : ''; })()`;

const JS_NORM_MODEL = `const normModel = (s) => (s || '').trim().toLowerCase().replace(/^gemini\\s+\\d+(?:\\.\\d+)?\\s+/, 'gemini ').replace(/\\s+/g, ' ');`;

const BASE_ROW_RECT = (base: string) => `(() => {
  ${JS_NORM_MODEL}
  const baseTarget = normModel(${js(base)});
  for (const el of Array.from(document.querySelectorAll('[role="menuitem"]'))) {
    const baseEl = el.querySelector('[data-testid="model-selector-effort-group"]');
    const found = normModel((baseEl && baseEl.getAttribute('data-model-base')) || '');
    if (found && (found === baseTarget || found.includes(baseTarget) || baseTarget.includes(found))) {
      const r = el.getBoundingClientRect();
      return { x: r.x + r.width / 2, y: r.y + r.height / 2 };
    }
  }
  return null;
})()`;

/** Effort picks are radio items of the submenu only, never the flat model rows: a flat "(Medium)" model must not be hit by mistake. */
const CLICK_EFFORT = (effort: string) => `(() => {
  const eff = ${js(effort.toLowerCase())};
  const radios = Array.from(document.querySelectorAll('[role="menuitemradio"]'))
    .filter((el) => el.getAttribute('data-testid') !== 'model-selector-item' && !el.querySelector('[data-testid="model-selector-effort-group"]'));
  if (!radios.length) return 'waiting';
  for (const el of radios) {
    const txt = (el.innerText || '').trim().toLowerCase();
    const firstLine = txt.split('\\n')[0].trim();
    const label = (el.getAttribute('data-model-label') || '').trim().toLowerCase();
    if (firstLine === eff || txt.startsWith(eff + '\\n') || label.endsWith(' ' + eff) || label.includes('(' + eff + ')')) {
      el.click();
      return 'clicked';
    }
  }
  return 'not_found';
})()`;

const CLICK_BASE_MODEL = (base: string, full: string) => `(() => {
  ${JS_NORM_MODEL}
  const target = normModel(${js(base)});
  const fullTarget = normModel(${js(full)});
  for (const el of Array.from(document.querySelectorAll('[role="menuitem"]'))) {
    const baseEl = el.querySelector('[data-testid="model-selector-effort-group"]');
    const rowBase = normModel((baseEl && baseEl.getAttribute('data-model-base')) || '');
    const direct = normModel(el.getAttribute('data-model-label') || '');
    const firstLine = normModel((el.innerText || '').split('\\n')[0]);
    if ((rowBase && (rowBase === target || target.startsWith(rowBase + ' ')))
      || (direct && (direct === fullTarget || direct === target || fullTarget.startsWith(direct)))
      || (firstLine && (firstLine === target || firstLine === fullTarget))) {
      el.click();
      return true;
    }
  }
  return false;
})()`;

// ---------------------------------------------------------------------------
// Starting a conversation
// ---------------------------------------------------------------------------

export interface NewConversationState {
  /** Id of the conversation the window shows, empty on the start page. */
  id: string;
  /** The message still sits in the composer, ready to send. */
  unsent: boolean;
  /** What the app's own notice says went wrong, if one is up. */
  problem: string;
}

const START_POLL_MS = 200;
const START_POLLS = 60;
/** Polls in a row the message must sit unsent before it is sent again. */
const UNSENT_POLLS = 5;
const MAX_RESENDS = 2;

/**
 * Wait until the app has opened the conversation just submitted. The app can
 * drop the first Enter, or show the conversation for a moment and take it back
 * when the start fails. Either way the message ends up in the composer again,
 * and only then is it sent once more, so it can never start twice.
 */
export async function awaitNewConversation(
  read: () => Promise<NewConversationState>,
  resend: () => Promise<unknown>,
  wait: (ms: number) => Promise<void> = sleep,
): Promise<string> {
  let seen = '';
  let unsentFor = 0;
  let resends = 0;
  let problem = '';
  for (let poll = 0; poll < START_POLLS; poll++) {
    await wait(START_POLL_MS);
    const state = await read();
    if (state.problem) problem = state.problem;
    // Two polls in a row: a start that fails at once shows the id only briefly.
    if (state.id && state.id === seen) return state.id;
    seen = state.id;
    unsentFor = state.unsent ? unsentFor + 1 : 0;
    if (unsentFor < UNSENT_POLLS) continue;
    if (resends === MAX_RESENDS) break;
    resends++;
    unsentFor = 0;
    log.warn(`Antigravity left the first message unsent, sending it again (${resends} of ${MAX_RESENDS})`);
    await resend();
  }
  throw new Error(problem || 'Antigravity did not open the new conversation');
}

// ---------------------------------------------------------------------------
// The bridge
// ---------------------------------------------------------------------------

const BUILT_IN_COMMANDS = new Set(['goal', 'compact', 'schedule', 'browser', 'plan', 'grill-me', 'teamwork-preview', 'learn', 'boost']);
const COMMAND_CHARS = /^[A-Za-z0-9_.:-]+$/;

/** "/goal ship it" splits into the command and the rest. Paths such as "/Users/x" are not commands. */
export function splitSlashCommand(text: string): { command: string; rest: string } | null {
  const trimmed = text.trimStart();
  if (!trimmed.startsWith('/')) return null;
  const match = /^\/([^\s/]+)(?:\s+([\s\S]*))?$/.exec(trimmed);
  if (!match || !match[1] || !COMMAND_CHARS.test(match[1])) return null;
  return { command: match[1].toLowerCase(), rest: (match[2] ?? '').trim() };
}

/** Whether plain Enter in the app starts on a message at once (NEXT_INVOCATION) or queues it. */
export function readsImmediateOnEnter(configFile: string): boolean {
  try {
    const config = JSON.parse(fs.readFileSync(configFile, 'utf8')) as Record<string, unknown>;
    const raw = config.queuedMessageDeliveryStrategy;
    if (typeof raw === 'number') return raw === 1;
    if (typeof raw === 'string') {
      const upper = raw.trim().toUpperCase();
      return upper === 'NEXT_INVOCATION' || upper === 'MESSAGE_DELIVERY_STRATEGY_NEXT_INVOCATION' || upper === '1';
    }
  } catch {
    // No config or no such setting: the app queues.
  }
  return false;
}

export interface BridgeOptions {
  portFiles: string[];
  /** `~/.gemini/config/config.json`, for the delivery setting. */
  configFile: string;
  env: NodeJS.ProcessEnv;
  homeDir?: string;
}

export class CdpBridge implements AntigravityBridge {
  private readonly locator: CdpLocator;
  private readonly rpc: LanguageServerClient;
  private modelsCache: { at: number; models: ModelInfo[] } | null = null;

  constructor(private readonly opts: BridgeOptions) {
    this.locator = new CdpLocator(opts.portFiles, opts.homeDir);
    this.rpc = new LanguageServerClient(opts.env, { pageOrigins: () => this.locator.pageOrigins() });
  }

  clients(): AntigravityClientInfo[] {
    return this.locator.clients();
  }

  quotas(): Promise<AntigravityQuotaBucket[]> {
    return this.rpc.quotas();
  }

  async launch(): Promise<void> {
    await run('/usr/bin/open', ['-g', '-a', 'Antigravity'], { env: this.opts.env, timeoutMs: 5_000 });
  }

  async probe(): Promise<{ running: boolean; problem: string | null }> {
    if (!this.locator.port()) return { running: false, problem: 'Antigravity is not running' };
    const page = await this.locator.page();
    if (!page) return { running: false, problem: 'No Antigravity window is open' };
    return { running: true, problem: null };
  }

  private async withPage<T>(hint: WindowRouteHint, fn: (session: CdpSession) => Promise<T>): Promise<T> {
    const session = await this.locator.connect(hint);
    try {
      return await fn(session);
    } finally {
      session.close();
    }
  }

  // ---- Keys and text --------------------------------------------------------

  private async key(session: CdpSession, key: string, code: string, vk: number, text: string | null, modifiers = 0): Promise<void> {
    const down: Record<string, unknown> = { type: 'rawKeyDown', key, code, windowsVirtualKeyCode: vk, nativeVirtualKeyCode: vk };
    if (modifiers) down.modifiers = modifiers;
    // With a modifier the text must stay out, or the key would also type.
    if (text !== null && !modifiers) {
      down.text = text;
      down.unmodifiedText = text;
    }
    await session.send('Input.dispatchKeyEvent', down);
    const up: Record<string, unknown> = { type: 'keyUp', key, code, windowsVirtualKeyCode: vk, nativeVirtualKeyCode: vk };
    if (modifiers) up.modifiers = modifiers;
    await session.send('Input.dispatchKeyEvent', up);
  }

  private async navigate(session: CdpSession, conversationId: string, projectId: string, settleMs = 350): Promise<void> {
    const section = projectId && !NO_PROJECT_IDS.has(projectId) ? `?section=${encodeURIComponent(projectId)}` : '';
    const route = `/c/${conversationId}${section}`;
    const status = await session.evaluate<string>(`(() => {
      if (!window.location.pathname.includes(${js(conversationId)})) {
        window.history.pushState({}, '', ${js(route)});
        window.dispatchEvent(new PopStateEvent('popstate'));
        return 'navigated';
      }
      return 'already_open';
    })()`);
    if (status === 'navigated') await sleep(settleMs);
  }

  private async focusComposer(session: CdpSession, attempts = 6): Promise<void> {
    for (let attempt = 0; attempt < attempts; attempt++) {
      if (await session.evaluate<boolean>(FOCUS_COMPOSER)) return;
      await sleep(200);
    }
    throw new Error('The message field of Antigravity was not found');
  }

  private async clearComposer(session: CdpSession): Promise<void> {
    if (await session.evaluate<boolean>(SELECT_EXISTING)) {
      await this.key(session, 'Backspace', 'Backspace', 8, null);
      await sleep(70);
    }
  }

  private async insertText(session: CdpSession, text: string): Promise<void> {
    await session.send('Input.insertText', { text });
  }

  private composerState(session: CdpSession, decoratorsBefore: number) {
    return session.evaluate<{ chipCreated: boolean; menuOpen: boolean; endsWithSpace: boolean; hasContent: boolean }>(
      COMPOSER_STATE(decoratorsBefore),
    );
  }

  /** Type the message. A leading slash command becomes the app's own command chip. */
  private async typePrompt(session: CdpSession, text: string): Promise<void> {
    const slash = splitSlashCommand(text);
    if (!slash) {
      await this.insertText(session, text);
      await sleep(120);
      return;
    }
    const before = await session.evaluate<number>(COUNT_DECORATORS);
    await this.insertText(session, `/${slash.command}`);
    let picked = 'no_popup';
    for (let attempt = 0; attempt < 8; attempt++) {
      await sleep(attempt === 0 ? 120 : 90);
      picked = await session.evaluate<string>(SELECT_COMMAND(slash.command));
      if (picked === 'clicked' || picked === 'popup_no_match') break;
    }
    if (picked === 'clicked') await sleep(120);
    let state = await this.composerState(session, before);
    if (!state.chipCreated && state.menuOpen && picked === 'clicked') {
      await this.key(session, 'Tab', 'Tab', 9, null);
      await sleep(110);
      state = await this.composerState(session, before);
    }
    if (!state.chipCreated && BUILT_IN_COMMANDS.has(slash.command)) {
      if (state.menuOpen) {
        await this.key(session, 'Escape', 'Escape', 27, null);
        await sleep(60);
      }
      await session.evaluate(PASTE_CHIP(slash.command));
      await sleep(120);
      state = await this.composerState(session, before);
    }
    if (slash.rest) {
      const prefix = state.chipCreated && state.endsWithSpace ? '' : ' ';
      await this.insertText(session, prefix + slash.rest);
      await sleep(110);
    }
    const final = await this.composerState(session, before);
    if (final.menuOpen) {
      await this.key(session, 'Escape', 'Escape', 27, null);
      await sleep(60);
    }
  }

  /**
   * Submit what is in the composer. Enter does what the app's setting says;
   * Alt+Enter does the other thing. When the message must start now, the
   * queue card is checked afterwards and its "Send now" pressed if needed.
   */
  private async submit(session: CdpSession, text: string, now: boolean | null): Promise<void> {
    const immediateOnEnter = readsImmediateOnEnter(this.opts.configFile);
    const altEnter = now === null ? false : now ? !immediateOnEnter : immediateOnEnter;
    if (altEnter) await this.key(session, 'Enter', 'Enter', 13, null, 1);
    else await this.key(session, 'Enter', 'Enter', 13, '\r');
    if (now === true) {
      await sleep(160);
      const result = await session.evaluate<string>(FLUSH_IMMEDIATE(text));
      if (result.startsWith('clicked')) {
        await sleep(150);
        await session.evaluate(FLUSH_IMMEDIATE(text));
      }
    }
  }

  private async attach(session: CdpSession, files: string[]): Promise<void> {
    if (!files.length) return;
    await session.send('DOM.enable');
    const doc = await session.send<{ root: { nodeId: number } }>('DOM.getDocument', { depth: 0 });
    let nodeId = 0;
    for (let attempt = 0; attempt < 8 && !nodeId; attempt++) {
      const found = await session.send<{ nodeId: number }>('DOM.querySelector', { nodeId: doc.root.nodeId, selector: 'input[type="file"]' });
      nodeId = found.nodeId;
      if (!nodeId) await sleep(200);
    }
    if (!nodeId) throw new Error('The attachment control of Antigravity was not found');
    await session.send('DOM.setFileInputFiles', { nodeId, files });
    await sleep(550);
  }

  // ---- Actions ------------------------------------------------------------

  async sendMessage(opts: SendOptions): Promise<void> {
    await this.withPage({ conversationId: opts.conversationId, projectId: opts.projectId }, async (session) => {
      await this.navigate(session, opts.conversationId, opts.projectId);
      if (opts.model) await this.applyModel(session, opts.model).catch((err: unknown) => log.warn('Model switch failed', err));
      await this.focusComposer(session);
      await this.clearComposer(session);
      await this.attach(session, opts.attachments ?? []);
      await this.typePrompt(session, opts.text);
      await this.submit(session, opts.text, opts.now);
    });
  }

  async createConversation(opts: CreateOptions): Promise<string> {
    return this.withPage({ projectId: opts.projectId }, async (session) => {
      const section = opts.projectId && !NO_PROJECT_IDS.has(opts.projectId) ? opts.projectId : 'outside-of-project';
      const route = `/?section=${encodeURIComponent(section)}`;
      // A bare "/" would land in whichever project was used last, so the section is always named.
      await session.evaluate(`(() => {
        const target = ${js(route)};
        const link = document.querySelector('a[href="' + target + '"]');
        if (link) { link.click(); return 'clicked'; }
        window.history.pushState({}, '', target);
        window.dispatchEvent(new PopStateEvent('popstate'));
        return 'pushed';
      })()`);
      await sleep(450);
      if (opts.model) await this.applyModel(session, opts.model).catch((err: unknown) => log.warn('Model switch failed', err));
      await this.focusComposer(session, 8);
      await this.clearComposer(session);
      await this.attach(session, opts.attachments);
      await this.typePrompt(session, opts.text);
      await this.submit(session, opts.text, null);
      return awaitNewConversation(
        () => session.evaluate<NewConversationState>(NEW_CONVERSATION_STATE),
        () => session.evaluate<boolean>(CLICK_SEND),
      );
    });
  }

  async answerQuestion(opts: AnswerOptions): Promise<void> {
    await this.withPage({ conversationId: opts.conversationId, projectId: opts.projectId }, async (session) => {
      await this.navigate(session, opts.conversationId, opts.projectId, 450);
      let ready = false;
      for (let attempt = 0; attempt < 10 && !ready; attempt++) {
        ready = await session.evaluate<boolean>(QUESTION_READY);
        if (!ready) await sleep(200);
      }
      if (!ready) throw new Error('The question is no longer open in Antigravity');
      if (opts.action === 'cancel') {
        await session.evaluate(CLICK_TESTID('ask-question-dismiss-button'));
        return;
      }
      if (opts.action === 'skip' && !opts.answers.length) {
        await session.evaluate(CLICK_TESTID('interaction-skip-button'));
        return;
      }
      for (const [index, answer] of opts.answers.entries()) {
        const isLast = index === opts.answers.length - 1;
        if (answer.skip) {
          await session.evaluate(CLICK_TESTID('interaction-skip-button'));
          await sleep(280);
          continue;
        }
        if (answer.writeIn.trim()) {
          const focused = await session.evaluate<string>(`(() => {
            const ta = document.querySelector('[data-testid="ask-question-writein"]');
            if (!ta) return 'missing';
            ta.click();
            ta.focus();
            return 'ok';
          })()`);
          if (focused !== 'ok') throw new Error('The answer field was not found in Antigravity');
          await sleep(120);
          await this.insertText(session, answer.writeIn.trim());
          await sleep(150);
          await session.evaluate(`(() => {
            const btn = document.querySelector('[data-testid="interaction-continue-button"]');
            if (btn && !btn.disabled) { btn.click(); return 'ok'; }
            return 'disabled';
          })()`);
          await sleep(300);
          continue;
        }
        const selected = await session.evaluate<string>(SELECT_OPTIONS(answer.optionIndices));
        if (selected === 'no_options' || selected === 'out_of_range' || !selected) {
          throw new Error('The answer could not be selected in Antigravity');
        }
        let isMulti = false;
        let headerBefore = '';
        try {
          const parsed = JSON.parse(selected) as { isMulti?: boolean; headerBefore?: string };
          isMulti = parsed.isMulti === true;
          headerBefore = parsed.headerBefore ?? '';
        } catch {
          // Plain status text: treat as a single select.
        }
        await sleep(isMulti || isLast ? 160 : 340);
        const submitted = await session.evaluate<string>(SUBMIT_QUESTION(isLast, isMulti, headerBefore));
        if (submitted === 'disabled') throw new Error('Antigravity did not accept the answer');
        await sleep(280);
      }
    });
  }

  async stop(conversationId: string, projectId: string): Promise<void> {
    await this.withPage({ conversationId, projectId }, async (session) => {
      await this.navigate(session, conversationId, projectId, 250);
      for (let attempt = 0; attempt < 8; attempt++) {
        if ((await session.evaluate<string>(CLICK_STOP)) === 'clicked') return;
        await sleep(220);
      }
      throw new Error('There is nothing to stop: the agent is not working');
    });
  }

  async retry(conversationId: string, projectId: string): Promise<void> {
    const clicked = await this.withPage({ conversationId, projectId }, async (session) => {
      await this.navigate(session, conversationId, projectId, 320);
      for (let attempt = 0; attempt < 8; attempt++) {
        if ((await session.evaluate<string>(CLICK_RETRY)) === 'clicked') return true;
        await sleep(180);
      }
      return false;
    }).catch((err: unknown) => {
      log.debug('Retry through the window failed', err);
      return false;
    });
    if (clicked) return;
    if (await this.rpc.retry(conversationId)) return;
    await this.sendMessage({ conversationId, projectId, text: 'Continue from where you stopped.', now: true });
  }

  async sendQueuedNow(conversationId: string, projectId: string, text: string): Promise<void> {
    await this.withPage({ conversationId, projectId }, async (session) => {
      await this.navigate(session, conversationId, projectId, 300);
      for (let attempt = 0; attempt < 7; attempt++) {
        const result = await session.evaluate<string>(FLUSH_IMMEDIATE(text));
        if (result.startsWith('clicked')) return;
        await sleep(result === 'expanded' ? 250 : 220);
      }
      throw new Error('The message is no longer in the queue');
    });
  }

  async open(conversationId: string, projectId: string): Promise<void> {
    await this.withPage({ conversationId, projectId }, async (session) => {
      await session.send('Page.bringToFront').catch(() => {});
      await this.navigate(session, conversationId, projectId, 0);
      await session.evaluate('window.focus(); true');
    });
    void run('/usr/bin/open', ['-a', 'Antigravity'], { env: this.opts.env, timeoutMs: 4000 }).catch(() => {});
  }

  async selectModel(conversationId: string, projectId: string, label: string): Promise<void> {
    await this.withPage({ conversationId, projectId }, async (session) => {
      await this.navigate(session, conversationId, projectId);
      await this.applyModel(session, label);
    });
  }

  /**
   * Pick a model (and effort) in the composer menu. The menu wants real
   * mouse events: a scripted click leaves it closed.
   */
  private async applyModel(session: CdpSession, label: string): Promise<void> {
    const { base, effort } = splitModelLabel(label);
    const wantedEffort = effort ? APP_EFFORT[effort] : null;
    const current = normalizeModelBase(await session.evaluate<string>(CURRENT_MODEL));
    const normalizedBase = normalizeModelBase(base);
    if (normalizedBase && current.includes(normalizedBase)) {
      const hasXHigh = current.includes('xhigh');
      const matches =
        !wantedEffort ||
        (wantedEffort === 'XHigh'
          ? hasXHigh
          : wantedEffort === 'High'
            ? current.includes('high') && !hasXHigh
            : current.includes(wantedEffort.toLowerCase()));
      if (matches) return;
    }
    const trigger = await session.evaluate<{ x: number; y: number } | null>(RECT_OF('[data-testid="model-selector-trigger"]'));
    if (!trigger) throw new Error('The model menu of Antigravity was not found');
    const click = async (x: number, y: number) => {
      await session.send('Input.dispatchMouseEvent', { type: 'mousePressed', x, y, button: 'left', clickCount: 1 });
      await session.send('Input.dispatchMouseEvent', { type: 'mouseReleased', x, y, button: 'left', clickCount: 1 });
    };
    const closeMenu = async () => {
      for (let i = 0; i < 2; i++) {
        await this.key(session, 'Escape', 'Escape', 27, null);
        await sleep(60);
      }
    };
    await click(trigger.x, trigger.y);
    let open = false;
    for (let attempt = 0; attempt < 8 && !open; attempt++) {
      await sleep(150);
      open = await session.evaluate<boolean>(MODEL_MENU_OPEN);
      if (!open && (attempt === 2 || attempt === 5)) await click(trigger.x, trigger.y);
    }
    if (!open) throw new Error('The model menu of Antigravity did not open');
    try {
      const row = await session.evaluate<{ x: number; y: number } | null>(BASE_ROW_RECT(base));
      if (row && wantedEffort) {
        await session.send('Input.dispatchMouseEvent', { type: 'mouseMoved', x: row.x, y: row.y });
        for (let attempt = 0; attempt < 6; attempt++) {
          await sleep(130);
          const result = await session.evaluate<string>(CLICK_EFFORT(wantedEffort));
          if (result === 'clicked') return;
          if (attempt === 2) {
            await session.send('Input.dispatchMouseEvent', { type: 'mouseMoved', x: row.x + 2, y: row.y + 1 });
            await session.send('Input.dispatchMouseEvent', { type: 'mouseMoved', x: row.x, y: row.y });
          }
        }
      }
      if (await session.evaluate<boolean>(CLICK_BASE_MODEL(base, label))) return;
      throw new Error(`The model "${label}" is not in the Antigravity menu`);
    } finally {
      if (await session.evaluate<boolean>(MODEL_MENU_OPEN).catch(() => false)) await closeMenu();
    }
  }

  async models(): Promise<ModelInfo[]> {
    if (this.modelsCache && Date.now() - this.modelsCache.at < 300_000) return this.modelsCache.models;
    const labels = labelsFromUserStatus(await this.rpc.userStatus());
    const models = labels.length ? modelsFromLabels(labels) : FALLBACK_MODELS;
    if (labels.length) this.modelsCache = { at: Date.now(), models };
    return models;
  }

  markRead(conversationIds: string[]): Promise<boolean> {
    return this.rpc.markRead(conversationIds);
  }

  setArchived(conversationId: string, archived: boolean): Promise<boolean> {
    return this.rpc.setArchived(conversationId, archived);
  }

  setPinned(conversationId: string, pinned: boolean): Promise<boolean> {
    return this.rpc.setPinned(conversationId, pinned);
  }
}
