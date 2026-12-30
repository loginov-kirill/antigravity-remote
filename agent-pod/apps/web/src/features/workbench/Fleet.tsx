import { memo, useMemo } from 'react';
import clsx from 'clsx';
import { CircleCheck, CircleX, Clock, FolderPlus, GitBranch, Inbox, Plus } from 'lucide-react';
import { phaseRank, relativeTime, type Id, type PendingRequest, type Session, type SessionPhase } from '@pod/protocol';
import { ContextRing } from '../../components/ContextRing.tsx';
import { EngineMark } from '../../components/EngineMark.tsx';
import { PhaseIndicator } from '../../components/PhaseIndicator.tsx';
import { selectSession } from '../../lib/actions.ts';
import { formatCost, formatDuration } from '../../lib/format.ts';
import { useNow } from '../../lib/hooks.ts';
import { matchesEngine, runStartedAt } from '../../lib/sessions.ts';
import { useData } from '../../state/store.ts';
import { ui, useUi } from '../../state/ui.ts';
import { describeRequest } from '../chat/RequestCards.tsx';
import { progressLabel, showTodos, todoProgress } from '../chat/todos.ts';

/** Idle sessions shown under "Recent" when nothing is live. */
const RECENT_LIMIT = 6;

const byRun = (a: Session, b: Session) => runStartedAt(b) - runStartedAt(a) || b.createdAt - a.createdAt;

/** Live first, in the urgency order every list uses, then by the last run. */
export function fleetOrder(sessions: readonly Session[]): Session[] {
  return sessions
    .filter((session) => !session.archived && session.phase !== 'idle')
    .sort((a, b) => phaseRank(a.phase) - phaseRank(b.phase) || byRun(a, b));
}

export interface FleetCounts {
  running: number;
  waiting: number;
  unread: number;
  failed: number;
}

export function fleetCounts(sessions: readonly Session[]): FleetCounts {
  const counts: FleetCounts = { running: 0, waiting: 0, unread: 0, failed: 0 };
  for (const session of sessions) {
    if (session.archived) continue;
    if (session.phase === 'running') counts.running += 1;
    else if (session.phase === 'waiting') counts.waiting += 1;
    else if (session.phase === 'completed') counts.unread += 1;
    else if (session.phase === 'error') counts.failed += 1;
  }
  return counts;
}

/** The one line a card says about its session right now. */
export function fleetStatus(session: Session, request: PendingRequest | undefined): string {
  switch (session.phase) {
    case 'waiting':
      return request ? describeRequest(request) : 'Waiting for your reply';
    case 'running':
      return session.activity || 'Working';
    case 'completed':
      return session.lastAnswerPreview || 'Finished';
    case 'error':
      return session.lastError || 'Failed';
    default:
      return session.lastAnswerPreview || '';
  }
}

interface CardProps {
  session: Session;
  request: PendingRequest | undefined;
  now: number;
}

const FleetCard = memo(function FleetCard({ session, request, now }: CardProps) {
  const projectName = useData((s) => s.projects[session.projectId]?.name ?? '');
  const branch = useData((s) => {
    const workspace = s.workspaces[session.workspaceId];
    return workspace?.git?.branch ?? workspace?.branch ?? null;
  });
  const progress = showTodos(session) ? todoProgress(session.todos) : null;
  const running = session.phase === 'running' && session.turnStartedAt;
  return (
    <button
      type="button"
      className="fleet-card"
      data-phase={session.phase}
      data-label={session.label ?? undefined}
      onClick={() => selectSession(session.id)}
    >
      <div className="fleet-card-head">
        <PhaseIndicator phase={session.phase} size={8} />
        <EngineMark engine={session.engine} />
        <span className="fleet-card-title truncate">{session.title || 'Untitled session'}</span>
        {session.comparisonId ? (
          <span className="tint-pill cmp-pill" title="One run of a comparison">
            A/B
          </span>
        ) : null}
        {session.subagentCount > 0 ? (
          <span className="tint-pill fleet-pill-sub" title="Subagents at work">
            +{session.subagentCount}
          </span>
        ) : null}
      </div>
      <div className="fleet-card-where truncate">
        <span>{projectName}</span>
        {branch ? (
          <span className="fleet-card-branch mono">
            <GitBranch size={10} aria-hidden="true" />
            {branch}
          </span>
        ) : null}
      </div>
      <div className="fleet-card-status">{fleetStatus(session, request)}</div>
      {progress ? (
        <div className="fleet-card-todos" title={progress.active ? `Now: ${progress.active}` : undefined}>
          <span className="fleet-bar" aria-hidden="true">
            <span className="fleet-bar-fill" style={{ width: `${Math.round(progress.ratio * 100)}%` }} />
          </span>
          <span className="fleet-card-todo-text truncate">
            {progressLabel(progress)}
            {progress.active ? ` · ${progress.active}` : ''}
          </span>
        </div>
      ) : null}
      <div className="fleet-card-foot">
        {running ? (
          <span className="fleet-card-clock">
            <Clock size={11} aria-hidden="true" />
            {formatDuration(now - (session.turnStartedAt ?? now))}
          </span>
        ) : (
          <span>{relativeTime(session.phase === 'completed' ? (session.completedAt ?? session.updatedAt) : session.updatedAt, now)}</span>
        )}
        {session.check && session.check.state !== 'running' ? (
          <span
            className={clsx('fleet-card-check', session.check.state === 'passed' ? 'fleet-check-passed' : 'fleet-check-failed')}
            title={`${session.check.command}: ${session.check.state}`}
          >
            {session.check.state === 'passed' ? <CircleCheck size={11} aria-hidden="true" /> : <CircleX size={11} aria-hidden="true" />}
            {session.check.state === 'passed' ? 'check' : 'check failed'}
          </span>
        ) : null}
        <span className="fleet-card-space" />
        {session.usage.costUsd > 0 ? <span>est. {formatCost(session.usage.costUsd)}</span> : null}
        <ContextRing fill={session.usage.contextFill} />
      </div>
    </button>
  );
});

const COUNT_PHASES: { key: keyof FleetCounts; phase: SessionPhase; word: string }[] = [
  { key: 'waiting', phase: 'waiting', word: 'waiting' },
  { key: 'failed', phase: 'error', word: 'failed' },
  { key: 'running', phase: 'running', word: 'working' },
  { key: 'unread', phase: 'completed', word: 'unread' },
];

function RecentRow({ session, now }: { session: Session; now: number }) {
  const projectName = useData((s) => s.projects[session.projectId]?.name ?? '');
  return (
    <button type="button" className="fleet-recent-row" data-label={session.label ?? undefined} onClick={() => selectSession(session.id)}>
      <PhaseIndicator phase={session.phase} size={7} />
      <span className="truncate">{session.title || 'Untitled session'}</span>
      <span className="fleet-recent-project truncate">{projectName}</span>
      <span className="fleet-recent-time mono">{relativeTime(session.updatedAt, now)}</span>
    </button>
  );
}

/**
 * The main area with no session open: every live session as a card, so the
 * whole fleet is seen at once, and the quiet recent ones when nothing runs.
 */
export function Fleet() {
  const sessions = useData((s) => s.sessions);
  const requests = useData((s) => s.requests);
  const engineFilter = useUi((s) => s.engineFilter);
  const fleetPhase = useUi((s) => s.fleetPhase);
  const now = useNow(1_000);
  const all = useMemo(
    () => Object.values(sessions).filter((session) => matchesEngine(session, engineFilter)),
    [sessions, engineFilter],
  );
  const live = useMemo(() => fleetOrder(all), [all]);
  const counts = useMemo(() => fleetCounts(all), [all]);
  // With nothing live there are no counters to click, so a leftover filter must not hide the rest.
  const phase = live.length ? fleetPhase : null;
  const shown = useMemo(() => (phase ? live.filter((session) => session.phase === phase) : live), [live, phase]);
  const recent = useMemo(
    () =>
      all
        .filter((session) => !session.archived && session.phase === 'idle')
        .sort(byRun)
        .slice(0, RECENT_LIMIT),
    [all],
  );
  // The oldest open request of each session, for the card's status line.
  const requestBySession = useMemo(() => {
    const map = new Map<Id, PendingRequest>();
    for (const request of [...requests].sort((a, b) => a.createdAt - b.createdAt)) {
      if (!map.has(request.sessionId)) map.set(request.sessionId, request);
    }
    return map;
  }, [requests]);

  return (
    <div className="fleet">
      <div className="fleet-head">
        <div className="fleet-counts" role="group" aria-label="Filter by status">
          {live.length === 0 ? (
            <span className="fleet-quiet">All quiet. Nothing is running.</span>
          ) : (
            // The picked status stays at zero too, so there is always a way to switch it off.
            COUNT_PHASES.filter((entry) => counts[entry.key] > 0 || entry.phase === phase).map((entry) => (
              <button
                key={entry.key}
                type="button"
                className={clsx('fleet-count', entry.phase === phase && 'active')}
                data-phase={entry.phase}
                aria-pressed={entry.phase === phase}
                title={entry.phase === phase ? 'Show all sessions' : `Show only ${entry.word} sessions`}
                onClick={() => ui().toggleFleetPhase(entry.phase)}
              >
                <span className="fleet-count-num">{counts[entry.key]}</span> {entry.word}
              </button>
            ))
          )}
        </div>
        <div className="fleet-actions">
          {counts.waiting > 0 ? (
            <button type="button" className="btn warn sm" onClick={() => ui().setView('inbox')}>
              <Inbox size={13} aria-hidden="true" />
              Inbox
            </button>
          ) : null}
          <button type="button" className="btn sm" onClick={() => ui().openDialog({ kind: 'new-session' })}>
            <Plus size={13} aria-hidden="true" />
            New session
          </button>
          <button type="button" className="btn sec sm" onClick={() => ui().openDialog({ kind: 'add-project' })}>
            <FolderPlus size={13} aria-hidden="true" />
            Add project
          </button>
        </div>
      </div>

      {shown.length ? (
        <div className={clsx('fleet-grid', shown.length === 1 && 'fleet-grid-one')}>
          {shown.map((session) => (
            <FleetCard key={session.id} session={session} request={requestBySession.get(session.id)} now={now} />
          ))}
        </div>
      ) : phase ? (
        <div className="fleet-quiet">No {COUNT_PHASES.find((entry) => entry.phase === phase)?.word} sessions right now.</div>
      ) : null}

      {recent.length && !phase ? (
        <section className="fleet-recent" aria-label="Recent sessions">
          <h2 className="fleet-recent-title">Recent</h2>
          <div className="fleet-recent-list">
            {recent.map((session) => (
              <RecentRow key={session.id} session={session} now={now} />
            ))}
          </div>
        </section>
      ) : null}
    </div>
  );
}
