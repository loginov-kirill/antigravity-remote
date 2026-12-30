import { memo, useEffect, useRef, useState, type ReactNode } from 'react';
import { Bot, Check, ChevronDown, MessageSquareWarning } from 'lucide-react';
import type {
  Id,
  PendingRequest,
  PermissionMode,
  PermissionRequest,
  PlanRequest,
  QuestionRequest,
  RequestResponse,
} from '@pod/protocol';
import { Menu } from '../../components/Menu.tsx';
import { guard } from '../../lib/actions.ts';
import { api } from '../../lib/api.ts';
import { permissionModeLabel } from '../../lib/models.ts';
import {
  allAnswered,
  buildAnswers,
  EMPTY_QUESTION_DRAFT,
  setCustomAnswer,
  toggleOption,
  type QuestionDraft,
} from './answers.ts';
import { Markdown } from './Markdown.tsx';
import { ToolInput } from './ToolInput.tsx';
import './requests.css';

interface CardProps<T extends PendingRequest> {
  request: T;
  /** Position among the pending requests, for the "1 of 3" counter. */
  index: number;
  total: number;
}

/**
 * Send the answer and keep the card disabled while the call is in flight.
 * After a success the server closes the request and the card unmounts. The
 * timer re-enables it in case that close frame never arrives.
 */
function useRespond(request: PendingRequest): [busy: boolean, respond: (response: RequestResponse) => void] {
  const [busy, setBusy] = useState(false);
  const timer = useRef<number | null>(null);
  useEffect(
    () => () => {
      if (timer.current !== null) window.clearTimeout(timer.current);
    },
    [],
  );
  const respond = (response: RequestResponse) => {
    if (busy) return;
    setBusy(true);
    void guard(api.sessions.respond(request.sessionId, request.id, response), 'Reply not sent').then((result) => {
      if (!result) setBusy(false);
      else timer.current = window.setTimeout(() => setBusy(false), 5000);
    });
  };
  return [busy, respond];
}

function Shell({
  index,
  total,
  busy,
  children,
}: {
  index: number;
  total: number;
  busy: boolean;
  children: ReactNode;
}) {
  return (
    <section className="chat-req" aria-busy={busy} aria-label="Agent is waiting for your reply">
      <header className="chat-req-head">
        <MessageSquareWarning size={15} aria-hidden="true" />
        <span>Agent is waiting for your reply</span>
        <span className="chat-req-side">
          {busy ? <span className="spinner chat-req-spinner" role="img" aria-label="Sending" /> : null}
          {total > 1 ? (
            <span className="chat-req-count">
              {index + 1} of {total}
            </span>
          ) : null}
        </span>
      </header>
      {/* A disabled fieldset turns off every control inside it at once. */}
      <fieldset className="chat-req-body" disabled={busy}>
        {children}
      </fieldset>
    </section>
  );
}

const PermissionCard = memo(function PermissionCard({ request, index, total }: CardProps<PermissionRequest>) {
  const [busy, respond] = useRespond(request);
  const [accepted, setAccepted] = useState<Id[]>([]);
  const [denying, setDenying] = useState(false);
  const [reason, setReason] = useState('');

  const deny = () => {
    // The first press only asks for an optional reason.
    if (!denying) {
      setDenying(true);
      return;
    }
    respond({ kind: 'permission', decision: 'deny', message: reason.trim() || undefined });
  };
  const allow = () => respond({ kind: 'permission', decision: 'allow', acceptSuggestionIds: accepted });
  const toggle = (id: Id) =>
    setAccepted((current) => (current.includes(id) ? current.filter((existing) => existing !== id) : [...current, id]));

  return (
    <Shell index={index} total={total} busy={busy}>
      <div className="chat-req-title">{request.summary || request.toolName}</div>
      {request.agentLabel ? (
        <div>
          <span className="tint-pill" style={{ '--tint': 'var(--pod-background)' } as React.CSSProperties}>
            <Bot size={11} aria-hidden="true" />
            Asked by {request.agentLabel}
          </span>
        </div>
      ) : null}
      {request.reason ? <div className="chat-req-reason">{request.reason}</div> : null}
      <ToolInput name={request.toolName} input={request.input} diff={request.diff} />
      {request.suggestions.length ? (
        <div className="chat-req-checks">
          {request.suggestions.map((suggestion) => (
            <label key={suggestion.id} className="chat-req-check">
              <input
                type="checkbox"
                checked={accepted.includes(suggestion.id)}
                onChange={() => toggle(suggestion.id)}
              />
              <span>{suggestion.label}</span>
            </label>
          ))}
        </div>
      ) : null}
      {denying ? (
        <input
          className="chat-req-input"
          value={reason}
          autoFocus
          placeholder="Tell the agent what to do instead (optional)"
          aria-label="Reason for denying"
          onChange={(event) => setReason(event.target.value)}
          onKeyDown={(event) => {
            if (event.key === 'Enter' && !event.nativeEvent.isComposing) {
              event.preventDefault();
              deny();
            }
          }}
        />
      ) : null}
      <div className="chat-req-actions">
        <button type="button" className="chat-req-quiet" onClick={deny}>
          Deny
        </button>
        <button type="button" className="chat-req-primary" onClick={allow}>
          Allow
        </button>
      </div>
    </Shell>
  );
});

const QuestionCard = memo(function QuestionCard({ request, index, total }: CardProps<QuestionRequest>) {
  const [busy, respond] = useRespond(request);
  const [drafts, setDrafts] = useState<Record<number, QuestionDraft>>({});
  const ready = allAnswered(request.questions, drafts);

  const update = (at: number, draft: QuestionDraft) => setDrafts((current) => ({ ...current, [at]: draft }));
  const submit = () => {
    if (ready) respond({ kind: 'question', answers: buildAnswers(request.questions, drafts) });
  };

  return (
    <Shell index={index} total={total} busy={busy}>
      {request.questions.map((question, at) => {
        const draft = drafts[at] ?? EMPTY_QUESTION_DRAFT;
        const titleId = `chat-q-${request.id}-${at}`;
        return (
          <div key={at} className="chat-q">
            {question.header ? <span className="chat-q-chip">{question.header}</span> : null}
            <div className="chat-req-title" id={titleId}>
              {question.question}
            </div>
            <div className="chat-q-options" role={question.multiSelect ? 'group' : 'radiogroup'} aria-labelledby={titleId}>
              {question.options.map((option) => {
                const on = draft.selected.includes(option.label);
                return (
                  <button
                    key={option.label}
                    type="button"
                    role={question.multiSelect ? 'checkbox' : 'radio'}
                    aria-checked={on}
                    className="chat-opt"
                    onClick={() => update(at, toggleOption(question, draft, option.label))}
                  >
                    <span className="chat-opt-mark" data-shape={question.multiSelect ? 'box' : 'round'} aria-hidden="true">
                      {on && question.multiSelect ? <Check size={11} strokeWidth={3} /> : null}
                    </span>
                    <span className="chat-opt-text">
                      <span className="chat-opt-label">{option.label}</span>
                      {option.description ? <span className="chat-opt-desc">{option.description}</span> : null}
                    </span>
                  </button>
                );
              })}
            </div>
            <input
              className="chat-req-input"
              value={draft.custom}
              placeholder="Or type your own answer..."
              aria-label={`Your own answer to: ${question.question}`}
              onChange={(event) => update(at, setCustomAnswer(question, draft, event.target.value))}
              onKeyDown={(event) => {
                if (event.key === 'Enter' && !event.nativeEvent.isComposing) {
                  event.preventDefault();
                  submit();
                }
              }}
            />
          </div>
        );
      })}
      <div className="chat-req-actions">
        <button
          type="button"
          className="chat-req-quiet"
          onClick={() => respond({ kind: 'question', answers: {}, skipped: true })}
        >
          Skip
        </button>
        <button type="button" className="chat-req-primary" disabled={!ready} onClick={submit}>
          Submit answer
        </button>
      </div>
    </Shell>
  );
});

// The modes a plan can continue in, in the order the control lists them.
const PLAN_MODES: { id: PermissionMode; hint: string }[] = [
  { id: 'acceptEdits', hint: 'No prompts for edits' },
  { id: 'default', hint: 'Prompt for every change' },
  { id: 'auto', hint: 'Claude decides' },
];

const PlanCard = memo(function PlanCard({ request, index, total }: CardProps<PlanRequest>) {
  const [busy, respond] = useRespond(request);
  const [mode, setMode] = useState<PermissionMode>('acceptEdits');
  const [rejecting, setRejecting] = useState(false);
  const [feedback, setFeedback] = useState('');
  const [menuOpen, setMenuOpen] = useState(false);
  const menuAnchor = useRef<HTMLButtonElement>(null);

  const reject = () => {
    // The first press only asks what should change.
    if (!rejecting) {
      setRejecting(true);
      return;
    }
    respond({ kind: 'plan', decision: 'reject', feedback: feedback.trim() || undefined });
  };

  return (
    <Shell index={index} total={total} busy={busy}>
      <div className="chat-req-title">Review the plan</div>
      <div className="chat-plan" tabIndex={0}>
        <Markdown text={request.plan} quoteId={request.id} />
      </div>
      {rejecting ? (
        <textarea
          className="chat-req-input"
          rows={2}
          value={feedback}
          autoFocus
          placeholder="What should change in the plan?"
          aria-label="Feedback on the plan"
          onChange={(event) => setFeedback(event.target.value)}
          onKeyDown={(event) => {
            if (event.key === 'Enter' && (event.metaKey || event.ctrlKey)) {
              event.preventDefault();
              reject();
            }
          }}
        />
      ) : null}
      <div className="chat-req-actions">
        <button type="button" className="chat-req-quiet" onClick={reject}>
          {rejecting ? 'Send feedback' : 'Keep planning'}
        </button>
        <div className="chat-split">
          <button
            type="button"
            className="chat-req-primary"
            onClick={() => respond({ kind: 'plan', decision: 'approve', permissionMode: mode })}
          >
            Approve
            <span className="chat-split-mode">· {permissionModeLabel(mode)}</span>
          </button>
          <button
            ref={menuAnchor}
            type="button"
            className="chat-req-primary chat-split-more"
            aria-label="Choose how to continue after approval"
            aria-haspopup="menu"
            aria-expanded={menuOpen}
            onClick={() => setMenuOpen((value) => !value)}
          >
            <ChevronDown size={14} />
          </button>
        </div>
      </div>
      <Menu
        anchor={menuAnchor.current}
        open={menuOpen}
        onClose={() => setMenuOpen(false)}
        placement="top-end"
        minWidth={236}
        items={[
          { type: 'label', label: 'Continue in' },
          ...PLAN_MODES.map((entry) => ({
            label: permissionModeLabel(entry.id),
            hint: entry.hint,
            checked: mode === entry.id,
            onSelect: () => setMode(entry.id),
          })),
        ]}
      />
    </Shell>
  );
});

/** One request as its card. The inbox renders these outside the conversation they belong to. */
export function RequestCard({ request, index, total }: CardProps<PendingRequest>) {
  switch (request.kind) {
    case 'permission':
      return <PermissionCard request={request} index={index} total={total} />;
    case 'question':
      return <QuestionCard request={request} index={index} total={total} />;
    case 'plan':
      return <PlanCard request={request} index={index} total={total} />;
  }
}

/** Everything the session is blocked on, oldest first. */
export function RequestCards({ requests }: { requests: readonly PendingRequest[] }) {
  if (!requests.length) return null;
  const ordered = [...requests].sort((a, b) => a.createdAt - b.createdAt);
  return (
    <div className="chat-reqs">
      {ordered.map((request, index) => (
        <RequestCard key={request.id} request={request} index={index} total={ordered.length} />
      ))}
    </div>
  );
}

/** One line about a request, for lists that show it outside its card. */
export function describeRequest(request: PendingRequest): string {
  if (request.kind === 'permission') return request.summary || request.toolName;
  if (request.kind === 'question') return request.questions[0]?.question ?? 'A question needs an answer';
  return 'A plan is ready for review';
}
