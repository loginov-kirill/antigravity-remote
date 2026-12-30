import { memo, useMemo, useState } from 'react';
import { Brain, Check, ChevronRight, Info, MessageSquareText, SquareTerminal, X, type LucideIcon } from 'lucide-react';
import type { Id, SessionPhase, SessionTodo, ToolItem } from '@pod/protocol';
import { PhaseIndicator } from '../../components/PhaseIndicator.tsx';
import { formatDuration } from '../../lib/format.ts';
import { useNow } from '../../lib/hooks.ts';
import { firstLine, formatElapsed, plainInline, textTail } from './format.ts';
import {
  activityLine,
  currentStepLabel,
  hasStreamingThinking,
  latestThinking,
  noticeTitle,
  sameStep,
  summarizeActivity,
  type ActivityBlock,
  type ActivityStep,
  type StepItem,
} from './grouping.ts';
import { Markdown } from './Markdown.tsx';
import { taskReportOf } from './taskReport.ts';
import { TodoList } from './TodoList.tsx';
import { toolIcon } from './toolIcons.tsx';
import { ToolInput } from './ToolInput.tsx';
import './activity.css';

export interface ActivityGroupProps {
  block: ActivityBlock;
  phase: SessionPhase;
  /** Nothing follows this group in the transcript yet. */
  isLast: boolean;
  /** The session's own line about what is happening, for the live card. */
  activity: string | null;
  /** The agent's checklist, shown on the live card while it works through it. */
  todos?: readonly SessionTodo[] | null;
  /** An item of this group a search hit points at. The group opens to show it. */
  revealId?: Id | null;
}

const CHIP_LIMIT = 6;
const TODO_LIMIT = 5;

/** Open state that also opens whenever a new item is to be revealed. */
function useOpen(reveal: Id | null): [boolean, React.Dispatch<React.SetStateAction<boolean>>] {
  const [open, setOpen] = useState(reveal !== null);
  const [seen, setSeen] = useState(reveal);
  if (reveal !== seen) {
    setSeen(reveal);
    if (reveal) setOpen(true);
  }
  return [open, setOpen];
}

/** A clock that ticks only inside the element that shows it. */
function Elapsed({ since }: { since: number }) {
  const now = useNow(1000);
  return <span className="chat-time">{formatDuration(Math.max(0, now - since))}</span>;
}

function ToolStatus({ item, live }: { item: ToolItem; live: boolean }) {
  switch (item.status) {
    case 'running':
      // A step left running by a turn that ended will never finish.
      return live ? (
        <span className="spinner chat-step-spinner" role="img" aria-label="Running" />
      ) : (
        <span className="chat-step-tag">Stopped</span>
      );
    case 'done':
      return <Check size={13} className="chat-step-ok" aria-label="Done" />;
    case 'error':
      return <X size={13} className="chat-step-fail" aria-label="Failed" />;
    case 'denied':
      return (
        <span className="tint-pill chat-step-denied" style={{ '--tint': 'var(--pod-error)' } as React.CSSProperties}>
          Denied
        </span>
      );
  }
}

function StepDetail({ item }: { item: StepItem }) {
  if (item.kind === 'thinking') {
    return (
      <div className="chat-step-detail">
        <div className="chat-thinking-text">{item.text.trim()}</div>
      </div>
    );
  }
  if (item.kind === 'assistant') {
    return (
      <div className="chat-step-detail">
        <Markdown text={item.text} className="chat-md-compact" />
      </div>
    );
  }
  if (item.kind === 'notice') {
    const report = taskReportOf(item);
    if (!report) {
      return (
        <div className="chat-step-detail">
          <div className="chat-thinking-text">{item.text.trim()}</div>
        </div>
      );
    }
    return (
      <div className="chat-step-detail">
        {report.detail ? (
          <pre className="chat-pre chat-output" data-status={report.outcome === 'failed' ? 'error' : undefined} tabIndex={0}>
            {report.detail}
          </pre>
        ) : (
          <div className="chat-detail-note">No output in this report</div>
        )}
      </div>
    );
  }
  return (
    <div className="chat-step-detail">
      <ToolInput name={item.name} input={item.input} diff={item.diff} />
      {item.result ? (
        <>
          <div className="chat-detail-label">Output</div>
          <pre className="chat-pre chat-output" data-status={item.status} tabIndex={0}>
            {item.result}
          </pre>
        </>
      ) : null}
      {item.resultTruncated ? <div className="chat-detail-note">Output truncated</div> : null}
    </div>
  );
}

const StepRow = memo(
  function StepRow({ step, live, revealId }: { step: ActivityStep; live: boolean; revealId: Id | null }) {
    const { item, children } = step;
    const [open, setOpen] = useOpen(revealId === item.id ? revealId : null);
    // Null follows the default: short lists and running agents start open.
    const [kidsOpen, setKidsOpen] = useState<boolean | null>(null);
    const running = live && ((item.kind === 'tool' && item.status === 'running') || (item.kind === 'thinking' && item.streaming));
    const showKids = kidsOpen ?? (children.length <= 6 || running);

    let Icon: LucideIcon = Brain;
    let title = 'Thinking';
    let preview = '';
    const report = taskReportOf(item);
    if (item.kind === 'tool') {
      Icon = toolIcon(item.name);
      title = item.summary || item.name;
    } else if (item.kind === 'thinking') {
      preview = firstLine(item.text);
    } else if (report) {
      Icon = SquareTerminal;
      title = report.title;
      preview = firstLine(report.detail);
    } else if (item.kind === 'notice') {
      Icon = Info;
      title = noticeTitle(item);
    } else {
      Icon = MessageSquareText;
      title = plainInline(firstLine(item.text)) || 'Message';
    }

    return (
      <div className="chat-step" role="listitem" data-item-id={item.id}>
        <div className="chat-step-line">
          <button type="button" className="chat-step-row" aria-expanded={open} onClick={() => setOpen((value) => !value)}>
            {item.parentToolUseId ? <span className="chat-sub-mark" role="img" aria-label="Subagent" /> : null}
            <Icon size={14} className="chat-step-icon" aria-hidden="true" />
            <span className="chat-step-title truncate">{title}</span>
            {preview ? <span className="chat-step-preview truncate">{preview}</span> : null}
            <span className="chat-step-end">
              {item.kind === 'tool' ? <ToolStatus item={item} live={live} /> : null}
              {report?.outcome === 'done' ? <Check size={13} className="chat-step-ok" aria-label="Done" /> : null}
              {report?.outcome === 'failed' || (item.kind === 'notice' && item.level === 'error') ? <X size={13} className="chat-step-fail" aria-label="Failed" /> : null}
              {item.kind === 'thinking' && running ? (
                <span className="spinner chat-step-spinner" role="img" aria-label="Running" />
              ) : null}
              {item.kind === 'tool' && item.elapsedMs !== null ? (
                <span className="chat-time">{formatElapsed(item.elapsedMs)}</span>
              ) : item.kind === 'tool' && running ? (
                <Elapsed since={item.ts} />
              ) : null}
            </span>
          </button>
          {children.length ? (
            <button
              type="button"
              className="chat-step-kids"
              aria-expanded={showKids}
              aria-label={`${showKids ? 'Hide' : 'Show'} ${children.length} subagent steps`}
              onClick={() => setKidsOpen(!showKids)}
            >
              {children.length} {children.length === 1 ? 'step' : 'steps'}
              <ChevronRight size={11} className="chat-chevron" data-open={showKids || undefined} />
            </button>
          ) : null}
        </div>
        {open ? <StepDetail item={item} /> : null}
        {children.length && showKids ? (
          <div className="chat-step-children">
            <StepList steps={children} live={live} revealId={revealId} />
          </div>
        ) : null}
      </div>
    );
  },
  (a, b) => a.live === b.live && a.revealId === b.revealId && sameStep(a.step, b.step),
);

function StepList({
  steps,
  live,
  revealId,
  trailingLabel,
}: {
  steps: ActivityStep[];
  live: boolean;
  revealId: Id | null;
  trailingLabel?: string | null;
}) {
  return (
    <div className="chat-steps" role="list">
      {steps.map((step) => (
        <StepRow key={step.item.id} step={step} live={live} revealId={revealId} />
      ))}
      {live && trailingLabel ? (
        <div className="chat-step" role="listitem">
          <div className="chat-step-line">
            <div className="chat-step-row">
              <Brain size={14} className="chat-step-icon" aria-hidden="true" />
              <span className="chat-step-title truncate">{trailingLabel}</span>
              <span className="chat-step-end">
                <span className="spinner chat-step-spinner" role="img" aria-label="Running" />
              </span>
            </div>
          </div>
        </div>
      ) : null}
    </div>
  );
}

export interface LiveThinkingCardProps {
  activity: string | null;
  since: number;
  todos?: readonly SessionTodo[] | null;
}

/**
 * Shown at the tail of a running conversation before its next thinking or tool
 * item lands in the transcript (turn start, after an intermediate note or
 * notice, redacted/silent thinking, or while a prompt is in flight).
 */
export const LiveThinkingCard = memo(function LiveThinkingCard({ activity, since, todos }: LiveThinkingCardProps) {
  const label = activity?.trim() || 'Thinking';
  return (
    <div className="chat-live" data-phase="running">
      <div className="chat-live-head">
        <PhaseIndicator phase="running" />
        <span className="chat-live-step truncate">{label}</span>
        <Elapsed since={since} />
      </div>
      {todos?.length ? (
        <div className="chat-live-todos">
          <TodoList todos={todos} limit={TODO_LIMIT} />
        </div>
      ) : null}
    </div>
  );
});

/**
 * The work between two answers. While the turn runs it is a live card with
 * the current step, the recent tools and the latest thinking. Afterwards it
 * folds into one quiet line that opens the full list of steps.
 */
export const ActivityGroup = memo(function ActivityGroup({
  block,
  phase,
  isLast,
  activity,
  todos,
  revealId = null,
}: ActivityGroupProps) {
  const [open, setOpen] = useOpen(revealId);
  const summary = useMemo(() => summarizeActivity(block), [block]);
  const sessionLive = phase === 'running' || phase === 'waiting';
  const stillThinking = hasStreamingThinking(block);
  const live = sessionLive && (isLast || summary.running > 0 || stillThinking);

  if (!live) {
    return (
      <div className="chat-work">
        <button type="button" className="chat-work-line" aria-expanded={open} onClick={() => setOpen((value) => !value)}>
          <ChevronRight size={13} className="chat-chevron" data-open={open || undefined} />
          <span>{activityLine(summary)}</span>
        </button>
        {open ? <StepList steps={block.steps} live={false} revealId={revealId} /> : null}
      </div>
    );
  }

  const waiting = phase === 'waiting';
  const label = currentStepLabel(block) ?? activity ?? (waiting ? 'Waiting for your reply' : 'Thinking');
  const trailingLabel = !waiting && summary.running === 0 && !stillThinking ? (activity?.trim() || 'Thinking') : null;
  const tools = block.items.filter((item): item is ToolItem => item.kind === 'tool');
  const chips = tools.slice(-CHIP_LIMIT);
  const earlier = tools.length - chips.length;
  const thinking = textTail(latestThinking(block));

  return (
    <div className="chat-live" data-phase={waiting ? 'waiting' : 'running'}>
      <div className="chat-live-head">
        <PhaseIndicator phase={waiting ? 'waiting' : 'running'} />
        <span className="chat-live-step truncate">{label}</span>
        <Elapsed since={summary.startTs} />
        <button
          type="button"
          className="chat-live-toggle"
          aria-expanded={open}
          onClick={() => setOpen((value) => !value)}
        >
          {open ? 'Hide steps' : 'Steps'}
          <ChevronRight size={12} className="chat-chevron" data-open={open || undefined} />
        </button>
      </div>
      {!open && chips.length ? (
        <div className="chat-live-chips">
          {earlier > 0 ? (
            <button type="button" className="chat-tool-chip is-more" onClick={() => setOpen(true)}>
              +{earlier} earlier
            </button>
          ) : null}
          {chips.map((tool) => {
            const Icon = toolIcon(tool.name);
            return (
              <span key={tool.id} className="chat-tool-chip" data-status={tool.status} title={tool.summary}>
                {tool.parentToolUseId ? <span className="chat-sub-mark" role="img" aria-label="Subagent" /> : null}
                <Icon size={12} aria-hidden="true" />
                <span className="truncate">{tool.summary || tool.name}</span>
              </span>
            );
          })}
        </div>
      ) : null}
      {!open && todos?.length ? (
        <div className="chat-live-todos">
          <TodoList todos={todos} limit={TODO_LIMIT} />
        </div>
      ) : null}
      {!open && thinking ? (
        <div className="chat-live-thinking">
          <div>{thinking}</div>
        </div>
      ) : null}
      {open ? <StepList steps={block.steps} live revealId={revealId} trailingLabel={trailingLabel} /> : null}
    </div>
  );
});
