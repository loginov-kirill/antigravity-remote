import os from 'node:os';
import path from 'node:path';
import { PRODUCT_NAME, type EpochMs, type Id, type PendingRequest, type Session, type SessionPhase, type Settings } from '@pod/protocol';
import type { AppContext } from '../../core/context.ts';
import { createLogger } from '../../core/log.ts';

const log = createLogger('notify');

/** The three moments worth a push. Each is named after the phase the session entered. */
export type NotifyEvent = 'waiting' | 'completed' | 'error';

export interface NotificationPayload {
  title: string;
  body: string;
  event: NotifyEvent;
  sessionId: Id;
  sessionTitle: string;
  projectName: string;
  source: 'pod';
}

export interface Redactions {
  /** Exact strings that must never leave the machine: the pairing token, the account email. */
  secrets?: (string | null | undefined)[];
  /** Directories whose prefix is dropped, so paths below them read as relative. */
  roots?: (string | null | undefined)[];
}

export interface NotificationContext {
  projectName: string;
  /** One line about the request the session is blocked on, when one is open. */
  requestSummary?: string | null;
  redact?: Redactions;
}

const STATUS: Record<NotifyEvent, string> = {
  waiting: 'Waiting for reply',
  completed: 'Done',
  error: 'Failed',
};

const BODY_LIMIT = 180;
const TITLE_LIMIT = 80;

// Two or more segments, so a slash command such as "/compact" is left alone. The lookbehind keeps
// relative paths ("src/a/b", "./a/b", "~/a/b") and the path part of a URL out of the match.
const SEGMENT = '[^\\s/"\'`<>()\\[\\]{},;:|]';
const ABSOLUTE_PATH = new RegExp(`(?<![\\w.~/])/(?:${SEGMENT}+/)+${SEGMENT}*`, 'g');
const WINDOWS_PATH = /\b[A-Za-z]:\\(?:[^\s\\"'`<>|]+\\)*[^\s\\"'`<>|]*/g;
const LONG_HEX = /\b[a-f0-9]{32,}\b/gi;
// The last label must be letters, so a package version such as "react@18.2.0" is not taken for an address.
const EMAIL = /[\w.+-]+@[\w-]+(?:\.[\w-]+)*\.[A-Za-z]{2,}/g;

function lastSegment(match: string, separator: string): string {
  return match.split(separator).filter(Boolean).pop() ?? '';
}

/**
 * Replace a known directory wherever it appears as a whole path prefix.
 * "dir/rest" becomes `inside` plus "rest", and a bare "dir" becomes `alone`.
 * A longer sibling name such as "dir2" is left for the generic pattern.
 */
function replaceDirectory(text: string, dir: string, inside: string, alone: string): string {
  const escaped = dir.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
  return text.replace(new RegExp(`${escaped}(/|(?![\\w.-]))`, 'g'), (_match, slash: string) =>
    slash ? inside : alone,
  );
}

/**
 * Strip what must not travel to a third-party push service: absolute paths
 * (they carry the user name and the folder layout), the pairing token and
 * email addresses. Known roots go first so the rest of a path stays useful.
 */
export function redact(text: string, redactions: Redactions = {}): string {
  let out = text;
  const roots = (redactions.roots ?? [])
    .filter((root): root is string => typeof root === 'string' && root.length > 1)
    .map((root) => root.replace(/[/\\]+$/, ''))
    .filter((root) => root.length > 1)
    .sort((a, b) => b.length - a.length);
  for (const root of roots) out = replaceDirectory(out, root, '', path.basename(root));
  // A home directory may contain spaces, which the generic pattern below would cut in half.
  const home = os.homedir().replace(/[/\\]+$/, '');
  if (home.length > 1) out = replaceDirectory(out, home, '~/', '~');
  out = out.replace(/\bfile:\/\//g, '');
  out = out.replace(ABSOLUTE_PATH, (match) => lastSegment(match, '/'));
  out = out.replace(WINDOWS_PATH, (match) => lastSegment(match, '\\'));
  for (const secret of redactions.secrets ?? []) {
    if (secret && secret.length >= 4) out = out.split(secret).join('[redacted]');
  }
  return out.replace(LONG_HEX, '[redacted]').replace(EMAIL, '[redacted]');
}

function clip(text: string, limit: number): string {
  const flat = text.replace(/\s+/g, ' ').trim();
  return flat.length <= limit ? flat : `${flat.slice(0, limit - 3).trimEnd()}...`;
}

/**
 * Which event, if any, a phase change stands for. `previous` is undefined
 * the first time a session is seen, and a first sighting is never news:
 * otherwise every restart would replay the state of every session.
 */
export function transitionEvent(previous: SessionPhase | undefined, next: SessionPhase): NotifyEvent | null {
  if (previous === undefined || previous === next) return null;
  if (next === 'waiting') return 'waiting';
  if (next === 'error') return 'error';
  // Only a turn that just ended counts; completed reached any other way is not a fresh result.
  if (next === 'completed' && previous === 'running') return 'completed';
  return null;
}

/** One line describing an open request, without its raw input. */
export function describeRequest(request: PendingRequest): string {
  if (request.kind === 'permission') return request.summary || request.toolName;
  if (request.kind === 'question') return request.questions[0]?.question ?? 'A question needs an answer';
  return 'A plan is ready for review';
}

/**
 * The notification a phase change produces, or null when it produces none.
 * Pure: everything it needs arrives as arguments.
 */
export function notificationFor(
  previous: SessionPhase | undefined,
  session: Session,
  context: NotificationContext,
): NotificationPayload | null {
  const event = transitionEvent(previous, session.phase);
  if (!event) return null;

  const clean = (text: string) => redact(text, context.redact);
  const projectName = clip(clean(context.projectName), TITLE_LIMIT) || PRODUCT_NAME;
  const sessionTitle = clip(clean(session.title), TITLE_LIMIT) || 'Untitled session';
  const detailSource =
    event === 'waiting' ? context.requestSummary : event === 'completed' ? session.lastAnswerPreview : session.lastError;
  const detail = detailSource ? clip(clean(detailSource), BODY_LIMIT) : '';

  return {
    title: `${STATUS[event]}: ${projectName}`,
    body: clip(detail ? `${sessionTitle}: ${detail}` : sessionTitle, BODY_LIMIT),
    event,
    sessionId: session.id,
    sessionTitle,
    projectName,
    source: 'pod',
  };
}

/** The configured webhook, or null when it is empty or not a plain http(s) URL. */
export function webhookTarget(settings: Pick<Settings, 'notifyWebhookUrl'>): URL | null {
  const raw = (settings.notifyWebhookUrl ?? '').trim();
  if (!raw) return null;
  try {
    const url = new URL(raw);
    return url.protocol === 'http:' || url.protocol === 'https:' ? url : null;
  } catch {
    return null;
  }
}

export interface NotifierOptions {
  /** A phase must hold this long before it is reported, so a prompt answered at once stays quiet. */
  settleMs?: number;
  /** Minimum time between two notifications of the same kind for one session. */
  minGapMs?: number;
  /** Webhook request timeout. */
  timeoutMs?: number;
  now?: () => EpochMs;
}

interface Watch {
  phase: SessionPhase;
  /** Phase the session had before the transition that is waiting to be reported. */
  before: SessionPhase | undefined;
  pending: NotifyEvent | null;
  timer: NodeJS.Timeout | null;
  lastSentAt: Partial<Record<NotifyEvent, EpochMs>>;
}

/**
 * Forwards "this session needs you" moments to the user's own webhook.
 * Watches session upserts on the bus and reacts to phase transitions only.
 * With the default empty webhook URL nothing is ever sent anywhere.
 */
export class Notifier {
  private readonly settleMs: number;
  private readonly minGapMs: number;
  private readonly timeoutMs: number;
  private readonly now: () => EpochMs;
  private readonly watches = new Map<Id, Watch>();
  private readonly inFlight = new Set<Promise<void>>();
  private abort = new AbortController();
  private unsubscribe: (() => void) | null = null;

  constructor(
    private readonly ctx: AppContext,
    opts: NotifierOptions = {},
  ) {
    this.settleMs = opts.settleMs ?? 1200;
    this.minGapMs = opts.minGapMs ?? 8000;
    this.timeoutMs = opts.timeoutMs ?? 5000;
    this.now = opts.now ?? Date.now;
  }

  start(): void {
    if (this.unsubscribe) return;
    this.abort = new AbortController();
    // Sessions that already exist are known from the start, so only later changes are news.
    for (const session of this.ctx.db.sessions.all()) this.watch(session.id, session.phase);
    this.unsubscribe = this.ctx.bus.on((event) => {
      if (event.type === 'session.upsert') this.observe(event.session);
      else if (event.type === 'session.remove') this.forget(event.id);
    });
  }

  stop(): void {
    this.unsubscribe?.();
    this.unsubscribe = null;
    for (const watch of this.watches.values()) {
      if (watch.timer) clearTimeout(watch.timer);
    }
    this.watches.clear();
    this.abort.abort();
  }

  /** Resolves once nothing is scheduled and no request is in flight. Used by tests. */
  async idle(): Promise<void> {
    for (;;) {
      const armed = [...this.watches.values()].some((watch) => watch.timer !== null);
      if (!armed && this.inFlight.size === 0) return;
      await new Promise((resolve) => setTimeout(resolve, 5));
    }
  }

  private watch(id: Id, phase: SessionPhase): Watch {
    const watch: Watch = { phase, before: undefined, pending: null, timer: null, lastSentAt: {} };
    this.watches.set(id, watch);
    return watch;
  }

  private forget(id: Id): void {
    const watch = this.watches.get(id);
    if (watch?.timer) clearTimeout(watch.timer);
    this.watches.delete(id);
  }

  private observe(session: Session): void {
    const watch = this.watches.get(session.id);
    if (!watch) {
      this.watch(session.id, session.phase);
      return;
    }
    const previous = watch.phase;
    watch.phase = session.phase;
    const event = transitionEvent(previous, session.phase);
    if (!event || !this.enabledFor(event)) return;

    // The latest transition wins: an older one whose phase is gone would be dropped at send time anyway.
    watch.pending = event;
    watch.before = previous;
    if (watch.timer) clearTimeout(watch.timer);
    const sinceLast = this.now() - (watch.lastSentAt[event] ?? Number.NEGATIVE_INFINITY);
    const delay = Math.max(this.settleMs, this.minGapMs - sinceLast);
    watch.timer = setTimeout(() => this.fire(session.id), delay);
    watch.timer.unref();
  }

  /** Devices subscribed to push. Zero when the push module is not registered. */
  private pushDevices(): number {
    try {
      return this.ctx.services.push.deviceCount();
    } catch {
      return 0;
    }
  }

  private enabledFor(event: NotifyEvent): boolean {
    const settings = this.ctx.db.settings;
    if (settings.notifyOn?.[event] !== true) return false;
    return webhookTarget(settings) !== null || this.pushDevices() > 0;
  }

  private fire(id: Id): void {
    const watch = this.watches.get(id);
    if (!watch) return;
    watch.timer = null;
    const event = watch.pending;
    watch.pending = null;
    if (!event) return;

    // This runs from a timer, where nothing catches an exception. A notification is never worth a crash.
    try {
      // Settings and state are read now, not when the timer was set: both may have changed meanwhile.
      const session = this.ctx.db.sessions.get(id);
      const target = webhookTarget(this.ctx.db.settings);
      if (!session || session.phase !== event || !this.enabledFor(event)) return;

      const payload = notificationFor(watch.before, session, this.contextFor(session, event));
      if (!payload) return;
      watch.lastSentAt[event] = this.now();
      const deliveries: Promise<void>[] = [];
      if (target) deliveries.push(this.post(target, payload));
      if (this.pushDevices() > 0) deliveries.push(this.push(payload));
      const sending = Promise.all(deliveries)
        .then(() => undefined)
        .finally(() => this.inFlight.delete(sending));
      this.inFlight.add(sending);
    } catch (err) {
      log.debug('Notification could not be built', err);
    }
  }

  private contextFor(session: Session, event: NotifyEvent): NotificationContext {
    let requestSummary: string | null = null;
    let email: string | null = null;
    // The sessions service belongs to another module; without it the notification is just shorter.
    try {
      if (event === 'waiting') {
        const open = this.ctx.services.sessions.pendingRequests().filter((request) => request.sessionId === session.id);
        const latest = open.sort((a, b) => b.createdAt - a.createdAt)[0];
        if (latest) requestSummary = describeRequest(latest);
      }
      email = this.ctx.services.sessions.account()?.email ?? null;
    } catch {
      // Nothing to add.
    }
    const project = this.ctx.db.projects.get(session.projectId);
    const workspace = this.ctx.db.workspaces.get(session.workspaceId);
    return {
      projectName: project?.name ?? PRODUCT_NAME,
      requestSummary,
      redact: {
        secrets: [this.ctx.auth.token, email],
        roots: [workspace?.path, project?.path, this.ctx.config.dataDir],
      },
    };
  }

  /** Never throws: the push module handles its own failures, this only guards the call itself. */
  private async push(payload: NotificationPayload): Promise<void> {
    try {
      await this.ctx.services.push.send({
        title: payload.title,
        body: payload.body,
        sessionId: payload.sessionId,
        tag: `pod-${payload.sessionId}`,
      });
    } catch (err) {
      log.debug('Push notification failed', err);
    }
  }

  /** Never throws: a broken webhook must not disturb the sessions it reports on. */
  private async post(target: URL, payload: NotificationPayload): Promise<void> {
    try {
      const response = await fetch(target, {
        method: 'POST',
        headers: { 'content-type': 'application/json', 'user-agent': 'pod-notify' },
        body: JSON.stringify(payload),
        signal: AbortSignal.any([this.abort.signal, AbortSignal.timeout(this.timeoutMs)]),
      });
      // Release the connection; the answer itself is of no interest.
      await response.body?.cancel();
      if (!response.ok) log.debug(`Notification webhook answered with status ${response.status}`);
    } catch (err) {
      // The URL can carry a secret (a topic name, a key), so only the kind of failure is logged.
      const cause = (err as { cause?: { code?: string } }).cause?.code;
      log.debug(`Notification webhook failed: ${cause ?? (err instanceof Error ? err.name : 'unknown error')}`);
    }
  }
}
