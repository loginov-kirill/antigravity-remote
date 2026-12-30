import { useEffect, useId, useMemo, useRef, useState } from 'react';
import { ArrowDown, ArrowRight, ArrowUp, ChevronDown, CloudUpload, GitPullRequestCreate, Sparkles, Upload } from 'lucide-react';
import type { GitStatus, Id } from '@pod/protocol';
import { Menu } from '../../components/Menu.tsx';
import { api } from '../../lib/api.ts';
import { data } from '../../state/store.ts';
import { revealWithin } from './dom.ts';
import type { Busy } from './hooks.ts';
import { commitPlan, prToastText, subjectInfo, SUBJECT_LIMIT, syncPlan } from './logic.ts';

export type GitAction = (key: string, action: () => Promise<GitStatus>) => Promise<GitStatus | undefined>;

export interface CommitBoxProps {
  workspaceId: Id;
  status: GitStatus;
  busy: ReadonlySet<string>;
  /** Runs an action that answers with fresh status and applies it. */
  act: GitAction;
  run: Busy['run'];
}

/** A message being written survives a trip to another tab of the panel. */
const drafts = new Map<Id, string>();

interface PrFormProps {
  workspaceId: Id;
  status: GitStatus;
  busy: boolean;
  act: GitAction;
  onClose(): void;
}

function PrForm({ workspaceId, status, busy, act, onClose }: PrFormProps) {
  const [title, setTitle] = useState(status.lastCommit?.subject ?? '');
  const [body, setBody] = useState('');
  const [draft, setDraft] = useState(false);
  const titleId = useId();
  const bodyId = useId();
  const ref = useRef<HTMLDivElement>(null);
  const ready = title.trim().length > 0 && !busy;

  // The form opens at the bottom of a footer that scrolls: make sure it is seen.
  useEffect(() => {
    if (ref.current) revealWithin(ref.current, '.rv-foot');
  }, []);

  const submit = async () => {
    if (!ready) return;
    const next = await act('pr', () =>
      api.git.createPr(workspaceId, {
        title: title.trim(),
        body,
        draft,
        base: status.baseBranch ?? undefined,
      }),
    );
    if (!next) return;
    if (next.pullRequest) data().toast('success', prToastText(next.pullRequest));
    onClose();
  };

  return (
    <div ref={ref} className="rv-pr-form" role="group" aria-label="New pull request">
      <div className="rv-pr-head">
        <span className="rv-section-label">New pull request</span>
        <span className="rv-pr-route" title={`${status.branch ?? ''} into ${status.baseBranch ?? ''}`}>
          <span className="truncate">{status.branch}</span>
          <ArrowRight size={12} aria-label="into" />
          <span className="truncate">{status.baseBranch}</span>
        </span>
      </div>
      <label className="sr-only" htmlFor={titleId}>
        Title
      </label>
      <input
        id={titleId}
        className="input"
        placeholder="Title"
        value={title}
        onChange={(event) => setTitle(event.target.value)}
        onKeyDown={(event) => {
          if (event.key === 'Enter') {
            event.preventDefault();
            void submit();
          }
        }}
      />
      <label className="sr-only" htmlFor={bodyId}>
        Description
      </label>
      <textarea
        id={bodyId}
        className="textarea"
        rows={4}
        placeholder="Description (optional)"
        value={body}
        onChange={(event) => setBody(event.target.value)}
        onKeyDown={(event) => {
          if (event.key === 'Enter' && (event.metaKey || event.ctrlKey)) {
            event.preventDefault();
            void submit();
          }
        }}
      />
      <div className="rv-pr-foot">
        <label className="rv-check">
          <input type="checkbox" checked={draft} onChange={(event) => setDraft(event.target.checked)} />
          Draft
        </label>
        <span className="rv-space" />
        <button type="button" className="btn ghost sm" onClick={onClose}>
          Cancel
        </button>
        <button type="button" className="btn sm" disabled={!ready} onClick={() => void submit()}>
          {busy ? <span className="spinner" aria-hidden="true" /> : null}
          Create pull request
        </button>
      </div>
    </div>
  );
}

/** Commit message, commit button and the push / pull / pull request row. */
export function CommitBox({ workspaceId, status, busy, act, run }: CommitBoxProps) {
  const [message, setMessageState] = useState(() => drafts.get(workspaceId) ?? '');
  const [menuAnchor, setMenuAnchor] = useState<HTMLElement | null>(null);
  const [prOpen, setPrOpen] = useState(false);
  const messageId = useId();

  const setMessage = (text: string) => {
    if (text) drafts.set(workspaceId, text);
    else drafts.delete(workspaceId);
    setMessageState(text);
  };

  const plan = useMemo(() => commitPlan(status.changes), [status.changes]);
  const sync = useMemo(() => syncPlan(status), [status]);
  const subject = subjectInfo(message);
  const committing = busy.has('commit');
  const suggesting = busy.has('suggest');
  // git allows one writer at a time: a second command would only fail on the index lock.
  const gitBusy = committing || busy.has('push') || busy.has('pull') || busy.has('pr');
  const canCommit = plan.possible && message.trim().length > 0 && !gitBusy;
  const rows = Math.min(8, Math.max(2, message.split('\n').length));

  const commit = async (push: boolean) => {
    if (!canCommit) return;
    const next = await act('commit', () =>
      api.git.commit(workspaceId, { message: message.trim(), all: plan.all || undefined, push: push || undefined }),
    );
    if (!next) return;
    setMessage('');
    data().toast('success', push ? 'Committed and pushed' : 'Committed');
  };

  const suggest = async () => {
    const result = await run('suggest', () => api.git.suggestCommit(workspaceId));
    if (result?.message) setMessage(result.message.trim());
  };

  const push = async () => {
    const next = await act('push', () => api.git.push(workspaceId));
    if (next) data().toast('success', sync.publish ? 'Branch published' : 'Pushed');
  };

  const pull = async () => {
    const next = await act('pull', () => api.git.pull(workspaceId));
    if (next) data().toast('success', 'Pulled');
  };

  return (
    <div className="rv-commit">
      <label className="sr-only" htmlFor={messageId}>
        Commit message
      </label>
      <textarea
        id={messageId}
        className="textarea rv-commit-input"
        rows={rows}
        placeholder={plan.possible ? 'Commit message' : 'Nothing to commit'}
        value={message}
        readOnly={committing}
        onChange={(event) => setMessage(event.target.value)}
        onKeyDown={(event) => {
          if (event.key === 'Enter' && (event.metaKey || event.ctrlKey)) {
            event.preventDefault();
            void commit(false);
          }
        }}
      />
      <div className="rv-commit-row">
        <button
          type="button"
          className="btn ghost sm"
          disabled={!plan.possible || suggesting || committing}
          title="Write a message from the changes"
          onClick={() => void suggest()}
        >
          {suggesting ? <span className="spinner" aria-hidden="true" /> : <Sparkles size={13} aria-hidden="true" />}
          Suggest
        </button>
        {subject.length ? (
          <span
            className="rv-subject"
            data-over={subject.over ? 'true' : undefined}
            title={
              subject.over
                ? `The first line is ${subject.overBy} over ${SUBJECT_LIMIT} characters. Many tools cut it there.`
                : 'Length of the first line'
            }
          >
            {subject.length}/{SUBJECT_LIMIT}
            {subject.over ? <span className="rv-subject-note"> · long subject</span> : null}
          </span>
        ) : null}
        <span className="rv-space" />
        <span className="rv-split">
          <button type="button" className="btn sm" disabled={!canCommit} onClick={() => void commit(false)}>
            {committing ? <span className="spinner" aria-hidden="true" /> : null}
            {plan.label}
          </button>
          <button
            type="button"
            className="btn sm rv-split-more"
            aria-label="More commit options"
            aria-haspopup="menu"
            aria-expanded={Boolean(menuAnchor)}
            disabled={!canCommit}
            onClick={(event) => setMenuAnchor(menuAnchor ? null : event.currentTarget)}
          >
            <ChevronDown size={13} aria-hidden="true" />
          </button>
        </span>
        <Menu
          anchor={menuAnchor}
          open={Boolean(menuAnchor)}
          onClose={() => setMenuAnchor(null)}
          placement="top-end"
          items={[
            {
              label: `${plan.label} and push`,
              icon: <Upload aria-hidden="true" />,
              disabled: !canCommit,
              onSelect: () => void commit(true),
            },
          ]}
        />
      </div>
      {status.branch ? (
        <div className="rv-sync">
          <button type="button" className="btn sec sm" disabled={!sync.canPush || gitBusy} onClick={() => void push()}>
            {busy.has('push') ? (
              <span className="spinner" aria-hidden="true" />
            ) : sync.publish ? (
              <CloudUpload size={13} aria-hidden="true" />
            ) : (
              <ArrowUp size={13} aria-hidden="true" />
            )}
            {sync.publish ? 'Publish branch' : 'Push'}
            {!sync.publish && status.ahead > 0 ? <span className="rv-btn-count">{status.ahead}</span> : null}
          </button>
          {sync.canPull ? (
            <button type="button" className="btn sec sm" disabled={gitBusy} onClick={() => void pull()}>
              {busy.has('pull') ? <span className="spinner" aria-hidden="true" /> : <ArrowDown size={13} aria-hidden="true" />}
              Pull
              <span className="rv-btn-count">{status.behind}</span>
            </button>
          ) : null}
          {sync.canCreatePr ? (
            <button
              type="button"
              className="btn sec sm"
              aria-expanded={prOpen}
              disabled={gitBusy && !busy.has('pr')}
              onClick={() => setPrOpen((open) => !open)}
            >
              <GitPullRequestCreate size={13} aria-hidden="true" />
              Create pull request
            </button>
          ) : null}
        </div>
      ) : null}
      {prOpen && sync.canCreatePr ? (
        <PrForm workspaceId={workspaceId} status={status} busy={busy.has('pr')} act={act} onClose={() => setPrOpen(false)} />
      ) : null}
    </div>
  );
}
