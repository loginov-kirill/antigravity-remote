import { isLive, type Automation, type EpochMs, type Id, type Session } from '@pod/protocol';
import type { AppContext } from '../../core/context.ts';
import { createLogger } from '../../core/log.ts';
import { HttpError, conflict, errorMessage, notFound } from '../../util/errors.ts';
import { computeNextRunAt, formatRunTitle, nextSlotAfter } from './schedule.ts';

const log = createLogger('automations');

export const DEFAULT_TICK_MS = 20_000;
const DEFAULT_START_WAIT_MS = 60_000;

export interface SchedulerOptions {
  /** Clock for every scheduling decision. */
  now?: () => EpochMs;
  /** Milliseconds between ticks. Null leaves the timer off, so tests can drive `tick` by hand. */
  tickMs?: number | null;
  /** How long a pass waits for one slow session start before it moves on to the next automation. */
  startWaitMs?: number;
}

type Trigger = 'schedule' | 'manual';

/**
 * Starts due automations. One instance per daemon. All state that matters
 * lives in the automations collection, so a restart simply picks up the
 * stored `nextRunAt` values.
 */
export class AutomationScheduler {
  private readonly now: () => EpochMs;
  private readonly tickMs: number | null;
  private readonly startWaitMs: number;
  private timer: NodeJS.Timeout | null = null;
  private ticking = false;
  private stopped = false;
  /** Ends the wait of the pass in flight, so `stop` does not leave a timer behind. */
  private cancelWait: (() => void) | null = null;
  /** Automations whose session is being created right now, so nothing starts them twice. */
  private readonly starting = new Set<Id>();

  constructor(
    private readonly ctx: AppContext,
    opts: SchedulerOptions = {},
  ) {
    this.now = opts.now ?? Date.now;
    this.tickMs = opts.tickMs === undefined ? DEFAULT_TICK_MS : opts.tickMs;
    this.startWaitMs = opts.startWaitMs ?? DEFAULT_START_WAIT_MS;
  }

  start(): void {
    this.stopped = false;
    if (this.timer || this.tickMs === null) return;
    this.timer = setInterval(() => void this.tick(), this.tickMs);
    // The scheduler alone must not keep the process alive during shutdown.
    this.timer.unref();
  }

  /** After this no new session is started, not even by a pass that is already under way. */
  stop(): void {
    this.stopped = true;
    if (this.timer) clearInterval(this.timer);
    this.timer = null;
    this.cancelWait?.();
  }

  /**
   * One scheduling pass. Due automations start one after another, so a burst
   * (several at the same minute, or a catch-up after downtime) does not hit
   * one repository with parallel worktree and process starts. A pass that is
   * still at work makes a later call return at once: passes never overlap.
   */
  async tick(): Promise<void> {
    if (this.ticking || this.stopped) return;
    this.ticking = true;
    try {
      this.removeOrphans();
      const overdueFirst = this.ctx.db.automations
        .all()
        .sort((a, b) => (a.nextRunAt ?? Infinity) - (b.nextRunAt ?? Infinity) || a.createdAt - b.createdAt);
      for (const { id } of overdueFirst) {
        // Read again at its turn: an earlier start in this pass may have taken a while.
        if (this.stopped) break;
        const automation = this.ctx.db.automations.get(id);
        if (automation) await this.visit(automation);
      }
    } catch (err) {
      log.error('Automation tick failed', err);
    } finally {
      this.ticking = false;
    }
  }

  private async visit(automation: Automation): Promise<void> {
    if (!automation.enabled || automation.schedule.type === 'manual') return;
    if (this.starting.has(automation.id)) return;
    const now = this.now();
    if (automation.nextRunAt === null) {
      // Stored state without a slot (an older file, a hand edit): give it one instead of never firing.
      this.ctx.db.automations.update(automation.id, { nextRunAt: computeNextRunAt(automation, now) });
      return;
    }
    if (automation.nextRunAt > now) return;
    // Forgotten while this pass was busy. The next pass removes the automation.
    if (!this.ctx.db.projects.get(automation.projectId)) return;
    if (this.lastSessionIsLive(automation)) {
      // The previous run is still going. Dropping this slot keeps runs from piling up.
      log.info(`Skipped a run of automation ${automation.id}: its last session is still active`);
      this.ctx.db.automations.update(automation.id, { nextRunAt: nextSlotAfter(automation.schedule, now) });
      return;
    }
    // Failures are reported inside launch; here they must not break the pass.
    await this.waitBounded(this.launch(automation, 'schedule').catch(() => undefined));
  }

  /** Start a run right away, whatever the schedule or the enabled flag says. */
  async runNow(id: Id): Promise<Session> {
    const automation = this.ctx.db.automations.require(id);
    if (!this.ctx.db.projects.get(automation.projectId)) throw notFound('Project');
    if (this.starting.has(id)) throw conflict('This automation is already starting', 'automation_starting');
    try {
      return await this.launch(automation, 'manual');
    } catch (err) {
      if (err instanceof HttpError) throw err;
      throw new HttpError(500, 'automation_start_failed', `Automation could not start: ${errorMessage(err)}`);
    }
  }

  private lastSessionIsLive(automation: Automation): boolean {
    if (!automation.lastSessionId) return false;
    const last = this.ctx.db.sessions.get(automation.lastSessionId);
    return last !== undefined && isLive(last.phase);
  }

  /** A project can be forgotten elsewhere; its automations would fail forever, so they go too. */
  private removeOrphans(): void {
    for (const automation of this.ctx.db.automations.all()) {
      if (this.ctx.db.projects.get(automation.projectId)) continue;
      log.info(`Removed automation ${automation.id}: its project no longer exists`);
      this.ctx.db.automations.remove(automation.id);
    }
  }

  private launch(automation: Automation, trigger: Trigger): Promise<Session> {
    this.starting.add(automation.id);
    return this.startSession(automation, trigger).finally(() => this.starting.delete(automation.id));
  }

  private async startSession(automation: Automation, trigger: Trigger): Promise<Session> {
    let session: Session;
    try {
      session = await this.ctx.services.sessions.create(
        {
          projectId: automation.projectId,
          prompt: automation.prompt,
          title: formatRunTitle(automation.name, this.now()),
          model: automation.model,
          effort: automation.effort,
          permissionMode: automation.permissionMode,
          newWorktree: automation.useWorktree ? true : undefined,
        },
        { origin: 'automation', automationId: automation.id },
      );
    } catch (err) {
      if (trigger === 'manual') {
        // The HTTP response carries the error to whoever asked; a toast on top would say it twice.
        log.warn(`Automation ${automation.id} could not start on request: ${errorMessage(err)}`);
      } else {
        log.error(`Automation ${automation.id} could not start`, err);
        this.ctx.bus.publish({
          type: 'toast',
          level: 'error',
          text: `Automation "${automation.name}" could not start: ${errorMessage(err)}`,
        });
        // Wait for the next slot. Retrying on every tick would repeat the same toast every few seconds.
        const current = this.ctx.db.automations.get(automation.id);
        if (current) {
          this.ctx.db.automations.update(current.id, {
            nextRunAt: current.enabled ? nextSlotAfter(current.schedule, this.now()) : null,
          });
        }
      }
      throw err;
    }

    // Read again: the automation may have been edited or deleted while the session was starting.
    const current = this.ctx.db.automations.get(automation.id);
    if (current) {
      const ranAt = this.now();
      this.ctx.db.automations.update(current.id, {
        lastRunAt: ranAt,
        lastSessionId: session.id,
        runCount: current.runCount + 1,
        nextRunAt: computeNextRunAt({ ...current, lastRunAt: ranAt }, ranAt),
      });
    }
    return session;
  }

  /**
   * Wait for `work`, but not forever: one hung start must not freeze every
   * other automation. The start itself is not cancelled. It stays in
   * `starting`, and its run is booked whenever it settles.
   */
  private async waitBounded(work: Promise<unknown>): Promise<void> {
    let timer: NodeJS.Timeout | undefined;
    const gaveUp = new Promise<void>((resolve) => {
      timer = setTimeout(resolve, this.startWaitMs);
      timer.unref();
      this.cancelWait = resolve;
    });
    try {
      await Promise.race([work, gaveUp]);
    } finally {
      clearTimeout(timer);
      this.cancelWait = null;
    }
  }
}
